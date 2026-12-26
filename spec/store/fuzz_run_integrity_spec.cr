require "../spec_helper"
require "file_utils"

private def with_two_fuzz_stores(&)
  path = File.tempname("gori-fuzz-integrity", ".db")
  url = "sqlite3:#{path}?journal_mode=wal&busy_timeout=5000"
  first_db = DB.open(url)
  Gori::Store::Schema.migrate!(first_db)
  second_db = DB.open(url)
  first = Gori::Store.new(first_db, nil, background_index: false)
  second = Gori::Store.new(second_db, nil, background_index: false)
  begin
    yield first, second
  ensure
    first.close
    second.close
    File.delete?(path)
    File.delete?("#{path}-wal")
    File.delete?("#{path}-shm")
  end
end

private def integrity_row(idx : Int64 = 0_i64) : Gori::Store::FuzzResultWrite
  Gori::Store::FuzzResultWrite.new(idx, %(["x"]), nil, 200, 1_i64, 1, 1, 1_i64,
    nil, false, false, nil)
end

describe "Gori::Store fuzz parent/status transactions" do
  it "refuses an unknown or concurrently deleted session parent" do
    with_two_fuzz_stores do |first, second|
      first.insert_fuzz_run(99_999_i64, "http://missing", "sniper", 1_i64).should eq(0_i64)

      session = first.insert_fuzz_session("http://gone", "GET / HTTP/1.1\r\n\r\n",
        false, nil, "{}", nil, 0)
      second.delete_fuzz_session(session).should be_true
      first.insert_fuzz_run(session, "http://gone", "sniper", 1_i64).should eq(0_i64)
      first.fuzz_run_count.should eq(0_i64)
    end
  end

  it "refuses result batches after another Store finishes or deletes the run" do
    with_two_fuzz_stores do |first, second|
      first.insert_fuzz_results(99_999_i64, [integrity_row]).should be_false
      first.insert_fuzz_results(99_999_i64, [] of Gori::Store::FuzzResultWrite).should be_false
      first.insert_fuzz_result(99_999_i64, 0_i64, "[]", 200, 1_i64, 1, 1, 1_i64,
        nil, false, nil).should eq(0_i64)

      run = first.insert_fuzz_run(nil, "http://finished", "sniper", 1_i64)
      second.finish_fuzz_run(run, 0_i64, 0_i64, 0_i64, "done").should be_true
      first.insert_fuzz_results(run, [integrity_row]).should be_false
      first.fuzz_result_count(run).should eq(0_i64)

      doomed = first.insert_fuzz_run(nil, "http://deleted", "sniper", 1_i64)
      second.delete_fuzz_run_result(doomed, allow_active: true).deleted?.should be_true
      first.insert_fuzz_results(doomed, [integrity_row]).should be_false
      first.fuzz_result_count(doomed).should eq(0_i64)
    end
  end

  it "refuses session deletion until the active child commits terminal status" do
    with_two_fuzz_stores do |first, second|
      session = first.insert_fuzz_session("http://active", "GET / HTTP/1.1\r\n\r\n",
        false, nil, "{}", nil, 0)
      run = first.insert_fuzz_run(session, "http://active", "sniper", 1_i64)
      first.insert_fuzz_results(run, [integrity_row]).should be_true

      second.delete_fuzz_session(session).should be_false
      first.get_fuzz_session(session).should_not be_nil
      first.get_fuzz_run(run).should_not be_nil
      first.fuzz_result_count(run).should eq(1_i64)

      second.finish_fuzz_run(run, 1_i64, 0_i64, 0_i64, "done").should be_true
      second.delete_fuzz_session(session).should be_true
      first.get_fuzz_session(session).should be_nil
      first.get_fuzz_run(run).should be_nil
      first.fuzz_result_count(run).should eq(0_i64)
    end
  end

  it "cleans a temporary run in bounded committed batches" do
    with_two_fuzz_stores do |first, _second|
      run = first.insert_fuzz_run(nil, "http://cleanup", "sniper", 5_i64, status: "saving")
      other = first.insert_fuzz_run(nil, "http://other", "sniper", 1_i64)
      first.insert_fuzz_results(other, [integrity_row]).should be_true
      rows = [4_i64, 2_i64, 0_i64, 2_i64, 1_i64].map_with_index do |idx, i|
        Gori::Store::FuzzResultWrite.new(idx, %(["p#{i}"]), nil, 200, 100_i64,
          1, 1, 1_i64, nil, false, false, nil, Bytes.new(100, i.to_u8))
      end
      first.insert_fuzz_results(run, rows).should be_true
      first.finish_fuzz_run(run, 5_i64, 0_i64, 0_i64, "done").should be_true

      batch = first.cleanup_fuzz_run_batch(run, row_limit: 2, byte_limit: 10_000_i64)
      batch.ok.should be_true
      batch.done.should be_false
      batch.deleted_results.should eq(2_i64)
      first.get_fuzz_run(run).should_not be_nil
      first.fuzz_result_count(run).should eq(3_i64)
      first.fuzz_result_summaries(run).map(&.idx).should eq([2_i64, 2_i64, 4_i64])

      batch = first.cleanup_fuzz_run_batch(run, row_limit: 2, byte_limit: 250_i64)
      batch.ok.should be_true
      batch.done.should be_false
      batch.deleted_results.should eq(1_i64)
      first.get_fuzz_result(run, 2_i64).not_nil!.request.should eq(Bytes.new(100, 3_u8))

      last = first.cleanup_fuzz_run_batch(run, row_limit: 2, byte_limit: 10_000_i64)
      last.ok.should be_true
      last.done.should be_true
      last.deleted_results.should eq(2_i64)
      first.get_fuzz_run(run).should be_nil
      first.fuzz_result_count(run).should eq(0_i64)
      first.fuzz_result_count(other).should eq(1_i64)
    end
  end

  it "counts multibyte text toward a temporary run's cleanup byte limit" do
    with_two_fuzz_stores do |first, _second|
      run = first.insert_fuzz_run(nil, "http://cleanup", "sniper", 2_i64)
      rows = Array.new(2) do |i|
        Gori::Store::FuzzResultWrite.new(i.to_i64, %(["가가"]), nil, 200, 1_i64,
          1, 1, 1_i64, nil, false, false, nil)
      end
      first.insert_fuzz_results(run, rows).should be_true
      first.finish_fuzz_run(run, 2_i64, 0_i64, 0_i64, "done").should be_true

      batch = first.cleanup_fuzz_run_batch(run, row_limit: 2, byte_limit: 270_i64)
      batch.ok.should be_true
      batch.deleted_results.should eq(1_i64)
      batch.done.should be_false
      first.fuzz_result_summaries(run).map(&.idx).should eq([1_i64])
    end
  end

  # One statement for all of them held the writer, and capture behind it, for the whole delete.
  it "deletes a run at once and its results in batches another write gets between" do
    with_store do |store|
      runs = Array.new(2) { store.insert_fuzz_run(nil, "http://h", "sniper", 5000_i64) }
      runs.each { |run| store.insert_fuzz_results(run, Array.new(5000) { |i| integrity_row(i.to_i64) }) }
      result = store.delete_fuzz_run_result(runs[0], allow_active: true, later: true)
      {result.deleted?, result.deleted_results}.should eq({true, 5000_i64})
      store.get_fuzz_run(runs[0]).should be_nil
      # Answered between two batches.
      store.set_fuzz_session_name(1_i64, "x")
      store.fuzz_result_count(runs[0]).should be > 0
      200.times { store.fuzz_result_count(runs[0]) == 0 ? break : sleep(5.milliseconds) }
      store.fuzz_result_count(runs[0]).should eq(0)
      store.fuzz_result_count(runs[1]).should eq(5000)
    end
  end

  it "takes what a crash left of an earlier delete with the next one" do
    with_store do |store|
      runs = Array.new(3) { store.insert_fuzz_run(nil, "http://h", "sniper", 3000_i64) }
      runs.each { |run| store.insert_fuzz_results(run, Array.new(3000) { |i| integrity_row(i.to_i64) }) }
      session = store.insert_fuzz_session("http://h", "GET / HTTP/1.1\r\n\r\n", false, nil, "{}", nil, 0)
      store.@db.exec("DELETE FROM fuzz_runs WHERE id = ?", runs[1])
      store.delete_fuzz_session(session).should be_true
      runs.map { |run| store.fuzz_result_count(run) }.should eq([3000, 0, 3000])

      store.@db.exec("DELETE FROM fuzz_runs WHERE id = ?", runs[2])
      store.delete_fuzz_run_result(runs[0], allow_active: true).deleted_results.should eq(3000)
      runs.map { |run| store.fuzz_result_count(run) }.should eq([0, 0, 0])
    end
  end

  # Whoever quits right after a delete left the rest of the bodies in the project file.
  it "finishes before its store closes" do
    dir = File.tempname("gori-reap")
    Dir.mkdir_p(dir)
    path = File.join(dir, "gori.db")
    begin
      store = Gori::Store.open(path)
      run = store.insert_fuzz_run(nil, "http://h", "sniper", 20_000_i64)
      store.insert_fuzz_results(run, Array.new(20_000) { |i| integrity_row(i.to_i64) })
      store.delete_fuzz_run_result(run, allow_active: true, later: true).deleted?.should be_true
      Fiber.yield
      store.fuzz_result_count(run).should be > 0
      store.close
      DB.open("sqlite3:#{path}", &.scalar("SELECT COUNT(*) FROM fuzz_results")).should eq(0)
    ensure
      store.try(&.close)
      FileUtils.rm_rf(dir)
    end
  end

  it "waits only a moment for another process's lock once it is told to hurry" do
    dir = File.tempname("gori-hurry")
    Dir.mkdir_p(dir)
    path = File.join(dir, "gori.db")
    store = Gori::Store.open(path)
    begin
      DB.open("sqlite3:#{path}") do |db|
        db.using_connection do |peer|
          peer.exec("BEGIN IMMEDIATE")
          store.hurry
          started = Time.instant
          store.insert_fuzz_run(nil, "http://h", "sniper", 1_i64) rescue nil
          (Time.instant - started).should be < 3.seconds
          peer.exec("ROLLBACK")
        end
      end
      store.insert_fuzz_run(nil, "http://h", "sniper", 1_i64).should be > 0
    ensure
      store.close
      FileUtils.rm_rf(dir)
    end
  end
end

# The restore read every kept body of a run to show the 64 MB its window holds.
describe "Gori::Store#fuzz_result_tail" do
  it "counts the last rows that fit, by the bytes they keep" do
    with_store do |store|
      run = store.insert_fuzz_run(nil, "http://h", "sniper", 10_i64)
      rows = Array.new(10) do |i|
        Gori::Store::FuzzResultWrite.new(i.to_i64, %(["x"]), nil, 200, 1_i64, 1, 1, 1_i64, nil, false, false, nil,
          response_body: Bytes.new(i == 8 ? 5000 : 100))
      end
      store.insert_fuzz_results(run, rows)
      store.fuzz_result_tail(run, 5000, 1_000_000_i64).should eq(10)
      store.fuzz_result_tail(run, 3, 1_000_000_i64).should eq(3)
      # Rows 9, 7, 6 and the one too large to hold at all, which costs the window nothing.
      store.fuzz_result_tail(run, 5000, 300_i64).should eq(4)
      store.fuzz_result_tail(run, 5000, 5150_i64).should eq(2)
      store.fuzz_result_tail(run + 1, 5000, 300_i64).should eq(0)
    end
  end
end
