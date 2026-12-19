require "../spec_helper"
require "../support/fake_host"
require "../support/memory_backend"
require "file_utils"

include Gori::Tui

# HTTP/3 in the TUI (#825): the Protocol… row that puts a Repeater or Fuzzer tab on it, the
# labels that say so, the seeds that start there from an HTTP/3 capture, the saved session that
# keeps it, and the refusals that say why not. `^V` keeps its h1 ⇄ h2 meaning throughout.

private H3_CA_ROOT = File.tempname("gori-h3-tui-ca")
Spec.after_suite { FileUtils.rm_rf(H3_CA_ROOT) }

private def with_h3_session(&)
  root = File.tempname("gori-h3-tui")
  Dir.mkdir_p(root)
  project = Gori::ProjectRegistry.new(root).temp("h3")
  session = Gori::Session.open(Gori::Config.new(listen: "127.0.0.1", port: 0),
    Gori::Proxy::Tls::CertAuthority.load_or_create(H3_CA_ROOT), Gori::Verbs.registry, project)
  begin
    yield session, FakeHost.new(session, :repeater)
  ensure
    session.close
    FileUtils.rm_rf(root) if Dir.exists?(root)
  end
end

private H3_REQUEST   = "GET /h3 HTTP/1.1\r\nHost: h3.test\r\n\r\n"
private WS_HANDSHAKE = "GET /socket HTTP/1.1\r\nHost: ws.test\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
                       "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"

# A flow captured over HTTP/3: the head is the proxy's synthesized HTTP/1-shaped projection.
private def insert_h3_flow(store : Gori::Store, path : String = "/h3") : Int64
  store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: 1_i64, scheme: "https", host: "h3.test", port: 443,
    method: "GET", target: "#{path}?q=1", http_version: "HTTP/3",
    head: "GET #{path}?q=1 HTTP/3\r\nHost: h3.test\r\nCookie: a=1\r\n\r\n".to_slice, body: nil,
    source: Gori::FlowSource::Kind::Proxy))
end

private def first_line(text : String) : String
  text.lines.first
end

describe "HTTP/3 in the Repeater view" do
  it "toggle_http3 puts the tab on HTTP/3, turns HTTP/2 off and rewrites the version token" do
    view = RepeaterView.new
    view.load_blank
    view.toggle_http2.should be_true
    first_line(view.request_text).should end_with("HTTP/2")

    view.toggle_http3.should be_true
    view.http3?.should be_true
    view.http2?.should be_false
    first_line(view.request_text).should end_with("HTTP/3")
    view.field_framed?.should be_true

    view.toggle_http3.should be_false # off goes back to HTTP/1.1, not to HTTP/2
    view.http2?.should be_false
    first_line(view.request_text).should end_with("HTTP/1.1")
  end

  it "^V on an HTTP/3 tab leaves HTTP/3 for HTTP/1.1" do
    view = RepeaterView.new
    view.load_blank
    view.toggle_http3
    view.toggle_http2.should be_false
    view.http3?.should be_false
    view.http2?.should be_false
    first_line(view.request_text).should end_with("HTTP/1.1")
  end

  it "names HTTP/3 on the transport chip and in the status" do
    view = RepeaterView.new
    view.load_blank
    view.toggle_http3
    view.transport_label.should eq("HTTP/3")
    view.transport_status.should eq("transport: HTTP/3 (h3)")
    rect = Rect.new(0, 0, 100, 24)
    b = MemoryBackend.new(rect.w, rect.h)
    view.render(Screen.new(b), rect)
    row = b.row(rect.y)
    row.should contain(" HTTP/3 ")
    view.chrome_hit(rect, row.index(" HTTP/3 ").not_nil! + 1, rect.y).should eq(:transport)
  end

  it "keeps the send group and the version downgrade off an HTTP/3 tab, as on HTTP/2" do
    view = RepeaterView.new
    view.load_blank
    view.toggle_http3
    view.group_sendable?.should be_false
    view.downgrade_h2_request_lines(group: false).should be_false
    first_line(view.request_text).should end_with("HTTP/3")
  end

  it "writes http3 into the ui_state snapshot MCP reads" do
    view = RepeaterView.new
    view.load_blank
    view.toggle_http3
    snap = JSON.parse(JSON.build { |j| j.object { view.write_mcp_fields(j) } })
    snap["http3"].as_bool.should be_true
    snap["http2"].as_bool.should be_false
  end

  it "seeds an HTTP/3 capture onto HTTP/3" do
    with_store do |store|
      view = RepeaterView.new
      view.load(store.get_flow(insert_h3_flow(store)).not_nil!)
      view.http3?.should be_true
      view.http2?.should be_false
      view.transport_label.should eq("HTTP/3")
    end
  end

  it "refuses the toggle on a WebSocket and a gRPC tab" do
    with_store do |store|
      gid = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "https", host: "api.test", port: 443,
        method: "POST", target: "/demo.Greeter/SayHello", http_version: "HTTP/2",
        head: "POST /demo.Greeter/SayHello HTTP/2\r\nHost: api.test\r\ncontent-type: application/grpc\r\n\r\n".to_slice,
        body: Bytes[0x00, 0x00, 0x00, 0x00, 0x00], source: Gori::FlowSource::Kind::Proxy))
      gview = RepeaterView.new
      gview.load_grpc(store.get_flow(gid).not_nil!)
      gview.toggle_http3.should be_false
      gview.http2?.should be_true

      wview = RepeaterView.new
      wview.restore("https://ws.test", WS_HANDSHAKE, false, false)
      wview.toggle_http3.should be_false
      wview.http3?.should be_false
    end
  end
end

# The status row cannot fit the CLI sentence. A build without the libraries says so and
# does not flip the tab; a linked build names the transport it just selected.
private H3_UNBUILT_STATUS = "HTTP/3 is not built into this gori (-Dwithout_http3)"

describe "HTTP/3 in the Repeater controller" do
  it "turns HTTP/3 on from the Protocol… row and says so" do
    with_h3_session do |session, host|
      session.store.insert_repeater("https://h3.test", H3_REQUEST.to_slice, false, true, nil, 0)
      ctl = RepeaterController.new(host)
      ctl.repeater_toggle_http3
      {% if flag?(:without_http3) %}
        ctl.current_view.not_nil!.http3?.should be_false
        host.statuses.last.should eq(H3_UNBUILT_STATUS)
      {% else %}
        ctl.current_view.not_nil!.http3?.should be_true
        host.statuses.last.should eq("transport: HTTP/3 (h3)")
      {% end %}
    end
  end

  it "allows HTTP/3 over an http:// target but says the target needs https" do
    with_h3_session do |session, host|
      session.store.insert_repeater("http://h3.test", H3_REQUEST.to_slice, false, true, nil, 0)
      ctl = RepeaterController.new(host)
      ctl.repeater_toggle_http3
      {% if flag?(:without_http3) %}
        ctl.current_view.not_nil!.http3?.should be_false
        host.statuses.last.should eq(H3_UNBUILT_STATUS)
      {% else %}
        ctl.current_view.not_nil!.http3?.should be_true
        host.statuses.last.should eq("transport: HTTP/3 (h3) — the target needs https")
      {% end %}
    end
  end

  it "refuses HTTP/3 on a WebSocket tab with the reason" do
    with_h3_session do |session, host|
      session.store.insert_repeater("https://ws.test", WS_HANDSHAKE.to_slice, false, false, nil, 0)
      ctl = RepeaterController.new(host)
      ctl.current_view.not_nil!.ws_content?.should be_true
      ctl.repeater_toggle_http3
      ctl.current_view.not_nil!.http3?.should be_false
      host.statuses.last.should contain("RFC 9220")
    end
  end

  it "refuses HTTP/3 on a gRPC tab with the fixed-transport sentence" do
    with_h3_session do |session, host|
      gid = session.store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "https", host: "api.test", port: 443,
        method: "POST", target: "/demo.Greeter/SayHello", http_version: "HTTP/2",
        head: "POST /demo.Greeter/SayHello HTTP/2\r\nHost: api.test\r\ncontent-type: application/grpc\r\n\r\n".to_slice,
        body: Bytes[0x00, 0x00, 0x00, 0x00, 0x00], source: Gori::FlowSource::Kind::Proxy))
      ctl = RepeaterController.new(host)
      ctl.repeater_flow(gid)
      ctl.current_view.not_nil!.grpc_mode?.should be_true
      ctl.repeater_toggle_http3
      ctl.current_view.not_nil!.http3?.should be_false
      host.statuses.last.should eq("transport is fixed for gRPC flows (h2 by specification)")
    end
  end

  it "saves the choice and restores it on the next open" do
    {% if flag?(:without_http3) %}
      pending!("HTTP/3 is not built in, so the Protocol row cannot select it")
    {% else %}
      with_h3_session do |session, host|
        session.store.insert_repeater("https://h3.test", H3_REQUEST.to_slice, false, true, nil, 0)
        ctl = RepeaterController.new(host)
        ctl.repeater_toggle_http3
        ctl.save_current_repeater.should be_true
        row = session.store.repeaters.first
        row.http3?.should be_true
        row.http2?.should be_false
        String.new(row.request).should start_with("GET /h3 HTTP/3")

        reopened = RepeaterController.new(host).current_view.not_nil!
        reopened.http3?.should be_true
        reopened.transport_label.should eq("HTTP/3")
        reopened.dirty?.should be_false # a restored row is not re-saved: it matches itself
        reopened.request_side_matches?(row.target, row.request, row.http2?, row.auto_content_length?,
          row.sni, http3: row.http3?).should be_true
      end
    {% end %}
  end

  it "seeds a tab from an HTTP/3 capture onto HTTP/3 and stores it that way" do
    with_h3_session do |session, host|
      id = insert_h3_flow(session.store)
      ctl = RepeaterController.new(host)
      ctl.repeater_flow(id)
      ctl.current_view.not_nil!.http3?.should be_true
      session.store.repeaters.first.http3?.should be_true
    end
  end

  it "reports an HTTP/3 send to an http:// target and sends nothing" do
    with_h3_session do |session, host|
      session.store.insert_repeater("http://127.0.0.1:9/", H3_REQUEST.to_slice, false, true, nil, 0, http3: true)
      ctl = RepeaterController.new(host)
      view = ctl.current_view.not_nil!
      view.http3?.should be_true
      ctl.repeater_send
      {% if flag?(:without_http3) %}
        host.statuses.last.should eq("repeater: #{H3_UNBUILT_STATUS}")
      {% else %}
        host.statuses.last.should eq("repeater: HTTP/3 needs https — switch the transport or the target")
      {% end %}
      view.inflight?.should be_false
      view.last_http_response.should be_nil
      session.store.repeaters.first.response_head.should be_nil
    end
  end

  it "names the race transport single-packet h3" do
    {% if flag?(:without_http3) %}
      expect_raises(Gori::Repeater::PlanError, Gori::Proxy::Quic.unavailable_reason) do
        Gori::Repeater::Plan.build(Gori::Repeater::PlanOptions.new([H3_REQUEST.to_slice, H3_REQUEST.to_slice],
          target: "https://h3.test", http3: true), ungated_outbound)
      end
    {% else %}
      plan = Gori::Repeater::Plan.build(Gori::Repeater::PlanOptions.new([H3_REQUEST.to_slice, H3_REQUEST.to_slice],
        target: "https://h3.test", http3: true), ungated_outbound)
      RepeaterController.race_transport(plan).should eq("single-packet h3")
    {% end %}
    plan2 = Gori::Repeater::Plan.build(Gori::Repeater::PlanOptions.new([H3_REQUEST.to_slice, H3_REQUEST.to_slice],
      target: "https://h3.test", http2: true), ungated_outbound)
    RepeaterController.race_transport(plan2).should eq("single-packet h2")
  end
end

describe "HTTP/3 in the Fuzzer" do
  it "toggles HTTP/3, retargets the template and titles the card (h3)" do
    view = FuzzerView.new
    view.load_request("https://h3.test", "GET /?x=1 HTTP/1.1\r\nHost: h3.test\r\n\r\n", true, "")
    view.template_label.should eq("TEMPLATE (h2)")
    view.toggle_http3.should be_true
    view.http3?.should be_true
    view.http2?.should be_false
    view.template_label.should eq("TEMPLATE (h3)")
    first_line(view.template_text).should end_with("HTTP/3")
    view.toggle_http2.should be_false # ^V leaves HTTP/3 for HTTP/1.1
    view.http3?.should be_false
    view.template_label.should eq("TEMPLATE")
    first_line(view.template_text).should end_with("HTTP/1.1")
  end

  it "draws and hit-tests the (h3) title at the same width" do
    view = FuzzerView.new
    view.load_request("https://h3.test", "GET /?x=1 HTTP/1.1\r\nHost: h3.test\r\n\r\n", false, "")
    view.toggle_http3
    rect = Rect.new(0, 0, 120, 30)
    b = MemoryBackend.new(rect.w, rect.h)
    view.render(Screen.new(b), rect)
    (0...rect.h).map { |y| b.row(y) }.join("\n").should contain("TEMPLATE (h3)")
  end

  it "seeds an HTTP/3 capture onto HTTP/3" do
    with_store do |store|
      view = FuzzerView.new
      view.load(store.get_flow(insert_h3_flow(store)).not_nil!)
      view.http3?.should be_true
      view.http2?.should be_false
    end
  end

  it "saves the choice in the session row and its config, and restores it" do
    with_h3_session do |session, host|
      ctl = FuzzerController.new(host)
      ctl.fuzz_from_request("https://h3.test", "GET /?x=1 HTTP/1.1\r\nHost: h3.test\r\n\r\n", false, nil)
      ctl.fuzz_toggle_http3
      {% if flag?(:without_http3) %}
        host.statuses.last.should eq(H3_UNBUILT_STATUS)
        ctl.current_view.not_nil!.http3?.should be_false
      {% else %}
        host.statuses.last.should eq("transport: HTTP/3 (h3)")
        ctl.save_current.should be_true
        rec = session.store.fuzz_sessions.first
        rec.http3?.should be_true
        JSON.parse(rec.config)["http3"]?.try(&.as_bool).should be_true

        reopened = FuzzerController.new(host).current_view.not_nil!
        reopened.http3?.should be_true
        reopened.http2?.should be_false
        reopened.session_side_matches?(session.store.fuzz_sessions.first).should be_true
      {% end %}
    end
  end

  it "says the target needs https when HTTP/3 is turned on over http://" do
    with_h3_session do |_, host|
      ctl = FuzzerController.new(host)
      ctl.fuzz_from_request("http://h3.test", "GET /?x=1 HTTP/1.1\r\nHost: h3.test\r\n\r\n", false, nil)
      ctl.fuzz_toggle_http3
      {% if flag?(:without_http3) %}
        host.statuses.last.should eq(H3_UNBUILT_STATUS)
      {% else %}
        host.statuses.last.should eq("transport: HTTP/3 (h3) — the target needs https")
      {% end %}
    end
  end

  it "reports an HTTP/3 run against an http:// target and sends nothing" do
    with_h3_session do |_, host|
      ctl = FuzzerController.new(host)
      ctl.fuzz_from_request("http://127.0.0.1:9", "GET /?x=§1§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", false, nil,
        http3: true)
      view = ctl.current_view.not_nil!
      view.apply_set(nil, SetSpec.new(:list, "aa"))
      ctl.fuzz_run
      {% if flag?(:without_http3) %}
        host.statuses.last.should eq(H3_UNBUILT_STATUS)
      {% else %}
        host.statuses.last.should eq("HTTP/3 needs https — switch the transport or the target")
      {% end %}
      view.running?.should be_false
      view.result_count.should eq(0)
    end
  end
end

describe "HTTP/3 seeds for the Miner and the Sequencer" do
  it "carries an HTTP/3 capture's protocol into both seeds and their sessions" do
    with_h3_session do |session, host|
      id = insert_h3_flow(session.store)
      mine = MinerController.new(host).build_seed_from_flow(id).not_nil!
      mine.http3.should be_true
      mine.http2.should be_false
      seq = SequencerController.new(host).build_seed_from_flow(id).not_nil!
      seq.http3.should be_true

      mview = MinerView.new
      mview.load(mine.target, mine.request, mine.http2, mine.sni, Gori::Miner::Config.new, http3: mine.http3)
      mview.http3?.should be_true
      sview = SequencerView.new
      sview.load(seq.target, seq.request, seq.http2, seq.sni, Gori::Sequencer::Config.new, http3: seq.http3)
      sview.http3?.should be_true
    end
  end
end

describe "HTTP/3 in the cURL paste preview" do
  it "marks a --http3 request (h3)" do
    CurlPasteOverlay.describe("curl --http3 https://h3.test/x").should eq({"GET https://h3.test/x (h3)", true})
  end
end
