require "../support/store"

private def entry(name : String = "innerHTML", *, kind = Gori::Dom::Kind::Sink, source = "", location = "https://a.test/a.js:1:1",
                  origin = "", message = "", hits = 1_i64)
  Gori::Dom::Entry.new(kind, "https://a.test/p", "https://a.test/p?q=1", name, source, location, "v", 1_i64, "",
    origin, message, hits)
end

describe "Store dom_events" do
  it "merges the same call site and keeps the last message a listener was sent" do
    with_store do |store|
      listener = Gori::Dom::Kind::Listener
      store.record_dom_events("a.test", [entry("none seen", kind: listener, origin: "https://b.test", message: "m", hits: 2_i64)])
      store.record_dom_events("a.test", [entry("none seen", kind: listener, hits: 0_i64)])
      row = store.dom_events(listener).first
      {row.hits, row.origin, row.message}.should eq({2, "https://b.test", "m"})
      store.dom_event(row.id).should eq(row)
      store.dom_event_count(listener).should eq(1)
    end
  end

  it "filters by source and host, newest first" do
    with_store do |store|
      store.record_dom_events("a.test", [entry("innerHTML"), entry("outerHTML", source: "hash")])
      store.record_dom_events("b.test", [entry("script.src", source: "query:u")])
      sink = Gori::Dom::Kind::Sink
      store.dom_events(sink).map(&.name).should eq(["script.src", "outerHTML", "innerHTML"])
      store.dom_events(sink, sourced: true).map(&.name).should eq(["script.src", "outerHTML"])
      store.dom_events(sink, host: "A.test", limit: 1).map(&.name).should eq(["outerHTML"])
      store.dom_event_count(sink, sourced: true, host: "b.test").should eq(1)
    end
  end

  it "moves its fingerprint for each of its writes and for nothing else" do
    with_store do |store|
      seen = [store.dom_events_fingerprint]
      moved = -> do
        seen << store.dom_events_fingerprint
        seen.uniq.size.should eq(seen.size)
      end
      store.record_dom_events("a.test", [entry("a"), entry("b")])
      moved.call
      store.record_dom_events("a.test", [entry("a")])
      moved.call
      store.delete_dom_event(store.dom_events(Gori::Dom::Kind::Sink).first.id)
      moved.call
      store.record_dom_events("a.test", [entry("c")], cap: 1) # one in, one evicted
      moved.call
      store.set_setting("x", "y")
      store.dom_events_fingerprint.should eq(seen.last)
      store.clear_dom_events
      store.record_dom_events("a.test", [entry("c")])
      moved.call
    end
  end

  it "evicts the rows seen longest ago" do
    with_store do |store|
      3.times { |i| store.record_dom_events("a.test", [entry("s#{i}")], cap: 2) }
      sink = Gori::Dom::Kind::Sink
      store.dom_events(sink).map(&.name).should eq(["s2", "s1"])
      store.delete_dom_event(store.dom_events(sink).first.id).should be_true
      store.clear_dom_events.should be_true
      store.dom_events(sink).should be_empty
    end
  end
end
