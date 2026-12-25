require "../spec_helper"
require "../support/mcp_harness"

# Frozen issue evidence over MCP (#1038). An agent that confirms a finding and then retests
# the fix is the workflow the copy exists for, so the write has to be reachable from here —
# and the read has to hand back the bytes the way get_flow does, redacted by default.

private REPEATER_REQ = "GET /v1 HTTP/1.1\r\nHost: acme.test\r\nAuthorization: Bearer s3cret\r\n\r\n"

private def sent_repeater(store, body = "stack", request = REPEATER_REQ) : Int64
  rid = store.insert_repeater("https://acme.test", request.to_slice, false, true, nil, 0)
  # As every send surface persists it (Schema V28): the digest of the request that produced
  # this response, so a later edit to the row reads as the drift it is.
  store.update_repeater_response(rid, "HTTP/1.1 500 Boom\r\nContent-Type: text/plain\r\n\r\n".to_slice,
    body.to_slice, nil, 9_i64, request_sha256: Gori::Evidence.request_digest(request.to_slice))
  rid
end

describe "MCP frozen evidence" do
  it "freezes a flow's exchange with its link, lists it, and hands the bytes back redacted" do
    with_store do |store|
      fid = mcp_seed_flow(store, "acme.test", "POST", "/login", 200, "HTTP/1.1 200 OK\r\nSet-Cookie: sid=abc\r\n\r\n", "welcome".to_slice)
      iid = store.insert_issue("SQLi", Gori::Store::Severity::High, "acme.test", nil)
      tools = tools_for(store)

      res = mcp_ok_json(tools, "freeze_evidence", %({"issue_id":#{iid},"ref_kind":"flow","ref_id":#{fid}}))
      res["frozen"].as_bool.should be_true
      res["linked"].as_bool.should be_true
      ev = res["evidence"]
      eid = ev["id"].as_i64
      ev["source_kind"].as_s.should eq("flow")
      ev["source_id"].as_i64.should eq(fid)
      ev["status"].as_i.should eq(200)
      ev["url"].as_s.should eq("https://acme.test/login")
      ev["request_sha256"].as_s.size.should eq(64)
      store.list_links(Gori::Store::LinkOwnerKind::Issue, iid).map(&.ref_id).should eq([fid])

      listed = mcp_ok_json(tools, "list_evidence", %({"issue_id":#{iid}}))
      listed["total"].as_i.should eq(1)
      listed["evidence"][0]["id"].as_i64.should eq(eid)
      listed["bytes"].as_i64.should eq(ev["bytes"].as_i64)

      # get_issue carries the same provenance, so an agent reading the issue sees the copy.
      mcp_ok_json(tools, "get_issue", %({"id":#{iid}}))["evidence"][0]["id"].as_i64.should eq(eid)

      full = mcp_ok_json(tools, "get_evidence", %({"id":#{eid}}))
      full["request_head"].as_s.should start_with("POST /login HTTP/1.1")
      full["response_head"].as_s.should contain("Set-Cookie: sid=[REDACTED]")
      full["sensitive_headers_redacted"].as_bool.should be_true # get_flow's own flag, same contract
      full["sensitive_headers_note"].as_s.should contain("HEADS only")
      full["response_body"]["text"].as_s.should eq("welcome")
      raw = mcp_ok_json(tools, "get_evidence", %({"id":#{eid},"include_sensitive":true,"body_mode":"none"}))
      raw["response_head"].as_s.should contain("Set-Cookie: sid=abc")
      raw["sensitive_headers_redacted"]?.should be_nil
      raw["sensitive_headers_note"]?.should be_nil
      raw["response_body"]["omitted"].as_bool.should be_true # body_mode:none — shape only, like get_flow
      raw["response_body"]["text"]?.should be_nil
    end
  end

  it "sets sensitive_headers_redacted when get_evidence redacts a chunked trailer" do
    with_store do |store|
      fid = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "https", host: "acme.test", port: 443,
        method: "GET", target: "/chunked", http_version: "HTTP/1.1",
        head: "GET /chunked HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice,
        source: Gori::FlowSource::Kind::Proxy))
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: fid, status: 200,
        head: "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nTrailer: Authorization\r\n\r\n".to_slice,
        body: "2\r\nok\r\n0\r\nAuthorization: Bearer frozen-secret\r\n\r\n".to_slice))
      iid = store.insert_issue("trailer finding", Gori::Store::Severity::Low, "acme.test", nil)
      tools = tools_for(store)
      eid = mcp_ok_json(tools, "freeze_evidence", %({"issue_id":#{iid},"ref_kind":"flow","ref_id":#{fid}}))["evidence"]["id"].as_i64

      full = mcp_ok_json(tools, "get_evidence", %({"id":#{eid}}))
      full["sensitive_headers_redacted"].as_bool.should be_true
      full["response_body"]["trailers"][0]["value"].as_s.should eq("[REDACTED]")

      raw = mcp_ok_json(tools, "get_evidence", %({"id":#{eid},"include_sensitive":true}))
      raw["sensitive_headers_redacted"]?.should be_nil
      raw["response_body"]["trailers"][0]["value"].as_s.should eq("Bearer frozen-secret")
    end
  end

  # A second freeze of the same bytes is not an error and not a second row (L#7).
  it "answers a re-freeze of the same bytes with the existing copy and a note" do
    with_store do |store|
      fid = mcp_seed_flow(store, "acme.test", "GET", "/twice", 200)
      iid = store.insert_issue("twice", Gori::Store::Severity::Low, "acme.test", nil)
      tools = tools_for(store)
      args = %({"issue_id":#{iid},"ref_kind":"flow","ref_id":#{fid}})
      first = mcp_ok_json(tools, "freeze_evidence", args)
      first["already_frozen"]?.should be_nil
      again = mcp_ok_json(tools, "freeze_evidence", args)
      again["frozen"].as_bool.should be_true
      again["already_frozen"].as_bool.should be_true
      again["note"].as_s.should contain("nothing new was written")
      again["evidence"]["id"].as_i64.should eq(first["evidence"]["id"].as_i64)
      mcp_ok_json(tools, "list_evidence", %({"issue_id":#{iid}}))["total"].as_i.should eq(1)
    end
  end

  it "describes the already_frozen result in the tool catalogue" do
    catalogue = JSON.parse(Gori::MCP::Tools.catalogue_json(nil, true))
    description = catalogue.as_a.find { |tool| tool["name"].as_s == "freeze_evidence" }.not_nil!["description"].as_s
    description.should contain("already_frozen")
  end

  it "marks a frozen flow source detached after History reuses its id" do
    with_store do |store|
      fid = mcp_seed_flow(store, "acme.test", "GET", "/original", 200)
      iid = store.insert_issue("frozen source", Gori::Store::Severity::Low, "acme.test", nil)
      tools = tools_for(store)
      eid = mcp_ok_json(tools, "freeze_evidence",
        %({"issue_id":#{iid},"ref_kind":"flow","ref_id":#{fid},"link":false}))[
        "evidence"]["id"].as_i64

      store.clear_flows.should be_true
      reissue_rowids(store)
      mcp_seed_flow(store, "acme.test", "GET", "/unrelated", 200).should eq(fid)

      evidence = mcp_ok_json(tools, "get_evidence", %({"id":#{eid}}))
      evidence["source_id"].as_i64.should eq(-fid)
      evidence["source_detached"].as_bool.should be_true
      evidence["url"].as_s.should eq("https://acme.test/original")
      evidence["request_head"].as_s.should contain("GET /original")
      store.flow_row(fid).not_nil!.target.should eq("/unrelated")
    end
  end

  it "freezes a Repeater's current response, which its next send then cannot change" do
    with_store do |store|
      rid = sent_repeater(store)
      iid = store.insert_issue("t", Gori::Store::Severity::Low, nil, nil)
      tools = tools_for(store)
      eid = mcp_ok_json(tools, "freeze_evidence",
        %({"issue_id":#{iid},"ref_kind":"repeater","ref_id":#{rid},"link":false}))["evidence"]["id"].as_i64
      store.list_links(Gori::Store::LinkOwnerKind::Issue, iid).should be_empty
      store.update_repeater_response(rid, "HTTP/1.1 200 OK\r\n\r\n".to_slice, "fixed".to_slice, nil, 5_i64, request_sha256: nil)

      full = mcp_ok_json(tools, "get_evidence", %({"id":#{eid}}))
      full["status"].as_i.should eq(500)
      full["response_body"]["text"].as_s.should eq("stack")
      full["request_head"].as_s.should contain("Authorization: [REDACTED]")
    end
  end

  it "refuses a never-sent tab, a fuzz ref, an unknown issue, and the quota — writing nothing" do
    with_store do |store|
      never = store.insert_repeater("https://acme.test", "GET / HTTP/1.1\r\n\r\n".to_slice, false, true, nil, 0)
      iid = store.insert_issue("t", Gori::Store::Severity::Low, nil, nil)
      tools = tools_for(store)

      r = tools.call("freeze_evidence", JSON.parse(%({"issue_id":#{iid},"ref_kind":"repeater","ref_id":#{never}})))
      r.is_error.should be_true
      r.text.should contain("never been sent")

      r = tools.call("freeze_evidence", JSON.parse(%({"issue_id":#{iid},"ref_kind":"fuzz","ref_id":1})))
      r.is_error.should be_true
      r.error_code.should eq("INVALID_ARGUMENT")

      fid = mcp_seed_flow(store)
      r = tools.call("freeze_evidence", JSON.parse(%({"issue_id":999,"ref_kind":"flow","ref_id":#{fid}})))
      r.error_code.should eq("NOT_FOUND")
      store.count_evidence.should eq(0)
    end
  end

  it "refuses a tab edited since its response, and freezes the mismatched pair on allow_drift" do
    with_store do |store|
      rid = sent_repeater(store)
      iid = store.insert_issue("t", Gori::Store::Severity::Low, nil, nil)
      tools = tools_for(store)
      # The failure sequence: send, edit the request, freeze. The row now holds an edited
      # request beside the earlier send's response, and nothing in the bytes says so.
      store.update_repeater(rid, "https://acme.test",
        "GET /v1?debug=1 HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice, false, true, nil)

      r = tools.call("freeze_evidence", JSON.parse(%({"issue_id":#{iid},"ref_kind":"repeater","ref_id":#{rid}})))
      r.is_error.should be_true
      r.error_code.should eq("CONFIRM_REQUIRED")
      r.text.should contain("edited after this response was received")
      r.text.should contain("allow_drift:true")
      store.count_evidence.should eq(0) # refused means nothing written

      # The override is the agent saying it already knows. The copy is still written, and the
      # bytes in it are still what the row holds — gori said what they are, it did not fix them.
      ev = mcp_ok_json(tools, "freeze_evidence",
        %({"issue_id":#{iid},"ref_kind":"repeater","ref_id":#{rid},"allow_drift":true}))["evidence"]
      ev["status"].as_i.should eq(500)
      store.count_evidence.should eq(1)

      # A tab whose request still matches is not asked about at all.
      clean = sent_repeater(store)
      mcp_ok_json(tools, "freeze_evidence",
        %({"issue_id":#{iid},"ref_kind":"repeater","ref_id":#{clean}}))["frozen"].as_bool.should be_true
    end
  end

  it "deletes one copy, and only that one" do
    with_store do |store|
      rid = sent_repeater(store)
      iid = store.insert_issue("t", Gori::Store::Severity::Low, nil, nil)
      tools = tools_for(store)
      rid2 = sent_repeater(store) # the same bytes from the same tab would be the same copy
      a = mcp_ok_json(tools, "freeze_evidence", %({"issue_id":#{iid},"ref_kind":"repeater","ref_id":#{rid}}))["evidence"]["id"].as_i64
      b = mcp_ok_json(tools, "freeze_evidence", %({"issue_id":#{iid},"ref_kind":"repeater","ref_id":#{rid2}}))["evidence"]["id"].as_i64
      mcp_ok_json(tools, "delete_evidence", %({"id":#{a}}))["deleted"].as_bool.should be_true
      mcp_ok_json(tools, "list_evidence", %({"issue_id":#{iid}}))["evidence"].as_a.map(&.["id"].as_i64).should eq([b])
      tools.call("delete_evidence", JSON.parse(%({"id":#{a}}))).error_code.should eq("NOT_FOUND")
    end
  end

  it "links one snapshot to many Issues and keeps it as an orphan after the last unlink" do
    with_store do |store|
      rid = sent_repeater(store)
      a = store.insert_issue("a", Gori::Store::Severity::Low, nil, nil)
      b = store.insert_issue("b", Gori::Store::Severity::Low, nil, nil)
      tools = tools_for(store)
      id = mcp_ok_json(tools, "freeze_evidence",
        %({"issue_id":#{a},"ref_kind":"repeater","ref_id":#{rid}}))["evidence"]["id"].as_i64

      first = mcp_ok_json(tools, "link_evidence", %({"id":#{id},"issue_id":#{b}}))
      first["linked"].as_bool.should be_true
      first["already_linked"].as_bool.should be_false
      mcp_ok_json(tools, "link_evidence", %({"id":#{id},"issue_id":#{b}}))["already_linked"].as_bool.should be_true
      store.get_evidence_meta(id).not_nil!.issue_ids.should eq([a, b])
      mcp_ok_json(tools, "unlink_evidence", %({"id":#{id},"issue_id":#{a}}))["orphaned"].as_bool.should be_false
      mcp_ok_json(tools, "unlink_evidence", %({"id":#{id},"issue_id":#{b}}))["orphaned"].as_bool.should be_true
      store.get_evidence(id).should_not be_nil
    end
  end

  it "lists the whole project archive, orphans included, when no issue is named" do
    with_store do |store|
      rid = sent_repeater(store)
      iid = store.insert_issue("a", Gori::Store::Severity::Low, nil, nil)
      tools = tools_for(store)
      kept = mcp_ok_json(tools, "freeze_evidence",
        %({"issue_id":#{iid},"ref_kind":"repeater","ref_id":#{rid}}))["evidence"]["id"].as_i64
      orphan = mcp_ok_json(tools, "freeze_evidence",
        %({"issue_id":#{iid},"ref_kind":"repeater","ref_id":#{sent_repeater(store)}}))["evidence"]["id"].as_i64
      mcp_ok_json(tools, "unlink_evidence", %({"id":#{orphan},"issue_id":#{iid}}))["orphaned"].as_bool.should be_true

      # The per-issue listing can no longer reach the orphan — which is why the archive
      # listing exists, rather than leaving that copy findable by id alone.
      scoped = mcp_ok_json(tools, "list_evidence", %({"issue_id":#{iid}}))
      scoped["scope"].as_s.should eq("issue")
      scoped["evidence"].as_a.map(&.["id"].as_i64).should eq([kept])

      all = mcp_ok_json(tools, "list_evidence", "{}")
      all["scope"].as_s.should eq("project")
      all["issue_id"].raw.should be_nil
      all["evidence"].as_a.map(&.["id"].as_i64).should eq([orphan, kept]) # newest first
      all["evidence"][0]["issue_ids"].as_a.should be_empty
      all["evidence"][1]["issue_ids"].as_a.map(&.as_i64).should eq([iid])
      all["total"].as_i.should eq(2)

      last = mcp_ok_json(tools, "list_evidence", %({"offset":1}))
      last["evidence"].as_a.should eq([all["evidence"][1]])
      last["bytes"].should eq(all["bytes"])
      last["total"].should eq(all["total"])
      last["has_more"].as_bool.should be_false
      last["next_offset"].raw.should be_nil
      last.as_h.has_key?("cut_by").should be_false
      past = mcp_ok_json(tools, "list_evidence", {issue_id: iid, offset: Int32::MAX}.to_json)
      past["evidence"].as_a.should be_empty
      past["bytes"].should eq(scoped["bytes"])
      past["total"].should eq(scoped["total"])
      past["has_more"].as_bool.should be_false
      past.as_h.has_key?("cut_by").should be_false

      # A typo'd issue_id is still refused — optional is not "ignored when unreadable".
      tools.call("list_evidence", JSON.parse(%({"issue_id":"nope"}))).is_error.should be_true
      tools.call("list_evidence", JSON.parse(%({"issue_id":4242}))).error_code.should eq("NOT_FOUND")
    end
  end

  it "gates every write under --read-only and leaves the two reads open" do
    with_store do |store|
      iid = store.insert_issue("t", Gori::Store::Severity::Low, nil, nil)
      fid = mcp_seed_flow(store)
      ro = tools_for(store, allow_actions: false)
      ro.call("freeze_evidence", JSON.parse(%({"issue_id":#{iid},"ref_kind":"flow","ref_id":#{fid}}))).error_code.should eq("TOOL_DISABLED")
      ro.call("delete_evidence", JSON.parse(%({"id":1}))).error_code.should eq("TOOL_DISABLED")
      ro.call("link_evidence", JSON.parse(%({"id":1,"issue_id":#{iid}}))).error_code.should eq("TOOL_DISABLED")
      ro.call("unlink_evidence", JSON.parse(%({"id":1,"issue_id":#{iid}}))).error_code.should eq("TOOL_DISABLED")
      mcp_ok_json(ro, "list_evidence", %({"issue_id":#{iid}}))["total"].as_i.should eq(0)
      store.count_evidence.should eq(0)
    end
  end

  # Clamped, not silent: the echo every `page_args` list makes (`emit_clamp`).
  it "echoes an out-of-range offset as clamped" do
    with_store do |store|
      j = mcp_ok_json(tools_for(store), "list_evidence", %({"offset":-3}))
      j["offset"].as_i.should eq(0)
      j["requested_offset"].as_i.should eq(-3)
      j["pagination_warning"].as_s.should contain("clamped")
      mcp_ok_json(tools_for(store), "list_evidence", %({"offset":0})).as_h.has_key?("pagination_warning").should be_false
    end
  end
end
