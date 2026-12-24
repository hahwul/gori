require "file_utils"
require "random/secure"
require "../paths"
require "../open_lock"
require "./persistence"

module Gori
  module Fuzz
    # Private, controller-owned temporary result database. One lazily-opened Store serves every
    # run handle in this Spool; run ids keep their rows isolated while avoiding one SQLite writer
    # fiber and database per tab. Closing the spool closes SQLite before removing the whole tree.
    class Spool
      DIR_PREFIX = "fuzz-"
      DB_NAME    = "results.db"
      # A leftover's age, only to cover the moment between a directory's creation and its lock:
      # the lock is what tells a live owner. A killed gori leaves up to BYTE_BUDGET per run here.
      STALE_AFTER = 10.minutes

      # Ceiling on what ONE run may spool. The pane is bounded by FuzzerResultWindow and the
      # queue by Persistence, but nothing bounded the disk: with `keep_bodies: :all` a cluster
      # bomb writes every response body it gets, and the first thing to notice used to be a
      # full home directory. Past this the archive is declared unavailable and the authorized
      # sweep runs on (P6).
      BYTE_BUDGET = 2_i64 * 1024 * 1024 * 1024

      # How long `close` may hold its caller (usually the render fiber) waiting for a reaper
      # batch to leave SQLite.
      CLEANUP_DEADLINE = 2.seconds

      getter directory : String?
      @close_after_readers : Proc(Nil)? = nil

      def initialize(@root : String = File.join(Paths.home_dir, "spool"))
        @directory = nil.as(String?)
        @store = nil.as(Store?)
        @runs = [] of Run
        @cleanup_workers = 0
        @readers = 0
        @cleanup_cancelled = false
        @closed = false
      end

      # Starts one isolated temporary run. Session ids are intentionally stripped: a spool DB
      # has no corresponding fuzz_sessions row and must never claim a durable project relation.
      def start(meta : SavedRunMeta, initial_status : String = "running",
                byte_budget : Int64 = BYTE_BUDGET) : Run
        raise Gori::Error.new("fuzz spool is closed") if @closed
        persistence = Persistence.new(store, temporary_meta(meta), initial_status: initial_status)
        run = Run.new(self, store, persistence, byte_budget)
        @runs << run
        run
      end

      # Remove one replaced/saved run without tearing down the controller's shared temp Store.
      # Detach immediately, then reap bounded child batches on a fiber. The shared writer can
      # interleave another tab's live batches between those commits instead of being monopolized
      # by one unbounded DELETE transaction.
      def delete(run : Run) : Bool
        return true unless @runs.includes?(run)
        drained = run.close
        @runs.delete(run)
        # Only once its writer is out. A reaper DELETE racing a batch still in flight would
        # remove rows the writer is about to re-insert, and leave the run behind anyway; the
        # directory teardown in `close` reclaims it instead.
        start_cleanup(run.run_id) if @store && drained
        true
      rescue ex
        ::Log.warn { "could not schedule fuzz spool cleanup: #{ex.message}" }
        false
      end

      # Idempotent teardown. Abort first so each Persistence worker leaves its queue and no
      # waiter can outlive the Store; then close SQLite so WAL/SHM and the open lock are released
      # before deleting their directory.
      def close : Nil
        return if @closed
        @closed = true
        @cleanup_cancelled = true
        begin
          writers_drained = @runs.map(&.close).all?
          deadline = Time.instant + CLEANUP_DEADLINE
          while @cleanup_workers > 0 && Time.instant < deadline
            sleep 1.millisecond
          end
          drained = writers_drained && @cleanup_workers == 0
          unless drained
            ::Log.warn { "fuzz spool abandoned its open database after a writer or cleanup worker timed out" }
          end
        ensure
          store, @store = @store, nil
          directory, @directory = @directory, nil
          # A save can park inside the spool's SQLite statement on the project's write queue.
          # Its last reader owns teardown until that statement has been released.
          if drained && @readers > 0
            @close_after_readers = -> { close_and_remove(store, directory) }
          else
            close_and_remove(drained ? store : nil, directory)
          end
        end
      end

      class Run
        getter persistence : Persistence
        getter accepted_bytes = 0_i64
        getter accepted_rows = 0_i64

        protected def initialize(@spool : Spool, @store : Store, @persistence : Persistence,
                                 @byte_budget : Int64 = BYTE_BUDGET)
        end

        delegate run_id, error, written, failed?, to: @persistence

        def finished? : Bool
          @persistence.terminal?
        end

        def append(result : Result) : Bool
          return false if failed? || finished?
          # `keep: interesting` (issue #1240) drops a row the spool does not keep — accepted
          # (true) and never charged against the byte budget, so a huge sweep that keeps 12 of
          # 100k rows spools 12. Shift-E then copies exactly those (`each_result`), and the
          # whole-run counters `finish` records stay complete.
          return true unless @persistence.keep.keeps?(result)
          row = Persistence.write_row(result)
          bytes = Persistence.row_bytes(row)
          # Charged BEFORE the queue so the budget bounds what reaches the disk rather than
          # what already got there. Aborting is what makes the refusal visible: `error` is the
          # reason the run reports, and `failed?` stops every later append at the first line.
          if @accepted_bytes + bytes > @byte_budget
            @persistence.abort(reason: "fuzz spool budget exhausted (#{@byte_budget // (1024 * 1024)} MiB)")
            return false
          end
          return false unless @persistence.append(row)
          @accepted_rows += 1
          @accepted_bytes += bytes
          true
        end

        def finish(sent : Int64, matched : Int64, errors : Int64, status : String,
                   finished_at : Int64 = Time.utc.to_unix_ms * 1000_i64) : Bool
          @persistence.finish(sent, matched, errors, status, finished_at)
        end

        def abort(sent : Int64 = @persistence.written, matched : Int64 = 0_i64,
                  errors : Int64 = 0_i64,
                  finished_at : Int64 = Time.utc.to_unix_ms * 1000_i64,
                  reason : String = "fuzz spool run aborted") : Bool
          @persistence.abort(sent, matched, errors, finished_at, reason)
        end

        # False when the writer is still inside the Store — see `Persistence#close`. The Spool
        # closes a run only to delete it.
        def close : Bool
          @persistence.close(discard: true)
        end

        # Full-content keyset stream in stable idx/id order. Yield Store records rather than
        # rebuilding Fuzz::Result so a later permanent append copies every byte exactly.
        def each_result(batch_size : Int32 = 1000,
                        &block : Store::FuzzResultRecord ->) : Nil
          raise Gori::Error.new("finish the fuzz spool run before reading it") unless finished?
          @spool.reading { @store.each_fuzz_result(run_id, batch_size, &block) }
        end
      end

      # Held across a whole `each_result`, so `close` sees the reader even after its run has
      # left `@runs` (`delete`).
      protected def reading(&) : Nil
        raise Gori::Error.new("fuzz spool is closed") if @closed
        @readers += 1
        begin
          yield
        ensure
          @readers -= 1
          if @readers == 0 && (close = @close_after_readers)
            @close_after_readers = nil
            close.call
          end
        end
      end

      private def close_and_remove(store : Store?, directory : String?) : Nil
        store.try(&.close)
      ensure
        FileUtils.rm_rf(directory) if directory
      end

      private def start_cleanup(run_id : Int64) : Nil
        store = @store || return
        @cleanup_workers += 1
        spawn(name: "gori-fuzz-spool-cleanup") do
          loop do
            break if @cleanup_cancelled
            batch = store.cleanup_fuzz_run_batch(run_id, allow_active: true)
            unless batch.ok
              ::Log.warn { "fuzz spool run ##{run_id} cleanup stopped; directory teardown will remove it" }
              break
            end
            break if batch.done
            Fiber.yield
          end
        rescue ex
          ::Log.warn { "fuzz spool run ##{run_id} cleanup failed: #{ex.message}" }
        ensure
          @cleanup_workers -= 1
        end
      end

      private def store : Store
        if opened_store = @store
          return opened_store
        end

        Paths.ensure_dir(@root)
        reap_stale_directories
        directory = claim_directory
        db_path = File.join(directory, DB_NAME)
        begin
          opened = Store.open(db_path, retention_flows: Store::RETENTION_UNLIMITED,
            background_index: false, durable: false)
          @directory = directory
          @store = opened
        rescue ex
          FileUtils.rm_rf(directory)
          raise ex
        end
      end

      # Crash leftovers contain captured secrets. Reap only old directories whose Store open
      # lock can be taken exclusively; a live controller keeps the shared lock for its whole
      # lifetime, so concurrent gori processes are never removed.
      private def reap_stale_directories : Nil
        Dir.each_child(@root) do |name|
          next unless name.starts_with?(DIR_PREFIX)
          path = File.join(@root, name)
          info = File.info?(path)
          next unless info && info.directory?
          next if Time.utc - info.modification_time < STALE_AFTER
          db_path = File.join(path, DB_NAME)
          lock = OpenLock.try_exclusive(db_path)
          next unless lock
          begin
            FileUtils.rm_rf(path)
          ensure
            lock.close
          end
        end
      rescue
        # Cleanup is best-effort; inability to inspect an old path must not disable a new run.
      end

      private def claim_directory : String
        loop do
          path = File.join(@root, "#{DIR_PREFIX}#{Process.pid}-#{Random::Secure.hex(12)}")
          begin
            Dir.mkdir(path, Paths::DIR_MODE)
            File.chmod(path, Paths::DIR_MODE)
            return path
          rescue File::AlreadyExistsError
            # Secure random collision or another controller won this candidate; retry atomically.
          end
        end
      end

      private def temporary_meta(meta : SavedRunMeta) : SavedRunMeta
        SavedRunMeta.new(nil, meta.target, meta.mode, meta.total,
          created_at: meta.created_at, http2: meta.http2, http3: meta.http3, sni: meta.sni,
          tls_preset: meta.tls_preset, websocket: meta.websocket, surface: meta.surface,
          source_ref: meta.source_ref, keep: meta.keep, extractors: meta.extractors,
          match_rules: meta.match_rules)
      end
    end
  end
end
