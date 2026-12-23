require "../spec_helper"

include Gori::Tui

private def opt(opts : Array(CopyMenu::Option), key : Char) : CopyMenu::Option?
  opts.find { |o| o.key == key }
end

# True when `needle` appears as a contiguous byte subsequence of `hay` — for asserting that a
# captured byte survived a copy format. String matching would mangle the bytes under test.
private def subseq?(hay : Bytes, needle : Bytes) : Bool
  return true if needle.empty?
  return false if needle.size > hay.size
  (0..hay.size - needle.size).any? { |i| hay[i, needle.size] == needle }
end

describe Gori::Tui::CopyMenu do
  describe ".request_options" do
    wire = "POST /api/login?next=/home HTTP/1.1\r\n" \
           "Host: example.com\r\n" \
           "Content-Type: application/json\r\n" \
           "Cookie: sid=abc; theme=dark\r\n" \
           "Content-Length: 14\r\n" \
           "\r\n" \
           "{\"user\":\"neo\"}"
    target = "https://example.com"

    it "resolves the full URL from an origin-form request line + target" do
      opt(CopyMenu.request_options(wire, target), 'u').not_nil!.text.should eq("https://example.com/api/login?next=/home")
    end

    it "copies the header block only (no request line, no body)" do
      headers = opt(CopyMenu.request_options(wire, target), 'h').not_nil!.text
      headers.should contain("Host: example.com")
      headers.should contain("Content-Type: application/json")
      headers.should_not contain("POST /api/login")
      headers.should_not contain("neo")
    end

    it "copies the body" do
      opt(CopyMenu.request_options(wire, target), 'b').not_nil!.text.should eq("{\"user\":\"neo\"}")
    end

    it "extracts the cookie value" do
      opt(CopyMenu.request_options(wire, target), 'c').not_nil!.text.should eq("sid=abc; theme=dark")
    end

    it "builds a shell-safe curl dropping Host/Content-Length, with method + body" do
      curl = opt(CopyMenu.request_options(wire, target), 'l').not_nil!.text
      curl.should contain("curl 'https://example.com/api/login?next=/home'")
      curl.should contain("-X 'POST'")
      curl.should contain("-H 'Content-Type: application/json'")
      curl.should_not contain("-H 'Host:")
      curl.should_not contain("-H 'Content-Length:")
      curl.should contain("--data-raw '{\"user\":\"neo\"}'")
    end

    it "keeps the raw request verbatim" do
      opt(CopyMenu.request_options(wire, target), 'r').not_nil!.text.should eq(wire)
    end

    it "offers the code serializer rows (Python/fetch/Go/httpie/CSRF) beside cURL" do
      opts = CopyMenu.request_options(wire, target)
      opt(opts, 'y').not_nil!.label.should eq("Python")
      opt(opts, 'f').not_nil!.label.should eq("fetch")
      opt(opts, 'g').not_nil!.label.should eq("Go")
      opt(opts, 'i').not_nil!.label.should eq("httpie")
      opt(opts, 'x').not_nil!.label.should eq("CSRF PoC")
      # The mnemonics are unique within the list — the CopyPicker dispatches on the first match,
      # so a collision would silently shadow a row. (In particular none reuse 'p'/'s', which the
      # detail and single-flow list menus append for the Req+Res pair and Raw response.)
      keys = opts.map(&.key)
      keys.uniq.size.should eq(keys.size)
    end

    it "makes each code row byte-identical to its surface-neutral serializer (so the CLI matches)" do
      opts = CopyMenu.request_options(wire, target)
      opt(opts, 'y').not_nil!.text.should eq(Gori::Export::PythonRequests.text(wire, target))
      opt(opts, 'f').not_nil!.text.should eq(Gori::Export::JsFetch.text(wire, target))
      opt(opts, 'g').not_nil!.text.should eq(Gori::Export::GoHttp.text(wire, target))
      opt(opts, 'i').not_nil!.text.should eq(Gori::Export::Httpie.text(wire, target))
      opt(opts, 'x').not_nil!.text.should eq(Gori::Export::CsrfPoc.text(wire, target))
    end

    it "omits the code rows when there is no resolvable URL" do
      # A hand-typed partial with no request target and no Host resolves to no URL — the whole
      # url/curl/code block drops, matching the cURL row's own gate.
      opts = CopyMenu.request_options("GET  HTTP/1.1\r\n\r\n", "")
      opt(opts, 'y').should be_nil
      opt(opts, 'x').should be_nil
    end

    # A line that does not frame AND resolves to no URL (no target base, no Host): the code
    # rows are gone either way, but the cURL row is where the reason is said, and gating it on
    # the guessed URL dropped that comment in exactly the case with the least to go on.
    it "keeps the cURL refusal note when the unframable line also resolves to no URL" do
      opts = CopyMenu.request_options("GET /echo?a=b c&d=e HTTP/1.1\r\n\r\n", "")
      opt(opts, 'u').should be_nil
      opt(opts, 'y').should be_nil
      opt(opts, 'l').not_nil!.text.should start_with("# no command:")
    end

    it "omits body/cookie rows when the request has neither (GET, no cookie)" do
      get = "GET /health HTTP/1.1\r\nHost: h\r\n\r\n"
      opts = CopyMenu.request_options(get, "http://h")
      opt(opts, 'b').should be_nil
      opt(opts, 'c').should be_nil
      opt(opts, 'u').not_nil!.text.should eq("http://h/health")
      # a GET curl carries no -X and no --data-raw
      curl = opt(opts, 'l').not_nil!.text
      curl.should_not contain("-X")
      curl.should_not contain("--data-raw")
      opt(opts, 'w').should be_nil
    end

    it "builds a shell-safe wscat command for a WebSocket Repeater" do
      upgrade = "GET /gateway?bot=1 HTTP/1.1\r\n" \
                "Host: socket.example:8443\r\n" \
                "Connection: keep-alive, Upgrade\r\n" \
                "Upgrade: websocket\r\n" \
                "Sec-WebSocket-Key: stale-key\r\n" \
                "Sec-WebSocket-Version: 13\r\n" \
                "Sec-WebSocket-Extensions: permessage-deflate\r\n" \
                "Sec-WebSocket-Protocol: chat, superchat\r\n" \
                "Origin: https://app.example\r\n" \
                "Authorization: Bearer test-token\r\n" \
                "Cookie: sid=abc\r\n" \
                "X-Note: it's here\r\n\r\n"
      messages = [%({"op":1}), %({"text":"it's"})]
      wscat = opt(CopyMenu.request_options(upgrade, "https://socket.example:8443",
        websocket_messages: messages), 'w').not_nil!.text

      wscat.should contain("wscat -c 'wss://socket.example:8443/gateway?bot=1'")
      wscat.should contain("--host 'socket.example:8443'")
      wscat.should contain("-o 'https://app.example'")
      wscat.should contain("-s 'chat'")
      wscat.should contain("-s 'superchat'")
      wscat.should contain("-H 'Authorization: Bearer test-token'")
      wscat.should contain("-H 'Cookie: sid=abc'")
      wscat.should contain(%(-H 'X-Note: it'"'"'s here'))
      wscat.should contain(%(-x '{"op":1}'))
      wscat.should contain(%(-x '{"text":"it'"'"'s"}'))
      wscat.should contain("-w -1")
      wscat.should_not contain("Sec-WebSocket-Key")
      wscat.should_not contain("Sec-WebSocket-Version")
      wscat.should_not contain("Sec-WebSocket-Extensions")
      wscat.should_not contain("Connection:")
      wscat.should_not contain("Upgrade:")
    end

    it "offers interactive wscat without execute/wait flags when no messages exist" do
      upgrade = "GET /ws HTTP/1.1\r\nHost: h\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n"
      wscat = opt(CopyMenu.request_options(upgrade, "ws://h",
        websocket_messages: [] of String), 'w').not_nil!.text
      wscat.should contain("wscat -c 'ws://h/ws'")
      wscat.should_not contain("-x")
      wscat.should_not contain("-w")
    end

    it "uses an absolute-form request line as the URL directly" do
      abs = "GET http://plain.test/x HTTP/1.1\r\nHost: plain.test\r\n\r\n"
      opt(CopyMenu.request_options(abs, ""), 'u').not_nil!.text.should eq("http://plain.test/x")
    end

    it "keeps -X GET on a GET that carries a body (curl would else promote it to POST)" do
      req = "GET /q HTTP/1.1\r\nHost: h\r\n\r\nbodydata"
      curl = opt(CopyMenu.request_options(req, "http://h"), 'l').not_nil!.text
      curl.should contain("-X 'GET'")
      curl.should contain("--data-raw 'bodydata'")
    end

    it "strips a path pasted into the target base so the request path isn't doubled" do
      req = "GET /real/path HTTP/1.1\r\nHost: h\r\n\r\n"
      opt(CopyMenu.request_options(req, "https://h:8443/leftover"), 'u').not_nil!.text
        .should eq("https://h:8443/real/path")
    end

    it "falls back to the Host header when no target base is set" do
      req = "GET /p HTTP/1.1\r\nHost: fromhost.test\r\n\r\n"
      opt(CopyMenu.request_options(req, ""), 'u').not_nil!.text.should eq("http://fromhost.test/p")
    end

    it "shell-escapes an embedded single quote in curl" do
      req = "GET /p HTTP/1.1\r\nHost: h\r\nX-Note: it's here\r\n\r\n"
      curl = opt(CopyMenu.request_options(req, "http://h"), 'l').not_nil!.text
      curl.should contain(%(-H 'X-Note: it'"'"'s here'))
    end

    # ── byte safety ──────────────────────────────────────────────────────────────────
    #
    # `shell_quote` was `s.gsub("'", "'\\''")` — a ONE-BYTE needle, which makes Crystal
    # delegate to the Char overload and substitute the three bytes of U+FFFD for every byte
    # that is not valid UTF-8. `--data-raw` gets the CAPTURED body straight off the wire, so
    # "Copy as cURL" of a binary body handed the operator a command that did not reproduce the
    # request: `ff fe 01 02` came out `ef bf bd ef bf bd 01 02`. The head had a second, separate
    # loss of its own — it was `scrub`ed before the PCRE line split. Assertions are byte-wise;
    # `String#includes?` would mangle exactly what is under test.

    it "quotes a body that is not valid UTF-8 byte-exact for --data-raw" do
      bin = Bytes[0xff_u8, 0xfe_u8, 0x01_u8, 0x02_u8]
      b = IO::Memory.new
      b << "a='x'&bin="
      b.write(bin)
      body = String.new(b.to_slice)
      req = "POST /p HTTP/1.1\r\nHost: h\r\nContent-Length: #{body.bytesize}\r\n\r\n#{body}"
      curl = CopyMenu.curl_text(req, "http://h").not_nil!.to_slice
      # 0x01/0x02 put the argument in ANSI-C quoting (`Export::Curl.shell_quote`): the high
      # bytes stay verbatim, the controls become `\NNN` — what the shell decodes is `bin`.
      want = IO::Memory.new
      want << "--data-raw $'a=\\047x\\047&bin="
      want.write(bin[0, 2])
      want << "\\001\\002'"
      subseq?(curl, want.to_slice).should be_true
      subseq?(curl, Bytes[0xef_u8, 0xbf_u8, 0xbd_u8]).should be_false
      subseq?(curl, Bytes[0x01_u8]).should be_false
    end

    it "keeps an obs-text header value byte-exact in -H" do
      bin = Bytes[0xff_u8, 0xfe_u8, 0x01_u8, 0x02_u8]
      b = IO::Memory.new
      b << "GET /p HTTP/1.1\r\nHost: h\r\nX-Ob: "
      b.write(bin)
      b << "\r\n\r\n"
      curl = CopyMenu.curl_text(String.new(b.to_slice), "http://h").not_nil!.to_slice
      want = IO::Memory.new
      want << "-H $'X-Ob: "
      want.write(bin[0, 2])
      want << "\\001\\002'"
      subseq?(curl, want.to_slice).should be_true
      subseq?(curl, Bytes[0xef_u8, 0xbf_u8, 0xbd_u8]).should be_false
    end

    it "names a NUL body instead of emitting a --data-raw no shell can carry" do
      b = IO::Memory.new
      b << "a=1&z="
      b.write(Bytes[0x00_u8, 0x41_u8])
      body = String.new(b.to_slice)
      req = "POST /p HTTP/1.1\r\nHost: h\r\nContent-Length: #{body.bytesize}\r\n\r\n#{body}"
      curl = CopyMenu.curl_text(req, "http://h").not_nil!
      curl.should contain("# body omitted: 8 bytes holding a NUL")
      curl.should_not contain("--data-raw")
      # …and the note is the last word on the line, so a paste still runs as a bodyless curl.
      curl.lines.last.lstrip.should start_with("# body omitted")
    end
  end

  describe ".response_options" do
    head = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n"
    body = "<h1>hi</h1>"

    it "copies status+headers with the trailing blank line stripped" do
      h = opt(CopyMenu.response_options(head, body), 'h').not_nil!.text
      h.should eq("HTTP/1.1 200 OK\r\nContent-Type: text/html")
    end

    it "copies the body" do
      opt(CopyMenu.response_options(head, body), 'b').not_nil!.text.should eq("<h1>hi</h1>")
    end

    it "rejoins head+body with exactly one separator for raw" do
      opt(CopyMenu.response_options(head, body), 'r').not_nil!.text
        .should eq("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n<h1>hi</h1>")
    end

    it "keeps an obs-text response head byte-exact" do
      bin = Bytes[0xff_u8, 0xfe_u8, 0x01_u8, 0x02_u8]
      b = IO::Memory.new
      b << "HTTP/1.1 200 OK\r\nX-Ob: "
      b.write(bin)
      b << "\r\n\r\n"
      opts = CopyMenu.response_options(String.new(b.to_slice), "body")
      h = opt(opts, 'h').not_nil!.text.to_slice
      subseq?(h, bin).should be_true
      subseq?(h, Bytes[0xef_u8, 0xbf_u8, 0xbd_u8]).should be_false
      # the ONE trailing blank line is still stripped
      subseq?(h, "\r\n\r\n".to_slice).should be_false
    end

    it "omits the body row for an empty body" do
      opt(CopyMenu.response_options(head, ""), 'b').should be_nil
    end

    it "omits the Raw response row for an empty body (it would duplicate Status + headers)" do
      opts = CopyMenu.response_options(head, "")
      opt(opts, 'r').should be_nil
      opt(opts, 'h').not_nil!.text.should eq("HTTP/1.1 200 OK\r\nContent-Type: text/html")
    end
  end
end

describe "Gori::Tui::CopyMenu.request_options code_wire" do
  # A capped body: the cURL row serializes the re-framed head, the Raw row stays the capture.
  it "feeds the code rows code_wire and leaves the Raw row as the capture" do
    raw = "POST /u HTTP/1.1\r\nHost: h.test\r\nContent-Length: 9000\r\n\r\nshort"
    framed = "POST /u HTTP/1.1\r\nHost: h.test\r\nContent-Length: 5\r\n\r\nshort"
    opts = Gori::Tui::CopyMenu.request_options(raw, "http://h.test", code_wire: framed)
    opts.find! { |o| o.label == "Raw request" }.text.should eq(raw)
    opts.find! { |o| o.label == "cURL" }.text.should_not contain("9000")
  end
end
