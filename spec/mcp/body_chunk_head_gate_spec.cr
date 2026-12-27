require "../spec_helper"
require "../support/mcp_harness"

# `Serialize.emit_head_base64` states the rule the byte-exact head falls under: "base64 is
# encoding, not redaction … redacting INSIDE the base64 is not an option — it would no longer
# be the bytes", so it withholds the raw head unless the caller passes `include_sensitive`.
# `get_response_body_chunk{part:"request"}` pages exactly those bytes and carried no such
# gate — it had no `include_sensitive` argument at all — so `get_flow` answering
# `authorization: [REDACTED]` and the chunk tool handing back the whole Bearer token were two
# readings of one stored flow.

private def call_json(store, name, args : String) : JSON::Any
  tools = tools_for(store)
  r = tools.call(name, JSON.parse(args))
  fail "#{name} errored: #{r.text}" if r.is_error
  JSON.parse(r.text)
end

private def seed_request(store, head : String, body : String) : Int64
  store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: 1_i64, scheme: "https", host: "api.test", port: 443,
    method: "POST", target: "/v1/me", http_version: "HTTP/1.1",
    head: head.to_slice, body: body.to_slice, source: Gori::FlowSource::Kind::Proxy))
end

private def seed_authed_flow(store) : Int64
  seed_request(store,
    "POST /v1/me HTTP/1.1\r\nHost: api.test\r\nauthorization: Bearer s3cr3t-token\r\nContent-Length: 4\r\n\r\n",
    "body")
end

describe "MCP get_response_body_chunk request head" do
  it "withholds a head carrying a credential, and says it did" do
    with_store do |store|
      id = seed_authed_flow(store)
      j = call_json(store, "get_response_body_chunk", %({"flow_id":#{id},"part":"request"}))
      j["text"].as_s.should_not contain("s3cr3t-token")
      j["head_omitted"].as_bool.should be_true
      j["head_omitted_note"].as_s.should contain("include_sensitive")
      # What is left is the body alone, and the byte counts describe it.
      j["text"].as_s.should eq("body")
      j["total_bytes"].as_i.should eq(4)
    end
  end

  it "pages the whole message when the caller opts in" do
    with_store do |store|
      id = seed_authed_flow(store)
      j = call_json(store, "get_response_body_chunk",
        %({"flow_id":#{id},"part":"request","include_sensitive":true}))
      j["text"].as_s.should contain("s3cr3t-token")
      j.as_h.has_key?("head_omitted").should be_false
    end
  end

  it "leaves a head with nothing to withhold exactly as it was" do
    with_store do |store|
      id = seed_request(store,
        "POST /plain HTTP/1.1\r\nHost: api.test\r\nContent-Length: 4\r\n\r\n", "body")
      j = call_json(store, "get_response_body_chunk", %({"flow_id":#{id},"part":"request"}))
      j["text"].as_s.should start_with("POST /plain HTTP/1.1")
      j.as_h.has_key?("head_omitted").should be_false
    end
  end

  it "gates a repeater's stored request the same way" do
    with_store do |store|
      req = "GET /x HTTP/1.1\r\nHost: api.test\r\ncookie: session=abc123\r\n\r\n"
      rid = store.insert_repeater(target: "https://api.test", request: req.to_slice,
        http2: false, auto_cl: true, flow_id: nil, position: 0)
      j = call_json(store, "get_response_body_chunk", %({"repeater_id":#{rid},"part":"request"}))
      j["text"].as_s.should_not contain("session=abc123")
      j["head_omitted"].as_bool.should be_true
    end
  end
end

describe "MCP get_response_body_chunk find over a request head" do
  it "never searches a withheld head, and finds it at a pageable offset when opted in" do
    with_store do |store|
      id = seed_authed_flow(store)
      j = call_json(store, "get_response_body_chunk", %({"flow_id":#{id},"part":"request","find":"s3cr3t"}))
      j["matches"].as_a.should be_empty
      j["head_omitted"].as_bool.should be_true

      j = call_json(store, "get_response_body_chunk",
        %({"flow_id":#{id},"part":"request","include_sensitive":true,"find":"s3cr3t-\\\\w+"}))
      m = j["matches"][0]
      page = call_json(store, "get_response_body_chunk",
        %({"flow_id":#{id},"part":"request","include_sensitive":true,"offset":#{m["offset"]},"limit":#{m["length"]}}))
      page["text"].as_s.should eq("s3cr3t-token")
    end
  end
end

describe "MCP get_response_body_chunk large stored bodies" do
  it "pages relative to a withheld head in both storage layouts" do
    with_store do |store|
      head = "POST /x HTTP/1.1\nCookie: private\n\n"
      body = "a" * 80_000 + "한🌍"
      flow = seed_request(store, head, body)
      tab = store.insert_repeater("https://api.test", (head + body).to_slice, false, true, nil, 0)
      tools = tools_for(store)
      [{"flow_id", flow}, {"repeater_id", tab}].each do |key, id|
        args = %("#{key}":#{id},"part":"request")
        page = mcp_ok_json(tools, "get_response_body_chunk", %({#{args},"offset":80000,"limit":4}))
        page["text"].as_s.should eq("한")
        page["next_offset"].as_i.should eq(80_003)
        page["total_bytes"].as_i.should eq(body.bytesize)
        page["head_omitted"].as_bool.should be_true
        full = mcp_ok_json(tools, "get_response_body_chunk",
          %({#{args},"offset":#{head.bytesize - 2},"limit":4,"include_sensitive":true}))
        full["text"].as_s.should eq("\n\naa")
        full["total_bytes"].as_i.should eq(head.bytesize + body.bytesize)
      end
    end
  end

  it "checks the whole head if a tab's separator is beyond the initial prefix" do
    with_store do |store|
      head = "POST /x HTTP/1.1\r\nX-Name: " + "a" * 10_000 + "\r\nCookie: private\r\n\r\n"
      tab = store.insert_repeater("https://api.test", (head + "b" * 80_000).to_slice, false, true, nil, 0)
      page = call_json(store, "get_response_body_chunk", %({"repeater_id":#{tab},"part":"request","limit":3}))
      page["text"].as_s.should eq("bbb")
      page["total_bytes"].as_i.should eq(80_000)
      page["head_omitted"].as_bool.should be_true
    end
  end

  it "keeps response offsets byte-exact at the end and past the end" do
    with_store do |store|
      body = Bytes.new(80_000, 0x61_u8) + Bytes[0xff, 0, 0x62]
      flow = mcp_seed_flow(store, "api.test", "GET", "/", 200, resp_body: body)
      tab = store.insert_repeater("https://api.test", "GET / HTTP/1.1\r\n\r\n".to_slice, false, true, nil, 0)
      store.update_repeater_response(tab, "HTTP/1.1 200 OK\r\n\r\n".to_slice, body, nil, 1_i64, request_sha256: nil)
      tools = tools_for(store)
      [{"flow_id", flow}, {"repeater_id", tab}].each do |key, id|
        page = mcp_ok_json(tools, "get_response_body_chunk", %({"#{key}":#{id},"offset":80000}))
        Base64.decode(page["base64"].as_s).should eq(body[80_000..])
        page["total_bytes"].as_i.should eq(body.size)
        page["complete"].as_bool.should be_true
        page["next_offset"].raw.should be_nil
        beyond = mcp_ok_json(tools, "get_response_body_chunk", %({"#{key}":#{id},"offset":#{Int64::MAX}}))
        beyond["offset"].as_i.should eq(body.size)
        beyond["returned_bytes"].as_i.should eq(0)
        beyond["offset_out_of_range"].as_bool.should be_true
      end
    end
  end

  it "withholds a sensitive trailer past the page and still decodes the whole entity" do
    with_store do |store|
      head = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n"
      entity = "a" * 80_000
      visible = "#{entity.bytesize.to_s(16)}\r\n#{entity}\r\n0\r\n"
      wire = visible + "Set-Cookie: private\r\n\r\n"
      id = mcp_seed_flow(store, "api.test", "GET", "/", 200, resp_head: head, resp_body: wire.to_slice)
      first = call_json(store, "get_response_body_chunk", %({"flow_id":#{id},"limit":16,"raw":true}))
      first["trailers_omitted"].as_bool.should be_true
      first["total_bytes"].as_i.should eq(visible.bytesize)
      last = call_json(store, "get_response_body_chunk", %({"flow_id":#{id},"offset":79999}))
      last["text"].as_s.should eq("a")
      last["total_bytes"].as_i.should eq(entity.bytesize)
      last["representation"].as_s.should eq("decoded")
    end
  end
end
