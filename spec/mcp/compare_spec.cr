require "../spec_helper"
require "json"

# MCP `compare_flows` argument errors name the value the agent sent (#1786), the way
# sibling tools (`import`'s kind, `intercept`'s direction) already do. The diff itself is
# pinned in spec/mcp/repeater_tools_spec.cr.

private def cmp_flow(store : Gori::Store, created_at : Int64, body : String = "same") : Int64
  id = store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: created_at, scheme: "https", host: "a.test", port: 443,
    method: "GET", target: "/x", http_version: "HTTP/1.1",
    head: "GET /x HTTP/1.1\r\nHost: a.test\r\n\r\n".to_slice,
    source: Gori::FlowSource::Kind::Proxy))
  store.update_response(Gori::Store::CapturedResponse.new(
    flow_id: id, status: 200, head: "HTTP/1.1 200 OK\r\n\r\n".to_slice, body: body.to_slice))
  id
end

private def cmp_call(store : Gori::Store, extra : String)
  a = cmp_flow(store, 1_i64)
  b = cmp_flow(store, 2_i64)
  tools_for(store).call("compare_flows", JSON.parse(%({"flow_id_a":#{a},"flow_id_b":#{b}#{extra}})))
end

describe "MCP compare_flows argument errors" do
  it "names a bad 'pane' value" do
    with_store do |store|
      res = cmp_call(store, %(,"pane":"reponse"))
      res.is_error.should be_true
      res.text.should contain(%(invalid 'pane' "reponse"))
    end
  end

  it "names a negative 'context' value" do
    with_store do |store|
      res = cmp_call(store, %(,"context":-2))
      res.is_error.should be_true
      res.text.should contain("invalid 'context' -2 (expected >= 0)")
    end
  end

  it "still accepts a valid pane and context" do
    with_store do |store|
      res = cmp_call(store, %(,"pane":"Request","context":0))
      res.is_error.should be_false
      JSON.parse(res.text)["pane"].as_s.should eq("request")
    end
  end
end

private def cmp_bodies(store : Gori::Store, body_a : String, body_b : String, extra : String = "") : JSON::Any
  a = cmp_flow(store, 1_i64, body_a)
  b = cmp_flow(store, 2_i64, body_b)
  JSON.parse(tools_for(store).call("compare_flows", JSON.parse(%({"flow_id_a":#{a},"flow_id_b":#{b}#{extra}}))).text)
end

describe "MCP compare_flows over one-line JSON bodies" do
  it "returns the changed field, names the layout and takes raw_lines" do
    with_store do |store|
      res = cmp_bodies(store, %({"id":1,"n":1}), %({"id":1,"n":1.0}), %(,"changes_only":true))
      res["diff"].as_a.map(&.["text"].as_s).should eq([%(  "n": 1), %(  "n": 1.0)])
      res["json_layout"].as_s.should eq("reindented")
      res["json_layout_note"].as_s.should contain("raw_lines:true")

      raw = cmp_bodies(store, %({"id":1,"n":1}), %({"id":1,"n":1.0}), %(,"changes_only":true,"raw_lines":true))
      raw["diff"].as_a.map(&.["text"].as_s).should eq([%({"id":1,"n":1}), %({"id":1,"n":1.0})])
      raw["json_layout"]?.should be_nil
    end
  end

  it "never calls a whitespace-only pair identical" do
    with_store do |store|
      res = cmp_bodies(store, %({"id":1}), %({"id": 1}))
      res["identical"].as_bool.should be_false
      res["changed_lines"].as_i.should eq(2)
      res["json_layout"].as_s.should eq("whitespace_only")
    end
  end

  # The de-chunked body leaves out what follows the last chunk, so a smuggled second response
  # came back `identical: true`.
  it "never calls bodies that differ only after their last chunk identical" do
    with_store do |store|
      head = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n".to_slice
      a, b = ["", "HTTP/1.1 200 OK\r\n\r\n"].map do |rest|
        cmp_flow(store, 1_i64).tap do |id|
          store.update_response(Gori::Store::CapturedResponse.new(
            flow_id: id, status: 200, head: head, body: "2\r\nhi\r\n0\r\n\r\n#{rest}".to_slice))
        end
      end
      args = {flow_id_a: a, flow_id_b: b, pane: "response", changes_only: true}
      res = JSON.parse(tools_for(store).call("compare_flows", JSON.parse(args.to_json)).text)
      res["identical"].as_bool.should be_false
      res["diff"].as_a.map(&.["text"].as_s).last.should start_with("— 19 bytes after the last chunk (not shown), sha256 ")
    end
  end

  # Thousands of unchanged rows come first, so the reply bound would cut the only change.
  it "folds a long re-indented body rather than cutting its change off" do
    with_store do |store|
      body = ->(last : String) { "[#{(1..20_000).join(',')},#{last}]" }
      res = cmp_bodies(store, body.call(%("a")), body.call(%("b")))
      res["truncated"].as_bool.should be_false
      res["diff"].as_a.map(&.["kind"].as_s).should contain("fold")
      res["diff"].as_a.select(&.["kind"].as_s.in?("add", "del")).map(&.["text"].as_s).should eq([%(  "a"), %(  "b")])
    end
  end

  it "bounds the rows of a context too wide to help" do
    with_store do |store|
      body = ->(last : String) { "[#{(1..20_000).join(',')},#{last}]" }
      res = cmp_bodies(store, body.call(%("a")), body.call(%("b")), %(,"context":50000))
      res["truncated"].as_bool.should be_true
      res["diff"].as_a.size.should eq(Gori::MCP::Tools::COMPARE_MAX_ROWS)
      res["changed_lines"].as_i.should eq(2)
    end
  end
end

describe "MCP comparison projection" do
  it "stops at the byte budget without losing a preceding fold marker" do
    with_store do |store|
      left = "a\nb\nc\n" + (["한" * 22_000] * 6).join('\n')
      result = cmp_bodies(store, left, "a\nb\nc\nnew", %(,"context":0))
      result["truncated"].as_bool.should be_true
      rows = result["diff"].as_a
      rows.first["kind"].as_s.should eq("fold")
      rows[1]["kind"].as_s.should eq("del")
      rows[1]["text"].as_s.valid_encoding?.should be_true
      rows.last["kind"].as_s.should eq("del")
    end
  end
end

describe "MCP comparison JSON rows" do
  it "escapes each line exactly once, even after folding" do
    with_store do |store|
      prefix = "first\nsecond\nthird\n"
      old = "a \"quote\" and \\ 📝\t한"
      fresh = "updated \"title\" \\ 日"
      res = cmp_bodies(store, prefix + old, prefix + fresh, %(,"context":0))
      rows = res["diff"].as_a
      rows.map(&.["kind"].as_s).should eq(%w[fold del add])
      rows.first["hidden"].as_i.should be >= 3
      rows[1]["text"].as_s.should eq(old)
      rows[2]["text"].as_s.should eq(fresh)
    end
  end

  it "writes an empty changes array when the bodies match" do
    with_store do |store|
      res = cmp_bodies(store, "hello", "hello", %(,"changes_only":true))
      res["identical"].as_bool.should be_true
      res["diff"].as_a.should be_empty
    end
  end

  it "grows beyond the raw byte estimate when escaping many quotes" do
    with_store do |store|
      old = "a" + "\"" * 50_000
      fresh = "b" + "\\" * 50_000
      res = cmp_bodies(store, old, fresh, %(,"changes_only":true))
      res["truncated"].as_bool.should be_false
      res["diff"].as_a.map(&.["text"].as_s).should eq([old, fresh])
    end
  end
end

describe "MCP comparison text limits" do
  it "repairs each byte of a partial character at the line cap" do
    with_store do |store|
      limit = Gori::MCP::Tools::COMPARE_MAX_LINE_BYTES
      [1, 2, 3].each do |missing|
        start = "a" * (limit - missing)
        res = cmp_bodies(store, start + "📝", "new", %(,"changes_only":true))
        res["truncated"].as_bool.should be_true
        first = res["diff"].as_a.first
        first["kind"].as_s.should eq("del")
        first["text"].as_s.should eq(start + "�" * missing)
      end
    end
  end
end
