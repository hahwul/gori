require "../spec_helper"

private def reflected_flow(store) : Int64
  id = store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: 1_i64, scheme: "https", host: "h.test", port: 443, method: "GET",
    target: "/?q=shoe%22%3Ex", http_version: "HTTP/1.1",
    head: "GET /?q=shoe%22%3Ex HTTP/1.1\r\nHost: h.test\r\nCookie: sid=s3cr3t-value\r\n\r\n".to_slice,
    body: nil, source: Gori::FlowSource::Kind::Proxy))
  store.update_response(Gori::Store::CapturedResponse.new(
    flow_id: id, status: 200, head: "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n".to_slice,
    body: %(<p>shoe">x</p><i>s3cr3t-value</i>).to_slice, content_type: "text/html"))
  id
end

describe "MCP get_flow reflected" do
  it "adds the reflections when asked, by name and position only" do
    with_store do |store|
      id = reflected_flow(store)
      tools = tools_for(store)
      plain = JSON.parse(tools.call("get_flow", JSON.parse(%({"id":#{id}}))).text)
      plain["reflected"]?.should be_nil

      r = JSON.parse(tools.call("get_flow", JSON.parse(%({"id":#{id},"reflected":true}))).text)["reflected"]
      r["values"].as_a.map { |v| {v["name"], v["location"], v["count"]} }.should eq([{"q", "query", 1}, {"sid", "cookies", 1}])
      hit = r["hits"][0]
      {hit["part"], hit["offset"], hit["context"], hit["state"], hit["kept"].to_json}.should eq({"body", 3, "text", "raw", %(["\\"",">"])})
      r.to_json.should_not contain("s3cr3t")
    end
  end

  it "refuses it on a code format, which has no response" do
    with_store do |store|
      id = reflected_flow(store)
      res = tools_for(store).call("get_flow", JSON.parse(%({"id":#{id},"format":"curl","reflected":true})))
      res.is_error.should be_true
      res.text.should contain("reflected")
    end
  end
end
