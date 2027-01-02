require "../spec_helper"

# Schema V67 adds `fuzz_results.stopped_by`. An older row never recorded what stopped its read, so
# it stays NULL: "not known", not "the origin".
describe "fuzz results schema V67" do
  it "migrates a V66 project and leaves its rows without a reason" do
    path = File.tempname("gori-fuzz-v67", ".db")
    db = DB.open("sqlite3:#{path}?journal_mode=wal&busy_timeout=5000")
    begin
      install_legacy_schema(db, 66)
      db.exec("INSERT INTO fuzz_runs (created_at, target, mode, sent, matched, status) VALUES (1, 'http://old', 'sniper', 1, 1, 'done')")
      db.exec("INSERT INTO fuzz_results (run_id, idx, payloads, matched, incomplete) VALUES (1, 0, '[\"x\"]', 1, 1)")
    ensure
      db.close
    end
    store = Gori::Store.open(path)
    begin
      store.@db.scalar("PRAGMA user_version").as(Int64).should eq(Gori::Store::Schema::VERSION.to_i64)
      row = store.get_fuzz_result(1_i64, 0_i64).not_nil!
      row.incomplete?.should be_true
      row.stopped_by.should be_nil
      Gori::Fuzz::Persistence.result(row).bounded.should be_nil
    ensure
      store.close
      delete_db_files(path)
    end
  end
end
