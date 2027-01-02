require "db"

module Gori
  class Store
    FUZZ_RUN_COLS = "id, session_id, created_at, finished_at, target, mode, total, sent, matched, errors, status, " \
                    "http2, sni, tls_preset, websocket, surface, source_ref, snapshot_version, keep, stop_idx, extractors, http3, match_rules"
    FUZZ_RESULT_COLS = "id, run_id, idx, payloads, status, length, words, lines, duration_us, error, matched, " \
                       "extracted, request, response_head, response_body, position, incomplete, retried, " \
                       "chain_error, grpc_status, grpc_message, timed_out, resent_count, wire, " \
                       "ws_close_code, ws_frames_in, shape, extracts, stopped_by"
    # Same positional projection as FUZZ_RESULT_COLS, but no captured bytes cross the SQLite
    # boundary. Returning FuzzResultRecord keeps metric-only callers compatible with the full
    # API while the nil byte fields truthfully say this projection did not fetch content.
    FUZZ_RESULT_SCALAR_COLS =
      "id, run_id, idx, payloads, status, length, words, lines, duration_us, error, matched, " \
      "extracted, NULL AS request, NULL AS response_head, NULL AS response_body, position, " \
      "incomplete, retried, chain_error, grpc_status, grpc_message, timed_out, resent_count, " \
      "NULL AS wire, ws_close_code, ws_frames_in, shape, extracts, stopped_by"
    # Same positional record projection, but each BLOB is a SQL-capped prefix followed by its
    # full nullable size. The prefix limits are bound parameters in request/head/body/wire order.
    FUZZ_RESULT_PREVIEW_COLS =
      "id, run_id, idx, payloads, status, length, words, lines, duration_us, error, matched, " \
      "extracted, CASE WHEN request IS NULL THEN NULL WHEN LENGTH(request) = 0 THEN request ELSE substr(request, 1, ?) END, " \
      "CASE WHEN response_head IS NULL THEN NULL WHEN LENGTH(response_head) = 0 THEN response_head ELSE substr(response_head, 1, ?) END, " \
      "CASE WHEN response_body IS NULL THEN NULL WHEN LENGTH(response_body) = 0 THEN response_body ELSE substr(response_body, 1, ?) END, " \
      "position, incomplete, retried, chain_error, grpc_status, grpc_message, timed_out, " \
      "resent_count, CASE WHEN wire IS NULL THEN NULL WHEN LENGTH(wire) = 0 THEN wire ELSE substr(wire, 1, ?) END, " \
      "ws_close_code, ws_frames_in, shape, extracts, stopped_by, LENGTH(request), LENGTH(response_head), " \
      "LENGTH(response_body), LENGTH(wire)"

    def insert_fuzz_run(session_id : Int64?, target : String, mode : String, total : Int64?, *,
                        created_at : Int64 = now_us, status : String = "running",
                        http2 : Bool = false, sni : String? = nil,
                        tls_preset : String? = nil, websocket : Bool = false,
                        surface : String? = nil, source_ref : String? = nil,
                        keep : String = "all", extractors : String? = nil,
                        http3 : Bool = false, match_rules : Bool? = nil) : Int64
      inserted = 0_i64
      committed = exec_task_ok ->(c : DB::Connection) {
        # Checked on the writer connection, inside the transaction that inserts the run. A
        # session deleted by another Store can therefore never gain a new orphan run.
        if session_id.nil? || c.query_one?("SELECT 1 FROM fuzz_sessions WHERE id = ?", session_id,
             as: Int64)
          c.exec("INSERT INTO fuzz_runs (session_id, created_at, target, mode, total, sent, matched, errors, status, http2, sni, tls_preset, websocket, surface, source_ref, snapshot_version, keep, extractors, http3, match_rules) VALUES (?,?,?,?,?,0,0,0,?,?,?,?,?,?,?,1,?,?,?,?)",
            session_id, created_at, target, mode, total, status, http2 ? 1 : 0, sni,
            tls_preset, websocket ? 1 : 0, surface, source_ref, keep, extractors, http3 ? 1 : 0,
            match_rules.try { |on| on ? 1 : 0 })
          inserted = c.scalar("SELECT last_insert_rowid()").as(Int64)
        end
        nil
      }
      committed ? inserted : 0_i64
    end

    # Checked terminal update used by permanent-save surfaces. It succeeds exactly once: only
    # an active run may finish, and true means that one affected row committed.
    #
    # `stop_idx` (issue #1270) is the row the run's `stop_on` tripped on. It is recorded only
    # on a `condition_met` finish and only when that row is in this run's archive, in the same
    # transaction as the status: a `save_failed` or `stopped` run, or a pointer at a row the
    # archive does not hold, stores NULL rather than naming evidence that is not there.
    def finish_fuzz_run(id : Int64, sent : Int64, matched : Int64, errors : Int64,
                        status : String, finished_at : Int64? = now_us, *,
                        stop_idx : Int64? = nil) : Bool
      exec_task_row ->(c : DB::Connection) {
        stop = stop_idx if status == "condition_met"
        if idx = stop
          stop = nil unless c.query_one?("SELECT 1 FROM fuzz_results WHERE run_id = ? AND idx = ? LIMIT 1",
                              id, idx, as: Int64)
        end
        c.exec("UPDATE fuzz_runs SET sent=?, matched=?, errors=?, status=?, finished_at=?, stop_idx=? " \
               "WHERE id=? AND status IN ('running', 'saving')",
          sent, matched, errors, status, finished_at, stop, id)
        nil
      }
    end

    def get_fuzz_run(id : Int64) : FuzzRunRecord?
      @db.query("SELECT #{FUZZ_RUN_COLS} FROM fuzz_runs WHERE id = ?", id) do |rs|
        return read_fuzz_run(rs) if rs.move_next
      end
      nil
    end

    # Newest successfully persisted terminal snapshot for automatic TUI restore. Partial
    # save_failed rows stay visible in explicit history, while active rows may still be
    # receiving result batches and must never be reconstructed as a finished run. Schema-v0
    # snapshots are also explicit-history-only because their result shape is not complete.
    def latest_saved_fuzz_run(session_id : Int64) : FuzzRunRecord?
      @db.query(
        "SELECT #{FUZZ_RUN_COLS} FROM fuzz_runs " \
        "WHERE session_id = ? AND snapshot_version = 1 " \
        "AND status NOT IN ('running', 'saving', 'save_failed') " \
        "ORDER BY id DESC LIMIT 1",
        session_id) do |rs|
        return read_fuzz_run(rs) if rs.move_next
      end
      nil
    end

    def fuzz_runs(session_id : Int64? = nil, limit : Int32? = nil,
                  offset : Int32 = 0) : Array(FuzzRunRecord)
      list = [] of FuzzRunRecord
      sql = String.build do |io|
        io << "SELECT " << FUZZ_RUN_COLS << " FROM fuzz_runs"
        io << " WHERE session_id = ?" if session_id
        io << " ORDER BY id DESC"
        io << " LIMIT ? OFFSET ?" if limit
      end
      args = [] of DB::Any
      args << session_id if session_id
      if n = limit
        args << n
        args << offset
      end
      @db.query(sql, args: args) { |rs| rs.each { list << read_fuzz_run(rs) } }
      list
    end

    # What **Run history** offers a tab: its own session's runs, and those no session owns
    # (`gori run fuzz save`, MCP `save_results`), which are listed nowhere else in the TUI.
    def fuzz_runs_for_tab(session_id : Int64?) : Array(FuzzRunRecord)
      list = [] of FuzzRunRecord
      @db.query("SELECT #{FUZZ_RUN_COLS} FROM fuzz_runs WHERE session_id = ? OR session_id IS NULL ORDER BY id DESC",
        session_id) { |rs| rs.each { list << read_fuzz_run(rs) } }
      list
    end

    def fuzz_run_count(session_id : Int64? = nil) : Int64
      if session_id
        @db.scalar("SELECT COUNT(*) FROM fuzz_runs WHERE session_id = ?", session_id).as(Int64)
      else
        @db.scalar("SELECT COUNT(*) FROM fuzz_runs").as(Int64)
      end
    end

    def insert_fuzz_result(run_id : Int64, idx : Int64, payloads : String, status : Int32?,
                           length : Int64, words : Int32, lines : Int32, duration_us : Int64,
                           error : String?, matched : Bool, extracted : String?,
                           request : Bytes? = nil, response_head : Bytes? = nil,
                           response_body : Bytes? = nil) : Int64
      row = FuzzResultWrite.new(idx, payloads, nil, status, length, words, lines, duration_us,
        error, matched, false, extracted, request, response_head, response_body)
      inserted = 0_i64
      eligible = false
      committed = exec_task_ok ->(c : DB::Connection) {
        eligible = active_fuzz_run?(c, run_id)
        if eligible
          insert_fuzz_result_one(c, run_id, row)
          inserted = c.scalar("SELECT last_insert_rowid()").as(Int64)
        end
        nil
      }
      committed && eligible ? inserted : 0_i64
    end

    # One bounded chunk per writer transaction. Callers choose the chunk size so large saves
    # yield between commits and capture traffic can interleave on the single writer fiber.
    # The parent status check shares that transaction, closing finish/delete races.
    def insert_fuzz_results(run_id : Int64, rows : Array(FuzzResultWrite)) : Bool
      eligible = false
      committed = exec_task_ok ->(c : DB::Connection) {
        eligible = active_fuzz_run?(c, run_id)
        rows.each { |row| insert_fuzz_result_one(c, run_id, row) } if eligible
        nil
      }
      committed && eligible
    end

    # Scalar-only page, collected; all four BLOB fields are nil, so request/response BLOBs never
    # leave SQLite.
    def fuzz_result_summaries(run_id : Int64, limit : Int32 = 200,
                              offset : Int32 = 0,
                              matched_only : Bool = false) : Array(FuzzResultRecord)
      list = [] of FuzzResultRecord
      each_fuzz_result_summary_page(run_id, limit, offset.to_i64, matched_only) { |row| list << row }
      list
    end

    # Stream one explicit page without materializing its BLOBs as an Array. This is the safe
    # seam for MCP content pages and the bounded TUI restore window: OFFSET is resolved by
    # SQLite, and at most the current row's captured bytes are live in Crystal.
    def each_fuzz_result_page(run_id : Int64, limit : Int32, offset : Int64 = 0_i64,
                              matched_only : Bool = false,
                              &block : FuzzResultRecord ->) : Nil
      each_fuzz_result_page_projection(FUZZ_RESULT_COLS, run_id, limit, offset,
        matched_only, nil, &block)
    end

    def each_fuzz_result_summary_page(run_id : Int64, limit : Int32, offset : Int64 = 0_i64,
                                      matched_only : Bool = false, *, below : Int64? = nil,
                                      &block : FuzzResultRecord ->) : Nil
      each_fuzz_result_page_projection(FUZZ_RESULT_SCALAR_COLS, run_id, limit, offset,
        matched_only, below, &block)
    end

    # How many of the run's last rows, `rows` at most, hold `bytes` between them: what a window of
    # that size keeps, so its loader need not read the rest. Sizes only, off the row headers. A
    # row past `bytes` alone counts for nothing, as the window keeps its metrics.
    def fuzz_result_tail(run_id : Int64, rows : Int32, bytes : Int64) : Int64
      held = 0_i64
      count = 0_i64
      @db.query("SELECT COALESCE(OCTET_LENGTH(request), 0) + COALESCE(OCTET_LENGTH(response_head), 0) + " \
                "COALESCE(OCTET_LENGTH(response_body), 0) + COALESCE(OCTET_LENGTH(wire), 0) " \
                "FROM fuzz_results WHERE run_id = ? ORDER BY idx DESC, id DESC LIMIT ?", run_id, rows) do |rs|
        rs.each do
          size = rs.read(Int64)
          held += size if size <= bytes
          break if held > bytes
          count += 1
        end
      end
      count
    end

    # Keyset-paged iterators keep each SQLite read and Crystal allocation bounded even when a
    # saved run has millions of rows. Ordering is the full API's idx order with id as a stable
    # tie-breaker; unlike OFFSET, later pages do not rescan the growing prefix.
    def each_fuzz_result(run_id : Int64, batch_size : Int32 = 1000,
                         matched_only : Bool = false,
                         &block : FuzzResultRecord ->) : Nil
      each_fuzz_result_projection(FUZZ_RESULT_COLS, run_id, batch_size, matched_only, &block)
    end

    def each_fuzz_result_summary(run_id : Int64, batch_size : Int32 = 1000,
                                 matched_only : Bool = false,
                                 &block : FuzzResultRecord ->) : Nil
      each_fuzz_result_projection(FUZZ_RESULT_SCALAR_COLS, run_id, batch_size, matched_only, &block)
    end

    def get_fuzz_result(run_id : Int64, idx : Int64) : FuzzResultRecord?
      get_fuzz_result_projection(FUZZ_RESULT_COLS, run_id, idx)
    end

    # Indexed metrics lookup that does not cross any retained BLOB over the SQLite boundary.
    def get_fuzz_result_summary(run_id : Int64, idx : Int64) : FuzzResultRecord?
      get_fuzz_result_projection(FUZZ_RESULT_SCALAR_COLS, run_id, idx)
    end

    # One bounded content row. Full nullable sizes travel beside SQL-capped byte prefixes so a
    # caller can preserve NULL versus X'' and report truncation without reading the remainder.
    def get_fuzz_result_preview(run_id : Int64, idx : Int64, request_max : Int32,
                                response_head_max : Int32, response_body_max : Int32,
                                wire_max : Int32) : FuzzResultPreview?
      validate_fuzz_preview_limits(request_max, response_head_max, response_body_max, wire_max)
      @db.query("SELECT #{FUZZ_RESULT_PREVIEW_COLS} FROM fuzz_results " \
                "WHERE run_id = ? AND idx = ? ORDER BY id LIMIT 1",
        request_max, response_head_max, response_body_max, wire_max, run_id, idx) do |rs|
        return read_fuzz_result_preview(rs) if rs.move_next
      end
      nil
    end

    def each_fuzz_result_preview_page(run_id : Int64, limit : Int32, offset : Int64,
                                      request_max : Int32, response_head_max : Int32,
                                      response_body_max : Int32, wire_max : Int32,
                                      matched_only : Bool = false, *, below : Int64? = nil,
                                      &block : FuzzResultPreview ->) : Nil
      raise ArgumentError.new("limit must be positive") if limit <= 0
      raise ArgumentError.new("offset must be non-negative") if offset < 0
      validate_fuzz_preview_limits(request_max, response_head_max, response_body_max, wire_max)
      @db.query("SELECT #{FUZZ_RESULT_PREVIEW_COLS} FROM fuzz_results WHERE run_id = ?#{rows_where(matched_only, below)} " \
                "ORDER BY idx, id LIMIT ? OFFSET ?",
        request_max, response_head_max, response_body_max, wire_max, run_id, limit, offset) do |rs|
        rs.each { block.call(read_fuzz_result_preview(rs)) }
      end
    end

    def fuzz_result_count(run_id : Int64, matched_only : Bool = false, *, below : Int64? = nil) : Int64
      @db.scalar("SELECT COUNT(*) FROM fuzz_results WHERE run_id = ?#{rows_where(matched_only, below)}", run_id).as(Int64)
    end

    # Which of a run's rows a page or a count takes. `below` leaves out the indices from there on:
    # those of a live run, where a row may still land before them (`Fuzz::DonePrefix`).
    private def rows_where(matched_only : Bool, below : Int64?) : String
      String.build do |sql|
        sql << " AND matched = 1" if matched_only
        sql << " AND idx < " << below if below
      end
    end

    # Counts for a run-list page in bounded bulk queries (CLI/MCP listings must not issue one
    # SELECT per row). Missing ids simply map to zero at the caller. Chunked below SQLite's
    # common 999-variable limit because CLI list allows a 1,000-run page.
    def fuzz_result_counts(run_ids : Array(Int64)) : Hash(Int64, Int64)
      counts = {} of Int64 => Int64
      run_ids.each_slice(500) do |ids|
        placeholders = Array.new(ids.size, "?").join(',')
        args = ids.map(&.as(DB::Any))
        @db.query("SELECT run_id, COUNT(*) FROM fuzz_results WHERE run_id IN (#{placeholders}) GROUP BY run_id",
          args: args) do |rs|
          rs.each { counts[rs.read(Int64)] = rs.read(Int64) }
        end
      end
      counts
    end

    # Deletion with a typed refusal/failure status and the count of the results that went with it.
    # Status lookup, active-run guard, count and run delete share the writer transaction, so a
    # surface no longer has to race a separate count/status read against another Store.
    #
    # The run is gone with that transaction and nothing lists its rows any more; the rows
    # themselves follow in batches (`reap_fuzz_results`). In one statement 500,000 of them held
    # the writer, and with it capture, for half a second. `later` leaves them to a fiber, for a
    # caller that must not wait.
    def delete_fuzz_run_result(id : Int64, *, allow_active : Bool = false,
                               later : Bool = false) : FuzzRunDeleteResult
      outcome = FuzzRunDeleteStatus::WriteFailed
      deleted_results = 0_i64
      committed = exec_task_ok ->(c : DB::Connection) {
        current = c.query_one?("SELECT status FROM fuzz_runs WHERE id = ?", id, as: String)
        if current.nil?
          outcome = FuzzRunDeleteStatus::NotFound
        elsif !allow_active && current.in?("running", "saving")
          outcome = FuzzRunDeleteStatus::Active
        else
          deleted_results = c.scalar("SELECT COUNT(*) FROM fuzz_results WHERE run_id = ?", id).as(Int64)
          c.exec("DELETE FROM fuzz_runs WHERE id = ?", id)
          outcome = FuzzRunDeleteStatus::Deleted
        end
        nil
      }
      return FuzzRunDeleteResult.new(FuzzRunDeleteStatus::WriteFailed) unless committed
      return FuzzRunDeleteResult.new(outcome) unless outcome.deleted?
      later ? reap_fuzz_results_later : reap_fuzz_results
      FuzzRunDeleteResult.new(outcome, deleted_results)
    end

    # What one transaction of `reap_fuzz_results` deletes at most.
    private REAP_ROWS  = 1024
    private REAP_BYTES = 8_i64 * 1024 * 1024

    # Delete the results whose run is gone, one bounded transaction at a time. That is any run's,
    # so what a crash left of an earlier delete goes with the next one, or when the project opens.
    def reap_fuzz_results : Nil
      gone = nil.as(Int64?)
      loop do
        committed = exec_task_ok(->(c : DB::Connection) {
          if run = gone || Store.orphaned_fuzz_run(c)
            gone = run
            _, remaining = delete_fuzz_result_batch(c, run, REAP_ROWS, REAP_BYTES)
            gone = Store.orphaned_fuzz_run(c) unless remaining
          end
          nil
        }, background: true)
        return unless committed && gone
      end
    end

    @reaping_fuzz_results = false
    @fuzz_results_to_reap = false
    @reaps_before_close = false

    # The same in a fiber of its own, one at a time. A store that closes finishes it first: what
    # the operator deleted must not be in the file they archive or hand on.
    def reap_fuzz_results_later : Nil
      @fuzz_results_to_reap = true
      return if @reaping_fuzz_results
      @reaping_fuzz_results = true
      unless @reaps_before_close
        @reaps_before_close = true
        before_close { reap_fuzz_results if @reaping_fuzz_results }
      end
      spawn(name: "gori-store-fuzz-reaper") do
        while @fuzz_results_to_reap && !closed?
          @fuzz_results_to_reap = false
          reap_fuzz_results
        end
      rescue ex
        ::Log.warn { "store: results of deleted fuzz runs were left for the next delete: #{ex.message}" }
      ensure
        @reaping_fuzz_results = false
      end
    end

    # A run id that results name and `fuzz_runs` does not hold, nil when there is none. Steps
    # through `idx_fuzz_results_run` one run at a time: reading the ids off every row held the
    # thread for 2 s beside a 1.8 GB saved run.
    protected def self.orphaned_fuzz_run(c : DB::Connection) : Int64?
      c.query_one?("WITH RECURSIVE held(id) AS (SELECT MIN(run_id) FROM fuzz_results UNION ALL " \
                   "SELECT (SELECT MIN(run_id) FROM fuzz_results WHERE run_id > held.id) FROM held WHERE held.id IS NOT NULL) " \
                   "SELECT id FROM held WHERE id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM fuzz_runs WHERE fuzz_runs.id = held.id) " \
                   "LIMIT 1", as: Int64)
    end

    # Bounded child cleanup for the private temporary spool: like `reap_fuzz_results`, one small
    # transaction at a time so deleting one completed spool run cannot starve another tab's live
    # persistence queue. The run's row goes last here, with its final batch.
    def cleanup_fuzz_run_batch(id : Int64, row_limit : Int32 = 128,
                               byte_limit : Int64 = 8_i64 * 1024 * 1024, *,
                               allow_active : Bool = false) : FuzzRunCleanupBatch
      raise ArgumentError.new("row_limit must be positive") if row_limit <= 0
      raise ArgumentError.new("byte_limit must be positive") if byte_limit <= 0
      outcome = FuzzRunCleanupBatch.new(false, false)
      committed = exec_task_ok ->(c : DB::Connection) {
        current = c.query_one?("SELECT status FROM fuzz_runs WHERE id = ?", id, as: String)
        if current.nil?
          outcome = FuzzRunCleanupBatch.new(true, true)
        elsif !allow_active && current.in?("running", "saving")
          outcome = FuzzRunCleanupBatch.new(false, false)
        else
          deleted, remaining = delete_fuzz_result_batch(c, id, row_limit, byte_limit)
          c.exec("DELETE FROM fuzz_runs WHERE id = ?", id) unless remaining
          outcome = FuzzRunCleanupBatch.new(true, !remaining, deleted)
        end
        nil
      }
      committed ? outcome : FuzzRunCleanupBatch.new(false, false)
    end

    # Delete the run's first rows, as many as fit both limits and at least one. Returns how many
    # went, and whether the run has more.
    private def delete_fuzz_result_batch(c : DB::Connection, run_id : Int64, row_limit : Int32,
                                         byte_limit : Int64) : {Int64, Bool}
      count = 0
      bytes = 0_i64
      # The (run_id, idx) index ends with the rowid, so SQLite can stop at LIMIT
      # without sorting the remaining results of the run for every batch.
      # SQLite LENGTH counts characters in TEXT, while this budget counts bytes.
      c.query("SELECT 128 + OCTET_LENGTH(payloads) + " \
              "COALESCE(OCTET_LENGTH(error), 0) + COALESCE(OCTET_LENGTH(extracted), 0) + " \
              "COALESCE(OCTET_LENGTH(request), 0) + COALESCE(OCTET_LENGTH(response_head), 0) + " \
              "COALESCE(OCTET_LENGTH(response_body), 0) + COALESCE(OCTET_LENGTH(chain_error), 0) + " \
              "COALESCE(OCTET_LENGTH(grpc_message), 0) + COALESCE(OCTET_LENGTH(wire), 0) + " \
              "COALESCE(OCTET_LENGTH(extracts), 0) " \
              "FROM fuzz_results WHERE run_id = ? ORDER BY idx, id LIMIT ?", run_id, row_limit) do |rs|
        rs.each do
          bytes += rs.read(Int64)
          break if count > 0 && bytes > byte_limit
          count += 1
        end
      end
      return {0_i64, false} if count == 0
      # Look up the selected rowids directly. SQLite may otherwise choose the
      # run index and scan the rest of the run to delete these few rows.
      c.exec("DELETE FROM fuzz_results NOT INDEXED WHERE id IN " \
             "(SELECT id FROM fuzz_results WHERE run_id = ? ORDER BY idx, id LIMIT ?)", run_id, count)
      deleted = c.scalar("SELECT changes()").as(Int64)
      remaining = c.query_one("SELECT EXISTS(SELECT 1 FROM fuzz_results WHERE run_id = ?)", run_id, as: Int64) != 0
      {deleted, remaining}
    end

    private def active_fuzz_run?(c : DB::Connection, run_id : Int64) : Bool
      status = c.query_one?("SELECT status FROM fuzz_runs WHERE id = ?", run_id, as: String)
      return false unless status
      status.in?("running", "saving")
    end

    private def insert_fuzz_result_one(c : DB::Connection, run_id : Int64,
                                       row : FuzzResultWrite) : Nil
      args = [run_id, row.idx, row.payloads, row.status, row.length, row.words, row.lines,
              row.duration_us, row.error, row.matched? ? 1 : 0, row.extracted] of DB::Any
      request_slot = Store.optional_blob_slot(args, row.request)
      response_head_slot = Store.optional_blob_slot(args, row.response_head)
      response_body_slot = Store.optional_blob_slot(args, row.response_body)
      args << row.position << (row.incomplete? ? 1 : 0) << (row.retried? ? 1 : 0) <<
        row.chain_error << row.grpc_status << row.grpc_message << (row.timed_out? ? 1 : 0) <<
        row.resent_count
      wire_slot = Store.optional_blob_slot(args, row.wire)
      args << row.ws_close_code << row.ws_frames_in << row.shape << row.extracts <<
        row.stopped_by
      c.exec("INSERT INTO fuzz_results (run_id, idx, payloads, status, length, words, lines, duration_us, error, matched, extracted, request, response_head, response_body, position, incomplete, retried, chain_error, grpc_status, grpc_message, timed_out, resent_count, wire, ws_close_code, ws_frames_in, shape, extracts, stopped_by) " \
             "VALUES (?,?,?,?,?,?,?,?,?,?,?,#{request_slot},#{response_head_slot},#{response_body_slot},?,?,?,?,?,?,?,?,#{wire_slot},?,?,?,?,?)",
        args: args)
    end

    private def each_fuzz_result_page_projection(columns : String, run_id : Int64, limit : Int32,
                                                 offset : Int64, matched_only : Bool, below : Int64?,
                                                 &block : FuzzResultRecord ->) : Nil
      raise ArgumentError.new("limit must be positive") if limit <= 0
      raise ArgumentError.new("offset must be non-negative") if offset < 0
      @db.query("SELECT #{columns} FROM fuzz_results WHERE run_id = ?#{rows_where(matched_only, below)} " \
                "ORDER BY idx, id LIMIT ? OFFSET ?", run_id, limit, offset) do |rs|
        rs.each { block.call(read_fuzz_result(rs)) }
      end
    end

    private def each_fuzz_result_projection(columns : String, run_id : Int64, batch_size : Int32,
                                            matched_only : Bool,
                                            &block : FuzzResultRecord ->) : Nil
      raise ArgumentError.new("batch_size must be positive") if batch_size <= 0
      after_idx = nil.as(Int64?)
      after_id = 0_i64
      loop do
        matched = matched_only ? " AND matched = 1" : ""
        count = 0
        last_idx = 0_i64
        last_id = 0_i64
        keyset = ""
        args = [run_id] of DB::Any
        if idx = after_idx
          # SQLite can seek to this range on (run_id, idx). The OR form can rescan the
          # run's prefix for every batch. id breaks ties when several rows share an idx.
          keyset = "AND (idx, id) > (?, ?) "
          args << idx << after_id
        end
        args << batch_size
        @db.query("SELECT #{columns} FROM fuzz_results WHERE run_id = ?#{matched} " \
                  "#{keyset}ORDER BY idx, id LIMIT ?", args: args) do |rs|
          rs.each do
            row = read_fuzz_result(rs)
            count += 1
            last_idx = row.idx
            last_id = row.id
            block.call(row)
          end
        end
        break if count < batch_size
        after_idx = last_idx
        after_id = last_id
      end
    end

    private def get_fuzz_result_projection(columns : String, run_id : Int64,
                                           idx : Int64) : FuzzResultRecord?
      @db.query("SELECT #{columns} FROM fuzz_results WHERE run_id = ? AND idx = ? ORDER BY id LIMIT 1",
        run_id, idx) do |rs|
        return read_fuzz_result(rs) if rs.move_next
      end
      nil
    end

    private def validate_fuzz_preview_limits(*limits : Int32) : Nil
      raise ArgumentError.new("fuzz preview limits must be positive") if limits.any?(&.<= 0)
    end

    private def read_fuzz_run(rs : DB::ResultSet) : FuzzRunRecord
      FuzzRunRecord.new(
        rs.read(Int64), rs.read(Int64?), rs.read(Int64), rs.read(Int64?), rs.read(String),
        rs.read(String), rs.read(Int64?), rs.read(Int64), rs.read(Int64), rs.read(Int64),
        rs.read(String), rs.read(Int32) != 0, rs.read(String?), rs.read(String?),
        rs.read(Int32) != 0, rs.read(String?), rs.read(String?), rs.read(Int32), rs.read(String),
        rs.read(Int64?), rs.read(String?), rs.read(Int32) != 0, rs.read(Int32?).try(&.!=(0)))
    end

    private def read_fuzz_result(rs : DB::ResultSet) : FuzzResultRecord
      FuzzResultRecord.new(
        rs.read(Int64), rs.read(Int64), rs.read(Int64), rs.read(String), rs.read(Int32?),
        rs.read(Int64), rs.read(Int32), rs.read(Int32), rs.read(Int64), rs.read(String?),
        rs.read(Int32) != 0, rs.read(String?), rs.read(Bytes?), rs.read(Bytes?), rs.read(Bytes?),
        rs.read(Int32?), rs.read(Int32) != 0, rs.read(Int32) != 0, rs.read(String?),
        rs.read(Int32?), rs.read(String?), rs.read(Int32) != 0, rs.read(Int32),
        rs.read(Bytes?), rs.read(Int32?), rs.read(Int32?), rs.read(Int64?), rs.read(String?), rs.read(String?))
    end

    private def read_fuzz_result_preview(rs : DB::ResultSet) : FuzzResultPreview
      row = read_fuzz_result(rs)
      FuzzResultPreview.new(row, rs.read(Int64?), rs.read(Int64?), rs.read(Int64?), rs.read(Int64?))
    end
  end
end
