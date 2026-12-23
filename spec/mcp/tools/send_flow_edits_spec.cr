require "../../spec_helper"

# `send_request{flow_id}` with per-send edits: the capture goes out with only what the caller
# named changed, as `gori run repeater <flow-id> -X/--path/-H/--rm-header/-d` sends it.

private ORDER = %({"item":1,"f":"$filter"})

private def recording_origin(seen : Channel(String)) : Int32
  origin = TCPServer.new("127.0.0.1", 0)
  port = origin.local_address.port
  spawn do
    while conn = origin.accept?
      conn.read_timeout = 2.seconds
      head = String.new(Gori::Proxy::Codec::Http1.read_head(conn) || Bytes.empty)
      size = head.match(/^content-length:\s*(\d+)/im).try(&.[1].to_i) || 0
      body = Bytes.new(size)
      conn.read_fully(body) rescue nil
      seen.send(head + String.new(body))
      conn << "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
      conn.flush
      conn.close rescue nil
    end
  rescue
  end
  port
end

private def seed_order(store, port : Int32, body = ORDER) : Int64
  store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: 1_i64, scheme: "http", host: "127.0.0.1", port: port,
    method: "POST", target: "/orders?x=1", http_version: "HTTP/1.1",
    head: ("POST /orders?x=1 HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\nCookie: sid=alice\r\n" \
           "x-Odd:  kept\r\nContent-Type: application/json\r\nContent-Length: #{body.bytesize}\r\n\r\n").to_slice,
    body: body.to_slice, source: Gori::FlowSource::Kind::Proxy))
end

private def send_edited(store, id : Int64, args : String) : JSON::Any
  call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"send_request","arguments":{"flow_id":#{id},"allow_unscoped":true#{args}}}})
  mcp_drive(store, call)[0]["result"]
end

describe "MCP send_request — editing a stored flow" do
  it "replaces one header and keeps the rest of the capture byte for byte" do
    with_store do |store|
      seen = Channel(String).new(4)
      port = recording_origin(seen)
      id = seed_order(store, port)
      r = send_edited(store, id, %(,"headers":{"cookie":"sid=bob"}))
      r["isError"]?.try(&.as_bool?).should_not be_true
      seen.receive.should eq("POST /orders?x=1 HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\ncookie: sid=bob\r\n" \
                             "x-Odd:  kept\r\nContent-Type: application/json\r\nContent-Length: 24\r\n\r\n#{ORDER}")
    end
  end

  it "sends another path, method and body, and reframes the new body" do
    with_store do |store|
      seen = Channel(String).new(4)
      port = recording_origin(seen)
      id = seed_order(store, port)
      r = send_edited(store, id, %(,"path":"/orders/2?y=%20","method":"patch","body":"{\\"item\\":22}"))
      wire = seen.receive
      wire.should start_with("PATCH /orders/2?y=%20 HTTP/1.1\r\n")
      wire.should contain("Cookie: sid=alice\r\n")
      wire.should contain("Content-Length: 11\r\n\r\n{\"item\":22}")
      r["structuredContent"]["effective_request"]["target"].as_s.should eq("/orders/2?y=%20")
      # The edited request is what History holds, not a second copy of the source flow.
      store.recent_flows(1).first.target.should eq("/orders/2?y=%20")
    end
  end

  it "drops headers by name, in any case" do
    with_store do |store|
      seen = Channel(String).new(4)
      port = recording_origin(seen)
      send_edited(store, seed_order(store, port), %(,"remove_headers":["COOKIE"]))
      wire = seen.receive
      wire.downcase.should_not contain("cookie")
      wire.should contain("x-Odd:  kept\r\n")
    end
  end

  it "keeps a Content-Length the caller set, wrong or not" do
    with_store do |store|
      seen = Channel(String).new(4)
      port = recording_origin(seen)
      send_edited(store, seed_order(store, port), %(,"headers":{"Content-Length":"3"},"body":"abcdef"))
      seen.receive.should end_with("Content-Length: 3\r\n\r\nabc")
    end
  end

  it "expands the caller's tokens and leaves the capture's own alone" do
    with_env_syntax(Gori::Env::Syntax::Namespaced) do
      with_store_env do |store|
        seen = Channel(String).new(4)
        port = recording_origin(seen)
        Gori::Env.set_project_var(store, "WHO", "bob").should be_true
        id = seed_order(store, port, "$ENV.WHO")
        send_edited(store, id, %(,"headers":{"X-Who":"$ENV.WHO"},"path":"/$ENV.WHO"))
        wire = seen.receive
        wire.should start_with("POST /bob HTTP/1.1\r\n")
        wire.should contain("X-Who: bob\r\n")
        wire.should end_with("\r\n\r\n$ENV.WHO")

        r = send_edited(store, id, %(,"headers":{"X-Who":"$ENV.MISSING"}))
        r["isError"].as_bool.should be_true
        r["structuredContent"]["field"].as_s.should eq("headers")

        send_edited(store, id, %(,"headers":{"X-Who":"$ENV.MISSING"},"verbatim":true))
        seen.receive.should contain("X-Who: $ENV.MISSING\r\n")
      end
    end
  end

  it "refuses a path or header that would forge the request, and sends nothing" do
    with_store do |store|
      seen = Channel(String).new(4)
      id = seed_order(store, recording_origin(seen))
      send_edited(store, id, %(,"path":"/a b"))["content"][0]["text"].as_s.should contain("'path'")
      send_edited(store, id, %(,"headers":{"X":"1\\r\\nY: 2"}))["isError"].as_bool.should be_true
      send_edited(store, id, %(,"method":"GE T"))["isError"].as_bool.should be_true
      store.recent_flows(10).map(&.id).should eq([id])
      # `verbatim` is how a space in the target is asked for.
      send_edited(store, id, %(,"path":"/a b","verbatim":true))
      seen.receive.should start_with("POST /a b HTTP/1.1\r\n")
    end
  end

  it "reads empty arguments as not given" do
    with_store do |store|
      seen = Channel(String).new(4)
      port = recording_origin(seen)
      id = seed_order(store, port)
      send_edited(store, id, %(,"path":"","method":"","headers":{},"remove_headers":[],"body":"","url":""))
      seen.receive.should end_with("Content-Length: 24\r\n\r\n#{ORDER}")
    end
  end

  it "links a saved repeater to the flow it recorded, not the unedited source" do
    with_store do |store|
      seen = Channel(String).new(4)
      port = recording_origin(seen)
      id = seed_order(store, port)
      send_edited(store, id, %(,"path":"/orders/2","save_as_repeater":true))
      rec = store.repeaters.first
      rec.flow_id.should_not eq(id)
      String.new(rec.request).should start_with("POST /orders/2 HTTP/1.1")
      Gori::Repeater::DraftMarkers.evidence?(store, rec).should be_true
    end
  end
end

describe "send_request carrying gori's mask" do
  it "sends it as written and says the request is not authenticated" do
    seen = Channel(String).new(2)
    port = recording_origin(seen)
    with_store do |store|
      id = seed_order(store, port)
      masked = send_edited(store, id, %(,"headers":{"Cookie":"[REDACTED]"}))
      seen.receive.should contain("Cookie: [REDACTED]\r\n")
      JSON.parse(masked["content"][0]["text"].as_s)["redacted_value_warning"].as_s.should contain("cookie holds the text")
      plain = send_edited(store, id, %(,"path":"/orders?x=2"))
      seen.receive.should contain("Cookie: sid=alice\r\n")
      JSON.parse(plain["content"][0]["text"].as_s)["redacted_value_warning"]?.should be_nil
    end
  end
end
