require "../spec_helper"
require "../support/tui_contract"
require "../support/memory_backend"

include Gori::Tui

# One Authorize result opened over the tab, and what the selected identity's result can be
# handed to: the Repeater, the Fuzzer, the Comparer and an issue.

private class AuthorizeDetailTerminal < Termisu
  def size : {Int32, Int32}
    {100, 40}
  end

  def title=(title : String) : Nil
  end
end

private class AuthorizeDetailShell < Gori::Tui::Runner
  def authorize : Gori::Tui::AuthorizeController
    authorize_controller
  end

  def repeater : Gori::Tui::RepeaterController
    repeater_controller
  end

  def fuzzer : Gori::Tui::FuzzerController
    fuzzer_controller
  end

  def comparer : Gori::Tui::ComparerController
    comparer_controller
  end

  def press(key : Termisu::Input::Key, *, shift : Bool = false) : Nil
    mods = shift ? Termisu::Input::Modifier::Shift : Termisu::Input::Modifier::None
    handle_key(Termisu::Event::Key.new(key, mods))
  end

  def type(text : String) : Nil
    text.each_char { |char| handle_key(TuiContract.plain(char)) }
  end

  def form : Gori::Tui::IssueForm?
    active_overlay.as?(Gori::Tui::IssueForm)
  end

  # The tab's body as the rows it drew.
  def screen(w : Int32 = 80, h : Int32 = 22) : Array(String)
    backend = MemoryBackend.new(w, h)
    authorize.render_body(Screen.new(backend), Rect.new(0, 0, w, h), :body)
    (0...h).map { |y| backend.row(y) }
  end
end

private ESC   = Termisu::Input::Key::Escape
private ENTER = Termisu::Input::Key::Enter
private TAB   = Termisu::Input::Key::Tab
private UP    = Termisu::Input::Key::Up
private DOWN  = Termisu::Input::Key::Down
private LEFT  = Termisu::Input::Key::Left
private RIGHT = Termisu::Input::Key::Right

private def capture(store : Gori::Store, path : String) : Int64
  store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: 1_i64, scheme: "http", host: "app.test", port: 80,
    method: "GET", target: path, http_version: "HTTP/1.1",
    head: "GET #{path} HTTP/1.1\r\nHost: app.test\r\nCookie: s=alice\r\n\r\n".to_slice, body: nil,
    source: Gori::FlowSource::Kind::Proxy))
end

private def result(name : String, status : Int32, body : String, verdict : Gori::Authorize::Verdict,
                   *, path : String = "/admin", error : String? = nil, answered : Bool = error.nil?,
                   object : String? = nil,
                   exchange : Gori::Authorize::Trial::Exchange? = nil) : Gori::Authorize::Trial
  request = "GET #{path} HTTP/1.1\r\nHost: app.test\r\nCookie: s=#{name}\r\n\r\n".to_slice
  head = answered ? "HTTP/1.1 #{status} OK\r\nContent-Type: application/json\r\nContent-Length: #{body.bytesize}\r\n\r\n".to_slice : nil
  meta = Gori::Repeater::ExchangeMeta.of(error ? nil : status, error ? nil : body.bytesize.to_i64, 1_500_i64, error)
  summary = Gori::Authorize::ResponseSummary.new(error ? nil : status, body.bytesize.to_i64, 0_u64, error: error)
  Gori::Authorize::Trial.new(name, verdict.baseline?, meta, verdict, verdict.baseline? ? nil : "Δ size same",
    summary, request, head, error ? nil : body.to_slice, object, exchange: exchange)
end

# Two owners' objects, each asked for by both: what an object id test leaves.
private def object_trials : Array(Gori::Authorize::Trial)
  [
    result("alice", 200, "a1", Gori::Authorize::Verdict::Baseline, path: "/orders/1", object: "1"),
    result("bob", 403, "no", Gori::Authorize::Verdict::Different, path: "/orders/1", object: "1"),
    result("bob", 200, "b2", Gori::Authorize::Verdict::Baseline, path: "/orders/2", object: "2"),
    result("alice", 200, "b2", Gori::Authorize::Verdict::Same, path: "/orders/2", object: "2"),
  ]
end

private def json(user : String, rows : Int32) : String
  "{\n" + (1..rows).join { |i| %(  "row#{i}": "#{user}",\n) } + "}"
end

private def trials : Array(Gori::Authorize::Trial)
  [
    result("alice", 200, json("alice", 30), Gori::Authorize::Verdict::Baseline),
    result("bob", 200, json("bob", 30), Gori::Authorize::Verdict::Same),
    result("anon", 403, "{}", Gori::Authorize::Verdict::Different),
  ]
end

# An Authorize tab holding one finished request, `bob` allowed and `anon` refused.
private def with_result(name : String, given : Array(Gori::Authorize::Trial) = trials, path : String = "/admin", &)
  TuiContract.with_session(name) do |session|
    runner = AuthorizeDetailShell.new(session, AuthorizeDetailTerminal.allocate)
    id = capture(session.store, path)
    runner.authorize.seed_flows_report([id])
    runner.focus_tab(:authorize)
    entry = runner.authorize.view.entries.first
    runner.authorize.view.apply_result(entry.id, Gori::Authorize::Target.new(id, "GET", "http://app.test/admin", given))
    yield runner, session, runner.authorize.view
  end
end

private def identity(view : AuthorizeView) : String
  view.selected_trial.not_nil!.identity
end

describe "an opened Authorize result" do
  it "opens on the selected identity's response, under every identity's row" do
    with_result("authz-open") do |runner, _, view|
      runner.press(TAB)
      runner.press(ENTER)
      view.detail_open?.should be_true
      rows = runner.screen
      rows[1].should contain("alice")
      rows[2].should contain("▎ bob")
      rows[2].should contain("⚠ same")
      rows[4].should contain("‹ AUTHORIZE · GET app.test/admin")
      rows[5].should contain("REQUEST   RESPONSE")
      rows[7].should contain("1 HTTP/1.1 200 OK")
      rows.last.should contain("200 · HTTP/1.1 · res ")
      rows.last.should contain("· 1.5ms · application/json")
      runner.authorize.body_badge.should eq(:detail)
    end
  end

  it "says why there is nothing to open before a run" do
    TuiContract.with_session("authz-open-empty") do |session|
      runner = AuthorizeDetailShell.new(session, AuthorizeDetailTerminal.allocate)
      runner.authorize.seed_flows_report([capture(session.store, "/admin")])
      runner.focus_tab(:authorize)
      runner.press(ENTER)
      runner.authorize.view.detail_open?.should be_false
      runner.@toast.to_s.should contain("no result to open yet")
    end
  end

  # The reason to open one: the same line of each identity's answer, one keypress apart.
  it "keeps the pane and the line while Tab walks the identities" do
    with_result("authz-tab") do |runner, _, view|
      runner.press(ENTER)
      runner.screen
      20.times { runner.press(DOWN) }
      runner.screen
      view.detail.read.line(view.detail.read.cursor.cy).should contain("alice")
      at = view.detail.read.place

      runner.press(TAB)
      runner.screen.join('\n').should contain(%("row10": "bob"))
      identity(view).should eq("bob")
      view.detail.read.place.should eq(at)

      # `anon` answered with a few lines; the place comes back with a text that has it.
      runner.press(TAB)
      runner.screen
      identity(view).should eq("anon")
      view.detail.read.place.should_not eq(at)
      runner.press(TAB)
      runner.screen
      identity(view).should eq("alice")
      view.detail.read.place.should eq(at)

      runner.press(LEFT)
      runner.press(TAB)
      runner.screen.join('\n').should contain("Cookie: s=bob")
    end
  end

  it "goes back to the list on Esc, q, ↑ off the top and ← off the first pane" do
    with_result("authz-close") do |runner, _, view|
      runner.press(TAB)
      [[ESC], [UP], [LEFT, LEFT]].each do |keys|
        runner.press(ENTER)
        runner.screen
        view.detail_open?.should be_true
        keys.each { |key| runner.press(key) }
        view.detail_open?.should be_false
        runner.active_tab.should eq(:authorize)
        runner.focus.should eq(:body)
        identity(view).should eq("bob")
      end
      runner.press(ENTER)
      runner.type("q")
      view.detail_open?.should be_false
      runner.active_tab.should eq(:authorize)
    end
  end

  it "selects with ⇧arrows and copies the whole message with nothing selected" do
    with_result("authz-copy") do |runner, _, view|
      runner.press(ENTER)
      runner.screen
      runner.press(DOWN, shift: true)
      runner.read_selection_active?.should be_true
      runner.authorize.selection_text.should contain("HTTP/1.1 200 OK")
      runner.press(TAB)
      runner.screen
      runner.read_selection_active?.should be_false # it belonged to the other answer
      view.detail.pane_text(view.selected_trial.not_nil!).should end_with(json("bob", 30))
    end
  end

  it "takes a click on an identity, a chip and the way back" do
    with_result("authz-click") do |runner, _, view|
      runner.press(ENTER)
      rect = Rect.new(0, 0, 80, 22)
      back = runner.screen
      click = ->(row : Int32, text : String) do
        x = back[row].index!(text)
        runner.authorize.handle_click(rect, x, row)
        back = runner.screen
      end
      click.call(3, "anon")
      identity(view).should eq("anon")
      click.call(5, "REQUEST")
      view.detail.pane.should eq(:request)
      back.join('\n').should contain("Cookie: s=anon")
      click.call(4, "AUTHORIZE")
      view.detail_open?.should be_false
    end
  end

  it "names the identity in the crumb when there is no room for the table" do
    with_result("authz-short") do |runner, _, view|
      runner.press(TAB)
      runner.press(ENTER)
      rows = runner.screen(80, 12)
      rows[0].should contain("‹ AUTHORIZE · bob · GET app.test/admin")
      rows[1].should contain("REQUEST   RESPONSE")
      view.detail_open?.should be_true
    end
  end

  it "names the object id with the identity there too" do
    with_result("authz-short-id", object_trials) do |runner, _, _|
      3.times { runner.press(TAB) }
      runner.press(ENTER)
      runner.screen(80, 12)[0].should contain("‹ AUTHORIZE · alice · id 2 · GET app.test/admin")
    end
  end

  # An object id result lands on what it found, but not under a reader who opened another row.
  it "keeps an open object id row through a re-run" do
    TuiContract.with_session("authz-rerun") do |session|
      runner = AuthorizeDetailShell.new(session, AuthorizeDetailTerminal.allocate)
      id = capture(session.store, "/orders/1")
      detail = session.store.get_flow(id).not_nil!
      view = runner.authorize.view
      test = Gori::Authorize::ObjectIds::Test.new(Gori::Authorize::ObjectIds.positions(detail.row.target).last,
        [{"alice", "1"}, {"bob", "2"}])
      entry = view.add(detail, test)
      runner.focus_tab(:authorize)
      at = -> { view.selected_trial.not_nil!.try { |t| {t.identity, t.object} } }
      run = ->(given : Array(Gori::Authorize::Trial)) do
        view.apply_result(entry, Gori::Authorize::Target.new(id, "GET", "http://app.test/orders/1", given,
          object_position: "path 2"))
      end

      run.call(object_trials)
      at.call.should eq({"alice", "2"}) # what it found
      runner.press(TAB)
      runner.press(TAB)
      at.call.should eq({"bob", "1"})
      runner.press(ENTER)
      run.call(object_trials)
      view.detail_open?.should be_true
      at.call.should eq({"bob", "1"})
      run.call(object_trials.rotate(2)) # the same row, in another place
      at.call.should eq({"bob", "1"})
      run.call(object_trials.reject { |t| t.identity == "bob" && t.object == "1" })
      at.call.should eq({"alice", "2"})
    end
  end

  it "says why the send failed when a response head came back too, and when a body was cut" do
    cut = Gori::Authorize::Trial::Exchange.new(Time.utc, incomplete: true)
    given = [
      result("alice", 200, "ok", Gori::Authorize::Verdict::Baseline),
      result("bob", 200, "", Gori::Authorize::Verdict::Error, error: "ambiguous framing", answered: true),
      result("carol", 200, "hal", Gori::Authorize::Verdict::Review, exchange: cut),
    ]
    with_result("authz-error-head", given) do |runner, _, _|
      runner.press(TAB)
      runner.press(ENTER)
      runner.screen[5].should contain("RESPONSE   ambiguous framing")
      runner.press(TAB)
      runner.screen[5].should contain("incomplete: this is not the whole body")
    end
  end

  # The press that switches identity draws another text under the pointer.
  it "selects by dragging only from a press in the text" do
    with_result("authz-drag") do |runner, _, view|
      runner.press(ENTER)
      runner.screen
      rect = Rect.new(0, 0, 80, 22)
      runner.authorize.handle_click(rect, 6, 2)
      identity(view).should eq("bob")
      runner.screen
      runner.authorize.supports_drag?.should be_false
      runner.authorize.handle_drag(rect, 7, 2)
      runner.authorize.selection_active?.should be_false

      runner.authorize.handle_click(rect, 10, 9)
      runner.authorize.supports_drag?.should be_true
      runner.authorize.handle_drag(rect, 14, 10)
      runner.authorize.selection_active?.should be_true
    end
  end

  it "finds text in the message with Ctrl-F" do
    with_result("authz-find") do |runner, _, view|
      runner.press(ENTER)
      runner.screen
      runner.authorize.goto_symbol.should eq(:authorize_detail)
      view.detail.read.search_hits("row7").size.should eq(1)
      runner.press(ESC)
      runner.authorize.goto_symbol.should be_nil
    end
  end

  it "stays on its request while passive replay adds rows, and closes when its result goes" do
    with_result("authz-stays") do |runner, session, view|
      runner.press(ENTER)
      view.add(session.store.get_flow(capture(session.store, "/other")).not_nil!)
      view.detail_open?.should be_true
      view.selected_entry.not_nil!.host_path.should contain("/admin")

      view.apply_error(view.selected_entry.not_nil!.id, "boom")
      view.detail_open?.should be_false
      runner.screen
      # …and does not come back by itself with the next result.
      view.apply_result(view.selected_entry.not_nil!.id,
        Gori::Authorize::Target.new(1_i64, "GET", "http://app.test/admin", trials))
      view.detail_open?.should be_false
    end
  end

  it "lands on the list when a request is sent here by hand" do
    with_result("authz-seed") do |runner, session, view|
      runner.press(ENTER)
      runner.authorize.seed_flows_report([capture(session.store, "/other")])
      view.detail_open?.should be_false
      view.selected_entry.not_nil!.host_path.should contain("/other")
    end
  end

  it "says that an identity was not sent, or why nothing came back" do
    given = [
      result("alice", 200, "ok", Gori::Authorize::Verdict::Baseline),
      result("down", 0, "", Gori::Authorize::Verdict::Error, error: "connection refused"),
      result("twin", 0, "", Gori::Authorize::Verdict::NoEffect, error: ""),
    ]
    with_result("authz-none", given) do |runner, _, _|
      runner.press(TAB)
      runner.press(ENTER)
      runner.screen.join('\n').should contain("(no response: connection refused)")
      runner.press(TAB)
      runner.screen.join('\n').should contain("(not sent: this identity leaves the request as it is)")
    end
  end
end

describe "handing an Authorize result on" do
  it "opens the identity's own request in the Repeater, as it was sent" do
    with_result("authz-repeater") do |runner, _, _|
      runner.press(TAB)
      runner.authorize_result_selected?.should be_true
      runner.authorize_to_repeater
      runner.active_tab.should eq(:repeater)
      view = runner.repeater.current_view.not_nil!
      view.name.should eq("bob")
      view.request_text.should contain("Cookie: s=bob")
      view.target.should eq("http://app.test")
    end
  end

  # A `$NAME` or a `§` in it came with the capture: nothing the operator typed. The tab says so
  # after a restart too.
  it "seeds the Repeater and the Fuzzer with captured bytes, not with a draft" do
    path = "/a?q=$filter&m=§x§"
    given = [
      result("alice", 200, "ok", Gori::Authorize::Verdict::Baseline, path: path),
      result("bob", 200, "ok", Gori::Authorize::Verdict::Same, path: path),
    ]
    syntax, vars = Gori::Settings.env_syntax, Gori::Settings.env_vars
    Gori::Settings.env_syntax = Gori::Env::Syntax::Bare
    Gori::Settings.env_vars = [{"filter", "REPLACED"}]
    begin
      with_result("authz-evidence", given, path) do |runner, session, view|
        runner.press(TAB)
        sent = String.new(view.selected_trial.not_nil!.request)
        runner.authorize_to_repeater
        tab = runner.repeater.current_view.not_nil!
        tab.evidence?.should be_true
        String.new(tab.request_bytes).should eq(sent)

        runner.focus_tab(:authorize)
        runner.authorize_to_fuzzer
        runner.active_tab.should eq(:fuzzer)
        runner.@toast.to_s.should eq("fuzzer ← authorize: bob")
        fuzz = runner.fuzzer.current_view.not_nil!
        fuzz.@evidence.should be_true
        template = Gori::Fuzz::Template.parse(fuzz.template_text)
        template.positions.should be_empty
        String.new(template.render([] of String)).should eq(sent)

        again = AuthorizeDetailShell.new(session, AuthorizeDetailTerminal.allocate)
        again.repeater.current_view.not_nil!.evidence?.should be_true
        String.new(again.repeater.current_view.not_nil!.request_bytes).should eq(sent)
        again.fuzzer.current_view.not_nil!.@evidence.should be_true
      end
    ensure
      Gori::Settings.env_syntax = syntax
      Gori::Settings.env_vars = vars
    end
  end

  it "says when the active session slot would replace the identity's headers" do
    with_result("authz-slot") do |runner, session, _|
      session.slots.add(Gori::SessionSlot.new("alice", set_headers: [{"Cookie", "s=alice"}])).should be_true
      session.slots.activate("alice")
      runner.press(TAB)
      runner.authorize_to_repeater
      runner.@toast.to_s.should contain("slot alice is active")
    end
  end

  it "fills both Comparer sides: the baseline and the selected identity" do
    with_result("authz-comparer") do |runner, _, _|
      runner.authorize.menu_state("authorize.comparer").should be_nil
      runner.authorize_to_comparer
      runner.active_tab.should eq(:authorize) # the baseline has nothing to be compared with
      runner.press(TAB)
      runner.authorize.menu_state("authorize.comparer").should eq("A baseline · B bob")
      runner.authorize_to_comparer
      runner.active_tab.should eq(:comparer)
      pair = runner.authorize.comparer_pair.not_nil!
      pair.map(&.label).should eq({"alice", "bob"})
      pair[1].source.should eq("authorize")
      pair[1].target.should eq("http://app.test/admin")
    end
  end

  # Results are the tab's until an issue needs them: then the two exchanges it is about, and
  # nothing else, become History flows it is linked to.
  it "records the two exchanges only when the issue is filed" do
    with_result("authz-issue") do |runner, session, _|
      store = session.store
      flows = -> { store.recent_flows(100).size }
      before = flows.call
      runner.press(TAB)
      runner.authorize_issue
      form = runner.form.not_nil!
      form.issue_title.should eq("Access control: bob gets the same answer on GET /admin")
      form.host.should eq("app.test")
      form.notes.should contain("- bob: 200 · ")
      flows.call.should eq(before)
      runner.press(ESC)
      flows.call.should eq(before)

      runner.authorize_issue
      runner.press(ENTER)
      flows.call.should eq(before + 2)
      issue = store.issues.first
      links = Gori::Links.owner_links(store, Gori::Store::LinkOwnerKind::Issue, issue.id)
      rows = links.map { |link| store.flow_row(link.ref_id).not_nil! }
      rows.map(&.source_ref).should eq(["bob", "alice"])
      rows.all? { |row| row.source.try(&.authorize?) }.should be_true
      Gori::Links.resolve_all(store, links).map(&.label).should eq(["bob · GET app.test/admin", "alice · GET app.test/admin"])
      detail = store.get_flow(links.first.ref_id).not_nil!
      String.new(detail.request_head).should contain("Cookie: s=bob")
      String.new(detail.response_body.not_nil!).should eq(json("bob", 30))
    end
  end

  it "titles an object id issue with the object that was asked for" do
    with_result("authz-issue-id", object_trials) do |runner, _, _|
      3.times { runner.press(TAB) }
      runner.authorize_issue
      form = runner.form.not_nil!
      form.issue_title.should eq("Access control: alice gets the same answer on GET /orders/2")
      form.notes.should contain("- alice, id 2: 200 · ")
    end
  end

  it "has nothing to file or compare for an identity that was not sent" do
    refused = Gori::Authorize::Trial::Exchange.new(Time.utc, refused: true)
    given = [
      result("alice", 200, "ok", Gori::Authorize::Verdict::Baseline),
      result("twin", 0, "", Gori::Authorize::Verdict::NoEffect, error: ""),
      result("held", 0, "", Gori::Authorize::Verdict::Error, error: "blocked by Sandbox", exchange: refused),
    ]
    with_result("authz-unsent", given) do |runner, _, _|
      ["twin", "held"].each do |name|
        runner.press(TAB)
        runner.authorize_issue
        runner.form.should be_nil
        runner.@toast.to_s.should start_with("#{name} was not sent")
        runner.authorize_to_comparer
        runner.active_tab.should eq(:authorize)
        runner.@toast.to_s.should start_with("#{name} was not sent")
      end
      runner.press(TAB)
      runner.authorize_issue
      runner.form.not_nil!.notes.should contain("- held: not sent")
    end
  end

  it "says that the exchanges are kept when only the issue could not be written" do
    with_result("authz-issue-busy") do |runner, session, _|
      runner.press(TAB)
      runner.authorize_issue
      runner.form.not_nil!.record_evidence.should be_true
      session.store.close
      runner.press(ENTER)
      runner.form.should_not be_nil
      runner.@toast.to_s.should contain("its exchanges are in History")
    end
  end

  it "writes no second copy when filing is retried" do
    form = IssueForm.new("x")
    calls = 0
    form.on_evidence = -> { calls += 1; calls == 1 ? [] of Int64 : [7_i64, 8_i64] }
    form.record_evidence.should be_false
    form.flow_id.should be_nil
    form.record_evidence.should be_true
    form.record_evidence.should be_true
    calls.should eq(2)
    form.flow_id.should eq(7)
    form.extra_flow_ids.should eq([8_i64])
  end
end
