require "../spec_helper"

# A `Store::FlowDetail` the way a proxy capture stores one.
private def flow_detail(head : String, body : Bytes? = nil, version : String = "HTTP/1.1", *,
                        host : String = "h", sni : String? = nil) : Gori::Store::FlowDetail
  row = Gori::Store::FlowRow.new(
    id: 1_i64, created_at: 0_i64, scheme: "http", method: "GET", host: host, port: 80,
    target: "/", status: 200, size: 0_i64, state: Gori::Store::FlowState::Complete)
  Gori::Store::FlowDetail.new(row, version, head.to_slice, body, nil, nil, sni: sni)
end

private def with_secret(syntax : Gori::Env::Syntax, prefix : String = Gori::Env::DEFAULT_PREFIX, &)
  vars, was = Gori::Settings.env_vars, Gori::Settings.env_prefix
  Gori::Settings.env_vars = [{"SECRET", "s3cr3t"}, {"HOST", "real.test"}]
  Gori::Settings.env_prefix = prefix
  Gori::Env.bump_highlight_rev
  with_env_syntax(syntax) { yield }
ensure
  Gori::Settings.env_vars = vars if vars
  Gori::Settings.env_prefix = was if was
  Gori::Env.bump_highlight_rev
end

describe Gori::Repeater::FlowRequest do
  describe ".build_target / .parse_target" do
    it "omits the default port and round-trips a normal host" do
      t = Gori::Repeater::FlowRequest.build_target("https", "api.test", 443)
      t.should eq("https://api.test")
      Gori::Repeater::FlowRequest.parse_target(t).should eq({"https", "api.test", 443})
    end

    it "keeps a non-default port" do
      t = Gori::Repeater::FlowRequest.build_target("http", "api.test", 8080)
      t.should eq("http://api.test:8080")
      Gori::Repeater::FlowRequest.parse_target(t).should eq({"http", "api.test", 8080})
    end

    it "uses the standard ports for ws and wss targets" do
      Gori::Repeater::FlowRequest.parse_target("ws://api.test/socket").should eq({"ws", "api.test", 80})
      Gori::Repeater::FlowRequest.parse_target("wss://api.test/socket").should eq({"wss", "api.test", 443})
      Gori::Repeater::FlowRequest.build_target("wss", "api.test", 443).should eq("wss://api.test")
    end

    it "brackets an IPv6 literal host so it round-trips (was dropped to host=\"\")" do
      t = Gori::Repeater::FlowRequest.build_target("http", "::1", 80)
      t.should eq("http://[::1]")
      Gori::Repeater::FlowRequest.parse_target(t).should eq({"http", "::1", 80})
    end

    it "brackets an IPv6 literal host with a non-default port" do
      t = Gori::Repeater::FlowRequest.build_target("https", "2001:db8::1", 8443)
      t.should eq("https://[2001:db8::1]:8443")
      Gori::Repeater::FlowRequest.parse_target(t).should eq({"https", "2001:db8::1", 8443})
    end
  end

  # A page chooses the host of the request it makes, and every replay reads its target as text
  # the operator's `$ENV` resolves in.
  describe "a captured host or SNI that reads as a token" do
    fr = Gori::Repeater::FlowRequest
    head = "GET / HTTP/1.1\r\nHost: x\r\n\r\n"

    it "dials the captured host, and leaves the operator's own token alone" do
      [{Gori::Env::Syntax::Namespaced, "$", "$ENV."}, {Gori::Env::Syntax::Bare, "$", "$"},
       {Gori::Env::Syntax::Namespaced, "{{", "{{ENV."}, {Gori::Env::Syntax::Namespaced, "%", "%ENV."},
       {Gori::Env::Syntax::Bare, "~~", "~~"}].each do |syntax, prefix, sigil|
        with_secret(syntax, prefix) do
          host = "#{sigil}SECRET.evil.test"
          target = fr.build(flow_detail(head, host: host)).target
          fr.dial_target(target).should eq({"http", host, 80})
          fr.dial_target("http://#{sigil}HOST:81").should eq({"http", "real.test", 81})
        end
      end
    end

    it "keeps an ordinary host as it is, a lone sigil under the namespaced grammar included" do
      with_env_syntax(Gori::Env::Syntax::Namespaced) do
        fr.build_target("http", "a$b.test", 80).should eq("http://a$b.test")
        fr.build_target("http", "$env.b.test", 80).should eq("http://$env.b.test")
      end
    end

    it "reads a target's host as it is spelled" do
      fr.spelled_host("https://$ENV.HOST:8443/x").should eq("$ENV.HOST")
      fr.spelled_host("%24ENV.SECRET.evil.test").should eq("%24ENV.SECRET.evil.test")
      fr.spelled_host(" http://u:p@[::1]:80/ ").should eq("[::1]")
    end

    it "presents the captured SNI" do
      with_secret(Gori::Env::Syntax::Namespaced) do
        detail = flow_detail(head, sni: "$ENV.SECRET.evil.test")
        fr.captured_sni(detail).should eq("$ENV.SECRET.evil.test")
        [fr.seed_sni(detail), fr.build(detail).sni].each do |sni|
          fr.dial_sni(sni).should eq("$ENV.SECRET.evil.test")
        end
        fr.dial_sni("$ENV.HOST").should eq("real.test")
        # No dial value resolves a binding or a generator, so these are refused as typed ones are.
        expect_raises(Gori::Repeater::FlowRequest::DialTargetError) { fr.dial_sni(fr.seed_sni(flow_detail(head, sni: "$BIND.A.test"))) }
        # The host it only repeats needs no override, and `build` keeps an ordinary SNI either way.
        fr.build(flow_detail(head, host: "$ENV.SECRET", sni: "$ENV.SECRET")).sni.should be_nil
        fr.build(flow_detail(head, host: "a.test", sni: "a.test")).sni.should eq("a.test")
      end
      with_secret(Gori::Env::Syntax::Bare) do
        fr.dial_sni(fr.seed_sni(flow_detail(head, sni: "$SECRET.evil.test"))).to_s.should_not contain("s3cr3t")
      end
    end
  end

  describe ".resync_content_length" do
    it "rewrites an existing Content-Length to the actual body length" do
      # body is 10 bytes ("ABCDEFGHIJ") but the header claims 3 — resync corrects it
      wire = "POST /x HTTP/1.1\r\nContent-Length: 3\r\n\r\nABCDEFGHIJ".to_slice
      out = String.new(Gori::Repeater::FlowRequest.resync_content_length(wire))
      out.should eq("POST /x HTTP/1.1\r\nContent-Length: 10\r\n\r\nABCDEFGHIJ")
    end

    it "matches the byte length after env expansion grows the body" do
      # a $KEY expands to a longer value → CL must follow
      expanded = Gori::Env.expand_wire("POST /x HTTP/1.1\nContent-Length: 5\n\nvalue-here",
        {"K" => "value-here"}, "$")
      out = String.new(Gori::Repeater::FlowRequest.resync_content_length(expanded))
      out.should contain("Content-Length: 10\r\n")
    end

    # Leading blank lines put the separator at offset 0: the real request is not a body.
    it "names the line it would write without rebuilding the message" do
      wire = "POST / HTTP/1.1\r\nContent-Length: 1\r\nA: b\r\n\r\nh\xff\r\n\r\n".to_slice
      line = Gori::Repeater::FlowRequest.synced_length_line(wire)
      line.should eq("Content-Length: 6")
      synced = Gori::Repeater::FlowRequest.resync_content_length(wire)
      synced.should eq("POST / HTTP/1.1\r\nContent-Length: 6\r\nA: b\r\n\r\nh\xff\r\n\r\n".to_slice)
      Gori::Repeater::FlowRequest.synced_length_line(synced).should be_nil # already right
    end

    it "adds nothing when no start line precedes the separator" do
      wire = "\r\n\r\nGET / HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
      Gori::Repeater::FlowRequest.resync_content_length(wire).should eq(wire)
    end

    it "adds no header to a BODYLESS request (a GET with no Content-Length is untouched)" do
      wire = "GET /x HTTP/1.1\r\nHost: t\r\n\r\n".to_slice
      Gori::Repeater::FlowRequest.resync_content_length(wire).should eq(wire)
    end

    # The auto-CL toggle's whole job: an operator edits a repeater request, types a body, and
    # leaves the Content-Length out. Returning the bytes unchanged (the pre-fix behaviour) sent
    # a framing-ambiguous request that a spec-conforming origin reads as a ZERO-length body —
    # silently, while gori's own captured `request_body` still displayed the typed text.
    it "adds a Content-Length when a body has none" do
      wire = "POST /x HTTP/1.1\r\nHost: t\r\n\r\na=1&b=2".to_slice
      String.new(Gori::Repeater::FlowRequest.resync_content_length(wire))
        .should eq("POST /x HTTP/1.1\r\nHost: t\r\nContent-Length: 7\r\n\r\na=1&b=2")
    end

    # The captured-flow REPLAY path (and MCP `send_request{apply_rules}`, which runs past the
    # point `auto_content_length` was honoured) opts out: a capture that carried no CL — an
    # h2/gRPC streamed POST is stored exactly that way — is evidence, not a draft to complete.
    it "adds nothing when add_if_missing is false" do
      wire = "POST /x HTTP/1.1\r\nHost: t\r\n\r\na=1&b=2".to_slice
      Gori::Repeater::FlowRequest.resync_content_length(wire, add_if_missing: false).should eq(wire)
    end

    # A bare-LF header line makes `split("\r\n")` merge it into the line before, so the
    # Transfer-Encoding guard cannot see a TE that is really there. Adding a CL beside it would
    # hand back a CL.TE desync probe the operator never wrote, with the length counting the
    # CHUNKED wire bytes.
    it "refuses to add when a bare-LF line hides a Transfer-Encoding" do
      wire = "POST / HTTP/1.1\r\nHost: x\nTransfer-Encoding: chunked\r\n\r\n5\r\nHELLO\r\n0\r\n\r\n".to_slice
      Gori::Repeater::FlowRequest.resync_content_length(wire).should eq(wire)
    end

    # An LF-framed head means the first `\r\n\r\n` can occur inside the BODY — here inside a
    # smuggled inner request — so the "head" runs past the real terminator and the appended
    # header would land in the middle of the smuggled bytes.
    it "refuses to add when the CRLFCRLF terminator lands inside the body" do
      wire = "POST /x HTTP/1.1\nHost: v\n\nGET /admin HTTP/1.1\r\nHost: v\r\n\r\nX".to_slice
      Gori::Repeater::FlowRequest.resync_content_length(wire).should eq(wire)
    end

    it "leaves bytes without a CRLFCRLF separator untouched" do
      wire = "GET /x HTTP/1.1\r\nHost: t\r\n".to_slice
      Gori::Repeater::FlowRequest.resync_content_length(wire).should eq(wire)
    end

    # RFC 7230 §3.3.3 forbids sending Transfer-Encoding and Content-Length together, so a
    # message carrying both is a CL.TE / TE.CL smuggling probe and the disagreement IS the
    # test. `repeater create` (auto-CL on by default) used to "correct" the CL over the
    # chunked wire form — `Content-Length: 6` went out as `10` — turning the probe into a
    # different probe with no notice, while the sibling flow-replay path already knew better.
    it "leaves a message carrying Transfer-Encoding alone, Content-Length or not" do
      clte = "POST /clte HTTP/1.1\r\nHost: h\r\nContent-Length: 6\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\nGPOST".to_slice
      Gori::Repeater::FlowRequest.resync_content_length(clte).should eq(clte)
    end

    it "matches Transfer-Encoding case-insensitively and through leading OWS" do
      wire = "POST /x HTTP/1.1\r\n transfer-encoding: chunked\r\nContent-Length: 3\r\n\r\nABCDEFGHIJ".to_slice
      Gori::Repeater::FlowRequest.resync_content_length(wire).should eq(wire)
    end

    # The TUI editor has always refused to rewrite these (`RepeaterView#rewritable_length_header?`,
    # whose comment states the rule as "the test on screen must be the test on the wire") — and
    # the wire did it anyway, so one request had two Content-Lengths depending on where you
    # read it. Measured through `gori run repeater create -f req.txt` + `repeater send` against
    # a raw-socket origin: the stored/pane value `0abc`, the bytes the origin logged
    # `Content-Length: 2`. A malformed length is a desync primitive, so the repair also defused
    # the probe.
    it "leaves a deliberately malformed Content-Length alone (the editor guard's other half)" do
      %w[0abc +5 -1].each do |bad|
        wire = "POST /x HTTP/1.1\r\nHost: h\r\nContent-Length: #{bad}\r\n\r\nhi".to_slice
        Gori::Repeater::FlowRequest.resync_content_length(wire).should eq(wire)
      end
    end

    # `-H "Content-Length:"` sends the header with an EMPTY value, which is a different test
    # from omitting it — and inventing a number for it would make the flag read as a no-op.
    it "leaves an EMPTY Content-Length alone" do
      wire = "POST /x HTTP/1.1\r\nHost: h\r\nContent-Length:\r\n\r\nhi".to_slice
      Gori::Repeater::FlowRequest.resync_content_length(wire).should eq(wire)
    end

    # …and the guard is about the VALUE's shape, not about tidiness: leading zeros and OWS
    # around the digits are still an ordinary length auto-CL may keep honest, exactly as the
    # editor reads them (both strip before the digit test).
    it "still rewrites a padded / zero-padded decimal" do
      wire = "POST /x HTTP/1.1\r\nHost: h\r\nContent-Length:  0005  \r\n\r\nhi".to_slice
      String.new(Gori::Repeater::FlowRequest.resync_content_length(wire))
        .should contain("Content-Length: 2\r\n")
    end

    # A CL.CL desync probe: the disagreement IS the test, exactly as it is for the CL+TE pair.
    # Rewriting only the first (the sole one this rewrite can reach) turned `5`/`7` into
    # `2`/`7` — the operator's probe replaced by a different one, silently.
    it "leaves a message carrying TWO Content-Lengths alone" do
      wire = "POST /x HTTP/1.1\r\nHost: h\r\nContent-Length: 5\r\nContent-Length: 7\r\n\r\nhi".to_slice
      Gori::Repeater::FlowRequest.resync_content_length(wire).should eq(wire)
    end

    # The matcher that FINDS the line `lstrip`s, so a guard cannot be dodged by indenting —
    # right for a refusal, destructive for a rewrite, which replaces the WHOLE line. An
    # obs-fold continuation (RFC 9112 §5.2) came back unindented as a second real header.
    it "leaves an obs-fold continuation line alone" do
      wire = "POST /x HTTP/1.1\r\nHost: h\r\nX-Foo: bar\r\n Content-Length: 5\r\n\r\nhi".to_slice
      Gori::Repeater::FlowRequest.resync_content_length(wire).should eq(wire)
    end

    # Whitespace before the colon is the name a lenient origin still reads. Matching on
    # `name:` saw neither header, so a TE probe grew a Content-Length (TE.CL the operator
    # never wrote) and a spaced CL got a second, canonical one beside it (CL.CL).
    it "sees a framing header with whitespace before its colon, and leaves it alone" do
      te = "POST /x HTTP/1.1\r\nHost: h\r\nTransfer-Encoding : chunked\r\n\r\n0\r\n\r\nGPOST".to_slice
      Gori::Repeater::FlowRequest.resync_content_length(te).should eq(te)
      cl = "POST /x HTTP/1.1\r\nHost: h\r\nContent-Length : 5\r\n\r\nhi".to_slice
      Gori::Repeater::FlowRequest.resync_content_length(cl).should eq(cl)
    end
  end

  # ONE predicate, because the editor and the wire were reading two.
  describe "Proxy::Codec::Http1.rewritable_length_header?" do
    it "accepts a decimal, with or without padding and leading zeros" do
      Gori::Proxy::Codec::Http1.rewritable_length_header?("Content-Length: 5").should be_true
      Gori::Proxy::Codec::Http1.rewritable_length_header?("Content-Length:  0005  ").should be_true
    end

    it "refuses anything else — those are the operator's deliberate bytes" do
      Gori::Proxy::Codec::Http1.rewritable_length_header?("Content-Length: 0abc").should be_false
      Gori::Proxy::Codec::Http1.rewritable_length_header?("Content-Length: +5").should be_false
      Gori::Proxy::Codec::Http1.rewritable_length_header?("Content-Length:").should be_false
      # The mid-edit clobber shape the editor guard was written for: the next header still
      # glued to this line's tail. Rewriting replaces the WHOLE line, taking it with it.
      Gori::Proxy::Codec::Http1.rewritable_length_header?("Content-Length: 4GET / HTTP/1.1").should be_false
      Gori::Proxy::Codec::Http1.rewritable_length_header?("Content-Length").should be_false
      # An indented field name is an obs-fold continuation, not a header this may replace.
      Gori::Proxy::Codec::Http1.rewritable_length_header?(" Content-Length: 5").should be_false
      Gori::Proxy::Codec::Http1.rewritable_length_header?("\tContent-Length: 5").should be_false
      Gori::Proxy::Codec::Http1.rewritable_length_header?("Content-Length : 5").should be_false
    end
  end

  # The REQUEST-side fact behind the "captured incomplete" replay warning. It used to key on
  # `FlowRow#state`, which is the whole FLOW's — set by response-side failures too — so the
  # warning fired on essentially every flow whose response failed and prescribed `-b/--body`
  # on bodyless GETs that carry no Content-Length at all.
  describe ".request_short_of_framing?" do
    it "is FALSE for a bodyless GET (the control case: only its RESPONSE failed)" do
      head = "GET /r HTTP/1.1\r\nHost: h\r\nUser-Agent: curl/8.7.1\r\n\r\n".to_slice
      Gori::Repeater::FlowRequest.request_short_of_framing?(head, nil).should be_false
      Gori::Repeater::FlowRequest.request_short_of_framing?(head, Bytes.empty).should be_false
    end

    it "is TRUE for a POST whose stored body is shorter than its Content-Length" do
      head = "POST /u HTTP/1.1\r\nHost: h\r\nContent-Length: 100\r\n\r\n".to_slice
      Gori::Repeater::FlowRequest.request_short_of_framing?(head, "short".to_slice).should be_true
    end

    it "is FALSE when the stored body matches, or EXCEEDS, its Content-Length" do
      head = "POST /u HTTP/1.1\r\nContent-Length: 5\r\n\r\n".to_slice
      Gori::Repeater::FlowRequest.request_short_of_framing?(head, "hello".to_slice).should be_false
      # Over-long is a deliberate desync probe (the extra bytes are the smuggled prefix), not
      # a truncated capture — and the origin will not block on it.
      Gori::Repeater::FlowRequest.request_short_of_framing?(head, "hello-and-more".to_slice).should be_false
    end

    it "is TRUE for a chunked body cut before its terminating 0-chunk" do
      head = "POST /u HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n".to_slice
      Gori::Repeater::FlowRequest.request_short_of_framing?(head, "5\r\nhel".to_slice).should be_true
    end

    it "is FALSE for a complete chunked body, even when a CL disagrees" do
      head = "POST /u HTTP/1.1\r\nContent-Length: 999\r\nTransfer-Encoding: chunked\r\n\r\n".to_slice
      Gori::Repeater::FlowRequest.request_short_of_framing?(head, "5\r\nhello\r\n0\r\n\r\n".to_slice).should be_false
    end

    it "ignores an unparseable Content-Length rather than guessing" do
      head = "POST /u HTTP/1.1\r\nContent-Length: not-a-number\r\n\r\n".to_slice
      Gori::Repeater::FlowRequest.request_short_of_framing?(head, "x".to_slice).should be_false
    end
  end

  describe ".build — provenance of the absolute-form rewrite" do
    it "REPORTS the rewrite it makes, so a surface can say so" do
      built = Gori::Repeater::FlowRequest.build(flow_detail("GET http://evil.example/abs HTTP/1.1\r\nHost: evil.example\r\n\r\n"))
      String.new(built.bytes).should start_with("GET /abs HTTP/1.1\r\n")
      built.rewrote_request_line.should be_true
    end

    it "reports nothing when there was nothing to rewrite" do
      built = Gori::Repeater::FlowRequest.build(flow_detail("GET /abs HTTP/1.1\r\nHost: h\r\n\r\n"))
      built.rewrote_request_line.should be_false
    end

    # An absolute-form line is a proxy artifact on a proxy capture and the PAYLOAD on a flow
    # recorded from a direct send (routing / cache-poisoning / SSRF probes are written that
    # way). Nothing on the row tells them apart, so the operator gets the switch.
    it "keeps the stored line when the caller opts out of the rewrite" do
      head = "GET http://evil.example/abs HTTP/1.1\r\nHost: evil.example\r\n\r\n"
      built = Gori::Repeater::FlowRequest.build(flow_detail(head), rewrite_absolute_form: false)
      String.new(built.bytes).should eq(head)
      built.rewrote_request_line.should be_false
    end

    # The BACKSTOP for an h2 field list recorded as HTTP/1.1 head text: sent verbatim over h1
    # it makes `:method: POST` the start line, leaves every later header off by one, and gori
    # then reports the origin's status as if the request had gone out intact.
    it "refuses a head that opens with an HTTP/2 pseudo-header" do
      head = ":method: POST\r\n:path: /api\r\n:scheme: http\r\ncookie: sid=abc\r\n\r\n"
      expect_raises(Gori::Repeater::FlowRequest::PseudoHeaderHead, /pseudo-header/) do
        Gori::Repeater::FlowRequest.build(flow_detail(head))
      end
    end

    # …and refuses NOTHING else. P7 owns every other malformed head here; see
    # spec/cli/run/replay_reconstruct_spec.cr for the full set.
    it "still replays every other malformed head" do
      ["", "GET / HTTP/1.1", "GET /only-two-tokens\r\nHost: h\r\n\r\n",
       "GET /a b HTTP/1.1\r\nHost: h\r\n\r\n", String.new(Bytes[0x00, 0x01, 0xFF, 0x0A])].each do |head|
        Gori::Repeater::FlowRequest.build(flow_detail(head)) # must not raise
      end
    end
  end

  # `gori run repeater <flow-id> -X` (#1384): the method, and nothing else, is replaced.
  # gori's capture-only lines on a synthesized h2 head went on the wire as ordinary fields.
  describe ".build — h2 capture markers" do
    it "drops the trailer and push markers but keeps X-Gori-Protocol for the :protocol fold" do
      head = "CONNECT /ws HTTP/2\r\nHost: h\r\nX-Gori-Trailers: grpc-status\r\n" \
             "X-Gori-Pushed: server push promised on stream 1\r\nX-Gori-Protocol: websocket\r\n\r\n"
      built = Gori::Repeater::FlowRequest.build(flow_detail(head, version: "HTTP/2"))
      String.new(built.bytes).should eq("CONNECT /ws HTTP/2\r\nHost: h\r\nX-Gori-Protocol: websocket\r\n\r\n")
      # An h1 capture is the client's own bytes.
      h1 = Gori::Repeater::FlowRequest.build(flow_detail(head))
      String.new(h1.bytes).should contain("X-Gori-Trailers")
    end
  end

  describe ".unconditional" do
    it "drops the headers that ask about a cached copy from a request that reads" do
      head = "GET /a HTTP/1.1\r\nHost: h\r\nif-none-match: \"v1\"\r\nIf-Modified-Since: x\r\n y\r\nIf-Range: z\r\nRange: bytes=0-9\r\n\r\n"
      String.new(Gori::Repeater::FlowRequest.unconditional(head.to_slice)).should eq("GET /a HTTP/1.1\r\nHost: h\r\nRange: bytes=0-9\r\n\r\n")
    end

    it "leaves every other request as it is" do
      ["PUT /a HTTP/1.1\r\nHost: h\r\nIf-Match: \"v1\"\r\n\r\nIf-Match: x", "GET /a HTTP/1.1\r\nHost: h\r\n\r\n", "junk", ""].each do |wire|
        String.new(Gori::Repeater::FlowRequest.unconditional(wire.to_slice)).should eq(wire)
      end
    end
  end

  describe ".replace_method" do
    it "swaps the method and keeps the target, spacing, headers and body byte-exact" do
      wire = "GET  /a b\tHTTP/1.1\nHost: h\n\n".to_slice + Bytes[0xff]
      sent = Gori::Repeater::FlowRequest.replace_method(wire, "PURGE").not_nil!
      sent.should eq("PURGE  /a b\tHTTP/1.1\nHost: h\n\n".to_slice + Bytes[0xff])
    end

    it "edits the first non-blank line, and answers nil when there is none" do
      String.new(Gori::Repeater::FlowRequest.replace_method("\r\nGET / HTTP/1.1\r\n\r\n".to_slice, "POST").not_nil!)
        .should eq("\r\nPOST / HTTP/1.1\r\n\r\n")
      Gori::Repeater::FlowRequest.replace_method("\r\n\r\n".to_slice, "POST").should be_nil
    end
  end

  # `--path` (#1116): a per-send request-target override. Everything around the target is the
  # operator's (or the capture's) bytes and must come through untouched.
  describe ".replace_request_target" do
    it "swaps the target and keeps the method, version, headers and body byte-exact" do
      wire = "POST /api/v1/items/1 HTTP/1.1\r\nHost: h\r\nContent-Length: 2\r\n\r\n".to_slice + Bytes[0xff, 0x00]
      sent = Gori::Repeater::FlowRequest.replace_request_target(wire, "/api/v1/items/42?lang=en").not_nil!
      sent.should eq("POST /api/v1/items/42?lang=en HTTP/1.1\r\nHost: h\r\nContent-Length: 2\r\n\r\n".to_slice + Bytes[0xff, 0x00])
    end

    # A raw space in a target is a fuzzer/smuggling shape: the WHOLE old target goes, not its
    # first word with the rest left dangling in front of the version.
    it "replaces a target carrying a raw space whole" do
      sent = Gori::Repeater::FlowRequest.replace_request_target("GET /a b HTTP/1.1\r\n\r\n".to_slice, "/x")
      String.new(sent.not_nil!).should eq("GET /x HTTP/1.1\r\n\r\n")
    end

    it "keeps odd spacing and a bare-LF terminator as they were" do
      sent = Gori::Repeater::FlowRequest.replace_request_target("GET  /old\tHTTP/1.0\nX: 1\n\n".to_slice, "/new")
      String.new(sent.not_nil!).should eq("GET  /new\tHTTP/1.0\nX: 1\n\n")
    end

    it "runs the target to the end of a line with no version token" do
      String.new(Gori::Repeater::FlowRequest.replace_request_target("GET /old\r\n".to_slice, "/new").not_nil!)
        .should eq("GET /new\r\n")
    end

    # Where the scope gate reads the target is where it gets replaced, or the gate would judge
    # a URL this send does not go to.
    it "edits the first NON-blank line, where the scope gate reads the target" do
      sent = Gori::Repeater::FlowRequest.replace_request_target("\r\nGET /old HTTP/1.1\r\n\r\n".to_slice, "/new").not_nil!
      String.new(sent).should eq("\r\nGET /new HTTP/1.1\r\n\r\n")
      Gori::Outbound.request_target(sent).should eq("/new")
    end

    it "replaces an absolute-form target like any other" do
      sent = Gori::Repeater::FlowRequest.replace_request_target("GET http://h/p HTTP/1.1\r\n\r\n".to_slice, "/q")
      String.new(sent.not_nil!).should eq("GET /q HTTP/1.1\r\n\r\n")
    end

    # A version the old ASCII scan missed went with the target, leaving an HTTP/0.9-shaped line
    # in front of the headers — an origin answers that 400.
    it "keeps a version followed by trailing whitespace, or spelled in lowercase" do
      sent = Gori::Repeater::FlowRequest.replace_request_target("GET /x HTTP/1.1 \r\nHost: a\r\n\r\n".to_slice, "/new")
      String.new(sent.not_nil!).should eq("GET /new HTTP/1.1 \r\nHost: a\r\n\r\n")
      sent = Gori::Repeater::FlowRequest.replace_request_target("GET /x http/1.1\r\n\r\n".to_slice, "/new")
      String.new(sent.not_nil!).should eq("GET /new http/1.1\r\n\r\n")
    end

    it "inserts a target in front of the version when the line has none" do
      sent = Gori::Repeater::FlowRequest.replace_request_target("GET  HTTP/1.1\r\n\r\n".to_slice, "/new")
      String.new(sent.not_nil!).should eq("GET  /new HTTP/1.1\r\n\r\n")
    end

    # The splice and the scope gate have to agree on WHICH span is the target, or the gate
    # judges one path while the socket carries another.
    it "tokenizes like the scope gate, so the gate judges the target it was given" do
      {"GET\v/x HTTP/1.1\r\n\r\n", "GET\u00A0/x HTTP/1.1\r\n\r\n", " \f \r\nGET /x HTTP/1.1\r\n\r\n",
       "\f\r\nGET /x HTTP/1.1\r\n\r\n"}.each do |raw|
        sent = Gori::Repeater::FlowRequest.replace_request_target(raw.to_slice, "/admin").not_nil!
        Gori::Outbound.request_target(sent).should eq("/admin")
      end
    end

    it "steps over an invalid byte in the line by the one byte it occupies" do
      wire = "GET /".to_slice + Bytes[0xff] + " HTTP/1.1\r\n\r\n".to_slice
      sent = Gori::Repeater::FlowRequest.replace_request_target(wire, "/ok").not_nil!
      String.new(sent).should eq("GET /ok HTTP/1.1\r\n\r\n")
    end

    it "answers nil when there is no target to replace" do
      Gori::Repeater::FlowRequest.replace_request_target("GARBAGE\r\n\r\n".to_slice, "/x").should be_nil
      Gori::Repeater::FlowRequest.replace_request_target("GET \r\n".to_slice, "/x").should be_nil
      Gori::Repeater::FlowRequest.replace_request_target("GET\r\n\r\n".to_slice, "/x").should be_nil
      Gori::Repeater::FlowRequest.replace_request_target("\r\n\r\n".to_slice, "/x").should be_nil
      Gori::Repeater::FlowRequest.replace_request_target(Bytes.empty, "/x").should be_nil
    end
  end

  describe ".target_with_query" do
    it "appends the pairs in order, after an existing query and ahead of a raw fragment" do
      Gori::Repeater::FlowRequest.target_with_query(flow_detail("GET /a?x=1#frag HTTP/1.1\r\nHost: h\r\n\r\n"), ["b=1", "p=2"])
        .should eq("/a?x=1&b=1&p=2#frag")
      Gori::Repeater::FlowRequest.target_with_query(flow_detail("GET /a HTTP/1.1\r\nHost: h\r\n\r\n"), ["b=1"])
        .should eq("/a?b=1")
      Gori::Repeater::FlowRequest.target_with_query(flow_detail("GET /a?x=1& HTTP/1.1\r\nHost: h\r\n\r\n"), ["b=1"])
        .should eq("/a?x=1&b=1")
    end

    it "drops the named param's captured pairs before appending" do
      Gori::Repeater::FlowRequest.target_with_query(flow_detail("GET /a?u=1&x=2&u=3 HTTP/1.1\r\nHost: h\r\n\r\n"), ["u=9"], drop: "u")
        .should eq("/a?x=2&u=9")
      Gori::Repeater::FlowRequest.target_with_query(flow_detail("GET /a?u=1 HTTP/1.1\r\nHost: h\r\n\r\n"), ["b=1"], drop: "u")
        .should eq("/a?b=1")
    end

    it "answers nil for an asterisk-form target" do
      Gori::Repeater::FlowRequest.target_with_query(flow_detail("OPTIONS * HTTP/1.1\r\nHost: h\r\n\r\n"), ["b=1"]).should be_nil
    end

    it "answers nil when the request has no target to replace" do
      Gori::Repeater::FlowRequest.target_with_query(flow_detail("GARBAGE\r\n\r\n"), ["b=1"]).should be_nil
    end
  end

  describe ".retarget_version_line" do
    it "downgrades an h2-captured request line to HTTP/1.1 for the verbatim h1 send" do
      Gori::Repeater::FlowRequest.retarget_version_line("GET /a HTTP/2", false).should eq("GET /a HTTP/1.1")
    end

    it "upgrades an h1 request line to HTTP/2" do
      Gori::Repeater::FlowRequest.retarget_version_line("POST /a HTTP/1.1", true).should eq("POST /a HTTP/2")
    end

    it "no-ops (nil) when the version already matches the transport" do
      Gori::Repeater::FlowRequest.retarget_version_line("GET /a HTTP/1.1", false).should be_nil
      Gori::Repeater::FlowRequest.retarget_version_line("GET /a HTTP/2", true).should be_nil
    end

    it "bounds the version by the LAST space, tolerating a raw space in the target" do
      Gori::Repeater::FlowRequest.retarget_version_line("GET /a b HTTP/2", false).should eq("GET /a b HTTP/1.1")
    end

    it "leaves a line that isn't a recognizable request line alone (nil)" do
      Gori::Repeater::FlowRequest.retarget_version_line("not a request line", false).should be_nil
      Gori::Repeater::FlowRequest.retarget_version_line("GET /a", false).should be_nil
    end
  end

  describe ".downgrade_version_line" do
    it "rewrites a version an HTTP/1.x connection cannot carry" do
      Gori::Repeater::FlowRequest.downgrade_version_line("GET /a HTTP/2").should eq("GET /a HTTP/1.1")
      Gori::Repeater::FlowRequest.downgrade_version_line("POST /a HTTP/2.0").should eq("POST /a HTTP/1.1")
      Gori::Repeater::FlowRequest.downgrade_version_line("GET /a HTTP/3").should eq("GET /a HTTP/1.1")
    end

    # It runs unasked on every send, so — unlike `retarget_version_line`, which backs the
    # explicit ^V toggle — it must leave a version the operator meant alone.
    it "leaves every other version alone (nil)" do
      ["GET /a HTTP/1.1", "GET /a HTTP/1.0", "GET /a HTTP/0.9", "GET /a HTTP/9.9",
       "GET /a", "not a request line", "GET /a http/2"].each do |line|
        Gori::Repeater::FlowRequest.downgrade_version_line(line).should be_nil
      end
    end

    it "bounds the version by the LAST space, tolerating a raw space in the target" do
      Gori::Repeater::FlowRequest.downgrade_version_line("GET /a b HTTP/2").should eq("GET /a b HTTP/1.1")
    end
  end

  describe ".normalize_multipart_body" do
    it "restores the CRLF delimiters a multipart body needs" do
      raw = "POST /u HTTP/1.1\r\nContent-Type: multipart/form-data; boundary=B\r\n\r\n--B\nX: 1\n\nhi\n--B--\n".to_slice
      String.new(Gori::Repeater::FlowRequest.normalize_multipart_body(raw))
        .should eq("POST /u HTTP/1.1\r\nContent-Type: multipart/form-data; boundary=B\r\n\r\n--B\r\nX: 1\r\n\r\nhi\r\n--B--\r\n")
    end

    # A multibyte char in the head used to shift the CHAR-indexed split a byte early, so the
    # head's own `\r\n` came back `\r\r\n`.
    it "splits at the byte offset when the head carries a multibyte char" do
      raw = "POST /u HTTP/1.1\r\nX-N: é\r\nContent-Type: multipart/form-data; boundary=B\r\n\r\n--B\nhi\n--B--\n".to_slice
      String.new(Gori::Repeater::FlowRequest.normalize_multipart_body(raw))
        .should eq("POST /u HTTP/1.1\r\nX-N: é\r\nContent-Type: multipart/form-data; boundary=B\r\n\r\n--B\r\nhi\r\n--B--\r\n")
    end

    it "is idempotent on a body that already has CRLF" do
      raw = "POST /u HTTP/1.1\r\nContent-Type: multipart/mixed; boundary=B\r\n\r\n--B\r\n\r\nhi\r\n--B--\r\n".to_slice
      Gori::Repeater::FlowRequest.normalize_multipart_body(raw).should eq(raw)
    end

    it "matches the header name and media type case-insensitively" do
      raw = "POST /u HTTP/1.1\r\ncontent-type: MULTIPART/Form-Data; boundary=B\r\n\r\n--B\n--B--\n".to_slice
      String.new(Gori::Repeater::FlowRequest.normalize_multipart_body(raw)).should end_with("--B\r\n--B--\r\n")
    end

    # A bare 0x0A in any other body is a BYTE, not a line ending — this is the one media
    # type that opts out of `Env.expand_wire`'s head-only rule.
    it "leaves every other body untouched" do
      [
        "POST /x HTTP/1.1\r\nContent-Type: application/json\r\n\r\n{\n\"a\":1\n}",
        "POST /x HTTP/1.1\r\nContent-Type: application/octet-stream\r\n\r\n\x01\n\x02",
        "POST /x HTTP/1.1\r\n\r\nno content-type\nhere",
        "GET /x HTTP/1.1\r\nContent-Type: multipart/form-data\r\n\r\n", # head-only: no body to touch
        "GET /x HTTP/1.1\r\nContent-Type: multipart/form-data",         # not even a separator
      ].each do |text|
        raw = text.to_slice
        Gori::Repeater::FlowRequest.normalize_multipart_body(raw).should eq(raw)
      end
    end

    # A header VALUE that merely mentions multipart doesn't make the body one.
    it "keys on the Content-Type header, not on the text anywhere" do
      raw = "POST /x HTTP/1.1\r\nX-Note: multipart/form-data\r\n\r\na\nb".to_slice
      Gori::Repeater::FlowRequest.normalize_multipart_body(raw).should eq(raw)
    end

    # The step's premise ("the CRs are already gone — `TextArea#set_text` strips \r off every
    # line") became FALSE once the editor started round-tripping terminators exactly, so on a
    # CAPTURED upload it stopped restoring missing delimiters and started corrupting surviving
    # ones: `alpha\nbeta\ngamma\n` of file content came back `alpha\r\nbeta\r\ngamma\r\n`,
    # three bytes the operator never captured, with auto-Content-Length re-framing the body so
    # nothing hung and nothing said a word.
    it "leaves a CAPTURED multipart body byte-exact — its LFs are file content" do
      body = "--B\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a.txt\"\r\n" \
             "Content-Type: text/plain\r\n\r\nalpha\nbeta\ngamma\n\r\n--B--\r\n"
      raw = ("POST /u HTTP/1.1\r\nContent-Type: multipart/form-data; boundary=B\r\n" \
             "Content-Length: #{body.bytesize}\r\n\r\n" + body).to_slice
      Gori::Repeater::FlowRequest.normalize_multipart_body(raw).should eq(raw)
    end

    it "still fixes a freshly TYPED multipart, whose body has no CRLF anywhere" do
      raw = "POST /u HTTP/1.1\r\nContent-Type: multipart/form-data; boundary=B\r\n\r\n--B\nX: 1\n\nhi\n--B--\n".to_slice
      String.new(Gori::Repeater::FlowRequest.normalize_multipart_body(raw))
        .should end_with("--B\r\nX: 1\r\n\r\nhi\r\n--B--\r\n")
    end
  end

  describe ".default_port" do
    # Not `URI.default_port`: a scheme it knows (ftp=21, redis=6379) must still dial 80 here,
    # because the Fuzz/Miner/Sequencer plans take whatever scheme they are handed.
    it "is 443 for https/wss and 80 for every other scheme" do
      Gori::Repeater::FlowRequest.default_port("https").should eq(443)
      Gori::Repeater::FlowRequest.default_port("wss").should eq(443)
      Gori::Repeater::FlowRequest.default_port("ftp").should eq(80)
      Gori::Repeater::FlowRequest.default_port("redis").should eq(80)
    end
  end
end

describe "Gori::Repeater::FlowRequest.export_head" do
  # A copied command that kept the capture's larger Content-Length waited on bytes never stored.
  it "self-frames a capped request body over the stored bytes, and only then" do
    req_head = "POST /big HTTP/1.1\r\nHost: e.test\r\nContent-Length: 9000\r\n\r\n"
    resp_head = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n"
    row = Gori::Store::FlowRow.new(
      id: 1_i64, created_at: 0_i64, scheme: "http", method: "POST", host: "e.test",
      port: 80, target: "/big", status: 200, state: Gori::Store::FlowState::Complete,
      size: 0_i64, response_size: 0_i64)
    capped = Gori::Store::FlowDetail.new(row, "HTTP/1.1", req_head.to_slice, "short".to_slice,
      resp_head.to_slice, "ok".to_slice, request_body_truncated: true)
    String.new(Gori::Repeater::FlowRequest.export_head(capped)).should contain("Content-Length: 5\r\n")
    whole = Gori::Store::FlowDetail.new(row, "HTTP/1.1", req_head.to_slice, "short".to_slice,
      resp_head.to_slice, "ok".to_slice)
    String.new(Gori::Repeater::FlowRequest.export_head(whole)).should eq(req_head)
  end
end
