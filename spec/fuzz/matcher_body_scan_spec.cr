require "../spec_helper"

private alias F = Gori::Fuzz

# `Matcher#build`'s per-response body scan, after it stopped paying for work it never needed.
#
# Three passes run over EVERY response of every run, and each was doing something more
# expensive than the answer required:
#
#   * `String.new(body).scrub` — the scrub is mandatory (PCRE2 RAISES on an invalid byte
#     rather than not matching), but `String#scrub` walks the whole string a CHARACTER at a
#     time and returns `self` when there was nothing to fix. `Gori::Utf8.text` asks
#     `valid_encoding?` — a DFA over the raw bytes — first. 681µs -> 81µs on a 216 KB body.
#   * `Regex#matches?` / `#match` take a CHARACTER index and convert it, and the conversion
#     computes `String#size`: a full UTF-8 character count of the body, to turn the constant 0
#     into byte 0. `matches_at_byte_index?` / `match_at_byte_index` skip it.
#   * `count_metrics` classified each byte with a four-way `==` chain, one at a time; it now
#     counts in blocks the compiler vectorizes. 29.5µs -> 3.8µs on a 60 KB page.
#
# All three are pure speed, so what has to be pinned is that the ANSWERS did not move — most
# of all on the bodies the slow spellings existed for. A body that is not valid UTF-8 is the
# one that must still be repaired rather than raise, and it is also the one whose word/line
# counts a byte-level scan could get wrong.
private def metrics_for(body : Bytes, head : String = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n") : F::Metrics
  raw = Gori::Repeater::Result.new(head.to_slice, body, nil, 1000_i64, nil)
  F::Matcher.new(keep_bodies: :none).metrics(raw)
end

private def build_for(body : Bytes, &) : F::Result
  m = F::Matcher.new(keep_bodies: :none)
  yield m
  raw = Gori::Repeater::Result.new("HTTP/1.1 200 OK\r\n\r\n".to_slice, body, nil, 1000_i64, nil)
  job = F::Job.new(0_i64, ["p"], 0, "GET / HTTP/1.1\r\n\r\n".to_slice)
  m.build(job, raw)
end

describe "Fuzz::Matcher body scan" do
  describe "word/line counting" do
    it "counts the four whitespace bytes as separators and 0x0a as a line" do
      m = metrics_for("one two\tthree\nfour\r\nfive".to_slice)
      m.words.should eq(5)
      m.lines.should eq(2) # two 0x0a bytes; the CR is a separator but not a line
    end

    it "opens a word at the very first byte and closes one at the very last" do
      metrics_for("a".to_slice).words.should eq(1)
      metrics_for("  a  ".to_slice).words.should eq(1)
      metrics_for("a b".to_slice).words.should eq(2)
    end

    it "counts nothing for an empty or all-whitespace body" do
      metrics_for(Bytes.empty).words.should eq(0)
      metrics_for(Bytes.empty).lines.should eq(0)
      metrics_for(" \t\r\n".to_slice).words.should eq(0)
      metrics_for(" \t\r\n".to_slice).lines.should eq(1)
    end

    it "treats a UTF-8 continuation byte as part of a word, never as a separator" do
      # 0xA0 is NBSP's continuation byte and 0x20-ish nowhere: a scan that folded high bytes
      # into "whitespace" would report 2 words here.
      metrics_for("caf\u{00e9}\u{00a0}x".to_slice).words.should eq(1)
    end

    it "agrees with a byte-at-a-time count at every size around a counting block" do
      naive = ->(body : Bytes) do
        words = lines = 0
        gap = true
        body.each do |b|
          lines += 1 if b === '\n'
          ws = b.in?(0x20_u8, 0x09_u8, 0x0a_u8, 0x0d_u8)
          words += 1 if gap && !ws
          gap = ws
        end
        {words, lines}
      end
      rng = Random.new(2400)
      # Half the bytes are near the four separators, so a neighbour of one is never taken for it.
      near = Bytes[0x20, 0x09, 0x0a, 0x0d, 0x0b, 0x0c, 0x08, 0x21, 0x1f, 0x00, 0x85, 0xa0]
      (0..1000).each do |size|
        body = Bytes.new(size) { rng.next_bool ? near[rng.rand(near.size)] : rng.rand(256).to_u8 }
        F::Matcher.count_metrics(body).should eq(naive.call(body))
      end
      # A full block of either answer: 240 line feeds, and a word at every other byte.
      F::Matcher.count_metrics(Bytes.new(5000, 0x0a_u8)).should eq({0, 5000})
      F::Matcher.count_metrics(Bytes.new(5000) { |i| i.even? ? 0x61_u8 : 0x20_u8 }).should eq({2500, 0})
    end

    it "counts a body that is not valid UTF-8 without raising" do
      body = Bytes[0x61, 0x20, 0xff, 0xfe, 0x20, 0x62, 0x0a] # "a \xff\xfe b\n"
      m = metrics_for(body)
      m.words.should eq(3)
      m.lines.should eq(1)
      m.length.should eq(body.size.to_i64)
    end
  end

  describe "regex dimensions over the scrubbed body" do
    it "matches --mr from byte 0, exactly as a character-indexed match did" do
      body = "hello dolor sit amet".to_slice
      build_for(body, &.match_regex=(Regex.new("^hello"))).matched?.should be_true # anchored at the start
      build_for(body, &.match_regex=(Regex.new("amet$"))).matched?.should be_true  # and at the end
      build_for(body, &.match_regex=(Regex.new("nothing"))).matched?.should be_false
      build_for(Bytes.empty, &.match_regex=(Regex.new("x"))).matched?.should be_false # empty body, no raise
    end

    it "runs --mr and --extract over an INVALID-UTF-8 body instead of killing the worker" do
      # The reason the scrub is not optional: PCRE2 raises `ArgumentError: UTF-8 error` on
      # these bytes, and a raise here used to take the fuzz worker fiber with it.
      body = Bytes[0x69, 0x64, 0x3d, 0x37, 0x37, 0x0a, 0xff, 0xfe, 0x0a] # "id=77\n\xff\xfe\n"
      r = build_for(body) do |m|
        m.match_regex = Regex.new("id=[0-9]+")
        m.extractors = [Gori::Fuzz::Extractor.legacy("id=([0-9]+)")]
      end
      r.matched?.should be_true
      r.extracted.should eq("77")
    end

    it "filters on --fr over the same text the matcher saw" do
      body = "keep me\nDEBUG=1\n".to_slice
      build_for(body, &.filter_regex=(Regex.new("DEBUG"))).matched?.should be_false
      build_for(body, &.filter_regex=(Regex.new("ABSENT"))).matched?.should be_true
    end

    it "extracts group 1, falling back to the whole match when the pattern has no group" do
      body = "token: abc123\n".to_slice
      build_for(body, &.extractors=([Gori::Fuzz::Extractor.legacy("token: ([a-z0-9]+)")])).extracted.should eq("abc123")
      build_for(body, &.extractors=([Gori::Fuzz::Extractor.legacy("[a-z0-9]{6}")])).extracted.should eq("abc123")
    end
  end
end

describe Gori::Utf8 do
  it "returns a valid body unchanged, and repairs an invalid one" do
    Gori::Utf8.text("plain ascii".to_slice).should eq("plain ascii")
    Gori::Utf8.text("caf\u{00e9}".to_slice).should eq("caf\u{00e9}")
    # Same repair `String#scrub` performs — the fast path only decides WHETHER to run it.
    Gori::Utf8.text(Bytes[0x61, 0xff, 0x62]).should eq(String.new(Bytes[0x61, 0xff, 0x62]).scrub)
    Gori::Utf8.text(Bytes.empty).should eq("")
  end

  it "hands back the SAME String object when it is already valid" do
    s = "already fine"
    Gori::Utf8.subject(s).should be(s) # no allocation on the common path
  end
end

describe "Fuzz::Matcher named extractors (#1592)" do
  head = "HTTP/1.1 200 OK\r\nX-Request-Id: r-42\r\nSet-Cookie: sid=s3cr3t\r\nContent-Type: application/json\r\n\r\n"

  it "stores one value per extractor, in order, with `extracted` the first" do
    list = F::Extractor.parse(["RID=header:x-request-id", "jsonpath:data.id", "regex:code=(\\d+)", "cookie:nope"])
    m = F::Matcher.new(keep_bodies: :none)
    m.extractors = list.as(Array(F::Extractor))
    raw = Gori::Repeater::Result.new(head.to_slice, %({"data":{"id":7},"msg":"code=404"}).to_slice, nil, 1000_i64, nil)
    r = m.build(F::Job.new(0_i64, ["p"], 0, "GET / HTTP/1.1\r\n\r\n".to_slice), raw)
    r.extracts.should eq(["r-42", "7", "404", nil])
    r.extracted.should eq("r-42")
    r.extract_pairs.map { |(e, v)| {e.label, v} }.should eq([{"RID", "r-42"}, {"data.id", "7"}, {"code=(\\d+)", "404"}, {"nope", nil}])
  end

  it "answers a runaway regex with a nil cell and leaves the other extractors and the row alone" do
    list = F::Extractor.parse(["regex:(a+)+$", "header:x-request-id"]).as(Array(F::Extractor))
    m = F::Matcher.new(keep_bodies: :none)
    m.extractors = list
    raw = Gori::Repeater::Result.new(head.to_slice, ("a" * 60 + "!").to_slice, nil, 1000_i64, nil)
    r = m.build(F::Job.new(0_i64, ["p"], 0, "GET / HTTP/1.1\r\n\r\n".to_slice), raw)
    r.extracts.should eq([nil, "r-42"])
    r.length.should eq(61)
  end

  it "reads the body the matcher decoded instead of decoding again" do
    gz = IO::Memory.new
    Compress::Gzip::Writer.open(gz) { |w| w << %({"id":"z9"}) }
    gz_head = "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\n\r\n"
    m = F::Matcher.new(keep_bodies: :none)
    m.extractors = F::Extractor.parse(["jsonpath:id", "regex:\"id\":\"(\\w+)", "position:2:4"]).as(Array(F::Extractor))
    raw = Gori::Repeater::Result.new(gz_head.to_slice, gz.to_slice, nil, 1000_i64, nil)
    m.build(F::Job.new(0_i64, ["p"], 0, "GET / HTTP/1.1\r\n\r\n".to_slice), raw).extracts.should eq(["z9", "z9", "id"])
  end

  it "keeps the legacy `--extract` capture whole and cuts a named one to a cell" do
    long = "t=#{"x" * 2000}"
    m = F::Matcher.new(keep_bodies: :none)
    m.extractors = F::Extractor.parse(["regex:t=(x+)"], "t=(x+)").as(Array(F::Extractor))
    raw = Gori::Repeater::Result.new("HTTP/1.1 200 OK\r\n\r\n".to_slice, long.to_slice, nil, 1000_i64, nil)
    values = m.build(F::Job.new(0_i64, ["p"], 0, "GET / HTTP/1.1\r\n\r\n".to_slice), raw).extracts.not_nil!
    values[0].not_nil!.size.should eq(2000)
    values[1].not_nil!.size.should eq(Gori::DisplayColumns::CELL_MAX + 1)
  end

  it "has no extracts when the run names no extractor" do
    build_for("x".to_slice) { }.extracts.should be_nil
  end
end

describe "a --mr / --fr regex over a response body" do
  # PCRE2's match limit resets at every start position, so without the time budget this
  # pattern held the scheduler thread ~5 s on one 20 KB body (P6).
  it "runs under the match budget" do
    m = F::Matcher.new
    m.match_regex = Regex.new("(?:(?:[\\s\\S]|[\\s\\S]){16}(?!))?[\\x01-\\x02]")
    body = (("X-A: " + "a" * 60 + "\r\n") * 300).to_slice
    head = "HTTP/1.1 200 OK\r\nContent-Length: #{body.size}\r\n\r\n".to_slice
    raw = Gori::Repeater::Result.new(head, body, Gori::Proxy::Codec::Http1.parse_response_head(head), 1_i64, nil)
    job = F::Job.new(0_i64, ["x"], nil, "GET / HTTP/1.1\r\n\r\n".to_slice)
    t = Time.instant
    m.build(job, raw)
    (Time.instant - t).should be < 1.second
    m.match_regex.try(&.source).should eq("(?:(?:[\\s\\S]|[\\s\\S]){16}(?!))?[\\x01-\\x02]")
  end

  # #1912: a streamed completion is SSE deltas, so the word a tester matches on can sit in two
  # events and never in the body.
  describe "a streamed LLM reply" do
    stream = %(data: {"choices":[{"index":0,"delta":{"content":"PW"}}]}\n\n) +
             %(data: {"choices":[{"index":0,"delta":{"content":"NED"}}]}\n\ndata: [DONE]\n\n)
    matched = ->(ct : String, body : String, re : Regex) do
      m = F::Matcher.new(keep_bodies: :none)
      m.match_regex = re
      raw = Gori::Repeater::Result.new("HTTP/1.1 200 OK\r\nContent-Type: #{ct}\r\n\r\n".to_slice, body.to_slice, nil, 1000_i64, nil)
      m.build(F::Job.new(0_i64, ["p"], 0, "POST / HTTP/1.1\r\n\r\n".to_slice), raw).matched?
    end

    it "matches a word split across two deltas, and still matches the body as sent" do
      matched.call("text/event-stream", stream, /PWNED/).should be_true
      matched.call("text/event-stream", stream, /"content":"PW"/).should be_true
      matched.call("text/event-stream", stream, /HACKED/).should be_false
    end

    it "asks the reply on its own, so a pattern anchored on the body reads what it always did" do
      matched.call("text/event-stream", stream, /\[DONE\]\n\n\z/).should be_true
      matched.call("text/event-stream", stream, /\APWNED\z/).should be_true
      matched.call("text/event-stream", stream, /\Adata:/).should be_true
    end

    it "reads a tool call's arguments as the model wrote them, and filters on the reply too" do
      tool = %(data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"name":"mail","arguments":"{\\"to\\":\\"evil"}}]}}]}\n\n) +
             %(data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"@x.test\\"}"}}]}}]}\n\n)
      matched.call("text/event-stream", tool, /"to":"evil@x\.test"/).should be_true
      matched.call("text/event-stream", tool, /tool call/).should be_false # no gori-authored heading to hit

      m = F::Matcher.new(keep_bodies: :none)
      m.filter_regex = /PWNED/
      raw = Gori::Repeater::Result.new("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n".to_slice, stream.to_slice, nil, 1000_i64, nil)
      m.build(F::Job.new(0_i64, ["p"], 0, "POST / HTTP/1.1\r\n\r\n".to_slice), raw).matched?.should be_false
    end

    it "reads nothing extra from a response that is not an event stream" do
      matched.call("application/json", stream, /PWNED/).should be_false
    end
  end
end
