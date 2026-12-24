require "../spec_helper"
require "../support/memory_backend"

include Gori::Tui

# Four issues whose severity DESC / created_at DESC display order is deliberately NOT the
# insert (id) order — the difference that separates this list from History's, where ids are
# monotonic with the list.
private def marks_view(store, &)
  crit = store.insert_issue("crit", Gori::Store::Severity::Critical, "a.test", nil)
  low = store.insert_issue("low", Gori::Store::Severity::Low, "b.test", nil)
  high = store.insert_issue("high", Gori::Store::Severity::High, "a.test", nil)
  info = store.insert_issue("info", Gori::Store::Severity::Info, "b.test", nil)
  view = IssuesView.new
  view.reload(store)
  yield view, {crit, high, low, info} # display order: CRIT(0), HIGH(1), LOW(2), INFO(3)
end

describe Gori::Tui::IssuesView do
  it "re-reads on a tick only when something was edited, and always on entry" do
    with_store do |store|
      store.insert_issue("first", Gori::Store::Severity::High, "a.test", nil)
      view = IssuesView.new
      view.refresh_from_peers(store, force: true)
      rows = view.@all

      store.insert_event("agent", "agent_action", "info", "x")
      view.refresh_from_peers(store)
      view.@all.should be(rows)
      view.refresh_from_peers(store, force: true)
      view.@all.should_not be(rows)

      id = store.insert_issue("second", Gori::Store::Severity::Low, "a.test", nil)
      view.refresh_from_peers(store)
      view.@all.map(&.title).should eq(["first", "second"])
      view.open_by_id(store, id)
      store.update_issue(id, title: "renamed")
      view.refresh_from_peers(store)
      view.@detail.not_nil!.title.should eq("renamed")
    end
  end

  it "lands a peer edit or delete the editor held back, once it no longer does" do
    with_store do |store|
      id = store.insert_issue("title", Gori::Store::Severity::Low, nil, nil, notes: "mine")
      view = IssuesView.new
      view.open_by_id(store, id)
      view.enter_notes_insert!
      store.update_issue(id, notes: "peer")
      view.refresh_from_peers(store).should be_true
      view.refresh_from_peers(store).should be_false # said once
      view.notes_copy_all.should eq("mine")
      view.exit_notes_insert!
      view.refresh_from_peers(store) # nothing was committed since
      view.notes_copy_all.should eq("peer")

      view.enter_notes_insert!
      view.notes_insert('x')
      store.delete_issue(id)
      view.refresh_from_peers(store)
      view.detail_open?.should be_true
      view.cancel_notes_edit
      view.refresh_from_peers(store)
      view.detail_open?.should be_false
    end
  end

  # Export writes what the list is pointing at: the marks, else the filtered rows, else all.
  it "names the export's issues: the marks, else the filter's rows, else every issue" do
    with_store do |store|
      marks_view(store) do |view, ids|
        crit, high, _low, _info = ids
        view.export_selection.should be_nil # all — the runner counts them from the store
        "sev:>=high".each_char { |c| view.query_insert(c) }
        view.stop_query
        view.export_selection.should eq({[crit, high], "2 issues matching the filter"})
        view.select_index(1)
        view.toggle_mark
        view.export_selection.should eq({[high], "1 marked issue"}) # marks win over the filter
      end
    end
  end

  # A mark left on an issue a peer deleted counted as "1 hidden" with no filter on, and every
  # batch verb acted on it alone: on nothing.
  it "drops the mark of an issue a peer deleted, and keeps one the filter hides" do
    with_store do |store|
      marks_view(store) do |view, ids|
        crit, high, _low, _info = ids
        view.select_index(1)
        view.toggle_mark
        store.delete_issue(high)
        view.reload(store)
        view.mark_count.should eq(0)
        view.marked_hidden_count.should eq(0)
        view.target_ids.should eq([view.selected_id]) # the verbs are back on the cursor row
        view.export_selection.should be_nil

        view.select_index(0)
        view.toggle_mark
        "severity:low".each_char { |c| view.query_insert(c) }
        view.reload(store)
        view.marked_hidden_count.should eq(1)
        view.target_ids.should eq([crit])
      end
    end
  end

  # A host as wide as the row used to take every column right of the status tag, leaving the
  # title — the one thing naming the finding — zero cells.
  it "keeps the title on screen beside a very long host" do
    with_store do |store|
      store.insert_issue("Quarterly report exposed", Gori::Store::Severity::Medium,
        "acme-corporation-staging-eu-central-1.tenants.internal.services.demo.test", nil)
      view = IssuesView.new
      view.reload(store)
      b = MemoryBackend.new(80, 10)
      view.render(Screen.new(b), Rect.new(0, 0, 80, 10))
      b.contains?("Quarterly").should be_true
      b.contains?("acme-corporation").should be_true
    end
  end

  # Every other surface calls this status `resolved`; the cell said `done` (L#10).
  it "abbreviates resolved as the cell's other statuses are abbreviated" do
    with_store do |store|
      id = store.insert_issue("Fixed thing", Gori::Store::Severity::Medium, "acme.test", nil)
      store.update_issue(id, status: Gori::Store::Status::Resolved)
      view = IssuesView.new
      view.reload(store)
      b = MemoryBackend.new(80, 10)
      view.render(Screen.new(b), Rect.new(0, 0, 80, 10))
      row = b.row(2)
      row.should contain("MED  res  Fixed thing")
      row.should_not contain("done")
    end
  end

  it "renders the severity-sorted list with badges + a status tag" do
    with_store do |store|
      store.insert_issue("SQL injection", Gori::Store::Severity::Critical, "acme.test", nil)
      store.insert_issue("Missing header", Gori::Store::Severity::Low, "acme.test", nil)

      view = IssuesView.new
      view.reload(store)
      backend = MemoryBackend.new(80, 10)
      view.render(Screen.new(backend), Rect.new(0, 0, 80, 10))

      backend.contains?("SEV").should be_true
      backend.contains?("CRIT").should be_true
      backend.contains?("SQL injection").should be_true
      backend.contains?("LOW").should be_true
      backend.contains?("open").should be_true # freshly created → Open status tag
      # critical sorts first; rows start at y+2 (header and divider above; the filter at rest
      # rides the pane's border, the row above this rect)
      backend.row(2).should contain("CRIT")
    end
  end

  # The `/` bar is coloured from the SAME predicate the parser dispatches on — see the twin
  # example in spec/tui/probe_view_spec.cr. Both the LIVE bar and the applied-query readout
  # go through it, because the readout is what you scan to check how the filter is being read.
  it "paints a misspelled filter field as free text, in the editor and in the readout" do
    with_store do |store|
      store.insert_issue("SQL injection", Gori::Store::Severity::Critical, "acme.test", nil)
      view = IssuesView.new
      view.reload(store)
      view.start_query
      "hsot:acme".each_char { |c| view.query_insert(c) }

      editing = MemoryBackend.new(80, 10)
      view.render(Screen.new(editing), Rect.new(0, 0, 80, 10))
      at = editing.row(0).index("hsot:acme").not_nil!
      editing.fg_at(at, 0).should eq(Theme.muted)

      view.stop_query
      applied = MemoryBackend.new(80, 10)
      view.render(Screen.new(applied), Rect.new(1, 1, 78, 9)) # row 0 is the pane's border
      at2 = applied.row(0).index("hsot:acme").not_nil!
      applied.fg_at(at2, 0).should eq(Theme.muted)
      # …and `acme` is not a VALUE either: the backend free-texts the whole token, so the
      # readout leaves it in the base colour rather than the brighter value one.
      applied.fg_at(at2 + 5, 0).should eq(Theme.text)
    end
  end

  # Painting it muted is the signal while you TYPE; this is the one for after you pressed ↵ and
  # got an empty list, where "no issues match" and "you spelled the field wrong" were one answer.
  it "names a misspelled filter field instead of reporting an empty list" do
    with_store do |store|
      store.insert_issue("SQL injection", Gori::Store::Severity::Critical, "acme.test", nil)
      view = IssuesView.new
      view.reload(store)
      view.start_query
      "sevrity:high".each_char { |c| view.query_insert(c) }
      view.stop_query

      b = MemoryBackend.new(80, 10)
      view.render(Screen.new(b), Rect.new(0, 0, 80, 10))
      rows = (0...10).map { |y| b.row(y) }.join("\n")
      rows.should contain("unknown field `sevrity:`")
      rows.should contain("did you mean `severity:`")
    end
  end

  it "still paints a real field, alias included, as a field" do
    with_store do |store|
      store.insert_issue("SQL injection", Gori::Store::Severity::Critical, "acme.test", nil)
      view = IssuesView.new
      view.reload(store)
      view.start_query
      "sev:>=high".each_char { |c| view.query_insert(c) }

      view.stop_query
      backend = MemoryBackend.new(80, 10)
      view.render(Screen.new(backend), Rect.new(1, 1, 78, 9)) # row 0 is the pane's border
      at = backend.row(0).index("sev:>=high").not_nil!
      backend.fg_at(at, 0).should eq(Theme.syn_header)
      backend.fg_at(at + 4, 0).should eq(Theme.text_bright) # `>=high` IS a value here
    end
  end

  it "renders CVSS score in list row and CVSS chip in detail" do
    with_store do |store|
      store.insert_issue("SQL injection", Gori::Store::Severity::Critical, "acme.test", nil,
        cvss: "CVSS:3.1/AV:N/AC:L/PR:N/UI:N/S:U/C:H/I:H/A:H")

      view = IssuesView.new
      view.reload(store)
      backend = MemoryBackend.new(80, 10)
      view.render(Screen.new(backend), Rect.new(0, 0, 80, 10))

      backend.contains?("9.8").should be_true
      backend.contains?("acme.test").should be_true

      view.open_detail(store).should be_true
      detail_backend = MemoryBackend.new(80, 16)
      view.render(Screen.new(detail_backend), Rect.new(0, 0, 80, 16))
      # Score AND the vector behind it, on the one chip row — this is the only place the
      # vector is printed in the detail.
      detail_backend.contains?("CVSS 9.8 · CVSS:3.1/AV:N/AC:L/PR:N/UI:N/S:U/C:H/I:H/A:H").should be_true
    end
  end

  # `Screen#text` clips to the SCREEN, not to this pane. On a narrow list a long host walks the
  # right edge left past the title column, and an ungated score paints ON the status tag and
  # the severity badge — the title is drawn afterwards with its width floored at 0, so it never
  # repaints those cells and the damage stays.
  it "drops the list score rather than painting it over the badges on a narrow pane" do
    with_store do |store|
      store.insert_issue("SQLi", Gori::Store::Severity::Critical,
        "a-very-long-hostname-that-eats-the-row.example.test", nil, cvss: "9.8")
      view = IssuesView.new
      view.reload(store)

      backend = MemoryBackend.new(40, 10)
      view.render(Screen.new(backend), Rect.new(0, 0, 40, 10))
      narrow = (0...10).map { |y| backend.row(y) }
      # The badges survive — pre-existing, the host had the same unbounded draw and at this
      # width it had eaten `▎CRIT open` outright.
      narrow.any?(&.includes?("CRIT open")).should be_true
      # The host is capped short of the title's floor now, so the title and the score both
      # have room again — beside the badges, not over them.
      narrow.any?(&.includes?("CRIT open SQLi")).should be_true
      narrow.any?(&.includes?("9.8")).should be_true
      # Too narrow for even that: the score is dropped, the badges stay.
      tiny = MemoryBackend.new(16, 10)
      view.render(Screen.new(tiny), Rect.new(0, 0, 16, 10))
      (0...10).map { |y| tiny.row(y) }.any?(&.includes?("CRIT open")).should be_true
      (0...10).map { |y| tiny.row(y) }.any?(&.includes?("9.8")).should be_false

      # …and it is still drawn when there is room for it.
      wide = MemoryBackend.new(100, 10)
      view.render(Screen.new(wide), Rect.new(0, 0, 100, 10))
      (0...10).map { |y| wide.row(y) }.any?(&.includes?("9.8")).should be_true
    end
  end

  # The cvss chip is the one chip whose width is unbounded (a v4.0 vector runs 60-odd
  # columns), and Frame.tag_chip clips to the SCREEN, not to the pane — so a chip that no
  # longer fits must drop its vector half rather than paint over the panel border.
  it "drops the vector half of the CVSS chip when the pane is too narrow for it" do
    with_store do |store|
      store.insert_issue("SQL injection", Gori::Store::Severity::Critical, "acme.test", nil,
        cvss: "CVSS:3.1/AV:N/AC:L/PR:N/UI:N/S:U/C:H/I:H/A:H")
      view = IssuesView.new
      view.reload(store)
      view.open_detail(store).should be_true

      backend = MemoryBackend.new(46, 16)
      rect = Rect.new(0, 0, 46, 16)
      view.render(Screen.new(backend), rect)
      backend.contains?("CVSS 9.8").should be_true
      backend.contains?("CVSS 9.8 · CVSS:3.1/").should be_false
      # …and nothing crossed the pane's right border.
      (rect.y...rect.bottom).each do |y|
        backend.row(y).size.should be <= rect.w
      end
    end
  end

  it "renders the breadcrumb on the detail's top frame border (framed path)" do
    with_store do |store|
      store.insert_issue("SQL injection", Gori::Store::Severity::Critical, "acme.test", nil)
      view = IssuesView.new
      view.reload(store)
      view.open_detail(store).should be_true

      backend = MemoryBackend.new(80, 16)
      screen = Screen.new(backend)
      BodyChrome.framed(screen, Rect.new(0, 0, 80, 16), true) do |inner|
        view.render(screen, inner, focused: true)
      end
      row = backend.row(0)
      row.includes?("‹ ISSUES").should be_true
      row.includes?("1/1").should be_true
      row.includes?("SQL injection").should be_true
    end
  end

  it "renders an empty-state when there are no issues" do
    with_store do |store|
      view = IssuesView.new
      view.reload(store)
      # 13 rows is the least this card fits in: TrafficEmptyState admits the FULL card only
      # when its own height fits (7 interior + 2 borders + the headline row, inside the list
      # rect below this view's chrome). At 12 it degrades to the plain-lines form — which
      # still carries the message and the chord, just no card title. It used to be admitted
      # at 12 and overflow the list rect by a row.
      backend = MemoryBackend.new(80, 13)
      view.render(Screen.new(backend), Rect.new(0, 0, 80, 13))
      backend.contains?("no issues yet").should be_true
      backend.contains?("ISSUES").should be_true
      backend.contains?("Shift+F").should be_true
    end
  end

  it "cycles triage status independently of severity" do
    with_store do |store|
      id = store.insert_issue("IDOR", Gori::Store::Severity::High, "acme.test", nil)
      store.get_issue(id).not_nil!.status.should eq(Gori::Store::Status::Open)

      view = IssuesView.new
      view.reload(store)
      view.open_detail(store).should be_true
      view.status_delta(1, store) # open -> confirmed
      f = store.get_issue(id).not_nil!
      f.status.should eq(Gori::Store::Status::Confirmed)
      f.severity.should eq(Gori::Store::Severity::High) # severity untouched

      view.status_delta(-1, store) # back to open
      store.get_issue(id).not_nil!.status.should eq(Gori::Store::Status::Open)
      # clamps at the bottom
      view.status_delta(-1, store)
      store.get_issue(id).not_nil!.status.should eq(Gori::Store::Status::Open)
    end
  end

  # #1123 / #1122. `seed_notes` used to `set_text` unconditionally, and `TextArea#set_text`
  # zeroes the caret and the scroll — so the two callers that re-seed text NOBODY changed
  # dragged the reading position back to line 0: `i` on the way into INSERT, and the
  # data_version tick, which fires on this session's own captures ~1.3×/s. `notes_copy_text`
  # is the public read of where the caret is standing (it copies the caret's line).
  # `gori run issues` and MCP mask a recognised secret in the notes they store; the TUI stored
  # the typed text raw, into a column every export prints.
  it "masks a recognised secret in the notes it saves, and shows what it stored" do
    with_store do |store|
      id = store.insert_issue("XSS", Gori::Store::Severity::Medium, "acme.test", nil)
      view = IssuesView.new
      view.reload(store)
      view.open_detail(store).should be_true
      previous = Gori::Settings.project_env_vars
      Gori::Settings.project_env_vars = [{"CTOK", "TUINOTESECRET99"}]
      begin
        view.enter_notes_insert!
        "Bearer TUINOTESECRET99".each_char { |c| view.notes_insert(c) }
        view.save_notes(store).status.committed?.should be_true
      ensure
        Gori::Settings.project_env_vars = previous
      end
      token = Gori::Env.spell("CTOK", Gori::Env::Namespace::Env)
      store.get_issue(id).not_nil!.notes.should eq("Bearer #{token}")
      view.notes_copy_all.should eq("Bearer #{token}")
    end
  end

  it "keeps the notes caret when entering INS over unchanged text (#1123)" do
    with_store do |store|
      id = store.insert_issue("XSS", Gori::Store::Severity::Medium, "acme.test", nil)
      store.update_issue(id, notes: "line0\nline1\nline2\nline3")
      view = IssuesView.new
      view.reload(store)
      view.open_detail(store).should be_true
      view.notes_insert_mode?.should be_false # a fresh detail opens in READ, at the top
      view.notes_copy_text.should eq("line0")

      view.notes_read_move(3, 0)
      view.notes_copy_text.should eq("line3")
      view.enter_notes_insert!
      view.notes_insert_mode?.should be_true
      view.notes_copy_text.should eq("line3") # …INS opens where they were reading, not at the top
    end
  end

  # #F19's "esc returns to <tab>" one-shot (`Runner#return_to_filing_origin`) fired ahead of
  # the NOTES pane's own esc, so the esc that saves a note on a freshly filed issue jumped
  # back to History and dropped the note. The one-shot now asks this first.
  it "leaves esc to the NOTES pane while it holds focus, READ or INS" do
    with_store do |store|
      id = store.insert_issue("XSS", Gori::Store::Severity::Medium, "acme.test", nil)
      view = IssuesView.new
      view.reload(store)
      view.esc_closes_detail?.should be_false # no detail, nothing to close
      view.open_detail(store).should be_true
      view.esc_closes_detail?.should be_true # RELATED: esc is the plain back

      view.focus_notes!
      view.esc_closes_detail?.should be_false # READ esc steps to RELATED
      view.enter_notes_insert!
      "VERIFY-NOTE-123".each_char { |ch| view.notes_insert(ch) }
      view.esc_closes_detail?.should be_false # INS esc saves the note

      view.save_notes(store).status.committed?.should be_true
      store.get_issue(id).not_nil!.notes.should eq("VERIFY-NOTE-123")
      view.esc_closes_detail?.should be_false # still on NOTES after the save
      view.focus_links!
      view.esc_closes_detail?.should be_true

      # Closed and opened again is a new opening: the way back belongs to the first one.
      filed = view.detail_opens
      view.close_detail
      view.open_detail(store).should be_true
      view.detail_opens.should eq(filed + 1)
    end
  end

  it "keeps the notes caret across an external-change tick (#1122)" do
    with_store do |store|
      id = store.insert_issue("XSS", Gori::Store::Severity::Medium, "acme.test", nil)
      store.update_issue(id, notes: "line0\nline1\nline2\nline3")
      view = IssuesView.new
      view.reload(store)
      view.open_detail(store).should be_true
      view.notes_read_move(2, 0)
      view.notes_copy_text.should eq("line2")

      # The poll fires on every commit, ours included — three of them must move nothing.
      3.times { view.refresh_detail(store, announce: true).should be_false }
      view.notes_copy_text.should eq("line2")

      # …but a peer's REAL write still lands, and resets the caret with the document it
      # replaced: the text under it is no longer the same one the caret was placed in.
      store.update_issue(id, notes: "peer0\npeer1")
      view.refresh_detail(store, announce: true).should be_false # not dirty → seeded, not announced
      view.notes_copy_text.should eq("peer0")
    end
  end

  it "keeps the notes caret across a save (#1123)" do
    with_store do |store|
      id = store.insert_issue("XSS", Gori::Store::Severity::Medium, "acme.test", nil)
      store.update_issue(id, notes: "line0\nline1\nline2")
      view = IssuesView.new
      view.reload(store)
      view.open_detail(store).should be_true
      view.notes_read_move(2, 0)
      view.enter_notes_insert!
      "!".each_char { |c| view.notes_insert(c) }
      view.save_notes(store).status.committed?.should be_true
      store.get_issue(id).not_nil!.notes.should eq("line0\nline1\n!line2")
      # The re-seed is a no-op on the bytes — the buffer already holds what was committed — so
      # the caret stays on the line that was being edited.
      view.notes_copy_text.should eq("!line2")
      # …and the BASELINE moved with the write. A pane left dirty against its own save reports
      # a peer conflict it invented, on every tick, and never adopts a real peer write again.
      view.notes_dirty?.should be_false
      view.notes_conflict?(store).should be_false
      view.refresh_detail(store, announce: true).should be_false
    end
  end

  # A buffer handed to a DIFFERENT issue must not carry the previous one's undo history: the
  # skip-if-unchanged guard in `seed_notes` keeps the caret AND the stack, and `set_text` was
  # the only thing that used to clear the latter.
  it "does not replay a previous issue's undo into an identical writeup" do
    with_store do |store|
      a = store.insert_issue("A", Gori::Store::Severity::Low, nil, nil)
      b = store.insert_issue("B", Gori::Store::Severity::Low, nil, nil)
      store.update_issue(b, notes: "X")
      view = IssuesView.new
      view.reload(store)
      view.select_index(1) # newest-first → A is second
      view.open_detail(store).should be_true
      view.enter_notes_insert!
      view.notes_insert('X')
      view.save_notes(store).status.committed?.should be_true
      store.get_issue(a).not_nil!.notes.should eq("X")

      view.close_detail
      view.select_index(0) # B — byte-identical notes, so nothing is replaced
      view.open_detail(store).should be_true
      view.notes_undo.should be_false
      view.@notes.text.should eq("X") # …not A's pre-edit ""
      view.notes_dirty?.should be_false
      view.save_notes(store)
      store.get_issue(b).not_nil!.notes.should eq("X")
    end
  end

  # The READ selection's anchor indexes the buffer it was made in. `set_text` drops the
  # EDITOR's anchor and cannot reach this one, so a stale band survived into the next document
  # and `y` copied a span measured against a writeup that was gone.
  it "drops the READ selection when the notes document is handed over" do
    with_store do |store|
      a = store.insert_issue("A", Gori::Store::Severity::Low, nil, nil)
      b = store.insert_issue("B", Gori::Store::Severity::Low, nil, nil)
      store.update_issue(a, notes: "a0\na1\na2")
      store.update_issue(b, notes: "b0\nb1\nb2")
      view = IssuesView.new
      view.reload(store)
      view.select_index(1) # A
      view.open_detail(store).should be_true
      view.notes_read_move(2, 0)
      view.notes_select_line
      view.notes_selection?.should be_true

      view.close_detail
      view.select_index(0) # B
      view.open_detail(store).should be_true
      view.notes_selection?.should be_false
      view.notes_copy_text.should eq("b0") # the caret line, not a span from A's buffer
    end
  end

  # A DIFFERENT issue starts at the top even when its writeup is byte-identical — the case the
  # `seed_notes` guard above cannot tell apart on the bytes alone.
  it "starts a newly opened detail at the top of identical notes" do
    with_store do |store|
      a = store.insert_issue("A", Gori::Store::Severity::Low, nil, nil)
      b = store.insert_issue("B", Gori::Store::Severity::Low, nil, nil)
      store.update_issue(a, notes: "same0\nsame1\nsame2")
      store.update_issue(b, notes: "same0\nsame1\nsame2")
      view = IssuesView.new
      view.reload(store)
      view.select_index(1) # newest-first → A is second
      view.open_detail(store).should be_true
      view.notes_read_move(2, 0)
      view.notes_copy_text.should eq("same2")

      view.close_detail
      view.select_index(0) # B — same bytes, different row
      view.open_detail(store).should be_true
      view.notes_copy_text.should eq("same0")
    end
  end

  it "discards notes edits on cancel (^W) without persisting" do
    with_store do |store|
      id = store.insert_issue("XSS", Gori::Store::Severity::Medium, nil, nil)
      view = IssuesView.new
      view.reload(store)
      view.open_detail(store)
      view.enter_notes_insert!
      "junk".each_char { |c| view.notes_insert(c) }
      view.cancel_notes_edit
      view.notes_insert_mode?.should be_false
      store.get_issue(id).not_nil!.notes.should eq("") # nothing persisted
    end
  end

  # Was "hscroll_notes scrolls a long notes line sideways into view (shift+←/→)". The notes
  # pane soft-wraps now, like the Repeater request pane and the History detail, so the whole
  # `hscroll_notes` chain is retired and BOTH ends of a long line are on screen at once — with
  # no chord to press to see the second one. Still under test: that a line wider than the pane
  # is fully reachable, which is what the h-scroll pair existed to provide.
  it "wraps a long notes line instead of scrolling it sideways" do
    with_store do |store|
      id = store.insert_issue("XSS", Gori::Store::Severity::Medium, "acme.test", nil)
      store.update_issue(id, notes: "HEAD" + ("." * 80) + "TAIL")
      view = IssuesView.new
      view.reload(store)
      view.open_detail(store).should be_true
      view.enter_notes_insert!
      view.exit_notes_insert!
      view.notes_focused?.should be_true
      view.notes_insert_mode?.should be_false

      rect = Rect.new(0, 0, 80, 24)
      backend = MemoryBackend.new(80, 24)
      view.render(Screen.new(backend), rect, focused: true)
      backend.contains?("HEAD").should be_true
      backend.contains?("TAIL").should be_true # …on its continuation row, not off the edge
      # …and on DIFFERENT rows: this is a wrap, not a pane that grew wide enough to fit.
      head_row = (0...24).find { |y| backend.row(y).includes?("HEAD") }.not_nil!
      tail_row = (0...24).find { |y| backend.row(y).includes?("TAIL") }.not_nil!
      tail_row.should be > head_row
    end
  end

  it "moves RELATED link selection with move_links (wheel/↑/↓)" do
    with_store do |store|
      f1 = store.insert_issue("A", Gori::Store::Severity::Low, nil, nil)
      f2 = store.insert_issue("B", Gori::Store::Severity::Low, nil, nil)
      fid1 = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "https", host: "a.test", port: 443,
        method: "GET", target: "/", http_version: "HTTP/1.1", head: Bytes[0], source: Gori::FlowSource::Kind::Proxy))
      fid2 = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 2_i64, scheme: "https", host: "b.test", port: 443,
        method: "GET", target: "/b", http_version: "HTTP/1.1", head: Bytes[0], source: Gori::FlowSource::Kind::Proxy))
      store.add_link(Gori::Store::LinkOwnerKind::Issue, f1, Gori::Store::LinkRefKind::Flow, fid1)
      store.add_link(Gori::Store::LinkOwnerKind::Issue, f1, Gori::Store::LinkRefKind::Flow, fid2)

      view = IssuesView.new
      view.reload(store)
      view.select_index(1) # newest-first sort → f1 (with links) is second in the list
      view.open_detail(store).should be_true
      view.selected_resolved_link.not_nil!.label.should contain("a.test")
      view.move_links(1)
      view.selected_resolved_link.not_nil!.label.should contain("b.test")
    end
  end

  it "opens a detail, changes severity, and edits + saves notes" do
    with_store do |store|
      id = store.insert_issue("XSS", Gori::Store::Severity::Medium, "acme.test", nil)
      view = IssuesView.new
      view.reload(store)
      view.open_detail(store).should be_true

      backend = MemoryBackend.new(80, 14)
      view.render(Screen.new(backend), Rect.new(0, 0, 80, 14))
      backend.contains?("NOTES").should be_true
      backend.contains?("MED").should be_true

      view.severity_delta(2, store) # medium -> critical
      store.get_issue(id).not_nil!.severity.should eq(Gori::Store::Severity::Critical)

      view.enter_notes_insert!
      view.notes_insert_mode?.should be_true
      "poc".each_char { |c| view.notes_insert(c) }
      view.save_notes(store)
      store.get_issue(id).not_nil!.notes.should eq("poc")
    end
  end

  it "filters the list and tab-completes a field without mangling a trailing-space query" do
    with_store do |store|
      store.insert_issue("SQL injection", Gori::Store::Severity::Critical, "api.test", nil)
      store.insert_issue("Missing header", Gori::Store::Severity::Low, "app.test", nil)
      view = IssuesView.new
      view.reload(store)

      view.start_query
      "sev".each_char { |c| view.query_insert(c) }
      view.query_complete.should be_true
      view.query.should eq("severity:") # completed the field name

      # trailing space → no adjacent word → don't complete and don't corrupt the query
      view.query_insert(' ')
      view.query.should eq("severity: ")
      view.query_complete.should be_false
      view.query.should eq("severity: ")
    end
  end

  it "deletes an issue" do
    with_store do |store|
      store.insert_issue("temp", Gori::Store::Severity::Info, nil, nil)
      view = IssuesView.new
      view.reload(store)
      view.delete_ids(store, view.target_ids).should be_true
      store.count_issues.should eq(0)
    end
  end

  it "re-anchors selection by issue id across reload (not by list index)" do
    # severity DESC: Critical then Low. Selecting Low then inserting High between
    # would leave index 1 on the new High if we only clamped — id-anchor keeps Low.
    with_store do |store|
      store.insert_issue("crit-row", Gori::Store::Severity::Critical, "h.test", nil)
      store.insert_issue("low-row", Gori::Store::Severity::Low, "h.test", nil)
      view = IssuesView.new
      view.reload(store)
      view.move(1)
      view.target_issue.not_nil!.title.should eq("low-row")

      store.insert_issue("high-row", Gori::Store::Severity::High, "h.test", nil)
      view.reload(store)
      view.target_issue.not_nil!.title.should eq("low-row")
    end
  end

  # --- multi-select marks ---------------------------------------------------
  it "marks the cursor row with `t` and steps down, so a run of `t` marks consecutive rows" do
    with_store do |store|
      marks_view(store) do |view, ids|
        crit, high, _, _ = ids
        view.toggle_mark
        view.toggle_mark
        view.mark_count.should eq(2)
        view.marked?(crit).should be_true
        view.marked?(high).should be_true
        view.selected_index.should eq(2) # stepped past both
        # A second `t` on a marked row un-marks it.
        view.select_index(0)
        view.toggle_mark
        view.marked?(crit).should be_false
        view.mark_count.should eq(1)
      end
    end
  end

  it "returns marked ids in DISPLAY order (severity sort), not id order" do
    with_store do |store|
      marks_view(store) do |view, ids|
        crit, high, low, info = ids
        # Mark bottom-up: INFO(3), LOW(2), HIGH(1) — ids ascending would be crit,low,high,info.
        [3, 2, 1].each { |i| view.select_index(i); view.toggle_mark }
        view.marked_ids.should eq([high, low, info])
        # target_ids is the marks when any are set…
        view.target_ids.should eq([high, low, info])
        # …and the cursor row when none are.
        view.clear_marks
        view.select_index(0)
        view.target_ids.should eq([crit])
      end
    end
  end

  it "⇧T marks what the FILTER shows, and reports the rest of the set as hidden" do
    with_store do |store|
      marks_view(store) do |view, ids|
        crit, high, _, _ = ids
        "severity:>=high".each_char { |c| view.query_insert(c) }
        view.mark_all
        view.mark_count.should eq(2)
        view.marked_ids.should eq([crit, high])
        view.marked_hidden_count.should eq(0)
        # Narrowing further leaves the off-filter mark in the set, counted as hidden.
        view.cancel_query
        "severity:critical".each_char { |c| view.query_insert(c) }
        view.mark_count.should eq(2)
        view.marked_hidden_count.should eq(1)
        # …and marking again ACCUMULATES rather than replacing.
        view.mark_all
        view.mark_count.should eq(2)
      end
    end
  end

  it "⇧↓/⇧↑ extend and shrink a range from the anchor, sparing a `t` mark it sweeps over" do
    with_store do |store|
      marks_view(store) do |view, ids|
        crit, high, low, info = ids
        # A deliberate `t` mark on LOW (row 2), then a range from the top.
        view.select_index(2)
        view.toggle_mark
        view.select_index(0)

        view.extend_marks(1) # CRIT..HIGH
        view.extend_marks(1) # CRIT..LOW
        view.extend_marks(1) # CRIT..INFO
        view.marked_ids.should eq([crit, high, low, info])

        view.extend_marks(-1) # back off INFO — the gesture gives its own id back
        view.marked_ids.should eq([crit, high, low])
        view.extend_marks(-1) # back off LOW — but LOW was marked by `t`, so it stays
        view.marked_ids.should eq([crit, high, low])
        view.extend_marks(-1)
        view.marked_ids.should eq([crit, low])
      end
    end
  end

  it "ends the range gesture on a plain move, handing back only what the gesture marked" do
    with_store do |store|
      marks_view(store) do |view, ids|
        _, _, low, info = ids
        view.select_index(2)
        view.toggle_mark # a `t` mark on LOW
        view.select_index(0)
        view.extend_marks(1)
        view.mark_count.should eq(3) # CRIT + HIGH from the range, LOW from `t`

        view.end_mark_gesture.should eq(2)
        view.marked_ids.should eq([low]) # the deliberate mark survives
        # The anchor went with it, so the next ⇧arrow starts from the CURSOR (INFO) rather
        # than sweeping back to where the ended gesture began.
        view.select_index(3)
        view.extend_marks(-1)
        view.marked_ids.should eq([low, info]) # LOW..INFO only — CRIT/HIGH are not swept in
        view.end_mark_gesture.should eq(1)
        view.marked_ids.should eq([low])
      end
    end
  end

  it "leaves a ⇧T set alone when a range gesture sweeps over it and back off" do
    # ⇧T marks are deliberate tags, exactly like `t` ones, so a range gesture owns only what
    # IT added — here, nothing. Without that rule, ⇧↓⇧↑ after ⇧T would silently un-mark rows
    # the user asked for, and a plain arrow afterwards would clear the whole set.
    with_store do |store|
      marks_view(store) do |view, ids|
        crit, high, low, info = ids
        view.mark_all
        view.extend_marks(1)
        view.extend_marks(-1)
        view.marked_ids.should eq([crit, high, low, info])
        view.end_mark_gesture.should eq(0) # nothing to hand back → the caller stays silent
        view.marked_ids.should eq([crit, high, low, info])
      end
    end
  end

  it "deletes every marked issue in one write and prunes the marks" do
    with_store do |store|
      marks_view(store) do |view, ids|
        _, high, _, info = ids
        [0, 2].each { |i| view.select_index(i); view.toggle_mark } # CRIT + LOW
        view.delete_ids(store, view.target_ids).should be_true
        store.issues.map(&.id).sort!.should eq([high, info].sort)
        view.mark_count.should eq(0)
      end
    end
  end

  it "closes the detail when the batch delete takes the issue it was showing" do
    with_store do |store|
      marks_view(store) do |view, ids|
        crit, _, _, _ = ids
        view.open_detail(store).should be_true
        view.detail_open?.should be_true
        view.delete_ids(store, [crit]).should be_true
        view.detail_open?.should be_false
      end
    end
  end

  it "paints a marked row with a fuller gutter bar and shows a live mark chip" do
    with_store do |store|
      marks_view(store) do |view, _|
        view.toggle_mark
        view.toggle_mark
        backend = MemoryBackend.new(80, 11)
        view.render(Screen.new(backend), Rect.new(0, 1, 80, 10)) # row 0 is the pane's border
        backend.row(0).should contain(" 2 marked ")              # the chip rides it
        backend.row(3).starts_with?("▌").should be_true          # marked row (CRIT)
        backend.row(5).starts_with?("▎").should be_true          # cursor row, unmarked (LOW)
      end
    end
  end

  it "open_by_id reloads, selects, and opens detail for a known issue" do
    with_store do |store|
      id = store.insert_issue("target", Gori::Store::Severity::High, "acme.test", nil)
      store.insert_issue("other", Gori::Store::Severity::Low, "acme.test", nil)
      view = IssuesView.new
      view.open_by_id(store, id).should be_true
      view.detail_open?.should be_true
      view.detail_issue.try(&.id).should eq(id)
    end
  end

  # A closed store is the spec-reachable stand-in for the real case: `exec_task_ok` answers
  # false for a rolled-back batch (cross-process SQLite busy/lock) exactly as it does when the
  # writer channel is shut. Reads still work, which is what makes the silent revert possible.
  describe "a write that does not commit" do
    it "save_notes keeps the typed text AND insert mode instead of discarding them" do
      path = File.tempname("gori-fnd-busy", ".db")
      store = Gori::Store.open(path)
      store.insert_issue("t", Gori::Store::Severity::Low, "h.test", nil)
      view = IssuesView.new
      view.reload(store)
      view.open_detail(store)
      view.enter_notes_insert!
      "writeup".each_char { |c| view.notes_insert(c) }
      store.close

      view.save_notes(store).status.busy?.should be_true
      # The whole point: refresh_detail would have set_text'd the buffer back to the STORED
      # (empty) notes, so the operator's writeup vanished with no toast and nothing to retry.
      view.notes_copy_all.should contain("writeup")
      view.notes_insert_mode?.should be_true

      File.delete?(path)
      File.delete?("#{path}-wal")
      File.delete?("#{path}-shm")
    end

    it "severity_delta / status_delta report the rollback instead of silently snapping back" do
      path = File.tempname("gori-fnd-busy2", ".db")
      store = Gori::Store.open(path)
      store.insert_issue("t", Gori::Store::Severity::Low, "h.test", nil)
      view = IssuesView.new
      view.reload(store)
      view.open_detail(store)
      store.close

      view.severity_delta(1, store).should be_false
      view.status_delta(1, store).should be_false
      view.detail_issue.try(&.severity).should eq(Gori::Store::Severity::Low)

      File.delete?(path)
      File.delete?("#{path}-wal")
      File.delete?("#{path}-shm")
    end

    it "save_notes still reports success on a healthy store" do
      with_store do |store|
        store.insert_issue("t", Gori::Store::Severity::Low, "h.test", nil)
        view = IssuesView.new
        view.reload(store)
        view.open_detail(store)
        view.enter_notes_insert!
        "ok".each_char { |c| view.notes_insert(c) }
        view.save_notes(store).status.committed?.should be_true
        view.notes_insert_mode?.should be_false
        view.detail_issue.try(&.notes).should eq("ok")
      end
    end
  end
end

describe "Issues verbs" do
  it "registers issue.create and the issues detail/export verbs in the registry" do
    reg = Gori::Verbs.registry
    keymap = Gori::Verb::Keymap.build(reg)
    keymap.lookup(typed_chord("f", shift: true), Gori::Verb::Scope::Body).should eq("issue.create")
    keymap.lookup(typed_chord("enter"), Gori::Verb::Scope::Issues).should eq("issues.open")
    keymap.lookup(typed_chord("]"), Gori::Verb::Scope::IssuesDetail).should eq("nav.next-tab") # the Global chord; severity is a menu row
    keymap.lookup(typed_chord("}"), Gori::Verb::Scope::IssuesDetail).should eq("issue.status-up")
    keymap.lookup(typed_chord("t"), Gori::Verb::Scope::IssuesDetail).should eq("issue.edit-title")
    # `o` is UNBOUND in this scope: `issue.open-flow` opened "the linked flow", which is what
    # `s` does on RELATED's first row now that the primary flow IS that row.
    keymap.lookup(typed_chord("o"), Gori::Verb::Scope::IssuesDetail).should be_nil
    keymap.lookup(typed_chord("r"), Gori::Verb::Scope::IssuesDetail).should eq("issue.repeater-flow")
    reg["issue.open-flow"]?.should be_nil
    # export is a chord-less Global palette verb; the FORMAT comes from a picker, not the id
    reg["issues.export"]?.try(&.scope).should eq(Gori::Verb::Scope::Global)
    keymap.lookup(typed_chord("e", shift: true), Gori::Verb::Scope::Issues).should eq("issues.export-key")
  end
end

describe Gori::Tui::IssuesView do
  it "resets preview scrolling only when filtering or reloading changes the selection" do
    with_store do |store|
      marks_view(store) do |view, ids|
        view.wheel_preview(5)
        view.reload(store)
        view.preview_scroll.should eq(5)
        "host:b".each_char { |c| view.query_insert(c) }
        view.stop_query
        view.preview_scroll.should eq(0)
        view.wheel_preview(3)
        store.delete_issue(ids[2])
        view.reload(store)
        view.preview_scroll.should eq(0)
      end
    end
  end

  it "opens the current text even before a peer edit reaches the list" do
    with_store do |store|
      marks_view(store) do |view, ids|
        store.update_issue(ids.first, notes: "new")
        view.open_detail(store).should be_true
        view.notes_copy_all.should eq("new")
      end
    end
  end

  it "refuses a deleted row without opening its replacement" do
    with_store do |store|
      marks_view(store) do |view, ids|
        store.delete_issue(ids.first)
        view.open_detail(store).should be_false
        view.detail_open?.should be_false
        view.selected_id.should eq(ids[1])
      end
    end
  end

  it "preserves a filter when a jump target has disappeared" do
    with_store do |store|
      marks_view(store) do |view, ids|
        "host:b".each_char { |c| view.query_insert(c) }
        view.stop_query
        view.open_by_id(store, -1_i64).should be_false
        view.query.should eq("host:b")
        view.open_by_id(store, ids.first).should be_true
        view.query.should be_empty
        view.detail_issue.try(&.id).should eq(ids.first)
      end
    end
  end

  it "rejects negative row offsets and resets the preview on a jump to another row" do
    with_store do |store|
      marks_view(store) do |view, ids|
        view.row_id_at(-1).should be_nil
        view.wheel_preview(4)
        view.open_detail_id(ids.last, store).should be_true
        view.preview_scroll.should eq(0)
        view.detail_row_index.should eq(3)
      end
    end
  end

  it "copies each requested row once in display order even across a filter" do
    with_store do |store|
      marks_view(store) do |view, ids|
        "host:b".each_char { |c| view.query_insert(c) }
        view.stop_query
        view.copy_rows_text([ids.last, ids.first, ids.last, -1_i64]).should eq(
          "[#{Gori::Store::Severity::Critical.label}] crit (a.test)\n[#{Gori::Store::Severity::Info.label}] info (b.test)")
        view.copy_rows_text([] of Int64).should be_empty
      end
    end
  end

  it "does not truncate combining characters that fit in the title and host columns" do
    with_store do |store|
      host = "e\u0301" * 10
      title = "a\u0301" * 17
      store.insert_issue(title, Gori::Store::Severity::High, host, nil)
      view = IssuesView.new
      view.reload(store)
      b = MemoryBackend.new(40, 10)
      view.render(Screen.new(b), Rect.new(0, 0, 40, 10))
      b.cluster_row(2).should contain(title)
      b.cluster_row(2).should contain(host)
    end
  end

  it "previews twelve CRLF lines and the exact remainder, then reflects a peer edit" do
    previous = Gori::Settings.issues_preview
    begin
      Gori::Settings.issues_preview = true
      with_store do |store|
        notes = (1..1012).map { |i| "line #{i}" }.join("\r\n")
        id = store.insert_issue("doc", Gori::Store::Severity::Low, nil, nil, notes: notes)
        view = IssuesView.new
        view.reload(store)
        view.refresh_preview(store)
        b = MemoryBackend.new(80, 44)
        rect = Rect.new(0, 0, 80, 44)
        view.render(Screen.new(b), rect)
        b.row(29).strip.should eq("line 1")
        b.contains?("line 12").should be_true
        b.contains?("line 13").should be_false
        b.contains?("+1000 more lines").should be_true
        store.update_issue(id, notes: "changed")
        view.reload(store)
        view.refresh_preview(store)
        view.render(Screen.new(b), rect)
        b.contains?("changed").should be_true
      end
    ensure
      Gori::Settings.issues_preview = previous
    end
  end

  it "checks dirtiness again after undo and after accepting the peer text" do
    with_store do |store|
      id = store.insert_issue("title", Gori::Store::Severity::Low, nil, nil, notes: "one\r\ntwo")
      view = IssuesView.new
      view.open_by_id(store, id)
      view.enter_notes_insert!
      view.notes_insert('x')
      2.times { view.notes_dirty?.should be_true }
      view.notes_undo
      view.notes_dirty?.should be_false
      view.notes_insert('y')
      store.update_issue(id, notes: "peer\r\ntext")
      view.take_stored_notes(store).should be_true
      view.notes_dirty?.should be_false
      view.notes_copy_all.should eq("peer\ntext")
      view.notes_undo
      view.notes_dirty?.should be_true
      view.notes_copy_all.should eq("yone\ntwo")
    end
  end

  it "announces a renewed peer divergence after a return to the baseline" do
    with_store do |store|
      id = store.insert_issue("title", Gori::Store::Severity::Low, nil, nil)
      view = IssuesView.new
      view.open_by_id(store, id)
      view.enter_notes_insert!
      view.notes_insert('x')
      2.times do
        store.update_issue(id, notes: "peer")
        view.refresh_detail(store, announce: true).should be_true
        view.refresh_detail(store, announce: true).should be_false
        store.update_issue(id, notes: "")
        view.refresh_detail(store, announce: true).should be_false
      end
      view.notes_copy_all.should eq("x")
    end
  end

  it "releases the notes document and undo history when detail closes" do
    with_store do |store|
      id = store.insert_issue("title", Gori::Store::Severity::Low, nil, nil, notes: "many\nlines")
      view = IssuesView.new
      view.open_by_id(store, id)
      view.enter_notes_insert!
      view.notes_insert('x')
      view.save_notes(store)
      view.close_detail
      view.notes_copy_all.should be_empty
      view.notes_dirty?.should be_false
      view.@notes.undoable?.should be_false
      view.open_detail(store)
      view.notes_copy_all.should eq("xmany\nlines")
    end
  end

  it "does not overwrite a peer edit by stepping past a displayed boundary" do
    with_store do |store|
      id = store.insert_issue("title", Gori::Store::Severity::Critical, nil, nil)
      view = IssuesView.new
      view.open_by_id(store, id)
      store.update_issue(id, severity: Gori::Store::Severity::Low, status: Gori::Store::Status::Confirmed)
      view.severity_delta(1, store).should be_true
      view.status_delta(-1, store).should be_true
      stored = store.get_issue(id).not_nil!
      stored.severity.should eq(Gori::Store::Severity::Low)
      stored.status.should eq(Gori::Store::Status::Confirmed)
    end
  end

  it "previews the row under the cursor, and survives notes it cannot read" do
    previous = Gori::Settings.issues_preview
    begin
      Gori::Settings.issues_preview = true
      with_store do |store|
        store.insert_issue("first", Gori::Store::Severity::High, nil, nil, notes: "alpha body")
        store.insert_issue("second", Gori::Store::Severity::Low, nil, nil, notes: "")
        view = IssuesView.new
        view.reload(store)
        shown = -> do
          MemoryBackend.new(80, 44).tap { |b| view.render(Screen.new(b), Rect.new(0, 0, 80, 44)) }
        end
        shown.call.contains?("notes  (empty)").should be_false # not read is not empty
        view.refresh_preview(store)
        shown.call.contains?("alpha body").should be_true
        view.move(1)
        view.refresh_preview(store)
        shown.call.contains?("alpha body").should be_false
        shown.call.contains?("notes  (empty)").should be_true
        view.move(-1)
        store.@db.exec("ALTER TABLE issues RENAME TO issues_gone")
        view.refresh_preview(store)
        shown.call.contains?("first").should be_true
        shown.call.contains?("notes  (empty)").should be_false
      end
    ensure
      Gori::Settings.issues_preview = previous
    end
  end

  it "counts internal empty lines at the preview cutoff without counting trailing whitespace" do
    previous = Gori::Settings.issues_preview
    begin
      Gori::Settings.issues_preview = true
      with_store do |store|
        notes = ("한글\n" * 10) + "\nlast"
        id = store.insert_issue("doc", Gori::Store::Severity::Low, nil, nil, notes: notes + "\r\n ")
        view = IssuesView.new
        rect = Rect.new(0, 0, 80, 44)
        view.reload(store)
        view.refresh_preview(store)
        b = MemoryBackend.new(80, 44)
        view.render(Screen.new(b), rect)
        b.contains?("last").should be_true
        b.contains?("more lines").should be_false
        store.update_issue(id, notes: notes + "\r\nnext")
        view.reload(store)
        view.refresh_preview(store)
        view.render(Screen.new(b), rect)
        b.contains?("next").should be_false
        b.contains?("+1 more line").should be_true
        b.contains?("+1 more lines").should be_false
      end
    ensure
      Gori::Settings.issues_preview = previous
    end
  end
end
