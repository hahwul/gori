require "../spec_helper"
require "../support/memory_backend"
require "../support/tui_contract"

include Gori::Tui

private CLOCK = [1_700_000_000_000_000_i64]

private def su_flow(store, target, source = Gori::FlowSource::Kind::Proxy, *, method = "GET",
                    host = "shop.test", port = 443, body = "", ctype = "application/json") : Int64
  CLOCK[0] += 1000
  id = store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: CLOCK[0], scheme: "https", host: host, port: port,
    method: method, target: target, http_version: "HTTP/1.1",
    head: "#{method} #{target} HTTP/1.1\r\nHost: #{host}\r\n\r\n".to_slice, source: source))
  store.update_response(Gori::Store::CapturedResponse.new(
    flow_id: id, status: 200, head: "HTTP/1.1 200 OK\r\nContent-Type: #{ctype}\r\n\r\n".to_slice,
    body: body.to_slice, content_type: ctype))
  store.flush
  id
end

private def draw(view : SitemapView, w = 80, h = 20) : String
  backend = MemoryBackend.new(w, h)
  view.render(Screen.new(backend), Rect.new(0, 0, w, h))
  (0...h).join('\n') { |y| backend.row(y) }
end

# The query for the first row of `path` (nil: the host row).
private def query_at(view : SitemapView, path : String?) : String?
  draw(view)
  view.row_count.times do |i|
    view.select_index(i)
    query = view.selected_history_query
    return query if path ? query.try(&.includes?(path)) : true
  end
  raise "no row for #{path}"
end

# The Sitemap tab's `Untested only`: the judgement of `gori run sitemap --untested`.
describe "SitemapView — untested only" do
  it "drops what an active tool sent to, method by method, and says so on the filter row" do
    with_store do |store|
      su_flow(store, "/orders")
      su_flow(store, "/orders", method: "POST")
      su_flow(store, "/orders", Gori::FlowSource::Kind::Repeater)
      su_flow(store, "/login")
      su_flow(store, "/login", Gori::FlowSource::Kind::Fuzzer)
      su_flow(store, "/crawled", Gori::FlowSource::Kind::Discover)
      view = SitemapView.new
      view.reload(store)
      draw(view).should_not contain("untested")
      view.toggle_untested
      view.reload(store)
      text = draw(view)
      text.should contain(" untested ")
      text.should_not contain("login")
      text.should contain("crawled")
      row = text.lines.find!(&.includes?("orders"))
      row.should contain("POST")
      row.should_not contain("GET")
      view.toggle_untested
      view.reload(store)
      draw(view).should contain("login")
    end
  end

  # An export and the Params tab read flows, which no filter can narrow to the untested ones.
  it "makes a host row stand for the paths it still shows, marked or not" do
    with_store do |store|
      su_flow(store, "/login", Gori::FlowSource::Kind::Repeater)
      su_flow(store, "/orders?page=1")
      view = SitemapView.new
      view.reload(store)
      draw(view)
      origin = Gori::Sitemap::Origin.new("https", "shop.test", 443)
      view.export_targets.not_nil![0].should eq({origin => nil})
      view.toggle_untested
      view.reload(store)
      draw(view)
      view.select_index(0)
      view.selected_params_target.not_nil!.paths.should eq(Set{"/orders"})
      view.export_targets.not_nil![0].should eq({origin => Set{"/orders"}})
      view.toggle_mark
      view.mark_count.should eq(1)
      view.export_targets.not_nil![0].should eq({origin => Set{"/orders"}})
    end
  end

  it "does not let a script reference bring a tested path back" do
    with_store do |store|
      su_flow(store, "/app.js", body: %(fetch("/api/users");fetch("/api/admin")), ctype: "application/javascript")
      su_flow(store, "/api/users", Gori::FlowSource::Kind::Repeater)
      Gori::JsRefs.scan(store)
      view = SitemapView.new
      view.toggle_untested
      view.reload(store)
      text = draw(view)
      text.should contain("admin")
      text.should_not contain("users")
    end
  end

  it "says why the tree is empty and how to leave" do
    with_store do |store|
      su_flow(store, "/a", Gori::FlowSource::Kind::Repeater)
      view = SitemapView.new
      view.toggle_untested
      view.reload(store)
      text = draw(view)
      text.should contain("no untested endpoints")
      text.should contain("shows the tested ones too")
      text.should_not contain("{space:")
    end
  end
end

describe "SitemapView#selected_history_query" do
  it "names the host, and the path below it" do
    with_store do |store|
      su_flow(store, "/api/orders/list?page=2")
      view = SitemapView.new
      view.selected_history_query.should be_nil
      view.reload(store)
      query_at(view, nil).should eq("host:shop.test")
      query_at(view, "/api/orders").should eq("host:shop.test path:/api/orders")
      query = query_at(view, "/list").not_nil!
      filter = Gori::QL.parse(query)
      store.search(filter, 10).map(&.target).should eq(["/api/orders/list?page=2"])
    end
  end

  it "adds the port only when the host is there on another one" do
    with_store do |store|
      su_flow(store, "/a")
      su_flow(store, "/b", port: 8443)
      view = SitemapView.new
      view.reload(store)
      query_at(view, "/a").should eq("host:shop.test port:443 path:/a")
      query_at(view, "/b").should eq("host:shop.test port:8443 path:/b")
    end
  end

  it "uses the container path of an id fold" do
    with_store do |store|
      (1..12).each { |i| su_flow(store, "/users/#{i}") }
      view = SitemapView.new
      view.reload(store)
      draw(view)
      queries = (0...view.row_count).compact_map { |i| view.select_index(i); view.selected_history_query }
      queries.uniq.should eq(["host:shop.test", "host:shop.test path:/users"])
    end
  end

  it "has nothing to list for a path only a script names" do
    with_store do |store|
      su_flow(store, "/app.js", body: %(fetch("/api/admin")), ctype: "application/javascript")
      Gori::JsRefs.scan(store)
      view = SitemapView.new
      view.reload(store)
      draw(view)
      queries = (0...view.row_count).map { |i| view.select_index(i); view.selected_history_query }
      queries.should contain(nil)
      queries.should_not contain("host:shop.test path:/api/admin")
    end
  end
end
