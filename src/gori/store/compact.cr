require "db"
require "sqlite3"
require "../capture_lock"
require "../open_lock"
require "../project"
require "./schema"

# On-demand project compaction: drop the less-important, space-dominating data
# (captured bodies, the raw HTTP/2 frame log, WebSocket payloads, fuzzer result
# captures, optionally the oldest flows) and then VACUUM to hand the freed pages
# back to the OS — shrinking the on-disk `gori.db` while keeping each flow's
# projection (URL/method/status/sizes/headers), the sitemap, findings, notes,
# scope, repeaters and custom rules intact.
#
# This is the manual counterpart to the automatic one-time `reclaim_to_disk`
# (run on a schema upgrade). It runs against a project that is NOT open in this
# process — the ProjectPicker triggers it before any Store/session exists — so it
# opens its own short-lived connection. It takes the per-project CAPTURE LOCK for
# the duration, refusing (nil) if another live instance is capturing into the DB,
# the same guard `ProjectRegistry#delete` uses before wiping a project.
class Gori::Store
  # Which categories the operator chose to strip. `keep_flows` (when set) also
  # deletes whole flow rows older than the newest N — the only option that drops
  # history rows rather than just their heavy blobs; nil keeps every flow.
  record CompactPlan,
    response_bodies : Bool = false,
    request_bodies : Bool = false,
    h2_frames : Bool = false,
    ws_messages : Bool = false,
    fuzz_bodies : Bool = false,
    keep_flows : Int32? = nil do
    # The `keep_flows` values the picker offers; `measure` sizes exactly these prunes.
    KEEP_CHOICES = [50_000, 10_000, 1_000]

    # VACUUM alone (no category selected) still reclaims already-freed pages, so a
    # plan is never a no-op; this just tells the UI whether any data is removed.
    def removes_data? : Bool
      response_bodies || request_bodies || h2_frames || ws_messages || fuzz_bodies || !keep_flows.nil?
    end
  end

  # What a keep-newest-N prune deletes, split by the categories a plan can also strip
  # outright so the two compose without counting a body twice. `row_bytes` is the
  # pruned rows' heads, which no checkbox removes.
  record PrunedBytes,
    response_body_bytes : Int64 = 0_i64,
    request_body_bytes : Int64 = 0_i64,
    ws_bytes : Int64 = 0_i64,
    row_bytes : Int64 = 0_i64

  # Reclaimable byte estimates per category (summed blob lengths) plus the current
  # on-disk size and flow count — fed to the compress popup so each option shows
  # roughly how much it would free. Estimates ignore per-row/page overhead and the
  # FTS index, so the real post-VACUUM saving is usually a little larger.
  # `free_bytes` is the freelist VACUUM returns with nothing selected; `pruned` is
  # keyed by the `CompactPlan::KEEP_CHOICES` value.
  record CompactStats,
    db_bytes : Int64,
    response_body_bytes : Int64,
    request_body_bytes : Int64,
    h2_bytes : Int64,
    ws_bytes : Int64,
    fuzz_bytes : Int64,
    flow_count : Int64,
    free_bytes : Int64 = 0_i64,
    pruned : Hash(Int32, PrunedBytes) = {} of Int32 => PrunedBytes do
    # A body category the plan strips counts project-wide; otherwise only the share
    # the prune deletes with its rows. An unmeasured `keep_flows` adds nothing.
    def reclaimable_bytes(plan : CompactPlan) : Int64
      cut = plan.keep_flows.try { |keep| pruned[keep]? } || PrunedBytes.new
      total = free_bytes + cut.row_bytes
      total += plan.response_bodies ? response_body_bytes : cut.response_body_bytes
      total += plan.request_bodies ? request_body_bytes : cut.request_body_bytes
      total += plan.ws_messages ? ws_bytes : cut.ws_bytes
      total += h2_bytes if plan.h2_frames
      total += fuzz_bytes if plan.fuzz_bodies
      total
    end

    def after_bytes(plan : CompactPlan) : Int64
      {db_bytes - reclaimable_bytes(plan), 0_i64}.max
    end
  end

  # The deletion transaction has already committed when VACUUM runs. Only
  # SQLITE_FULL warrants telling the user to make room before retrying.
  enum VacuumFailure
    DiskFull
    Other
  end

  record CompactResult, before_bytes : Int64, after_bytes : Int64, vacuum_failure : VacuumFailure? = nil do
    def vacuumed : Bool
      vacuum_failure.nil?
    end

    def reclaimed_bytes : Int64
      {before_bytes - after_bytes, 0_i64}.max
    end
  end

  # SQLite connection URL for a project db (WAL, same pragmas as Store.open).
  private def self.compact_url(path : String) : String
    sqlite_url(path, "journal_mode=wal&synchronous=normal&busy_timeout=5000")
  end

  # Read-only measurement for the compress popup. Opens the db, sums the blob
  # lengths per category, closes. Each aggregate is guarded so a project on an
  # older schema (e.g. missing `ws_messages.repeater_id`) still measures the
  # columns it does have rather than raising.
  def self.measure(path : String) : CompactStats
    db_bytes = File.exists?(path) ? File.info(path).size : 0_i64
    return CompactStats.new(db_bytes, 0, 0, 0, 0, 0, 0) unless File.exists?(path)
    # Same pre-flight `Store.open` runs, and for the same two reasons: this URL carries the
    # pragmas whose failure leaks the handle inside the driver's constructor, and the picker
    # RECOVERS from a failed measure ("can't read … to compress") and lets the operator try
    # again — so each attempt on a corrupt project cost a descriptor.
    refuse_non_database(path)
    db = DB.open(compact_url(path))
    begin
      db.exec("PRAGMA query_only = ON")
      # The file alone misses whatever still sits in the WAL (a killed session, an MCP server
      # holding the project open), and every sum below reads through it.
      page_size = sum_len(db, "PRAGMA page_size")
      db_bytes = {db_bytes, sum_len(db, "PRAGMA page_count") * page_size}.max
      # Each keep choice's survivor is an indexed read off the PK. 0 (`id < 0`) prunes nothing.
      survivors = CompactPlan::KEEP_CHOICES.map { |keep| (prune_survivor(db, keep) rescue nil) || 0_i64 }
      # One scan of the (large) flows table for both body sums, the count AND every keep
      # choice's pruned share, instead of a scan each.
      cols = ["COALESCE(SUM(LENGTH(response_body)), 0)", "COALESCE(SUM(LENGTH(request_body)), 0)", "COUNT(*)"]
      survivors.size.times do |i|
        cut = "id < ?#{i + 1}"
        cols << "COALESCE(SUM(CASE WHEN #{cut} THEN LENGTH(response_body) END), 0)"
        cols << "COALESCE(SUM(CASE WHEN #{cut} THEN LENGTH(request_body) END), 0)"
        cols << "COALESCE(SUM(CASE WHEN #{cut} THEN COALESCE(LENGTH(request_head), 0) + COALESCE(LENGTH(response_head), 0) END), 0)"
      end
      scan = sums(db, "SELECT #{cols.join(", ")} FROM flows", survivors, cols.size)
      resp, req, flows = scan[0], scan[1], scan[2]
      # A rewritten flow's pre-rule body (V49) goes with its side's bodies.
      resp += sum_len(db, "SELECT COALESCE(SUM(LENGTH(body)), 0) FROM rewrite_originals WHERE side = 'response'")
      req += sum_len(db, "SELECT COALESCE(SUM(LENGTH(body)), 0) FROM rewrite_originals WHERE side = 'request'")
      resp += sum_len(db, "SELECT COALESCE(SUM(LENGTH(bytes)), 0) FROM flow_live_chunks")
      if table?(db, "intercept_originals")
        each_intercept_body(db, "intercept_originals", "request") { |_, _, size| req += size }
      end
      if table?(db, "intercept_response_originals")
        each_intercept_body(db, "intercept_response_originals", "response") { |_, _, size| resp += size }
      end
      h2 = sum_len(db, "SELECT COALESCE(SUM(LENGTH(payload)), 0) FROM h2_frames")
      ws_cols = ["COALESCE(SUM(LENGTH(payload)), 0)"]
      survivors.size.times { |i| ws_cols << "COALESCE(SUM(CASE WHEN flow_id < ?#{i + 1} THEN LENGTH(payload) END), 0)" }
      ws_scan = sums(db, "SELECT #{ws_cols.join(", ")} FROM ws_messages WHERE repeater_id IS NULL", survivors, ws_cols.size)
      ws = ws_scan[0]
      # Keep the V1 columns and V24's `wire` in separate guarded aggregates: measure opens
      # projects read-only without migrating them, so one missing V24 column must not zero the
      # reclaim estimate for the three older BLOBs that are present.
      fuzz = sum_len(db, "SELECT COALESCE(SUM(COALESCE(LENGTH(request), 0) + " \
                         "COALESCE(LENGTH(response_head), 0) + " \
                         "COALESCE(LENGTH(response_body), 0)), 0) FROM fuzz_results") +
             sum_len(db, "SELECT COALESCE(SUM(LENGTH(wire)), 0) FROM fuzz_results")
      free = sum_len(db, "PRAGMA freelist_count") * page_size
      pruned = {} of Int32 => PrunedBytes
      CompactPlan::KEEP_CHOICES.each_with_index do |keep, i|
        pruned[keep] = PrunedBytes.new(scan[3 + 3*i], scan[4 + 3*i], ws_scan[1 + i], scan[5 + 3*i])
      end
      CompactStats.new(db_bytes, resp, req, h2, ws, fuzz, flows, free, pruned)
    ensure
      db.close
    end
  end

  # One row of Int64 aggregates, or `n` zeros when the table/column is absent.
  private def self.sums(db : DB::Database, sql : String, args : Array(Int64), n : Int32) : Array(Int64)
    db.query_one(sql, args: args) { |rs| Array.new(n) { rs.read(Int64) } }
  rescue
    Array.new(n, 0_i64)
  end

  # A single-scalar aggregate that returns 0 when the table/column is absent
  # (old-schema project) instead of raising into the caller.
  private def self.sum_len(db : DB::Database, sql : String) : Int64
    db.scalar(sql).as(Int64)
  rescue
    0_i64
  end

  # Measure opens a project without migrating it, so an older one may lack a side table.
  private def self.table?(db : DB::Database, name : String) : Bool
    !db.query_one?("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?", name, as: Int32).nil?
  end

  # Intercept originals store the whole message as one BLOB: the request (V44) or the response
  # (V54). Split it at the same byte boundary as the ORIGINAL panes, including LF and mixed line
  # endings. `table` and `column` are one of those two fixed pairs, never caller input.
  private def self.each_intercept_body(db : DB::Database | DB::Connection, table : String, column : String, &) : Nil
    db.query_each("SELECT flow_id, #{column} FROM #{table}") do |row|
      id, raw = row.read(Int64, Bytes)
      head_size = Env.head_body_boundary(raw)
      yield id, head_size, raw.size - head_size if head_size < raw.size
    end
  end

  private def self.strip_intercept_bodies(conn : DB::Connection, table : String, column : String) : Nil
    # Finish the scan before updating its table. Retain only offsets until then.
    heads = [] of {Int64, Int32}
    each_intercept_body(conn, table, column) { |id, size, _| heads << {id, size} }
    heads.each do |(id, size)|
      conn.exec("UPDATE #{table} SET #{column} = substr(#{column}, 1, ?) WHERE flow_id = ?", size, id)
    end
  end

  # Recovery records the head plus the contiguous prefix of a crashed stream. Keep
  # its wire size while discarding its bytes, without assembling the whole body.
  private def self.strip_live_chunks(conn : DB::Connection) : Nil
    conn.query_each("SELECT DISTINCT flow_id FROM flow_live_chunks") do |row|
      id = row.read(Int64)
      size = 0_i64
      conn.query_each("SELECT off, length(bytes) FROM flow_live_chunks WHERE flow_id = ? ORDER BY off", id) do |chunk|
        offset, length = chunk.read(Int64, Int64)
        break unless offset == size
        size += length
      end
      if size > 0
        conn.exec("UPDATE flows SET response_size = COALESCE(length(response_head), 0) + ? WHERE id = ? AND #{PENDING_WHERE}", size, id)
      end
    end
    conn.exec("DELETE FROM flow_live_chunks")
  end

  # The picker holds no locks while the user considers the estimate. Check the
  # measured file again under both locks, before even opening it for migration.
  struct CompactSource
    CHANGED = "project changed — review compression again"

    def initialize(path : String, measured : File::Info? = nil)
      @db = File.info(path)
      raise Gori::Error.new(CHANGED) if measured && !measured.same_file?(@db)
      @wal = File.info?("#{Paths.real_file(path)}-wal")
    end

    def check!(path : String, *, deleting : Bool) : Nil
      current = File.info?(path)
      raise Gori::Error.new("project no longer exists") unless current
      # A failed VACUUM can follow a committed deletion. A retry may therefore
      # see a new revision, but must still target the same database file.
      return if !deleting && @db.same_file?(current)
      return if same_revision?(@db, current) && same_revision?(@wal, File.info?("#{Paths.real_file(path)}-wal"))
      raise Gori::Error.new(CHANGED)
    end

    private def same_revision?(before : File::Info?, after : File::Info?) : Bool
      return after.nil? unless before
      return false unless after
      before.same_file?(after) && before.size == after.size && before.modification_time == after.modification_time
    end
  end

  # Keep other project writers out across all the scans and the snapshot, but
  # release both locks before asking the user to confirm.
  def self.prepare_compact(path : String) : {CompactStats, CompactSource}?
    original = File.info(path)
    with_compact_locks(path) do
      stats = measure(path)
      # Closing the measurement connection can checkpoint the WAL.
      {stats, CompactSource.new(path, original)}
    end
  end

  # Strip the selected data and VACUUM. Returns the before/after on-disk sizes, or
  # nil when another live instance holds the capture lock (the project is being
  # captured into — compaction would race its writer). The DELETE step is atomic:
  # every deletion runs in one transaction; a failure there rolls it back and re-raises
  # so the caller can surface it (the file is left fully usable). VACUUM runs AFTER that
  # commit (it is illegal inside a transaction) and CANNOT be rolled back, so its failure
  # is caught and reported via CompactResult#vacuumed=false rather than re-raised — the
  # data is already gone, only the disk reclaim was skipped.
  def self.compact(path : String, plan : CompactPlan, *, source : CompactSource? = nil) : CompactResult?
    unless File.exists?(path)
      raise Gori::Error.new("project no longer exists") if source
      return nil
    end
    # Before the lock: there is no point serialising against a capturer for a file we are
    # about to refuse, and the refusal itself is what keeps the driver from leaking its
    # handle (see Store.refuse_non_database). Raised, not `nil` — `nil` means "another
    # instance is capturing", and the caller prints that as a different sentence.
    refuse_non_database(path)
    with_compact_locks(path) do
      source.try &.check!(path, deleting: plan.removes_data?)
      before = File.info(path).size
      db = DB.open(compact_url(path))
      begin
        # Bring an older project up to the current schema so the table/column
        # names below (issues/probe/repeater renames, repeater_id, truncated
        # flags) are guaranteed present — same as opening it would.
        Schema.migrate!(db)
        # IMMEDIATE, not `db.transaction` (deferred BEGIN). Compact holds the exclusive
        # open lock so a peer writer should not be here; if that lock degraded (best-effort
        # nil), a deferred upgrade is the #752 BUSY_SNAPSHOT path. IMMEDIATE takes the
        # write lock where `busy_timeout` applies, same as Store's writer and migrate!.
        db.using_connection do |conn|
          conn.exec("BEGIN IMMEDIATE")
          begin
            apply_plan(conn, plan)
            conn.exec("COMMIT")
          rescue ex
            conn.exec("ROLLBACK") rescue nil
            raise ex
          end
        end
        # VACUUM rewrites the whole file to reclaim freed pages; it is ILLEGAL
        # inside a transaction (see schema.cr) so it runs after the commit. The strip
        # is now durable, so a VACUUM failure (e.g. SQLITE_FULL — it needs ~db-size
        # scratch) must NOT re-raise as "compress failed": the data is already removed.
        failure = begin
          db.exec("VACUUM")
          nil
        rescue ex : SQLite3::Exception
          ex.code == LibSQLite3::Code::FULL.value ? VacuumFailure::DiskFull : VacuumFailure::Other
        rescue
          VacuumFailure::Other
        end
      ensure
        db.close
      end
      # VACUUM may recreate the -wal/-shm sidecars; re-tighten them to 0600.
      harden_permissions(path)
      CompactResult.new(before, File.info(path).size, failure)
    end
  end

  private def self.with_compact_locks(path : String, &)
    # Probe the SAME capture lock a live session would hold: keyed on the DB file for an
    # arbitrary `--db` database, or the legacy per-directory lock for the canonical registry
    # db — so compaction of a `--db` file being captured into is still correctly refused.
    lock = CaptureLock.try_at(Project.new("", path).capture_lock_path)
    return nil unless lock # another live instance is capturing into this project
    # And the other half of "in use", for the same reason `ProjectRegistry#delete` asks it: an MCP
    # server takes no capture lock and still writes into this database. Compaction is the MORE
    # destructive of the two — it runs `DELETE FROM fuzz_results/h2_frames/...` and rewrites the
    # whole file — so a peer holding it open must stop it just as a peer capturing does. Held
    # across the strip and the VACUUM, then released with the capture lock.
    begin
      open_guard = OpenLock.try_exclusive(path)
      return nil unless open_guard
      yield
    ensure
      open_guard.try &.close
      lock.close
    end
  end

  # Runs the chosen removals on `conn` inside the caller's transaction. Flow bodies are
  # emptied to X'' so their truncation flags still mean "captured but dropped"; nullable
  # fuzz captures become NULL because no equivalent truncation projection exists there.
  private def self.apply_plan(conn : DB::Connection, plan : CompactPlan) : Nil
    # A rewritten flow's pre-rule body is a second copy of that side's body: NULL reads as "the
    # stored body", which is the emptied one now.
    if plan.response_bodies
      conn.exec("UPDATE flows SET response_body = X'', response_body_truncated = 1 " \
                "WHERE LENGTH(response_body) > 0 OR id IN (SELECT flow_id FROM flow_live_chunks)")
      strip_live_chunks(conn)
      conn.exec("UPDATE rewrite_originals SET body = NULL WHERE side = 'response'")
      strip_intercept_bodies(conn, "intercept_response_originals", "response")
    end
    if plan.request_bodies
      conn.exec("UPDATE flows SET request_body = X'', request_body_truncated = 1 " \
                "WHERE request_body IS NOT NULL AND LENGTH(request_body) > 0")
      conn.exec("UPDATE rewrite_originals SET body = NULL WHERE side = 'request'")
      strip_intercept_bodies(conn, "intercept_originals", "request")
    end
    # Dropping a body drops what `body:` searches, so the FTS index has to go with it. Both
    # siblings already maintain it — `delete_flow_set` deletes the row's entry, `clear_flows`
    # issues `'delete-all'` — and only this path skipped it, so `body:secret` kept hitting a
    # flow whose body is gone AND that body's own trigram tokens (up to `FTS_INDEX_MAX` of
    # them) stayed in the file, which is the opposite of what compact is asked for.
    #
    # SCOPED to the rows whose bodies were actually emptied — `changes()` right after each
    # UPDATE, and the same `WHERE` re-expressed as the rows now carrying an empty blob with
    # the truncation flag set. A `'delete-all'` + blanket `fts_dirty = 1` was the first
    # version and was far too wide: the index holds HEAD text too (`flows_fts(req, resp)`),
    # so wiping it blinded `body:` and free-text search PROJECT-WIDE — including rows compact
    # never touched — until a drain that runs 32 rows per tick on the single writer fiber,
    # behind which live capture blocks and which `index_pending!` makes the first `body:`
    # query wait for. It also regrew the trigram index immediately after the VACUUM the
    # operator had just paid for. The two siblings delete precise rowids (`delete_flow_set`,
    # `prune_old_flows`) and only `clear_flows` wipes, because there nothing survives.
    if plan.response_bodies || plan.request_bodies
      conn.exec("DELETE FROM flows_fts WHERE rowid IN (SELECT id FROM flows WHERE #{emptied_where(plan)})")
      conn.exec("UPDATE flows SET fts_dirty = 1 WHERE #{emptied_where(plan)}")
    end
    if plan.h2_frames
      # The raw h2 frame log is a detail-view-only diagnostic; each flow rebuilds
      # from its own request_head/response_head, so dropping it loses no traffic.
      conn.exec("DELETE FROM h2_frames")
      conn.exec("DELETE FROM h2_connections")
    end
    if plan.ws_messages
      # Only CAPTURED ws frames (repeater_id IS NULL); WebSocket-Repeater output
      # (keyed by repeater_id) is user-authored workbench state and is spared.
      conn.exec("DELETE FROM ws_messages WHERE repeater_id IS NULL")
    end
    if plan.fuzz_bodies
      # Drop every captured request representation as one unit, including the post-rule wire
      # request. NULL is the honest nullable-column spelling for "not retained"; it also keeps
      # an intentionally captured empty BLOB distinct until the operator chooses compaction.
      conn.exec("UPDATE fuzz_results SET request = NULL, response_head = NULL, " \
                "response_body = NULL, wire = NULL " \
                "WHERE request IS NOT NULL OR response_head IS NOT NULL " \
                "OR response_body IS NOT NULL OR wire IS NOT NULL")
    end
    if keep = plan.keep_flows
      prune_old_flows(conn, keep)
    end
  end

  # Keep only the newest `keep` flows (by id, which is monotonic), cascading to
  # their ws messages, FTS rows and orphaned h2 frames/connections — the same
  # cascade the retention sweep (`prune`) uses, but with an explicit keep count.
  # The rows this plan just emptied: an empty blob with the truncation flag set is exactly
  # what the two UPDATEs above leave behind, and it is stable across a re-run (a second
  # compact re-selects the same rows and re-dirties them, which is harmless). Kept as one
  # expression so the FTS delete and the dirty flag can never select different rows.
  private def self.emptied_where(plan : CompactPlan) : String
    parts = [] of String
    parts << "(response_body IS NOT NULL AND LENGTH(response_body) = 0 AND response_body_truncated = 1)" if plan.response_bodies
    parts << "(request_body IS NOT NULL AND LENGTH(request_body) = 0 AND request_body_truncated = 1)" if plan.request_bodies
    parts.join(" OR ")
  end

  # The id of the OLDEST flow that survives keeping the newest `keep`, taken from the rows that
  # actually exist rather than from `MAX(id) - keep`. That arithmetic is "keep the newest N"
  # only on a gap-free id space, and gaps are ordinary: a `history delete`, an earlier compact,
  # a sweep. With 10 flows of which the operator hand-deleted 6 mid-history ones (ids 1, 2, 9,
  # 10 survive), `keep: 4` gave `cutoff = 6` and destroyed flows 1 and 2 — kept TWO of the
  # four it was asked for, out of a database that held exactly four. Irreversible loss in the
  # option whose whole promise is "keep only the newest `keep` flows". `measure` sizes the
  # prune with this same answer.
  private def self.prune_survivor(db : DB::Database | DB::Connection, keep : Int32) : Int64?
    return nil if keep <= 0
    db.query_one?("SELECT MIN(id) FROM (SELECT id FROM flows ORDER BY id DESC LIMIT ?)", keep, as: Int64?)
  end

  private def self.prune_old_flows(conn : DB::Connection, keep : Int32) : Nil
    survivor = prune_survivor(conn, keep)
    return unless survivor
    # Everything strictly below the oldest survivor goes; `<=` below is against `cutoff`.
    cutoff = survivor - 1
    return if cutoff <= 0
    delete_flows_through(conn, cutoff)
    # Connection-less frames, which neither statement above can select (they go through
    # `h2_connections`, and that row is the thing these frames lack). Same reap as `Store#prune`
    # — the two sweeps keep one definition of what is reclaimable.
    conn.exec("DELETE FROM h2_frames WHERE conn_id NOT IN (SELECT id FROM h2_connections)")
  end
end
