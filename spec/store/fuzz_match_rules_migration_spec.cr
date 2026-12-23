require "../spec_helper"

# Schema V60 adds `fuzz_runs.match_rules`: whether a saved run judged its responses at all. A run
# saved before the column does not know, and its counters cannot say: `matched == sent` is what a
# run with no rule leaves and what a rule every response met leaves too. So it stays NULL.

describe "fuzz match rules schema V60" do
  it "leaves an older run unrecorded, and records a new one either way" do
    path = File.tempname("gori-fuzz-v60", ".db")
    store = Gori::Store.open(path)
    legacy = begin
      store.insert_fuzz_run(nil, "http://legacy", "sniper", 3_i64)
    ensure
      store.close
    end
    DB.open("sqlite3:#{path}") do |raw|
      raw.exec("ALTER TABLE fuzz_runs DROP COLUMN match_rules")
      raw.exec("PRAGMA user_version = 59")
    end

    store = Gori::Store.open(path)
    begin
      store.@db.scalar("PRAGMA user_version").as(Int64).should eq(Gori::Store::Schema::VERSION.to_i64)
      store.get_fuzz_run(legacy).not_nil!.match_rules.should be_nil
      {true, false, nil}.each do |rules|
        id = store.insert_fuzz_run(nil, "http://new", "sniper", 1_i64, match_rules: rules)
        store.get_fuzz_run(id).not_nil!.match_rules.should eq(rules)
      end
    ensure
      store.close
      {"", "-wal", "-shm", ".open.lock"}.each { |tail| File.delete?("#{path}#{tail}") }
    end
  end
end
