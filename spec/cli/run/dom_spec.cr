require "../../spec_helper"

# `gori run dom`: what a row and an event read as. The store contract is
# `spec/store/dom_events_spec.cr`'s, and the refusals end in `exit`.

private def with_event(kind = Gori::Dom::Kind::Sink, & : Gori::Store, Gori::Store::DomEvent ->) : Nil
  with_store do |store|
    sink = kind.sink?
    store.record_dom_events("app.test", [Gori::Dom::Entry.new(kind, "https://app.test/profile", "https://app.test/profile?a=1#name=x",
      sink ? "innerHTML" : "none seen", sink ? "hash:name" : "", "https://app.test/js/app.js:4:58", "Hi <b>\nx</b>\e[2J", 900_i64,
      "render\thttps://app.test/js/app.js:4:58\n\thttps://app.test/js/app.js:5:1", sink ? "" : "https://cdn.test", sink ? "" : "go", 3_i64)])
    yield store, store.dom_events(kind).first
  end
end

private def flow(store, target : String, method = "GET") : Int64
  store.insert_flow(Gori::Store::CapturedRequest.new(created_at: 1_i64, scheme: "https", host: "app.test", port: 443,
    method: method, target: target, http_version: "HTTP/1.1", head: "#{method} #{target} HTTP/1.1\r\nHost: app.test\r\n\r\n".to_slice,
    body: nil, source: Gori::FlowSource::Kind::Proxy))
end

describe "gori run dom" do
  it "lists a write on one line, with where the value came from" do
    with_event do |_, event|
      line = Gori::CLI::Output.dom_event_text(event)
      line.lines.size.should eq(1)
      line.should_not contain("\e")
      line.split(/\s{2,}/).should eq(["#1", "innerHTML", "hash:name", line[/Hi <b>.*?(?=  )/], "app.js:4:58", "https://app.test/profile", "×3"])
    end
  end

  it "lists a listener with the last sender" do
    with_event(Gori::Dom::Kind::Listener) do |_, event|
      Gori::CLI::Output.dom_event_text(event).should match(/none seen +https:\/\/cdn\.test +go +app\.js:4:58/)
    end
  end

  it "shows the stack, and the flows of the page and of the script" do
    with_event do |store, event|
      store.dom_event_flows(event).should eq({nil, nil})
      flow(store, "/js/app.js", "HEAD")
      page, script = flow(store, "/profile?a=1"), flow(store, "/js/app.js")
      store.dom_event_flows(event).should eq({page, script})
      text = Gori::CLI::Output.dom_event_detail_text(event, page, script)
      text.should contain("flow ##{page} (gori run show #{page})")
      text.should contain("render  https://app.test/js/app.js:4:58\n          (anonymous)  https://app.test/js/app.js:5:1")
      text.should contain("value (16 of 900 characters, around the match)\nHi <b>\n")
      text.should_not contain("\e")
    end
  end

  it "gives JSON the fields of the event's kind" do
    with_event do |_, event|
      json = JSON.parse(JSON.build { |j| j.object { Gori::MCP::Serialize.dom_event_detail(j, event, 7_i64, nil) } })
      {json["sink"], json["from"], json["page_flow_id"], json["stack"][0]["line"]}.should eq({"innerHTML", "hash:name", 7, 4})
      json.as_h.has_key?("origin_check").should be_false
    end
    with_event(Gori::Dom::Kind::Listener) do |_, event|
      json = JSON.parse(JSON.build { |j| j.object { Gori::MCP::Serialize.dom_event(j, event) } })
      {json["origin_check"], json["last_origin"]}.should eq({"none seen", "https://cdn.test"})
      json.as_h.has_key?("sink").should be_false
    end
  end
end
