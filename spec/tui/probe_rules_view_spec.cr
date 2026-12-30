require "../spec_helper"
require "../support/memory_backend"
require "../support/tui_contract"

private def rules_store(&)
  path = File.tempname("gori-rulesview", ".db")
  store = Gori::Store.open(path)
  begin
    yield store
  ensure
    store.close
    File.delete?(path)
    File.delete?("#{path}-wal")
    File.delete?("#{path}-shm")
  end
end

# Walk every selectable row via the view's own navigation and return them, so a test can find a
# rule row without reaching into private state.
private def all_rows(view : Gori::Tui::ProbeRulesView) : Array(Gori::Tui::ProbeRulesView::Row)
  view.move(-1000) # to the top
  rows = [] of Gori::Tui::ProbeRulesView::Row
  seen = Set(Int32).new
  loop do
    idx = view.selected_index
    break if seen.includes?(idx)
    seen << idx
    view.selected_row.try { |r| rows << r }
    view.move(1)
  end
  rows
end

private def find_row(view, title : String)
  all_rows(view).find { |r| r.title == title }
end

describe Gori::Tui::ProbeRulesView do
  it "badges the out-of-band rule 'needs OAST' until a listener exists" do
    rules_store do |store|
      view = Gori::Tui::ProbeRulesView.new
      view.reload(store)
      ["Blind SSRF (out-of-band)", "Blind OS command injection (out-of-band)", "XML external entity (out-of-band)",
       "Remote file inclusion (out-of-band)"].each do |title|
        row = find_row(view, title).not_nil!
        row.enabled?.should be_true # ships enabled — nothing to opt into
        row.note.should eq("needs OAST")
      end

      # A session nobody polls, as an imported project brings it: no payload is minted for it.
      id = store.insert_oast_session(nil, "interactsh", "https://oast.pro", "corr", "sec", nil, nil)
      view.reload(store)
      find_row(view, "Blind SSRF (out-of-band)").not_nil!.note.should eq("needs OAST")
      # A live one → the badge clears (the rule can now actually mint).
      store.touch_oast_session(id)
      view.reload(store)
      find_row(view, "Blind SSRF (out-of-band)").not_nil!.note.should eq("")
      find_row(view, "Blind OS command injection (out-of-band)").not_nil!.note.should eq("")
      find_row(view, "XML external entity (out-of-band)").not_nil!.note.should eq("")
      find_row(view, "Remote file inclusion (out-of-band)").not_nil!.note.should eq("")
    end
  end

  it "badges the default-off rule 'opt-in'" do
    rules_store do |store|
      view = Gori::Tui::ProbeRulesView.new
      view.reload(store)
      row = find_row(view, "HTTP request smuggling / desync (CL.TE/TE.CL/TE.TE, 0.CL-by-Expect, CL.0, H2.CL/H2.TE)").not_nil!
      row.enabled?.should be_false
      row.note.should eq("opt-in")
    end
  end

  it "carries each rule's description for the footer" do
    rules_store do |store|
      view = Gori::Tui::ProbeRulesView.new
      view.reload(store)
      find_row(view, "Open redirect").not_nil!.desc.should_not be_empty
    end
  end

  it "sums the enabled active request cost in the ACTIVE header, excluding OAST until ready" do
    rules_store do |store|
      view = Gori::Tui::ProbeRulesView.new
      view.reload(store)
      # Tall enough to reach the ACTIVE header below every passive row, however many there are.
      height = all_rows(view).size + 20
      backend = MemoryBackend.new(80, height)
      view.render(Gori::Tui::Screen.new(backend), Gori::Tui::Rect.new(0, 0, 80, height), true)
      active_hdr = (0...height).map { |y| backend.row(y) }.find { |line| line.includes?("ACTIVE RULES") }.not_nil!
      active_hdr.should contain("req/flow enabled")
    end
  end

  # The `/` bar (key audit, finding 2b). ~40 built-ins across three sections had no way to
  # narrow at all — the one list in the app most in need of the key eleven others already
  # bind. A LENS: nothing here writes, and `reload` rebuilds the source either way.
  it "narrows the list to matching rules, and drops a section whose rows all went" do
    rules_store do |store|
      view = Gori::Tui::ProbeRulesView.new
      view.reload(store)
      before = all_rows(view).size
      before.should be > 20

      view.filter.start
      view.filter.editing?.should be_true
      "cors".each_char { |ch| view.handle_filter_key(TuiContract.plain(ch)) }
      view.@filter.active?.should be_true

      rows = all_rows(view)
      rows.size.should be > 0
      rows.size.should be < before
      rows.each do |row|
        "#{row.title} #{row.meta} #{row.note} #{row.desc} #{row.rule_id}".downcase.should contain("cors")
      end

      backend = MemoryBackend.new(100, 30)
      view.render(Gori::Tui::Screen.new(backend), Gori::Tui::Rect.new(0, 0, 100, 30), true)
      body = (0...30).map { |y| backend.row(y) }.join("\n")
      backend.row(0).should contain("filter") # the bar takes the card's top row while shown
      # A header with nothing under it would read as a broken list rather than an empty one:
      # this project has no custom rules, so that section must not be drawn at all.
      body.should_not contain("CUSTOM RULES")

      # esc clears it and the whole list is back.
      view.handle_filter_key(TuiContract.key(Termisu::Input::Key::Escape))
      view.@filter.active?.should be_false
      all_rows(view).size.should eq(before)
    end
  end

  it "keeps the cursor on the same rule across a narrowing" do
    rules_store do |store|
      view = Gori::Tui::ProbeRulesView.new
      view.reload(store)
      target = all_rows(view).find(&.title.downcase.includes?("cors")).not_nil!
      view.move(-1000)
      while view.selected_row.try(&.rule_id) != target.rule_id
        view.move(1)
      end

      view.filter.start
      "cors".each_char { |ch| view.handle_filter_key(TuiContract.plain(ch)) }
      view.selected_row.not_nil!.rule_id.should eq(target.rule_id)
    end
  end

  it "shows the selected rule's description in the footer" do
    rules_store do |store|
      view = Gori::Tui::ProbeRulesView.new
      view.reload(store)
      view.move(-1000) # top: first passive rule
      backend = MemoryBackend.new(80, 20)
      view.render(Gori::Tui::Screen.new(backend), Gori::Tui::Rect.new(0, 0, 80, 20), true)
      footer = backend.row(19)
      sel = view.selected_row.not_nil!
      footer.strip.should_not be_empty
      # the footer shows THIS rule's description (its leading words)
      footer.should contain(sel.desc[0, 12])
    end
  end
end
