require "json"
require "base64"
require "../store"
require "./types"
require "./clusters"
require "./done_prefix"

module Gori
  module Fuzz
    # Frozen context for one saved sweep. Session ids are present for TUI-owned runs and nil
    # for CLI/MCP runs, which remain project-level records.
    record SavedRunMeta,
      session_id : Int64?,
      target : String,
      mode : String,
      total : Int64?,
      created_at : Int64 = Time.utc.to_unix_ms * 1000_i64,
      http2 : Bool = false,
      http3 : Bool = false,
      sni : String? = nil,
      tls_preset : String? = nil,
      websocket : Bool = false,
      surface : String? = nil,
      source_ref : String? = nil,
      # The result-capture policy this run is archived under (issue #1240) — `Fuzz::Keep#label`.
      # Recorded on the run row so a filtered archive is legible as one, not a lost run.
      keep : String = "all",
      # The run's extractors as `Extractor.to_json` writes them (#1592); nil for none.
      extractors : String? = nil,
      # `Matcher#selective?` of the run: whether `matched` counts anything. nil when unknown.
      match_rules : Bool? = nil

    # Bounded asynchronous writer shared by permanent saves and the temporary result spool.
    # An append only serializes and queues, until four batches wait for SQLite; then it waits for
    # a slot. Its caller is the fiber that drains one run, so a disk slower than the target slows
    # that sweep and neither the proxy nor the TUI (P6). It used to refuse the row instead, which
    # failed the save of any run whose responses were large. A row the worker cannot take is
    # reported at once and makes the run save_failed, never silently dropped (P7).
    class Persistence
      BATCH_SIZE         = 128
      BATCH_BYTES        = 8_i64 * 1024 * 1024
      MAX_QUEUED_BATCHES = 4
      # A row waits this long for its batch to fill. By size alone a slow run stored nothing for
      # minutes, and lost all of it when gori was killed.
      BATCH_AGE = 1.second

      # How long `close` may wait for the worker to leave its queue. The caller is often the
      # TUI's render fiber, and the worker can be inside a commit against a database another
      # process holds — an open-ended wait there is a frozen UI, so the wait is bounded and
      # the caller is told whether it actually drained.
      CLOSE_TIMEOUT = 2.seconds

      # Fixed scalar values, nullable-field presence bits and variable-field length slots. The
      # variable payload below is counted byte-for-byte; this conservative fixed allowance keeps
      # the transaction bound deterministic without pretending to reproduce SQLite's varints.
      ROW_METADATA_BYTES = 128_i64

      private record Batch, rows : Array(Store::FuzzResultWrite), bytes : Int64, prefix : Int64
      private record Terminal,
        sent : Int64,
        matched : Int64,
        errors : Int64,
        status : String,
        finished_at : Int64,
        stop_idx : Int64?,
        reply : Channel(Bool)
      private alias Command = Batch | Terminal

      getter run_id : Int64
      getter error : String?
      getter written : Int64
      # The result-capture policy this archive is written under (issue #1240). The live
      # `append(result : Result)` path drops a row the policy does not keep — so a
      # `keep: interesting` run stores matched/errored/re-sent/stop rows and skips the rest,
      # while the whole-run counters `finish` records stay complete. The record/write-row
      # overloads (the spool→permanent copy) are NOT re-filtered: the spool already applied it.
      getter keep : Keep

      # For a process on its way out: see `Store#hurry`.
      delegate hurry, to: @store

      def initialize(@store : Store, meta : SavedRunMeta, initial_status : String = "running",
                     @batch_size : Int32 = BATCH_SIZE,
                     @batch_bytes : Int64 = BATCH_BYTES)
        @keep = Keep.parse?(meta.keep) || Keep::All
        raise ArgumentError.new("batch_size must be positive") if @batch_size <= 0
        raise ArgumentError.new("batch_bytes must be positive") if @batch_bytes <= 0

        @pending = [] of Store::FuzzResultWrite
        @pending_bytes = 0_i64
        @written = 0_i64
        @flush_due = false
        @done = DonePrefix.new
        @queued = 0
        @stored_prefix = 0_i64
        @error = nil.as(String?)
        @run_id = 0_i64
        @commands = Channel(Command).new(MAX_QUEUED_BATCHES)
        @worker_done = Channel(Nil).new(1)
        @worker_started = false
        @worker_stopped = true
        @discard = false
        @terminal_requested = false
        @terminal_committed = nil.as(Bool?)

        begin
          @run_id = @store.insert_fuzz_run(meta.session_id, meta.target, meta.mode, meta.total,
            created_at: meta.created_at, status: initial_status, http2: meta.http2,
            http3: meta.http3,
            sni: meta.sni, tls_preset: meta.tls_preset, websocket: meta.websocket,
            surface: meta.surface, source_ref: meta.source_ref, keep: meta.keep,
            extractors: meta.extractors, match_rules: meta.match_rules)
          if @run_id > 0
            @worker_started = true
            @worker_stopped = false
            spawn { worker_loop }
          else
            fail_save("the fuzz run insert did not commit (project busy or read-only)")
          end
        rescue ex
          @run_id = 0_i64
          fail_save(ex.message || "could not create the saved fuzz run")
        end
      end

      def failed? : Bool
        !@error.nil?
      end

      def terminal? : Bool
        @terminal_requested
      end

      # Teardown barrier for an owner such as Spool. An unfinished stream is aborted; a finish
      # already in flight is allowed to settle before its Store can be closed underneath it.
      #
      # Returns whether the worker actually left. False means it is STILL RUNNING against the
      # Store, so the owner must not close that Store — it has to outlive the fiber or be
      # abandoned with the files it holds.
      #
      # `discard` is for rows about to be deleted: the batches still queued are dropped rather
      # than written, so the caller waits for the commit under way and not for four more.
      def close(within : Time::Span = CLOSE_TIMEOUT, *, discard : Bool = false) : Bool
        @discard ||= discard
        abort unless terminal?
        return true unless @worker_started && !@worker_stopped
        select
        when @worker_done.receive
          true
        when timeout(within)
          false
        end
      rescue Channel::ClosedError
        true
      end

      def append(result : Result) : Bool
        return false unless accepting?
        # `keep: interesting` drops a row the archive does not keep — reported as ACCEPTED
        # (true), not a failure: the caller's `spool_lost` signal is about the archive, and a
        # policy-skipped row never touched it. `written` stays the count of ROWS STORED,
        # which is what "N of M kept" reads off.
        unless @keep.keeps?(result)
          @done.note(result.index)
          return true
        end
        append(self.class.write_row(result))
      rescue ex
        fail_save(ex.message || "could not serialize a fuzz result")
        false
      end

      # A prebuilt row: the TUI spool's, whose byte accounting shares the object, and the
      # spool -> permanent Store copy's.
      def append(row : Store::FuzzResultWrite) : Bool
        return false unless accepting?
        append_row(row)
      rescue ex
        fail_save(ex.message || "could not queue a fuzz result")
        false
      end

      # How many results from the first on are settled: stored, or not ones this archive keeps.
      # What `DonePrefix` says of a live run, for a reader of its stored rows.
      def stored_prefix : Int64
        @stored_prefix = @done.value if @pending.empty? && @queued == 0
        @stored_prefix
      end

      # Exact Store-record copy: no JSON parse/rebuild and no BLOB/text normalization.
      def append(record : Store::FuzzResultRecord) : Bool
        append(self.class.write_row(record))
      end

      # FIFO terminal barrier: pending rows are queued behind all accepted batches, then the
      # checked run update executes on the same worker. Repeated finishes return the first
      # outcome and never issue a second terminal update.
      #
      # `stop_idx` is `DoneEvent#stop_index`, the row the run's `stop_on` tripped on (issue
      # #1270). Queued behind every batch, so the row it names is already committed when the
      # Store checks for it; the Store keeps it only on a `condition_met` finish.
      def finish(sent : Int64, matched : Int64, errors : Int64, status : String,
                 finished_at : Int64 = Time.utc.to_unix_ms * 1000_i64, *,
                 stop_idx : Int64? = nil) : Bool
        finish_once(sent, matched, errors, status, finished_at, stop_idx)
        terminal_success
      end

      # Stop an unfinished persistence stream while preserving its accepted prefix. The
      # terminal row is save_failed even when no earlier batch failed. True means that checked
      # terminal update committed; it does not claim the snapshot is complete.
      def abort(sent : Int64 = @written, matched : Int64 = 0_i64, errors : Int64 = 0_i64,
                finished_at : Int64 = Time.utc.to_unix_ms * 1000_i64,
                reason : String = "fuzz result persistence aborted") : Bool
        return @terminal_committed || false if terminal?
        fail_save(reason)
        finish_once(sent, matched, errors, "save_failed", finished_at, nil)
        @terminal_committed || false
      end

      def self.write_row(result : Result) : Store::FuzzResultWrite
        payloads = JSON.build do |json|
          json.array do
            result.payloads.each do |payload|
              if payload.valid_encoding?
                json.string(payload)
              else
                # Payloads may be raw decoder/wordlist bytes. Keep the TEXT column JSON-safe
                # without replacing malformed octets (P7); legacy valid strings stay strings.
                json.object do
                  json.field "base64", Base64.strict_encode(payload.to_slice)
                  json.field "encoding", "base64"
                end
              end
            end
          end
        end
        Store::FuzzResultWrite.new(
          result.index, payloads, result.position, result.status, result.length,
          result.words, result.lines, result.duration_us, result.error, result.matched?,
          result.incomplete?, result.extracted, result.request, result.head, result.body,
          result.retried?, result.chain_error, result.grpc_status, result.grpc_message,
          result.timed_out?, result.resent_count, result.wire, result.ws_close_code,
          result.ws_frames_in, result.shape, extracts_json(result.extracts), result.bounded)
      end

      # A row's extractor values as the JSON array `fuzz_results.extracts` holds (null = miss).
      # Scrubbed: the TEXT column has to stay valid JSON, and a value is a display cell.
      def self.extracts_json(values : Array(String?)?) : String?
        return nil unless values
        JSON.build { |j| j.array { values.each { |v| v ? j.string(v.scrub) : j.null } } }
      end

      # The inverse, for a row read back. A row saved before V48 carries only `extracted`,
      # which was extractor 0 — so it reads as that one value.
      def self.extracts_of(record : Store::FuzzResultRecord) : Array(String?)?
        if json = record.extracts
          JSON.parse(json).as_a.map(&.as_s?)
        else
          record.extracted.try { |v| [v.as(String?)] }
        end
      rescue JSON::ParseException | TypeCastError
        nil
      end

      # Record -> write is deliberately field-for-field. This is the spool copy seam: parsing
      # payload JSON or rebuilding byte slices here would make a post-run save lossy.
      def self.write_row(record : Store::FuzzResultRecord) : Store::FuzzResultWrite
        Store::FuzzResultWrite.new(
          record.idx, record.payloads, record.position, record.status, record.length,
          record.words, record.lines, record.duration_us, record.error, record.matched?,
          record.incomplete?, record.extracted, record.request, record.response_head,
          record.response_body, record.retried?, record.chain_error, record.grpc_status,
          record.grpc_message, record.timed_out?, record.resent_count, record.wire,
          record.ws_close_code, record.ws_frames_in, record.shape, record.extracts, record.stopped_by)
      end

      # Deterministic transaction budget: every variable-width field plus a fixed allowance for
      # the row's scalar/null/length metadata. bytesize (not character count) is required for
      # malformed and multibyte payloads.
      def self.row_bytes(row : Store::FuzzResultWrite) : Int64
        bytes = ROW_METADATA_BYTES + row.payloads.bytesize
        bytes += row.error.try(&.bytesize) || 0
        bytes += row.extracted.try(&.bytesize) || 0
        bytes += row.request.try(&.size) || 0
        bytes += row.response_head.try(&.size) || 0
        bytes += row.response_body.try(&.size) || 0
        bytes += row.chain_error.try(&.bytesize) || 0
        bytes += row.grpc_message.try(&.bytesize) || 0
        bytes += row.wire.try(&.size) || 0
        bytes += row.extracts.try(&.bytesize) || 0
        bytes += row.stopped_by.try(&.bytesize) || 0
        bytes.to_i64
      end

      # Store record -> the exact engine row the existing TUI/CLI serializers consume.
      # `extractors` are the run's (`Extractor.of_run`): without them the row keeps its values
      # but no surface can label them, so it draws none. `group_size` is the run's too
      # (`Fuzz.group_size` of its label), and numbers the row's group.
      def self.result(record : Store::FuzzResultRecord,
                      extractors : Array(Extractor)? = nil, group_size : Int32? = nil) : Result
        values = extracts_of(record)
        payloads = begin
          JSON.parse(record.payloads).as_a.map do |item|
            if text = item.as_s?
              text
            elsif (obj = item.as_h?) && obj["encoding"]?.try(&.as_s?) == "base64" &&
                  (encoded = obj["base64"]?.try(&.as_s?))
              String.new(Base64.decode(encoded))
            else
              item.to_json
            end
          end
        rescue
          [record.payloads]
        end
        Result.new(record.idx, payloads, record.position, record.status, record.length,
          record.words, record.lines, record.duration_us, record.error, record.matched?,
          record.incomplete?, record.extracted, record.response_head, record.response_body,
          record.request, record.retried?, record.chain_error, record.grpc_status,
          record.grpc_message, record.timed_out?, record.resent_count, record.wire,
          ws_close_code: record.ws_close_code, ws_frames_in: record.ws_frames_in,
          shape: record.shape, extracts: values, extractors: values ? extractors : nil,
          bounded: record.stopped_by,
          group: group_size.try { |n| Fuzz.group_of(record.idx, n) })
      end

      # A saved run's response-shape clusters (#1351), from the keyset-paged scalar stream so
      # no retained byte crosses SQLite and one entry per shape is all that is held. The block
      # runs once per row — a surface's cancellation check. The one saved-run aggregation MCP,
      # the CLI and the TUI restore share.
      def self.clusters(store : Store, run_id : Int64, extractors : Array(Extractor)? = nil,
                        group_size : Int32? = nil, &each : -> Nil) : Clusters
        clusters = Clusters.new
        each_summary(store, run_id) do |record|
          each.call
          clusters.add(result(record, extractors, group_size))
        end
        clusters
      end

      def self.clusters(store : Store, run_id : Int64, extractors : Array(Extractor)? = nil,
                        group_size : Int32? = nil) : Clusters
        clusters(store, run_id, extractors, group_size) { }
      end

      # Letting the other fibers in as it goes: a pass over 100,000 rows took 1.9 s, and a fuzz
      # run beside it read every bit of that as the target's own delay (a false `time` match).
      private def self.each_summary(store : Store, run_id : Int64, &row : Store::FuzzResultRecord ->) : Nil
        seen = 0
        store.each_fuzz_result_summary(run_id) do |record|
          row.call(record)
          seen += 1
          Fiber.yield if seen % 256 == 0
        end
      end

      # One page of one cluster's member rows, in index order, with the run's clusters (for the
      # cluster's own summary) and how many members the filter selects in all. The same pass
      # aggregates and pages, so nothing past one page of rows is held.
      def self.cluster_members(store : Store, run_id : Int64, id : Int64, matched_only : Bool,
                               offset : Int32, limit : Int32,
                               extractors : Array(Extractor)? = nil,
                               group_size : Int32? = nil, *, below : Int64? = nil) : {Clusters, Array(Store::FuzzResultRecord), Int32}
        clusters = Clusters.new
        page = [] of Store::FuzzResultRecord
        seen = 0
        each_summary(store, run_id) do |record|
          row = result(record, extractors, group_size)
          clusters.add(row)
          next unless Clusters.key(row)[0] == id
          next if matched_only && !row.matched?
          next if below && record.idx >= below
          page << record if seen >= offset && page.size < limit
          seen += 1
        end
        {clusters, page, seen}
      end

      private def accepting? : Bool
        @worker_started && !failed? && !terminal?
      end

      private def append_row(row : Store::FuzzResultWrite) : Bool
        bytes = self.class.row_bytes(row)
        return false if must_split_before?(bytes) && !enqueue_pending
        return false if terminal? # finished or aborted by another fiber during that wait

        @done.note(row.idx)
        if bytes > @batch_bytes
          enqueue([row], bytes)
        else
          @pending << row
          @pending_bytes += bytes
          flush_later
          if @pending.size >= @batch_size || @pending_bytes >= @batch_bytes
            enqueue_pending
          else
            true
          end
        end
      end

      private def must_split_before?(next_bytes : Int64) : Bool
        !@pending.empty? &&
          (@pending.size >= @batch_size || @pending_bytes + next_bytes > @batch_bytes)
      end

      private def enqueue_pending : Bool
        return true if @pending.empty?
        rows, bytes = @pending, @pending_bytes
        clear_pending # before the wait: an abort from another fiber would queue these rows again
        enqueue(rows, bytes)
      end

      private def enqueue(rows : Array(Store::FuzzResultWrite), bytes : Int64) : Bool
        @queued += 1
        send_command(Batch.new(rows, bytes, @done.value))
      end

      # Queue what is pending once BATCH_AGE is over, whether or not another row comes.
      private def flush_later : Nil
        return if @flush_due
        @flush_due = true
        spawn(name: "fuzz-persist-age") do
          sleep BATCH_AGE
          @flush_due = false
          enqueue_pending if accepting?
        end
      end

      private def clear_pending : Nil
        @pending = [] of Store::FuzzResultWrite
        @pending_bytes = 0_i64
      end

      private def send_command(command : Command) : Bool
        @commands.send(command)
        true
      rescue Channel::ClosedError
        fail_save("the fuzz persistence worker stopped before accepting all results")
        false
      end

      private def finish_once(sent : Int64, matched : Int64, errors : Int64, status : String,
                              finished_at : Int64, stop_idx : Int64?) : Nil
        return if terminal?
        @terminal_requested = true
        unless @worker_started && enqueue_pending
          @terminal_committed = false
          return
        end
        reply = Channel(Bool).new(1)
        unless send_command(Terminal.new(sent, matched, errors, status, finished_at, stop_idx, reply))
          @terminal_committed = false
          return
        end
        @terminal_committed = reply.receive
      rescue ex
        fail_save(ex.message || "could not finish the saved fuzz run")
        @terminal_committed = false
      end

      private def terminal_success : Bool
        (@terminal_committed || false) && !failed?
      end

      private def worker_loop : Nil
        while command = @commands.receive?
          begin
            break if process(command)
          rescue ex
            fail_save(ex.message || "the fuzz persistence worker stopped")
            answer_failed(command)
            break
          end
        end
      ensure
        @commands.close rescue nil
        # A worker failure must answer every buffered finish. Batch commands have no
        # waiter; dropping them is already represented by @error/save_failed.
        while command = (@commands.receive? rescue nil)
          answer_failed(command)
        end
        @worker_stopped = true
        @worker_done.send(nil) rescue nil
      end

      private def process(command : Command) : Bool
        case command
        when Batch
          return false if @discard
          if @store.insert_fuzz_results(@run_id, command.rows)
            @written += command.rows.size
            @queued -= 1
            @stored_prefix = command.prefix
          else
            fail_save("a fuzz result batch did not commit (project busy, full, or read-only)")
          end
          false
        when Terminal
          terminal = failed? ? "save_failed" : command.status
          committed = @store.finish_fuzz_run(@run_id, command.sent, command.matched,
            command.errors, terminal, command.finished_at, stop_idx: command.stop_idx)
          fail_save("the fuzz run summary did not commit") unless committed
          command.reply.send(committed)
          true
        else
          false
        end
      end

      private def answer_failed(command : Command?) : Nil
        case command
        when Terminal then command.reply.send(false) rescue nil
        end
      end

      private def fail_save(message : String) : Nil
        @error ||= message
      end
    end
  end
end
