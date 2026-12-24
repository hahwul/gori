require "../support/store"

# #752: a TUI and a `gori mcp` on one project are two SQLite writers, and a collision between
# them used to be TERMINAL rather than momentary. The losing write left its statement un-reset,
# SQLite then refused the ROLLBACK, and the writer's connection — pinned for the life of the
# store — stayed in a transaction it could never close. Every later write failed the same way,
# the open transaction kept the WAL write lock away from the peer, and the TUI went on running
# while nothing it captured was saved. Only restarting the process cleared it.
#
# These examples stand in for the peer process with a second connection to the same file: SQLite
# locks per CONNECTION, so one pool holding a write transaction is the same contention a second
# gori would produce. `busy_timeout=1` is what makes them fast — the real 5 s is exactly the wait
# these examples want to skip, not something they are testing.
private def contended_store(busy_timeout : Int32 = 1, &)
  path = File.tempname("gori-contended", ".db")
  url = "sqlite3:#{path}?journal_mode=wal&busy_timeout=#{busy_timeout}"
  db = DB.open(url)
  Gori::Store::Schema.migrate!(db)
  store = Gori::Store.new(db, nil)
  peer = DB.open(url)
  begin
    yield store, peer, path
  ensure
    # The store too, not just the peer. Each example ends with its own `close_within`
    # assertion, but a FAILED expectation raises straight past it — and then the files below
    # are unlinked while SQLite still holds them and the `gori-store-writer` fiber is still
    # parked, leaking both into every example that runs after. Closed here on a timeout for
    # the same reason the examples use one: a wedged writer must fail, never hang the run.
    close_within(store, 10.seconds)
    peer.close rescue nil
    File.delete?(path)
    File.delete?("#{path}-wal")
    File.delete?("#{path}-shm")
  end
end

# Close on a fiber and select against a timeout: the failure these examples guard leaves the
# writer wedged, and a spec that reproduces THAT by hanging reports nothing at all (crystal spec
# block-buffers). Same reasoning, same shape as writer_survives_constraint_spec.cr.
private def close_within(store : Gori::Store, span : Time::Span) : Bool
  done = Channel(Nil).new(1)
  spawn do
    store.close
    done.send(nil)
  end
  select
  when done.receive
    true
  when timeout(span)
    false
  end
end

private def capture(i : Int32) : Gori::Store::CapturedRequest
  Gori::Store::CapturedRequest.new(
    created_at: i.to_i64, scheme: "http", host: "a.test", port: 80, method: "GET",
    target: "/p#{i}", http_version: "HTTP/1.1",
    head: "GET /p#{i} HTTP/1.1\r\nHost: a.test\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy)
end

# Takes the WAL write lock the way a peer gori's writer would, runs the block, and gives it back.
private def while_peer_writes(peer : DB::Database, &)
  lock = peer.checkout
  lock.exec("BEGIN IMMEDIATE")
  begin
    yield
  ensure
    lock.exec("ROLLBACK") rescue nil
    lock.release rescue nil
  end
end

describe "Gori::Store writer against a second writer on the same database" do
  # THE REPORTED BUG, end to end. The FTS indexer is the write an otherwise-idle gori keeps
  # making, so it is where two open gori collide first — and because capture shares the writer's
  # connection with it, an indexer that wedged that connection took capture down with it. What
  # the operator saw was a TUI still running, still proxying, and quietly saving nothing.
  it "keeps capturing after the idle indexer collided with a peer" do
    contended_store do |store, peer|
      store.insert_flow(capture(1)).should be > 0
      store.flush
      store.insert_flow(capture(2)).should be > 0 # leaves a dirty row for the indexer to find

      while_peer_writes(peer) do
        # Losing the race is expected and fine: the rows stay dirty and the drain reports 0.
        store.index_pending!.should eq(0)
      end

      # The peer is gone and this write has nothing left to contend with. HEAD: 0, and 0 for
      # every later capture too — the connection stayed in a transaction it could not roll back,
      # and only restarting the process cleared it.
      store.insert_flow(capture(3)).should be > 0
      store.flush
      store.count.should eq(3)
      close_within(store, 20.seconds).should be_true
    end
  end

  it "keeps indexing after a peer held the write lock through an FTS batch" do
    contended_store do |store, peer|
      store.insert_flow(capture(1)).should be > 0
      store.flush
      store.fts_backlog.should eq(0)

      store.insert_flow(capture(2)).should be > 0
      while_peer_writes(peer) do
        store.index_pending!.should eq(0)
      end

      # Nothing was lost — the row is still dirty — and the drain now completes. HEAD: the
      # backlog stayed dirty forever, which is the ~250 ms "FTS index batch failed" loop in
      # gori.log that the report opens with.
      store.fts_backlog.should be > 0
      store.index_pending!.should be > 0
      store.fts_backlog.should eq(0)
      close_within(store, 20.seconds).should be_true
    end
  end

  it "answers the caller a failed batch rather than blocking on it" do
    contended_store do |store, peer|
      while_peer_writes(peer) do
        # A capture batch that cannot take the write lock is refused, not hung: the proxy fiber
        # gets its 0 back and the TUI's write_failures counter is what says capture stopped.
        store.insert_flow(capture(1)).should eq(0_i64)
      end
      store.write_failures.should be > 0
      store.insert_flow(capture(2)).should be > 0
      store.flush
      store.count.should eq(1)
      close_within(store, 20.seconds).should be_true
    end
  end

  # What the TUI's autosave asks for: SQLite's busy handler blocks the thread, so a write nobody
  # is waiting for must not be the one that stops the proxy.
  it "refuses a write that asked not to wait at once, and does not count it as lost capture" do
    contended_store(busy_timeout: 5_000) do |store, peer|
      id = store.insert_issue("title", Gori::Store::Severity::Low, nil, nil)
      while_peer_writes(peer) do
        started = Time.instant
        store.save_issue_notes(id, "typed", expected: "", wait: false).status.busy?.should be_true
        store.mutate_setting("k", wait: false) { "v" }.should be_false
        (Time.instant - started).should be < 2.seconds
      end
      store.write_failures.should eq(0)

      # The refusal left the connection usable, with its ordinary wait back in place.
      store.save_issue_notes(id, "typed", expected: "", wait: false).status.committed?.should be_true
      store.get_issue(id).not_nil!.notes.should eq("typed")
      store.@writer_conn.not_nil!.scalar("PRAGMA busy_timeout").should eq(5_000)
      close_within(store, 20.seconds).should be_true
    end
  end

  it "still lets the peer write once its own batch has failed" do
    contended_store do |store, peer|
      while_peer_writes(peer) do
        store.insert_flow(capture(1)).should eq(0_i64)
      end

      # The other half of the report: gori did not merely stop saving its own flows, it kept the
      # WAL write lock away from the process beside it. A wedged writer holds an open transaction,
      # so this BEGIN IMMEDIATE used to time out against gori itself.
      lock = peer.checkout
      begin
        lock.exec("BEGIN IMMEDIATE")
        lock.exec("ROLLBACK")
      ensure
        lock.release rescue nil
      end
      close_within(store, 20.seconds).should be_true
    end
  end

  it "closes every sqlite handle after a recovered collision, so the WAL checkpoints" do
    contended_store do |store, peer, path|
      store.insert_flow(capture(1)).should be > 0
      store.flush
      store.insert_flow(capture(2)).should be > 0

      while_peer_writes(peer) do
        store.index_pending!.should eq(0)
      end
      store.insert_flow(capture(3)).should be > 0
      store.flush

      peer.close
      close_within(store, 20.seconds).should be_true
      # Last-connection close checkpoints. A leaked live handle from `retire_writer_conn`
      # leaving sqlite3_close un-run leaves a non-empty -wal beside a tiny .db.
      wal = "#{path}-wal"
      File.size(wal).should eq(0) if File.exists?(wal)
    end
  end

  it "does not leak a handle per idle FTS collision either" do
    contended_store do |store, peer, path|
      store.insert_flow(capture(1)).should be > 0
      store.flush
      store.insert_flow(capture(2)).should be > 0 # dirty row so idle ticks try to index

      while_peer_writes(peer) do
        # Several FAST idle ticks (5 ms) against a held write lock. try-lock skips the
        # slice; without it each tick retired a connection whose close leaked the C handle.
        sleep 40.milliseconds
      end
      store.insert_flow(capture(3)).should be > 0
      store.fts_backlog.should be > 0 # idle skip must not pretend the backlog is empty
      store.flush
      store.fts_backlog.should eq(0)

      peer.close
      close_within(store, 20.seconds).should be_true
      wal = "#{path}-wal"
      File.size(wal).should eq(0) if File.exists?(wal)
    end
  end
end

describe "Gori::Store writer when it cannot get a connection at all" do
  it "answers the index request instead of dying with it off the channel" do
    path = File.tempname("gori-nopool", ".db")
    # A pool of exactly one, and a short checkout timeout so the failure is fast.
    url = "sqlite3:#{path}?journal_mode=wal&busy_timeout=1&max_pool_size=1&checkout_timeout=0.2"
    db = DB.open(url)
    Gori::Store::Schema.migrate!(db)
    store = Gori::Store.new(db, nil)
    hog = nil.as(DB::Connection?)
    begin
      # Taken before the writer fiber has run, so every `@db.checkout` it makes times out. The
      # writer now acquires its connection lazily and re-acquires after retiring one, which is
      # what put a raising `checkout` in the loop body — in ARGUMENT position, outside the
      # rescue that `index_pending_batch` carries for its own failures.
      hog = db.checkout

      answered = Channel(Int32).new(1)
      spawn { answered.send(store.index_pending!) }
      select
      when n = answered.receive
        # Nothing could be indexed, and saying so is the contract: the rows stay dirty.
        n.should eq(0)
      when timeout(10.seconds)
        fail "index_pending! was never answered — the writer died holding its caller's reply"
      end
    ensure
      hog.try(&.release)
      close_within(store, 10.seconds)
      File.delete?(path)
      File.delete?("#{path}-wal")
      File.delete?("#{path}-shm")
    end
  end
end

describe "Gori::Store::Schema.migrate! on a read-only open" do
  it "takes no write lock when the schema is already current" do
    path = File.tempname("gori-romig", ".db")
    url = "sqlite3:#{path}?journal_mode=wal&busy_timeout=1"
    seed = DB.open(url)
    begin
      Gori::Store::Schema.migrate!(seed)
    ensure
      seed.close
    end

    # A peer holds the write lock, exactly as a capturing gori would. With `busy_timeout=1`
    # the unconditional BEGIN IMMEDIATE this used to open would fail within milliseconds —
    # which in `gori mcp --read-only` means the server gives up on the project and starts
    # unbound, in the one situation the mode was added for (#752).
    peer = DB.open(url)
    db = DB.open(url)
    begin
      lock = peer.checkout
      lock.exec("BEGIN IMMEDIATE")
      begin
        Gori::Store::Schema.migrate!(db, read_only: true)
      ensure
        lock.exec("ROLLBACK") rescue nil
        lock.release rescue nil
      end
    ensure
      db.close
      peer.close
      File.delete?(path)
      File.delete?("#{path}-wal")
      File.delete?("#{path}-shm")
    end
  end

  it "still migrates a database this binary is ahead of" do
    path = File.tempname("gori-romig-old", ".db")
    url = "sqlite3:#{path}?journal_mode=wal&busy_timeout=1"
    db = DB.open(url)
    begin
      # An unmigrated file stands in for one an older gori wrote: `user_version` is behind, so
      # the fast exit must NOT be taken. Read-only is about not competing for the writer slot,
      # not about refusing to open — a schema this build cannot read is the worse failure.
      db.scalar("PRAGMA user_version").as(Int64).to_i.should eq(0)
      Gori::Store::Schema.migrate!(db, read_only: true)
      db.scalar("PRAGMA user_version").as(Int64).to_i.should eq(Gori::Store::Schema::VERSION)
      db.scalar("SELECT COUNT(*) FROM flows").as(Int64).should eq(0)
    ensure
      db.close
      File.delete?(path)
      File.delete?("#{path}-wal")
      File.delete?("#{path}-shm")
    end
  end
end

describe "a read-only Gori::Store" do
  it "reads normally, persists nothing, and leaves the write lock alone" do
    path = File.tempname("gori-ro", ".db")
    url = "sqlite3:#{path}?journal_mode=wal&busy_timeout=1"
    seed = DB.open(url)
    Gori::Store::Schema.migrate!(seed)
    writer = Gori::Store.new(seed, nil)
    writer.insert_flow(capture(1)).should be > 0
    writer.flush
    close_within(writer, 20.seconds).should be_true

    store = Gori::Store.new(DB.open(url), nil, read_only: true)
    begin
      store.read_only?.should be_true
      store.count.should eq(1) # reads are unaffected — that is the whole point of the mode

      # Writes take the same path a closing store gives them: answered with the caller's
      # degradation value, never persisted, and above all never parked on a reply that no
      # writer fiber exists to send.
      store.insert_flow(capture(2)).should eq(0_i64)
      store.flush # must not hang: `index_pending!` has no writer to round-trip through either
      store.count.should eq(1)

      # And the reason the mode exists (#752): this process is not holding SQLite's one writer
      # slot, so the gori actually capturing into this project can still take it.
      peer = DB.open(url)
      begin
        lock = peer.checkout
        lock.exec("BEGIN IMMEDIATE")
        lock.exec("ROLLBACK")
        lock.release
      ensure
        peer.close
      end

      # It also cannot DRAIN the FTS backlog, and `index_pending!` says so by not moving it —
      # the surfaces that query that index have to consult `read_only?` rather than trust a
      # drain that silently did nothing (MCP's list_history/list_sitemap refuse with
      # FTS_BACKLOG). Dirty the row from outside, since this store cannot.
      seed2 = DB.open(url)
      begin
        seed2.exec("UPDATE flows SET fts_dirty = 1")
      ensure
        seed2.close
      end
      store.fts_backlog.should be > 0
      store.index_pending!.should eq(0)
      store.fts_backlog.should be > 0 # unchanged: nothing here can index it

      close_within(store, 20.seconds).should be_true
    ensure
      close_within(store, 10.seconds) # idempotent; covers an example that failed before the assert
      File.delete?(path)
      File.delete?("#{path}-wal")
      File.delete?("#{path}-shm")
    end
  end

  it "pins PRAGMA query_only so a forgotten write cannot take the WAL lock" do
    path = File.tempname("gori-ro-qo", ".db")
    url = "sqlite3:#{path}?journal_mode=wal&busy_timeout=1"
    seed = DB.open(url)
    begin
      Gori::Store::Schema.migrate!(seed)
    ensure
      seed.close
    end
    store = Gori::Store.open(path, read_only: true)
    begin
      expect_raises(DB::Error | SQLite3::Exception) do
        store.@db.exec("CREATE TABLE query_only_probe (id INTEGER)")
      end
      close_within(store, 20.seconds).should be_true
    ensure
      close_within(store, 10.seconds)
      delete_db_files(path)
    end
  end
end

describe "Gori::Store background FTS indexing" do
  it "does not idle-drain when background_index is off" do
    path = File.tempname("gori-no-idle", ".db")
    url = "sqlite3:#{path}?journal_mode=wal&busy_timeout=1"
    db = DB.open(url)
    Gori::Store::Schema.migrate!(db)
    store = Gori::Store.new(db, nil, background_index: false)
    begin
      store.insert_flow(capture(1)).should be > 0
      store.fts_backlog.should be > 0
      # Several idle ticks would have drained this if the flag were on (FAST is 5 ms).
      sleep 50.milliseconds
      store.fts_backlog.should be > 0
      store.index_pending!.should be > 0
      store.fts_backlog.should eq(0)
      close_within(store, 20.seconds).should be_true
    ensure
      close_within(store, 10.seconds)
      File.delete?(path)
      File.delete?("#{path}-wal")
      File.delete?("#{path}-shm")
    end
  end

  it "pause_background_index stops the idle drain on a live store" do
    path = File.tempname("gori-pause-idle", ".db")
    url = "sqlite3:#{path}?journal_mode=wal&busy_timeout=1"
    db = DB.open(url)
    Gori::Store::Schema.migrate!(db)
    store = Gori::Store.new(db, nil)
    begin
      store.pause_background_index
      store.insert_flow(capture(1)).should be > 0
      sleep 50.milliseconds
      store.fts_backlog.should be > 0
      close_within(store, 20.seconds).should be_true
    ensure
      close_within(store, 10.seconds)
      File.delete?(path)
      File.delete?("#{path}-wal")
      File.delete?("#{path}-shm")
    end
  end
end
