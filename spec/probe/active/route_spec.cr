require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/probe_sim_origin"

private alias A = Gori::Probe::Active

private def key(store, target : String, body : String, type = "application/json", status = 200) : String
  detail = probe_capture_flow(store, "HTTP/1.1 #{status} X\r\nContent-Type: #{type}\r\n\r\n", target: target,
    status: status, content_type: type, body: body)
  A::Route.key(detail, target.partition('?')[0])
end

describe A::Route do
  it "leaves a path without an id alone" do
    with_store { |store| key(store, "/users/list", %({"a":1})).should eq("/users/list") }
  end

  it "is a few keys for the records of one route" do
    with_store do |store|
      keys = (1..40).map { |i| key(store, "/users/#{i}/orders", %({"id":#{i},"name":"user #{i}"})) }.to_set
      keys.size.should eq(A::Route::SAMPLES)
      keys.each(&.should(start_with("/users/{n}/orders~")))
    end
  end

  # `/lab/1` and `/lab/2` are two exercises.
  it "tells handlers that a number picks apart by what their pages are made of" do
    with_store do |store|
      keys = ->(bodies : Array(String), type : String) {
        (1..12).map { |i| key(store, "/lab/#{i}", bodies[i % bodies.size], type) }.to_set.size
      }
      keys.call([%({"id":1})], "application/json").should be <= 2
      keys.call([%({"id":1}), %({"total":1})], "application/json").should be > 2
      keys.call([%(<ul class="users"><li>1), %(<ul class="users"><li>1<li>2)], "text/html").should be <= 2
      keys.call([%(<ul class="users"><li>1), %(<form class="login"><input>)], "text/html").should be > 2
    end
  end

  it "tells an answer of another status or type apart" do
    with_store do |store|
      page = key(store, "/users/1", "x", "text/plain")
      key(store, "/users/1", "x", "text/plain", status: 404).should_not eq(page)
      key(store, "/users/1", "x", "text/csv").should_not eq(page)
      key(store, "/users/1", "another", "text/plain").should eq(page)
    end
  end

  it "is a few keys for the pages that one template draws, which have a title for a name" do
    with_store do |store|
      keys = ->(names : Array(String), dir : String, body : String -> String, type : String) { names.map { |name| key(store, "#{dir}#{name}", body.call(name), type) }.to_set.size }
      titles = %w[red desk lamp oak table wall clock door].each_cons(3).flat_map { |words| [words.join('-'), words.reverse.join('-')] }.to_a
      page = ->(name : String) { %(<article class="#{name}"><h1>#{name}</h1>) }
      keys.call(titles, "/blog/", page, "text/html").should eq(A::Route::SAMPLES)
      keys.call(%w[Red_Lamp Oak_Table Wall_Clock Door_Mat %22Lamp%22_(film)], "/wiki/", page, "text/html").should be <= A::Route::SAMPLES
      keys.call(titles, "/2026/05/17/", page, "text/html").should eq(A::Route::SAMPLES)
      # Elsewhere a short one may be a handler, and so may a special page of a wiki, and an API has no titles.
      alike = ->(_name : String) { %(<article class="post">) }
      keys.call(%w[sales-by-region sales-by-rep stock-on-hand orders-by-status tax-by-region], "/reports/", alike, "text/html").should eq(5)
      long = (1..40).map { |i| "how-we-made-the-desk-lamp-#{i}" }
      keys.call(long, "/", alike, "text/html").should be <= A::Route::HANDLERS
      keys.call(long, "/", page, "text/html").should eq(A::Route::HANDLERS)
      keys.call(titles, "/blog/", page, "application/json").should eq(titles.size)
      keys.call(%w[Special:Search_all Special:Log_in index.php_x about], "/wiki/", page, "text/html").should eq(4)
    end
  end

  it "takes one with a title and a query for a handler" do
    with_store do |store|
      report = ->(path : String, query : String) { A::Route.key(probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n", target: "#{path}#{query}", content_type: "text/html", body: "<p>"), path) }
      paths = %w[sales-by-team cost-by-team sales-by-region].map { |name| "/reports/2026/05/#{name}" }
      paths.map { |path| report.call(path, "?q=a") }.to_set.size.should eq(3)
      paths.map { |path| report.call(path, "") }.to_set.size.should be <= A::Route::SAMPLES
      # A date further in front says nothing about the name.
      report.call("/reports/2026/05/team/sales-by-region", "").should contain("/sales-by-region~")
    end
  end

  # `POST /products/add-to-cart` and `POST /products/buy-it-now` do two things.
  it "keeps the path of a request that writes" do
    with_store do |store|
      names = %w[add-to-cart buy-it-now add-to-wishlist remove-from-cart notify-when-available]
      names.map do |name|
        A::Route.key(probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n", method: "POST", target: "/products/#{name}",
          content_type: "text/html", body: "<p>Done</p>"), "/products/#{name}")
      end.to_set.size.should eq(names.size)
    end
  end

  it "takes a path that is no UTF-8" do
    with_store do |store|
      {"/wiki/A\xFF_b", "/docs/a\xE9-b-c", "/blog/\xC0\xCC-a-b-c-d"}.each { |path| key(store, path, "<p>a</p>", "text/html").should_not be_empty }
    end
  end

  # `index.php?page=search` and `index.php?page=cart` are two handlers.
  it "tells handlers that a parameter picks apart" do
    with_store do |store|
      handler = ->(query : String, body : String) {
        A::Route.handler(probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n", target: "/?#{query}", content_type: "text/html", body: body), URI::Params.parse(query).to_a)
      }
      page = "<html><p>Shop</p></html>"
      handler.call("page=search&q=lamp", page).should eq(handler.call("q=desk&page=search", page))
      handler.call("page=search&q=lamp", "ok").should be_nil
      %w[search cart profile admin/users faq terms].map { |name| handler.call("page=#{name}", page) }.to_set.size.should be > 3
      (1..50).map { |i| handler.call("page=name#{"x" * i}", page) }.to_set.size.should be <= A::Route::HANDLERS
      # Addresses, as a beacon has them, are not each a handler.
      %w[lamp desk door oak wall].map { |name| handler.call("page=products/#{name}", page) }.to_set.size.should eq(1)
      # No handler: a page of a list, its cursor, a title, a way to show it.
      {"page=2", "q=lamp", "page=", "view=red desk", "page=CAUQ0a91bc77de", "page=my-first-post", "view=grid"}.each { |query| handler.call(query, page).should be_nil, query }
    end
  end

  # Nothing in a redirect says which handler sent it.
  it "keeps the path of a redirect" do
    with_store do |store|
      (1..12).map { |i| key(store, "/lab/#{i}", "", "text/html", status: 302) }.to_set.size.should eq(12)
    end
  end

  # A Repeater tab has no id of its own, and an answer without a body no bytes.
  it "tells two answers without a body apart" do
    skeleton = ->(status : Int32) {
      row = Gori::Store::FlowRow.new(0_i64, 0_i64, "https", "GET", "acme.test", 443, "/users/1", status, 0_i64,
        Gori::Store::FlowState::Complete, nil, nil, "text/html")
      A::Route.skeleton(Gori::Store::FlowDetail.new(row, "HTTP/1.1", "GET /users/1 HTTP/1.1\r\n\r\n".to_slice, nil,
        "HTTP/1.1 #{status} X\r\n\r\n".to_slice, nil))
    }
    skeleton.call(200).should_not eq(skeleton.call(403))
  end

  it "asks a route for as many of its records as it samples, and finds what is there" do
    with_store do |store|
      seen = Set(String).new
      origin = ProbeSimOrigin.new(->(req : String) {
        q = URI::Params.parse(req.lines.first.split(' ')[1].partition('?')[2])["sort"]? || ""
        q.count('\'').odd? ? {"500 Internal Server Error", "", "You have an error in your SQL syntax near '#{q}'"} : {"200 OK", "", "[]"}
      })
      found = (1..12).sum do |i|
        detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n",
          target: "/users/#{i}/orders?sort=name", content_type: "application/json", body: "[]")
        probe_run_only("sqli_error_based", detail, origin, seen: seen).size
      end
      found.should eq(A::Route::SAMPLES)
    end
  end
end
