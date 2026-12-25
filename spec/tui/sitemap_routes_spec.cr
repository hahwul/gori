require "../spec_helper"
require "../support/memory_backend"

include Gori::Tui

# The Sitemap tab's side of `PageRoutes`: a page a client was on and no request fetched is drawn
# as a `route` row, and `o`, `r` and Show in History on one lead to what that page sent. The
# engine is spec/page_routes_spec.cr.

private CLOCK = [1_700_000_000_000_000_i64]

private def rt_flow(store, target, referer : String? = nil, body = "", ctype = "application/json") : Int64
  CLOCK[0] += 1000
  ref = referer ? "Referer: https://spa.test#{referer}\r\n" : ""
  id = store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: CLOCK[0], scheme: "https", host: "spa.test", port: 443,
    method: "GET", target: target, http_version: "HTTP/1.1",
    head: "GET #{target} HTTP/1.1\r\nHost: spa.test\r\n#{ref}\r\n".to_slice,
    source: Gori::FlowSource::Kind::Proxy))
  store.update_response(Gori::Store::CapturedResponse.new(
    flow_id: id, status: 200, head: "HTTP/1.1 200 OK\r\nContent-Type: #{ctype}\r\n\r\n".to_slice,
    body: body.to_slice, content_type: ctype))
  store.flush
  id
end

private def draw(view : SitemapView, w = 70, h = 20) : MemoryBackend
  backend = MemoryBackend.new(w, h)
  view.render(Screen.new(backend), Rect.new(0, 0, w, h))
  backend
end

private def row_with(b : MemoryBackend, text : String, h = 20) : String
  (0...h).map { |y| b.row(y) }.find(&.includes?(text)) || raise "no row with #{text.inspect}"
end

# Put the cursor on the page route at `path`.
private def select_route(view : SitemapView, path : String) : Nil
  draw(view)
  view.row_count.times do |i|
    view.select_index(i)
    return if view.selected_route.try(&.path) == path
  end
  raise "no route #{path}"
end

private def query(view : SitemapView, text : String) : Nil
  view.start_query
  text.each_char { |c| view.query_insert(c) }
  view.stop_query
end

describe "SitemapView — page routes" do
  it "draws a page no request fetched with a route aside, and counts traffic only" do
    with_store do |store|
      rt_flow(store, "/app", ctype: "text/html")
      rt_flow(store, "/api/me", "/app")
      rt_flow(store, "/api/orders", "/app/orders")
      view = SitemapView.new
      view.reload(store)
      b = draw(view)
      row_with(b, " route ").should contain("▪ orders")
      row_with(b, "▾ app").should contain("GET")
      row_with(b, "spa.test").should contain("3 paths")
      # Drawn as something that happened, not receding as a path only JavaScript names is.
      y = (0...20).find! { |i| b.row(i).includes?(" route ") }
      b.fg_at(b.row(y).index!("orders"), y).should eq(Theme.text)
    end
  end

  it "says route where JavaScript names the same page, and keeps js on what nobody was on" do
    with_store do |store|
      rt_flow(store, "/app.js", body: %(go("/admin/users");go("/admin/keys")), ctype: "application/javascript")
      rt_flow(store, "/api/me", "/admin/users")
      Gori::JsRefs.scan(store)
      view = SitemapView.new
      view.reload(store)
      b = draw(view)
      row_with(b, "users").should end_with(" route ")
      row_with(b, "keys").should end_with(" js ")
      select_route(view, "/admin/users")
      view.selected_js_ref.should be_nil
      # The toggle is about references: a page a client was on is not one.
      view.toggle_js_refs
      view.reload(store)
      b = draw(view)
      b.contains?("keys").should be_false
      row_with(b, "users").should end_with(" route ")
    end
  end

  it "answers the newest request the page sent, and the History filter that lists them" do
    with_store do |store|
      rt_flow(store, "/api/a", "/app/users/42?tab=x")
      newest = rt_flow(store, "/api/b", "/app/users/42")
      rt_flow(store, "/api/c", "/app/other")
      view = SitemapView.new
      view.reload(store)
      select_route(view, "/app/users/42")
      view.selected_route.should eq(Gori::PageRoutes::Route.new("https", "spa.test", 443, "/app/users/42", newest))
      filter = view.selected_history_query.not_nil!
      store.search(Gori::QL.parse(filter), 10).map(&.target).sort!.should eq(["/api/a", "/api/b"])
    end
  end

  it "draws none under a `/` query, which cannot judge one, and does under a tag" do
    with_store do |store|
      rt_flow(store, "/api/me", "/app/users")
      store.set_sitemap_tag("spa.test", "/app/users", "todo")
      view = SitemapView.new
      query(view, "path:/api")
      view.reload(store)
      draw(view).contains?("users").should be_false
      tagged = SitemapView.new
      query(tagged, "tag:todo")
      tagged.reload(store)
      row_with(draw(tagged), "users").should contain("# todo")
    end
  end

  it "keeps to the scope lens" do
    with_store do |store|
      rt_flow(store, "/api/a", "/app/in")
      rt_flow(store, "/api/b", "/private/out")
      store.add_scope_rule("include", "host", "spa.test")
      store.add_scope_rule("exclude", "string", "spa.test/private")
      scope = Gori::Scope.load(store)
      scope.toggle unless scope.active?
      view = SitemapView.new
      view.set_scope(scope)
      view.reload(store)
      b = draw(view)
      row_with(b, "in  ").should end_with(" route ")
      b.contains?("private").should be_false
    end
  end

  it "draws a hash route on one row under its document, and copies the address it had" do
    with_store do |store|
      doc = rt_flow(store, "/app", ctype: "text/html")
      store.record_page_routes("https", "spa.test", 443, ["/app#/orders"], "/app")
      view = SitemapView.new
      view.reload(store)
      row_with(draw(view), " route ").should contain("#/orders")
      select_route(view, "/app/#/orders")
      route = view.selected_route.not_nil!
      {route.flow_id, store.page_route_document(route)}.should eq({nil, doc})
      view.selected_url.should eq("https://spa.test/app#/orders")
      view.selected_history_query.should be_nil
      # A rule is matched against requests, which never carry the fragment.
      view.selected_scope_seed.should eq({match_type: "string", pattern: "spa.test/app"})
      view.toggle_mark
      view.marked_urls.should eq(["https://spa.test/app#/orders"])
      store.record_page_routes("https", "spa.test", 443, ["/app#/users/7"], "/app")
      view.reload(store)
      b = draw(view)
      b.contains?("▾ #").should be_true
      row_with(b, "orders").should end_with(" route ")
    end
  end

  it "keeps a document fetched only with a query as the parent of its hash routes" do
    with_store do |store|
      rt_flow(store, "/app?x=1", ctype: "text/html")
      ids = {"6f9619ff-8b86-4d01-b42d-00cf4fc964ff", "7f9619ff-8b86-4d01-b42d-00cf4fc964ff"}
      store.record_page_routes("https", "spa.test", 443, ids.map { |id| "/app#/u/#{id}" }.to_a, "/app")
      view = SitemapView.new
      view.reload(store)
      b = draw(view)
      row_with(b, "app").should contain("GET")
      row_with(b, "spa.test").should contain("1 path")
      row_with(b, "{uuid}").should contain("2 values")
      view.row_count.times { |i| view.select_index(i); break if view.selected_scope_seed.try(&.[:pattern]) == "spa.test/app" }
      view.selected_scope_seed.should eq({match_type: "string", pattern: "spa.test/app"})
      patterns = (0...view.row_count).map { |i| view.select_index(i); view.selected_scope_seed.not_nil![:pattern] }
      patterns.none?(&.includes?('#')).should be_true, patterns.inspect
      urls = (0...view.row_count).map { |i| view.select_index(i); view.selected_url.not_nil! }
      urls.should contain("https://spa.test/app#/u")
      urls.none?(&.includes?("/#/")).should be_true, urls.inspect
    end
  end

  it "judges a hash route by its document under the scope lens" do
    with_store do |store|
      rt_flow(store, "/app", ctype: "text/html")
      store.record_page_routes("https", "spa.test", 443, ["/app#/orders", "/other"], "/app")
      store.add_scope_rule("include", "regex", "^https://spa\\.test/app$")
      scope = Gori::Scope.load(store)
      scope.toggle unless scope.active?
      view = SitemapView.new
      view.set_scope(scope)
      view.reload(store)
      b = draw(view)
      b.contains?("#/orders").should be_true
      b.contains?("other").should be_false
    end
  end

  it "stays its own row above what was captured below it, and lists what it sent" do
    with_store do |store|
      rt_flow(store, "/shop/cart/items")
      rt_flow(store, "/api/me", "/shop")
      # The page can be left with a trailing slash that its requests did not name.
      store.record_page_routes("https", "spa.test", 443, ["/shop/", "/api"], "/")
      view = SitemapView.new
      view.reload(store)
      row_with(draw(view), "shop").should end_with(" route ")
      select_route(view, "/shop")
      store.search(Gori::QL.parse(view.selected_history_query.not_nil!), 10).map(&.target).should eq(["/api/me"])
      select_route(view, "/api")
      view.selected_history_query.should be_nil # it sent nothing, and the row is about the page
    end
  end

  it "keeps a route on another port in scope when its path is" do
    with_store do |store|
      {"/app" => nil, "/api/me" => "https://spa.test:8443/app/users", "/api/x" => "https://spa.test:8443/app/admin"}.each do |target, referer|
        ref = referer ? "Referer: #{referer}\r\n" : ""
        CLOCK[0] += 1000
        store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: CLOCK[0], scheme: "https", host: "spa.test", port: 8443, method: "GET", target: target,
          http_version: "HTTP/1.1", head: "GET #{target} HTTP/1.1\r\nHost: spa.test:8443\r\n#{ref}\r\n".to_slice,
          source: Gori::FlowSource::Kind::Proxy))
      end
      store.flush
      store.add_scope_rule("include", "string", "spa.test/app")
      store.add_scope_rule("exclude", "string", "spa.test:8443/app/admin")
      scope = Gori::Scope.load(store)
      scope.toggle unless scope.active?
      view = SitemapView.new
      view.set_scope(scope)
      view.reload(store)
      b = draw(view)
      row_with(b, "users").should end_with(" route ")
      b.contains?("admin").should be_false
    end
  end

  # The lens hides less than the containment gate refuses: it reads a regex as written.
  it "shows a route wherever the lens shows a captured request beside it" do
    { {"regex", "/Admin"}, {"string", "https://spa.test:443/admin"}, {"string", "spa.test/admin"} }.each do |type, pattern|
      with_store do |store|
        rt_flow(store, "/admin/x")
        rt_flow(store, "/api/me", "/admin/users")
        store.add_scope_rule("include", "host", "spa.test")
        store.add_scope_rule("exclude", type, pattern)
        scope = Gori::Scope.load(store)
        scope.toggle unless scope.active?
        view = SitemapView.new
        view.set_scope(scope)
        view.reload(store)
        b = draw(view)
        b.contains?("users").should eq(b.contains?("▪ x")), pattern
      end
    end
  end

  it "leaves a captured target that holds a raw # as it was sent" do
    with_store do |store|
      rt_flow(store, "/x/#/q?a=1")
      rt_flow(store, "/x/#/q?a=2")
      view = SitemapView.new
      view.reload(store)
      draw(view)
      rows = (0...view.row_count).map { |i| view.select_index(i); {view.selected_url, view.selected_scope_seed.try(&.[:pattern])} }
      rows.should contain({"https://spa.test/x/#/q", "spa.test/x/#/q"})
    end
  end
end

# `Runner.new` owns a terminal, so its branching is read off the source, as
# sitemap_js_refs_spec does.
describe "Runner — `o`/`r` on a page route" do
  it "asks for the route before the reference and the representative flow" do
    src = File.read(File.join(__DIR__, "..", "..", "src", "gori", "tui", "runner", "sitemap.cr"))
    {"sitemap_open_flow", "sitemap_repeater"}.each do |m|
      body = src[/def #{m}\b.*?\n  end/m]
      order = {"selected_route", "selected_js_ref", "selected_endpoint"}.map { |n| body.index(n).not_nil! }
      order.to_a.should eq(order.to_a.sort), m
    end
  end
end
