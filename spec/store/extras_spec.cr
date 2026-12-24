require "../support/store"
require "../../src/gori/cvss"

describe "Gori::Store scope rules + settings (v3)" do
  it "persists scope rules" do
    with_store do |store|
      store.scope_rules.should be_empty
      store.add_scope_rule("include", "host", "acme.test")
      store.add_scope_rule("include", "host", "acme.test") # UNIQUE(kind,type,pattern) → no dup
      store.add_scope_rule("exclude", "regex", "\\.png$")
      rows = store.scope_rules
      rows.map { |(_, kind, mt, pat)| {kind, mt, pat} }.should eq([
        {"include", "host", "acme.test"},
        {"exclude", "regex", "\\.png$"},
      ])
      store.remove_scope_rule(rows.first[0]) # by id
      store.scope_rules.map { |(_, _, _, pat)| pat }.should eq(["\\.png$"])
    end
  end

  it "persists settings" do
    with_store do |store|
      store.setting("scope_enabled").should be_nil
      store.set_setting("scope_enabled", "1")
      store.setting("scope_enabled").should eq("1")
      store.set_setting("scope_enabled", "0") # upsert
      store.setting("scope_enabled").should eq("0")
    end
  end

  it "deletes a setting so it reads nil again (project network override clear)" do
    with_store do |store|
      store.set_setting("net.bind_port", "9100")
      store.setting("net.bind_port").should eq("9100")
      store.delete_setting("net.bind_port")
      store.setting("net.bind_port").should be_nil
      store.delete_setting("net.bind_port") # deleting an absent key is a no-op
      store.setting("net.bind_port").should be_nil
    end
  end
end

describe "Gori::Store h2 raw frame log (v5)" do
  it "records a connection and its frames, read back in order" do
    with_store do |store|
      conn = store.insert_h2_connection("acme.test", 443, "h2")
      store.insert_h2_frame(conn, "out", 0x1_u8, 0x4_u8, 1_u32, "hdrblock".to_slice) # HEADERS
      store.insert_h2_frame(conn, "in", 0x0_u8, 0x1_u8, 1_u32, "body".to_slice)      # DATA END_STREAM
      store.flush                                                                    # h2 frames are fire-and-forget — barrier before reading them back

      store.count_h2_frames(conn).should eq(2)
      frames = store.h2_frames(conn)
      frames.size.should eq(2)
      frames[0].direction.should eq("out")
      frames[0].type.should eq(1)
      frames[0].stream_id.should eq(1)
      frames[0].length.should eq("hdrblock".bytesize)
      String.new(frames[0].payload).should eq("hdrblock")
      frames[1].direction.should eq("in")
      frames[1].type.should eq(0)
      # DATA (type 0) payloads are NOT persisted — they duplicate flows.request_body/
      # response_body byte-for-byte. The frame log keeps only the metadata + the TRUE byte
      # count in `length` (what the detail-view timeline renders); the payload is emptied.
      frames[1].length.should eq("body".bytesize)
      frames[1].payload.size.should eq(0)
    end
  end

  it "h2_frames(limit) returns the MOST RECENT n frames ascending; count is the full total" do
    with_store do |store|
      conn = store.insert_h2_connection("acme.test", 443, "h2")
      # HEADERS (0x1), not DATA — DATA payloads are dropped on write (dedup), so this window
      # test asserts on retained non-DATA payloads to prove ordering, not the dedup rule.
      10.times { |i| store.insert_h2_frame(conn, "out", 0x1_u8, 0x0_u8, 1_u32, "f#{i}".to_slice) }
      store.flush
      store.count_h2_frames(conn).should eq(10)                           # full count regardless of the window
      win = store.h2_frames(conn, 3)                                      # bounded to the latest 3
      win.map { |f| String.new(f.payload) }.should eq(["f7", "f8", "f9"]) # newest tail, ascending
      store.h2_frames(conn).size.should eq(10)                            # nil limit = all (unchanged)

      metadata = store.h2_frames(conn, 3, include_payload: false)
      metadata.map(&.id).should eq(win.map(&.id))
      metadata.map(&.length).should eq([2, 2, 2])
      metadata.all?(&.payload.empty?).should be_true
    end
  end

  it "h2_frame_window brings a held window up to date, and answers nil when it still stands" do
    with_store do |store|
      conn = store.insert_h2_connection("acme.test", 443, "h2")
      other = store.insert_h2_connection("other.test", 443, "h2")
      add = ->(n : Int32) do
        n.times do
          store.insert_h2_frame(conn, "out", 0x1_u8, 0x0_u8, 1_u32, "x".to_slice)
          store.insert_h2_frame(other, "out", 0x1_u8, 0x0_u8, 1_u32, "y".to_slice)
        end
        store.flush
      end
      same = ->(win : {Array(Gori::Store::H2Frame), Int32}) do
        win[0].map(&.id).should eq(store.h2_frames(conn, 5).map(&.id))
        win[1].should eq(store.count_h2_frames(conn))
      end
      add.call(3)
      win = store.h2_frame_window(conn, 5).not_nil!
      same.call(win)
      store.h2_frame_window(conn, 5, held: win[0], held_total: win[1]).should be_nil
      # Below the cap, over it, and by more than a whole window at once.
      {1, 3, 9}.each do |n|
        add.call(n)
        win = store.h2_frame_window(conn, 5, held: win[0], held_total: win[1]).not_nil!
        same.call(win)
      end
      # Old frames went away, alone and together with new ones: the window is read again.
      store.@db.exec("DELETE FROM h2_frames WHERE id = ?", win[0].first.id)
      win = store.h2_frame_window(conn, 5, held: win[0], held_total: win[1]).not_nil!
      same.call(win)
      store.@db.exec("DELETE FROM h2_frames WHERE id = ?", win[0].first.id)
      add.call(2)
      win = store.h2_frame_window(conn, 5, held: win[0], held_total: win[1]).not_nil!
      same.call(win)
      store.h2_frame_window(conn + 100, 5).should eq({[] of Gori::Store::H2Frame, 0})
    end
  end

  it "ws_messages(limit) returns the most recent n messages ascending; count is the full total" do
    with_store do |store|
      fid = 1_i64
      8.times { |i| store.insert_ws_message(fid, "out", 1, "m#{i}".to_slice) }
      store.flush
      store.count_ws_messages(fid).should eq(8)
      store.ws_messages(fid, 2).map { |m| String.new(m.payload) }.should eq(["m6", "m7"])
      store.ws_messages(fid).size.should eq(8)
    end
  end
end

describe "Gori::Store match rules (v4)" do
  it "creates, lists, toggles, and deletes rules" do
    with_store do |store|
      store.match_rules.should be_empty
      id = store.insert_rule(Gori::Store::RuleTarget::Response, Gori::Store::RulePart::Head, "Server: nginx", "Server: gori")
      body_id = store.insert_rule(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Body, "secret", "")

      rules = store.match_rules
      rules.size.should eq(2)
      first = store.match_rules.find!(&.id.==(id))
      first.target.should eq(Gori::Store::RuleTarget::Response)
      first.part.should eq(Gori::Store::RulePart::Head)
      first.pattern.should eq("Server: nginx")
      first.replacement.should eq("Server: gori")
      first.enabled?.should be_true
      # the body rule round-trips its part (V30 column)
      store.match_rules.find!(&.id.==(body_id)).part.should eq(Gori::Store::RulePart::Body)

      store.set_rule_enabled(id, false)
      store.match_rules.find!(&.id.==(id)).enabled?.should be_false

      store.delete_rule(id)
      store.match_rules.map(&.pattern).should eq(["secret"])
    end
  end
end

describe "Gori::Store issues (v3)" do
  it "creates, reads, updates, counts, and deletes issues" do
    with_store do |store|
      store.count_issues.should eq(0)
      id = store.insert_issue("Reflected XSS on /search", Gori::Store::Severity::High, "acme.test", 42_i64)
      store.insert_issue("Verbose error", Gori::Store::Severity::Low, "acme.test", nil)

      store.count_issues.should eq(2)
      f = store.get_issue(id).not_nil!
      f.title.should eq("Reflected XSS on /search")
      f.severity.should eq(Gori::Store::Severity::High)
      f.host.should eq("acme.test")
      f.flow_id.should eq(42)
      f.notes.should eq("")

      # ordered by severity desc
      store.issues.first.id.should eq(id)

      store.update_issue(id, severity: Gori::Store::Severity::Critical, notes: "PoC: <script>…")
      updated = store.get_issue(id).not_nil!
      updated.severity.should eq(Gori::Store::Severity::Critical)
      updated.notes.should eq("PoC: <script>…")

      store.delete_issue(id)
      store.count_issues.should eq(1)
      store.get_issue(id).should be_nil
    end
  end
end

private def req_for(target : String, host = "acme.test")
  Gori::Store::CapturedRequest.new(
    created_at: 1_000_i64, scheme: "http", host: host, port: 80,
    method: "GET", target: target, http_version: "HTTP/1.1",
    head: "GET #{target} HTTP/1.1\r\nHost: #{host}\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy)
end

private def respond(store, id : Int64, status : Int32)
  store.update_response(Gori::Store::CapturedResponse.new(
    flow_id: id, status: status, head: "HTTP/1.1 #{status}\r\n\r\n".to_slice, body: nil))
end

describe "Gori::Store project-tab aggregates (AT A GLANCE viz)" do
  it "groups flow counts by status and state" do
    with_store do |store|
      respond(store, store.insert_flow(req_for("/a")), 200)
      respond(store, store.insert_flow(req_for("/b")), 200)
      respond(store, store.insert_flow(req_for("/c")), 404)
      respond(store, store.insert_flow(req_for("/d")), 503)
      store.insert_flow(req_for("/pending")) # no response → status stays nil
      # A dropped request and a failed one have no status either; a response cut mid-body has.
      [{0, Gori::Store::FlowState::Aborted}, {0, Gori::Store::FlowState::Error}, {200, Gori::Store::FlowState::Aborted}].each do |(status, state)|
        store.update_response(Gori::Store::CapturedResponse.new(
          flow_id: store.insert_flow(req_for("/#{state}/#{status}")), status: status, head: Bytes.empty, body: nil, state: state))
      end
      store.flush

      counts = store.flow_status_counts.to_h { |(status, state, n)| { {status, state}, n } }
      counts[{200, Gori::Store::FlowState::Complete}].should eq(2)
      counts[{404, Gori::Store::FlowState::Complete}].should eq(1)
      counts[{503, Gori::Store::FlowState::Complete}].should eq(1)
      counts[{nil, Gori::Store::FlowState::Pending}].should eq(1)
      counts[{0, Gori::Store::FlowState::Aborted}].should eq(1)
      counts[{0, Gori::Store::FlowState::Error}].should eq(1)
      counts[{200, Gori::Store::FlowState::Aborted}].should eq(1)
      counts.size.should eq(7)
    end
  end

  it "returns an empty status breakdown for a fresh store" do
    with_store do |store|
      store.flow_status_counts.should be_empty
    end
  end

  it "tallies issues by severity into a 5-slot array (0=Info .. 4=Critical)" do
    with_store do |store|
      store.insert_issue("crit", Gori::Store::Severity::Critical, "acme.test", nil)
      store.insert_issue("high a", Gori::Store::Severity::High, "acme.test", nil)
      store.insert_issue("high b", Gori::Store::Severity::High, "acme.test", nil)
      store.insert_issue("info", Gori::Store::Severity::Info, "acme.test", nil)
      store.flush

      f = store.issues_severity_counts
      f[0].should eq(1) # info
      f[2].should eq(0) # medium (none)
      f[3].should eq(2) # high
      f[4].should eq(1) # critical
    end
  end
end

# #408: abandon_pending! finalises orphaned in-flight Pending rows to Error on session
# start/stop, but an `import --urls`/`--oas` reference is stored Pending with a nil response ON
# PURPOSE and will never be sent. It must be left alone, not corrupted into a fake network error.
private def abandon_req(target : String) : Gori::Store::CapturedRequest
  Gori::Store::CapturedRequest.new(
    created_at: 1_i64, scheme: "http", host: "h.test", port: 80,
    method: "GET", target: target, http_version: "HTTP/1.1",
    head: "GET #{target} HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy)
end

describe "Gori::Store#abandon_pending! and imported reference placeholders" do
  it "abandons an orphaned in-flight flow but not an unsent import placeholder" do
    with_store do |store|
      # An in-flight proxy capture (request in, response never arrived).
      inflight = store.insert_flow(abandon_req("/in-flight"))
      # An import reference: a Pending row with a nil response, stored unsent.
      store.insert_import_batch([{abandon_req("/imported-ref"), nil.as(Gori::Store::CapturedResponse?)}])
      imported = store.get_flow(inflight + 1).not_nil!.row.id

      store.abandon_pending!("orphaned by a previous session")

      store.get_flow(inflight).not_nil!.row.state.should eq(Gori::Store::FlowState::Error)
      # The import placeholder stays Pending, with no fabricated error.
      ref = store.get_flow(imported).not_nil!
      ref.row.state.should eq(Gori::Store::FlowState::Pending)
      ref.error.should be_nil
    end
  end
end
