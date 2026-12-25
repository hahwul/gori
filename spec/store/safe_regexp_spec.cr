require "../spec_helper"

# `SafeRegexp` answers a literal pattern with a byte search instead of PCRE2 (see the
# file for why — it is 10x, and QL compiles every `header:` and index-free `body:` to
# one). These examples pin the thing that makes that safe: the fast path must never be a
# SECOND definition of what matches. Every one of them asserts the answer the PCRE2 path
# gives, so a divergence fails here rather than silently narrowing a search.
private def old_answer(pattern : String, hay : Bytes) : Bool
  # What the callback did before the fast path existed: scrub, then PCRE2.
  Regex.new(pattern).matches?(String.new(hay).scrub)
rescue
  false
end

private def fast_answer(pattern : String, hay : Bytes) : Bool?
  lit = Gori::SafeRegexp.literal(pattern)
  return nil unless lit
  Gori::SafeRegexp.literal_match?(hay.to_unsafe, hay.size, lit)
end

private def agree(pattern : String, hay : String | Bytes) : Nil
  bytes = hay.is_a?(String) ? hay.to_slice : hay
  got = fast_answer(pattern, bytes)
  return if got.nil? # deliberately deferred to PCRE2 — that IS the agreement
  got.should eq(old_answer(pattern, bytes))
end

describe Gori::SafeRegexp do
  describe "the assumption the whole fast path rests on" do
    it "finds exactly two non-ASCII codepoints that (?i) folds onto an ASCII letter" do
      # FOLD_ESCAPES is a property of the LINKED PCRE2's caseless tables, not of gori, and
      # Unicode has added caseless sets before. If a future PCRE2 folds a third codepoint onto
      # an ASCII letter, `literal_match?` would answer a confident `false` for a row PCRE2
      # matches — the silent narrow this module exists to prevent — with nothing to catch it.
      # So re-run the enumeration the constant's comment describes, rather than trusting it.
      any_letter = Regex.new("^(?i)[a-z]$")
      folded = [] of Int32
      (0x80..0x10FFFF).each do |cp|
        next if 0xD800 <= cp <= 0xDFFF # lone surrogates are not scalar values
        folded << cp if any_letter.matches?(cp.unsafe_chr.to_s)
      end
      folded.should eq([0x017F, 0x212A])
      # …and that they are spelled the way the search looks for them.
      0x017F.unsafe_chr.to_s.to_slice.should eq(Gori::SafeRegexp::LONG_S)
      0x212A.unsafe_chr.to_s.to_slice.should eq(Gori::SafeRegexp::KELVIN)
    end
  end

  describe "literal extraction" do
    it "takes the shapes QL compiles `:` and a literal `~` into" do
      # `header:`/`body:` (>=3 chars) => `(?i)<Regex.escape(needle)>`; `body~admin` is bare.
      Gori::SafeRegexp.literal("(?i)#{Regex.escape("Set-Cookie")}").should_not be_nil
      Gori::SafeRegexp.literal("admin").should_not be_nil
      Gori::SafeRegexp.literal(Regex.escape("/api/v1?x=1")).should_not be_nil
    end

    it "declines anything that is not a plain ASCII literal" do
      # A metacharacter, a class escape, and a backslash with nothing behind it: all real
      # regexes (or errors), and PCRE2 owns every one of them.
      Gori::SafeRegexp.literal("secret[a-z]+").should be_nil
      Gori::SafeRegexp.literal("secret\\d").should be_nil
      Gori::SafeRegexp.literal("a|b").should be_nil
      Gori::SafeRegexp.literal("^host").should be_nil
      Gori::SafeRegexp.literal("trailing\\").should be_nil
      # Non-ASCII: `(?i)` over these is Unicode's fold table, not `| 0x20`.
      Gori::SafeRegexp.literal("(?i)café").should be_nil
      Gori::SafeRegexp.literal("(?i)漢字").should be_nil
      # Empty (and `(?i)` alone) is a match-all; PCRE2 should say so, not a byte search.
      Gori::SafeRegexp.literal("").should be_nil
      Gori::SafeRegexp.literal("(?i)").should be_nil
    end
  end

  describe "agreement with the PCRE2 path" do
    it "matches case-sensitively when the pattern carries no (?i)" do
      agree("SeCrEt", "a SeCrEt token")
      agree("SeCrEt", "a secret token")
      agree("secret", "a SeCrEt token")
      fast_answer("SeCrEt", "a SeCrEt token".to_slice).should be_true
      fast_answer("SeCrEt", "a secret token".to_slice).should be_false
    end

    it "folds ASCII case behind (?i)" do
      %w[secret SECRET SeCrEt].each { |hay| agree("(?i)secret", "x #{hay} y") }
      fast_answer("(?i)secret", "a SECRET token".to_slice).should be_true
      fast_answer("(?i)secret", "a sekret token".to_slice).should be_false
    end

    it "reads past a NUL and over invalid UTF-8, like the byte-length haystack promises" do
      # The `body~ABC` case ql_spec pins end-to-end, at the callback's own level.
      hay = Bytes[0xFF, 0xFE, 0x00, 0x41, 0x42, 0x43]
      fast_answer("ABC", hay).should be_true
      agree("ABC", hay)
      agree("(?i)abc", hay)
    end

    it "defers to PCRE2 for the two codepoints (?i) folds onto an ASCII letter" do
      # U+017F 'ſ' folds to `s` and U+212A 'K' to `k` — the ENTIRE set (enumerated over the
      # codepoint space, see FOLD_ESCAPES). An ASCII byte fold cannot see them, so a MISS on
      # a needle carrying s/k is handed back as nil whenever the haystack could hold one,
      # and PCRE2 gives the real answer.
      fast_answer("(?i)sql", "a \u{017F}ql injection".to_slice).should be_nil
      fast_answer("(?i)kelvin", "a \u{212A}elvin reading".to_slice).should be_nil
      # A HIT never needs the deferral: ASCII folding is a subset of PCRE2's.
      fast_answer("(?i)sql", "a SQL injection".to_slice).should be_true
      # Nor does a miss with no lead byte in sight, or a needle without s/k.
      fast_answer("(?i)sql", "nothing here".to_slice).should be_false
      fast_answer("(?i)admin", "a \u{017F}ql injection".to_slice).should be_false
      # Case-SENSITIVE needles never fold at all, so `ſ` is irrelevant to them.
      fast_answer("sql", "a \u{017F}ql injection".to_slice).should be_false
    end

    it "finds a match whichever spelling the anchor byte wears" do
      # The scan anchors on the needle's LAST two bytes. Under `(?i)` a letter there has TWO
      # spellings, and a candidate that is rejected must not hide the match behind it, so drive a
      # haystack that alternates the spellings around a rejected candidate.
      hay = "xA xa yA ya xA".to_slice
      fast_answer("(?i)ya", hay).should be_true
      fast_answer("(?i)yA", hay).should be_true
      agree("(?i)ya", hay)
      # Only the upper spelling is present, and only behind the wrong lead byte.
      fast_answer("(?i)za", hay).should be_false
      # Case-SENSITIVE: it must not pick up the other spelling.
      fast_answer("xA", hay).should be_true
      fast_answer("zA", hay).should be_false
      fast_answer("Xa", hay).should be_false
    end

    # The scan tests 32 positions at a time and the rest one by one, so a match has to be found
    # on either side of a block's edge, and near misses in both must not be taken for one.
    it "agrees with PCRE2 wherever a match sits in and past a block" do
      rng = Random.new(2322)
      alphabet = "aAbB@`{z\r\0".to_slice
      5_000.times do
        hay = Bytes.new(rng.rand(0..100)) { alphabet[rng.rand(alphabet.size)] }
        needle = String.new(Bytes.new(rng.rand(1..4)) { alphabet[rng.rand(alphabet.size)] })
        next if needle.includes?('\0') || needle.includes?('\r') # PCRE2 escapes, not literals here
        [Regex.escape(needle), "(?i)#{Regex.escape(needle)}"].each do |pattern|
          got = fast_answer(pattern, hay)
          got.should eq(old_answer(pattern, hay)), "#{pattern.inspect} in #{hay.inspect}" unless got.nil?
        end
      end
    end

    it "answers a one-byte needle, which is all anchor and no verification" do
      agree("(?i)z", "the LAST byte is Z")
      fast_answer("(?i)z", "the LAST byte is Z".to_slice).should be_true
      fast_answer("z", "the LAST byte is Z".to_slice).should be_false
      fast_answer("Z", "the LAST byte is Z".to_slice).should be_true
      fast_answer("q", "the LAST byte is Z".to_slice).should be_false
      # A non-letter needle folds to itself.
      fast_answer("(?i)/", "/api/v1".to_slice).should be_true
      fast_answer("(?i)-", "/api/v1".to_slice).should be_false
    end

    it "hands the not-a-literal sentinel straight back to PCRE2" do
      # `NOT_LITERAL` is what `Slot` carries for every pattern PCRE2 owns, and its needle is
      # EMPTY. Nothing in the callback asks `literal_match?` about it — `FN` checks the needle
      # first — but this is a public entry point, and a zero-length needle in the anchor walk
      # would start its cursor one byte BEFORE the haystack.
      hay = "abc".to_slice
      Gori::SafeRegexp.literal_match?(hay.to_unsafe, hay.size, Gori::SafeRegexp::NOT_LITERAL)
        .should be_nil
    end

    it "matches at the very start and when the needle IS the haystack" do
      # An off-by-one in the anchor loses a match that begins at 0.
      fast_answer("abc", "abc".to_slice).should be_true
      fast_answer("(?i)ABC", "abc".to_slice).should be_true
      fast_answer("abc", "abcd".to_slice).should be_true
      fast_answer("bcd", "abcd".to_slice).should be_true
      # One byte longer than the haystack is refused before the walk.
      fast_answer("abcde", "abcd".to_slice).should be_false
    end

    it "hands a haystack that outruns the work budget back to PCRE2" do
      # The anchor walk narrows the quadratic case but does not remove it: a needle whose
      # SUFFIX is the haystack's one repeated byte lands the anchor at every position and
      # compares the whole needle at each. The budget catches that and defers rather than grinding —
      # a captured body is the attacker's to shape, so this is a bound, not a nicety.
      repeated = Bytes.new(70_000, 'a'.ord.to_u8)
      fast_answer("b" + "a" * 64, repeated).should be_nil
      # The mirror shape (the repeated byte is the needle's PREFIX) is exactly what testing
      # the LAST position first fixes, so it stays inside the budget and answers.
      fast_answer("a" * 64 + "b", repeated).should be_false
      # And an ordinary needle over the same body never comes close to the budget.
      fast_answer("absentneedle", repeated).should be_false
      fast_answer("a" * 64, repeated).should be_true
    end
  end

  describe "the per-pattern slots the callback looks patterns up in" do
    it "answers a query carrying two different patterns as if each ran alone" do
      # SQLite alternates the two patterns as it walks rows, and the callback remembers a FEW
      # (`SLOT_MAX`) rather than one precisely so neither evicts the other. A single slot still
      # gave the right answer — it just allocated a fresh `String` per row — so what this pins
      # is that holding several has not started crossing them: each clause must select exactly
      # the rows it would have on its own, and the AND of the two exactly their intersection.
      with_store do |store|
        row = ->(target : String, header : String, body : String) do
          store.insert_flow(Gori::Store::CapturedRequest.new(
            created_at: 1_i64, scheme: "http", host: "h.test", port: 80,
            method: "POST", target: target, http_version: "HTTP/1.1",
            head: "POST #{target} HTTP/1.1\r\nHost: h.test\r\nX-Mark: #{header}\r\n\r\n".to_slice,
            body: body.to_slice, source: Gori::FlowSource::Kind::Proxy))
        end
        both = row.call("/both", "alpha", "needleone")
        head_only = row.call("/head", "alpha", "nothing")
        body_only = row.call("/body", "beta", "needleone")
        row.call("/neither", "beta", "nothing")

        ids = ->(q : String) { store.search(Gori::QL.parse(q), 50, raise_on_error: true).map(&.id).sort! }
        ids.call("body~needleone").should eq([both, body_only].sort)
        ids.call("header~alpha").should eq([both, head_only].sort)
        ids.call("body~needleone header~alpha").should eq([both])
        # …and running them the other way round, which is the order that evicted before.
        ids.call("header~alpha body~needleone").should eq([both])
        ids.call("body~needleone").should eq([both, body_only].sort)
      end
    end
  end

  describe "the PCRE2 path the literal search hands back to" do
    # Everything above is about patterns the byte search ANSWERS. These drive the other
    # branch — a real regex over a haystack PCRE2 rejects — through the actual SQLite
    # callback, which nothing else in the suite does: the literal specs never reach the
    # rescue chain, and every failure mode of that chain is a silent `false`.
    it "matches a non-literal pattern over an invalid-UTF-8 body, past a NUL" do
      with_store do |store|
        binary = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "http", host: "bin.test", port: 80,
          method: "POST", target: "/", http_version: "HTTP/1.1",
          head: "POST / HTTP/1.1\r\nHost: bin.test\r\n\r\n".to_slice,
          # invalid UTF-8, then a NUL, then the text a regex has to still reach
          body: Bytes[0xFF, 0xFE, 0x00, 0x41, 0x42, 0x43, 0x31, 0x32],
          source: Gori::FlowSource::Kind::Proxy))
        text = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 2_i64, scheme: "http", host: "txt.test", port: 80,
          method: "POST", target: "/", http_version: "HTTP/1.1",
          head: "POST / HTTP/1.1\r\nHost: txt.test\r\n\r\n".to_slice,
          body: "plain ABC99 body".to_slice, source: Gori::FlowSource::Kind::Proxy))
        ids = ->(q : String) { store.search(Gori::QL.parse(q), 50, raise_on_error: true).map(&.id).sort! }
        # `\\d` makes these regexes, so `extract_literal` declines and PCRE2 answers.
        ids.call("body~ABC\\d+").should eq([binary, text].sort)
        ids.call("body~ABC9\\d").should eq([text])
        ids.call("body~ZZZ\\d").should be_empty
        # A pattern that cannot compile is a never-match, not a raise out of the callback.
        ids.call("body~[").should be_empty
      end
    end

    it "answers a mixed corpus exactly as scrub-then-match does" do
      # The callback decides validity once and hands PCRE2 either the bytes or their scrubbed
      # projection, never validating twice. Whatever route a row takes, the answer must be the
      # one `String#scrub` + `Regex#matches?` gives — including for a pattern that can only
      # match the U+FFFD a scrub writes, and for truncated sequences at the very end.
      with_store do |store|
        bodies = [
          "plain ABC12 text".to_slice,
          Bytes[0xFF, 0xFE, 0x00, 0x41, 0x42, 0x43, 0x37],
          Bytes[0x41, 0x42, 0x43, 0x39, 0xE2, 0x82],       # valid prefix, cut-off sequence
          "caf\u{00e9} ABC\u{1F600}5".to_slice,            # valid multi-byte
          Bytes[0xED, 0xA0, 0x80, 0x41, 0x42, 0x43, 0x30], # a surrogate: invalid, 3 x U+FFFD
          Bytes[0xC0, 0xAF, 0x78],                         # overlong
        ]
        ids = bodies.map_with_index do |body, i|
          store.insert_flow(Gori::Store::CapturedRequest.new(
            created_at: i.to_i64 + 1, scheme: "http", host: "h.test", port: 80,
            method: "POST", target: "/#{i}", http_version: "HTTP/1.1",
            head: "POST /#{i} HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice,
            body: body, source: Gori::FlowSource::Kind::Proxy))
        end
        ["ABC\\d+", "\\x{FFFD}{3}A", "^\\x{FFFD}\\x{FFFD}x$", "caf.\\s", "\\d$", "[^\\x00-\\x7F]"].each do |re|
          want = bodies.each_with_index.select { |(b, _)| old_answer(re, b) }.map { |(_, i)| ids[i] }.to_a.sort!
          got = store.search(Gori::QL.parse("req.body~#{re}"), 50, raise_on_error: true).map(&.id).sort!
          got.should eq(want), re
        end
      end
    end
  end

  describe "through the query, where the answer has to hold end to end" do
    it "keeps `(?i)` finding ſ and K that no ASCII fold could" do
      with_store do |store|
        body = ->(text : String) do
          Gori::Store::CapturedRequest.new(
            created_at: 1_i64, scheme: "http", host: "h.test", port: 80,
            method: "POST", target: "/", http_version: "HTTP/1.1",
            head: "POST / HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice,
            body: text.to_slice, source: Gori::FlowSource::Kind::Proxy)
        end
        long_s = store.insert_flow(body.call("a \u{017F}ql injection"))
        plain = store.insert_flow(body.call("a sql injection"))
        upper = store.insert_flow(body.call("A SQL INJECTION"))
        kelvin = store.insert_flow(body.call("5 \u{212A} units"))

        ids = ->(query : String) { store.search(Gori::QL.parse(query), 50, raise_on_error: true).map(&.id).sort! }
        # `body:` is `body~` with an escaped needle, the fast path's biggest caller, and it must
        # still reach the ſ row, before the index has seen it and after.
        2.times do
          ids.call("body:sql").should eq([long_s, plain, upper].sort)
          ids.call("body:units").should eq([kelvin])
          ids.call("body~(?i)sql").should eq([long_s, plain, upper].sort)
          # `~` is case-sensitive, so these two split the rows byte-exactly.
          ids.call("body~sql").should eq([plain])
          ids.call("body~SQL").should eq([upper])
          # A shorter needle never matches fewer rows than a longer one.
          ids.call("body:s").should contain(long_s)
          ids.call("body:sq").should eq(ids.call("body:sql"))
          store.index_pending!
        end
      end
    end
  end
end

# The match budget (`SafeRegexp.budgeted` + `within_budget`). PCRE2's match_limit resets at every
# start position, so without it one operator-authored pattern over a peer-shaped body could hold
# the single scheduler thread for seconds per call.
private def budgeted_run(pattern : String, subject : String, &)
  Gori::SafeRegexp.within_budget(pattern, subject.bytesize) { yield }
end

describe "Gori::SafeRegexp.budgeted" do
  # Nested alternation under a failing lookahead: every start position backtracks ~2^n times
  # and none of them reaches PCRE2's per-start limit, so unbudgeted this runs for minutes.
  slow = "(?:(?:[\\s\\S]|[\\s\\S]){20}(?!))?[\\x01-\\x02]"
  subject = ("X-A: " + "a" * 60 + "\r\n") * 1100

  it "stops a pathological scan near its budget and reports it as a regex error" do
    rx = Gori::SafeRegexp.budgeted(slow)
    t = Time.instant
    expect_raises(Regex::Error) { budgeted_run(slow, subject) { rx.matches?(subject) } }
    (Time.instant - t).should be < 1.second
  end

  it "bounds a whole gsub, not each of the calls it makes" do
    p = "(?:(?:[\\s\\S]|[\\s\\S]){22}(?!))?[\\s\\S]"
    rx = Gori::SafeRegexp.budgeted(p)
    t = Time.instant
    expect_raises(Regex::Error) { budgeted_run(p, subject) { subject.gsub(rx, "x") } }
    (Time.instant - t).should be < 1.second
  end

  it "answers like the bare pattern on ordinary input" do
    body = String.build { |io| 200.times { |i| io << "{\"id\":#{i},\"email\":\"u#{i}@ex.com\"}\n" } }
    ["email\":\"([^\"]+)\"", "(?i)ID\":(\\d+)", "a|u1", "^\\{", "(\\d)\\1",
     "(?x) u 1 \\d # trailing comment", ".*com\"\\}$", "zzz", ""].each do |p|
      bare = Regex.new(p)
      rx = Gori::SafeRegexp.budgeted(p)
      budgeted_run(p, body) { rx.match(body) }.try(&.to_a).should eq(bare.match(body).try(&.to_a))
      budgeted_run(p, body) { body.gsub(rx, "_") }.should eq(body.gsub(bare, "_"))
    end
  end

  # The review's repro of the scan-inferring design, where a later scan of the same string
  # inherited a deadline that had just expired. Each armed call has its own now.
  it "gives every armed call its own deadline, however soon after the last one" do
    text = "a tok=1 b tok=2 c tok=3 d"
    first = Gori::SafeRegexp.budgeted("a")
    budgeted_run("a", text) { first.matches?(text) }.should be_true
    sleep Gori::SafeRegexp::BUDGET + 10.milliseconds
    later = Gori::SafeRegexp.budgeted("z")
    budgeted_run("z", text) { later.matches?(text) }.should be_false
  end

  # A thread the OS took off the CPU spends no budget: under load a trivial pattern on a
  # sub-KB subject was "treated as not matching" because the clock was the wall. Sleeping inside
  # the armed block is that descheduling, made deterministic.
  it "does not charge the budget for time the thread spent off the CPU" do
    text = "{" + "\"a\": 1, " * 60 + "\"model\": \"x\"}"
    rx = Gori::SafeRegexp.budgeted("\"model\"\\s*:\\s*\"")
    budgeted_run(rx.source, text) do
      sleep Gori::SafeRegexp::BUDGET + 20.milliseconds
      rx.matches?(text)
    end.should be_true
  end

  # ...while CPU the thread did spend still counts, wherever in the armed block it went.
  it "charges the budget for CPU spent before the match" do
    text = "{" + "\"a\": 1, " * 60 + "\"model\": \"x\"}"
    rx = Gori::SafeRegexp.budgeted("\"model\"\\s*:\\s*\"")
    expect_raises(Regex::Error) do
      budgeted_run(rx.source, text) do
        # Spin on the process's own CPU clock (no allocation, so no GC thread adds to it), so
        # a loaded host only makes this slower, never makes it pass.
        cpu = -> { t = Process.times; t.utime + t.stime }
        start = cpu.call
        while cpu.call - start < (Gori::SafeRegexp::BUDGET * 2).total_seconds
        end
        rx.matches?(text)
      end
    end
  end

  # The other half of that repro: a gsub whose block yields (a Pipe hook) between matches.
  it "never cuts a match that runs with nothing armed, however long the block takes" do
    rx = Gori::SafeRegexp.budgeted("tok=\\w+")
    out = "a tok=1 b tok=2 c tok=3 d".gsub(rx) do |m|
      sleep 30.milliseconds
      m.upcase
    end
    out.should eq("a TOK=1 b TOK=2 c TOK=3 d")
  end

  it "keeps the outer deadline for a nested call" do
    rx = Gori::SafeRegexp.budgeted(slow)
    t = Time.instant
    expect_raises(Regex::Error) do
      budgeted_run("outer", "x") do
        Gori::SafeRegexp.within_budget(slow, 64 * 1024 * 1024) { rx.matches?(subject) }
      end
    end
    (Time.instant - t).should be < 1.second
  end

  # A pattern's own callout reaches the same callback, which only reads the deadline. The old
  # one re-armed on it and this ran for minutes; the subject is small so a regression fails the
  # time assertion (after some seconds) rather than hanging the suite.
  it "is not extended by a callout the pattern carries itself" do
    p = "(?:(?:[\\s\\S]|[\\s\\S]){18}(?C)(?!))?[\\x01-\\x02]"
    rx = Gori::SafeRegexp.budgeted(p)
    text = "a" * 1024
    t = Time.instant
    expect_raises(Regex::Error) { budgeted_run(p, text) { rx.matches?(text) } }
    (Time.instant - t).should be < 1.second
  end

  # A dense 16 MiB gsub allocates hundreds of thousands of MatchData objects. Even
  # the bare regex can exceed the CPU budget on a slower core or an unoptimised build.
  # Keep the large-subject correctness check sparse; test deadline scaling separately.
  it "rewrites a 16 MiB subject with the same result as the bare pattern" do
    prefix = "{\"id\":7,\"n\":\"x\"}\n" * 64
    body = prefix + "x" * (16 * 1024 * 1024 - prefix.bytesize)
    p = "\"id\":(\\d+)"
    rx = Gori::SafeRegexp.budgeted(p)
    budgeted_run(p, body) { body.gsub(rx, "\"id\":0") }.should eq(body.gsub(Regex.new(p), "\"id\":0"))
  end

  it "arms a larger CPU budget for large subjects without relying on gsub throughput" do
    text = "{\"id\":7}\n" * (Gori::SafeRegexp::STRIDE_MAX * 4)
    p = "\"id\":(\\d+)"
    rx = Gori::SafeRegexp.budgeted(p)
    small_budget = Gori::SafeRegexp.budget_for(text.bytesize)
    # Thread CPU is the clock the guard uses. The fallback covers platforms on which
    # the guard itself falls back to wall time.
    cpu = -> { Gori::SafeRegexp.thread_cpu || (t = Process.times; (t.utime + t.stime).seconds) }
    result = Gori::SafeRegexp.within_budget(p, 16 * 1024 * 1024) do
      start = cpu.call
      while cpu.call - start < small_budget * 2
      end
      # Enough starts to reach a callout check even at the maximum sampling stride.
      text.gsub(rx, "\"id\":0")
    end
    result.should eq(text.gsub(Regex.new(p), "\"id\":0"))
    Gori::SafeRegexp.budget_for(64 * 1024).should be < 60.milliseconds
    Gori::SafeRegexp.budget_for(16 * 1024 * 1024).should be < 1.second
  end

  # Start-of-pattern settings are only recognised at the very front, so the callout goes after
  # them: each still compiles, answers like the bare pattern, and is budgeted.
  ["(*UTF)", "(*UCP)", "(*CRLF)", "(*ANYCRLF)", "(*LIMIT_MATCH=100000)", "(*NO_START_OPT)",
   "(*UTF)(*CRLF)(*NO_START_OPT)"].each do |verbs|
    it "keeps #{verbs} at the front" do
      p = "#{verbs}(?m)^b\\d$"
      text = "a1\r\nb2\r\nb3"
      rx = Gori::SafeRegexp.budgeted(p)
      budgeted_run(p, text) { text.scan(rx).map(&.[0]) }.should eq(text.scan(Regex.new(p)).map(&.[0]))
      slow_v = "#{verbs}#{slow}"
      slow_rx = Gori::SafeRegexp.budgeted(slow_v)
      t = Time.instant
      expect_raises(Regex::Error) { budgeted_run(slow_v, subject) { slow_rx.matches?(subject) } }
      (Time.instant - t).should be < 1.second
    end
  end

  it "reports a compile error at the operator's own offset" do
    ["ab(", "(*UTF)ab(", "(*BOGUS)x"].each do |p|
      bare = expect_raises(ArgumentError) { Regex.new(p) }
      expect_raises(ArgumentError, bare.message) { Gori::SafeRegexp.budgeted(p) }
    end
  end

  it "is what the SQL REGEXP callback compiles and arms" do
    t = Time.instant
    Gori::SafeRegexp.match_bytes(slow, subject.to_unsafe, subject.bytesize).should be_false
    (Time.instant - t).should be < 1.second
  end
end

# Every proxy-path site that matches an operator's pattern arms the budget itself. One that did
# not would run these for minutes instead of answering in tens of milliseconds.
describe "the regex budget on the proxy path" do
  slow = "(?:(?:[\\s\\S]|[\\s\\S]){20}(?!))?[\\x01-\\x02]"
  body = ("X-A: " + "a" * 60 + "\r\n") * 1100

  it "bounds a Replace rule and leaves the body unchanged" do
    with_store do |store|
      rule = Gori::Store::MatchRule.new(1_i64, true, Gori::Store::RuleTarget::Request,
        Gori::Store::RulePart::Body, slow, "x", Gori::Store::RuleOp::Replace,
        Gori::Store::MatchKind::Regex, "slow", "")
      rules = Gori::Rules.new(store, [rule])
      t = Time.instant
      String.new(rules.rewrite_request_body(body.to_slice, "acme.test")).should eq(body)
      (Time.instant - t).should be < 1.second
    end
  end

  it "bounds an intercept filter's body~ term" do
    filter = Gori::InterceptFilter.new("body~#{slow}")
    s = Gori::InterceptFilter::Subject.new(method: "POST", host: "acme.test", target: "/",
      scheme: "http", payload: body.to_slice)
    t = Time.instant
    filter.matches?(s).should be_false
    (Time.instant - t).should be < 1.second
  end

  it "bounds an extract rule's regex" do
    subject = Gori::ExtractSubject.response("HTTP/1.1 200 OK\r\n\r\n".to_slice, body.to_slice)
    t = Time.instant
    Gori::TokenExtract.regex(subject, slow).should be_nil
    (Time.instant - t).should be < 1.second
  end
end

describe "Gori::SafeRegexp.required" do
  it "reads the literals a match cannot do without" do
    {
      "secret\\d+"            => ["secret"],
      "(?i)token=\\w+&id="    => ["token=", "&id="],
      "^api\\.v1/users$"      => ["api.v1/users"],
      "colou?r"               => ["colo", "r"],
      "ab+c"                  => ["ab", "c"],
      "ab{2}c"                => ["a", "c"],
      "(foo|bar)baz[xyz]*qux" => ["baz", "qux"],
      "(?:a(?=b)c)?tail"      => ["tail"],
      "로그인\\s"                => ["로그인"],
      "a{x"                   => ["a{x"],
      "abc{\t0,1}d"           => ["ab", "d"],
    }.each { |pattern, runs| Gori::SafeRegexp.required(pattern).should eq(runs) }
  end

  it "claims nothing about a pattern it does not read with certainty" do
    ["foo|bar", "(?x)a b", "(?i-s)a|b", "a(?#note)b", "\\Qa.b\\E", "a\\x41b", "a\\1", "a(*SKIP)b", "abc(?x)d e", "[abc", "(abc",
     "a\\cAb", "a\\p{L}b", "abc)", "(?C'a)bcd(e')xyz"].each do |pattern|
      Gori::SafeRegexp.required(pattern).should be_empty
    end
  end

  # A literal wrongly called required is a match nobody is told about, so PCRE2 is asked.
  it "holds over generated patterns and the text they match" do
    rng = Random.new(7)
    atoms = ["a", "b", "ab", "K", "s", "é", "\\.", "\\\\", "\\d", "\\s", ".", "[ab]", "[^a]", "[]a]", "[[:alpha:]]", "(a)", "(?:ab|b)", "(?=a)",
             "(?!b)", "(b(a)?)", "{", "}", "{2", "-", " ", "\\/"]
    suffixes = ["", "", "", "", "?", "*", "+", "??", "+?", "{2}", "{0}", "{0,1}", "{1,}", "{,2}", "|"]
    alphabet = "aabbAK\u212AsſéÉ.\\d12 {}2-/".chars
    matches = 0
    6000.times do
      source = Array.new(rng.rand(1..6)) { atoms.sample(rng) + suffixes.sample(rng) }.join
      source = "(?i)" + source if rng.next_bool
      regex = begin
        Regex.new(source)
      rescue ArgumentError
        next
      end
      needs = Gori::SafeRegexp.required(source)
      next if needs.empty?
      fold = source.starts_with?("(?i)")
      12.times do
        text = Array.new(rng.rand(1..12)) { alphabet.sample(rng) }.join
        next unless regex.matches?(text)
        matches += 1
        needs.each do |need|
          next if fold ? text.matches?(Regex.new(Regex.escape(need), Regex::Options::IGNORE_CASE)) : text.includes?(need)
          fail "#{source} matches #{text.inspect}, which lacks #{need.inspect}"
        end
        slot = Gori::SafeRegexp.slot(source.to_unsafe, source.bytesize)
        fail "#{source} is not found in #{text.inspect}" unless Gori::SafeRegexp.hit?(slot, text.to_slice)
      end
    end
    matches.should be > 2000
  end
end
