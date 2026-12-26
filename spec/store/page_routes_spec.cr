require "../support/store"

# `Store#page_routes`: the pages client requests were sent from and nothing fetched, kept up to
# date from the flows added since the last read.

private CLOCK = [1_700_000_000_000_000_i64]

private def pr_flow(store : Gori::Store, target : String, referer : String? = nil, *, scheme = "https",
                    host = "spa.test", port = 443, method = "GET", source = Gori::FlowSource::Kind::Proxy) : Int64
  CLOCK[0] += 1000
  ref = referer ? "Referer: #{referer}\r\n" : ""
  id = store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: CLOCK[0], scheme: scheme, host: host, port: port,
    method: method, target: target, http_version: "HTTP/1.1",
    head: "#{method} #{target} HTTP/1.1\r\nHost: #{host}\r\n#{ref}\r\n".to_slice, source: source))
  store.flush
  id
end

private def paths(store : Gori::Store) : Array(String)
  store.page_routes[0].map(&.path)
end

describe "Store#page_routes" do
  it "lists the pages no request fetched, each with the newest request it sent" do
    with_store do |store|
      pr_flow(store, "/app")
      pr_flow(store, "/api/me", "https://spa.test/app")
      pr_flow(store, "/api/users/42", "https://spa.test/app/users/42?tab=a")
      newest = pr_flow(store, "/api/audit", "https://spa.test/app/users/42?tab=b")
      routes, capped = store.page_routes
      routes.should eq([Gori::PageRoutes::Route.new("https", "spa.test", 443, "/app/users/42", newest)])
      capped.should be_false
    end
  end

  it "drops a page once a request fetches it, in every spelling the tree reads as that page" do
    {"/p", "/p/", "/p?x=1", "/p/?x=1"}.each do |fetched|
      with_store do |store|
        pr_flow(store, "/api/me", "https://spa.test/p")
        paths(store).should eq(["/p"])
        pr_flow(store, fetched)
        paths(store).should eq([] of String), "still a route after #{fetched}"
      end
    end
    # A longer name is another page.
    with_store do |store|
      pr_flow(store, "/page")
      pr_flow(store, "/p/q")
      pr_flow(store, "/api/me", "https://spa.test/p")
      paths(store).should eq(["/p"])
    end
  end

  it "knows a plain-http page fetched in absolute form" do
    with_store do |store|
      pr_flow(store, "http://spa.test:8080/p?x=1", scheme: "http", port: 8080)
      pr_flow(store, "/api/me", "http://spa.test:8080/p", scheme: "http", port: 8080)
      pr_flow(store, "/api/me", "http://spa.test:8080/q", scheme: "http", port: 8080)
      paths(store).should eq(["/q"])
    end
  end

  it "knows an https page fetched in absolute form, followed along or read afresh" do
    with_store do |store|
      pr_flow(store, "/api/a", "https://spa.test/orders")
      pr_flow(store, "/api/b", "https://spa.test/users")
      paths(store).should eq(["/orders", "/users"])
      pr_flow(store, "https://spa.test/orders?x=1")
      pr_flow(store, "https://spa.test:443/users/")
      paths(store).should be_empty
      path = store.@db.query_one("SELECT file FROM pragma_database_list WHERE name = 'main'", as: String)
      fresh = Gori::Store.open(path, background_index: false)
      read = paths(fresh)
      fresh.close
      read.should be_empty
    end
  end

  # Every page that links here is a Referer too, and none of them is a page of this project.
  it "does not let the referrers of other sites push a page out" do
    with_store do |store|
      pr_flow(store, "/api/a", "https://spa.test/orders")
      store.@db.exec(<<-SQL, Gori::Store::PAGE_ROUTES_MAX + 5)
        WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < ?)
        INSERT INTO flows (created_at, scheme, host, port, method, target, http_version, request_head, state, source)
        SELECT i, 'https', 'spa.test', 443, 'GET', '/landing', 'HTTP/1.1',
               CAST('GET /landing HTTP/1.1' || char(13, 10) || 'Referer: https://s' || i || '.test/x' ||
                    char(13, 10) || char(13, 10) AS BLOB), 1, 'proxy' FROM n
        SQL
      routes, capped = store.page_routes
      {routes.map(&.path), capped}.should eq({["/orders"], false})

      # `s1` was the oldest of them, so it was left out until the project holds its traffic.
      store.@db.exec("INSERT INTO flows (created_at, scheme, host, port, method, target, http_version, request_head, state, source) " \
                     "VALUES (1, 'https', 's1.test', 443, 'GET', '/', 'HTTP/1.1', CAST('GET / HTTP/1.1' AS BLOB), 1, 'proxy')")
      store.page_routes[0].map { |r| {r.host, r.path} }.should eq([{"s1.test", "/x"}, {"spa.test", "/orders"}])
    end
  end

  it "knows a page fetched under another spelling of its host or its port" do
    {"/p", "http://Spa.Test/p?x=1", "http://Spa.Test:80/p", "http://Spa.Test:80/p/?x=1"}.each do |target|
      with_store do |store|
        pr_flow(store, target, scheme: "http", host: "Spa.Test", port: 80)
        pr_flow(store, "/api/me", "http://spa.test/p", scheme: "http", port: 80)
        pr_flow(store, "/api/me", "http://spa.test/q", scheme: "http", port: 80)
        paths(store).should eq(["/q"]), target
      end
    end
  end

  # Each spelling adds seven terms to the lookup, and SQLite takes 500 in one query.
  it "answers for a host captured under more spellings than one query could hold" do
    with_store do |store|
      100.times do |i|
        host = "spaspaspa.test".chars.map_with_index { |c, k| i.bit(k) == 1 ? c.upcase : c }.join
        pr_flow(store, i == 77 ? "/p" : "/x#{i}", scheme: "http", host: host, port: 80)
      end
      pr_flow(store, "/api/me", "http://spaspaspa.test/p", scheme: "http", port: 80, host: "spaspaspa.test")
      pr_flow(store, "/api/me", "http://spaspaspa.test/q", scheme: "http", port: 80, host: "spaspaspa.test")
      store.page_routes(raise_on_error: true)[0].map(&.path).should eq(["/q"])
    end
  end

  # The answer is remembered for the flows it was read from. One inserted meanwhile and deleted
  # before the next read leaves the same newest id and count behind.
  it "answers for the flows it counted, not for one added while it reads" do
    with_store do |store|
      pr_flow(store, "/api/me", "https://spa.test/p")
      late = 0_i64
      control = Gori::Store::QueryControl.new(-> { late = pr_flow(store, "/p") if late == 0; false })
      store.page_routes(control)[0].map(&.path).should eq(["/p"])
      late.should be > 0
      store.delete_flow(late).should be_true
      paths(store).should eq(["/p"])
    end
  end

  # `Store#close` waits for the reads that hold a control.
  it "holds its control from the first query to the last" do
    with_store do |store|
      130.times { |i| pr_flow(store, "/api/#{i}", "https://spa.test/s/#{i}") }
      held = [] of Int32
      control = Gori::Store::QueryControl.new(-> { held << store.@controlled_reads.size; false })
      store.page_routes(control)[0].size.should eq(130)
      held.size.should be > 100
      held.skip(1).min.should eq(1) # the first look is the one that takes hold
      store.@controlled_reads.should be_empty
    end
  end

  it "keeps pages to their own origin, and leaves out an origin with no captured traffic" do
    with_store do |store|
      pr_flow(store, "/p", host: "other.test")
      pr_flow(store, "/api/me", "https://spa.test/p")
      pr_flow(store, "/landing", "https://search.test/results")
      store.page_routes[0].map { |r| {r.host, r.path} }.should eq([{"spa.test", "/p"}])
      # Traffic on it later brings its page in.
      pr_flow(store, "/", host: "search.test")
      store.page_routes[0].map(&.host).should eq(["search.test", "spa.test"])
    end
  end

  # A Referer somebody typed, or a payload replaced, says nothing about a browser.
  it "reads no request gori sent, and does read an import and a flow from before sources" do
    with_store do |store|
      pr_flow(store, "/a", "https://spa.test/typed", source: Gori::FlowSource::Kind::Repeater)
      pr_flow(store, "/a", "https://spa.test/fuzzed", source: Gori::FlowSource::Kind::Fuzzer)
      paths(store).should be_empty
      pr_flow(store, "/a", "https://spa.test/har", source: Gori::FlowSource::Kind::Import)
      old = pr_flow(store, "/a", "https://spa.test/old")
      store.@db.exec("UPDATE flows SET source = NULL WHERE id = ?", old)
      paths(store).should eq(["/har", "/old"])
    end
  end

  it "follows a delete: a route goes with its only evidence, and comes back with the page's own request" do
    with_store do |store|
      page = pr_flow(store, "/p")
      only = pr_flow(store, "/api/a", "https://spa.test/p")
      older = pr_flow(store, "/api/b", "https://spa.test/q")
      newer = pr_flow(store, "/api/c", "https://spa.test/q")
      paths(store).should eq(["/q"])
      store.delete_flow(newer).should be_true
      store.page_routes[0].map(&.flow_id).should eq([older])
      store.delete_flow(page).should be_true
      paths(store).should eq(["/p", "/q"])
      store.delete_flow(only).should be_true
      paths(store).should eq(["/q"])
    end
  end

  it "answers the same from a fresh open as from a store that followed along" do
    with_store do |store|
      40.times do |i|
        pr_flow(store, "/api/#{i}", "https://spa.test/s/#{i % 7}")
        pr_flow(store, "/s/#{i % 7}") if i % 9 == 8
        store.record_page_routes("https", "spa.test", 443, ["/s/#{i % 11}", "/app#/h/#{i % 5}"], "/app") if i % 4 == 1
        store.page_routes
      end
      live = store.page_routes
      live[0].should_not be_empty
      path = store.@db.query_one("SELECT file FROM pragma_database_list WHERE name = 'main'", as: String)
      fresh = Gori::Store.open(path, background_index: false)
      read = fresh.page_routes
      fresh.close
      read.should eq(live)
    end
  end

  it "joins what hooked pages showed with what the requests say" do
    with_store do |store|
      pr_flow(store, "/app")
      sent = pr_flow(store, "/api/me", "https://spa.test/app/users")
      store.record_page_routes("https", "SPA.test", 443, ["/app/users", "/app/silent", "/app#/orders", "/app", "/"], "/app")
      store.page_routes[0].map { |r| {r.path, r.address, r.flow_id, r.document} }.should eq([
        {"/app/#/orders", "/app#/orders", nil, "/app"},
        {"/app/silent", "/app/silent", nil, "/app"},
        {"/app/users", "/app/users", sent, "/app"},
      ])
    end
  end

  it "follows a page reported before and after it is fetched" do
    with_store do |store|
      page = pr_flow(store, "/app?x=1")
      store.record_page_routes("https", "spa.test", 443, ["/late", "/kept"], "/app")
      paths(store).should eq(["/kept", "/late"])
      fetched = pr_flow(store, "/late")
      paths(store).should eq(["/kept"])
      store.record_page_routes("https", "spa.test", 443, ["/late", "/new"], "/app")
      paths(store).should eq(["/kept", "/new"])
      store.delete_flow(fetched).should be_true
      paths(store).should eq(["/kept", "/late", "/new"])
      store.page_route_document(store.page_routes[0].first).should eq(page)
      newest = pr_flow(store, "/app/")
      store.page_route_document(store.page_routes[0].first).should eq(newest)
      store.page_route_document(Gori::PageRoutes::Route.new("https", "spa.test", 443, "/x", 1_i64)).should be_nil
    end
  end

  it "follows a page that is reported again from another document" do
    with_store do |store|
      pr_flow(store, "/app")
      store.record_page_routes("https", "spa.test", 443, ["/x", "/app#/o"], "/app")
      store.page_routes
      sleep 1.millisecond
      store.record_page_routes("https", "spa.test", 443, ["/x", "/app/#/o"], "/admin")
      store.page_routes[0].map { |r| {r.address, r.document} }.should eq([{"/app/#/o", "/admin"}, {"/x", "/admin"}])
    end
  end

  it "opens the document the browser loaded, not a request gori or a script sent to its path" do
    with_store do |store|
      page = pr_flow(store, "/app")
      store.record_page_routes("https", "spa.test", 443, ["/x"], "/app")
      pr_flow(store, "/app", method: "POST")
      pr_flow(store, "/app?q=1", source: Gori::FlowSource::Kind::Fuzzer)
      route = store.page_routes[0].first
      store.page_route_document(route).should eq(page)
      store.delete_flow(page).should be_true
      store.page_route_document(route).should_not be_nil # the POST may have answered with the page
    end
  end

  # The application asks for its own address again, for data and not for the page.
  it "opens the page and not what its script fetched from the same path" do
    with_store do |store|
      answer = ->(id : Int64, type : String) do
        store.update_response(Gori::Store::CapturedResponse.new(flow_id: id, status: 200,
          head: "HTTP/1.1 200 OK\r\nContent-Type: #{type}\r\n\r\n".to_slice, body: "x".to_slice, content_type: type))
        store.flush
        id
      end
      answer.call(pr_flow(store, "/app"), "text/html")
      page = answer.call(pr_flow(store, "/app"), "Text/HTML; charset=utf-8")
      answer.call(pr_flow(store, "/app?_rsc=1x2y"), "text/x-component")
      pr_flow(store, "/app") # still waiting for its answer
      store.record_page_routes("https", "spa.test", 443, ["/app#/orders"], "/app")
      store.page_route_document(store.page_routes[0].first).should eq(page)
    end
  end

  it "finds the document at the root" do
    with_store do |store|
      root = pr_flow(store, "/?utm=1")
      store.record_page_routes("https", "spa.test", 443, ["/#/orders"], "/")
      route = store.page_routes[0].first
      {route.path, route.url, route.document}.should eq({"/#/orders", "https://spa.test/#/orders", "/"})
      store.page_route_document(route).should eq(root)
    end
  end

  it "keeps the newest reports past its cap, and none once History is cleared" do
    with_store do |store|
      pr_flow(store, "/app")
      store.record_page_routes("https", "spa.test", 443, ["/a", "/b"], "/app", cap: 2)
      store.record_page_routes("https", "spa.test", 443, ["/a"], "/app", cap: 2)
      paths(store).should eq(["/a", "/b"])
      store.record_page_routes("https", "spa.test", 443, ["/c"], "/app", cap: 2)
      paths(store).should eq(["/a", "/c"])
      store.clear_flows.should be_true
      pr_flow(store, "/app")
      paths(store).should be_empty
    end
  end

  it "stops when its caller cancels, and reads it all the next time" do
    with_store do |store|
      pr_flow(store, "/api/me", "https://spa.test/p")
      control = Gori::Store::QueryControl.new
      control.cancel
      expect_raises(Gori::Store::QueryCancelled) { store.page_routes(control) }
      paths(store).should eq(["/p"])
    end
  end

  # `source` sits behind the bodies and the head before them: the plan must take the first from
  # the covering index and never scan the table for either.
  it "never scans the flows table" do
    with_store do |store|
      plan = [] of String
      store.@db.query("EXPLAIN QUERY PLAN SELECT id, request_head FROM flows WHERE id IN (SELECT id FROM flows " \
                      "INDEXED BY idx_flows_list WHERE id > 0 AND id <= 9 AND (source IS NULL OR source IN ('proxy'))) ORDER BY id") do |rs|
        rs.each { 3.times { rs.read }; plan << rs.read(String) }
      end
      plan.join('\n').should contain("USING COVERING INDEX idx_flows_list")
      plan.join('\n').should_not match(/SCAN flows/)
    end
  end
end

private def pr_filter(query : String, scope : Gori::Scope? = nil) : Gori::PageRoutes::Filter
  Gori::PageRoutes.filter(query, scope) || raise "#{query} is not about an address"
end

describe "Store#page_routes under a query" do
  # The pages of one project against the requests of another at the same addresses.
  it "keeps a page exactly where a request for it would match" do
    pages = [
      {"https", "app.test", 443, "/orders"}, {"https", "app.test", 443, "/Orders/12"},
      {"https", "app.test", 8443, "/orders/7/edit"}, {"http", "api.app.test", 80, "/users"},
      {"https", "shop.test", 443, "/%EA%B2%80%EC%83%89"}, {"https", "shop.test", 443, "/a_b/100%25"},
      {"https", "10.0.0.7", 443, "/x"}, {"http", "::1", 3000, "/y"}, {"https", "other.test", 443, "/get/started"},
    ]
    queries = %w[
      host:app.test host:APP -host:app.test host:app.test:8443 host:[::1]:3000 host~^app host~^App
      port:443 port:>443 -port:443 port:=80 scheme:https scheme:http scheme~^https$ -scheme:https
      path:/orders path:orders -path:/orders path~^/orders$ path~^/o path~(?i)^/orders path:/검색 path:_ path:100%
      url:app.test/orders url:8443 url~^https://app url:https://shop.test req.host:shop req.path:/x
      orders app get GET -orders /검색 app.test/orders https://app.test/orders app.test:8443 [::1]:3000
    ] + [
      "path~[", "port:abc host:app",
      "host:app.test path:/orders", "host:shop OR path:/users", "NOT (host:app.test OR port:80)",
      "-(host:app path:orders) scheme:https", %("app.test"), "host:app.test AND -path:7", "",
    ]
    with_store do |asked|
      pages.each { |(scheme, host, port, path)| pr_flow(asked, path, scheme: scheme, host: host, port: port) }
      with_store do |store|
        pages.each do |(scheme, host, port, path)|
          pr_flow(store, "/api/me", Gori::Url.request_url(scheme, host, path, port), scheme: scheme, host: host, port: port)
        end
        store.page_routes[0].size.should eq(pages.size)
        queries.each do |query|
          got = store.page_routes(filter: pr_filter(query))[0].map { |r| {r.scheme, r.host, r.port, r.path} }
          # `GET` alone reads the method, and a page has none.
          want = asked.search(Gori::QL.parse(query == "GET" || query == "get" ? "url:get" : query), 50)
            .map { |f| {f.scheme, f.host, f.port, f.target} }
          got.sort.should eq(want.sort), query
        end
      end
    end
  end

  it "judges more pages than one statement holds, in order" do
    with_store do |store|
      pr_flow(store, "/")
      (1..250).each_slice(50) { |part| store.record_page_routes("https", "spa.test", 443, part.map { |i| "/p/#{i}" }.to_a, "/") }
      store.flush
      all = store.page_routes[0].map(&.path)
      all.size.should eq(250)
      store.page_routes(filter: pr_filter("-path~7$"))[0].map(&.path).should eq(all.reject(&.ends_with?('7')))
    end
  end

  # As the scope lens does: no request carries the fragment, so a rule never sees it.
  it "reads scope: off the document of a hash route" do
    with_store do |store|
      pr_flow(store, "/app")
      store.record_page_routes("https", "spa.test", 443, ["/app#/logout", "/app/users", "/admin/logout"], "/app")
      store.flush
      scope = Gori::Scope.load(store)
      kept = ->(query : String) { store.page_routes(filter: pr_filter(query, scope))[0].map(&.path) }
      kept.call("scope:in").should be_empty # no rules: nothing is in scope, nor out of it
      kept.call("scope:out").should be_empty
      scope.add("include", "host", "spa.test")
      scope.add("exclude", "string", "/logout")
      kept.call("scope:in").should eq(["/app/#/logout", "/app/users"])
      kept.call("scope:out").should eq(["/admin/logout"])
      kept.call("-scope:in path:/admin").should eq(["/admin/logout"])
      kept.call("path:#/logout").should eq(["/app/#/logout"])
    end
  end
end

describe "Gori::PageRoutes.pick" do
  # The bar's text may take rows away and never bring one back.
  it "leaves a host out as it is without the query, for a lens, a test or a read that was cut" do
    with_store do |store|
      pr_flow(store, "/a.png", "https://img.test/gallery", host: "img.test")
      pr_flow(store, "/api/x", "https://done.test/panel", host: "done.test")
      pr_flow(store, "/api/x", host: "done.test", source: Gori::FlowSource::Kind::Repeater)
      pr_flow(store, "/api/x", "https://app.test/users", host: "app.test")
      drawn = ->(query : String, lens : Gori::QL::Filter, untested : Bool, cut : Bool) do
        entries = store.sitemap_origin_entries(Gori::QL.and(Gori::QL.parse(query), lens))
        coverage = Gori::Sitemap::Coverage.load(store) if untested
        coverage.try(&.reject_tested!(entries))
        hosts = Gori::Sitemap.build(entries)
        picked = Gori::PageRoutes.pick(store, pr_filter(query), entries, lens, cut: cut, untested: coverage)
        Gori::PageRoutes.attach!(hosts, picked)
        hosts.map(&.host)
      end
      pages = "path:/gallery OR path:/panel OR path:/users"
      no_images = Gori::QL.parse("-path:.png")
      drawn.call(pages, Gori::QL::EMPTY, false, false).should eq(["app.test", "done.test", "img.test"])
      drawn.call("", no_images, false, false).should eq(["app.test", "done.test"])
      drawn.call(pages, no_images, false, false).should eq(["app.test", "done.test"])
      drawn.call("", Gori::QL::EMPTY, true, false).should eq(["app.test", "img.test"])
      drawn.call(pages, Gori::QL::EMPTY, true, false).should eq(["app.test", "img.test"])
      drawn.call(pages, Gori::QL::EMPTY, false, true).should be_empty
      drawn.call("host:app #{pages}", Gori::QL::EMPTY, false, true).should be_empty
      drawn.call("host:app", Gori::QL::EMPTY, false, true).should eq(["app.test"])
    end
  end
end

describe "Store#captured_paths" do
  it "finds what a request has at the path or below it, in every form of the target" do
    with_store do |store|
      {"/a/b/c", "/q?x=1", "/slash/", "/dash-er", "/dot.js", "/n0/x", "/%EA%B2%80/x"}.each { |target| pr_flow(store, target) }
      pr_flow(store, "/upper/x", host: "SPA.test")
      pr_flow(store, "http://spa.test/abs/x", scheme: "http", port: 80)
      pr_flow(store, "http://spa.test:80/port", scheme: "http", port: 80)
      asked = ->(scheme : String, port : Int32, paths : Array(String)) do
        store.captured_paths(paths.map { |path| {scheme, "spa.test", port, path} }).map(&.[3]).sort!
      end
      asked.call("https", 443, ["/a", "/a/b", "/a/b/c", "/a/b/c/d", "/a/c", "/q", "/slash", "/dash", "/dot", "/n", "/upper", "/%EA%B2%80", "/abs"])
        .should eq(["/%EA%B2%80", "/a", "/a/b", "/a/b/c", "/q", "/slash", "/upper"])
      asked.call("http", 80, ["/abs", "/port", "/a"]).should eq(["/abs", "/port"])
      asked.call("https", 8443, ["/a"]).should be_empty
      many = (1..250).map { |i| "/none/#{i}" } << "/a"
      asked.call("https", 443, many).should eq(["/a"])
    end
  end
end
