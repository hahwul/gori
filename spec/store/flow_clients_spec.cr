require "../support/store"

private def tagged_request(target : String, tag : String?) : Gori::Store::CapturedRequest
  req = Gori::Store::CapturedRequest.new(
    created_at: 1_000_i64, scheme: "http", host: "tag.test", port: 80, method: "GET",
    target: target, http_version: "HTTP/1.1",
    head: "GET #{target} HTTP/1.1\r\nHost: tag.test\r\n\r\n".to_slice,
    source: Gori::FlowSource::Kind::Proxy)
  req.client_tag = tag
  req
end

# Which client sent a flow, as its proxy credential named it (`Gori::ClientTag`), lives in
# `flow_clients` (V55) and reads back on every row projection.
describe "Store flow client tags (V55)" do
  it "reads the tag back on the list, the detail and a QL search, and nil for an untagged flow" do
    with_store do |store|
      tagged = store.insert_flow(tagged_request("/a", "agent-1"))
      plain = store.insert_flow(tagged_request("/b", nil))

      store.flow_row(tagged).not_nil!.client_tag.should eq("agent-1")
      store.flow_row(plain).not_nil!.client_tag.should be_nil
      store.get_flow(tagged).not_nil!.row.client_tag.should eq("agent-1")
      store.get_flow(tagged, body_max: 16).not_nil!.row.client_tag.should eq("agent-1")
      store.recent_flows(10).map { |r| {r.id, r.client_tag} }.should eq([{plain, nil}, {tagged, "agent-1"}])

      store.search(Gori::QL.parse("client:agent-1"), 10).map(&.id).should eq([tagged])
      store.search(Gori::QL.parse("-client:agent-1"), 10).map(&.id).should eq([plain])
      store.search(Gori::QL.parse("client:Agent-1"), 10).should be_empty # exact, case-sensitive
      store.search(Gori::QL.parse("client:\"no such\""), 10).should be_empty
    end
  end

  it "goes with its flow on delete and clear" do
    with_store do |store|
      a = store.insert_flow(tagged_request("/a", "t"))
      b = store.insert_flow(tagged_request("/b", "t"))
      store.delete_flow(a).should be_true
      store.@db.scalar("SELECT COUNT(*) FROM flow_clients").as(Int64).should eq(1)
      store.flow_row(b).not_nil!.client_tag.should eq("t")
      store.clear_flows.should be_true
      store.@db.scalar("SELECT COUNT(*) FROM flow_clients").as(Int64).should eq(0)
    end
  end

  it "adds the table to a V54 project and leaves its flows as they were, untagged" do
    path = File.tempname("gori-flow-clients-v55", ".db")
    begin
      store = Gori::Store.open(path)
      id = store.insert_flow(tagged_request("/old", nil))
      store.close
      db = DB.open("sqlite3:#{path}")
      db.exec("DROP TABLE flow_clients")
      db.exec("PRAGMA user_version = 54")
      db.close

      store = Gori::Store.open(path)
      begin
        store.@db.scalar("PRAGMA user_version").as(Int64).should eq(Gori::Store::Schema::VERSION.to_i64)
        row = store.flow_row(id).not_nil!
        row.target.should eq("/old")
        row.client_tag.should be_nil
        tagged = store.insert_flow(tagged_request("/new", "after"))
        store.flow_row(tagged).not_nil!.client_tag.should eq("after")
      ensure
        store.close
      end
    ensure
      delete_db_files(path)
    end
  end
end
