require "../../spec_helper"
require "../../support/mcp_harness"

private def seed_note_texts(store, texts : Array(String)) : Nil
  entries = texts.map_with_index { |t, i| {id: i + 1, text: t} }
  store.set_setting("notes.docs", {cur: 0, notes: entries, next_id: texts.size + 1}.to_json)
end

describe "MCP list_notes paging" do
  it "pages by offset/limit with has_more and clips a long first line" do
    with_store do |store|
      seed_note_texts(store, ["x" * 20_000] + (2..5).map { |i| "note #{i}" })
      tools = tools_for(store, allow_actions: false)
      j = mcp_ok_json(tools, "list_notes", %({"limit":2}))
      j["notes"].as_a.map(&.["id"].as_i).should eq([1, 2])
      j["notes"][0]["title"].as_s.size.should eq(Gori::MCP::Tools::NOTE_TITLE_MAX)
      j["total"].as_i.should eq(5)
      j["has_more"].as_bool.should be_true
      j = mcp_ok_json(tools, "list_notes", %({"offset":4}))
      j["notes"].as_a.map(&.["id"].as_i).should eq([5])
      j["has_more"].as_bool.should be_false
    end
  end

  it "holds a reply to the row budget" do
    with_store do |store|
      seed_note_texts(store, (1..500).map { |i| "#{"t" * 150} #{i}\n" + "body\n" * 3 })
      j = mcp_ok_json(tools_for(store, allow_actions: false), "list_notes", %({"limit":500}))
      j["cut_by"].as_s.should eq("bytes")
      j["has_more"].as_bool.should be_true
      j["notes"].as_a.size.should be < 500
    end
  end
end

# The refusal names what a tool takes; a tool that takes nothing said "Accepted: " and stopped.
describe "MCP unknown-argument refusal" do
  it "says (none) for a tool with no arguments" do
    with_store do |store|
      r = tools_for(store, allow_actions: false).call("ql_reference", JSON.parse(%({"limit":5})))
      r.is_error.should be_true
      r.text.should contain("Accepted: (none)")
    end
  end
end

describe "MCP note contracts" do
  it "advertises nonempty bodies and the successful list and read shapes" do
    with_store do |store|
      tools = tools_for(store)
      catalogue = JSON.parse(JSON.build { |j| tools.list(j) }).as_a.to_h { |t| {t["name"].as_s, t} }
      %w[create_note update_note].each do |name|
        catalogue[name].dig("inputSchema", "properties", "text", "minLength").should eq(1)
      end
      catalogue["get_note"].dig("inputSchema", "properties", "preview_bytes", "minimum").should eq(1)
      page = catalogue["list_notes"]["outputSchema"]
      page.dig("properties", "current_id", "type").as_a.should contain("null")
      page.dig("properties", "next_offset", "type").as_a.should contain("null")
      page.dig("properties", "notes", "items", "required").as_a.should contain("text_bytes")
      body = catalogue["get_note"]["outputSchema"]
      body["required"].as_a.should contain("truncated")
      body["required"].as_a.should contain("text_bytes")
    end
  end

  it "reports the argument to fix and leaves existing text alone" do
    with_store do |store|
      seed_note_texts(store, ["기존 메모"])
      tools = tools_for(store)
      [
        {"create_note", %({"text":[]}), "text"},
        {"update_note", %({"id":1,"text":{}}), "text"},
        {"update_note", %({"id":1}), "text"},
        {"update_note", %({"id":1,"text":null}), "text"},
        {"update_note", %({"id":1,"text":""}), "text"},
        {"list_notes", %({"limit":1.1}), "limit"},
        {"list_notes", %({"offset":"bad"}), "offset"},
        {"get_note", %({"id":1,"preview_bytes":0}), "preview_bytes"},
        {"get_note", %({"id":1,"preview_bytes":-1}), "preview_bytes"},
        {"get_note", %({"id":1,"preview_bytes":1.5}), "preview_bytes"},
      ].each do |name, args, field|
        reply = tools.call(name, JSON.parse(args))
        {reply.error_code, reply.field}.should eq({"INVALID_ARGUMENT", field})
        reply.text.should_not contain("delete_note")
      end
      mcp_ok_json(tools, "list_notes", "{}")["total"].should eq(1)
      mcp_ok_json(tools, "get_note", %({"id":1}))["text"].should eq("기존 메모")
    end
  end

  it "counts UTF-8 bytes and returns only complete characters within the requested budget" do
    with_store do |store|
      text = "한🙂\n끝"
      seed_note_texts(store, [text])
      tools = tools_for(store, allow_actions: false)
      row = mcp_ok_json(tools, "list_notes", "{}")["notes"][0]
      row["text_bytes"].should eq(text.bytesize)
      row["text"]?.should be_nil
      {1 => "", 3 => "한", 6 => "한", 7 => "한🙂", 11 => text, Int64::MAX => text}.each do |budget, expected|
        note = mcp_ok_json(tools, "get_note", %({"id":1,"preview_bytes":#{budget}}))
        note["text"].should eq(expected)
        note["text_bytes"].should eq(text.bytesize)
        note["truncated"].should eq(expected != text)
      end
      full = mcp_ok_json(tools, "get_note", %({"id":1}))
      full["truncated"].as_bool.should be_false
      full["text"].should eq(text)
    end
  end
end
