require "sqlite3"
# For `install` below, which registers the Scope match functions alongside this one.
# Mutually recursive with scope_match.cr's require of this file (it needs `value_bytes`);
# Crystal resolves the cycle by skipping the re-entry, and neither file reads the other's
# constants at load time.
require "./scope_match"
require "../ascii_bytes"
require "../utf8" # `Utf8.text`, the PCRE2 subject the non-literal path matches

# The shard binds value_text but not value_bytes; add it so the REGEXP haystack can
# be read by its true byte length (value_text alone is NUL-terminated). Re-opening
# the lib is additive — it doesn't touch the vendored shard.
lib LibSQLite3
  fun value_bytes = sqlite3_value_bytes(SQLite3Value) : Int32
end

# The stdlib binds PCRE2 but not its callout interface, which `SafeRegexp.budgeted` uses to put
# a time bound on a match. The callout reads nothing from its block, so the block stays opaque.
lib LibPCRE2
  fun set_callout = pcre2_set_callout_8(mcontext : MatchContext*, callout : (Void*, Void*) -> Int32, data : Void*) : Int32
end

# The thread CPU clock `SafeRegexp.thread_cpu` reads: the stdlib binds Linux's clock id and
# Windows' `GetCurrentThread`, but not Darwin's id or `GetThreadTimes`.
lib LibC
  {% if flag?(:darwin) %}
    CLOCK_THREAD_CPUTIME_ID = 16
  {% elsif flag?(:win32) %}
    fun GetThreadTimes(hThread : HANDLE, lpCreationTime : FILETIME*, lpExitTime : FILETIME*,
                       lpKernelTime : FILETIME*, lpUserTime : FILETIME*) : BOOL
  {% end %}
end

module Gori
  # Byte-safe override of SQLite's `REGEXP(pattern, text)` function.
  #
  # crystal-sqlite3 registers a per-connection `regexp` whose body is essentially
  # `Regex.new(pattern).matches?(String.new(text))` — with NO scrub and NO rescue. When
  # the haystack holds non-UTF-8 bytes (a binary request/response body CAST to TEXT for
  # `body~regex`, or any odd byte for a regex Scope rule), Crystal's PCRE2 raises
  # `UTF-8 error: illegal byte`. That exception propagates out of the C callback and
  # aborts the WHOLE query, so a single binary body would make any `body~`/`header~`
  # search (or regex scope lens) silently return nothing.
  #
  # We re-register `regexp` on every pooled connection with a version that scrubs the
  # haystack to valid UTF-8 (invalid sequences → U+FFFD) and rescues any residual error,
  # so a regex scan can never crash and a binary body simply fails to match a text
  # pattern. The scrub is paid only by a haystack that needs it: validity is checked once
  # over SQLite's buffer and a valid one goes to PCRE2 unchanged (see `match_bytes`).
  # Unlike the upstream function (which reads the haystack via `value_text`, a
  # NUL-terminated pointer, and so silently stops scanning at the first embedded NUL),
  # we read the FULL byte length via `value_bytes` so content past a NUL — common in a
  # body that mixes binary and text — is still matched. A pattern that is a plain literal
  # skips PCRE2 altogether (see the literal fast path below) — the same answer, ~10x — and one
  # that is not still skips it for every haystack without a literal the pattern requires.
  module SafeRegexp
    # SQLite fires this scalar callback once per row. A query's WHERE clause holds a
    # small FIXED set of regex patterns — one per `~` term / regex scope rule — constant
    # across all rows, so recompiling per row is O(rows) PCRE2 compiles. Memoise every
    # distinct pattern → Regex for the scan (O(patterns), not O(rows)).
    #
    # A single-slot last-value memo THRASHED the moment a query mixed two patterns
    # (`body~x host~y`, or a regex scope rule AND-combined with a `~` term — see
    # Scope#filter + QL.and): SQLite alternates the two patterns as it walks rows, and
    # each call evicted the other from the one slot, so BOTH recompiled every row
    # (2×rows compiles instead of 2). A small bounded map holds every pattern in the
    # query at once. gori is single-threaded (fibers, no -Dpreview_mt) and the callback
    # never yields (PCRE2 compile + Hash ops have no yield point), so a bare Hash is
    # race-free — same reasoning the last-value memo relied on.
    CACHE_MAX = 32
    @@cache = {} of String => Regex

    # :nodoc: — internal (called from FN, which needs an explicit receiver, so not private)
    def self.compile(pattern : String) : Regex
      if rx = @@cache[pattern]?
        return rx
      end
      rx = budgeted(pattern) # raises on a bad pattern (caught by FN); cache only on success
      # Bound memory across a long session of varied queries. A realistic scan uses
      # ≤ a few distinct patterns, so this clear never evicts a pattern mid-scan.
      @@cache.clear if @@cache.size >= CACHE_MAX
      @@cache[pattern] = rx
      rx
    end

    # nil when `pattern` compiles, else the compiler's reason ("missing closing parenthesis at
    # 3"), so a refusal can say why and not just that it failed (#1785).
    def self.compile_error(pattern : String) : String?
      compile(pattern)
      nil
    rescue ex
      ex.message || ex.class.name
    end

    # --- the match budget ---------------------------------------------------------
    #
    # PCRE2's `match_limit` resets at every start position, so one operator- or agent-authored
    # pattern over peer-shaped bytes can hold the single scheduler thread for seconds per call
    # (P6). Every pattern `budgeted` compiles carries one callout that PCRE2 (JIT included) calls
    # at each start attempt. A caller runs the match inside `within_budget`, which arms a
    # deadline for the CURRENT fiber, charged in thread CPU time (`spent?`); the callout aborts
    # the match once that deadline has passed, as a `Regex::Error` every caller already reads as
    # no match. The callout only reads the
    # deadline, never sets it (a pattern's own `(?C)` reaches the same callback), and with
    # nothing armed it continues. Why time and not `match_limit`, and the measurements: DESIGN.md
    # §7 "2026-10-11: operator- and agent-authored regexes are budgeted by time".
    BUDGET = 50.milliseconds
    # On top of BUDGET, per MiB of subject, so a legitimate gsub over a large body (a Replace runs
    # on up to 16 MiB) is not cut short while a pathological 64 KiB one still stops near BUDGET.
    BUDGET_PER_MIB = 50.milliseconds

    # The armed budget per fiber. A match never yields, so the callout always runs on the fiber
    # that armed it; keyed by fiber because a `within_budget` block is not obliged not to yield.
    # `wall` is when the callout next consults `cpu`, the thread CPU time at which the budget is
    # spent (zero where `thread_cpu` has no clock: the wall alone decides, as it always did).
    record Armed, wall : Time::Instant, cpu : Time::Span
    @@deadlines = {} of Fiber => Armed
    @@warned = Set(String).new

    def self.budget_for(subject_bytesize : Int) : Time::Span
      BUDGET + BUDGET_PER_MIB * (subject_bytesize / 1_048_576)
    end

    # Runs the block — the match of a `budgeted` regex over a `subject_bytesize`-byte subject —
    # under a deadline for this fiber, and returns its value. A nested call keeps the outer
    # deadline. A budget trip propagates as the `Regex::Error` it is, after one log warning per
    # `pattern`. Keep anything that may yield (a hook, a log line) OUT of the block: the CPU
    # another fiber spends meanwhile is this thread's, so it would count against the regex.
    def self.within_budget(pattern : String, subject_bytesize : Int, &)
      fiber = Fiber.current
      outer = @@deadlines[fiber]?
      unless outer
        budget = budget_for(subject_bytesize)
        now = Time.instant
        @@deadlines[fiber] = Armed.new(now + budget, cpu_baseline(now).try(&.+(budget)) || Time::Span.zero)
      end
      begin
        yield
      rescue ex : Regex::Error
        warn_tripped(pattern, subject_bytesize) if (armed = @@deadlines[fiber]?) && spent?(fiber, armed, Time.instant)
        raise ex
      ensure
        @@deadlines.delete(fiber) unless outer
      end
    end

    # Has `fiber`'s `armed` budget run out at `now`? The budget is CPU time: a wall-clock one ran
    # out while the OS had the thread off the CPU, so on a loaded host a trivial pattern on a
    # sub-KB subject was "treated as not matching" (DESIGN.md §7, 2026-11-20). The wall still
    # answers first, because it is the cheap read the callout makes anyway: a thread cannot
    # spend CPU faster than the wall moves, so before `wall` the budget cannot be spent, and past
    # it the CPU clock is read once and `wall` moves to the soonest instant the rest could be.
    # Never raises, never yields, never allocates: it runs inside pcre2_match.
    def self.spent?(fiber : Fiber, armed : Armed, now : Time::Instant) : Bool
      return false if now <= armed.wall
      cpu = thread_cpu || return true
      return true if cpu >= armed.cpu
      @@deadlines[fiber] = Armed.new(now + (armed.cpu - cpu), armed.cpu)
      false
    end

    # The CPU clock at arming, from a reading under CPU_SAMPLE_AGE old: a SQL `body~` scan arms
    # once per row, and a fresh read each time cost ~85 ns a row on macOS (a syscall on Linux).
    # An older reading only charges the CPU spent since it — under CPU_SAMPLE_AGE — to the regex.
    CPU_SAMPLE_AGE = 1.millisecond
    @@cpu_sample : Time::Span? = nil
    @@cpu_sample_at = Time.instant

    private def self.cpu_baseline(now : Time::Instant) : Time::Span?
      if @@cpu_sample.nil? || now - @@cpu_sample_at >= CPU_SAMPLE_AGE
        @@cpu_sample = thread_cpu
        @@cpu_sample_at = now
      end
      @@cpu_sample
    end

    # This thread's CPU time, or nil where it cannot be read (the wall then decides alone).
    def self.thread_cpu : Time::Span?
      {% if flag?(:win32) %}
        # 100 ns units, but advanced at the scheduler tick (~15.6 ms): a trip can run a tick late.
        return nil if LibC.GetThreadTimes(LibC.GetCurrentThread, out created, out exited, out kernel, out user) == 0
        ticks = ((kernel.dwHighDateTime.to_u64 << 32) | kernel.dwLowDateTime) +
                ((user.dwHighDateTime.to_u64 << 32) | user.dwLowDateTime)
        Time::Span.new(nanoseconds: ticks.to_i64 * 100)
      {% elsif LibC.has_constant?(:CLOCK_THREAD_CPUTIME_ID) %}
        return nil unless LibC.clock_gettime(LibC::CLOCK_THREAD_CPUTIME_ID, out ts) == 0
        Time::Span.new(seconds: ts.tv_sec, nanoseconds: ts.tv_nsec)
      {% else %}
        nil
      {% end %}
    end

    # Start-of-pattern option settings — `(*UTF)`, `(*CRLF)`, `(*LIMIT_MATCH=…)` and the rest —
    # are only recognised at the very front, so the callout goes after them.
    LEADING_VERBS = /\A(?:\(\*[A-Z_]+(?:=\d+)?\))*/

    # `pattern` compiled with the budget callout at the start of every attempt. For every pattern
    # an operator or an agent writes that gori then matches on its own data path — not for gori's
    # own literals. A pattern that does not compile raises the error the bare pattern raises, so a
    # reported offset points into what the operator typed rather than into the callout.
    def self.budgeted(pattern : String) : Regex
      at = LEADING_VERBS.match(pattern).try(&.byte_end(0)) || 0
      Regex.new("#{pattern.byte_slice(0, at)}(?C)#{pattern.byte_slice(at)}")
    rescue ArgumentError
      Regex.new(pattern)
      # The bare pattern compiles and only the callout broke it: refuse it rather than run it
      # unbudgeted, and say nothing about an offset the operator never wrote.
      raise ArgumentError.new("pattern cannot carry gori's match budget")
    end

    # The clock read is most of the callout's cost on a dense scan (a start attempt per byte:
    # 4 MiB of `\w` gsub 76 ms bare, 128 ms reading it every call, 92 ms never), so it is read
    # every `@@stride` calls. The stride doubles up to STRIDE_MAX while the calls between two
    # reads took under STRIDE_FAST, and drops back to 1 the moment they did not, so a scan whose
    # starts are each slow is still checked at every one; only a sharp fast-to-slow turn inside
    # one subject can overshoot, by at most STRIDE_MAX starts.
    STRIDE_FAST = 10.microseconds
    STRIDE_MAX  = 16
    @@stride = 1
    @@countdown = 1
    @@last_read = Time.instant

    # :nodoc: — the PCRE2 callout. Never raises and never yields: it runs inside pcre2_match.
    def self.on_callout : Int32
      return 0 if @@deadlines.empty? || (@@countdown -= 1) > 0
      fiber = Fiber.current
      armed = @@deadlines[fiber]? || return 0
      now = Time.instant
      @@stride = now - @@last_read < STRIDE_FAST ? Math.min(@@stride * 2, STRIDE_MAX) : 1
      @@countdown = @@stride
      @@last_read = now
      now > armed.wall && spent?(fiber, armed, now) ? LibPCRE2::Error::CALLOUT.value : 0
    end

    private def self.warn_tripped(pattern : String, subject_size : Int) : Nil
      return if @@warned.size >= CACHE_MAX || !@@warned.add?(pattern)
      # Spawned, not logged in place: a Log backend may switch fibers, which must not happen
      # inside a SQLite callback. Once per pattern, so a rule that trips on every request is one
      # line.
      spawn do
        ::Log.warn do
          "regex #{pattern.inspect} ran past its #{budget_for(subject_size).total_milliseconds.to_i} " \
          "ms CPU budget on a #{subject_size}-byte subject and was treated as not matching"
        end
      rescue Channel::ClosedError
        # The process is exiting and the log backend has shut; the line has nowhere to go.
      end
    end

    CALLOUT = ->(_block : Void*, _data : Void*) { SafeRegexp.on_callout }

    # Crystal matches every Regex through ONE match context, so the callout is installed there,
    # once. Only a pattern carrying a callout item ever calls it.
    LibPCRE2.set_callout(Regex::PCRE2.match_context, CALLOUT, nil)

    # --- literal fast path ------------------------------------------------------
    #
    # Most patterns reaching this callback are not regexes at all. QL compiles EVERY
    # `header:` and every index-free `body:` to `(?i)<Regex.escape(needle)>` (see ql.cr's
    # `header_cond` / `body_literal_cond`), and a hand-written `body~admin` is a bare literal
    # too. Handing those to PCRE2 pays for a `String` copy of the whole body and a UTF-8
    # validation pass before the match even starts; a byte search off the SQLite pointer pays
    # for neither. Over 100k flows with 1KB bodies (bench/history_filter_bench),
    # `body~absentneedle` went from 798ms to 40ms and from 137MB of garbage to none.
    #
    # `nil` from `extract_literal` means "not a literal" — the pattern goes to PCRE2
    # unchanged. This is an OPTIMISATION, never a second definition of what matches: every
    # case it declines falls through, and the cases it takes are argued below to give the
    # identical answer.
    record Literal,
      # The literal bytes, ASCII-only (a non-ASCII byte makes `(?i)` Unicode's business, not
      # ours, so `extract_literal` refuses those patterns outright). EMPTY marks the sentinel
      # below; a real literal always has at least one byte.
      needle : Bytes,
      # `(?i)` was on the front: compare ASCII letters case-insensitively.
      fold : Bool,
      # The needle carries a letter PCRE2 would ALSO fold a non-ASCII codepoint onto, so a
      # miss is not final until that codepoint is ruled out of the haystack — see
      # `literal_match?`. Both false unless `fold`.
      long_s : Bool,
      kelvin : Bool

    # A pattern PCRE2 must own is CACHED as this rather than as `nil`, so the per-row lookup
    # is one hash instead of `has_key?` + `[]`.
    NOT_LITERAL = Literal.new(Bytes.empty, false, false, false)

    # The two non-ASCII codepoints PCRE2's `(?i)` folds onto an ASCII letter, under the
    # UTF|UCP options Crystal compiles every Regex with. NOT assumed — enumerated by matching
    # `(?i)<letter>` against every codepoint in the space, and `spec/store/safe_regexp_spec.cr`
    # re-runs that enumeration so a PCRE2 upgrade that widened the set could not pass silently.
    LONG_S = Bytes[0xC5, 0xBF]       # U+017F ſ, which `(?i)s` matches
    KELVIN = Bytes[0xE2, 0x84, 0xAA] # U+212A K, which `(?i)k` matches

    # Unescaped, these end the literal — the pattern is a real regex and PCRE2 owns it.
    # `-`, `=`, `!`, `<`, `>`, `:`, `#` and space are NOT here on purpose: `Regex.escape`
    # backslashes them, but none is a metacharacter outside a character class (and `#`/space
    # would need EXTENDED, which Crystal does not set), so they stay literal whether or not
    # the escape survived.
    META = ".*+?()[]{}|^$"

    @@literals = {} of String => Literal

    # :nodoc: — internal (called from FN, which needs an explicit receiver)
    def self.literal(pattern : String) : Literal?
      if hit = @@literals[pattern]?
        return hit.needle.empty? ? nil : hit
      end
      lit = extract_literal(pattern)
      # Bounded for the reason `@@cache` is, and cleared with it in mind: a scan uses a
      # handful of patterns, so this can never evict one mid-scan.
      @@literals.clear if @@literals.size >= CACHE_MAX
      @@literals[pattern] = lit || NOT_LITERAL
      lit
    end

    # `(?i)` on the very front — the only inline flag QL emits, and the only one this path
    # reads. Any other group disqualifies the pattern at its `(` below.
    private def self.fold_prefix?(src : Bytes) : Bool
      src.size >= 4 && src[0] === '(' && src[1] === '?' && src[2] === 'i' && src[3] === ')'
    end

    # One literal byte of `src` at `i` and where the next one starts — or nil when what is
    # there is not a literal at all, which disqualifies the whole pattern.
    private def self.literal_byte_at(src : Bytes, i : Int32) : {UInt8, Int32}?
      b = src[i]
      # A non-ASCII byte is only ever part of a multi-byte codepoint, and folding those is
      # Unicode's table, not `| 0x20`. Refuse the pattern rather than guess.
      return nil if b >= 0x80
      if b === '\\'
        i += 1
        return nil if i >= src.size # trailing backslash: let PCRE2 report it
        b = src[i]
        # `\d`, `\w`, `\b`, `\1`, `\n` … are classes, anchors and escapes — not the
        # character itself. Only a backslashed PUNCTUATION byte is a plain literal.
        return nil if b >= 0x80 || b.unsafe_chr.ascii_alphanumeric?
      elsif META.byte_index(b)
        return nil
      end
      {b, i + 1}
    end

    private def self.extract_literal(pattern : String) : Literal?
      src = pattern.to_slice
      fold = fold_prefix?(src)
      i = fold ? 4 : 0
      # NOT named `out`: `out` is a Crystal keyword and `out[0, n]` fails to parse.
      buf = Bytes.new(src.size - i)
      n = 0
      long_s = false
      kelvin = false
      while i < src.size
        b, i = literal_byte_at(src, i) || return nil
        long_s = true if fold && (b === 's' || b === 'S')
        kelvin = true if fold && (b === 'k' || b === 'K')
        buf[n] = b
        n += 1
      end
      return nil if n == 0 # `` or `(?i)`: a match-all, which PCRE2 should answer
      Literal.new(buf[0, n], fold, long_s, kelvin)
    end

    # The longest literal every match of `pattern` holds, for `hit?`; NOT_LITERAL when there is
    # none of two bytes.
    private def self.needed_literal(pattern : String) : Literal
      best = required(pattern).flat_map(&.scan(/[[:ascii:]]+/).map(&.[0])).max_by?(&.bytesize)
      return NOT_LITERAL unless best && best.bytesize >= 2
      fold = LEADING_FLAGS.match(pattern).try(&.[1].includes?('i')) || false
      Literal.new(best.to_slice, fold, fold && best.matches?(/s/i), fold && best.matches?(/k/i))
    rescue
      NOT_LITERAL # a pattern that is not valid UTF-8: `match_bytes` answers for it
    end

    LEADING_FLAGS = /\A\(\?([imsUJ]*)(?:-[imsUJ]*)?\)/

    # The literals every match of `pattern` holds, whatever its flags: the runs of plain
    # characters at its top level. Empty when there is none, and for anything this does not read
    # with certainty, since a wrong answer here is a match nobody is told about. Groups, classes
    # and whatever a quantifier makes optional only ever end a run.
    # `spec/store/safe_regexp_spec.cr` holds it to PCRE2 over generated patterns.
    def self.required(pattern : String) : Array(String)
      return [] of String if {"\\Q", "\\E", "\\c"}.any? { |escape| pattern.includes?(escape) }
      RequiredRuns.new(pattern[(LEADING_FLAGS.match(pattern).try(&.end(0)) || 0)..].chars).read || [] of String
    end

    private class RequiredRuns
      # Escapes that stand for a class, an anchor or one control character. Any other letter or
      # digit after a backslash takes arguments, or is a backreference.
      SIMPLE_ESCAPES = "dDwWsSbBhHvVRAzZnrtfea"

      def initialize(@chars : Array(Char))
        @runs = [] of String
        @run = [] of Char
      end

      # nil for a pattern this cannot read, and for one with a `|` at its top level.
      def read : Array(String)?
        i = 0
        while c = @chars[i]?
          case c
          when '|', ')', '*', '+', '?' then return nil
          when '('                     then after = group_end(i, top: true)
          when '['                     then after = class_end(i)
          when '.', '^', '$'           then after = i + 1
          when '\\'
            escaped = @chars[i + 1]? || return nil
            unless escaped.ascii_alphanumeric?
              i = literal(escaped, i + 2)
              next
            end
            after = SIMPLE_ESCAPES.includes?(escaped) ? i + 2 : nil
          else
            i = literal(c, i + 1)
            next
          end
          return nil unless after
          cut
          i = quantifier_end(after)
        end
        cut
        @runs
      end

      private def cut : Nil
        @runs << @run.join unless @run.empty?
        @run.clear
      end

      # One plain character, `after` being where what follows it starts. Kept when nothing makes
      # it optional; any quantifier ends the run, since the character may repeat.
      private def literal(c : Char, after : Int32) : Int32
        stop = quantifier_end(after)
        @run << c if stop == after || @chars[after] == '+'
        cut if stop != after
        stop
      end

      # Past the quantifier at `i`, or `i` itself. Braces are read as widely as any PCRE2 does.
      private def quantifier_end(i : Int32) : Int32
        case @chars[i]?
        when '*', '+', '?' then stop = i + 1
        when '{'
          stop = i + 1
          while (c = @chars[stop]?) && (c.ascii_number? || c.in?(',', ' ', '\t'))
            stop += 1
          end
          return i unless @chars[stop]? == '}'
          stop += 1
        else return i
        end
        @chars[stop]?.in?('?', '+') ? stop + 1 : stop
      end

      # Past the class opened at `i`, or nil when it never closes.
      private def class_end(i : Int32) : Int32?
        i += 1
        i += 1 if @chars[i]? == '^'
        i += 1 if @chars[i]? == ']' # first in a class, it is a member
        while c = @chars[i]?
          case c
          when ']'  then return i + 1
          when '\\' then i += 2
          when '['  then i = posix_end(i)
          else           i += 1
          end
        end
        nil
      end

      # Past a `[:name:]` inside a class; a bare `[` is a member of it.
      private def posix_end(i : Int32) : Int32
        return i + 1 unless @chars[i + 1]? == ':'
        stop = i + 2
        while @chars[stop]?.try(&.ascii_letter?) || @chars[stop]? == '^'
          stop += 1
        end
        @chars[stop]? == ':' && @chars[stop + 1]? == ']' ? stop + 2 : i + 1
      end

      # Past the group opened at `i`. nil for a comment, a verb, extended syntax, and at the top
      # level a flag setting, which changes how the rest of the pattern reads.
      private def group_end(i : Int32, top : Bool = false) : Int32?
        return nil if @chars[i + 1]? == '*' || !options_read?(i, top)
        i += 1
        i += 1 if @chars[i]? == '?'
        while c = @chars[i]?
          case c
          when ')'  then return i + 1
          when '('  then i = group_end(i) || return nil
          when '['  then i = class_end(i) || return nil
          when '\\' then i += 2
          else           i += 1
          end
        end
        nil
      end

      private def options_read?(i : Int32, top : Bool) : Bool
        return true unless @chars[i + 1]? == '?'
        return false if @chars[i + 2]? == '#'
        stop = i + 2
        while (c = @chars[stop]?) && (c.ascii_letter? || c == '-' || c == '^')
          return false if c.in?('x', 'C') # a callout's string can hold a `)`
          stop += 1
        end
        stop == i + 2 || !(top && @chars[stop]? == ')')
      end
    end

    # `true` / `false`, or `nil` when this cannot answer and PCRE2 must.
    #
    # A HIT is always final: ASCII case folding is a strict subset of PCRE2's, so anything
    # this finds, `(?i)` finds too. A MISS is final unless the needle carries an `s` or a `k`
    # AND the haystack actually holds `ſ` / `K` — the two codepoints PCRE2 folds onto those
    # letters. That is tested as the full UTF-8 SEQUENCE, not the lead byte: 0xE2 leads every
    # codepoint from U+2000 to U+2FFF, so an em dash or a curly quote — never mind a
    # compressed body, where it appears with probability ~0.98 per KB — would have deferred
    # every `(?i)` needle containing a `k`, which is most of them. Case-SENSITIVE needles skip
    # all of this: byte equality is exactly what PCRE2 would do.
    #
    # Reads the haystack by pointer + true length, never through a `String`: that is the whole
    # point (no copy, no `scrub`), and it keeps the NUL-transparency the callback has promised
    # since it started reading `value_bytes` instead of `value_text`.
    def self.literal_match?(hay : Pointer(UInt8), len : Int32, lit : Literal) : Bool?
      m = lit.needle.size
      # `NOT_LITERAL` and nothing else carries an empty needle — `extract_literal` refuses a
      # match-all rather than producing one — and `nil` is what that sentinel MEANS: this
      # cannot answer, PCRE2 must. `FN` never asks (it checks the needle first), but this is a
      # public entry point and the sentinel is the value `Slot` carries for every non-literal
      # pattern, so answering it here is what keeps a zero-length needle out of the walk.
      return nil if m == 0
      # A needle longer than the haystack cannot match even under folding, so this needs no
      # deferral either: `ſ`/`K` make a MATCHED REGION longer than the needle, never shorter.
      return false if m > len
      hit = search?(hay, len, lit)
      return hit unless hit == false
      return false unless lit.long_s || lit.kelvin
      # Only now, and only for the miss, is the haystack worth a second look — and one pass
      # answers for both codepoints.
      contains_fold_escape?(hay, len, lit) ? nil : false
    end

    # Anchor search: every haystack position where the needle's LAST TWO bytes could sit, found
    # a block at a time, then the rest of the needle verified backwards from there.
    #
    # Anchoring on the END is the load-bearing half. The obvious forward scan is fast on real
    # traffic but quadratic on a body of one repeated byte — a needle whose PREFIX is that
    # byte measured 1.1ms per 64KB body against PCRE2's 0.22ms, and a captured body is the
    # ATTACKER's to shape. A required last code unit is the same trick that keeps PCRE2 fast
    # there.
    #
    # TWO bytes, because one is not selective: this walked `memchr` to every spelling of the
    # last byte, which is usually a letter the text is full of, and each stop cost more than the
    # bytes it skipped. A block test (`AsciiBytes.each_start`) costs the same whatever the text
    # holds: 45µs -> 3µs per 64KB HTML body for `body:password`.
    #
    # Verification is still not free of the quadratic case (a needle whose SUFFIX repeats a
    # byte the haystack is made of lands the anchor everywhere and compares the whole needle
    # at each), so the scan carries the same work budget and returns `nil` — hand the row to
    # PCRE2 — rather than grinding. Four passes over the haystack is far more than any
    # realistic needle spends, and it bounds the worst case at roughly 1.5x what PCRE2 alone
    # would have cost instead of 8x.
    #
    # A one-byte needle is all anchor and no verification: one `memchr` per spelling.
    private def self.search?(hay : Pointer(UInt8), len : Int32, lit : Literal) : Bool?
      needle = lit.needle
      m = needle.size
      fold = lit.fold
      z, fold_z = anchor_byte(needle[m - 1], fold)
      if m == 1
        return true if index_of(hay, len, 0, z) >= 0
        return fold_z != 0 && index_of(hay, len, 0, z & 0xDF_u8) >= 0
      end
      y, fold_y = anchor_byte(needle[m - 2], fold)
      anchor = UInt8.static_array(y, z)
      ends = Bytes.new(hay + (m - 2), len - (m - 2), read_only: true)
      budget = 4_i64 * len + 16
      AsciiBytes.each_start(ends, anchor.to_slice, 0, fold_y, fold_z) do |at|
        next unless (ends.unsafe_fetch(at) | fold_y) == y && (ends.unsafe_fetch(at &+ 1) | fold_z) == z
        j = m - 3 # the anchor already answered for the last two
        while j >= 0 && byte_eq?(hay[at &+ j], needle[j], fold)
          j -= 1
        end
        return true if j < 0
        budget -= m - j
        return nil if budget < 0
      end
      false
    end

    # A needle byte as the scan compares it: what a haystack byte must equal once the second is
    # OR-ed into it. For a folded ASCII letter that is its lowercase and 0x20, which only its two
    # spellings satisfy (see `byte_eq?`); for any other byte, itself and nothing.
    private def self.anchor_byte(b : UInt8, fold : Bool) : {UInt8, UInt8}
      fold && b.unsafe_chr.ascii_letter? ? {b | 0x20_u8, 0x20_u8} : {b, 0_u8}
    end

    # The first index >= `from` holding `want`, or -1. `memchr` over the raw pointer: the
    # haystack is SQLite's own buffer, and wrapping it in a `Slice` or a `String` to reach
    # `index` would be an allocation per row on the hottest path this file has.
    #
    # Total over its Int32 input rather than trusting the caller: a negative `from` would
    # otherwise read BEFORE the buffer, and `SizeT` (not `UInt64`) is what the binding takes,
    # so the length still narrows on a 32-bit target.
    private def self.index_of(hay : Pointer(UInt8), len : Int32, from : Int32,
                              want : UInt8) : Int32
      return -1 unless 0 <= from < len
      found = LibC.memchr(hay + from, want.to_i32, LibC::SizeT.new(len - from))
      found.null? ? -1 : (found.as(Pointer(UInt8)) - hay).to_i32
    end

    # Does the haystack hold a codepoint PCRE2 would fold onto a letter this needle carries?
    private def self.contains_fold_escape?(hay : Pointer(UInt8), len : Int32,
                                           lit : Literal) : Bool
      (lit.long_s && holds?(hay, len, LONG_S)) || (lit.kelvin && holds?(hay, len, KELVIN))
    end

    # By `memchr` on the lead byte, which plain ASCII never holds: walking the body a byte at a
    # time here took longer than the search whose miss it was confirming.
    private def self.holds?(hay : Pointer(UInt8), len : Int32, seq : Bytes) : Bool
      at = index_of(hay, len, 0, seq[0])
      while at >= 0
        return true if at + seq.size <= len && (hay + at).memcmp(seq.to_unsafe, seq.size) == 0
        at = index_of(hay, len, at + 1, seq[0])
      end
      false
    end

    # `want` is a needle byte, so the letter test is on IT: for a letter, `| 0x20` maps both
    # spellings onto the lowercase one, and the only bytes that land in `a`-`z` that way are
    # themselves letters — no non-letter can alias into a match.
    private def self.byte_eq?(got : UInt8, want : UInt8, fold : Bool) : Bool
      got == want || (fold && (got | 0x20_u8) == (want | 0x20_u8) && want.unsafe_chr.ascii_letter?)
    end

    # --- the PCRE2 path, for everything the literal search declined --------------
    #
    # PCRE2 is handed the SCRUBBED projection of the haystack — every invalid byte reads as
    # U+FFFD, exactly as `String#scrub` spells it — because Crystal compiles every Regex in
    # UTF mode and an invalid subject is an error, not a mismatch. How that projection is
    # built is nearly the whole cost of a `body~` scan over real captures, so:
    #
    #   · `Utf8.text` builds it: validity decided ONCE, by the `Unicode.valid?` DFA over
    #     SQLite's own buffer (it stops at the first bad byte of a binary body), then either one
    #     copy of a valid haystack or one exact-size scrub of an invalid one;
    #   · PCRE2 is then told not to validate again (NO_UTF_CHECK).
    #
    # The copy of a valid haystack stays because the public `Regex` API takes a String and
    # nothing else — handing SQLite's pointer to PCRE2 would mean reaching into `Regex`'s
    # private `@re`, for a copy that costs about what the match does.
    #
    # This replaced a sampler choosing between letting PCRE2 reject the subject (a Crystal
    # raise per binary body, then `String#scrub`) and scrubbing every row up front. Both
    # routes paid `String#scrub`, which decodes char by char into a doubling builder — 7.6 ms
    # and 8 MB for a 2 MB binary body — and scrub-first paid ~6.8 ms for every VALID 2 MB body
    # as well, walking it only to return it unchanged (bench/regex_scan_bench.cr).

    # :nodoc: — internal (called from FN, which needs an explicit receiver)
    def self.match_bytes(pattern : String, ptr : Pointer(UInt8), len : Int32) : Bool
      rx = compile(pattern)
      subject = len <= 0 ? "" : Utf8.text(Bytes.new(ptr, len, read_only: true))
      # Valid by construction (`Utf8.text`), so PCRE2's own check would be pure overhead.
      within_budget(pattern, subject.bytesize) do
        rx.matches_at_byte_index?(subject, 0, Regex::MatchOptions::NO_UTF_CHECK)
      end
    rescue
      # A pattern that will not compile, or a residual engine error: never a raise out of a C
      # callback, which would abort the whole query (see the module comment).
      false
    end

    # Everything the callback needs about one pattern, looked up by the raw SQLite bytes.
    #
    # The pattern arrives as those bytes on EVERY row, so `String.new` on it is an allocation
    # per row — 64MB of garbage for one 500k-row `header:` scan, every byte of it another copy
    # of the same eleven. Remembering it removes that; carrying its `Literal` along removes the
    # `@@literals` hash lookup (a `String` hash plus a compare, per row) that used to follow.
    #
    # A FEW slots and not one: both clauses of a `body:`/`header:` term bind the same value, so
    # one covered that shape, but a query with two `~` terms (or a regex Scope rule
    # AND-combined with a `~` term) alternates patterns as SQLite walks rows and a single slot
    # evicted the other on every call — allocating per row again, which is exactly what this
    # exists to stop. A `body:` term takes up to three, one per side and the needle as typed, so
    # sixteen holds every realistic query at once. The lookup compares sizes before bytes.
    record Slot, pattern : String, lit : Literal, need : Literal

    SLOT_MAX = 16
    @@slots = [] of Slot

    # :nodoc: — internal (called from FN, which needs an explicit receiver)
    def self.slot(ptr : Pointer(UInt8), len : Int32) : Slot
      @@slots.each do |s|
        p = s.pattern
        return s if p.bytesize == len && p.to_unsafe.memcmp(ptr, len) == 0
      end
      pattern = String.new(ptr, len)
      # Bounded for the reason `@@cache` is: a realistic scan uses a handful of patterns, so
      # this can never evict one mid-scan.
      @@slots.clear if @@slots.size >= SLOT_MAX
      lit = literal(pattern)
      fresh = Slot.new(pattern, lit || NOT_LITERAL, lit ? NOT_LITERAL : needed_literal(pattern))
      @@slots << fresh
      fresh
    end

    # Does the slot's pattern match `hay`? The literal search where the pattern is one, and where
    # it is a regex the literal it cannot match without: most rows of a `body~secret\d+` scan hold
    # no `secret`, and PCRE2 (with the copy and the scrub in front of it) then never sees them.
    def self.hit?(slot : Slot, hay : Bytes) : Bool
      whole = !slot.lit.needle.empty?
      lit = whole ? slot.lit : slot.need
      unless hay.empty? || lit.needle.empty?
        found = literal_match?(hay.to_unsafe, hay.size, lit)
        return false if found == false
        return true if found && whole
      end
      match_bytes(slot.pattern, hay.to_unsafe, hay.size)
    end

    # Closure-free proc (no captured locals) so it is valid as a C callback, matching
    # the driver's own FuncCallback signature: (context, argc, argv) ordered args.
    FN = ->(context : LibSQLite3::SQLite3Context, _argc : Int32, argv : LibSQLite3::SQLite3Value*) do
      args = Slice.new(argv, 2)
      slot = SafeRegexp.slot(LibSQLite3.value_text(args[0]), LibSQLite3.value_bytes(args[0]))
      # value_text first (forces the text representation + keeps the pointer valid),
      # then value_bytes for its true length — so an embedded NUL doesn't truncate.
      hay_ptr = LibSQLite3.value_text(args[1])
      hay_len = LibSQLite3.value_bytes(args[1])
      matched = SafeRegexp.hit?(slot, hay_ptr.null? ? Bytes.empty : Bytes.new(hay_ptr, hay_len, read_only: true))
      LibSQLite3.result_int(context, matched ? 1 : 0)
      nil
    end

    # Register the safe `regexp` on every connection of `db` (existing + future). The
    # driver has already registered its own `regexp` in Connection#initialize; calling
    # create_function with the same name+arity replaces it on that connection.
    # Standalone installer, for a handle that needs nothing else from a connection (specs,
    # one-off tools). `Store.open` does NOT call this: `setup_connection` ASSIGNS its block
    # rather than appending, so the Store folds this into its single
    # `Store.configure_connections` block instead of calling both and losing one.
    def self.install(db : DB::Database) : Nil
      db.setup_connection do |conn|
        next unless sqlite = conn.as?(SQLite3::Connection)
        install_fn(sqlite.to_unsafe)
        # The Scope match functions come with it: no caller wants a handle that can run a
        # regex scope rule but not a string or non-ASCII/brace host one, and `Scope#filter`
        # emits calls to these unconditionally — a handle without them fails the QUERY
        # ("no such function"), it does not merely match differently. Store.open installs
        # both through its own single setup block; this is the same set for the standalone
        # handles that don't come through it.
        ScopeMatch.install(sqlite.to_unsafe)
      end
    end

    # Re-register the byte-safe `regexp` on one connection's raw SQLite handle.
    def self.install_fn(db : LibSQLite3::SQLite3) : Nil
      LibSQLite3.create_function(db, "regexp", 2, 1, nil, FN, nil, nil)
    end
  end
end
