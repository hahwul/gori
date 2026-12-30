require "../../spec_helper"
require "../../support/mcp_harness"

private def seed_note_texts(store, texts : Array(String)) : Nil
  entries = texts.map_with_index { |t, i| {id: i + 1, text: t} }
  store.set_setting("notes.docs", {cur: 0, notes: entries, next_id: texts.size + 1}.to_json)
end

describe "MCP list_notes paging" do
  it "keeps a filtered page bounded and counts hits beyond its last row" do
    with_store do |store|
      entries = Array.new(256) do |i|
        text = i.even? ? "# Other\nneedle" : "# needle\nother"
        Gori::Notes::NoteEntry.new(i + 1_i64, text)
      end
      store.set_setting("notes.docs", Gori::Notes.serialize(1, entries, 257_i64)).should be_true
      tools = tools_for(store, allow_actions: false)
      args = {query: "needle", body_only: true, offset: 120, limit: 3, fields: ["id"]}
      page = mcp_ok_json(tools, "list_notes", args.to_json)
      page["total"].should eq(128)
      page["notes"].as_a.map(&.["id"].as_i).should eq([241, 243, 245])
      page["next_offset"].should eq(123)
      stored = mcp_ok_json(tools, "list_notes", args.merge({sort: "stored"}).to_json)
      stored.should eq(page)
      tail = mcp_ok_json(tools, "list_notes", args.merge({offset: Int32::MAX}).to_json)
      tail["total"].should eq(128)
      tail["returned"].should eq(0)
      tail["has_more"].as_bool.should be_false
    end
  end

  it "breaks size ties by ID without reordering the read-only snapshot" do
    with_store do |store|
      entries = ["a", "한", "b", "aaaa", "abc"].map_with_index { |s, i| Gori::Notes::NoteEntry.new(i + 1_i64, s) }
      store.set_setting("notes.docs", Gori::Notes.serialize(0, entries, 6_i64)).should be_true
      tools = tools_for(store, allow_actions: false)
      original = mcp_ok_json(tools, "list_notes", "{}")
      desc = mcp_ok_json(tools, "list_notes", %({"sort":"text_bytes_desc"}))
      desc["notes"].as_a.map(&.["id"].as_i).should eq([4, 2, 5, 1, 3])
      asc = mcp_ok_json(tools, "list_notes", %({"sort":"text_bytes_asc","query":"a"}))
      asc["notes"].as_a.map(&.["id"].as_i).should eq([1, 5, 4])
      mcp_ok_json(tools, "list_notes", "{}").should eq(original)
    end
  end

  it "counts scrubbed title characters across a multibyte probe boundary" do
    with_store do |store|
      first = "한"*199
      seed_note_texts(store, [first + "🎯", first + "🎯x"*600, "a" * 199 + "\t" * 604 + "\u0080" * 5, "a" * 199 + "\t" * 605 + "b"])
      tools = tools_for(store, allow_actions: false)
      notes = mcp_ok_json(tools, "list_notes", "{}")["notes"].as_a
      notes.map(&.["title_truncated"].as_bool).should eq([false, true, false, true])
      notes[1]["title"].should eq(first + "🎯")
      notes[3]["title"].should eq("a" * 199 + " ")
      flags = mcp_ok_json(tools, "list_notes", %({"fields":["title_truncated"]}))["notes"].as_a
      flags.map(&.["title_truncated"]).should eq(notes.map(&.["title_truncated"]))
      flags.first["title"]?.should be_nil
    end
  end

  it "matches short literal bytes, longer repeated terms and Unicode at the end of a note" do
    with_store do |store|
      texts = ["# Heading\r\n" + "a"*80 + "끝", "ab"*600 + "!", "🐢\0서울"]
      seed_note_texts(store, texts)
      tools = tools_for(store, allow_actions: false)
      ["!", "b!", "a"*32, "a"*33, "a"*31 + "끝", "🐢", "서울", "\0서", "ababa!", "끝a"].each do |q|
        data = mcp_ok_json(tools, "list_notes", {query: q, fields: ["id"]}.to_json)
        expected = texts.map_with_index { |s, i| i + 1 if s.includes?(q) }.compact
        data["notes"].as_a.map(&.["id"].as_i).should eq(expected)
      end
    end
  end

  it "searches, sorts and counts the same UTF-8 text as get_note after a peer edit" do
    with_store do |store|
      reader = tools_for(store, allow_actions: false)
      seed_note_texts(store, ["Title\nshort", "Title\n회의"])
      args = {sort: "text_bytes_desc", query: "회의", body_only: true}.to_json
      first = mcp_ok_json(reader, "list_notes", args)
      first["notes"].as_a.map(&.["id"].as_i).should eq([2])

      # The invalid byte beyond a NUL expands to a three-byte replacement.
      raw = "Title\n회의\0" + String.new(Bytes[0x80])
      seed_note_texts(store, [raw, "Title\n회의123", "# 회의\nbody"])
      page = mcp_ok_json(reader, "list_notes", args)
      page["revision"].should_not eq(first["revision"])
      page["notes"].as_a.map(&.["id"].as_i).should eq([1, 2])
      page["notes"][0]["text_bytes"].should eq(raw.scrub.bytesize)
      note = mcp_ok_json(reader, "get_note", %({"id":1}))
      note["text"].as_s.should eq(raw.scrub)
      note["text_bytes"].should eq(page["notes"][0]["text_bytes"])
      mcp_ok_json(reader, "list_notes", {query: "\u{FFFD}"}.to_json)["total"].should eq(1)
    end
  end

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

  it "guards a read-only continuation even when an edit moves rows without changing the total" do
    with_store do |store|
      seed_note_texts(store, ["aaa", "bb", "c"])
      reader = tools_for(store, allow_actions: false)
      args = {limit: 1, sort: "text_bytes_desc"}
      first = mcp_ok_json(reader, "list_notes", args.to_json)
      next_page = args.merge({offset: first["next_offset"], if_revision: first["revision"]})
      second = mcp_ok_json(reader, "list_notes", next_page.to_json)
      second["notes"][0]["id"].should eq(2)
      second["revision"].should eq(first["revision"])

      mcp_ok_json(tools_for(store), "update_note", %({"id":3,"text":"cccc"}))
      stale = reader.call("list_notes", JSON.parse(next_page.to_json))
      {stale.error_code, stale.field}.should eq({"REVISION_CONFLICT", "if_revision"})
      stale.text.should contain("offset 0")
      restarted = mcp_ok_json(reader, "list_notes", %({"sort":"text_bytes_desc"}))
      restarted["notes"].as_a.map(&.["id"].as_i).should eq([3, 1, 2])
      restarted["revision"].should_not eq(first["revision"])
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
      inputs = catalogue["get_note"].dig("inputSchema", "properties")
      inputs.dig("preview_bytes", "minimum").should eq(1)
      inputs.dig("preview_lines", "minimum").should eq(1)
      inputs.dig("preview_from", "enum").as_a.map(&.as_s).should eq(%w[start end])
      catalogue["get_note"].dig("outputSchema", "properties", "byte_limited", "type").should eq("boolean")
      page = catalogue["list_notes"]["outputSchema"]
      page.dig("properties", "current_id", "type").as_a.should contain("null")
      page.dig("properties", "next_offset", "type").as_a.should contain("null")
      row = page.dig("properties", "notes", "items")
      row["required"].as_a.map(&.as_s).should eq(["id"])
      row.dig("properties", "text_bytes", "type").should eq("integer")
      row.dig("properties", "title_truncated", "type").should eq("boolean")
      body = catalogue["get_note"]["outputSchema"]
      body["required"].as_a.should contain("truncated")
      body["required"].as_a.should contain("text_bytes")
    end
  end

  it "declares the same blank queries and revision length it enforces" do
    with_store do |store|
      tools = tools_for(store)
      catalogue = JSON.parse(JSON.build { |j| tools.list(j) }).as_a.to_h { |t| {t["name"].as_s, t} }
      pattern = Regex.new(catalogue["list_notes"].dig("inputSchema", "properties", "query", "pattern").as_s)
      ["", " \t\r\n", "\u00A0", "\u1680", "\u2002", "\u2028", "\u2029", "\u202F", "\u205F", "\u3000",
       "\u0085", "\uFEFF", " 반품 ", "\nabc\t"].each do |query|
        result = tools.call("list_notes", JSON.parse({query: query}.to_json))
        query.matches?(pattern).should eq(!query.blank?)
        result.is_error.should eq(query.blank?)
      end

      %w[list_notes get_note create_note update_note append_note delete_note].each do |name|
        catalogue[name].dig("inputSchema", "properties", "if_revision", "maxLength").should eq(64)
      end
      args = {text: "line", if_revision: "a" * 64 + "\n"}
      result = tools.call("create_note", JSON.parse(args.to_json))
      {result.error_code, result.field}.should eq({"INVALID_ARGUMENT", "if_revision"})
      Gori::Notes.load(store).notes.should be_empty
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
        {"list_notes", %({"if_revision":null}), "if_revision"},
        {"list_notes", %({"if_revision":"bad"}), "if_revision"},
        {"list_notes", %({"limit":1.1}), "limit"},
        {"list_notes", %({"offset":"bad"}), "offset"},
        {"get_note", %({"id":1,"preview_bytes":0}), "preview_bytes"},
        {"get_note", %({"id":1,"preview_bytes":-1}), "preview_bytes"},
        {"get_note", %({"id":1,"preview_bytes":1.5}), "preview_bytes"},
        {"get_note", %({"id":1,"preview_lines":0}), "preview_lines"},
        {"get_note", %({"id":1,"preview_lines":-1}), "preview_lines"},
        {"get_note", %({"id":1,"preview_lines":1.5}), "preview_lines"},
        {"get_note", %({"id":1,"preview_lines":null}), "preview_lines"},
        {"get_note", %({"id":1,"preview_from":"end"}), "preview_from"},
        {"get_note", %({"id":1,"preview_from":"middle","preview_lines":1}), "preview_from"},
        {"get_note", %({"id":1,"preview_from":null,"preview_bytes":1}), "preview_from"},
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
      mcp_ok_json(tools, "get_note", %({"id":1,"preview_bytes":null})).should eq(full)
    end
  end
end

describe "MCP note previews" do
  it "counts headings and empty lines, keeping LF, CRLF and CR with the preceding line" do
    with_store do |store|
      reader = tools_for(store, allow_actions: false)
      ["\n", "\r\n", "\r"].each do |eol|
        text = "# 제목#{eol}둘#{eol}#{eol}끝#{eol}"
        seed_note_texts(store, [text])
        args = {id: "current", preview_lines: 2, include_title: false}
        head = mcp_ok_json(reader, "get_note", args.to_json)
        head["text"].should eq("# 제목#{eol}둘#{eol}")
        head["title"]?.should be_nil
        head["byte_limited"].as_bool.should be_false
        tail = mcp_ok_json(reader, "get_note", args.merge({preview_from: "end", if_revision: head["revision"]}).to_json)
        tail["text"].should eq("#{eol}끝#{eol}")
        tail["text_bytes"].should eq(text.bytesize)
        tail["truncated"].as_bool.should be_true
        tail["current"].as_bool.should be_true
        tail["revision"].should eq(head["revision"])
      end
    end
  end

  it "clips a UTF-8 suffix without splitting a character or changing the title" do
    with_store do |store|
      text = "# 제목\n한🙂끝"
      seed_note_texts(store, [text])
      reader = tools_for(store)
      {1 => "", 3 => "끝", 6 => "끝", 7 => "🙂끝", 10 => "한🙂끝", Int64::MAX => text}.each do |budget, expected|
        args = {id: 1, preview_bytes: budget, preview_from: "end"}
        note = mcp_ok_json(reader, "get_note", args.to_json)
        note["text"].should eq(expected)
        note["title"].should eq("제목")
        note["truncated"].should eq(expected != text)
        note["byte_limited"]?.should be_nil
      end
    end
  end

  it "distinguishes a byte cap from a complete line at exactly the cap" do
    with_store do |store|
      seed_note_texts(store, ["a\r\n한글", "x" * 5000, ""])
      reader = tools_for(store)
      args = {id: 1, preview_lines: 1, preview_bytes: 3}
      first = mcp_ok_json(reader, "get_note", args.merge({preview_from: "start"}).to_json)
      first["text"].should eq("a\r\n")
      first["byte_limited"].as_bool.should be_false
      last = mcp_ok_json(reader, "get_note", args.merge({preview_from: "end"}).to_json)
      last["text"].should eq("글")
      last["byte_limited"].as_bool.should be_true
      last["truncated"].as_bool.should be_true
      capped = mcp_ok_json(reader, "get_note", %({"id":2,"preview_lines":1}))
      capped["text"].as_s.bytesize.should eq(4096)
      capped["byte_limited"].as_bool.should be_true
      [2, 3].each do |id|
        full = mcp_ok_json(reader, "get_note", {id: id}.to_json)
        full["byte_limited"]?.should be_nil
        wide = {id: id, preview_lines: Int64::MAX, preview_bytes: Int64::MAX, preview_from: "end"}
        note = mcp_ok_json(reader, "get_note", wide.to_json)
        note["text"].should eq(full["text"])
        note["truncated"].as_bool.should be_false
        note["byte_limited"].as_bool.should be_false
      end
    end
  end
end

describe "MCP note revisions" do
  it "keeps the revision across equivalent encodings and invalidates it on a peer edit" do
    with_store do |store|
      reader = tools_for(store, allow_actions: false)
      raw = Gori::Notes.serialize(0, [Gori::Notes::NoteEntry.new(4_i64, "A\n가")], 6_i64)
      store.set_setting("notes.docs", raw)
      revision = mcp_ok_json(reader, "list_notes", "{}")["revision"]
      guard = {id: 4, if_revision: revision}.to_json
      store.set_setting("notes.docs", raw.sub("A", %q(\u0041)))
      mcp_ok_json(reader, "get_note", guard)["text"].should eq("A\n가")
      store.set_setting("notes.docs", raw.sub("A", "B"))
      reader.call("get_note", JSON.parse(guard)).error_code.should eq("REVISION_CONFLICT")
    end
  end

  it "checks selection, next ID and deletions even after repeated reads" do
    with_store do |store|
      reader = tools_for(store, allow_actions: false)
      notes = [{id: 1, text: "one"}, {id: 2, text: "two"}]
      doc = {cur: 0, notes: notes, next_id: 3}
      store.set_setting("notes.docs", doc.to_json)
      original = mcp_ok_json(reader, "list_notes", "{}")["revision"]
      entries = reader.@note_snapshot.not_nil!.doc.notes
      current = {id: "current", if_revision: original}
      mcp_ok_json(reader, "get_note", current.to_json)["text"].should eq("one")

      reader.@note_snapshot.not_nil!.doc.notes.same?(entries).should be_true
      selected = doc.merge({cur: 1})
      store.set_setting("notes.docs", selected.to_json)
      reader.call("get_note", JSON.parse(current.to_json)).error_code.should eq("REVISION_CONFLICT")
      second = mcp_ok_json(reader, "get_note", %({"id":"current"}))
      second["text"].should eq("two")

      store.set_setting("notes.docs", selected.merge({next_id: 4}).to_json)
      guard = JSON.parse({if_revision: second["revision"]}.to_json)
      reader.call("list_notes", guard).error_code.should eq("REVISION_CONFLICT")
      seed_note_texts(store, ["one"])
      reader.call("get_note", JSON.parse(%({"id":2}))).error_code.should eq("NOT_FOUND")
    end
  end

  it "rechecks legacy text when an unchanged invalid documents row falls back to it" do
    with_store do |store|
      reader = tools_for(store, allow_actions: false)
      seed_note_texts(store, ["modern"])
      mcp_ok_json(reader, "get_note", %({"id":1}))["text"].should eq("modern")
      store.set_setting("notes.docs", "[]")
      store.set_setting("notes", "old")
      old = mcp_ok_json(reader, "get_note", %({"id":1}))
      old["text"].should eq("old")
      reader.@note_snapshot.should be_nil
      store.set_setting("notes", "new")
      guard = JSON.parse({id: 1, if_revision: old["revision"]}.to_json)
      reader.call("get_note", guard).error_code.should eq("REVISION_CONFLICT")
      mcp_ok_json(reader, "get_note", %({"id":1}))["text"].should eq("new")
    end
  end

  it "rejects stale writes and appends to the latest body without overwriting a peer" do
    with_store do |store|
      seed_note_texts(store, ["first\n", "other"])
      tools = tools_for(store)
      revision = mcp_ok_json(tools, "list_notes", "{}")["revision"].as_s
      preview = mcp_ok_json(tools, "get_note", %({"id":1,"preview_bytes":1}))
      preview["revision"].should eq(revision)
      mcp_ok_json(tools, "append_note", {id: 1, text: "peer", if_revision: revision}.to_json)

      %w[create_note update_note append_note delete_note].each do |name|
        args = {"if_revision" => JSON::Any.new(revision)}
        args["id"] = JSON::Any.new(1_i64) unless name == "create_note"
        args["text"] = JSON::Any.new("stale") unless name == "delete_note"
        result = tools.call(name, JSON::Any.new(args))
        {result.error_code, result.field}.should eq({"REVISION_CONFLICT", "if_revision"})
        result.retryable.should be_false
        result.text.should contain("Do not resend")
        result.text.should contain("new revision")
      end
      mcp_ok_json(tools, "append_note", %({"id":1,"text":"mine"}))
      after = mcp_ok_json(tools, "get_note", %({"id":1}))
      after["text"].should eq("first\npeer\nmine")
      after["revision"].should_not eq(revision)
      mcp_ok_json(tools, "update_note", {id: 1, text: "merged", if_revision: after["revision"]}.to_json)
      Gori::Notes.load(store).texts.should eq(["merged", "other"])
    end
  end

  it "guards ID and current reads before returning a preview, text or a missing ID" do
    with_store do |store|
      seed_note_texts(store, ["original"])
      reader = tools_for(store, allow_actions: false)
      page = mcp_ok_json(reader, "list_notes", "{}")
      args = {id: page["notes"][0]["id"], if_revision: page["revision"]}
      preview = mcp_ok_json(reader, "get_note", args.merge({preview_bytes: 3}).to_json)
      preview["text"].should eq("ori")
      preview["revision"].should eq(page["revision"])
      current = {id: "current", if_revision: preview["revision"]}
      mcp_ok_json(reader, "get_note", current.to_json)["text"].should eq("original")

      mcp_ok_json(tools_for(store), "update_note", %({"id":1,"text":"other content"}))
      [args.to_json, current.merge({preview_bytes: 5}).to_json, current.merge({preview_lines: 1, preview_from: "end"}).to_json, args.merge({id: 99}).to_json].each do |request|
        result = reader.call("get_note", JSON.parse(request))
        {result.error_code, result.field}.should eq({"REVISION_CONFLICT", "if_revision"})
        result.text.should contain("project")
        result.text.should_not contain("other")
      end
      mcp_ok_json(reader, "get_note", %({"id":1}))["text"].should eq("other content")
      latest = mcp_ok_json(reader, "list_notes", "{}")
      fresh = args.merge({if_revision: latest["revision"]})
      mcp_ok_json(reader, "get_note", fresh.to_json)["text"].should eq("other content")
      reader.call("get_note", JSON.parse(fresh.merge({id: 99}).to_json)).error_code.should eq("NOT_FOUND")
    end
  end

  it "binds the revision to the project even if the documents match" do
    with_store do |store|
      seed_note_texts(store, ["same"])
      a = Gori::MCP::Tools.new(store, true, false, project_id: "11111111")
      b = Gori::MCP::Tools.new(store, true, false, project_id: "22222222")
      revision = mcp_ok_json(a, "get_note", %({"id":1}))["revision"]
      b.call("get_note", JSON.parse({id: 1, if_revision: revision}.to_json)).error_code.should eq("REVISION_CONFLICT")
      b.call("delete_note", JSON.parse({id: 1, if_revision: revision}.to_json)).error_code.should eq("REVISION_CONFLICT")
      Gori::Notes.load(store).texts.should eq(["same"])
    end
  end

  it "never silently drops a malformed guard or runs an append under read-only" do
    with_store do |store|
      seed_note_texts(store, ["original"])
      tools = tools_for(store)
      ["null", "123", "false", "[]", "{}", %("bad")].each do |bad|
        args = JSON.parse(%({"id":1,"text":"new","if_revision":#{bad}}))
        result = tools.call("append_note", args)
        {result.error_code, result.field}.should eq({"INVALID_ARGUMENT", "if_revision"})
        read = tools.call("get_note", JSON.parse(%({"id":1,"if_revision":#{bad}})))
        {read.error_code, read.field}.should eq({"INVALID_ARGUMENT", "if_revision"})
      end
      tools.call("append_note", JSON.parse(%({"id":1,"text":""}))).field.should eq("text")
      tools.call("append_note", JSON.parse(%({"id":3,"text":"x"}))).error_code.should eq("NOT_FOUND")
      ro = tools_for(store, allow_actions: false)
      ro.serves?("append_note").should be_false
      ro.call("append_note", JSON.parse(%({"id":1,"text":"x"}))).error_code.should eq("TOOL_DISABLED")
      Gori::Notes.load(store).texts.should eq(["original"])
    end
  end
end

describe "MCP note search and compact reads" do
  it "searches literal full text before paging and keeps the open id and whole-set revision" do
    with_store do |store|
      seed_note_texts(store, ["open", "# 반품.*", "반품만", "Other\n반품.* 확인", "Abc"])
      tools = tools_for(store, allow_actions: false)
      before = mcp_ok_json(tools, "list_notes", "{}")
      first = mcp_ok_json(tools, "list_notes", %({"query":"반품.*","limit":1,"fields":["text_bytes"]}))
      first["total"].should eq(2)
      first["current_id"].should eq(1)
      first["revision"].should eq(before["revision"])
      first["notes"].should eq(JSON.parse([{id: 2, text_bytes: "# 반품.*".bytesize}].to_json))
      first["next_offset"].should eq(1)
      last = mcp_ok_json(tools, "list_notes", %({"query":"반품.*","offset":1,"fields":["id","title"]}))
      last["notes"].should eq(JSON.parse(%([{"id":4,"title":"Other"}])))
      last["has_more"].as_bool.should be_false
      empty = mcp_ok_json(tools, "list_notes", %({"query":"abc"}))
      empty["total"].should eq(0)
      empty["notes"].as_a.should be_empty
      empty["current_id"].should eq(1)
    end
  end

  it "distinguishes clipped titles from body previews and can omit both title fields" do
    with_store do |store|
      seed_note_texts(store, ["가" * 200, "나" * 201])
      tools = tools_for(store, allow_actions: false)
      rows = mcp_ok_json(tools, "list_notes", "{}")["notes"]
      rows[0]["title_truncated"].as_bool.should be_false
      rows[1]["title_truncated"].as_bool.should be_true
      full = mcp_ok_json(tools, "get_note", %({"id":2}))
      full["title"].should eq("나" * 200)
      full["title_truncated"].as_bool.should be_true
      full["truncated"].as_bool.should be_false
      preview = mcp_ok_json(tools, "get_note", %({"id":2,"preview_bytes":1,"include_title":false}))
      preview["text"].should eq("")
      preview["text_bytes"].should eq(603)
      preview["truncated"].as_bool.should be_true
      preview["title"]?.should be_nil
      preview["title_truncated"]?.should be_nil
    end
  end

  it "orders matching notes by UTF-8 bytes before paging with stable ties and an unchanged revision" do
    with_store do |store|
      seed_note_texts(store, ["#abc", "longest overall", "#가나", "#123456"])
      tools = tools_for(store, allow_actions: false)
      base = mcp_ok_json(tools, "list_notes", "{}")
      args = %({"query":"#","fields":["text_bytes"],"sort":"text_bytes_desc","limit":1})
      first = mcp_ok_json(tools, "list_notes", args)
      first["notes"].should eq(JSON.parse(%([{"id":3,"text_bytes":7}])))
      first["current_id"].should eq(1)
      first["revision"].should eq(base["revision"])
      second = mcp_ok_json(tools, "list_notes", %({"query":"#","sort":"text_bytes_desc","offset":1}))
      second["notes"].as_a.map(&.["id"].as_i).should eq([4, 1])
      asc = mcp_ok_json(tools, "list_notes", %({"sort":"text_bytes_asc"}))
      asc["notes"].as_a.map(&.["id"].as_i).should eq([1, 3, 4, 2])
      mcp_ok_json(tools, "list_notes", %({"sort":"stored"})).should eq(base)
    end
  end

  it "names the invalid option instead of silently broadening a read" do
    with_store do |store|
      tools = tools_for(store, allow_actions: false)
      {"fields"        => ["null", "1", "[]", %(["text"]), %(["id",null]), %(["id","id"])],
       "sort"          => ["null", "false", %("unknown")],
       "query"         => ["null", "true", %("  "), "[]"],
       "include_title" => ["null", "0", %("false")]}.each do |key, values|
        values.each do |bad|
          name = key == "include_title" ? "get_note" : "list_notes"
          args = {key => JSON.parse(bad)}
          args["id"] = JSON::Any.new(1_i64) if name == "get_note"
          res = tools.call(name, JSON::Any.new(args))
          {res.error_code, res.field}.should eq({"INVALID_ARGUMENT", key})
        end
      end
    end
  end
end

describe "MCP current note and body search" do
  it "reads the open note in one snapshot and still requires numeric IDs for writes" do
    with_store do |store|
      tools = tools_for(store)
      current = JSON.parse(%({"id":"current"}))
      tools.call("get_note", current).error_code.should eq("NOT_FOUND")
      tools.call("get_note", JSON.parse("{}")).field.should eq("id")
      seed_note_texts(store, ["first", "second"])
      id = mcp_ok_json(tools, "create_note", %({"text":"가나다"}))["id"]
      open = mcp_ok_json(tools, "get_note", %({"id":"current","preview_bytes":4}))
      open["id"].should eq(id)
      open["text"].should eq("가")
      open["current"].as_bool.should be_true
      open["revision"].should eq(mcp_ok_json(tools, "get_note", {id: id}.to_json)["revision"])
      tools.call("delete_note", current).field.should eq("id")
      Gori::Notes.load(store).texts.should eq(["first", "second", "가나다"])
    end
  end

  it "names both supported selectors on a bad read without suggesting current for writes" do
    with_store do |store|
      tools = tools_for(store)
      ["{}", %({"id":"Current"}), %({"id":"current "}), %({"id":false})].each do |args|
        result = tools.call("get_note", JSON.parse(args))
        {result.error_code, result.field}.should eq({"INVALID_ARGUMENT", "id"})
        result.text.should contain("integer or 'current'")
      end
      tools.call("delete_note", JSON.parse(%({"id":"current"}))).text.should_not contain("current")
    end
  end

  it "keeps CR-delimited bodies searchable and skips BOM-prefixed headings" do
    with_store do |store|
      texts = ["# 일정\r반품 접수", "\uFEFF# 반품\n일정"]
      seed_note_texts(store, texts)
      tools = tools_for(store, allow_actions: false)
      full = mcp_ok_json(tools, "list_notes", %({"query":"반품"}))
      full["notes"].as_a.map(&.["title"].as_s).should eq(["일정", "반품"])
      body = mcp_ok_json(tools, "list_notes", %({"query":"반품","body_only":true}))
      body["notes"].as_a.map(&.["id"].as_i).should eq([1])
      texts.each_with_index do |text, i|
        note = mcp_ok_json(tools, "get_note", {id: i + 1}.to_json)
        note["text"].should eq(text)
        note["text_bytes"].should eq(text.bytesize)
      end
    end
  end

  it "starts body searches at the exact UTF-8 byte boundary after the heading" do
    with_store do |store|
      seed_note_texts(store, ["# 한글\r\n시작", "# 시작\r\n끝", "시작"])
      tools = tools_for(store, allow_actions: false)
      page = mcp_ok_json(tools, "list_notes", {query: "시작", body_only: true}.to_json)
      page["notes"].as_a.map(&.["id"].as_i).should eq([1, 3])
      page = mcp_ok_json(tools, "list_notes", {query: "\n시작", body_only: true}.to_json)
      page["total"].should eq(0)
    end
  end

  it "optionally skips a leading Markdown heading before filtering and paging" do
    with_store do |store|
      seed_note_texts(store, ["# 반품", "\r\n  ## 반품\r\n발주", "반품", "# 보고\n반품", "첫 줄\n# 반품", "#반품"])
      tools = tools_for(store, allow_actions: false)
      full = mcp_ok_json(tools, "list_notes", %({"query":"반품"}))
      full["total"].should eq(6)
      page = mcp_ok_json(tools, "list_notes", %({"query":"반품","body_only":true,"limit":2}))
      page["total"].should eq(4)
      page["notes"].as_a.map(&.["id"].as_i).should eq([3, 4])
      page["next_offset"].should eq(2)
      page["revision"].should eq(full["revision"])
      tools.call("list_notes", JSON.parse(%({"body_only":null}))).field.should eq("body_only")
    end
  end
end

describe "MCP note snapshots" do
  it "refreshes UTF-8 guarantees on peer changes before sorting, searching and previewing" do
    with_store do |store|
      tools = tools_for(store, allow_actions: false)
      ["가", "\xff", "가나다"].each do |suffix|
        body = "# Title\r\n회의" + suffix
        entries = [Gori::Notes::NoteEntry.new(1_i64, body), Gori::Notes::NoteEntry.new(4_i64, "# Title\r\n회의ab")]
        store.set_setting("notes.docs", Gori::Notes.serialize(0, entries, 5_i64))
        args = {sort: "text_bytes_desc", body_only: true, query: "회의", fields: ["text_bytes"]}
        page = mcp_ok_json(tools, "list_notes", args.to_json)
        page["notes"][0]["id"].should eq(1)
        page["notes"][0]["text_bytes"].should eq(body.scrub.bytesize)
        tools.@note_snapshot.not_nil!.canonical?.should eq(body.valid_encoding?)
        query = args.merge({query: suffix.scrub})
        mcp_ok_json(tools, "list_notes", query.to_json)["total"].should eq(1)
        preview = mcp_ok_json(tools, "get_note", %({"id":1,"preview_bytes":3,"preview_from":"end"}))
        preview["text"].should eq(body.scrub[-1].to_s)
        preview["text_bytes"].should eq(body.scrub.bytesize)
      end
    end
  end

  it "resolves sparse and unsorted note IDs without treating a gap as a match" do
    with_store do |store|
      tools = tools_for(store, allow_actions: false)
      entries = Array.new(65) { |i| Gori::Notes::NoteEntry.new(i * 2_i64 + 1, "note #{i}") }
      [entries, entries.reverse].each do |rows|
        store.set_setting("notes.docs", Gori::Notes.serialize(2, rows, 131_i64))
        [1, 3, 65, 129].each do |id|
          note = mcp_ok_json(tools, "get_note", {id: id}.to_json)
          note["text"].should eq("note #{id // 2}")
          note["current"].should eq(rows[2].id == id)
        end
        current = mcp_ok_json(tools, "get_note", %({"id":"current"}))
        current["id"].should eq(rows[2].id)
        [2, 128, 130].each do |id|
          tools.call("get_note", JSON.parse({id: id}.to_json)).error_code.should eq("NOT_FOUND")
        end
      end
    end
  end
end

describe "MCP large note reads" do
  it "invalidates checked legacy bodies on same-size edits and never trusts a malformed sibling" do
    with_store do |store|
      tools = tools_for(store, allow_actions: false)
      good = "A" * 4096 + "가"
      bad = "B" * 4096 + "\xff"
      long = "C" * 32768
      seed_note_texts(store, [good, bad, long])
      args = {fields: ["text_bytes"]}.to_json
      first = mcp_ok_json(tools, "list_notes", args)
      3.times do
        page = mcp_ok_json(tools, "list_notes", args)
        page["notes"].as_a.map(&.["text_bytes"].as_i).should eq([good.bytesize, bad.scrub.bytesize, long.bytesize])
        mcp_ok_json(tools, "get_note", %({"id":2}))["text"].should eq(bad.scrub)
      end
      second = good.rchop + "\xffxx"
      seed_note_texts(store, [second, bad, long])
      guard = JSON.parse({id: 1, if_revision: first["revision"]}.to_json)
      tools.call("get_note", guard).error_code.should eq("REVISION_CONFLICT")
      mcp_ok_json(tools, "get_note", %({"id":1}))["text"].should eq(second.scrub)
      seed_note_texts(store, [good, bad, long])
      mcp_ok_json(tools, "get_note", %({"id":1}))["text"].should eq(good)
    end
  end

  it "pages long titles without reusing a row or losing a byte-cut continuation" do
    with_store do |store|
      tools = tools_for(store, allow_actions: false)
      texts = Array.new(200) { |i| "# #{i} " + "한"*215 + "\nbody" }
      seed_note_texts(store, texts)
      ids = [] of Int32
      offset = 0
      loop do
        page = mcp_ok_json(tools, "list_notes", {offset: offset, limit: 500}.to_json)
        notes = page["notes"].as_a
        notes.should_not be_empty
        notes.each do |row|
          id = row["id"].as_i
          row["title"].as_s.starts_with?("#{id - 1} ").should be_true
          row["title_truncated"].as_bool.should be_true
          row["line_count"].should eq(2)
          row["current"].should eq(id == 1)
          ids << id
        end
        break unless page["has_more"].as_bool
        page["cut_by"].should eq("bytes")
        offset = page["next_offset"].as_i
        offset.should eq(ids.size)
        offset.should be < 200
      end
      ids.should eq((1..200).to_a)
      page = mcp_ok_json(tools, "list_notes", %({"fields":["id"],"limit":500}))
      page["notes"].as_a.size.should eq(200)
      page["notes"].as_a.all? { |row| row.as_h.keys == ["id"] }.should be_true
    end
  end
end

describe "MCP note text boundaries" do
  it "finds a later literal after a shared heading and a long gap" do
    with_store do |store|
      gap = "x" * 4096
      seed_note_texts(store, ["Day 1" + gap, "Day 2" + gap + "Day 42", "# Day 42\nDay 3" + gap, "D" * 2048 + "Day 42"])
      tools = tools_for(store, allow_actions: false)
      [false, true].each do |body|
        args = {query: "Day 42", body_only: body, fields: ["id"]}
        page = mcp_ok_json(tools, "list_notes", args.to_json)
        page["notes"].as_a.map(&.["id"].as_i).should eq(body ? [2, 4] : [2, 3, 4])
      end
    end
  end

  it "preserves escape-heavy reply text and clips only the requested window" do
    with_store do |store|
      text = "봐\t\r\n\\\"" * 2048
      seed_note_texts(store, [text])
      tools = tools_for(store, allow_actions: false)
      full = mcp_ok_json(tools, "get_note", %({"id":1,"include_title":false}))
      full["text"].as_s.should eq(text)
      full["title"]?.should be_nil
      short = mcp_ok_json(tools, "get_note", %({"id":1,"preview_bytes":4}))
      short["text"].as_s.should eq("봐\t")
      short["text_bytes"].as_i.should eq(text.bytesize)
    end
  end

  it "counts trailing CRLF once across blocks and returns a complete final line" do
    with_store do |store|
      suffix = "y" * 126 + "\r\n"
      middle = "가" * 64 + "\r\n"
      seed_note_texts(store, ["start\r" + middle + suffix])
      tools = tools_for(store, allow_actions: false)
      [suffix, middle + suffix].each_with_index do |expected, i|
        args = {id: 1, preview_from: "end", preview_lines: i + 1, preview_bytes: expected.bytesize}
        row = mcp_ok_json(tools, "get_note", args.to_json)
        row["text"].as_s.should eq(expected)
        row["byte_limited"].as_bool.should be_false
        cut = mcp_ok_json(tools, "get_note", args.merge({preview_bytes: expected.bytesize - 1}).to_json)
        cut["text"].as_s.valid_encoding?.should be_true
        cut["byte_limited"].as_bool.should be_true
      end
    end
  end
end
