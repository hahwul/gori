require "../spec_helper"

private def fr_seed(store : Gori::Store, count : Int32) : Nil
  count.times do |i|
    store.insert_flow(Gori::Store::CapturedRequest.new(
      created_at: 1_i64, scheme: "https", host: "h.test", port: 443, method: "POST", target: "/p#{i}?q=1", http_version: "HTTP/1.1",
      head: "POST /p#{i}?q=1 HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice, body: "needle #{i}".to_slice,
      source: Gori::FlowSource::Kind::Proxy))
  end
end

# Every tool that takes a `query` reads bodies for a `body:` in it, not just `list_history`.
describe "MCP tools that read captured flows" do
  it "stops when the client cancels the call" do
    with_store do |store|
      fr_seed(store, 1)
      tools = Gori::MCP::Tools.new(store, true, false)
      args = JSON.parse(%({"query":"body:needle"}))
      {"list_history", "list_sitemap", "list_params", "probe_scan"}.each do |name|
        result = tools.call(name, args, cancelled: -> { true })
        {name, result.is_error}.should eq({name, true})
        result.error_code.should eq("CANCELLED")
        tools.call(name, args).is_error.should be_false
      end
      collapsed = JSON.parse(%({"query":"body:needle","collapse_transport":true}))
      tools.call("list_sitemap", collapsed, cancelled: -> { true }).error_code.should eq("CANCELLED")
    end
  end

  it "works off a long index backlog first" do
    {"list_sitemap", "list_params", "probe_scan"}.each do |name|
      with_store do |store|
        store.pause_background_index
        fr_seed(store, Gori::Store::INDEX_WORTH + 1)
        Gori::MCP::Tools.new(store, true, false).call(name, JSON.parse(%({"query":"body:needle"}))).is_error.should be_false
        {name, store.index_backlog}.should eq({name, 0})
      end
    end
  end
end
