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
