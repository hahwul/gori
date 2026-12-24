require "../spec_helper"
require "../support/fake_host"
require "../support/memory_backend"
require "file_utils"

include Gori::Tui

# The Notes tab carves the link preview out of the EDITOR's last row, and nothing checked that
# there was a row to spend. On a short pane `carve_links_row` placed it at `rect.y - 1` — the
# filter bar ABOVE the editor — and handed the editor a negative height, so the two writers
# shared a row and the bar read `/linkser[repeater] XSS PoC (+2)`. Same family as
# `short_pane_clamp_spec`: clamp one axis, forget the other. Every size below is one the app
# renders at (`Layout.usable?` is 40x8).

private class NotesFakeHost < FakeHost
  property? hold_confirm = false
  getter held_confirm : Proc(Nil)? = nil

  # No modal in a spec: a confirmed action runs straight through, unless a spec holds it
  # to change the world between the prompt and the answer.
  def confirm(title : String, message : String, *, confirm_label : String, danger : Bool,
              return_to : Symbol = :none, &action : -> Nil) : Nil
    hold_confirm? ? (@held_confirm = action) : action.call
  end
end

# The CA is the slow part of standing a Session up and no example asserts anything about it.
private NOTES_CA_ROOT = File.tempname("gori-notes-ca")
Spec.after_suite { FileUtils.rm_rf(NOTES_CA_ROOT) }

private def with_notes_controller(&)
  root = File.tempname("gori-notes")
  Dir.mkdir_p(root)
  project = Gori::ProjectRegistry.new(root).temp("notes")
  session = Gori::Session.open(Gori::Config.new(listen: "127.0.0.1", port: 0),
    Gori::Proxy::Tls::CertAuthority.load_or_create(NOTES_CA_ROOT), Gori::Verbs.registry, project)
  begin
    controller = NotesController.new(NotesFakeHost.new(session, :notes))
    # Two notes, so the sub-tab strip and the `/ filter` bar are both on the pane — the two
    # rows the link preview must not land on.
    3.times { controller.notes_new }
    controller.view.link_preview = "[repeater] XSS PoC (+2)"
    yield controller
  ensure
    session.close
    FileUtils.rm_rf(root) if Dir.exists?(root)
  end
end

private def notes_rows(controller : NotesController, w : Int32, h : Int32) : Array(String)
  backend = MemoryBackend.new(w, h)
  controller.render_body(Screen.new(backend), Rect.new(0, 0, w, h), :body)
  (0...h).map { |y| backend.row(y) }
end

describe "Gori::Tui::NotesController — the link preview row" do
  it "never lands on the filter bar above it" do
    with_notes_controller do |controller|
      # `layout.body` on an 80-column terminal is 76 wide; 2..8 rows is what terminals from 8
      # to 14 rows hand this tab, and 8 is the first height the preview has a row of its own.
      (2..8).each do |h|
        rows = notes_rows(controller, 76, h)
        # The preview may be given up entirely — what it may never do is share a row with
        # something else. Whatever row carries it must carry nothing but it.
        row = rows.find(&.includes?("[repeater] XSS PoC (+2)"))
        next unless row                         # (h=#{h}) no room for the preview at all
        row.should_not contain("/ filter")      # (h=#{h}) the bar it used to overwrite
        row.should_not contain("─")             # (h=#{h}) nor the divider under it
        row.should contain("links  [repeater]") # (h=#{h}) label and value, one space apart
      end
    end
  end

  # The other half: the row is only given up when there is no room for it.
  it "still draws the preview once the editor has a row to spare" do
    with_notes_controller do |controller|
      rows = notes_rows(controller, 76, 20)
      rows.any? { |r| r.includes?("links") && r.includes?("[repeater] XSS PoC (+2)") }.should be_true
    end
  end
end

describe "Gori::Tui::NotesController — ^1-9 from the editor" do
  it "drops the strip filter when it lands on a chip the filter hides" do
    with_notes_controller do |controller|
      controller.jump_subtab(0)
      controller.view.enter_insert!
      "alpha".each_char { |c| controller.view.insert(c) }
      controller.start_subtab_filter
      "alpha".each_char { |c| controller.handle_subtab_filter_key(Termisu::Event::Key.new(Termisu::Input::Key::LowerA, char: c)) }
      controller.subtab_hidden.not_nil!.should contain(2)
      controller.handle_body_key(Termisu::Event::Key.new(Termisu::Input::Key::Num3, Termisu::Input::Modifier::Ctrl, char: '3')).should be_true
      controller.subtab_index.should eq(2)
      controller.subtab_hidden.should be_nil
    end
  end
end

describe "Notes undo input" do
  it "passes Ctrl+Z to the READ keymap and still undoes directly in INSERT" do
    with_notes_controller do |controller|
      view = controller.view
      view.replace_current("before")
      view.exit_insert!
      view.replace_matches("before", "after").should eq(1)
      undo = Termisu::Event::Key.new(Termisu::Input::Key::LowerZ, Termisu::Input::Modifier::Ctrl)

      controller.handle_body_key(undo).should be_false
      controller.editor_undo.should be_true
      view.current_text.should eq("before")

      view.enter_insert!
      view.insert('!')
      controller.handle_body_key(undo).should be_true
      view.current_text.should eq("before")
    end
  end
end

# Bulk paste opt-in (TabController#accepts_bulk_paste?). Notes was the one multi-line editor
# still taking a paste keystroke by keystroke — the Repeater and Fuzzer opted in when the bulk
# path landed — and it is the tab a response body or a whole writeup gets pasted into.
describe "Gori::Tui::NotesController — bracketed paste in bulk" do
  it "takes a paste in bulk only while the note is in INSERT" do
    with_notes_controller do |controller|
      view = controller.view
      view.exit_insert!                              # `notes_new` (the helper's setup) drops into INSERT; start from READ
      controller.accepts_bulk_paste?.should be_false # READ: no caret, and the Runner refuses the paste
      controller.paste_text("x").should be_false
      view.current_text.should eq("")

      view.enter_insert!
      controller.accepts_bulk_paste?.should be_true
      controller.paste_text("line 1\nline 2").should be_true
      view.current_text.should eq("line 1\nline 2")
      view.dirty?.should be_true
    end
  end

  it "says how many characters a paste replaced, like a typed character does" do
    with_notes_controller do |controller|
      view = controller.view
      host = controller.@host.as(NotesFakeHost)
      view.enter_insert!
      "old text".each_char { |c| view.insert(c) }
      view.home
      8.times { view.motion_key(Termisu::Event::Key.new(Termisu::Input::Key::Right, Termisu::Input::Modifier::Shift)) }
      controller.paste_text("new").should be_true
      view.current_text.should eq("new")
      host.statuses.last.should eq("replaced 8 chars — ^Z to undo")
    end
  end
end

# Closing a note drops its `entity_links` — but WHEN depends on whether the note is on disk,
# and the two halves fail in opposite directions.
#
# A PERSISTED note's links wait for `Notes.save` to commit: dropping them on the keypress
# destroyed the operator's evidence against a document that had not been written yet, so a save
# the project's writer then refused left the note on disk with its links already gone.
#
# A note this session minted and never saved is the other half: nothing on disk can bring it
# back, so no later commit ever reaches its links and they would sit in `entity_links` for the
# life of the project. That one is dropped at the close.
describe "Gori::Tui::NotesController — a closed note's links" do
  it "keeps a peer edit and its links when closing a stale tab" do
    with_notes_controller do |controller|
      host = controller.@host.as(NotesFakeHost)
      store = host.session.store
      view = controller.view
      view.set_current_text("initial")
      controller.save_notes.should be_true
      id = view.current_note_id
      store.add_link(Gori::Store::LinkOwnerKind::Note, id, Gori::Store::LinkRefKind::Flow, 7_i64)
      Gori::Notes.update(store, id, "new version")
      controller.notes_close
      host.statuses.last.should contain("kept 1 changed note open")
      view.switch_note_by_id(id).should be_true
      view.current_text.should eq("new version")
      store.list_links(Gori::Store::LinkOwnerKind::Note, id).size.should eq(1)
      view.insert('!')
      controller.save_notes.should be_true
      Gori::Notes.load(store).texts.should contain("!new version")
      controller.notes_close
      Gori::Notes.load(store).notes.map(&.id).should_not contain(id)
    end
  end

  it "retires a never-saved id when its editor closes" do
    with_notes_controller do |controller|
      id = controller.view.current_note_id
      controller.notes_close
      controller.view.unpersisted?(id).should be_false
      controller.view.@deleted_ids.should be_empty
    end
  end

  it "drops them at once for a note that was never persisted" do
    with_notes_controller do |controller|
      controller.notes_new
      id = controller.view.current_note_id
      controller.view.unpersisted?(id).should be_true
      store = controller.@host.as(NotesFakeHost).session.store
      store.add_link(Gori::Store::LinkOwnerKind::Note, id, Gori::Store::LinkRefKind::Flow, 7_i64)

      controller.notes_close

      store.list_links(Gori::Store::LinkOwnerKind::Note, id).should be_empty
    end
  end

  it "drops a PERSISTED note's links with the close's own commit" do
    with_notes_controller do |controller|
      controller.notes_new
      id = controller.view.current_note_id
      store = controller.@host.as(NotesFakeHost).session.store
      store.add_link(Gori::Store::LinkOwnerKind::Note, id, Gori::Store::LinkRefKind::Flow, 7_i64)
      controller.save_notes.should be_true
      controller.view.unpersisted?(id).should be_false # the commit made it persisted
      host = controller.@host.as(NotesFakeHost)
      host.hold_confirm = true

      # The close is a delete and persists itself — a peer listing the notes no longer sees it —
      # and the links go with that commit, the post-commit cleanup a refused write never reaches.
      controller.notes_close
      store.list_links(Gori::Store::LinkOwnerKind::Note, id).size.should eq(1)
      controller.view.current_note_id.should eq(id)
      host.held_confirm.not_nil!.call
      store.list_links(Gori::Store::LinkOwnerKind::Note, id).should be_empty
      Gori::Notes.doc_from(store.setting(Gori::Notes::DOCS_KEY), nil).notes.map(&.id).should_not contain(id)
    end
  end

  it "says so when the close's write is refused" do
    with_notes_controller do |controller|
      controller.save_notes.should be_true
      controller.@host.as(NotesFakeHost).session.store.close # every write from here answers false
      controller.notes_close
      controller.@host.as(NotesFakeHost).statuses.last.should contain("NOT yet removed from the project")
    end
  end
end

describe "Notes selection during a conflict save" do
  it "selects the requested note after saving a conflicting edit as a copy" do
    with_notes_controller do |controller|
      store = controller.@host.as(NotesFakeHost).session.store
      controller.save_notes.should be_true
      current = controller.view.current_note_id
      first = controller.view.note_at(1).not_nil!.id
      target = controller.view.note_at(2).not_nil!.id
      controller.view.replace_current("local draft")
      Gori::Notes.update(store, current, "peer draft").should eq(Gori::Notes::Write::Committed)
      Gori::Notes.delete(store, first).should eq(Gori::Notes::Write::Committed)

      controller.jump_subtab(2)

      controller.view.current_note_id.should eq(target)
      Gori::Notes.load(store).notes.map(&.text).should contain("local draft")
    end
  end
end

private def stored_notes(controller : NotesController) : Array(String)
  Gori::Notes.load(controller.@host.session.store).notes.map(&.text)
end

private def type_note(controller : NotesController, text : String) : Nil
  text.each_char do |c|
    controller.handle_body_key(Termisu::Event::Key.new(Termisu::Input::Key::Unknown, char: c))
  end
end

# A tick now and one after the pause that saves.
private def pause(controller : NotesController) : Bool
  now = Time.instant
  controller.autosave(now)
  controller.autosave(now + Autosave::IDLE)
end

private ESC_KEY = Termisu::Event::Key.new(Termisu::Input::Key::Escape)

describe "Gori::Tui::NotesController — when a note is stored" do
  it "stores it on the first esc, the one that only leaves INSERT" do
    with_notes_controller do |controller|
      type_note(controller, "typed")
      stored_notes(controller).should_not contain("typed")
      controller.handle_body_key(ESC_KEY)
      controller.view.insert_mode?.should be_false
      controller.@host.as(NotesFakeHost).focus_requests.should be_empty # still in the pane
      stored_notes(controller).should contain("typed")
    end
  end

  it "stores it once typing pauses, with nothing on screen moving" do
    with_notes_controller do |controller|
      type_note(controller, "ab")
      id = controller.view.current_note_id
      before = notes_rows(controller, 80, 12)
      pause(controller).should be_false # nothing to redraw
      stored_notes(controller).should contain("ab")
      controller.view.insert_mode?.should be_true
      controller.view.current_note_id.should eq(id)
      notes_rows(controller, 80, 12).should eq(before)

      # The caret and the undo history are where they were.
      type_note(controller, "c")
      controller.view.current_text.should eq("abc")
      controller.view.undo.should be_true
      controller.view.current_text.should_not contain("c")
      pause(controller)
      stored_notes(controller).should_not contain("ab")
    end
  end

  it "does not store a note opened and left blank" do
    with_notes_controller do |controller|
      controller.save_notes
      count = stored_notes(controller).size
      controller.notes_new
      pause(controller)
      stored_notes(controller).size.should eq(count)
      type_note(controller, "x")
      pause(controller)
      stored_notes(controller).size.should eq(count + 1)
    end
  end

  it "holds a note another session changed, says so, and leaves both versions to esc" do
    with_notes_controller do |controller|
      host = controller.@host.as(NotesFakeHost)
      controller.save_notes
      id = controller.view.current_note_id
      type_note(controller, "mine")
      Gori::Notes.update(host.session.store, id, "theirs").should eq(Gori::Notes::Write::Committed)

      pause(controller).should be_true
      host.statuses.last.should eq(NotesController::HELD_NOTICE)
      stored_notes(controller).should contain("theirs")
      stored_notes(controller).should_not contain("mine")
      controller.view.current_text.should eq("mine")
      row = notes_rows(controller, 80, 12).find!(&.includes?("filter"))
      row.should match(/─ ● unsaved ── 4 ──/)
      # Still there with no room for the keys, and gone before it would cover the count.
      notes_rows(controller, 30, 12).any?(&.includes?("● unsaved")).should be_true

      controller.handle_body_key(ESC_KEY)
      stored_notes(controller).should contain("theirs")
      stored_notes(controller).should contain("mine")
      controller.autosave(Time.instant).should be_true
      notes_rows(controller, 80, 12).any?(&.includes?("unsaved")).should be_false
    end
  end
end

# The clear confirm answers for the note it NAMED: a peer reload under the modal can move the
# selection to another note, which a "clear whatever is current" answer would wipe.
describe "Gori::Tui::NotesController — clearing a note" do
  it "rejects stale clear, close and batch prompts after reloading the same editor" do
    with_notes_controller do |controller|
      view = controller.view
      host = controller.@host.as(NotesFakeHost)
      host.hold_confirm = true
      view.set_current_text("first")
      controller.save_notes.should be_true
      controller.reload
      id = view.current_note_id
      count = view.count
      [:clear, :close, :batch].each do |command|
        controller.mark_all_subtabs if command == :batch
        command == :clear ? controller.notes_clear : controller.notes_close
        Gori::Notes.update(host.session.store, id, "changed #{command}")
        controller.reload
        host.held_confirm.not_nil!.call
        host.statuses.last.should contain("changed while confirming")
        view.count.should eq(count)
        view.current_text.should eq("changed #{command}")
        view.dirty?.should be_false
      end
    end
  end

  it "clears the note the prompt named, even after the selection moved" do
    with_notes_controller do |controller|
      view = controller.view
      view.switch_note(0)
      view.set_current_text("A")
      view.switch_note(1)
      view.set_current_text("B")
      view.switch_note(0)
      host = controller.@host.as(NotesFakeHost)
      host.hold_confirm = true

      controller.notes_clear
      view.switch_note(1) # the selection moves before the answer
      host.held_confirm.not_nil!.call

      view.note_at(0).not_nil!.area.text.should eq("")
      view.note_at(1).not_nil!.area.text.should eq("B")
    end
  end
end

# What a PRESS arms (#1124). `drag_to_cursor` used to refuse every gesture the pane was not
# already in INSERT for, and that refusal was doing double duty as a press-target guard:
# `supports_drag?` answered a flat `true`, because the whole tab body is the editor. The
# refusal is gone — a drag now extends whichever selection model the current mode owns — so
# the flat `true` had to become a record of where the press landed. Without it, pressing the
# NOR/INS chip on the editor's own border and twitching the mouse would toggle the mode AND
# drag a band open from a cell of the border, which `settings:mouse` drag-copy then writes to
# the clipboard. `IssuesController#@detail_press` is the same guard for the same reason.
describe "Gori::Tui::NotesController — what a press arms" do
  it "arms a drag from the editor, and not from the NOR/INS chip" do
    with_notes_controller do |controller|
      view = controller.view
      view.exit_insert! # `notes_new` (the helper's setup) drops into INSERT; start from READ
      rect = Rect.new(0, 0, 76, 20)
      controller.render_body(Screen.new(MemoryBackend.new(76, 20)), rect, :body)

      # The chip located by its EFFECT rather than by re-deriving the card geometry here: it
      # is the ONLY cell where a press changes the mode, which is the property under test.
      chip = nil.as({Int32, Int32}?)
      (rect.y...rect.bottom).each do |y|
        (rect.x...rect.right).each do |x|
          controller.handle_click(rect, x, y)
          next unless view.insert_mode?
          chip = {x, y}
          view.exit_insert!
          break
        end
        break if chip
      end
      cx, cy = chip.not_nil!

      controller.handle_click(rect, cx, cy)
      view.insert_mode?.should be_true # it really is the chip: a press there toggles
      controller.supports_drag?.should be_false
      view.exit_insert!

      # …and an ordinary press, which places the caret and leaves the mode alone, does arm one.
      controller.handle_click(rect, rect.x + 4, cy + 2)
      view.insert_mode?.should be_false
      controller.supports_drag?.should be_true
    end
  end
end

# The rows `notes_body_rect` CARVES OFF — the `/ filter` bar above the editor and the
# link-preview row taken from its last line. `TextArea#click_to_cursor` and `#select_word_at`
# both CLAMP rather than refusing, so a press on the preview row used to place the caret on the
# last visible line of the note, take a word from it, and arm a drag there. Harmless while the
# drag was refused outside INSERT; since #1124 it is a band `y` copies (see
# spec/tui/press_target_spec.cr for the same shape on the Project DESCRIPTION card).
describe "Gori::Tui::NotesController — rows the editor was not drawn into" do
  it "arms no drag and takes no word from the link-preview row" do
    with_notes_controller do |controller|
      view = controller.view
      view.exit_insert! # `notes_new` (the helper's setup) drops into INSERT
      view.replace_current("alpha beta\ngamma delta")
      rect = Rect.new(0, 0, 76, 20)
      backend = MemoryBackend.new(76, 20)
      controller.render_body(Screen.new(backend), rect, :body)
      # The row the preview is DRAWN on, read off a real render rather than re-derived, so the
      # spec cannot disagree with `carve_links_row`.
      links_y = (0...rect.h).find { |y| backend.row(y).includes?("[repeater] XSS PoC (+2)") }
      links_y.should_not be_nil

      controller.handle_click(rect, rect.x + 4, links_y.not_nil!).should be_true
      controller.supports_drag?.should be_false
      controller.handle_double_click(rect, rect.x + 4, links_y.not_nil!).should be_false
      view.selection?.should be_false
      view.insert_mode?.should be_false
      # …and the caret never left line 0, where the note opened.
      view.copy_text.should eq("alpha beta")
    end
  end
end

describe "Gori::Tui::NotesController — whose links the row shows" do
  it "does not carry one note's links under a new note" do
    # `link_preview` is one string for the view. `notes_new` did not refresh it, so the empty
    # note it opened was drawn over the previous note's links.
    with_notes_controller do |controller|
      notes_rows(controller, 76, 12).any?(&.includes?("[repeater] XSS PoC (+2)")).should be_true
      controller.notes_new
      notes_rows(controller, 76, 12).any?(&.includes?("[repeater] XSS PoC")).should be_false
    end
  end

  it "still draws the note when its links cannot be read" do
    with_notes_controller do |controller|
      controller.view.set_current_text("typed text")
      controller.view.set_link_preview("stale", controller.view.current_note_id + 1)
      controller.@host.session.store.@db.exec("ALTER TABLE entity_links RENAME TO entity_links_gone")
      notes_rows(controller, 76, 12).any?(&.includes?("typed text")).should be_true
      controller.view.link_preview_stale?.should be_false # not asked again on the next frame
    end
  end

  it "does not take a line resolved for another note as its own" do
    # The links overlay refreshes its OWNER's line, which need not be the note on screen.
    with_notes_controller do |controller|
      controller.view.set_link_preview("[issue] someone else's", controller.view.current_note_id + 1)
      controller.view.link_preview_stale?.should be_true
      notes_rows(controller, 76, 12).any?(&.includes?("someone else's")).should be_false
    end
  end
end

describe "Empty sub-tab filters" do
  it "hides the body and prevents adding an invisible mark until recovery" do
    with_notes_controller do |ctl|
      ctl.view.replace_current("Draft body")
      id = ctl.view.current_note_id
      ctl.start_subtab_filter
      "zzznomatch".each_char { |c| ctl.handle_subtab_filter_key(Termisu::Event::Key.new(Termisu::Input::Key::LowerZ, char: c)) }
      ctl.subtab_no_match?.should be_true
      ctl.commit_subtab_filter
      ctl.toggle_subtab_mark(ctl.subtab_index)
      ctl.subtab_mark_count.should eq(0)
      [36, 76, 116].each do |width|
        rows = notes_rows(ctl, width, 14).join("\n")
        rows.should contain("No matching sub-tabs")
        rows.should_not contain("Draft body")
      end
      ctl.clear_subtab_filter
      ctl.view.current_note_id.should eq(id)
      ctl.view.current_text.should eq("Draft body")
      ctl.subtab_no_match?.should be_false
    end
  end
end

describe "Reopen closed note" do
  it "keeps undo local to this window even when another opens the project" do
    with_notes_controller do |ctl|
      host = ctl.@host.as(NotesFakeHost)
      ctl.view.set_current_text("window-only draft")
      ctl.save_notes.should be_true
      ctl.notes_close

      other = NotesController.new(NotesFakeHost.new(host.session, :notes))
      other.reload
      count = other.subtab_count
      other.reopen_note
      other.subtab_count.should eq(count)
      Gori::Notes.load(host.session.store).notes.map(&.text).should_not contain("window-only draft")
      ctl.reopen_note
      ctl.view.current_text.should eq("window-only draft")
    end
  end

  it "preserves the conflict warning when reopening saves a concurrent edit" do
    with_notes_controller do |ctl|
      host = ctl.@host.as(NotesFakeHost)
      ctl.view.set_current_text("to recover")
      ctl.notes_close
      ctl.view.set_current_text("original")
      ctl.save_notes.should be_true
      id = ctl.view.current_note_id
      ctl.view.replace_current("local edit")
      Gori::Notes.update(host.session.store, id, "peer edit").should eq(Gori::Notes::Write::Committed)
      ctl.reopen_note
      ctl.view.current_text.should eq("to recover")
      stored = Gori::Notes.load(host.session.store).notes.map(&.text)
      ["local edit", "peer edit", "to recover"].each { |text| stored.should contain(text) }
      host.statuses.last.should contain("notes changed in another session")
    end
  end

  it "drops the oldest text at the limit and skips blank notes" do
    with_notes_controller do |ctl|
      limit = NotesController::CLOSED_LIMIT
      (limit + 1).times do |i|
        ctl.notes_new
        ctl.view.set_current_text("draft #{i}")
        ctl.notes_close
      end
      ctl.notes_new
      ctl.view.set_current_text("  ")
      ctl.notes_close
      limit.downto(1) do |i|
        ctl.reopen_note
        ctl.view.current_text.should eq("draft #{i}")
      end
      count = ctl.subtab_count
      ctl.reopen_note
      ctl.subtab_count.should eq(count)
    end
  end

  it "recovers text in reverse close order with fresh ids in READ" do
    with_notes_controller do |ctl|
      ids = ["첫 번째", "Second"].map do |text|
        ctl.notes_new
        ctl.view.set_current_text(text)
        ctl.save_notes.should be_true
        id = ctl.view.current_note_id
        ctl.notes_close
        id
      end
      ["Second", "첫 번째"].each do |text|
        ctl.reopen_note
        ctl.view.current_text.should eq(text)
        ids.should_not contain(ctl.view.current_note_id)
        ctl.view.insert_mode?.should be_false
        ctl.view.dirty?.should be_false
      end
      count = ctl.subtab_count
      ctl.reopen_note
      ctl.subtab_count.should eq(count)
    end
  end
end
