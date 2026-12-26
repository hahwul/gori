require "../spec_helper"

private alias M = Gori::Miner

private def req(s : String) : Bytes
  s.to_slice
end

private def text(bytes : Bytes) : String
  String.new(bytes)
end

# True when `needle` appears as a contiguous byte subsequence of `hay` (for asserting a binary
# part survived injection byte-exact — String matching would mangle non-UTF-8 bytes).
private def subseq?(hay : Bytes, needle : Bytes) : Bool
  return true if needle.empty?
  return false if needle.size > hay.size
  (0..hay.size - needle.size).any? { |i| hay[i, needle.size] == needle }
end

# The body (bytes after the first blank line) of a request.
private def body_of(bytes : Bytes) : Bytes
  s = text(bytes)
  i = s.index("\r\n\r\n")
  i ? bytes[i + 4, bytes.size - (i + 4)] : Bytes.empty
end

# The bytes the returned spans actually cover, concatenated — the exact text a send seam would
# copy through verbatim (and NOT scan for a `$NAME`). Slices the FINAL bytes at each span, so a
# wrong offset (e.g. an unshifted Content-Length trap) shows up as the wrong text here.
private def covered(bytes : Bytes, spans : Array({Int32, Int32})) : String
  String.build { |s| spans.each { |(a, b)| s.write(bytes[a, b - a]) } }
end

# {request, body} for `{"q":"hi","bin":"<bin>"}` posted as application/json — the shape the
# JSON-location byte-safety examples below mine. Built through an IO because the body is NOT
# valid UTF-8 and must not pass through a String literal.
private def binary_json_request(bin : Bytes) : {Bytes, Bytes}
  b = IO::Memory.new
  b << %({"q":"hi","bin":")
  b.write(bin)
  b << %("})
  body = b.to_slice
  base = IO::Memory.new
  base << "POST /a HTTP/1.1\r\nHost: h\r\nContent-Type: application/json\r\n" \
          "Content-Length: #{body.size}\r\n\r\n"
  base.write(body)
  {base.to_slice, body}
end

describe Gori::Miner::Inject do
  it "appends a query param when there is no query string" do
    res = M::Inject.apply(req("GET /a HTTP/1.1\r\nHost: h\r\n\r\n"), M::Location::Query, [{"p", "v"}])
    text(res).should start_with("GET /a?p=v HTTP/1.1\r\n")
  end

  it "appends with & when a query already exists" do
    res = M::Inject.apply(req("GET /a?x=1 HTTP/1.1\r\nHost: h\r\n\r\n"), M::Location::Query, [{"p", "v"}])
    text(res).should start_with("GET /a?x=1&p=v HTTP/1.1\r\n")
  end

  it "url-encodes names and values in the query" do
    res = M::Inject.apply(req("GET /a HTTP/1.1\r\nHost: h\r\n\r\n"), M::Location::Query, [{"a b", "c&d"}])
    text(res).should contain("a+b=c%26d")
  end

  it "appends to a form body and re-syncs Content-Length" do
    base = "POST /a HTTP/1.1\r\nHost: h\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: 3\r\n\r\nx=1"
    res = M::Inject.apply(req(base), M::Location::Form, [{"p", "v"}], add_cl_when_missing: false)
    t = text(res)
    t.should contain("\r\n\r\nx=1&p=v")
    t.should contain("Content-Length: 7")
  end

  # Regression for a CLI-only bug: `--locations=form` forced onto a request with no existing
  # urlencoded-form body used to splice a bare body on with no Content-Length AND no
  # Content-Type header at all — a framing-broken request the tool reported as "0 errors".
  # inject_form must be a no-op (like inject_multipart/inject_json already are) when Form
  # isn't applicable, matching Detect's own applicability test.
  it "does not inject into a bodyless request (no framing-broken body)" do
    base = "GET /a HTTP/1.1\r\nHost: h\r\n\r\n"
    res = M::Inject.apply(req(base), M::Location::Form, [{"p", "v"}], add_cl_when_missing: false)
    text(res).should eq(base)
  end

  it "does not inject form params into a body whose Content-Type isn't urlencoded" do
    base = "POST /a HTTP/1.1\r\nHost: h\r\nContent-Type: application/json\r\nContent-Length: 7\r\n\r\n{\"a\":1}"
    res = M::Inject.apply(req(base), M::Location::Form, [{"p", "v"}], add_cl_when_missing: false)
    text(res).should eq(base)
  end

  it "merges keys into a JSON object body" do
    base = "POST /a HTTP/1.1\r\nHost: h\r\nContent-Type: application/json\r\nContent-Length: 7\r\n\r\n{\"a\":1}"
    res = M::Inject.apply(req(base), M::Location::Json, [{"p", "v"}])
    t = text(res)
    t.should contain(%("p":"v"))
    t.should contain(%("a":1))
  end

  # #1183: the body went through `JSON.parse` + `to_json`, whose hash folded the duplicate to
  # its last value — every probe sent `{"dup":"second",…}` while the baseline sent both, so a
  # first-wins target was mined against a request it never received.
  it "keeps duplicate members and every other body byte when injecting JSON (#1183)" do
    body = %({"dup":"first", "dup":"second","n":1.0e2,"big":18446744073709551615,"s":"\\u00e9","o":{"dup":1,"dup":2}})
    base = "POST /a HTTP/1.1\r\nHost: h\r\nContent-Type: application/json\r\nContent-Length: #{body.bytesize}\r\n\r\n#{body}"
    t = text(body_of(M::Inject.apply(req(base), M::Location::Json, [{"p", "v"}])))
    t.should eq(%({"dup":"first", "dup":"second","n":1.0e2,"big":18446744073709551615,"s":"\\u00e9","o":{"dup":1,"dup":2,"p":"v"},"p":"v"}))
  end

  it "reports existing JSON names from every duplicated member (#1183)" do
    body = %({"dup":"first","dup":"second","o":{"k":1}})
    base = "POST /a HTTP/1.1\r\nHost: h\r\nContent-Type: application/json\r\n\r\n#{body}"
    M::Inject.existing_names(req(base), M::Location::Json).should eq(Set{"dup", "o", "k"})
  end

  it "leaves a non-object JSON root unchanged" do
    base = "POST /a HTTP/1.1\r\nHost: h\r\nContent-Type: application/json\r\nContent-Length: 5\r\n\r\n[1,2]"
    res = M::Inject.apply(req(base), M::Location::Json, [{"p", "v"}])
    text(res).should eq(base)
  end

  it "injects a candidate key into a NESTED JSON object as well as the root" do
    # Parse the result and assert BOTH nodes carry the key — a `contain(%("p":"v"))` check would
    # pass even if nested injection were broken, because the root always gets the key.
    base = "POST /a HTTP/1.1\r\nHost: h\r\nContent-Type: application/json\r\nContent-Length: 15\r\n\r\n{\"data\":{\"a\":1}}"
    res = M::Inject.apply(req(base), M::Location::Json, [{"p", "v"}])
    parsed = JSON.parse(text(body_of(res)))
    parsed.as_h.has_key?("p").should be_true         # root object
    parsed["data"].as_h.has_key?("p").should be_true # nested object
    parsed["data"]["p"].as_s.should eq("v")
  end

  it "injects into each object element of a JSON array root" do
    base = "POST /a HTTP/1.1\r\nHost: h\r\nContent-Type: application/json\r\nContent-Length: 17\r\n\r\n[{\"a\":1},{\"b\":2}]"
    res = M::Inject.apply(req(base), M::Location::Json, [{"p", "v"}])
    parsed = JSON.parse(text(body_of(res))).as_a
    parsed.size.should eq(2)
    parsed.all? { |e| e.as_h.has_key?("p") }.should be_true
  end

  it "leaves an array of scalars unchanged (no object node)" do
    base = "POST /a HTTP/1.1\r\nHost: h\r\nContent-Type: application/json\r\nContent-Length: 7\r\n\r\n[1,2,3]"
    res = M::Inject.apply(req(base), M::Location::Json, [{"p", "v"}])
    text(res).should eq(base)
  end

  it "leaves a scalar JSON root unchanged" do
    base = "POST /a HTTP/1.1\r\nHost: h\r\nContent-Type: application/json\r\nContent-Length: 3\r\n\r\n\"x\""
    res = M::Inject.apply(req(base), M::Location::Json, [{"p", "v"}])
    text(res).should eq(base)
  end

  it "caps JSON injection at MAX_JSON_NODES object nodes (BFS shallow-first)" do
    cap = M::Inject::MAX_JSON_NODES
    elems = Array.new(cap + 8) { |i| %({"i":#{i}}) }.join(',')
    base = "POST /a HTTP/1.1\r\nHost: h\r\nContent-Type: application/json\r\n\r\n[#{elems}]"
    res = M::Inject.apply(req(base), M::Location::Json, [{"p", "v"}])
    parsed = JSON.parse(text(body_of(res))).as_a
    parsed.count { |e| e.as_h.has_key?("p") }.should eq(cap)
  end

  # ── Json location over a body that is not valid UTF-8 ────────────────────────────────
  #
  # A captured `application/json` body may legitimately carry bytes that are not valid UTF-8
  # (a latin-1 field, a blob a lax server accepts inside a string). The Json location reached
  # `inject_json_text` through `String.new(body).scrub`, so the miner SENT three bytes of
  # U+FFFD for each of them — measured `ff fe 01 02` → `ef bf bd ef bf bd 01 02`, four captured
  # bytes becoming eight, under a Content-Length gori then re-synced to the corrupted size. The
  # Form location on the same shape was already byte-exact and is the control below.
  # Byte-wise assertions throughout: `String#includes?` would mangle the very bytes under test.

  it "keeps a non-UTF-8 JSON body byte-exact through the Json location" do
    bin = Bytes[0xff_u8, 0xfe_u8, 0x01_u8, 0x02_u8]
    request, body = binary_json_request(bin)
    res = M::Inject.apply(request, M::Location::Json, [{"p", "vCANARY"}])
    subseq?(res, bin).should be_true
    # No U+FFFD anywhere: that byte triple is what the scrub used to substitute.
    subseq?(res, Bytes[0xef_u8, 0xbf_u8, 0xbd_u8]).should be_false
    # Every byte after the `{` the pair was spliced behind survives contiguously.
    subseq?(res, body[1, body.size - 1]).should be_true
    subseq?(res, %("p":"vCANARY").to_slice).should be_true
    subseq?(res, "Content-Length: #{body.size + %("p":"vCANARY",).bytesize}".to_slice).should be_true
  end

  it "keeps a non-UTF-8 urlencoded body byte-exact through the Form location (the control)" do
    bin = Bytes[0xff_u8, 0xfe_u8, 0x01_u8, 0x02_u8]
    b = IO::Memory.new
    b << "q=hi&bin="
    b.write(bin)
    body = b.to_slice
    base = IO::Memory.new
    base << "POST /a HTTP/1.1\r\nHost: h\r\nContent-Type: application/x-www-form-urlencoded\r\n" \
            "Content-Length: #{body.size}\r\n\r\n"
    base.write(body)
    res = M::Inject.apply(base.to_slice, M::Location::Form, [{"p", "vCANARY"}])
    subseq?(res, body).should be_true
    subseq?(res, Bytes[0xef_u8, 0xbf_u8, 0xbd_u8]).should be_false
  end

  it "records the injected span in FINAL offsets on the byte-splice road" do
    bin = Bytes[0xff_u8, 0xfe_u8, 0x01_u8, 0x02_u8]
    request, _ = binary_json_request(bin)
    bytes, spans = M::Inject.apply_with_spans(request, M::Location::Json, [{"pMINE", "vCANARY"}])
    covered(bytes, spans).should eq(%("pMINE":"vCANARY"))
  end

  it "reports 0 injectable JSON nodes for a body that is not valid UTF-8" do
    # This is the gate Detect asks. It used to scrub before parsing, so for bytes whose
    # SCRUBBED form still parses it answered "yes, N nodes" about a body it had just rewritten
    # — which is how Json came to be auto-selected for traffic the miner could only corrupt.
    b = IO::Memory.new
    b << %({"q":"hi","bin":")
    b.write(Bytes[0xff_u8, 0xfe_u8, 0x41_u8, 0x42_u8]) # scrubs to a body that DOES parse
    b << %("})
    M::Inject.json_object_node_count(b.to_slice, M::Inject::MAX_JSON_NODES).should eq(0)
    M::Inject.json_object_node_count(%({"a":1}).to_slice, M::Inject::MAX_JSON_NODES).should eq(1)
  end

  it "keeps a valid-UTF-8 JSON body (Korean + emoji) mining exactly as before" do
    body = %({"q":"안녕","e":"🐙","n":{"deep":1}})
    base = "POST /a HTTP/1.1\r\nHost: h\r\nContent-Type: application/json\r\n" \
           "Content-Length: #{body.bytesize}\r\n\r\n#{body}"
    res = M::Inject.apply(req(base), M::Location::Json, [{"p", "vCANARY"}])
    parsed = JSON.parse(text(body_of(res)))
    parsed["q"].as_s.should eq("안녕")
    parsed["e"].as_s.should eq("🐙")
    parsed.as_h.has_key?("p").should be_true      # root object
    parsed["n"].as_h.has_key?("p").should be_true # nested object, i.e. the PARSE road
    M::Inject.json_object_node_count(body.to_slice, M::Inject::MAX_JSON_NODES).should eq(2)
  end

  it "splices a field into an existing multipart body before the close delimiter" do
    body = "--B\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\n1\r\n--B--\r\n"
    base = "POST /u HTTP/1.1\r\nHost: h\r\nContent-Type: multipart/form-data; boundary=B\r\nContent-Length: #{body.bytesize}\r\n\r\n#{body}"
    res = M::Inject.apply(req(base), M::Location::Multipart, [{"p", "v"}])
    expected = "--B\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\n1\r\n" \
               "--B\r\nContent-Disposition: form-data; name=\"p\"\r\n\r\nv\r\n" \
               "--B--\r\n"
    text(body_of(res)).should eq(expected)
    text(res).should contain("Content-Length: #{expected.bytesize}")
  end

  it "preserves an epilogue after the multipart close delimiter" do
    body = "--B\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\n1\r\n--B--\r\nEPILOGUE"
    base = "POST /u HTTP/1.1\r\nHost: h\r\nContent-Type: multipart/form-data; boundary=B\r\nContent-Length: #{body.bytesize}\r\n\r\n#{body}"
    res = M::Inject.apply(req(base), M::Location::Multipart, [{"p", "v"}])
    nb = text(body_of(res))
    nb.should contain(%(name="p"))
    nb.should end_with("--B--\r\nEPILOGUE")
    nb.index(%(name="p")).not_nil!.should be < nb.index("--B--").not_nil!
  end

  it "preserves a binary file part byte-exact" do
    marker = Bytes[0xff_u8, 0xfe_u8, 0x00_u8, 0x10_u8]
    b = IO::Memory.new
    b << "--B\r\nContent-Disposition: form-data; name=\"f\"; filename=\"x.bin\"\r\nContent-Type: application/octet-stream\r\n\r\n"
    b.write(marker)
    b << "\r\n--B--\r\n"
    body = b.to_slice
    base = IO::Memory.new
    base << "POST /u HTTP/1.1\r\nHost: h\r\nContent-Type: multipart/form-data; boundary=B\r\nContent-Length: #{body.size}\r\n\r\n"
    base.write(body)
    res = M::Inject.apply(base.to_slice, M::Location::Multipart, [{"p", "v"}])
    subseq?(res, marker).should be_true
    text(res).scrub.should contain(%(name="p"))
  end

  it "synthesises a well-formed multipart body when the original is empty" do
    base = "POST /u HTTP/1.1\r\nHost: h\r\nContent-Type: multipart/form-data; boundary=B\r\nContent-Length: 0\r\n\r\n"
    res = M::Inject.apply(req(base), M::Location::Multipart, [{"p", "v"}])
    expected = "--B\r\nContent-Disposition: form-data; name=\"p\"\r\n\r\nv\r\n--B--\r\n"
    text(body_of(res)).should eq(expected)
    text(res).should contain("Content-Length: #{expected.bytesize}")
  end

  it "appends a close delimiter when the multipart body has none" do
    body = "--B\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\n1\r\n"
    base = "POST /u HTTP/1.1\r\nHost: h\r\nContent-Type: multipart/form-data; boundary=B\r\nContent-Length: #{body.bytesize}\r\n\r\n#{body}"
    res = M::Inject.apply(req(base), M::Location::Multipart, [{"p", "v"}])
    nb = text(body_of(res))
    nb.should contain(%(name="a"))
    nb.should contain(%(name="p"))
    nb.should end_with("--B--\r\n")
  end

  it "does not inject multipart when the Content-Type has no boundary" do
    body = "raw-body-without-boundary"
    base = "POST /u HTTP/1.1\r\nHost: h\r\nContent-Type: multipart/form-data\r\nContent-Length: #{body.bytesize}\r\n\r\n#{body}"
    res = M::Inject.apply(req(base), M::Location::Multipart, [{"p", "v"}])
    text(res).should_not contain(%(name="p"))
  end

  it "rejects invalid multipart field names" do
    body = "--B\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\n1\r\n--B--\r\n"
    base = "POST /u HTTP/1.1\r\nHost: h\r\nContent-Type: multipart/form-data; boundary=B\r\nContent-Length: #{body.bytesize}\r\n\r\n#{body}"
    res = M::Inject.apply(req(base), M::Location::Multipart,
      [{"ok", "v"}, {"bad\"", "v"}, {"bad;", "v"}, {"a\r\nb", "v"}, {"", "v"}])
    nb = text(body_of(res))
    nb.should contain(%(name="ok"))
    nb.should_not contain("bad")
    nb.scan(/Content-Disposition/).size.should eq(2) # original `a` + injected `ok`
  end

  it "adds header lines before the blank line" do
    res = M::Inject.apply(req("GET /a HTTP/1.1\r\nHost: h\r\n\r\n"), M::Location::Headers, [{"X-Test", "1"}])
    text(res).should eq("GET /a HTTP/1.1\r\nHost: h\r\nX-Test: 1\r\n\r\n")
  end

  it "rejects forbidden/invalid header names" do
    res = M::Inject.apply(req("GET /a HTTP/1.1\r\nHost: h\r\n\r\n"), M::Location::Headers,
      [{"Host", "evil"}, {"bad name", "x"}, {"Content-Length", "9"}])
    text(res).should eq("GET /a HTTP/1.1\r\nHost: h\r\n\r\n")
  end

  # A mixed `\n\r\n` head splits on `\n`, so the CRLF Cookie line keeps its own CR.
  it "keeps a CRLF Cookie line's terminator on a mixed head" do
    res = M::Inject.apply(req("GET / HTTP/1.1\r\nCookie: a=b\r\nX: y\n\r\nBODY"), M::Location::Cookies, [{"zz", "1"}])
    text(res).should eq("GET / HTTP/1.1\r\nCookie: a=b; zz=1\r\nX: y\n\r\nBODY")
  end

  it "extends an existing Cookie header" do
    res = M::Inject.apply(req("GET /a HTTP/1.1\r\nHost: h\r\nCookie: s=1\r\n\r\n"), M::Location::Cookies, [{"p", "v"}])
    text(res).should contain("Cookie: s=1; p=v")
  end

  it "adds a Cookie header when none exists" do
    res = M::Inject.apply(req("GET /a HTTP/1.1\r\nHost: h\r\n\r\n"), M::Location::Cookies, [{"p", "v"}])
    text(res).should contain("Cookie: p=v")
  end

  it "strips CR/LF from injected header values (smuggling guard)" do
    res = M::Inject.apply(req("GET /a HTTP/1.1\r\nHost: h\r\n\r\n"), M::Location::Headers, [{"X-Test", "a\r\nEvil: 1"}])
    text(res).should eq("GET /a HTTP/1.1\r\nHost: h\r\nX-Test: aEvil: 1\r\n\r\n")
  end

  # `apply_with_spans` must return the byte ranges of the INJECTED name/value in the FINAL
  # bytes so a send seam marks them verbatim (mirrors Fuzz::Job#payload_spans). If the spans
  # were wrong the covered text would not equal the injected content, and a `$NAME` in a
  # wordlist term would expand to a live session credential on the wire. Seed bytes must never
  # be covered. The Content-Length-syncing locations (form/json/multipart) deliberately cross a
  # digit boundary so the span-shift-across-sync path is exercised.
  describe "#apply_with_spans span coverage" do
    it "query: spans cover exactly the injected pair, seed excluded" do
      bytes, spans = M::Inject.apply_with_spans(
        req("GET /a?seedq=SEEDVAL HTTP/1.1\r\nHost: h\r\n\r\n"), M::Location::Query, [{"pMINE", "vCANARY"}])
      spans.should_not be_empty
      covered(bytes, spans).should eq("pMINE=vCANARY")
    end

    it "form: spans cover the injected pair after Content-Length resync (digit shift)" do
      # body "x=1" (CL 3) → +"&pMINE=vCANARY" → CL "17": the 1→2 digit growth shifts every
      # body offset by one, which the span must follow.
      base = "POST /a HTTP/1.1\r\nHost: h\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: 3\r\n\r\nx=1"
      bytes, spans = M::Inject.apply_with_spans(req(base), M::Location::Form, [{"pMINE", "vCANARY"}], add_cl_when_missing: false)
      text(bytes).should contain("Content-Length: 17")
      covered(bytes, spans).should eq("pMINE=vCANARY")
    end

    it "json: spans cover the injected key/value after reserialize + resync" do
      base = "POST /a HTTP/1.1\r\nHost: h\r\nContent-Type: application/json\r\nContent-Length: 9\r\n\r\n{\"a\":\"1\"}"
      bytes, spans = M::Inject.apply_with_spans(req(base), M::Location::Json, [{"pMINE", "vCANARY"}])
      spans.should_not be_empty
      covered(bytes, spans).should eq("\"pMINE\":\"vCANARY\"")
      cov = covered(bytes, spans)
      cov.should_not contain("\"a\"")
    end

    it "json: an injected key hitting every object node yields one span per node" do
      base = "POST /a HTTP/1.1\r\nHost: h\r\nContent-Type: application/json\r\nContent-Length: 25\r\n\r\n{\"a\":{\"b\":1},\"c\":2}"
      bytes, spans = M::Inject.apply_with_spans(req(base), M::Location::Json, [{"pMINE", "vCANARY"}])
      spans.size.should eq(2) # root object + nested {"b":1}
      spans.each { |(a, b)| String.new(bytes[a, b - a]).should eq("\"pMINE\":\"vCANARY\"") }
    end

    # As the engine sends it: real canaries, more than one name, more than one node.
    it "json: real canary values still yield exactly the per-node fragment spans" do
      c1 = M::Canary.fresh
      c2 = M::Canary.fresh
      base = "POST /a HTTP/1.1\r\nHost: h\r\nContent-Type: application/json\r\nContent-Length: 19\r\n\r\n{\"a\":{\"b\":1},\"c\":2}"
      # A `$`-carrying candidate name is exactly what the spans protect from binding expansion.
      bytes, spans = M::Inject.apply_with_spans(req(base), M::Location::Json, [{"p$NAME", c1}, {"q", c2}])
      # 2 candidates × 2 object nodes (root + nested {"b":1}) = 4 spans.
      spans.size.should eq(4)
      covered = spans.map { |(a, b)| String.new(bytes[a, b - a]) }
      covered.count("\"p$NAME\":\"#{c1}\"").should eq(2)
      covered.count("\"q\":\"#{c2}\"").should eq(2)
      # The `$`-carrying candidate is inside a span, so a send seam leaves it literal.
      covered.all? { |s| !s.includes?("$NAME") || s == "\"p$NAME\":\"#{c1}\"" }.should be_true
    end

    # The by-canary scan finds a fragment by its canary tail, so a canary-shaped token that is
    # ALREADY in the body — or one that happens to equal an injected value — must not become a
    # phantom span. The full-fragment verify is what keeps that honest.
    it "json: a canary-shaped token in the seed body is not mistaken for an injected span" do
      c = M::Canary.fresh
      # The seed already carries the very value we inject, as a pre-existing field's value.
      body = "{\"seed\":\"#{c}\"}"
      base = "POST /a HTTP/1.1\r\nHost: h\r\nContent-Type: application/json\r\nContent-Length: #{body.bytesize}\r\n\r\n#{body}"
      bytes, spans = M::Inject.apply_with_spans(req(base), M::Location::Json, [{"cand", c}])
      spans.size.should eq(1) # only the injected "cand":"<c>", not the seed's "seed":"<c>"
      String.new(bytes[spans[0][0], spans[0][1] - spans[0][0]]).should eq("\"cand\":\"#{c}\"")
    end

    # A malformed (non-parsing) body takes the byte-splice road, and one ENDING in a bare
    # canary-shaped token that also equals the injected value put that token at the very end of
    # the body — one byte short of the fragment's closing quote. The by-canary scan must not read
    # past the body there (it would raise IndexError); it skips it, exactly as the fragment
    # search does. `--flow` mines captured bodies, so an adversarial capture can reach this.
    it "json: a trailing canary-shaped token in a malformed body does not read past the body" do
      c = M::Canary.fresh
      body = "{\"x\":1 #{c}" # no closing brace → splice road; body ends in a bare canary token
      base = "POST /a HTTP/1.1\r\nHost: h\r\nContent-Type: application/json\r\nContent-Length: #{body.bytesize}\r\n\r\n#{body}"
      bytes, spans = M::Inject.apply_with_spans(req(base), M::Location::Json, [{"cand", c}])
      spans.size.should eq(1) # only the spliced "cand":"<c>", not the trailing bare token
      String.new(bytes[spans[0][0], spans[0][1] - spans[0][0]]).should eq("\"cand\":\"#{c}\"")
    end

    it "multipart: spans cover the injected part (name and value), seed part excluded" do
      base = "POST /a HTTP/1.1\r\nHost: h\r\nContent-Type: multipart/form-data; boundary=BB\r\nContent-Length: 40\r\n\r\n--BB\r\nContent-Disposition: form-data; name=\"seedm\"\r\n\r\nSEEDVAL\r\n--BB--\r\n"
      bytes, spans = M::Inject.apply_with_spans(req(base), M::Location::Multipart, [{"pMINE", "vCANARY"}])
      spans.should_not be_empty
      cov = covered(bytes, spans)
      cov.should contain("name=\"pMINE\"")
      cov.should contain("vCANARY")
      cov.should_not contain("seedm")
      cov.should_not contain("SEEDVAL")
    end

    it "headers: spans cover the injected header line, not the seed head" do
      bytes, spans = M::Inject.apply_with_spans(
        req("GET /a HTTP/1.1\r\nHost: h\r\n\r\n"), M::Location::Headers, [{"X-Mine", "vCANARY"}])
      covered(bytes, spans).should eq("X-Mine: vCANARY")
    end

    it "headers: one span per injected header, filtered names produce none" do
      bytes, spans = M::Inject.apply_with_spans(
        req("GET /a HTTP/1.1\r\nHost: h\r\n\r\n"), M::Location::Headers,
        [{"X-One", "1"}, {"Content-Length", "9"}, {"X-Two", "2"}]) # CL is a forbidden name → dropped
      spans.size.should eq(2)
      covered(bytes, spans).should eq("X-One: 1X-Two: 2")
    end

    it "cookies: spans cover the appended cookie on an existing Cookie header" do
      bytes, spans = M::Inject.apply_with_spans(
        req("GET /a HTTP/1.1\r\nHost: h\r\nCookie: s=1\r\n\r\n"), M::Location::Cookies, [{"pMINE", "vCANARY"}])
      covered(bytes, spans).should eq("pMINE=vCANARY")
      text(bytes).should contain("Cookie: s=1; pMINE=vCANARY") # byte-exact, unchanged from before
    end

    it "cookies: spans cover a freshly added Cookie header's value" do
      bytes, spans = M::Inject.apply_with_spans(
        req("GET /a HTTP/1.1\r\nHost: h\r\n\r\n"), M::Location::Cookies, [{"pMINE", "vCANARY"}])
      covered(bytes, spans).should eq("pMINE=vCANARY")
    end

    it "returns no spans when nothing is injected" do
      bytes, spans = M::Inject.apply_with_spans(
        req("GET /a HTTP/1.1\r\nHost: h\r\n\r\n"), M::Location::Query, [] of {String, String})
      spans.should be_empty
    end
  end
end

describe Gori::Miner::Detect do
  it "offers json only for a JSON object body" do
    base = "POST /a HTTP/1.1\r\nHost: h\r\nContent-Type: application/json\r\nContent-Length: 7\r\n\r\n{\"a\":1}"
    appl = M::Detect.detect(req(base))
    appl.applicable.should contain(M::Location::Json)
    appl.default.should contain(M::Location::Json)
    appl.default.should_not contain(M::Location::Headers)
  end

  it "does NOT offer json for an application/json body that is not valid UTF-8" do
    # `JSON::Any` cannot hold those bytes, so the location genuinely does not apply. Saying so
    # here is what makes `gori run mine` name it skipped (warn_mine_locations) for an operator
    # who asks for it with --locations, instead of the miner scrubbing the capture and sweeping
    # a request the operator never wrote.
    request, _ = binary_json_request(Bytes[0xff_u8, 0xfe_u8, 0x41_u8, 0x42_u8])
    appl = M::Detect.detect(request)
    appl.applicable.should_not contain(M::Location::Json)
    appl.default.should_not contain(M::Location::Json)
    appl.applicable.should contain(M::Location::Query)
  end

  it "offers form for a urlencoded body and not json" do
    base = "POST /a HTTP/1.1\r\nHost: h\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: 3\r\n\r\nx=1"
    appl = M::Detect.detect(req(base))
    appl.applicable.should contain(M::Location::Form)
    appl.applicable.should_not contain(M::Location::Json)
  end

  it "offers only query/cookies/headers for a bodyless GET" do
    appl = M::Detect.detect(req("GET /a HTTP/1.1\r\nHost: h\r\n\r\n"))
    appl.applicable.should eq([M::Location::Query, M::Location::Headers, M::Location::Cookies])
    appl.default.should eq([M::Location::Query])
  end

  it "offers multipart (applicable, default OFF) for a multipart/form-data body" do
    body = "--B\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\n1\r\n--B--\r\n"
    base = "POST /u HTTP/1.1\r\nHost: h\r\nContent-Type: multipart/form-data; boundary=B\r\nContent-Length: #{body.bytesize}\r\n\r\n#{body}"
    appl = M::Detect.detect(req(base))
    appl.applicable.should contain(M::Location::Multipart)
    appl.default.should_not contain(M::Location::Multipart)
    appl.applicable.should_not contain(M::Location::Form)
    appl.applicable.should_not contain(M::Location::Json)
  end

  it "does not offer multipart without an extractable boundary" do
    base = "POST /u HTTP/1.1\r\nHost: h\r\nContent-Type: multipart/form-data\r\nContent-Length: 3\r\n\r\nabc"
    M::Detect.detect(req(base)).applicable.should_not contain(M::Location::Multipart)
  end

  it "offers json for a JSON array-of-objects body" do
    base = "POST /a HTTP/1.1\r\nHost: h\r\nContent-Type: application/json\r\nContent-Length: 9\r\n\r\n[{\"a\":1}]"
    M::Detect.detect(req(base)).applicable.should contain(M::Location::Json)
  end

  it "does not offer json for an array of scalars or a scalar root" do
    scalars = "POST /a HTTP/1.1\r\nHost: h\r\nContent-Type: application/json\r\nContent-Length: 7\r\n\r\n[1,2,3]"
    M::Detect.detect(req(scalars)).applicable.should_not contain(M::Location::Json)
    scalar = "POST /a HTTP/1.1\r\nHost: h\r\nContent-Type: application/json\r\nContent-Length: 3\r\n\r\n\"x\""
    M::Detect.detect(req(scalar)).applicable.should_not contain(M::Location::Json)
  end
end

# A candidate name the request already carries is a VISIBLE parameter, and at Json injecting it
# OVERWRITES the operator's own value. `Engine#valid_names_for` drops these; this is the set it
# drops them by.
describe "Gori::Miner::Inject.existing_names" do
  it "reads query keys, URL-DECODED so they compare against a raw wordlist name" do
    base = req("GET /a?q=hi&v%2Fx=1&empty&=nokey HTTP/1.1\r\nHost: h\r\n\r\n")
    names = M::Inject.existing_names(base, M::Location::Query)
    names.should eq(Set{"q", "v/x", "empty"}) # a valueless key counts; a nameless pair does not
  end

  it "reads urlencoded form keys, and only when the body IS one" do
    body = "n=jay&role=admin"
    base = req("POST /a HTTP/1.1\r\nHost: h\r\nContent-Type: application/x-www-form-urlencoded\r\n" \
               "Content-Length: #{body.bytesize}\r\n\r\n#{body}")
    M::Inject.existing_names(base, M::Location::Form).should eq(Set{"n", "role"})
    json = req("POST /a HTTP/1.1\r\nHost: h\r\nContent-Type: application/json\r\nContent-Length: 9\r\n\r\n{\"n\":\"j\"}")
    M::Inject.existing_names(json, M::Location::Form).should be_empty
  end

  it "reads every object node's keys for json, nested and inside a root array" do
    body = %([{"id":1,"meta":{"tag":"x"}}])
    base = req("POST /a HTTP/1.1\r\nHost: h\r\nContent-Type: application/json\r\n" \
               "Content-Length: #{body.bytesize}\r\n\r\n#{body}")
    M::Inject.existing_names(base, M::Location::Json).should eq(Set{"id", "meta", "tag"})
  end

  # `user=x` beside `user[name]=jay` takes the place of what is in it.
  it "counts what holds a field as well as the field" do
    M::Inject.existing_names(req("GET /a?user[name]=jay&a[b][c]=1&Input.Email=x&ids[]=2&.x=1 HTTP/1.1\r\nHost: h\r\n\r\n"), M::Location::Query)
      .should eq(Set{"user[name]", "user", "a[b][c]", "a", "a[b]", "Input.Email", "Input", "ids[]", "ids", ".x"})
    M::Inject.existing_names(req("GET /a HTTP/1.1\r\nHost: h\r\nCookie: a.b=1; c[d]=2\r\n\r\n"), M::Location::Cookies).should eq(Set{"a.b", "c[d]"})
  end

  it "reads header field names down-cased, and cookie names verbatim" do
    base = req("GET /a HTTP/1.1\r\nHost: h\r\nX-Api-Key: k\r\nCookie: sid=1; Theme=dark\r\n\r\n")
    M::Inject.existing_names(base, M::Location::Headers).should contain("x-api-key")
    M::Inject.existing_names(base, M::Location::Cookies).should eq(Set{"sid", "Theme"})
  end

  # The multipart body routinely carries a binary part, so the scan is a BYTE-level line walk:
  # a `String` regex would raise on a subject that is not valid UTF-8, and a whole-body scan for
  # `name="` would read a match out of the file's own bytes.
  it "reads multipart field names past a binary part, and ignores filename=" do
    marker = Bytes[0xff_u8, 0xfe_u8, 0x00_u8, 0x10_u8]
    b = IO::Memory.new
    b << "--B\r\nContent-Disposition: form-data; name=\"note\"\r\n\r\nhi\r\n"
    b << "--B\r\nContent-Disposition: form-data; name=\"f\"; filename=\"x.bin\"\r\n\r\n"
    b.write(marker)
    b << "\r\n--B--\r\n"
    body = b.to_slice
    base = IO::Memory.new
    base << "POST /u HTTP/1.1\r\nHost: h\r\nContent-Type: multipart/form-data; boundary=B\r\n" \
            "Content-Length: #{body.size}\r\n\r\n"
    base.write(body)
    M::Inject.existing_names(base.to_slice, M::Location::Multipart).should eq(Set{"note", "f"})
  end

  # The stated invariant — it may test a name it could have skipped, never the reverse. A part
  # whose CONTENT is a pasted HTTP dump carries its own `Content-Disposition` line; reading that
  # as a field name would drop a genuinely hidden `admin` from the run and report it as
  # already-in-request.
  it "ignores a Content-Disposition line inside a part's CONTENT" do
    body = "--B\r\nContent-Disposition: form-data; name=\"report\"\r\n\r\n" \
           "here is the request I captured:\r\n" \
           "Content-Disposition: form-data; name=\"admin\"\r\n" \
           "\r\n--B--\r\n"
    base = req("POST /u HTTP/1.1\r\nHost: h\r\nContent-Type: multipart/form-data; boundary=B\r\n" \
               "Content-Length: #{body.bytesize}\r\n\r\n#{body}")
    M::Inject.existing_names(base, M::Location::Multipart).should eq(Set{"report"})
  end

  # Best-effort, and it fails in the SAFE direction: a body gori cannot parse yields nothing to
  # protect, so the miner tests a name it might have skipped — never the reverse.
  it "is empty for a body it cannot parse" do
    body = "not json at all"
    base = req("POST /a HTTP/1.1\r\nHost: h\r\nContent-Type: application/json\r\n" \
               "Content-Length: #{body.bytesize}\r\n\r\n#{body}")
    M::Inject.existing_names(base, M::Location::Json).should be_empty
  end
end

# The head/body boundary is `Env.head_body_separator`'s, as on the send path: a local
# LFLF/CRLFCRLF scan missed a `\n\r\n` terminator and read the whole request as head, so a
# Headers candidate landed after the body and a Form candidate was never injected at all.
describe "Gori::Miner::Inject on a mixed LF/CRLF head terminator" do
  it "injects into the head and the body, keeping the separator bytes verbatim" do
    base = "POST /a HTTP/1.1\nHost: h\nContent-Type: application/x-www-form-urlencoded\nContent-Length: 3\n\r\nx=1"
    text(M::Inject.apply(req(base), M::Location::Headers, [{"X-P", "v"}])).should eq(
      "POST /a HTTP/1.1\nHost: h\nContent-Type: application/x-www-form-urlencoded\nContent-Length: 3\nX-P: v\n\r\nx=1")
    text(M::Inject.apply(req(base), M::Location::Form, [{"p", "v"}])).should eq(
      "POST /a HTTP/1.1\nHost: h\nContent-Type: application/x-www-form-urlencoded\nContent-Length: 7\n\r\nx=1&p=v")
  end
end

# A run takes its request apart once and builds every probe from that.
describe "Gori::Miner::Inject::Seed" do
  it "builds probe after probe from one seed, each as if from the request itself" do
    json = %({"a":{"b":1},"c":[{}]})
    upload = "--B\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\n1\r\n--B--\r\n"
    {
      M::Location::Query     => {"text/plain", "x"},
      M::Location::Form      => {"application/x-www-form-urlencoded", "x=1"},
      M::Location::Multipart => {"multipart/form-data; boundary=B", upload},
      M::Location::Json      => {"application/json", json},
      M::Location::Headers   => {"text/plain", "x"},
      M::Location::Cookies   => {"text/plain", "x"},
    }.each do |loc, (type, body)|
      base = req("POST /a HTTP/1.1\r\nContent-Type: #{type}\r\nContent-Length: #{body.bytesize}\r\n\r\n#{body}")
      kept = base.dup
      seed = M::Inject::Seed.new(base)
      [[{"p", "v"}], [{"longer-name", "v" * 200}, {"q", "w"}], [{"p", "v"}]].each do |params|
        M::Inject.apply_with_spans(seed, loc, params).should eq(M::Inject.apply_with_spans(base, loc, params))
      end
      base.should eq(kept)
    end
  end

  it "hands the request back untouched when the location takes nothing" do
    base = req("POST /a HTTP/1.1\r\nContent-Type: text/plain\r\nContent-Length: 99\r\n\r\nhello")
    [M::Location::Form, M::Location::Multipart, M::Location::Json].each do |loc|
      M::Inject.apply_with_spans(base, loc, [{"p", "v"}]).should eq({base, [] of {Int32, Int32}})
    end
  end

  it "copies the body once per probe, whatever its size" do
    body = %({"blob":"#{"x" * 1_000_000}"})
    seed = M::Inject::Seed.new(req("POST /a HTTP/1.1\r\nContent-Type: application/json\r\n" \
                                   "Content-Length: #{body.bytesize}\r\n\r\n#{body}"))
    M::Inject.apply_with_spans(seed, M::Location::Json, [{"p", "v"}]) # the body is walked here
    before = GC.stats.total_bytes
    10.times { M::Inject.apply_with_spans(seed, M::Location::Json, [{"p", "v"}]) }
    (GC.stats.total_bytes - before).should be < 15_000_000
  end
end

describe "Gori::Miner::Inject.encoded_size" do
  it "is the size of the encoded name for every byte" do
    (0..255).each do |b|
      text = String.new(Bytes[b.to_u8])
      M::Inject.encoded_size(text).should eq(URI.encode_www_form(text).bytesize)
    end
    M::Inject.encoded_size("a b/é").should eq(URI.encode_www_form("a b/é").bytesize)
  end
end

describe "Gori::Miner::Inject.apply_value" do
  # The operator's bytes: what they do to the line is what is being tried.
  it "leaves a line break in the value alone" do
    get = req("GET /p HTTP/1.1\r\nHost: h\r\n\r\n")
    text(M::Inject.apply_value(get, M::Location::Headers, "X-Debug", "1\r\nX-Two: 2")).should contain("\r\nX-Debug: 1\r\nX-Two: 2\r\n")
    text(M::Inject.apply_value(get, M::Location::Cookies, "debug", "1\r\nX-Two: 2")).should contain("\r\nCookie: debug=1\r\nX-Two: 2\r\n")
  end

  it "writes a value that is not UTF-8 into a JSON body" do
    json = req("POST /p HTTP/1.1\r\nHost: h\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{}")
    text(M::Inject.apply_value(json, M::Location::Json, "q", "\xff")).should contain(%("q":"))
  end

  it "writes the value as each location carries it" do
    get = req("GET /p?a=1 HTTP/1.1\r\nHost: h\r\n\r\n")
    text(M::Inject.apply_value(get, M::Location::Query, "q", "a b")).should start_with("GET /p?a=1&q=a+b HTTP")
    text(M::Inject.apply_value(get, M::Location::Headers, "X-Debug", "1")).should contain("\r\nX-Debug: 1\r\n")

    json = req("POST /p HTTP/1.1\r\nHost: h\r\nContent-Type: application/json\r\nContent-Length: 7\r\n\r\n{\"a\":1}")
    {"1" => "1", "true" => "true", "null" => "null", "-1.5e3" => "-1.5e3",
     "a\r\nb" => %("a\\r\\nb"), "01" => %("01"), "True" => %("True"), "a\"b" => %("a\\"b"), "" => %("")}.each do |value, written|
      text(M::Inject.apply_value(json, M::Location::Json, "q", value)).should end_with(%({"a":1,"q":#{written}}))
    end
  end
end

# The cache-buster appends a gori-authored query param to the request line (P7: gori's OWN probe,
# not operator bytes being replayed) and reports the {at, delta} a span-carrying caller needs.
describe "Gori::Miner::Inject.cachebuster" do
  it "adds `?name=value` when the target has no query yet" do
    bytes, at, delta = M::Inject.cachebuster(req("GET /p HTTP/1.1\r\nHost: h\r\n\r\n"), "__gcb", "abc")
    text(bytes).should eq("GET /p?__gcb=abc HTTP/1.1\r\nHost: h\r\n\r\n")
    # `at` is just after the target; `delta` is the inserted length (`?__gcb=abc`).
    "GET /p".bytesize.should eq(at)
    delta.should eq("?__gcb=abc".bytesize)
  end

  it "joins an existing query with `&`" do
    bytes, _, _ = M::Inject.cachebuster(req("GET /p?a=1 HTTP/1.1\r\nHost: h\r\n\r\n"), "__gcb", "abc")
    text(bytes).should eq("GET /p?a=1&__gcb=abc HTTP/1.1\r\nHost: h\r\n\r\n")
  end

  it "percent-encodes the value and preserves a bare-LF request line" do
    bytes, _, _ = M::Inject.cachebuster(req("GET /p HTTP/1.1\nHost: h\n\n"), "__gcb", "a b")
    text(bytes).should eq("GET /p?__gcb=a+b HTTP/1.1\nHost: h\n\n")
  end

  it "leaves a request line that is not METHOD SP TARGET SP VERSION untouched, reporting {0, 0}" do
    base = req("GARBAGE-no-version\r\nHost: h\r\n\r\n")
    bytes, at, delta = M::Inject.cachebuster(base, "__gcb", "abc")
    bytes.should eq(base)
    at.should eq(0)
    delta.should eq(0)
  end
end

describe "Gori::Miner::Inject.containers" do
  containers = ->(query : String) do
    M::Inject.containers(req("GET /a?#{query} HTTP/1.1\r\nHost: h\r\n\r\n"), M::Location::Query).map(&.field("x"))
  end

  it "finds what the request keeps its fields in, the fullest first" do
    containers.call("q=1&filter[state]=open&user%5Bname%5D=a&user%5Bmail%5D=b").should eq(["user[x]", "filter[x]"])
    containers.call("Input.Email=a&Input.Password=b").should eq(["Input.x"])
    containers.call("data[User][name]=a").should eq(["data[User][x]"])
    containers.call("user[roles][]=a").should eq(["user[x]"])
    containers.call("a[x]=1&b[x]=1&b[y]=1&c[x]=1&c[y]=1&c[z]=1").should eq(["c[x]", "b[x]"])
  end

  it "takes one item of a list for all of them" do
    containers.call("items[0][id]=1&items[1][id]=2&items[2][id]=2").should eq(["items[0][x]"])
    containers.call("rows[0].name=1&rows[1].name=2").should eq(["rows[0].x"])
  end

  it "finds none in a list of values, in a plain name, and in what the framework reads for itself" do
    containers.call("ids[]=1&ids[0]=2&q=1&v1.2=x&.x=1&[y]=2&a[]b=3&javax.faces.ViewState=e1s1&%ff[a]=1").should be_empty
    M::Inject.containers(req("GET /a HTTP/1.1\r\nHost: h\r\nCookie: a.b=1\r\nX.Y: 1\r\n\r\n"), M::Location::Cookies).should be_empty
    M::Inject.containers(req("GET /a HTTP/1.1\r\nHost: h\r\nCookie: a.b=1\r\nX.Y: 1\r\n\r\n"), M::Location::Headers).should be_empty
  end

  # A dot or a bracket is in much that is no field of anything.
  it "finds none in text that is no list of fields" do
    ["https://www.example.com/a/b.html", "jquery.min.js&bootstrap.min.css", "joe@example.com", "https://a.test/b.c=1", "a b[c]=1", "#{"a" * 200}[b]=1"].each do |query|
      containers.call(query).should be_empty
    end
    json = %({"rows":[{"id":0,"host":"www.example.com"}],"note":"a=b.c"})
    form = req("POST /a HTTP/1.1\r\nHost: h\r\nContent-Type: application/x-www-form-urlencoded\r\n\r\n#{json}")
    M::Inject.containers(form, M::Location::Form).should be_empty
  end

  it "looks at a long body sent as one name once" do
    json = "[#{Array.new(9000) { |i| %({"a":"x.y#{i}"}) }.join(',')}]"
    form = req("POST /a HTTP/1.1\r\nHost: h\r\nContent-Type: application/x-www-form-urlencoded\r\n\r\n#{json}")
    started = Time.instant
    M::Inject.existing_names(form, M::Location::Form).size.should eq(1)
    (Time.instant - started).should be < 500.milliseconds
  end

  it "keeps the lines of a header whole whatever a name suggests" do
    seed = M::Inject::Seed.new(req("GET /a HTTP/1.1\r\nHost: h\r\n\r\n"))
    likely = M::LikelyValues.new(["tab"], nil, {"tab" => {"a\r\nX: y" => 1}})
    [M::Location::Headers, M::Location::Cookies].each do |location|
      String.new(M::Inject.apply_with_spans(seed.carrying(likely), location, [{"tab", "v1"}])[0]).should_not contain("\nX: y")
    end
    # The operator's own goes out as it is.
    String.new(M::Inject.apply_with_spans(seed.carrying("a\r\nX: y"), M::Location::Headers, [{"tab", "v1"}])[0]).should contain("\nX: y")
  end

  it "knows what a field is called in it" do
    user, input = M::Inject::Container.new("user[", "]"), M::Inject::Container.new("Input.", "")
    ["user[role]", "user[]", "user[a][b]", "user[role", "user]", "users[role]", "role", ""].map { |name| user.name_of(name) }
      .should eq(["role", nil, nil, nil, nil, nil, nil, nil])
    ["Input.IsAdmin", "Input.", "Input", "input.x"].map { |name| input.name_of(name) }.should eq(["IsAdmin", nil, nil, nil])
  end

  it "puts the names it adds inside, and marks them whole" do
    seed = M::Inject::Seed.new(req("GET /a?user[name]=jay HTTP/1.1\r\nHost: h\r\n\r\n"))
      .within({M::Location::Query => M::Inject::Container.new("user[", "]")})
    bytes, spans = M::Inject.apply_with_spans(seed, M::Location::Query, [{"role", "v1"}])
    line = String.new(bytes).lines.first
    line.should eq("GET /a?user[name]=jay&user%5Brole%5D=v1 HTTP/1.1")
    spans.map { |(from, to)| String.new(bytes[from...to]) }.join('|').should contain("user%5Brole%5D")
    # What each name suggests goes by the name, and not by what holds it.
    likely = seed.carrying(M::LikelyValues.new(["role"]))
    String.new(M::Inject.apply_with_spans(likely, M::Location::Query, [{"role", "v1"}])[0]).lines.first
      .should eq("GET /a?user[name]=jay&user%5Brole%5D=admin HTTP/1.1")
  end
end
