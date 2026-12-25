require "../../spec_helper"
require "../../support/mcp_harness"
require "yaml"

describe "MCP list_issues paging" do
  it "pages over matching rows and keeps full notes for report formats" do
    with_store do |store|
      %w[meeting skip meeting skip meeting].each_with_index do |title, i|
        store.insert_issue("#{title} #{i}", Gori::Store::Severity::Info, nil, nil, notes: "한" * 201 + " tail #{i}")
      end
      store.@db.exec("UPDATE issues SET created_at = id")
      tools = tools_for(store, allow_actions: false)
      args = {query: "title:meeting", offset: 1, limit: 1}
      page = mcp_ok_json(tools, "list_issues", args.to_json)
      {page["total"], page["returned"], page["next_offset"]}.should eq({3, 1, 2})
      page["issues"][0]["title"].should eq("meeting 2")
      page["issues"][0]["notes"].should eq("한" * 200)
      page["issues"][0]["notes_truncated"].as_bool.should be_true
      report = mcp_ok_json(tools, "list_issues", args.merge({format: "markdown"}).to_json)
      report["document"].as_s.should contain("tail 2")
      report["document"].as_s.should_not contain("tail 4")
      empty = mcp_ok_json(tools, "list_issues", %({"offset":5}))
      empty["total"].should eq(5)
      empty["issues"].as_a.should be_empty
      empty["next_offset"].raw.should be_nil
    end
  end
end

describe "MCP list_issues query guidance" do
  it "shows how to combine a title and status without matching the host" do
    with_store do |store|
      open_id = store.insert_issue("poster proof", Gori::Store::Severity::Info, nil, nil)
      store.insert_issue("banner", Gori::Store::Severity::Info, "poster.invalid", nil)
      done = store.insert_issue("poster draft", Gori::Store::Severity::Info, nil, nil)
      store.update_issue(done, status: Gori::Store::Status::Resolved)
      tools = tools_for(store, allow_actions: false)
      catalogue = JSON.parse(JSON.build { |j| tools.list(j) }).as_a
      schema = catalogue.find! { |t| t["name"] == "list_issues" }["inputSchema"]["properties"]
      example = "title:poster status:open"
      schema["query"]["description"].as_s.should contain(example)
      {"status" => "open", "title" => "poster"}.each do |key, value|
        bad = tools.call("list_issues", JSON.parse({key => value}.to_json))
        {bad.error_code, bad.field}.should eq({"INVALID_ARGUMENT", key})
        bad.text.should contain(%({"query":"#{example}"}))
      end
      page = mcp_ok_json(tools, "list_issues", {query: example}.to_json)
      page["issues"].as_a.map(&.["id"].as_i64).should eq([open_id])
    end
  end

  it "keeps other refusals unchanged and never echoes the supplied filter values" do
    with_store do |store|
      tools = tools_for(store)
      bad = tools.call("list_issues", JSON.parse(%({"status":"private-value","query":"poster","limit":2})))
      bad.text.should contain(%({"query":"status:open"}))
      bad.text.should_not contain("private-value")
      bad.text.should contain("Accepted:")
      {"get_issue" => "status", "list_issues" => "typo"}.each do |tool, key|
        other = tools.call(tool, JSON.parse({key => "open"}.to_json))
        {other.error_code, other.field}.should eq({"INVALID_ARGUMENT", key})
        other.text.should_not contain("status:open")
      end
    end
  end
end

describe "MCP get_issue format nuclei" do
  it "returns the template with its notes, redacting the session unless asked" do
    with_store do |store|
      fid = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "https", host: "n.test", port: 443,
        method: "GET", target: "/a", http_version: "HTTP/1.1",
        head: "GET /a HTTP/1.1\r\nHost: n.test\r\nAuthorization: Bearer t0ken\r\n\r\n".to_slice, body: nil,
        source: Gori::FlowSource::Kind::Proxy))
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: fid, status: 403, head: "HTTP/1.1 403 Forbidden\r\n\r\n".to_slice, body: nil))
      id = store.insert_issue("Forbidden bypass", Gori::Store::Severity::Low, "n.test", fid)
      tools = tools_for(store, allow_actions: false)
      res = mcp_ok_json(tools, "get_issue", {id: id, format: "nuclei"}.to_json)
      res["format"].as_s.should eq("nuclei")
      res["truncated"].as_bool.should be_false
      doc = YAML.parse(res["document"].as_s)
      doc["http"][0]["matchers"][0]["status"][0].as_i.should eq(403)
      res["document"].as_s.should_not contain("t0ken")
      res["notes"].as_a.map(&.as_s).should contain(Gori::Export::Nuclei::STATUS_ONLY_NOTE)
      kept = mcp_ok_json(tools, "get_issue", {id: id, format: "nuclei", include_sensitive: true}.to_json)
      kept["document"].as_s.should contain("Bearer t0ken")
      mcp_ok_json(tools, "get_issue", {id: id}.to_json)["id"].as_i64.should eq(id)
      mcp_ok_json(tools, "get_issue", {id: id, include_sensitive: false}.to_json)["id"].as_i64.should eq(id)
    end
  end

  it "refuses an unknown format, a misplaced include_sensitive and an issue with no request" do
    with_store do |store|
      id = store.insert_issue("no evidence", Gori::Store::Severity::Low, nil, nil)
      tools = tools_for(store, allow_actions: false)
      {
        %({"id":#{id},"format":"yaml"})          => "format",
        %({"id":#{id},"include_sensitive":true}) => "include_sensitive",
        %({"id":#{id},"format":"nuclei"})        => "id",
      }.each do |args, field|
        bad = tools.call("get_issue", JSON.parse(args))
        {bad.error_code, bad.field}.should eq({"INVALID_ARGUMENT", field})
      end
    end
  end
end

describe "MCP get_issue nuclei size cap" do
  it "refuses a template over the reply cap instead of returning a cut document" do
    with_store do |store|
      body = "a" * (Gori::MCP::Serialize::MAX_TEXT + 10)
      fid = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "https", host: "n.test", port: 443,
        method: "POST", target: "/a", http_version: "HTTP/1.1",
        head: "POST /a HTTP/1.1\r\nHost: n.test\r\nContent-Length: #{body.bytesize}\r\n\r\n".to_slice,
        body: body.to_slice, source: Gori::FlowSource::Kind::Proxy))
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: fid, status: 200, head: "HTTP/1.1 200 OK\r\n\r\n".to_slice, body: nil))
      id = store.insert_issue("big", Gori::Store::Severity::Low, "n.test", fid)
      bad = tools_for(store, allow_actions: false).call("get_issue", JSON.parse({id: id, format: "nuclei"}.to_json))
      bad.error_code.should eq("QUOTA_EXCEEDED")
      bad.text.should contain("gori run issues show #{id} --format nuclei")
    end
  end
end
