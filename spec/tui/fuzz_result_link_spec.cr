require "../spec_helper"
require "../support/tui_contract"

include Gori::Tui

# Link… on a Fuzzer result: the row's own request and response reach the issue or the note, and
# History holds them only once something took them.

private class FuzzLinkTerminal < Termisu
  def size : {Int32, Int32}
    {100, 40}
  end

  def title=(title : String) : Nil
  end
end

private class FuzzLinkShell < Gori::Tui::Runner
  def fuzzer : Gori::Tui::FuzzerController
    fuzzer_controller
  end

  def view : Gori::Tui::FuzzerView
    fuzzer_controller.current_view.not_nil!
  end

  def press(key : Termisu::Input::Key) : Nil
    handle_key(TuiContract.key(key))
  end

  def type(text : String) : Nil
    text.each_char { |char| handle_key(TuiContract.plain(char)) }
  end

  def picker : Gori::Tui::LinkPicker?
    active_overlay.as?(Gori::Tui::LinkPicker)
  end

  def form : Gori::Tui::IssueForm?
    active_overlay.as?(Gori::Tui::IssueForm)
  end

  def toast : String
    @toast.to_s
  end
end

private ENTER = Termisu::Input::Key::Enter
private ESC   = Termisu::Input::Key::Escape
private DOWN  = Termisu::Input::Key::Down

private FLOW = Gori::Store::LinkRefKind::Flow
private FUZZ = Gori::Store::LinkRefKind::Fuzz

# Result `idx` of a sweep over `q`, answered with a 500 unless `error` says it was not.
private def fuzz_row(idx : Int32, payload : String, *, error : String? = nil, wire : String? = nil,
                     kept : Bool = true, sent_at : Time? = nil) : Gori::Fuzz::Result
  request = "GET /search?q=#{payload} HTTP/1.1\r\nHost: app.test\r\n\r\n"
  head = "HTTP/1.1 500 Oops\r\nContent-Length: 4\r\n\r\n"
  r = Gori::Fuzz::Result.new(idx.to_i64, [payload], nil, error ? nil : 500, error ? 0_i64 : 4_i64, 1, 1,
    1_500_i64, error, true, false, nil,
    error ? nil : head.to_slice, error ? nil : "boom".to_slice, kept ? request.to_slice : nil,
    wire: wire.try(&.to_slice))
  r.sent_at_us = sent_at.try { |t| t.to_unix_ms * 1000 }
  r
end

private def rows : Array(Gori::Fuzz::Result)
  [fuzz_row(0, "a"), fuzz_row(1, "'--", sent_at: Time.utc(2026, 12, 1, 10, 0, 0))]
end

# A Fuzzer tab whose finished run holds `given`, with RESULTS focused on its second row.
private def with_run(name : String, given : Array(Gori::Fuzz::Result) = rows, *,
                     target : String = "http://app.test", &)
  TuiContract.with_session(name) do |session|
    runner = FuzzLinkShell.new(session, FuzzLinkTerminal.allocate)
    runner.focus_tab(:fuzzer)
    runner.fuzzer.fuzz_from_request(target, "GET /search?q=§x§ HTTP/1.1\r\nHost: app.test\r\n\r\n", false, nil)
    view = runner.view
    view.begin_run(given.size.to_i64)
    given.each { |r| view.append_result(r) }
    view.finish_run("done")
    view.focus_pane(:results)
    view.results_move(1)
    yield runner, session.store, runner.link_fuzz_id.not_nil!
  end
end

# Walk the open card from its top to the row `wanted`; it opens on the owner used last.
private def pick(runner : FuzzLinkShell, &wanted : Gori::Tui::LinkPicker -> Bool) : Nil
  card = runner.picker.not_nil!
  10.times { runner.press(Termisu::Input::Key::Up) }
  10.times { runner.press(DOWN) unless wanted.call(card) }
  wanted.call(card).should be_true
end

private def fuzz_flows(store : Gori::Store) : Array(Gori::Store::FlowRow)
  store.recent_flows(50).select(&.source.try(&.fuzzer?))
end

private def links(store : Gori::Store, owner : Gori::Store::LinkOwnerKind, id : Int64) : Array({Gori::Store::LinkRefKind, Int64})
  store.list_links(owner, id).map { |l| {l.ref_kind, l.ref_id} }
end

describe "Link… on a Fuzzer result" do
  it "files a new issue with the row's exchange, its host and its payload" do
    with_run("fuzz-link-new") do |runner, store, session_id|
      runner.link_attach
      runner.picker.not_nil!.title.should eq("LINK RESULT #1 TO")
      runner.picker.not_nil!.enter_action.should eq("create & freeze")
      runner.press(ENTER)
      form = runner.form.not_nil!
      form.issue_title.should eq("GET /search?q='--")
      form.host.should eq("app.test")
      form.notes.should eq(%(Fuzzer result #1, payload "'--".))
      fuzz_flows(store).should be_empty

      runner.press(ENTER)
      flow = fuzz_flows(store).first
      issue = store.issues.first
      issue.host.should eq("app.test")
      issue.flow_id.should eq(flow.id)
      links(store, Gori::Store::LinkOwnerKind::Issue, issue.id).should eq([{FLOW, flow.id}, {FUZZ, session_id}])
      flow.status.should eq(500)
      flow.source_ref.should eq("session #{session_id} result 1")
      flow.created_at.should eq(Time.utc(2026, 12, 1, 10, 0, 0).to_unix_ms * 1000)

      copy = store.issue_evidence(issue.id).first
      copy.source_id.should eq(flow.id)
      String.new(store.get_evidence(copy.id).not_nil!.request_head).should contain("GET /search?q='-- HTTP/1.1")
      runner.toast.should contain("frozen as evidence")
    end
  end

  it "writes nothing when the card or the form is left" do
    with_run("fuzz-link-cancel") do |runner, store, _|
      runner.link_attach
      runner.press(ESC)
      runner.link_attach
      runner.press(ENTER)
      runner.form.should_not be_nil
      runner.press(ESC)
      runner.form.should be_nil
      runner.active_tab.should eq(:fuzzer)
      fuzz_flows(store).should be_empty
      store.issues.should be_empty
    end
  end

  it "uses the title typed into the card's filter" do
    with_run("fuzz-link-typed") do |runner, _, _|
      runner.link_attach
      runner.type("SQLi in search")
      runner.press(ENTER)
      runner.form.not_nil!.issue_title.should eq("SQLi in search")
    end
  end

  it "attaches the row to an existing issue and reuses its flow for the next owner" do
    with_run("fuzz-link-existing") do |runner, store, session_id|
      first = store.insert_issue("SQLi", Gori::Store::Severity::High, nil, nil)
      second = store.insert_issue("Verbose errors", Gori::Store::Severity::Low, nil, nil)
      [first, second].each do |issue|
        runner.link_attach
        card = runner.picker.not_nil!
        pick(runner) { |c| c.selected_row.try(&.id) == issue }
        card.enter_action.should eq("link & freeze")
        runner.press(ENTER)
        runner.toast.should start_with("linked to issue ##{issue}: ")
        runner.toast.should contain("frozen as evidence")
      end
      flow = fuzz_flows(store).map(&.id)
      flow.size.should eq(1)
      [first, second].each do |issue|
        links(store, Gori::Store::LinkOwnerKind::Issue, issue).should eq([{FUZZ, session_id}, {FLOW, flow[0]}])
        store.issue_evidence(issue).size.should eq(1)
      end
    end
  end

  it "links a note to the flow and the session" do
    with_run("fuzz-link-note") do |runner, store, session_id|
      runner.link_attach
      runner.press(DOWN)
      runner.picker.not_nil!.selected_create.try(&.note?).should be_true
      runner.press(ENTER)
      flow = fuzz_flows(store).first.id
      note = Gori::Notes.load(store).notes.last.id
      links(store, Gori::Store::LinkOwnerKind::Note, note).should eq([{FLOW, flow}, {FUZZ, session_id}])
    end
  end

  it "keeps the card up when the flow could not be written" do
    with_run("fuzz-link-busy") do |runner, store, _|
      store.insert_issue("SQLi", Gori::Store::Severity::High, nil, nil)
      runner.link_attach
      runner.press(DOWN)
      runner.press(DOWN)
      runner.picker.not_nil!.selected_row.should_not be_nil
      store.close
      runner.press(ENTER)
      runner.picker.should_not be_nil
      runner.toast.should contain("could not link the result")
    end
  end

  it "links the session alone from another pane" do
    with_run("fuzz-link-template") do |runner, store, session_id|
      runner.view.focus_pane(:template)
      runner.link_attach
      runner.picker.not_nil!.title.should eq("LINK TO")
      runner.press(ENTER)
      runner.press(ENTER)
      fuzz_flows(store).should be_empty
      links(store, Gori::Store::LinkOwnerKind::Issue, store.issues.first.id).should eq([{FUZZ, session_id}])
    end
  end

  it "records the bytes that went out, not the template a session slot was added to" do
    sent = "GET /search?q='-- HTTP/1.1\r\nHost: app.test\r\nCookie: s=bob\r\n\r\n"
    with_run("fuzz-link-wire", [fuzz_row(0, "a"), fuzz_row(1, "'--", wire: sent)]) do |runner, store, _|
      runner.link_attach
      runner.press(ENTER)
      runner.press(ENTER)
      flow = store.get_flow(fuzz_flows(store).first.id).not_nil!
      String.new(flow.request_head).should eq(sent)
    end
  end

  it "says why a row's bytes cannot be kept, and still links the session" do
    unsent = Gori::Outbound::SANDBOX_SWEEP_ERROR
    macro_failed = "#{Gori::RequestMacro::ERROR_PREFIX}login failed"
    {
      fuzz_row(1, "x", error: unsent)                               => "result #1 was never sent",
      fuzz_row(1, "x", error: macro_failed)                         => "result #1 was never sent",
      fuzz_row(1, "x", error: Gori::Fuzz::CappedBackend::CAP_ERROR) => "result #1 was never sent",
      fuzz_row(1, "x", kept: false)                                 => "this run did not keep the request of result #1",
    }.each do |row, why|
      with_run("fuzz-link-refused", [fuzz_row(0, "a"), row]) do |runner, store, session_id|
        issue = store.insert_issue("SQLi", Gori::Store::Severity::High, nil, nil)
        runner.link_attach
        runner.press(DOWN)
        runner.press(DOWN)
        runner.picker.not_nil!.enter_action.should eq("link — nothing to freeze: #{why}")
        runner.press(ENTER)
        runner.toast.should end_with("not frozen: #{why}")
        fuzz_flows(store).should be_empty
        links(store, Gori::Store::LinkOwnerKind::Issue, issue).should eq([{FUZZ, session_id}])
      end
    end
  end

  it "files a send that failed on the network with its error" do
    with_run("fuzz-link-error", [fuzz_row(0, "a"), fuzz_row(1, "x", error: "connection reset")]) do |runner, store, _|
      runner.link_attach
      runner.press(ENTER)
      runner.press(ENTER)
      flow = store.get_flow(fuzz_flows(store).first.id).not_nil!
      flow.row.status.should eq(0)
      flow.error.should eq("connection reset")
    end
  end

  it "does not take a row of the run before for the same row of this one" do
    with_run("fuzz-link-rerun") do |runner, store, _|
      2.times do
        runner.link_attach
        pick(runner) { |c| !!c.selected_create.try(&.issue?) }
        runner.press(ENTER)
        runner.press(ENTER)
        runner.focus_tab(:fuzzer)
        view = runner.view
        view.begin_run(2_i64)
        rows.each { |r| view.append_result(r) }
        view.finish_run("done")
        view.focus_pane(:results)
        view.results_move(1)
      end
      fuzz_flows(store).size.should eq(2)
    end
  end

  it "keeps one flow for a row when loading an older run failed" do
    with_run("fuzz-link-load-failed") do |runner, store, _|
      2.times do
        runner.link_attach
        pick(runner) { |c| !!c.selected_create.try(&.note?) }
        runner.press(ENTER)
        runner.focus_tab(:fuzzer)
        runner.view.reserve_result_load
        runner.view.fail_result_load
        runner.view.focus_pane(:results)
      end
      Gori::Notes.load(store).notes.size.should be >= 2
      fuzz_flows(store).size.should eq(1)
    end
  end

  it "is about the session from the sub-tab strip, whatever pane was left" do
    with_run("fuzz-link-strip") do |runner, _, _|
      runner.press(ESC)
      runner.@focus.should eq(:subtabs)
      runner.view.focus.should eq(:results)
      runner.link_attach
      runner.picker.not_nil!.title.should eq("LINK TO")
    end
  end

  it "files an IPv6 target under its own host and port" do
    with_run("fuzz-link-ipv6", target: "http://[::1]:8099") do |runner, store, _|
      runner.view.result_target_origin.should eq("http://[::1]:8099")
      runner.link_attach
      runner.press(ENTER)
      runner.press(ENTER)
      flow = fuzz_flows(store).first
      {flow.host, flow.port}.should eq({"::1", 8099})
      store.issues.first.host.should eq("::1")
    end
  end

  it "links the session alone when a saved run's target cannot be read back" do
    with_run("fuzz-link-bad-target") do |runner, _, _|
      runner.view.load_saved_run(Gori::Store::FuzzRunRecord.new(1_i64, nil, 1_i64, 2_i64, "http://::1:8099", "sniper",
        1_i64, 1_i64, 0_i64, 0_i64, "done", false, nil, nil, false, "tui", nil, 1), rows)
      runner.link_attach
      card = runner.picker.not_nil!
      card.title.should eq("LINK TO")
      card.enter_action.should contain("create")
      runner.fuzzer.link_exchange.should eq("this run was saved without a target that can be read")
    end
  end

  it "masks a secret payload in the notes before it is cut or quoted" do
    long = "tok" + "x" * 300
    quoted = %(p"ss\\word-1)
    Gori::Settings.env_vars = [{"LONG", long}, {"PASS", quoted}]
    begin
      with_run("fuzz-link-secret", [fuzz_row(0, "a"), fuzz_row(1, long)]) do |runner, store, _|
        runner.link_attach
        runner.press(ENTER)
        runner.press(ENTER)
        store.issues.first.notes.should eq(%(Fuzzer result #1, payload "$LONG".))
      end
      with_run("fuzz-link-secret-quoted", [fuzz_row(0, "a"), fuzz_row(1, quoted)]) do |runner, _, _|
        runner.link_attach
        runner.press(ENTER)
        runner.form.not_nil!.notes.should eq(%(Fuzzer result #1, payload "$PASS".))
      end
    ensure
      Gori::Settings.env_vars = [] of {String, String}
    end
  end

  it "says that the response is a redirect's, on the issue and on the flow" do
    row = fuzz_row(1, "x")
    row.redirects = 2
    with_run("fuzz-link-redirect", [fuzz_row(0, "a"), row]) do |runner, store, _|
      runner.link_attach
      runner.press(ENTER)
      runner.press(ENTER)
      said = "the response is from the last of 2 redirects gori followed, not from this request"
      store.issues.first.notes.to_s.should contain("Note: #{said}.")
      fuzz_flows(store).first.advisories.should eq([said])
    end
  end

  it "keeps the header names a verbatim HTTP/2 run sent" do
    [true, false].each do |verbatim|
      with_run("fuzz-link-verbatim-#{verbatim}") do |runner, store, session_id|
        view = runner.view
        template = "GET /search?q=§x§ HTTP/1.1\r\nHost: app.test\r\nX-Probe: 1\r\n\r\n"
        config = JSON.parse(view.config_json).as_h
        options = Gori::Fuzz::SessionOptions.new
        options.verbatim = verbatim
        config["plan_options"] = JSON.parse(options.to_json)
        view.restore(Gori::Store::FuzzSessionRecord.new(session_id, "http://app.test", template, true, nil,
          config.to_json, nil, 0))
        view.apply_set(nil, Gori::Tui::SetSpec.list(["a", "b"]))
        view.build_engine(true, Gori::Scope.load(store))[1].should be_nil
        view.begin_run(2_i64)
        2.times { |i| view.append_result(fuzz_row(i, "a", wire: template.gsub("§", ""))) }
        view.finish_run("done")
        view.focus_pane(:results)
        runner.link_attach
        runner.press(ENTER)
        runner.press(ENTER)
        head = String.new(store.get_evidence(store.issue_evidence(store.issues.first.id).first.id).not_nil!.request_head)
        head.should contain(verbatim ? "X-Probe: 1" : "x-probe: 1")
      end
    end
  end
end
