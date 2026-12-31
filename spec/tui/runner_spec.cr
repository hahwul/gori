require "../support/tui_probes"
require "../support/tui_contract"
require "../support/history_search"

private class RunnerSpecTerminal < Termisu
  getter cursor : {Int32, Int32}?

  def size : {Int32, Int32}
    {100, 40}
  end

  def title=(title : String) : Nil
  end

  def set_cursor(x : Int32, y : Int32, visible : Bool? = true, blink : Bool? = nil,
                 shape : Termisu::Terminal::Cursor::Shape? = nil) : Nil
    @cursor = visible ? {x, y} : nil
  end

  def hide_cursor : Nil
    @cursor = nil
  end
end

private class RunnerSpecShell < Gori::Tui::Runner
  def activity : Gori::Tui::ActivityController
    activity_controller
  end

  def history : Gori::Tui::HistoryController
    history_controller
  end

  def comparer : Gori::Tui::ComparerView
    comparer_controller.view
  end

  def fuzzer : Gori::Tui::FuzzerController
    fuzzer_controller
  end

  def repeater : Gori::Tui::RepeaterController
    repeater_controller
  end

  def issues : Gori::Tui::IssuesController
    issues_controller
  end

  def feed(ev : Termisu::Event::Key) : Nil
    handle_key(ev)
  end

  def feed(ev : Termisu::Event::Preedit) : Nil
    handle(ev)
  end

  def discover : Gori::Tui::DiscoverView
    discover_controller.view
  end

  def scratchpad : Gori::Tui::NotesController
    notes_controller
  end

  def toast : String?
    @toast
  end

  def open_browser(found : Gori::Browser::Found) : Nil
    launch_browser(found)
  end

  def preview_file(result : Gori::ExternalOpen::Result, program : String, args : Array(String)) : Nil
    dispatch_preview(result, {program, args})
  end

  def preview_without_opener(result : Gori::ExternalOpen::Result) : Nil
    dispatch_preview(result, nil)
  end

  def spin : Bool
    advance_spinner(SPINNER_INTERVAL)
  end

  def formatted_toast : String?
    format_status_message(@toast)
  end

  # Wait for a real verdict, leaving it queued until after the next key.
  def await_browser_verdict : Nil
    result = @browser_launch.not_nil!.result
    select
    when started = result.receive
      started.ok.should be_true
      result.send(started)
    when timeout(6.seconds)
      raise "browser launch timed out"
    end
  end

  def await_browser_error : Nil
    select
    when error = @browser_errors.receive
      @browser_errors.send(error)
    when timeout(6.seconds)
      raise "missing queued browser error"
    end
  end

  def browser_error : String?
    deadline = Time.instant + 6.seconds
    until drain_browser_errors
      raise "missing browser error" if Time.instant > deadline
      sleep 10.milliseconds
    end
    @toast
  end

  def browser_result : String?
    deadline = Time.instant + 6.seconds
    until drain_browser_launch
      raise "browser launch timed out" if Time.instant > deadline
      sleep 10.milliseconds
    end
    @toast
  end

  def space_frame : MemoryBackend
    open_space_menu
    backend = MemoryBackend.new(100, 40)
    @space_menu.render(Gori::Tui::Screen.new(backend), TuiContract::AREA)
    backend
  end

  def press(key : Termisu::Input::Key) : Nil
    handle_key(TuiContract.key(key))
  end

  def type(text : String) : Nil
    text.each_char { |char| handle_key(TuiContract.plain(char)) }
  end

  def resize_terminal(width : Int32, height : Int32) : Nil
    handle(Termisu::Event::Resize.new(width, height))
  end

  def paint(width : Int32, height : Int32) : MemoryBackend
    backend = MemoryBackend.new(width, height)
    @backend = backend
    resize_terminal(width, height)
    render
    backend
  end

  def space_menu_level : Gori::Verb::Family?
    @space_menu.level
  end

  def space_menu_open? : Bool
    @space_menu_open
  end

  def refresh_after_peer_write : Nil
    apply_external_change
  end

  def notification_list : Gori::Tui::NotificationsOverlay
    active_overlay.not_nil!.as(Gori::Tui::NotificationsOverlay)
  end

  def notification_hint : String
    active_overlay.not_nil!.footer_text
  end

  # Run a verb as the space menu runs its row: the menu closes, then the verb reads its target.
  def run_from_space_menu(id : String) : Nil
    run_space_verb(@session.registry[id])
  end

  def close_palette : Nil
    close_overlay
  end
end

private class RunnerDragSpecShell < RunnerSpecShell
  def show_modal(overlay : Gori::Tui::Overlay) : Nil
    open_overlay(overlay)
  end

  def feed(ev : Termisu::Event::Mouse) : Nil
    handle_mouse(ev)
  end

  def feed(ev : Termisu::Event::Resize) : Nil
    handle(ev)
  end

  # Only one press starts the drag. Leave double-clicks to the mouse routing specs.
  private def tab_double_click(layout : Gori::Tui::Layout, mx : Int32, my : Int32) : Bool
    false
  end
end

private def runner_spec_request(path : String) : String
  "GET #{path} HTTP/1.1\r\nHost: localhost\r\nX-Review: synthetic\r\n\r\n"
end

private def runner_spec_flow(store : Gori::Store, path : String) : Int64
  store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: 1_i64, scheme: "http", host: "localhost", port: 80,
    method: "GET", target: path, http_version: "HTTP/1.1",
    head: runner_spec_request(path).to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
end

# A capture tick as the Runner's drain runs it: the flow event, then the debounced flush a
# filtered or lensed list takes instead, then whatever search that flush started.
private def runner_spec_capture(history : Gori::Tui::HistoryController, store : Gori::Store,
                                path : String) : Int64
  id = runner_spec_flow(store, path)
  history.view.on_event(Gori::Store::FlowEvent.new(id, :inserted), store)
  sleep Gori::Tui::HistoryView::FILTER_FLUSH_INTERVAL
  history.view.flush_filter(store)
  settle_history(history, store)
  id
end

describe Gori::Tui::Runner do
  [:running, :stop_during_launch, :stop_before_drain].each do |scenario|
    it "shows current capture status and reports a later browser failure (#{scenario})" do
      posix_only!("a #!/bin/sh stand-in browser")
      TuiContract.with_session("late-exit") do |session, root|
        runner = RunnerSpecShell.new(session, RunnerSpecTerminal.allocate)
        path = File.join(root, "browser-stub")
        File.write(path, <<-SHELL)
          #!/bin/sh
          echo 'starting window' >&2
          touch "$0.ready"
          i=0
          while [ ! -f "$0.release" ] && [ "$i" -lt 200 ]; do sleep 0.05; i=$((i+1)); done
          echo 'window failed' >&2
          exit 17
          SHELL
        File.chmod(path, 0o755)
        runner.spin.should be_false
        runner.open_browser(Gori::Browser::Found.new("stub", "Test Browser", Gori::Browser::Kind::Chromium, path))
        first = runner.formatted_toast
        runner.spin.should be_true
        runner.formatted_toast.should_not eq(first)
        case scenario
        when :stop_during_launch
          deadline = Time.instant + 6.seconds
          until File.exists?("#{path}.ready")
            raise "browser stub did not start" if Time.instant > deadline
            sleep 10.milliseconds
          end
          runner.toggle_capture
        when :stop_before_drain
          runner.await_browser_verdict
          runner.toggle_capture
        end
        expected = scenario == :running ? "started Test Browser" : "proxy stopped"
        runner.browser_result.to_s.should contain(expected)
        runner.spin.should be_false
        File.write("#{path}.release", "")
        error = runner.browser_error.to_s
        error.should contain("window failed (exit 17)")
        error.should contain("starting window")
        runner.notifications.latest.try(&.level).should eq(:error)
      ensure
        File.write("#{path}.release", "") if path
      end
    end
  end

  it "distinguishes unsent, pending, failed, stopped and empty Repeater responses" do
    TuiContract.with_session("no-preview") do |session|
      runner = RunnerSpecShell.new(session, RunnerSpecTerminal.allocate)
      runner.repeater.repeater_new
      view = runner.repeater.current_view.not_nil!
      runner.repeater_open_response_external
      runner.toast.to_s.should contain("send the request first")
      view.inflight = true
      runner.repeater_open_response_external
      runner.toast.to_s.should contain("waiting for a response")
      view.inflight = false
      failure = Gori::Repeater::Result.new(Bytes.empty, nil, nil, 111_i64, "operation timed out")
      view.apply(failure, remember: false)
      runner.repeater_open_response_external
      runner.toast.to_s.should contain("no response — operation timed out")
      head = "HTTP/1.1 200 OK\r\nContent-Length: 50\r\n\r\n".to_slice
      view.apply(Gori::Repeater::Result.new(head, nil, nil, 111_i64, "operation timed out", incomplete: true), remember: false)
      runner.repeater_open_response_external
      runner.toast.to_s.should contain("no response body — operation timed out")
      live = Gori::Repeater::LiveBody.new
      view.live_begin(live)
      live.stop
      view.apply(failure, remember: false)
      runner.repeater_open_response_external
      runner.toast.to_s.should contain("stopped before a response")
      head = "HTTP/1.1 204 No Content\r\n\r\n".to_slice
      view.apply(Gori::Repeater::Result.new(head, nil, nil, 111_i64), remember: false)
      runner.repeater_open_response_external
      runner.toast.to_s.should contain("no response body to open")
    end
  end

  it "labels only the displayed live Repeater snapshot and preserves real truncation" do
    posix_only!("a missing desktop opener on an isolated PATH")
    TuiContract.with_session("live-repeater-preview") do |session, root|
      runner = RunnerSpecShell.new(session, RunnerSpecTerminal.allocate)
      runner.repeater.repeater_new
      view = runner.repeater.current_view.not_nil!
      head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n".to_slice
      body = "data: one\n\n".to_slice
      previous_path = ENV["PATH"]?
      begin
        ENV["PATH"] = root
        view.apply(Gori::Repeater::Result.new(head, body, nil, 113_i64), remember: false)
        live = Gori::Repeater::LiveBody.new
        view.live_begin(live)
        runner.repeater_open_response_external
        runner.toast.to_s.should_not contain("live stream snapshot")
        live.open(head)
        view.live_tick
        runner.repeater_open_response_external
        runner.toast.to_s.should contain("waiting for the first stream data")
        live.append(body)
        view.live_tick(Time.instant + 1.second)
        runner.repeater_open_response_external
        runner.toast.to_s.should contain("live stream snapshot")
        runner.toast.to_s.should_not contain("truncated")
        view.apply(Gori::Repeater::Result.new(head, body, nil, 113_i64, incomplete: true), remember: false)
        runner.repeater_open_response_external
        runner.toast.to_s.should_not contain("live stream snapshot")
        runner.toast.to_s.should contain("truncated")
      ensure
        ENV["PATH"] = previous_path
      end
    end
  end

  it "retains preview warnings and the file path when dispatch cannot start" do
    TuiContract.with_session("missing-viewer") do |session, root|
      runner = RunnerSpecShell.new(session, RunnerSpecTerminal.allocate)
      result = Gori::ExternalOpen::Result.new(File.join(root, "page.html"), "text/html", 12, true)
      runner.preview_without_opener(result)
      runner.preview_file(result, File.join(root, "missing-opener"), [result.path])
      notes = runner.notifications.all.first(2)
      notes.size.should eq(2)
      notes.each do |note|
        note.level.should eq(:error)
        note.message.should contain("scripts may run")
        note.message.should contain("truncated")
        note.message.should contain(result.path)
      end
    end
  end

  it "labels a History preview while the event stream is still growing" do
    posix_only!("a missing desktop opener on an isolated PATH")
    TuiContract.with_session("live-preview") do |session, root|
      store = session.store
      id = runner_spec_flow(store, "/events")
      head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n".to_slice
      body = "data: one\n\n".to_slice
      pending = Gori::Store::CapturedResponse.new(flow_id: id, status: 200, head: head,
        content_type: "text/event-stream", state: Gori::Store::FlowState::Pending)
      store.append_live(id, 0_i64, body, pending)
      store.flush
      runner = RunnerSpecShell.new(session, RunnerSpecTerminal.allocate)
      runner.focus_tab(:history)
      settle_history(runner.history, store)
      runner.history.view.selected_id.should eq(id)
      previous_path = ENV["PATH"]?
      begin
        ENV["PATH"] = root
        runner.open_response_external
        runner.toast.to_s.should contain("live stream snapshot")
        runner.notifications.latest.not_nil!.message.should contain("live stream snapshot")
        done = Gori::Store::CapturedResponse.new(flow_id: id, status: 200, head: head,
          body: body, content_type: "text/event-stream", duration_us: 10_i64)
        done.live = true
        store.update_response(done)
        store.flush
        runner.open_response_external
        runner.toast.to_s.should_not contain("live stream snapshot")
        runner.toast.to_s.should contain("flow-#{id}-")
      ensure
        ENV["PATH"] = previous_path
      end
    end
  end

  it "shows both preview warnings while the viewer is open and reports a later refusal" do
    posix_only!("a shell stand-in for the desktop opener")
    TuiContract.with_session("viewer") do |session, root|
      runner = RunnerSpecShell.new(session, RunnerSpecTerminal.allocate)
      result = Gori::ExternalOpen::Result.new(File.join(root, "flow-123-20261230-102000-123-0.html"), "text/html", 512, true)
      File.write(result.path, "sample")
      # Only a nonblocking caller can release the viewer before its fallback exit.
      release = File.join(root, "release")
      script = %q(i=0; while [ "$i" -lt 100 ]; do [ -f "$1" ] && exit 4; sleep 0.03; i=$((i+1)); done; exit 99)
      runner.preview_file(result, "/bin/sh", ["-c", script, "viewer", release])
      File.write(release, "")
      message = runner.toast.not_nil!
      runner.notifications.latest.try(&.message).should eq(message)
      runner.notifications.latest.try(&.level).should eq(:warn)
      backend = MemoryBackend.new(80, 1)
      Gori::Tui::Chrome.render_status(Gori::Tui::Screen.new(backend), Gori::Tui::Rect.new(0, 0, 80, 1),
        focus: "HISTORY", hints: message)
      backend.row(0).should contain("scripts may run")
      backend.row(0).should contain("truncated")
      error = runner.browser_error.to_s
      error.should contain("exit 4")
      error.should contain(result.path)
      error.should contain("scripts may run")
      error.should contain("truncated")
    end
  end

  it "does not offer a preview removed while its viewer error was queued" do
    posix_only!("a shell stand-in for the desktop opener")
    TuiContract.with_session("expired-preview") do |session, root|
      runner = RunnerSpecShell.new(session, RunnerSpecTerminal.allocate)
      result = Gori::ExternalOpen::Result.new(File.join(root, "flow-1.txt"), "text/plain", 6, true)
      File.write(result.path, "sample")
      runner.preview_file(result, "/bin/sh", ["-c", "exit 5"])
      runner.await_browser_error
      File.delete(result.path)
      error = runner.browser_error.to_s
      error.should contain("truncated")
      error.should contain("exit 5")
      error.should contain("preview no longer available")
      error.should_not contain(result.path)
    end
  end

  it "keeps the keyboard free and reports a delayed browser failure or handoff" do
    posix_only!("a #!/bin/sh stand-in browser")
    previous_port = Gori::Settings.cli_bind_port
    TuiContract.with_session("browser-startup") do |session|
      session.config.port.should eq(0)
      session.bind_error.should be_nil
      Gori::Settings.cli_bind_port.should eq(previous_port)
      runner = RunnerSpecShell.new(session, RunnerSpecTerminal.allocate)
      path = File.join(File.dirname(session.project.db_path), "browser-stub")
      found = Gori::Browser::Found.new("stub", "Test Browser", Gori::Browser::Kind::Chromium, path)
      File.write(path, "#!/bin/sh\nsleep 0.7\necho 'startup refused' >&2\nexit 17\n")
      File.chmod(path, 0o755)
      runner.open_browser(found)
      runner.toast.should eq("launching Test Browser…")
      runner.open_browser(found)
      runner.toast.should eq("browser launch already in progress")
      runner.browser_result.to_s.should contain("startup refused (exit 17)")

      File.write(path, "#!/bin/sh\nsleep 0.7\nexit 0\n")
      runner.open_browser(found)
      runner.browser_result.to_s.should contain("proxy unverified")
    end
  end

  around_each do |example|
    registry = Gori::Tui::TrafficEmptyState.registry
    suppressed = Gori::Tui::TrafficEmptyState.suppressed?
    begin
      example.run
    ensure
      Gori::Tui::TrafficEmptyState.registry = registry
      Gori::Tui::TrafficEmptyState.suppressed = suppressed
    end
  end

  it "reopens the palette when the same chip is clicked after Escape" do
    TuiContract.with_session("runner-click-after-escape") do |session|
      runner = RunnerDragSpecShell.new(session, RunnerSpecTerminal.allocate)
      frame = runner.paint(100, 40)
      x = frame.row(1).index!('⌘') + 1
      click = Termisu::Event::Mouse.new(x, 2, :left)

      runner.feed(click)
      runner.overlay.should eq(:palette)
      runner.press(Termisu::Input::Key::Escape)
      runner.overlay.should eq(:none)
      runner.feed(click)
      runner.overlay.should eq(:palette)
    end
  end

  it "preserves a modal draft when a click lands while the card is hidden" do
    TuiContract.with_session("runner-hidden-modal-click") do |session|
      runner = RunnerDragSpecShell.new(session, RunnerSpecTerminal.allocate)
      prompt = Gori::Tui::NamePromptOverlay.new("RENAME", "Enter a name", initial: "", action: "save", noun: "name")
      runner.show_modal(prompt)
      runner.paint(80, 24)
      runner.type("draft name")
      runner.paint(80, 10)
      prompt.overlay_box(Gori::Tui::Layout.compute(80, 10).body).should be_nil

      runner.feed(Termisu::Event::Mouse.new(2, 5, :left))
      runner.overlay.should eq(:name_prompt)
      runner.paint(80, 24)
      prompt.name.should eq("draft name")
    end
  end

  it "ends a text drag before the keyboard opens the palette" do
    drag_mode = Gori::Settings.mouse_drag
    clipboard = Gori::Settings.clipboard_osc52?
    Gori::Settings.mouse_drag = "copy"
    Gori::Settings.clipboard_osc52 = false
    Gori::Tui::Register.clear

    TuiContract.with_session("runner-drag-then-palette") do |session|
      runner = RunnerDragSpecShell.new(session, RunnerSpecTerminal.allocate)
      runner.focus_tab(:notes)
      runner.notes_new
      runner.type("Review note")
      runner.press(Termisu::Input::Key::Enter)
      runner.type("draft text")
      runner.press(Termisu::Input::Key::Escape)
      frame = runner.paint(100, 40)
      row = (0...40).find! { |y| frame.row(y).includes?("draft text") }
      x = frame.row(row).index!("draft text") + 1
      y = row + 1

      runner.feed(Termisu::Event::Mouse.new(x, y, :left))
      runner.feed(Termisu::Event::Mouse.new(x + 5, y, :left, motion: true))
      runner.read_selection_text.should eq("draft")
      runner.feed(TuiContract.ctrl('p'))
      runner.overlay.should eq(:palette)

      runner.feed(Termisu::Event::Mouse.new(x + 8, y, :left, motion: true))
      runner.feed(Termisu::Event::Mouse.new(x + 8, y, :release))

      runner.read_selection_text.should eq("draft")
      Gori::Tui::Register.text.should be_nil
    end
  ensure
    Gori::Settings.mouse_drag = drag_mode if drag_mode
    Gori::Settings.clipboard_osc52 = clipboard unless clipboard.nil?
    Gori::Tui::Register.clear
  end

  it "ends a text drag on terminal resize and right-click" do
    drag_mode = Gori::Settings.mouse_drag
    clipboard = Gori::Settings.clipboard_osc52?
    Gori::Settings.mouse_drag = "copy"
    Gori::Settings.clipboard_osc52 = false
    Gori::Tui::Register.clear

    TuiContract.with_session("runner-drag-cancel-events") do |session|
      runner = RunnerDragSpecShell.new(session, RunnerSpecTerminal.allocate)
      runner.focus_tab(:notes)
      runner.notes_new
      runner.type("Review note")
      runner.press(Termisu::Input::Key::Enter)
      runner.type("draft text")
      runner.press(Termisu::Input::Key::Escape)
      frame = runner.paint(100, 40)
      row = (0...40).find! { |y| frame.row(y).includes?("draft text") }
      x = frame.row(row).index!("draft text") + 1
      y = row + 1

      # Start drag, then resize while still usable: drag must end without extending or copying.
      runner.feed(Termisu::Event::Mouse.new(x, y, :left))
      runner.feed(Termisu::Event::Mouse.new(x + 5, y, :left, motion: true))
      runner.read_selection_text.should eq("draft")
      runner.feed(Termisu::Event::Resize.new(90, 35, 100, 40))
      runner.feed(Termisu::Event::Mouse.new(x + 8, y, :left, motion: true))
      runner.feed(Termisu::Event::Mouse.new(x + 8, y, :release))
      runner.read_selection_text.should eq("draft")
      Gori::Tui::Register.text.should be_nil

      # Start drag again, then right-click: drag must end without copying on release.
      runner.paint(100, 40)
      runner.feed(Termisu::Event::Mouse.new(x, y, :left))
      runner.feed(Termisu::Event::Mouse.new(x + 5, y, :left, motion: true))
      runner.feed(Termisu::Event::Mouse.new(x, y, :right))
      runner.feed(Termisu::Event::Mouse.new(x + 8, y, :left, motion: true))
      runner.feed(Termisu::Event::Mouse.new(x + 8, y, :release))
      runner.read_selection_text.should eq("draft")
      Gori::Tui::Register.text.should be_nil
    end
  ensure
    Gori::Settings.mouse_drag = drag_mode if drag_mode
    Gori::Settings.clipboard_osc52 = clipboard unless clipboard.nil?
    Gori::Tui::Register.clear
  end

  it "keeps a readable exit on every tab across narrow and wide redraws" do
    TuiContract.with_session("runner-tab-footers") do |session|
      # The Evidence tab is only reachable after the first snapshot.
      store = session.store
      id = runner_spec_flow(store, "/footer")
      store.flush
      issue = store.insert_issue("Footer", Gori::Store::Severity::Low, "localhost", nil)
      snapshot = Gori::Evidence.from_flow(store.get_flow(id).not_nil!)
      store.freeze_evidence(issue, snapshot)[1].ok?.should be_true
      runner = RunnerSpecShell.new(session, RunnerSpecTerminal.allocate)
      Gori::Tui::Chrome::TABS.each do |tab, _|
        runner.focus_tab(tab, :body)
        settle_history(runner.history, store) if tab == :history
        [120, 40, 80].each do |width|
          y = Gori::Tui::Layout.compute(width, 24, Gori::Settings.statusline_active?).status.y
          line = runner.paint(width, 24).row(y)
          line.should match(/Esc:[A-Za-z]+/), "#{tab} at #{width}: #{line.inspect}"
          line.should_not contain("space cmds")
          # A menu and an exit alone tell a new user nothing about the tab.
          if width == 40 && line.includes?("Space:Menu")
            line.partition("Space:Menu")[0].should contain(":"), "#{tab}: #{line.inspect}"
          end
        end
      end
    end
  end

  it "keeps the tab bar's help and palette discoverable at minimum width" do
    TuiContract.with_session("runner-tab-entry") do |session|
      runner = RunnerSpecShell.new(session, RunnerSpecTerminal.allocate)
      runner.focus_tab(:history, :menu)
      rect = Gori::Tui::Layout.compute(40, 24, Gori::Settings.statusline_active?).status
      line = runner.paint(40, 24).row(rect.y)
      line.should contain(":Open")
      line.should contain(":Palette")
      line.should contain("?:Help")
    end
  end

  it "uses the same Condition route in the empty queue and footer after a key is cleared" do
    previous = Gori::Settings.keymap_overrides
    TuiContract.with_session("runner-condition") do |session|
      runner = RunnerSpecShell.new(session, RunnerSpecTerminal.allocate)
      runner.focus_tab(:intercept, :body)
      y = Gori::Tui::Layout.compute(120, 24, Gori::Settings.statusline_active?).status.y
      route = Gori::Hotkeys.menu_path(session.registry, "intercept.filter", steps: true).not_nil!
      {["/"], ["z"], [] of String}.each do |keys|
        Gori::Settings.keymap_overrides = {"intercept.filter" => keys}
        frame = runner.paint(120, 24)
        key = keys.first? || route
        frame.row(y).should contain("#{key}:Condition")
        line = (0...y).map { |i| frame.row(i) }.find!(&.includes?("Condition"))
        line.should contain(key)
        line.should_not contain("Forward")
      end
    end
  ensure
    Gori::Settings.keymap_overrides = previous if previous
  end

  it "highlights declared commands and leaves even identical later status text untouched" do
    TuiContract.with_session("runner-key-feedback") do |session|
      runner = RunnerSpecShell.new(session, RunnerSpecTerminal.allocate)
      runner.focus_tab(:history, :body)
      runner.press(Termisu::Input::Key::F5)
      y = Gori::Tui::Layout.compute(120, 24, Gori::Settings.statusline_active?).status.y
      frame = runner.paint(120, 24)
      x = frame.row(y).index("Ctrl+P:Palette").not_nil!
      frame.fg_grid[y][x].should eq(Gori::Tui::Theme.focus_gold)
      runner.status(String.new(runner.toast.not_nil!.to_slice))
      raw = runner.paint(120, 24)
      raw.fg_grid[y][x].should_not eq(Gori::Tui::Theme.focus_gold)
      runner.status("실패: ^P:file {help.hotkeys} Ctrl+P:Palette")
      runner.paint(120, 24).row(y).should contain("^P:file {help.hotkeys} Ctrl+P:Palette")
    end
  end

  it "updates filter footers on the first frame and while suggestions own Enter and Esc" do
    TuiContract.with_session("runner-filter-footers") do |session|
      runner = RunnerSpecShell.new(session, RunnerSpecTerminal.allocate)
      y = Gori::Tui::Layout.compute(100, 24, Gori::Settings.statusline_active?).status.y
      footer = -> { runner.paint(100, 24).row(y) }
      {:history, :target, :issues, :probe, :intercept}.each do |tab|
        runner.focus_tab(tab, :body)
        runner.type("/")
        footer.call.should contain("Enter:Apply  Esc:Clear")
        runner.type("hos")
        runner.press(Termisu::Input::Key::Down)
        footer.call.should contain("Enter:Accept  Esc:Close")
        runner.press(Termisu::Input::Key::Escape)
        footer.call.should contain("Enter:Apply  Esc:Clear")
        runner.press(Termisu::Input::Key::Down)
        runner.press(Termisu::Input::Key::Enter)
        footer.call.should contain("Enter:Apply  Esc:Clear")
        runner.press(Termisu::Input::Key::Escape)
        footer.call.should_not contain("Esc:Clear")
      end
    end
  end

  it "opens the global prefix editor directly and cancels without changing the prefix" do
    TuiContract.with_session("runner-global-prefix") do |session|
      runner = RunnerSpecShell.new(session, RunnerSpecTerminal.allocate)
      prefix = Gori::Settings.env_prefix
      runner.open_settings(:prefix)
      editor = runner.@active_overlay.as(Gori::Tui::EnvOverlay)
      editor.@prefix_editing.should be_true
      runner.type("!")
      runner.press(Termisu::Input::Key::Escape)
      editor.@prefix_editing.should be_false
      Gori::Settings.env_prefix.should eq(prefix)
      editor.to_config.first.should eq(prefix)
    end
  end

  it "shows only applicable Activity actions and follows a committed text filter through both Esc presses" do
    TuiContract.with_session("runner-activity-footer") do |session|
      runner = RunnerSpecShell.new(session, RunnerSpecTerminal.allocate)
      runner.focus_tab(:activity, :body)
      footer = -> {
        y = Gori::Tui::Layout.compute(160, 24, Gori::Settings.statusline_active?).status.y
        runner.paint(160, 24).row(y)
      }
      line = footer.call
      line.should_not contain(":Open")
      line.should_not contain(":Copy")
      line.should_not contain(":Clear all")
      line.should_not contain(":Detail")
      session.store.insert_event("project", "note", "info", "draft", goto_tab: "notes")
      session.store.insert_event("project", "notice", "info", "done")
      session.store.flush
      runner.activity_refresh
      line = footer.call
      line.should contain(":Copy")
      line.should contain("v:Detail")
      line.should_not contain(":Open")
      runner.press(Termisu::Input::Key::Down)
      footer.call.should contain(":Open")
      runner.type("/")
      footer.call.should contain("Enter:Keep  Esc:Clear")
      runner.type("absent")
      runner.press(Termisu::Input::Key::Enter)
      line = footer.call
      line.should contain("Esc:Clear query")
      line.should contain(":Reset filters")
      line.should_not contain(":Copy")
      line.should_not contain(":Open")
      runner.press(Termisu::Input::Key::Escape)
      footer.call.should contain("Esc:Tabs")
      runner.@focus.should eq(:body)
      runner.press(Termisu::Input::Key::Escape)
      runner.@focus.should eq(:menu)
    end
  end

  it "keeps arbitrary feedback literal under the Alt command modifier" do
    saved = Gori::Settings.command_modifier
    begin
      Gori::Settings.command_modifier = "alt"
      TuiContract.with_session("runner-literal-feedback") do |session|
        runner = RunnerSpecShell.new(session, RunnerSpecTerminal.allocate)
        runner.focus_tab(:notes, :body)
        message = "saved ^P:^N · ^, · space cmds"
        runner.status(message)
        y = Gori::Tui::Layout.compute(80, 24, Gori::Settings.statusline_active?).status.y
        paint = runner.paint(80, 24)
        x = paint.row(y).index!(message)
        paint.fg_at(x + 6, y).should eq(Gori::Tui::Theme.muted)
      end
    ensure
      Gori::Settings.command_modifier = saved
    end
  end

  it "retains the save failure in Alerts while the note stays editable" do
    TuiContract.with_session("failed-note-save") do |session|
      runner = RunnerSpecShell.new(session, RunnerSpecTerminal.allocate)
      runner.focus_tab(:notes)
      ctl = runner.scratchpad
      ctl.view.replace_current("unsaved draft")
      session.store.close
      ctl.save_notes.should be_false
      ctl.view.dirty?.should be_true
      ctl.view.current_text.should eq("unsaved draft")
      alerts = Gori::Tui::NotificationsOverlay.new(runner.notifications, page: Gori::Tui::NotificationsOverlay::Page::Alerts)
      alerts.selected_note.not_nil!.message.should contain("esc to retry")
    end
  end

  it "keeps a hidden note intact until Esc clears an empty filter" do
    TuiContract.with_session("empty-note-filter") do |session|
      runner = RunnerSpecShell.new(session, RunnerSpecTerminal.allocate)
      runner.focus_tab(:notes)
      runner.notes_new
      runner.type("draft")
      runner.press(Termisu::Input::Key::Escape)
      runner.focus_pane(:subtabs)
      ctl = runner.scratchpad
      id = ctl.view.current_note_id
      count = ctl.subtab_count
      runner.type("/zzznomatch")
      runner.press(Termisu::Input::Key::Enter)
      ctl.subtab_no_match?.should be_true
      runner.type("t")
      runner.feed(TuiContract.ctrl('w'))
      runner.type("y")
      runner.press(Termisu::Input::Key::Space)
      runner.space_menu_open?.should be_false
      ctl.subtab_mark_count.should eq(0)
      ctl.subtab_count.should eq(count)
      runner.press(Termisu::Input::Key::Escape)
      ctl.subtab_no_match?.should be_false
      ctl.view.current_note_id.should eq(id)
      ctl.view.current_text.should eq("draft")
    end
  end

  it "omits hidden note actions from a palette opened through the top bar" do
    TuiContract.with_session("notes-empty-palette") do |session|
      runner = RunnerSpecShell.new(session, RunnerSpecTerminal.allocate)
      runner.focus_tab(:notes)
      runner.notes_new
      runner.focus_pane(:subtabs)
      runner.type("/zzznomatch")
      runner.press(Termisu::Input::Key::Enter)
      runner.scratchpad.subtab_no_match?.should be_true

      # The top bar enters here directly, without a Ctrl-P key event.
      runner.open_palette
      runner.type("duplicate sub-tab")
      runner.@palette.tab_count.should eq(0)
      runner.close_palette
      runner.open_space_menu
      runner.space_menu_open?.should be_false
    end
  end

  it "rechecks a note filter if the last match disappears under a menu" do
    TuiContract.with_session("notes-stale-menu") do |session|
      runner = RunnerSpecShell.new(session, RunnerSpecTerminal.allocate)
      runner.focus_tab(:notes)
      runner.notes_new
      ctl = runner.scratchpad
      ctl.view.replace_current("draft")
      runner.focus_pane(:subtabs)
      runner.type("/draft")
      runner.press(Termisu::Input::Key::Enter)
      count = ctl.subtab_count
      runner.open_palette
      runner.type("duplicate sub-tab")
      runner.@palette.selected_verb.not_nil!.id.should eq("notes.duplicate-subtab")
      ctl.view.replace_current("renamed")
      ctl.subtab_no_match?.should be_true
      runner.press(Termisu::Input::Key::Enter)
      ctl.subtab_count.should eq(count)
      ctl.view.replace_current("draft")
      runner.open_space_menu
      runner.space_menu_open?.should be_true
      ctl.view.replace_current("renamed")
      runner.run_from_space_menu("notes.duplicate-subtab")
      ctl.subtab_count.should eq(count)
    end
  end

  it "shows the new note count with the live INSERT controls on the first frame" do
    TuiContract.with_session("runner-new-note-hints") do |session|
      runner = RunnerSpecShell.new(session, RunnerSpecTerminal.allocate)
      runner.focus_tab(:notes)
      runner.notes_new
      {40, 80, 120}.each do |width|
        y = Gori::Tui::Layout.compute(width, 24, Gori::Settings.statusline_active?).status.y
        line = runner.paint(width, 24).row(y)
        line.should contain("new note (")
        line.should contain("Esc:Read")
        line.should_not contain("Switch")
        line.should_not contain("Space:Menu")
        line.should contain("Ctrl+W:Close") if width == 120
      end
      runner.press(Termisu::Input::Key::Escape)
      y = Gori::Tui::Layout.compute(120, 24, Gori::Settings.statusline_active?).status.y
      line = runner.paint(120, 24).row(y)
      line.should contain("Esc:Strip")
      line.should_not contain("new note (")
    end
  end

  it "gives a plain notice priority over structured hints and restores them on dismissal" do
    TuiContract.with_session("runner-plain-feedback") do |session|
      runner = RunnerSpecShell.new(session, RunnerSpecTerminal.allocate)
      runner.focus_tab(:history, :body)
      runner.type("/")
      runner.status("Enter:Save · Space:Menu")
      y = Gori::Tui::Layout.compute(80, 24, Gori::Settings.statusline_active?).status.y
      paint = runner.paint(80, 24)
      x = paint.row(y).index("Enter:Save").not_nil!
      paint.fg_at(x, y).should eq(Gori::Tui::Theme.muted)
      runner.type("h")
      paint = runner.paint(80, 24)
      x = paint.row(y).index("Enter:Apply").not_nil!
      paint.fg_at(x, y).should eq(Gori::Tui::Theme.focus_gold)
    end
  end

  it "keeps narrow rename and tags prompts inside the status row with room for the input" do
    TuiContract.with_session("runner-narrow-prompts") do |session|
      runner = RunnerSpecShell.new(session, RunnerSpecTerminal.allocate)
      runner.focus_tab(:repeater, :subtabs)
      runner.repeater.repeater_from_request("http://localhost", runner_spec_request("/"), false, nil)
      row = Gori::Tui::Layout.compute(40, 24, Gori::Settings.statusline_active?).status
      runner.repeater_rename_subtab
      runner.type("한글 rename")
      rename = runner.paint(40, 24).row(row.y)
      runner.press(Termisu::Input::Key::Escape)

      runner.repeater_tag_subtab
      runner.type("alpha beta")
      tags = runner.paint(40, 24).row(row.y)

      rename.should contain("한 글  rename")
      tags.should contain("alpha beta")
      {rename, tags}.each do |frame|
        frame.should contain(":Save")
        frame[row.right..].should eq("  ")
      end
    end
  end

  it "hides the hardware cursor below the minimum size and restores it after growing" do
    TuiContract.with_session("runner-resize-caret") do |session|
      terminal = RunnerSpecTerminal.allocate
      runner = RunnerSpecShell.new(session, terminal)
      runner.focus_tab(:repeater, :subtabs)
      runner.repeater.repeater_from_request("http://localhost", runner_spec_request("/"), false, nil)
      runner.repeater_rename_subtab
      runner.type("draft")
      runner.paint(80, 24)
      terminal.cursor.should_not be_nil

      runner.paint(39, 7).row(0).should contain("terminal too small")
      terminal.cursor.should be_nil

      runner.paint(40, 8).contains?("draft").should be_true
      terminal.cursor.should_not be_nil
    end
  end

  it "gives a visible or resized overlay ownership of the cursor" do
    TuiContract.with_session("runner-overlay-cursor") do |session|
      terminal = RunnerSpecTerminal.allocate
      runner = RunnerSpecShell.new(session, terminal)
      runner.focus_tab(:history)
      runner.type("/host:example.test")
      runner.paint(80, 24)
      filter_cursor = terminal.cursor.not_nil!

      runner.open_notifications
      runner.paint(80, 24).contains?("NOTIFICATIONS").should be_true
      terminal.cursor.should be_nil
      runner.press(Termisu::Input::Key::Escape)
      runner.paint(80, 24)
      terminal.cursor.should eq(filter_cursor)

      runner.open_palette
      runner.paint(80, 24)
      terminal.cursor.should_not be_nil
      terminal.cursor.should_not eq(filter_cursor)

      runner.paint(80, 9).contains?("palette too small").should be_true
      terminal.cursor.should be_nil
      runner.press(Termisu::Input::Key::Escape)
      runner.paint(80, 9)
      terminal.cursor.should_not be_nil
    end
  end

  it "shows tag completions only when they fit on the current frame" do
    TuiContract.with_session("runner-tag-footer") do |session|
      runner = RunnerDragSpecShell.new(session, RunnerSpecTerminal.allocate)
      runner.show_modal(Gori::Tui::TagPromptOverlay.new([] of String, [{"work", 3}, {"writing", 2}]))
      footer = ->(height : Int32) {
        rect = Gori::Tui::Layout.compute(120, height, Gori::Settings.statusline_active?).status
        runner.paint(120, height).row(rect.y)
      }
      footer.call(24).should contain("Enter:Save  Tab:Complete")
      footer.call(8).should_not contain(":Complete")
      footer.call(24).should contain(":Pick")
      runner.type("x")
      footer.call(24).should contain("Enter:Add")
      footer.call(24).should_not contain(":Complete")
    end
  end

  it "keeps the replace confirmation above the find row on a short terminal" do
    TuiContract.with_session("runner-replace-cursor") do |session|
      Gori::Notes.create(session.store, "needle here").should_not be_nil
      terminal = RunnerSpecTerminal.allocate
      runner = RunnerSpecShell.new(session, terminal)
      runner.focus_tab(:notes)
      runner.feed(TuiContract.ctrl('f'))
      runner.type("needle")
      runner.press(Termisu::Input::Key::Tab)
      runner.type("replacement")
      before = runner.paint(80, 12)
      cursor = terminal.cursor.not_nil!
      before.row(cursor[1]).should contain("replacement")

      runner.press(Termisu::Input::Key::Enter)
      runner.overlay.should eq(:confirm)
      runner.feed(Termisu::Event::Preedit.new("한"))
      frame = runner.paint(80, 12)
      frame.row(cursor[1] - 1).should match(/╰─+╯/)
      frame.row(cursor[1]).should contain("Esc:")
      frame.row(cursor[1]).should_not contain("replace ›")
      frame.contains?("한").should be_false
      terminal.cursor.should be_nil

      runner.press(Termisu::Input::Key::Escape)
      runner.paint(80, 12).row(cursor[1]).should contain("replacement")
      terminal.cursor.should eq(cursor)
    end
  end

  it "exports the selected note when a peer deletes it while the destination dialog is open" do
    TuiContract.with_session("runner-note-export") do |session|
      Gori::Notes.create(session.store, "Other note").should_not be_nil
      original = "Selected note\noriginal text"
      selected = Gori::Notes.create(session.store, original).not_nil!
      runner = RunnerSpecShell.new(session, RunnerSpecTerminal.allocate)
      runner.focus_tab(:notes, :subtabs)
      runner.notes_export
      card = runner.@active_overlay.as(Gori::Tui::ExportOverlay)
      card.default_basename.should eq("Selected-note.md")
      path = File.join(session.project.dir, card.default_basename)
      card.text_fields.first.set(path)

      Gori::Notes.delete(session.store, selected).committed?.should be_true
      runner.refresh_after_peer_write
      runner.press(Termisu::Input::Key::Enter)

      File.read(path).should eq("#{original}\n")
    end
  end

  it "exports the selected report when a peer removes its session before the write" do
    TuiContract.with_session("runner-sequence-export") do |session|
      store = session.store
      ids = ["Selected session", "Other session"].map_with_index do |name, i|
        store.insert_sequencer_session("http://localhost", runner_spec_request("/").to_slice,
          false, nil, "{}", nil, i, name)
      end
      runner = RunnerSpecShell.new(session, RunnerSpecTerminal.allocate)
      runner.focus_tab(:sequencer, :subtabs)
      ctl = runner.@tabs[:sequencer].as(Gori::Tui::SequencerController)
      ids.size.times do |i|
        view = ctl.view_at(i).not_nil!
        (20 + i).times do |k|
          view.append_sample(Gori::Sequencer::Sample.new(k, "sample-#{k}", nil, 0, 0_i64, nil))
        end
      end
      runner.sequence_export(:markdown)
      path = File.join(session.project.dir, "sequence.md")
      runner.@active_overlay.as(Gori::Tui::ExportOverlay).text_fields.first.set(path)

      store.delete_sequencer_session(ids.first).should be_true
      runner.refresh_after_peer_write
      ctl.current_view.not_nil!.subject.session.should eq("Other session")
      runner.press(Termisu::Input::Key::Enter)

      report = File.read(path)
      report.should contain("Selected session")
      report.should contain("20 usable / 20 collected")
    end
  end

  it "replaces the strip shortcuts while the sub-tab filter owns the keys" do
    TuiContract.with_session("runner-strip-filter") do |session|
      Gori::Notes.create(session.store, "alpha").should_not be_nil
      Gori::Notes.create(session.store, "beta").should_not be_nil
      runner = RunnerSpecShell.new(session, RunnerSpecTerminal.allocate)
      runner.focus_tab(:notes, :subtabs)
      footer = -> {
        rect = Gori::Tui::Layout.compute(180, 24, Gori::Settings.statusline_active?).status
        runner.paint(180, 24).row(rect.y)
      }
      footer.call.should contain("f:Find")
      runner.type("/")
      line = footer.call
      line.should contain("Tab:Complete  Enter:Apply  Esc:Clear")
      line.should_not contain("f:Find")
      line.should_not contain("Space:Menu")
      runner.press(Termisu::Input::Key::Escape)
      footer.call.should contain("f:Find")
    end
  end

  it "omits Run and selection keys on the first empty palette frame" do
    TuiContract.with_session("runner-palette-footer") do |session|
      runner = RunnerSpecShell.new(session, RunnerSpecTerminal.allocate)
      runner.focus_tab(:notes)
      runner.open_palette
      footer = -> {
        rect = Gori::Tui::Layout.compute(120, 24, Gori::Settings.statusline_active?).status
        runner.paint(120, 24).row(rect.y)
      }
      footer.call.should contain("Enter:Run")
      runner.type("zzzzzzzzzzzzzzzzzz")
      footer.call.should_not contain(":Run")
      footer.call.should_not contain(":Select")
      footer.call.should contain("Esc:Close")
    end
  end

  it "blocks a hidden palette selection and runs the same selection once it fits" do
    TuiContract.with_session("runner-short-palette") do |session|
      runner = RunnerSpecShell.new(session, RunnerSpecTerminal.allocate)
      runner.focus_tab(:history)
      runner.resize_terminal(80, 9)
      runner.open_palette
      runner.press(Termisu::Input::Key::Escape)
      runner.overlay.should eq(:none)

      runner.resize_terminal(80, 24)
      runner.open_palette
      runner.type("go to project")
      runner.resize_terminal(80, 9)
      runner.press(Termisu::Input::Key::Enter)
      runner.overlay.should eq(:palette)
      runner.active_tab.should eq(:history)

      runner.resize_terminal(80, 12)
      runner.press(Termisu::Input::Key::Enter)
      runner.overlay.should eq(:none)
      runner.active_tab.should eq(:project)
    end
  end

  it "replaces the palette instructions with just Close when its card no longer fits" do
    TuiContract.with_session("runner-palette-resize") do |session|
      runner = RunnerSpecShell.new(session, RunnerSpecTerminal.allocate)
      runner.focus_tab(:notes)
      runner.open_palette
      runner.paint(120, 24).contains?("Enter:Run").should be_true
      small = runner.paint(80, 9)
      small.contains?("Esc:Close").should be_true
      small.contains?(":Run").should be_false
      runner.paint(120, 24).contains?("Enter:Run").should be_true
    end
  end

  it "distinguishes Vim's two-key line operation from the second key and a selection" do
    old = Gori::Settings.editor_keyset
    Gori::Settings.editor_keyset = "vim"
    TuiContract.with_session("runner-vim-footer") do |session|
      Gori::Notes.create(session.store, "first line\nsecond line").should_not be_nil
      runner = RunnerSpecShell.new(session, RunnerSpecTerminal.allocate)
      runner.focus_tab(:notes)
      footer = -> {
        rect = Gori::Tui::Layout.compute(180, 24, Gori::Settings.statusline_active?).status
        runner.paint(180, 24).row(rect.y)
      }
      footer.call.should contain("y → y:Copy line")
      runner.type("y")
      footer.call.should contain("y:Copy line  Esc:Cancel")
      runner.press(Termisu::Input::Key::Escape)
      footer.call.should contain("Esc:Strip")
      runner.type("V")
      footer.call.should contain("Esc:Unmark")
      footer.call.should_not contain("y → y")
      runner.press(Termisu::Input::Key::Escape)
      footer.call.should contain("Esc:Strip")
    end
  ensure
    Gori::Settings.editor_keyset = old if old
  end

  it "blocks Enter and mnemonics in a hidden Space menu and keeps Escape available" do
    TuiContract.with_session("runner-short-space") do |session|
      runner_spec_flow(session.store, "/one")
      runner = RunnerSpecShell.new(session, RunnerSpecTerminal.allocate)
      runner.focus_tab(:history)
      settle_history(runner.history, session.store)
      runner.resize_terminal(40, 8)
      runner.open_space_menu
      runner.space_menu_open?.should be_false

      runner.resize_terminal(80, 24)
      runner.open_space_menu
      runner.space_menu_open?.should be_true
      runner.resize_terminal(40, 8)
      runner.press(Termisu::Input::Key::Enter)
      runner.type("Z")
      runner.space_menu_open?.should be_true
      runner.space_menu_level.should be_nil

      runner.resize_terminal(80, 24)
      runner.type("Z")
      runner.space_menu_level.should_not be_nil
      runner.resize_terminal(40, 8)
      runner.press(Termisu::Input::Key::Escape)
      runner.space_menu_open?.should be_false
    end
  end

  # chrome.md #3 / loop.md #2: with follow on, a capture landing while `space` (or `^P`) was
  # open moved the cursor to the new row, and the verb then ran on it. The card holds the
  # cursor on the row it was opened over; with nothing open, follow behaves as before.
  it "runs a space-menu verb on the row the menu was opened over, not a capture that landed under it" do
    clipboard = Gori::Settings.clipboard_osc52?
    Gori::Settings.clipboard_osc52 = false
    begin
      TuiContract.with_session("runner-follow-hold") do |session|
        store = session.store
        runner_spec_flow(store, "/old")
        looked_at = runner_spec_flow(store, "/looked-at")
        runner = RunnerSpecShell.new(session, RunnerSpecTerminal.allocate)
        runner.focus_tab(:history)
        history = runner.history
        settle_history(history, store)
        history.view.follow?.should be_true
        history.view.selected_id.should eq(looked_at)

        runner.open_space_menu
        runner.space_menu_open?.should be_true
        arrived = runner_spec_capture(history, store, "/arrived-under-menu")
        history.view.rows.first.id.should eq(arrived)
        history.view.selected_id.should eq(looked_at)
        runner.run_from_space_menu("history.copy")
        Gori::Tui::Register.text.should eq(runner_spec_request("/looked-at"))

        # The palette holds it the same way.
        runner.open_palette
        palette_arrival = runner_spec_capture(history, store, "/arrived-under-palette")
        history.view.rows.first.id.should eq(palette_arrival)
        history.view.selected_id.should eq(looked_at)
        runner.close_palette

        # Nothing open: follow takes the next capture, as it always did.
        newest = runner_spec_capture(history, store, "/after-close")
        history.view.selected_id.should eq(newest)
      end
    ensure
      Gori::Settings.clipboard_osc52 = clipboard
      Gori::Tui::Register.clear
    end
  end

  it "copies a raw request from the cursor and a URL when the same flow is marked" do
    clipboard = Gori::Settings.clipboard_osc52?
    Gori::Settings.clipboard_osc52 = false
    begin
      TuiContract.with_session("runner-copy") do |session|
        runner_spec_flow(session.store, "/one")
        runner = RunnerSpecShell.new(session, RunnerSpecTerminal.allocate)
        runner.focus_tab(:history)
        history = runner.history
        settle_history(history, session.store)
        runner.copy_selection
        Gori::Tui::Register.text.should eq(runner_spec_request("/one"))

        history.history_mark_toggle
        runner.space_frame.contains?("Copy 1 URL").should be_true
        runner.copy_selection
        Gori::Tui::Register.text.should eq("http://localhost/one")
      end
    ensure
      Gori::Settings.clipboard_osc52 = clipboard
      Gori::Tui::Register.clear
    end
  end

  it "keeps both comparison slots and explains why a set of three marks cannot be sent" do
    TuiContract.with_session("runner-compare") do |session|
      ids = %w[/old-a /old-b /mark-a /mark-b /mark-c].map { |path| runner_spec_flow(session.store, path) }
      runner = RunnerSpecShell.new(session, RunnerSpecTerminal.allocate)
      runner.focus_tab(:history)
      history = runner.history
      settle_history(history, session.store)
      ids[2..].each do |id|
        row = (0...ids.size).find! do |i|
          history.view.select_row(i)
          history.view.selected_id == id
        end
        history.view.select_row(row)
        history.history_mark_toggle
      end
      runner.comparer.set_pair(session.store.get_flow(ids[0]).not_nil!, session.store.get_flow(ids[1]).not_nil!)

      runner.comparer_add_selected

      runner.comparer.slot(:a).not_nil!.flow_id.should eq(ids[0])
      runner.comparer.slot(:b).not_nil!.flow_id.should eq(ids[1])
      runner.toast.not_nil!.should contain("mark exactly 2")
    end
  end

  it "shows Go to flow errors and accepts a corrected ID at 40 columns" do
    TuiContract.with_session("runner-go-to-flow") do |session|
      id = runner_spec_flow(session.store, "/goto")
      terminal = RunnerSpecTerminal.allocate
      runner = RunnerSpecShell.new(session, terminal)
      runner.focus_tab(:project)
      runner.paint(40, 24)
      runner.feed(TuiContract.ctrl('p'))
      runner.type("go to flow")
      runner.press(Termisu::Input::Key::Enter)
      runner.overlay.should eq(:name_prompt)
      runner.paint(40, 24)
      terminal.cursor.should_not be_nil

      runner.type("0")
      runner.press(Termisu::Input::Key::Enter)
      runner.overlay.should eq(:name_prompt)
      runner.active_tab.should eq(:project)
      runner.paint(40, 24).contains?("enter a positive integer").should be_true

      runner.feed(TuiContract.ctrl('u'))
      runner.type(Int64::MAX.to_s)
      runner.press(Termisu::Input::Key::Enter)
      runner.overlay.should eq(:name_prompt)
      runner.active_tab.should eq(:project)
      runner.paint(40, 24).contains?("flow ID not found").should be_true

      runner.feed(TuiContract.ctrl('u'))
      runner.type(id.to_s)
      runner.paint(40, 24).contains?("flow ID not found").should be_false
      runner.press(Termisu::Input::Key::Enter)
      runner.overlay.should eq(:detail)
      runner.active_tab.should eq(:history)
      runner.history.view.detail_flow_id.should eq(id)
    end
  end

  it "keeps Notifications open for a deleted session and still jumps to a live one" do
    TuiContract.with_session("runner-notification") do |session|
      runner = RunnerSpecShell.new(session, RunnerSpecTerminal.allocate)
      fuzzer = runner.fuzzer
      fuzzer.fuzz_new
      live = fuzzer.current_session_db_id.not_nil!
      fuzzer.fuzz_new
      deleted = fuzzer.current_session_db_id.not_nil!
      runner.notifications.push(:info, "Live", Gori::Tui::Jobs::Goto.new(:fuzzer, live))
      runner.notifications.push(:info, "Deleted", Gori::Tui::Jobs::Goto.new(:fuzzer, deleted))
      fuzzer.close_tab
      fuzzer.fuzz_new
      runner.focus_tab(:history)
      runner.open_notifications

      runner.press(Termisu::Input::Key::Enter)
      runner.overlay.should eq(:notifications)
      runner.active_tab.should eq(:history)
      runner.notification_hint.should contain("no longer available")

      runner.press(Termisu::Input::Key::Down)
      runner.press(Termisu::Input::Key::Enter)
      runner.overlay.should eq(:none)
      runner.active_tab.should eq(:fuzzer)
      fuzzer.current_session_db_id.should eq(live)
    end
  end

  it "opens the chosen recent project event by id and rejects cleared rows" do
    TuiContract.with_session("runner-recent-activity") do |session|
      runner = RunnerSpecShell.new(session, RunnerSpecTerminal.allocate)
      first = session.store.insert_event("app", "note", :info, "same")
      session.store.insert_event("app", "note", :info, "same")
      session.store.flush
      runner.focus_tab(:project)
      runner.project_recent_activity
      runner.overlay.should eq(:choice)
      runner.press(Termisu::Input::Key::Down)
      runner.press(Termisu::Input::Key::Enter)
      runner.active_tab.should eq(:activity)
      runner.activity.view.activity_selected_row.try(&.id).should eq(first)
      runner.focus_tab(:project)
      runner.project_recent_activity
      session.store.clear_events
      runner.press(Termisu::Input::Key::Enter)
      runner.active_tab.should eq(:project)
      runner.toast.should eq("Activity event no longer available")
    end
  end

  it "links the delivery receipt itself and leaves a batch of missed replies unlinked" do
    TuiContract.with_session("runner-notification-receipt") do |session|
      2.times { session.store.record_agent_reply("same", nil, "info", "agent", 1_i64) }
      session.store.flush
      runner = RunnerSpecShell.new(session, RunnerSpecTerminal.allocate)
      runner.announce_missed_replies.should be_true
      summary = runner.notifications.latest.not_nil!
      summary.event_id.should be_nil
      summary.opens_card?.should be_true

      message = session.store.post_agent_message("hello", "agent", nil)
      receipt = session.store.record_agent_delivery(message, "poll", "agent", true)
      session.store.flush
      runner.drain_agent_deliveries.should be_true
      runner.notifications.latest.try(&.event_id).should eq(receipt)
    end
  end

  it "resumes a deep filtered event across tab switches and opens its detail separately" do
    TuiContract.with_session("runner-activity-return") do |session|
      runner = RunnerSpecShell.new(session, RunnerSpecTerminal.allocate)
      500.times { |i| session.store.insert_event("app", "note", :info, "draft #{i}") }
      session.store.flush
      runner.focus_tab(:activity)
      runner.type("/draft")
      runner.press(Termisu::Input::Key::Enter)
      runner.activity.body_scroll(400)
      runner.activity.body_scroll(80)
      view = runner.activity.view
      parked = view.activity_selected_row.not_nil!
      runner.focus_tab(:notes)
      session.store.insert_event("app", "note", :info, "new draft")
      session.store.flush
      runner.focus_tab(:activity)
      view.activity_rows.size.should eq(401)
      view.activity_selected_row.try(&.id).should eq(parked.id)
      runner.paint(110, 26).contains?("↑1 new").should be_true
      runner.type("v")
      runner.overlay.should eq(:event_detail)
      runner.paint(110, 26).contains?(parked.message).should be_true
      runner.press(Termisu::Input::Key::Escape)
      runner.overlay.should eq(:none)
      view.activity_selected_row.try(&.id).should eq(parked.id)
      runner.open_project_event(parked.id)
      runner.press(Termisu::Input::Key::Escape)
      runner.activity.view.activity_selected_row.try(&.id).should eq(parked.id)
      runner.activity.view.activity_filter_field.value.should eq("draft")
    end
  end

  it "acknowledges the opening batch only on final close, including a detail detour" do
    TuiContract.with_session("runner-notification-read") do |session|
      runner = RunnerSpecShell.new(session, RunnerSpecTerminal.allocate)
      ring = runner.notifications
      ring.push(:info, "previous")
      ring.mark_all_read
      first = ring.push(:info, "message", detail: "full message")
      runner.open_notifications
      ring.unread.should eq(1)
      runner.paint(100, 24).contains?("Last read").should be_true
      runner.type("v")
      runner.overlay.should eq(:note_detail)
      ring.push(:info, "later")
      runner.press(Termisu::Input::Key::Escape)
      runner.notification_list.selected_note.try(&.id).should eq(first.id)
      ring.unread.should eq(2)
      runner.press(Termisu::Input::Key::Escape)
      first.read.should be_true
      ring.unread.should eq(1)
      runner.open_notifications
      runner.paint(100, 24).contains?("1 new").should be_true
      runner.feed(TuiContract.ctrl('p'))
      ring.unread.should eq(0)
    end
  end

  it "returns from Activity to the same alert without marking arrivals read" do
    TuiContract.with_session("runner-activity-alert") do |session|
      runner = RunnerSpecShell.new(session, RunnerSpecTerminal.allocate)
      runner.focus_tab(:notes)
      id = session.store.insert_event("app", "note", :warn, "saved")
      session.store.flush
      note = runner.notifications.push(:warn, "saved", event_id: id)
      runner.open_notifications
      runner.type("e")
      runner.type("a")
      runner.active_tab.should eq(:activity)
      runner.type("v")
      runner.press(Termisu::Input::Key::Escape)
      runner.overlay.should eq(:none)
      runner.notifications.push(:warn, "arrived")
      runner.press(Termisu::Input::Key::Escape)
      runner.active_tab.should eq(:notes)
      runner.notification_list.page.alerts?.should be_true
      runner.notification_list.selected_note.try(&.id).should eq(note.id)
      runner.notifications.unread.should eq(2)
      runner.press(Termisu::Input::Key::Escape)
      runner.notifications.unread.should eq(1)
    end
  end

  it "opens an older reply by event id without replacing the detail action or feed filters" do
    TuiContract.with_session("runner-notification-event") do |session|
      runner = RunnerSpecShell.new(session, RunnerSpecTerminal.allocate)
      id = session.store.record_agent_reply("same", "long detail", "info", "agent", 1_i64)
      session.store.flush
      runner.drain_agent_replies.should be_true
      runner.notifications.latest.try(&.event_id).should eq(id)
      Gori::Tui::ActivityView::ACT_PAGE.times { session.store.insert_event("app", "note", :info, "same") }
      session.store.flush
      runner.activity.view.activity_filter_field.set("absent")
      runner.open_notifications
      runner.press(Termisu::Input::Key::Enter)
      runner.overlay.should eq(:note_detail)
      runner.press(Termisu::Input::Key::Escape)
      runner.overlay.should eq(:notifications)
      runner.type("a")
      runner.overlay.should eq(:none)
      runner.active_tab.should eq(:activity)
      runner.activity.view.activity_selected_row.try(&.id).should eq(id)
      session.store.insert_event("app", "note", :info, "same")
      session.store.flush
      runner.activity.on_external_change
      runner.activity.view.activity_selected_row.try(&.id).should eq(id)
      runner.press(Termisu::Input::Key::Escape)
      runner.overlay.should eq(:notifications)
      runner.notification_list.selected_note.try(&.event_id).should eq(id)
      runner.activity.view.activity_filter_field.value.should eq("absent")
      runner.activity.view.activity_rows.should be_empty
    end
  end

  it "opens a linked summary on Enter and leaves an expired link readable" do
    TuiContract.with_session("runner-expired-notification") do |session|
      runner = RunnerSpecShell.new(session, RunnerSpecTerminal.allocate)
      id = session.store.record_script_notice("same", nil, "info", "script", 1_i64)
      session.store.flush
      runner.drain_agent_replies.should be_true
      runner.open_notifications
      runner.press(Termisu::Input::Key::Enter)
      runner.active_tab.should eq(:activity)
      runner.activity.view.activity_selected_row.try(&.id).should eq(id)
      session.store.clear_events
      session.store.insert_event("app", "note", :info, "same")
      session.store.flush
      runner.activity.on_external_change
      runner.activity.view.linked_event.should be_nil
      runner.focus_tab(:history)
      runner.open_notifications
      runner.press(Termisu::Input::Key::Enter)
      runner.overlay.should eq(:notifications)
      runner.active_tab.should eq(:history)
      runner.notification_hint.should contain("no longer available")
      runner.type("v")
      runner.overlay.should eq(:note_detail)
    end
  end

  it "keeps the underlying flow behind a stale link and opens the exact flow from a live link" do
    TuiContract.with_session("runner-flow-link") do |session|
      first = runner_spec_flow(session.store, "/first")
      second = runner_spec_flow(session.store, "/second")
      runner = RunnerSpecShell.new(session, RunnerSpecTerminal.allocate)
      runner.open_flow_detail(first).should be_true
      runner.notifications.push(:info, "Live flow", Gori::Tui::Jobs::Goto.new(:history, second))
      runner.notifications.push(:info, "Gone flow", Gori::Tui::Jobs::Goto.new(:history, Int64::MAX))
      runner.open_notifications

      runner.press(Termisu::Input::Key::Enter)
      runner.overlay.should eq(:notifications)
      runner.notification_hint.should contain("no longer available")
      runner.notifications.unread.should eq(2)
      runner.press(Termisu::Input::Key::Escape)
      runner.notifications.unread.should eq(0)
      runner.overlay.should eq(:detail)
      runner.history.view.detail_flow_id.should eq(first)

      runner.open_notifications
      runner.press(Termisu::Input::Key::Down)
      runner.press(Termisu::Input::Key::Enter)
      runner.overlay.should eq(:detail)
      runner.history.view.detail_flow_id.should eq(second)
    end
  end

  it "opens live Discover results from Activity and refuses the old window's counter IDs" do
    TuiContract.with_session("runner-discover-link") do |session|
      runner = RunnerSpecShell.new(session, RunnerSpecTerminal.allocate)
      run = Gori::Tui::DiscoverRun.new("http://localhost/first", Gori::Discover::Config.new)
      runner.discover.add(run)
      runner.discover.add(Gori::Tui::DiscoverRun.new("http://localhost/second", Gori::Discover::Config.new))
      session.store.insert_event("discover", "job_done", :info, "Live run", goto_tab: "target", goto_session_id: run.id)
      session.store.insert_event("discover", "job_done", :info, "Old run", goto_tab: "target", goto_session_id: 1_i64)
      runner.focus_tab(:activity)

      runner.press(Termisu::Input::Key::Enter)
      runner.active_tab.should eq(:activity)
      runner.toast.should eq("Result is no longer available")

      runner.press(Termisu::Input::Key::Down)
      runner.press(Termisu::Input::Key::Enter)
      runner.active_tab.should eq(:target)
      runner.discover.current.should be(run)
    end
  end

  # ^A/^E/^U/^W over the Repeater/Fuzzer TARGET in INS are the shell's line keys (#1379), not
  # the shell's ^W close or the tab's ^U pretty / ^A auto-mark on the same letters.
  it "hands the line keys to a TARGET being typed into, ahead of ^W close" do
    TuiContract.with_session("runner-target-line-keys") do |session|
      runner = RunnerSpecShell.new(session, RunnerSpecTerminal.allocate)
      runner.focus_tab(:repeater)
      runner.repeater.repeater_from_request("https://h.test", "POST / HTTP/1.1\r\nHost: h.test\r\n\r\n{\"a\":1}", false, nil)
      v = runner.repeater.current_view.not_nil!
      v.focus_pane(:target)
      v.enter_target_insert!
      body = v.request_text
      runner.feed(TuiContract.ctrl('a'))
      runner.type("X")
      runner.feed(TuiContract.ctrl('e'))
      runner.type("/p")
      v.target.should eq("Xhttps://h.test/p")
      runner.feed(TuiContract.ctrl('w'))
      v.target.should eq("Xhttps://h.test/")
      runner.feed(TuiContract.ctrl('u'))
      v.target.should eq("")
      runner.overlay.should eq(:none) # no close confirm
      runner.repeater.subtab_labels.size.should eq(1)
      v.request_text.should eq(body) # ^U did not pretty-print the request

      runner.focus_tab(:fuzzer)
      runner.fuzzer.fuzz_new
      fv = runner.fuzzer.current_view.not_nil!
      fv.focus_first
      fv.enter_target_insert!
      runner.feed(TuiContract.ctrl('u'))
      fv.target.should eq("")
      runner.feed(TuiContract.ctrl('w'))
      runner.overlay.should eq(:none)
      runner.fuzzer.current_view.should be(fv)
    end
  end
  # The EDIT ISSUE form is seeded once, at open. A peer that re-scored the issue while it was
  # up must keep that score when the operator saves only a new title (and vice versa).
  it "writes only the fields EDIT ISSUE changed, keeping a peer's re-score" do
    TuiContract.with_session("runner-issue-retitle") do |session|
      store = session.store
      id = store.insert_issue("Reflected XSS", Gori::Store::Severity::Low, "localhost", nil)
      runner = RunnerSpecShell.new(session, RunnerSpecTerminal.allocate)
      runner.focus_tab(:issues)
      runner.issues.view.open_detail_id(id, store).should be_true
      runner.issue_edit_title
      runner.@active_overlay.should be_a(Gori::Tui::IssueForm)

      peer = "CVSS:3.1/AV:N/AC:L/PR:N/UI:N/S:U/C:H/I:H/A:H"
      store.update_issue(id, severity: Gori::Store::Severity::Critical, cvss: peer).should be_true
      runner.type(" in search")
      runner.press(Termisu::Input::Key::Enter)

      issue = store.get_issue(id).not_nil!
      issue.title.should eq("Reflected XSS in search")
      issue.severity.should eq(Gori::Store::Severity::Critical)
      issue.cvss.should eq(peer)
      runner.toast.should eq("issue updated")

      # The other way round: a severity changed here leaves a peer's new title alone.
      runner.issue_edit_title
      store.update_issue(id, title: "Peer title").should be_true
      runner.press(Termisu::Input::Key::Tab) # cvss
      runner.press(Termisu::Input::Key::Tab) # severity
      runner.press(Termisu::Input::Key::Left)
      runner.press(Termisu::Input::Key::Enter)
      issue = store.get_issue(id).not_nil!
      issue.title.should eq("Peer title")
      issue.severity.should eq(Gori::Store::Severity::High)
      issue.cvss.should eq(peer)

      # And an untouched save writes nothing at all.
      runner.issue_edit_title
      store.update_issue(id, severity: Gori::Store::Severity::Low).should be_true
      runner.press(Termisu::Input::Key::Enter)
      store.get_issue(id).not_nil!.severity.should eq(Gori::Store::Severity::Low)
      runner.toast.should eq("issue unchanged")
    end
  end

  # Set CVSS on an issue with no vector opens on the least-severe placeholder. ↵ on it used to
  # score the issue 0.0 and derive Info, so a Critical finding became Info on one key.
  it "refuses Set CVSS on an untouched calculator and names a severity the vector moves" do
    TuiContract.with_session("runner-issue-cvss") do |session|
      store = session.store
      id = store.insert_issue("SQL injection", Gori::Store::Severity::Critical, "localhost", nil)
      runner = RunnerSpecShell.new(session, RunnerSpecTerminal.allocate)
      runner.focus_tab(:issues)
      runner.issues.view.open_detail_id(id, store).should be_true
      runner.issue_set_cvss
      calc = runner.@active_overlay.as(Gori::Tui::CvssCalculatorOverlay)

      runner.press(Termisu::Input::Key::Enter)
      runner.@active_overlay.should be(calc) # still up
      runner.toast.should eq(Gori::Tui::CvssCalculatorOverlay::UNTOUCHED_REFUSAL)
      issue = store.get_issue(id).not_nil!
      issue.severity.should eq(Gori::Store::Severity::Critical)
      issue.cvss.should be_nil

      # The refusal landed on the first metric; walk to C and pick High: 7.5, High.
      calc.sel.should eq(Gori::Tui::CvssCalculatorOverlay::ROW_FIRST_M)
      5.times { runner.press(Termisu::Input::Key::Down) }
      runner.type("3")
      runner.press(Termisu::Input::Key::Enter)
      issue = store.get_issue(id).not_nil!
      issue.cvss.should eq("CVSS:3.1/AV:N/AC:L/PR:N/UI:N/S:U/C:H/I:N/A:N")
      issue.severity.should eq(Gori::Store::Severity::High)
      runner.toast.should eq("severity critical → high")
    end
  end

  it "words the Set CVSS toast for a batch and for a severity that did not move" do
    Gori::Tui::Runner.cvss_applied_toast(false, 1, [Gori::Store::Severity::High], Gori::Store::Severity::High).should be_nil
    Gori::Tui::Runner.cvss_applied_toast(false, 1, [Gori::Store::Severity::Critical], Gori::Store::Severity::Info)
      .should eq("severity critical → info")
    Gori::Tui::Runner.cvss_applied_toast(false, 3, [Gori::Store::Severity::Critical, Gori::Store::Severity::Critical, Gori::Store::Severity::Info], Gori::Store::Severity::Info)
      .should eq("cvss set · 3 issues · severity critical → info on 2")
    Gori::Tui::Runner.cvss_applied_toast(false, 3, [Gori::Store::Severity::Critical, Gori::Store::Severity::High, Gori::Store::Severity::Low], Gori::Store::Severity::Low)
      .should eq("cvss set · 3 issues · severity → low on 2")
    Gori::Tui::Runner.cvss_applied_toast(false, 2, [Gori::Store::Severity::Low, Gori::Store::Severity::Low], Gori::Store::Severity::Low)
      .should eq("cvss set · 2 issues")
    Gori::Tui::Runner.cvss_applied_toast(true, 2, [] of Gori::Store::Severity, nil)
      .should eq("cvss cleared · 2 issues")
  end
end

describe "Gori::Tui::Runner.poll_timeout_ms" do
  # A job's results reach the screen only on a tick, and a tick with no input waits out this
  # poll: at the 50 ms idle wait a TUI Fuzzer drained ~2.3k results/s against an origin the CLI
  # swept at ~48k.
  it "wakes at least every 5 ms while a job's events are arriving" do
    Gori::Tui::Runner.poll_timeout_ms(true).should be <= 5
  end

  it "keeps the 50 ms idle wait when no job event arrived" do
    Gori::Tui::Runner.poll_timeout_ms(false).should eq 50
  end
end

# Pinning writes the global tab list immediately. Keep both the saved layout
# and the process-wide preferences local to this example.
private def with_picker_tabs(count : Int32, &)
  previous = {Gori::Settings.tab_slots?, Gori::Settings.tab_prefs}
  # This group runs outside Runner's around_each. Constructing the shell
  # installs a live registry even when the next card expects literal keys.
  registry = Gori::Tui::TrafficEmptyState.registry
  suppressed = Gori::Tui::TrafficEmptyState.suppressed?
  home = ENV["GORI_HOME"]?
  dir = File.tempname("gori-picker-tabs")
  Dir.mkdir_p(dir)
  begin
    ENV["GORI_HOME"] = dir
    Gori::Settings.tab_slots = true
    pinned = [:project, :history].first(count)
    Gori::Settings.tab_prefs = Gori::Tui::Chrome::TABS.map { |(sym, _)| {sym.to_s, pinned.includes?(sym)} }
    TuiContract.with_session("pin-tabs") do |session|
      yield RunnerSpecShell.new(session, RunnerSpecTerminal.allocate)
    end
  ensure
    home ? (ENV["GORI_HOME"] = home) : ENV.delete("GORI_HOME")
    Gori::Settings.tab_slots, Gori::Settings.tab_prefs = previous
    Gori::Tui::TrafficEmptyState.registry = registry
    Gori::Tui::TrafficEmptyState.suppressed = suppressed
    FileUtils.rm_rf(dir)
  end
end

describe Gori::Tui::Runner, "pinning tabs from Go to tab" do
  it "keeps the query, writes the same layout as Settings, and still opens on Enter" do
    with_picker_tabs(2) do |runner|
      runner.focus_tab(:project)
      runner.open_tab_goto
      runner.type("activity")
      picker = runner.@active_overlay.as(Gori::Tui::TabGotoPicker)
      picker.footer_text.should contain("Pin")
      runner.feed(TuiContract.ctrl('s'))
      runner.active_tab.should eq(:project)
      runner.overlay.should eq(:tab_goto)
      picker.query.should eq("activity")
      picker.selected_sym.should eq(:activity)
      picker.footer_text.should contain("Unpin")
      Gori::Tui::TabsOverlay.new(false).to_prefs[2].should eq({"activity", true})
      saved = JSON.parse(File.read(Gori::Settings.path))["tabs"].as_a
      saved[2]["id"].as_s.should eq("activity")
      saved[2]["visible"].as_bool.should be_true
      runner.press(Termisu::Input::Key::Enter)
      runner.active_tab.should eq(:activity)
      runner.open_tab_goto
      runner.feed(TuiContract.ctrl('s'))
      runner.active_tab.should eq(:activity)
      runner.press(Termisu::Input::Key::Escape)
      Gori::Tui::Chrome.visible_tabs(Gori::Settings.tab_prefs).map(&.first).should_not contain(:activity)
    end
  end

  it "protects the last tab and distinguishes a temporary active tab from an unnumbered pin" do
    with_picker_tabs(1) do |runner|
      runner.focus_tab(:project)
      runner.open_tab_goto
      runner.feed(TuiContract.ctrl('s'))
      runner.@active_overlay.not_nil!.footer_text.should contain("Keep one")
      runner.press(Termisu::Input::Key::Escape)
      Gori::Settings.tab_prefs = [] of {String, Bool}
      runner.focus_tab(:activity)
      runner.open_tab_goto
      runner.feed(TuiContract.ctrl('s'))
      runner.@active_overlay.not_nil!.footer_text.should contain("unpin one")
      Gori::Settings.tab_prefs.should be_empty
      Gori::Settings.tab_slots = false
      runner.feed(TuiContract.ctrl('s'))
      runner.@active_overlay.not_nil!.footer_text.should contain("Unpin")
      Gori::Tui::TabsOverlay.new(false).to_prefs[9].should eq({"activity", true})
      runner.feed(TuiContract.ctrl('s'))
      Gori::Tui::Chrome.visible_tabs(Gori::Settings.tab_prefs).size.should eq(9)
    end
  end
end
