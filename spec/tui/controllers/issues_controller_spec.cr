require "../../support/tui_contract"
require "file_utils"

include Gori::Tui

describe Gori::Tui::IssuesController do
  it "keeps the issue notes draft open when the current rail row is clicked" do
    TuiContract.with_session("issues-current-rail-row") do |session|
      store = session.store
      id = store.insert_issue("Current issue", Gori::Store::Severity::High, nil, nil)
      store.insert_issue("Other issue", Gori::Store::Severity::Low, nil, nil)
      ctl = IssuesController.new(TuiContract::Host.new(session))
      ctl.view.reload(store)
      ctl.issues_open
      ctl.view.enter_notes_insert!
      ctl.view.notes_insert('x')

      area = TuiContract::AREA
      rail = ctl.view.rail_rect(area.inset(1, 1)).not_nil!
      ctl.handle_click(area, rail.x, rail.y + ctl.view.rail_cursor).should be_true

      ctl.view.detail_issue.not_nil!.id.should eq(id)
      ctl.view.notes_insert_mode?.should be_true
      ctl.view.notes_dirty?.should be_true
      ctl.view.notes_copy_all.should eq("x")
      store.get_issue(id).not_nil!.notes.should be_empty
    end
  end

  it "opens the original neighbor when saving notes refreshes and reorders the list" do
    TuiContract.with_session("issues-notes-save-reorders") do |session|
      store = session.store
      current = store.insert_issue("Current issue", Gori::Store::Severity::High, nil, nil)
      target = store.insert_issue("Next issue", Gori::Store::Severity::Low, nil, nil)
      ctl = IssuesController.new(TuiContract::Host.new(session))
      ctl.view.reload(store)
      ctl.issues_open
      ctl.view.enter_notes_insert!
      ctl.view.notes_insert('x')
      store.insert_issue("Issue added by a peer", Gori::Store::Severity::Medium, nil, nil)

      ctl.issue_step_item(1)

      store.get_issue(current).not_nil!.notes.should eq("x")
      ctl.view.detail_issue.not_nil!.id.should eq(target)
      ctl.view.selected_id.should eq(target)
      ctl.view.notes_focused?.should be_true
    end
  end

  it "keeps the current issue when a neighboring row has since been deleted" do
    TuiContract.with_session("issues-deleted-neighbor") do |session|
      store = session.store
      current = store.insert_issue("Current issue", Gori::Store::Severity::High, nil, nil)
      deleted = store.insert_issue("Deleted issue", Gori::Store::Severity::Low, nil, nil)
      host = TuiContract::Host.new(session)
      ctl = IssuesController.new(host)
      ctl.view.reload(store)
      ctl.issues_open
      store.delete_issue(deleted).should be_true

      ctl.issue_step_item(1)

      ctl.view.detail_issue.not_nil!.id.should eq(current)
      ctl.view.selected_id.should eq(current)
      host.statuses.last.should contain("issue no longer available")
    end
  end

  it "refuses to replace the active database or write a missing journal" do
    TuiContract.with_session("issues-export-db") do |session|
      id = session.store.insert_issue("keep this issue", Gori::Store::Severity::Low, "a.test", nil)
      controller = IssuesController.new(TuiContract::Host.new(session))
      db = session.project.db_path
      original = File.info(db)
      controller.issues_export_to(:json, Gori::ProjectArchive::ExportDestination.new(db)).should be_false
      File.info(db).same_file?(original).should be_true
      controller.issues_export_to(:json, Gori::ProjectArchive::ExportDestination.new(db + "-journal")).should be_false
      File.exists?(db + "-journal").should be_false
      session.store.get_issue(id).not_nil!.title.should eq("keep this issue")
    end
  end

  # The export writes the ids it is handed (the marks or the filtered rows), through the one
  # exporter every surface shares; nil is every issue.
  it "exports only the issues it is given" do
    TuiContract.with_session("issues-export-ids") do |session|
      store = session.store
      keep = store.insert_issue("keep me", Gori::Store::Severity::High, "a.test", nil)
      store.insert_issue("leave me", Gori::Store::Severity::Low, "b.test", nil)
      ctl = IssuesController.new(TuiContract::Host.new(session))
      path = File.tempname("gori-issues-export", ".json")
      begin
        ctl.issues_export_to(:json, Gori::ProjectArchive::ExportDestination.new(path), [keep]).should be_true
        File.read(path).should contain("keep me")
        File.read(path).should_not contain("leave me")
        File.delete(path)
        ctl.issues_export_to(:json, Gori::ProjectArchive::ExportDestination.new(path)).should be_true
        File.read(path).should contain("leave me")
      ensure
        FileUtils.rm_rf(path)
      end
    end
  end
end

# The Issues twin of History's hidden-marks card (reports/loop #4): a mark the filter hides
# must not silently take a delete meant for the cursor row.
describe "IssuesController hidden-marks card" do
  it "asks before deleting a mark the filter hides, and `c` deletes only the cursor row" do
    TuiContract.with_session("issues-hidden-delete") do |session|
      store = session.store
      hidden = store.insert_issue("hidden finding", Gori::Store::Severity::High, "a.test", nil)
      shown = store.insert_issue("shown finding", Gori::Store::Severity::Low, "b.test", nil)
      host = TuiContract::Host.new(session)
      host.tab = :issues
      ctl = IssuesController.new(host)
      ctl.view.reload(store)
      "hidden".each_char { |c| ctl.view.query_insert(c) }
      ctl.issues_mark_toggle
      ctl.view.mark_count.should eq(1)
      "hidden".size.times { ctl.view.query_backspace }
      "shown".each_char { |c| ctl.view.query_insert(c) }
      ctl.view.selected_id.should eq(shown)
      ctl.view.marked_hidden_count.should eq(1)

      host.alt_answer = true
      ctl.issues_delete
      host.confirms.last[0].should eq("DELETE ISSUES")
      host.confirms.last[1].should start_with("Delete 1 marked issue?\n1 marked · 1 not on the list.\nCursor row: “")
      host.confirms.last[1].should end_with("This can't be undone.")
      host.alt_confirms.last[3].should eq("cursor row")
      store.get_issue(shown).should be_nil
      store.get_issue(hidden).should_not be_nil
    end
  end

  it "asks before the list `y` copies a hidden mark, and `c` copies the cursor row" do
    TuiContract.with_session("issues-hidden-copy") do |session|
      store = session.store
      store.insert_issue("hidden finding", Gori::Store::Severity::High, "a.test", nil)
      shown = store.insert_issue("shown finding", Gori::Store::Severity::Low, "b.test", nil)
      host = TuiContract::Host.new(session)
      host.tab = :issues
      ctl = IssuesController.new(host)
      ctl.view.reload(store)
      "hidden".each_char { |c| ctl.view.query_insert(c) }
      ctl.issues_mark_toggle
      "hidden".size.times { ctl.view.query_backspace }
      "shown".each_char { |c| ctl.view.query_insert(c) }
      ctl.view.selected_id.should eq(shown)

      # The toast wording depends on the global clipboard setting, which an earlier spec in
      # the same binary may have left off (a saved settings file reloaded later), so pin it.
      prev_osc52 = Gori::Settings.clipboard_osc52?
      begin
        Gori::Settings.clipboard_osc52 = true
        host.alt_answer = true
        ctl.issues_copy_all
        host.confirms.last[0].should eq("COPY")
        cursor_row = "[#{Gori::Store::Severity::Low.label}] shown finding (b.test)"
        host.statuses.last.should eq("copied #{cursor_row.bytesize}b to clipboard")
      ensure
        Gori::Settings.clipboard_osc52 = prev_osc52
      end
    end
  end
end

describe Gori::Tui::IssuesController do
  it "refreshes a detail on tab entry even if the list filter now hides the row" do
    TuiContract.with_session("issues-reenter") do |session|
      store = session.store
      id = store.insert_issue("old", Gori::Store::Severity::Low, nil, nil)
      ctl = IssuesController.new(TuiContract::Host.new(session))
      ctl.on_enter
      ctl.view.start_query
      "old".each_char { |c| ctl.view.query_insert(c) }
      ctl.view.stop_query
      ctl.issues_open
      store.update_issue(id, title: "new", notes: "latest")
      ctl.on_enter
      ctl.view.empty?.should be_true
      ctl.view.detail_issue.try(&.title).should eq("new")
      ctl.view.notes_copy_all.should eq("latest")
    end
  end

  it "asks again before overwriting after another edit to the draft" do
    TuiContract.with_session("issues-revised-draft") do |session|
      store = session.store
      id = store.insert_issue("title", Gori::Store::Severity::Low, nil, nil)
      ctl = IssuesController.new(TuiContract::Host.new(session))
      ctl.on_enter
      ctl.issues_open
      ctl.view.enter_notes_insert!
      ctl.view.notes_insert('a')
      store.update_issue(id, notes: "peer")
      esc = Termisu::Event::Key.new(Termisu::Input::Key::Escape)
      ctl.handle_detail_key(esc)
      ctl.view.notes_insert('b')
      ctl.handle_detail_key(esc)
      store.get_issue(id).not_nil!.notes.should eq("peer")
      ctl.view.notes_copy_all.should eq("ab")
      ctl.editor_exit_insert.should be_false
      store.get_issue(id).not_nil!.notes.should eq("peer")
      ctl.handle_detail_key(esc)
      store.get_issue(id).not_nil!.notes.should eq("ab")
    end
  end

  it "keeps the draft if a conflict becomes a deletion before taking the peer text" do
    TuiContract.with_session("issues-conflict-deleted") do |session|
      store = session.store
      id = store.insert_issue("title", Gori::Store::Severity::Low, nil, nil)
      host = TuiContract::Host.new(session)
      ctl = IssuesController.new(host)
      ctl.on_enter
      ctl.issues_open
      ctl.view.enter_notes_insert!
      ctl.view.notes_insert('x')
      store.update_issue(id, notes: "peer")
      ctl.handle_detail_key(Termisu::Event::Key.new(Termisu::Input::Key::Escape))
      store.delete_issue(id)
      take = Termisu::Event::Key.new(Termisu::Input::Key::LowerW, Termisu::Input::Modifier::Ctrl)
      ctl.handle_detail_key(take)
      host.statuses.last.should eq(IssuesController::NOTES_ISSUE_DELETED)
      ctl.view.notes_copy_all.should eq("x")
      ctl.view.notes_insert_mode?.should be_true
      ctl.handle_detail_key(take)
      ctl.view.detail_open?.should be_false
    end
  end
end

describe "IssuesController Nuclei export" do
  it "builds one issue's template, refuses a batch, and writes it with its warnings" do
    TuiContract.with_session("issues-nuclei") do |session|
      store = session.store
      fid = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "https", host: "a.test", port: 443,
        method: "GET", target: "/x", http_version: "HTTP/1.1",
        head: "GET /x HTTP/1.1\r\nHost: a.test\r\nCookie: sid=s3cret\r\n\r\n".to_slice, body: nil,
        source: Gori::FlowSource::Kind::Proxy))
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: fid, status: 200, head: "HTTP/1.1 200 OK\r\n\r\n".to_slice, body: nil))
      a = store.insert_issue("one", Gori::Store::Severity::High, "a.test", fid)
      b = store.insert_issue("two", Gori::Store::Severity::Low, "a.test", nil)
      host = TuiContract::Host.new(session)
      ctl = IssuesController.new(host)
      ctl.issue_nuclei([a, b]).should eq("Nuclei exports one issue; 2 are marked")
      ctl.issue_nuclei([] of Int64).as(String).should contain("one issue")
      ctl.issue_nuclei([b]).as(String).should contain("has no evidence request")
      id, t = ctl.issue_nuclei([a]).as({Int64, Gori::Export::Nuclei::Template})
      id.should eq(a)
      path = File.tempname("gori-nuclei", ".yaml")
      begin
        ctl.issue_nuclei_to(t, Gori::ProjectArchive::ExportDestination.new(path)).should be_true
        File.read(path).should eq(t.document)
        File.read(path).should_not contain("s3cret")
        host.statuses.last.should contain("status-only")
        host.statuses.last.should contain("session redacted")
      ensure
        FileUtils.rm_rf(path)
      end
    end
  end
end
