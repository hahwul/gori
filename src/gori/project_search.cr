require "uri"
require "sqlite3"
require "./project"
require "./ql"
require "./store"
require "./store/query_control"
require "./store/scope_match"

# The one C entry point the search needs that neither the shard nor gori binds yet. Reopening
# is additive (see SafeRegexp, QueryControl).
lib LibSQLite3
  fun busy_timeout = sqlite3_busy_timeout(db : SQLite3, ms : Int32) : Int32
end

module Gori
  # Search the captured flows of MANY projects for one needle (#1229): "which engagement did I
  # see this token / host / endpoint in?". The project picker's `^F` is the surface; this is
  # the engine, so a CLI or MCP adapter can reuse it later without touching the TUI.
  #
  # THE CONSTRAINT everything below serves: a search must not write, migrate or lock any of
  # the databases it reads. That rules out `Store.open`, including `read_only: true` —
  # `Schema.migrate!` still migrates a STALE schema on that path, and a picker holding
  # hundreds of projects stamped at a dozen different versions would silently migrate every
  # one of them on the first keystroke, and refuse any written by a newer gori. So each
  # database is opened RAW and read-only through the C API, and the query touches only what
  # every schema version since V1 has, the `flows` core columns, plus whichever search index it
  # finds: `body_signatures` (V63) or the `flows_fts` before it. A stale or a
  # newer schema is searched exactly like a current one.
  #
  # Raw, not through crystal-sqlite3, because the shard hardcodes `READWRITE | CREATE` into
  # `sqlite3_open_v2` and ignores a `mode=ro` URL parameter — and a read-WRITE connection is
  # the thing that writes: closing the LAST connection to a database checkpoints its WAL into
  # the db file (see `Store.project_census`, which has to put mtimes back afterwards for that
  # reason). A `SQLITE_OPEN_READONLY` connection never checkpoints. Measured on macOS and
  # Linux: against a live writer and against a crashed project's uncheckpointed WAL, neither
  # the db file nor the `-wal` moves by a byte or a nanosecond. See `open_mode` for the one
  # shape where READONLY alone is not enough.
  #
  # Cooperative (P6): one project at a time, `Fiber.yield` between them, and the query's
  # progress handler is a `Store::QueryControl`, so a caller on another fiber can cancel a
  # search mid-query and the picker keeps painting while it runs.
  module ProjectSearch
    # Hits kept per project. The picker groups hits under their project, so this is how much
    # of one engagement a result list shows before the next project's header.
    DEFAULT_CAP = 20

    # How long one database may keep this search waiting on a lock. A WAL reader almost never
    # waits at all; this covers the rare recovery or checkpoint-restart. SHORT, because the
    # busy handler sleeps inside C without yielding, and the scheduler is single-threaded: the
    # wait stalls the picker's render loop with it. A project still busy after this is listed
    # as skipped, never waited out.
    BUSY_TIMEOUT_MS = 100

    # A needle shorter than this is looked for in host and path only: no index narrows it, and
    # reading every body of every project for two letters is not what anyone typed them for.
    BODY_MIN_CHARS = 3

    # Which half of a flow the needle was found in. `Url` wins when both did.
    enum Match
      Url
      Body
    end

    # One matching flow, as much of it as a result row draws.
    record Hit, flow_id : Int64, created_at : Int64, method : String, host : String,
      target : String, status : Int32?, state : Store::FlowState?, match : Match

    # What searching one project produced. `skipped` is set, with the reason, when the
    # database could not be searched at all (missing, unreadable, busy, not a gori project);
    # `truncated` means more flows matched than `hits` holds.
    record Result, project : Project, hits : Array(Hit), skipped : String? = nil,
      truncated : Bool = false do
      def skipped? : Bool
        !skipped.nil?
      end
    end

    # The needle as it will be searched, or nil when there is nothing to search for. Control
    # characters are stripped (no LIKE pattern carries a NUL safely; History's `body:` drops such a term
    # instead, but a typed search box has no `analyze` to report one) — and a needle made ONLY
    # of them must be nil, not "": an empty LIKE pattern is `%%`, which matches every flow.
    def self.needle(raw : String) : String?
      raw.delete(&.control?).strip.presence
    end

    # Whether bodies are searched for `needle` at all (see BODY_MIN_CHARS). Said up front by the
    # picker, rather than discovered as silence.
    def self.body_searchable?(needle : String) : Bool
      needle.size >= BODY_MIN_CHARS
    end

    # The picker keeps this for one open overlay. A longer plain literal can only
    # narrow a search that already included bodies. Don't infer that for changed
    # folding, encoded spellings, or a transition from URL-only to body search.
    # Only file metadata for misses survives. No hits, statements or open files.
    class MissCache
      @prefix : String?
      @files = {} of String => File::Info

      def for_query(needle : String) : Hash(String, File::Info)?
        prefix = @prefix
        @prefix = eligible?(needle) ? needle : nil
        unless @prefix && prefix && needle.bytesize > prefix.bytesize && needle.starts_with?(prefix)
          @files = {} of String => File::Info
        end
        @files if @prefix
      end

      private def eligible?(needle : String) : Bool
        # A pasted term can exceed SQLite's 50,000-byte LIKE limit. Preserve
        # its error even if every byte needs escaping between the two % signs.
        needle.bytesize <= (50_000 - 2) // 2 && ProjectSearch.body_searchable?(needle) &&
          needle.each_char.none? { |c| Spelling.encoded?(c) }
      end
    end

    # Search `projects` in order, yielding one Result each. Returns true when every project
    # was searched, false when `control` cancelled the run first — a cancelled project yields
    # nothing, not a "skipped" result, since nothing is wrong with it.
    def self.run(projects : Array(Project), raw_needle : String, *, cap : Int32 = DEFAULT_CAP,
                 control : Store::QueryControl = Store::QueryControl.new, cache : MissCache? = nil,
                 & : Result ->) : Bool
      return true unless needle = needle(raw_needle)
      return false if control.cancelled?
      query = Query.new(needle, cap, cache.try(&.for_query(needle)))
      projects.each do |project|
        result = search(project, query, control)
        return false unless result
        yield result
        # Between projects, not only inside a query: opening a database is most of what this
        # costs (a few hundred microseconds each, measured over ~900 projects), and none of it
        # reaches the progress handler.
        Fiber.yield
      end
      !control.cancelled?
    end

    # One project, or nil when cancelled. A database that changed under an `immutable` read gets
    # ONE retry through a fresh `open_mode` decision, which by then will usually have seen the
    # `-wal` the writer created.
    def self.search(project : Project, needle : String, cap : Int32 = DEFAULT_CAP,
                    control : Store::QueryControl = Store::QueryControl.new) : Result?
      search(project, Query.new(needle, cap), control)
    end

    private def self.search(project : Project, query : Query, control : Store::QueryControl) : Result?
      attempt = 0
      loop do
        return nil if control.cancelled?
        attempt += 1
        outcome = search_once(project, query, control)
        return outcome unless outcome.is_a?(Retry)
        return Result.new(project, [] of Hit, skipped: outcome.reason) if attempt >= 2
      end
    end

    # A read the caller should repeat once, and why to report it if the repeat fails too.
    private record Retry, reason : String

    private def self.search_once(project : Project, query : Query,
                                 control : Store::QueryControl) : (Result | Retry)?
      path = project.db_path
      source = inspect_file(path)
      return skipped(project, source) if source.is_a?(String)
      return skipped(project, "negative hit limit") if query.cap < 0
      outcome = if source.unchanged?(query.misses.try(&.delete(path)))
                  Result.new(project, [] of Hit)
                else
                  read(project, source.mode, query, control)
                end
      return nil unless outcome
      return nil if control.cancelled?
      # `immutable` promised SQLite the file would not change, and a checkpoint that landed
      # mid-read breaks that promise: the rows may be torn, or the read may have FAILED on a
      # page it tore (`database is corrupt`). Nothing on disk is harmed (this connection cannot
      # write), so either answer is thrown away and the read done again.
      return Retry.new(outcome.is_a?(String) ? outcome : "changed while it was being searched") if source.changed?(path)
      return skipped(project, outcome) if outcome.is_a?(String)
      source.stamp.try { |info| query.remember_miss(path, info, outcome) }
      outcome
    end

    # One open, query and close: the Result, why the database could not be read, or nil when the
    # search was cancelled.
    private def self.read(project : Project, mode : Symbol, query : Query,
                          control : Store::QueryControl) : (Result | String)?
      handle, rc = Handle.open(project.db_path, immutable: mode == :immutable)
      handle && rc == 0 ? execute(project, handle, query, control) : Handle.describe(rc, handle)
    rescue Cancelled
      nil
    rescue ex
      # A `Failure` is the expected shape; anything else is still ONE database's problem, and is
      # reported against it rather than ending the search of every project after it.
      control.cancelled? ? nil : (ex.message || "cannot be searched")
    ensure
      handle.try(&.close)
    end

    private def self.skipped(project : Project, reason : String?) : Result
      Result.new(project, [] of Hit, skipped: reason || "cannot be searched")
    end

    # Only a closed WAL database has a stamp. Check it on both sides of a
    # cached read too, including replacement by an equally sized, dated file.
    private record Source, mode : Symbol, stamp : File::Info? = nil do
      def unchanged?(other : File::Info?) : Bool
        return false unless (info = stamp) && other
        info.same_file?(other) && info.size == other.size && info.modification_time == other.modification_time
      end

      def changed?(path : String) : Bool
        return false unless stamp
        !unchanged?(File.info?(path)) || File.exists?("#{path}-wal")
      rescue File::Error
        true
      end
    end

    # How to open `path` without writing anything, or why it cannot be searched.
    #
    # `:read_only` is a plain `SQLITE_OPEN_READONLY` connection. It is WAL-coherent — it sees
    # a live capture's newest rows — and never checkpoints. What it can still create is the
    # `-shm` index, when a crashed session left a `-wal` but no `-shm`; `Project#last_modified`
    # never reads `-shm`, and it is scratch SQLite rebuilds from the `-wal` anyway.
    #
    # `:immutable` is the exception, for a WAL-mode database with NO `-wal` beside it — the
    # normal state of a cleanly closed project on Linux. There a READONLY connection is not a
    # reader at all: on Linux it CREATES a fresh `-wal` (and `-shm`) and leaves them behind,
    # and a `-wal` stamped "now" is what `Project#last_modified` sorts every project list by,
    # so one search would have reordered the picker around it. (macOS's system SQLite refuses
    # the open instead.) With no `-wal`, the db file IS the whole database, and the
    # `immutable=1` URI reads it with no locks and no sidecar files. Decided from the file
    # header rather than from a failed open, so SQLite is never given the chance to create one.
    #
    # The header is read here anyway, which is also what keeps a FIFO from ever reaching
    # `open(2)`: it would block this fiber, and the picker with it, waiting for a writer.
    def self.open_mode(path : String) : Symbol | String
      source = inspect_file(path)
      source.is_a?(String) ? source : source.mode
    end

    private def self.inspect_file(path : String) : Source | String
      return "no database file" unless info = File.info?(path)
      return "not a regular file" unless info.file?
      return "empty database file" if info.size.zero?
      # A single small read. Avoid a 32 KiB input buffer for every project.
      header = uninitialized UInt8[HEADER_SIZE]
      File.open(path, "rb") do |file|
        file.read_buffering = false
        return NOT_A_DATABASE unless file.read_fully?(header.to_slice)
      end
      return NOT_A_DATABASE unless header.to_slice[0, Store::SQLITE_MAGIC.size] == Store::SQLITE_MAGIC
      # Bytes 18/19: write/read versions, 2 = WAL. Either one counts.
      wal_mode = header[18] == 2 || header[19] == 2
      return Source.new(:read_only) if !wal_mode || File.exists?(wal_path(path))
      Source.new(:immutable, info)
    rescue ex : IO::Error # File::Error included: an unstatable path is an unreadable one
      "unreadable (#{ex.os_error.try(&.message) || ex.message})"
    end

    # The SQLite database header is 100 bytes; everything `open_mode` needs is in it.
    HEADER_SIZE = 100

    # The phrase `Store.refuse_non_database` gives the same file, so a project reads the same way
    # in the picker's skipped list as on every other surface that refuses to open it.
    NOT_A_DATABASE = "not a valid SQLite database (wrong file header)"

    private def self.wal_path(path : String) : String
      "#{path}-wal"
    end

    # The columns the queries read. Every one of them is in V1's `flows`, which no migration
    # has dropped, so a database missing one is not a gori project at all. (`fts_dirty`, V4, is
    # read only where it exists.)
    CORE_COLUMNS = %w[id created_at method host target status state request_head request_body
      response_head response_body content_type]

    # The schema whose signatures hold every `Spelling` a needle is matched in. V63's do not, so a
    # project last opened by that build is read body by body.
    SIGNATURES_SINCE = 64

    # What every query selects first, in the order `hit_at` reads it.
    HIT_COLUMNS = "id, created_at, method, host, target, status, state"

    # One needle can visit hundreds of identical schemas. Build its patterns, signature
    # lookup, SQL and bindings once per variant. Statements and handles stay local to
    # the database, including on a retry.
    private class Query
      getter cap : Int32
      getter misses : Hash(String, File::Info)?
      @stable_before = Time.utc - 2.seconds
      @statements = {} of Symbol => QL::SqlTerm

      def initialize(@needle : String, @cap : Int32, @misses : Hash(String, File::Info)? = nil)
        @bodies = ProjectSearch.body_searchable?(@needle)
      end

      # A coarse filesystem clock can stamp two successive writes alike. Wait
      # for the timestamp to age before trusting it, as Settings does on reload.
      def remember_miss(path : String, info : File::Info, result : Result) : Nil
        return unless files = @misses
        return unless result.hits.empty? && !result.truncated
        files[path] = info if info.modification_time < @stable_before
      end

      def statement(handle : Handle, dirty : Bool) : QL::SqlTerm
        kind = variant(handle, dirty)
        @statements[kind] ||= build(kind)
      end

      private def variant(handle : Handle, dirty : Bool) : Symbol
        return :url unless @bodies
        if handle.table?("body_signatures")
          return handle.user_version >= SIGNATURES_SINCE ? :indexed : :scan
        end
        return :scan unless handle.table?("flows_fts")
        dirty ? :fts_dirty : :fts
      end

      # A legacy trigram table covers the first 8 KiB of uncompressed text.
      # Rows it had not reached (fts_dirty) still need a direct read.
      private def body_cond(kind : Symbol) : QL::SqlTerm?
        return nil if kind == :url
        return QL.body_text_cond(@needle, indexed: false) if kind.in?(:indexed, :scan)
        phrase = %("#{@needle.gsub('"', %(""))}")
        found = "id IN (SELECT rowid FROM flows_fts WHERE flows_fts MATCH ?)"
        return {found, [phrase] of DB::Any} if kind == :fts
        return nil unless read = QL.body_text_cond(@needle, indexed: false)
        {"(CASE WHEN fts_dirty = 0 THEN #{found} ELSE #{read[0]} END)", [phrase] of DB::Any + read[1]}
      end

      # Check the signature outside the exact QL predicate. This lets SQLite
      # scan idx_flows_list in id order without touching the much wider flows
      # rows. Only possible matches need a primary-key probe into the bodies.
      # A missing signature joins as NULL, which gori_body_maybe accepts, just
      # like a pending one. See bench/project_search_bench.cr --first.
      private def lookup(kind : Symbol) : Bytes?
        return unless kind == :indexed
        Store::BodySignature.lookup([@needle], binary: false, spelled: true)
      end

      # Plain words share one pattern. SQLite checks the ESCAPE argument on
      # every LIKE call, twice per row. Keep the full predicates for literal
      # underscores, encoded spellings and Unicode folding.
      private def url_cond : QL::SqlTerm
        if @needle.each_char.none? { |c| c == '_' || Spelling.encoded?(c) }
          pattern = QL.like(@needle)
          return {"(host LIKE ? OR target LIKE ?)", [pattern, pattern] of DB::Any}
        end
        host, args = QL.contains_cond("host", @needle)
        target, target_args = QL.url_text_cond("target", @needle)
        {"(#{host} OR #{target})", args.concat(target_args)}
      end

      # Walk newest first, one past the cap so exactly cap matches never
      # reports a truncated list.
      private def build(kind : Symbol) : QL::SqlTerm
        url, args = url_cond
        from = "flows"
        where = url
        tag = "1"
        if body = body_cond(kind)
          tag = url
          args = args + args
          test = body[0]
          if key = lookup(kind)
            from = "flows LEFT JOIN (SELECT flow_id, sig FROM body_signatures) AS s ON s.flow_id = flows.id"
            test = "(CASE WHEN gori_body_maybe(s.sig, ?) " \
                   "THEN EXISTS (SELECT 1 FROM flows AS detail WHERE detail.id = flows.id AND #{test}) ELSE 0 END)"
            args << key
          end
          where = "#{url} OR #{test}"
          args.concat(body[1])
        end
        args << @cap.to_i64 + 1
        {"SELECT #{HIT_COLUMNS}, #{tag} FROM #{from} WHERE #{where} ORDER BY id DESC LIMIT ?", args}
      end
    end

    # Refuses a database that is not a gori project; answers whether it has `fts_dirty` (V4+).
    private def self.check_schema(handle : Handle) : Bool
      columns = handle.column_names("flows")
      raise Failure.new("no flows table (not a gori project)") if columns.empty?
      if missing = CORE_COLUMNS.find { |c| !columns.includes?(c) }
        raise Failure.new("flows has no #{missing} column (not a gori project)")
      end
      columns.includes?("fts_dirty")
    end

    private def self.execute(project : Project, handle : Handle, query : Query,
                             control : Store::QueryControl) : Result
      handle.guard(control)
      sql, args = query.statement(handle, check_schema(handle))
      hits = [] of Hit
      truncated = false
      handle.each_row(sql, args, control) do |row|
        if hits.size == query.cap
          truncated = true
          break
        end
        hits << hit_at(row, row.int64(7) != 0 ? Match::Url : Match::Body)
      end
      Result.new(project, hits, truncated: truncated)
    end

    private def self.hit_at(row : Row, match : Match) : Hit
      Hit.new(flow_id: row.int64(0), created_at: row.int64(1), method: row.text(2),
        host: row.text(3), target: row.text(4), status: row.int32?(5),
        state: Store::FlowState.from_value?(row.int64(6).to_i32!), match: match)
    end

    # The search was cancelled mid-query: not a failure, and never reported as one.
    class Cancelled < Exception
    end

    # This database cannot be searched; the message is the reason the picker lists.
    class Failure < Exception
    end

    # One read-only SQLite connection driven through the C API (see the module comment for
    # why not the shard). Statements are finalized in `ensure` on every path — an
    # unfinalized statement keeps the database's fd open after `close`, and a search opens
    # one database per registered project.
    private class Handle
      def initialize(@db : LibSQLite3::SQLite3)
      end

      # `{handle, rc}`. The handle can be non-nil with rc != 0 — SQLite hands back a
      # connection to report the error through — and must still be closed.
      def self.open(path : String, *, immutable : Bool) : {Handle?, Int32}
        flags = SQLite3::Flag::READONLY
        name = path
        if immutable
          # A URI, since `immutable` is only spelled that way. Percent-encoded, so a `?`, `#`
          # or `%` in a path cannot end the filename early and turn into a parameter. A Windows
          # path is spelled `/C:/…`: SQLite reads anything before that first `/` as the authority.
          flags |= SQLite3::Flag::URI
          abs = Path[File.expand_path(path)].to_posix(mappings: false).to_s
          abs = "/#{abs}" unless abs.starts_with?('/')
          name = "file://#{URI.encode_path(abs)}?immutable=1"
        end
        rc = LibSQLite3.open_v2(name, out db, flags, nil)
        {db.null? ? nil : new(db), rc}
      end

      # Why an open or a statement failed, in the words the picker lists.
      def self.describe(rc : Int32, handle : Handle?) : String
        case rc & 0xff
        when LibSQLite3::Code::BUSY.value, LibSQLite3::Code::LOCKED.value
          "busy (another process holds a lock)"
        when LibSQLite3::Code::NOTADB.value   then NOT_A_DATABASE
        when LibSQLite3::Code::CORRUPT.value  then "database is corrupt"
        when LibSQLite3::Code::CANTOPEN.value then "cannot be opened"
        when LibSQLite3::Code::PERM.value, LibSQLite3::Code::AUTH.value
          "permission denied"
        else
          handle.try(&.errmsg) || "SQLite error #{rc}"
        end
      end

      def errmsg : String
        String.new(LibSQLite3.errmsg(@db))
      end

      # Everything a connection needs before its first query: the busy budget, a second
      # guard against writing (`query_only` refuses a write statement even if one were ever
      # built here), the functions the conditions call, and
      # the cancellation hook. The `Box` is held in an ivar because SQLite keeps only the raw
      # pointer; it is released in `close`, AFTER the handler is cleared.
      def guard(control : Store::QueryControl) : Nil
        LibSQLite3.busy_timeout(@db, BUSY_TIMEOUT_MS)
        exec("PRAGMA query_only = 1")
        SafeRegexp.install_fn(@db)
        ScopeMatch.install(@db)
        Store::BodyMatchFn.install(@db)
        box = Box.box(control)
        @control_box = box
        LibSQLite3.progress_handler(@db, Store::QueryControl::STEPS, Store::QueryControl::CALLBACK, box)
        @control = control
      end

      @control_box : Pointer(Void)?
      @control : Store::QueryControl?

      def exec(sql : String) : Nil
        each_row(sql, [] of DB::Any, @control) { }
      end

      def column_names(table : String) : Array(String)
        names = [] of String
        each_row("SELECT name FROM pragma_table_info(?)", [table] of DB::Any, @control) do |row|
          names << row.text(0)
        end
        names
      end

      def table?(name : String) : Bool
        found = false
        each_row("SELECT 1 FROM sqlite_master WHERE name = ? AND type = 'table'", [name] of DB::Any,
          @control) { found = true }
        found
      end

      def user_version : Int64
        version = 0_i64
        each_row("PRAGMA user_version", [] of DB::Any, @control) { |row| version = row.int64(0) }
        version
      end

      # Run `sql` with `args` bound in order, yielding each row. Raises Cancelled when the
      # progress handler interrupted it, Failure on any other error.
      def each_row(sql : String, args : Array(DB::Any), control : Store::QueryControl?,
                   & : Row ->) : Nil
        rc = LibSQLite3.prepare_v2(@db, sql, sql.bytesize, out stmt, nil)
        raise failure(rc) unless rc == LibSQLite3::Code::OKAY.value
        begin
          args.each_with_index { |arg, i| bind(stmt, i + 1, arg) }
          row = Row.new(stmt)
          loop do
            rc = LibSQLite3.step(stmt)
            break if rc == LibSQLite3::Code::DONE.value
            raise failure(rc, control) unless rc == LibSQLite3::Code::ROW.value
            yield row
          end
        ensure
          LibSQLite3.finalize(stmt)
        end
      end

      private def failure(rc : Int32, control : Store::QueryControl? = nil) : Exception
        return Cancelled.new("search cancelled") if rc & 0xff == LibSQLite3::Code::INTERRUPT.value && control.try(&.cancelled?)
        Failure.new(Handle.describe(rc, self))
      end

      # SQLITE_STATIC (a nil destructor), as the shard binds: SQLite reads the bytes in place,
      # and `args` — which holds every one of them — outlives the statement.
      private def bind(stmt : LibSQLite3::Statement, idx : Int32, arg : DB::Any) : Nil
        rc = case arg
             when String then LibSQLite3.bind_text(stmt, idx, arg, arg.bytesize, nil)
             when Int64  then LibSQLite3.bind_int64(stmt, idx, arg)
             when Int32  then LibSQLite3.bind_int64(stmt, idx, arg.to_i64)
             when Bytes  then LibSQLite3.bind_blob(stmt, idx, arg, arg.size, nil)
             when Nil    then LibSQLite3.bind_null(stmt, idx)
             else             raise Failure.new("unsupported query argument #{arg.class}")
             end
        raise failure(rc) unless rc == LibSQLite3::Code::OKAY.value
      end

      def close : Nil
        if @control_box
          LibSQLite3.progress_handler(@db, 0, Store::QueryControl::CALLBACK, Pointer(Void).null)
          @control_box = nil
        end
        rc = LibSQLite3.close(@db)
        # Every statement is finalized before this runs, so BUSY here would mean one leaked —
        # and with it the database's descriptor. Said in gori.log rather than swallowed.
        ::Log.warn { "project search: closing a database returned #{rc}" } unless rc == LibSQLite3::Code::OKAY.value
      end
    end

    # The current row of a stepping statement.
    private struct Row
      def initialize(@stmt : LibSQLite3::Statement)
      end

      def int64(col : Int32) : Int64
        LibSQLite3.column_int64(@stmt, col)
      end

      def int32?(col : Int32) : Int32?
        return nil if LibSQLite3.column_type(@stmt, col).null?
        LibSQLite3.column_int64(@stmt, col).to_i32!
      end

      def text?(col : Int32) : String?
        LibSQLite3.column_type(@stmt, col).null? ? nil : text(col)
      end

      # A BLOB column, COPIED: the pointer SQLite hands back is valid only until the next step.
      # `column_blob` before `column_bytes`, the order SQLite documents.
      def bytes?(col : Int32) : Bytes?
        return nil if LibSQLite3.column_type(@stmt, col).null?
        ptr = LibSQLite3.column_blob(@stmt, col)
        len = LibSQLite3.column_bytes(@stmt, col)
        ptr.null? || len <= 0 ? Bytes.empty : Slice.new(ptr, len).dup
      end

      def bytes(col : Int32) : Bytes
        bytes?(col) || Bytes.empty
      end

      # A TEXT column by its true byte length (an embedded NUL does not end it), scrubbed: a
      # captured target is bytes a peer chose, not guaranteed UTF-8.
      def text(col : Int32) : String
        ptr = LibSQLite3.column_text(@stmt, col)
        len = LibSQLite3.column_bytes(@stmt, col)
        ptr.null? || len <= 0 ? "" : String.new(ptr, len).scrub
      end
    end
  end
end
