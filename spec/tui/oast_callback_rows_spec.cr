require "../spec_helper"
require "../support/fake_host"
require "../support/memory_backend"
require "file_utils"

include Gori::Tui

# The callbacks list holds rows, not evidence: the raw request and response stay in the project
# DB and are read for the one callback that is opened or filed. These examples pin what that
# must not cost — the detail and the issue draft still say every byte, a callback the DB refused
# is not lost, and one that two processes saw is shown once.

private ROWS_CA_ROOT = File.tempname("gori-oast-rows-ca")
Spec.after_suite { FileUtils.rm_rf(ROWS_CA_ROOT) }

private ENTER = Termisu::Event::Key.new(Termisu::Input::Key::Enter)
private ESC   = Termisu::Event::Key.new(Termisu::Input::Key::Escape)

class Gori::Tui::OastController
  # The rest a refused write takes, over at once.
  def spec_end_save_rest : Nil
    @save_again_at = nil
  end
end

private def with_oast_controller(&)
  root = File.tempname("gori-oast-rows")
  Dir.mkdir_p(root)
  project = Gori::ProjectRegistry.new(root).temp("oastrows")
  session = Gori::Session.open(Gori::Config.new(listen: "127.0.0.1", port: 0),
    Gori::Proxy::Tls::CertAuthority.load_or_create(ROWS_CA_ROOT), Gori::Verbs.registry, project)
  begin
    sid = session.store.insert_oast_session(nil, "interactsh", "https://oast.test",
      "c0rr3lat10n", "s3cret", nil, nil)
    host = FakeHost.new(session, :oast)
    yield OastController.new(host), host, session.store, sid
  ensure
    session.close
    FileUtils.rm_rf(root) if Dir.exists?(root)
  end
end

private def interaction(n : Int32) : Gori::Oast::Interaction
  Gori::Oast::Interaction.new(unique_id: "uid-#{n}", protocol: "http", method: "GET",
    source_ip: "203.0.113.#{n}", full_id: "h#{n}.oast.test",
    raw_request: "GET /#{n} HTTP/1.1\r\nHost: h#{n}.oast.test\r\n\r\n",
    raw_response: "HTTP/1.1 200 OK\r\n\r\nanswer-#{n}", at: Time.unix(1_700_000_000_i64 + n))
end

private def deliver(controller : OastController, sid : Int64, *ns : Int32) : Nil
  ns.each { |n| controller.@oast_events.send(Gori::Oast::CallbackEvent.new(sid, interaction(n))) }
  controller.drain_events
end

# What a second gori process does with the same interaction.
private def peer_files(store : Gori::Store, sid : Int64, n : Int32) : Nil
  i = interaction(n)
  store.insert_oast_callback(sid, i.unique_id, i.protocol, i.method, i.source_ip, i.full_id,
    i.raw_request.to_slice, i.raw_response.try(&.to_slice), i.at.to_unix_ms * 1000)
end

private def refuse_callbacks(store : Gori::Store) : Nil
  store.@db.exec("CREATE TRIGGER refuse_callbacks BEFORE INSERT ON oast_callbacks " \
                 "BEGIN SELECT RAISE(ABORT, 'busy'); END")
end

private def accept_callbacks(store : Gori::Store) : Nil
  store.@db.exec("DROP TRIGGER refuse_callbacks")
end

private def pane(controller : OastController) : String
  backend = MemoryBackend.new(120, 24)
  controller.render_body(Screen.new(backend), Rect.new(0, 0, 120, 24), :body)
  (0...24).map { |y| backend.row(y) }.join("\n")
end

private def hits(host : FakeHost) : Int32
  host.notifications.all.count(&.message.includes?(" hit on "))
end

describe "Gori::Tui::OastController — a callback's raw sides" do
  it "shows and files both from the project DB" do
    with_oast_controller do |controller, _host, _store, sid|
      deliver(controller, sid, 1, 2)
      controller.handle_body_key(ENTER)
      drawn = pane(controller)
      drawn.should contain("GET /2 HTTP/1.1")
      drawn.should contain("--- response ---")
      drawn.should contain("answer-2")
      controller.selection_text.should eq("GET /2 HTTP/1.1\r") # the caret's line, off the same text
      notes = controller.callback_issue_draft.not_nil!.notes
      notes.should contain("GET /2 HTTP/1.1")
      notes.should contain("answer-2")
    end
  end

  it "reads the open callback once, and again when it is reopened" do
    with_oast_controller do |controller, _host, store, sid|
      deliver(controller, sid, 1)
      controller.handle_body_key(ENTER)
      pane(controller).should contain("answer-1")
      store.@db.exec("UPDATE oast_callbacks SET raw_response = CAST('read-again' AS BLOB)")
      pane(controller).should contain("answer-1") # a frame costs no read
      controller.handle_body_key(ESC)
      controller.@cb_pane.empty?.should be_true # and the list keeps none of the text
      controller.handle_body_key(ENTER)
      pane(controller).should contain("read-again")
    end
  end

  it "says so when the row cannot be read" do
    with_oast_controller do |controller, _host, store, sid|
      deliver(controller, sid, 1)
      store.@db.exec("DELETE FROM oast_callbacks")
      controller.handle_body_key(ENTER)
      pane(controller).should contain("could not be read from the project DB")
      controller.callback_issue_draft.not_nil!.notes.should contain("could not be read from the project DB")
    end
  end
end

describe "Gori::Tui::OastController — callbacks the project DB refuses" do
  it "shows them whole, says so once, and files them when it can" do
    with_oast_controller do |controller, host, store, sid|
      refuse_callbacks(store)
      deliver(controller, sid, 1)
      deliver(controller, sid, 2)
      host.notifications.all.count(&.message.includes?("could not be saved")).should eq(1)
      hits(host).should eq(2)
      controller.on_enter # a rebuild from the table must not drop what the table has not got
      controller.@callbacks.map(&.uid).should eq(["uid-1", "uid-2"])
      controller.@hits[sid].should eq(2)
      controller.handle_body_key(ENTER) # the selection stayed on the first one
      pane(controller).should contain("answer-1")
      controller.handle_body_key(ESC)

      accept_callbacks(store)
      controller.drain_events
      store.oast_callback_count(sid).should eq(0) # a refused write rests before the next one
      controller.spec_end_save_rest
      controller.drain_events
      store.oast_callbacks_since(0).map(&.provider_uid).should eq(["uid-1", "uid-2"])
      controller.@unsaved.should be_empty
      controller.reconcile
      controller.@callbacks.map(&.uid).should eq(["uid-1", "uid-2"])
      controller.@callbacks.map(&.id).should eq(store.oast_callbacks_since(0).map(&.id))
      controller.@hits[sid].should eq(2)
      hits(host).should eq(2)
    end
  end

  it "shows one row when a peer process filed the same interaction meanwhile" do
    with_oast_controller do |controller, _host, store, sid|
      refuse_callbacks(store)
      deliver(controller, sid, 1)
      accept_callbacks(store)
      peer_files(store, sid, 1)
      controller.reconcile
      controller.@unsaved.should be_empty
      controller.@callbacks.map(&.uid).should eq(["uid-1"])
      controller.@callbacks.first.id.should be > 0
      controller.@hits[sid].should eq(1)
    end
  end
end

describe "Gori::Tui::OastController — callbacks two processes see" do
  it "announces a hit a peer filed first, and shows it once" do
    with_oast_controller do |controller, host, store, sid|
      peer_files(store, sid, 1)
      peer_files(store, sid, 2)
      deliver(controller, sid, 2, 3, 3)
      hits(host).should eq(2)
      controller.reconcile
      controller.@callbacks.map(&.uid).sort!.should eq(["uid-1", "uid-2", "uid-3"])
      controller.@live_ids.should be_empty
      deliver(controller, sid, 1, 2, 3)
      controller.@callbacks.size.should eq(3)
      hits(host).should eq(2)
      controller.@hits[sid].should eq(3)
    end
  end

  it "re-forms the window when a peer filed more than it holds" do
    with_oast_controller do |controller, _host, store, sid|
      deliver(controller, sid, 1)
      cap = OastController::CALLBACK_CAP
      store.@db.exec("WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < ?) " \
                     "INSERT INTO oast_callbacks (session_id, created_at, provider_uid, protocol, full_id, raw_request) " \
                     "SELECT ?, i, 'peer-' || i, 'dns', 'x', x'00' FROM n", cap + 9, sid)
      controller.reconcile
      controller.@callbacks.size.should eq(cap)
      controller.@callbacks.last.uid.should eq("peer-#{cap + 9}")
      controller.@evicted.should eq(10)
      controller.@hits[sid].should eq(cap + 10)
    end
  end
end
