require "db"

module Gori
  class Store
    # --- issues ------------------------------------------------------------

    # Issue notes can arrive as arbitrary bytes through `--notes-file` or `--notes-stdin`.
    # SQLite stores the whole TEXT value, but crystal-sqlite3's String reader stops at NUL;
    # CAST keeps the read length-aware without changing existing rows or their storage class.
    private ISSUE_NOTES_COL   = "CAST(notes AS BLOB) AS notes"
    private ISSUE_ROW_COLUMNS = "id, created_at, updated_at, title, severity, host, flow_id, status, cvss"
    private ISSUE_COLUMNS     = "id, created_at, updated_at, title, severity, host, flow_id, #{ISSUE_NOTES_COL}, status, cvss"
    private ISSUE_ORDER       = "ORDER BY severity DESC, created_at DESC"

    # 0 == not persisted. Three callers guard on that, so the id must come from the
    # COMMITTED signal, not from the local the closure captured: the closure runs inside
    # the transaction, but the batch can still roll back afterwards (a COMMIT-time
    # SQLITE_FULL/IOERR, or an unrelated co-submitted write raising — writer_loop batches
    # up to BATCH_MAX ops from every fiber into one transaction). Returning the captured
    # id there handed out the rowid of an issue that does not exist, and the next issue
    # created is handed that same id — `sqlite_sequence` rolls back with the insert, so V40's
    # AUTOINCREMENT does not retire it — and silently adopts any entity_links written against it.
    #
    # `notes` defaults to the `''` this always wrote, so no existing caller changes. It is a
    # parameter at all for the create-with-a-body path (`gori run issues create --notes…`,
    # #1019): filed as part of the INSERT, an issue and its body arrive in one transaction,
    # where an insert-then-`update_issue` sequence can land its first half and lose the second.
    # Every surface that files with a body now rides this — the CLI (#1019), the TUI form
    # (#1019, see `Runner#create_issue_from_form`) and MCP `create_issue{notes:}` (#1076) —
    # because one transaction is the only shape where a peer reading the project between the
    # two writes cannot see a titled issue with no body.
    def insert_issue(title : String, severity : Severity, host : String?, flow_id : Int64?, cvss : String? = nil,
                     notes : String = "") : Int64
      issue_id = 0_i64
      cvss = canonical_cvss(cvss)
      ok = exec_task_ok ->(c : DB::Connection) {
        issue_id = insert_issue_in(c, title, severity, host, flow_id, cvss, notes)
        nil
      }
      ok ? issue_id : 0_i64
    end

    # The Issue a Probe finding is promoted to, opened in the one transaction that confirms the
    # finding. As two writes, a second gori promoting the same finding found it still open and
    # opened a second Issue, and so did a retry after the confirming write was lost. nil when the
    # finding is confirmed already or gone, 0 when nothing was written.
    def insert_issue_for_finding(finding_id : Int64, title : String, severity : Severity, host : String?,
                                 flow_id : Int64?, notes : String) : Int64?
      issue_id = nil.as(Int64?)
      ok = exec_task_ok ->(c : DB::Connection) {
        if c.exec("UPDATE probe_issues SET status = ?, last_seen = ? WHERE id = ? AND status <> ?",
             Status::Confirmed.value, now_us, finding_id, Status::Confirmed.value).rows_affected > 0
          issue_id = insert_issue_in(c, title, severity, host, flow_id, nil, notes)
        end
        nil
      }
      return 0_i64 unless ok
      bump_probe_generation
      issue_id
    end

    # The insert of `insert_issue`, run INSIDE a writer closure. Returns the issue's id.
    private def insert_issue_in(c : DB::Connection, title : String, severity : Severity, host : String?,
                                flow_id : Int64?, cvss : String?, notes : String) : Int64
      ts = now_us
      host = host.try(&.strip).presence
      c.exec("INSERT INTO issues (created_at, updated_at, title, severity, host, flow_id, notes, cvss) VALUES (?,?,?,?,?,?,?,?)",
        ts, ts, title, severity.value, host, flow_id, notes, cvss)
      # Capture the issue's own id BEFORE the entity_links insert below overwrites
      # last_insert_rowid: exec_task's generic reply reads it AFTER the closure, so with
      # a flow_id it would otherwise return the link row's id, not the issue's.
      issue_id = c.scalar("SELECT last_insert_rowid()").as(Int64)
      # The primary flow's `entity_links` row, in the SAME transaction as the issue. Not an
      # optimisation and not a convenience: the primary flow IS the issue's first related
      # row now — in the TUI card, the Markdown report, the JSON export and MCP — so a
      # `flow_id` with no link row is an issue whose own seed is missing from every list that
      # answers "what backs this". `Links.issue_links` synthesises the row for the pre-migration
      # and imported projects that can still hold one, but nothing this store writes may need it.
      if fid = flow_id
        c.exec(
          "INSERT OR IGNORE INTO entity_links (owner_kind, owner_id, ref_kind, ref_id, created_at) VALUES ('issue', ?, 'flow', ?, ?)",
          issue_id, fid, ts)
      end
      issue_id
    end

    # Returns whether the write committed (false = store busy/locked/closing). An empty
    # update (no fields supplied) is a no-op → true (nothing to persist, nothing failed).
    #
    # `host`/`flow_id` (#1686) are the singular's only: a new seed flow gets its `entity_links`
    # row in the same transaction, as `insert_issue` writes it, and the old seed's row stays
    # behind as an ordinary, now removable, link rather than vanishing from the evidence.
    def update_issue(id : Int64, *, title : String? = nil, severity : Severity? = nil,
                     notes : String? = nil, status : Status? = nil,
                     cvss : String? = nil, clear_cvss : Bool = false,
                     host : String? = nil, clear_host : Bool = false,
                     flow_id : Int64? = nil, clear_flow : Bool = false) : Bool
      update_issues([id], title: title, severity: severity, notes: notes, status: status,
        cvss: cvss, clear_cvss: clear_cvss, host: host, clear_host: clear_host,
        flow_id: flow_id, clear_flow: clear_flow)
    end

    enum IssueNotesStatus
      Committed
      Conflict
      Missing
      Busy
    end

    record IssueNotesWrite, status : IssueNotesStatus, current : String? = nil

    # Check the exact stored notes under the same writer transaction as the update. The
    # overwrite confirmation covers one observed peer value, and a deleted row cannot commit
    # a draft. The batch's commit is authoritative even when the UPDATE executed successfully.
    #
    # `wait` as in `exec_task_ok`: false answers `busy` at once.
    def save_issue_notes(id : Int64, text : String, *, expected : String,
                         overwrite : String? = nil, wait : Bool = true) : IssueNotesWrite
      result = IssueNotesWrite.new(:missing)
      committed = exec_task_ok ->(c : DB::Connection) {
        if bytes = c.query_one?("SELECT #{ISSUE_NOTES_COL} FROM issues WHERE id = ?", id, as: Bytes)
          current = String.new(bytes)
          if current == expected || current == overwrite
            c.exec("UPDATE issues SET notes = ?, updated_at = ? WHERE id = ?", text, now_us, id)
            result = IssueNotesWrite.new(:committed)
          else
            result = IssueNotesWrite.new(:conflict, current)
          end
        end
        nil
      }, wait: wait
      committed ? result : IssueNotesWrite.new(:busy)
    end

    # Batch form of update_issue — the Issues list's multi-select severity/status set. ONE
    # exec_task_ok, so re-triaging 12 marked issues costs one transaction and one fsync
    # instead of 12 (P6 — never stall the data path). A batch of one is byte-identical to
    # the singular form, which routes through here.
    #
    # `title`/`notes` are accepted for the singular's sake only: writing one title (or one
    # notes buffer) across N issues would overwrite each with another's text, so the two
    # batch verbs pass severity/status exclusively.
    #
    # The id list is CHUNKED (see ID_CHUNK). One `IN (?,?,…)` over the whole set is the
    # obvious form, but the placeholder count is bounded by SQLITE_MAX_VARIABLE_NUMBER — 999
    # on a SQLite built before 3.32 — and ⇧T over a filtered Issues list marks as many issues
    # as the filter shows. Past the limit the statement raises, exec_task_ok reports a failed
    # write, and re-triaging a large set simply never works. Every chunk runs inside the ONE
    # exec_task_ok, so the batch is still a single transaction and a single fsync.
    def update_issues(ids : Array(Int64), *, title : String? = nil, severity : Severity? = nil,
                      notes : String? = nil, status : Status? = nil,
                      cvss : String? = nil, clear_cvss : Bool = false,
                      host : String? = nil, clear_host : Bool = false,
                      flow_id : Int64? = nil, clear_flow : Bool = false) : Bool
      return true if ids.empty?
      sets = [] of String
      set_args = [] of DB::Any
      if t = title
        sets << "title = ?"; set_args << t
      end
      if s = severity
        sets << "severity = ?"; set_args << s.value
      end
      if n = notes
        sets << "notes = ?"; set_args << n
      end
      if st = status
        sets << "status = ?"; set_args << st.value
      end
      if clear_cvss
        sets << "cvss = NULL"
      elsif cv = canonical_cvss(cvss)
        sets << "cvss = ?"; set_args << cv
      end
      host, clear_host = resolve_host_update(host, clear_host)
      set_or_clear(sets, set_args, "host", host, clear_host)
      set_or_clear(sets, set_args, "flow_id", flow_id, clear_flow)
      return true if sets.empty?
      sets << "updated_at = ?"; set_args << now_us
      assignments = sets.join(", ")
      reseed = clear_flow || !flow_id.nil?
      exec_task_ok ->(c : DB::Connection) {
        link_seed_flows(c, ids, nil) if reseed
        ids.each_slice(ID_CHUNK) do |slice|
          args = set_args.dup
          slice.each { |id| args << id }
          c.exec("UPDATE issues SET #{assignments} WHERE id IN (#{Array.new(slice.size, "?").join(", ")})", args: args)
        end
        link_seed_flows(c, ids, flow_id) unless clear_flow
        nil
      }
    end

    # One nullable column of `update_issues`: `col = NULL` on a clear, `col = ?` for a value.
    private def set_or_clear(sets : Array(String), args : Array(DB::Any), col : String,
                             value : DB::Any, clear : Bool) : Nil
      if clear
        sets << "#{col} = NULL"
      elsif !value.nil?
        sets << "#{col} = ?"; args << value
      end
    end

    private def resolve_host_update(host : String?, clear_host : Bool) : {String?, Bool}
      if h = host
        stripped = h.strip
        stripped.empty? ? {nil, true} : {stripped, false}
      else
        {nil, clear_host}
      end
    end

    # A seed flow's link row, as `insert_issue` writes it (see its comment), and only for an
    # issue that exists, so a peer's delete cannot leave an orphan row behind. With `flow_id`
    # nil it links each issue's CURRENT seed instead — run before a reseed, so a seed that had
    # no row (`Links.issue_links` synthesised it) stays as evidence rather than vanishing.
    private def link_seed_flows(c : DB::Connection, ids : Array(Int64), flow_id : Int64?) : Nil
      ts = now_us
      ids.each do |id|
        c.exec("INSERT OR IGNORE INTO entity_links (owner_kind, owner_id, ref_kind, ref_id, created_at) " \
               "SELECT 'issue', id, 'flow', COALESCE(?, flow_id), ? FROM issues " \
               "WHERE id = ? AND COALESCE(?, flow_id) IS NOT NULL", flow_id, ts, id, flow_id)
      end
    end

    # Returns whether the write committed (false = store busy/locked/closing).
    def delete_issue(id : Int64) : Bool
      delete_issues([id])
    end

    # Batch form of delete_issue — the Issues list's multi-select delete. ONE exec_task_ok,
    # for the same reason delete_flows is one: 20 marked issues cost one transaction, and a
    # DELETE reports nothing through last_insert_rowid, so exec_task could not tell a commit
    # from a batch rolled back by an unrelated co-submitted write. The caller keeps its marks
    # on false — they are the only remaining handle on the set it asked to delete.
    def delete_issues(ids : Array(Int64)) : Bool
      return true if ids.empty?
      exec_task_ok ->(c : DB::Connection) {
        ids.each { |id| delete_issue_one(c, id) }
        nil
      }
    end

    # Every issue in the project, links and all — the Issues tab's ⇧X wipe. Returns whether
    # the write committed, like the two deletes above.
    #
    # The same two tables `delete_issue_one` touches, UNQUALIFIED, rather than a
    # `delete_issues(issues.map(&.id))`: that would read the whole list back through the
    # reader only to name in `IN (…)` chunks exactly the rows an unqualified DELETE already
    # covers — and it would race, wiping the set as it was READ while the confirm was open
    # rather than the set that is there when the operator says yes.
    #
    # `owner_kind = 'issue'` is the complete link cascade: `LinkOwnerKind` is Issue|Note and
    # an issue is never a `ref_kind`, so no row in the table points AT what this drops.
    #
    # Evidence membership goes with the Issues, but the immutable copies do not (#1039):
    # the project-wide Evidence tab keeps orphaned snapshots visible and deletable.
    def clear_issues : Bool
      exec_task_ok ->(c : DB::Connection) {
        c.exec("DELETE FROM entity_links WHERE owner_kind = 'issue'")
        c.exec("DELETE FROM evidence_issue_links")
        clear_issue_retest(c)
        c.exec("DELETE FROM issues")
        nil
      }
    end

    # One issue's cascade, on an OPEN connection (no transaction of its own) — the shared
    # body of the singular and batch deletes. Frozen evidence is unlinked, not deleted.
    private def delete_issue_one(c : DB::Connection, id : Int64) : Nil
      c.exec("DELETE FROM entity_links WHERE owner_kind = 'issue' AND owner_id = ?", id)
      c.exec("DELETE FROM evidence_issue_links WHERE issue_id = ?", id)
      # Retest steps and runs DO cascade (#1036), where frozen evidence does not: a run
      # summary is a statement about one issue's check and means nothing detached from it,
      # while a frozen exchange is bytes that outlive any filing.
      delete_issue_retest(c, id)
      c.exec("DELETE FROM issues WHERE id = ?", id)
    end

    # The stored form of an operator-supplied CVSS: the standard's own canonical spelling
    # where the value scores, the string as given where it does not.
    #
    # It normalises HERE, at the write, rather than in each of the three surfaces that
    # validate one — that is three places to forget, and the column is read back by the
    # Issues list, `cvss:` queries and every export, all of which print or key on the exact
    # bytes. A value that scores as nothing is kept verbatim on purpose: the surfaces already
    # refuse those at their boundary, so anything unscorable reaching here is legacy or
    # imported, and silently NULLing it would lose data this method was never asked to judge.
    private def canonical_cvss(cvss : String?) : String?
      c = cvss.try(&.strip).presence
      return nil unless c
      Cvss.canonical(c) || c
    end

    def issues : Array(Issue)
      list = [] of Issue
      @db.query("SELECT #{ISSUE_COLUMNS} FROM issues #{ISSUE_ORDER}") do |rs|
        rs.each { list << read_issue(rs) }
      end
      list
    end

    # Unlike a bounded page, an export can match the entire project. Read it
    # in one pass, placing notes last so rejected rows need no Bytes or String
    # copy of the writeup. The next SQLite row resets the column cursor.
    def issues(&) : Array(Issue)
      list = [] of Issue
      @db.query("SELECT #{ISSUE_ROW_COLUMNS}, #{ISSUE_NOTES_COL} FROM issues #{ISSUE_ORDER}") do |rs|
        rs.each do
          row = read_issue_row(rs)
          list << row.with_notes(String.new(rs.read(Bytes))) if yield row
        end
      end
      list
    end

    # Count and page share one snapshot even if another process edits the project.
    # The triage index supplies the order, so only this page needs the notes column.
    def issues_page(offset : Int32, limit : Int32) : {Array(Issue), Int32}
      @db.transaction do |tx|
        conn = tx.connection
        total = conn.scalar("SELECT COUNT(*) FROM issues").as(Int64).to_i
        page = [] of Issue
        conn.query("SELECT #{ISSUE_COLUMNS} FROM issues #{ISSUE_ORDER} LIMIT ? OFFSET ?", limit, offset) do |rs|
          rs.each { page << read_issue(rs) }
        end
        {page, total}
      end || raise DB::Error.new("Issue page read was rolled back")
    end

    # A filter can inspect every field except notes. Count all matches, but keep
    # and hydrate only IDs in the requested window, in their original order.
    def issues_page(offset : Int32, limit : Int32, &) : {Array(Issue), Int32}
      @db.transaction do |tx|
        conn = tx.connection
        total = 0
        ids = [] of Int64
        each_issue_row(conn) do |row|
          next unless yield row
          ids << row.id if total >= offset && ids.size < limit
          total += 1
        end
        {issues_by_id(conn, ids), total}
      end || raise DB::Error.new("Issue page read was rolled back")
    end

    private def issues_by_id(conn : DB::Connection, ids : Array(Int64)) : Array(Issue)
      by_id = {} of Int64 => Issue
      ids.each_slice(ID_CHUNK) do |slice|
        marks = Array.new(slice.size, "?").join(',')
        conn.query("SELECT #{ISSUE_COLUMNS} FROM issues WHERE id IN (#{marks})", args: slice) do |rs|
          rs.each do
            issue = read_issue(rs)
            by_id[issue.id] = issue
          end
        end
      end
      ids.map { |id| by_id[id] }
    end

    record IssueRelations, links : Array(EntityLink) = [] of EntityLink,
      evidence : Array(IssueEvidenceMeta) = [] of IssueEvidenceMeta

    # Read only the selected issues' links and evidence metadata. A chunk shares
    # one SQLite snapshot, released before the caller resolves links or renders.
    def each_issue_with_relations(issues : Array(Issue), &) : Nil
      issues.each_slice(ID_CHUNK) do |chunk|
        related = issue_relations(chunk.map(&.id))
        chunk.each { |issue| yield issue, related[issue.id] }
      end
    end

    private def issue_relations(ids : Array(Int64)) : Hash(Int64, IssueRelations)
      related = ids.to_h { |id| {id, IssueRelations.new} }
      marks = Array.new(ids.size, "?").join(',')
      @db.transaction do |tx|
        conn = tx.connection
        conn.query(<<-SQL, args: ids) do |rs|
          SELECT id, owner_kind, owner_id, ref_kind, ref_id, created_at FROM entity_links
          WHERE owner_kind = 'issue' AND owner_id IN (#{marks})
          ORDER BY owner_id, created_at, id
          SQL
          rs.each do
            if link = try_read_entity_link(rs)
              related[link.owner_id].links << link
            end
          end
        end
        # Read a shared copy once. Its full membership stays on the metadata
        # even when some of its issues are outside this chunk or filter.
        conn.query(<<-SQL, args: ids) do |rs|
          SELECT #{EVIDENCE_META_COLS} FROM issue_evidence
          WHERE id IN (SELECT evidence_id FROM evidence_issue_links WHERE issue_id IN (#{marks}))
          ORDER BY created_at, id
          SQL
          rs.each do
            if meta = try_read_evidence_meta(rs)
              meta.issue_ids.each { |id| related[id]?.try(&.evidence.push(meta)) }
            end
          end
        end
        related
      end || raise DB::Error.new("Issue metadata read was rolled back")
    end

    # `issues`, in the same order, without reading any notes out of the database.
    def issue_rows : Array(IssueRow)
      issue_rows { true }
    end

    def issue_rows(&) : Array(IssueRow)
      list = [] of IssueRow
      each_issue_row(@db) { |row| list << row if yield row }
      list
    end

    private def each_issue_row(db : DB::Database | DB::Connection, &) : Nil
      db.query("SELECT #{ISSUE_ROW_COLUMNS} FROM issues #{ISSUE_ORDER}") do |rs|
        rs.each { yield read_issue_row(rs) }
      end
    end

    private def read_issue_row(rs : DB::ResultSet) : IssueRow
      IssueRow.new(rs.read(Int64), rs.read(Int64), rs.read(Int64), rs.read(String),
        Severity.stored(rs.read(Int32)), rs.read(String?), rs.read(Int64?),
        Status.stored(rs.read(Int32)), rs.read(String?))
    end

    def get_issue(id : Int64) : Issue?
      @db.query("SELECT #{ISSUE_COLUMNS} FROM issues WHERE id = ?", id) do |rs|
        return read_issue(rs) if rs.move_next
      end
      nil
    end

    def count_issues : Int32
      @db.scalar("SELECT COUNT(*) FROM issues").as(Int64).to_i
    end

    def count_issues(&) : Int32
      total = 0
      each_issue_row(@db) { |row| total += 1 if yield row }
      total
    end

    # Issue count per Severity value (index 0=Info … 4=Critical) for the Project tab's
    # severity breakdown. Backed by idx_issues_severity.
    def issues_severity_counts : StaticArray(Int64, 5)
      severity_tally("SELECT severity, COUNT(*) FROM issues GROUP BY severity")
    end
  end
end
