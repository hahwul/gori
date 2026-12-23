require "../spec_helper"
require "../support/fake_host"
require "../support/memory_backend"
require "file_utils"
require "socket"
require "../../src/gori/tui/controllers/history_controller"

include Gori::Tui

private def add_peer_history_flow(store : Gori::Store, target : String, body : String,
                                  created_at : Int64) : Int64
  head = "POST #{target} HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice
  id = store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: created_at, scheme: "http", host: "h.test", port: 80,
    method: "POST", target: target, http_version: "HTTP/1.1",
    head: head, body: body.to_slice, source: Gori::FlowSource::Kind::Proxy))
  store.update_response(Gori::Store::CapturedResponse.new(
    flow_id: id, status: 200, head: "HTTP/1.1 200 OK\r\n\r\n".to_slice))
  id
end

# What History does when the VIEW it is showing through disappears underneath it (#776).
#
# The chip alone is not the answer: a peer deleting the active view widens the list, and a list
# that silently got wider on a security proxy is the direction that matters. Pinned at the
# controller because that is where the before/after comparison lives — `SavedViews.active`
# cannot see it, since both `gori run views rm` and MCP `delete_view` clear the project's
# `history_view` pointer on their way out, leaving no dangling key to notice.

# The CA is the slow part of standing a Session up and no example asserts anything about it.
private HISTORY_VIEW_CTRL_CA_ROOT = File.tempname("gori-history-view-ctrl-ca")
Spec.after_suite { FileUtils.rm_rf(HISTORY_VIEW_CTRL_CA_ROOT) }

private def with_history_controller(&)
  root = File.tempname("gori-history-view-ctrl")
  Dir.mkdir_p(root)
  project = Gori::ProjectRegistry.new(root).temp("historyviewctrl")
  session = Gori::Session.open(Gori::Config.new(listen: "127.0.0.1", port: 0),
    Gori::Proxy::Tls::CertAuthority.load_or_create(HISTORY_VIEW_CTRL_CA_ROOT), Gori::Verbs.registry, project)
  begin
    host = FakeHost.new(session, :history)
    yield Gori::Tui::HistoryController.new(host), host, session
  ensure
    session.close
    FileUtils.rm_rf(root) if Dir.exists?(root)
  end
end

describe "HistoryController — the active view under a peer" do
  it "drops path and store-tier colour memos when a peer reuses a flow id" do
    with_history_controller do |ctrl, _host, session|
      ctrl.view.reload_handler = nil # drive the real view synchronously in this example
      session.colormarker.add("body:old-secret", "red", Gori::Store::MarkerStyle::Strip, "old")
      peer = Gori::Store.open(session.project.db_path)
      begin
        old_id = add_peer_history_flow(peer, "/old", "old-secret", 1_i64)
        ctrl.view.reload(session.store)
        before = MemoryBackend.new(120, 12)
        ctrl.view.render_list(Screen.new(before), Rect.new(0, 0, 120, 12))
        before.contains?("/old").should be_true
        before.grid[3][1].should eq('█')

        peer.clear_flows.should be_true
        reissue_rowids(peer)
        add_peer_history_flow(peer, "/new", "new-secret", 2_i64).should eq(old_id)
        session.store.flow_row(old_id).not_nil!.target.should eq("/new")
        ctrl.on_external_change
        ctrl.view.reload(session.store)
        ctrl.view.rows.map(&.target).should eq(["/new"])

        after = MemoryBackend.new(120, 12)
        ctrl.view.render_list(Screen.new(after), Rect.new(0, 0, 120, 12))
        after.contains?("/new").should be_true
        after.contains?("/old").should be_false
        after.grid[3][1].should eq(' ')
      ensure
        peer.close
      end
    end
  end

  # A mark is an id, and after a peer clear the next capture takes the same id: the mark moved
  # onto a flow nobody marked, and Delete destroyed it. The preview likewise kept the old bytes.
  it "drops a mark and the preview whose flow a peer replaced under the same id" do
    with_history_controller do |ctrl, _host, session|
      prev = Gori::Settings.history_preview
      Gori::Settings.history_preview = true
      ctrl.view.reload_handler = nil
      peer = Gori::Store.open(session.project.db_path)
      begin
        old_id = add_peer_history_flow(peer, "/old", "old-body-marker", 1_i64)
        keep_id = add_peer_history_flow(peer, "/keep", "keep", 3_i64)
        ctrl.view.reload(session.store)
        ctrl.view.mark_all
        ctrl.view.select_row(ctrl.view.rows.index!(&.id.==(old_id)))
        ctrl.view.refresh_preview(session.store)

        peer.clear_flows.should be_true
        reissue_rowids(peer)
        add_peer_history_flow(peer, "/new", "new-body-marker", 2_i64).should eq(old_id)
        ctrl.on_external_change
        ctrl.view.reload(session.store)
        ctrl.view.marked?(old_id).should be_false
        ctrl.view.marked?(keep_id).should be_false # gone with the clear
        ctrl.view.mark_count.should eq(0)

        ctrl.view.select_row(0)
        ctrl.view.refresh_preview(session.store)
        b = MemoryBackend.new(140, 40)
        ctrl.view.render_list(Screen.new(b), Rect.new(0, 0, 140, 40))
        b.contains?("old-body-marker").should be_false
      ensure
        Gori::Settings.history_preview = prev
        peer.close
      end
    end
  end

  # The poll sees this process's own commits as well, and those need no new search.
  it "leaves the list alone for its own commit and searches again for a peer's" do
    with_history_controller do |ctrl, _host, session|
      ctrl.view.reload_handler = nil
      ctrl.view.reload(session.store)
      session.store.set_setting("heartbeat", "0")
      session.store.flush
      2.times { ctrl.on_external_change } # adopts the tab's search, then the store's position
      ctrl.view.reload(session.store)
      ctrl.on_external_change
      ctrl.view.@filter_dirty.should be_false

      session.store.set_setting("heartbeat", "1")
      ctrl.on_external_change
      ctrl.view.@filter_dirty.should be_false

      peer = Gori::Store.open(session.project.db_path)
      begin
        add_peer_history_flow(peer, "/new", "x", 1_i64)
      ensure
        peer.close
      end
      ctrl.on_external_change
      ctrl.view.@filter_dirty.should be_true
    end
  end

  # `on_external_change` goes to the active tab only, so a clear while History was in the
  # background has to be caught on the way back in.
  it "drops a reused-id mark on returning to the tab" do
    with_history_controller do |ctrl, _host, session|
      ctrl.view.reload_handler = nil
      peer = Gori::Store.open(session.project.db_path)
      begin
        old_id = add_peer_history_flow(peer, "/old", "old", 1_i64)
        ctrl.view.reload(session.store)
        ctrl.view.mark_all
        peer.clear_flows.should be_true
        reissue_rowids(peer)
        add_peer_history_flow(peer, "/new", "new", 2_i64).should eq(old_id)
        ctrl.on_enter
        ctrl.view.marked?(old_id).should be_false
      ensure
        peer.close
      end
    end
  end

  it "keeps marks on flows a peer change did not touch" do
    with_history_controller do |ctrl, _host, session|
      ctrl.view.reload_handler = nil
      peer = Gori::Store.open(session.project.db_path)
      begin
        a = add_peer_history_flow(peer, "/a", "a", 1_i64)
        ctrl.view.reload(session.store)
        ctrl.view.mark_all
        add_peer_history_flow(peer, "/b", "b", 2_i64)
        ctrl.on_external_change
        ctrl.view.marked?(a).should be_true
      ensure
        peer.close
      end
    end
  end

  it "picks up a view a peer created, without a restart" do
    with_history_controller do |ctrl, _host, session|
      session.store.insert_saved_view("peer view", "status:404").should_not eq(0)
      Gori::SavedViews.set_active(session.store,
        Gori::SavedViews.merged(session.store).find(&.project?))
      ctrl.on_external_change
      ctrl.view.active_view.not_nil!.name.should eq("peer view")
    end
  end

  it "says which view is gone when a peer deletes the one being shown" do
    with_history_controller do |ctrl, host, session|
      session.store.insert_saved_view("doomed", "status:404")
      view = Gori::SavedViews.merged(session.store).find(&.project?).not_nil!
      Gori::SavedViews.set_active(session.store, view)
      ctrl.on_external_change
      ctrl.view.active_view.should_not be_nil

      # What `gori run views rm` and MCP `delete_view` do: remove the row AND clear this
      # project's pointer. So there is no dangling key left — only a wider list.
      Gori::SavedViews.remove(session.store, view).should be_true
      Gori::SavedViews.set_active(session.store, nil)

      host.statuses.clear
      ctrl.on_external_change
      ctrl.view.active_view.should be_nil
      host.statuses.last.should eq("the doomed view is gone — showing All")
    end
  end

  it "says nothing when nothing was being shown through" do
    # No view active, a peer deletes some OTHER view: the list did not change, so a sentence
    # here would be noise on every unrelated tick.
    with_history_controller do |ctrl, host, session|
      session.store.insert_saved_view("unrelated", "status:404")
      ctrl.on_external_change
      host.statuses.clear
      Gori::SavedViews.remove(session.store,
        Gori::SavedViews.merged(session.store).find(&.project?).not_nil!)
      ctrl.on_external_change
      host.statuses.should be_empty
    end
  end

  it "says nothing when the view merely changed its query" do
    # An edit is not a disappearance: the chip still names the view the operator picked, and
    # the list narrowed for a reason they can read.
    with_history_controller do |ctrl, host, session|
      session.store.insert_saved_view("edited", "status:404")
      view = Gori::SavedViews.merged(session.store).find(&.project?).not_nil!
      Gori::SavedViews.set_active(session.store, view)
      ctrl.on_external_change

      host.statuses.clear
      Gori::SavedViews.update(session.store, view, "edited", "status:500").should be_true
      ctrl.on_external_change
      ctrl.view.active_view.not_nil!.query.should eq("status:500")
      host.statuses.should be_empty
    end
  end

  it "falls back to All for a pointer left dangling, and clears it" do
    # The other half: a key naming a view that is simply not there (a project switched away
    # from, a hand-edited DB). Nothing to compare against, so the pointer itself is the signal.
    with_history_controller do |ctrl, _host, session|
      session.store.set_setting(Gori::SavedViews::ACTIVE_KEY, "p_9999")
      ctrl.resolve_active_view.should eq("p_9999")
      ctrl.view.active_view.should be_nil
      # Cleared, not left to resurrect if a later view lands on the same id.
      session.store.setting(Gori::SavedViews::ACTIVE_KEY).should eq("b_all")
    end
  end
end
