require "../spec_helper"
require "../support/tui_contract"
require "../support/history_search"

# A flow detail opened from another tab is a guest on History: leaving it returns to that tab,
# and History's own cursor and follow stay as the operator left them.

private class DetailOriginTerminal < Termisu
  def size : {Int32, Int32}
    {100, 40}
  end

  def title=(title : String) : Nil
  end
end

private class DetailOriginShell < Gori::Tui::Runner
  def history : Gori::Tui::HistoryController
    history_controller
  end

  def view : Gori::Tui::HistoryView
    history_controller.view
  end

  def target : Gori::Tui::TargetController
    target_controller
  end

  def notes : Gori::Tui::NotesController
    notes_controller
  end

  def issues : Gori::Tui::IssuesController
    issues_controller
  end

  def crumb : String
    view.detail_crumb.not_nil!.text
  end

  def press(key : Termisu::Input::Key) : Nil
    handle_key(TuiContract.key(key))
  end

  def type(text : String) : Nil
    text.each_char { |char| handle_key(TuiContract.plain(char)) }
  end

  def links_card : Gori::Tui::LinksOverlay?
    active_overlay.as?(Gori::Tui::LinksOverlay)
  end

  def file_issue(id : Int64) : String
    open_filed_issue(id)
  end

  def shared_selection : Int64?
    current_selected_flow_id
  end
end

private ESC   = Termisu::Input::Key::Escape
private ENTER = Termisu::Input::Key::Enter

private def origin_flow(store : Gori::Store, path : String) : Int64
  store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: 1_i64, scheme: "http", host: "localhost", port: 80,
    method: "GET", target: path, http_version: "HTTP/1.1",
    head: "GET #{path} HTTP/1.1\r\nHost: localhost\r\n\r\n".to_slice, body: nil,
    source: Gori::FlowSource::Kind::Proxy))
end

# Four captured flows and a shell whose History list is loaded and following the newest.
private def with_origin_shell(name : String, &)
  TuiContract.with_session(name) do |session|
    ids = %w[/a /b /c /d].map { |path| origin_flow(session.store, path) }
    runner = DetailOriginShell.new(session, DetailOriginTerminal.allocate)
    runner.focus_tab(:history)
    settle_history(runner.history, session.store)
    runner.view.row_count.should eq(4)
    yield runner, session.store, ids
  end
end

describe "a flow detail opened from another tab" do
  it "names the tab in the crumb and returns to it, leaving History's cursor and follow alone" do
    with_origin_shell("origin-activity") do |runner, _, ids|
      list_row = runner.view.selected_id
      runner.view.follow?.should be_true
      runner.focus_tab(:activity)

      runner.open_flow_detail(ids[0]).should be_true
      runner.active_tab.should eq(:history)
      runner.crumb.should contain("‹ ACTIVITY · HISTORY 4/4")

      runner.press(ESC)
      runner.active_tab.should eq(:activity)
      runner.overlay.should eq(:none)
      runner.view.selected_id.should eq(list_row)
      runner.view.follow?.should be_true
    end
  end

  it "keeps the way back while stepping through History's neighbours" do
    with_origin_shell("origin-step") do |runner, _, ids|
      list_row = runner.view.selected_id
      runner.focus_tab(:activity)
      runner.open_flow_detail(ids[0]).should be_true
      runner.history.detail_step_item(-1)
      runner.view.detail_flow_id.should eq(ids[1])
      runner.crumb.should contain("‹ ACTIVITY · HISTORY 3/4")
      runner.view.selected_id.should eq(list_row)

      runner.press(ESC)
      runner.active_tab.should eq(:activity)
    end
  end

  it "leaves the same way through ← at the first pane and ↑ off the strip" do
    with_origin_shell("origin-exits") do |runner, _, ids|
      [Termisu::Input::Key::Left, Termisu::Input::Key::Up].each do |key|
        runner.focus_tab(:activity)
        runner.open_flow_detail(ids[1]).should be_true
        runner.press(key)
        runner.active_tab.should eq(:activity), key.to_s
      end
    end
  end

  it "names the Target sub-tab and lands back on it" do
    with_origin_shell("origin-target") do |runner, _, ids|
      runner.focus_tab(:target)
      runner.target.jump_subtab(3)
      runner.open_flow_detail(ids[2]).should be_true
      runner.crumb.should contain("‹ PARAMS · ")
      runner.press(ESC)
      runner.active_tab.should eq(:target)
      runner.target.subtab_index.should eq(3)
    end
  end

  it "forgets the way back once the operator goes to another tab" do
    with_origin_shell("origin-forget") do |runner, _, ids|
      runner.focus_tab(:activity)
      runner.open_flow_detail(ids[0]).should be_true
      runner.focus_tab(:notes)
      runner.focus_tab(:history)
      settle_history(runner.history, runner.session.store)
      runner.press(ENTER)
      runner.overlay.should eq(:detail)
      runner.crumb.should contain("‹ HISTORY · 1/4")
      runner.press(ESC)
      runner.active_tab.should eq(:history)
      runner.overlay.should eq(:none)
    end
  end

  it "does not go back when the request is sent on to a tool" do
    with_origin_shell("origin-send") do |runner, _, ids|
      runner.focus_tab(:activity)
      runner.open_flow_detail(ids[0]).should be_true
      runner.close_detail
      runner.repeater_selected
      runner.active_tab.should eq(:repeater)
    end
  end

  # `Space > m`, `s` and `S` only ask something first: the flow stays under the card.
  it "is still there, with its way back, when a card it opened is dismissed" do
    with_origin_shell("origin-card") do |runner, store, ids|
      store.create_steps_scenario("one", [] of Int64)
      {'m' => :mine_config, 's' => :sequence_config, 'S' => :choice}.each do |letter, card|
        runner.focus_tab(:activity)
        runner.open_flow_detail(ids[0]).should be_true
        runner.type(" >#{letter}")
        runner.overlay.should eq(card)
        runner.press(ESC)
        runner.overlay.should eq(:detail), letter.to_s
        runner.view.detail_flow_id.should eq(ids[0])
        runner.crumb.should contain("‹ ACTIVITY · ")
        runner.press(ESC)
        runner.active_tab.should eq(:activity)
      end
    end
  end

  it "is left behind once its request is a step" do
    with_origin_shell("origin-steps") do |runner, _, ids|
      runner.focus_tab(:activity)
      runner.open_flow_detail(ids[0]).should be_true
      runner.type(" >S")
      runner.active_tab.should eq(:steps)
      runner.overlay.should eq(:none)
      runner.view.detail_flow_id.should be_nil
    end
  end

  it "tells an agent the flow on screen, not the row the list was left on" do
    with_origin_shell("origin-agent") do |runner, _, ids|
      runner.focus_tab(:activity)
      runner.open_flow_detail(ids[0]).should be_true
      runner.shared_selection.should eq(ids[0])
      runner.type(" >m")
      runner.shared_selection.should eq(ids[0])
      runner.press(ESC)
      runner.press(ESC)
      runner.shared_selection.should be_nil # Activity has no flow of its own to report
      runner.focus_tab(:history)
      runner.shared_selection.should eq(runner.view.selected_id)
    end
  end

  it "stays on History for a flow opened there, on the row it opened" do
    with_origin_shell("origin-none") do |runner, _, ids|
      runner.open_flow_detail(ids[0]).should be_true
      runner.crumb.should contain("‹ HISTORY · 4/4")
      runner.press(ESC)
      runner.active_tab.should eq(:history)
      runner.view.selected_id.should eq(ids[0])
      runner.view.follow?.should be_false
    end
  end

  it "reopens the LINKS card a flow was opened from" do
    with_origin_shell("origin-links") do |runner, store, ids|
      issue = store.insert_issue("Linked", Gori::Store::Severity::Low, "localhost", nil)
      store.add_link(Gori::Store::LinkOwnerKind::Issue, issue, Gori::Store::LinkRefKind::Flow, ids[1])
      store.add_link(Gori::Store::LinkOwnerKind::Issue, issue, Gori::Store::LinkRefKind::Flow, ids[2])
      runner.focus_tab(:issues)
      runner.issues.view.open_by_id(store, issue).should be_true
      runner.open_links_overlay(Gori::Store::LinkOwnerKind::Issue, issue)
      runner.press(Termisu::Input::Key::Down)
      picked = runner.links_card.not_nil!.selected_link.not_nil!.link.ref_id

      runner.press(ENTER)
      runner.view.detail_flow_id.should eq(picked)
      runner.crumb.should contain("‹ ISSUES · ")
      runner.press(ESC)
      runner.active_tab.should eq(:issues)
      runner.issues.view.detail_issue.try(&.id).should eq(issue)
      runner.links_card.not_nil!.selected_link.not_nil!.link.ref_id.should eq(picked)
    end
  end

  it "reopens a note's LINKS card over that note" do
    with_origin_shell("origin-note-links") do |runner, store, ids|
      note = runner.notes.create_blank_note_id
      store.add_link(Gori::Store::LinkOwnerKind::Note, note, Gori::Store::LinkRefKind::Flow, ids[1])
      runner.focus_tab(:notes)
      runner.notes.view.show_note(note).should be_true
      runner.open_links_overlay(Gori::Store::LinkOwnerKind::Note, note)
      runner.press(ENTER)
      runner.crumb.should contain("‹ NOTES · ")
      runner.press(ESC)
      runner.active_tab.should eq(:notes)
      runner.notes.view.current_note_id.should eq(note)
      runner.links_card.not_nil!.owner_id.should eq(note)
      runner.notes.view.show_note(note + 1000).should be_false
    end
  end

  it "does not reopen the LINKS card of an issue deleted meanwhile" do
    with_origin_shell("origin-links-gone") do |runner, store, ids|
      issue = store.insert_issue("Linked", Gori::Store::Severity::Low, "localhost", nil)
      store.add_link(Gori::Store::LinkOwnerKind::Issue, issue, Gori::Store::LinkRefKind::Flow, ids[1])
      runner.focus_tab(:issues)
      runner.open_links_overlay(Gori::Store::LinkOwnerKind::Issue, issue)
      runner.press(ENTER)
      runner.view.detail_flow_id.should eq(ids[1])
      store.delete_issue(issue)
      runner.press(ESC)
      runner.active_tab.should eq(:issues)
      runner.links_card.should be_nil
      runner.@toast.to_s.should contain("issue ##{issue} no longer exists")
    end
  end

  # Issues has one detail: the new issue takes it from the one the flow was read in.
  it "returns to the issue the flow was opened from after another was filed on it" do
    with_origin_shell("origin-two-issues") do |runner, store, ids|
      first = store.insert_issue("First", Gori::Store::Severity::Low, "localhost", ids[1])
      runner.focus_tab(:issues)
      runner.issues.view.open_by_id(store, first).should be_true
      runner.open_flow_detail(ids[1]).should be_true
      runner.file_issue(store.insert_issue("Second", Gori::Store::Severity::Low, "localhost", ids[1]))
      runner.press(ESC)
      runner.crumb.should contain("‹ ISSUES · ")
      runner.press(ESC)
      runner.active_tab.should eq(:issues)
      runner.issues.view.detail_issue.try(&.id).should eq(first)
    end
  end

  # The one detail slot is taken twice here: the flow the issue was filed on, then the
  # evidence read from the issue. Each esc undoes one of them.
  it "walks back through an issue filed from a guest detail" do
    with_origin_shell("origin-filed") do |runner, store, ids|
      runner.focus_tab(:activity)
      runner.open_flow_detail(ids[0]).should be_true
      issue = store.insert_issue("Filed", Gori::Store::Severity::Low, "localhost", nil)
      runner.file_issue(issue).should contain("esc returns to History")
      runner.open_flow_detail(ids[2]).should be_true
      runner.crumb.should contain("‹ ISSUES · ")

      runner.press(ESC)
      runner.active_tab.should eq(:issues)
      runner.press(ESC)
      runner.active_tab.should eq(:history)
      runner.view.detail_flow_id.should eq(ids[0])
      runner.crumb.should contain("‹ ACTIVITY · ")
      runner.press(ESC)
      runner.active_tab.should eq(:activity)
    end
  end
end
