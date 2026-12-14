require "../support/tui_contract"
require "../support/history_search"
require "../support/fake_context"

include Gori::Tui

private def history_footer(view : HistoryView, width = 80, *, detail = false)
  backend = MemoryBackend.new(width, 24)
  rect = Layout.compute(width, 24).status
  registry = Gori::Verbs.registry
  ctx = FakeExecContext.new
  ctx.history_awaiting_traffic = view.awaiting_first_flow?
  here = ActionContext.capture(registry, detail: detail, focus: :body, scope: Gori::Verb::Scope::Body, pane_section: :common)
  hints = HistoryHints.build(view, registry, HintRow::Menu.new(here, ctx), detail: detail, ascii: false)
  focus = detail ? "DETAIL" : view.querying? ? "EDITOR" : "BODY"
  Chrome.render_status(Screen.new(backend), rect, focus: focus, hints: hints.navigation!, companion: Mascot::Frame.new)
  backend.row(rect.y)
end

private def with_hint_list(&)
  TuiContract.with_session("history-hints") do |session|
    controller = HistoryController.new(TuiContract::Host.new(session))
    store = session.store
    store.insert_flow(Gori::Store::CapturedRequest.new(
      created_at: 1_i64, scheme: "http", host: "sample.test", port: 80,
      method: "GET", target: "/", http_version: "HTTP/1.1",
      head: "GET / HTTP/1.1\r\nHost: sample.test\r\n\r\n".to_slice, body: nil,
      source: Gori::FlowSource::Kind::Proxy))
    store.flush
    controller.view.reload(store)
    settle_history(controller, store)
    yield controller, controller.view, store
  end
end

describe HistoryHints do
  it "offers Back to live only when follow is off, without displacing Open, Menu or Esc" do
    with_hint_list do |_, view, _|
      history_footer(view, 40).should contain("↵:Open Space:Menu Esc:Tabs")
      history_footer(view).should contain("Enter:Open  /:Filter  Ctrl+R:Repeater  Space:Menu  Esc:Tabs")
      history_footer(view, 120).should contain("↑↓:Move  Enter:Open  /:Filter  Ctrl+R:Repeater  Space:Menu  Esc:Tabs")
      history_footer(view, 120).should_not contain(":Clear")
      view.toggle_follow
      history_footer(view, 60).should contain("⇧B:Live")
      history_footer(view).should contain("Shift+B:Live")
      history_footer(view, 120).should contain("Shift+B:Back to live")
      (40..120).each do |width|
        line = history_footer(view, width)
        line.should contain(":Open")
        line.should contain("Space:Menu")
        line.should contain("Esc:Tabs")
        line.should_not contain(":Follow")
      end
      view.back_to_live
      history_footer(view, 120).should_not contain("Back to live")
    end
  end

  it "follows a rebound Back to live key or the menu route when it is unbound" do
    old = Gori::Settings.keymap_overrides
    with_hint_list do |_, view, _|
      view.toggle_follow
      Gori::Settings.keymap_overrides = {"history.back-to-live" => ["z"]}
      history_footer(view, 120).should contain("z:Back to live")
      Gori::Settings.keymap_overrides = {"history.back-to-live" => [] of String}
      route = Gori::Hotkeys.menu_path(Gori::Verbs.registry, "history.back-to-live", steps: true).not_nil!
      history_footer(view, 120).should contain("#{route}:Back to live")
    end
  ensure
    Gori::Settings.keymap_overrides = old if old
  end

  it "updates Esc on the first mark and as soon as Esc clears marks" do
    with_hint_list do |ctl, view, _|
      view.toggle_mark
      history_footer(view).should contain("Esc:Unmark")
      escape = TuiContract.key(Termisu::Input::Key::Escape)
      ctl.handle_body_key(escape).should be_true
      history_footer(view).should contain("Esc:Tabs")
      ctl.handle_body_key(escape).should be_false
    end
  end

  it "distinguishes an empty project from an empty result set" do
    TuiContract.with_session("empty-hints") do |session|
      ctl = HistoryController.new(TuiContract::Host.new(session))
      ctl.view.reload(session.store)
      settle_history(ctl, session.store)
      history_footer(ctl.view).should contain("Open browser")
      history_footer(ctl.view).should_not contain("Enter:Open")
    end
    with_hint_list do |ctl, view, store|
      view.set_query("host:empty.test")
      view.reload(store)
      settle_history(ctl, store)
      line = history_footer(view, 120)
      line.should contain("/:Filter")
      line.should_not contain(":Open")
      line.should_not contain(":Repeater")
    end
  end

  it "tracks forward and backward preview focus" do
    previous = Gori::Settings.history_preview
    begin
      Gori::Settings.history_preview = true
      with_hint_list do |_, view, _|
        history_footer(view, 120).should contain("Tab:Preview")
        view.step_preview_focus(1)
        history_footer(view, 120).should contain("Tab:Response  Shift+Tab:List")
        view.step_preview_focus(1)
        history_footer(view, 120).should contain("Tab:Tabs  Shift+Tab:Request")
      end
    ensure
      Gori::Settings.history_preview = previous
    end
  end

  it "shows the filter hints immediately and follows suggestion acceptance and dismissal" do
    TuiContract.with_session("filter-hints") do |session|
      host = TuiContract::Host.new(session)
      ctl = HistoryController.new(host)
      view = ctl.view
      view.set_query("met")
      ctl.history_query
      host.statuses.should be_empty
      history_footer(view).should contain("Enter:Apply  Esc:Clear")
      ctl.handle_query_key(TuiContract.key(Termisu::Input::Key::Down))
      history_footer(view).should contain("Enter:Accept  Esc:Close")
      ctl.handle_query_key(TuiContract.key(Termisu::Input::Key::Escape))
      view.query.should eq("met")
      history_footer(view).should contain("Enter:Apply  Esc:Clear")
      ctl.handle_query_key(TuiContract.key(Termisu::Input::Key::Down))
      ctl.handle_query_key(TuiContract.key(Termisu::Input::Key::Enter))
      view.query.should eq("method:")
      history_footer(view).should contain("Enter:Apply  Esc:Clear")
    end
  end

  it "offers Find only in searchable detail text" do
    with_hint_list do |_, view, store|
      view.open_detail(store).should be_true
      history_footer(view, detail: true).should contain("Esc:Back")
      view.set_detail_focus(:body)
      line = history_footer(view, detail: true)
      line.should contain(":Find")
      line.should contain("Space:Menu  Esc:Strip")
      history_footer(view, 120, detail: true).should contain("Ctrl+F:Find")
      previous = Gori::Settings.command_modifier
      begin
        Gori::Settings.command_modifier = "alt"
        alt = Gori::Hotkeys.alt_key_name(Gori::Verb::OsProfile.active)
        history_footer(view, 120, detail: true).should contain("#{alt}+F:Find")
      ensure
        Gori::Settings.command_modifier = previous
      end
      view.toggle_detail_hex
      history_footer(view, detail: true).should_not contain(":Find")
    end
  end
end
