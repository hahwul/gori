require "../spec_helper"
require "../support/mcp_harness"

# HTTP/3 on the MCP surface (#825), the parts that need no origin: every tool that takes
# `http2` takes `http3` beside it, the pair is one protocol choice, a plan that cannot run over
# HTTP/3 is refused in the engine's own words before anything is sent, and saved sessions
# store and report the choice. The sends themselves are in `http3_send_spec.cr`.

private def h3_call(tools, name : String, args) : Gori::MCP::Tools::Result
  tools.call(name, JSON.parse(args.to_json))
end

private def h3_ok(tools, name : String, args) : JSON::Any
  r = h3_call(tools, name, args)
  fail "tool #{name} errored: #{r.text}" if r.is_error
  JSON.parse(r.text)
end

# A captured flow on `version`, the shape `FlowRequest.build` seeds from.
private def h3_flow(store, version : String, scheme = "https", port = 443) : Int64
  store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: 1_i64, scheme: scheme, host: "acme.test", port: port,
    method: "GET", target: "/v", http_version: version,
    head: "GET /v #{version}\r\nHost: acme.test\r\n\r\n".to_slice, source: Gori::FlowSource::Kind::Proxy))
end

private def h3_repeater(store, target : String, http2 = false, http3 = false) : Int64
  store.insert_repeater(target: target, request: "GET /r HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice,
    http2: http2, http3: http3, auto_cl: true, flow_id: nil, position: 0)
end

private def h3_row(store, id : Int64) : Gori::Store::RepeaterRecord
  store.get_repeater(id).not_nil!
end

# The sentence `Plan.build` refuses an http:// HTTP/3 plan with, on this build.
private def h3_refusal : String
  Gori::Repeater::H3Engine.plan_refusal("http").not_nil!
end

private def tools_with_http2 : Array(JSON::Any)
  JSON.parse(Gori::MCP::Tools.catalogue_json(nil, true)).as_a.select do |t|
    t["inputSchema"]["properties"].as_h.has_key?("http2")
  end
end

describe "MCP http3 arguments" do
  it "declares a boolean http3 on every tool that declares http2" do
    tools = tools_with_http2
    names = tools.map(&.["name"].as_s)
    %w[send_request race_requests timing_requests create_repeater update_repeater fuzz_start
      create_fuzzer mine_start sequence_start discover_start].each { |n| names.should contain(n) }
    tools.each do |t|
      prop = t["inputSchema"]["properties"]["http3"]?
      prop.should_not be_nil, "#{t["name"]} takes http2 but not http3"
      prop.try(&.["type"].as_s).should eq("boolean")
    end
  end

  it "refuses http2:true with http3:true on every such tool, before anything runs" do
    with_store do |store|
      tools = tools_for(store)
      tools_with_http2.each do |t|
        name = t["name"].as_s
        # The schema's required arguments, filled with values naming nothing, so it is the pair
        # that is refused and not a missing `id`.
        args = {"http2" => JSON::Any.new(true), "http3" => JSON::Any.new(true)}
        props = t["inputSchema"]["properties"]
        t["inputSchema"]["required"]?.try(&.as_a).try &.each do |req|
          key = req.as_s
          args[key] = case props[key]["type"]?.try(&.as_s)
                      when "integer" then JSON::Any.new(999_999_i64)
                      when "array"   then JSON.parse("[999999, 999998]")
                      else                JSON::Any.new("x")
                      end
        end
        # An aliased required argument is enforced outside the schema's `required` list.
        args["id"] = JSON::Any.new(999_999_i64) if name == "update_repeater"
        r = tools.call(name, JSON::Any.new(args))
        r.is_error.should be_true
        r.error_code.should eq("INVALID_ARGUMENT")
        r.field.should eq("http3"), "#{name}: #{r.text}"
        r.text.should contain("one protocol choice"), name
      end
      store.max_flow_id.should be_nil
      store.repeaters_mcp.should be_empty
    end
  end

  it "accepts one protocol flag true beside the other one false" do
    with_store do |store|
      tools = tools_for(store)
      id = h3_ok(tools, "create_repeater", {target: "https://acme.test", request: "GET / HTTP/1.1\r\nHost: acme.test\r\n\r\n",
                                            http2: false, http3: true})["id"].as_i64
      h3_row(store, id).http3?.should be_true
      h3_row(store, id).http2?.should be_false
    end
  end

  describe "an http:// target with http3:true" do
    it "send_request answers the engine's sentence and sends nothing" do
      with_store do |store|
        r = h3_call(tools_for(store), "send_request", {url: "http://127.0.0.1:1/", http3: true, allow_unscoped: true})
        r.is_error.should be_true
        r.error_code.should eq("INVALID_ARGUMENT")
        r.text.should contain(h3_refusal)
        r.text.should_not contain("only http/https")
        store.max_flow_id.should be_nil
      end
    end

    it "send_request refuses a saved HTTP/3 session aimed at http://" do
      with_store do |store|
        rid = h3_repeater(store, "http://127.0.0.1:1", http3: true)
        r = h3_call(tools_for(store), "send_request", {repeater_id: rid, allow_unscoped: true})
        r.is_error.should be_true
        r.text.should contain(h3_refusal)
        store.max_flow_id.should be_nil
      end
    end

    it "race_requests and timing_requests answer the engine's sentence" do
      with_store do |store|
        a = h3_repeater(store, "http://127.0.0.1:1")
        b = h3_repeater(store, "http://127.0.0.1:1")
        tools = tools_for(store)
        {"race_requests", "timing_requests"}.each do |name|
          r = h3_call(tools, name, {repeater_ids: [a, b], http3: true, allow_unscoped: true})
          r.is_error.should be_true
          r.text.should contain(h3_refusal), name
        end
        store.max_flow_id.should be_nil
      end
    end

    it "fuzz_start, create_fuzzer, mine_start, sequence_start and discover_start answer it" do
      with_store do |store|
        tools = tools_for(store)
        template = "GET /?q=§x§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
        calls = {
          "fuzz_start"     => {template: template, url: "http://127.0.0.1:1", payloads: [{list: ["a"]}], http3: true, allow_unscoped: true}.to_json,
          "create_fuzzer"  => {template: template, url: "http://127.0.0.1:1", payloads: [{list: ["a"]}], http3: true}.to_json,
          "mine_start"     => {template: "GET /?a=1 HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", url: "http://127.0.0.1:1", http3: true, allow_unscoped: true}.to_json,
          "sequence_start" => {template: "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", url: "http://127.0.0.1:1", cookie: "sid", http3: true, allow_unscoped: true}.to_json,
          "discover_start" => {url: "http://127.0.0.1:1/", http3: true, allow_unscoped: true}.to_json,
        }
        calls.each do |name, args|
          r = tools.call(name, JSON.parse(args))
          r.is_error.should be_true
          r.text.should contain(h3_refusal), "#{name}: #{r.text}"
        end
        store.max_flow_id.should be_nil
        store.fuzz_sessions.should be_empty
      end
    end

    it "minimize_repeater refuses a saved HTTP/3 session on http://" do
      with_store do |store|
        rid = h3_repeater(store, "http://127.0.0.1:1", http3: true)
        r = h3_call(tools_for(store), "minimize_repeater", {repeater_id: rid, allow_unscoped: true})
        r.is_error.should be_true
        r.text.should contain(h3_refusal)
      end
    end
  end

  it "fuzz_start refuses http3 with an Upgrade: websocket sweep" do
    with_store do |store|
      template = "GET /ws HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
                 "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
      r = h3_call(tools_for(store), "fuzz_start", {template: template, url: "https://127.0.0.1:1",
                                                   messages: [{text: "§a§"}], payloads: [{list: ["a"]}],
                                                   http3: true, allow_unscoped: true})
      r.is_error.should be_true
      r.text.should contain("ws_http_only")
    end
  end

  describe "create_repeater and update_repeater" do
    it "seed from an HTTP/3 flow, and an explicit flag overrides the seed both ways" do
      with_store do |store|
        tools = tools_for(store)
        h3 = h3_flow(store, "HTTP/3")
        h2 = h3_flow(store, "HTTP/2")

        seeded = h3_ok(tools, "create_repeater", {flow_id: h3})["id"].as_i64
        {h3_row(store, seeded).http2?, h3_row(store, seeded).http3?}.should eq({false, true})
        down = h3_ok(tools, "create_repeater", {flow_id: h3, http3: false})["id"].as_i64
        {h3_row(store, down).http2?, h3_row(store, down).http3?}.should eq({false, false})
        over_h2 = h3_ok(tools, "create_repeater", {flow_id: h3, http2: true})["id"].as_i64
        {h3_row(store, over_h2).http2?, h3_row(store, over_h2).http3?}.should eq({true, false})
        up = h3_ok(tools, "create_repeater", {flow_id: h2, http3: true})["id"].as_i64
        {h3_row(store, up).http2?, h3_row(store, up).http3?}.should eq({false, true})
        # `http2:false` alone says nothing about HTTP/3: the h3 seed stands.
        kept = h3_ok(tools, "create_repeater", {flow_id: h3, http2: false})["id"].as_i64
        h3_row(store, kept).http3?.should be_true
      end
    end

    it "takes http3 from curl --http3 unless the caller says otherwise" do
      with_store do |store|
        tools = tools_for(store)
        a = h3_ok(tools, "create_repeater", {curl: "curl --http3 https://api.test/p"})["id"].as_i64
        h3_row(store, a).http3?.should be_true
        b = h3_ok(tools, "create_repeater", {curl: "curl --http3 https://api.test/p", http3: false})["id"].as_i64
        h3_row(store, b).http3?.should be_false
      end
    end

    it "keeps http3 across an unrelated update, and a protocol flag replaces it" do
      with_store do |store|
        tools = tools_for(store)
        id = h3_repeater(store, "https://acme.test", http3: true)
        h3_ok(tools, "update_repeater", {id: id, name: "renamed"})
        h3_row(store, id).http3?.should be_true
        h3_ok(tools, "update_repeater", {id: id, http2: true})
        {h3_row(store, id).http2?, h3_row(store, id).http3?}.should eq({true, false})
        h3_ok(tools, "update_repeater", {id: id, http3: true})
        {h3_row(store, id).http2?, h3_row(store, id).http3?}.should eq({false, true})
        h3_ok(tools, "update_repeater", {id: id, http3: false})
        {h3_row(store, id).http2?, h3_row(store, id).http3?}.should eq({false, false})
      end
    end

    it "reports http3 beside http2 in get_repeater_context" do
      with_store do |store|
        id = h3_repeater(store, "https://acme.test", http3: true)
        ctx = h3_ok(tools_for(store), "get_repeater_context", {} of String => String)
        session = ctx["sessions"].as_a.find! { |s| s["id"].as_i64 == id }
        session["http2"].as_bool.should be_false
        session["http3"].as_bool.should be_true
      end
    end
  end

  it "refuses a race over sessions that mix HTTP/3 with another protocol, naming both" do
    with_store do |store|
      a = h3_repeater(store, "https://127.0.0.1:1", http3: true)
      b = h3_repeater(store, "https://127.0.0.1:1")
      r = h3_call(tools_for(store), "race_requests", {repeater_ids: [a, b], allow_unscoped: true})
      r.is_error.should be_true
      r.error_code.should eq("INVALID_ARGUMENT")
      r.field.should eq("http3")
      r.text.should contain("HTTP/1.1 and HTTP/3")
      r.text.should contain("http3:true")
    end
  end
end
