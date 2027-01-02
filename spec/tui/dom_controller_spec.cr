require "../spec_helper"
require "../support/tui_contract"

private def with_dom(&)
  TuiContract.with_session("domtab") do |session|
    host = TuiContract::Host.new(session)
    host.tab = :dom
    yield Gori::Tui::DomController.new(host), session, host
  end
end

private def write(name : String, source : String = "", value : String = "v") : Gori::Dom::Entry
  Gori::Dom::Entry.new(Gori::Dom::Kind::Sink, "https://a.test/p", "https://a.test/p?q=1", name, source,
    "https://a.test/a.js:1:#{name.size}", value, value.size.to_i64, "at f (https://a.test/a.js:1:2)", "", "", 1_i64)
end

private def frame(ctl : Gori::Tui::DomController, w = 100, h = 30) : String
  backend = MemoryBackend.new(w, h)
  ctl.render_body(Gori::Tui::Screen.new(backend), Gori::Tui::Rect.new(0, 0, w, h), :body)
  (0...h).map { |y| backend.row(y) }.join('\n')
end

describe Gori::Tui::DomController do
  it "reuses unchanged lists on entry and sub-tab switches and refreshes inactive tabs" do
    with_dom do |ctl, session, _|
      session.store.record_dom_events("a.test", [write("innerHTML", "hash")])
      ctl.on_enter
      rows = ctl.view.rows
      ctl.on_enter
      ctl.view.rows.should be(rows)
      ctl.jump_subtab(1)
      ctl.jump_subtab(0)
      ctl.view.rows.should be(rows)
      ctl.jump_subtab(1)
      session.store.record_dom_events("a.test", [write("innerHTML", "hash", "updated")])
      ctl.jump_subtab(0)
      ctl.view.selected.try(&.value).should eq("updated")
    end
  end

  it "lists the writes that came from outside the page, and the rest on demand" do
    with_dom do |ctl, session, _|
      session.store.record_dom_events("a.test", [write("innerHTML", "hash:name"), write("outerHTML")])
      ctl.on_enter
      ctl.view.rows.map(&.name).should eq(["innerHTML"])
      ctl.dom_show_all
      ctl.view.rows.map(&.name).should eq(["outerHTML", "innerHTML"])
      ctl.view.selected.try(&.name).should eq("innerHTML") # the cursor stays on its row
      ctl.menu_state("dom.show-all").should eq(Gori::Tui::SpaceMenu.on_off(true))
    end
  end

  it "keeps the selected row when newer ones push it out of the list" do
    with_dom do |ctl, session, _|
      limit = Gori::Tui::DomView::LIMIT
      session.store.record_dom_events("a.test", [write("oldest", "hash")])
      ctl.on_enter
      (limit + 1).times.each_slice(100) do |slice|
        session.store.record_dom_events("a.test", slice.map { |i| write("s#{"x" * (i + 10)}", "hash") })
      end
      ctl.on_enter
      ctl.view.rows.size.should eq(limit + 1)
      ctl.view.selected.try(&.name).should eq("oldest")
      frame(ctl).should contain("newest #{limit} of #{limit + 2}")
      ctl.dom_delete
      session.store.dom_event_count(Gori::Dom::Kind::Sink).should eq(limit + 1)
      ctl.view.rows.none?(&.name.==("oldest")).should be_true
    end
  end

  it "reads the rows again only when they moved, and finds a page captured after its report" do
    with_dom do |ctl, session, _|
      session.store.record_dom_events("a.test", [write("innerHTML", "hash:name")])
      ctl.on_enter
      rows = ctl.view.rows
      ctl.view.flows.should eq({nil, nil})
      flow = session.store.insert_flow(Gori::Store::CapturedRequest.new(created_at: 1_i64, scheme: "https", host: "a.test",
        port: 443, method: "GET", target: "/p?q=1", http_version: "HTTP/1.1", head: "GET /p?q=1 HTTP/1.1\r\n\r\n".to_slice,
        source: Gori::FlowSource::Kind::Proxy))
      ctl.on_external_change
      ctl.view.rows.should be(rows)
      ctl.view.flows[0].should eq(flow)
      frame(ctl).should contain("page     https://a.test/p?q=1  ##{flow}")
      session.store.record_dom_events("a.test", [write("innerHTML", "hash:name", "again")])
      ctl.on_external_change
      ctl.view.rows.map(&.hits).should eq([2])
      frame(ctl).should contain("again")
    end
  end

  it "reads the rows again after a read that failed, though the table did not move" do
    with_dom do |ctl, session, _|
      session.store.record_dom_events("a.test", [write("innerHTML", "hash:name"), write("outerHTML")])
      ctl.on_enter
      session.store.@db.exec("ALTER TABLE dom_events RENAME TO away")
      ctl.dom_show_all
      session.store.@db.exec("ALTER TABLE away RENAME TO dom_events")
      ctl.view.rows.size.should eq(1)
      ctl.on_external_change
      ctl.view.rows.size.should eq(2)
    end
  end

  it "keeps its columns inside a narrow list" do
    {Gori::Dom::Kind::Sink, Gori::Dom::Kind::Listener}.each do |kind|
      (21..140).each do |w|
        shown = Gori::Tui::DomView::Columns.for(kind, w).to_a.reject(&.zero?)
        (2 + shown.sum + shown.size - 1).should be <= w
      end
    end
  end

  it "stops typing in the filter when the detail or the other sub-tab is clicked" do
    with_dom do |ctl, session, _|
      session.store.record_dom_events("a.test", [write("innerHTML", "hash:name")])
      ctl.on_enter
      ctl.dom_filter
      ctl.handle_click(Gori::Tui::Rect.new(0, 0, 100, 30), 20, 25)
      ctl.view.detail_focused?.should be_true
      ctl.list_filter_editing?.should be_false
      ctl.dom_filter
      ctl.jump_subtab(1)
      ctl.jump_subtab(0)
      ctl.list_filter_editing?.should be_false
    end
  end

  it "says how many writes it left out when none came from outside the page" do
    with_dom do |ctl, session, _|
      session.store.record_dom_events("a.test", [write("outerHTML")])
      ctl.on_enter
      frame(ctl).should contain("1 write matched nothing the page received")
    end
  end

  it "keeps the hooks off without a scope include rule, and says so" do
    with_dom do |ctl, session, host|
      ctl.dom_hooks
      session.dom.on?.should be_false
      host.statuses.last.should contain("add a scope include rule")
      session.scope.add("include", "host", "a.test")
      ctl.dom_hooks
      session.dom.active?.should be_true
      frame(ctl).should contain("HOOKS ON · 1 include rule")
      ctl.dom_hooks
      session.dom.on?.should be_false
    end
  end

  it "walks list, detail and strip with Enter and Escape" do
    with_dom do |ctl, session, host|
      session.store.record_dom_events("a.test", [write("innerHTML", "hash:name", "one\ntwo")])
      ctl.on_enter
      frame(ctl).should contain("value    one")
      ctl.handle_body_key(TuiContract.key(Termisu::Input::Key::Enter)).should be_true
      ctl.command_section.should eq(:detail)
      ctl.selection_text.should eq("from     hash:name")
      ctl.handle_body_key(TuiContract.key(Termisu::Input::Key::Escape)).should be_true
      ctl.command_section.should eq(:common)
      ctl.view.copy_text.should eq({"one\ntwo", "value"})
      ctl.handle_body_key(TuiContract.key(Termisu::Input::Key::Escape))
      host.focus_requests.last.should eq(:subtabs)
    end
  end

  it "shows the open detail alone in a short body" do
    with_dom do |ctl, session, _|
      session.store.record_dom_events("a.test", [write("innerHTML", "hash:name")])
      ctl.on_enter
      frame(ctl, 80, 12).should_not contain("from     hash:name")
      ctl.focus_last
      frame(ctl, 80, 12).should contain("from     hash:name")
    end
  end

  it "filters as it is typed and drafts an issue from the selected row" do
    with_dom do |ctl, session, _|
      session.store.record_dom_events("a.test", [write("innerHTML", "hash:name", "<b>%d</b>"), write("script.src", "query:u")])
      ctl.on_enter
      ctl.dom_filter
      "inner".each_char { |c| ctl.handle_list_filter_key(TuiContract.plain(c)) }
      ctl.view.rows.map(&.name).should eq(["innerHTML"])
      draft = ctl.issue_draft || fail("no draft")
      draft.title.should eq("DOM: hash:name reaches innerHTML on /p")
      draft.notes.should contain("<b>%d</b>")
      ctl.dom_delete
      session.store.dom_event_count(Gori::Dom::Kind::Sink).should eq(1)
    end
  end
end
