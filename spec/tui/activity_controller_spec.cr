require "../spec_helper"
require "../support/tui_contract"
require "../support/memory_backend"
require "file_utils"

# The CONTROLLER wiring for the Activity tab (#864) — which key reaches which reload.
#
# This file exists because `activity_view_spec.cr` could not have caught what it
# missed. That one drives the VIEW: it calls `reload_activity(store)` itself and then asserts
# the rows, so it verifies the view's contract and says nothing about whether any key path
# actually calls it. Two defects shipped green underneath it — releasing a `/` filter never
# re-queried, and arriving on the pane never refreshed — because in both cases the view was
# right and nothing called it.
private ACT_CA = File.tempname("gori-activity-ca")

private def with_activity(&)
  root = File.tempname("gori-activity-wiring")
  session = nil
  begin
    Dir.mkdir_p(root)
    project = Gori::ProjectRegistry.new(root).temp("actwiring")
    session = Gori::Session.open(Gori::Config.new(listen: "127.0.0.1", port: 0),
      Gori::Proxy::Tls::CertAuthority.load_or_create(ACT_CA), Gori::Verbs.registry, project)
    host = TuiContract::Host.new(session)
    host.tab = :activity
    ctl = Gori::Tui::ActivityController.new(host)
    yield ctl, session.store, host
  ensure
    session.try(&.close)
    FileUtils.rm_rf(root) if Dir.exists?(root)
    FileUtils.rm_rf(ACT_CA) if Dir.exists?(ACT_CA)
  end
end

private def seed(store : Gori::Store) : Nil
  store.insert_event("agent", "agent_action", "info", "create_issue ok")
  store.insert_event("bindings", "extract_miss", "warn", "$sid found nothing")
  store.insert_event("probe", "issue_found", "success", "reflected parameter")
  store.flush
end

private def esc : Termisu::Event::Key
  Termisu::Event::Key.new(Termisu::Input::Key::Escape)
end

describe "Activity tab controller wiring" do
  # Releasing a committed filter has to RE-QUERY. Without it the pane keeps the narrowed rows
  # under a bar that says nothing is on — a subset presented as the whole feed.
  it "re-queries when esc releases a committed text filter" do
    with_activity do |ctl, store, host|
      seed(store)
      ctl.reload_activity
      ctl.view.activity_rows.size.should eq(3)

      ctl.view.activity_filter_field.set("extract")
      ctl.reload_activity
      ctl.view.activity_rows.size.should eq(1)

      ctl.handle_body_key(esc).should be_true
      ctl.view.activity_filtered?.should be_false
      ctl.view.activity_rows.size.should eq(3)
      host.focus_requests.should be_empty
      ctl.handle_body_key(esc).should be_true
      host.focus_requests.should eq([:menu])
    end
  end

  it "re-queries when the Activity tab is entered again" do
    with_activity do |ctl, store|
      seed(store)
      ctl.activity_find
      "extract".each_char { |char| ctl.handle_activity_query_key(TuiContract.plain(char)) }
      ctl.activity_querying?.should be_true
      ctl.view.activity_rows.size.should eq(1)

      ctl.view.activity_filter_commit
      ctl.on_enter
      ctl.view.activity_querying?.should be_false
      ctl.view.activity_rows.size.should eq(1)
    end
  end

  # `on_external_change` refreshes only while the pane is SHOWING, so everything committed
  # while another tab was open is unseen until arrival re-reads.
  it "re-reads the feed on entering the tab" do
    with_activity do |ctl, store|
      ctl.reload_activity
      ctl.view.activity_rows.should be_empty
      ctl.view.activity_feed_empty?.should be_true

      seed(store)
      ctl.on_enter
      ctl.view.activity_rows.size.should eq(3)
      ctl.view.activity_feed_empty?.should be_false
    end
  end

  it "distinguishes failed reads from an empty log and retains cached rows until recovery" do
    with_activity do |ctl, store|
      draw = -> {
        b = MemoryBackend.new(54, 12)
        ctl.render_body(Gori::Tui::Screen.new(b), Gori::Tui::Rect.new(0, 0, 54, 12), :body)
        b
      }
      store.@db.exec("ALTER TABLE events RENAME TO unavailable_events")
      ctl.on_enter
      b = draw.call
      b.contains?("Activity unavailable").should be_true
      b.contains?("0 events").should be_false
      b.contains?("No activity yet").should be_false
      b.contains?("Ctrl+P   → Refresh feed").should be_true
      store.@db.exec("ALTER TABLE unavailable_events RENAME TO events")
      ctl.activity_refresh
      draw.call.contains?("No activity yet").should be_true
      seed(store)
      ctl.on_external_change
      store.@db.exec("ALTER TABLE events RENAME TO unavailable_events")
      ctl.on_external_change
      b = draw.call
      b.contains?("Refresh failed").should be_true
      b.contains?("create_issue ok").should be_true
      ctl.view.activity_filter_field.set("extract")
      ctl.reload_activity
      ctl.view.activity_rows.size.should eq(3)
      store.@db.exec("ALTER TABLE unavailable_events RENAME TO events")
      ctl.on_external_change
      draw.call.contains?("Refresh failed").should be_false
      ctl.view.activity_rows.size.should eq(1)
    end
  end

  it "has no sub-tab strip" do
    with_activity do |ctl, store|
      seed(store)
      ctl.on_enter
      ctl.subtab_labels.should be_nil
      ctl.tab.should eq(:activity)
      ctl.view.activity_rows.size.should eq(3)
    end
  end

  it "keeps a committed filter across a tab round trip" do
    with_activity do |ctl, store|
      seed(store)
      ctl.view.activity_filter_field.set("extract")
      ctl.reload_activity
      ctl.view.activity_rows.size.should eq(1)

      ctl.on_enter
      ctl.view.activity_filter_field.value.should eq("extract")
      ctl.view.activity_rows.size.should eq(1)
      ctl.pane_advance(1).should be_false
      ctl.view.activity_filter_field.value.should eq("extract")
    end
  end

  it "keeps the selected event and older pages when focus returns to the tab bar" do
    with_activity do |ctl, store|
      500.times { |i| store.insert_event("agent", "agent_action", "info", "e#{i}") }
      store.flush
      ctl.reload_activity
      ctl.body_scroll(400)
      ctl.body_scroll(400)
      loaded = ctl.view.activity_rows.size
      loaded.should eq(500)
      parked = ctl.view.activity_selected_row.not_nil!.id

      ctl.pane_advance(1).should be_false

      ctl.tab.should eq(:activity)
      ctl.view.activity_rows.size.should eq(loaded)
      ctl.view.activity_selected_row.not_nil!.id.should eq(parked)
    end
  end

  it "keeps a failed page visible across a successful head poll and retries at the same position" do
    with_activity do |ctl, store|
      page = Gori::Tui::ActivityView::ACT_PAGE
      (page + 1).times { |i| store.insert_event("agent", "agent_action", "info", "e#{i}") }
      store.flush
      ctl.on_enter
      store.@db.exec("ALTER TABLE events RENAME TO unavailable_events")
      ctl.body_scroll(page)
      ctl.view.activity_rows.size.should eq(page)
      store.@db.exec("ALTER TABLE unavailable_events RENAME TO events")
      ctl.on_external_change
      b = MemoryBackend.new(58, 16)
      ctl.render_body(Gori::Tui::Screen.new(b), Gori::Tui::Rect.new(0, 0, 58, 16), :body)
      b.contains?("Older events unavailable · ↓ retry").should be_true
      ctl.handle_body_key(Termisu::Event::Key.new(Termisu::Input::Key::Down))
      ctl.view.read_failed?.should be_false
      ctl.view.activity_rows.size.should eq(page + 1)
      ctl.view.activity_rows.last.message.should eq("e0")
    end
  end

  it "loads older events when a thumb drag reaches the end of the loaded page" do
    with_activity do |ctl, store|
      page = Gori::Tui::ActivityView::ACT_PAGE
      (page + 1).times { |i| store.insert_event("agent", "agent_action", "info", "e#{i}") }
      store.flush
      ctl.reload_activity
      ctl.view.activity_rows.size.should eq(page)
      rect = Gori::Tui::Rect.new(0, 0, 120, 40)
      backend = MemoryBackend.new(rect.w, rect.h)
      screen = Gori::Tui::Screen.new(backend)
      screen.scrollbars = bars = Gori::Tui::Scrollbars.new
      ctl.render_body(screen, rect, :body)
      x = rect.right - 1
      thumb = (0...rect.h).find { |y| backend.grid[y][x] == '┃' }.not_nil!
      bottom = (0...rect.h).find { |y| ctl.view.activity_gauge_row(rect, x, y) == page - 1 }.not_nil!

      bars.press(x, thumb) { fail "thumb press must not dispatch a click" }.should be_true
      bars.drag(bottom).should be_true
      ctl.view.activity_rows.size.should eq(page + 1)
      ctl.view.activity_selected_row.should eq(ctl.view.activity_rows[page - 1])
    end
  end

  # The Activity list is paginated, so the gauge
  # has to pull the next one exactly as `↓` does. It did not: the keyboard walked past the end
  # of page one and the gauge stopped dead there.
  it "pages from a scroll-gauge grab, not only from the keyboard" do
    with_activity do |ctl, store|
      500.times { |i| store.insert_event("agent", "agent_action", "info", "e#{i}") }
      store.flush
      ctl.reload_activity
      ctl.view.activity_rows.size.should eq(Gori::Tui::ActivityView::ACT_PAGE)

      # Located through the view's OWN hit-test rather than re-derived here, so the spec cannot
      # drift from the card geometry (`act_list_inner` is the single offset source).
      rect = Gori::Tui::Rect.new(0, 0, 120, 40)
      last = ctl.view.activity_rows.size - 1
      hit = nil.as({Int32, Int32}?)
      (0...rect.h).each do |y|
        (0...rect.w).each do |x|
          if ctl.view.activity_gauge_row(rect, x, y) == last
            hit = {x, y}
            break
          end
        end
        break if hit
      end
      x, y = hit.not_nil!

      ctl.handle_click(rect, x, y)

      ctl.view.activity_rows.size.should eq(Gori::Tui::ActivityView::ACT_PAGE * 2)
    end
  end
end
