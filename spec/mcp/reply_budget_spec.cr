require "../spec_helper"
require "../support/mcp_harness"

# #1649: list replies are held to `Tools::REPLY_ROWS_BUDGET` serialized bytes, because a row
# COUNT does not bound a reply and the advertised `limit` maximums produced replies a client
# refused to hand the model. Every cursor shape must still reach every row exactly once.

private BUDGET = Gori::MCP::Tools::REPLY_ROWS_BUDGET

private def call(store, tool : String, args : String) : JSON::Any
  line = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"#{tool}","arguments":#{args}}})
  mcp_tool_payload(mcp_drive(store, line)[0])
end

# A path long enough that a few hundred rows overflow the budget.
private def long_path(i : Int32) : String
  "/api/v1/items/#{i}/#{"x" * 900}"
end

describe "MCP reply budget" do
  it "cuts a list_history page by bytes and pages every flow exactly once by its cursor" do
    with_store do |store|
      ids = (0...300).map { |i| mcp_seed_flow(store, "a.test", "GET", long_path(i), 200) }
      seen = [] of Int64
      cursor = nil
      first = true
      loop do
        args = cursor ? %({"limit":500,"before_id":#{cursor}}) : %({"limit":500})
        page = call(store, "list_history", args)
        if first
          page["cut_by"].as_s.should eq("bytes")
          page["has_more"].as_bool.should be_true
          page.to_json.bytesize.should be < BUDGET + 4096
          first = false
        end
        seen.concat(page["flows"].as_a.map(&.["id"].as_i64))
        break unless page["has_more"].as_bool
        cursor = page["next_before_id"].as_i64
      end
      seen.sort.should eq(ids.sort)
      seen.uniq.size.should eq(ids.size)
    end
  end

  it "returns what does not fit of an ids set as remaining_ids, in the order asked" do
    with_store do |store|
      ids = (0...200).map { |i| mcp_seed_flow(store, "a.test", "GET", long_path(i), 200) }.reverse!
      page = call(store, "list_history", %({"ids":#{ids.to_json}}))
      page["cut_by"].as_s.should eq("bytes")
      got = page["flows"].as_a.map(&.["id"].as_i64)
      rest = page["remaining_ids"].as_a.map(&.as_i64)
      (got + rest).should eq(ids)
      page2 = call(store, "list_history", %({"ids":#{rest.to_json}}))
      page2["flows"].as_a.size.should be > 0
    end
  end

  it "cuts list_sitemap in raw rows, so next_offset (offset + scanned) reaches every endpoint once" do
    with_store do |store|
      120.times { |i| mcp_seed_flow(store, "a.test", "GET", long_path(i), 200) }
      cut_seen = false
      targets = mcp_page_rows("entries") do |o|
        page = call(store, "list_sitemap", %({"limit":5000,"offset":#{o},"fold_query":false}))
        cut_seen ||= page["cut_by"]? == "bytes"
        page["next_offset"].as_i.should eq(o + page["scanned"].as_i) if page["has_more"].as_bool
        page
      end.map(&.["target"].as_s)
      cut_seen.should be_true
      targets.size.should eq(120)
      targets.uniq.size.should eq(120)
    end
  end

  # A folded entry stands for several raw rows, so `returned` undercounts what a page
  # consumed and a caller advancing by it re-read rows; `next_offset` advances by `scanned`.
  it "walks a folded, byte-cut list_sitemap by next_offset reading every raw row once" do
    with_store do |store|
      60.times { |i| 3.times { |q| mcp_seed_flow(store, "a.test", "GET", "#{long_path(i)}?q=#{q}", 200) } }
      cut_seen = false
      entries = mcp_page_rows("entries") do |o|
        page = call(store, "list_sitemap", %({"limit":5000,"offset":#{o}}))
        cut_seen ||= page["cut_by"]? == "bytes"
        page
      end
      cut_seen.should be_true
      # A path's variants may straddle a cut and show on both pages; no raw row is skipped
      # or read twice, so the variants still add up to every row seeded.
      entries.map(&.["target"].as_s).uniq!.sort!.should eq((0...60).map { |i| long_path(i) }.sort!)
      entries.sum(&.["query_variants"].as_i).should eq(180)
    end
  end

  it "cuts an offset-paged tool and keeps total/has_more honest" do
    with_store do |store|
      80.times { |i| store.insert_issue("issue #{i} #{"y" * 1500}", Gori::Store::Severity::Low, "a.test", nil) }
      page = call(store, "list_issues", %({"limit":500}))
      page["cut_by"].as_s.should eq("bytes")
      page["total"].as_i.should eq(80)
      page["next_offset"].as_i.should eq(page["returned"].as_i)
      seen = mcp_page_rows("issues") { |o| call(store, "list_issues", %({"limit":500,"offset":#{o}})) }
      seen.size.should eq(80)
      seen.map(&.["id"].as_i64).uniq!.size.should eq(80)
    end
  end

  it "cuts list_rules and pages every rule once by offset" do
    with_store do |store|
      80.times { |i| store.insert_rule(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Body, "p#{i}", "r" * 1500) }
      first = call(store, "list_rules", "{}")
      first["cut_by"].as_s.should eq("bytes")
      first.to_json.bytesize.should be < BUDGET + 4096
      seen = mcp_page_rows("rules") { |o| call(store, "list_rules", %({"offset":#{o}})) }.map(&.["pattern"].as_s)
      seen.should eq((0...80).map { |i| "p#{i}" })
    end
  end

  it "cuts list_evidence and pages every copy once by offset" do
    with_store do |store|
      iid = store.insert_issue("x", Gori::Store::Severity::Low, "a.test", nil)
      tools = tools_for(store)
      120.times do |i|
        fid = mcp_seed_flow(store, "a.test", "GET", "/#{i}/#{"e" * 900}", 200)
        tools.call("freeze_evidence", JSON.parse(%({"issue_id":#{iid},"ref_kind":"flow","ref_id":#{fid}}))).is_error.should be_false
      end
      first = call(store, "list_evidence", "{}")
      first["cut_by"].as_s.should eq("bytes")
      first["total"].as_i.should eq(120)
      seen = mcp_page_rows("evidence") { |o| call(store, "list_evidence", %({"offset":#{o}})) }.map(&.["id"].as_i64)
      seen.uniq.size.should eq(120)
    end
  end

  it "always carries one row, even one larger than the whole budget" do
    with_store do |store|
      mcp_seed_flow(store, "a.test", "GET", "/#{"z" * (BUDGET + 1000)}", 200)
      mcp_seed_flow(store, "a.test", "GET", "/#{"z" * (BUDGET + 1000)}", 200)
      page = call(store, "list_history", %({"limit":50}))
      page["returned"].as_i.should eq(1)
      page["has_more"].as_bool.should be_true
    end
  end

  it "cuts list_events and resumes after the last event it carried, filtered or not" do
    with_store do |store|
      ids = (0...200).map { |i| store.insert_event("probe", i.even? ? "a" : "b", :info, "event #{i} #{"m" * 1200}") }
      want = ids.each_slice(2).map(&.first).to_a
      seen = [] of Int64
      cursor = 0_i64
      cut_seen = false
      loop do
        page = call(store, "list_events", %({"since":#{cursor},"limit":500,"kind":"a"}))
        cut_seen ||= page["cut_by"]? == "bytes"
        got = page["events"].as_a.map(&.["id"].as_i64)
        seen.concat(got)
        nxt = page["next_cursor"].as_i64
        break if nxt == cursor
        cursor = nxt
      end
      cut_seen.should be_true
      seen.should eq(want)
    end
  end

  it "counts every JSON escape and the quotes at the exact text budget" do
    with_store do |store|
      unit = (0..127).map(&.chr).join + "한🌍"
      exact = unit * 80
      exact += "x" * (BUDGET - exact.to_json.bytesize)
      exact.to_json.bytesize.should eq(BUDGET)
      id = mcp_seed_flow(store, "a.test", "GET", "/text", 200, resp_body: (exact + "!").to_slice)
      full = call(store, "get_response_body_chunk", %({"flow_id":#{id},"limit":#{exact.bytesize}}))
      full["text"].as_s.should eq(exact)
      full["cut_by"]?.should be_nil
      full["next_offset"].as_i.should eq(exact.bytesize)
      cut = call(store, "get_response_body_chunk", %({"flow_id":#{id},"limit":#{exact.bytesize + 1}}))
      cut["cut_by"].as_s.should eq("bytes")
      cut["text"].as_s.to_json.bytesize.should be <= BUDGET
      cut["next_offset"].as_i.should eq(cut["text"].as_s.bytesize)
    end
  end

  it "advances a short page even when its limit splits the first character" do
    with_store do |store|
      body = "🌍abc".to_slice
      id = mcp_seed_flow(store, "a.test", "GET", "/short", 200, resp_body: body)
      page = call(store, "get_response_body_chunk", %({"flow_id":#{id},"limit":2}))
      Base64.decode(page["base64"].as_s).should eq(body[0, 2])
      page["next_offset"].as_i.should eq(2)
    end
  end

  it "checks the final prefix when the binary cap drops the invalid tail" do
    with_store do |store|
      prefix = "a" * Gori::MCP::Tools::BASE64_CHUNK_MAX
      id = mcp_seed_flow(store, "a.test", "GET", "/tail", 200, resp_body: prefix.to_slice + Bytes[0xff])
      page = call(store, "get_response_body_chunk", %({"flow_id":#{id}}))
      page["text"].as_s.should eq(prefix)
      page["next_offset"].as_i.should eq(prefix.bytesize)
    end
  end

  it "sends text that JSON-escapes past the budget as budgeted base64" do
    with_store do |store|
      id = mcp_seed_flow(store, "a.test", "GET", "/nul", 200, resp_body: Bytes.new(60_000, 0_u8))
      page = call(store, "get_response_body_chunk", %({"flow_id":#{id},"raw":true}))
      page["encoding"].as_s.should eq("base64")
      page["returned_bytes"].as_i.should eq(Gori::MCP::Tools::BASE64_CHUNK_MAX)
    end
  end

  # A newline escapes to two bytes, so a full page of HTML or JSON lands just over the budget;
  # it used to go out whole as base64.
  it "cuts ordinary text that escapes past the budget and keeps it text" do
    with_store do |store|
      body = ("{\"k\": \"v\"}\n" * 8_000).to_slice
      id = mcp_seed_flow(store, "a.test", "GET", "/json", 200, resp_body: body)
      page = call(store, "get_response_body_chunk", %({"flow_id":#{id},"raw":true}))
      page["encoding"].as_s.should eq("text")
      page["cut_by"].as_s.should eq("bytes")
      got = page["returned_bytes"].as_i
      page["text"].as_s.to_json.bytesize.should be <= Gori::MCP::Tools::REPLY_ROWS_BUDGET
      page["text"].as_s.should eq(String.new(body[0, got]))
      page["next_offset"].as_i.should eq(got)
    end
  end

  it "holds a binary body chunk to the budget once base64-encoded" do
    with_store do |store|
      body = Bytes.new(100_000) { |i| (i % 256).to_u8 }
      id = mcp_seed_flow(store, "a.test", "GET", "/bin", 200, resp_body: body)
      page = call(store, "get_response_body_chunk", %({"flow_id":#{id},"raw":true}))
      page["encoding"].as_s.should eq("base64")
      page["returned_bytes"].as_i.should eq(Gori::MCP::Tools::BASE64_CHUNK_MAX)
      page["cut_by"].as_s.should eq("bytes")
      page["next_offset"].as_i.should eq(Gori::MCP::Tools::BASE64_CHUNK_MAX)
    end
  end
end

describe "history reply sizing" do
  it "keeps a projected page valid across escaped, multibyte and oversized first rows" do
    with_store do |store|
      id = mcp_seed_flow(store, "h.test", "GET", "/한글\"\\\n" + "a" * BUDGET, 200)
      page = call(store, "list_history", %({"ids":[#{id}],"fields":["target"]}))
      page["returned"].as_i.should eq(1)
      page["flows"][0]["target"].as_s.should eq("/한글\"\\\n" + "a" * BUDGET)
      page["has_more"].as_bool.should be_false
    end
  end
end
