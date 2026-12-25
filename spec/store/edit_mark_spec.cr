require "../support/store"
require "../../src/gori/cvss"
require "../../src/gori/notes"

private def em_flow(store : Gori::Store, path : String = "/a") : Int64
  store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: 1_000_i64, scheme: "http", host: "em.test", port: 80, method: "GET",
    target: path, http_version: "HTTP/1.1", head: "GET #{path} HTTP/1.1\r\n\r\n".to_slice,
    source: Gori::FlowSource::Kind::Proxy))
end

private def em_mark(store : Gori::Store) : {Int32, Int64, Int64}
  store.edit_mark || raise "the writer holds a connection, so this must be known"
end

# The Issues and Notes tabs read nothing while this stands still, so everything that can change
# an issue, a link or a note has to move it.
describe "Store#edit_mark" do
  it "is unknown before the writer has a connection" do
    with_store do |store|
      store.edit_mark.should be_nil
      em_flow(store)
      em_mark(store)
    end
  end

  it "stands still for captured traffic and what follows it" do
    with_store do |store|
      id = em_flow(store)
      before = em_mark(store)
      version = store.data_version
      store.update_response(Gori::Store::CapturedResponse.new(flow_id: id, status: 200,
        head: "HTTP/1.1 200 OK\r\n\r\n".to_slice))
      em_flow(store, "/b")
      store.insert_event("agent", "agent_action", "info", "x")
      store.record_rule_hits(id, Gori::Store::RuleTarget::Request,
        [Gori::Store::RuleRef.new(Gori::Store::RuleScope::Project, 1_i64)])
      store.set_intercept_bridge("{}")
      store.publish_intercept_held("t", [] of Gori::Store::HeldRow)
      store.data_version.should_not eq(version)
      em_mark(store).should eq(before)
    end
  end

  it "moves for every kind of edit the two tabs show" do
    with_store do |store|
      flow = em_flow(store)
      other = em_flow(store, "/b")
      issue = 0_i64
      step = 0_i64
      edits = [
        -> { issue = store.insert_issue("a", Gori::Store::Severity::High, nil, flow); nil },
        -> { store.update_issue(issue, title: "b"); nil },
        -> { store.save_issue_notes(issue, "n", expected: ""); nil },
        -> { store.add_link(Gori::Store::LinkOwnerKind::Issue, issue, Gori::Store::LinkRefKind::Flow, other); nil },
        -> { step = store.add_retest_step(issue, Gori::Store::RetestRole::Baseline, Gori::Store::LinkRefKind::Flow, flow)[0]; nil },
        -> { store.remove_retest_step(step); nil },
        -> { store.remove_link(Gori::Store::LinkOwnerKind::Issue, issue, Gori::Store::LinkRefKind::Flow, other); nil },
        -> { store.delete_flow(flow); nil },
        -> { Gori::Notes.create(store, "x"); nil },
        -> { store.delete_issue(issue); nil },
      ] of -> Nil
      edits.each_with_index do |edit, i|
        before = em_mark(store)
        edit.call
        em_mark(store).should_not eq(before), "edit #{i} did not move the mark"
      end
    end
  end

  it "moves for a retention sweep, which detaches the issues of the flows it drops" do
    path = File.tempname("gori-edit-mark", ".db")
    db = DB.open("sqlite3:#{path}")
    Gori::Store::Schema.migrate!(db)
    store = Gori::Store.new(db, nil, retention_flows: 2, prune_interval: 5)
    begin
      4.times { em_flow(store) }
      before = em_mark(store)
      em_flow(store)
      store.recent_flows(10).size.should eq(2)
      em_mark(store).should_not eq(before)
    ensure
      store.close
      delete_db_files(path)
    end
  end
end
