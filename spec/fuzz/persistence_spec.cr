require "../spec_helper"

private def with_persistence_store(&)
  path = File.tempname("gori-fuzz-persistence", ".db")
  store = Gori::Store.open(path, retention_flows: 0, background_index: false)
  begin
    yield store
  ensure
    store.close
    File.delete?(path)
    File.delete?("#{path}-wal")
    File.delete?("#{path}-shm")
    File.delete?("#{path}.open.lock")
  end
end

private def with_contended_persistence_store(&)
  path = File.tempname("gori-fuzz-persistence-locked", ".db")
  url = "sqlite3:#{path}?journal_mode=wal&busy_timeout=1000"
  db = DB.open(url)
  Gori::Store::Schema.migrate!(db)
  store = Gori::Store.new(db, nil, background_index: false)
  peer = DB.open(url)
  begin
    yield store, peer
  ensure
    store.close
    peer.close rescue nil
    File.delete?(path)
    File.delete?("#{path}-wal")
    File.delete?("#{path}-shm")
  end
end

private def persistence_result(idx : Int64, request : Bytes? = nil,
                               body : Bytes? = nil) : Gori::Fuzz::Result
  Gori::Fuzz::Result.new(idx, ["p#{idx}"], nil, 200, (body.try(&.size) || 0).to_i64, 1, 1,
    10_i64, nil, false, false, nil, Bytes[0x48, 0x00], body, request)
end

describe Gori::Fuzz::Persistence do
  it "persists and rebuilds a full engine result without normalizing bytes" do
    with_persistence_store do |store|
      meta = Gori::Fuzz::SavedRunMeta.new(nil, "https://example.test", "sniper", 1_i64,
        created_at: 77_i64, http2: true, sni: "edge.example.test", tls_preset: "chrome",
        surface: "cli", source_ref: "fz_1")
      saved = Gori::Fuzz::Persistence.new(store, meta, batch_size: 1)
      result = Gori::Fuzz::Result.new(
        3_i64, [String.new(Bytes[0xff])], 0, 200, 2_i64, 1, 1, 99_i64, nil, true, true, "hit",
        Bytes[0x48, 0x00], Bytes[0xff, 0x00], Bytes[0x47, 0xff], true,
        "transform failed", 7, "denied", true, 2, Bytes[0x47, 0xfe],
        ws_close_code: 1008, ws_frames_in: 5, shape: -0x1234_5678_9abc_def0_i64)

      saved.append(result).should be_true
      saved.finish(1_i64, 1_i64, 2_i64, "done", 88_i64).should be_true
      saved.written.should eq(1_i64)

      row = store.get_fuzz_result(saved.run_id, 3_i64).not_nil!
      rebuilt = Gori::Fuzz::Persistence.result(row)
      rebuilt.index.should eq(3_i64)
      rebuilt.payloads.first.to_slice.should eq(Bytes[0xff])
      rebuilt.position.should eq(0)
      rebuilt.request.should eq(Bytes[0x47, 0xff])
      rebuilt.wire.should eq(Bytes[0x47, 0xfe])
      rebuilt.body.should eq(Bytes[0xff, 0x00])
      rebuilt.incomplete?.should be_true
      rebuilt.retried?.should be_true
      rebuilt.timed_out?.should be_true
      rebuilt.resent_count.should eq(2)
      rebuilt.grpc_status.should eq(7)
      rebuilt.ws_close_code.should eq(1008)
      # The shape fingerprint (#1351) — signed, since it is the FNV-1a 64 bits — through every
      # projection, and the preview's trailing LENGTH() reads still land on their own columns.
      rebuilt.shape.should eq(-0x1234_5678_9abc_def0_i64)
      store.get_fuzz_result_summary(saved.run_id, 3_i64).not_nil!.shape.should eq(-0x1234_5678_9abc_def0_i64)
      preview = store.get_fuzz_result_preview(saved.run_id, 3_i64, 16, 16, 16, 16).not_nil!
      preview.row.shape.should eq(-0x1234_5678_9abc_def0_i64)
      preview.request_size.should eq(2)
      preview.wire_size.should eq(2)
    end
  end

  it "uses the fixed row and byte transaction ceilings" do
    Gori::Fuzz::Persistence::BATCH_SIZE.should eq(128)
    Gori::Fuzz::Persistence::BATCH_BYTES.should eq(8_i64 * 1024 * 1024)
    Gori::Fuzz::Persistence::MAX_QUEUED_BATCHES.should eq(4)

    row = Gori::Store::FuzzResultWrite.new(1_i64, %(["é"]), nil, 200, 1_i64, 1, 1,
      1_i64, "err", false, false, "x", Bytes[0xff], Bytes[0x01, 0x02], Bytes.empty,
      chain_error: "chain", grpc_message: "denied", wire: Bytes[0xfe])
    expected = Gori::Fuzz::Persistence::ROW_METADATA_BYTES + row.payloads.bytesize +
               "err".bytesize + "x".bytesize + 1 + 2 + 0 + "chain".bytesize +
               "denied".bytesize + 1
    Gori::Fuzz::Persistence.row_bytes(row).should eq(expected)
  end

  it "writes a row over the byte ceiling alone and keeps following rows" do
    with_persistence_store do |store|
      saved = Gori::Fuzz::Persistence.new(store,
        Gori::Fuzz::SavedRunMeta.new(nil, "http://large.test", "sniper", 2_i64),
        batch_bytes: 256_i64)
      oversized = persistence_result(0_i64, Bytes.new(400, 0xff_u8), Bytes[0x00])

      Gori::Fuzz::Persistence.row_bytes(Gori::Fuzz::Persistence.write_row(oversized))
        .should be > 256_i64
      saved.append(oversized).should be_true
      saved.append(persistence_result(1_i64, Bytes[0x47])).should be_true
      saved.finish(2_i64, 0_i64, 0_i64, "done").should be_true
      fuzz_result_page(store, saved.run_id).map(&.idx).should eq([0_i64, 1_i64])
    end
  end

  # It refused the fifth batch, and the run's save failed whenever responses came in faster
  # than the disk took them: 100 answers of 2 MB kept 32 rows.
  it "waits for a slot when all four batch slots are occupied, and keeps every row" do
    with_persistence_store do |store|
      saved = Gori::Fuzz::Persistence.new(store,
        Gori::Fuzz::SavedRunMeta.new(nil, "http://busy.test", "sniper", 40_i64),
        batch_size: 1)

      40.times { |i| saved.append(persistence_result(i.to_i64)).should be_true }
      saved.finish(40_i64, 0_i64, 0_i64, "done").should be_true
      saved.error.should be_nil
      saved.written.should eq(40_i64)
      fuzz_result_page(store, saved.run_id).map(&.idx).should eq((0_i64...40_i64).to_a)
      store.get_fuzz_run(saved.run_id).not_nil!.status.should eq("done")
    end
  end

  # Closing the tab aborts the run while its fiber waits for a slot.
  it "queues a waiting batch once when another fiber aborts the run" do
    with_persistence_store do |store|
      saved = Gori::Fuzz::Persistence.new(store,
        Gori::Fuzz::SavedRunMeta.new(nil, "http://closed.test", "sniper", 200_i64),
        batch_size: 1)
      accepted = [] of Bool
      done = Channel(Nil).new
      spawn do
        200.times { |i| accepted << saved.append(persistence_result(i.to_i64)) }
        done.send(nil)
      end
      until accepted.size > 0
        Fiber.yield
      end
      waiting = accepted.size # the row it is holding, for want of a slot
      waiting.should be < 200
      saved.abort
      done.receive

      accepted.last.should be_false
      fuzz_result_page(store, saved.run_id).map(&.idx).should eq((0_i64..waiting.to_i64).to_a)
    end
  end

  # The spool of a closing tab: its rows are deleted next, and the Runner is waiting.
  it "drops the queued batches on close(discard: true), and writes them otherwise" do
    written = [true, false].map do |discard|
      rows = -1_i64
      with_persistence_store do |store|
        saved = Gori::Fuzz::Persistence.new(store,
          Gori::Fuzz::SavedRunMeta.new(nil, "http://closing.test", "sniper", 4_i64),
          batch_size: 1)
        4.times { |i| saved.append(persistence_result(i.to_i64)).should be_true }
        saved.close(discard: discard).should be_true
        rows = store.fuzz_result_count(saved.run_id)
      end
      rows
    end
    written[0].should be < 4
    written[1].should eq(4)
  end

  it "does not wait on a locked SQLite writer from live append" do
    with_contended_persistence_store do |store, peer|
      saved = Gori::Fuzz::Persistence.new(store,
        Gori::Fuzz::SavedRunMeta.new(nil, "http://locked.test", "sniper", 1_i64),
        batch_size: 1)
      lock = peer.checkout
      lock.exec("BEGIN IMMEDIATE")
      begin
        started = Time.instant
        saved.append(persistence_result(0_i64)).should be_true
        (Time.instant - started).should be < 50.milliseconds
      ensure
        lock.exec("ROLLBACK")
        lock.release
      end
      saved.finish(1_i64, 0_i64, 0_i64, "done").should be_true
    end
  end

  it "under keep: interesting stores only the interesting rows while the counters stay whole-run" do
    with_persistence_store do |store|
      saved = Gori::Fuzz::Persistence.new(store,
        Gori::Fuzz::SavedRunMeta.new(nil, "http://keep.test", "sniper", 4_i64, keep: "interesting"))
      saved.keep.should eq(Gori::Fuzz::Keep::Interesting)
      # A bare unmatched row is dropped (accepted, not a failure — the return is true)…
      saved.append(persistence_result(0_i64)).should be_true
      # …while a matched row and an errored row are kept.
      matched = Gori::Fuzz::Result.new(1_i64, ["p1"], nil, 200, 2_i64, 1, 1, 10_i64, nil, true, false, "hit")
      errored = Gori::Fuzz::Result.new(2_i64, ["p2"], nil, nil, 0_i64, 0, 0, 10_i64, "boom", false, false, nil)
      saved.append(matched).should be_true
      saved.append(errored).should be_true
      # The whole-run counters `finish` records are independent of the archive filter.
      saved.finish(3_i64, 1_i64, 1_i64, "done").should be_true
      # 3 sent, 1 kept-as-matched + 1 kept-as-error = 2 rows stored; the unmatched one dropped.
      store.fuzz_result_count(saved.run_id).should eq(2_i64)
      saved.written.should eq(2_i64)
      # The idx of a kept row is its real payload position — the dropped row leaves a gap at 0.
      fuzz_result_page(store, saved.run_id).map(&.idx).should eq([1_i64, 2_i64])
      run = store.get_fuzz_run(saved.run_id).not_nil!
      run.sent.should eq(3_i64)
      run.keep.should eq("interesting")
      run.filtered?.should be_true
    end
  end

  it "records the stop row a condition_met finish names, behind the rows still pending" do
    with_persistence_store do |store|
      saved = Gori::Fuzz::Persistence.new(store,
        Gori::Fuzz::SavedRunMeta.new(nil, "http://stop.test", "sniper", 9_i64))
      3.times { |i| saved.append(persistence_result(i.to_i64)).should be_true }
      # No flush: the stop row is still in the pending batch when `finish` is called, and the
      # Store's existence check has to see it committed ahead of the terminal update.
      saved.finish(3_i64, 0_i64, 0_i64, "condition_met", stop_idx: 2_i64).should be_true
      store.get_fuzz_run(saved.run_id).not_nil!.stop_idx.should eq(2_i64)
    end
  end

  it "records no stop row for a run that did not end condition_met" do
    with_persistence_store do |store|
      stopped = Gori::Fuzz::Persistence.new(store,
        Gori::Fuzz::SavedRunMeta.new(nil, "http://stop.test", "sniper", 9_i64))
      stopped.append(persistence_result(0_i64)).should be_true
      stopped.finish(1_i64, 0_i64, 0_i64, "stopped", stop_idx: 0_i64).should be_true
      store.get_fuzz_run(stopped.run_id).not_nil!.stop_idx.should be_nil

      # A save that failed is `save_failed` whatever verdict the caller passed; its archive is
      # not whole, so it cannot vouch for a stop row either.
      failed = Gori::Fuzz::Persistence.new(store,
        Gori::Fuzz::SavedRunMeta.new(nil, "http://stop.test", "sniper", 9_i64))
      failed.append(persistence_result(0_i64)).should be_true
      failed.abort(reason: "test abort").should be_true
      failed.finish(1_i64, 0_i64, 0_i64, "condition_met", stop_idx: 0_i64).should be_false
      rec = store.get_fuzz_run(failed.run_id).not_nil!
      rec.status.should eq("save_failed")
      rec.stop_idx.should be_nil
    end
  end

  # By size alone a slow run stored nothing for minutes, and lost it all when gori was killed.
  it "stores a row within BATCH_AGE whether or not the batch fills" do
    with_persistence_store do |store|
      saved = Gori::Fuzz::Persistence.new(store,
        Gori::Fuzz::SavedRunMeta.new(nil, "http://slow.test", "sniper", 9_i64))
      saved.append(persistence_result(0_i64)).should be_true
      store.fuzz_result_count(saved.run_id).should eq(0)
      sleep Gori::Fuzz::Persistence::BATCH_AGE + 200.milliseconds
      store.fuzz_result_count(saved.run_id).should eq(1)
      # And again for the batch after it; a finish in between leaves the timer nothing to do.
      saved.append(persistence_result(1_i64)).should be_true
      saved.finish(2_i64, 0_i64, 0_i64, "done").should be_true
      store.fuzz_result_count(saved.run_id).should eq(2)
    end
  end

  # Rows land out of index order, so a reader of a live run pages only what nothing lands below.
  it "says how far the stored rows are final, dropped ones included" do
    with_persistence_store do |store|
      saved = Gori::Fuzz::Persistence.new(store,
        Gori::Fuzz::SavedRunMeta.new(nil, "http://live.test", "sniper", 9_i64, keep: "interesting"), batch_size: 2)
      hit = ->(i : Int64) { Gori::Fuzz::Result.new(i, ["p"], nil, 200, 1_i64, 1, 1, 1_i64, nil, true, false, nil) }
      saved.append(hit.call(1_i64)).should be_true
      saved.append(hit.call(3_i64)).should be_true
      until saved.written == 2
        Fiber.yield
      end
      saved.stored_prefix.should eq(0)                       # 0 is still out
      saved.append(persistence_result(0_i64)).should be_true # not one it keeps
      saved.stored_prefix.should eq(2)
      saved.append(persistence_result(2_i64)).should be_true
      saved.append(hit.call(4_i64)).should be_true
      saved.stored_prefix.should eq(2) # 4 is accepted, and not stored yet
      saved.finish(5_i64, 3_i64, 0_i64, "done").should be_true
      saved.stored_prefix.should eq(5)
      store.fuzz_result_count(saved.run_id, below: 3_i64).should eq(1)
      store.fuzz_result_count(saved.run_id, true, below: 4_i64).should eq(2)
    end
  end

  it "makes finish a FIFO barrier and idempotent" do
    with_persistence_store do |store|
      saved = Gori::Fuzz::Persistence.new(store,
        Gori::Fuzz::SavedRunMeta.new(nil, "http://barrier.test", "sniper", 2_i64))
      saved.append(persistence_result(0_i64)).should be_true
      saved.append(persistence_result(1_i64)).should be_true

      saved.finish(2_i64, 0_i64, 0_i64, "done", 123_i64).should be_true
      store.fuzz_result_count(saved.run_id).should eq(2_i64)
      saved.finish(99_i64, 99_i64, 99_i64, "error", 999_i64).should be_true
      run = store.get_fuzz_run(saved.run_id).not_nil!
      run.sent.should eq(2_i64)
      run.status.should eq("done")
      run.finished_at.should eq(123_i64)
    end
  end

  it "aborts after draining accepted rows and lands save_failed" do
    with_persistence_store do |store|
      saved = Gori::Fuzz::Persistence.new(store,
        Gori::Fuzz::SavedRunMeta.new(nil, "http://abort.test", "sniper", 1_i64))
      saved.append(persistence_result(0_i64)).should be_true

      saved.abort(1_i64, 0_i64, 0_i64, 321_i64).should be_true
      store.fuzz_result_count(saved.run_id).should eq(1_i64)
      run = store.get_fuzz_run(saved.run_id).not_nil!
      run.status.should eq("save_failed")
      run.finished_at.should eq(321_i64)
      saved.abort.should be_true
    end
  end

  # A reopened run said the origin had closed early on an answer gori itself had stopped reading.
  it "keeps what stopped the read when it was gori, in every projection and through a copy" do
    with_persistence_store do |store|
      runs = Array.new(2) { |i| Gori::Fuzz::Persistence.new(store, Gori::Fuzz::SavedRunMeta.new(nil, "http://#{i}.test", "sniper", 1_i64)) }
      capped = Gori::Fuzz::Result.new(0_i64, ["p"], nil, 200, 1_i64, 1, 1, 1_i64, nil, true, true, nil,
        bounded: Gori::Fuzz::Result::CAPPED)
      runs[0].append(capped).should be_true
      runs[0].finish(1_i64, 1_i64, 0_i64, "done").should be_true
      runs[1].append(store.get_fuzz_result(runs[0].run_id, 0_i64).not_nil!).should be_true
      runs[1].finish(1_i64, 1_i64, 0_i64, "done").should be_true
      runs.each do |run|
        Gori::Fuzz::Persistence.result(store.get_fuzz_result(run.run_id, 0_i64).not_nil!).bounded.should eq(Gori::Fuzz::Result::CAPPED)
        store.get_fuzz_result_summary(run.run_id, 0_i64).not_nil!.stopped_by.should eq(Gori::Fuzz::Result::CAPPED)
        store.each_fuzz_result_preview_page(run.run_id, 1, 0_i64, 8, 8, 8, 8) do |preview|
          preview.row.stopped_by.should eq(Gori::Fuzz::Result::CAPPED)
          preview.request_size.should be_nil
        end
      end
    end
  end

  it "copies a Store record field-for-field through the blocking post-run append" do
    with_persistence_store do |store|
      source = Gori::Fuzz::Persistence.new(store,
        Gori::Fuzz::SavedRunMeta.new(nil, "http://source.test", "sniper", 1_i64))
      original = Gori::Fuzz::Result.new(
        7_i64, [String.new(Bytes[0xff])], 2, 206, 3_i64, 2, 1, 55_i64, "partial", true,
        true, "token", Bytes[0x48, 0xff], Bytes[0x00, 0xfe], Bytes[0x47, 0xfd], true,
        "chain", 13, "internal", true, 4, Bytes[0x47, 0xfc],
        ws_close_code: 1002, ws_frames_in: 9, shape: 42_i64)
      source.append(original).should be_true
      source.finish(1_i64, 1_i64, 5_i64, "done").should be_true
      source_record = store.get_fuzz_result(source.run_id, 7_i64).not_nil!

      copy = Gori::Fuzz::Persistence.new(store,
        Gori::Fuzz::SavedRunMeta.new(nil, "http://copy.test", "sniper", 1_i64))
      copy.append(source_record).should be_true
      copy.finish(1_i64, 1_i64, 5_i64, "done").should be_true
      copied = store.get_fuzz_result(copy.run_id, 7_i64).not_nil!

      Gori::Fuzz::Persistence.write_row(copied).should eq(
        Gori::Fuzz::Persistence.write_row(source_record))
    end
  end

  it "answers a terminal waiter if the Store was closed under the worker" do
    path = File.tempname("gori-fuzz-persistence-worker", ".db")
    store = Gori::Store.open(path, retention_flows: 0, background_index: false)
    saved = Gori::Fuzz::Persistence.new(store,
      Gori::Fuzz::SavedRunMeta.new(nil, "http://closed.test", "sniper", 1_i64),
      batch_size: 1)
    saved.append(persistence_result(0_i64)).should be_true
    store.close

    answer = Channel(Bool).new(1)
    spawn { answer.send(saved.finish(1_i64, 0_i64, 0_i64, "done")) }
    receive_within(answer, 5, "persistence terminal failure").should be_false
  ensure
    store.try(&.close)
    if saved_path = path
      File.delete?(saved_path)
      File.delete?("#{saved_path}-wal")
      File.delete?("#{saved_path}-shm")
      File.delete?("#{saved_path}.open.lock")
    end
  end

  it "reports a closed store instead of raising" do
    path = File.tempname("gori-fuzz-persistence-closed", ".db")
    store = Gori::Store.open(path, retention_flows: 0, background_index: false)
    store.close
    saved = Gori::Fuzz::Persistence.new(store,
      Gori::Fuzz::SavedRunMeta.new(nil, "http://example.test", "sniper", 1_i64))
    saved.failed?.should be_true
    saved.run_id.should eq(0_i64)
  ensure
    if saved_path = path
      File.delete?(saved_path)
      File.delete?("#{saved_path}-wal")
      File.delete?("#{saved_path}-shm")
      File.delete?("#{saved_path}.open.lock")
    end
  end
end
