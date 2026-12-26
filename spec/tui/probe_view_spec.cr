require "../spec_helper"
require "../support/memory_backend"

private def view_store(&)
  path = File.tempname("gori-probeview", ".db")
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

# Where `text` starts on the rendered grid — the filter bar's row is layout-dependent (the
# MODE band sits above it), so the examples below locate it rather than pinning a row number.
private def find_cell(backend, text : String) : {Int32, Int32}
  (0...backend.size[1]).each do |y|
    if x = backend.row(y).index(text)
      return {x, y}
    end
  end
  raise "#{text.inspect} is not on the rendered grid"
end

private def seed(store, code, host)
  store.upsert_probe_issue(
    Gori::Probe::Detection.new(code, "headers", host, "https://#{host}/", "t", Gori::Store::Severity::Low))
end

# A writer batch rolled back under a cross-process lock while reads still serve the row — the
# shape `exec_task_ok` answers false for. No return annotations, so a revert still compiles.
private class ProbeWriteFailingStore < Gori::Store
  def update_probe_issue_status(id : Int64, status : Gori::Store::Status)
    false
  end

  def delete_probe_issue(id : Int64)
    false
  end

  def clear_probe_issues
    false
  end
end

private def with_probe_write_failing_store(&)
  path = File.tempname("gori-probeview-busy", ".db")
  db = DB.open("sqlite3:#{path}?journal_mode=wal&synchronous=normal&busy_timeout=5000")
  Gori::SafeRegexp.install(db)
  Gori::Store::Schema.migrate!(db)
  store = ProbeWriteFailingStore.new(db)
  begin
    yield store
  ensure
    store.close
    File.delete?(path)
    File.delete?("#{path}-wal")
    File.delete?("#{path}-shm")
  end
end

describe Gori::Tui::ProbeView do
  # The controller toasts a failure from these answers rather than "issue dismissed"/deleted.
  it "reports a dismiss or delete that did not commit" do
    with_probe_write_failing_store do |store|
      seed(store, "missing_hsts", "a.test")
      view = Gori::Tui::ProbeView.new
      view.reload(store)
      id = view.target_issue.not_nil!.id
      view.toggle_dismiss(store).should eq({Gori::Store::Status::Open, Gori::Store::Status::Open})
      view.delete_by_id(store, id).should be_false
      view.open_detail(store)
      view.clear(store).should be_false
      view.detail_open?.should be_true
      store.probe_issues.map(&.id).should contain(id)
    end
  end

  it "defaults to an open-only lens: dismissing empties the visible list but keeps the rows" do
    view_store do |store|
      seed(store, "missing_hsts", "a.test")
      seed(store, "missing_csp", "a.test")
      view = Gori::Tui::ProbeView.new
      view.reload(store)
      view.empty?.should be_false
      view.target_issue.should_not be_nil

      view.toggle_dismiss(store)      # mute the current target
      view.toggle_dismiss(store)      # selection clamps to the remaining open one → mute it too
      view.target_issue.should be_nil # nothing left in the open-only lens
      view.empty?.should be_false     # ...but @all still holds the two dismissed rows

      view.toggle_show_closed.should be_true # reveal triaged rows
      view.target_issue.should_not be_nil
    end
  end

  it "toggles a single issue open ⇄ false-positive" do
    view_store do |store|
      seed(store, "missing_hsts", "a.test")
      view = Gori::Tui::ProbeView.new
      view.reload(store)
      view.target_issue.not_nil!.status.open?.should be_true

      view.toggle_dismiss(store).try(&.[1].false_positive?).should be_true
      view.target_issue.should be_nil # dropped from the open-only lens

      view.toggle_show_closed                                    # reveal it
      view.toggle_dismiss(store).try(&.[1].open?).should be_true # un-dismiss
    end
  end

  # The `/` bar is coloured from the SAME predicate the parser dispatches on, so a token
  # painted as a field is one the backend really implements. Without `known` an unrecognised
  # `hsot:` rendered in the same confident blue as `host:` — the one visible signal while
  # typing, saying the opposite of the truth, since the whole token free-texts and matches
  # nothing.
  it "paints a misspelled filter field as free text, not as a field" do
    view_store do |store|
      seed(store, "missing_hsts", "a.test")
      view = Gori::Tui::ProbeView.new
      view.reload(store)
      view.start_query
      "hsot:acme".each_char { |c| view.query_insert(c) }

      backend = MemoryBackend.new(80, 10)
      view.render(Gori::Tui::Screen.new(backend), Gori::Tui::Rect.new(0, 0, 80, 10))
      x, y = find_cell(backend, "hsot:acme")
      backend.fg_at(x, y).should eq(Gori::Tui::Theme.muted) # SpanKind::UnknownField
    end
  end

  # The other half of the same signal: once the query is committed and the list is empty, the
  # muted paint is gone from view and "no findings match" is all that is left — the same words a
  # correct query with no findings earns.
  it "names a misspelled filter field in the empty-state" do
    view_store do |store|
      seed(store, "missing_hsts", "a.test")
      view = Gori::Tui::ProbeView.new
      view.reload(store)
      view.start_query
      "catgory:xss".each_char { |c| view.query_insert(c) }
      view.stop_query

      backend = MemoryBackend.new(80, 10)
      view.render(Gori::Tui::Screen.new(backend), Gori::Tui::Rect.new(0, 0, 80, 10))
      rows = (0...10).map { |y| backend.row(y) }.join("\n")
      rows.should contain("unknown field `catgory:`")
      rows.should contain("did you mean `category:`")
    end
  end

  it "still paints a real field, alias included, as a field" do
    view_store do |store|
      seed(store, "missing_hsts", "a.test")
      view = Gori::Tui::ProbeView.new
      view.reload(store)
      view.start_query
      "cat:tech".each_char { |c| view.query_insert(c) }

      backend = MemoryBackend.new(80, 10)
      view.render(Gori::Tui::Screen.new(backend), Gori::Tui::Rect.new(0, 0, 80, 10))
      x, y = find_cell(backend, "cat:tech")
      backend.fg_at(x, y).should eq(Gori::Tui::Theme.syn_header)
    end
  end

  it "renders the breadcrumb on the detail's top frame border (framed path)" do
    view_store do |store|
      seed(store, "missing_hsts", "a.test")
      view = Gori::Tui::ProbeView.new
      view.reload(store)
      view.open_detail(store).should be_true

      backend = MemoryBackend.new(80, 16)
      screen = Gori::Tui::Screen.new(backend)
      Gori::Tui::BodyChrome.framed(screen, Gori::Tui::Rect.new(0, 0, 80, 16), true) do |inner|
        view.render(screen, inner)
      end
      row = backend.row(0)
      row.includes?("‹ PROBE").should be_true
      row.includes?("1/1").should be_true
    end
  end

  it "honours an explicit status: filter even with the open-only lens (bypasses the default)" do
    view_store do |store|
      seed(store, "missing_hsts", "a.test")
      view = Gori::Tui::ProbeView.new
      view.reload(store)
      view.toggle_dismiss(store) # now false-positive, hidden by default
      view.target_issue.should be_nil

      "status:fp".each_char { |c| view.query_insert(c) }
      view.target_issue.should_not be_nil # the explicit status term reveals it
    end
  end

  it "filters the issue list to in-scope hosts once the scope lens is ON" do
    view_store do |store|
      seed(store, "missing_hsts", "a.test")
      seed(store, "missing_hsts", "b.test")

      scope = Gori::Scope.load(store)
      scope.add("include", "host", "a.test")
      scope.active?.should be_false # configured but not enabled yet

      view = Gori::Tui::ProbeView.new
      view.grouping = :off # flat, so each host is drawn by name
      view.set_scope(scope)
      view.reload(store)
      view.empty?.should be_false

      # Lens off ⇒ both hosts show up.
      b0 = MemoryBackend.new(80, 20)
      view.render(Gori::Tui::Screen.new(b0), Gori::Tui::Rect.new(0, 0, 80, 20))
      b0.contains?("a.test").should be_true
      b0.contains?("b.test").should be_true

      scope.enable
      view.reload(store)
      b1 = MemoryBackend.new(80, 20)
      view.render(Gori::Tui::Screen.new(b1), Gori::Tui::Rect.new(0, 0, 80, 20))
      b1.contains?("a.test").should be_true
      b1.contains?("b.test").should be_false
      # The filter bar's chip says on/off the way the header's does (`intercept:on(N)`).
      b0.contains?("scope:off").should be_true
      b1.contains?("scope:on(1)").should be_true
    end
  end

  it "shows the scope-lens empty hint (not the triage hint) when the lens empties the list" do
    view_store do |store|
      seed(store, "missing_hsts", "a.test")

      scope = Gori::Scope.load(store)
      scope.add("include", "host", "other.test") # excludes a.test → in-scope set empty
      scope.enable

      view = Gori::Tui::ProbeView.new
      view.set_scope(scope)
      view.reload(store)

      b = MemoryBackend.new(80, 20)
      view.render(Gori::Tui::Screen.new(b), Gori::Tui::Rect.new(0, 0, 80, 20))
      rows = (0...20).map { |y| b.row(y) }.join("\n")
      rows.should contain("no findings in scope")
      rows.should contain("s clears the scope lens")
    end
  end

  it "drops the MODE band tech chip for a fingerprint seen only on an out-of-scope host" do
    view_store do |store|
      store.upsert_probe_issue(
        Gori::Probe::Detection.new("tech_grpc", "tech", "a.test", "https://a.test/", "gRPC detected", Gori::Store::Severity::Info))

      scope = Gori::Scope.load(store)
      scope.add("include", "host", "other.test")
      scope.enable

      view = Gori::Tui::ProbeView.new
      view.set_scope(scope)
      view.reload(store)

      b = MemoryBackend.new(80, 20)
      view.render(Gori::Tui::Screen.new(b), Gori::Tui::Rect.new(0, 0, 80, 20))
      b.contains?("gRPC").should be_false
    end
  end

  # The host is right-aligned by its DISPLAY width: counted in chars, a wide-character host got
  # a slot half its width and was cut.
  it "draws a wide-character host whole" do
    view_store do |store|
      seed(store, "missing_hsts", "例え例え.test")
      view = Gori::Tui::ProbeView.new
      view.reload(store)
      b = MemoryBackend.new(100, 20)
      view.render(Gori::Tui::Screen.new(b), Gori::Tui::Rect.new(0, 0, 100, 20))
      b.contains?("例 え 例 え .test").should be_true # a wide glyph owns the cell after it
    end
  end

  it "re-anchors selection by issue id across reload (not by list index)" do
    view_store do |store|
      seed(store, "missing_hsts", "a.test")
      seed(store, "missing_csp", "b.test")
      view = Gori::Tui::ProbeView.new
      view.reload(store)
      first = view.target_issue.not_nil!.id
      view.move(1)
      second = view.target_issue.not_nil!
      second.id.should_not eq(first)

      # A new higher-severity (or newer) issue can reshuffle indices; id stays put.
      seed(store, "cookie_secure", "c.test")
      view.reload(store)
      view.target_issue.not_nil!.id.should eq(second.id)
    end
  end

  it "bulk-dismiss-by-code respects the scope lens (mutes only in-scope hosts)" do
    view_store do |store|
      seed(store, "missing_hsts", "a.test") # in scope
      seed(store, "missing_hsts", "b.test") # out of scope
      scope = Gori::Scope.load(store)
      scope.add("include", "host", "a.test")
      scope.enable
      Gori::Tui::ProbeController.dismiss_open_by_code(store, scope, "missing_hsts").should eq(1) # only the in-scope host counted…
      store.probe_issues.find! { |i| i.host == "b.test" }.status.open?.should be_true            # …and muted
      store.probe_issues.find! { |i| i.host == "a.test" }.status.false_positive?.should be_true
    end
  end

  it "bulk-dismiss-by-code mutes every host when the scope lens is off" do
    view_store do |store|
      seed(store, "missing_hsts", "a.test")
      seed(store, "missing_hsts", "b.test")
      Gori::Tui::ProbeController.dismiss_open_by_code(store, nil, "missing_hsts").should eq(2)
      store.probe_issues.select(&.code.== "missing_hsts").all?(&.status.false_positive?).should be_true
    end
  end

  it "delete_by_id removes the chosen issue even after the selection has moved" do
    view_store do |store|
      seed(store, "missing_hsts", "a.test")
      seed(store, "missing_csp", "a.test")
      view = Gori::Tui::ProbeView.new
      view.reload(store)
      chosen = view.target_issue.not_nil!
      view.move(1) # selection now points at the OTHER issue
      view.target_issue.not_nil!.id.should_not eq(chosen.id)
      view.delete_by_id(store, chosen.id) # deletes the captured id, not the current selection
      store.probe_issues.map(&.id).should_not contain(chosen.id)
      store.probe_issues.size.should eq(1)
    end
  end

  # The AFFECTED list is the finding's evidence and its rows led nowhere: `o` opens the group's
  # ONE sample flow, so 49 of a 50-URL group were unreachable from the detail that listed them.
  # `affected_url` is what `probe.open-affected` (↵) resolves through.
  it "reports the affected URL under the caret, and follows the caret down the list" do
    view_store do |store|
      %w[/a /b /c].each do |path|
        store.upsert_probe_issue(Gori::Probe::Detection.new("missing_hsts", "headers", "a.test",
          "https://a.test#{path}", "t", Gori::Store::Severity::Low))
      end
      view = Gori::Tui::ProbeView.new
      view.reload(store)
      view.affected_url.should be_nil # no detail open yet
      view.open_detail(store).should be_true
      view.affected_url.should eq("https://a.test/a")

      view.detail_move(1, false)
      view.affected_url.should eq("https://a.test/b")
      view.detail_move(1, false)
      view.affected_url.should eq("https://a.test/c")
      view.detail_move(1, false) # clamped at the last row, not walked off the end
      view.affected_url.should eq("https://a.test/c")

      view.close_detail
      view.affected_url.should be_nil
    end
  end

  # The caret has to be CARRIED somewhere non-zero for this to test anything: a row-3 caret
  # surviving into a 1-URL issue reads `affected[3]?` → nil → "no affected URL selected" on a
  # finding that plainly has a URL. Sitting on row 0 both times asserts nothing, which is what
  # this used to do.
  #
  # `close_detail` and `open_detail` BOTH reset the pane and either one alone is sufficient
  # (the detail is always closed before another opens — `probe.open` only resolves in the list
  # scope), so this pins the property, not one of the two lines: whichever of them survives, a
  # carried caret must resolve against the list it is now pointing at.
  it "re-points the affected caret at the newly opened issue's own URLs" do
    view_store do |store|
      # Seeded oldest-first: the list sorts severity DESC, last_seen DESC, so the 4-URL group
      # lands on row 0 and the 1-URL one below it.
      store.upsert_probe_issue(Gori::Probe::Detection.new("missing_csp", "headers", "b.test",
        "https://b.test/only", "t", Gori::Store::Severity::Low))
      %w[/one /two /three /four].each do |path|
        store.upsert_probe_issue(Gori::Probe::Detection.new("missing_hsts", "headers", "a.test",
          "https://a.test#{path}", "t", Gori::Store::Severity::Low))
      end
      view = Gori::Tui::ProbeView.new
      view.reload(store)
      view.open_detail(store)
      3.times { view.detail_move(1, false) } # caret on the 4-URL issue's LAST row
      view.affected_url.should eq("https://a.test/four")

      view.close_detail
      view.move(1)
      view.open_detail(store)
      # Not nil, and not `affected[3]` of a list that only has one entry.
      view.affected_url.should eq("https://b.test/only")
    end
  end

  # ↑/↓ address URLs, not drawn rows: the pane soft-wraps, so a URL wider than the pane spans
  # several visual rows, and `ReadPane#move` would leave `↵`/`y` pointed at the same entry for
  # every press but the last. The render is what turns wrapping on (it is what measures the
  # content width), hence the explicit narrow draw.
  it "steps one URL per arrow even when a URL wraps across several rows" do
    view_store do |store|
      long = "https://a.test/#{"x" * 140}"
      ["#{long}/one", "#{long}/two"].each do |u|
        store.upsert_probe_issue(Gori::Probe::Detection.new("missing_hsts", "headers", "a.test",
          u, "t", Gori::Store::Severity::Low))
      end
      view = Gori::Tui::ProbeView.new
      view.reload(store)
      view.open_detail(store)
      screen = Gori::Tui::Screen.new(MemoryBackend.new(80, 24))
      view.render(screen, Gori::Tui::Rect.new(0, 0, 80, 24)) # 155-char URLs over ~78 columns
      view.affected_url.should eq("#{long}/one")

      view.detail_move(1, false)
      view.affected_url.should eq("#{long}/two") # ONE press, not three
      view.detail_move(-1, false)
      view.affected_url.should eq("#{long}/one")
    end
  end

  it "keeps the MODE chip visible on a narrow band when all severities are present" do
    view_store do |store|
      sevs = [Gori::Store::Severity::Info, Gori::Store::Severity::Low, Gori::Store::Severity::Medium,
              Gori::Store::Severity::High, Gori::Store::Severity::Critical]
      sevs.each_with_index do |sv, si|
        20.times do |k|
          store.upsert_probe_issue(Gori::Probe::Detection.new("c#{si}x#{k}", "headers",
            "h#{si}-#{k}.test", "https://h/", "t", sv))
        end
      end
      view = Gori::Tui::ProbeView.new
      view.reload(store)
      b = MemoryBackend.new(30, 20) # narrow: tallies would otherwise overpaint the mode chip
      view.render(Gori::Tui::Screen.new(b), Gori::Tui::Rect.new(0, 0, 30, 20))
      b.row(0).should contain(" PASSIVE ") # the mode chip text survives intact
    end
  end

  # The closed toggle ends the band, after the tallies: ahead of them `CLOSED L:1` read as a
  # heading for the counts. The click target moves with it.
  it "draws +CLOSED after the severity tallies and hit-tests it there" do
    view_store do |store|
      seed(store, "x.one", "a.test")
      view = Gori::Tui::ProbeView.new
      view.set_registry(Gori::Verbs.registry)
      view.reload(store)
      rect = Gori::Tui::Rect.new(0, 0, 100, 16)
      backend = MemoryBackend.new(100, 16)
      view.render(Gori::Tui::Screen.new(backend), rect)
      row = backend.row(0)
      tally = row.index!("L:1")
      badge = row.index!("+CLOSED")
      tally.should be < badge
      view.mode_band_hit(rect, badge, 0).should eq(:closed)
      view.mode_band_hit(rect, tally, 0).should be_nil
    end
  end

  it "gives a narrow band to the tallies before the +CLOSED badge" do
    view_store do |store|
      seed(store, "x.one", "a.test")
      view = Gori::Tui::ProbeView.new
      view.set_registry(Gori::Verbs.registry)
      view.reload(store)
      # ` PASSIVE ` + gap + `L:1` fits in 16 columns; the nine-column badge does not.
      rect = Gori::Tui::Rect.new(0, 0, 16, 16)
      backend = MemoryBackend.new(16, 16)
      view.render(Gori::Tui::Screen.new(backend), rect)
      backend.row(0).should contain("L:1")
      backend.row(0).should_not contain("CLOSED")
      (0...16).none? { |x| view.mode_band_hit(rect, x, 0) == :closed }.should be_true
    end
  end

  it "uses live keys for the mode and closed-issues chips" do
    previous = Gori::Settings.keymap_overrides
    begin
      Gori::Settings.keymap_overrides = {"probe.mode" => ["shift-m"], "probe.toggle-closed" => ["shift-a"]}
      view_store do |store|
        view = Gori::Tui::ProbeView.new
        view.set_registry(Gori::Verbs.registry)
        view.reload(store)
        backend = MemoryBackend.new(100, 16)
        view.render(Gori::Tui::Screen.new(backend), Gori::Tui::Rect.new(0, 0, 100, 16))
        backend.row(0).should contain(" PASSIVE ")
        backend.row(0).should contain(" +CLOSED ")
        backend.row(0).should_not contain("⇧M") # the border states the mode; the footer names the key
        backend.contains?("␣s scope:off").should be_true
      end
    ensure
      Gori::Settings.keymap_overrides = previous
    end
  end

  # The live-refresh paths ask `issues_moved?` before paying for a reload. It must answer true
  # for every write a reload would show — this process's, via `probe_generation`, and a PEER's,
  # via the store fingerprint — and false otherwise, or the tab reloads for nothing.
  describe "#issues_moved?" do
    it "is true before the first reload, false right after it, and true after an own write" do
      view_store do |store|
        seed(store, "missing_hsts", "a.test")
        view = Gori::Tui::ProbeView.new
        view.issues_moved?(store).should be_true
        view.reload(store)
        view.issues_moved?(store).should be_false
        view.issues_moved?(store, peers: true).should be_false

        seed(store, "missing_hsts", "a.test") # a re-hit: an UPDATE, the row count unchanged
        view.issues_moved?(store).should be_true
        view.reload(store)
        view.issues_moved?(store).should be_false
      end
    end

    it "sees every kind of peer write through the fingerprint, which the generation cannot" do
      path = File.tempname("gori-probeview-peer", ".db")
      store = Gori::Store.open(path)
      peer = Gori::Store.open(path)
      begin
        seed(store, "missing_hsts", "a.test")
        seed(store, "missing_csp", "b.test")
        view = Gori::Tui::ProbeView.new
        view.reload(store)
        id = store.probe_issues.find!(&.code.==("missing_csp")).id

        writes = [
          -> { seed(peer, "missing_hsts", "a.test") },                                   # re-hit
          -> { seed(peer, "missing_xfo", "c.test") },                                    # insert
          -> { peer.update_probe_issue_status(id, Gori::Store::Status::FalsePositive) }, # triage
          -> { peer.dismiss_probe_by_host("a.test") },                                   # bulk
          -> { peer.delete_probe_issue(id) },                                            # delete
          -> { peer.clear_probe_issues },                                                # clear
        ]
        writes.each_with_index do |write, n|
          sleep 2.milliseconds # `last_seen` is microseconds; keep each write's stamp distinct
          write.call
          # This process's counter never moved — only the fingerprint can say so.
          view.issues_moved?(store).should be_false
          view.issues_moved?(store, peers: true).should be_true, "peer write ##{n} went unseen"
          view.reload(store)
          view.issues_moved?(store, peers: true).should be_false
        end
        view.row_count.should eq(0)
      ensure
        peer.close
        store.close
        File.delete?(path)
        File.delete?("#{path}-wal")
        File.delete?("#{path}-shm")
      end
    end

    # A MAX(last_seen) key missed any UPDATE whose stamp was not the table's newest: here one
    # row carries a stamp from a clock running ahead, so a peer's dismiss of ANOTHER row, stamped
    # with the real time, never raised the maximum and the list kept showing it open.
    it "sees a peer's triage when another row is stamped ahead of this clock" do
      path = File.tempname("gori-probeview-skew", ".db")
      store = Gori::Store.open(path)
      peer = Gori::Store.open(path)
      begin
        seed(store, "missing_hsts", "a.test")
        seed(store, "missing_csp", "b.test")
        future = Time.utc.to_unix * 1_000_000 + 3_600_000_000_i64
        store.@db.exec("UPDATE probe_issues SET last_seen = ? WHERE code = 'missing_hsts'", future)
        view = Gori::Tui::ProbeView.new
        view.reload(store)
        id = store.probe_issues.find!(&.code.==("missing_csp")).id
        peer.update_probe_issue_status(id, Gori::Store::Status::FalsePositive)
        view.issues_moved?(store, peers: true).should be_true
      ensure
        peer.close
        store.close
        File.delete?(path)
        File.delete?("#{path}-wal")
        File.delete?("#{path}-shm")
      end
    end

    # The one write the fingerprint does not see: a history clear nulling a finding's sample
    # flow. The detail re-reads its own row on every data_version tick (`reload_meta`), so it
    # still drops the dead link without a list reload.
    it "refreshes the open detail's sample flow without a list reload" do
      view_store do |store|
        fid = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_000_000_i64, scheme: "https", host: "a.test", port: 443,
          method: "GET", target: "/", http_version: "HTTP/1.1",
          head: "GET / HTTP/1.1\r\nHost: a.test\r\n\r\n".to_slice,
          source: Gori::FlowSource::Kind::Proxy))
        store.upsert_probe_issue(Gori::Probe::Detection.new("missing_hsts", "headers", "a.test",
          "https://a.test/", "t", Gori::Store::Severity::Low, nil, fid))
        view = Gori::Tui::ProbeView.new
        view.reload(store)
        view.open_detail(store).should be_true
        view.detail_flow.should_not be_nil

        store.clear_flows.should be_true
        view.issues_moved?(store, peers: true).should be_false
        view.reload_meta(store)
        view.detail_issue.not_nil!.sample_flow_id.should be_nil
        view.detail_flow.should be_nil
      end
    end
  end

  # The list holds `Store#probe_issue_rows` — a URL COUNT, not the URLs. Every place that shows
  # or copies URLs reads the full row by id, so these pin that each one still gets them.
  describe "on the list projection" do
    it "draws the row's ×N from the count and the preview's URLs from the selected row" do
      prev = Gori::Settings.probe_preview
      Gori::Settings.probe_preview = true
      begin
        view_store do |store|
          %w[/a /b /c].each do |path|
            store.upsert_probe_issue(Gori::Probe::Detection.new("missing_hsts", "headers", "a.test",
              "https://a.test#{path}", "Missing HSTS", Gori::Store::Severity::Low))
          end
          store.upsert_probe_issue(Gori::Probe::Detection.new("missing_csp", "headers", "b.test",
            "https://b.test/only", "Missing CSP", Gori::Store::Severity::Info))
          view = Gori::Tui::ProbeView.new
          view.reload(store)
          b = MemoryBackend.new(100, 30)
          view.render(Gori::Tui::Screen.new(b), Gori::Tui::Rect.new(0, 0, 100, 30))
          b.contains?("×3").should be_true
          b.contains?("AFFECTED (3)").should be_true
          b.contains?("https://a.test/c").should be_true

          # The cursor moves with no store in reach; the tab's draw syncs the preview first.
          view.move(1)
          view.sync_preview(store)
          b2 = MemoryBackend.new(100, 30)
          view.render(Gori::Tui::Screen.new(b2), Gori::Tui::Rect.new(0, 0, 100, 30))
          b2.contains?("AFFECTED (1)").should be_true
          b2.contains?("https://b.test/only").should be_true
          b2.contains?("https://a.test/c").should be_false
        end
      ensure
        Gori::Settings.probe_preview = prev
      end
    end

    it "opens the detail on the full finding, URLs included" do
      view_store do |store|
        %w[/a /b].each do |path|
          store.upsert_probe_issue(Gori::Probe::Detection.new("missing_hsts", "headers", "a.test",
            "https://a.test#{path}", "t", Gori::Store::Severity::Low))
        end
        view = Gori::Tui::ProbeView.new
        view.reload(store)
        view.selected_issue.not_nil!.affected_count.should eq(2)
        view.open_detail(store).should be_true
        view.detail_issue.not_nil!.affected.should eq(["https://a.test/a", "https://a.test/b"])
      end
    end

    it "targets the row as it is NOW, and opens nothing for a row deleted since the reload" do
      view_store do |store|
        seed(store, "missing_hsts", "a.test")
        view = Gori::Tui::ProbeView.new
        view.reload(store)
        id = view.target_issue.not_nil!.id
        # A peer dismisses it after this view's reload: the fresh read sees it, the list does not.
        store.update_probe_issue_status(id, Gori::Store::Status::FalsePositive)
        view.target_issue.not_nil!.status.open?.should be_true
        view.fresh_target_issue(store).not_nil!.status.false_positive?.should be_true
        # …so `c` re-opens it (the toggle of its CURRENT status) instead of dismissing it again.
        view.toggle_dismiss(store).try(&.[1].open?).should be_true

        store.delete_probe_issue(id)
        view.fresh_target_issue(store).should be_nil
        view.open_detail(store).should be_false
        view.detail_open?.should be_false
      end
    end
  end
end
