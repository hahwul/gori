require "../../spec_helper"

include Gori::Proxy::Codec

private def bytes(str : String) : Bytes
  str.to_slice
end

# An IO whose `peek` hands back at most `window` bytes — the shape a socket's read buffer has
# when a head arrives in more than one segment. `pos` is how much the reader CONSUMED, which
# is what pins "no over-read" independently of what came back.
private class WindowedIO < IO
  getter pos = 0

  def initialize(@data : Bytes, @window : Int32)
  end

  def peek : Bytes
    @data[@pos, Math.min(@window, @data.size - @pos)]
  end

  def skip(bytes_count : Int) : Nil
    @pos += bytes_count
  end

  def read(slice : Bytes) : Int32
    n = Math.min(slice.size, @data.size - @pos)
    @data[@pos, n].copy_to(slice[0, n])
    @pos += n
    n
  end

  def write(slice : Bytes) : Nil
    raise NotImplementedError.new("write")
  end
end

# An IO with no `peek` at all (the base `IO#peek` returns nil), like `PrefixIO`: the reader
# must fall back to the byte-at-a-time loop and answer identically.
private class NoPeekIO < IO
  getter pos = 0

  def initialize(@data : Bytes)
  end

  def read(slice : Bytes) : Int32
    n = Math.min(slice.size, @data.size - @pos)
    @data[@pos, n].copy_to(slice[0, n])
    @pos += n
    n
  end

  def write(slice : Bytes) : Nil
    raise NotImplementedError.new("write")
  end
end

describe Gori::Proxy::Codec::Http1 do
  describe ".parse_request_head" do
    it "keeps empty fields, opaque bytes and the first three tokens of a long line" do
      ["GET  HTTP/1.1", "get / HTTP/1.0", "POST /\xff ", "X /café HTTP/2", "  ",
       "GET /a b " + "extra " * 10_000].each do |line|
        raw = bytes(line + "\r\nHost: example.org\r\n\r\n")
        req = Http1.parse_request_head(raw)
        fields = line.split(' ')
        {req.method, req.target, req.version}.should eq({fields[0], fields[1], fields[2]})
        req.malformed?.should eq(fields.size != 3)
        Http1.parse_request_line(raw).should eq({req.method, req.target, req.malformed?})
        Http1.serialize_head(req).should eq(raw)
      end
    end

    it "skips isolated CRs while looking for the end of a strict header line" do
      req = Http1.parse_request_head(bytes("GET / HTTP/1.1\r\nX: a\rb\r\r\nY: c\r\n\r\n"))
      req.headers.get?("X").should eq("a\rb")
      req.headers.get?("Y").should eq("c")
    end

    it "parses request-line and headers as projections" do
      raw = bytes("GET /search?q=test HTTP/1.1\r\nHost: acme.test\r\nAccept: */*\r\n\r\n")
      req = Http1.parse_request_head(raw)

      req.method.should eq("GET")
      req.target.should eq("/search?q=test")
      req.version.should eq("HTTP/1.1")
      req.host?.should eq("acme.test")
      req.headers.get?("accept").should eq("*/*") # case-insensitive lookup
      req.malformed?.should be_false
    end

    it "preserves byte-exact raw_head (P7) so serialize == original" do
      raw = bytes("POST /api HTTP/1.1\r\nHost: x\r\nX-Weird:  spaced  \r\nContent-Length: 0\r\n\r\n")
      req = Http1.parse_request_head(raw)

      req.raw_head.should eq(raw)
      Http1.serialize_head(req).should eq(raw)
    end

    it "preserves header order and original casing in the projection" do
      raw = bytes("GET / HTTP/1.1\r\nHost: a\r\nX-Foo: 1\r\nx-foo: 2\r\n\r\n")
      req = Http1.parse_request_head(raw)

      names = req.headers.entries.map(&.name)
      names.should eq(["Host", "X-Foo", "x-foo"])
      req.headers.get_all("X-Foo").should eq(["1", "2"]) # both, wire order
      req.headers.get?("x-foo").should eq("2")           # last wins
    end

    it "captures-not-rejects a malformed request-line (P7)" do
      raw = bytes("GET\r\nHost: a\r\n\r\n") # only one token on the start line
      req = Http1.parse_request_head(raw)

      req.malformed?.should be_true
      req.raw_head.should eq(raw) # truth preserved regardless
    end

    it "exposes the verbatim request-line via #request_line for a mis-sliced line (R1-4)" do
      raw = bytes("GET /a b HTTP/1.1\r\nHost: a\r\n\r\n") # unencoded space => 4 tokens
      req = Http1.parse_request_head(raw)

      req.malformed?.should be_true
      req.target.should eq("/a") # split(' ') mis-slices target/version
      req.version.should eq("b")
      req.request_line.should eq("GET /a b HTTP/1.1")                                                    # honest whole line, trailing CR stripped
      Http1.parse_request_head(bytes("GET / HTTP/1.1\r\n\r\n")).request_line.should eq("GET / HTTP/1.1") # common path
    end

    it "flags the RFC 7540 h2 client preface as malformed despite its well-formed 3-token shape" do
      # "PRI * HTTP/2.0" splits into exactly 3 tokens like a normal request-line, so the
      # generic `parts.size != 3` rule alone would accept it. This is the exact literal an
      # h2/gRPC client sends first — forced onto this HTTP/1.1 parser by the deliberate
      # ALPN downgrade while Intercept/Sandbox/Match&Replace is active (Tunnel#intercept) —
      # and must be recognized so the caller can reject the connection instead of treating
      # it as a real "PRI *" request.
      raw = bytes("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n")
      req = Http1.parse_request_head(raw)

      req.method.should eq("PRI")
      req.target.should eq("*")
      req.version.should eq("HTTP/2.0")
      req.malformed?.should be_true
      Http1.h2_preface?(req).should be_true
    end

    it "does not flag an ordinary request as the h2 preface" do
      raw = bytes("GET / HTTP/2.0\r\nHost: a\r\n\r\n")
      req = Http1.parse_request_head(raw)

      req.malformed?.should be_false
      Http1.h2_preface?(req).should be_false
    end

    it "projects the request-line from the first non-blank line, keeping the head malformed" do
      # RFC 9112 §2.2: a server may ignore blank lines before the request-line, so the origin
      # reads a HEAD here; a method of "" framed its response by Content-Length.
      ["\r\nHEAD /x HTTP/1.1\r\nHost: h\r\n\r\n", "\r\n\r\nHEAD /x HTTP/1.1\r\nHost: h\r\n\r\n",
       "\nHEAD /x HTTP/1.1\r\nHost: h\r\n\r\n"].each do |head|
        raw = bytes(head)
        req = Http1.parse_request_head(raw)
        {req.method, req.target, req.version}.should eq({"HEAD", "/x", "HTTP/1.1"})
        req.host?.should eq("h")
        req.malformed?.should be_true
        req.raw_head.should eq(raw) # the blank lines stay on the record and the wire (P7)
        req.request_line.should eq("HEAD /x HTTP/1.1")
        Http1.parse_request_line(raw).should eq({"HEAD", "/x", true})
      end
    end

    it "keeps an absolute-form target behind a blank line on the client's own bytes" do
      # The forward path cuts an absolute-form target to origin form only where it can splice
      # the request-line in place; behind a blank line it forwards the client's head unchanged.
      # The target's colon comes after the SP that ends the method, so this is a request-line.
      req = Http1.parse_request_head(bytes("\r\nGET http://h.test/p HTTP/1.1\r\nHost: h.test\r\n\r\n"))
      {req.method, req.target, req.version}.should eq({"GET", "http://h.test/p", "HTTP/1.1"})
      req.host?.should eq("h.test")
      Http1.origin_form_head(req).should eq(req.raw_head)
    end

    it "reads a header field behind a blank line as an EMPTY request-line and keeps its header" do
      # `\r\nHost: h` is an empty request-line, a shape a tester sends on purpose: reading
      # `Host: h` as the request-line would take the Host a forward proxy routes it by.
      {"\r\nHost: h\r\nX-A: 1\r\n\r\n" => "h", "\r\nHost:h\r\nX-A: 1\r\n\r\n" => "/"}.each do |head, gated|
        raw = bytes(head)
        req = Http1.parse_request_head(raw)
        {req.method, req.target, req.version}.should eq({"", "", ""})
        req.host?.should eq("h")
        req.headers.get?("X-A").should eq("1")
        req.malformed?.should be_true
        req.raw_head.should eq(raw)
        req.request_line.should eq("")
        Http1.parse_request_line(raw).should eq({"", "", true})
        Http1.authored_projection(raw).should eq({"", "", ""})
        # The gate reads the line's own second token, not the parse's empty request-line.
        Http1.gate_target(req).should eq(gated)
      end
    end

    it "gates a header-shaped line behind a blank line on that line's own target" do
      # The parse calls `X:y /admin HTTP/1.1` a header under an empty request-line. An origin
      # that skips the blank line reads a request for /admin, so that is what the gate judges.
      raw = bytes("\r\nX:y /admin HTTP/1.1\r\nHost: h.test\r\n\r\n")
      req = Http1.parse_request_head(raw)
      req.target.should eq("")
      Http1.gate_target(req).should eq("/admin")
      Http1.request_target_line(raw).should eq("/admin")
    end
  end

  describe ".parse_request_line" do
    it "mirrors parse_request_head's malformed verdict for the h2 preface" do
      raw = bytes("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n")
      method, target, malformed = Http1.parse_request_line(raw)

      method.should eq("PRI")
      target.should eq("*")
      malformed.should be_true
    end
  end

  # The recorders' projection (#1423): the same bytes must make the same row whether the proxy
  # captured them or a gori surface sent them.
  describe ".authored_projection" do
    it "reads a well-formed line, CRLF or bare-LF, as its three tokens" do
      Http1.authored_projection(bytes("GET /a?x=1 HTTP/1.1\r\nHost: h\r\n\r\n"))
        .should eq({"GET", "/a?x=1", "HTTP/1.1"})
      # A bare LF is the operator's `verbatim` payload, not an unframable line: the strict
      # CRLF scan would read `HTTP/1.1\nHost:` as a fourth token and call it malformed.
      Http1.authored_projection(bytes("GET /lf HTTP/1.1\nHost: h\n\n"))
        .should eq({"GET", "/lf", "HTTP/1.1"})
    end

    it "files a line split(' ') cannot frame as the verbatim line with no version" do
      Http1.authored_projection(bytes("GET  /echo?x=1   HTTP/1.1\r\nHost: h\r\n\r\n"))
        .should eq({"GET", "GET  /echo?x=1   HTTP/1.1", ""})
      Http1.authored_projection(bytes("POST /a b HTTP/1.1\nHost: h\n\n"))
        .should eq({"POST", "POST /a b HTTP/1.1", ""})
      Http1.authored_projection(bytes("GET /p\r\n\r\n")).should eq({"GET", "GET /p", ""})
      Http1.authored_projection(bytes("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"))
        .should eq({"PRI", "PRI * HTTP/2.0", ""})
      Http1.authored_projection(bytes("")).should eq({"", "", ""})
    end

    it "agrees with the proxy's stored projection on every CRLF head" do
      [
        "GET /a HTTP/1.1", "GET  /echo?x=1   HTTP/1.1", "POST /a b HTTP/1.1", "GET /p",
        "PRI * HTTP/2.0", " GET / HTTP/1.1", "GET\t/a HTTP/1.1", "GET /a\tb HTTP/1.1",
        "GET http://h/x HTTP/1.0", "GET", "", "\r\nHEAD /x HTTP/1.1", "\r\nHost: x",
        "\r\nGET http://h/x HTTP/1.1",
      ].each do |line|
        raw = bytes("#{line}\r\nHost: h\r\n\r\n")
        stored = Gori::FlowMapper.request(Http1.parse_request_head(raw),
          scheme: "http", host: "h", port: 80, created_at: 0_i64,
          source: Gori::FlowSource::Kind::Proxy)
        Http1.authored_projection(raw)
          .should eq({stored.method, stored.target, stored.http_version}), line.inspect
      end
    end
  end

  it "parses just three ASCII status digits and preserves the reason bytes" do
    {"200" => 200, "007" => 7, "000" => 0, "20" => 0, "2000" => 0, "２00" => 0, "2\xff0" => 0}.each do |token, code|
      raw = bytes("HTTP/1.1 #{token}  두 단어\xff\r\n\r\n")
      resp = Http1.parse_response_head(raw)
      {resp.status, resp.malformed?, resp.reason}.should eq({code, code == 0, " 두 단어\xff"})
      Http1.serialize_head(resp).should eq(raw)
    end
  end

  describe ".parse_response_head" do
    it "parses status-line and headers" do
      raw = bytes("HTTP/1.1 404 Not Found\r\nContent-Length: 9\r\n\r\n")
      resp = Http1.parse_response_head(raw)

      resp.version.should eq("HTTP/1.1")
      resp.status.should eq(404)
      resp.reason.should eq("Not Found")
      resp.headers.get?("content-length").should eq("9")
      resp.malformed?.should be_false
    end

    it "handles an empty reason phrase" do
      raw = bytes("HTTP/1.1 204 \r\n\r\n")
      resp = Http1.parse_response_head(raw)
      resp.status.should eq(204)
      resp.reason.should eq("")
      resp.malformed?.should be_false
    end

    it "accepts a status line with no reason phrase at all" do
      resp = Http1.parse_response_head(bytes("HTTP/1.1 200\r\n\r\n"))
      resp.status.should eq(200)
      resp.malformed?.should be_false
    end

    it "keeps a nonnumeric status token malformed and preserves its reason and bytes" do
      raw = bytes("HTTP/1.1 204x Odd\r\nContent-Length: 4\r\n\r\n")
      resp = Http1.parse_response_head(raw)

      resp.status.should eq(0)
      resp.reason.should eq("Odd")
      resp.malformed?.should be_true
      resp.raw_head.should eq(raw)
    end

    # The h2 capture path spells its synthesized version `HTTP/2` (no minor), and this
    # predicate is shared, so the check is the `HTTP/` name and not a `\d.\d` match.
    it "accepts the HTTP/2 projection's version" do
      Http1.parse_response_head(bytes("HTTP/2 200\r\n\r\n")).malformed?.should be_false
    end

    # A body that over-ran its Content-Length leaves its tail in front of the NEXT response
    # on a reused upstream. `split(' ')` finds "200" in the second field either way, so this
    # used to parse as a clean 200 with a version of "…threeHTTP/1.1".
    it "flags a status line with junk in front of the version" do
      raw = bytes("s-body-is-way-longer-than-threeHTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n")
      resp = Http1.parse_response_head(raw)
      resp.status.should eq(200)     # the projection still says what it read …
      resp.malformed?.should be_true # … and now says it is not to be trusted
      resp.raw_head.should eq(raw)   # bytes untouched either way (P7)
    end

    it "flags a start-line that is not HTTP at all" do
      Http1.parse_response_head(bytes("ICY 200 OK\r\n\r\n")).malformed?.should be_true
      Http1.parse_response_head(bytes("+OK POP3 ready\r\n\r\n")).malformed?.should be_true
    end

    # A STORED head that `read_response_head_result` ended on a bare-LF blank line. Every
    # reader of stored bytes (Probe, export, evidence, bindings, MCP) goes through this parse,
    # so it has to yield the status and headers here or those features see an empty head.
    it "reads a bare-LF-terminated head on LF, keeping the bytes as they are" do
      raw = bytes("HTTP/1.1 200 OK\nContent-Type: text/plain\nX-Two: b\n\n")
      resp = Http1.parse_response_head(raw)
      resp.malformed?.should be_false
      resp.version.should eq("HTTP/1.1")
      resp.status.should eq(200)
      resp.reason.should eq("OK")
      resp.headers.get?("Content-Type").should eq("text/plain")
      resp.headers.get?("X-Two").should eq("b")
      resp.headers.size.should eq(2)
      resp.raw_head.should eq(raw) # P7: nothing rewritten to CRLF
    end

    it "drops the CR of a CRLF line inside a head that a bare LF ends" do
      ["HTTP/1.1 404 Not Found\r\nContent-Length: 3\r\n\n",
       "HTTP/1.1 404 Not Found\nContent-Length: 3\n\r\n"].each do |head|
        resp = Http1.parse_response_head(bytes(head))
        resp.status.should eq(404)
        resp.reason.should eq("Not Found")
        resp.headers.get?("Content-Length").should eq("3")
        resp.headers.size.should eq(1)
      end
    end

    it "keeps the strict CRLF reading for a CRLFCRLF head with a bare LF inside it" do
      # `framing_ambiguous?` compares exactly this reading against a lenient one; a CRLF head
      # must still fold the line after a bare LF into the field above it.
      resp = Http1.parse_response_head(bytes("HTTP/1.1 200 OK\r\nX-Foo: a\nX-Bar: b\r\n\r\n"))
      resp.headers.get?("X-Bar").should be_nil
      resp.headers.get?("X-Foo").should eq("a\nX-Bar: b")
    end
  end

  describe ".lenient_status" do
    it "reads the code a lenient browser reads off a status line the strict parse rejects" do
      {
        "HTTP/1.1 204 No Content\r\n\r\n"       => 204,
        "HTTP/1.1  204 No Content\r\n\r\n"      => 204, # a doubled separator
        "http/1.1 204 No Content\r\n\r\n"       => 204, # the version in lower case
        "HTTP/1.1 204\tNo Content\r\n\r\n"      => 204, # a tab after the code
        "HTTP/1.1\t204 No Content\r\n\r\n"      => 204, # a tab after the version
        "HTTP/1.1 0204 No Content\r\n\r\n"      => 204, # leading zero
        "HTTP/1.1 204x\r\n\r\n"                 => 204, # digits, then junk
        "\r\nHTTP/1.1 304 Not Modified\r\n\r\n" => 304, # a blank line before it
        "HTTP/1.1 2x04 Odd\r\n\r\n"             => 2,
        " HTTP/1.1 204 No Content\r\n\r\n"      => 204, # a leading SP
        "\tHTTP/1.1 204 No Content\r\n\r\n"     => 204, # a leading HTAB
        "X HTTP/1.1 204 No Content\r\n\r\n"     => 204, # a junk byte and a space
        "XXXXHTTP/1.1 204 No Content\r\n\r\n"   => 204, # four junk bytes
        "XXXXXHTTP/1.1 204\r\n\r\n"             => 204, # five: Chrome reads none, refusing errs safe
        "HTTP 204 No Content\r\n\r\n"           => 204, # no slash, likewise
        "HTTPS/1.1 204 No Content\r\n\r\n"      => 204, # likewise
      }.each do |head, code|
        Http1.lenient_status(bytes(head)).should eq(code)
      end
    end

    it "finds no code where there is no version token or no digit" do
      ["HTTP/1.1 OK\r\n\r\n", "HTTP/1.1\r\n\r\n", "XXXXXXXXHTTP/1.1 204\r\n\r\n", "FOO/1.1 204\r\n\r\n",
       "X\r\nHTTP/1.1 204\r\n\r\n", "", "HTTP/1.1", "HTT"].each do |head|
        Http1.lenient_status(bytes(head)).should be_nil
      end
    end

    it "leaves the strict projection the capture records untouched" do
      resp = Http1.parse_response_head(bytes("HTTP/1.1  204 No Content\r\n\r\n"))
      resp.status.should eq(0)
      resp.malformed?.should be_true
    end
  end

  describe ".lf_terminated_head?" do
    it "is true only for a blank line a CRLF-only reader does not recognise" do
      Http1.lf_terminated_head?(bytes("HTTP/1.1 200 OK\n\n")).should be_true
      Http1.lf_terminated_head?(bytes("HTTP/1.1 200 OK\r\n\n")).should be_true
      Http1.lf_terminated_head?(bytes("HTTP/1.1 200 OK\n\r\n")).should be_true
      Http1.lf_terminated_head?(bytes("HTTP/1.1 200 OK\r\n\r\n")).should be_false
      Http1.lf_terminated_head?(bytes("HTTP/1.1 200 OK\r\nX: a\nY: b\r\n\r\n")).should be_false
      Http1.lf_terminated_head?(bytes("HTTP/1.1 200 OK\nContent-Length: 6\n\nsecond")).should be_false
      Http1.lf_terminated_head?(bytes("HTTP/1.1 200 OK\r\r\n")).should be_false
      Http1.lf_terminated_head?(bytes("\n")).should be_false
      # Blank lines alone are not a head: a stray `\n\n` before the next response is not one.
      Http1.lf_terminated_head?(bytes("\n\n")).should be_false
      Http1.lf_terminated_head?(bytes("\r\n\n")).should be_false
      Http1.lf_terminated_head?(bytes("\n\r\n")).should be_false
    end
  end

  describe ".response_lines" do
    it "reports the line model parse_response_head reads a head with" do
      crlf = Http1.response_lines(bytes("HTTP/1.1 200 OK\r\nA: 1\r\n\r\n"))
      {crlf.from, crlf.start_end, crlf.headers_at, crlf.lf}.should eq({0, 15, 17, false})
      lf = Http1.response_lines(bytes("HTTP/1.1 200 OK\nA: 1\n\n"))
      {lf.from, lf.start_end, lf.headers_at, lf.lf}.should eq({0, 15, 16, true})
      # Leading blank lines are skipped on the LF reading, as the reader skipped them.
      lead = Http1.response_lines(bytes("\r\nHTTP/1.1 200 OK\r\nA: 1\n\n"))
      {lead.from, lead.start_end, lead.headers_at, lead.lf}.should eq({2, 17, 19, true})
      Http1.response_lines(bytes("HTTP/1.1 200 OK")).headers_at.should be_nil
    end
  end

  describe ".response_head_end" do
    it "finds the earliest blank line of any shape, as the response reader does" do
      ["HTTP/1.1 200 OK\nA: 1\n\nbody\r\n\r\n", "HTTP/1.1 200 OK\r\nA: 1\r\n\r\nbody",
       "HTTP/1.1 200 OK\r\nA: 1\r\n\nbody"].each do |msg|
        Http1.response_head_end(bytes(msg)).should eq(msg.index("body"))
      end
      Http1.response_head_end(bytes("HTTP/1.1 200 OK\nA: 1")).should be_nil
    end
  end

  describe ".bare_lf?" do
    it "finds an LF with no CR before it, terminator or not" do
      Http1.bare_lf?(bytes("HTTP/1.1 200 OK\n\n")).should be_true
      Http1.bare_lf?(bytes("HTTP/1.1 200 OK\r\nX: a\nY: b\r\n\r\n")).should be_true
      Http1.bare_lf?(bytes("HTTP/1.1 200 OK\r\nX: a\r\n\r\n")).should be_false
    end
  end

  describe ".read_head" do
    it "reads exactly up to and including CRLFCRLF, leaving the body unread" do
      io = IO::Memory.new("GET / HTTP/1.1\r\nHost: a\r\n\r\nBODYBYTES")
      head = Http1.read_head(io).not_nil!

      String.new(head).should eq("GET / HTTP/1.1\r\nHost: a\r\n\r\n")
      io.gets_to_end.should eq("BODYBYTES") # nothing over-read
    end

    it "returns nil on clean EOF" do
      Http1.read_head(IO::Memory.new("")).should be_nil
    end

    # The read loop consumes whatever `IO#peek` is already holding rather than one byte at a
    # time (bench/head_read_bench.cr: it is most of the codec's per-head cost). Everything
    # below pins what that must not change — chiefly that it still stops ON the terminator,
    # because an over-read swallows the body's first octets and misframes the next message.
    describe "bulk (peeked) consumption" do
      raw = "GET / HTTP/1.1\r\nHost: a\r\nX: 1\r\n\r\n"

      it "stops exactly on the terminator at every peek window, including a straddled CRLFCRLF" do
        # A window of 1..4 splits the CRLFCRLF itself, which is the one thing a per-chunk scan
        # can miss: the terminator's earlier bytes are in `buf`, not in the chunk being scanned.
        [1, 2, 3, 4, 5, 7, 13, raw.bytesize].each do |window|
          io = WindowedIO.new("#{raw}BODYBYTES".to_slice, window)
          String.new(Http1.read_head(io).not_nil!).should eq(raw)
          io.pos.should eq(raw.bytesize) # nothing over-read: the body is untouched
        end
      end

      it "reads a head with no peek support one byte at a time, identically" do
        io = NoPeekIO.new("#{raw}BODYBYTES".to_slice)
        String.new(Http1.read_head(io).not_nil!).should eq(raw)
        io.pos.should eq(raw.bytesize)
      end

      it "drops an oversized head that never terminates, and keeps one that fits exactly" do
        big = "GET / HTTP/1.1\r\n#{"X: y\r\n" * 40}"
        Http1.read_head(WindowedIO.new(big.to_slice, 8), 64).should be_nil
        exact = "GET / HTTP/1.1\r\n\r\n"
        String.new(Http1.read_head(WindowedIO.new(exact.to_slice, 8), exact.bytesize).not_nil!).should eq(exact)
      end

      it "keeps EOF, oversize, and partial-head outcomes distinct with their bytes" do
        empty = Http1.read_head_result(WindowedIO.new(Bytes.new(0), 4))
        empty.state.should eq(Http1::HeadReadResult::State::Empty)
        empty.bytes.should be_empty

        big = "GET / HTTP/1.1\r\n#{"X: y\r\n" * 40}"
        oversized = Http1.read_head_result(WindowedIO.new(big.to_slice, 8), 64)
        oversized.state.should eq(Http1::HeadReadResult::State::TooLarge)
        oversized.bytes.size.should eq(64)

        partial = "GET / HTTP/1.1\r\n"
        incomplete = Http1.read_head_result(WindowedIO.new(partial.to_slice, 4))
        incomplete.state.should eq(Http1::HeadReadResult::State::Incomplete)
        incomplete.head?.should be_nil
        incomplete.failure_message("response head").should contain("ended before CRLFCRLF")
        String.new(incomplete.bytes).should eq(partial)
      end

      it "retains received response bytes when the head-completion deadline expires" do
        client, origin = stream_pair
        raw = "HTTP/1.1 200 OK\nContent-Length: 6\n\nsecond"
        begin
          client.write(raw.to_slice)
          client.flush
          result = Http1.read_head_result(origin, deadline: 50.milliseconds, timeout_sock: origin)

          result.state.should eq(Http1::HeadReadResult::State::TimedOut)
          String.new(result.bytes).should eq(raw)
          result.error.should be_a(Http1::HeadTimeout)
          result.error.as(Http1::HeadTimeout).received.should eq(raw.bytesize)
        ensure
          client.close
          origin.close
        end
      end

      it "returns what arrived when the peer EOFs mid-head, as the byte-at-a-time loop did" do
        partial = "GET / HTTP/1.1\r\n"
        String.new(Http1.read_head(WindowedIO.new(partial.to_slice, 4)).not_nil!).should eq(partial)
        Http1.read_head(WindowedIO.new(Bytes.new(0), 4)).should be_nil
      end
    end

    # `detect_non_http` (#729) decides on the FIRST non-blank byte and the loop stops there, so
    # `ClientConn#record_non_http` files the octet that decided and not whatever else happened
    # to be buffered behind it. The bulk path has to truncate at that byte for the same reason.
    describe "with detect_non_http" do
      it "stops on the deciding byte even when the whole preface is already buffered" do
        a, b = stream_pair
        begin
          a.write(Bytes[0x10, 0x0c, 0x00, 0x04, 0x4d, 0x51, 0x54, 0x54]) # MQTT CONNECT
          a.flush
          head = Http1.read_head(b, deadline: 5.seconds, timeout_sock: b, detect_non_http: true).not_nil!
          head.should eq(Bytes[0x10])
          Http1.looks_like_http_request?(head).should be_false
        ensure
          a.close; b.close
        end
      end

      it "keeps reading past the blank line RFC 7230 §3.5 permits before deciding" do
        a, b = stream_pair
        begin
          a.write("\r\n".to_slice)
          a.write(Bytes[0x16, 0x03, 0x01]) # a TLS ClientHello after the blank line
          a.flush
          head = Http1.read_head(b, deadline: 5.seconds, timeout_sock: b, detect_non_http: true).not_nil!
          head.should eq(Bytes[0x0d, 0x0a, 0x16])
        ensure
          a.close; b.close
        end
      end

      # "\r\n\r\n" is a COMPLETE head by RFC 7230 §3.5's leading-empty-line rule: it terminates
      # on its fourth octet, so whatever follows is the next message's business and was never
      # read. A bulk scan that looked past it would reject the connection as non-HTTP over a
      # byte the reader is not entitled to have seen.
      it "stops on a terminator that completes before any byte could be judged" do
        a, b = stream_pair
        begin
          a.write("\r\n\r\n".to_slice)
          a.write(Bytes[0x10, 0x0c]) # MQTT, on the far side of a head that is already over
          a.flush
          head = Http1.read_head(b, deadline: 5.seconds, timeout_sock: b, detect_non_http: true).not_nil!
          String.new(head).should eq("\r\n\r\n")
          Http1.looks_like_http_request?(head).should be_true # undecided, not a refusal
        ensure
          a.close; b.close
        end
      end

      it "reads a real head whole, terminator and all, and leaves the body" do
        a, b = stream_pair
        begin
          a.write("GET / HTTP/1.1\r\nHost: a\r\n\r\nBODY".to_slice)
          a.flush
          head = Http1.read_head(b, deadline: 5.seconds, timeout_sock: b, detect_non_http: true).not_nil!
          String.new(head).should eq("GET / HTTP/1.1\r\nHost: a\r\n\r\n")
          buf = Bytes.new(4)
          b.read_fully(buf)
          String.new(buf).should eq("BODY") # nothing over-read
        ensure
          a.close; b.close
        end
      end
    end
  end

  # The non-HTTP detector (#729). ONE signal: a binary first byte. Everything a tchar can start
  # is HTTP as far as this predicate goes — the malformed-request-line payloads below are the
  # reason (P7), and getting any of them wrong closes the connection on the operator's own test.
  describe ".read_response_head_result" do
    lf_heads = {"HTTP/1.1 200 OK\nContent-Type: text/plain\n\n",
                "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\n",
                "HTTP/1.1 200 OK\nContent-Type: text/plain\n\r\n",
                "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\n"}

    it "ends a head on a bare-LF blank line at every peek window, leaving the body unread" do
      lf_heads.each do |head|
        [1, 2, 3, 4, 5, 7, head.bytesize].each do |window|
          io = WindowedIO.new("#{head}body\n\nmore".to_slice, window)
          result = Http1.read_response_head_result(io)
          result.state.should eq(Http1::HeadReadResult::State::Complete)
          String.new(result.head?.not_nil!).should eq(head)
          io.pos.should eq(head.bytesize) # nothing over-read
        end
        io = NoPeekIO.new("#{head}body".to_slice)
        String.new(Http1.read_response_head_result(io).head?.not_nil!).should eq(head)
        io.pos.should eq(head.bytesize)
      end
    end

    it "ends it on the deadline path too, without waiting out the deadline" do
      lf_heads.each do |head|
        a, b = stream_pair
        begin
          a.write("#{head}body".to_slice)
          a.flush
          result = Http1.read_response_head_result(b, deadline: 5.seconds, timeout_sock: b)
          String.new(result.head?.not_nil!).should eq(head)
          b.read_timeout = 1.second
          b.read_string(4).should eq("body")
        ensure
          a.close
          b.close
        end
      end
    end

    it "does not end a head on a lone blank CR, nor on an LF that closes a non-empty line" do
      raw = "HTTP/1.1 200 OK\r\rX: a\n"
      result = Http1.read_response_head_result(WindowedIO.new(raw.to_slice, 4))
      result.state.should eq(Http1::HeadReadResult::State::Incomplete)
      String.new(result.bytes).should eq(raw)
    end

    # A CRLF-only reader does not stop at a bare-LF blank line; when the CRLFCRLF it WOULD stop
    # at is already buffered and its reading frames the body differently, the head is the
    # strict one, so the framing check refuses it exactly as it did before bare-LF heads were
    # accepted (the two shapes from the PR review).
    it "takes the strict head when a buffered CRLFCRLF reading disagrees on framing" do
      tail50 = "x" * 50
      {"HTTP/1.1 200 OK\r\nX: a\n\r\nContent-Length: 5\r\n\r\n"               => "helloEXTRA",
       "HTTP/1.1 200 OK\r\nContent-Length: 0\n\r\nContent-Length: 50\r\n\r\n" => tail50}.each do |strict_head, body|
        [strict_head.bytesize + body.bytesize, 4096].each do |window|
          io = WindowedIO.new("#{strict_head}#{body}".to_slice, window)
          head = Http1.read_response_head_result(io).head?.not_nil!
          String.new(head).should eq(strict_head)
          resp = Http1.parse_response_head(head)
          expect_raises(Gori::Error, /ambiguous framing/) { Body.response_framing(resp, "GET") }
        end
        a, b = stream_pair
        begin
          a.write("#{strict_head}#{body}".to_slice)
          a.flush
          head = Http1.read_response_head_result(b, deadline: 5.seconds, timeout_sock: b).head?.not_nil!
          String.new(head).should eq(strict_head)
        ensure
          a.close
          b.close
        end
      end
    end

    # Same Content-Length on both readings, but not the same BODY: the lenient head ends at the
    # `\n\r\n` and takes `X: y\r` as the five bytes, a strict one takes `hello`. A head that a
    # lenient reader ends early and that declares a body is refused.
    it "refuses a body a strict reading would start elsewhere, even when the framing values agree" do
      {"HTTP/1.1 200 OK\r\nContent-Length: 5\n\r\nX: y\r\n\r\n"          => "hello",
       "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\n\r\nX: y\r\n\r\n" => "5\r\nhello\r\n0\r\n\r\n"}.each do |strict_head, body|
        head = Http1.read_response_head_result(WindowedIO.new("#{strict_head}#{body}".to_slice, 4096)).head?.not_nil!
        String.new(head).should eq(strict_head)
        resp = Http1.parse_response_head(head)
        expect_raises(Gori::Error, /ambiguous framing/) { Body.response_framing(resp, "GET") }
      end
    end

    # No body declared: only the head/body split inside this one message differs, never where
    # the next one starts — close-delimited ends at the close for every reader, and a length-0
    # body ends at gori's head, the rest left on a connection that is retired and flagged.
    it "keeps the bare-LF head when no body is declared, whatever a strict reading adds" do
      {"HTTP/1.1 200 OK\r\nContent-Length: 0\n\r\n"        => {"X: y\r\n\r\n", BodyFraming::Length},
       "HTTP/1.1 200 OK\r\nContent-Type: text/plain\n\r\n" => {"X: y\r\n\r\nhello", BodyFraming::CloseDelimited}}.each do |lf_head, (rest, framing)|
        head = Http1.read_response_head_result(WindowedIO.new("#{lf_head}#{rest}".to_slice, 4096)).head?.not_nil!
        String.new(head).should eq(lf_head)
        Body.response_framing(Http1.parse_response_head(head), "GET")[0].should eq(framing)
      end
    end

    it "reads and parses a bare-LF head behind leading blank lines alike" do
      raw = "\n\nHTTP/1.1 200 OK\nContent-Length: 2\n\nok"
      head = Http1.read_response_head_result(WindowedIO.new(raw.to_slice, 4096)).head?.not_nil!
      String.new(head).should eq("\n\nHTTP/1.1 200 OK\nContent-Length: 2\n\n")
      resp = Http1.parse_response_head(head)
      resp.malformed?.should be_false
      resp.status.should eq(200)
      resp.headers.get?("Content-Length").should eq("2")
      resp.raw_head.should eq(head) # the blank lines stay in the record (P7)
      Body.response_framing(resp, "GET").should eq({BodyFraming::Length, 2_i64})
    end

    it "keeps the bare-LF head when a later CRLFCRLF reading frames the body the same way" do
      # A CGI with LF headers and no framing header, whose body carries a CRLF blank line: a
      # strict reader's longer head holds no framing header either, so nothing can desync.
      raw = "HTTP/1.1 200 OK\nContent-Type: text/html\n\n<p>a</p>\r\n\r\n<p>b</p>"
      head = Http1.read_response_head_result(WindowedIO.new(raw.to_slice, 4096)).head?.not_nil!
      String.new(head).should eq("HTTP/1.1 200 OK\nContent-Type: text/html\n\n")
    end

    it "reads past a stray blank line in front of a head instead of ending an empty one" do
      raw = "\n\nHTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n"
      [1, 2, 3, raw.bytesize].each do |window|
        result = Http1.read_response_head_result(WindowedIO.new(raw.to_slice, window))
        String.new(result.head?.not_nil!).should eq(raw)
      end
      String.new(Http1.read_response_head_result(NoPeekIO.new(raw.to_slice)).head?.not_nil!).should eq(raw)
    end

    it "leaves a REQUEST head read CRLFCRLF-only, exactly as before" do
      raw = "GET / HTTP/1.1\nHost: a\n\nBODY"
      result = Http1.read_head_result(WindowedIO.new(raw.to_slice, 4))
      result.state.should eq(Http1::HeadReadResult::State::Incomplete)
      String.new(result.bytes).should eq(raw)
      req = Http1.parse_request_head(bytes("GET / HTTP/1.1\nHost: a\n\n"))
      req.headers.size.should eq(0)
      Http1.obfuscated_header?(req.raw_head).should be_true
    end

    # One thread serves every connection, so a scan that reads its input again for each line
    # lets one origin stop the whole proxy. 256 KiB took 6 s through a release build.
    it "reads a head of nothing but blank lines in one pass" do
      raw = Bytes.new(Http1::MAX_HEAD_BYTES, 0x0a_u8)
      ios = [IO::Memory.new(raw), WindowedIO.new(raw, 1), NoPeekIO.new(raw)] of IO
      ios.each do |io|
        started = Time.instant
        Http1.read_response_head_result(io).state.too_large?.should be_true
        (Time.instant - started).should be < 2.seconds
      end
    end

    it "still ends a head at its own blank line behind many blank ones" do
      blank = "\n" * 100_000
      raw = "#{blank}HTTP/1.1 200 OK\n#{"a: b\n" * 20_000}\n"
      ios = [IO::Memory.new(raw + "body"), WindowedIO.new((raw + "body").to_slice, 1), NoPeekIO.new((raw + "body").to_slice)] of IO
      ios.each do |io|
        started = Time.instant
        Http1.read_response_head_result(io).head?.not_nil!.size.should eq(raw.bytesize)
        (Time.instant - started).should be < 2.seconds
      end
    end
  end

  describe ".framing_ambiguous?" do
    it "joins the folds of a framing header in one pass" do
      raw = "HTTP/1.1 200 OK\r\nContent-Length: 1\r\n#{" 1\r\n" * 60_000}\r\n".to_slice
      started = Time.instant
      Http1.framing_ambiguous?(raw, Http1.parse_response_head(raw).headers).should be_true
      (Time.instant - started).should be < 2.seconds
    end

    it "reads each folded framing header as its own field" do
      raw = "HTTP/1.1 200 OK\r\nContent-Length: 1\r\n 2\r\nX: y\r\n z\r\nContent-Length: 3\r\n\r\n".to_slice
      Http1.framing_ambiguous?(raw, Http1.parse_response_head(raw).headers).should be_true
      plain = "HTTP/1.1 200 OK\r\nX: y\r\n z\r\nContent-Length: 3\r\n\r\n".to_slice
      Http1.framing_ambiguous?(plain, Http1.parse_response_head(plain).headers).should be_false
    end
  end

  describe ".looks_like_http_request?" do
    it "accepts complete HTTP requests and the h2 preface" do
      ["GET / HTTP/1.1\r\nHost: a\r\n\r\n", "POST /x HTTP/1.0\r\n\r\n",
       "CONNECT h:443 HTTP/1.1\r\n\r\n", "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n",
       "PROPFIND /dav HTTP/1.1\r\n"].each do |raw|
        Http1.looks_like_http_request?(bytes(raw)).should be_true
      end
    end

    # These are DELIBERATE payloads (version fuzzing, parser differentials, HTTP/0.9), and
    # `parse_request_head` keeps every one verbatim. The detector must not refuse them — an
    # earlier draft did, and closed the connection blaming `network.tls_passthrough`.
    it "accepts a malformed or unusual request line rather than calling it non-HTTP (P7)" do
      ["GET /x HTTP/1.10\r\n\r\n",                    # two-digit minor — version fuzzing
       "GET /x http/1.1\r\n\r\n",                     # lowercase version token
       "GET /index.html\r\n\r\n",                     # HTTP/0.9, two tokens, no version at all
       "GET\r\nHost: a\r\n\r\n",                      # single-token start line (specced elsewhere as malformed-but-kept)
       "GET  /a  HTTP/1.1\r\n\r\n",                   # doubled spaces
       "GET\t/a HTTP/1.1\r\n\r\n",                    # tab instead of space
       "GET /a b HTTP/1.1\r\n\r\n",                   # unencoded space in the target (R1-4)
       "GET / HTTP/1.1 \r\n\r\n",                     # trailing space after the version
       "\r\nGET / HTTP/1.1\r\n\r\n",                  # leading empty line (RFC 7230 §3.5)
       " GET /admin HTTP/1.1\r\n\r\n",                # leading SP — whitespace-before-request-line
       "\tGET /admin HTTP/1.1\r\n\r\n"].each do |raw| # leading HTAB, same probe
        Http1.looks_like_http_request?(bytes(raw)).should be_true
      end
    end

    it "treats an empty or still-arriving first line as undecided (true)" do
      Http1.looks_like_http_request?(Bytes.new(0)).should be_true            # nothing yet
      Http1.looks_like_http_request?(bytes("GET / HTTP/1.1")).should be_true # no CRLF yet
      Http1.looks_like_http_request?(bytes("GE")).should be_true             # first byte is a token char
      Http1.looks_like_http_request?(bytes("\r\n")).should be_true           # only a blank line so far
    end

    it "rejects a binary preface on the first byte" do
      Http1.looks_like_http_request?(Bytes[0x10, 0x0c, 0x00, 0x04, 0x4d, 0x51]).should be_false # MQTT CONNECT
      Http1.looks_like_http_request?(Bytes[0x16, 0x03, 0x01, 0x00]).should be_false             # TLS ClientHello
      Http1.looks_like_http_request?(Bytes[0x00, 0x01, 0x02]).should be_false                   # AMQP / NUL
      Http1.looks_like_http_request?(Bytes[0x0d, 0x0a, 0x10, 0x0c]).should be_false             # after a blank line
    end

    # The stated gap: a TEXT banner is indistinguishable from a malformed request line on the
    # first line, so gori does not guess. SSH/SMTP through the HTTP port still wait out the head
    # deadline, exactly as before #729 — pinned so a future "improvement" has to argue with P7.
    it "does NOT try to classify a text banner (SSH/SMTP) — the known gap" do
      Http1.looks_like_http_request?(bytes("SSH-2.0-OpenSSH_9.6\r\n")).should be_true
      Http1.looks_like_http_request?(bytes("EHLO mail.example.com\r\n")).should be_true
    end
  end

  # The rule for text gori SYNTHESIZES into a request line. Its callers are the ones that build
  # a request out of something a remote chose: `Fuzz::Engine`'s redirect follower (#397) and
  # `MCP::RequestBuilder`'s method / target / host / header-name checks.
  describe ".request_token_safe?" do
    it "accepts an ordinary request target, including the punctuation a URL needs" do
      Http1.request_token_safe?("/a/b?x=1&y=2#f").should be_true
      Http1.request_token_safe?("*").should be_true
      Http1.request_token_safe?("http://host:8080/p%20q").should be_true
      Http1.request_token_safe?("GET").should be_true
    end

    it "rejects every octet that can break a request line into more tokens" do
      # SP and TAB forge the line (`GET /a b HTTP/1.1` reads as target `/a`, version `b`);
      # CR and LF splice a second request onto the connection; NUL and DEL are the remaining
      # members of the same class and are never legal here either.
      {" ", "\t", "\r", "\n", "\0", "\u007F"}.each do |c|
        Http1.request_token_safe?("/a#{c}b").should be_false
        Http1.request_token_safe?("/a#{c}").should be_false
        Http1.request_token_safe?("#{c}/a").should be_false
      end
    end

    it "accepts an empty string" do
      # Emptiness is the caller's business (MCP raises its own "must not be empty" first);
      # this predicate answers only "does it contain a line-breaking octet".
      Http1.request_token_safe?("").should be_true
    end

    it "does not reject a non-ASCII target for being non-ASCII" do
      # Every octet of a multi-byte UTF-8 sequence is >= 0x80, so none of them can trip the
      # <= 0x20 test. Deliberately NOT claimed here: that a byte-wise scan and a char-wise one
      # differ. They do not — 0x00-0x20 and 0x7F can never appear as UTF-8 continuation octets,
      # so the two agree on every input, valid or invalid. The byte-wise form is preferred for
      # being decode-free, not for a behaviour difference, and no example can pin that choice.
      Http1.request_token_safe?("/검색?q=값").should be_true
      Http1.request_token_safe?("/검색 ?q=값").should be_false
    end
  end

  describe ".header_name_safe?" do
    it "accepts RFC tchar names and rejects separators" do
      ["Authorization", "X-API_Key", "!#$%&'*+-.^_`|~"].each do |name|
        Http1.header_name_safe?(name).should be_true
      end
      ["", "Bad Name", "Bad:Name", "Bad/Name", "Bad(Name)", "Bad,Name", "Bad?Name"].each do |name|
        Http1.header_name_safe?(name).should be_false
      end
    end

    it "rejects non-ASCII field names" do
      Http1.header_name_safe?("X-Заголовок").should be_false
      Http1.header_name_safe?("X-\xFF").should be_false
    end
  end

  describe ".gate_target" do
    # The target the SCOPE gate reads. `parse_request_head`'s strict `split(' ')` must stay
    # strict (it feeds resolve_forward/rewrite_request_line, whose `version` is parts[2]), so
    # the leniency lives here — and ONLY here. See `Http1.gate_target`.

    it "returns the parsed target unchanged for a well-formed request line" do
      req = Http1.parse_request_head(bytes("GET /admin?q=1 HTTP/1.1\r\nHost: h\r\n\r\n"))
      req.malformed?.should be_false
      Http1.gate_target(req).should eq("/admin?q=1")
      # Same object identity as the parse: the common path allocates nothing new (P6).
      Http1.gate_target(req).should be(req.target)
    end

    it "recovers the target a DOUBLED SPACE hid from the strict parse" do
      # `split(' ')` yields ["GET", "", "/admin", "HTTP/1.1"] — size 4, so `malformed?`, and
      # `parts[1]?` is the EMPTY string. The gate then evaluated `http://host`, missing an
      # `exclude string:/admin` that an origin collapsing the whitespace still honours.
      req = Http1.parse_request_head(bytes("GET  /admin HTTP/1.1\r\nHost: h\r\n\r\n"))
      req.target.should eq("") # the strict parse is unchanged...
      req.malformed?.should be_true
      Http1.gate_target(req).should eq("/admin") # ...and the gate no longer reads it
    end

    it "recovers the target a TAB hid, which the strict parse turned into garbage" do
      # Nastier than the empty case: ["GET\t/admin", "HTTP/1.1"] makes `parts[1]?` the
      # VERSION, so the gate evaluated `http://hostHTTP/1.1` — a string a `string:` rule can
      # match in ways nobody intended, in either direction.
      req = Http1.parse_request_head(bytes("GET\t/admin HTTP/1.1\r\nHost: h\r\n\r\n"))
      req.target.should eq("HTTP/1.1")
      Http1.gate_target(req).should eq("/admin")
    end

    it "reads past LEADING BLANK LINES rather than gating an innocuous \"/\"" do
      # RFC 9112 §2.2 tells a recipient to ignore an empty line before the request-line, so the
      # real target reaches the origin while the first line the strict parse read was "".
      req = Http1.parse_request_head(bytes("\r\n\r\nGET /admin HTTP/1.1\r\nHost: h\r\n\r\n"))
      req.target.should eq("/admin")
      Http1.gate_target(req).should eq("/admin")
    end

    it "degrades to \"/\" when the request line carries no target at all" do
      # Pinned, not incidental: `""` would make the scope URL `http://host` and `"/"` makes it
      # `http://host/`, which is a different answer for an anchored regex rule. `"/"` is the
      # value `Outbound.request_target` has always returned, and the two must not disagree.
      Http1.gate_target(Http1.parse_request_head(bytes("GET\r\nHost: h\r\n\r\n"))).should eq("/")
      Http1.gate_target(Http1.parse_request_head(bytes("\r\n\r\n"))).should eq("/")
    end

    it "answers identically to Outbound.request_target on every shape" do
      # One predicate, one home: `Outbound.request_target` delegates here, so an active send
      # (fuzz/mine/repeater) and the proxy gate can never grade the same bytes differently.
      {
        "GET /a HTTP/1.1\r\nHost: h\r\n\r\n",
        "GET  /a HTTP/1.1\r\nHost: h\r\n\r\n",
        "GET\t/a HTTP/1.1\r\nHost: h\r\n\r\n",
        "\r\nGET /a HTTP/1.1\r\nHost: h\r\n\r\n",
        "GET\r\nHost: h\r\n\r\n",
        "\r\nHost: h\r\n\r\n",
        "\r\nGET http://h/a HTTP/1.1\r\nHost: h\r\n\r\n",
      }.each do |raw|
        Http1.gate_target(Http1.parse_request_head(bytes(raw)))
          .should eq(Gori::Outbound.request_target(raw))
      end
    end
  end

  describe ".strip_header_lines" do
    it "drops the lines the block accepts and copies every other byte verbatim" do
      raw = bytes("HTTP/1.1 200 OK\r\nX-A: 1\r\nAlt-Svc: h3\r\nX-B: 2\r\n\r\n")
      seen = [] of String
      kept = Http1.strip_header_lines(raw, "alt-svc") do |value|
        seen << String.new(value)
        true
      end
      seen.should eq(["h3"])
      String.new(kept).should eq("HTTP/1.1 200 OK\r\nX-A: 1\r\nX-B: 2\r\n\r\n")
    end

    it "returns the INPUT slice when the block dropped nothing" do
      # Identity, not equality: this is what keeps a head the caller decided against editing on
      # the byte-exact forwarding path (P7) instead of shipping a copy of itself.
      raw = bytes("HTTP/1.1 200 OK\r\nAlt-Svc: h2\r\n\r\n")
      kept = Http1.strip_header_lines(raw, "alt-svc") { false }
      kept.to_unsafe.should eq(raw.to_unsafe)
    end

    it "never treats the start-line as a header line" do
      # A request target can contain a colon, and a status line always does. Matching the
      # start-line as `name: value` is how a strip would eat the message's first line.
      raw = bytes("alt-svc: /x HTTP/1.1\r\nHost: h\r\n\r\n")
      kept = Http1.strip_header_lines(raw, "alt-svc") { true }
      String.new(kept).should eq("alt-svc: /x HTTP/1.1\r\nHost: h\r\n\r\n")
    end
  end

  describe ".header_line_value" do
    it "matches the field-name exactly, case-insensitively, and trims OWS off the value" do
      Http1.header_line_value(bytes("Alt-Svc:  h3=\":443\"  \r\n"), "alt-svc")
        .try { |v| String.new(v) }.should eq("h3=\":443\"")
      Http1.header_line_value(bytes("ALT-SVC: h3\r\n"), "alt-svc").should_not be_nil
    end

    it "does not match a prefix, a suffix, or a colon-less line" do
      Http1.header_line_value(bytes("X-Alt-Svc: h3\r\n"), "alt-svc").should be_nil
      Http1.header_line_value(bytes("Alt-Svc-Extra: h3\r\n"), "alt-svc").should be_nil
      Http1.header_line_value(bytes("\r\n"), "alt-svc").should be_nil
    end

    it "returns an empty view for a valueless field rather than nil" do
      # "the field is present and says nothing" and "the field is absent" are different answers.
      Http1.header_line_value(bytes("Alt-Svc:\r\n"), "alt-svc").try(&.size).should eq(0)
    end

    it "returns a VIEW into the head, never a copy" do
      raw = bytes("Alt-Svc: h3\r\n")
      value = Http1.header_line_value(raw, "alt-svc").not_nil!
      value.to_unsafe.should eq(raw.to_unsafe + 9)
    end
  end
end

describe "HTTP/1.1 forwarding heads" do
  it "owns the exact head when the socket refills a complete or split window" do
    head = "POST / HTTP/1.1\r\nHost: local\r\nContent-Length: 4\r\n\r\n"
    [1, 8, head.bytesize - 1, head.bytesize + 4].each do |width|
      storage = (head + "body").to_slice.dup
      io = WindowedIO.new(storage, width)
      result = Http1.read_head_result(io, max_bytes: head.bytesize)
      io.pos.should eq(head.bytesize)
      storage.fill(0_u8)
      result.head?.should eq(head.to_slice)
    end
  end

  it "keeps the exact spelling of the path, query, fields and saved request" do
    fields = " HTTP/1.1\r\nHost: example.org\r\nhOsT: \u00a0second\u3000\r\nAccept: */*\r\n\r\n"
    {"?" => "/?", "/p%20x?q=a+b&x=%2F#anchor" => "/p%20x?q=a+b&x=%2F", "" => "/"}.each do |suffix, expected|
      raw = "GET http://example.org#{suffix}#{fields}"
      req = Http1.parse_request_head(raw.to_slice)
      Http1.origin_form_head(req).should eq("GET #{expected}#{fields}".to_slice)
      req.raw_head.should eq(raw.to_slice)
      req.headers.entries.map(&.name).should eq(["Host", "hOsT", "Accept"])
      req.headers.get?("host").should eq("second")
    end
  end

  it "checks line endings throughout the head and field syntax only before the blank line" do
    head = "GET / HTTP/1.1\r\nX: a : b\r\n"
    Http1.obfuscated_header?((head + "\r\n trailing").to_slice).should be_false
    ["X : a", "X\t: x", "\ty", "X: a\rb", "X: a\nb", "\r\n\r", "\r\n\n"].each do |tail|
      Http1.obfuscated_header?((head + tail).to_slice).should be_true
    end
  end
end
