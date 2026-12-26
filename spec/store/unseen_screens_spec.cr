require "../support/store"

# `Store#unseen_screens`: the applications that read their data from another origin, whose requests
# name no page. Kept up to date from the flows added since the last read.

private CLOCK = [1_700_000_000_000_000_i64]
private APP   = {"https", "app.test", 443}

private def ask(store : Gori::Store, host : String, referer : String? = nil, *, method = "GET", target = "/v1",
                source = Gori::FlowSource::Kind::Proxy) : Int64
  CLOCK[0] += 1000
  ref = referer ? "Referer: #{referer}\r\n" : ""
  store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: CLOCK[0], scheme: "https", host: host, port: 443, method: method, target: target, http_version: "HTTP/1.1",
    head: "#{method} #{target} HTTP/1.1\r\nHost: #{host}\r\n#{ref}\r\n".to_slice, source: source)).tap { store.flush }
end

private def answer(store : Gori::Store, id : Int64, type = "application/json; charset=utf-8", status = 200) : Nil
  store.update_response(Gori::Store::CapturedResponse.new(flow_id: id, status: status,
    head: "HTTP/1.1 #{status} OK\r\nContent-Type: #{type}\r\n\r\n".to_slice, body: "{}".to_slice, content_type: type))
  store.flush
end

private def page(store : Gori::Store, host = "app.test", target = "/") : Nil
  answer(store, ask(store, host, target: target), "text/html")
end

private def calls(store : Gori::Store, n : Int32, referer = "https://app.test/", *, method = "GET", host = "api.test",
                  type = "application/json", status = 200, source = Gori::FlowSource::Kind::Proxy) : Nil
  n.times { answer(store, ask(store, host, referer, method: method, source: source), type, status) }
end

# As the surfaces ask: the pages first.
private def unseen(store : Gori::Store, control : Gori::Store::QueryControl? = nil) : Set({String, String, Int32})
  store.page_routes
  store.unseen_screens(control)
end

describe "Store#unseen_screens" do
  it "names an application whose data comes from another origin" do
    with_store do |store|
      page(store)
      calls(store, 4)
      unseen(store).should be_empty
      calls(store, 1)
      unseen(store).should eq(Set{APP})
      # A site that answers a page for each screen loads a few numbers into every one.
      page(store)
      unseen(store).should be_empty
      calls(store, 5)
      unseen(store).should eq(Set{APP})
    end
  end

  # StackBlitz answers every screen and reads the parts of its editor as JSON from a CDN.
  it "leaves out a site that answers its screens itself, however much it reads" do
    with_store do |store|
      {"/", "/?a=1", "/sign_in", "/sign_in/", "/callback"}.each { |target| page(store, target: target) }
      calls(store, 40)
      unseen(store).should eq(Set{APP})
      page(store, target: "/github/x")
      unseen(store).should be_empty
    end
  end

  it "counts only what a page reads: no telemetry, no asset, no failure and nothing gori sent" do
    with_store do |store|
      page(store)
      calls(store, 9, method: "POST")
      calls(store, 9, type: "image/png")
      calls(store, 9, status: 404)
      calls(store, 9, source: Gori::FlowSource::Kind::Repeater)
      calls(store, 9, "https://app.test/orders")
      calls(store, 9, host: "app.test")
      calls(store, 9, "not a url")
      calls(store, 9, "https://elsewhere.test/") # no page of it was captured
      unseen(store).should be_empty
    end
  end

  it "tells a port, a scheme and the spelling of the host apart as the Sitemap does" do
    with_store do |store|
      page(store, "App.Test")
      calls(store, 5, "https://APP.test")
      unseen(store).should eq(Set{APP})
      calls(store, 5, "http://app.test/")
      calls(store, 5, "https://app.test:8443/")
      unseen(store).should eq(Set{APP})
    end
  end

  it "drops one that has a route, from either source" do
    with_store do |store|
      page(store)
      calls(store, 5)
      unseen(store).should eq(Set{APP})
      store.record_page_routes("https", "app.test", 443, ["/orders"], "/")
      unseen(store).should be_empty
    end
    with_store do |store|
      page(store)
      calls(store, 5)
      ask(store, "app.test", "https://app.test/orders")
      unseen(store).should be_empty
    end
  end

  it "counts an answer that came after it was read, and starts over when a flow goes" do
    with_store do |store|
      late = ask(store, "app.test")
      slow = Array.new(5) { ask(store, "api.test", "https://app.test/") }
      unseen(store).should be_empty
      answer(store, late, "text/html")
      slow.each { |id| answer(store, id) }
      unseen(store).should eq(Set{APP})
      store.delete_flow(late)
      unseen(store).should be_empty
    end
  end

  it "stops when its caller does" do
    with_store do |store|
      control = Gori::Store::QueryControl.new
      control.cancel
      page(store)
      expect_raises(Gori::Store::QueryCancelled) { unseen(store, control) }
      calls(store, 5)
      unseen(store).should eq(Set{APP})
    end
  end
end
