require "../spec_helper"
require "../support/mcp_harness"

describe "list_history field projection" do
  it "reports unknown fields once, in request order, without changing the next projection" do
    with_store do |store|
      id = mcp_seed_flow(store, "a.test", "GET", "/ok", 200)
      tools = tools_for(store)
      error = tools.call("list_history", JSON.parse(%({"fields":["host","z","Host","z","x"]})))
      error.error_code.should eq("INVALID_ARGUMENT")
      error.field.should eq("fields")
      error.text.should eq("unknown row fields: z, Host, x")
      next_row = mcp_ok_json(tools, "list_history", %({"fields":["host","host"]}))["flows"][0]
      next_row["id"].as_i64.should eq(id)
      next_row["host"].as_s.should eq("a.test")
      next_row.as_h.has_key?("target").should be_false
    end
  end

  it "keeps independent rows when a long JSON row is followed by shorter text" do
    with_store do |store|
      paths = ["/" + "a" * 4096, "/short", "/한글", "/last"]
      ids = paths.map { |path| mcp_seed_flow(store, "a.test", "GET", path, 200) }
      tools = tools_for(store)
      [{ids, paths}, {ids.reverse, paths.reverse}].each do |(order, expected)|
        page = mcp_ok_json(tools, "list_history", {ids: order, fields: ["target"]}.to_json)
        page["flows"].as_a.map(&.["id"].as_i64).should eq(order)
        page["flows"].as_a.map(&.["target"].as_s).should eq(expected)
        page["has_more"].as_bool.should be_false
      end
    end
  end

  it "resumes at the last emitted row when the byte cut follows the extra sentinel" do
    with_store do |store|
      ids = Array.new(5) { |i| mcp_seed_flow(store, "a.test", "GET", "/#{i}" + "x" * 24_000, 200) }
      tools = tools_for(store)
      page = mcp_ok_json(tools, "list_history", %({"limit":3}))
      page["cut_by"].as_s.should eq("bytes")
      page["has_more"].as_bool.should be_true
      page["returned"].as_i.should eq(1)
      page["next_before_id"].as_i64.should eq(ids.last)
      next_page = mcp_ok_json(tools, "list_history", {before_id: ids.last, limit: 3, fields: ["status"]}.to_json)
      next_page["flows"].as_a.map(&.["id"].as_i64).should eq(ids.reverse[1, 3])
      next_page["next_before_id"].as_i64.should eq(ids[1])
      next_page["has_more"].as_bool.should be_true
    end
  end

  it "keeps provenance, errors and redacted columns while dropping unrequested metadata" do
    with_store do |store|
      id = mcp_seed_flow(store, "a.test", "GET", "/secret")
      store.update_response(Gori::Store::CapturedResponse.new(flow_id: id, status: 200,
        head: "HTTP/1.1 200 OK\r\nSet-Cookie: sid=secret; HttpOnly\r\n\r\n".to_slice,
        ttfb_us: 10_000_i64, duration_us: 50_000_i64))
      tools = tools_for(store)
      full = mcp_ok_json(tools, "list_history", %({"columns":["header:set-cookie"]}))["flows"][0]
      full["url"].as_s.should eq("https://a.test/secret")
      full.as_h.has_key?("host").should be_true
      full.as_h.has_key?("duration_us").should be_true
      full["ttfb_us"].as_i64.should eq(10_000)
      nullable = mcp_ok_json(tools, "list_history", %({"fields":null,"columns":["header:set-cookie"]}))["flows"][0]
      nullable.should eq(full)
      row = mcp_ok_json(tools, "list_history", %({"fields":[],"columns":["header:set-cookie"]}))["flows"][0]
      row["id"].as_i64.should eq(id)
      row.as_h.has_key?("url").should be_false
      row.as_h.has_key?("created_at").should be_false
      row.as_h.has_key?("ttfb_us").should be_false
      Gori::MCP::Tools::HISTORY_CONTEXT_FIELDS.each { |key| row[key]?.should eq(full[key]?) }
      row["columns"].to_json.should_not contain("secret")
      (full.as_h.keys - Gori::MCP::Tools::HISTORY_FIELDS).should be_empty
      selected = mcp_ok_json(tools, "list_history", %({"fields":["url","status","ttfb_us"]}))["flows"][0]
      selected["url"].as_s.should eq("https://a.test/secret")
      selected["status"].as_i.should eq(200)
      selected["ttfb_us"].as_i64.should eq(10_000)
      selected.as_h.has_key?("duration_us").should be_false
      selected.as_h.has_key?("host").should be_false
    end
  end

  it "budgets projected rows and keeps requested ids, missing ids and row order" do
    with_store do |store|
      ids = Array.new(3) { |i| mcp_seed_flow(store, "a.test", "GET", "/#{i}" + "x" * 20_000, 200) }
      filter = Gori::MCP::ToolFilter.parse("@analysis", Gori::MCP::Tools::TOOL_NAMES,
        Gori::MCP::Tools::TOOL_DEPENDENCIES).as(Gori::MCP::ToolFilter)
      tools = Gori::MCP::Tools.new(store, true, false, tool_filter: filter)
      full = mcp_ok_json(tools, "list_history", %({"ids":#{ids.to_json}}))
      full["has_more"].as_bool.should be_true
      requested = ids.reverse + [999_i64]
      projected = mcp_ok_json(tools, "list_history", %({"ids":#{requested.to_json},"fields":[]}))
      projected["flows"].as_a.map(&.["id"].as_i64).should eq(ids.reverse)
      projected["missing_ids"].as_a.map(&.as_i64).should eq([999_i64])
      projected["has_more"].as_bool.should be_false
      projected["missing_ids_note"].as_s.should_not contain("get_current_context")
      projected.as_h.has_key?("remaining_ids").should be_false
    end
  end

  it "preserves forward cursors and errors independently of selected fields" do
    with_store do |store|
      ids = Array.new(3) { |i| mcp_seed_flow(store, "a.test", "GET", "/#{i}", 200) }
      store.update_response(Gori::Store::CapturedResponse.new(flow_id: ids[1], status: 0,
        head: Bytes.empty, state: Gori::Store::FlowState::Error, error: "upstream failed"))
      tools = tools_for(store)
      page = mcp_ok_json(tools, "list_history", %({"since":0,"limit":2,"fields":[]}))
      page["flows"].as_a.map(&.["id"].as_i64).should eq(ids.first(2))
      page["flows"][1]["error"].as_s.should eq("upstream failed")
      page["has_more"].as_bool.should be_true
      page["next_since"].as_i64.should eq(ids[1])
      last = mcp_ok_json(tools, "list_history", %({"since":#{page["next_since"]},"limit":2,"fields":[]}))
      last["flows"][0]["id"].as_i64.should eq(ids[2])
      last["has_more"].as_bool.should be_false
    end
  end

  it "refuses unknown fields and projection with count_only" do
    with_store do |store|
      mcp_seed_flow(store, "a.test", "GET", "/", 200)
      tools = tools_for(store)
      [%({"fields":["statuz"]}), %({"count_only":true,"fields":["status"]})].each do |args|
        result = tools.call("list_history", JSON.parse(args))
        result.error_code.should eq("INVALID_ARGUMENT")
        result.text.should contain("fields")
      end
    end
  end
end

describe "history metadata output" do
  it "matches a full row filtered in place for each metadata field" do
    row = Gori::Store::FlowRow.new(1_i64, -1_i64, "https", "GET", "h", 443, "/한\xff", nil,
      0_i64, Gori::Store::FlowState::Error, advisory: "a\nb", error: "bad\xff")
    columns = [{"name", "first"}, {"name", "second"}]
    raw = JSON.build { |j| Gori::MCP::Serialize.flow_row(j, row, columns) }
    full = JSON.parse(raw).as_h
    Gori::MCP::Tools::HISTORY_METADATA_FIELDS.each do |name|
      fields = Set{name}
      expected = full.select { |key, _| key == name || Gori::MCP::Tools::HISTORY_CONTEXT_FIELDS.includes?(key) }
      JSON.build { |j| Gori::MCP::Serialize.flow_row(j, row, columns, fields: fields) }.should eq(expected.to_json)
    end
  end
end

describe "history late columns" do
  it "reads abort reasons even on an id-only projection and returns timings when requested" do
    with_store do |store|
      good = mcp_seed_flow(store, "a.test", "GET", "/done")
      bad = mcp_seed_flow(store, "a.test", "GET", "/closed")
      store.update_response(Gori::Store::CapturedResponse.new(flow_id: good, status: 200,
        head: "HTTP/1.1 200 OK\r\n\r\n".to_slice, ttfb_us: 42_i64))
      store.update_response(Gori::Store::CapturedResponse.new(flow_id: bad, status: 0,
        head: Bytes.empty, state: Gori::Store::FlowState::Aborted, error: "closed early"))
      tools = tools_for(store)
      rows = mcp_ok_json(tools, "list_history", %({"ids":[#{good},#{bad}],"fields":["id"]}))["flows"].as_a
      rows[0].as_h.has_key?("ttfb_us").should be_false
      rows[1]["error"].as_s.should eq("closed early")
      timed = mcp_ok_json(tools, "list_history", %({"ids":[#{good}],"fields":["ttfb_us"]}))
      timed["flows"][0]["ttfb_us"].as_i64.should eq(42)
    end
  end
end
