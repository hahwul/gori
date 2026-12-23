require "../spec_helper"
require "../support/mcp_harness"

private def seed(store, name, *, kind = Gori::Dom::Kind::Sink, source = "", value = "v", host = "a.test") : Nil
  store.record_dom_events(host, [Gori::Dom::Entry.new(kind, "https://#{host}/p", "https://#{host}/p", name, source,
    "https://#{host}/a.js:1:2", value, value.size.to_i64, "at f (https://#{host}/a.js:1:2)", "", "", 1_i64)])
end

describe "MCP list_dom_events" do
  it "pages the matched writes and counts what it left out" do
    with_store do |store|
      3.times { |i| seed(store, "s#{i}", source: "hash:k") }
      seed(store, "plain")
      tools = tools_for(store, false)
      out = mcp_ok_json(tools, "list_dom_events", %({"limit":2}))
      out["events"].as_a.map(&.["sink"].as_s).should eq(["s2", "s1"])
      {out["total"], out["next_offset"], out["unmatched_hidden"]}.should eq({3, 2, 1})
      mcp_ok_json(tools, "list_dom_events", %({"limit":2,"offset":2}))["events"].as_a.size.should eq(1)
      mcp_ok_json(tools, "list_dom_events", %({"include_unmatched":true}))["total"].should eq(4)
    end
  end

  it "reads one event with its stack, and refuses an unknown id or kind" do
    with_store do |store|
      seed(store, "none seen", kind: Gori::Dom::Kind::Listener)
      tools = tools_for(store, false)
      id = mcp_ok_json(tools, "list_dom_events", %({"kind":"listener"}))["events"][0]["id"].as_i64
      one = mcp_ok_json(tools, "list_dom_events", %({"id":#{id}}))
      {one["origin_check"], one["stack"][0]["function"], one["page_flow_id"].raw}.should eq({"none seen", "f", nil})
      tools.call("list_dom_events", JSON.parse(%({"id":999}))).error_code.should eq("NOT_FOUND")
      tools.call("list_dom_events", JSON.parse(%({"kind":"eval"}))).error_code.should eq("INVALID_ARGUMENT")
    end
  end

  it "redacts a value by the name the page matched it under, and the URL's fragment" do
    with_store do |store|
      before = Gori::Redact.salt
      Gori::Redact.salt = "spec-salt"
      Gori::Redact::Policy.write_project_scope(store, Gori::Redact::Policy::ProjectScope.new(default: true))
      url = "https://a.test/p?a=1#access_token=SECRET1"
      store.record_dom_events("a.test", [Gori::Dom::Entry.new(Gori::Dom::Kind::Sink, "https://a.test/p", url, "innerHTML",
        "hash:access_token", "https://a.test/a.js:1:2", "Hi SECRET1", 10_i64, "", "", "", 1_i64)])
      tools = tools_for(store, false)
      row = mcp_ok_json(tools, "list_dom_events", "{}")["events"][0]
      row["page_url"].as_s.should start_with("https://a.test/p?a=1#access_token=")
      row.to_json.should_not contain("SECRET1")
      mcp_ok_json(tools, "list_dom_events", %({"include_sensitive":true}))["events"][0]["value"].should eq("Hi SECRET1")
    ensure
      Gori::Redact.salt = before if before
    end
  end

  it "says who turns the hooks on when nothing was recorded" do
    with_store do |store|
      mcp_ok_json(tools_for(store, false), "list_dom_events", "{}")["note"].as_s.should contain("no tool turns them on")
    end
  end
end
