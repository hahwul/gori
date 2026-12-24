require "../spec_helper"

# `Gori::Export::Curl` — the curl serializer that used to live inside `Tui::CopyMenu` and now
# backs BOTH the TUI's "Copy as → cURL" row and `gori run show <id> --format curl`. The point
# of the move is that there is one of it; these specs pin what it emits, and
# spec/tui/copy_menu_spec.cr pins that the menu still offers exactly that text.

private def curl_of(wire : String, target : String) : String
  Gori::Export::Curl.text(wire, target).not_nil!
end

describe Gori::Export::Curl do
  describe ".text" do
    it "drops Host and Content-Length — curl derives both from the URL and the body" do
      cmd = curl_of("POST /api/login HTTP/1.1\r\nHost: example.com\r\n" \
                    "Content-Length: 14\r\nX-Key: k\r\n\r\n{\"user\":\"neo\"}",
        "https://example.com")
      cmd.should contain("curl 'https://example.com/api/login'")
      cmd.should contain("-H 'X-Key: k'")
      cmd.should_not contain("-H 'Host:")
      cmd.should_not contain("Content-Length")
    end

    # curl sends no length at all for a bodiless POST, which some servers answer 411.
    it "keeps a captured Content-Length: 0 on a bodiless POST" do
      cmd = curl_of("POST /logout HTTP/1.1\r\nHost: example.com\r\nContent-Length: 0\r\n\r\n", "https://example.com")
      cmd.should contain("-H 'Content-Length: 0'")
      curl_of("GET / HTTP/1.1\r\nHost: example.com\r\nContent-Length: 0\r\n\r\n", "https://example.com")
        .should_not contain("Content-Length")
    end

    # A raw `#` and the asterisk form survive no URL parser; curl's override sends them as is.
    it "sends a target no URL can carry through --request-target" do
      curl_of("GET /admin#/../x.css?a=b HTTP/1.1\r\nHost: example.com\r\n\r\n", "https://example.com")
        .should contain("--request-target '/admin#/../x.css?a=b'")
      curl_of("OPTIONS * HTTP/1.1\r\nHost: example.com\r\n\r\n", "https://example.com")
        .should contain("--request-target '*'")
      curl_of("GET /a?b=1 HTTP/1.1\r\nHost: example.com\r\n\r\n", "https://example.com")
        .should_not contain("--request-target")
    end

    it "keeps the query string on the URL and does not re-emit it anywhere else" do
      cmd = curl_of("GET /search?q=a%20b&page=2 HTTP/1.1\r\nHost: h.test\r\n\r\n", "https://h.test")
      cmd.should contain("curl 'https://h.test/search?q=a%20b&page=2'")
    end

    it "omits -X for a plain bodyless GET (curl's default) and emits it for anything else" do
      curl_of("GET /a HTTP/1.1\r\nHost: h\r\n\r\n", "http://h").should_not contain("-X")
      curl_of("DELETE /a HTTP/1.1\r\nHost: h\r\n\r\n", "http://h").should contain("-X 'DELETE'")
    end

    # The METHOD is a captured token, not gori's text: `parse_request_head` refuses only
    # SP/CTL/DEL on the request line and `Import::Builder.reject_inject!` only CR/LF/NUL, so
    # every shell metacharacter reaches this serializer from a client on the wire or from an
    # imported HAR. Unquoted, `-X GET;curl|sh` ran a second command in the operator's shell on
    # paste. Pinned per metacharacter rather than as one example: this is the ONE argument that
    # was ever spliced raw, and a future "shell-safe method names are fine, skip the quotes"
    # shortcut has to fail on each of them, not just on the one that got written down.
    it "quotes a captured method, so a shell metacharacter in it cannot end the command" do
      {";curl|sh", "`id`", "$(id)", "&&id", ">out"}.each do |tail|
        cmd = curl_of("GET#{tail} /a HTTP/1.1\r\nHost: h\r\n\r\n", "http://h")
        cmd.should contain("-X 'GET#{tail}'")
        # …and nothing outside the quotes for a shell to read as syntax.
        cmd.lines.should contain("  -X 'GET#{tail}' \\")
      end
    end

    # The one byte quoting cannot rescue, on the same command `data_argument` already refuses it
    # for. bash truncates an argv element at a NUL, so `-X 'GET<NUL>x'` would have LOOKED right
    # on screen and sent `GET`. Nothing validates the method (see `command`); the proxy path can
    # carry a NUL through, the import path refuses it.
    it "refuses -X for a method holding a NUL instead of emitting one bash would truncate" do
      cmd = curl_of("GET\u0000x /a HTTP/1.1\r\nHost: h\r\n\r\n", "http://h")
      # Not `should_not contain("-X ")` — the note itself says "-X omitted". What must be
      # absent is the ARGUMENT: no line whose own first token is -X.
      cmd.lines.any? { |l| l.lstrip.starts_with?("-X ") }.should be_false
      cmd.should contain("# -X omitted")
      # LAST line, and the command ends before it: see "notes a shell cannot run" below.
      cmd.lines.last.should start_with("# -X omitted")
    end

    # A `'` cannot be carried inside '…' — `shell_quote` closes, escapes, reopens. The method
    # goes through the same rewrite as every other argument, so the token stays one word.
    it "escapes a single quote in a captured method instead of breaking out of the quoting" do
      curl_of("GE'T /a HTTP/1.1\r\nHost: h\r\n\r\n", "http://h")
        .should contain(%q(-X 'GE'"'"'T'))
    end

    it "keeps -X GET when a GET carries a body, which curl would otherwise promote to POST" do
      cmd = curl_of("GET /a HTTP/1.1\r\nHost: h\r\n\r\nq=1", "http://h")
      cmd.should contain("-X 'GET'")
      cmd.should contain("--data-raw 'q=1'")
    end

    # `-X HEAD` makes curl wait for the body the response's Content-Length announces.
    it "writes a bodiless HEAD as -I, which reads back as HEAD" do
      cmd = curl_of("HEAD /a HTTP/1.1\r\nHost: h\r\n\r\n", "http://h")
      cmd.should contain("-I")
      cmd.should_not contain("-X")
      Gori::Import::Curl.parse_one(cmd).method.should eq("HEAD")
    end

    it "sends a JSON body verbatim through --data-raw, quotes and all" do
      cmd = curl_of("POST /api HTTP/1.1\r\nHost: h\r\nContent-Type: application/json\r\n\r\n" \
                    "{\"user\":\"neo\",\"note\":\"it's fine\"}", "https://h")
      cmd.should contain("-H 'Content-Type: application/json'")
      # The body's own ' moves to a "…" segment and the rest rides through as typed.
      cmd.should contain(%q(--data-raw '{"user":"neo","note":"it'"'"'s fine"}'))
    end

    it "resolves an absolute-form request line (a plain-HTTP forward proxy capture) as-is" do
      curl_of("GET http://plain.test/x HTTP/1.1\r\nHost: plain.test\r\n\r\n", "http://plain.test")
        .should contain("curl 'http://plain.test/x'")
    end

    it "returns nil when there is no URL to build — nothing runnable to hand over" do
      Gori::Export::Curl.text("", "").should be_nil
    end
  end

  # An h2 capture is stored as the SYNTHESIZED h1 head `Proxy::H2::HeadCodec.synth_request`
  # writes: an `HTTP/2` request line, a `Host:` standing in for `:authority`, and — capture-side
  # only — gori's own marker lines about the exchange. Both halves matter to a command that
  # claims to reproduce the request.
  describe "an HTTP/2 capture" do
    it "asserts h2 over TLS with --http2 (ALPN does the rest)" do
      cmd = curl_of("GET /a HTTP/2\r\nHost: h2.test\r\naccept: */*\r\n\r\n", "https://h2.test")
      cmd.should contain("--http2")
      cmd.should_not contain("--http2-prior-knowledge")
    end

    it "asserts cleartext h2c with --http2-prior-knowledge, which has no ALPN to negotiate" do
      curl_of("GET /a HTTP/2\r\nHost: h2c.test\r\n\r\n", "http://h2c.test:8080")
        .should contain("--http2-prior-knowledge")
    end

    it "asks for HTTP/3 with --http3 over TLS" do
      cmd = curl_of("GET /a HTTP/3\r\nHost: h3.test\r\naccept: */*\r\n\r\n", "https://h3.test")
      cmd.should contain("--http3")
      cmd.should_not contain("--http2")
      cmd.should_not contain("# version")
    end

    it "says an HTTP/3 capture of an http:// URL goes out as HTTP/1.1" do
      cmd = curl_of("GET /a HTTP/3\r\nHost: h3.test\r\n\r\n", "http://h3.test")
      cmd.should_not contain("--http3")
      cmd.should contain("# version HTTP/3 sent as HTTP/1.1")
    end

    it "leaves HTTP/1.1 alone — it is curl's default" do
      curl_of("GET /a HTTP/1.1\r\nHost: h\r\n\r\n", "http://h").should_not contain("--http")
    end

    it "asserts HTTP/1.0 with --http1.0 — curl would otherwise send 1.1" do
      curl_of("GET /a HTTP/1.0\r\nHost: h\r\n\r\n", "http://h").should contain("--http1.0")
    end

    # These three lines are gori speaking ABOUT the exchange (which fields arrived in a
    # trailing HEADERS block, that the ORIGIN invented this request in a PUSH_PROMISE, an
    # RFC 8441 `:protocol`). No client put them on a wire, so a reproduction must not send them.
    it "does not send gori's own marker lines back to the origin" do
      cmd = curl_of("GET /a HTTP/2\r\nHost: h2.test\r\n" \
                    "#{Gori::Proxy::H2::HeadCodec::TRAILER_MARKER}: grpc-status\r\n" \
                    "#{Gori::Proxy::H2::HeadCodec::PUSHED_MARKER}: server push promised on stream 3\r\n" \
                    "#{Gori::Proxy::H2::HeadCodec::PROTOCOL_MARKER}: websocket\r\n" \
                    "x-real: kept\r\n\r\n", "https://h2.test")
      cmd.should_not contain("X-Gori-")
      cmd.should contain("-H 'x-real: kept'")
    end
  end

  # The two arguments this file did NOT already refuse a NUL for. `shell_quote` says it in its
  # own comment: every byte rides inside '…' except 0x00, and an argv is NUL-terminated. Measured
  # with `curl` replaced by `/bin/echo` so execve's argv is visible: zsh (macOS's default shell)
  # truncates SILENTLY at the NUL — `curl 'https://acme.test/pa<NUL>th'` requests `/pa` — and
  # bash refuses the whole line. Neither says why, and a command that quietly requests a
  # DIFFERENT path than the capture is the exact failure `nul_method_note` and `data_argument`
  # already exist to prevent.
  describe "a URL or header no shell argument can carry" do
    it "refuses the whole command when the captured URL holds a NUL" do
      cmd = curl_of("GET /pa\u0000th HTTP/1.1\r\nHost: acme.test\r\n\r\n", "https://acme.test")
      # Not a curl line at all: there is no fallback for the one argument the command is FOR,
      # so the paste must do nothing rather than fetch a different path.
      cmd.lines.each { |l| l.lstrip.should start_with("#") }
      cmd.should contain("# no command")
      cmd.should contain("--format raw")
      cmd.should_not contain("\u0000")
    end

    it "omits a NUL-bearing header and names it, instead of emitting one a shell truncates" do
      cmd = curl_of("GET /a HTTP/1.1\r\nHost: acme.test\r\nX-Nul: be\u0000fore\r\nX-Ok: 1\r\n\r\n",
        "https://acme.test")
      cmd.should_not contain("-H 'X-Nul")
      cmd.should contain("-H 'X-Ok: 1'")
      cmd.should contain("# -H omitted")
      cmd.should contain("X-Nul")
      # The note is a comment on the operator's terminal; it must not carry the byte it is
      # ABOUT (a raw NUL would truncate the note itself).
      cmd.should_not contain("\u0000")
      cmd.lines.last.should start_with("# -H omitted")
    end
  end

  # A stored request body is WIRE bytes, chunk framing and all. curl frames `--data-raw` itself,
  # so handing it a chunked body under a `Transfer-Encoding: chunked` header made the origin
  # decode 14 bytes where the capture sent 5 — the one runnable artifact of the three
  # (`--format json` and SARIF both de-chunk) sending a different request than the capture.
  describe "a chunked request body" do
    it "de-chunks the body and drops the chunked coding curl re-applies itself" do
      cmd = curl_of("POST /a HTTP/1.1\r\nHost: h\r\nTransfer-Encoding: chunked\r\n\r\n" \
                    "5\r\nhello\r\n0\r\n\r\n", "https://h")
      cmd.should contain("--data-raw 'hello'")
      cmd.should_not contain("-H 'Transfer-Encoding: chunked'")
      cmd.should contain("# body de-chunked")
    end

    # Only the FINAL `chunked` is framing. A compressing coding under it is content the origin
    # still has to decode, so the layer stays on the command and the bytes stay compressed —
    # de-chunking is not decompressing (`Content-Encoding` is untouched for the same reason).
    it "peels only the final chunked coding, leaving a compressing one on the command" do
      cmd = curl_of("POST /a HTTP/1.1\r\nHost: h\r\nTransfer-Encoding: gzip, chunked\r\n\r\n" \
                    "4\r\nabcd\r\n0\r\n\r\n", "https://h")
      cmd.should contain("-H 'Transfer-Encoding: gzip'")
      cmd.should contain("--data-raw 'abcd'")
    end

    # A head that declares chunked over a body that is not chunk-framed — a hand-authored
    # Repeater request, an import that stored the entity. `dechunk` is tolerant and recovers
    # NOTHING from one, so peeling would have dropped the operator's body without a word.
    it "hands over a body the head only CLAIMS is chunked, rather than dropping it" do
      cmd = curl_of("POST /a HTTP/1.1\r\nHost: h\r\nTransfer-Encoding: chunked\r\n\r\nplain body",
        "https://h")
      cmd.should contain("--data-raw 'plain body'")
      cmd.should contain("# body sent as captured")
      cmd.should_not contain("de-chunked")
    end

    # A chunked stream cut at the capture cap still de-chunks to what it carried; the command
    # says the capture itself is short rather than pretending the entity is whole.
    it "names a chunked stream that never reached its 0-chunk" do
      cmd = curl_of("POST /a HTTP/1.1\r\nHost: h\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhel",
        "https://h")
      cmd.should contain("--data-raw 'hel'")
      cmd.should contain("never reached its terminating 0-chunk")
    end

    it "leaves a body alone when nothing declares chunked framing" do
      cmd = curl_of("POST /a HTTP/1.1\r\nHost: h\r\n\r\n5\r\nhello\r\n0\r\n\r\n", "https://h")
      cmd.should contain("--data-raw $'5\\r\\nhello")
      cmd.should_not contain("de-chunked")
    end
  end

  # RFC 9112 §5.2: a line starting with SP/HTAB continues the PREVIOUS field's value. `strip`ping
  # the name made a continuation that happens to carry a colon indistinguishable from a header of
  # its own, so the command SENT a header the wire never carried and truncated the value of the
  # one it did — while `--format json` (whose parser does not strip the name) reported a third
  # header set for the same head. A reproduction of a header-parsing difference must not have one
  # of its own.
  describe "an obs-fold continuation" do
    it "folds the continuation into the field above it instead of inventing a header" do
      cmd = curl_of("GET /a HTTP/1.1\r\nHost: h\r\nX-Long: part1\r\n  X-Fake: part2\r\nX-Last: z\r\n\r\n",
        "https://h")
      cmd.should contain("-H 'X-Long: part1 X-Fake: part2'")
      cmd.should_not contain("-H 'X-Fake")
      cmd.should contain("-H 'X-Last: z'")
    end

    it "folds a HTAB continuation, and a colon-less one, the same way" do
      cmd = curl_of("GET /a HTTP/1.1\r\nHost: h\r\nX-Csp: default-src 'self';\r\n\tscript-src 'none'\r\n\r\n",
        "https://h")
      cmd.should contain(%q(-H 'X-Csp: default-src '"'"'self'"'"'; script-src '"'"'none'"'"''))
    end
  end

  # `Host` is dropped because curl derives it from the URL — which is only the same header when
  # the capture's Host IS the URL's authority. A Host-header-injection capture is by definition
  # the case where it is not, and that is a test this proxy exists to make possible.
  describe "the Host header" do
    it "keeps a Host that disagrees with the connection authority" do
      cmd = curl_of("GET /x HTTP/1.1\r\nHost: evil.example\r\n\r\n", "https://acme.test")
      cmd.should contain("curl 'https://acme.test/x'")
      cmd.should contain("-H 'Host: evil.example'")
    end

    it "still drops the Host that only repeats the URL, default port spelled out or not" do
      curl_of("GET /x HTTP/1.1\r\nHost: acme.test:443\r\n\r\n", "https://acme.test")
        .should_not contain("-H 'Host:")
      curl_of("GET /x HTTP/1.1\r\nHost: ACME.test\r\n\r\n", "https://acme.test")
        .should_not contain("-H 'Host:")
      curl_of("GET /x HTTP/1.1\r\nHost: acme.test:8080\r\n\r\n", "http://acme.test:8080")
        .should_not contain("-H 'Host:")
    end
  end

  # An empty head has no request line, so there is nothing to reproduce — but `resolve_url` falls
  # back to the target base and the command came out `curl 'https://acme.test'`, a request the
  # capture never made, offered as if it were the capture.
  it "returns nil for a head with no request line rather than inventing GET /" do
    Gori::Export::Curl.text("", "https://acme.test").should be_nil
    Gori::Export::Curl.text("\r\n\r\n", "https://acme.test").should be_nil
  end

  # A curl `-H` with nothing after the colon REMOVES the header (it is how you suppress one of
  # curl's own defaults), so `-H 'X-Empty: '` sent no such field — measured against a raw
  # listener on curl 8.7.1, the request went out with X-Empty absent while the Go, Python and
  # fetch serializers of the same capture all put the empty field on the wire.
  it "sends an empty-valued header with curl's `Name;` form instead of dropping it" do
    cmd = curl_of("GET /x HTTP/1.1\r\nHost: h\r\nX-Empty:\r\nX-Blank:   \r\nX-Full: v\r\n\r\n", "http://h")
    cmd.should contain("-H 'X-Empty;'")
    cmd.should contain("-H 'X-Blank;'")
    cmd.should_not contain("X-Empty: ")
    cmd.should contain("-H 'X-Full: v'")
  end

  # curl expands `[a-b]` and `{x,y}` in the URL argument by default, which for a URL gori
  # RESOLVED is never what the operator meant. Measured against a raw listener, curl 8.7.1, one
  # command each: `?f=[1-3]` sent THREE requests (f=1, f=2, f=3), `?g={a,b}` sent two, and
  # `?fields[item]=id` — a JSON:API sparse fieldset, one of which sits in gori's own demo
  # project — died with `curl: (3) bad range in URL position 32` having sent nothing.
  describe "a URL curl would read as a glob" do
    it "adds --globoff when the URL holds a bracket or a brace" do
      curl_of("GET /q?f=[1-3] HTTP/1.1\r\nHost: h\r\n\r\n", "http://h").should contain("--globoff")
      curl_of("GET /q?g={a,b} HTTP/1.1\r\nHost: h\r\n\r\n", "http://h").should contain("--globoff")
      curl_of("GET /q?fields[item]=id HTTP/1.1\r\nHost: h\r\n\r\n", "http://h").should contain("--globoff")
    end

    it "leaves an ordinary URL without the flag" do
      curl_of("GET /q?a=1 HTTP/1.1\r\nHost: h\r\n\r\n", "http://h").should_not contain("--globoff")
    end

    # The one bracket that is legitimate. Harmless: curl parses a bracketed authority before
    # globbing, so the flag changes nothing on the wire — measured against an AF_INET6 listener,
    # `GET /p` / `Host: [::1]:9143` either way.
    it "fires on an IPv6 literal authority, which curl handles anyway" do
      cmd = curl_of("GET /p HTTP/1.1\r\nHost: [::1]:9143\r\n\r\n", "http://[::1]:9143")
      cmd.should contain("curl 'http://[::1]:9143/p'")
      cmd.should contain("--globoff")
    end

    it "keeps the URL itself literal — the flag is what disarms it, not an escape" do
      cmd = curl_of("GET /q?f=[1-3] HTTP/1.1\r\nHost: h\r\n\r\n", "http://h")
      cmd.lines.first.should eq("curl 'http://h/q?f=[1-3]' \\")
    end
  end

  # The URL is the one field every generated client re-reads, and left raw they split three
  # ways: curl lowercases the path escape and leaves the QUERY's high bytes alone, Go escapes
  # the path and writes RawQuery verbatim, requests/fetch/httpie encode both. Pre-encoding says
  # which bytes to ask for once — measured against a raw listener, all five then send
  # `GET /%ED%95%9C/caf%C3%A9?q=%ED%95%9C`.
  describe "a non-ASCII URL" do
    it "percent-encodes the path and query" do
      cmd = curl_of("GET /\u{d55c}?q=\u{d55c} HTTP/1.1\r\nHost: h\r\n\r\n", "http://h")
      cmd.should contain("curl 'http://h/%ED%95%9C?q=%ED%95%9C'")
    end

    it "leaves a non-ASCII authority alone for curl's own IDNA to handle" do
      cmd = curl_of("GET /a HTTP/1.1\r\nHost: \u{c1fc}\u{d551}\u{bab0}.\u{d55c}\u{ad6d}\r\n\r\n",
        "https://\u{c1fc}\u{d551}\u{bab0}.\u{d55c}\u{ad6d}")
      cmd.should contain("curl 'https://\u{c1fc}\u{d551}\u{bab0}.\u{d55c}\u{ad6d}/a'")
    end
  end

  # Both measured against a raw listener, curl 8.7.1, and both found by holding the export to
  # the import round trip (`spec/curl_round_trip_spec.cr`).
  describe "what curl would change on its own" do
    it "adds --path-as-is for a . or .. path segment, which curl collapses otherwise" do
      cmd = curl_of("GET /a/../etc/passwd HTTP/1.1\r\nHost: h\r\n\r\n", "http://h")
      cmd.should contain("--path-as-is")
      curl_of("GET /a/./b HTTP/1.1\r\nHost: h\r\n\r\n", "http://h").should contain("--path-as-is")
    end

    it "leaves the flag off a dotted name that is not a segment, and off a query" do
      curl_of("GET /a..b/.hidden HTTP/1.1\r\nHost: h\r\n\r\n", "http://h").should_not contain("--path-as-is")
      curl_of("GET /p?x=../y HTTP/1.1\r\nHost: h\r\n\r\n", "http://h").should_not contain("--path-as-is")
    end

    it "writes -H 'Content-Type:' for a body the capture sent without one" do
      cmd = curl_of("POST /a HTTP/1.1\r\nHost: h\r\nContent-Length: 3\r\n\r\nabc", "http://h")
      cmd.should contain("-H 'Content-Type:' \\\n  --data-raw 'abc'")
    end

    it "writes no suppression when the capture stated a Content-Type, or had no body" do
      curl_of("POST /a HTTP/1.1\r\nHost: h\r\ncontent-type: text/plain\r\n\r\nabc", "http://h")
        .should_not contain("'Content-Type:'")
      curl_of("POST /a HTTP/1.1\r\nHost: h\r\n\r\n", "http://h").should_not contain("Content-Type")
    end
  end

  # Each measured against a raw listener, curl 8.7.1: the command either reproduces the capture
  # or says in a `#` note why it cannot, never quietly sends a different request.
  describe "a capture curl would turn into a different request" do
    it "names a body framed by both Content-Length and chunked, and a tail past the 0-chunk" do
      cmd = curl_of("POST /a HTTP/1.1\r\nHost: h\r\nContent-Length: 4\r\nTransfer-Encoding: chunked\r\n\r\n" \
                    "5\r\nhello\r\n0\r\n\r\nGET /smuggled HTTP/1.1\r\n\r\n", "http://h")
      cmd.should contain("# Content-Length not sent")
      cmd.should contain("bytes after the terminating 0-chunk not sent")
      cmd.should_not contain("--data-raw carries")
      cmd.lines.none?(&.lstrip.starts_with?("-H 'Content-Length")).should be_true
    end

    it "keeps a Content-Length that disagrees with the body, or repeats" do
      curl_of("POST /a HTTP/1.1\r\nHost: h\r\nContent-Length: 3\r\n\r\nhello", "http://h")
        .should contain("-H 'Content-Length: 3'")
      curl_of("POST /a HTTP/1.1\r\nHost: h\r\nContent-Length: 5\r\nContent-Length: 5\r\n\r\nhello", "http://h")
        .scan("-H 'Content-Length: 5'").size.should eq(2)
    end

    it "sends each header line as captured, and does not read a spaced name as framing" do
      cmd = curl_of("POST /a HTTP/1.1\r\nHost: h\r\nX-A:   v  \r\nContent-Length : 5\r\n\r\nhello", "http://h")
      cmd.should contain("-H 'X-A:   v  '")
      cmd.should contain("-H 'Content-Length : 5'")
    end

    it "names a repeated Host curl cannot send" do
      cmd = curl_of("GET /a HTTP/1.1\r\nHost: a.test\r\nHost: b.test\r\n\r\n", "http://h")
      cmd.should contain("-H 'Host: a.test'")
      cmd.should_not contain("b.test'")
      cmd.should contain("# 1 more Host line not sent")
    end

    it "suppresses curl's own User-Agent and Accept when the capture had neither" do
      cmd = curl_of("GET /a HTTP/1.1\r\nHost: h\r\n\r\n", "http://h")
      cmd.should contain("-H 'User-Agent:'")
      cmd.should contain("-H 'Accept:'")
      kept = curl_of("GET /a HTTP/1.1\r\nHost: h\r\nUser-Agent: ua\r\naccept: */*\r\n\r\n", "http://h")
      kept.should_not contain("'User-Agent:'")
      kept.should_not contain("'Accept:'")
    end

    it "sends a request-target that does not open with / verbatim, and names an absolute-form rewrite" do
      curl_of("GET ?x=1 HTTP/1.1\r\nHost: h\r\n\r\n", "http://h").should contain("--request-target '?x=1'")
      curl_of("CONNECT h:443 HTTP/1.1\r\nHost: h:443\r\n\r\n", "http://h").should contain("--request-target 'h:443'")
      curl_of("GET http://h/x HTTP/1.1\r\nHost: other.test\r\n\r\n", "http://h")
        .should contain("# request-target sent in origin-form")
      # A forward-proxy capture: gori sent it upstream in origin-form too, so no note.
      curl_of("GET http://h/x HTTP/1.1\r\nHost: h\r\n\r\n", "http://h").should_not contain("# request-target")
    end

    it "counts only the bytes past the chunked body's closing blank line" do
      wire = "POST /a HTTP/1.1\r\nHost: h\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n\r\n"
      curl_of(wire, "http://h").should contain("# 2 bytes after the terminating 0-chunk")
    end

    it "names a request-line version curl cannot write" do
      {"HTTP/1.2", "HTTP/0.9", "http/1.1"}.each do |v|
        curl_of("GET /a #{v}\r\nHost: h\r\n\r\n", "http://h").should contain("# version #{v} sent as HTTP/1.1")
      end
      curl_of("GET /a HTTP/1.1\r\nHost: h\r\n\r\n", "http://h").should_not contain("# version")
    end
  end

  # The EARLIEST blank line ends the head, in any of the spellings the send path accepts — an
  # LF-framed head whose body holds a CRLFCRLF used to lose that body into its headers.
  it "splits a message on the earliest head terminator" do
    Gori::Export::Curl.split_message("GET / HTTP/1.1\nHost: h\n\nX: 1\r\n\r\nrest")
      .should eq({"GET / HTTP/1.1\nHost: h", "X: 1\r\n\r\nrest"})
  end

  describe "a body no shell argument can carry" do
    it "refuses a NUL-bearing body in a comment rather than sending a SHORTER one" do
      cmd = curl_of("POST /a HTTP/1.1\r\nHost: h\r\n\r\nab\u{0}cd", "http://h")
      cmd.should_not contain("--data-raw")
      cmd.should contain("# body omitted")
      cmd.should contain("--data-binary @FILE")
    end
  end
end

# #1389: a proxy capture carries the browser's `Proxy-Connection`, addressed to gori. A copied
# command sends it straight to the origin, so the exports leave it out — the replay does not.
describe "exports drop the headers a browser addressed to its proxy" do
  wire = "GET /p HTTP/1.1\r\nHost: a.test\r\nProxy-Connection: keep-alive\r\nX-Keep: 1\r\n\r\n"

  it "leaves Proxy-Connection out of the curl line" do
    line = Gori::Export::Curl.text(wire, "http://a.test").not_nil!
    line.downcase.should_not contain("proxy-connection")
    line.should contain("X-Keep: 1")
  end

  it "leaves it out of the generated clients too" do
    code = Gori::Export::PythonRequests.text(wire, "http://a.test").not_nil!
    code.downcase.should_not contain("proxy-connection")
    code.should contain("X-Keep")
  end
end

describe "Gori::Export::Curl notes" do
  it "escapes a control-byte header name in the NUL note" do
    cmd = Gori::Export::Curl.text("GET /a HTTP/1.1\r\nHost: h\r\nX\e]0;p\a\rY: be\u0000fore\r\n\r\n", "http://h").not_nil!
    cmd.lines.last.should start_with("# -H omitted for X\\x1b\\x5d0\\x3bp\\x07\\x0dY:")
    cmd.should_not contain('\e')
  end

  # A zsh without INTERACTIVE_COMMENTS (macOS's default) runs a pasted `#` line as a command, and
  # one continued onto the curl command was more arguments of it: a version token of
  # `HTTP/1.1|sh|'` piped the attacker's response into sh.
  it "writes notes a shell cannot run, on lines of their own" do
    {
      "GET /a HTTP/1.1|sh|'\r\nHost: h\r\nX|sh|y: \0\r\n\r\n",
      "GET http://h/'|sh;id>x|' HTTP/1.1\r\nHost: other\r\n\r\n",
      "G\0T /a HTTP/1.1\r\nHost: a\r\nHost: b\r\nContent-Length: 1\r\nTransfer-Encoding: chunked\r\n\r\n1\r\n\0\r\n0\r\nX: 1\r\n\r\n",
      "POST /a HTTP/1.1\r\nHost: h\r\nTransfer-Encoding: chunked\r\n\r\nplain",
      "GET /a b HTTP/1.1\r\nHost: h\r\n\r\n",
      "GET\t/a HTTP/1.1\r\nHost: h\r\n\r\n",
      "GET /a\0b HTTP/1.1\r\nHost: h\r\n\r\n",
    }.each do |wire|
      lines = Gori::Export::Curl.text(wire, "http://h").not_nil!.lines
      command, notes = lines.partition { |l| !l.starts_with?('#') }
      notes.should_not be_empty
      lines.should eq(command + notes)
      command.last?.try &.should_not end_with('\\')
      notes.each &.should match(%r{\A# (?:[A-Za-z0-9 ._/:+,%@-]|\\x[0-9a-f]{2})+\z})
    end
  end

  it "words its own part of a note so nothing in it needs escaping" do
    wire = "G\0T /a HTTP/1.2\r\nHost: a\r\nHost: b\r\nX-N: \0\r\nContent-Length: 1\r\nTransfer-Encoding: chunked\r\n\r\n1\r\n\0\r\n0\r\nX: 1\r\n\r\n"
    cmd = Gori::Export::Curl.text(wire, "http://h").not_nil!
    cmd.lines.count(&.starts_with?("# ")).should eq(8)
    cmd.should_not contain("\\x")
  end
end

# Values a page can put in a request, and random ones built from the same pieces.
private def hostile_values : Array(String)
  pieces = ["'", "\\", "\"", "$(echo x)", "`echo x`", "; echo x;", "\n", "!x", "#", " ", "a", "*", "{a,b}", "%", "\u{2019}",
            "\u{d55c}", String.new(Bytes[0xff]), "\t", "\e[201~", "\u009b"]
  random = Random.new(1)
  ["", "'", "\\", "''", "\\\\", "\\'", "'\\", "\\'; echo x; #", "\\\n"] +
    Array.new(200) { Array.new(random.rand(1..7)) { pieces.sample(random) }.join }
end

# `text` read as one word by fish's quoting rules, or nil when it is not one: `\'` and `\\` are
# escapes inside '…', and `"…"` takes `\\`, `\"` and `\$`.
private def fish_word(text : String) : String?
  io = IO::Memory.new
  quote = nil.as(UInt8?)
  bytes = text.to_slice
  i = 0
  while i < bytes.size
    b = bytes[i]
    nxt = bytes[i + 1]?
    if quote.nil?
      return nil unless b.in?(0x27_u8, 0x22_u8)
      quote = b
    elsif b == quote
      quote = nil
    elsif b == 0x5c_u8 && nxt && (nxt == 0x5c_u8 || nxt == quote || (quote == 0x22_u8 && nxt == 0x24_u8))
      io.write_byte(nxt)
      i += 1
    else
      io.write_byte(b)
    end
    i += 1
  end
  quote ? nil : String.new(io.to_slice)
end

# A target's JS can set a header value fetch allows — ESC and ^U included — and '…' carried those
# raw to the TTY that prints the command and the terminal it is pasted into, where `\e[201~`
# ends a bracketed paste and ^U kills the line. ANSI-C quoting keeps the bytes and drops the raw
# controls.
describe "Gori::Export::Curl.shell_quote" do
  it "keeps plain single quotes for printable text and a newline" do
    Gori::Export::Curl.shell_quote("it's\nfine").should eq(%('it'"'"'s\nfine'))
    Gori::Export::Curl.shell_quote(%({"a":"x\\"y","p":"C:\\dir"})).should eq(%('{"a":"x\\"y","p":"C:\\dir"}'))
    Gori::Export::Curl.shell_quote("").should eq("''")
  end

  # A `'` in $'…' is octal: an interactive bash 3.2 ends the quote at `\'` when it looks for a `!`
  # to expand from the history.
  it "switches to $'…' with octal escapes for control bytes, ' and \\" do
    Gori::Export::Curl.shell_quote("X-A: \e[201~\u0015; id>/tmp/pwn #'\\\n")
      .should eq("$'X-A: \\033[201~\\025; id>/tmp/pwn #\\047\\134\\n'")
  end

  # fish reads `\'` inside '…' as an escaped quote, so the POSIX `'\''` closed the quote for a
  # captured `\'` and ran what followed.
  it "moves a quote, and a backslash fish would read as an escape, out of the '…'" do
    Gori::Export::Curl.shell_quote("\\'; touch /tmp/pwn; #").should eq(%q(''"\\'"'; touch /tmp/pwn; #'))
    Gori::Export::Curl.shell_quote("\\\\srv\\x\\").should eq(%q(''"\\"'\srv\x'"\\"''))
  end

  it "is one word holding the same bytes in POSIX and in fish quoting" do
    hostile_values.each do |value|
      quoted = Gori::Export::Curl.shell_quote(value)
      words = Gori::Import::Shell.commands("x #{quoted}").first.words
      words.map(&.to_slice).should eq(["x".to_slice, value.to_slice])
      fish_word(quoted).try(&.to_slice).should eq(value.to_slice) unless quoted.starts_with?('$')
    end
  end

  it "reaches a command as the same bytes in every shell installed here" do
    posix_only!("runs the quoted word in the POSIX shells and fish")
    no_rc = {"HOME" => "/nonexistent", "ZDOTDIR" => "/nonexistent", "XDG_CONFIG_HOME" => "/nonexistent"}
    # dash and fish have no $'…'.
    {"sh" => false, "bash" => true, "zsh" => true, "ksh" => true, "fish" => false}.each do |name, ansi_c|
      shell = Process.find_executable(name) || next
      values = hostile_values.select { |v| ansi_c || !Gori::Export::Curl.shell_quote(v).starts_with?('$') }
      script = "printf '%s|' " + values.join(' ') { |v| Gori::Export::Curl.shell_quote(v) }
      got = IO::Memory.new
      Process.run(shell, ["-c", script], env: no_rc, output: got, error: Process::Redirect::Close)
      {name, got.to_slice}.should eq({name, values.join { |v| "#{v}|" }.to_slice})
    end
  end

  it "escapes a UTF-8 C1 control but keeps other non-ASCII verbatim" do
    Gori::Export::Curl.shell_quote("\u009b2J\u{d55c}\t").should eq("$'\\302\\2332J\u{d55c}\\t'")
    Gori::Export::Curl.shell_quote("\u{d55c}").should eq("'\u{d55c}'")
  end

  # gori's own cURL paste (`Import::Shell`) reads the quoting back to the same bytes — and, as
  # measured against bash, zsh and ksh, so does each shell (ksh93 is why the escapes are octal).
  it "round-trips every byte but NUL through gori's own shell splitter" do
    bytes = Bytes.new(255) { |i| (i + 1).to_u8 }
    s = String.new(bytes)
    words = Gori::Import::Shell.commands("x #{Gori::Export::Curl.shell_quote(s)}").first.words
    words[1].to_slice.should eq(bytes)
  end

  it "leaves no raw control byte in a command for a hostile header value" do
    cmd = Gori::Export::Curl.text("GET /a HTTP/1.1\r\nHost: h\r\nX-A: \e[201~\u0015; id #\r\n\r\n", "http://h").not_nil!
    cmd.should contain("-H $'X-A: \\033[201~\\025; id #'")
    cmd.to_slice.none? { |b| (b < 0x20 && b != 0x0a) || b == 0x7f }.should be_true
  end
end
