require "./support/store"
require "../src/gori/js_refs"
require "../src/gori/page_routes"

# Pages a client was on that no captured request fetched, read off `Referer` (`PageRoutes`).
# The store half is spec/store/page_routes_spec.cr.

private alias PR = Gori::PageRoutes

private def head(referer : String, name = "Referer") : Bytes
  "GET /api/me HTTP/1.1\r\nHost: spa.test\r\n#{name}: #{referer}\r\nAccept: */*\r\n\r\n".to_slice
end

describe Gori::PageRoutes do
  describe ".referer" do
    it "answers the value without its query and fragment, whatever the header's case" do
      PR.referer(head("https://spa.test/app/users/42?tab=info")).should eq("https://spa.test/app/users/42")
      PR.referer(head("https://spa.test/app#top", "referer")).should eq("https://spa.test/app")
      PR.referer(head("https://spa.test/app", "REFERER")).should eq("https://spa.test/app")
    end

    it "answers nil without one, and does not read one out of the body" do
      PR.referer("GET / HTTP/1.1\r\nHost: spa.test\r\n\r\nReferer: https://spa.test/x".to_slice).should be_nil
      PR.referer(head("https://spa.test/x", "X-Referer")).should be_nil
      PR.referer(head("")).should be_nil
    end
  end

  describe ".resolve" do
    it "names the page on its own origin, as the Sitemap names the path" do
      PR.resolve("https://spa.test/app/users/42").should eq({"https", "spa.test", 443, "/app/users/42"})
      PR.resolve("http://SPA.test:8080/app/").should eq({"http", "spa.test", 8080, "/app"})
      PR.resolve("https://[::1]:8443/app").should eq({"https", "::1", 8443, "/app"})
    end

    # The captured request for `//dup/a` keeps both slashes, and the page has to meet it.
    it "keeps the path as the client spelled it" do
      PR.resolve("https://spa.test//dup/a").should eq({"https", "spa.test", 443, "//dup/a"})
      PR.resolve("https://spa.test/a%20b/%EC%9D%BC").should eq({"https", "spa.test", 443, "/a%20b/%EC%9D%BC"})
    end

    it "refuses what names no page" do
      # A bare origin is all a cross-origin request carries by default.
      PR.resolve("https://spa.test/").should be_nil
      PR.resolve("https://spa.test").should be_nil
      # A stylesheet is the referrer of its fonts, and a worker script of its requests.
      {"app.css", "worker.js", "w.mjs", "logo.png"}.each { |f| PR.resolve("https://spa.test/assets/#{f}").should be_nil }
      PR.resolve("about:blank").should be_nil
      PR.resolve("/app").should be_nil
      PR.resolve("android-app://com.app/x").should be_nil
      PR.resolve("https://spa.test/a b").should be_nil
      PR.resolve(String.new(Bytes[0x68, 0x74, 0x74, 0x70, 0x3a, 0x2f, 0x2f, 0x68, 0x2f, 0xff])).should be_nil
      PR.resolve("https://spa.test:99999999999/x").should be_nil
    end

    it "keeps a dotted last segment that is no asset" do
      PR.resolve("https://spa.test/u/jane.doe").should eq({"https", "spa.test", 443, "/u/jane.doe"})
    end
  end

  describe ".reported" do
    it "names a path, and a hash route under its document" do
      PR.reported("/app/users").should eq({"/app/users", "/app/users"})
      PR.reported("/app/").should eq({"/app", "/app/"})
      PR.reported("/app#/orders/7").should eq({"/app/#/orders/7", "/app#/orders/7"})
      PR.reported("/#/orders").should eq({"/#/orders", "/#/orders"})
      PR.reported("/app/#!/orders/").should eq({"/app/#!/orders", "/app/#!/orders"})
    end

    # An OAuth answer comes back in the fragment, and a query holds whatever the page puts there.
    it "keeps no query, and no fragment that is not a route" do
      PR.reported("/cb?code=s3cret#access_token=s3cret").should eq({"/cb", "/cb"})
      PR.reported("/app?a=1#/reset?token=s3cret").should eq({"/app/#/reset", "/app#/reset"})
      PR.reported("/app#top").should eq({"/app", "/app"})
      PR.reported("/app#/").should eq({"/app", "/app"})
    end

    # AngularJS and Angular rewrite `#access_token=…` to `#/access_token=…`, and an authorization
    # server appends its answer to a redirect URI that already has a hash route.
    it "keeps no token a hash router took for a route" do
      {"/app#/access_token=s3cret&token_type=bearer", "/app#/id_token=s3cret", "/app#/id_token%3Ds3cret",
       "/app#!/access_token=s3cret"}.each { |address| PR.reported(address).should eq({"/app", "/app"}) }
      {"/app#/cb#access_token=s3cret", "/app#/cb&access_token=s3cret", "/app#/cb;token=s3cret"}.each do |address|
        PR.reported(address).should eq({"/app/#/cb", "/app#/cb"})
      end
      PR.reported("/app#/users;sort=asc/7;tab=a").should eq({"/app/#/users/7", "/app#/users/7"})
      {"/app#/cb%3Faccess_token%3Ds3cret", "/app#/cb&access_token=a/b+c="}.each do |address|
        PR.reported(address).should eq({"/app/#/cb", "/app#/cb"})
      end
    end

    # The rest of the answer went with the `&`, and what is left names a parameter and no page.
    it "takes a parameter without a value for no route" do
      {"/app#/state=", "/app#!/state=", "/app#/state%3D", "/app#/error_description=&access_token=s3cret",
       "/app#/state=/x"}.each { |address| PR.reported(address).should eq({"/app", "/app"}), address }
    end

    it "keeps a route whose punctuation is no parameter" do
      {"/r&d/team", "/a;b/c", "/item/YWJj==", "/item/YWJj%3D%3D/edit", "/list:all"}.each do |route|
        PR.reported("/app##{route}").should eq({"/app/##{route}", "/app##{route}"})
      end
    end

    it "takes a fragment without the slash in front for a route when a path follows a name" do
      {"users/5", "!users/5", "search/kiwi/p7", "src/main.cr", "my_team-1/a:b@c"}.each do |route|
        PR.reported("/app##{route}").should eq({"/app/##{route}", "/app##{route}"})
      end
      PR.reported("/#users/5/?tab=a").should eq({"/#users/5", "/#users/5"})
      PR.reported("/app#cb/done&access_token=a/b").should eq({"/app/#cb/done", "/app#cb/done"})
      # One word is a heading. The others are an answer to a sign-in, a URL and where a map is.
      {"users", "users/", "access_token=ab/cd", "cb;token=ab/cd", "users/token=s3cret", "users/a%3Db", "https://evil.test/x",
       "12.5/37.56/126.97", "@37.5/127", "_x/y", "-/y", "%EA%B0%80/x"}.each do |fragment|
        PR.reported("/app##{fragment}").should eq({"/app", "/app"}), fragment
      end
    end

    it "refuses what no address bar holds" do
      {"", "app", "/", "/#", "/#/", "/?a=1", "https://evil.test/x", "/a b", "/a\r\nX: y", "#/orders",
       String.new(Bytes[0x2f, 0xff])}.each { |address| PR.reported(address).should be_nil }
    end
  end

  it "knows the part of a hash route a request can carry" do
    PR.request_path("/app/#/orders").should eq("/app")
    PR.request_path("/#!/orders").should eq("")
    PR.request_path("/app/users").should eq("/app/users")
    {PR.address("/app/#/u"), PR.address("/#/u"), PR.address("/app/u")}.should eq({"/app#/u", "/#/u", "/app/u"})
    {PR.request_path("/app/#users/5"), PR.address("/app/#users/5"), PR.address("/#users/5")}
      .should eq({"/app", "/app#users/5", "/#users/5"})
    hash = PR::Route.new("https", "spa.test", 8443, "/app/#/orders", nil, "/app", "/app#/orders")
    {hash.url, hash.hash?}.should eq({"https://spa.test:8443/app#/orders", true})
    route("/app").hash?.should be_false
  end

  it "leaves out an address deeper than the tree draws" do
    deep = "/a" * Gori::Sitemap::MAX_DEPTH
    PR.resolve("https://spa.test#{deep}").should be_nil
    PR.reported(deep).should be_nil
    PR.reported("/a").should_not be_nil
  end

  it "reads only the flows a client sent" do
    PR::CLIENT_SOURCES.map(&.token).sort!.should eq(["import", "proxy"])
  end
end

describe "PageRoutes.unseen_note" do
  it "names three applications at most" do
    app = ->(host : String) { Gori::Sitemap::Origin.new("https", host, host == "a.test" ? 8443 : 443) }
    PR.unseen_note([] of Gori::Sitemap::Origin).should be_nil
    PR.unseen_note([app.call("a.test")]).not_nil!.should start_with("no screens are listed for https://a.test:8443: ")
    PR.unseen_note(%w[a.test b.test c.test d.test e.test].map(&app)).not_nil!
      .should contain("https://a.test:8443, https://b.test, https://c.test and 2 more: ")
  end
end

describe "Sitemap.attach_page_routes!" do
  origin = {"https", "spa.test", 443}

  it "marks the page, and counts nothing" do
    hosts = tree("/app", "/api/orders")
    Gori::Sitemap.attach_page_routes!(hosts, [route("/app/users/42", 7_i64)])
    app = hosts[0].child?("app").not_nil!
    users = app.child?("users").not_nil!
    page = users.child?("42").not_nil!
    page.route.try(&.flow_id).should eq(7)
    page.path.should eq("/app/users/42")
    page.methods.should be_empty
    {users.unrequested?, users.on_route?, users.route.try(&.flow_id)}.should eq({true, true, nil})
    {app.unrequested?, app.on_route?}.should eq({false, false})
    Gori::Sitemap.endpoint_count(hosts[0]).should eq(2)
  end

  it "leaves a captured path alone, in any query spelling, and marks a folder that was never fetched" do
    hosts = tree("/search?q=shoes", "/shop/cart")
    Gori::Sitemap.attach_page_routes!(hosts, [route("/search"), route("/shop")])
    hosts[0].children.map(&.label).should eq(["search?q=shoes", "shop"])
    hosts[0].children.map(&.route.try(&.flow_id)).should eq([nil, 1])
    hosts[0].child?("shop").not_nil!.unrequested?.should be_false
  end

  # `/app?v=1` is a leaf of its own, so what the app shows below `/app` needs a folder beside it.
  # A request did reach that path.
  it "does not call the folder of a document fetched with a query unrequested" do
    hosts = tree("/app?v=1")
    Gori::Sitemap.attach_page_routes!(hosts, [route("/app/orders"), route("/new/orders")])
    hosts[0].children.map { |c| {c.label, c.unrequested?} }.should eq([{"app?v=1", false}, {"app", false}, {"new", true}])
    hosts[0].child?("app").not_nil!.child?("orders").not_nil!.unrequested?.should be_true
  end

  it "adds no root: an origin the tree lacks was hidden by a lens" do
    hosts = tree("/app")
    Gori::Sitemap.attach_page_routes!(hosts, [
      PR::Route.new("https", "other.test", 443, "/x", 1_i64),
      PR::Route.new("http", "spa.test", 80, "/x", 1_i64),
    ])
    hosts.size.should eq(1)
    hosts[0].children.map(&.label).should eq(["app"])
  end

  it "under a query, adds the origins it left out and calls no path it left out unrequested" do
    hosts = Gori::Sitemap.build([Gori::Store::SitemapOriginEntry.new("https", "Spa.test", 9443, "GET", "/x")])
    page = ->(scheme : String, port : Int32, path : String) { PR::Route.new(scheme, "spa.test", port, path, 1_i64) }
    Gori::Sitemap.attach_page_routes!(hosts, [
      page.call("http", 80, "/a/b"), page.call("http", 80, "/app/#/orders"), page.call("http", 80, "/app/users/1"),
      page.call("https", 443, "/y"),
    ], [Gori::Sitemap::Origin.new("http", "Spa.test", 80), Gori::Sitemap::Origin.new("http", "Spa.test", 81)],
      Set{ {"http", "spa.test", 80, "/a"}, {"http", "spa.test", 80, "/a/b"}, {"http", "spa.test", 80, "/app"} })
    hosts.map(&.label).should eq(["http://Spa.test", "https://Spa.test:9443"]) # in the tree's order, and none without a page
    root = hosts[0]
    {root.unrequested?, Gori::Sitemap.endpoint_count(root)}.should eq({false, 0})
    grown = {} of String => Bool
    Gori::Sitemap.post_order(root) { |n| grown[n.path] = n.unrequested? }
    grown.reject("").should eq({
      "/a" => false, "/a/b" => false, "/app" => false, "/app/#" => true, "/app/#/orders" => true,
      "/app/users" => true, "/app/users/1" => true,
    })
  end

  it "shares a node with a JavaScript reference to the same path" do
    hosts = tree("/app")
    Gori::Sitemap.attach_page_routes!(hosts, [route("/admin/users")])
    Gori::Sitemap.attach_js_refs!(hosts, [Gori::Store::JsRefNode.new(*origin, "/admin/users", 2),
                                          Gori::Store::JsRefNode.new(*origin, "/admin/keys", 1)]) { false }
    admin = hosts[0].child?("admin").not_nil!
    admin.children.map { |c| {c.label, c.route.try(&.flow_id), c.js_refs, c.on_route?} }
      .should eq([{"users", 1, 2, true}, {"keys", nil, 1, false}])
  end
end

private def route(path : String, id = 1_i64) : PR::Route
  PR::Route.new("https", "spa.test", 443, path, id)
end

private def tree(*targets : String) : Array(Gori::Sitemap::Node)
  Gori::Sitemap.build(targets.map { |t| Gori::Store::SitemapOriginEntry.new("https", "spa.test", 443, "GET", t) }.to_a)
end

describe "Gori::PageRoutes.filter" do
  it "takes a query about an address, and none that asks what only an exchange has" do
    ["", "host:a", "req.host:a -path~^/b", "url:x OR port:80", "scheme:https", "scope:in", "plain words", "GET",
     "a.test:3000", "nosuch:field"].each { |q| PR.filter(q, nil).should_not be_nil, q }
    ["status:200", "host:a status:404", "host:a OR -status:404", "method:GET", "method~^P", "body:x", "size:>1",
     "NOT (host:a AND req.header:x)", "src:proxy", "static:false", "resp.status:200"].each { |q| PR.filter(q, nil).should be_nil, q }
  end

  # `path:/app status:>=foo` lists the requests under /app, and names the other term as ignored.
  it "passes over a term QL drops, as the requests do" do
    filter = PR.filter("path:/app status:>=foo", nil).not_nil!
    filter.ql.should eq(Gori::QL.parse("path:/app"))
    PR.filter("path:/app status:>=foo status:200", nil).should be_nil
  end

  it "names what a page has no answer for" do
    PR.unanswered_note("host:a status:200 -method:GET status:5xx").should start_with(
      "nobody requested these pages, so they have no status or method to match; narrow them with host:")
  end
end
