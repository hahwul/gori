require "../spec_helper"

# Schema V56 adds `http3` to the four saved-session tables and to `fuzz_runs` (#825). An
# older row has no such column and reads back as "not HTTP/3", on the `http2` it was saved with.

private TABLES = Gori::Store::Schema::V56_TABLES

private def build_v55_db(path : String) : DB::Database
  db = DB.open("sqlite3:#{path}?journal_mode=wal&busy_timeout=5000")
  Gori::Store::Schema::MIGRATIONS[0...55].each do |statements|
    statements.each { |sql| db.exec(sql) }
  end
  db.exec("PRAGMA user_version = 55")
  db
end

private def drop_db(path : String) : Nil
  {"", "-wal", "-shm", ".open.lock"}.each { |ext| File.delete?("#{path}#{ext}") }
end

private def http3_columns(store : Gori::Store) : Array(String)
  TABLES.select do |table|
    store.@db.query_one?("SELECT 1 FROM pragma_table_info(?) WHERE name = 'http3'", table, as: Int64)
  end
end

describe "http3 column schema V56" do
  it "migrates a V55 project, keeping each saved session on the protocol it had" do
    path = File.tempname("gori-http3-v56", ".db")
    db = build_v55_db(path)
    begin
      db.exec("INSERT INTO repeaters (created_at, updated_at, target, request, http2, auto_content_length, position) " \
              "VALUES (1, 1, 'https://old.test', X'474554', 1, 1, 0)")
      db.exec("INSERT INTO fuzz_sessions (created_at, updated_at, target, template, http2, config, position) " \
              "VALUES (1, 1, 'https://old.test', 'GET / HTTP/1.1', 0, '{}', 0)")
      db.exec("INSERT INTO fuzz_runs (created_at, target, mode, sent, matched, status, http2) " \
              "VALUES (1, 'https://old.test', 'sniper', 1, 1, 'done', 1)")
    ensure
      db.close
    end

    store = Gori::Store.open(path)
    begin
      http3_columns(store).should eq(TABLES)
      tab = store.repeaters.first
      tab.http2?.should be_true
      tab.http3?.should be_false
      session = store.fuzz_sessions.first
      session.http2?.should be_false
      session.http3?.should be_false
      run = store.fuzz_runs.first
      run.http2?.should be_true
      run.http3?.should be_false
    ensure
      store.close
      drop_db(path)
    end
  end

  it "is replay-safe on a project that already has the columns" do
    path = File.tempname("gori-http3-v56-replay", ".db")
    Gori::Store.open(path).close
    DB.open("sqlite3:#{path}") { |db| db.exec("PRAGMA user_version = 55") }
    store = Gori::Store.open(path)
    begin
      store.@db.scalar("PRAGMA user_version").as(Int64).should eq(Gori::Store::Schema::VERSION.to_i64)
      http3_columns(store).should eq(TABLES)
    ensure
      store.close
      drop_db(path)
    end
  end

  # A wound-back project that got only SOME of the columns before it stopped: each table is
  # checked on its own, so the rest are added without tripping on the ones already there.
  it "adds the column only to the tables that lack it" do
    path = File.tempname("gori-http3-v56-partial", ".db")
    db = build_v55_db(path)
    begin
      db.exec("ALTER TABLE repeaters ADD COLUMN http3 INTEGER NOT NULL DEFAULT 0")
      db.exec("ALTER TABLE fuzz_runs ADD COLUMN http3 INTEGER NOT NULL DEFAULT 0")
    ensure
      db.close
    end
    store = Gori::Store.open(path)
    begin
      http3_columns(store).should eq(TABLES)
    ensure
      store.close
      drop_db(path)
    end
  end

  it "round-trips http3 on a Repeater tab, through insert and update" do
    with_store do |store|
      id = store.insert_repeater("https://h3.test", "GET / HTTP/3\r\n\r\n".to_slice, false, true, nil, 0, http3: true)
      tab = store.get_repeater(id).not_nil!
      tab.http3?.should be_true
      tab.http2?.should be_false
      store.repeaters.find!(&.id.==(id)).http3?.should be_true

      store.update_repeater(id, "https://h3.test", "GET / HTTP/2\r\n\r\n".to_slice, true, true)
      back = store.get_repeater(id).not_nil!
      back.http3?.should be_false
      back.http2?.should be_true

      store.update_repeater(id, "https://h3.test", "GET / HTTP/3\r\n\r\n".to_slice, false, true, http3: true)
      store.get_repeater(id).not_nil!.http3?.should be_true
    end
  end

  it "round-trips http3 on Fuzzer, Miner and Sequencer sessions" do
    with_store do |store|
      fuzz = store.insert_fuzz_session("https://h3.test", "GET /§a§ HTTP/3\r\n\r\n", false, nil, "{}", nil, 0, http3: true)
      store.get_fuzz_session(fuzz).not_nil!.http3?.should be_true
      store.fuzz_sessions.first.http3?.should be_true
      store.update_fuzz_session(fuzz, "https://h3.test", "GET / HTTP/1.1\r\n\r\n", false, nil, "{}")
      store.get_fuzz_session(fuzz).not_nil!.http3?.should be_false

      request = "GET / HTTP/3\r\n\r\n".to_slice
      miner = store.insert_miner_session("https://h3.test", request, false, nil, "{}", nil, 0, http3: true)
      store.get_miner_session(miner).not_nil!.http3?.should be_true
      store.miner_sessions.first.http3?.should be_true
      store.update_miner_session(miner, "https://h3.test", request, true, nil, "{}")
      store.get_miner_session(miner).not_nil!.http3?.should be_false

      sequencer = store.insert_sequencer_session("https://h3.test", request, false, nil, "{}", nil, 0, http3: true)
      store.sequencer_sessions.first.http3?.should be_true
      store.update_sequencer_session(sequencer, "https://h3.test", request, false, nil, "{}", http3: true)
      store.sequencer_sessions.first.http3?.should be_true
    end
  end

  it "records a fuzz run's transport and labels it H3" do
    with_store do |store|
      id = store.insert_fuzz_run(nil, "https://h3.test", "sniper", 3_i64, http3: true)
      run = store.get_fuzz_run(id).not_nil!
      run.http3?.should be_true
      run.http2?.should be_false
      run.proto_label.should eq("H3")
      store.fuzz_runs.find!(&.id.==(id)).http3?.should be_true

      h2 = store.insert_fuzz_run(nil, "https://h2.test", "sniper", 3_i64, http2: true)
      store.get_fuzz_run(h2).not_nil!.proto_label.should eq("H2")
    end
  end

  # An archive carries the column, so a project exported from a session on HTTP/3 imports as one.
  it "carries http3 through a project archive" do
    with_store do |store|
      store.insert_repeater("https://h3.test", "GET / HTTP/3\r\n\r\n".to_slice, false, true, nil, 0, http3: true)
      Gori::ProjectArchive::INT32_COLUMNS["repeaters"].should contain("http3")
      %w[fuzz_sessions miner_sessions sequencer_sessions].each do |table|
        Gori::ProjectArchive::INT32_COLUMNS[table].should contain("http3")
      end
    end
  end
end
