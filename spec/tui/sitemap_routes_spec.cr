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

# Put the cursor on the `nth` `{uuid}` row.
private def select_fold(view : SitemapView, nth = 0) : Nil
  folds = (0...view.row_count).select do |i|
    view.select_index(i)
    b = draw(view)
    (0...20).any? { |y| b.row(y).includes?('▎') && b.row(y).includes?("{uuid}") }
  end
  view.select_index(folds[nth])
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

  it "lists what one page sent, and nothing a page with a longer address did" do
    with_store do |store|
      {"/users/1" => "/api/a", "/users/1/" => "/api/b", "/users/1?tab=x" => "/api/c", "/users/12" => "/api/d",
       "/users/1/edit" => "/api/e", "/items(5)/a.b" => "/api/f", "/items(5)/axb" => "/api/g"}.each { |from, to| rt_flow(store, to, from) }
      rt_flow(store, "/api/h?next=https://spa.test/users/1")
      rt_flow(store, "/api/i", "/users/1#top") # no browser sends the fragment, but a client can
      view = SitemapView.new
      view.reload(store)
      sent = ->(path : String) do
        select_route(view, path)
        store.search(Gori::QL.parse(view.selected_history_query.not_nil!), 10).map(&.target).sort!
      end
      sent.call("/users/1").should eq(["/api/a", "/api/b", "/api/c", "/api/i"])
      sent.call("/users/12").should eq(["/api/d"])
      sent.call("/items(5)/a.b").should eq(["/api/f"])
    end
  end

  it "leads from a fold of pages to one of them, and to what they all sent" do
    with_store do |store|
      ids = {"6f9619ff-8b86-4d01-b42d-00cf4fc964ff", "7f9619ff-8b86-4d01-b42d-00cf4fc964ff"}
      doc = rt_flow(store, "/app", ctype: "text/html")
      ids.each_with_index { |id, i| rt_flow(store, "/api/#{i}", "/users/#{id}") }
      rt_flow(store, "/api/list", "/users")
      store.record_page_routes("https", "spa.test", 443, ids.map { |id| "/app#/u/#{id}" }.to_a, "/app")
      view = SitemapView.new
      view.reload(store)
      b = draw(view)
      (0...20).count { |y| b.row(y).includes?("{uuid}") && b.row(y).includes?(" 2 routes ") }.should eq(2)

      select_fold(view, 0) # below /app#/u
      route = view.selected_route.not_nil!
      {route.path, store.page_route_document(route)}.should eq({"/app/#/u/#{ids[0]}", doc})
      view.selected_history_query.should be_nil # their requests name /app
      view.selected_endpoint.should be_nil
      view.selected_endpoint(:container).try(&.[:target]).should eq("/app/#/u")

      select_fold(view, 1) # below /users
      view.selected_route.try(&.path).should eq("/users/#{ids[0]}")
      store.search(Gori::QL.parse(view.selected_history_query.not_nil!), 10).map(&.target).sort!.should eq(["/api/0", "/api/1"])
    end
  end

  it "finds the pages below the values of a fold" do
    with_store do |store|
      {"6", "7"}.each { |c| rt_flow(store, "/api/#{c}", "/users/#{c}f9619ff-8b86-4d01-b42d-00cf4fc964ff/edit") }
      view = SitemapView.new
      view.reload(store)
      select_fold(view)
      view.selected_route.try(&.path).should eq("/users/6f9619ff-8b86-4d01-b42d-00cf4fc964ff/edit")
      store.search(Gori::QL.parse(view.selected_history_query.not_nil!), 10).map(&.target).sort!.should eq(["/api/6", "/api/7"])
    end
  end

  it "leaves a fold that holds a captured request to that request" do
    with_store do |store|
      ids = {"6f9619ff-8b86-4d01-b42d-00cf4fc964ff", "7f9619ff-8b86-4d01-b42d-00cf4fc964ff"}
      rt_flow(store, "/users/#{ids[1]}")
      rt_flow(store, "/api/a", "/users/#{ids[0]}")
      view = SitemapView.new
      view.reload(store)
      row_with(draw(view), "{uuid}").should contain("2 values GET")
      select_fold(view)
      view.selected_route.should be_nil
      view.selected_endpoint.try(&.[:target]).should eq("/users/#{ids[1]}")
      view.selected_history_query.should eq("host:spa.test path:/users")
    end
  end

  it "treats a fold of pages as one when something below a page was captured" do
    with_store do |store|
      ids = {"6f9619ff-8b86-4d01-b42d-00cf4fc964ff", "7f9619ff-8b86-4d01-b42d-00cf4fc964ff"}
      ids.each_with_index { |id, i| rt_flow(store, "/api/#{i}", "/users/#{id}") }
      rt_flow(store, "/users/#{ids[0]}/avatar")
      view = SitemapView.new
      view.reload(store)
      row_with(draw(view), "{uuid}").should contain("2 routes")
      select_fold(view)
      view.selected_route.try(&.path).should eq("/users/#{ids[0]}")
      store.search(Gori::QL.parse(view.selected_history_query.not_nil!), 10).map(&.target).sort!.should eq(["/api/0", "/api/1"])
    end
  end

  it "keeps the pages among the marks" do
    with_store do |store|
      rt_flow(store, "/app", ctype: "text/html")
      rt_flow(store, "/api/a", "/orders")
      view = SitemapView.new
      view.reload(store)
      view.marked_routes.should be_empty
      view.row_count.times { |i| view.select_index(i); view.toggle_mark }
      view.marked_routes.map(&.path).should eq(["/orders"])
      view.target_endpoints.map(&.[:target]).should_not contain("/orders") # or `r` opens it twice
    end
  end

  it "keeps the pages a `/` query on the address matches, and none under one on the response" do
    with_store do |store|
      rt_flow(store, "/api/me", "/app/users")
      rt_flow(store, "/api/all", "/app/orders")
      store.set_sitemap_tag("spa.test", "/app/users", "todo")
      drawn = ->(text : String) do
        view = SitemapView.new
        query(view, text)
        view.reload(store)
        b = draw(view)
        {"users", "orders", "/api"}.map { |w| b.contains?(w == "/api" ? "api" : "\u{25aa} #{w}") }
      end
      drawn.call("host:spa").should eq({true, true, true})
      drawn.call("path:/api").should eq({false, false, true})
      drawn.call("path:/app -path:orders").should eq({true, false, false})
      drawn.call("status:200").should eq({false, false, true})
      drawn.call("host:spa status:200").should eq({false, false, true})
      drawn.call("tag:todo").should eq({true, false, false})
      drawn.call("tag:todo path:orders").should eq({false, false, false})
    end
  end

  it "lists the requests of a folder the query left out of the tree, in History" do
    with_store do |store|
      rt_flow(store, "/app")
      rt_flow(store, "/api/me", "/app/users")
      view = SitemapView.new
      query(view, "path:/app/users")
      view.reload(store)
      view.row_count.should eq(3)
      view.select_index(1)
      view.selected_history_query.should eq("host:spa.test path:/app")
    end
  end

  it "does not bring back a host that a lens hides" do
    with_store do |store|
      rt_flow(store, "/logo.png", "/gallery", ctype: "image/png")
      shown = ->(text : String, hide : Bool) do
        view = SitemapView.new
        view.set_hide_static(hide)
        query(view, text)
        view.reload(store)
        view.row_count > 0
      end
      {shown.call("", false), shown.call("path:/gallery", false)}.should eq({true, true})
      {shown.call("", true), shown.call("path:/gallery", true)}.should eq({false, false})
      scope = Gori::Scope.load(store)
      scope.add("include", "string", "spa.test/gallery")
      scope.enable
      lensed = ->(text : String) do
        view = SitemapView.new
        view.set_scope(scope)
        query(view, text)
        view.reload(store)
        view.row_count > 0
      end
      {lensed.call(""), lensed.call("path:/gallery")}.should eq({false, false})
    end
  end

  it "keeps the host of a page when no request there matches, in its place, with no path to count" do
    with_store do |store|
      {"b.test", "a.test", "c.test"}.each do |host|
        store.insert_flow(Gori::Store::CapturedRequest.new(created_at: 1_i64, scheme: "https", host: host, port: 443,
          method: "GET", target: host == "b.test" ? "/api/x" : "/orders", http_version: "HTTP/1.1",
          head: "GET / HTTP/1.1\r\nHost: #{host}\r\nReferer: https://#{host}/orders/new\r\n\r\n".to_slice,
          source: Gori::FlowSource::Kind::Proxy))
      end
      store.flush
      view = SitemapView.new
      query(view, "path:/orders")
      view.reload(store)
      b = draw(view)
      hosts = (0...20).map { |y| b.row(y) }.select(&.includes?("https://"))
      hosts.map { |r| r[/\w\.test/] }.should eq(["a.test", "b.test", "c.test"])
      hosts.map { |r| r[/\d paths?/] }.should eq(["1 path", "0 paths", "1 path"])
      select_route(view, "/orders/new")
      # The page is not narrowed to nothing by the scope lens either, which judges it on its own.
      scope = Gori::Scope.load(store)
      scope.add("include", "host", "b.test")
      scope.enable
      lensed = SitemapView.new
      lensed.set_scope(scope)
      query(lensed, "path:/orders")
      lensed.reload(store)
      b = draw(lensed)
      {b.contains?("a.test"), b.contains?("b.test")}.should eq({false, true})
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

  it "says on its host that an application needs the DOM hooks, until they are on or a page is known" do
    with_store do |store|
      CLOCK[0] += 1000
      page = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: CLOCK[0], scheme: "https", host: "app.test", port: 443, method: "GET", target: "/", http_version: "HTTP/1.1",
        head: "GET / HTTP/1.1\r\nHost: app.test\r\n\r\n".to_slice, source: Gori::FlowSource::Kind::Proxy))
      store.update_response(Gori::Store::CapturedResponse.new(flow_id: page, status: 200,
        head: "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n".to_slice, content_type: "text/html"))
      5.times do |i|
        CLOCK[0] += 1000
        id = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: CLOCK[0], scheme: "https", host: "api.test", port: 443, method: "GET", target: "/v#{i}", http_version: "HTTP/1.1",
          head: "GET /v#{i} HTTP/1.1\r\nHost: api.test\r\nReferer: https://app.test/\r\n\r\n".to_slice, source: Gori::FlowSource::Kind::Proxy))
        store.update_response(Gori::Store::CapturedResponse.new(flow_id: id, status: 200,
          head: "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n".to_slice, content_type: "application/json"))
      end
      store.flush
      view = SitemapView.new
      view.reload(store)
      row_with(draw(view), "app.test").should end_with(" screens need DOM hooks · 1 path ")
      row_with(draw(view), "api.test").should_not contain("hooks")
      # Never at the cost of the host's name, its tag or its count.
      row_with(draw(view, w: 54), "app.test").should end_with(" screens need DOM hooks · 1 path ")
      narrow = row_with(draw(view, w: 52), "app.test")
      narrow.should contain("https://app.test")
      narrow.should end_with(" 1 path ")
      narrow.should_not contain("hooks")
      store.set_sitemap_tag("app.test", "", "todo")
      view.reload(store)
      {70, 100, 160}.each do |w|
        tagged = row_with(draw(view, w: w), "app.test")
        tagged.should match(/https:\/\/app\.test .*# todo .*1 path/)
        tagged.should_not contain("hooks")
      end
      store.set_sitemap_tag("app.test", "", "")
      view.reload(store)
      # Hooks that are on for another host list nothing here.
      view.hooked = ->(host : String) { host == "shop.test" }
      row_with(draw(view), "app.test").should contain("hooks")
      view.hooked = ->(host : String) { host == "app.test" }
      row_with(draw(view), "app.test").should_not contain("hooks")
      view.hooked = nil
      store.record_page_routes("https", "app.test", 443, ["/orders"], "/")
      view.reload(store)
      row_with(draw(view), "app.test").should_not contain("hooks")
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

  it "draws a hash route without the slash in front under the name it starts with" do
    with_store do |store|
      rt_flow(store, "/app", ctype: "text/html")
      store.record_page_routes("https", "spa.test", 443, ["/app#users/5"], "/app")
      view = SitemapView.new
      view.reload(store)
      b = draw(view)
      b.contains?("▾ #users").should be_true
      row_with(b, " 5 ").should end_with(" route ")
      select_route(view, "/app/#users/5")
      view.selected_url.should eq("https://spa.test/app#users/5")
      view.selected_scope_seed.should eq({match_type: "string", pattern: "spa.test/app"})
      view.selected_route.not_nil!.hash?.should be_true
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
      row_with(b, "{uuid}").should contain("2 routes")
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

  it "takes the marked pages into the batch, and starts Discover from a fold of pages" do
    dir = File.join(__DIR__, "..", "..", "src", "gori", "tui", "runner")
    File.read(File.join(dir, "sitemap.cr"))[/def sitemap_repeater_marked\b.*?\n  end/m].should contain("view.marked_routes")
    File.read(File.join(dir, "discover.cr"))[/def sitemap_discover\b.*?\n  end/m]
      .should contain("view.selected_endpoint || view.selected_endpoint(:container)")
  end
end
