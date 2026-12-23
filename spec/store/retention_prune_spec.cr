require "../support/store"
require "../support/capturing_log"

# `Store#prune` used to seek its cutoff arithmetically — `MAX(id) - @retention_flows` — which is
# "the newest N flows" only on a GAP-FREE id space. `flows.id` is monotonic but not gapless:
# `delete_flow`/`delete_flows` remove arbitrary mid-history ids (the History tab's multi-select,
# MCP `delete_flow`, `gori run history delete`), so an operator who prunes by hand leaves holes.
# The sweep then destroyed flows it was explicitly asked to keep, silently and irreversibly,
# logged as an ordinary retention drop. `Store::Compact.prune_old_flows` already documented and
# fixed this exact arithmetic; these specs pin the two sweeps to one definition of "the newest N".

private def prune_store(retention, prune_interval, &)
  path = File.tempname("gori-retention-prune", ".db")
  db = DB.open("sqlite3:#{path}?journal_mode=wal&busy_timeout=5000")
  Gori::Store::Schema.migrate!(db)
  store = Gori::Store.new(db, nil, retention_flows: retention, prune_interval: prune_interval)
  begin
    yield store
  ensure
    store.close
    File.delete?(path)
    File.delete?("#{path}-wal")
    File.delete?("#{path}-shm")
  end
end

private def pruned_request(target : String) : Gori::Store::CapturedRequest
  Gori::Store::CapturedRequest.new(
    created_at: 1_000_i64, scheme: "http", host: "acme.test", port: 80,
    method: "GET", target: target, http_version: "HTTP/1.1",
    head: "GET #{target} HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy)
end

describe "Store#prune retention cutoff" do
  it "keeps every flow when the surviving row count is under the cap, despite gapped ids" do
    # 10 captures, 6 hand-deleted from the middle (survivors 1, 2, 9, 10), then 15 more captures:
    # 19 rows against a cap of 20, so the sweep must drop NOTHING. The old arithmetic computed
    # `25 - 20 = 5` and destroyed flows 1 and 2.
    prune_store(20, 2) do |store|
      ids = (1..10).map { |i| store.insert_flow(pruned_request("/#{i}")) }
      store.flush
      store.delete_flows(ids[2..7])
      store.flush
      survivors = ids.select { |id| store.flow_row(id) }
      survivors.size.should eq(4) # the hand-delete landed as intended

      (11..25).each { |i| store.insert_flow(pruned_request("/#{i}")) }
      store.flush

      ids.select { |id| store.flow_row(id) }.should eq(survivors)
    end
  end

  it "still drops the oldest flows once the cap is genuinely exceeded" do
    # The regression guard on the tightening: retention must keep sweeping. 12 captures under a
    # cap of 5 leaves exactly the newest 5.
    prune_store(5, 2) do |store|
      ids = (1..12).map { |i| store.insert_flow(pruned_request("/#{i}")) }
      store.flush
      ids.select { |id| store.flow_row(id) }.should eq(ids.last(5))
    end
  end

  it "counts surviving ROWS, not id distance, when the cap is exceeded on a gapped space" do
    # Both halves at once: gaps present AND the cap exceeded. 10 captures, ids 3..8 hand-deleted
    # (survivors 1, 2, 9, 10), then 8 more (ids 11..18) — 12 rows against a cap of 6, so exactly
    # the newest 6 by ROW ORDER survive: 13..18. The old arithmetic would have kept 13..18 too
    # only by coincidence of the numbers; what it could never do is stop at a row count.
    prune_store(6, 2) do |store|
      ids = (1..10).map { |i| store.insert_flow(pruned_request("/#{i}")) }
      store.flush
      store.delete_flows(ids[2..7])
      store.flush
      more = (11..18).map { |i| store.insert_flow(pruned_request("/#{i}")) }
      store.flush
      alive = (ids + more).select { |id| store.flow_row(id) }
      alive.size.should eq(6)
      alive.should eq(more.last(6))
    end
  end

  it "logs how many flow rows one sweep dropped" do
    # The count is `changes()` read right after the flows DELETE; read after the h2 reap that
    # follows it, it would be that statement's count instead.
    capturing_log do |logs|
      prune_store(5, 12) do |store|
        (1..12).each { |i| store.insert_flow(pruned_request("/#{i}")) }
        store.flush
      end
      logs.entries.map(&.message).select(&.starts_with?("retention:")).should eq([
        "retention: dropped 7 oldest flow(s), keeping the newest 5 (settings retention.max_flows)",
      ])
    end
  end

  it "is a no-op for a store with fewer flows than the cap" do
    prune_store(100, 2) do |store|
      ids = (1..6).map { |i| store.insert_flow(pruned_request("/#{i}")) }
      store.flush
      ids.select { |id| store.flow_row(id) }.should eq(ids)
    end
  end

  # One sweep, placed exactly: the interval equals the number of inserts, so it runs once, after
  # the last one, over a space with a hole in it. The cutoff is counted from the LOW end
  # (`oldest_excess_cutoff`), so these pin that the count lands on the right side of the hole.
  it "drops exactly the oldest excess when one sweep crosses an id gap" do
    # 10 captures, 3..8 hand-deleted (survivors 1, 2, 9, 10), 3 more (11..13): 7 rows over a cap
    # of 6, so flow 1 — and nothing else — goes.
    prune_store(6, 13) do |store|
      ids = (1..10).map { |i| store.insert_flow(pruned_request("/#{i}")) }
      store.flush
      store.delete_flows(ids[2..7])
      store.flush
      more = (11..13).map { |i| store.insert_flow(pruned_request("/#{i}")) }
      store.flush
      (ids + more).select { |id| store.flow_row(id) }.should eq([ids[1], ids[8], ids[9]] + more)
    end
  end

  it "drops nothing when the same gapped space sits exactly at the cap" do
    prune_store(7, 13) do |store|
      ids = (1..10).map { |i| store.insert_flow(pruned_request("/#{i}")) }
      store.flush
      store.delete_flows(ids[2..7])
      store.flush
      more = (11..13).map { |i| store.insert_flow(pruned_request("/#{i}")) }
      store.flush
      (ids + more).select { |id| store.flow_row(id) }.should eq([ids[0], ids[1], ids[8], ids[9]] + more)
    end
  end

  # One sweep is one writer transaction on a single-threaded process, so it deletes a bounded
  # chunk — twice what arrived since the last sweep — rather than the whole excess. An over-cap
  # project (here 20 flows captured unlimited, reopened under a cap of 5) used to lose all 15 in
  # the first sweep, which at 402k flows froze capture and the TUI for 106 s.
  it "drains an over-cap project a bounded chunk per sweep" do
    path = File.tempname("gori-retention-prune", ".db")
    begin
      db = DB.open("sqlite3:#{path}?journal_mode=wal&busy_timeout=5000")
      Gori::Store::Schema.migrate!(db)
      seed = Gori::Store.new(db, nil, retention_flows: 0, prune_interval: 2)
      ids = (1..20).map { |i| seed.insert_flow(pruned_request("/#{i}")) }
      seed.close

      capturing_log do |logs|
        db = DB.open("sqlite3:#{path}?journal_mode=wal&busy_timeout=5000")
        store = Gori::Store.new(db, nil, retention_flows: 5, prune_interval: 2)
        begin
          more = (21..22).map { |i| store.insert_flow(pruned_request("/#{i}")) }
          store.flush
          all = ids + more
          # 22 rows, cap 5: the sweep after 2 inserts takes the oldest 4, not all 17.
          all.select { |id| store.flow_row(id) }.should eq(all[4..])
          logs.entries.map(&.message).select(&.starts_with?("retention:")).should eq([
            "retention: dropped 4 oldest flow(s), keeping the newest 5 (settings retention.max_flows)",
          ])
          # It keeps draining while capture runs, and settles on exactly the newest 5.
          more += (23..40).map { |i| store.insert_flow(pruned_request("/#{i}")) }
          store.flush
          (ids + more).select { |id| store.flow_row(id) }.should eq(more.last(5))
        ensure
          store.close
        end
      end
    ensure
      File.delete?(path)
      File.delete?("#{path}-wal")
      File.delete?("#{path}-shm")
    end
  end
end
