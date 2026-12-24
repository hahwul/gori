require "../../support/tui_contract"
require "../../support/tui_probes"
require "../../support/history_search"

include Gori::Tui

describe Gori::Tui::HistoryController do
  it "names the loaded subset in a capped mark toast and delete confirmation" do
    TuiContract.with_session("history-mark-cap") do |session|
      1001.times do |i|
        session.store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: i.to_i64, scheme: "http", host: "bulk.test", port: 80,
          method: "GET", target: "/#{i}", http_version: "HTTP/1.1",
          head: "GET /#{i} HTTP/1.1\r\nHost: bulk.test\r\n\r\n".to_slice, body: nil,
          source: Gori::FlowSource::Kind::Proxy))
      end
      session.store.flush
      host = TuiContract::Host.new(session)
      ctl = HistoryController.new(host)
      "host:bulk.test".each_char { |c| ctl.view.query_insert(c) }
      ctl.view.reload(session.store)
      settle_history(ctl, session.store)
      ctl.view.row_count.should eq(1000)

      ctl.history_mark_all
      host.statuses.last.should eq("1000 marked — only the loaded rows; more may match")
      ctl.history_delete
      host.confirms.last[1].should eq("Delete 1000 flows?\nOnly the loaded rows are marked; more may match the filter.\nThis can't be undone.")
    end
  end

  # The toast, the tab and the tour all say "intercept"; the footer said "hold-mode".
  it "names the intercept key `intercept` in the list footer" do
    TuiContract.with_session("history-footer") do |session|
      ctl = HistoryController.new(TuiContract::Host.new(session))
      hint = ctl.footer_text
      hint.should contain("i:Intercept")
      hint.should_not contain("hold-mode")
    end
  end

  # With no flow in the project the footer named `↵ open` and `^R repeater`, two keys with
  # nothing to act on, and not the one action the card on screen offers.
  it "names the card's action, not list keys, while the project is empty" do
    TuiContract.with_session("history-footer-empty") do |session|
      ctl = HistoryController.new(TuiContract::Host.new(session))
      ctl.view.reload(session.store)
      settle_history(ctl, session.store)
      hint = ctl.footer_text(menu: ctl.footer_menu(awaiting_traffic: true))
      hint.should contain(":Open browser")
      hint.should_not contain(":Repeater")
    end
  end
end

describe "HistoryController unpack source map" do
  # The operator picked the script. The page picked the map's host.
  it "names another origin's host and does not reach it outside the scope" do
    server = TCPServer.new("127.0.0.1", 0)
    hits = 0
    spawn do
      while conn = server.accept?
        hits += 1
        conn.close
      end
    end
    TuiContract.with_session("history-unpack") do |session|
      session.scope.add("include", "host", "shop.test")
      id = session.store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "https", host: "shop.test", port: 443,
        method: "GET", target: "/app.js", http_version: "HTTP/1.1",
        head: "GET /app.js HTTP/1.1\r\nHost: shop.test\r\n\r\n".to_slice, body: nil,
        source: Gori::FlowSource::Kind::Proxy))
      session.store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: id, status: 200, head: "HTTP/1.1 200 OK\r\nContent-Type: application/javascript\r\n\r\n".to_slice,
        body: "//# sourceMappingURL=http://127.0.0.1:#{server.local_address.port}/a.map\n".to_slice,
        content_type: "application/javascript"))
      session.store.flush
      host = TuiContract::Host.new(session)
      ctl = HistoryController.new(host)
      ctl.view.reload(session.store)
      settle_history(ctl, session.store)

      ctl.unpack_sourcemap
      deadline = Time.instant + 20.seconds
      until ctl.drain_unpack || Time.instant > deadline
        sleep 5.milliseconds
      end
      host.statuses.last.should contain("127.0.0.1 is out of the project scope")
      hits.should eq(0)
    end
  ensure
    server.try(&.close)
  end
end

# A shell with the flow detail up, so `handle_detail_key` runs.
private class DetailUpHost < TuiContract::Host
  def overlay : Symbol
    :detail
  end
end

private def esc_key : Termisu::Event::Key
  Termisu::Event::Key.new(Termisu::Input::Key::Escape)
end

describe "HistoryController detail esc" do
  # esc steps out one level at a time: reading a response, esc is how an operator gets to the
  # strip to reach the request beside it, and it used to drop them on the list instead.
  it "goes from the text to the strip, and only the strip's esc leaves the detail" do
    TuiContract.with_session("history-detail-esc") do |session|
      id = session.store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "http", host: "h.test", port: 80,
        method: "GET", target: "/x", http_version: "HTTP/1.1",
        head: "GET /x HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice, body: nil,
        source: Gori::FlowSource::Kind::Proxy))
      session.store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: id, status: 200, head: "HTTP/1.1 200 OK\r\n\r\n".to_slice))
      session.store.flush
      ctl = HistoryController.new(DetailUpHost.new(session))
      ctl.view.reload(session.store)
      settle_history(ctl)
      ctl.view.open_detail(session.store).should be_true
      ctl.view.set_detail_focus(:body)

      ctl.handle_detail_key(esc_key).should be_true # claimed: text → strip
      ctl.view.detail_strip_focus?.should be_true
      ctl.handle_detail_key(esc_key).should be_false # the strip lets it reach `detail.close`
      ctl.footer_text.should contain("Esc:Back")
    end
  end

  # At 80x24 the strip's footer read `… ^X hex · p pretty …`: the two view toggles had the
  # room, and the way out was cut.
  it "keeps the menu and the way out on an 80-column strip footer" do
    TuiContract.with_session("history-detail-narrow") do |session|
      id = session.store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "http", host: "h.test", port: 80,
        method: "GET", target: "/x", http_version: "HTTP/1.1",
        head: "GET /x HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice, body: nil,
        source: Gori::FlowSource::Kind::Proxy))
      session.store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: id, status: 200, head: "HTTP/1.1 200 OK\r\n\r\n".to_slice))
      session.store.flush
      ctl = HistoryController.new(DetailUpHost.new(session))
      ctl.view.reload(session.store)
      settle_history(ctl)
      ctl.view.open_detail(session.store).should be_true
      ctl.view.detail_strip_focus?.should be_true

      fitted = ctl.footer_text(57) # 80x24 beside the companion chip
      fitted.should match(/←→:Panes.*:Read.*:Hex.*Space:Menu +Esc:Back$/)
      ctl.footer_text.should contain("Ctrl+R:Repeater  Space:Menu  Esc:Back")
      ctl.footer_text.should_not contain(":Find") # the strip's line stays as it was
    end
  end

  # ^F is the text pane's only search and the Editor scope has no menu rows, so the pane's
  # own line names it — early, since an 80-column row drops hints from the right.
  it "names ^F find on the detail text line, and keeps it at 80 columns" do
    TuiContract.with_session("history-detail-find") do |session|
      id = session.store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "http", host: "h.test", port: 80,
        method: "GET", target: "/x", http_version: "HTTP/1.1",
        head: "GET /x HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice, body: nil,
        source: Gori::FlowSource::Kind::Proxy))
      session.store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: id, status: 200, head: "HTTP/1.1 200 OK\r\n\r\n".to_slice))
      session.store.flush
      ctl = HistoryController.new(DetailUpHost.new(session))
      ctl.view.reload(session.store)
      settle_history(ctl)
      ctl.view.open_detail(session.store).should be_true
      ctl.view.set_detail_focus(:body)
      ctl.footer_text(57).should match(/^↑↓:Move +(?:\^F|Ctrl\+F):Find/)
      # Only the Runner's hard-coded ^F reaches the detail (`editor.find` is Editor-scope): a
      # keyset's own find key (vim's `/`) named here did nothing.
      prev_set, prev_os = Gori::Settings.editor_keyset, Gori::Settings.keymap_os
      begin
        Gori::Hotkeys::KEYSETS.each do |set|
          Gori::Hotkeys::PROFILES.each do |os|
            Gori::Settings.editor_keyset = set
            Gori::Settings.keymap_os = os
            ctl.footer_text.should start_with("↑↓:Move  Ctrl+F:Find")
          end
        end
      ensure
        Gori::Settings.editor_keyset = prev_set
        Gori::Settings.keymap_os = prev_os
      end
    end
  end
end

private def hm_flow(store : Gori::Store, host : String, target : String) : Int64
  store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: 1_i64, scheme: "http", host: host, port: 80,
    method: "GET", target: target, http_version: "HTTP/1.1",
    head: "GET #{target} HTTP/1.1\r\nHost: #{host}\r\n\r\n".to_slice, body: nil,
    source: Gori::FlowSource::Kind::Proxy))
end

describe "HistoryController detail navigation" do
  it "keeps the reading position when the open flow's rail row is clicked again" do
    TuiContract.with_session("history-detail-current-rail-row") do |session|
      store = session.store
      hm_flow(store, "h.test", "/other")
      current = hm_flow(store, "h.test", "/current")
      ctl = HistoryController.new(DetailUpHost.new(session))
      ctl.view.reload(store)
      settle_history(ctl)
      ctl.view.open_detail_id(current, store).should be_true
      ctl.view.set_detail_focus(:body)
      ctl.view.detail_read.move_to(1, 3)

      area = TuiContract::AREA
      rail = ctl.view.rail_rect(area.inset(1, 1)).not_nil!
      ctl.handle_click(area, rail.x, rail.y + ctl.view.rail_cursor).should be_true

      ctl.view.detail_flow_id.should eq(current)
      {ctl.view.detail_read.cy, ctl.view.detail_read.cx}.should eq({1, 3})
      ctl.view.detail_strip_focus?.should be_false
    end
  end

  it "keeps the current flow and selection when a step targets a deleted flow" do
    TuiContract.with_session("history-detail-deleted-neighbor") do |session|
      store = session.store
      previous = hm_flow(store, "h.test", "/previous")
      deleted = hm_flow(store, "h.test", "/deleted")
      current = hm_flow(store, "h.test", "/current")
      host = DetailUpHost.new(session)
      ctl = HistoryController.new(host)
      ctl.view.reload(store)
      settle_history(ctl)
      ctl.view.open_detail_id(current, store).should be_true
      ctl.view.set_detail_focus(:body)
      ctl.view.detail_read.move_to(1, 3)
      store.delete_flow(deleted).should be_true

      ctl.detail_step_item(1)

      ctl.view.detail_flow_id.should eq(current)
      ctl.view.selected_id.should eq(current)
      {ctl.view.detail_read.cy, ctl.view.detail_read.cx}.should eq({1, 3})
      ctl.view.detail_strip_focus?.should be_false
      host.statuses.last.should contain("flow no longer available")

      ctl.detail_step_item(2)
      ctl.view.detail_flow_id.should eq(previous)
      ctl.view.selected_id.should eq(previous)
      ctl.view.detail_strip_focus?.should be_false
    end
  end
end

private def hm_filter(ctl : HistoryController, store : Gori::Store, query : String) : Nil
  ctl.view.set_query(query)
  ctl.view.reload(store)
  settle_history(ctl, store)
end

# reports/loop #4: one mark the filter hides (`1 marked ·1 hidden`) silently turned a press on
# the visible cursor row into an action on that invisible flow. Every batch-capable verb now
# asks first, on a card that names the split and offers the cursor row alone.
private def with_hidden_mark(name : String, &)
  TuiContract.with_session(name) do |session|
    store = session.store
    hidden = hm_flow(store, "hidden.test", "/backups/db.sql.gz")
    shown = hm_flow(store, "shown.test", "/w1")
    store.flush
    host = TuiContract::Host.new(session)
    ctl = HistoryController.new(host)
    hm_filter(ctl, store, "host:hidden.test")
    ctl.history_mark_toggle
    hm_filter(ctl, store, "host:shown.test")
    ctl.view.selected_id.should eq(shown)
    ctl.view.marked_hidden_count.should eq(1)
    yield ctl, host, store, hidden, shown
  end
end

describe "HistoryController hidden-marks card" do
  it "asks before acting on a mark the filter hides, naming the split and the cursor row" do
    with_hidden_mark("history-hidden-card") do |ctl, host, _store, hidden, _shown|
      got = nil.as({Array(Int64), Bool}?)
      ctl.hidden_marks_card?("SEND TO REPEATER", "Open in Repeater") { |ids, c| got = {ids, c} }.should be_true
      host.confirms.last.should eq({"SEND TO REPEATER",
                                    "Open in Repeater 1 marked flow?\n1 marked · 1 not on the list.\nCursor row: “GET /w1”."})
      host.alt_confirms.last[2].should eq("all 1")
      host.alt_confirms.last[3].should eq("cursor row")
      got.should eq({[hidden], false})
    end
  end

  it "hands the cursor row alone to the `c` answer, and nothing to a decline" do
    with_hidden_mark("history-hidden-alt") do |ctl, host, _store, _hidden, shown|
      host.alt_answer = true
      got = nil.as({Array(Int64), Bool}?)
      ctl.hidden_marks_card?("COPY", "Copy the URLs of") { |ids, c| got = {ids, c} }
      got.should eq({[shown], true})

      host.alt_answer = nil
      got = nil
      ctl.hidden_marks_card?("COPY", "Copy the URLs of") { |ids, c| got = {ids, c} }.should be_true
      got.should be_nil
    end
  end

  it "stays out of the way while every mark is on screen" do
    with_hidden_mark("history-hidden-none") do |ctl, host, store, _hidden, _shown|
      hm_filter(ctl, store, "")
      ctl.view.marked_hidden_count.should eq(0)
      before = host.confirms.size
      ctl.hidden_marks_card?("SEND TO REPEATER", "Open in Repeater") { |_, _| }.should be_false
      host.confirms.size.should eq(before)
    end
  end

  it "has no cursor-row button when the filter shows no row at all" do
    with_hidden_mark("history-hidden-empty") do |ctl, host, store, _hidden, _shown|
      hm_filter(ctl, store, "host:nothing.test")
      ctl.view.selected_id.should be_nil
      ctl.hidden_marks_card?("ADD TO SCOPE", "Add the hosts of") { |_, _| }.should be_true
      host.alt_confirms.last[3].should be_nil
      host.confirms.last[1].should_not contain("Cursor row")
    end
  end

  it "makes the delete over a hidden mark the same card, and `c` deletes only the cursor row" do
    with_hidden_mark("history-hidden-delete") do |ctl, host, store, hidden, shown|
      host.alt_answer = true
      ctl.history_delete
      host.confirms.last.should eq({"DELETE FLOWS",
                                    "Delete 1 marked flow?\n1 marked · 1 not on the list.\nCursor row: “GET /w1”.\nThis can't be undone."})
      host.alt_confirms.last[2].should eq("delete 1")
      store.flow_row(shown).should be_nil
      store.flow_row(hidden).should_not be_nil
      host.statuses.last.should eq("flow deleted: GET /w1")
    end
  end

  it "deletes nothing when the hidden-marks delete card is declined" do
    with_hidden_mark("history-hidden-delete-no") do |ctl, host, store, hidden, shown|
      host.alt_answer = nil
      ctl.history_delete
      store.flow_row(shown).should_not be_nil
      store.flow_row(hidden).should_not be_nil
    end
  end
end

describe "HistoryController back to live" do
  it "returns to capture order when follow is enabled from a timing sort" do
    TuiContract.with_session("history-follow-ranked") do |session|
      store = session.store
      ids = (0...3).map { |i| hm_flow(store, "h.test", "/#{i}") }
      store.flush
      ctl = HistoryController.new(TuiContract::Host.new(session))
      ctl.view.reload(store)
      settle_history(ctl, store)

      ctl.sort_history(Gori::Store::Rank::Ttfb)
      settle_history(ctl, store)
      ctl.view.follow?.should be_false
      ctl.toggle_follow
      settle_history(ctl, store)
      ctl.view.rank.should be_nil
      ctl.view.follow?.should be_true
      ctl.view.selected_id.should eq(ids.last)
    end
  end

  it "ends a shift-range and starts the next one at the newest row" do
    TuiContract.with_session("history-back-to-live-range") do |session|
      store = session.store
      ids = (0...4).map { |i| hm_flow(store, "h.test", "/#{i}") }
      store.flush
      host = TuiContract::Host.new(session)
      ctl = HistoryController.new(host)
      ctl.view.reload(store)
      settle_history(ctl, store)
      ctl.view.row_count.should eq(4)

      ctl.view.select_row(0)
      ctl.history_mark_extend(1)
      ctl.history_mark_extend(1)
      ctl.view.mark_count.should eq(3)

      ctl.back_to_live
      ctl.view.selected_id.should eq(ids.last)
      ctl.view.follow?.should be_true
      ctl.view.mark_count.should eq(0)
      host.statuses.last.should eq("selection cleared")

      ctl.history_mark_extend(1)
      ctl.view.marked_ids.should eq([ids[3], ids[2]])
    end
  end

  it "hands a shift-range back and keeps a t mark the gesture did not make" do
    TuiContract.with_session("history-back-to-live-kept") do |session|
      store = session.store
      ids = (0...4).map { |i| hm_flow(store, "h.test", "/#{i}") }
      store.flush
      host = TuiContract::Host.new(session)
      ctl = HistoryController.new(host)
      ctl.view.reload(store)
      settle_history(ctl, store)

      ctl.view.select_row(2)
      ctl.history_mark_toggle
      ctl.view.select_row(0)
      ctl.history_mark_extend(1)
      ctl.history_mark_extend(1)

      ctl.back_to_live
      host.statuses.last.should eq("selection cleared — 1 still marked")
      ctl.view.marked_ids.should eq([ids[1]])
      ctl.view.selected_id.should eq(ids[3])
      ctl.view.follow?.should be_true
    end
  end
end
