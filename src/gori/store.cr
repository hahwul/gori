require "db"
require "uri"
require "sqlite3"
require "log"
require "json"
require "./media_type"
require "./proxy/codec/content_decode"
require "./sse"
require "./store/models"
require "./store/sqlite_text"
require "./store/safe_regexp"
require "./store/scope_match"
require "./store/cache_status_fn"
require "./store/schema"
require "./store/compact"
require "./store/scope_rules"
require "./store/host_overrides"
require "./store/settings_kv"
require "./store/issues"
require "./store/entity_links"
require "./store/issue_evidence"
require "./store/issue_retest"
require "./store/probe_issues"
require "./store/probe_rules"
require "./store/probe_oast"
require "./store/probe_planted"
require "./store/dom_events"
require "./store/match_rules"
require "./store/color_rules"
require "./store/saved_views"
require "./store/extract_rules"
require "./store/display_columns"
require "./store/grpc_reflection"
require "./store/repeater_sessions"
require "./store/fuzz_sessions"
require "./store/request_sessions"
require "./store/oast_sessions"
require "./store/fuzz_runs"
require "./store/event_log"
require "./store/agent_messages"
require "./store/agent_questions"
require "./store/intercept_bridge"
require "./store/h2_frames"
require "./store/reads"
require "./store/query_control"
require "./store/sitemap_tags"
require "./store/js_refs"
require "./store/steps"
require "./store/env_write_guard"
require "./store/captured_ref"
require "./ql"
require "./open_lock"

# Walk a connection's prepared statements so a failed write can be reset instead of
# leaking the C handle. The shard binds `close_v2` but not this; reopening is additive
# (see SafeRegexp).
lib LibSQLite3
  fun next_stmt = sqlite3_next_stmt(SQLite3, Statement) : Statement
  fun get_autocommit = sqlite3_get_autocommit(SQLite3) : Int32
end

module Gori
  # SQLite-primary storage (P5/P7): raw request/response BYTES are the truth
  # (BLOBs); parsed columns are a queryable projection. SQLite allows a single
  # writer, so all writes funnel through one writer fiber fed by a Channel,
  # while reads go straight through the WAL connection pool.
  class Store
    # Write commands enqueued to the writer fiber.
    abstract struct WriteOp
    end

    struct InsertFlow < WriteOp
      getter req : CapturedRequest
      getter reply : Channel(Int64)

      def initialize(@req, @reply)
      end
    end

    # Atomic bulk import (palette import:har/urls/oas) — every pair commits in one
    # writer transaction so a mid-batch failure rolls back the whole import.
    struct InsertImportBatch < WriteOp
      getter pairs : Array({CapturedRequest, CapturedResponse?})
      # The new row IDS, in the order the pairs were given — not a count. A caller that has to
      # link each source record to the flow it became (Discover: a finding row → the request/
      # response it can then open) has no other way to learn them: the ids are assigned inside
      # the writer transaction, and looking them back up by created_at would race any other
      # import writing the same microsecond. `insert_import_batch` still answers a count.
      getter reply : Channel(Array(Int64))
      # Each pair's imported WebSocket transcript, by index, written in the SAME transaction as
      # its flow so the two commit or roll back together. nil = no transcripts.
      getter ws : Array(Array(ImportedWsMessage))?

      def initialize(@pairs, @reply, @ws = nil)
      end
    end

    struct UpdateResp < WriteOp
      getter resp : CapturedResponse
      getter reply : Channel(Nil)

      def initialize(@resp, @reply)
      end
    end

    struct InsertWs < WriteOp
      getter flow_id : Int64
      getter repeater_id : Int64?
      getter created_at : Int64
      getter direction : String
      getter opcode : Int32
      getter payload : Bytes
      getter reply : Channel(Nil)
      getter shape : WsShape
      getter origin : String?

      def initialize(@flow_id, @repeater_id, @created_at, @direction, @opcode, @payload, @reply,
                     @shape : WsShape = WsShape::DEFAULT, @origin : String? = nil)
      end
    end

    # Fire-and-forget raw h2 frame capture — NO reply channel. The h2 relay must
    # never block on the DB: a per-frame commit round-trip on the forward path
    # throttled browsing to DB-write speed. These queue to the writer (batched
    # there) and are dropped under saturation (best-effort raw log). created_at is
    # stamped at enqueue (caller side), preserving the old timestamp semantics.
    struct InsertH2Frame < WriteOp
      getter conn_id : Int64
      getter created_at : Int64
      getter direction : String
      # An HTTP/2 type is one octet; an HTTP/3 type is a 62-bit varint (#825).
      getter type_octet : Int64
      getter flags : Int32
      getter stream_id : Int64
      getter payload : Bytes

      def initialize(@conn_id, @created_at, @direction, @type_octet, @flags, @stream_id, @payload)
      end
    end

    # Fire-and-forget append of a still-streaming event-stream body (#1631), shaped like
    # InsertH2Frame and for the same reason: the proxy relays first and never waits on the DB.
    # `head`, when set, is the response head with state Pending, so History shows the status
    # while the stream is open; it rides only the first append that gets queued. `times` are
    # the packed arrivals of the events numbered from `first` on (`flow_event_times`, V52).
    struct AppendLive < WriteOp
      getter flow_id : Int64
      getter off : Int64
      getter bytes : Bytes
      getter head : CapturedResponse?
      getter first : Int32
      getter times : Bytes

      def initialize(@flow_id, @off, @bytes, @head, @first = 0, @times = Bytes.empty)
      end
    end

    # Generic write (scope rules / settings / issues) run on the writer
    # connection; reply carries last_insert_rowid (meaningful for INSERTs).
    #
    # `event?` marks the one kind of generic write the writer loop has to COUNT: an append to
    # `events`. The sweep that caps that table rides the cadence below, and that cadence counts
    # FLOW inserts — which is zero for the surfaces that write the most events (see
    # EVENTS_TRIM_INTERVAL). The flag is on the op rather than on a counter Store bumps from the
    # caller's fiber so the count stays where every other one already is: on the writer fiber,
    # after the batch COMMITTED, needing no lock and crediting nothing that rolled back.
    #
    # `background?` marks a write that follows captured traffic rather than an edit, so it must
    # not move `Store#edit_mark`.
    struct ExecTask < WriteOp
      getter run : DB::Connection -> Nil
      getter reply : Channel(Int64)
      getter? event : Bool
      getter? background : Bool

      def initialize(@run, @reply, @event = false, @background = false)
      end
    end

    # Like ExecTask, but its reply is a COMMITTED bool rather than a rowid. exec_task
    # signals failure only via last_insert_rowid()==0, which is meaningful for INSERTs
    # but NOT for UPDATE/DELETE (a committed UPDATE can also yield 0), so a rolled-back
    # UPDATE/DELETE was indistinguishable from a successful one — a busy/locked mutation
    # reported success. This variant carries an unambiguous commit/rollback signal so a
    # caller (e.g. an MCP mutation tool) can surface PROJECT_BUSY on a dropped write.
    #
    # `flows?` marks a task that changes captured flows: it publishes no FlowEvent, so it has to
    # move `Store#flow_changes` instead. `background?` as on `ExecTask`.
    struct ExecTaskChecked < WriteOp
      getter run : DB::Connection -> Nil
      getter reply : Channel(Bool)
      getter? flows : Bool
      getter? background : Bool
      # False for a write that would rather fail than wait for another process's lock.
      getter? wait : Bool

      def initialize(@run, @reply, @flows = false, @background = false, @wait = true)
      end
    end

    # Asks the writer to index one slice of the FTS backlog and report how many rows it did
    # (see Store#index_pending!). Deliberately NOT an ExecTask: an ExecTask body runs inside
    # the batch's shared transaction, and indexing needs its OWN — both so a nested
    # transaction isn't opened on the same connection, and so an index failure rolls back
    # only itself instead of the captured flows batched alongside it.
    struct IndexBatch < WriteOp
      getter reply : Channel(Int32)

      def initialize(@reply)
      end
    end

    # Marks every Pending flow Error (e.g. proxy shutdown before a response landed).
    struct AbandonPending < WriteOp
      getter message : String
      getter reply : Channel(Int32)

      def initialize(@message, @reply)
      end
    end

    BATCH_MAX = 128

    # Flows re-indexed per idle indexing transaction (see index_pending_batch). Small
    # enough that a batch can't hold the writer long enough to delay a capture that
    # arrives mid-batch; large enough to amortize the transaction over many rows.
    FTS_BATCH = 32
    # How long the writer waits for capture work before spending the idle time on the FTS
    # backlog. FAST while there may be work (so a backlog drains at a useful rate), SLOW
    # once a batch comes back empty (so a quiet session isn't waking up 200×/s for nothing).
    FTS_IDLE_TICK_FAST = 5.milliseconds
    FTS_IDLE_TICK_SLOW = 250.milliseconds
    # Ceiling on the backlog probe (see #fts_backlog). The exact number stops mattering
    # once it's "lots"; capping it keeps the probe O(cap) instead of O(backlog).
    FTS_BACKLOG_PROBE_MAX = 10_000

    # Keep at most this many newest flows; older ones (and their ws/h2 rows) are
    # pruned so the DB plateaus instead of growing forever (freed pages are
    # reused by later inserts). 0 disables retention. Tunable per Store.open.
    #
    # This is the FACTORY value. A surface that owns capture must pass
    # `Settings.retention_flows` instead, so the operator's configured cap actually applies —
    # Store deliberately does not read Settings (it is the lower layer), so the value has to
    # arrive from the caller. `Settings::DEFAULT_RETENTION_FLOWS` references this constant, so
    # the number itself lives only here.
    RETENTION_DEFAULT = 100_000
    # SQLite's busy handler is a process-wide blocking wait from Crystal's point of view: while
    # it sleeps in C, this cooperative scheduler cannot run another fiber. Long-lived surfaces
    # therefore use the generous default below only for ordinary short-lived contention; the CLI
    # passes its own smaller budget so a command sharing a project with a live TUI fails promptly
    # and can name the retryable condition to the operator (#1118).
    SQLITE_BUSY_TIMEOUT_MS      = 5_000
    DB_CHECKOUT_TIMEOUT_SECONDS =   5.0
    # Pass this for a store that must never delete history: a read-oriented or
    # count-only open, and the MCP server's own store. Named rather than a bare 0 so the
    # intent is legible at the call site and greppable across surfaces.
    #
    # NOTE it only matters where flows are actually INSERTED: `prune` runs solely from the
    # writer batch loop once PRUNE_INTERVAL inserts accumulate, so a purely reading open never
    # sweeps regardless of what it passes.
    RETENTION_UNLIMITED = 0
    # Inserts between retention sweeps — amortizes the prune cost.
    #
    # A sweep deletes at most twice this many flows (see `prune`), so it is also what bounds one
    # sweep's writer stall: each one runs on the writer fiber, and the rows it removes are the
    # OLDEST, i.e. cold, so SQLite walks every one's overflow chain from disk to free it. At 2000
    # a sweep at the default cap froze capture and the TUI for 0.3–2.5 s; at 500 it is a quarter
    # of the rows per sweep, and the fixed part (two COUNTs, the h2 reap) is a few ms.
    PRUNE_INTERVAL = 500

    # Newest `events` rows kept. Every surface writes them (job lifecycle, agent actions, binding
    # warnings, config changes — `spec/store/event_source_registry_spec.cr` is what counts the
    # producers, so this does not carry a number that drifts), so a long-lived project
    # accumulates them for as long as it is used; `trim_events` gives the rows back, on the
    # cadence below.
    #
    # A COUNT rather than an age: the reader is a forward cursor
    # (`events_after(since_id, limit)`), so what an agent tailing the feed needs is that recent
    # rows are still there, not that any particular day is. 50k is far past what any session
    # produces — these are lifecycle rows, not per-request — and keeps the table at a few MB.
    EVENTS_RETENTION = 50_000
    # Event inserts between `events` retention sweeps.
    #
    # `events` needs a cadence of its OWN because the one beside it counts FLOW inserts, and the
    # two surfaces that write the most events insert no flows at all: a `gori mcp` server (every
    # mutating tool call is an `agent_action` row) and a TUI session with capture off (config
    # edits, binding warnings, job lifecycle). For those `prune` — the only caller of
    # `trim_events` — never ran once, so EVENTS_RETENTION was a cap nothing enforced and the
    # table grew for the life of the project. `events_recent` already documents the consequence
    # from the reading end: past the cap its scan window stops short of the feed, and the pane
    # has to qualify "no events match" with how far back it actually looked.
    #
    # A sweep is one index-served MIN lookup on the primary key and, in the common case, no
    # DELETE at all, so 1 000 keeps it far off the write path while bounding the overshoot to
    # 2% of the cap.
    EVENTS_TRIM_INTERVAL = 1_000
    # Ids per statement when a batch write binds an `IN (?,?,…)` list. SQLite caps bound
    # parameters at SQLITE_MAX_VARIABLE_NUMBER, which is 999 on anything built before 3.32 —
    # so a set larger than that does not merely run slower, the statement RAISES and the whole
    # write reports as failed. The multi-select verbs can hand over a full filtered page, so
    # any such statement chunks by this; the chunks stay inside one exec_task, so a batch is
    # still one transaction. Well under 999 to leave room for the SET/WHERE args beside them.
    ID_CHUNK = 400
    # Per-side ceiling on body text fed to the FTS index. Every byte becomes a 3-byte-window
    # token, so this is a WORK budget, measured at roughly 30µs per indexed KiB (SQLite 3.51,
    # arm64, one flow per transaction). Indexing runs off the capture commit (V4), so the cap
    # no longer bounds capture latency directly — it bounds how fast the backlog drains, and
    # how much index a burst leaves to catch up on. At 64 KiB one text response cost the
    # indexer ~2ms; 8 KiB keeps the common case (JSON APIs, small HTML) fully indexed at ~250µs.
    #
    # The trade is search RECALL, not correctness: `body:` (FTS) sees only the first
    # 8 KiB per side, while `body~<regex>` still scans the whole stored BLOB, so anything
    # past the cap stays findable — just with a table scan instead of an index hit. Raising
    # this affects only flows indexed AFTERWARDS; already-indexed rows keep their entries.
    FTS_INDEX_MAX = 8 * 1024

    @events : Channel(FlowEvent)?
    # Second post-commit notification channel feeding the Probe analyzer. Separate from
    # `@events` because a Crystal Channel is single-consumer — the TUI history refresh and
    # Probe can't share one. Same best-effort drop-on-full semantics (see #publish).
    @probe_events : Channel(FlowEvent)?
    # Third parallel feed, for the Authorize tab's passive replay. A Crystal Channel is
    # single-consumer, so each watcher of the live flow stream needs its own — the TUI history
    # refresh, Probe and Authorize cannot share one. Same best-effort drop-on-full semantics.
    @authorize_events : Channel(FlowEvent)?
    # The writer fiber's connection. Taken from the pool with `checkout` rather than borrowed
    # for the fiber's whole lifetime with `using_connection`, because a write that fails can
    # leave a SQLite connection unusable and the loop has to be able to throw it away (#752 —
    # see `writer_conn`). Nil before the loop takes its first one and after it gives the last
    # one back; only the writer fiber sets it, and only `flow_changes` reads it from outside.
    @writer_conn : DB::Connection?

    # crystal-sqlite3 form-decodes the URI path into the filename. Encode the whole
    # path so literal '+', '#', '%' and leading '//' survive URI parsing unchanged.
    def self.sqlite_url(path : String, query : String) : String
      "sqlite3:#{URI.encode_path_segment(path)}?#{query}"
    end

    # Opens (and migrates) the database. `events`, when given, receives
    # best-effort post-commit notifications for the live TUI; pass nil in
    # headless mode (no consumer => nothing to publish). `probe_events` is the parallel
    # feed for the Probe analyzer (nil when Probe isn't running). `retention_flows` caps
    # the kept history (0 = unlimited).
    #
    # `durable: false` never waits for the disk (`synchronous=off`). Only for a database that dies
    # with this process, such as the Fuzzer's spool: a crash may corrupt it. Its fsyncs run on
    # the thread the proxy shares, so a spool that kept up with large responses stalled both.
    #
    # `read_only` opens a store that never writes: no writer fiber, and so no background FTS
    # indexer either. SQLite allows exactly one writer, so a second gori process that opens the
    # same project only to READ it (`gori mcp --read-only`, `gori run history`, a count for a
    # delete preview) should not be contending for that slot at all — see the note on
    # @read_only in #initialize (#752).
    #
    # `background_index` is the idle FTS drain on the writer fiber. The capture-lock holder
    # (the TUI that is actually proxying) should leave it on: that is the process that should
    # keep the index current. Every other long-lived opener — `gori mcp` even with actions
    # enabled, a view-only second TUI — passes false, because an idle tick that takes the
    # write lock is the #752 two-writer condition, and those surfaces already drain on demand
    # (`index_pending!` before a `body:` query). Ignored when `read_only` (there is no writer).
    #
    def self.open(path : String, events : Channel(FlowEvent)? = nil,
                  probe_events : Channel(FlowEvent)? = nil,
                  retention_flows : Int32 = RETENTION_DEFAULT,
                  authorize_events : Channel(FlowEvent)? = nil,
                  read_only : Bool = false,
                  background_index : Bool = true,
                  events_retention : Int32 = EVENTS_RETENTION,
                  busy_timeout_ms : Int32 = SQLITE_BUSY_TIMEOUT_MS,
                  checkout_timeout_seconds : Float64 = DB_CHECKOUT_TIMEOUT_SECONDS,
                  durable : Bool = true) : Store
      # `cache_size` is negative because SQLite reads that as KiB rather than pages: -64000
      # is 64 MiB. The default is -2000 (2 MiB) PER CONNECTION, which on a long-lived project
      # means every unindexed History filter re-reads pages off disk with almost no reuse —
      # and `flows` rows carry the request/response BLOBs inline, so those pages are large
      # (see the measurement in schema.cr's index comments).
      #
      # `max_idle_pool_size` is deliberately LEFT at crystal-db's default of 1, even though
      # raising it would stop the pool rebuilding connections under concurrent readers (each
      # new one re-runs this pragma set plus `create_function` for the byte-safe REGEXP).
      # Measured at 4: a raw pool write alongside the writer fiber's own held connection left
      # `#close` unable to checkpoint, so the db file stayed at 4096 bytes with a 1 MB `-wal`
      # beside it — no data lost, SQLite replays it on the next open, but the main file then
      # understates the project, `Compact` reclaims nothing (spec/store/compact_spec.cr
      # catches exactly this), and copying just the `.db` loses the tail. gori's close path
      # depends on the pool closing every connection to get SQLite's last-connection
      # checkpoint, and that only holds at 1. Raise this only with that fixed first.
      # The COVERING INDEX over every column `SELECT_ROW` reads (`idx_flows_list`, schema V37)
      # was tried once on top of this (#665) and reverted: with 8 KB bodies it bought
      # 7.5 ms -> 6.5 ms at 100k rows, because every row fit its leaf page and this cache held
      # them. That measurement was the wrong corpus, not the wrong idea. With realistic MB
      # bodies (200k flows / 6.5 GB, 2% of 0.5–2 MB) the leaf pages scatter between overflow
      # pages across the whole file, no cache holds them, and every column after the BLOBs is
      # an overflow-chain walk — `host:` with no match took 121 ms, `src:repeater` 1061 ms;
      # the index answers both in under 10 ms (V37 has the numbers). The filters that scan the
      # BLOBs themselves (`header:`, index-free `body:`, `body~`) are still out of its reach.
      #
      # `max_pool_size` is bounded BECAUSE of `cache_size`: crystal-db's default is unlimited,
      # and 64 MiB is a per-CONNECTION ceiling, so N concurrent readers (the TUI render fiber,
      # the writer, the probe passive and catch-up fibers, a second `gori mcp` process) could
      # each claim one. Eight caps the worst case at ~512 MiB instead of unbounded, and is
      # well past the handful of readers gori actually runs at once.
      url = sqlite_url(path, "journal_mode=wal&synchronous=#{durable ? "normal" : "off"}&busy_timeout=#{busy_timeout_ms}" \
                             "&cache_size=-64000&max_pool_size=8&checkout_timeout=#{checkout_timeout_seconds}")
      info = refuse_non_database(path)
      refuse_foreign_database(path, info, read_only, busy_timeout_ms)
      # Announce that this process has the database open, for as long as it is (see OpenLock).
      # Taken BEFORE `DB.open` so the window in which a peer could delete the file out from
      # under a half-built store does not exist.
      #
      # It RAISES rather than returning nil in one case — a peer holding the EXCLUSIVE lock
      # (a compact's strip+VACUUM, a delete's rm_rf) still holding it after ~2s — and that
      # raise is deliberately NOT rescued here. An open that proceeds past it is a store whose
      # existence the destructive process cannot see, which is the whole point of the lock; a
      # `Gori::Error` is what every caller of this method already recovers from (the picker's
      # `open_failure_reason`, MCP `switch_project`'s error result, the CLI's rescue), and it
      # names the path, so the operator is told to try again rather than shown an empty project.
      # Nothing is open yet at this point, so there is nothing to unwind.
      open_lock = OpenLock.try_shared(path)
      db = begin
        DB.open(url)
      rescue ex
        open_lock.try(&.close)
        raise ex
      end
      # Everything between DB.open and handing the pool to `new` has to be unwound on
      # failure, because `db` is a live connection POOL and nothing else has a reference
      # to it yet: an escaping exception left the sqlite handle (plus its -wal/-shm)
      # open for the rest of the process. That is not a one-shot cost — every surface
      # that opens a project RECOVERS from a failed open and keeps running: the TUI
      # picker falls back to the project list with `open_failure_reason` (app.cr),
      # MCP `switch_project` answers an error and stays bound to the old project, and
      # both `delete_project`'s dry run and `gori run project delete`'s preview open a
      # short-lived handle they report `nil` counts for. Each retry against the same
      # unopenable project leaked another descriptor, so a session that repeatedly
      # bumped into one corrupt project ran the process out of fds.
      #
      # `compact`/`measure` next door already wrap their own DB.open in begin/ensure;
      # this was the one sibling without it.
      begin
        harden_permissions(path)
        configure_connections(db)
        Schema.migrate!(db, read_only: read_only)
        apply_query_only(db) if read_only
      rescue ex
        db.close rescue nil
        open_lock.try(&.close)
        raise ex
      end
      # Past this point the Store owns the pool and closes it in #close.
      new(db, events, probe_events, retention_flows, authorize_events: authorize_events,
        open_lock: open_lock, read_only: read_only,
        background_index: background_index && !read_only,
        events_retention: events_retention)
    end

    # Memory-mapped read window. The default is 0 — every read is a `read()` syscall — and
    # gori's workload is read-heavy and mostly-append, which is the shape mmap is for. Not a
    # URL parameter: crystal-sqlite3's `Options` knows only busy_timeout, cache_size,
    # foreign_keys, journal_mode, synchronous and wal_autocheckpoint, so this one is issued
    # per connection below.
    MMAP_SIZE = 256 * 1024 * 1024

    # WAL pages the writer lets accumulate before its COMMIT runs an automatic checkpoint
    # (SQLite's default is 1000). That checkpoint runs synchronously inside the writer's
    # COMMIT, on the one scheduler thread every proxy fiber shares, and on macOS the system
    # SQLite is built with `checkpoint_fullfsync` on, so each one is ~2 F_FULLFSYNC (~4 ms).
    # Profiled under keep-alive proxy load it was 11-31% of busy time (h1) and 28% (h2).
    # 4000 pages (~16 MB at 4 KiB) runs a quarter as many checkpoints, and hot index pages
    # rewritten between them are copied back once instead of four times. The cost is a longer
    # single stall when one does run (max ~16-20 ms vs ~12-16 ms in a commit-latency bench
    # with the fsyncs in, while commits over 2 ms fell from ~88 to ~21 per 6000).
    # checkpoint_fullfsync stays on: it is what makes a checkpoint durable on Apple hardware.
    WAL_AUTOCHECKPOINT_PAGES = 4000

    # `journal_size_limit`: after a checkpoint resets the WAL, the next write truncates the
    # file back to this size. Without it the `-wal` keeps its high-water mark forever — a
    # long-lived reader (a second `gori mcp`, a slow export) that holds a checkpoint back
    # can grow it far past the autocheckpoint size, and it would stay that big on disk.
    WAL_SIZE_LIMIT = 64 * 1024 * 1024

    # The writer's own page cache, in KiB (negative = KiB, as in the URL's -64000). The pool's
    # 64 MiB is sized for READERS re-scanning BLOB-heavy `flows` pages under a History filter;
    # the writer holds its connection for the life of the store and mostly appends, so its
    # cache fills with pages it never reads again and stays resident. Measured over 60 s of
    # keep-alive proxy load (`gori run capture`): throughput no lower at 8 MiB, peak RSS
    # 185 -> 129 MB.
    WRITER_CACHE_KIB = -8000

    # THE one place a fresh pool connection is configured.
    #
    # crystal-db's `setup_connection` ASSIGNS its block (`@setup_connection = proc` in
    # db/database.cr) rather than appending, so a second caller silently REPLACES the first.
    # Splitting this in two would therefore have dropped whichever ran earlier — and the
    # earlier one is what makes REGEXP byte-safe, so a `body~` scan over a binary body would
    # have started crashing again with nothing to point at. Anything a new connection needs
    # belongs in this block, not in a second `setup_connection` call.
    #
    # `Store::Compact` deliberately does NOT come through here: it opens its own handle
    # (`compact_url`), which is also why its `VACUUM` never runs against an mmap'd file.
    private def self.configure_connections(db : DB::Database, *, query_only : Bool = false) : Nil
      db.setup_connection do |conn|
        next unless sqlite = conn.as?(SQLite3::Connection)
        # Byte-safe REGEXP before any query runs, so a binary body can't crash a
        # `body~`/`header~` scan or a regex scope rule. See SafeRegexp.
        SafeRegexp.install_fn(sqlite.to_unsafe)
        # The Scope match functions, for the rule shapes whose native SQL spelling does not
        # mean what the in-memory lens means (see ScopeMatch).
        ScopeMatch.install(sqlite.to_unsafe)
        # `gori_cache_status(response_head)` for QL `cache:` — computed on read, so it costs a
        # query that names the field and nothing else (see CacheStatusFn).
        CacheStatusFn.install(sqlite.to_unsafe)
        sqlite.exec("PRAGMA mmap_size = #{MMAP_SIZE}")
        # After migrate. A read-only store must not be able to write even if a caller forgets
        # the @writes-closed degradation — SQLite refuses the statement instead of taking
        # the WAL write lock (#752).
        sqlite.exec("PRAGMA query_only = ON") if query_only
      end
    end

    # Pin `PRAGMA query_only` on a pool that has already migrated. `setup_connection` REPLACES
    # its block, so this re-installs the full connection setup (regexp, mmap, query_only) for
    # connections checked out later, and stamps the pragma on the one migrate already used.
    private def self.apply_query_only(db : DB::Database) : Nil
      configure_connections(db, query_only: true)
      db.using_connection do |conn|
        conn.exec("PRAGMA query_only = ON")
      end
    end

    # The 16-byte header every SQLite database file starts with: 15 ASCII bytes plus the
    # terminating NUL. Written as an escape — a raw NUL in a source literal is invisible.
    SQLITE_MAGIC = "SQLite format 3\u0000".to_slice

    # What one pass over another project's database is worth reading while it is open: the
    # flow count below, and the operator's `description`. A LISTING wants both and must not
    # pay two opens for them — on a host holding a project per worktree that is hundreds of
    # extra file opens, which is the cost #1085 went to some trouble to remove.
    #
    # The description read has its own rescue, deliberately: it is the OPTIONAL half, and a
    # database old enough to have no `settings` table must still yield its flow count rather
    # than have the outer rescue turn the whole census into "could not measure". The issue
    # count is optional the same way, for a database from before the `issues` table: MCP
    # `list_projects` reports it beside `flows`, as the `switch_project` receipt does.
    record ProjectCensus, flows : Int64?, description : String?, issues : Int64? = nil

    # How many flows a project database holds (`.flows`), WITHOUT opening it as a Store.
    #
    # `Store.open` migrates (a WRITE), takes the shared open lock and installs the 64 MiB
    # page cache — none of which a census wants, and the migration alone rewrites the file,
    # so a census of N projects would rewrite N databases. This is the read-only
    # counterpart: one connection, one aggregate, and no pragmas but the busy timeout.
    #
    # A `nil` count means "could not tell" — missing, unreadable, not a database, or a schema with
    # no `flows` table (a project half-created by an older gori). Every caller must treat
    # that as NOT empty: hiding a project the census failed to measure makes it invisible,
    # and invisible is a worse failure than noisy.
    #
    # The db file's mtime is put back afterwards. `Project#last_modified` — the ONE fact
    # deciding which project every surface defaults to — is the NEWER of the db file's mtime
    # and its WAL's, and closing the LAST connection to a database whose WAL is dirty
    # checkpoints it: the db file is rewritten (stamped "just active" for no reason but
    # having been listed) and the WAL is deleted. Restoring keeps a census from re-ordering
    # the projects — and it restores to the ACTIVITY time, not the db file's own old stamp:
    # for a project whose last session left a dirty WAL (a crash, a SIGKILL), the WAL's
    # mtime IS the last activity, and the checkpoint just destroyed the only file carrying
    # it. Putting the db file back to its pre-census value would then make `gori run project
    # list` sort a project by one time and print another, and every later reader (MCP
    # `list_projects`, the TUI picker) would see the older time for good.
    def self.project_census(path : String) : ProjectCensus
      read_quietly(path) do |db|
        flows = db.scalar("SELECT COUNT(*) FROM flows").as(Int64)
        desc = begin
          db.query_one?("SELECT value FROM settings WHERE key = ?", Project::DESCRIPTION_KEY,
            as: String).try(&.presence)
        rescue
          nil
        end
        issues = begin
          db.scalar("SELECT COUNT(*) FROM issues").as(Int64)
        rescue
          nil
        end
        ProjectCensus.new(flows, desc, issues)
      end || ProjectCensus.new(nil, nil)
    end

    # Whether a project database holds nothing anyone put there: every table empty but the ones
    # gori fills by itself (SQLite's bookkeeping, the FTS index's own rows, and the `env.syntax`
    # setting a new project is stamped with). Every table, not a list of the ones that hold
    # operator data, so a table a later migration adds counts as content until said otherwise.
    # nil when it cannot tell, which `gori run project prune` reads as "keep".
    def self.project_empty?(path : String) : Bool?
      read_quietly(path) do |db|
        db.query_all("SELECT name FROM sqlite_master WHERE type = 'table'", as: String).none? do |table|
          next false if table.starts_with?("sqlite_") || table.starts_with?("flows_fts")
          where = table == "settings" ? " WHERE key <> '#{Env::PROJECT_SYNTAX_KEY}'" : ""
          db.scalar(%(SELECT EXISTS (SELECT 1 FROM "#{table.gsub('"', %(""))}"#{where}))) == 1
        end
      end
    end

    # One read-only connection to another project's database, its mtimes put back after (see
    # `project_census`). nil when the file is missing, not a database, or the read raised.
    private def self.read_quietly(path : String, &)
      return nil unless File.exists?(path)
      # Same pre-flight `Store.open` and `Compact.measure` run, and for the first of their
      # two reasons: a non-database file leaks the driver's fd inside `DB.open`, and this
      # is a path that opens hundreds of files in one command.
      refuse_non_database(path)
      wal = "#{path}-wal"
      dir = File.dirname(path)
      db_before, wal_before = mtime_of(path), mtime_of(wal)
      # A project with no `.id` sidecar takes `Project#created` from this mtime, and
      # creating or deleting the WAL is a directory entry change.
      dir_before = mtime_of(dir)
      wal_written = written_wal_time(wal)
      activity = newer(db_before, wal_written)
      db = DB.open(sqlite_url(path, "busy_timeout=2000"))
      # Both stamps once this connection is open, and again before it closes. This read writes
      # neither file, so a change between the two is ANOTHER process writing the project right
      # now (a capturing TUI, a second `gori mcp`), and putting the old time back would set its
      # activity back past that write: the listing would reorder the registry it was asked to
      # read. Taken after the open, because the open itself can touch the WAL (see below). An
      # EMPTY WAL is no write and is read as none on both sides: it is what a reader leaves
      # (this connection's first read creates a missing one, and so does another census for
      # the milliseconds it runs), so its coming, going or time says nothing about the project.
      opened = {mtime_of(path), written_wal_time(wal)}
      begin
        db.exec("PRAGMA query_only = ON")
        yield db
      ensure
        peer_wrote = {mtime_of(path), written_wal_time(wal)} != opened
        db.close
        # Both files, each to what a reader must still get. The db file goes to the ACTIVITY
        # time, not its own old stamp, and it goes there whenever the WAL is GONE, moved or
        # not: a checkpoint rewrites the db file and deletes the WAL that carried the time,
        # but a journal SQLite cannot replay is dropped WITHOUT touching the db file (Linux;
        # measured on CI), and then nothing carries the time at all. On macOS the same journal
        # is instead RESET in place — the file stays, truncated, stamped now — and one the
        # open created did not exist before; a WAL stamped "now" is exactly the "just active
        # for having been listed" this whole restore exists to prevent, one file over, so the
        # WAL is put back to what it had.
        unless peer_wrote
          put_back(path, db_before, activity, force: !wal_before.nil? && mtime_of(wal).nil?)
          put_back(wal, wal_before, wal_written || activity)
          put_back(dir, dir_before, dir_before)
        end
      end
    rescue
      nil
    end

    private def self.mtime_of(file : String) : Time?
      File.info?(file).try(&.modification_time)
    rescue File::Error
      nil
    end

    # The time of a WAL that holds frames, nil for a missing or empty one (see `read_quietly`).
    private def self.written_wal_time(wal : String) : Time?
      File.info?(wal).try { |info| info.modification_time if info.size > 0 }
    rescue File::Error
      nil
    end

    # The newer of the two — the same rule `Project#last_modified` applies to the same two
    # files, so what the census restores is what the picker reads.
    private def self.newer(db : Time?, wal : Time?) : Time?
      return db unless wal
      return wal unless db
      db > wal ? db : wal
    end

    # Put `file`'s modification time to `to` when a read-only open moved it off `before`
    # (a file the open CREATED — `before` nil — moved too), or unconditionally under
    # `force` (the file is still where it was, but the time it stood for lived elsewhere).
    # Best-effort in every direction: a project that vanished mid-census, or one owned by
    # another user, is left alone rather than raising into the caller.
    #
    # `utime` takes an access time too, and `File::Info` does not expose the one this file
    # had, so the mtime stands in for it. atime is not a fact gori reads anywhere; mtime is.
    private def self.put_back(file : String, before : Time?, to : Time?, *, force : Bool = false) : Nil
      return unless to
      now = mtime_of(file)
      return if now.nil? || (now == before && !force)
      File.utime(to, to, file)
    rescue File::Error
      # best-effort
    end

    # Refuse a path that exists but is not a SQLite database, BEFORE the driver is asked to
    # open it. Two independent reasons, both about this exact URL:
    #
    # 1. The driver LEAKS the fd on this input. `SQLite3::Connection#initialize` calls
    #    `sqlite3_open_v2` (which succeeds on any file — sqlite reads the header lazily) and
    #    then execs the pragmas this URL carries; `PRAGMA journal_mode=wal` is what actually
    #    reads page 1, fails SQLITE_NOTADB, and unwinds the constructor through a bare
    #    `rescue raise DB::ConnectionRefused` that never closes the handle it opened. Since
    #    `DB.open` eagerly builds the pool's first connection, the leak happens INSIDE
    #    DB.open — before `Store.open` holds anything it could close. Measured at exactly
    #    one descriptor per attempt, and every surface here retries: the TUI picker returns
    #    to the project list and lets the operator pick again, MCP `switch_project` stays
    #    bound and answers an error. The same URL WITHOUT pragmas leaks nothing, which is
    #    what pins the cause on the pragma exec rather than on the open.
    # 2. It is the only one of the unopenable cases whose real reason is knowable here.
    #    `DB::ConnectionRefused` carries a nil message, so "this file is not a database",
    #    "no read permission" and "that is a directory" arrive indistinguishable — which is
    #    why `Project#open_failure_reason` has to reconstruct a guess from the path. Naming
    #    it at the source means every surface (TUI picker, `gori run`, MCP bind) reports the
    #    same true sentence instead of three re-derivations of it.
    #
    # Only an EXISTING, NON-EMPTY REGULAR file is judged: a missing path and a zero-byte file
    # are both how a new project legitimately starts (sqlite creates/initialises them), and
    # `:memory:` is not a path at all.
    #
    # Answers the stat it judged by (nil for a missing path), so `refuse_foreign_database`
    # reads the same one rather than stat-ing again.
    private def self.refuse_non_database(path : String) : File::Info?
      info = stat_db_path(path)
      return unless info # missing: a new project
      raise Gori::Error.new("cannot open #{path}: that is a directory, not a database file") if info.directory?
      # Judged from the TYPE, before any open. A pipe/socket/device is not a database, and
      # deciding that from `stat` rather than from its contents means this never opens one:
      # a FIFO reports size 0 and yields nothing to read, so a content-based check would
      # either wave it through to the driver or block on the open waiting for a writer.
      unless info.file?
        raise Gori::Error.new("cannot open #{path}: not a regular file (#{info.type.to_s.downcase}), so not a database")
      end
      return info if info.size.zero? # empty file: sqlite initialises it in place
      header = begin
        File.open(path) do |file|
          buf = Bytes.new(SQLITE_MAGIC.size)
          file.read_fully?(buf) ? buf : nil
        end
      rescue
        return info # unreadable / vanished — let the driver produce the error, it does not leak on those
      end
      return info if header == SQLITE_MAGIC
      # Same shape and the same key phrase as the five other surfaces that report an
      # unopenable db (`Project#open_failure_reason`, `gori run`, `gori run capture`, `gori
      # mcp`), so one failure keeps being described one way. "wrong file header" rather than
      # their "(or unreadable)": this path READ the file, so unreadability is ruled out.
      raise Gori::Error.new("cannot open #{path}: not a valid SQLite database (wrong file header)")
    end

    # `File.info?` answers nil only for a missing path; a symlink loop (ELOOP) or a parent
    # gori cannot search (EACCES) raises. That was left to the driver, whose
    # `DB::ConnectionRefused` has no message, and `refuse_foreign_database`'s own stat raised
    # the bare `File::Error` first: `gori run` printed a backtrace. Named here, in the house
    # "cannot open <path>:" phrase `Project#open_failure_reason` keys on.
    private def self.stat_db_path(path : String) : File::Info?
      File.info?(path)
    rescue ex : File::Error
      reason = ex.os_error.try(&.message) || ex.message || ex.class.name
      raise Gori::Error.new("cannot open #{path}: #{reason.downcase}")
    end

    # Refuse a SQLite file that is not a gori project, BEFORE anything below writes to it
    # (#1171). `Store.open` is not a reader: the open lock drops `<path>.open.lock` beside the
    # file, the URL's `journal_mode=wal` switches it to WAL and leaves `-wal`/`-shm`,
    # `harden_permissions` chmods it 0600, and `Schema.migrate!` creates gori's 40-odd tables
    # in it — a read-only open included, because a STALE gori schema must still migrate. So a
    # mistyped `gori run history --db places.sqlite` rewrote another tool's database and then
    # printed "no flows". Everything here is judged through a short connection of its own,
    # opened without a pragma that writes, and closed before any of that happens.
    #
    # What counts as gori's: `user_version` 0 with no tables (a database nobody has
    # initialised yet), or a nonzero `user_version` beside a `flows` table (V1 created it, no
    # migration drops it). A version-0 file WITH tables is someone else's — gori's migrations
    # are one transaction, so a half-migrated gori file does not exist — and so is a nonzero
    # version with no `flows`: the version is another application's own counter, and
    # migrating from it would run gori's ALTERs against that application's tables.
    #
    # An EMPTY database (a 0-byte file, or one with no tables) is refused only on a
    # READ-ONLY open. There is nothing in it to read, and initialising it would be the same
    # write the read path must not make; a writable open (`run import --db`, `capture --db`,
    # "created if absent") keeps turning an empty file into a project, as it always has.
    #
    # A connection that cannot be made or read here (busy past the timeout, unreadable)
    # does NOT refuse: this check exists to name a foreign file, and the open below already
    # reports those failures in its own words.
    #
    # *info* is `refuse_non_database`'s stat of the same path (nil: missing).
    private def self.refuse_foreign_database(path : String, info : File::Info?, read_only : Bool, busy_ms : Int32) : Nil
      return unless info && info.file?
      if info.size.zero?
        return unless read_only
        raise Gori::Error.new("cannot open #{path}: not a gori project (the file is empty, and a read-only open does not create one)")
      end
      version, tables = begin
        peek_schema(path, busy_ms)
      rescue DB::Error | SQLite3::Exception | IO::Error
        return
      end
      if version == 0
        if tables.empty?
          return unless read_only
          raise Gori::Error.new("cannot open #{path}: not a gori project (the database is empty, and a read-only open does not create one)")
        end
        shown = tables.first(3).join(", ") + (tables.size > 3 ? ", …" : "")
        raise Gori::Error.new("cannot open #{path}: not a gori project (it holds tables gori did not create: #{shown})")
      end
      return if tables.includes?("flows")
      raise Gori::Error.new("cannot open #{path}: not a gori project (schema version #{version}, but no flows table)")
    end

    # `user_version` and the user table names, through a connection that writes nothing:
    # no `journal_mode` in the URL (that pragma is what converts a file to WAL), and
    # `query_only` on the one connection the reads then use.
    private def self.peek_schema(path : String, busy_ms : Int32) : {Int32, Array(String)}
      DB.open(sqlite_url(path, "busy_timeout=#{busy_ms}")) do |db|
        db.using_connection do |conn|
          conn.exec("PRAGMA query_only = ON")
          version = conn.scalar("PRAGMA user_version").as(Int64).to_i
          tables = conn.query_all("SELECT name FROM sqlite_master WHERE type = 'table' " \
                                  "AND name NOT LIKE 'sqlite\\_%' ESCAPE '\\' ORDER BY name", as: String)
          {version, tables}
        end
      end
    end

    # The db (and its WAL/SHM sidecars) hold captured request/response bytes — cookies,
    # Authorization headers, credentials in POST bodies. Lock them to 0600 so the secret
    # store isn't world-readable even if the enclosing dir's perms are ever loosened or the
    # file is copied out. Best-effort (the owner-only 0700 project dir is the primary guard,
    # and it covers a sidecar SQLite may (re)create later that we can't chmod here); mirrors
    # cert_authority.cr locking the CA key. `:memory:`/absent paths just no-op via the rescue.
    #
    # The sidecars are named after the RESOLVED database, as SQLite names them. Beside a `--db`
    # that is itself a link, `<link>-wal` is not SQLite's file, and chmod would follow it.
    private def self.harden_permissions(path : String) : Nil
      real = Paths.real_file(path)
      File.chmod(real, 0o600) rescue nil
      File.chmod("#{real}-wal", 0o600) rescue nil
      File.chmod("#{real}-shm", 0o600) rescue nil
    end

    # Count of write batches that failed (e.g. disk full) — surfaced in the TUI
    # so the operator knows capture stopped persisting.
    def write_failures : Int32
      @write_failures.get
    end

    def initialize(@db : DB::Database, @events : Channel(FlowEvent)? = nil,
                   @probe_events : Channel(FlowEvent)? = nil,
                   @retention_flows : Int32 = RETENTION_DEFAULT,
                   @authorize_events : Channel(FlowEvent)? = nil,
                   @prune_interval : Int32 = PRUNE_INTERVAL,
                   @events_retention : Int32 = EVENTS_RETENTION,
                   @events_trim_interval : Int32 = EVENTS_TRIM_INTERVAL,
                   @open_lock : OpenLock? = nil,
                   @read_only : Bool = false,
                   @background_index : Bool = true)
      @writes = Channel(WriteOp).new(1024) # widened: h2 frames now queue fire-and-forget
      @done = Channel(Nil).new
      @closed = false # see #close: a second drain would park forever on @done
      @before_close = [] of ->
      @write_failures = Atomic(Int32).new(0)
      @h2_frames_dropped = Atomic(Int32).new(0)
      @inserts_since_prune = 0
      @events_since_trim = 0
      @h2_unattributed_reaped = false # writer-fiber-only; see `prune`
      @reaped_h2_conns = [] of Int64  # writer-fiber-only; see `prune`
      # Writer-fiber-only hint: does `flows.fts_dirty = 1` possibly have rows? Starts true so a
      # db reopened with a backlog (a killed process, or a batch dropped under saturation) gets
      # drained without waiting for a capture to hint at it; set false the moment an indexing
      # batch comes back empty, and true again whenever a committed batch dirtied a row. Only a
      # HINT — it decides how eagerly the writer wakes to index, never whether a row is indexed
      # (the `fts_dirty` column is the truth). Single writer fiber ⇒ no lock.
      @fts_backlog_hint = true
      # Bumped after every committed probe_issues mutation (upsert/delete/status).
      # The TUI polls this every main-loop tick — more reliable than PRAGMA data_version
      # (same-process writer visibility is flaky) or the droppable Probe event channel.
      @probe_generation = 0_i64
      # Set only when the writer's connection RELEASE raised (see writer_loop). It is the exact
      # predicate for "this connection is half-closed", which is what #close must not re-close.
      @writer_teardown_failed = false
      # Set by `writer_connection_loop` once its loop has returned, so `writer_loop`'s rescue can
      # tell "the connection release raised" from "the loop itself died".
      @writer_loop_exited = false
      # Set when a write on the writer's connection failed, so the NEXT use of that connection
      # takes a fresh one instead (see `writer_conn`). Writer-fiber-only, like @fts_backlog_hint.
      @writer_conn_suspect = false
      # What `flow_changes` reports besides the writer connection's own counter. Written by the
      # writer fiber only, each right after the commit it describes.
      @writer_conn_epoch = 0
      @silent_flow_changes = 0_i64
      @flows_indexed = 0_i64
      # What `edit_mark` reports besides that counter, under the same rule.
      @edit_commits = 0_i64
      # A read-only store starts no writer fiber, so it does not contend for SQLite's one
      # writer slot. Closing @writes here, before anything can send, is what makes the rest
      # of the class need no read-only branches: every write API already treats a closed
      # channel as "the store is going away" and degrades. The fiber below is still spawned
      # so `#close` keeps its one `@done` sender.
      @writes.close if @read_only
      spawn(name: "gori-store-writer") do
        # `ensure`, not a bare sequence. `#close` parks on `@done.receive` for a value this
        # fiber sends exactly once as it exits, so ANY escape from `writer_loop` leaves that
        # receive waiting on a sender that no longer exists — and that is a HANG, which no
        # `store.close rescue nil` guard can catch. `writer_loop` rescues around each batch for
        # this reason, but the batch rescue cannot cover the teardown of the connection the
        # loop borrowed, and that teardown is exactly where the escape came from (see the
        # rescue inside `writer_loop`). Making the send unconditional means a writer that dies
        # for any future reason degrades to "writes stop" instead of "gori never exits".

        writer_loop unless @read_only
      ensure
        @done.send(nil)
      end
    end

    # Does this store refuse to write? (`gori mcp --read-only`, a count-only open.)
    #
    # Every write API no-ops on one, and no writer fiber exists to contend for SQLite's single
    # writer slot. The one write it can still make is the schema migration at open, and only
    # when the database is genuinely behind this binary (see Schema.migrate!).
    #
    # Callers that read the FTS index must consult this: `index_pending!` cannot drain on a
    # read-only store, so a non-zero `fts_backlog` there is permanent for this process and a
    # `body:` query will under-report until whoever owns the writer catches up.
    def read_only? : Bool
      @read_only
    end

    # Stop the idle FTS drain on this store's writer. Explicit `index_pending!` / `flush`
    # still run: those are ops on `@writes`, not the timeout tick. Called by a view-only
    # Session once it fails to take the capture lock — the capturer beside it already
    # drains, and a second idle writer is the #752 contention.
    def pause_background_index : Nil
      @background_index = false
    end

    # Monotonic counter of committed probe_issues writes. Single-threaded fiber
    # scheduler: plain Int64 is enough (no -Dpreview_mt).
    def probe_generation : Int64
      @probe_generation
    end

    # Ops taken by EVERY store's writer fiber in this process, cumulative. A liveness signal,
    # not a count of rows: a change between two reads means something wrote in between (read
    # by `IdleGc` so it never collects under capture). Process-wide on purpose, since the GC
    # heap it guards is. Single-threaded scheduler: plain Int64 (no -Dpreview_mt).
    @@write_ops = 0_i64

    def self.write_ops : Int64
      @@write_ops
    end

    # --- write API (called from proxy fibers) --------------------------------
    #
    # BARRIER NOTE: a returned flow write is committed and readable through every projection
    # query — but NOT necessarily through `body:`/free-text yet. Trigram indexing moved off the
    # commit path (V4/`fts_dirty`), so a caller that must see its own write in an FTS query
    # calls #flush (or #index_pending!) first; a live surface reports #fts_backlog instead.

    # Inserts a Pending flow (request captured) and returns its new id.
    # Blocks the caller until the row is committed.
    # The blocking writers tolerate a shutdown race: a proxy fiber may still be
    # capturing when Store#close closes @writes, and a send/receive on a closed
    # channel would otherwise raise into (and tear down) that fiber. Dropping the
    # late row on shutdown is the right degradation (mirrors insert_h2_frame).
    def insert_flow(req : CapturedRequest) : Int64
      insert_flow_deferred(req).receive
    end

    # The same insert, without waiting for it: the returned channel answers the id once the row
    # is committed (0 when the store is closing or the batch rolled back). For a caller that has
    # more to do before it needs the id — the h2 frame pump, whose next frame may belong to
    # another stream. The writer is FIFO, so a write the caller queues after receiving the id
    # can never land before this row.
    def insert_flow_deferred(req : CapturedRequest) : Channel(Int64)
      reply = Channel(Int64).new(1) # buffered: the writer must never block sending a reply
      begin
        @writes.send(InsertFlow.new(req, reply))
      rescue Channel::ClosedError
        reply.send(0_i64) # store closing — drop the late row instead of raising into the proxy fiber
      end
      reply
    end

    # Insert many flows atomically (one writer transaction). Returns the committed
    # count, or 0 when the store is closing or the batch was rolled back.
    def insert_import_batch(pairs : Array({CapturedRequest, CapturedResponse?})) : Int32
      insert_import_batch_ids(pairs).size
    end

    # Same write, answering with the new flow ids in pair order (empty when the store is
    # closing or the batch rolled back). Blocks until committed. `ws`, when given, is each
    # pair's WebSocket transcript (see `insert_imported_ws`), committed with its flow.
    def insert_import_batch_ids(pairs : Array({CapturedRequest, CapturedResponse?}),
                                ws : Array(Array(ImportedWsMessage))? = nil) : Array(Int64)
      reply = Channel(Array(Int64)).new(1)
      @writes.send(InsertImportBatch.new(pairs, reply, ws))
      reply.receive
    rescue Channel::ClosedError
      [] of Int64
    end

    # Fills in the response side of an existing flow. Blocks until committed.
    def update_response(resp : CapturedResponse) : Nil
      reply = Channel(Nil).new(1) # buffered: the writer must never block sending a reply
      @writes.send(UpdateResp.new(resp, reply))
      reply.receive
    rescue Channel::ClosedError
      nil
    end

    # The same update, queued without waiting for its commit. Nothing is dropped: a full
    # channel still blocks the caller, as `update_response` does. Events still fire only after
    # the commit, so no reader sees the row earlier; only the caller stops waiting.
    def update_response_deferred(resp : CapturedResponse) : Nil
      @writes.send(UpdateResp.new(resp, Channel(Nil).new(1)))
    rescue Channel::ClosedError
      nil
    end

    # Queues one live append (see AppendLive) WITHOUT blocking: true when it was queued, false
    # when the writer is saturated or closing and it was dropped. The caller advances its
    # offset only on true, so a drop makes the next chunk bigger and never leaves a gap.
    def append_live(flow_id : Int64, off : Int64, bytes : Bytes, head : CapturedResponse?,
                    first : Int32 = 0, times : Bytes = Bytes.empty) : Bool
      select
      when @writes.send(AppendLive.new(flow_id, off, bytes, head, first, times))
        true
      else
        false
      end
    rescue Channel::ClosedError
      false
    end

    # Finalizes every still-Pending flow as Error. Called on proxy shutdown so
    # in-flight captures don't linger as orphan Pending rows. Returns the count
    # abandoned. No-op (0) when the store is already closing.
    def abandon_pending!(message : String) : Int32
      reply = Channel(Int32).new(1)
      @writes.send(AbandonPending.new(message, reply))
      reply.receive
    rescue Channel::ClosedError
      0_i32
    end

    # Records one captured WebSocket message for a flow. Blocks until committed
    # (the forward already happened, so the peer is not delayed). `origin` is nil for a peer's
    # frame and names gori for one it injected (V51).
    def insert_ws_message(flow_id : Int64, direction : String, opcode : Int32, payload : Bytes,
                          repeater_id : Int64? = nil,
                          shape : WsShape = WsShape::DEFAULT, origin : String? = nil) : Nil
      queue_ws_message(flow_id, direction, opcode, payload, repeater_id, shape, origin).try(&.receive)
    end

    # The same insert, queued: the returned channel answers once it commits (nil when the store
    # is closing). The proxy relay does not wait, so a chatty socket rides the writer's batching
    # instead of paying one commit per message; a full channel still blocks it, so nothing is
    # dropped. Its `ts` is taken here, at capture, exactly as before.
    def queue_ws_message(flow_id : Int64, direction : String, opcode : Int32, payload : Bytes,
                         repeater_id : Int64? = nil,
                         shape : WsShape = WsShape::DEFAULT, origin : String? = nil) : Channel(Nil)?
      reply = Channel(Nil).new(1) # buffered: the writer must never block sending a reply
      @writes.send(InsertWs.new(flow_id, repeater_id, now_us, direction, opcode, payload, reply, shape, origin))
      reply
    rescue Channel::ClosedError
      nil
    end

    # Called after both tunnel directions and their transcript finish. This is only a wakeup
    # hint for the headless capture printer, so keep it on the same non-blocking, drop-on-full
    # path as ordinary flow events (P6).
    def notify_tunnel_complete(flow_id : Int64) : Nil
      return if flow_id <= 0
      events = @events || return
      select
      when events.send(FlowEvent.new(flow_id, :tunnel_completed))
      else
        # Same best-effort, non-blocking policy as ordinary flow events; never stall the proxy.
      end
    rescue Channel::ClosedError
      # session shutdown raced with the final tunnel close
    end

    # Restores a flow's captured WebSocket transcript — the import path, where the messages
    # already happened and their timestamps come out of the file rather than off the clock
    # (`ImportedWsMessage` says why that distinction is load-bearing).
    #
    # Inside the `InsertImportBatch` transaction that inserted the flow, so the flow and its
    # transcript commit or roll back together. It used to be a separate writer op per flow
    # whose reply nobody read: a rolled-back transcript left the flow committed, counted as
    # imported, with no messages. Nothing is deleted first — the flow was inserted a moment
    # ago in this very transaction.
    #
    # Rows land in ARRAY order, which is what makes the order survive: `ws_messages` reads back
    # `ORDER BY id`, not by `created_at`, so two messages inside the same microsecond keep the
    # sequence the source recorded.
    private def insert_imported_ws(conn : DB::Connection, flow_id : Int64,
                                   messages : Array(ImportedWsMessage)) : Nil
      messages.each do |msg|
        args = [flow_id, nil, msg.created_at, msg.direction, msg.opcode] of DB::Any
        # See `insert_ws_one`: an empty payload binds SQL NULL and violates the NOT NULL
        # column, which would roll back the whole transaction — and a zero-length TEXT frame
        # is legal per RFC 6455 (an empty heartbeat), so it reaches here.
        slot = Store.blob_slot(args, msg.payload)
        Store.bind_ws_shape(args, WsShape::DEFAULT)
        args << msg.origin
        conn.exec(
          "INSERT INTO ws_messages (flow_id, repeater_id, created_at, direction, opcode, payload, " \
          "fin, rsv, masked, mask_key, frames, declared_len, origin) " \
          "VALUES (?,?,?,?,?,#{slot},?,?,?,?,?,?,?)", args: args)
      end
    end

    # Read-modify-write ONE `settings` row with the READ taken INSIDE the writer's own
    # `BEGIN IMMEDIATE` transaction, so a second gori process cannot land a write between
    # the two halves.
    #
    # ## Why this exists
    #
    # Several of gori's documents are persisted as a whole JSON blob in one settings row —
    # the note set, the session-slot list, the project env vars. Every mutator of those used
    # to be `load` → edit → `set_setting`, and `set_setting` is an unconditional overwrite:
    # the loser of a race commits a document it built from a snapshot taken BEFORE the
    # winner's row landed, so the winner's rows are erased. Both callers see `true` — the
    # write really did commit; what it committed was the peer's work, deleted. MEASURED at
    # 103 surviving notes out of 200 `create_note` calls across two `gori mcp` processes,
    # every one of them reported as `isError:false`.
    #
    # Re-reading immediately before the write (which `create_note` did) narrows the window;
    # it does not close it, because the window is between the two STATEMENTS and not between
    # two calls. Only a transaction that spans both closes it.
    #
    # `saved_views` (schema V18) is the shape that was already immune: a real table, one row
    # per view, `INSERT OR IGNORE` + `changes()`. That is the better long-term answer for
    # these documents too, and it is a schema migration — deliberately NOT done here. The
    # transaction boundary alone takes the loss to zero on the existing rows.
    #
    # ## The contract on the block
    #
    # `block` is handed the row's CURRENT value (nil when the row does not exist) and returns
    # the blob to store, or `nil` to leave the row exactly as it is (the transaction still
    # commits — that is how "no such note id" is expressed without a rollback).
    #
    # It runs on the WRITER FIBER, inside a transaction that may be shared with a burst of
    # capture writes, so it must be pure and fast: no store calls (its own connection is the
    # one held open here), no locks the caller already holds (the caller is parked on the
    # reply channel, so a mutex it holds can never be released from inside), no blocking I/O.
    # A raise would roll back the WHOLE batch, taking unrelated captured flows with it — so
    # one is caught here, logged, and turned into "no write", which the `false` return
    # reports to the caller as a failed mutation.
    #
    # Returns whether the batch COMMITTED. A caller that also needs to know whether its own
    # edit applied (an id it minted, a "not found") captures that in a local from inside the
    # block and reads it after this returns — the reply is only sent after COMMIT.
    #
    # `known` is the value the caller last saw. A row that still holds it is handed to the block
    # as that same object, so the block can tell by identity, and a large one is not copied out.
    #
    # `wait` as in `exec_task_ok`.
    def mutate_setting(key : String, *, known : String? = nil, wait : Bool = true, &block : String? -> String?) : Bool
      failure = nil.as(Exception?)
      committed = exec_task_ok ->(c : DB::Connection) {
        same = known && c.query_one?("SELECT value IS ? FROM settings WHERE key = ?", known, key, as: Int64) == 1
        current = same ? known : c.query_one?("SELECT value FROM settings WHERE key = ?", key, as: String)
        fresh =
          begin
            block.call(current)
          rescue ex
            failure = ex
            nil
          end
        if v = fresh
          c.exec("INSERT INTO settings (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = ?",
            key, v, v)
        end
        nil
      }, wait: wait
      if ex = failure
        # gori.log, not STDERR (#411). The batch itself committed (nothing was written for
        # this key), so the honest answer to the caller is "your mutation did not happen".
        ::Log.error { "settings mutation for #{key} raised and was skipped: #{ex.message}" }
        return false
      end
      committed
    end

    # Blocks until every write enqueued before this call has committed AND the search index
    # has caught up with them. The single writer drains its channel FIFO, so a synchronous
    # round-trip also flushes the fire-and-forget h2-frame writes that precede it (a clean
    # read barrier).
    #
    # The index drain is part of the barrier on purpose: trigram indexing is off-commit
    # (V4/`fts_dirty`), so without it a caller that flushed and then ran a `body:` query
    # would silently under-report — the exact failure the flag exists to prevent. No hot path
    # calls this; it is the one-shot/`spec` barrier, where correctness beats latency. A live
    # surface (the TUI) must NOT use it — it reports #fts_backlog instead of stalling.
    def flush : Nil
      await_writes
      index_pending!
    end

    # Returns once every write queued before it has committed (or the store is closing): the
    # barrier for a caller that queued writes without waiting and must now come after them.
    def await_writes : Nil
      exec_task ->(_c : DB::Connection) { nil }
    end

    # Indexes the whole FTS backlog, blocking until it is empty; returns the flows indexed.
    # Runs on the writer connection (one batch per round-trip) so it interleaves with capture
    # rather than locking it out.
    def index_pending! : Int32
      total = 0
      begin
        loop do
          reply = Channel(Int32).new(1) # buffered: the writer must never block sending a reply
          @writes.send(IndexBatch.new(reply))
          n = reply.receive
          break if n == 0
          total += n
          # This fiber and the writer hand off to each other without ever leaving the run
          # queue empty, and the scheduler polls I/O only when it is: an MCP server's reader
          # could not answer `ping` or read `notifications/cancelled` for the ~2 s a 20k-flow
          # backlog takes. Same shape as the scan loop's yield (#1791).
          Fiber.yield
        end
      rescue Channel::ClosedError
        # store closing — stop draining; the rows stay dirty and durable for the next open
      end
      total
    end

    # How long `drain_fts!` keeps trying, and how long it waits between attempts.
    #
    # `index_pending!` reports a batch that lost SQLite's single writer slot to a capturing
    # peer as "0 indexed" and takes its `break if n == 0` there. That contract is deliberate —
    # a contended write must never hang capture — but it means one call gives up the instant
    # it collides, and the collision is over microseconds later. Measured against a live
    # capture: 4 of 40 one-shot `body:` queries were refused for a backlog that had not
    # drained, and every single one of those succeeded on an immediate re-run. So the refusal
    # was reporting to the operator something the process could have waited out inside one
    # keystroke's worth of time.
    #
    # A second of short sleeps, for the same reason `OpenLock::CONTENTION_BUDGET` is what it
    # is: the callers are one-shot surfaces (a CLI query, an MCP tool, a scan's selection),
    # nothing is proxied on this fiber, and the alternative is handing back a refusal for a
    # transient. Bounded, so a peer that holds the writer indefinitely still ends in a
    # sentence rather than a hang — and the LIVE surface (the TUI) must not call this at all:
    # it reports `fts_backlog` as a note and keeps rendering.
    FTS_DRAIN_BUDGET = 1.second
    FTS_DRAIN_RETRY  = 10.milliseconds

    # Drain the off-commit trigram index and answer what is STILL dirty — 0 when a
    # `body:`/free-text query can now see every stored flow.
    #
    # The return of `index_pending!` says nothing about that (see the constants above), so
    # this reads `fts_backlog` after each attempt and retries a contended one rather than
    # reporting it. The answer is the ONLY thing a caller should branch on; a caller that
    # branches on the drain's return is asking a different question than the one it needs.
    #
    # A read-only store has no writer to drain with, so it answers immediately: waiting a
    # second to learn what is already permanent for this process is pure latency.
    def drain_fts!(budget : Time::Span = FTS_DRAIN_BUDGET) : Int32
      return fts_backlog if read_only?
      index_pending!
      remaining = fts_backlog
      return 0 if remaining.zero?
      deadline = Time.instant + budget
      while Time.instant < deadline
        sleep FTS_DRAIN_RETRY
        index_pending!
        remaining = fts_backlog
        return 0 if remaining.zero?
      end
      remaining
    end

    # Whether any flow is waiting to be (re)indexed: `fts_backlog` stopped at the first row,
    # for a caller that polls it. A failed probe RAISES, unlike `fts_backlog`: its caller
    # decides whether a page is complete, and a failure read as "clean" would hand back a
    # cursor past a match the partial index left out.
    def fts_dirty? : Bool
      !@db.query_one?("SELECT 1 FROM flows WHERE fts_dirty = 1 LIMIT 1", as: Int32).nil?
    end

    # How many flows are waiting to be (re)indexed for `body:`/free-text search — i.e. how
    # far behind the search index is. Capped at FTS_BACKLOG_PROBE_MAX (a bigger number would
    # only ever be shown as "lots"), and answered from the partial index, so it is cheap
    # enough for a live surface to poll. 0 means every stored flow is searchable.
    def fts_backlog : Int32
      @db.scalar("SELECT COUNT(*) FROM (SELECT 1 FROM flows WHERE fts_dirty = 1 LIMIT #{FTS_BACKLOG_PROBE_MAX})")
        .as(Int64).to_i32
    rescue
      0 # a failed probe must never break a render/poll; it only understates the note
    end

    # --- shared read helper (used by both issues.cr and probe_issues.cr) ---

    # Shared fold for the severity-tally queries: a 5-slot array keyed by the Severity
    # enum value (0=Info … 4=Critical). Out-of-range rows are ignored; never crashes a
    # poll (returns zeros on error).
    private def severity_tally(sql : String) : StaticArray(Int64, 5)
      out = StaticArray(Int64, 5).new(0_i64)
      @db.query(sql) do |rs|
        rs.each do
          sev = rs.read(Int32)
          cnt = rs.read(Int64)
          out[sev] = cnt if 0 <= sev < 5
        end
      end
      out
    rescue
      StaticArray(Int64, 5).new(0_i64)
    end

    # Drains outstanding writes, stops the writer fiber, then closes the DB.
    #
    # Idempotent, and it has to be: `@done` is an unbuffered channel the writer fiber sends
    # exactly ONE value on as it exits, so a second `close` parked on `@done.receive` would
    # wait for a sender that no longer exists and hang the caller forever — not raise, HANG.
    # That distinction matters because two teardown paths guard this call with
    # `store.close rescue nil` (`Session.open`'s failure unwind among them), and a `rescue`
    # is no defence against a deadlock. It is the same hazard `writer_loop` already protects
    # against from the other side, where a failed batch must not kill the writer "or every
    # blocked caller (and close()) deadlocks".
    # Whether `close` has run. For a holder that keeps a Store it did not open and must not
    # write through one somebody else has since closed (`SessionRefresh::Runner`, #1233).
    def closed? : Bool
      @closed
    end

    # Run `block` once as this store closes, while the writer still takes a write: an engine's
    # last word on the project (the request budget handing back its unsent lease, #1601), so no
    # surface that closes a store can forget it.
    def before_close(&block : ->) : Nil
      @before_close << block
    end

    def close : Nil
      return if @closed
      hooks, @before_close = @before_close, [] of ->
      hooks.each { |h| h.call rescue nil }
      @closed = true
      @controlled_reads.each_key(&.cancel)
      until @controlled_reads.empty?
        Fiber.yield
      end
      @writes.close
      @done.receive
      # LAST-DITCH GUARD, and it is about a segfault rather than an exception. `DB::Disposable`
      # documents that "if an exception is raised, the resource will not be marked as closed" —
      # but `SQLite3::Statement#do_close` has ALREADY called `sqlite3_finalize` (freeing the
      # stmt) before its `check` raises the deferred error, and `SQLite3::Connection#do_close`
      # aborts mid-cache leaving the connection unmarked and still in the pool. So `@db.close`
      # walks the pool and finalizes freed statements a second time: use-after-free, SIGSEGV,
      # measured. Every write gori issues into a UNIQUE-bearing table now goes through OR IGNORE
      # so nothing should poison a statement in the first place; if something ever does, leaking
      # one connection pool for the rest of the process beats crashing it, and the log line says
      # which happened.
      # Released on BOTH exits below, and last: while it is held, a peer's delete is refused,
      # so dropping it before the pool is done with the file would reopen the very window it
      # exists to close.
      if @writer_teardown_failed
        ::Log.warn { "store: leaving the connection pool open — the writer's connection did not tear down cleanly" }
        @open_lock.try(&.close)
        return
      end
      begin
        @db.close
      rescue ex
        # The same hazard as the guard above, reached by the other door: the pool walk closes
        # each connection, and a statement whose deferred error only surfaces at
        # `sqlite3_finalize` raises out of it. There is nothing further to do about the pool —
        # but this must not escape `close`, because the open-lock release below would be skipped
        # and the project would then answer "open in another gori instance" to every delete and
        # compact for the rest of the host's uptime, with the process that held it already gone.
        ::Log.warn { "store: the connection pool did not close cleanly: #{ex.message}" }
      end
      @open_lock.try(&.close)
    end

    # --- internals -----------------------------------------------------------

    private def writer_loop : Nil
      # Wrapped, because the RELEASE of the borrowed connection can raise and the per-batch
      # rescue below is inside the block, so it cannot see it. When a statement hits a
      # constraint (`UPDATE scope_rules` colliding with the table's UNIQUE triple is the
      # reachable one — `gori run project scope update` documents that very collision), sqlite
      # holds the error until the statement is FINALIZED, and the driver finalizes its cached
      # statements when `using_connection` gives the connection back. That finalize returns the
      # error code, `SQLite3::Statement#check` raises it, and it unwound straight out of this
      # fiber — past the batch rescue, which had already correctly rolled the batch back and
      # answered the caller `false`. So one colliding edit made `Store#close` hang FOREVER at
      # shutdown (measured: the process never exits), which in the TUI means gori does not quit
      # and leaves the terminal on the alternate screen. Logged, not raised: the loop is over by
      # then — every op has been answered — and there is nothing left to abort.

      writer_connection_loop
    rescue ex
      # gori.log, not STDERR (#411): in TUI mode STDERR is the alternate screen.
      #
      # WHICH failure this was decides what is safe to do next, and conflating them was wrong
      # in both directions. `@writer_loop_exited` is set inside the connection block after the
      # loop returns, so:
      #
      # * set ⇒ the LOOP finished and the RELEASE raised (the constraint-poisoned statement).
      #   Every op has been answered; the connection is half-closed, so `#close` must not
      #   re-close the pool (that is a use-after-free — see #close).
      # * clear ⇒ the loop itself died with `@writes` still OPEN and no reader. A caller that
      #   sends after this would park forever on its reply channel: the hang this rescue was
      #   added to prevent, moved from `close` to the next write. Close the channel so every
      #   caller takes its existing `rescue Channel::ClosedError` path (0 / false / dropped)
      #   instead, and leave the pool closable.
      if @writer_loop_exited
        ::Log.warn { "store writer connection teardown failed: #{ex.message}" }
        @writer_teardown_failed = true
      else
        ::Log.error { "store writer fiber died mid-loop: #{ex.message} — further writes will be refused" }
        @writes.close rescue nil
        # Closing only covers FUTURE senders. Two populations were still stranded: ops already
        # sitting in the 1024-deep buffer, and the caller parked on `reply.receive` for one of
        # them. Their per-op reply channels are neither closed nor written, so `rescue
        # Channel::ClosedError` never fires and the fiber blocks forever — under the proxy that
        # is a leaked ClientConn holding both sockets, per in-flight capture, with the flow left
        # Pending. Answer them the same failure value the per-batch rollback would have.
        #
        # Draining AFTER the close is correct and deliberate: `Channel#receive_internal` checks
        # the queue before `@closed`, so buffered ops are still delivered, while the close stops
        # anything new from landing behind us.
        while op = (@writes.receive? rescue nil)
          fail_reply(op)
        end
      end
    end

    # The writer's connection, guaranteed usable.
    #
    # Checked out of the pool rather than pinned for the fiber's lifetime: a failed write
    # can leave a SQLite connection unusable, and the loop has to be able to throw it away.
    # `recover_writer_conn` tries reset + ROLLBACK first; only a connection that stays
    # broken is marked suspect and retired on the next use. One rolled-back batch, which
    # callers already handle, instead of a session that never writes again (#752).
    private def writer_conn : DB::Connection
      conn = @writer_conn
      if conn && @writer_conn_suspect
        retire_writer_conn(conn)
        conn = nil
      end
      @writer_conn_suspect = false
      conn || begin
        fresh = @db.checkout
        # Both per CONNECTION, so they have to be re-issued on every one the writer takes, not
        # once at startup. See WAL_AUTOCHECKPOINT_PAGES / WAL_SIZE_LIMIT / WRITER_CACHE_KIB.
        # The connection goes back to the pool only at teardown, so readers keep the URL's
        # 64 MiB.
        fresh.exec("PRAGMA wal_autocheckpoint=#{WAL_AUTOCHECKPOINT_PAGES}") rescue nil
        fresh.exec("PRAGMA journal_size_limit=#{WAL_SIZE_LIMIT}") rescue nil
        fresh.exec("PRAGMA cache_size=#{WRITER_CACHE_KIB}") rescue nil
        @writer_conn_epoch += 1
        @writer_conn = fresh
      end
    end

    # Throw away a connection a failed write may have left mid-statement or mid-transaction.
    #
    # Order matters: `@db.discard` FIRST, so the pool has already let go of it before `close`
    # gets a chance to raise partway through. Reset every prepared statement before `close`
    # so `sqlite3_finalize` does not return the failed step's error (crystal-sqlite3 resets
    # before `sqlite3_step`, never after a failed one) and `sqlite3_close` actually runs —
    # otherwise the C handle stays open, last-connection WAL checkpoint is skipped, Compact
    # reclaims nothing, and copying just the `.db` loses the tail. If `close` still raises,
    # `sqlite3_close_v2` is the last resort so the handle dies even with statements left.
    #
    # KNOWN COST, upstream: `DB::Database#discard` is `Pool#delete`, which drops the connection
    # from the pool WITHOUT the `@availability_channel` nudge `Pool#release` sends. A reader
    # already parked in `wait_for_available` therefore sleeps out its 5 s `checkout_timeout`
    # instead of taking the slot this just freed. There is no public API to wake it; the
    # alternative — releasing a connection we know is bad — is the pool-walk SIGSEGV #close
    # already documents.
    private def retire_writer_conn(conn : DB::Connection) : Nil
      @writer_conn = nil
      ::Log.info { "store: discarding the writer's connection after a failed write" }
      @db.discard(conn)
      reset_sqlite_statements(conn)
      conn.close
    rescue ex
      force_close_sqlite(conn)
      # gori.log, not STDERR (#411). The C handle is closed either way; the Crystal object
      # is out of the pool and will not be reused.
      ::Log.warn { "store: writer connection did not close cleanly: #{ex.message}" }
    end

    # crystal-sqlite3 leaves a failed statement un-reset. Walking sqlite's own list (not
    # the driver's cache) and resetting each one is what lets ROLLBACK and sqlite3_close
    # succeed afterwards.
    private def reset_sqlite_statements(conn : DB::Connection) : Nil
      sqlite = conn.as(SQLite3::Connection).to_unsafe
      stmt = LibSQLite3.next_stmt(sqlite, Pointer(Void).null.as(LibSQLite3::Statement))
      while !stmt.null?
        LibSQLite3.reset(stmt)
        stmt = LibSQLite3.next_stmt(sqlite, stmt)
      end
    end

    private def force_close_sqlite(conn : DB::Connection) : Nil
      LibSQLite3.close_v2(conn.as(SQLite3::Connection).to_unsafe)
    rescue
    end

    # Undo the driver bug after a failed write: reset in-progress statements, ROLLBACK
    # any leftover transaction, and probe with a read. True ⇒ keep this connection.
    # Do not issue ROLLBACK when autocommit is on — that exec fails, the driver leaves
    # THAT statement un-reset, and `Store#close` then raises out of finalize.
    private def recover_writer_conn : Bool
      conn = @writer_conn
      return false unless conn
      reset_sqlite_statements(conn)
      sqlite = conn.as(SQLite3::Connection).to_unsafe
      if LibSQLite3.get_autocommit(sqlite) == 0
        conn.exec("ROLLBACK") rescue nil
        reset_sqlite_statements(conn)
      end
      conn.scalar("SELECT 1")
      true
    rescue
      false
    end

    private def mark_writer_conn_suspect : Nil
      @writer_conn_suspect = true unless recover_writer_conn
    end

    # Another connection holds the write lock (or a checkpoint's), as opposed to a write that
    # cannot succeed. The low byte: SQLite reports the reason in the high ones.
    def self.lock_taken?(ex : Exception) : Bool
      ex.is_a?(SQLite3::Exception) && (ex.code & 0xff) == LibSQLite3::Code::BUSY.value
    end

    # One write transaction on the writer's connection, opened with BEGIN IMMEDIATE.
    #
    # Deliberately NOT `DB::Connection#transaction`, which issues a plain — deferred — BEGIN.
    # A deferred transaction takes only a read lock at BEGIN and upgrades on its first write,
    # and in WAL that upgrade is exactly where a second gori process collides. The upgrade does
    # NOT go through the busy handler: once a peer has committed since our snapshot was taken,
    # SQLite answers SQLITE_BUSY_SNAPSHOT immediately and `busy_timeout=5000` never applies, so
    # a collision a five-second wait would have absorbed surfaces as "database is locked"
    # instead (#752). IMMEDIATE takes the write lock up front, where the busy handler DOES
    # apply, so two writers queue rather than race. `Schema.migrate!` already opens this way and
    # documents the same property for concurrent openers.
    #
    # Hand-rolling it also keeps crystal-db's per-connection in-transaction flag out of the
    # picture: that flag is only cleared once ROLLBACK *returns*, so a refused rollback left
    # every later write failing the same way.
    private def write_transaction(conn : DB::Connection, *, try_lock : Bool = false, & : DB::Connection ->) : Nil
      previous = nil.as(Int64?)
      if try_lock
        # Idle FTS must not wait `busy_timeout` on the writer fiber — capture ops queue
        # behind it, and the proxy stalls for the full timeout (P6). `0` is fail-now;
        # capture batches keep the connection's configured wait.
        previous = conn.scalar("PRAGMA busy_timeout").as(Int64)
        conn.exec("PRAGMA busy_timeout=0")
      end
      begin
        conn.exec("BEGIN IMMEDIATE")
        begin
          yield conn
          conn.exec("COMMIT")
        rescue ex
          conn.exec("ROLLBACK") rescue nil
          raise ex
        end
      ensure
        if timeout = previous
          conn.exec("PRAGMA busy_timeout=#{timeout}") rescue nil
        end
      end
    end

    # `index_pending_batch` on a healthy connection, and NEVER raising.
    #
    # ACQUIRING that connection can fail — `@db.checkout` raises `DB::PoolTimeout` after five
    # seconds against a pool already at `max_pool_size`, and the connection factory can refuse
    # outright. Both of the places this runs evaluate it as an ARGUMENT, i.e. in the writer
    # loop rather than inside `index_pending_batch`'s own rescue, so an escape would take the
    # whole writer fiber down — with the current batch's ops already pulled off `@writes`,
    # which puts them out of reach of the drain `writer_loop` does on the way out. Their
    # callers would park on a reply channel nobody can still send to. `nil` leaves the
    # rows dirty for the next attempt (`0` is confirmed empty; callers that need an Int32
    # treat nil as 0).
    private def index_batch_safely(*, try_lock : Bool = false) : Int32?
      index_pending_batch(writer_conn, try_lock: try_lock)
    rescue ex
      ::Log.warn { "FTS index batch skipped (no usable writer connection): #{ex.message}" } # gori.log (#411)
      nil
    end

    # `prune` likewise, and for the same reason: its own rescue cannot cover the argument.
    private def prune_safely : Nil
      prune(writer_conn)
    rescue ex
      ::Log.warn { "retention prune skipped (no usable writer connection): #{ex.message}" } # gori.log (#411)
    end

    # The `events` sweep on its own cadence. Same shape and same reason as `prune_safely`:
    # `trim_events` rescues its own statement, but not the `writer_conn` checkout it is handed.
    #
    # Answers whether the sweep RAN, which its caller needs — a skipped sweep must not reset the
    # cadence counter. `trim_events`' own rescue marks the connection suspect and returns, so a
    # true here means the statement was issued, not that rows went.
    private def trim_events_safely : Bool
      return false if @writer_conn_suspect # a condemned connection: the next sweep takes these rows
      trim_events(writer_conn)
      true
    rescue ex
      ::Log.warn { "event-log trim skipped (no usable writer connection): #{ex.message}" } # gori.log (#411)
      false
    end

    private def writer_connection_loop : Nil
      # Cleared once per loop, not per connection — the loop takes and retires many. It stays
      # the discriminator `writer_loop`'s rescue reads to tell "the loop died" from "the final
      # release raised"; nothing about it tracks which connection is current.
      @writer_loop_exited = false
      begin
        loop do
          # Wait for capture work, but spend an idle wait on the FTS backlog instead of just
          # parking (see await_op). Capture ALWAYS wins: an op arriving mid-wait is taken
          # immediately, and indexing only ever runs between batches, never inside one.
          first = await_op
          break if first.nil? # channel closed: drained, exit

          ops = [first]
          while ops.size < BATCH_MAX && (extra = drain_one)
            ops << extra
          end
          @@write_ops &+= ops.size

          # Batch the burst into one transaction (amortize fsync, P6), then fire
          # replies + events only AFTER commit so nothing observes uncommitted
          # rows (P5). A failed batch must NOT kill the writer fiber — otherwise
          # every blocked caller (and close()) deadlocks. On failure we roll back
          # and unblock each caller with a fallback so the app degrades, not hangs.
          deferred = [] of -> Nil
          # Index requests are pulled OUT of the batch: they need their own transaction (see
          # IndexBatch) and they must be answered whether or not the batch itself committed —
          # the rows they index were dirtied by EARLIER, already-committed batches.
          index_replies = ops.compact_map { |op| op.as?(IndexBatch).try(&.reply) }
          # …which is why a batch of NOTHING BUT index requests has no transaction to open. It
          # matters now that the transaction is IMMEDIATE (see write_transaction): an empty
          # deferred BEGIN/COMMIT was free, whereas an empty IMMEDIATE one takes the write lock,
          # and against a peer holding it that failure would be counted as lost capture in the
          # TUI's write_failures. `index_pending!` sends one IndexBatch per round-trip, so this
          # is the shape every `flush` produces, not a corner case.
          batched = ops.reject(IndexBatch)
          committed = batched.empty?
          # A burst that carries anything else waits as it always did.
          try_lock = batched.all? { |op| op.is_a?(ExecTaskChecked) && !op.wait? }
          begin
            write_transaction(writer_conn, try_lock: try_lock) do |c|
              batched.each do |op|
                case op
                when InsertFlow
                  ins_reply = op.reply
                  id = insert_one(c, op.req)
                  deferred << -> { ins_reply.send(id); publish(FlowEvent.new(id, :inserted)) }
                when InsertImportBatch
                  batch_reply = op.reply
                  inserted = [] of {Int64, Bool}
                  transcripts = op.ws
                  op.pairs.each_with_index do |(req, resp), i|
                    # A response-less import pair is a reference placeholder that will never be
                    # sent — mark it `unsent` so abandon_pending! never fabricates an error for it (#408).
                    id = insert_one(c, req, unsent: resp.nil?)
                    has_resp = !resp.nil?
                    if r = resp
                      update_one(c, Store::CapturedResponse.new(
                        flow_id: id, status: r.status, head: r.head,
                        body: r.body, reason: r.reason,
                        content_type: r.content_type,
                        content_encoding: r.content_encoding, ttfb_us: r.ttfb_us,
                        duration_us: r.duration_us, state: r.state,
                        error: r.error, body_truncated: r.body_truncated?,
                        body_size: r.body_size))
                    end
                    transcripts.try(&.[i]?).try { |msgs| insert_imported_ws(c, id, msgs) }
                    inserted << {id, has_resp}
                  end
                  deferred << -> {
                    batch_reply.send(inserted.map { |(id, _)| id })
                    inserted.each do |(id, has_resp)|
                      publish(FlowEvent.new(id, :inserted))
                      publish(FlowEvent.new(id, :updated)) if has_resp
                    end
                  }
                when UpdateResp
                  upd_reply = op.reply
                  fid = op.resp.flow_id
                  update_one(c, op.resp)
                  deferred << -> { upd_reply.send(nil); publish(FlowEvent.new(fid, :updated)) }
                when InsertWs
                  ws_reply = op.reply
                  ws_fid = op.flow_id
                  insert_ws_one(c, op)
                  deferred << -> { ws_reply.send(nil); publish(FlowEvent.new(ws_fid, :updated)) }
                when InsertH2Frame
                  insert_h2_frame_one(c, op) # fire-and-forget: no reply, no event
                when AppendLive
                  # No reply. Only the head publishes `:updated` (the row's status appeared); a
                  # chunk moves `data_version`, which is what an open History detail re-reads on.
                  if (head = op.head) && write_live_head(c, head)
                    live_fid = op.flow_id
                    deferred << -> { publish(FlowEvent.new(live_fid, :updated)) }
                  end
                  append_live_one(c, op) unless op.bytes.empty?
                  append_times_one(c, op) unless op.times.empty?
                when ExecTask
                  task_reply = op.reply
                  op.run.call(c)
                  rowid = c.scalar("SELECT last_insert_rowid()").as(Int64)
                  edit = !op.background?
                  deferred << -> {
                    @edit_commits += 1 if edit
                    task_reply.send(rowid)
                  }
                when ExecTaskChecked
                  checked_reply = op.reply
                  silent = op.flows?
                  edit = !op.background?
                  op.run.call(c)
                  # Deferred until the batch commits (below), so `true` truthfully means
                  # persisted; a rollback routes through fail_reply → `false`.
                  deferred << -> {
                    @silent_flow_changes += 1 if silent
                    @edit_commits += 1 if edit
                    checked_reply.send(true)
                  }
                when AbandonPending
                  ab_reply = op.reply
                  ids = abandon_all_pending(c, op.message)
                  deferred << -> {
                    ab_reply.send(ids.size.to_i32)
                    ids.each { |id| publish(FlowEvent.new(id, :updated)) }
                  }
                end
              end
            end unless committed # `committed` starts true only when there is nothing to persist
            committed = true
          rescue ex
            # gori.log, not STDERR: in TUI mode STDERR is the alternate screen and a write there
            # garbles the frame (#411). The count below is what the TUI actually surfaces.
            # `batched`, not `ops`: the transaction only ever covered those, and an IndexBatch
            # riding in the same burst is answered below with its own real result. Counting it
            # here told the operator capture had stopped because a `flush` collided.
            #
            # A write that asked not to wait and found the lock taken is not a failure either: its
            # caller is told and tries again.
            unless try_lock && Store.lock_taken?(ex)
              ::Log.error { "store write batch failed (#{batched.size} op(s), rolled back): #{ex.message}" }
              @write_failures.add(batched.size) # surfaced in the TUI so the operator knows capture stopped
            end
            # Reset + ROLLBACK first; only a connection that stays broken is retired.
            # A failed BEGIN IMMEDIATE has no open transaction, and the driver's next
            # exec of that statement resets it — throwing the handle away there leaked
            # a live sqlite connection every collision (#752).
            mark_writer_conn_suspect
          end
          # publish never raises (see #publish); replies are buffered — so neither
          # branch can block or throw back into the loop.
          if committed
            deferred.each(&.call)
            # Any committed flow write left a row `fts_dirty` — tell the idle wait to start
            # looking again (see @fts_backlog_hint).
            @fts_backlog_hint = true if ops.any? { |op| dirties_fts?(op) }
            # Count bulk-import rows too — an InsertImportBatch inserts many flows in ONE op,
            # so counting it as a single InsertFlow (or 0) let a large import bypass the
            # retention sweep, keeping the DB far over its cap until enough live captures accrue.
            @inserts_since_prune += ops.sum { |op| op.is_a?(InsertFlow) ? 1 : (op.is_a?(InsertImportBatch) ? op.pairs.size : 0) }
            # Events carry their own count for the reason EVENTS_TRIM_INTERVAL gives: the sum
            # above is 0 for every process that writes events and captures nothing, so the
            # sweep below was the branch the two chattiest surfaces never reached.
            @events_since_trim += ops.count { |op| op.is_a?(ExecTask) && op.event? }
            if @inserts_since_prune >= @prune_interval
              prune_safely
              @inserts_since_prune = 0
            end
            if @events_since_trim >= @events_trim_interval
              # Zeroed only when the sweep actually RAN. `prune` above may sweep `events` too,
              # and then this one finds nothing to delete — one indexed MIN lookup, which is
              # cheaper than the bookkeeping needed to skip it. What is NOT cheap is crediting a
              # sweep that did not happen: `prune` returns above its own `trim_events` on a
              # condemned writer connection, and `prune_safely` swallows a failed checkout
              # outright, so zeroing on either would put the counter back to 0 with the rows
              # still there — another full interval before the next attempt, for as long as the
              # connection keeps failing. That is the unbounded growth this cadence exists to
              # stop, reinstated by the branch meant to stop it.
              @events_since_trim = 0 if trim_events_safely
            end
          else
            # NOT the IndexBatch ops: `index_replies` (collected from this same `ops` array) is
            # answered just below, outside the if/else, on both branches. Answering them here too
            # puts a second value in a buffered(1) channel whose caller receives exactly once, so
            # `index_pending!` would read this 0, take its `break if n == 0` and return with the
            # FTS backlog still dirty — the silent under-report `#flush`'s barrier exists to stop.
            # `batched` is `ops` minus exactly those; the two exclusions are one and the same.
            batched.each { |op| fail_reply(op) }
          end
          # Outside the batch transaction, and after it, so an explicit drain
          # (Store#index_pending!) also picks up rows this very batch just dirtied.
          # Asked per reply, not once: each call drains its own slice, so two callers that
          # landed in one batch both make progress. `index_batch_safely` re-asks `writer_conn`
          # each time — the batch or the prune above may have retired the connection they ran
          # on, and indexing must not inherit a dead one.
          index_replies.each(&.send(index_batch_safely || 0))
          # The callers just answered (and the subscribers just published to) hand work back
          # to this fiber without ever leaving the run queue empty, and the scheduler polls I/O
          # only when it is: under a sustained burst a new connection's accept, or any fiber
          # parked on a timer, waited for the whole burst. After the replies, so batching and
          # reply-after-commit are untouched. Same shape as `index_pending!`'s yield (#1791).
          Fiber.yield
        end
        @writer_loop_exited = true # the loop is done; anything that raises now is the release
      ensure
        # Give the connection back, exactly as `using_connection` used to — UNLESS the last
        # write on it failed. Releasing a suspect connection puts it back in the pool for
        # `#close` to walk, and finalizing its poisoned statement raises there instead: the
        # exception escapes `Store#close` itself, so the caller never gets its store closed and
        # the project's open lock is never released. Measured, with a peer holding the write
        # lock across a shutdown. Retiring it here is the same disposal the loop would have
        # done on its next write, just reached by the teardown door.
        #
        # The plain release is NOT swallowed: a release that raises is how `writer_loop` learns
        # the connection is half-closed and `#close` must not re-close the pool (see there).
        if last = @writer_conn
          @writer_conn = nil
          if @writer_conn_suspect
            retire_writer_conn(last)
          else
            # Back to the pool, where a reader may take it for the rest of the session (a writer
            # fiber that died mid-loop leaves the store open): undo the writer-only page cache
            # (WRITER_CACHE_KIB) so it serves reads with the pool's -64000 like every other.
            last.exec("PRAGMA cache_size=-64000") rescue nil
            last.release
          end
        end
      end
    end

    # Retention sweep: keep only the newest `@retention_flows` flows, cascading to their ws
    # messages and orphaned h2 frames/conns.
    # A failure here must not kill the writer or lose the just-committed batch, so
    # it runs in its own transaction and swallows errors (the next sweep, after
    # another PRUNE_INTERVAL inserts, simply tries again).
    #
    # The cutoff is the id of the OLDEST flow that SURVIVES, seeked from the rows that actually
    # exist — deliberately not `MAX(id) - @retention_flows`. `flows.id` is monotonic (AUTOINCREMENT
    # since V39) but NOT gapless (`delete_flow`/`delete_flows` remove arbitrary mid-history ids
    # from the History tab, MCP and `gori run history`), and that
    # arithmetic is "the newest N" only on a gap-free space. With 10 flows of which 6
    # mid-history ones were hand-deleted (1, 2, 9, 10 survive) and 15 more captured, a cap of 20
    # computed `cutoff = 25 - 20 = 5` and destroyed flows 1 and 2 — out of 19 rows, under a cap
    # of 20, where nothing at all should have been dropped. Irreversible, and reported as an
    # ordinary retention drop. `Compact.prune_old_flows` already documents and fixes this exact
    # arithmetic; the two sweeps now share one definition of "the newest N".
    #
    # Found from the LOW end (`oldest_excess_cutoff`) rather than by walking the newest
    # `@retention_flows` rows down from the top: that walk read up to the cap's worth of table
    # rows (100k by default), leaf pages of head/body bytes and all, on every sweep — measured
    # ~1.2 s cold / 5 ms warm for 40k of 50k×8 KB flows — while most sweeps drop nothing.
    private def prune(conn : DB::Connection) : Nil
      # BEFORE the retention early-returns. The reap below is not retention — it removes frames
      # whose connection row does not exist, which no cap has any opinion about — and putting it
      # after `@retention_flows <= 0` meant it never ran for the two commonest projects: an MCP
      # server opens with RETENTION_UNLIMITED, and a TUI project under its cap returns at
      # `cutoff <= 0`. The comment there promised a db carrying frames from an older build would
      # heal itself; for those it did not.
      #
      # Once per Store instance, on the first sweep — not on every one: it is a full scan of
      # `h2_frames` (~35 ms per million frames). Orphans come from a db an older build wrote,
      # whose clear dropped the rows of connections a browser kept open and logging (the guard in
      # `insert_h2_frame` only refuses id <= 0); `clear_flows` now keeps those rows. Retried on
      # the next sweep if it failed.
      @h2_unattributed_reaped = reap_unattributed_h2_frames(conn) unless @h2_unattributed_reaped
      reap_watched_h2_frames(conn)
      # Each of the three sweeps below runs on the SAME connection, and the suspect flag is only
      # read back when the loop next asks for one — i.e. after this method returns. So a sweep
      # that has already condemned this connection must stop rather than let the next two burn a
      # full `busy_timeout` apiece on it: three sweeps against a peer holding the write lock is
      # up to fifteen seconds of writer stall, and the scheduler is single-threaded (#752). The
      # rows they would have swept keep for the next sweep — that is what every rescue here
      # already assumes.
      return if @writer_conn_suspect
      # BEFORE the retention early-return, for the reason the reap above is: `events` growth
      # has nothing to do with the FLOW cap, and the surface that writes the most of them —
      # the MCP server — opens with RETENTION_UNLIMITED, so gating this on `@retention_flows`
      # would exempt exactly the case it exists for.
      trim_events(conn)
      return if @writer_conn_suspect # as above: do not run the retention sweep on a dead connection
      return if @retention_flows <= 0
      # At most TWICE what arrived since the last sweep, not the whole excess. One sweep is one
      # writer transaction, and the whole process is one thread: an over-cap project (a cap
      # lowered later, a `retention 0` capture or an archive import opened under the default cap)
      # once deleted 402k flows in a single sweep and froze capture and the TUI for 106 s. Twice
      # still takes the excess down by at least one interval per sweep while capture runs, and a
      # project at its cap is back under it in one sweep, as before. Read before the writer loop
      # zeroes the counter; a batch of imports can carry it past the interval.
      at_most = Math.max(@inserts_since_prune, @prune_interval) * 2
      return unless cutoff = oldest_excess_cutoff(conn, "flows", @retention_flows, at_most: at_most)
      dropped = 0_i64
      write_transaction(conn) do |c|
        dropped, reaped_conns = Store.delete_flows_through(c, cutoff)
        # A connection row reaped while its browser still holds the socket open (idle, so no
        # recent frame) keeps logging frames under that id, which nothing else selects. Watched
        # by id and reaped through the conn_id index on later sweeps — not by re-arming the
        # full-table unattributed scan, which at the retention cap would run on nearly every
        # sweep and stall the writer (P6).
        unless reaped_conns.empty?
          @reaped_h2_conns.concat(reaped_conns)
          @reaped_h2_conns.shift(@reaped_h2_conns.size - REAPED_H2_WATCH) if @reaped_h2_conns.size > REAPED_H2_WATCH
        end
      end
      # Say that history was dropped. A sweep is otherwise completely silent, so a flow the
      # operator looked at an hour ago simply vanishing is indistinguishable from a bug. At most
      # one line per PRUNE_INTERVAL inserts, and only when flow rows actually went.
      return unless dropped > 0
      @silent_flow_changes += 1
      @edit_commits += 1 # the sweep detaches the issues and links of the flows it drops
      log_retention_drop(dropped)
    rescue ex
      ::Log.warn { "retention prune failed (will retry): #{ex.message}" } # gori.log, not STDERR (#411)
      # The sweep's transaction may not have rolled back, so this connection can still be
      # holding the write lock (#752).
      mark_writer_conn_suspect
    end

    # Delete every flow with `id <= cutoff` (cutoff > 0) and what hangs off it, on `conn` and
    # inside the caller's transaction: the one cascade the retention sweep (`prune`) and
    # `Compact.prune_old_flows` share. Returns how many flow rows went, and the ids of the
    # `h2_connections` rows that went with them.
    protected def self.delete_flows_through(conn : DB::Connection, cutoff : Int64) : {Int64, Array(Int64)}
      # NOTE (known limitation): a WebSocket flow still streaming frames after `retention_flows`
      # newer flows push its id below the cutoff is reaped here mid-stream, which also stops
      # Probe WS scanning on it. A liveness guard like the h2 one below is the fix, but it must
      # compare ws_message.created_at against a WS-relative recency floor (flows.created_at and
      # ws_messages.created_at are set from different sources), so it is left for a focused
      # retention change rather than bundled here.
      # Only CAPTURED ws messages (repeater_id IS NULL, real flow_id) cascade with their
      # pruned flow. WebSocket-Repeater output rows (update_repeater_ws_messages) are stored
      # with the sentinel flow_id = 0 and keyed by repeater_id, so a bare `flow_id <= cutoff`
      # (cutoff is always > 0 here) matched EVERY repeater row and wiped saved repeater traffic
      # on each sweep. Gate on repeater_id so repeater-owned rows are never reaped by flow retention.
      conn.exec("DELETE FROM ws_messages WHERE flow_id <= ? AND repeater_id IS NULL", cutoff)
      conn.exec("DELETE FROM flows_fts WHERE rowid <= ?", cutoff)
      # JS references are derived from their flow's body (V35) and go with it.
      conn.exec("DELETE FROM js_refs WHERE flow_id <= ?", cutoff)
      conn.exec("DELETE FROM js_ref_scans WHERE flow_id <= ?", cutoff)
      conn.exec("DELETE FROM intercept_originals WHERE flow_id <= ?", cutoff)
      conn.exec("DELETE FROM intercept_response_originals WHERE flow_id <= ?", cutoff)
      conn.exec("DELETE FROM flow_clients WHERE flow_id <= ?", cutoff)
      conn.exec("DELETE FROM flow_interims WHERE flow_id <= ?", cutoff)
      conn.exec("DELETE FROM flow_live_chunks WHERE flow_id <= ?", cutoff)
      conn.exec("DELETE FROM flow_event_times WHERE flow_id <= ?", cutoff)
      conn.exec("DELETE FROM flow_rule_hits WHERE flow_id <= ?", cutoff)
      conn.exec("DELETE FROM rewrite_originals WHERE flow_id <= ?", cutoff)
      conn.exec("DELETE FROM flows WHERE id <= ?", cutoff)
      # Read changes() IMMEDIATELY after the flows delete — it reports the most recent
      # statement, so any query in between (including the h2 reaping below) would replace it.
      dropped = conn.scalar("SELECT changes()").as(Int64)
      # h2 frames/connections key off conn_id, not flow id. Reap a connection's raw
      # log only once it's (a) not referenced by any surviving flow AND (b) INACTIVE
      # — its newest frame is older than the oldest kept flow. Keying (b) on frame
      # recency, not the connection's OPEN time, is the fix: a long-lived in-flight
      # stream (flow not projected yet, but still logging frames) has recent frames,
      # so it's never wiped. The old `h2_connections.created_at < oldest` guard
      # deleted exactly such a stream once retention churn advanced the window past
      # its open time, leaving a dangling h2_conn_id + empty frame log. (b)'s absence
      # of any recent frame still lets genuinely-orphaned connections be reaped.
      oldest = conn.query_one?("SELECT MIN(created_at) FROM flows", as: Int64?) || Int64::MAX
      stale = "id NOT IN (SELECT h2_conn_id FROM flows WHERE h2_conn_id IS NOT NULL) " \
              "AND id NOT IN (SELECT conn_id FROM h2_frames WHERE created_at >= ?)"
      conn.exec("DELETE FROM h2_frames WHERE conn_id IN (SELECT id FROM h2_connections WHERE #{stale})", oldest)
      reaped = conn.query_all("SELECT id FROM h2_connections WHERE #{stale}", oldest, as: Int64)
      conn.exec("DELETE FROM h2_connections WHERE #{stale}", oldest) unless reaped.empty?
      {dropped, reaped}
    end

    # Frames whose connection row does not exist at all. The guard in `insert_h2_frame` stops new
    # ones, but a db that ran an older build carries however many it wrote, and the retention
    # sweep can never reach them — it selects through `h2_connections`, and that is exactly the
    # row these frames do not have.
    #
    # `h2_connections.id` is an INTEGER PRIMARY KEY so the subquery yields no NULL, which is what
    # makes `NOT IN` safe here. Served by `idx_h2_frames_conn`. Its own transaction and its own
    # rescue, like the sweep it runs ahead of: this must never cost the batch that just committed.
    #
    # Answers whether the reap ran, so a failed one is retried on the next sweep.
    # How many reaped connection ids `prune` keeps watching for late frames.
    REAPED_H2_WATCH = 256

    # Frames logged under a connection a retention sweep already reaped (see `prune`). One
    # indexed DELETE over at most REAPED_H2_WATCH ids; a failure is left for the next sweep.
    private def reap_watched_h2_frames(conn : DB::Connection) : Nil
      return if @reaped_h2_conns.empty?
      conn.exec("DELETE FROM h2_frames WHERE conn_id IN (#{@reaped_h2_conns.join(",")})")
    rescue ex
      ::Log.warn { "reaped h2-frame cleanup failed (will retry): #{ex.message}" }
      mark_writer_conn_suspect
    end

    private def reap_unattributed_h2_frames(conn : DB::Connection) : Bool
      conn.exec("DELETE FROM h2_frames WHERE conn_id NOT IN (SELECT id FROM h2_connections)")
      true
    rescue ex
      ::Log.warn { "unattributed h2-frame reap failed (will retry): #{ex.message}" } # gori.log (#411)
      # A failed statement outlives the call that issued it — the driver leaves it un-reset.
      mark_writer_conn_suspect
      false
    end

    # Keep the newest EVENTS_RETENTION rows. Shaped like the flows sweep — `oldest_excess_cutoff`,
    # then delete up to it — so the common case (already under the cap) costs one COUNT and no
    # delete at all.
    #
    # `id` is AUTOINCREMENT, so it is monotonic and never reused: deleting below a cutoff can
    # never take a row a reader's watermark has not already passed.
    private def trim_events(conn : DB::Connection) : Nil
      return unless cutoff = oldest_excess_cutoff(conn, "events", @events_retention)
      conn.exec("DELETE FROM events WHERE id <= ?", cutoff)
    rescue ex
      ::Log.warn { "event-log trim failed (will retry): #{ex.message}" } # gori.log (#411)
      mark_writer_conn_suspect
    end

    # The id of the newest row that has to go for `table` to hold at most `keep` rows, or nil
    # when it already does. Everything `id <= cutoff` is then exactly the oldest excess — or,
    # with `at_most`, only its oldest `at_most` rows, so the caller deletes a bounded chunk.
    #
    # Counted and then seeked from the LOW end, not by walking the newest `keep` rows down from
    # the top: `COUNT(*)` reads the smallest index (or the table's leaf pages without decoding a
    # row), and the OFFSET walks only the excess, which a sweep every PRUNE_INTERVAL inserts
    # keeps about that size. Still gap-safe for the reason `prune` spells out: it counts rows
    # that exist, never `MAX(id) - keep`.
    #
    # ONE statement, so the count and the seek read one snapshot. As two autocommit statements a
    # peer process (a second gori on the project running its own sweep) could delete low rows in
    # between, and the stale count would push the offset past the excess and drop rows that were
    # meant to stay — irreversibly. The old single-statement form could only ever under-delete.
    private def oldest_excess_cutoff(conn : DB::Connection, table : String, keep : Int32,
                                     at_most : Int32 = Int32::MAX) : Int64?
      return nil if keep <= 0 # a non-positive cap is "unlimited", as the old `LIMIT` read it
      conn.query_one?(
        "SELECT id FROM #{table} WHERE (SELECT COUNT(*) FROM #{table}) > ?1 " \
        "ORDER BY id LIMIT 1 OFFSET min((SELECT COUNT(*) FROM #{table}) - ?1, ?2) - 1",
        keep, at_most, as: Int64)
    end

    # One gori.log line per sweep that actually removed history, naming the setting that
    # controls it so the answer to "where did that flow go?" is in the message.
    private def log_retention_drop(dropped : Int64) : Nil
      ::Log.info { "retention: dropped #{dropped} oldest flow(s), keeping the newest #{@retention_flows} (settings retention.max_flows)" }
    end

    # Unblock a caller whose batch was rolled back, with a no-op fallback (no row
    # id, no event). The reply channels are buffered(1) so this never blocks.
    private def fail_reply(op : WriteOp) : Nil
      case op
      when InsertFlow        then op.reply.send(0_i64)
      when InsertImportBatch then op.reply.send([] of Int64)
      when UpdateResp        then op.reply.send(nil)
      when InsertWs          then op.reply.send(nil)
      when ExecTask          then op.reply.send(0_i64)
      when ExecTaskChecked   then op.reply.send(false)
      when AbandonPending    then op.reply.send(0_i32)
        # `IndexBatch` is answered unconditionally on the happy path (outside the rollback), so
        # this branch was never needed while `fail_reply` ran only from the per-batch rescue.
        # `writer_loop`'s drain-on-death now calls it for whatever is in the queue, and an
        # `index_pending!` caller in that queue would otherwise park forever. `InsertH2Frame` and
        # `AppendLive` are deliberately absent: they are the WriteOps with no reply channel.
      when IndexBatch then op.reply.send(0)
      end
    rescue
      # caller gone / channel closed — nothing to unblock
    end

    # Bulk-mark every Pending flow Error; returns the ids touched (for events). `unsent` rows
    # (import reference placeholders that were never sent) are EXCLUDED — they are permanently
    # Pending by design, not orphaned in-flight captures, so finalising them to Error would
    # fabricate a network failure for data the operator imported (#408).
    #
    # A live event stream (#1631) keeps the status its head already wrote: its body is folded
    # in below, and a 200 with events read as status 0 would not say what happened.
    #
    # The WHERE is PENDING_WHERE, literal and not bound, so it matches `idx_flows_pending`'s
    # (V36) and the SELECT reads only that index; the UPDATE then touches the collected rows by
    # primary key, in the same transaction, so nothing can turn Pending in between.
    private def abandon_all_pending(conn : DB::Connection, message : String) : Array(Int64)
      ids = [] of Int64
      conn.query("SELECT id FROM flows WHERE #{PENDING_WHERE}") do |rs|
        rs.each { ids << rs.read(Int64) }
      end
      ids.each_slice(ID_CHUNK) do |slice|
        args = [FlowState::Error.value, message] of DB::Any
        slice.each { |id| args << id }
        conn.exec("UPDATE flows SET state = ?, error = ?, " \
                  "status = CASE WHEN response_head IS NULL THEN 0 ELSE status END, static_asset = 0 " \
                  "WHERE id IN (#{Array.new(slice.size, "?").join(", ")})", args: args)
      end
      fold_live_chunks(conn, ids)
      ids
    end

    # An event stream cut off by a crash or a shutdown keeps the events it relayed (#1631): its
    # live chunks become the stored body, marked truncated because the stream never ended, and
    # the row is re-dirtied so FTS indexes it. The table only ever holds open streams' bytes,
    # so reading its keys is cheap.
    private def fold_live_chunks(conn : DB::Connection, ids : Array(Int64)) : Nil
      live = conn.query_all("SELECT DISTINCT flow_id FROM flow_live_chunks", as: Int64)
      return if live.empty?
      (live & ids).each do |id|
        if body = Store.live_body(conn, id) # the contiguous prefix: see `live_body`
          conn.exec("UPDATE flows SET response_body = ?, response_size = COALESCE(LENGTH(response_head), 0) + ?, " \
                    "response_body_truncated = 1, fts_dirty = 1 WHERE id = ?", body, body.size.to_i64, id)
        end
        conn.exec("DELETE FROM flow_live_chunks WHERE flow_id = ?", id)
      end
    end

    # The rows `abandon_all_pending` finalises, spelled exactly as `idx_flows_pending`'s WHERE:
    # SQLite picks a partial index only for a query carrying the same literal terms.
    PENDING_WHERE = "state = #{FlowState::Pending.value} AND unsent = 0"

    # Non-blocking receive for batching a burst (no `try_receive?` in stdlib).
    # Returns the next immediately-available op, or nil if none/closed.
    private def drain_one : WriteOp?
      select
      when op = @writes.receive
        op
      else
        nil
      end
    rescue Channel::ClosedError
      nil
    end

    # Blocking receive that puts an otherwise-idle writer to work on the FTS backlog.
    # Returns the next op, or nil when the channel closed.
    #
    # This is what makes trigram indexing off-commit affordable without a second connection:
    # SQLite has ONE writer, so the index work must still run on this fiber — the win is that
    # it no longer sits INSIDE the transaction a proxy fiber is blocked on. Capture keeps
    # strict priority (an op arriving during the wait is returned at once, and a batch is
    # never interrupted), so under sustained load indexing simply falls behind and the
    # backlog drains in the gaps — which is what `fts_backlog` exists to make visible.
    private def await_op : WriteOp?
      loop do
        # No idle drain: just wait for an op. MCP and a view-only TUI reach here so they
        # do not take the WAL write lock every few milliseconds against a capturing peer
        # (#752). `index_pending!` is still an op and still runs.
        return @writes.receive unless @background_index
        tick = @fts_backlog_hint ? FTS_IDLE_TICK_FAST : FTS_IDLE_TICK_SLOW
        select
        when op = @writes.receive
          return op
        when timeout(tick)
          # No capture work waiting: index a slice of the backlog and re-check. `try_lock`
          # so a peer holding the write lock does not stall this fiber for `busy_timeout` —
          # and it is not only this fiber that would wait: SQLite's busy handler sleeps inside
          # C without yielding and the scheduler is single-threaded (no -Dpreview_mt), so that
          # wait stops capture, the proxy and the render loop with it (#752). `== 0` is
          # confirmed empty; `nil` is "still dirty, lock was busy" and must not clear the hint.
          @fts_backlog_hint = false if index_batch_safely(try_lock: true) == 0
        end
      end
    rescue Channel::ClosedError
      nil # closing: the writer_loop exits; any remaining fts_dirty rows survive in the db
    end

    # Re-indexes up to FTS_BATCH dirty flows in one transaction; returns how many it did
    # (`0` = backlog empty, `nil` = skipped or failed). Reads the text back out of the row rather than carrying it in
    # memory: that is what makes the backlog crash-safe and unbounded-in-size safe, and the
    # readback is cheap next to the tokenization it feeds (the body is SQL-capped to
    # FTS_INDEX_MAX before it ever crosses into Crystal).
    #
    # A failure here must not kill the writer or lose capture: it runs in its own
    # transaction and swallows errors, leaving the rows dirty for the next attempt.
    private def index_pending_batch(conn : DB::Connection, *, try_lock : Bool = false) : Int32?
      rows = [] of {Int64, Bytes, Int64?, Bytes?, Int64?, String?}
      begin
        # Cheap lock-free probe first, served by the partial index on `fts_dirty`. An idle
        # writer runs this every FTS_IDLE_TICK, and an empty backlog must not open a write
        # transaction at all — under BEGIN IMMEDIATE that would claim the WAL write lock several
        # times a second on a project with nothing left to index.
        return 0 unless conn.query_one?("SELECT 1 FROM flows WHERE fts_dirty = 1 LIMIT 1", as: Int32)
        write_transaction(conn, try_lock: try_lock) do |c|
          # SELECTed INSIDE the transaction, and the placement is load-bearing rather than
          # tidiness. Read outside it, these rows are a snapshot taken BEFORE the write lock is
          # held — and taking that lock can block for the whole `busy_timeout` while a peer
          # process commits an `update_one` for one of these very flows. The batch would then
          # index the PRE-update text and clear `fts_dirty` on the row the peer had just
          # re-dirtied, leaving that response permanently unfindable by `body:` while
          # `fts_backlog` reports 0 — a silent index hole, reachable only with two gori on one
          # project. Inside the transaction the write lock is already held, so nothing can
          # commit between the read and the clear.
          #
          # `content_type` comes from the COLUMN, not from re-parsing response_head: it is the
          # value the proxy already extracted from that head, and it is what the old on-commit
          # path skipped binary bodies on. A synthesised response (an import, a test double) can
          # carry a content type that never appeared in its head bytes, and deriving the marker
          # from the head would silently start indexing a binary body those callers marked.
          #
          # TWO phases, so a body the skip rule rejects is never read: `substr(body, 1, N)` loads
          # the WHOLE blob before cutting it (only `length()` is served from the record header),
          # so an image or a gzip stream was copied out in full just to be thrown away. Phase one
          # reads what decides the skip — heads, content_type, body lengths; phase two fetches
          # the capped body for the sides that will actually be indexed.
          c.query(
            "SELECT id, request_head, length(request_body), response_head, length(response_body), " \
            "content_type FROM flows WHERE fts_dirty = 1 ORDER BY id LIMIT ?", FTS_BATCH) do |rs|
            rs.each do
              rows << {rs.read(Int64), rs.read(Bytes), rs.read(Int64?),
                       rs.read(Bytes?), rs.read(Int64?), rs.read(String?)}
            end
          end
          rows.each do |(id, req_head, req_len, resp_head, resp_len, resp_ct)|
            # The request side has no content_type column, so its marker comes from its head —
            # exactly what the old path did for the request body. The same rule as
            # `body_fts_text`, split so it runs before the body is fetched.
            want_req = (req_len || 0) > 0 && Store.body_fts_indexed?(req_head)
            want_resp = (resp_len || 0) > 0 && !resp_head.nil? && Store.body_fts_indexed?(resp_head, resp_ct)
            req_body, resp_body = fts_capped_bodies(c, id, want_req, want_resp)
            req = req_body.try { |b| Store.fts_text(req_head, b) } || ""
            resp = resp_head.try { |head| resp_body.try { |b| Store.fts_text(head, b) } } || ""
            # Contentless FTS5 forbids UPDATE, so a refresh is DELETE (a cheap tombstone under
            # contentless_delete=1) + INSERT. Unconditional rather than tracking whether this row
            # was ever indexed: it makes a re-index idempotent — and a double index pass, or one
            # racing a peer process, can't leave two entries matching the same rowid.
            c.exec("DELETE FROM flows_fts WHERE rowid = ?", id)
            c.exec("INSERT INTO flows_fts(rowid, req, resp) VALUES (?, ?, ?)", id, req, resp)
            c.exec("UPDATE flows SET fts_dirty = 0 WHERE id = ?", id)
          end
        end
        @flows_indexed += rows.size
        rows.size
      rescue ex
        # gori.log, not STDERR (#411). The rows stay dirty, so this self-heals; fts_backlog
        # keeps reporting them so a persistent failure is visible rather than silent.
        ::Log.warn { "FTS index batch failed (#{rows.size} flow(s), will retry): #{ex.message}" }
        if try_lock
          # Fail-now BUSY is not a poisoned connection: reset the BEGIN statement and keep it.
          recover_writer_conn
        else
          mark_writer_conn_suspect
        end
        nil
      end
    end

    # Phase two of `index_pending_batch`: the FTS_INDEX_MAX-capped bodies of the sides it will
    # index (nil for a side it skips), in one point read on the primary key.
    private def fts_capped_bodies(conn : DB::Connection, id : Int64, req : Bool, resp : Bool) : {Bytes?, Bytes?}
      if req && resp
        conn.query_one("SELECT substr(request_body, 1, ?), substr(response_body, 1, ?) FROM flows WHERE id = ?",
          FTS_INDEX_MAX, FTS_INDEX_MAX, id, as: {Bytes?, Bytes?})
      elsif req
        {conn.query_one("SELECT substr(request_body, 1, ?) FROM flows WHERE id = ?", FTS_INDEX_MAX, id, as: Bytes?), nil}
      elsif resp
        {nil, conn.query_one("SELECT substr(response_body, 1, ?) FROM flows WHERE id = ?", FTS_INDEX_MAX, id, as: Bytes?)}
      else
        {nil, nil}
      end
    end

    # The FTS text for one side, given that side's raw head and its already-capped body.
    # Skips a body that is binary by content type or compressed by Content-Encoding — the same
    # rule the old on-commit path applied. `ct`, when given (the response side), is the stored
    # content_type column and takes precedence over whatever the head says; the head is still
    # scanned for Content-Encoding, which has no column.
    #
    # Class-level, and public, because the indexer is not the only reader that has to agree with
    # it: `ProjectSearch` scans the bodies the index has not reached yet, and a body it matched
    # that the indexer then skips would flip the same search's answer once the backlog drains.
    def self.body_fts_text(head : Bytes, body : Bytes?, ct : String? = nil) : String
      return "" if body.nil? || body.empty?
      body_fts_indexed?(head, ct) ? fts_text(head, body) : ""
    end

    # The text half of `body_fts_text`, for a body already known to be indexed. The chunk
    # framing comes out first: gori stores it, and a word it cut in two matched neither half.
    def self.fts_text(head : Bytes, body : Bytes) : String
      String.new(Proxy::Codec::ContentDecode.unframed(head, body))
    end

    # The skip half of `body_fts_text`, for a caller that decides before it has the body (the
    # indexer does, so it never reads a body it would drop): does a non-empty body under this
    # head and content type get indexed at all?
    def self.body_fts_indexed?(head : Bytes, ct : String? = nil) : Bool
      return false if ct && binary_content?(ct)
      !skip_body_fts?(head)
    end

    # Does this op leave a flow row `fts_dirty`? (Only flow writes touch the index.)
    private def dirties_fts?(op : WriteOp) : Bool
      op.is_a?(InsertFlow) || op.is_a?(UpdateResp) || op.is_a?(InsertImportBatch)
    end

    # Inserts the request row, marked `fts_dirty` for the off-commit indexer.
    private def insert_one(conn : DB::Connection, req : CapturedRequest, unsent : Bool = false) : Int64
      # request_size is the TRUE wire size (body_size when the BLOB was truncated),
      # so the History size column stays honest even for a capped body.
      body_size = req.body_size || req.body.try(&.size.to_i64) || 0_i64
      # 0 is not an id, it is the "no raw frame log for this connection" sentinel — that is what
      # `FlowSink#on_h2_open`'s default returns, and what `StoreSink#on_h2_open` hands back when
      # `insert_h2_connection` did not commit. Stored as-is it becomes a NON-NULL id pointing at
      # no row, and two History guards read this column with `.nil?` / a truthiness check:
      # `load_detail_logs` does `if cid = detail.h2_conn_id` — and `0_i64` is truthy in Crystal —
      # so the frame-log pane opened `h2_frames(0)`, which is the merged pile of EVERY
      # unattributed connection's frames shown under one flow. The other two treat a non-nil
      # value as "a streaming h2 flow, keep re-reading it", so a complete, immutable flow
      # re-fetched and re-split its body on every poll tick forever. NULL says the one true
      # thing: this flow has no frame log.
      h2_conn_id = req.h2_conn_id.try { |cid| cid > 0 ? cid : nil }
      # Built as an args array, in the column order listed below, so `request_head` can take the
      # `X\'\'` slot when it is empty (see Store.blob_slot — an empty slice would otherwise bind
      # SQL NULL and violate `BLOB NOT NULL`, rolling back this whole capture batch).
      args = [req.created_at, req.scheme, req.host, req.port, req.method, req.target,
              req.http_version, req.sni, req.alpn, req.tls_version] of DB::Any
      head_slot = Store.blob_slot(args, req.head)
      args << req.body
      args << req.head.size.to_i64 + body_size
      args << FlowState::Pending.value
      args << h2_conn_id
      args << req.h2_stream_id
      args << (req.body_truncated? ? 1 : 0)
      args << (unsent ? 1 : 0)
      args << (req.short_circuited? ? 1 : 0)
      args << req.advisory
      # Lifted off the head at CAPTURE time, beside the response's `content_type`. `Proto`
      # classifies a flow's application protocol from the content type and had only the
      # response's, so a gRPC call was gRPC exactly when it SUCCEEDED — a Pending one, an
      # aborted one, and one answered with a proxy's `text/html` 502 all read as plain HTTP,
      # which is the set an operator is looking through. `QL.proto_cond` compiles `proto:` to
      # SQL against this table, so the fact has to be a COLUMN or the label and the filter drift.
      args << MediaType.of(req.head)
      # The RFC 8441 `:protocol` token, verbatim, and only from the h2 decoder that read it off
      # the wire (V16). NULL on every other flow — a WebSocket over HTTP/2 is `CONNECT` answered
      # `200`, so without this column `Proto` classified it as plain HTTP and `proto:ws` missed
      # it. Not derived from the head here, unlike `request_content_type` above: a pseudo-header
      # reaches the stored head only as a synthetic marker line, which an import could forge.
      args << req.connect_protocol
      # Where this flow came from (V17). Written from the DTO and never guessed here: `source`
      # is a required argument on `CapturedRequest`, so every producer states it, and a row
      # whose provenance nobody stated must stay NULL rather than default to `proxy`.
      args << req.source.token
      args << req.source_surface.try(&.token)
      args << req.source_ref
      # No response means no static classification yet. `update_one` makes the one decision
      # after a completed response lands.
      args << 0
      res = conn.exec(head_slot == "?" ? SQL_INSERT_FLOW : SQL_INSERT_FLOW_EMPTY_HEAD, args: args)
      # The INSERT's own result carries the rowid — no separate `SELECT last_insert_rowid()`.
      # No flows_fts write here: `fts_dirty = 1` hands the trigram work to the off-commit
      # indexer, so a capture commit no longer pays for tokenization (see V4 / await_op).
      id = res.last_insert_id
      # An Intercept edit's pre-edit request (V44), in the flow's own transaction so the row
      # never reads as edited without its original, nor the other way round.
      if orig = req.intercept_original
        conn.exec("INSERT OR REPLACE INTO intercept_originals (flow_id, request) VALUES (?, ?)", id, orig)
      end
      # An Intercept edit already keeps the client's request (V44): the rules' hits only.
      write_rewrite(conn, id, RuleTarget::Request, req.rewrite, original: req.intercept_original.nil?)
      # The client tag (V55), in the same transaction so a flow never reads untagged first.
      if tag = req.client_tag
        conn.exec("INSERT OR REPLACE INTO flow_clients (flow_id, tag) VALUES (?, ?)", id, tag)
      end
      id
    end

    # An Intercept edit's pre-edit response (V54), in the response's own transaction as V44's
    # request is in the request's, so the row never reads as edited without its original. True
    # when one was written. Never an empty one: it would bind as NULL, and one NOT NULL failure
    # fails the writer's whole batch.
    private def write_intercept_response_original(conn : DB::Connection, resp : CapturedResponse) : Bool
      orig = resp.intercept_original
      return false unless orig && !orig.empty?
      conn.exec("INSERT OR REPLACE INTO intercept_response_originals (flow_id, response) VALUES (?, ?)",
        resp.flow_id, orig)
      true
    end

    # What Match&Replace did to one side of a flow (V49), in that side's own transaction so a
    # flow never reads as rewritten without its original, nor the other way round. Nothing at
    # all for the flow no rule changed.
    private def write_rewrite(conn : DB::Connection, flow_id : Int64, side : RuleTarget, rewrite : Rewrite?,
                              *, original : Bool = true) : Nil
      return unless rewrite
      write_rule_hits(conn, flow_id, side, rewrite.hits)
      # An empty `Bytes` can bind as NULL, and one NOT NULL failure fails the writer's whole batch.
      # A NULL body means "the stored one", so an empty original (a 204, an empty upload) is
      # written as a real zero-length blob, never left to bind as NULL.
      if original && (head = rewrite.head) && !head.empty?
        body = rewrite.body
        conn.exec("INSERT OR REPLACE INTO rewrite_originals (flow_id, side, head, body) " \
                  "VALUES (?, ?, ?, CASE WHEN ? THEN zeroblob(0) ELSE ? END)",
          flow_id, side.label, head, body.try(&.empty?) || false, body)
      end
    end

    # Only for a flow that still exists: a WebSocket hit can land after the flow was deleted.
    private def write_rule_hits(conn : DB::Connection, flow_id : Int64, side : RuleTarget, hits : Array(RuleRef)) : Nil
      hits.each do |h|
        conn.exec("INSERT OR IGNORE INTO flow_rule_hits (flow_id, side, scope, rule_id) " \
                  "SELECT ?, ?, ?, ? WHERE EXISTS (SELECT 1 FROM flows WHERE id = ?)",
          flow_id, side.label, h.scope.label, h.id, flow_id)
      end
    end

    # Rules that rewrote a WebSocket message on an already-recorded flow (V49). Called once per
    # rule per socket direction, the first time it changes a message, never per message.
    def record_rule_hits(flow_id : Int64, side : RuleTarget, hits : Array(RuleRef)) : Nil
      return if flow_id <= 0 || hits.empty?
      exec_task_ok(->(c : DB::Connection) { write_rule_hits(c, flow_id, side, hits) }, flows: true, background: true)
    end

    # `insert_one`'s statement, once per `Store.blob_slot` answer for `request_head` — built at
    # first use rather than interpolated on every captured flow, like `SQL_INSERT_H2_FRAME_*`.
    private def self.sql_insert_flow(head_slot : String) : String
      "INSERT INTO flows " \
      "(created_at, scheme, host, port, method, target, http_version, " \
      " sni, alpn, tls_version, request_head, request_body, request_size, state, " \
      " h2_conn_id, h2_stream_id, request_body_truncated, unsent, short_circuited, advisory, " \
      " request_content_type, connect_protocol, source, source_surface, source_ref, static_asset, fts_dirty) " \
      "VALUES (?,?,?,?,?,?,?,?,?,?,#{head_slot},?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,1)"
    end

    private SQL_INSERT_FLOW            = sql_insert_flow("?")
    private SQL_INSERT_FLOW_EMPTY_HEAD = sql_insert_flow("X''")

    private def update_one(conn : DB::Connection, resp : CapturedResponse) : Nil
      body_size = resp.body_size || resp.body.try(&.size.to_i64) || 0_i64
      # No response actually landed (upstream error / human drop build an empty head +
      # nil body): keep response_size NULL so the History SIZE column reads "—", not a
      # misleading "0B" that looks like a real zero-length response.
      response_size = (resp.head.empty? && resp.body.nil?) ? nil : resp.head.size.to_i64 + body_size
      res = conn.exec(
        <<-SQL,
          UPDATE flows SET
            response_head = ?, response_body = ?, status = ?, reason = ?,
            content_type = ?, response_size = ?, state = ?,
            ttfb_us = ?, duration_us = ?, error = ?, response_body_truncated = ?,
            -- nil means "the response side has nothing to add", NOT "clear it": the request
            -- side may already have written an advisory on this row and a bare `advisory = ?`
            -- would erase it. COALESCE keeps whatever is stored when the DTO carries nothing.
            advisory = COALESCE(?, advisory),
            -- Only a completed exchange is a successful fetch: an upstream error may retain
            -- an origin's 2xx status while its body is incomplete. Persist the decision here,
            -- after the response arrives, rather than classifying pending requests or per row
            -- on every read.
            static_asset = CASE WHEN ? = 1 THEN gori_static_asset(?, target, ?) ELSE 0 END,
            fts_dirty = 1
          WHERE id = ?
          SQL
        resp.head, resp.body, resp.status, resp.reason, resp.content_type,
        response_size,
        resp.state.value, resp.ttfb_us, resp.duration_us, resp.error,
        resp.body_truncated? ? 1 : 0, resp.advisory,
        resp.state == FlowState::Complete ? 1 : 0, resp.content_type, resp.status, resp.flow_id)
      # The live chunks (#1631) are superseded by the body just written, and go even when the
      # flow itself was deleted mid-stream, so they sit above the return below.
      # The times the appends carried go too: the final write holds them all, below.
      if resp.live?
        conn.exec("DELETE FROM flow_live_chunks WHERE flow_id = ?", resp.flow_id)
        conn.exec("DELETE FROM flow_event_times WHERE flow_id = ?", resp.flow_id)
      end
      # The flow was deleted (clear history, delete_flow) while the request was in flight: its
      # side rows would be orphans holding pre-rule bytes the operator already deleted.
      return if res.rows_affected == 0
      if (times = resp.event_times) && !times.empty?
        conn.exec("INSERT INTO flow_event_times (flow_id, first, times) VALUES (?, 0, ?)", resp.flow_id, times)
      end
      write_interims(conn, resp.flow_id, resp.interims)
      # An Intercept edit already keeps the origin's response (V54): the rules' hits only.
      write_rewrite(conn, resp.flow_id, RuleTarget::Response, resp.rewrite,
        original: !write_intercept_response_original(conn, resp))
      # `fts_dirty = 1` again: the response side just appeared (or changed), so whatever the
      # indexer wrote for this row is stale. Re-dirtying an already-dirty row is a no-op, so
      # the common case — response landing before the indexer ever reached the row — is
      # indexed exactly ONCE, with both sides, instead of the old empty-insert + delete +
      # re-insert. That also makes a double update_response idempotent (last write wins).
    end

    # The interim 1xx heads that preceded this response (V45), in the response's own
    # transaction. Nothing at all for the common flow that had none; a response that carries
    # some replaces whatever an earlier write of the same flow left, as the row itself does.
    # An empty head is skipped rather than bound: an empty `Bytes` can bind as NULL, and one
    # NOT NULL failure would fail the writer's whole batch.
    private def write_interims(conn : DB::Connection, flow_id : Int64, interims : Interims?) : Nil
      return unless interims && !interims.heads.empty?
      conn.exec("DELETE FROM flow_interims WHERE flow_id = ?", flow_id)
      interims.heads.each_with_index do |h, seq|
        next if h.head.empty?
        conn.exec("INSERT INTO flow_interims (flow_id, seq, status, head, relayed, omitted) VALUES (?, ?, ?, ?, ?, ?)",
          flow_id, seq, h.status, h.head, h.relayed? ? 1 : 0, interims.omitted)
      end
    end

    # Skip body FTS for clearly-binary content types (images/media/archives/
    # octet-stream/protobuf) — never usefully body-searched and the dominant byte
    # volume. Text AND unknown types are still indexed so search isn't quietly lost.
    private def self.binary_content?(ct : String?) : Bool
      return false unless ct
      c = ct.downcase
      c.starts_with?("image/") || c.starts_with?("video/") || c.starts_with?("audio/") ||
        c.starts_with?("font/") || c.includes?("octet-stream") || c.includes?("pdf") ||
        c.includes?("zip") || c.includes?("protobuf") || c.includes?("grpc") ||
        c.starts_with?("application/wasm")
    end

    # Skip FTS for a body that is binary by content type OR compressed by Content-Encoding —
    # both markers read in ONE pass over the head. A non-identity Content-Encoding means the
    # body is stored in COMPRESSED wire form: high-entropy bytes that explode the trigram
    # index while being unsearchable for readable text (you can't `body:` a gzip stream).
    private def self.skip_body_fts?(head : Bytes) : Bool
      ct, ce = head_markers(head)
      binary_content?(ct) || encoded?(ce)
    end

    # {Content-Type, Content-Encoding} header values from a raw head BLOB (either nil), read
    # in a single pass so a skip decision costs one scan, not one per header. The LAST of a
    # repeated header wins (unlike `MediaType.of`, which takes the first).
    #
    # Run per flow by the FTS indexer, so a pure-ASCII head is walked as bytes
    # (`AsciiBytes.each_head_field`, the same line/chomp/colon/strip rules as the `String` scan
    # below) and allocates only the two values; a head with any byte >= 0x80 takes the
    # `String` scan verbatim (1.9µs / 2.5 KB → 0.18µs / 80 B, `bench/head_markers_bench.cr`).
    # Public (`:nodoc:`) only so `spec/store/head_markers_spec.cr` can hold the two paths to
    # one answer.
    #
    # :nodoc:
    def self.head_markers(head : Bytes) : {String?, String?}
      return head_markers_string(head) unless AsciiBytes.ascii_only?(head)
      ct = nil.as(String?)
      ce = nil.as(String?)
      AsciiBytes.each_head_field(head) do |na, nz, va, vz|
        if AsciiBytes.range_eq_ci?(head, na, nz, CONTENT_TYPE_NAME)
          ct = String.new(head[va, vz - va])
        elsif AsciiBytes.range_eq_ci?(head, na, nz, CONTENT_ENCODING_NAME)
          ce = String.new(head[va, vz - va])
        end
      end
      {ct, ce}
    end

    private CONTENT_TYPE_NAME     = "content-type".to_slice
    private CONTENT_ENCODING_NAME = "content-encoding".to_slice

    private def self.head_markers_string(head : Bytes) : {String?, String?}
      ct = nil.as(String?)
      ce = nil.as(String?)
      String.new(head).each_line do |raw|
        line = raw.chomp
        break if line.empty?
        idx = line.index(':')
        next unless idx
        case line[0...idx].strip.downcase
        when "content-type"     then ct = line[(idx + 1)..].strip
        when "content-encoding" then ce = line[(idx + 1)..].strip
        end
      end
      {ct, ce}
    end

    # A non-identity Content-Encoding ⇒ the body is compressed (skip it from FTS). `ce` comes
    # from head_markers already stripped, so downcase alone suffices.
    private def self.encoded?(ce : String?) : Bool
      return false unless ce
      c = ce.downcase
      !c.empty? && c != "identity"
    end

    private def insert_ws_one(conn : DB::Connection, op : InsertWs) : Nil
      # payload is BLOB NOT NULL; binding an empty Bytes binds SQL NULL (empty slice ⇒
      # null pointer) and violates the constraint, aborting the whole write batch. A
      # zero-length WS text/binary frame (valid per RFC 6455 — e.g. an empty heartbeat)
      # reaches here with an empty payload, so use the SQL literal X'' for it, mirroring
      # insert_h2_frame_one's empty-DATA handling.
      args = [op.flow_id, op.repeater_id, op.created_at, op.direction, op.opcode] of DB::Any
      # `Store.blob_slot` — the site that first found this trap, now using the one helper that
      # owns it, so the rule has a single implementation rather than this copy plus that one.
      slot = Store.blob_slot(args, op.payload)
      Store.bind_ws_shape(args, op.shape)
      args << op.origin
      conn.exec(slot == "?" ? SQL_INSERT_WS : SQL_INSERT_WS_EMPTY_PAYLOAD, args: args)
    end

    private SQL_INSERT_WS =
      "INSERT INTO ws_messages (flow_id, repeater_id, created_at, direction, opcode, payload, " \
      "fin, rsv, masked, mask_key, frames, declared_len, origin) " \
      "VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)"
    private SQL_INSERT_WS_EMPTY_PAYLOAD =
      "INSERT INTO ws_messages (flow_id, repeater_id, created_at, direction, opcode, payload, " \
      "fin, rsv, masked, mask_key, frames, declared_len, origin) " \
      "VALUES (?,?,?,?,?,X'',?,?,?,?,?,?,?)"

    # Append `value` to `args` and answer the placeholder to write in its slot — `X''` for an
    # EMPTY slice, `?` otherwise.
    #
    # An empty `Bytes` is a NULL POINTER, and the driver binds a null pointer as SQL NULL, so a
    # zero-length blob handed to a `BLOB NOT NULL` column violates the constraint instead of
    # storing nothing. `insert_ws_one` and `insert_h2_frame_one` each discovered this and each
    # wrote their own `X''` branch; the remaining NOT NULL BLOB columns (`flows.request_head`,
    # `miner_sessions.request`, `sequencer_sessions.request`) did not, and measured, an empty
    # value there did not merely drop its own row — the violation RAISES inside the writer
    # transaction, so the whole BATCH rolls back, taking every captured flow the writer had
    # grouped with it, and (before the teardown guards) poisoned the connection into hanging
    # `Store#close`. One helper now, so a fourth column cannot rediscover it.
    def self.blob_slot(args : Array(DB::Any), value : Bytes) : String
      return "X''" if value.empty?
      args << value
      "?"
    end

    # Nullable companion to `blob_slot`: nil is SQL NULL, an empty slice is a real
    # zero-length BLOB, and only non-empty bytes consume a bound parameter. The explicit X''
    # branch matters because the driver binds an empty slice's null pointer as SQL NULL.
    def self.optional_blob_slot(args : Array(DB::Any), value : Bytes?) : String
      return "NULL" unless value
      return "X''" if value.empty?
      args << value
      "?"
    end

    # The six V7 shape columns, in the order every `ws_messages` INSERT lists them. Shared
    # by the capture writer and `update_repeater_ws_messages` so a captured frame and the
    # repeater row seeded from it cannot drift apart.
    #
    # An empty `mask_key` binds SQL NULL (an empty Bytes is a null pointer — the same trap
    # `payload` has), which would read back as "no key" rather than "the all-zero key". A
    # zero-length key is not a shape anything produces, so it is normalised to NULL here
    # rather than given an X'' branch of its own.
    def self.bind_ws_shape(args : Array(DB::Any), shape : WsShape) : Nil
      args << (shape.fin ? 1_i64 : 0_i64)
      args << shape.rsv.to_i64
      args << shape.masked.try { |m| m ? 1_i64 : 0_i64 }
      key = shape.mask_key
      args << (key && !key.empty? ? key : nil)
      args << shape.frames.to_i64
      args << shape.declared_len.try(&.to_i64)
    end

    # The same six columns read back. `masked` stays nilable: a pre-V7 row genuinely does
    # not know whether the frame was masked, which is not the same as knowing it was not.
    def self.read_ws_shape(rs : DB::ResultSet) : WsShape
      fin = rs.read(Int64) != 0
      rsv = ws_i32(rs.read(Int64))
      masked = rs.read(Int64?).try { |m| m != 0 }
      mask_key = rs.read(Bytes?)
      frames = ws_i32(rs.read(Int64))
      declared = rs.read(Int64?).try { |v| ws_i32(v) }
      WsShape.new(fin: fin, rsv: rsv, masked: masked, mask_key: mask_key,
        frames: frames, declared_len: declared)
    end

    # Narrow a stored column to Int32 by CLAMPING rather than with a bare `to_i`. SQLite
    # columns are dynamically typed and nothing constrains these three, so a corrupt or
    # hand-written row holding a value outside Int32 made `to_i` raise `OverflowError` out
    # of the WS message list — into the detail view and `gori run show`, and in the TUI into
    # the tick-error breaker. Clamping keeps a plausible row readable instead of taking the
    # pane down; a value out of range was never meaningful for a 3-bit RSV, a frame count or
    # a declared length anyway.
    private def self.ws_i32(v : Int64) : Int32
      v.clamp(Int32::MIN.to_i64, Int32::MAX.to_i64).to_i32
    end

    private def now_us : Int64
      (Time.utc - Time::UNIX_EPOCH).total_microseconds.to_i64
    end

    # Same columns/casts the old synchronous insert used (so h2_frames readback /
    # to_bytes round-trips are unchanged).
    private def insert_h2_frame_one(conn : DB::Connection, op : InsertH2Frame) : Nil
      # DATA frames (type 0) duplicate flows.response_body / request_body byte-for-byte and
      # are the dominant h2_frames byte cost. The frame-log detail view renders the `length`
      # COLUMN, never the payload, so store an EMPTY payload for them while keeping the TRUE
      # byte count in `length` (op.payload.size). HEADERS/CONTINUATION/SETTINGS/etc keep their
      # payload — tiny, and their bytes exist nowhere else. For DATA use the SQL literal X''
      # (a non-null zero-length BLOB the NOT NULL column accepts): binding Bytes.empty would
      # bind SQL NULL (empty slice ⇒ null pointer) and violate the constraint.
      data = op.type_octet.zero?
      args = [op.conn_id, op.created_at, op.direction, op.stream_id,
              op.type_octet, op.flags, op.payload.size] of DB::Any
      args << op.payload unless data
      # Precomputed SQL (one of two fixed texts) — this runs once per h2 frame on the writer
      # fiber, so string-interpolating the statement every call was pure churn on the shared core.
      conn.exec(data ? SQL_INSERT_H2_FRAME_DATA : SQL_INSERT_H2_FRAME_PAYLOAD, args: args)
    end

    # Only onto a flow that is still Pending: one deleted mid-stream (clear history,
    # delete_flow) or already abandoned would keep the chunk as an orphan nothing reads.
    # OR REPLACE: a chunk at an offset already stored is the same bytes or a longer run of them,
    # and a key conflict must never fail the writer's whole batch.
    private def append_live_one(conn : DB::Connection, op : AppendLive) : Nil
      conn.exec(SQL_APPEND_LIVE, op.flow_id, op.off, op.bytes, op.flow_id)
    end

    # Same guard and same OR REPLACE as `append_live_one`, for the same reasons.
    private def append_times_one(conn : DB::Connection, op : AppendLive) : Nil
      conn.exec(SQL_APPEND_TIMES, op.flow_id, op.first, op.times, op.flow_id)
    end

    # The head a live stream shows while it is open: status, content type, latency, and its size
    # so far. Not `update_one`, whose row write is a response LANDING: this one must leave alone
    # a flow that is no longer Pending (abandoned at shutdown, or already finalized), and the
    # body columns it does not have yet. False when no Pending row took it.
    private def write_live_head(conn : DB::Connection, head : CapturedResponse) : Bool
      conn.exec(SQL_LIVE_HEAD, head.head, head.status, head.reason, head.content_type, head.head.size.to_i64,
        head.ttfb_us, head.flow_id).rows_affected > 0
    end

    private SQL_LIVE_HEAD =
      "UPDATE flows SET response_head = ?, status = ?, reason = ?, content_type = ?, response_size = ?, " \
      "ttfb_us = ?, fts_dirty = 1 WHERE id = ? AND state = #{FlowState::Pending.value}"

    private SQL_APPEND_LIVE =
      "INSERT OR REPLACE INTO flow_live_chunks (flow_id, off, bytes) SELECT ?, ?, ? " \
      "WHERE EXISTS (SELECT 1 FROM flows WHERE id = ? AND state = #{FlowState::Pending.value})"

    private SQL_APPEND_TIMES =
      "INSERT OR REPLACE INTO flow_event_times (flow_id, first, times) SELECT ?, ?, ? " \
      "WHERE EXISTS (SELECT 1 FROM flows WHERE id = ? AND state = #{FlowState::Pending.value})"

    private SQL_INSERT_H2_FRAME_DATA =
      "INSERT INTO h2_frames (conn_id, created_at, direction, stream_id, type, flags, length, payload) " \
      "VALUES (?,?,?,?,?,?,?,X'')"
    private SQL_INSERT_H2_FRAME_PAYLOAD =
      "INSERT INTO h2_frames (conn_id, created_at, direction, stream_id, type, flags, length, payload) " \
      "VALUES (?,?,?,?,?,?,?,?)"

    # Runs a write closure on the writer connection; returns last_insert_rowid.
    #
    # `event: true` only from `insert_event` — it tells the writer loop this op appended to
    # `events`, which is what drives that table's own retention sweep (see EVENTS_TRIM_INTERVAL).
    private def exec_task(run : DB::Connection -> Nil, *, event : Bool = false, background : Bool = false) : Int64
      reply = Channel(Int64).new(1) # buffered: the writer must never block sending a reply
      @writes.send(ExecTask.new(run, reply, event, background))
      reply.receive
    rescue Channel::ClosedError
      0_i64 # store closing — caller (settings/issues/flush) degrades, doesn't raise
    end

    # Runs a write closure and returns whether its batch COMMITTED (true) or was
    # rolled back / the store is closing (false). Use for UPDATE/DELETE mutations where
    # a caller must know the write actually persisted (last_insert_rowid can't tell a
    # committed non-INSERT from a rollback). A false is transient (cross-process SQLite
    # busy/lock) → the caller surfaces PROJECT_BUSY (retryable).
    #
    # `wait: false` fails at once when another process holds the write lock, where the default
    # sits in SQLite's busy handler for up to five seconds with every fiber stopped, the
    # proxy's included. For a write nobody asked for and that will be tried again.
    private def exec_task_ok(run : DB::Connection -> Nil, *, flows : Bool = false, background : Bool = false,
                             wait : Bool = true) : Bool
      reply = Channel(Bool).new(1) # buffered: the writer must never block sending a reply
      @writes.send(ExecTaskChecked.new(run, reply, flows, background, wait))
      reply.receive
    rescue Channel::ClosedError
      false # store closing — treat as a failed write
    end

    # `exec_task_ok` for ONE statement aimed at ONE row by id: true only when the batch
    # committed AND the statement matched a row.
    #
    # `exec_task_ok` answers "did the batch COMMIT", and an `UPDATE … WHERE id = ?` against an
    # id a peer deleted commits fine having matched nothing — so a caller that reads its true as
    # "the row now holds these bytes" is wrong exactly when a second gori is closing tabs. The
    # window is real on any surface that dials between reading the row and writing to it (a
    # headless send, a minimize) and it is the class #1118 set out to close. `changes()` is read
    # inside the same transaction, right after the statement, which is the only place it is
    # unambiguous.
    private def exec_task_row(run : DB::Connection -> Nil) : Bool
      changed = 0_i64
      ok = exec_task_ok ->(c : DB::Connection) {
        run.call(c)
        changed = c.scalar("SELECT changes()").as(Int64)
        nil
      }
      ok && changed > 0
    end

    # One-statement forms of `exec_task` / `exec_task_ok` / `exec_task_row`: run
    # `c.exec(sql, *args)` on the writer and answer as the long form does.
    private def exec_insert(sql : String, *args) : Int64
      exec_task ->(c : DB::Connection) { c.exec(sql, *args); nil }
    end

    private def exec_ok(sql : String, *args) : Bool
      exec_task_ok ->(c : DB::Connection) { c.exec(sql, *args); nil }
    end

    private def exec_row(sql : String, *args) : Bool
      exec_task_row ->(c : DB::Connection) { c.exec(sql, *args); nil }
    end

    private def read_issue(rs : DB::ResultSet) : Issue
      Issue.new(
        rs.read(Int64), rs.read(Int64), rs.read(Int64), rs.read(String),
        Severity.stored(rs.read(Int32)), rs.read(String?), rs.read(Int64?), String.new(rs.read(Bytes)),
        Status.stored(rs.read(Int32)), rs.read(String?))
    end

    private def try_read_entity_link(rs : DB::ResultSet) : EntityLink?
      id = rs.read(Int64)
      owner = LinkOwnerKind.parse(rs.read(String))
      owner_id = rs.read(Int64)
      ref = LinkRefKind.parse(rs.read(String))
      ref_id = rs.read(Int64)
      created_at = rs.read(Int64)
      return nil unless owner && ref
      EntityLink.new(id, owner, owner_id, ref, ref_id, created_at)
    end

    private def read_row(rs : DB::ResultSet) : FlowRow
      id = rs.read(Int64)
      created_at = rs.read(Int64)
      scheme = rs.read(String)
      method = rs.read(String)
      host = rs.read(String)
      port = rs.read(Int32)
      target = rs.read(String)
      status = rs.read(Int32?)
      req_size = rs.read(Int64)
      resp_size = rs.read(Int64?)
      state = FlowState.new(rs.read(Int32))
      duration_us = rs.read(Int64?)
      content_type = rs.read(String?)
      short_circuited = rs.read(Int32) != 0
      advisory = rs.read(String?)
      request_content_type = rs.read(String?)
      connect_protocol = rs.read(String?)
      # An unrecognised token reads as nil — "not recorded" — rather than raising. The column
      # holds a vocabulary that grows, and a row written by a build that knew one more member
      # (or hand-edited in `sqlite3`) must not take the History list down mid-scroll.
      source = rs.read(String?).try { |t| FlowSource::Kind.parse?(t) }
      source_surface = rs.read(String?).try { |t| FlowSource::Surface.parse?(t) }
      source_ref = rs.read(String?)
      edited = rs.read(Int64) # `INTERCEPT_EDITED`: bit 0 the request, bit 1 the response
      rewritten_by = rs.read(String?).try(&.split(',').compact_map { |h| RuleRef.parse?(h) }.uniq!)
      client_tag = rs.read(String?)
      FlowRow.new(id, created_at, scheme, method, host, port, target,
        status, total_size(req_size, resp_size), state, resp_size, duration_us, content_type,
        short_circuited, advisory, request_content_type, connect_protocol,
        source, source_surface, source_ref, edited & 1 != 0, rewritten_by,
        intercept_edited_response: edited & 2 != 0, client_tag: client_tag)
    end

    # A row's request + response size. Each column fits Int64 but a foreign or hand-edited row
    # can make their sum overflow, which took down every read that listed the row.
    private def total_size(req : Int64, resp : Int64?) : Int64
      (req.to_i128 + (resp || 0)).clamp(Int64::MIN, Int64::MAX).to_i64
    end

    # Column order MUST match EVENT_COLS.
    private def read_event(rs : DB::ResultSet) : EventRow
      EventRow.new(
        rs.read(Int64), rs.read(Int64), rs.read(String), rs.read(String),
        rs.read(String), rs.read(String), rs.read(String?), rs.read(Int64?),
        rs.read(Int64?), rs.read(String?), rs.read(String?), rs.read(String?))
    end

    # Non-blocking best-effort publish: if the TUI is behind and the channel is
    # full, drop (the count moves `flow_changes`, and the re-query of the authoritative
    # projection that asks for covers the gap, P5). Never stalls the writer/data path (P6).
    private def publish(event : FlowEvent) : Nil
      if events = @events
        select
        when events.send(event)
        else
          @silent_flow_changes += 1 # dropped; authoritative state still in SQLite
        end
      end
      if probe = @probe_events
        select
        when probe.send(event)
        else
          # Probe analyzer behind / not running — drop (it re-reads via get_flow anyway)
        end
      end
      if authorize = @authorize_events
        select
        when authorize.send(event)
        else
          # Authorize passive replay behind / off — drop. Its catch-up sweep re-reads recent
          # flows, so a dropped event costs latency, never a missed request.
        end
      end
    rescue Channel::ClosedError
      # a consumer (TUI / Probe) closed during shutdown — the writer must not die over it
    end
  end
end
