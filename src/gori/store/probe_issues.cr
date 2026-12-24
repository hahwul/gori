require "db"

module Gori
  class Store
    # --- probe scan issues (V20) ---------------------------------------------

    # Cap on distinct affected URLs kept per grouped issue (newest accumulate; once full,
    # further hits still bump hit_count but the URL list stops growing).
    PROBE_AFFECTED_CAP = 50
    # Cap on distinct evidence labels accumulated per issue group (see merge_evidence).
    PROBE_EVIDENCE_CAP = 12

    # How the evidence of a finding settled by a confirm check opens (`settle_probe_issue`). It
    # names the origin, because a finding covers a whole host and the check one port of it.
    SETTLED_OPENING = "confirm check on "

    def self.settled_evidence(url : String) : String
      "#{SETTLED_OPENING}#{url.split('/', 4).first(3).join('/')}: "
    end

    PROBE_COLS = "id, code, category, host, title, severity, status, hit_count, affected, " \
                 "sample_flow_id, evidence, first_seen, last_seen, sample_repeater_id, proof_flow_id"

    # PROBE_COLS with `affected` replaced by its element count — the `ProbeIssueRow` shape.
    # Guarded so a row whose JSON will not parse counts 0 (what `parse_affected` answers for it)
    # instead of `json_array_length` raising and failing the whole list read. One knowing
    # difference: a well-formed array of NON-strings (never written by gori — a foreign or
    # corrupt row) counts its elements, where the full parse answers []. Checking every element's
    # type in SQL tripled the read's cost to cover a row nothing produces.
    PROBE_ROW_COLS = "id, code, category, host, title, severity, status, hit_count, " \
                     "CASE WHEN json_valid(affected) AND json_type(affected) = 'array' " \
                     "THEN json_array_length(affected) ELSE 0 END, " \
                     "sample_flow_id, evidence, first_seen, last_seen, sample_repeater_id, proof_flow_id"

    # Group-merge upsert keyed by (code, host): a read-modify-write run INSIDE the writer
    # closure (atomic — the writer is the only writer), which a plain ON CONFLICT can't do
    # because it must dedup+cap the affected-URL JSON and raise severity to the max seen.
    # No-op when (code, host) is in probe_suppressions (hard-deleted this project).
    def upsert_probe_issue(d : Probe::Detection) : Nil
      upsert_probe_issues(StaticArray[d])
      nil
    end

    # The same upsert for a whole scan's worth of detections, in ONE writer round-trip.
    #
    # `exec_task` sends the closure and then BLOCKS on the reply, so N sequential calls are N
    # separate writer batches and N separate commits — `BATCH_MAX` cannot coalesce a caller that
    # waits. One captured page emits 8-15 detections, so the passive path was paying 8-15 commits
    # (and 16-30 SELECTs) for one flow.
    #
    # This replays the SAME statements in the SAME order inside one transaction rather than
    # folding the detections first. Folding is the tempting version and it is wrong here:
    # `merge_evidence` treats `incoming` as ONE label (`parts.includes?(incoming)`), so handing it
    # an already-", "-joined string appends the whole blob as a single label — visible corruption
    # on every ACCUMULATING_EVIDENCE_CODES entry. The Group parity specs would not catch it
    # either; they cover a batch applied to an EMPTY store, not composition against a row that
    # already exists. Replaying verbatim needs no such argument: it is identical by construction.
    #
    # `probe_generation` bumps once per batch instead of once per detection, which is also what
    # the Probe tab wants — see the repaint-rate note at tui/runner.cr.
    #
    # Answers whether the batch COMMITTED (true for an empty one): the live Analyzer ignores it,
    # but a headless `probe_scan{persist}` reports it, since "persisted" over a rolled-back
    # batch would send an agent to triage rows that are not there.
    def upsert_probe_issues(ds : Indexable(Probe::Detection)) : Bool
      return true if ds.empty?
      # One timestamp for the batch: these detections are one observation of one flow, and
      # spreading now_us across them would only add microseconds of skew to first/last_seen.
      ts = now_us
      wrote = false
      run = ->(c : DB::Connection) {
        ds.each { |d| wrote = true if upsert_probe_issue_in(c, d, ts) }
        nil
      }
      ok = exec_task_ok(run, background: true)
      bump_probe_generation if wrote && ok # after commit (exec_task_ok blocks until the writer replies)
      ok
    end

    # Would a proof for this (code, host) be kept: no row yet, a row without one, or a more
    # severe observation (`upsert_probe_issue_in`'s rule). False for a suppressed pair. Asked
    # before the proving flow is written, so a rescan adds none.
    def probe_proof_wanted?(code : String, host : String, severity : Severity, url : String) : Bool
      return false if @db.query_one?("SELECT 1 FROM probe_suppressions WHERE code = ? AND host = ?",
                        code, host, as: Int64)
      row = @db.query_one?("SELECT severity, proof_flow_id, evidence FROM probe_issues WHERE code = ? AND host = ?",
        code, host, as: {Int32, Int64?, String?})
      row.nil? || row[1].nil? || raises_severity?(severity, url, row[0], row[2])
    end

    # A finding the confirm check settled keeps its severity: the lead that comes in again is what
    # that check measured, and it may have settled the finding lower.
    private def raises_severity?(severity : Severity, url : String, stored : Int32, evidence : String?) : Bool
      severity.value > stored && !evidence.try(&.starts_with?(Store.settled_evidence(url)))
    end

    # The first sample stays, except that a lead from another port which raises a settled finding
    # brings its own: the check never looked there.
    private def kept_evidence(stored : String?, incoming : String?, raises : Bool) : String?
      return incoming if stored.nil?
      raises && stored.starts_with?(SETTLED_OPENING) ? incoming || stored : stored
    end

    # One detection's group-merge, run INSIDE a writer closure. False when (code, host) is
    # suppressed, so nothing was written. Shared with `promote_probe_oast`, which has to claim
    # a probe and write its finding in the same transaction.
    private def upsert_probe_issue_in(c : DB::Connection, d : Probe::Detection, ts : Int64) : Bool
      return false if c.query_one?("SELECT 1 FROM probe_suppressions WHERE code = ? AND host = ?",
                        d.code, d.host, as: Int64)
      existing = c.query_one?(
        "SELECT id, affected, severity, evidence, title, proof_flow_id FROM probe_issues WHERE code = ? AND host = ?",
        d.code, d.host, as: {Int64, String, Int32, String?, String, Int64?})
      if existing
        id, aff_json, sev, prev_evidence, prev_title, prev_proof = existing
        new_aff = merged_affected(d.code, d.host, aff_json, d.url)
        raises = raises_severity?(d.severity, d.url, sev, prev_evidence)
        new_sev = raises ? d.severity.value : sev
        # Keep the title in sync with the highest-severity observation: a code whose title
        # is severity-dependent (reflected_param: HTML ⇒ Medium "Reflected parameter" vs
        # non-HTML ⇒ Low "…(non-HTML context)") must not show an escalated badge next to the
        # lower-severity title. Adopt the incoming title only when it RAISES severity; for
        # fixed-title codes (the vast majority) this is a no-op.
        new_title = raises ? d.title : prev_title
        # For the type-labeled infoleak codes, accumulate every distinct type seen
        # for this (code, host) group so a later flow's different secret/error type
        # isn't masked by the first-wins COALESCE. Other codes keep their first
        # representative sample.
        new_evidence = Store.accumulate_evidence?(d.code) ? Store.merge_evidence(prev_evidence, d.evidence) : kept_evidence(prev_evidence, d.evidence, raises)
        # The proof follows the title: kept until a more severe observation brings its own.
        new_proof = prev_proof.nil? || raises ? d.proof_flow_id || prev_proof : prev_proof
        if new_aff
          c.exec("UPDATE probe_issues SET hit_count = hit_count + 1, affected = ?, severity = ?, " \
                 "title = ?, evidence = ?, last_seen = ?, proof_flow_id = ? WHERE id = ?",
            new_aff, new_sev, new_title, new_evidence, ts, new_proof, id)
        else # `affected` would be written back byte for byte — see `merged_affected`
          c.exec("UPDATE probe_issues SET hit_count = hit_count + 1, severity = ?, " \
                 "title = ?, evidence = ?, last_seen = ?, proof_flow_id = ? WHERE id = ?",
            new_sev, new_title, new_evidence, ts, new_proof, id)
        end
      else
        # OR IGNORE: this is a SELECT-then-INSERT across a transaction, so a peer process that
        # inserted the same (code, host) in between would land on the table\'s UNIQUE — and a
        # RAISE here does not merely lose this detection, it rolls back the whole writer batch
        # and poisons the connection (see `update_scope_rule`). Ignoring is the right outcome
        # anyway: the row exists, and the next detection for it takes the UPDATE branch above.
        c.exec("INSERT OR IGNORE INTO probe_issues (code, category, host, title, severity, status, hit_count, " \
               "affected, sample_flow_id, evidence, first_seen, last_seen, sample_repeater_id, proof_flow_id) " \
               "VALUES (?,?,?,?,?,0,1,?,?,?,?,?,?,?)",
          d.code, d.category, d.host, d.title, d.severity.value,
          [d.url].to_json, d.flow_id, d.evidence, ts, ts, d.repeater_id, d.proof_flow_id)
      end
      true
    end

    # Codes whose evidence is a TYPE LABEL drawn from a small vocabulary (a secret kind, an
    # error class, a third-party host, a cookie name, a claim name) rather than a one-off
    # sample. For these, a (code, host) group is only described by the UNION of what it saw:
    # first-wins would report one of a host's five insecure cookies, or one of its third
    # parties, and silently drop the rest.
    #
    # THIS IS THE ONE LIST. `Probe::Group` folds detections in memory for the headless
    # `gori run probe` / MCP `probe_scan` path and must fold them identically, so it reads
    # this set rather than keeping its own copy — which is exactly how `missing_sri` and
    # `jwt_sensitive_claims` came to accumulate in the DB but not in a headless scan.
    #
    # Membership requires the evidence string to survive a `", "` split/re-join round trip
    # (see merge_evidence): a label that embeds its own ", " would be split into fragments.
    # `jwt_sensitive_claims` is already a ", "-joined claim list, which is idempotent here;
    # `cookie_prefix_violation` joins its unmet requirements with " + " for the same reason.
    ACCUMULATING_EVIDENCE_CODES = Set{
      "secret_in_body", "error_stack_leak", "secret_in_ws",
      "missing_sri", "jwt_sensitive_claims", "secret_in_url", "exposed_config",
      "serialized_object", "internal_host_leak",
      "vulnerable_js_library", "ntlm_info_leak", "https_downgrade_redirect", "sql_in_param",
      "ops_endpoint_exposed", "source_code_disclosed",
      "cookie_no_secure", "cookie_no_httponly", "cookie_no_samesite",
      "cookie_samesite_none_insecure", "cookie_prefix_violation", "cookie_broad_domain",
      "oauth_redirect_unchecked", "jwt_weak_secret", "cookie_weak_secret", "cache_poisoning",
      "second_order_reflection",
    }

    def self.accumulate_evidence?(code : String) : Bool
      ACCUMULATING_EVIDENCE_CODES.includes?(code)
    end

    # Union of distinct evidence labels for one issue group, ", "-joined and capped.
    def self.merge_evidence(existing : String?, incoming : String?) : String?
      return existing if incoming.nil? || incoming.empty?
      return incoming if existing.nil? || existing.empty?
      parts = existing.split(", ").map(&.strip).reject(&.empty?)
      return existing if parts.includes?(incoming) || parts.size >= PROBE_EVIDENCE_CAP
      (parts << incoming).join(", ")
    end

    # The WHERE fragment the three list/count entry points share, so a filter added to one
    # cannot quietly not apply to the others.
    private def probe_issue_where(category : String?, host : String?, min_severity : Severity?,
                                  open_only : Bool) : {String, Array(DB::Any)}
      conds = [] of String
      args = [] of DB::Any
      if c = category
        conds << "category = ?"; args << c
      end
      if h = host
        # Hosts are stored as captured, and a host is case-insensitive (no index leads with
        # `host` here, so NOCASE costs no index). Same rule in the two dismiss-by-host reads.
        conds << "host = ? COLLATE NOCASE"; args << h
      end
      if ms = min_severity
        conds << "severity >= ?"; args << ms.value
      end
      conds << "status = #{Status::Open.value}" if open_only
      {conds.empty? ? "" : " WHERE #{conds.join(" AND ")}", args}
    end

    # EVERY matching finding. Callers that MUTATE or EXPORT need this — a bulk dismiss that
    # saw a capped list would report the number it closed as though it were the number that
    # matched, and a report that dropped rows would be a security report with findings missing.
    # Callers that merely DISPLAY should use `probe_issues_page` instead.
    def probe_issues(category : String? = nil, host : String? = nil,
                     min_severity : Severity? = nil) : Array(ProbeIssue)
      where, args = probe_issue_where(category, host, min_severity, false)
      list = [] of ProbeIssue
      @db.query("SELECT #{PROBE_COLS} FROM probe_issues#{where} ORDER BY severity DESC, last_seen DESC",
        args: args) do |rs|
        rs.each { list << read_probe_issue(rs) }
      end
      list
    rescue
      [] of ProbeIssue # never crash the run loop over a read
    end

    # Every finding, in `probe_issues`' order, WITHOUT the affected-URL lists: the Probe tab's
    # list read. Whole for the reasons `ProbeView#reload` gives (its lenses, filter and tallies
    # run over the full set), but no longer paying a JSON parse of up to PROBE_AFFECTED_CAP URLs
    # per row for a list that only draws the count — at 5k findings x 50 URLs that parse was
    # ~90% of a reload. A caller that needs the URLs reads one row with `get_probe_issue`.
    def probe_issue_rows : Array(ProbeIssueRow)
      list = [] of ProbeIssueRow
      @db.query("SELECT #{PROBE_ROW_COLS} FROM probe_issues ORDER BY severity DESC, last_seen DESC") do |rs|
        rs.each do
          list << ProbeIssueRow.new(
            rs.read(Int64), rs.read(String), rs.read(String), rs.read(String), rs.read(String),
            Severity.stored(rs.read(Int32)), Status.stored(rs.read(Int32)), rs.read(Int64),
            rs.read(Int64).to_i32, rs.read(Int64?), rs.read(String?),
            rs.read(Int64), rs.read(Int64), rs.read(Int64?), rs.read(Int64?))
        end
      end
      list
    rescue
      [] of ProbeIssueRow # never crash the run loop over a read
    end

    # One PAGE plus the true total, both decided in SQL.
    #
    # `probe_issues` grows as (code x host), so a wide crawl reaches hundreds of thousands of
    # rows — and every row read parses its `affected` JSON. A caller that wanted a hundred of
    # them was materialising all of them first, then slicing in Crystal. The page and the count
    # are now two indexed queries (idx_probe_issues_triage backs the sort), and `total` stays
    # exact, which is what lets a caller say "showing N of M" honestly rather than just
    # stopping at N.
    def probe_issues_page(category : String? = nil, host : String? = nil,
                          min_severity : Severity? = nil, *,
                          open_only : Bool = false, limit : Int32, offset : Int32 = 0) : {Array(ProbeIssue), Int32}
      where, args = probe_issue_where(category, host, min_severity, open_only)
      total = @db.scalar("SELECT COUNT(*) FROM probe_issues#{where}", args: args).as(Int64).to_i
      list = [] of ProbeIssue
      page_args = args.dup
      page_args << limit.to_i64 << offset.to_i64
      @db.query("SELECT #{PROBE_COLS} FROM probe_issues#{where} " \
                "ORDER BY severity DESC, last_seen DESC LIMIT ? OFFSET ?", args: page_args) do |rs|
        rs.each { list << read_probe_issue(rs) }
      end
      {list, total}
    rescue
      {[] of ProbeIssue, 0}
    end

    def get_probe_issue(id : Int64) : ProbeIssue?
      @db.query("SELECT #{PROBE_COLS} FROM probe_issues WHERE id = ?", id) do |rs|
        return read_probe_issue(rs) if rs.move_next
      end
      nil
    end

    # `exec_task_ok`, not `exec_task`: these mute or delete a security FINDING, and the store
    # already answers whether the write committed. Dropping that answer made every caller —
    # MCP `probe_dismiss`/`probe_delete`, `gori run probe dismiss|delete` — report the change
    # for a rolled-back batch, so an agent told a finding is dismissed moves on while it is
    # still Open. The sibling in this same module got it right: `Triage.promote` guards its
    # `insert_issue == 0` with a comment about permanently blocking a retry.
    def update_probe_issue_status(id : Int64, status : Status) : Bool
      ok = exec_task_ok ->(c : DB::Connection) {
        c.exec("UPDATE probe_issues SET status = ?, last_seen = ? WHERE id = ?", status.value, now_us, id)
        nil
      }
      bump_probe_generation
      ok
    end

    # Write what the confirm check measured over one finding: its severity, up or down, its
    # evidence and the flow that proves it. A finding dismissed or promoted meanwhile keeps its
    # status.
    def settle_probe_issue(id : Int64, severity : Severity, evidence : String, proof_flow_id : Int64?) : Bool
      ok = exec_task_row ->(c : DB::Connection) {
        c.exec("UPDATE probe_issues SET severity = ?, evidence = ?, last_seen = ?, " \
               "proof_flow_id = COALESCE(?, proof_flow_id) WHERE id = ?",
          severity.value, evidence, now_us, proof_flow_id, id)
        nil
      }
      bump_probe_generation
      ok
    end

    # Bulk-mute every OPEN issue sharing this code (or host) — mark false-positive so the
    # whole group leaves the default open-only view and stays muted across re-hits. A plain
    # delete can't durably mute: `upsert_probe_issue` resurrects the row as `open` on the
    # next matching observation. Already-triaged rows (confirmed/fp/resolved) are left as-is.
    def dismiss_probe_by_code(code : String) : Bool
      bulk_dismiss_probe("code = ?", code)
    end

    def dismiss_probe_by_host(host : String) : Bool
      bulk_dismiss_probe("host = ? COLLATE NOCASE", host)
    end

    # `clause` is a fixed internal predicate ("code = ?" / "host = ? COLLATE NOCASE"), never user text.
    private def bulk_dismiss_probe(clause : String, arg : DB::Any) : Bool
      ok = exec_task_ok ->(c : DB::Connection) {
        c.exec("UPDATE probe_issues SET status = ?, last_seen = ? WHERE #{clause} AND status = ?",
          Status::FalsePositive.value, now_us, arg, Status::Open.value)
        nil
      }
      bump_probe_generation
      ok
    end

    # Hard-delete one issue and durably suppress (code, host) so Active backfill / passive
    # re-hits cannot resurrect it after Project leave/re-open. Suppress + delete are one
    # writer transaction (no window where a concurrent upsert re-inserts mid-delete).
    def delete_probe_issue(id : Int64) : Bool
      ts = now_us
      ok = exec_task_ok ->(c : DB::Connection) {
        if row = c.query_one?("SELECT code, host FROM probe_issues WHERE id = ?", id, as: {String, String})
          code, host = row
          c.exec("INSERT OR IGNORE INTO probe_suppressions (code, host, created_at) VALUES (?,?,?)",
            code, host, ts)
          c.exec("DELETE FROM probe_issues WHERE id = ?", id)
        end
        nil
      }
      bump_probe_generation
      ok
    end

    # Wipe every issue AND every hard-delete suppression so a full rescan can re-discover.
    def clear_probe_issues : Bool
      ok = exec_task_ok ->(c : DB::Connection) {
        c.exec("DELETE FROM probe_issues")
        c.exec("DELETE FROM probe_suppressions")
        # Outstanding out-of-band probes go too: an operator who cleared the findings does not
        # want a callback that lands afterward re-creating an issue they just wiped. The probes
        # this drops are the un-promoted ones; a promoted probe's issue was already in the rows
        # just deleted.
        c.exec("DELETE FROM probe_oast_probes")
        nil
      }
      bump_probe_generation
      ok
    end

    # (code, host) pairs hard-deleted this project — Analyzer reloads these on start.
    def probe_suppressions : Array({String, String})
      list = [] of {String, String}
      @db.query("SELECT code, host FROM probe_suppressions") do |rs|
        rs.each { list << {rs.read(String), rs.read(String)} }
      end
      list
    rescue
      [] of {String, String}
    end

    private def bump_probe_generation : Nil
      @probe_generation += 1
    end

    # A cheap "has probe_issues moved?" key for a reader that has to notice a PEER process's
    # writes too — `probe_generation` counts this process's commits only, so an MCP
    # `probe_dismiss` or a `gori run probe` against the same project never moves it.
    #
    # Every write path moves at least one of the three: an insert adds a row and a new id, a
    # delete or a clear drops the count, and every UPDATE (re-hit, status change, bulk dismiss)
    # stamps `last_seen` with the time of the write. The third is a SUM, not a MAX: a stamp that
    # is not the table's newest — a peer whose `now_us` was taken before it waited on the write
    # lock, or any row stamped ahead of this clock (an archive from a fast machine) — leaves the
    # MAX where it was. Summed over the low 32 bits so 250k rows cannot overflow SQLite's
    # integer SUM (which raises rather than wraps). The two writes that move none are
    # `detach_flow_refs` nulling a `sample_flow_id` and `delete_repeater` nulling a
    # `sample_repeater_id` — a reader that acts on either sample reads the row fresh
    # (`get_probe_issue`) rather than trusting a listed copy.
    #
    # Served from `idx_probe_issues_triage` as a covering scan, so it never walks the `affected`
    # overflow pages: ~0.2 ms at 5k findings.
    def probe_issues_fingerprint : {Int64, Int64, Int64}
      @db.query_one("SELECT COUNT(*), COALESCE(MAX(id), 0), COALESCE(SUM(last_seen & 4294967295), 0) FROM probe_issues",
        as: {Int64, Int64, Int64})
    rescue
      {-1_i64, -1_i64, -1_i64} # unreadable: differs from every real key, so a reader re-reads
    end

    def count_probe_issues : Int32
      @db.scalar("SELECT COUNT(*) FROM probe_issues").as(Int64).to_i
    rescue
      0
    end

    # Distinct (tech code, host, evidence) rows — the raw material for the project's
    # "representative technologies" summary (Probe.tech_summary maps them to labels).
    # The host is kept so scope-aware callers (Probe tab, Project AT A GLANCE) can drop
    # rows fingerprinted on out-of-scope hosts before summarizing.
    def probe_tech_rows : Array({String, String, String?})
      rows = [] of {String, String, String?}
      @db.query("SELECT DISTINCT code, host, evidence FROM probe_issues WHERE category = 'tech' ORDER BY code") do |rs|
        rs.each { rows << {rs.read(String), rs.read(String), rs.read(String?)} }
      end
      rows
    rescue
      [] of {String, String, String?}
    end

    def probe_tech_summary : Array(String)
      Probe.tech_summary(probe_tech_rows.map { |(code, _, ev)| {code, ev} })
    end

    # How many OPEN findings a dismiss is about to close, counted in SQL.
    #
    # Every caller of this used to be `probe_issues.count { … }` — which loads every row in
    # the table, JSON-parsing `affected` on each one, to produce a single integer. That is the
    # shape that makes `probe_issues` look like it needs a LIMIT; it does not, it needs the
    # counting callers to stop asking for the rows. A LIMIT here would be worse than slow: the
    # number is reported to the operator as "dismissed N", so a capped read would under-report
    # what it just did.
    #
    # `code` and `host` mirror the two dismiss verbs exactly (`dismiss_probe_by_code` /
    # `dismiss_probe_by_host`); passing neither counts every open finding.
    def open_probe_issue_count(code : String? = nil, host : String? = nil) : Int32
      conds = ["status = #{Status::Open.value}"]
      args = [] of DB::Any
      if code
        conds << "code = ?"; args << code
      end
      if host
        conds << "host = ? COLLATE NOCASE"; args << host
      end
      @db.scalar("SELECT COUNT(*) FROM probe_issues WHERE #{conds.join(" AND ")}", args: args).as(Int64).to_i
    rescue
      0 # never crash a dismiss over a read; the dismiss itself reports its own failure
    end

    private def read_probe_issue(rs : DB::ResultSet) : ProbeIssue
      ProbeIssue.new(
        rs.read(Int64), rs.read(String), rs.read(String), rs.read(String), rs.read(String),
        Severity.stored(rs.read(Int32)), Status.stored(rs.read(Int32)), rs.read(Int64),
        parse_affected(rs.read(String)), rs.read(Int64?), rs.read(String?),
        rs.read(Int64), rs.read(Int64), rs.read(Int64?), rs.read(Int64?))
    end

    private def parse_affected(json : String) : Array(String)
      Array(String).from_json(json)
    rescue
      [] of String
    end

    # The `affected` column after one more hit on `url`: parse it, add the URL unless it is
    # already there or the list is at PROBE_AFFECTED_CAP, serialize — or nil when that would
    # write back exactly the bytes already stored, so the UPDATE can leave the column alone.
    #
    # During a fuzz run the passive rules re-detect the same issue on every result, and the
    # list is already full (or already holds the URL) for nearly all of them: the parse of a
    # 50-URL array and its re-serialization ran per result on the writer fiber, the capture
    # path's one writer (P6). `AffectedMemo` holds what the last write to a (code, host) made
    # of its list, and answers only while the stored string is byte-identical to it, so a
    # write from anywhere else — another process, a delete and re-insert — is a miss, and a
    # miss is the full path, verbatim. Writer-fiber-only, like every other writer cache.
    private def merged_affected(code : String, host : String, stored : String, url : String) : String?
      key = {code, host}
      memo = @probe_affected_memo[key]?
      if memo && memo.json == stored
        return nil if memo.includes?(url) || memo.size >= PROBE_AFFECTED_CAP
        json = memo.append(url)
        @probe_affected_memo.delete(key) unless memo.valid?
        return json
      end
      urls = parse_affected(stored)
      urls << url if !urls.includes?(url) && urls.size < PROBE_AFFECTED_CAP
      json = urls.to_json
      @probe_affected_memo.clear if @probe_affected_memo.size >= PROBE_AFFECTED_MEMO_CAP
      if m = AffectedMemo.from_json?(json)
        @probe_affected_memo[key] = m
      else
        @probe_affected_memo.delete(key)
      end
      json
    end

    # Bounds `@probe_affected_memo`: the issues a run keeps re-hitting are a handful, and a
    # miss is only the full path plus one parse to seed the entry.
    PROBE_AFFECTED_MEMO_CAP = 64

    @probe_affected_memo = {} of {String, String} => AffectedMemo

    # One `affected` string and what `parse_affected` makes of it — the membership and the
    # count the cap/dedup rule reads — held only while writing the parsed list back
    # reproduces the string exactly (`valid?`). That is the property that lets an unchanged
    # hit skip the rewrite and an append be a splice: both are then byte-identical to the
    # parse/add/`to_json` they stand in for. A string it does not hold (a URL that does not
    # survive a JSON round trip, say) is simply never memoised, and takes the full path.
    private class AffectedMemo
      getter json : String
      getter size : Int32
      getter? valid : Bool = true

      def self.from_json?(json : String) : AffectedMemo?
        urls = Array(String).from_json(json)
        return nil unless urls.to_json == json
        new(json, urls)
      rescue
        nil
      end

      def initialize(@json : String, urls : Array(String))
        @urls = urls.to_set
        @size = urls.size
      end

      def includes?(url : String) : Bool
        @urls.includes?(url)
      end

      # The json the full path writes after appending `url` (`to_json` of the parsed list plus
      # `url`: the stored string minus its `]`, a comma, the new element), and the memo moved
      # onto it. The parsed form of the new element must serialize back to the same bytes for
      # the memo to stay exact; when it does not, `valid?` goes false and the caller drops it.
      def append(url : String) : String
        element = url.to_json
        @json = String.build do |io|
          io.write(@json.to_slice[0, @json.bytesize - 1])
          io << ',' unless @size == 0
          io << element << ']'
        end
        parsed = String.from_json(element)
        @valid = parsed.to_json == element
        @urls << parsed
        @size += 1
        @json
      end
    end
  end
end
