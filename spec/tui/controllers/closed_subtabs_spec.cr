require "../../spec_helper"
require "../../support/fake_host"
require "file_utils"

include Gori::Tui

private CLOSED_CA = File.tempname("gori-closed-ca")
Spec.after_suite { FileUtils.rm_rf(CLOSED_CA) }

private CLOSED_REQ = "GET /login HTTP/1.1\r\nHost: shop.test\r\n\r\n"

private def with_closed_host(&)
  root = File.tempname("gori-closed-ctl")
  Dir.mkdir_p(root)
  project = Gori::ProjectRegistry.new(root).temp("closed")
  session = Gori::Session.open(Gori::Config.new(listen: "127.0.0.1", port: 0),
    Gori::Proxy::Tls::CertAuthority.load_or_create(CLOSED_CA), Gori::Verbs.registry, project)
  begin
    yield FakeHost.new(session), session.store
  ensure
    session.close
    FileUtils.rm_rf(root) if Dir.exists?(root)
  end
end

private def reopen_newest(ctl) : Nil
  ctl.closed_subtabs.reopen(ctl.closed_subtabs.entries.first).should be_true
end

private def close_and_reopen_first(ctl : MinerController | SequencerController) : Nil
  ctl.jump_subtab(0)
  ctl.request_close
  ctl.@host.as(FakeHost).confirms.last[1].should contain("^P → Reopen closed tab brings back the request and config in this window.")
  reopen_newest(ctl)
  ctl.subtab_index.should eq(0)
end

describe ClosedSubtabs do
  it "lists newest first, keeps the last twelve and restores an entry once" do
    closed = ClosedSubtabs.new
    back = [] of Int32
    14.times { |i| closed.remember("tab #{i}", 1_i64) { back << i } }
    closed.entries.map(&.label).should eq((2..13).to_a.reverse!.map { |i| "tab #{i}" })
    older = closed.entries[3]
    closed.reopen(older).should be_true
    closed.reopen(older).should be_false
    back.should eq([10])
    closed.entries.size.should eq(11)
  end

  it "drops the oldest over the size cap, but never the one just closed" do
    closed = ClosedSubtabs.new
    closed.remember("small", 10_i64) { }
    closed.remember("half", ClosedSubtabs::BYTES // 2) { }
    closed.entries.size.should eq(2)
    closed.remember("huge", ClosedSubtabs::BYTES * 2) { }
    closed.entries.map(&.label).should eq(["huge"])
  end
end

describe "Reopen closed tab" do
  it "puts a Repeater tab back in place with its fields, name, tags and answer" do
    with_closed_host do |host, store|
      ids = Array.new(3) { |i| store.insert_repeater("http://h#{i}.test", "GET /#{i} HTTP/1.1\r\nHost: h#{i}.test\r\n\r\n".to_slice, false, i != 1, nil, i, "sni#{i}.test") }
      store.set_repeater_name(ids[1], "orders")
      store.set_repeater_tags(ids[1], "auth idor")
      store.update_repeater_response(ids[1], "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n".to_slice, "ok".to_slice, nil, 1500_i64, request_sha256: "abc")
      ctl = RepeaterController.new(host)
      ctl.jump_subtab(1)
      ctl.request_close
      host.confirms.last[1].should eq("Close repeater “orders”?\n^P → Reopen closed tab brings it back in this window, without its links.")
      store.repeaters.map(&.id).should eq([ids[0], ids[2]])

      reopen_newest(ctl)
      ctl.subtab_index.should eq(1)
      host.statuses.last.should eq("reopened “orders” as a new tab")
      view = ctl.current_view.not_nil!
      {view.target, view.sni_override, view.auto_content_length?, view.name, view.tags}.should eq(
        {"http://h1.test", "sni1.test", false, "orders", ["auth", "idor"]})
      String.new(view.sent_result.not_nil!.body.not_nil!).should eq("ok")

      # …and on disk, in the same order, so a reconcile or a restart shows the same strip.
      rows = store.repeaters_meta
      rows.map(&.target).should eq(["http://h0.test", "http://h1.test", "http://h2.test"])
      rows[1].id.should_not eq(ids[1])
      {rows[1].name, rows[1].tags, rows[1].response_request_sha256}.should eq({"orders", "auth idor", "abc"})
      ctl.reconcile
      ctl.current_view.should be(view)
      ctl.subtab_index.should eq(1)
    end
  end

  it "keeps the source flow of a Repeater tab unless that flow is gone" do
    with_closed_host do |host, store|
      flow = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "http", host: "shop.test", port: 80, method: "GET", target: "/login",
        http_version: "HTTP/1.1", head: CLOSED_REQ.to_slice, source: Gori::FlowSource::Kind::Proxy))
      ctl = RepeaterController.new(host)
      ctl.repeater_flow(flow)
      ctl.request_close
      reopen_newest(ctl)
      store.repeaters.map(&.flow_id).should eq([flow])
      ctl.request_close
      store.delete_flow(flow)
      reopen_newest(ctl)
      store.repeaters.map(&.flow_id).should eq([nil])
    end
  end

  it "puts back every marked tab, the last one closed first" do
    with_closed_host do |host, store|
      3.times { |i| store.insert_repeater("http://h#{i}.test", CLOSED_REQ.to_slice, false, true, nil, i) }
      ctl = RepeaterController.new(host)
      ctl.toggle_subtab_mark(0)
      ctl.toggle_subtab_mark(2)
      ctl.request_close
      host.confirms.last[1].should contain("brings back the last 12 in this window")
      2.times { reopen_newest(ctl) }
      store.repeaters.map(&.target).should eq(["http://h0.test", "http://h1.test", "http://h2.test"])
    end
  end

  it "brings back a Fuzzer template and config, not its runs" do
    with_closed_host do |host, store|
      2.times { |i| store.insert_fuzz_session("https://h#{i}.test", "GET /§#{i}§ HTTP/1.1\r\nHost: h#{i}.test\r\n\r\n", false, nil, "{}", nil, i, "f#{i}") }
      ctl = FuzzerController.new(host)
      ctl.jump_subtab(0)
      config = ctl.current_view.not_nil!.config_json
      ctl.request_close
      host.confirms.last[1].should contain("every saved run are deleted for good.\n^P → Reopen closed tab brings back the template and config")
      reopen_newest(ctl)
      rows = store.fuzz_sessions
      rows.map { |r| {r.target, r.name} }.should eq([{"https://h0.test", "f0"}, {"https://h1.test", "f1"}])
      rows[0].template.should contain("GET /§0§")
      view = ctl.current_view.not_nil!
      {ctl.subtab_index, view.config_json, view.name}.should eq({0, config, "f0"})
    end
  end

  it "brings back a Miner and a Sequencer session under a new row" do
    with_closed_host do |host, store|
      2.times do |i|
        store.insert_miner_session("https://h#{i}.test", CLOSED_REQ.to_slice, false, "sni.test", "{}", nil, i, "m#{i}")
        store.insert_sequencer_session("https://h#{i}.test", CLOSED_REQ.to_slice, true, nil, %({"kind":"cookie","selector":"sid"}), nil, i, "s#{i}")
      end
      miner = MinerController.new(host)
      sequencer = SequencerController.new(host)
      close_and_reopen_first(miner)
      close_and_reopen_first(sequencer)
      store.miner_sessions.map { |r| {r.target, r.sni, r.name} }.should eq([{"https://h0.test:443", "sni.test", "m0"}, {"https://h1.test", "sni.test", "m1"}])
      rows = store.sequencer_sessions
      rows.map(&.name).should eq(["s0", "s1"])
      rows[0].http2?.should be_true
      sequencer.current_view.not_nil!.config.token_loc.selector.should eq("sid")
    end
  end

  it "says when a reopened session could not be saved" do
    with_closed_host do |host, store|
      store.insert_miner_session("https://h.test", CLOSED_REQ.to_slice, false, nil, "{}", nil, 0, "m")
      ctl = MinerController.new(host)
      ctl.jump_subtab(0)
      ctl.request_close
      store.@db.exec("CREATE TRIGGER block_miner BEFORE INSERT ON miner_sessions BEGIN SELECT RAISE(ABORT, 'blocked'); END")
      reopen_newest(ctl)
      host.statuses.last.should eq("reopened in this window only — NOT saved (project busy)")
      ctl.subtab_index.should eq(0)
    end
  end

  # Its pasted tokens are the operator's input, and never reach the store.
  it "brings back a Sequencer paste with its tokens, in memory only" do
    with_closed_host do |host, store|
      ctl = SequencerController.new(host)
      ctl.sequence_from_text("t1\nt2\nt3")
      ctl.request_close
      reopen_newest(ctl)
      ctl.current_view.not_nil!.config.manual_tokens.should eq(["t1", "t2", "t3"])
      host.statuses.last.should end_with("as a new tab")
      store.sequencer_sessions.should be_empty
    end
  end
end
