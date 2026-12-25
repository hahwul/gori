require "../support/store"

private def fc_flow(store : Gori::Store, path : String = "/a", body : String? = nil) : Int64
  store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: 1_000_i64, scheme: "http", host: "fc.test", port: 80, method: "GET",
    target: path, http_version: "HTTP/1.1", head: "GET #{path} HTTP/1.1\r\n\r\n".to_slice,
    body: body.try(&.to_slice), source: Gori::FlowSource::Kind::Proxy))
end

private def fc_changes(store : Gori::Store) : Gori::Store::FlowChanges
  store.flow_changes || raise "the writer holds a connection, so this must be known"
end

private def with_changes_store(events : Channel(Gori::Store::FlowEvent)? = nil, &)
  path = File.tempname("gori-flow-changes", ".db")
  store = Gori::Store.open(path, events: events)
  begin
    yield store, path
  ensure
    store.close
    delete_db_files(path)
  end
end

# The first write also creates the writer's connection.
private def fc_settle(store : Gori::Store) : Gori::Store::FlowChanges
  store.flush
  fc_changes(store)
end

# History skips its refresh while `flow_changes` stands still, so everything that changes a
# captured flow has to either publish a FlowEvent or move this.
describe "Store#flow_changes" do
  it "stands still for this process's own described commits, which data_version reports" do
    with_store do |store|
      id = fc_flow(store)
      before = fc_settle(store)
      version = store.data_version
      store.update_response(Gori::Store::CapturedResponse.new(flow_id: id, status: 200,
        head: "HTTP/1.1 200 OK\r\n\r\n".to_slice))
      fc_flow(store, "/b")
      store.insert_event("agent", "agent_action", "info", "x")
      store.set_setting("k", "v")
      store.data_version.should_not eq(version)
      after = fc_changes(store)
      {after.peer, after.silent}.should eq({before.peer, before.silent})
    end
  end

  it "moves for a delete, a batch delete, a clear and a late rule hit" do
    with_store do |store|
      ids = Array.new(3) { fc_flow(store) }
      seen = [fc_settle(store).silent]
      store.record_rule_hits(ids[2], Gori::Store::RuleTarget::Request,
        [Gori::Store::RuleRef.new(Gori::Store::RuleScope::Project, 1_i64)])
      seen << fc_changes(store).silent
      store.delete_flow(ids[0]).should be_true
      seen << fc_changes(store).silent
      store.delete_flows(ids[1..1]).should be_true
      seen << fc_changes(store).silent
      store.clear_flows.should be_true
      seen << fc_changes(store).silent
      seen.uniq.size.should eq(5)
    end
  end

  it "moves for a retention sweep" do
    path = File.tempname("gori-flow-changes", ".db")
    db = DB.open("sqlite3:#{path}")
    Gori::Store::Schema.migrate!(db)
    store = Gori::Store.new(db, nil, retention_flows: 2, prune_interval: 5)
    begin
      4.times { fc_flow(store) }
      before = fc_settle(store).silent
      fc_flow(store)
      store.flush
      store.recent_flows(10).size.should eq(2)
      fc_changes(store).silent.should be > before
    ensure
      store.close
      delete_db_files(path)
    end
  end

  it "moves for an event the channel had no room for" do
    with_changes_store(Channel(Gori::Store::FlowEvent).new(1)) do |store|
      fc_flow(store)
      before = fc_settle(store).silent
      fc_flow(store)
      store.flush
      fc_changes(store).silent.should be > before
    end
  end

  it "moves for another connection's commit, and stands still for indexing" do
    with_changes_store do |store, path|
      fc_flow(store)
      before = fc_settle(store)
      peer = Gori::Store.open(path)
      begin
        fc_flow(peer)
      ensure
        peer.close
      end
      after = fc_changes(store)
      after.peer.should_not eq(before.peer)

      # Indexing changes no search result, so History has nothing to look at again.
      store.pause_background_index
      fc_flow(store, body: "a body to index")
      settled = fc_changes(store)
      store.index_pending!.should be > 0
      fc_changes(store).should eq(settled)
    end
  end

  # A write to what a History row or a filter reads, in a method not on this list, must publish
  # a FlowEvent or pass `flows: true` to `exec_task_ok`. Then add it here.
  it "knows every method that writes captured flows" do
    root = File.expand_path(File.join(__DIR__, "..", "..", "src", "gori"))
    writes = /\b(?:INSERT (?:OR \w+ )?INTO|UPDATE(?: OR \w+)?|DELETE FROM) (?:flows|ws_messages|flow_rule_hits|flow_clients|intercept_originals|intercept_response_originals)\b/
    found = Set(String).new
    glob_files(root, "**", "*.cr").each do |path|
      file = Path.new(path).relative_to(root).to_posix.to_s # Windows globs with `\`
      next if file == "store/schema.cr"                     # migrations run before any reader exists
      method = ""
      File.each_line(path) do |line|
        next if line.lstrip.starts_with?('#')
        method = $1 if line =~ /^\s*(?:(?:private|protected) )?def (?:self\.)?([\w?!]+)/
        found << "#{file} #{method}" if line.matches?(writes)
      end
    end
    found.to_a.sort!.should eq([
      "env_migration/store.cr scan_ws",
      "project_archive.cr sanitize_import_database",
      "store.cr abandon_all_pending",
      "store.cr delete_flows_through",
      "store.cr fold_live_chunks",
      "store.cr insert_imported_ws",
      "store.cr insert_one",
      "store.cr insert_ws_one",
      "store.cr sql_insert_flow",
      "store.cr update_one",
      "store.cr write_intercept_response_original",
      "store.cr write_live_head",
      "store.cr write_rule_hits",
      "store/compact.cr apply_plan",
      "store/compact.cr strip_live_chunks",
      "store/reads.cr clear_flows",
      "store/reads.cr delete_flow_set",
      "store/repeater_sessions.cr delete_repeater",
      "store/repeater_sessions.cr update_repeater_ws_messages",
    ])
  end
end
