require "../../spec_helper"

{% skip_file if flag?(:without_http3) %}

require "../../support/h3_proxy_rig"

private alias Proxy = Gori::Proxy
private alias H3 = Gori::Proxy::H3
private alias Quic = Gori::Proxy::Quic
private alias Field = Gori::Proxy::H3::Qpack::Field
private alias Rig = H3ProxyRig::Rig
private alias Nat = H3ProxyRig::Nat
private alias Answer = H3ProxyRig::Answer

private REQ  = Gori::Store::RuleTarget::Request
private RESP = Gori::Store::RuleTarget::Response
private HEAD = Gori::Store::RulePart::Head
private BODY = Gori::Store::RulePart::Body
private STUB = Gori::Store::RuleOp::ShortCircuit
private SNI  = H3ProxyRig::SNI
private WAIT = H3ProxyRig::WAIT

describe Gori::Proxy::H3::Exchange do
  it "bounds read-ahead even for events with no payload" do
    ahead = H3::Exchange::ReadAhead.new(1)
    empty = H3::Other.new(0x21_u64, 0_u64, Bytes.empty)
    (H3::Exchange::MAX_BUFFERED_EVENTS - 1).times { ahead.append?(empty) }
    ahead.append?(empty).should be_true
    ahead.append?(empty).should be_false
  end

  it "counts both the encoded and decoded trailers separately from the body" do
    ahead = H3::Exchange::ReadAhead.new(1)
    block = Bytes[0, 0, 1]
    size = 34 # 'x', 'y' and 32 bytes of field overhead
    bytes = Bytes.new(H3::Exchange::MAX_BUFFERED_METADATA - size - block.size)
    ahead.append?(H3::Other.new(0x21_u64, bytes.size.to_u64, bytes)).should be_true
    ahead.append?(H3::Data.new(Bytes[1])).should be_true
    ahead.append?(H3::Headers.new([Field.new("x", "y")], block, size)).should be_true
    ahead.append?(H3::Other.new(0x21_u64, 1_u64, Bytes[1])).should be_false
  end

  it "forwards a request body and trailers, and the response's, in both directions" do
    H3ProxyRig.with_rig do |rig, origin|
      origin.on do |req, stream|
        H3Origin.respond(stream, 201, {"content-type" => "application/octet-stream"},
          "got #{req.body.size} bytes: #{String.new(req.body[0, 5])}", trailers: [{"x-checksum", "abc"}])
      end
      conn = rig.dial
      stream = conn.open_request(WAIT)
      stream.read_timeout = WAIT
      stream.write_headers(H3ProxyRig.get("/upload", method: "POST") + [Field.new("content-type", "text/plain")])
      body = "hello" + "z" * 200_000
      stream.write_data(body.to_slice)
      stream.write_headers([Field.new("x-request-trailer", "t1")])
      stream.finish
      answer = H3ProxyRig.read_answer(stream)
      answer.status.should eq("201")
      answer.body.should eq("got #{body.bytesize} bytes: hello")
      answer.trailers.should eq([{"x-checksum", "abc"}])
      origin.requests.first.trailers.should eq([{"x-request-trailer", "t1"}])

      rig.sink.await
      flow = rig.sink.requests.first
      flow.body_size.should eq(body.bytesize)
      String.new(flow.body.not_nil!).should eq(body)
      H3ProxyRig.head_text(flow.head).should contain("x-request-trailer")
      H3ProxyRig.head_text(rig.sink.responses.first.head).should contain("x-checksum")
      conn.close
    end
  end

  it "passes the peer's own HEADERS frame through byte for byte when nothing changed it" do
    H3ProxyRig.with_rig do |rig, origin|
      seen_block = Channel(Bytes).new(1)
      origin.raw do |stream|
        event = stream.read_event.as(H3::Headers)
        seen_block.send(event.block)
        while stream.read_event
        end
        H3Origin.respond(stream, 200, {"x-a" => "1"}, "ok")
      end
      conn = rig.dial
      stream = conn.open_request(WAIT)
      stream.read_timeout = WAIT
      sent = stream.write_headers(H3ProxyRig.get("/raw") + [Field.new("x-mixed-CASE", "v")])
      stream.finish
      answer = H3ProxyRig.read_answer(stream)
      answer.status.should eq("200")
      # A client told the dynamic table is off writes a section that stands on its own, and
      # gori forwards that section, not a re-encoding of it.
      seen_block.receive.should eq(sent)
      conn.peer_settings.not_nil!.should contain({H3::Settings::QPACK_MAX_TABLE_CAPACITY, 0_u64})
      conn.close
    end
  end

  it "relays an interim response and records it beside the final one" do
    H3ProxyRig.with_rig do |rig, origin|
      origin.raw do |stream|
        while stream.read_event
        end
        stream.write_headers([Field.new(":status", "103"), Field.new("link", "</a.css>; rel=preload")])
        H3Origin.respond(stream, 200, body: "final")
      end
      conn = rig.dial
      stream = conn.open_request(WAIT)
      stream.read_timeout = WAIT
      stream.write_headers(H3ProxyRig.get("/hints"))
      stream.finish
      first = stream.read_event.as(H3::Headers)
      first.fields.first.value.should eq("103")
      H3ProxyRig.read_answer(stream).body.should eq("final")
      rig.sink.await
      response = rig.sink.responses.first
      response.status.should eq(200)
      response.interims.not_nil!.heads.map(&.status).should eq([103])
      conn.close
    end
  end

  it "records an aborted flow when the origin resets the stream" do
    H3ProxyRig.with_rig do |rig, origin|
      origin.raw do |stream|
        while stream.read_event
        end
        stream.write_headers([Field.new(":status", "200")])
        stream.write_data("partial".to_slice)
        stream.stream.drain(2.seconds)
        stream.stream.reset(H3::Code::INTERNAL_ERROR)
      end
      conn = rig.dial
      stream = conn.open_request(WAIT)
      stream.read_timeout = WAIT
      stream.write_headers(H3ProxyRig.get("/cut"))
      stream.finish
      expect_raises(IO::Error) { H3ProxyRig.read_answer(stream) }
      rig.sink.await
      response = rig.sink.responses.first
      response.state.should eq(Gori::Store::FlowState::Aborted)
      response.error.not_nil!.should contain("origin")
      conn.close
    end
  end

  it "tells the origin when the client gives a request up" do
    H3ProxyRig.with_rig do |rig, origin|
      cancelled = Channel(String).new(1)
      origin.raw do |stream|
        stream.read_event
        begin
          stream.read_timeout = WAIT
          while stream.read_event
          end
          cancelled.send("finished")
        rescue ex : IO::Error
          cancelled.send(ex.message || "reset")
        end
      end
      conn = rig.dial
      stream = conn.open_request(WAIT)
      stream.write_headers(H3ProxyRig.get("/slow", method: "POST"))
      stream.write_data("part".to_slice)
      sleep 100.milliseconds
      stream.abort(H3::Code::REQUEST_CANCELLED)
      select
      when why = cancelled.receive
        why.should contain("H3_REQUEST_CANCELLED")
      when timeout(WAIT)
        fail "the origin never learned the request was cancelled"
      end
      rig.sink.await
      rig.sink.responses.first.state.should eq(Gori::Store::FlowState::Aborted)
      conn.close
    end
  end

  it "applies a Match&Replace head rule in each direction and records what it replaced" do
    H3ProxyRig.with_project do |rules, ic, _scope, _store|
      rules.add(REQ, HEAD, "x-token: client", "x-token: rewritten").should be_true
      rules.add(RESP, HEAD, "x-server: origin", "x-server: gori").should be_true
      H3ProxyRig.with_rig(rules: rules, interceptor: ic) do |rig, origin|
        origin.on { |_req, stream| H3Origin.respond(stream, 200, {"x-server" => "origin"}, "ok") }
        conn = rig.dial
        answer = H3ProxyRig.exchange(conn, H3ProxyRig.get("/rule") + [Field.new("x-token", "client")])
        answer["x-server"].should eq("gori")
        origin.requests.first["x-token"].should eq("rewritten")
        rig.sink.await
        flow = rig.sink.requests.first
        H3ProxyRig.head_text(flow.head).should contain("x-token: rewritten")
        flow.rewrite.not_nil!.hits.size.should eq(1)
        H3ProxyRig.head_text(flow.rewrite.not_nil!.head).should contain("x-token: client")
        response = rig.sink.responses.first
        H3ProxyRig.head_text(response.head).should contain("x-server: gori")
        H3ProxyRig.head_text(response.rewrite.not_nil!.head).should contain("x-server: origin")
        conn.close
      end
    end
  end

  it "rewrites a request and a response body with a body rule and fixes the length" do
    H3ProxyRig.with_project do |rules, ic, _scope, _store|
      rules.add(REQ, BODY, "hunter2", "REDACTED", host: SNI).should be_true
      rules.add(RESP, BODY, "SECRET", "", host: SNI).should be_true
      H3ProxyRig.with_rig(rules: rules, interceptor: ic) do |rig, origin|
        origin.on do |req, stream|
          reply = "the SECRET is #{String.new(req.body)}"
          H3Origin.respond(stream, 200, {"content-length" => reply.bytesize.to_s}, reply)
        end
        conn = rig.dial
        body = "pw=hunter2"
        answer = H3ProxyRig.exchange(conn, H3ProxyRig.get("/login", method: "POST") + [Field.new("content-length", body.bytesize.to_s)], body)
        answer.body.should eq("the  is pw=REDACTED")
        answer["content-length"].should eq("the  is pw=REDACTED".bytesize.to_s)
        seen = origin.requests.first
        String.new(seen.body).should eq("pw=REDACTED")
        seen["content-length"].should eq("pw=REDACTED".bytesize.to_s)
        rig.sink.await
        String.new(rig.sink.requests.first.body.not_nil!).should eq("pw=REDACTED")
        String.new(rig.sink.requests.first.rewrite.not_nil!.body.not_nil!).should eq("pw=hunter2")
        conn.close
      end
    end
  end

  it "streams the original body and trailers in order when read-ahead runs out of space" do
    H3ProxyRig.with_project do |rules, ic, _scope, _store|
      rules.add(RESP, BODY, "hello", "changed", host: SNI).should be_true
      H3ProxyRig.with_rig(rules: rules, interceptor: ic) do |rig, origin|
        origin.on do |_req, stream|
          stream.write_headers([Field.new(":status", "200")])
          stream.write_data("hel".to_slice)
          part = Bytes.new(H3::RequestStream::OTHER_KEEP)
          (H3::Exchange::MAX_BUFFERED_METADATA // part.size).times { stream.write_frame(0x21_u64, part) }
          stream.write_frame(0x40_u64, Bytes[1])
          stream.write_data("lo".to_slice)
          stream.write_headers([Field.new("x-end", "yes")])
          stream.finish
        end
        conn = rig.dial
        answer = H3ProxyRig.exchange(conn, H3ProxyRig.get("/metadata"))
        answer.body.should eq("hello")
        answer.trailers.should eq([{"x-end", "yes"}])
        rig.sink.await
        rig.sink.responses.first.advisory.not_nil!.should contain("read-ahead")
        types = rig.sink.frames.select { |f| f[:stream] == 0 && f[:direction] == "in" }.map(&.[:type])
        padding = Array.new(H3::Exchange::MAX_BUFFERED_METADATA // H3::RequestStream::OTHER_KEEP, 0x21_u64)
        types.first(2).should eq([H3::Frame::HEADERS, H3::Frame::DATA])
        types.last(2).should eq([H3::Frame::DATA, H3::Frame::HEADERS])
        types.reject { |type| type == H3::Frame::DATA }.should eq([H3::Frame::HEADERS] + padding + [0x40_u64, H3::Frame::HEADERS])
        conn.close
      end
    end
  end

  it "answers a short-circuit rule itself and never opens the request upstream" do
    H3ProxyRig.with_project do |rules, ic, _scope, _store|
      rules.add(REQ, HEAD, "/stubbed", "201 Created\nX-Stub: yes\nConnection: close\n\nFROM-RULE", op: STUB).should be_true
      H3ProxyRig.with_rig(rules: rules, interceptor: ic) do |rig, origin|
        conn = rig.dial
        answer = H3ProxyRig.exchange(conn, H3ProxyRig.get("/stubbed", method: "POST"), "ignored body")
        answer.status.should eq("201")
        answer["x-stub"].should eq("yes")
        answer["connection"].should be_nil
        answer.body.should eq("FROM-RULE")
        H3ProxyRig.exchange(conn, H3ProxyRig.get("/real")).status.should eq("200")
        origin.requests.map(&.path).should eq(["/real"])
        rig.sink.await(2)
        stubbed = rig.sink.requests.find(&.target.==("/stubbed")).not_nil!
        stubbed.short_circuited?.should be_true
        String.new(stubbed.body.not_nil!).should eq("ignored body")
        conn.close
      end
    end
  end

  it "refuses an out-of-scope request under the sandbox with a 403 and sends nothing" do
    H3ProxyRig.with_project do |rules, ic, scope, _store|
      scope.add("include", "string", "https://localhost/allowed")
      scope.enable_sandbox
      H3ProxyRig.with_rig(rules: rules, interceptor: ic) do |rig, origin|
        conn = rig.dial
        H3ProxyRig.exchange(conn, H3ProxyRig.get("/allowed/x")).status.should eq("200")
        blocked = H3ProxyRig.exchange(conn, H3ProxyRig.get("/secret"))
        blocked.status.should eq("403")
        blocked["x-gori-sandbox"].should eq("blocked")
        blocked.body.should contain("outside this project's scope")
        # A stream that names another authority on this connection is judged on both names.
        H3ProxyRig.exchange(conn, H3ProxyRig.get("/allowed/x", authority: "evil.test")).status.should eq("403")
        origin.requests.map(&.path).should eq(["/allowed/x"])
        rig.sink.await(3)
        refused = rig.sink.responses.select(&.state.aborted?)
        refused.size.should eq(2)
        refused.each(&.error.should(eq(Gori::Outbound::SANDBOX_ERROR)))
        conn.close
      end
    end
  end

  it "holds a request at Intercept and sends the operator's edit" do
    H3ProxyRig.with_project do |rules, ic, _scope, _store|
      ic.toggle
      H3ProxyRig.with_rig(rules: rules, interceptor: ic) do |rig, origin|
        origin.on { |req, stream| H3Origin.respond(stream, 200, body: "saw #{req.path} #{String.new(req.body)}") }
        conn = rig.dial
        result = Channel(Answer).new(1)
        body = "a=1"
        spawn { result.send(H3ProxyRig.exchange(conn, H3ProxyRig.get("/held", method: "POST") + [Field.new("content-length", "3")], body)) }
        item = H3ProxyRig.await_held(ic)
        item.http3?.should be_true
        item.http2?.should be_false
        item.head_only?.should be_false
        raw = String.new(item.raw)
        raw.should start_with("POST /held HTTP/3\r\n")
        raw.should end_with("\r\n\r\na=1")
        origin.requests.should be_empty
        edited = raw.sub("/held", "/edited").sub("content-length: 3", "content-length: 5").sub("a=1", "a=123")
        ic.forward(item.id, edited.to_slice).should be_true
        answer = result.receive
        answer.body.should eq("saw /edited a=123")
        rig.sink.await
        flow = rig.sink.requests.first
        flow.target.should eq("/edited")
        String.new(flow.intercept_original.not_nil!).should contain("POST /held HTTP/3")
        conn.close
      end
    end
  end

  it "drops a held request without sending it" do
    H3ProxyRig.with_project do |rules, ic, _scope, _store|
      ic.toggle
      H3ProxyRig.with_rig(rules: rules, interceptor: ic) do |rig, origin|
        conn = rig.dial
        failed = Channel(Bool).new(1)
        spawn do
          H3ProxyRig.exchange(conn, H3ProxyRig.get("/dropped"))
          failed.send(false)
        rescue IO::Error
          failed.send(true)
        end
        item = H3ProxyRig.await_held(ic)
        ic.drop(item.id).should be_true
        failed.receive.should be_true
        origin.requests.should be_empty
        rig.sink.await
        rig.sink.responses.first.error.should eq(Gori::Interceptor::DROP_REQUEST_REASON)
        conn.close
      end
    end
  end

  it "binds an extract rule from the delivered head and from the delivered body" do
    with_store do |store|
      bindings = Gori::Bindings.load(store)
      bindings.add("SESSION", "path:/login", Gori::ExtractKind::Cookie, "sid").should be_nil
      bindings.add("CSRF", "path:/form", Gori::ExtractKind::JsonPath, "csrf").should be_nil
      H3ProxyRig.with_rig(bindings: bindings) do |rig, origin|
        origin.on do |req, stream|
          if req.path == "/login"
            H3Origin.respond(stream, 200, {"set-cookie" => "sid=h3t0ken; Path=/"}, "welcome")
          else
            H3Origin.respond(stream, 200, {"content-type" => "application/json"}, %({"csrf":"tok-9"}))
          end
        end
        conn = rig.dial
        H3ProxyRig.exchange(conn, H3ProxyRig.get("/login")).status.should eq("200")
        H3ProxyRig.exchange(conn, H3ProxyRig.get("/form")).status.should eq("200")
        rig.sink.await(2)
        bindings.values["SESSION"].should eq("h3t0ken")
        bindings.values["CSRF"].should eq("tok-9")
        conn.close
      end
    end
  end

  it "appends an event stream to its flow while the response is still open" do
    H3ProxyRig.with_rig do |rig, origin|
      release = Channel(Nil).new(1)
      origin.raw do |stream|
        while stream.read_event
        end
        stream.write_headers([Field.new(":status", "200"), Field.new("content-type", "text/event-stream")])
        stream.write_data("data: one\n\n".to_slice)
        release.receive
        stream.write_data("data: two\n\n".to_slice)
        stream.finish
      end
      conn = rig.dial
      stream = conn.open_request(WAIT)
      stream.read_timeout = WAIT
      stream.write_headers(H3ProxyRig.get("/events"))
      stream.finish
      stream.read_event.as(H3::Headers)
      String.new(stream.read_event.as(H3::Data).bytes).should eq("data: one\n\n")
      select
      when rig.sink.live_seen.receive
      when timeout(WAIT)
        fail "the open event stream was never written to its flow"
      end
      rig.sink.live.join.should eq("data: one\n\n")
      rig.sink.responses.should be_empty
      release.send(nil)
      while stream.read_event
      end
      rig.sink.await
      rig.sink.responses.first.state.should eq(Gori::Store::FlowState::Complete)
      conn.close
    end
  end

  it "holds a response at Intercept and delivers the operator's edit" do
    H3ProxyRig.with_project do |rules, ic, _scope, _store|
      ic.toggle
      ic.set_direction(Gori::Interceptor::Direction::ResponseOnly)
      H3ProxyRig.with_rig(rules: rules, interceptor: ic) do |rig, origin|
        origin.on { |_req, stream| H3Origin.respond(stream, 200, {"content-length" => "6", "x-kind" => "real"}, "secret") }
        conn = rig.dial
        result = Channel(Answer).new(1)
        spawn { result.send(H3ProxyRig.exchange(conn, H3ProxyRig.get("/resp"))) }
        item = H3ProxyRig.await_held(ic)
        item.http3?.should be_true
        raw = String.new(item.raw)
        raw.should start_with("HTTP/3 200")
        raw.should end_with("\r\n\r\nsecret")
        ic.forward(item.id, raw.sub("x-kind: real", "x-kind: edited").sub("content-length: 6", "content-length: 4")
          .sub("secret", "open").to_slice).should be_true
        answer = result.receive
        answer["x-kind"].should eq("edited")
        answer.body.should eq("open")
        rig.sink.await
        response = rig.sink.responses.first
        String.new(response.body.not_nil!).should eq("open")
        String.new(response.intercept_original.not_nil!).should contain("x-kind: real")
        conn.close
      end
    end
  end

  it "passes a frame it does not know, in its place between the others" do
    H3ProxyRig.with_rig do |rig, origin|
      seen = Channel(Array({UInt64, UInt64})).new(1)
      origin.raw do |stream|
        while stream.read_event
        end
        seen.send(stream.frames.dup)
        stream.write_headers([Field.new(":status", "200")])
        stream.write_frame(0x21_u64, "grease".to_slice)
        stream.write_data("ok".to_slice)
        stream.finish
      end
      conn = rig.dial
      stream = conn.open_request(WAIT)
      stream.read_timeout = WAIT
      stream.write_headers(H3ProxyRig.get("/odd", method: "POST"))
      stream.write_frame(0x40_u64, "xyz".to_slice)
      stream.write_data("abc".to_slice)
      stream.finish
      events = [] of H3::Event
      while event = stream.read_event
        events << event
      end
      seen.receive.map(&.[0]).should eq([H3::Frame::HEADERS, 0x40_u64, H3::Frame::DATA])
      events.map(&.class).should eq([H3::Headers, H3::Other, H3::Data])
      String.new(events[1].as(H3::Other).payload).should eq("grease")
      conn.close
    end
  end

  it "forwards a head it cannot parse as the client sent it, and records it" do
    H3ProxyRig.with_rig do |rig, origin|
      seen = Channel(Array({String, String})).new(1)
      origin.raw do |stream|
        seen.send(stream.read_event.as(H3::Headers).fields.map(&.to_tuple))
        while stream.read_event
        end
        H3Origin.respond(stream, 400, body: "no method")
      end
      conn = rig.dial
      fields = [Field.new(":scheme", "https"), Field.new(":authority", SNI), Field.new(":path", "/odd"),
                Field.new(":path", "/twice")]
      answer = H3ProxyRig.exchange(conn, fields)
      answer.status.should eq("400")
      seen.receive.should eq(fields.map(&.to_tuple))
      rig.sink.await
      rig.sink.requests.first.http_version.should eq("HTTP/3")
      conn.close
    end
  end

  it "aborts a head it cannot judge under the sandbox instead of forwarding it" do
    H3ProxyRig.with_project do |rules, ic, scope, _store|
      scope.add("include", "string", "https://localhost/")
      scope.enable_sandbox
      H3ProxyRig.with_rig(rules: rules, interceptor: ic) do |rig, origin|
        conn = rig.dial
        stream = conn.open_request(WAIT)
        stream.read_timeout = WAIT
        stream.write_headers([Field.new(":scheme", "https"), Field.new(":authority", SNI), Field.new(":path", "/")])
        stream.finish
        error = expect_raises(IO::Error) { H3ProxyRig.read_answer(stream) }
        error.message.not_nil!.should contain("H3_MESSAGE_ERROR")
        origin.requests.should be_empty
        # The connection is not the stream: the next request is served.
        H3ProxyRig.exchange(conn, H3ProxyRig.get("/fine")).status.should eq("200")
        rig.sink.await(2)
        rig.sink.responses.map(&.error).should contain(H3::Exchange::SANDBOX_MALFORMED_REASON)
        conn.close
      end
    end
  end

  it "injects a stub's fault as a reset of that one stream" do
    H3ProxyRig.with_project do |rules, ic, _scope, _store|
      rules.add(REQ, HEAD, "/pay", "", op: STUB, respond: Gori::Store::RespondKind::Fault,
        respond_args: %({"fault":"reset"})).should be_true
      H3ProxyRig.with_rig(rules: rules, interceptor: ic) do |rig, origin|
        conn = rig.dial
        stream = conn.open_request(WAIT)
        stream.read_timeout = WAIT
        stream.write_headers(H3ProxyRig.get("/pay"))
        stream.finish
        error = expect_raises(IO::Error) { H3ProxyRig.read_answer(stream) }
        error.message.not_nil!.should contain("H3_INTERNAL_ERROR")
        # The fault is the stream's, not the connection's.
        H3ProxyRig.exchange(conn, H3ProxyRig.get("/other")).status.should eq("200")
        origin.requests.map(&.path).should eq(["/other"])
        rig.sink.await(2)
        faulted = rig.sink.responses.find(&.state.aborted?).not_nil!
        faulted.error.not_nil!.should contain("injected reset")
        conn.close
      end
    end
  end

  it "accepts the preamble limit and refuses another frame on just that stream" do
    H3ProxyRig.with_rig do |rig, origin|
      conn = rig.dial
      stream = conn.open_request(WAIT)
      stream.read_timeout = WAIT
      H3::Exchange::MAX_PREAMBLE.times { stream.write_frame(0x21_u64, Bytes.empty) }
      stream.write_headers(H3ProxyRig.get("/at-limit"))
      stream.finish
      H3ProxyRig.read_answer(stream).status.should eq("200")
      rig.sink.frames.count { |f| f[:type] == 0x21_u64 }.should eq(H3::Exchange::MAX_PREAMBLE)

      stream = conn.open_request(WAIT)
      stream.read_timeout = WAIT
      (H3::Exchange::MAX_PREAMBLE + 1).times { stream.write_frame(0x21_u64, Bytes.empty) }
      expect_raises(IO::Error, /H3_EXCESSIVE_LOAD/) { stream.read_event }
      origin.requests.size.should eq(1)
      H3ProxyRig.exchange(conn, H3ProxyRig.get("/next")).status.should eq("200")
      conn.close
    end
  end

  it "checks cumulative preamble length before waiting for the next payload" do
    H3ProxyRig.with_rig do |rig, origin|
      conn = rig.dial
      stream = conn.open_request(WAIT)
      stream.read_timeout = WAIT
      stream.write_frame(0x21_u64, "a".to_slice)
      stream.write_raw(H3::Frame.header(0x21_u64, H3::Exchange::MAX_PREAMBLE_BYTES.to_u64))
      expect_raises(IO::Error, /H3_EXCESSIVE_LOAD/) { stream.read_event }
      origin.requests.should be_empty
      conn.close
    end
  end

  it "also refuses empty DATA before the request headers" do
    H3ProxyRig.with_rig do |rig, origin|
      conn = rig.dial
      stream = conn.open_request(WAIT)
      stream.read_timeout = WAIT
      stream.write_frame(H3::Frame::DATA, Bytes.empty)
      expect_raises(IO::Error, /H3_FRAME_UNEXPECTED/) { stream.read_event }
      origin.requests.should be_empty
      conn.close
    end
  end

  it "aborts a stream that opens with DATA instead of a field section" do
    H3ProxyRig.with_rig do |rig, origin|
      conn = rig.dial
      stream = conn.open_request(WAIT)
      stream.read_timeout = WAIT
      stream.write_data("no head".to_slice)
      stream.finish
      error = expect_raises(IO::Error) { H3ProxyRig.read_answer(stream) }
      error.message.not_nil!.should contain("H3_FRAME_UNEXPECTED")
      origin.requests.should be_empty
      H3ProxyRig.exchange(conn, H3ProxyRig.get("/next")).status.should eq("200")
      conn.close
    end
  end

  # A body too large to hold whole is held by its head: the operator decides on what they can
  # see, and the body follows from the client untouched.
  it "holds only the head of a request whose body is past the hold limit" do
    H3ProxyRig.with_project do |rules, ic, _scope, _store|
      ic.toggle
      H3ProxyRig.with_rig(rules: rules, interceptor: ic) do |rig, origin|
        origin.on { |req, stream| H3Origin.respond(stream, 200, body: "#{req.path} #{req.body.size}") }
        conn = rig.dial
        body = "b" * (H3::Exchange::MAX_HOLD_BODY + 4096)
        result = Channel(Answer).new(1)
        failed = Channel(Exception).new(1)
        # An exception in this fiber used to print and then leave `receive` blocked until the
        # suite watchdog (300s). Surface it as the example's own failure.
        spawn do
          result.send(H3ProxyRig.exchange(conn, H3ProxyRig.get("/big", method: "POST"), body))
        rescue ex
          failed.send(ex)
        end
        item = H3ProxyRig.await_held(ic)
        item.head_only?.should be_true
        String.new(item.raw).should end_with("\r\n\r\n")
        ic.forward(item.id, String.new(item.raw).sub("/big", "/big2").to_slice).should be_true
        answer = select
        when got = result.receive
          got
        when ex = failed.receive
          raise ex
        end
        answer.body.should eq("/big2 #{body.bytesize}")
        rig.sink.await
        rig.sink.requests.first.body_size.should eq(body.bytesize)
        conn.close
      end
    end
  end

  it "re-judges an edited request under the sandbox before it is sent" do
    H3ProxyRig.with_project do |rules, ic, scope, _store|
      scope.add("include", "string", "https://localhost/allowed")
      scope.enable_sandbox
      ic.toggle
      H3ProxyRig.with_rig(rules: rules, interceptor: ic) do |rig, origin|
        conn = rig.dial
        result = Channel(Answer).new(1)
        spawn { result.send(H3ProxyRig.exchange(conn, H3ProxyRig.get("/allowed/a"))) }
        item = H3ProxyRig.await_held(ic)
        ic.forward(item.id, String.new(item.raw).sub("/allowed/a", "/secret").to_slice).should be_true
        answer = result.receive
        answer.status.should eq("403")
        answer["x-gori-sandbox"].should eq("blocked")
        origin.requests.should be_empty
        conn.close
      end
    end
  end

  # An origin may answer before the request is over and say it wants no more of it (RFC 9114
  # §4.1). That ends the request, not the exchange.
  it "relays an early answer when the origin stops reading the request" do
    H3ProxyRig.with_rig do |rig, origin|
      origin.raw do |stream|
        stream.read_event
        stream.write_headers([Field.new(":status", "413")])
        stream.write_data("too large".to_slice)
        stream.finish
        stream.stream.stop(H3::Code::NO_ERROR)
      end
      conn = rig.dial
      stream = conn.open_request(WAIT)
      stream.read_timeout = WAIT
      stream.write_timeout = WAIT
      stream.write_headers(H3ProxyRig.get("/upload", method: "POST"))
      stream.write_data("start".to_slice)
      answer = H3ProxyRig.read_answer(stream)
      answer.status.should eq("413")
      answer.body.should eq("too large")
      rig.sink.await
      rig.sink.responses.first.status.should eq(413)
      conn.close
    end
  end

  # The client is already on HTTP/3 through gori: there is nothing to warn about and nothing
  # to take off the wire, whatever `network.strip_alt_svc` says for the TCP paths.
  it "leaves Alt-Svc alone, with no advisory" do
    previous = Gori::Settings.strip_alt_svc?
    Gori::Settings.strip_alt_svc = true
    begin
      H3ProxyRig.with_rig do |rig, origin|
        origin.on { |_req, stream| H3Origin.respond(stream, 200, {"alt-svc" => %(h3=":443"; ma=86400)}, "ok") }
        conn = rig.dial
        H3ProxyRig.exchange(conn, H3ProxyRig.get("/"))["alt-svc"].should eq(%(h3=":443"; ma=86400))
        rig.sink.await
        rig.sink.responses.first.advisory.should be_nil
        conn.close
      end
    ensure
      Gori::Settings.strip_alt_svc = previous
    end
  end

  it "records the same microsecond clock and timings the other transports do" do
    H3ProxyRig.with_rig do |rig, _origin|
      before = (Time.utc - Time::UNIX_EPOCH).total_microseconds.to_i64
      conn = rig.dial
      H3ProxyRig.exchange(conn, H3ProxyRig.get("/t")).status.should eq("200")
      rig.sink.await
      created = rig.sink.requests.first.created_at
      created.should be >= before
      created.should be <= (Time.utc - Time::UNIX_EPOCH).total_microseconds.to_i64
      response = rig.sink.responses.first
      response.duration_us.not_nil!.should be > 0
      response.ttfb_us.not_nil!.should be <= response.duration_us.not_nil!
      conn.close
    end
  end

  it "offers RFC 9220 and captures both WebSocket directions" do
    offered = H3::Config.new(settings: H3::Config.new.effective_settings +
                                       [{H3::Settings::ENABLE_CONNECT_PROTOCOL, 1_u64}])
    H3ProxyRig.with_rig(origin_config: offered) do |rig, origin|
      origin.raw do |stream|
        stream.read_event.should be_a(H3::Headers)
        stream.write_headers([Field.new(":status", "200")])
        while stream.read_event
        end
        frame = Proxy::WS.encode(Proxy::WS::OP_TEXT, "server".to_slice, mask: false)
        stream.write_data(frame[0, 3])
        stream.write_data(frame[3..])
        stream.finish
      end
      conn = rig.dial
      H3::Settings.value(conn.await_settings(WAIT).not_nil!, H3::Settings::ENABLE_CONNECT_PROTOCOL).should eq(1_u64)
      stream = conn.open_request(WAIT)
      stream.read_timeout = WAIT
      stream.write_headers([Field.new(":method", "CONNECT"), Field.new(":protocol", "websocket"),
                            Field.new(":scheme", "https"), Field.new(":authority", SNI),
                            Field.new(":path", "/chat")])
      frame = Proxy::WS.encode(Proxy::WS::OP_TEXT, "client".to_slice, mask: true)
      stream.write_data(frame[0, 2])
      stream.write_data(frame[2..])
      stream.finish
      answer = H3ProxyRig.read_answer(stream)
      answer.status.should eq("200")
      answer.body.to_slice.should eq(Proxy::WS.encode(Proxy::WS::OP_TEXT, "server".to_slice, mask: false))
      rig.sink.await(2) # the accepted Pending response, then the completed tunnel
      request = rig.sink.requests.first
      request.http_version.should eq("HTTP/3")
      request.connect_protocol.should eq("websocket")
      H3ProxyRig.head_text(request.head).should contain("X-Gori-Protocol: websocket")
      rig.sink.ws.map { |row| {row[:direction], String.new(row[:payload])} }.should eq([
        {"out", "client"}, {"in", "server"},
      ])
      conn.close
    end
  end
end
