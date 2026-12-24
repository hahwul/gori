require "../spec_helper"
require "../support/memory_backend"

include Gori::Tui

# Guards the Project tab DESCRIPTION scroll fix: a long description must scroll inside
# its card (mouse wheel → TextArea#scroll_view) instead of spilling past the page, and
# the wheel must hit the pane UNDER the pointer (ProjectView#pane_at, as the controller
# routes it). The core viewport-scroll mechanism is tested on TextArea directly.

# Reset the global + per-project network layer to a known baseline (specs share Gori::Settings).
private def reset_projnet
  Gori::Settings.project_bind_host = nil
  Gori::Settings.project_bind_port = nil
  Gori::Settings.project_upstream_proxy = nil
  Gori::Settings.project_upstream_destination = nil
  Gori::Settings.project_upstream_auth = nil
  Gori::Settings.project_upstream_auth_error = nil
  Gori::Settings.bind_host = "127.0.0.1"
  Gori::Settings.bind_port = 8070
  Gori::Settings.upstream_proxy = ""
  Gori::Settings.cli_bind_host = nil
  Gori::Settings.cli_bind_port = nil
end

private def render_ta(ta : TextArea, h : Int32) : MemoryBackend
  b = MemoryBackend.new(40, h)
  ta.render(Screen.new(b), Rect.new(0, 0, 40, h), cursor: false)
  b
end

# Render with a live caret into a `w`×3 grid and return the top row (for the
# horizontal-scroll assertions).
private def render_row0(ta : TextArea, w : Int32, highlight : Symbol? = nil) : String
  b = MemoryBackend.new(w, 3)
  ta.render(Screen.new(b), Rect.new(0, 0, w, 3), cursor: true, highlight: highlight)
  b.row(0)
end

describe "TextArea#scroll_view" do
  lines = (1..20).map { |i| "row%02d" % i }.join("\n")

  it "shifts the viewport immediately (independent of the cursor) and clamps both ends" do
    ta = TextArea.new(lines)
    render_ta(ta, 5).row(0).includes?("row01").should be_true # top before scrolling

    ta.scroll_view(3)                                         # one wheel notch (±3)
    render_ta(ta, 5).row(0).includes?("row04").should be_true # window jumped, cursor wasn't at the edge

    ta.scroll_view(100) # past the end → clamp to the last full window
    b = render_ta(ta, 5)
    b.row(0).includes?("row16").should be_true # 20 lines − 5 rows = scroll 15
    b.row(4).includes?("row20").should be_true # last line sits at the bottom, still inside

    ta.scroll_view(-100) # back past the top → clamp to 0
    render_ta(ta, 5).row(0).includes?("row01").should be_true
  end

  it "is a no-op before the first render (height unknown) and when the buffer already fits" do
    ta = TextArea.new(lines)
    ta.scroll_view(5) # no render yet ⇒ @last_h == 0
    render_ta(ta, 5).row(0).includes?("row01").should be_true

    short = TextArea.new("a\nb\nc")
    render_ta(short, 10) # 3 lines fit in 10 rows
    short.scroll_view(5)
    render_ta(short, 10).row(0).includes?("a").should be_true
  end
end

describe "TextArea horizontal scroll (follow_x)" do
  long = "HEAD" + ("." * 52) + "TAIL" # one 60-column line, head/tail tagged

  it "scrolls a long line sideways to keep the cursor visible, and resets when it fits" do
    ta = TextArea.new(long)
    ta.follow_x = true
    row = render_row0(ta, 20)
    row.includes?("HEAD").should be_true # caret at col 0 → window pinned to the start
    row.includes?("TAIL").should be_false

    ta.move(0, 1000) # caret to the end of the line
    row = render_row0(ta, 20)
    row.includes?("TAIL").should be_true  # tail scrolled into view next to the caret
    row.includes?("HEAD").should be_false # head scrolled off the left edge

    ta.move(0, -1000)                                    # caret back to the start
    render_row0(ta, 20).includes?("HEAD").should be_true # window slid back to 0
  end

  it "leaves long lines clipped at the start when follow_x is off (default — other editors)" do
    ta = TextArea.new(long) # follow_x defaults to false
    ta.move(0, 1000)        # caret past the right edge
    row = render_row0(ta, 20)
    row.includes?("HEAD").should be_true  # no horizontal scroll → head stays put
    row.includes?("TAIL").should be_false # legacy right-clip: tail is never reached
  end

  it "handles a wide-glyph (Hangul) line straddling the scroll boundary without drifting" do
    wide = "시작" + ("가" * 26) + "끝" # 4 + 52 + 2 = 58 columns; the cut lands mid-가
    ta = TextArea.new(wide)
    ta.follow_x = true
    ta.move(0, 1000)
    row = render_row0(ta, 20)
    row.includes?("끝").should be_true   # the trailing marker scrolled into view
    row.includes?("시작").should be_false # the leading marker scrolled off
  end

  it "keeps the markdown overlay aligned with the scrolled cells" do
    md = "# HEAD" + ("." * 50) + "TAIL" # heading line, 60 columns
    ta = TextArea.new(md)
    ta.follow_x = true
    ta.move(0, 1000)
    row = render_row0(ta, 20, highlight: :markdown)
    row.includes?("TAIL").should be_true  # styled (sliced) overlay shows the tail
    row.includes?("HEAD").should be_false # …and not the head
  end
end

describe "ProjectView DESCRIPTION scrolling" do
  it "scrolls a long description into view inside its card, staying on the page" do
    with_store do |store|
      view = ProjectView.new(Gori::Scope.load(store), Gori::HostOverrides.load(store))
      view.replace_desc((1..40).map { |i| "desc%02d" % i }.join("\n"))
      view.focus_pane(:desc)
      rect = Rect.new(0, 0, 120, 30)

      b1 = MemoryBackend.new(120, 30)
      view.render(Screen.new(b1), rect, focused: true) # establishes the viewport height
      b1.contains?("desc01").should be_true
      b1.contains?("desc40").should be_false # the tail is below the fold

      view.desc_scroll(100) # wheel to the bottom
      b2 = MemoryBackend.new(120, 30)
      view.render(Screen.new(b2), rect, focused: true)
      b2.contains?("desc40").should be_true       # the tail scrolled into view
      b2.contains?("desc01").should be_false      # the head scrolled off
      b2.contains?("╭").should be_true            # the card frame is intact (content stayed bounded)
      b2.contains?("DESCRIPTION").should be_false # the chip strip names the pane; the card does not
    end
  end
end

describe "ProjectView DESCRIPTION insert mode" do
  # Arriving at the DESCRIPTION sub-tab must land in READ mode, where the arrows navigate.
  # That is the regression the sub-tab promotion fixed — selecting the chip used to route
  # through desc_click_to_cursor and drop straight into INS, where ←/→ became caret movement
  # with no way back out to the strip.
  #
  # #1124 finished the job: NO pointer gesture enters INS any more. A click aims the caret in
  # whichever mode the card is already in — arming the editor here meant the next bare letter
  # was typed rather than run, so a `y` meant as copy put a `y` in the description, over
  # whatever was selected. `i` / ↵ and the NOR/INS chip are the ways in.
  it "aims the caret from a click inside its own card, and never enters INS" do
    with_store do |store|
      view = ProjectView.new(Gori::Scope.load(store), Gori::HostOverrides.load(store))
      view.replace_desc("one\ntwo\nthree")
      rect = Rect.new(0, 0, 120, 30)
      view.render(Screen.new(MemoryBackend.new(120, 30)), rect, focused: true)
      view.pane.should eq(:desc)
      view.desc_insert_mode?.should be_false # the tab opens on DESCRIPTION, in READ
      inner = view.desc_card_rect(rect).not_nil!.inset(1, 1)

      view.focus_pane(:scope) # another sub-tab is showing…
      view.render(Screen.new(MemoryBackend.new(120, 30)), rect, focused: true)
      view.desc_click_to_cursor(rect, inner.x, inner.y + 1)
      # …so a click on those cells can't reach the editor at all: the caret has not moved.
      view.desc_copy_text.should eq("one")

      view.focus_pane(:desc)
      view.render(Screen.new(MemoryBackend.new(120, 30)), rect, focused: true)
      view.desc_click_to_cursor(rect, inner.x, inner.y + 1)
      view.desc_insert_mode?.should be_false
      view.desc_copy_text.should eq("two") # READ's `y` with no band: the caret LINE

      # A double-click takes the word IN READ, which is exactly what `y` then copies.
      view.desc_select_word(rect, inner.x + 1, inner.y + 2).should be_true
      view.desc_insert_mode?.should be_false
      view.desc_selection?.should be_true
      view.desc_copy_text.should eq("three")

      # And once INS is on, the same gestures drive the editor's own caret and selection.
      view.enter_desc_insert!
      view.desc_click_to_cursor(rect, inner.x, inner.y + 1)
      view.desc_insert_mode?.should be_true
      view.desc_select_word(rect, inner.x + 1, inner.y + 1).should be_true
      view.desc_copy_text.should eq("two")
    end
  end
end

describe "ProjectView created time" do
  it "shows project creation time in the local timezone" do
    path = File.tempname("gori-projview-created", ".db")
    store = Gori::Store.open(path)
    begin
      created_us = 1_700_000_000_000_000_i64
      store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: created_us, scheme: "http", host: "h.test", port: 80,
        method: "GET", target: "/", http_version: "HTTP/1.1",
        head: "GET / HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
      project = Gori::Project.new("t", path)
      view = ProjectView.new(Gori::Scope.load(store), Gori::HostOverrides.load(store))
      view.reload(project, store)
      expected = Time.unix(created_us // 1_000_000).to_local.to_s("%Y-%m-%d %H:%M")
      b = MemoryBackend.new(120, 30)
      view.render(Screen.new(b), Rect.new(0, 0, 120, 30), focused: false)
      b.contains?(expected).should be_true
    ensure
      store.close
      File.delete?(path)
      File.delete?("#{path}-wal")
      File.delete?("#{path}-shm")
    end
  end
end

describe "ProjectView created time out of range" do
  # An imported HAR dated `9999-12-31T23:59:59-23:59` stored an instant past year 9999, and
  # `reload` — which the Runner calls before its tick loop can absorb a raise — read it back
  # through `Time.unix`: the project could not be opened at all.
  it "opens a project whose earliest flow is outside the years Time can hold" do
    {253_402_387_139_000_000_i64, -62_135_683_140_000_000_i64}.each do |us|
      with_store do |store|
        store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: us, scheme: "http", host: "h.test", port: 80,
          method: "GET", target: "/", http_version: "HTTP/1.1",
          head: "GET / HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
        project = Gori::Project.new("t", File.tempname("gori-projview-range"))
        view = ProjectView.new(Gori::Scope.load(store), Gori::HostOverrides.load(store))
        view.reload(project, store)
        b = MemoryBackend.new(120, 30)
        view.render(Screen.new(b), Rect.new(0, 0, 120, 30), focused: false)
      end
    end
  end
end

describe "ProjectView first-run signpost" do
  # The line used to name three steps and clipped at 80 columns. It now carries the one step
  # that needs no setup and points at History's card for the rest, whole at 80.
  it "fits whole on an 80-column terminal" do
    with_store do |store|
      view = ProjectView.new(Gori::Scope.load(store), Gori::HostOverrides.load(store))
      view.reload(Gori::Project.new("t", File.tempname("gori-first-run")), store)
      b = MemoryBackend.new(76, 20) # the tab body an 80x24 terminal gives the view
      view.render(Screen.new(b), Rect.new(0, 0, 76, 20), focused: false)
      b.contains?("▸ first run — ^P → Open browser, or see History").should be_true
    end
  end
end

describe "ProjectView SCOPE list" do
  it "shows the onboarding card (art + TARGETS card) when empty" do
    with_store do |store|
      view = ProjectView.new(Gori::Scope.load(store), Gori::HostOverrides.load(store))
      project = Gori::Project.new("t", File.tempname("gori-scope-empty"))
      view.reload(project, store)
      view.focus_pane(:scope)
      b = MemoryBackend.new(120, 30)
      view.render(Screen.new(b), Rect.new(0, 0, 120, 30), focused: true)
      b.contains?("No scope rules yet").should be_true
      b.contains?("Add rule").should be_true
      b.contains?("include or exclude").should be_true
    end
  end
end

describe "ProjectView SCOPE legend" do
  rect = Rect.new(0, 0, 120, 30)
  scope_view = ->(store : Gori::Store, n : Int32) do
    scope = Gori::Scope.load(store)
    n.times { |i| scope.add("include", "host", "h#{i}.test") }
    view = ProjectView.new(scope, Gori::HostOverrides.load(store))
    view.reload(Gori::Project.new("t", File.tempname("gori-scope-legend")), store)
    view.focus_pane(:scope)
    b = MemoryBackend.new(120, 30)
    view.render(Screen.new(b), rect, focused: true)
    {view, b}
  end
  legend_y = ->(b : MemoryBackend) { (0...30).find { |y| b.row(y).includes?("lens: lists show in-scope only") } }

  it "explains the rules in the free rows under a short list, without becoming a row" do
    with_store do |store|
      view, b = scope_view.call(store, 3)
      y = legend_y.call(b).should_not be_nil
      b.row(y).should contain("lens: lists show in-scope only · sandbox: the rest is refused")
      rule_y = (0...30).find! { |yy| b.row(yy).includes?("h0.test") }
      view.scope_row_at(rect, 10, rule_y).should eq(0)
      view.scope_row_at(rect, 10, y).should be_nil
    end
  end

  it "yields when the list fills the pane, or leaves two rows or fewer" do
    rows = 0
    with_store do |store|
      view, b = scope_view.call(store, 40)
      legend_y.call(b).should be_nil
      rows = (0...30).count { |y| view.scope_row_at(rect, 10, y) }
    end
    rows.should be > 3
    with_store { |store| legend_y.call(scope_view.call(store, rows - 2)[1]).should be_nil }
    with_store { |store| legend_y.call(scope_view.call(store, rows - 3)[1]).should_not be_nil }
  end
end

describe "ProjectView AT A GLANCE Technologies" do
  it "drops tech facts fingerprinted only on out-of-scope hosts once the scope lens is ON" do
    with_store do |store|
      store.upsert_probe_issue(
        Gori::Probe::Detection.new("tech_grpc", "tech", "a.test", "https://a.test/", "gRPC detected", Gori::Store::Severity::Info))
      store.upsert_probe_issue(
        Gori::Probe::Detection.new("tech_websocket", "tech", "b.test", "https://b.test/", "WebSocket detected", Gori::Store::Severity::Info))
      project = Gori::Project.new("t", File.tempname("gori-projview-p"))

      scope = Gori::Scope.load(store)
      scope.add("include", "host", "a.test")
      view = ProjectView.new(scope, Gori::HostOverrides.load(store))
      view.reload(project, store)
      rect = Rect.new(0, 0, 120, 30)

      b0 = MemoryBackend.new(120, 30)
      view.render(Screen.new(b0), rect, focused: false)
      b0.contains?("gRPC").should be_true
      b0.contains?("WebSocket").should be_true # lens off ⇒ every host's facts show

      scope.enable
      view.reload(project, store)
      b1 = MemoryBackend.new(120, 30)
      view.render(Screen.new(b1), rect, focused: false)
      b1.contains?("gRPC").should be_true
      b1.contains?("WebSocket").should be_false # out-of-scope host's fact dropped
    end
  end
end

describe "ProjectView AT A GLANCE severity" do
  # Severity bars draw from the human-confirmed `issues` table only — Probe hits
  # must not inflate the glance pane (they belong on the Probe tab).
  it "shows Issues severity and ignores Probe-only findings" do
    with_store do |store|
      store.insert_issue("XSS on /search", Gori::Store::Severity::Critical, "acme.test", nil)
      store.insert_issue("Verbose error", Gori::Store::Severity::Low, "acme.test", nil)
      store.upsert_probe_issue(Gori::Probe::Detection.new(
        code: "cors_wildcard", category: "security", host: "acme.test",
        url: "http://acme.test/api", title: "cors *", severity: Gori::Store::Severity::High))
      store.upsert_probe_issue(Gori::Probe::Detection.new(
        code: "missing_hsts", category: "security", host: "acme.test",
        url: "http://acme.test/", title: "no hsts", severity: Gori::Store::Severity::Medium))
      store.flush

      project = Gori::Project.new("t", File.tempname("gori-projview-sev"))
      view = ProjectView.new(Gori::Scope.load(store), Gori::HostOverrides.load(store))
      view.reload(project, store)
      b = MemoryBackend.new(120, 30)
      view.render(Screen.new(b), Rect.new(0, 0, 120, 30), focused: false)

      b.contains?("AT A GLANCE").should be_true
      b.contains?("CRIT").should be_true  # Issues Critical
      b.contains?("LOW").should be_true   # Issues Low
      b.contains?("HIGH").should be_false # Probe-only High must not appear
      b.contains?("MED").should be_false  # Probe-only Medium must not appear
    end
  end
end

describe "ProjectView.status_class_groups" do
  aborted, errored = Gori::Store::FlowState::Aborted, Gori::Store::FlowState::Error
  pending, complete = Gori::Store::FlowState::Pending, Gori::Store::FlowState::Complete

  # History's status cell calls a dropped request ABT and a failed one ERR. The chart counted
  # both as PEND, so a project with one dropped request read as one still waiting.
  it "counts a flow the way History's status cell names it" do
    counts = [
      {200, complete, 3_i64}, {404, complete, 1_i64}, {nil, pending, 4_i64},
      {0, aborted, 1_i64}, {0, errored, 2_i64},
      # A response cut mid-body: it has a status, and History still says ABT.
      {200, aborted, 1_i64},
    ] of {Int32?, Gori::Store::FlowState?, Int64}
    rows = ProjectView.status_class_groups(counts)
    rows.map { |(label, count, _)| {label, count} }.should eq([{"2xx", 3}, {"4xx", 1}, {"ERR", 2}, {"ABT", 2}, {"PEND", 4}])
    counts.each do |(status, state, _)|
      label, color = FlowStatus.cell(status, state)
      next unless label.in?("ERR", "ABT")
      rows.find!(&.[0].==(label))[2].should eq(color)
    end
  end

  it "draws no PEND row when every flow with no status has ended" do
    counts = [{0, aborted, 2_i64}] of {Int32?, Gori::Store::FlowState?, Int64}
    ProjectView.status_class_groups(counts).map(&.[0]).should eq(["ABT"])
  end

  it "keeps a status-less flow of an unknown state under PEND" do
    counts = [{nil, nil, 5_i64}, {0, complete, 1_i64}] of {Int32?, Gori::Store::FlowState?, Int64}
    ProjectView.status_class_groups(counts).map { |(label, count, _)| {label, count} }.should eq([{"PEND", 6}])
  end

  it "reads the states on reload and draws them" do
    with_store do |store|
      req = Gori::Store::CapturedRequest.new(
        created_at: 1_000_i64, scheme: "http", host: "acme.test", port: 80, method: "GET", target: "/",
        http_version: "HTTP/1.1", head: "GET / HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice, body: nil,
        source: Gori::FlowSource::Kind::Proxy)
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: store.insert_flow(req), status: 0, head: Bytes.empty, body: nil, state: aborted))
      store.flush

      project = Gori::Project.new("t", File.tempname("gori-projview-abt"))
      view = ProjectView.new(Gori::Scope.load(store), Gori::HostOverrides.load(store))
      view.reload(project, store)
      b = MemoryBackend.new(120, 30)
      view.render(Screen.new(b), Rect.new(0, 0, 120, 30), focused: false)

      b.contains?("ABT").should be_true
      b.contains?("PEND").should be_false
    end
  end
end

describe "ProjectView#pane_at" do
  # The body is now ONE card under a chip strip, not five tiles. The pane the strip selects is
  # the pane the body belongs to — that mapping is what these pin.
  it "gives the whole body to the active sub-tab" do
    with_store do |store|
      view = ProjectView.new(Gori::Scope.load(store), Gori::HostOverrides.load(store))
      rect = Rect.new(0, 0, 120, 30)
      view.render(Screen.new(MemoryBackend.new(120, 30)), rect, focused: false)

      view.pane_at(rect, rect.x + 1, rect.y + 1).should eq(:overview)
      # Overview is the first chip, so it's active by default: both edges of the body
      # belong to it, where the old tiling would have answered :scope on the left.
      body_y = rect.y + 14
      view.pane_at(rect, rect.x + 1, body_y).should eq(:desc)
      view.pane_at(rect, rect.right - 2, body_y).should eq(:desc)

      view.focus_pane(:settings)
      view.render(Screen.new(MemoryBackend.new(120, 30)), rect, focused: false)
      view.pane_at(rect, rect.x + 1, rect.y + 1).should eq(:settings)
      view.pane_at(rect, rect.x + 1, body_y).should eq(:settings)
      view.pane_at(Rect.new(0, 0, 0, 0), 0, 0).should be_nil
    end
  end

  # ENV used to drop OUT OF THE RING below a height threshold, so on a short terminal it was
  # simply unreachable. Panes no longer share the body, so the ring is now height-independent —
  # that is the behaviour worth pinning, not a pixel offset. DESCRIPTION leads the order.
  it "walks every sub-tab from the first chip, regardless of height" do
    with_store do |store|
      view = ProjectView.new(Gori::Scope.load(store), Gori::HostOverrides.load(store))
      rect = Rect.new(0, 0, 120, 14) # short enough that the old layout hid ENV
      view.render(Screen.new(MemoryBackend.new(120, 14)), rect, focused: false)

      view.pane.should eq(:desc) # the strip opens on Overview
      visited = [view.pane]
      while view.pane_advance(1)
        visited << view.pane
      end
      visited.should eq(Gori::Tui::ProjectView::PANES)
      view.pane_advance(1).should be_false # the strip clamps at the last chip, it does not wrap
    end
  end

  # The strip is how the mouse reaches a pane that is not currently drawn.
  it "selects a sub-tab from a click on the chip strip" do
    with_store do |store|
      view = ProjectView.new(Gori::Scope.load(store), Gori::HostOverrides.load(store))
      rect = Rect.new(0, 0, 160, 30)
      view.render(Screen.new(MemoryBackend.new(160, 30)), rect, focused: true)
      # Find the strip by scanning down for the row where more than one pane is addressable —
      # that only happens on the chip row, since the body belongs to a single pane.
      hits = [] of Symbol
      strip_y = -1
      (rect.y...rect.bottom).each do |y|
        row = (rect.x...rect.right).compact_map { |x| view.pane_at(rect, x, y) }.uniq
        next unless row.size > 1
        hits = row
        strip_y = y
        break
      end
      # Every pane is addressable from the strip, including ones the body is not showing.
      hits.should contain(:scope)
      hits.should contain(:settings)
      hits.should contain(:env)

      # strip_chip_at is the narrower question the controller asks: "is this a CHIP click?" —
      # it must answer only on the strip row, so a body click can never be mistaken for a
      # sub-tab switch (and a chip click never opens the DESCRIPTION editor).
      chips = (rect.x...rect.right).compact_map { |x| view.strip_chip_at(rect, x, strip_y) }.uniq
      chips.should eq(hits)
      view.strip_chip_at(rect, rect.x + 1, rect.y + 14).should be_nil # inside the card
      strip_y.should eq(rect.y)
      view.strip_chip_at(rect, rect.x + 1, rect.y + 1).should be_nil # OVERVIEW band
      view.focus_pane(:settings)
      view.render(Screen.new(MemoryBackend.new(160, 30)), rect, focused: true)
      view.strip_chip_at(rect, rect.x + 1, strip_y).should eq(:desc)
      view.strip_chip_at(Rect.new(0, 0, 0, 0), 0, 0).should be_nil # empty layout
    end
  end
end

describe "ProjectView PROJECT SETTINGS pane" do
  it "renders proxy authentication, protobuf, and inherited network fields" do
    with_store do |store|
      reset_projnet
      view = ProjectView.new(Gori::Scope.load(store), Gori::HostOverrides.load(store))
      view.refresh_settings
      view.focus_pane(:settings) # the body shows one card at a time now
      b = MemoryBackend.new(120, 30)
      view.render(Screen.new(b), Rect.new(0, 0, 120, 30), focused: true)
      # The card carries NO border title — the chip strip one row above already names the pane,
      # and repeating it shouted the same word twice in two rows. What identifies this pane is
      # its content: the scope lens, the sandbox, the network fields and (#823) the project's
      # `.proto` schema path.
      b.contains?("PROJECT SETTINGS").should be_false
      # The chip strip still names every sub-tab. Title Case since the strips were unified:
      # four of the six in gori already read `Findings`/`Callbacks`/`Sitemap`, and this one
      # shouted while the Rewriter's whispered — the renderer draws labels verbatim.
      b.contains?("Env").should be_true
      b.contains?("Scope lens").should be_true
      b.contains?("Sandbox").should be_true
      b.contains?("Bind IP").should be_true
      b.contains?("Bind Port").should be_true
      b.contains?("Upstream proxy").should be_true
      b.contains?("Proxy host").should be_true
      b.contains?("Proxy port").should be_true
      b.contains?("Destination host").should be_true
      b.contains?("· default").should be_true
      b.contains?("Proxy auth").should be_true
      b.contains?("Username").should be_true
      b.contains?("Password").should be_true
      b.contains?("Proto schema").should be_true
      b.contains?("Capture body limit (MiB)").should be_true
      b.contains?("None").should be_true
      b.contains?("127.0.0.1").should be_true # inherited global bind host
      b.contains?("· global").should be_true  # no override yet → inheriting
    ensure
      reset_projnet
    end
  end

  # The bind rows show the CONFIGURED value (`Settings.configured_bind_*`); a `-l`/`-p` run or
  # a startup port fallback listens elsewhere, and the row says so beside the stored value.
  describe "this-run bind note" do
    bind_row = ->(live : {String, Int32}, label : String, capturing : Bool) do
      row = ""
      with_store do |store|
        view = ProjectView.new(Gori::Scope.load(store), Gori::HostOverrides.load(store))
        view.refresh_settings
        view.focus_pane(:settings)
        b = MemoryBackend.new(120, 30)
        view.render(Screen.new(b), Rect.new(0, 0, 120, 30), focused: true, capturing: capturing, live_bind: live)
        row = (0...30).map { |y| b.row(y) }.find!(&.includes?(label))
      end
      row
    end

    it "names -p when this run's flag moved the port" do
      reset_projnet
      Gori::Settings.cli_bind_port = 18981
      row = bind_row.call({"127.0.0.1", 18981}, "Bind Port", true)
      row.should contain("8070 · this run: 18981 (-p)")
      row.should contain("· global") # the source marker stays
      bind_row.call({"127.0.0.1", 18981}, "Bind IP", true).should_not contain("this run")
    ensure
      reset_projnet
    end

    it "names --listen when this run's flag moved the address" do
      reset_projnet
      Gori::Settings.cli_bind_host = "0.0.0.0"
      bind_row.call({"0.0.0.0", 8070}, "Bind IP", true).should contain("127.0.0.1 · this run: 0.0.0.0 (--listen)")
    ensure
      reset_projnet
    end

    it "is absent when the live listener matches the row" do
      reset_projnet
      bind_row.call({"127.0.0.1", 8070}, "Bind Port", true).should_not contain("this run")
      # A project pin outranks the flag, so the proxy is on the pin and nothing differs.
      Gori::Settings.cli_bind_port = 18981
      Gori::Settings.project_bind_port = 9100
      bind_row.call({"127.0.0.1", 9100}, "Bind Port", true).should_not contain("this run")
    ensure
      reset_projnet
    end

    it "names no flag for a startup port fallback" do
      reset_projnet
      row = bind_row.call({"127.0.0.1", 8071}, "Bind Port", true)
      row.should contain("· this run: 8071")
      row.should_not contain("(-p)")
    ensure
      reset_projnet
    end

    # Capture off, or a view-only session: the proxy keeps its last address but nothing is
    # listening on it, so there is no "this run" to report.
    it "says nothing while this session is not listening" do
      reset_projnet
      bind_row.call({"127.0.0.1", 8071}, "Bind Port", false).should_not contain("this run")
    ensure
      reset_projnet
    end
  end

  # The overview names the address a client is pointed at. That is the live listener, which
  # a port fallback or another instance's capture puts somewhere the settings do not say.
  it "shows the live proxy address in the overview, not the configured one" do
    with_store do |store|
      reset_projnet
      view = ProjectView.new(Gori::Scope.load(store), Gori::HostOverrides.load(store))
      view.reload(Gori::Project.new("t", File.tempname("gori-live-proxy")), store)
      b = MemoryBackend.new(120, 30)
      view.render(Screen.new(b), Rect.new(0, 0, 120, 30), focused: true, capturing: true,
        proxy: {"127.0.0.1", 60_100})
      b.contains?("localhost:60100").should be_true
      b.contains?("localhost:#{Gori::Settings.effective_bind_port}").should be_false
    end
  ensure
    reset_projnet
  end

  it "shows the saved scope of the selected setting even on a narrow card" do
    with_store do |store|
      reset_projnet
      Gori::Settings.project_bind_port = 9100
      view = ProjectView.new(Gori::Scope.load(store), Gori::HostOverrides.load(store))
      view.refresh_settings
      view.focus_pane(:settings)
      draw = ->(row : Int32, width : Int32) {
        view.select_setting(row)
        b = MemoryBackend.new(width, 22)
        view.render(Screen.new(b), Rect.new(0, 0, width, 22))
        b
      }
      draw.call(ProjectView::SETTINGS_FIELD_BASE, 24).contains?("inherits global").should be_true
      draw.call(ProjectView::SETTINGS_FIELD_BASE, 34).contains?("project · inherits global").should be_true
      draw.call(ProjectView::SETTINGS_FIELD_BASE + 1, 34).contains?("project override").should be_true
      draw.call(ProjectView::SETTINGS_FIELD_BASE + 1, 80).contains?("removing it restores global").should be_true
      draw.call(ProjectView::SETTINGS_DESTINATION_ROW, 34).contains?("project only").should be_true
      draw.call(ProjectView::SETTINGS_AUTH_ROW, 34).contains?("project only").should be_true
      view.settings_dirty?.should be_false
    ensure
      reset_projnet
    end
  end

  it "says an edit is not applied yet, beside the saved scope where both fit" do
    with_store do |store|
      reset_projnet
      Gori::Settings.project_bind_port = 9100
      view = ProjectView.new(Gori::Scope.load(store), Gori::HostOverrides.load(store))
      view.refresh_settings
      view.focus_pane(:settings)
      view.select_setting(ProjectView::SETTINGS_FIELD_BASE + ProjectView::SETTINGS_BIND_PORT_INDEX)
      border = ->(width : Int32) {
        b = MemoryBackend.new(width, 30)
        view.render(Screen.new(b), Rect.new(0, 0, width, 30))
        (0...30).map { |y| b.row(y) }.find(&.includes?("unsaved")) || ""
      }
      border.call(80).should be_empty
      view.set_edit(:backspace)
      line = border.call(80)
      line.should contain(" ● unsaved · Enter applies ")
      line.should contain(" project override ")
      border.call(24).should contain(" ● unsaved ")
      # Enter flips this row, so it is not what applies the edit from here.
      view.select_setting(ProjectView::SETTINGS_PROTOCOL_ROW)
      border.call(80).should contain(" ● unsaved · leaving applies ")
      view.refresh_settings
      border.call(80).should be_empty
    ensure
      reset_projnet
    end
  end

  it "identifies the local Hosts and Env lists before editing" do
    with_store do |store|
      view = ProjectView.new(Gori::Scope.load(store), Gori::HostOverrides.load(store))
      [:overrides, :env].each do |pane|
        view.focus_pane(pane)
        b = MemoryBackend.new(80, 22)
        view.render(Screen.new(b), Rect.new(0, 0, 80, 22))
        b.contains?("overrides global").should be_true
        narrow = MemoryBackend.new(24, 22)
        view.render(Screen.new(narrow), Rect.new(0, 0, 24, 22))
        narrow.contains?("project ·").should be_true
      end
    end
  end

  it "marks a field · project when a per-project override is active" do
    with_store do |store|
      reset_projnet
      Gori::Settings.project_bind_port = 9100
      view = ProjectView.new(Gori::Scope.load(store), Gori::HostOverrides.load(store))
      view.refresh_settings
      view.focus_pane(:settings)
      b = MemoryBackend.new(120, 30)
      view.render(Screen.new(b), Rect.new(0, 0, 120, 30), focused: true)
      b.contains?("9100").should be_true
      b.contains?("· project").should be_true
    ensure
      reset_projnet
    end
  end

  it "splits the effective proxy and applies smart ports while cycling protocols" do
    with_store do |store|
      reset_projnet
      Gori::Settings.upstream_proxy = "http://proxy.test:8080"
      view = ProjectView.new(Gori::Scope.load(store), Gori::HostOverrides.load(store))
      view.refresh_settings

      values = view.settings_values
      {values[2], values[3], values[4]}.should eq({"HTTP", "proxy.test", "8080"})
      view.select_setting(ProjectView::SETTINGS_PROTOCOL_ROW)
      view.cycle_settings_protocol
      values = view.settings_values
      # HTTP+TLS sits next to HTTP in the cycle, and its default port is its own (443).
      {values[2], values[3], values[4]}.should eq({"HTTP+TLS", "proxy.test", "443"})
      view.settings_upstream_proxy.should eq({"http+tls://proxy.test:443", nil})
      view.cycle_settings_protocol
      values = view.settings_values
      {values[2], values[3], values[4]}.should eq({"SOCKS5", "proxy.test", "1080"})
      view.settings_upstream_proxy.should eq({"socks5://proxy.test:1080", nil})

      view.select_setting(ProjectView::SETTINGS_PROXY_PORT_ROW)
      4.times { view.set_edit(:backspace) }
      "9051".each_char { |c| view.set_input(c) }
      view.select_setting(ProjectView::SETTINGS_PROTOCOL_ROW)
      view.cycle_settings_protocol
      view.settings_values[4].should eq("9051")
      view.settings_upstream_proxy.should eq({"socks5h://proxy.test:9051", nil})

      view.cycle_settings_protocol # SOCKS5H → None
      view.select_setting(ProjectView::SETTINGS_PROXY_HOST_ROW)
      view.settings_text_row?.should be_false
      view.select_setting(ProjectView::SETTINGS_PROXY_PORT_ROW)
      view.settings_text_row?.should be_false
      view.settings_upstream_proxy.should eq({"", nil})
    ensure
      reset_projnet
    end
  end

  it "defaults Destination host to all traffic and edits one project pattern" do
    with_store do |store|
      reset_projnet
      view = ProjectView.new(Gori::Scope.load(store), Gori::HostOverrides.load(store))
      view.refresh_settings
      view.settings_values[ProjectView::SETTINGS_DESTINATION_INDEX].should eq("*")

      view.select_setting(ProjectView::SETTINGS_DESTINATION_ROW)
      view.set_edit(:backspace).should be_true
      "*.target.test".each_char { |char| view.set_input(char) }
      view.settings_values[ProjectView::SETTINGS_DESTINATION_INDEX].should eq("*.target.test")
      view.settings_dirty?.should be_true
    ensure
      reset_projnet
    end
  end

  # The credential rows only draw a marker once auth is ON (before that they render "—"), and
  # settings.json has no proxy username/password to inherit — so "· global" there would name a
  # source that cannot exist and send the operator to the wrong editor looking for it.
  it "marks the project-only credential rows · default rather than · global" do
    with_store do |store|
      reset_projnet
      Gori::Settings.upstream_proxy = "http://proxy.test:8080"
      view = ProjectView.new(Gori::Scope.load(store), Gori::HostOverrides.load(store))
      view.refresh_settings
      view.focus_pane(:settings)
      view.select_setting(ProjectView::SETTINGS_AUTH_ROW)
      view.toggle_settings_auth
      b = MemoryBackend.new(120, 30)
      view.render(Screen.new(b), Rect.new(0, 0, 120, 30), focused: true)

      username = (0...30).map { |y| b.row(y) }.find(&.includes?("Username")).to_s
      password = (0...30).map { |y| b.row(y) }.find(&.includes?("Password")).to_s
      username.should contain("· default")
      username.should_not contain("· global")
      password.should contain("· default")
      password.should_not contain("· global")
      # The proxy host beside them DOES inherit settings.json, so it keeps naming that source.
      (0...30).map { |y| b.row(y) }.find(&.includes?("Proxy host")).to_s.should contain("· global")
    ensure
      reset_projnet
    end
  end

  it "hit-tests a settings row and edits a text field (dirty-tracked)" do
    with_store do |store|
      reset_projnet
      view = ProjectView.new(Gori::Scope.load(store), Gori::HostOverrides.load(store))
      view.refresh_settings
      view.focus_pane(:settings)
      rect = Rect.new(0, 0, 120, 30)
      view.render(Screen.new(MemoryBackend.new(120, 30)), rect, focused: true) # establish geometry

      view.set_row_at(rect, rect.x + 4, rect.y + 16).should_not be_nil # a row in the (now full-width) settings card
      view.settings_dirty?.should be_false                             # fresh, inherited pane

      view.select_setting(3) # Bind Port (row 0 lens, 1 sandbox, 2 bind IP, 3 bind port)
      view.@set_sel.should_not eq(Gori::Tui::ProjectView::SETTINGS_SCOPE_ROW)
      view.settings_sandbox_row?.should be_false
      view.settings_text_row?.should be_true
      view.set_input('9')
      view.set_input('9')
      view.settings_values[1].should eq("807099") # inserted at the caret (field end)
      view.settings_dirty?.should be_true

      view.set_edit(:backspace)
      view.settings_values[1].should eq("80709")
    ensure
      reset_projnet
    end
  end

  # #823: the proto-schema path is its OWN field with its OWN baseline, so editing it neither
  # marks the network half dirty (which would re-apply and re-BIND unchanged values on the
  # next tab-leave) nor is marked dirty by a network edit.
  it "keeps the proto-schema field on a baseline of its own" do
    with_store do |store|
      reset_projnet
      view = ProjectView.new(Gori::Scope.load(store), Gori::HostOverrides.load(store))
      view.refresh_settings
      view.protos_value.should eq("")
      view.protos_dirty?.should be_false

      view.select_setting(2 + Gori::Tui::ProjectView::SETTINGS_PROTOS_FIELD)
      view.settings_text_row?.should be_true
      "api.desc".each_char { |c| view.set_input(c) }
      view.protos_value.should eq("api.desc")
      view.protos_dirty?.should be_true
      view.settings_dirty?.should be_false # the network half is untouched

      view.select_setting(3) # Bind Port
      view.set_input('9')
      view.settings_dirty?.should be_true
      view.protos_dirty?.should be_true # …and the proto edit is still pending, not swallowed
    ensure
      reset_projnet
    end
  end

  it "shows the password while editing and masks it after focus leaves" do
    with_store do |store|
      reset_projnet
      Gori::Settings.project_upstream_proxy = "http://proxy.test:8080"
      Gori::Settings.project_upstream_auth =
        Gori::Settings::ProjectProxyAuth.new("basic", "alice", "do-not-render")
      view = ProjectView.new(Gori::Scope.load(store), Gori::HostOverrides.load(store))
      view.refresh_settings
      view.focus_pane(:settings)
      view.select_setting(ProjectView::SETTINGS_PASSWORD_ROW)
      b = MemoryBackend.new(120, 30)
      view.render(Screen.new(b), Rect.new(0, 0, 120, 30), focused: true)

      b.contains?("alice").should be_true
      b.contains?("Basic").should be_true
      b.contains?("do-not-render").should be_true
      view.settings_values[8].should eq("do-not-render")

      view.select_setting(ProjectView::SETTINGS_USERNAME_ROW)
      masked = MemoryBackend.new(120, 30)
      view.render(Screen.new(masked), Rect.new(0, 0, 120, 30), focused: true)
      masked.contains?("do-not-render").should be_false
      masked.contains?("•••••••••••••").should be_true
    ensure
      reset_projnet
    end
  end

  it "enables credential rows only when proxy authentication is on" do
    with_store do |store|
      reset_projnet
      view = ProjectView.new(Gori::Scope.load(store), Gori::HostOverrides.load(store))
      view.refresh_settings

      view.select_setting(ProjectView::SETTINGS_USERNAME_ROW)
      view.settings_text_row?.should be_false
      view.select_setting(ProjectView::SETTINGS_AUTH_ROW)
      view.settings_auth_row?.should be_true
      view.toggle_settings_auth
      view.settings_values[6].should eq("on")
      view.select_setting(ProjectView::SETTINGS_USERNAME_ROW)
      view.settings_text_row?.should be_true
    ensure
      reset_projnet
    end
  end

  # Regression: the two halves of this pane commit from ONE entry point, network first, so
  # each half's post-apply refresh must leave the other's pending edit alone. A full reload in
  # either one silently discarded the edit the other commit had not looked at yet — and, in the
  # network direction, cleared `protos_dirty?` so the proto commit then returned early.
  it "refreshes each half of the settings pane without clobbering the other's pending edit" do
    with_store do |store|
      reset_projnet
      view = ProjectView.new(Gori::Scope.load(store), Gori::HostOverrides.load(store))
      view.refresh_settings

      view.select_setting(2 + Gori::Tui::ProjectView::SETTINGS_PROTOS_FIELD)
      "api.desc".each_char { |c| view.set_input(c) }
      view.select_setting(3) # Bind Port
      view.set_input('9')

      view.refresh_settings # what a network commit calls
      view.protos_value.should eq("api.desc")
      view.protos_dirty?.should be_true
      view.settings_dirty?.should be_false # the network half WAS re-read, as its commit intends

      view.select_setting(3)
      view.set_input('9')
      view.refresh_protos                          # what the proto commit calls
      view.settings_values[1].should end_with("9") # the half-typed port survives
      view.settings_dirty?.should be_true
      view.protos_dirty?.should be_false
    ensure
      reset_projnet
    end
  end

  it "windows the expanded card and hit-tests the selected credential row on a short terminal" do
    with_store do |store|
      reset_projnet
      Gori::Settings.project_upstream_proxy = "socks5://proxy.test:1080"
      Gori::Settings.project_upstream_auth =
        Gori::Settings::ProjectProxyAuth.new("socks5", "alice", "secret")
      view = ProjectView.new(Gori::Scope.load(store), Gori::HostOverrides.load(store))
      view.refresh_settings
      view.focus_pane(:settings)
      view.select_setting(ProjectView::SETTINGS_PASSWORD_ROW)
      rect = Rect.new(0, 0, 80, 16)
      b = MemoryBackend.new(80, 16)
      view.render(Screen.new(b), rect, focused: true)

      b.contains?("Password").should be_true
      hits = (rect.y...rect.bottom).compact_map { |y| view.set_row_at(rect, rect.x + 4, y) }
      hits.should contain(ProjectView::SETTINGS_PASSWORD_ROW)
    ensure
      reset_projnet
    end
  end

  # Regression: settings_dirty? must diff the LOAD-TIME baseline, not live effective_*.
  # A global settings:network save (or a startup port-fallback) changes effective under an
  # untouched pane; if that read as "dirty", the next tab-leave `commit` would persist the
  # stale snapshot as a phantom per-project override, silently reverting the global edit.
  it "an untouched pane stays clean after a global edit moves effective (no phantom override)" do
    with_store do |store|
      reset_projnet
      view = ProjectView.new(Gori::Scope.load(store), Gori::HostOverrides.load(store))
      view.refresh_settings # baseline = inherited global (8070)
      view.settings_dirty?.should be_false

      Gori::Settings.bind_port = 9090      # a global settings:network save, no project override
      view.settings_dirty?.should be_false # the user never touched the pane → not dirty
    ensure
      reset_projnet
    end
  end
end

# The SCOPE pane's add lands the highlight on the rule it just wrote, the way the HOST
# OVERRIDES and ENV add rows already do. `scope_rules` is ORDER BY id so an add appends:
# without this the selection stayed put and, on a list taller than the card, the new rule
# was drawn off-screen — nothing on screen said the write had landed.
describe "ProjectView SCOPE pane" do
  it "selects the rule an add just wrote" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      view = ProjectView.new(scope, Gori::HostOverrides.load(store))
      %w[a.test b.test c.test].each { |h| scope.add("include", "host", h) }
      view.focus_scope
      view.selected_rule.try(&.pattern).should eq("a.test") # highlight sits at the top

      view.commit_scope_rule("include", "host", "d.test").should eq(:ok)
      view.selected_rule.try(&.pattern).should eq("d.test")
    end
  end

  it "leaves the highlight on the rule an EDIT changed" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      view = ProjectView.new(scope, Gori::HostOverrides.load(store))
      %w[a.test b.test].each { |h| scope.add("include", "host", h) }
      view.focus_scope
      view.scope_select(1)
      id = view.selected_rule.not_nil!.id

      view.commit_scope_rule("exclude", "host", "b2.test", id).should eq(:ok)
      view.selected_rule.try(&.pattern).should eq("b2.test")
    end
  end
end

# The DESCRIPTION's READ selection is an anchor into the text it was made in. `replace_desc`
# (`^E`) and `reload` on a project switch replace that text in place, and the band used to
# survive both — painted over the new description, with `y` copying characters the operator
# never selected. The drop is `TextReadState#bind`'s; the `@desc_dirty` guard on `reload`
# is untouched, so an unsaved buffer keeps its text AND its band.
private def with_desc_project(&)
  dir = File.tempname("gori-desc-read")
  Dir.mkdir_p(dir)
  path = File.join(dir, "gori.db")
  store = Gori::Store.open(path)
  begin
    yield store, Gori::Project.new("p", path)
  ensure
    store.close rescue nil
    FileUtils.rm_rf(dir)
  end
end

describe "ProjectView description saves" do
  it "keeps a stale description draft across a reload and repeated save attempts" do
    with_desc_project do |store, project|
      peer = Gori::Store.open(project.db_path)
      begin
        view = ProjectView.new(Gori::Scope.load(store), Gori::HostOverrides.load(store))
        view.reload(project, store)
        view.replace_desc("my draft")
        peer.set_setting(ProjectView::DESC_KEY, "other session").should be_true
        peer.set_setting("another.setting", "retain").should be_true
        view.save(store).should be_false
        view.reload(project, store)
        view.desc_text.should eq("my draft")
        view.save(store).should be_false
        peer.setting(ProjectView::DESC_KEY).should eq("other session")
        peer.setting("another.setting").should eq("retain")
        # The same final text can be accepted without writing it again.
        view.replace_desc("other session")
        view.save(store).should be_true
        view.replace_desc("next edit")
        view.save(store).should be_true
        peer.setting(ProjectView::DESC_KEY).should eq("next edit")
      ensure
        peer.close
      end
    end
  end

  it "recognizes undone and convergent CRLF descriptions without changing their bytes" do
    with_desc_project do |store, project|
      store.set_setting(ProjectView::DESC_KEY, "before\r\nedit").should be_true
      view = ProjectView.new(Gori::Scope.load(store), Gori::HostOverrides.load(store))
      view.reload(project, store)
      view.replace_desc("draft")
      view.replace_desc("before\nedit")
      store.set_setting(ProjectView::DESC_KEY, "peer\r\nvalue").should be_true
      view.save(store).should be_true
      view.desc_text.should eq("peer\nvalue")
      store.setting(ProjectView::DESC_KEY).should eq("peer\r\nvalue")

      view.enter_desc_insert!
      view.replace_desc("same\nchange")
      store.set_setting(ProjectView::DESC_KEY, "same\r\nchange").should be_true
      view.save(store).should be_true
      view.desc_insert_mode?.should be_true
      store.setting(ProjectView::DESC_KEY).should eq("same\r\nchange")
    end
  end

  it "keeps a peer's cleared description when a local edit is undone" do
    with_desc_project do |store, project|
      store.set_setting(ProjectView::DESC_KEY, "opening value").should be_true
      view = ProjectView.new(Gori::Scope.load(store), Gori::HostOverrides.load(store))
      view.reload(project, store)
      view.replace_desc("my draft")
      store.delete_setting(ProjectView::DESC_KEY).should be_true
      view.save(store).should be_false
      view.replace_desc("opening value")
      view.save(store).should be_true
      view.desc_text.should be_empty
      store.setting(ProjectView::DESC_KEY).should be_nil
    end
  end

  # The overwrite a second `esc` asks for is granted against the exact stored bytes the refusal
  # reported, CRs included, and against nothing else.
  it "overwrites only the stored value the refusal reported" do
    with_desc_project do |store, project|
      view = ProjectView.new(Gori::Scope.load(store), Gori::HostOverrides.load(store))
      view.reload(project, store)
      view.replace_desc("mine")
      store.set_setting(ProjectView::DESC_KEY, "peer\r\none").should be_true
      view.save(store).should be_false
      view.desc_conflict_current.should eq("peer\r\none")
      view.save(store, overwrite: "peer\none").should be_false # the LF projection is not what is stored
      store.set_setting(ProjectView::DESC_KEY, "peer two").should be_true
      view.save(store, overwrite: "peer\r\none").should be_false # a newer peer write is refused afresh
      view.desc_conflict_current.should eq("peer two")
      view.save(store, overwrite: "peer two").should be_true
      store.setting(ProjectView::DESC_KEY).should eq("mine")
      view.desc_conflict?.should be_false
      view.desc_conflict_current.should be_nil
    end
  end
end

describe "ProjectView DESCRIPTION READ selection across a document hand-over" do
  # A view on the DESCRIPTION card with "beta" selected in READ — a band that does not start
  # at the origin, so a re-seeded caret landing on (0, 0) cannot collapse it by accident.
  seeded = ->(store : Gori::Store, project : Gori::Project) do
    store.set_setting(ProjectView::DESC_KEY, "alpha beta gamma")
    view = ProjectView.new(Gori::Scope.load(store), Gori::HostOverrides.load(store))
    view.reload(project, store)
    view.focus_pane(:desc)
    view.desc_read_move(0, 6)
    view.desc_read_move(0, 4, selecting: true)
    view.desc_selection?.should be_true
    view.desc_copy_text.should eq("beta")
    view
  end

  it "drops the band when ^E hands a different text back" do
    with_desc_project do |store, project|
      view = seeded.call(store, project)
      view.replace_desc("zzzzzzzzzzzzzzzzzzzz")
      view.desc_selection?.should be_false
      view.desc_copy_text.should eq("zzzzzzzzzzzzzzzzzzzz")
    end
  end

  it "drops the band when a reload seeds a different stored description" do
    with_desc_project do |store, project|
      view = seeded.call(store, project)
      store.set_setting(ProjectView::DESC_KEY, "zzzzzzzzzzzzzzzzzzzz")
      view.reload(project, store)
      view.desc_text.should eq("zzzzzzzzzzzzzzzzzzzz")
      view.desc_selection?.should be_false
      view.desc_copy_text.should eq("zzzzzzzzzzzzzzzzzzzz")
    end
  end

  it "keeps an unsaved buffer, and its band, across a reload" do
    with_desc_project do |store, project|
      view = seeded.call(store, project)
      view.enter_desc_insert!
      view.insert('!') # dirty; typed at the caret, which the band left at column 10
      view.exit_desc_insert!
      view.desc_read_move(0, -99)
      view.desc_read_move(0, 6)
      view.desc_read_move(0, 4, selecting: true)
      store.set_setting(ProjectView::DESC_KEY, "zzzzzzzzzzzzzzzzzzzz")
      view.reload(project, store)
      view.desc_text.should eq("alpha beta! gamma")
      view.desc_selection?.should be_true
      view.desc_copy_text.should eq("beta")
    end
  end
end
