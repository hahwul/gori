require "../spec_helper"

# `Repeater::HistoryRecord` — the opt-in write that `gori run repeater send --record-history`
# (and any future TUI verb) uses to enter a workbench send into History (#749).
private def plan_for(raw : String) : Gori::Repeater::Plan
  Gori::Repeater::Plan.build(
    Gori::Repeater::PlanOptions.new([raw.to_slice], default_target: "http://t.test"),
    ungated_outbound)
end

private def result_for(head : String, body : String?) : Gori::Repeater::Result
  h = head.to_slice
  resp = Gori::Proxy::Codec::Http1.parse_response_head(h)
  Gori::Repeater::Result.new(h, body.try(&.to_slice), resp, 4200_i64)
end

describe Gori::Repeater::HistoryRecord do
  it "records the request + response as one flow whose columns match the head" do
    with_store do |store|
      plan = plan_for("POST /login HTTP/1.1\r\nHost: t.test\r\nContent-Length: 5\r\n\r\nhello")
      result = result_for("HTTP/1.1 201 Created\r\nContent-Length: 2\r\n\r\n", "ok")
      id = Gori::Repeater::HistoryRecord.record(store, plan, result, created_at: 123_i64,
        wire: plan.wire_bytes, surface: Gori::FlowSource::Surface::Cli)
      id.should be > 0

      detail = store.get_flow(id).not_nil!
      detail.row.method.should eq("POST")
      detail.row.target.should eq("/login")
      detail.row.host.should eq("t.test")
      detail.row.status.should eq(201)
      detail.response_body_truncated?.should be_false
      # The row says gori sent it, through which surface, and from which repeater session —
      # without which it is indistinguishable from traffic the target's client produced.
      detail.row.source.should eq(Gori::FlowSource::Kind::Repeater)
      detail.row.source_surface.should eq(Gori::FlowSource::Surface::Cli)
      detail.row.sent_by_gori?.should be_true
      String.new(detail.request_body.not_nil!).should eq("hello")
    end
  end

  # The row must be the request the SOCKET got, not the draft the send seam started from.
  # `Sender#send`'s two passes — the `$NAME` binding pass and the active session slot's header
  # overlay — used to run out of sight inside it, so a send made under a slot was recorded
  # WITHOUT the identity header it went out with: replay that flow, or fuzz/scan from it, and
  # the credential gori actually used is nowhere in the evidence.
  it "records the bytes the send seam produced, not the pre-overlay draft" do
    with_store do |store|
      slots = Gori::SessionSlots.load(store)
      slots.save([Gori::SessionSlot.new("admin", set_headers: [{"Authorization", "Bearer ADMIN-TOKEN"}])])
      bindings = Gori::Bindings.load(store, slots)
      slots.activate("admin")
      previous = Gori::Env.layer
      Gori::Env.layer = bindings
      begin
        plan = plan_for("GET /me HTTP/1.1\r\nHost: t.test\r\n\r\n")
        wire = plan.wire_bytes
        String.new(wire).should contain("Authorization: Bearer ADMIN-TOKEN")
        # The draft it came from does not carry it — the two are different bytes, which is
        # exactly why the recorder must be handed the wire.
        String.new(plan.bytes).should_not contain("Authorization")

        result = result_for("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n", "ok")
        id = Gori::Repeater::HistoryRecord.record(store, plan, result, created_at: 7_i64, wire: wire,
          surface: Gori::FlowSource::Surface::Cli)
        detail = store.get_flow(id).not_nil!
        String.new(detail.request_head).should eq(String.new(wire))
      ensure
        Gori::Env.layer = previous
        slots.activate(nil)
      end
    end
  end

  # A saved session holds the draft, so the slot still applies per send; but its response is the
  # one THIS send got. Under an active slot the draft names another identity, so the row that
  # keeps the answer keeps the bytes that earned it.
  it "saves the sent bytes as the session's request only under an active slot" do
    with_store do |store|
      slots = Gori::SessionSlots.load(store)
      slots.save([Gori::SessionSlot.new("bob", set_headers: [{"Cookie", "s=BOB"}])])
      previous = Gori::Env.layer
      Gori::Env.layer = Gori::Bindings.load(store, slots)
      begin
        plan = plan_for("GET /me HTTP/1.1\r\nHost: t.test\r\nCookie: s=ALICE\r\n\r\n")
        plan.replay_request(plan.wire_bytes).should eq(plan.bytes)
        slots.activate("bob")
        saved = String.new(plan.replay_request(plan.wire_bytes))
        saved.should contain("Cookie: s=BOB")
        saved.should_not contain("ALICE")
      ensure
        slots.activate(nil)
        Gori::Env.layer = previous
      end
    end
  end

  # #1423: a line `split(' ')` cannot frame is filed the way the proxy files it — the verbatim
  # line as the target, no version — not as a plausible `/a` and a version of `b`.
  it "files an unframable request line as the verbatim line with no version" do
    with_store do |store|
      plan = plan_for("POST /a b HTTP/1.1\r\nHost: t.test\r\n\r\n")
      result = result_for("HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\n\r\n", nil)
      id = Gori::Repeater::HistoryRecord.record(store, plan, result, created_at: 1_i64,
        wire: plan.wire_bytes, surface: Gori::FlowSource::Surface::Cli)
      detail = store.get_flow(id).not_nil!
      detail.row.method.should eq("POST")
      detail.row.target.should eq("POST /a b HTTP/1.1")
      detail.http_version.should eq("")
      String.new(detail.request_head).should start_with("POST /a b HTTP/1.1\r\n")
    end
  end

  # Over h2 the wire carried `:path: /a b`, not an h1 line, so that is what the row files.
  it "files an h2 send's target as the :path it went out with" do
    with_store do |store|
      opts = Gori::Repeater::PlanOptions.new(["POST /a b HTTP/1.1\r\nHost: t.test\r\n\r\n".to_slice],
        default_target: "https://t.test")
      opts.http2 = true
      plan = Gori::Repeater::Plan.build(opts, ungated_outbound)
      result = result_for("HTTP/2 400\r\n\r\n", nil)
      id = Gori::Repeater::HistoryRecord.record(store, plan, result, created_at: 1_i64,
        wire: plan.wire_bytes, surface: Gori::FlowSource::Surface::Cli)
      detail = store.get_flow(id).not_nil!
      detail.row.target.should eq("/a b")
      detail.http_version.should eq("HTTP/2")
    end
  end

  it "records an errored send as an Error flow" do
    with_store do |store|
      plan = plan_for("GET /x HTTP/1.1\r\nHost: t.test\r\n\r\n")
      failed = Gori::Repeater::Result.new(Bytes.new(0), nil, nil, 100_i64, "connection refused")
      id = Gori::Repeater::HistoryRecord.record(store, plan, failed, created_at: 1_i64,
        wire: plan.wire_bytes, surface: Gori::FlowSource::Surface::Cli)
      store.get_flow(id).not_nil!.row.state.error?.should be_true
    end
  end

  # #1631: `gori run send --record-history` files a stream gori stopped at its bound the way
  # MCP `send_request` does — a Complete flow — while a body the origin cut short stays an Error.
  it "records a bounded event stream as Complete and a cut-short body as Error" do
    with_store do |store|
      plan = plan_for("GET /events HTTP/1.1\r\nHost: t.test\r\n\r\n")
      head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n".to_slice
      resp = Gori::Proxy::Codec::Http1.parse_response_head(head)
      {"events" => true, nil => false}.each do |bounded, complete|
        result = Gori::Repeater::Result.new(head, "data: 1\n\n".to_slice, resp, 100_i64,
          incomplete: true, bounded: bounded)
        id = Gori::Repeater::HistoryRecord.record(store, plan, result, created_at: 1_i64,
          wire: plan.wire_bytes, surface: Gori::FlowSource::Surface::Cli)
        detail = store.get_flow(id).not_nil!
        detail.row.state.complete?.should eq(complete)
        detail.response_body_truncated?.should be_true
      end
    end
  end

  # The Repeater shows `+0.412s` per event; the row it records keeps the same times (#1631).
  it "records an event stream's arrival times on the flow" do
    with_store do |store|
      plan = plan_for("GET /events HTTP/1.1\r\nHost: t.test\r\n\r\n")
      head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n".to_slice
      result = Gori::Repeater::Result.new(head, "data: 1\n\ndata: 2\n\n".to_slice,
        Gori::Proxy::Codec::Http1.parse_response_head(head), 100_i64, event_times: [5_i64, 412_005_i64])
      id = Gori::Repeater::HistoryRecord.record(store, plan, result, created_at: 1_i64,
        wire: plan.wire_bytes, surface: Gori::FlowSource::Surface::Cli)
      store.get_flow(id).not_nil!.event_times.should eq([5_i64, 412_005_i64])
    end
  end

  # An `--apply-rules` send recorded the rewritten bytes with no trace of the rule, while the
  # same rule on the proxy path names itself on the flow and keeps what it replaced.
  it "records which rules rewrote an apply_rules send, and the bytes they replaced" do
    with_store do |store|
      rule = Gori::Store::MatchRule.new(7_i64, true, Gori::Store::RuleTarget::Request,
        Gori::Store::RulePart::Body, "hello", "howdy")
      plan, _ = Gori::Repeater::RequestRules.apply(
        plan_for("POST /login HTTP/1.1\r\nHost: t.test\r\nContent-Length: 5\r\n\r\nhello"),
        Gori::Rules.new(store, [rule]))
      id = Gori::Repeater::HistoryRecord.record(store, plan, result_for("HTTP/1.1 200 OK\r\n\r\n", nil),
        created_at: 1_i64, wire: plan.wire_bytes, surface: Gori::FlowSource::Surface::Cli)
      store.flush
      store.get_flow(id).not_nil!.row.rewritten_by.not_nil!.map(&.id).should eq([7_i64])
      _, body = store.rewrite_original(id, Gori::Store::RuleTarget::Request).not_nil!
      String.new(body.not_nil!).should eq("hello")
    end
  end

  # `GET http://evil.test/x` sent to `http://t.test` went to t.test; the row's url, QL `url:`
  # and the scope lens must say so, while the head keeps the line the operator wrote (P7).
  it "files an absolute-form send under the authority gori dialled" do
    with_store do |store|
      plan = plan_for("GET http://evil.test/x HTTP/1.1\r\nHost: evil.test\r\n\r\n")
      id = Gori::Repeater::HistoryRecord.record(store, plan, result_for("HTTP/1.1 200 OK\r\n\r\n", nil),
        created_at: 1_i64, wire: plan.wire_bytes, surface: Gori::FlowSource::Surface::Cli)
      d = store.get_flow(id).not_nil!
      d.row.url.should eq("http://t.test/x")
      String.new(d.request_head).should start_with("GET http://evil.test/x HTTP/1.1\r\n")
      store.search(Gori::QL.parse("url:t.test"), 10).map(&.id).should contain(id)
    end
  end

  it "records a field-native send with no :authority under a Host that re-parses" do
    with_store do |store|
      {"https://[::1]:8443" => "Host: [::1]:8443\r\n", "https://t.test" => "Host: t.test\r\n"}.each do |target, host|
        opts = Gori::Repeater::PlanOptions.new([] of Bytes, default_target: target)
        opts.h2_fields = [{":method", "GET"}, {":scheme", "https"}, {":path", "/x"}]
        plan = Gori::Repeater::Plan.build(opts, ungated_outbound)
        id = Gori::Repeater::HistoryRecord.record(store, plan, result_for("HTTP/2 200\r\n\r\n", nil),
          created_at: 1_i64, wire: plan.wire_bytes, surface: Gori::FlowSource::Surface::Cli)
        String.new(store.get_flow(id).not_nil!.request_head).should contain(host)
      end
    end
  end

  # An SSH banner where a status line belonged is the finding; the Error row keeps its bytes.
  it "keeps the bytes of a response head gori could not frame" do
    with_store do |store|
      plan = plan_for("GET /x HTTP/1.1\r\nHost: t.test\r\n\r\n")
      got = "SSH-2.0-OpenSSH_9.6\r\n".to_slice
      r = Gori::Repeater::Result.new(got, nil, nil, 5_i64, "response head truncated from t.test:80", true, delivered: true)
      id = Gori::Repeater::HistoryRecord.record(store, plan, r, created_at: 1_i64, wire: plan.wire_bytes,
        surface: Gori::FlowSource::Surface::Cli)
      d = store.get_flow(id).not_nil!
      d.row.state.error?.should be_true
      String.new(d.response_head.not_nil!).should eq("SSH-2.0-OpenSSH_9.6\r\n")
    end
  end

  # Over h2 the text is the encoder's input: `Host:` becomes `:authority` and names go out
  # lowercase. The row holds what the stream carried, as MCP `send_request` records it.
  it "records an h2 text send as the fields H2Engine encoded" do
    with_store do |store|
      opts = Gori::Repeater::PlanOptions.new(["GET /a HTTP/1.1\r\nX-Up: 1\r\n\r\n".to_slice],
        default_target: "https://t.test")
      opts.http2 = true
      plan = Gori::Repeater::Plan.build(opts, ungated_outbound)
      id = Gori::Repeater::HistoryRecord.record(store, plan, result_for("HTTP/2 200\r\n\r\n", nil),
        created_at: 1_i64, wire: plan.wire_bytes, surface: Gori::FlowSource::Surface::Cli)
      String.new(store.get_flow(id).not_nil!.request_head)
        .should eq("GET /a HTTP/2\r\nHost: t.test\r\nx-up: 1\r\n\r\n")
    end
  end
end
