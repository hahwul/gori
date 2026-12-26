require "../tty_path"
require "../wordlist_catalog"
require "uri"
require "base64"
require "digest/md5"
require "digest/sha1"
require "digest/sha256"

module Gori::Fuzz
  # A pull-based, closeable cursor over one payload set. Custom (not Iterator(String))
  # so file-backed sets close their fd even when a Pitchfork run stops at the shortest
  # set before reaching EOF.
  abstract class SetIterator
    abstract def next_value : String? # nil = exhausted

    def close : Nil
    end
  end

  # A source of payload strings. Re-iterable AND lazy: `each` re-opens from the start
  # (Cluster-bomb inner loops re-iterate), `open_iterator` gives a fresh single-pass
  # cursor (Pitchfork lockstep), `size` is the count (nil = unknown / Int64 overflow).
  abstract class PayloadSource
    abstract def open_iterator : SetIterator
    abstract def size : Int64?

    def each(& : String ->) : Nil
      it = open_iterator
      begin
        while v = it.next_value
          yield v
        end
      ensure
        it.close
      end
    end
  end

  # Inline values (a comma list or a hand-typed set).
  class InlineList < PayloadSource
    getter values : Array(String)

    def initialize(@values : Array(String))
    end

    def size : Int64?
      @values.size.to_i64
    end

    def open_iterator : SetIterator
      ArrayIterator.new(@values)
    end

    private class ArrayIterator < SetIterator
      def initialize(@values : Array(String))
        @i = 0
      end

      def next_value : String?
        return nil if @i >= @values.size
        v = @values[@i]
        @i += 1
        v
      end
    end
  end

  # A wordlist file, read lazily line by line (never materialized). `size` counts
  # lines once and caches — which doubles as a pre-flight open check, so a missing /
  # unreadable file raises before any worker fiber spawns.
  #
  # That lazy shape opens the path TWICE per run (the count, then every cursor), which
  # only holds for a path whose every `open` starts a fresh read. A ONE-SHOT source —
  # a FIFO, a character device, `-w /dev/stdin` fed by a pipe — is drained by the count
  # and the send pass then reads an empty stream: the preflight promises `· N requests ·`
  # and ZERO payloads reach the wire, exit 0 (or, for a FIFO whose writer already left,
  # the second `open` blocks forever). Such a path is read ONCE into an `InlineList`
  # instead, and both `size` and every cursor are served from it — the same materializing
  # shape `Miner::Wordlist.load` already uses, which is why `mine -w /dev/stdin` works.
  #
  # `spec` is what the operator typed and `path` is what is read. They differ when `spec` is a
  # bare name that is not in the current directory but is a list in the global catalog
  # (`WordlistCatalog.resolve`, #1353): `-w common.txt` then reads `$GORI_HOME/wordlists/common.txt`
  # from any working directory. A spec with a `/` in it is a path and is read exactly as given.
  class WordlistFile < PayloadSource
    getter spec : String
    getter path : String

    def initialize(@spec : String)
      resolution = WordlistCatalog.resolve(@spec)
      @path = resolution.path
      @not_found_hint = WordlistCatalog.missing_hint(resolution)
      @count = nil.as(Int64?)
      @counted = false
      @cache = nil.as(InlineList?)
      @probed = false
    end

    def size : Int64?
      if c = cache
        return c.size
      end
      unless @counted
        ensure_readable
        n = 0_i64
        # Yields every 64Ki lines: counting a multi-GB list on the caller's fiber otherwise
        # froze the single-threaded process (the TUI and every proxied request) for seconds.
        File.each_line(@path) { Fiber.yield if (n += 1) % 65_536 == 0 }
        @count = n
        @counted = true
      end
      @count
    end

    def open_iterator : SetIterator
      if c = cache
        return c.open_iterator
      end
      ensure_readable
      LineIterator.new(@path)
    end

    # nil while the path re-opens independently — that one stays lazy, because counting a
    # multi-GB wordlist without materializing it is the whole point of the lazy design.
    private def cache : InlineList?
      return @cache if @probed
      ensure_readable
      unless reopenable?
        lines = [] of String
        File.each_line(@path, chomp: true) { |line| lines << line } # same fidelity as LineIterator
        @cache = InlineList.new(lines)
      end
      @probed = true
      @cache
    end

    # Two concurrent `open`s, and the second one must get its OWN file offset. A FIFO or a
    # character device is not a regular file at all; but macOS resolves `/dev/stdin` to
    # `/dev/fd/0`, which reports type File and DUPS fd 0 — both handles then share one
    # offset, so even under a `< wordlist.txt` redirect the count leaves it at EOF and the
    # send pass reads nothing. `pos` is a plain seek — it consumes no bytes — but on the
    # shared-offset case the nudge IS the read cursor, so put it back before returning.
    private def reopenable? : Bool
      return false unless File.info(@path).type.file?
      File.open(@path) do |a|
        File.open(@path) do |b|
          at = a.pos
          a.pos = at + 1
          shared = b.pos != at
          a.pos = at if shared
          return !shared
        end
      end
      false
    rescue IO::Error
      false
    end

    # Turn a missing / directory / unreadable wordlist path into a clean Gori::Error
    # (surfaced by the caller as "gori run fuzz: wordlist …") instead of leaking a raw
    # `File::NotFoundError: Error opening file with mode 'r'` backtrace out of the
    # File.each_line / File.open below.
    private def ensure_readable : Nil
      unless File.exists?(@path)
        hint = @not_found_hint
        raise Gori::Error.new("wordlist not found: #{@path}#{hint ? " (#{hint})" : ""}")
      end
      raise Gori::Error.new("wordlist is a directory, not a file: #{@path}") if File.directory?(@path)
      raise Gori::Error.new("wordlist not readable: #{@path}") unless File::Info.readable?(@path)
      # A terminal is a character device that never ends: the count pass below would block on
      # it forever, and every byte typed would be echoed into the scrollback first (#1034).
      if Gori::TtyPath.terminal?(@path)
        raise Gori::Error.new("wordlist is a terminal, not a file: #{@path} — pipe the list in " \
                              "(`generator | gori run fuzz … -w /dev/stdin`) or name a real path")
      end
      # Any other character device (/dev/zero, /dev/urandom) has no newline to end a line on,
      # so the count pass grew one line until the process ran out of memory. A pipe still works.
      if File.info?(@path).try(&.type.character_device?)
        raise Gori::Error.new("wordlist is a device, not a file: #{@path}")
      end
    end

    private class LineIterator < SetIterator
      def initialize(path : String)
        @file = File.open(path)
      end

      def next_value : String?
        if line = @file.gets(chomp: true)
          line
        else
          close
          nil
        end
      end

      def close : Nil
        @file.close unless @file.closed?
      end
    end
  end

  # Generated numbers: from..to by step, decimal or hex, optionally zero-padded.
  class NumberRange < PayloadSource
    getter from : Int64
    getter to : Int64
    getter step : Int64

    def initialize(@from : Int64, @to : Int64, @step : Int64 = 1_i64,
                   @base : Symbol = :dec, @pad : Int32 = 0)
      @step = 1_i64 if @step == 0
    end

    def size : Int64?
      return 0_i64 if (@step > 0 && @from > @to) || (@step < 0 && @from < @to)
      count = ((@to - @from) // @step).abs
      count == Int64::MAX ? nil : count + 1 # +1 would overflow → unknown
    rescue OverflowError
      nil
    end

    def open_iterator : SetIterator
      NumberIterator.new(@from, @to, @step, @base, @pad)
    end

    private class NumberIterator < SetIterator
      @done = false

      def initialize(@cur : Int64, @to : Int64, @step : Int64, @base : Symbol, @pad : Int32)
      end

      def next_value : String?
        return nil if @done
        return nil if (@step > 0 && @cur > @to) || (@step < 0 && @cur < @to)
        v = format(@cur)
        # A range ending at Int64::MAX/MIN would overflow on `@cur + @step` and abort the
        # run. Use a wrapping add and detect the wrap (sum moved the wrong way) → stop.
        nxt = @cur &+ @step
        if (@step > 0 && nxt < @cur) || (@step < 0 && nxt > @cur)
          @done = true
        else
          @cur = nxt
        end
        v
      end

      private def format(n : Int64) : String
        s = @base == :hex ? n.to_s(16) : n.to_s
        @pad > 0 ? s.rjust(@pad, '0') : s
      end
    end
  end

  # N empty payloads — Burp's "null payloads", to measure a position's baseline
  # effect (e.g. how the app responds when a parameter is blanked N times).
  class NullPayloads < PayloadSource
    def initialize(@count : Int32)
    end

    def size : Int64?
      @count.to_i64
    end

    def open_iterator : SetIterator
      NullIterator.new(@count)
    end

    private class NullIterator < SetIterator
      def initialize(@remaining : Int32)
      end

      def next_value : String?
        return nil if @remaining <= 0
        @remaining -= 1
        ""
      end
    end
  end

  # Brute-force: every string of length min..max over a charset (odometer). `size`
  # saturates to nil on Int64 overflow so the run is gated by a cap.
  class BruteForce < PayloadSource
    getter min : Int32
    getter max : Int32

    def charset : String
      @chars.join
    end

    # The longest payload length any surface accepts. A real length, not Int32::MAX:
    # `BruteIterator` allocates an odometer of `min` slots up front, so `ab:2000000000` was
    # an 8.6 GB `Array.new` before a byte was sent — and the request budget caps how MANY
    # payloads go out, never how long one is. 4096 leaves the one legitimate long shape (a
    # single-character charset used as padding) intact.
    MAX_LEN = 4096

    # Lengths are clamped to MAX_LEN here, so no surface can reach the allocation (the TUI
    # Fuzzer's brute row went straight through); the CLI refuses past it with a message first.
    def initialize(charset : String, min : Int32, max : Int32)
      @chars = charset.chars
      @min = min.clamp(1, MAX_LEN).as(Int32)
      @max = max.clamp(@min, MAX_LEN).as(Int32)
    end

    def size : Int64?
      base = @chars.size.to_i64
      return 0_i64 if base == 0
      # A one-symbol charset is one string per length, and it has to be answered in closed
      # form: with `base == 1` the overflow guard below reads `pw > Int64::MAX // 1`, which
      # can never fire, so the inner loop runs its full `len` iterations and the walk costs
      # ~max²/2 — pure integer arithmetic with no yield point, which on the single-threaded
      # scheduler froze the whole process (an MCP `brute a:1-100000000` takes weeks, and the
      # server's ping/cancel reader fiber never runs again). P6: counting must not stall.
      return (@max.to_i64 - @min.to_i64 + 1) if base == 1
      total = 0_i64
      (@min..@max).each do |len|
        pw = 1_i64
        len.times do
          return nil if pw > Int64::MAX // base
          pw *= base
        end
        return nil if total > Int64::MAX - pw
        total += pw
      end
      total
    end

    def open_iterator : SetIterator
      BruteIterator.new(@chars, @min, @max)
    end

    private class BruteIterator < SetIterator
      @idx : Array(Int32)
      @len : Int32

      def initialize(@chars : Array(Char), @min : Int32, @max : Int32)
        @len = @min
        @idx = Array.new(@min, 0)
        @exhausted = @chars.empty?
      end

      def next_value : String?
        return nil if @exhausted
        s = String.build { |io| @idx.each { |k| io << @chars[k] } }
        advance
        s
      end

      private def advance : Nil
        i = @len - 1
        while i >= 0
          @idx[i] += 1
          return if @idx[i] < @chars.size
          @idx[i] = 0
          i -= 1
        end
        @len += 1
        if @len > @max
          @exhausted = true
        else
          @idx = Array.new(@len, 0)
        end
      end
    end
  end

  # ── Processing pipeline (1:1 per payload, so set size is preserved) ──────────────

  # This catalog is CLOSED, and an `exec:` processor is deliberately NOT in it (#818/#846). A
  # run-wide external-command hook belongs on the per-position `§value¦exec:./sign.sh§` chain,
  # not here, and the seam is the reason:
  #
  #   * A `Processor` is a pure `String -> String` with NO failure channel — `apply` must
  #     return a String. An `exec:` step fails (a spawn that ENOENTs, a non-zero exit, a
  #     timeout), and the only two things a Processor could do with a failure are RAISE (which
  #     would take the whole run down over one broken command, deep inside the payload iterator)
  #     or pass the input through UNCHANGED — and a payload silently sent un-transformed under a
  #     clean-looking row is exactly the "absence of a finding reads as clean" corruption every
  #     other seam refuses. The `¦chain` path already has the honest channel: `Decoder.run`
  #     never raises, `Template#apply_chains_reported` names the per-row reason, and it lands in
  #     `Job#chain_error` / the run's error tally instead of `0 errors`.
  #   * A `Processor` runs deep in `ProcessedIterator` with no registry, no `Settings.hook_timeout_secs`
  #     budget and no argv validation. The `¦chain` path is refused at `Plan.build`
  #     (`refuse_unrunnable_chains`) when the argv cannot tokenize, is run with the shared
  #     no-shell `ProcessHook`, and is WITHHELD on a display replay (`run_hooks: false`) so a
  #     result row redrawn does not re-fork the command. None of that machinery exists at this
  #     layer, and duplicating it into a pure-transform catalog would be a second, weaker copy.
  #
  # The cost of the marker route is that a template with N positions needs the `¦exec:` on each
  # marker rather than one `--encode exec` for the whole run — accepted, because that is the
  # granularity at which the operator opts a position into forking a command, and the exec
  # safety model is worth more than saving the repetition. See `docs/content/guide/scripting.md`.
  abstract struct Processor
    abstract def apply(s : String) : String
  end

  struct Prefix < Processor
    getter text : String

    def initialize(@text : String)
    end

    def apply(s : String) : String
      "#{@text}#{s}"
    end
  end

  struct Suffix < Processor
    getter text : String

    def initialize(@text : String)
    end

    def apply(s : String) : String
      "#{s}#{@text}"
    end
  end

  struct RegexReplace < Processor
    getter pattern : Regex
    getter replacement : String
    @pattern : Regex

    # Wordlist lines are byte-exact, so a latin-1 line reaches PCRE2 as is; without
    # MATCH_INVALID_UTF its gsub raised and ended the whole sweep at that line. With it the
    # invalid bytes are simply never matched and pass through verbatim (P7).
    def initialize(pattern : Regex, @replacement : String)
      @pattern = Regex.new(pattern.source, pattern.options | Regex::CompileOptions::MATCH_INVALID_UTF)
    end

    def apply(s : String) : String
      s.gsub(@pattern, @replacement)
    end
  end

  # :url (percent-encode reserved chars), :url_all (percent-encode every byte),
  # :base64, :hex.
  struct Encode < Processor
    getter kind : Symbol

    def initialize(@kind : Symbol)
    end

    def apply(s : String) : String
      case @kind
      when :url     then url(s)
      when :url_all then String.build { |io| s.to_slice.each { |b| io << '%' << b.to_s(16).rjust(2, '0').upcase } }
      when :base64  then Base64.strict_encode(s)
      when :hex     then s.to_slice.hexstring
      else               s
      end
    end

    # `URI.encode_www_form(s, space_to_plus: false)`, minus the allocation when the answer is
    # `s`. That call copies EVERY payload through a `String.build` even when it has nothing to
    # escape, and since `--auto` (`Fuzz::AutoEncode`) made this the default for every
    # query/form position, that is one throwaway String per request of every sweep — and most
    # of a wordlist is `admin` / `config` / `v2`, which encode to themselves.
    #
    # The predicate is `URI.unreserved?`, the SAME one `encode_www_form` passes down to
    # `URI.encode`: with `space_to_plus: false` a byte is copied verbatim there iff
    # `char.ascii? && URI.unreserved?(byte)`, and an unreserved byte is ASCII by construction.
    # So an all-unreserved payload is byte-for-byte `s`, and anything else takes the same
    # stdlib path it always did.
    private def url(s : String) : String
      s.to_slice.all? { |b| URI.unreserved?(b) } ? s : URI.encode_www_form(s, space_to_plus: false)
    end
  end

  struct Case < Processor
    getter kind : Symbol

    def initialize(@kind : Symbol) # :upper | :lower
    end

    def apply(s : String) : String
      return @kind == :upper ? s.upcase : s.downcase if s.valid_encoding?
      # `String#upcase` writes U+FFFD for each byte that is not UTF-8, and those are the payload.
      String.build(s.bytesize) do |io|
        reader = Char::Reader.new(s)
        while reader.has_next?
          c = reader.current_char
          if reader.error
            io.write(s.to_slice[reader.pos, reader.current_char_width])
          else
            @kind == :upper ? c.upcase(io) : c.downcase(io)
          end
          reader.next_char
        end
      end
    end
  end

  struct Hasher < Processor
    getter algo : Symbol

    def initialize(@algo : Symbol) # :md5 | :sha1 | :sha256
    end

    def apply(s : String) : String
      case @algo
      when :md5    then Digest::MD5.hexdigest(s)
      when :sha1   then Digest::SHA1.hexdigest(s)
      when :sha256 then Digest::SHA256.hexdigest(s)
      else              s
      end
    end
  end

  # A payload source plus an ordered processing pipeline.
  class PayloadSet
    getter source : PayloadSource
    getter pipeline : Array(Processor)

    def initialize(@source : PayloadSource, @pipeline : Array(Processor) = [] of Processor)
    end

    def size : Int64?
      @source.size
    end

    def each(& : String ->) : Nil
      @source.each { |raw| yield apply(raw) }
    end

    def open_iterator : SetIterator
      ProcessedIterator.new(@source.open_iterator, @pipeline)
    end

    # One value through the pipeline, as the sweep draws it (a calibration nonce takes it too).
    def apply(raw : String) : String
      @pipeline.reduce(raw) { |acc, p| p.apply(acc) }
    end

    private class ProcessedIterator < SetIterator
      def initialize(@inner : SetIterator, @pipeline : Array(Processor))
      end

      def next_value : String?
        v = @inner.next_value
        return nil if v.nil?
        @pipeline.reduce(v) { |acc, p| p.apply(acc) }
      end

      def close : Nil
        @inner.close
      end
    end
  end
end
