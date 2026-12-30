require "db"
require "../ascii_bytes"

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
    # Each (code, host) of the batch is read once and written once, however many detections hit it:
    # `ProbeRow` applies them in order, one at a time, by the rules a single upsert uses.
    #
    # `probe_generation` bumps once per batch instead of once per detection, which is also what
    # the Probe tab wants — see the repaint-rate note at tui/runner.cr.
    #
    # Answers whether the batch COMMITTED (true for an empty one): the live Analyzer ignores it,
    # but a headless `probe_scan{persist}` reports it, since "persisted" over a rolled-back
    # batch would send an agent to triage rows that are not there.
    #
    # `repeats` counts further detections of a (code, host) in `ds` that change nothing else.
    def upsert_probe_issues(ds : Indexable(Probe::Detection), repeats : Hash({String, String}, Int32)? = nil) : Bool
      return true if ds.empty?
      # One timestamp for the batch: these detections are one observation of one flow, and
      # spreading now_us across them would only add microseconds of skew to first/last_seen.
      ts = now_us
      wrote = false
      run = ->(c : DB::Connection) {
        wrote = upsert_probe_issues_in(c, ds, ts, repeats)
        nil
      }
      ok = exec_task_ok(run, background: true)
      bump_probe_generation if wrote && ok # after commit (exec_task_ok blocks until the writer replies)
      ok
    end

    # Would a proof for this (code, host) be kept: no row yet, a row without one, or a more
    # severe observation (`upsert_probe_issues_in`'s rule). False for a suppressed pair. Asked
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

    # The group-merge of `ds`, run INSIDE a writer closure. False when every (code, host) is
    # suppressed, so nothing was written. Shared with `promote_probe_oast`, which has to claim
    # a probe and write its finding in the same transaction.
    private def upsert_probe_issues_in(c : DB::Connection, ds : Indexable(Probe::Detection), ts : Int64,
                                       repeats : Hash({String, String}, Int32)? = nil) : Bool
      # Hard deletes are rare, so one question for the batch instead of one per row.
      muted = !c.query_one?("SELECT 1 FROM probe_suppressions LIMIT 1", as: Int64).nil?
      rows = {} of {String, String} => ProbeRow?
      ds.each do |d|
        key = {d.code, d.host}
        unless rows.has_key?(key)
          if muted && probe_suppressed?(c, d)
            rows[key] = nil
          elsif stored = load_probe_row(c, d)
            rows[key] = stored
          else
            rows[key] = ProbeRow.new(d)
            next
          end
        end
        next unless row = rows[key]
        raises = raises_severity?(d.severity, d.url, row.severity, row.evidence)
        # For the type-labeled infoleak codes, accumulate every distinct type seen
        # for this (code, host) group so a later flow's different secret/error type
        # isn't masked by the first-wins COALESCE. Other codes keep their first
        # representative sample.
        evidence = Store.accumulate_evidence?(d.code) ? Store.merge_evidence(row.evidence, d.evidence, raises) : kept_evidence(row.evidence, d.evidence, raises)
        row.hit(d, raises, evidence)
      end
      repeats.try &.each { |key, n| rows[key]?.try(&.repeat(n)) }
      wrote = false
      rows.each do |key, row|
        next unless row
        wrote = true
        row.write(c, ts)
        remember_probe_row(key, row, ts)
      end
      wrote
    end

    private def probe_suppressed?(c : DB::Connection, d : Probe::Detection) : Bool
      !c.query_one?("SELECT 1 FROM probe_suppressions WHERE code = ? AND host = ?", d.code, d.host, as: Int64).nil?
    end

    private def load_probe_row(c : DB::Connection, d : Probe::Detection) : ProbeRow?
      stored = c.query_one?(
        "SELECT id, hit_count, last_seen, severity, evidence, title, proof_flow_id FROM probe_issues WHERE code = ? AND host = ?",
        d.code, d.host, as: {Int64, Int64, Int64, Int32, String?, String, Int64?})
      return unless stored
      id, hits, seen, severity, evidence, title, proof = stored
      memo = @probe_row_memo[{d.code, d.host}]?
      urls = memo.urls if memo && memo.id == id && memo.hits == hits && memo.seen == seen
      urls ||= AffectedList.read(c.query_one("SELECT affected FROM probe_issues WHERE id = ?", id, as: String))
      ProbeRow.new(id, hits, severity, evidence, title, proof, urls)
    end

    # Bounds `@probe_row_memo`. A page raises a dozen codes and a browse touches dozens of hosts.
    # At 64 a session of six hosts already missed on nearly every write.
    PROBE_ROW_MEMO_CAP = 512

    # What the last write to a (code, host) left in its row. A captured page re-detects the same
    # dozen findings, and each hit read and parsed a list of up to PROBE_AFFECTED_CAP URLs only to
    # leave it as it was, on the capture path's one writer (P6). The count and the stamp vouch for
    # the list: every write to a row by any process moves both, apart from those that touch neither
    # and leave the list alone. Writer-fiber-only, like every other writer cache.
    private record ProbeRowMemo, id : Int64, hits : Int64, seen : Int64, urls : AffectedList

    @probe_row_memo = {} of {String, String} => ProbeRowMemo

    private def remember_probe_row(key : {String, String}, row : ProbeRow, ts : Int64) : Nil
      @probe_row_memo.delete(key) # so that a write puts it back in at the end
      return unless id = row.id   # a peer opened the row first
      @probe_row_memo[key] = ProbeRowMemo.new(id, row.hits, ts, row.urls.kept)
      @probe_row_memo.shift if @probe_row_memo.size > PROBE_ROW_MEMO_CAP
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
    # `jwt_sensitive_claims` is already a ", "-joined claim list, merged claim by claim;
    # `cookie_prefix_violation` joins its unmet requirements with " + " for the same reason.
    ACCUMULATING_EVIDENCE_CODES = Set{
      "secret_in_body", "named_secret_in_body", "error_stack_leak", "secret_in_ws",
      "missing_sri", "jwt_sensitive_claims", "secret_in_url", "exposed_config",
      "serialized_object", "internal_host_leak",
      "vulnerable_js_library", "ntlm_info_leak", "https_downgrade_redirect", "sql_in_param",
      "ops_endpoint_exposed", "source_code_disclosed",
      "cookie_no_secure", "cookie_no_httponly", "cookie_no_samesite",
      "cookie_samesite_none_insecure", "cookie_prefix_violation", "cookie_broad_domain",
      "cookie_invalid_samesite", "cookie_partitioned_insecure",
      "oauth_redirect_unchecked", "oauth_redirect_path_unchecked", "jwt_weak_secret", "cookie_weak_secret", "cache_poisoning",
      "second_order_reflection", "auth_secret_in_response", "baas_anonymous_read", "session_cookie_in_body",
      "azure_sas_overbroad", "upload_policy_open", "predictable_token",
      "orm_filter_param", "saml_weak_assertion", "client_state_unsigned", "credential_to_third_party",
      "password_value_in_form", "error_lists_fields",
      "reset_link_from_client", "internal_address_in_param", "html_render_input", "client_decides", "search_dsl_in_param", "client_identity_param",
      "account_role_param", "signed_url_client_key", "sql_order_in_param", "template_in_param", "crypto_key_in_js",
    }

    def self.accumulate_evidence?(code : String) : Bool
      ACCUMULATING_EVIDENCE_CODES.includes?(code)
    end

    # Union of distinct evidence labels for one issue group, ", "-joined and capped. The labels of an
    # observation that `raises` the severity go first when there is no room for all: they are what the
    # severity and the title are about (`password__startswith` behind twelve harmless filters).
    def self.merge_evidence(existing : String?, incoming : String?, raises : Bool = false) : String?
      return existing if incoming.nil? || incoming.empty?
      return incoming if existing.nil? || existing.empty?
      return existing if existing == incoming
      parts = existing.split(", ").map(&.strip).reject(&.empty?)
      held = parts.size
      return first_evidence(incoming, parts) if raises && held + incoming.count(',') >= PROBE_EVIDENCE_CAP
      # `jwt_sensitive_claims` brings several labels at once, and none of them may go in twice.
      incoming.split(", ") do |label|
        label = label.strip
        parts << label unless label.empty? || parts.includes?(label) || parts.size >= PROBE_EVIDENCE_CAP
      end
      parts.size == held ? existing : parts.join(", ")
    end

    private def self.first_evidence(incoming : String, parts : Array(String)) : String
      labels = incoming.split(", ").map(&.strip).reject(&.empty?)
      (labels | parts).first(PROBE_EVIDENCE_CAP).join(", ")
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

    # The same for several findings, in one transaction: a write that finds the project busy waits
    # five seconds with every fiber stopped, and one for each finding stopped the proxy for as long
    # as they had. Returns how many rows changed, nil when nothing was written. `from` leaves a
    # finding alone that a peer has triaged meanwhile.
    def update_probe_issue_statuses(ids : Array(Int64), status : Status, from : Status? = nil) : Int32?
      return 0 if ids.empty?
      changed = 0_i64
      ok = exec_task_ok ->(c : DB::Connection) {
        changed = 0_i64
        ts = now_us
        ids.each do |id|
          changed += c.exec("UPDATE probe_issues SET status = ?, last_seen = ? WHERE id = ? AND status = COALESCE(?, status)",
            status.value, ts, id, from.try(&.value)).rows_affected
        end
        nil
      }
      bump_probe_generation
      changed.to_i if ok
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

    # The `affected` column of one row: the JSON array as stored, and how many URLs it holds.
    private struct AffectedList
      getter json : String
      getter size : Int32

      def initialize(@json : String, @size : Int32)
      end

      def self.of(url : String) : AffectedList
        new([url].to_json, 1)
      end

      # Parsed, so that a list that is no array of strings starts over, as it reads everywhere else.
      def self.read(stored : String) : AffectedList
        urls = begin
          Array(String).from_json(stored)
        rescue
          [] of String
        end
        new(urls.to_json, urls.size)
      end

      def full? : Bool
        @size >= PROBE_AFFECTED_CAP
      end

      # The list with `url` in it, or nil when it is there already or finds no room.
      def with(url : String) : AffectedList?
        return if full?
        element = url.to_json
        return if holds?(element.to_slice)
        longer = String.build(@json.bytesize + element.bytesize + 1) do |io|
          io.write(@json.to_slice[0, @json.bytesize - 1])
          io << ',' unless @size == 0
          io << element << ']'
        end
        AffectedList.new(longer, @size + 1)
      end

      # What a cache has to keep. A full list never changes again, so its length says it all.
      def kept : AffectedList
        full? ? AffectedList.new("", @size) : self
      end

      # Is `element`, a URL with its quotes, one of the strings of the array? A hit right after a
      # `[` or a `,` is a whole string: an escaped quote follows a backslash, and a hit that began
      # at the quote closing a string would have to be the URL `,`.
      private def holds?(element : Bytes) : Bool
        array = @json.to_slice
        at = 0
        while at = AsciiBytes.index(array, element, at)
          return true if at > 0 && (array[at - 1] === '[' || array[at - 1] === ',')
          at += 1
        end
        false
      end
    end

    # One (code, host) row while the detections of a batch are applied to it.
    private class ProbeRow
      # What only the detection that opens the row settles. No `Probe::Detection` held here: a build
      # with the Store alone (`bench/`) has no such type, and resolves the types of a class's variables
      # even when nothing makes one.
      private record Opening, code : String, category : String, host : String, flow_id : Int64?, repeater_id : Int64?

      getter id : Int64?
      getter hits : Int64
      getter severity : Int32
      getter evidence : String?
      getter urls : AffectedList
      @title : String
      @proof : Int64?
      @added = 0_i64
      @longer = false  # `urls` grew
      @changed = false # so did, or changed, anything besides the count and the time
      @opening : Opening? = nil

      # A stored row.
      def initialize(@id : Int64, @hits, @severity, @evidence, @title, @proof, @urls)
      end

      # A row that `d` opens.
      def initialize(d : Probe::Detection)
        @opening = Opening.new(d.code, d.category, d.host, d.flow_id, d.repeater_id)
        @hits = 1_i64
        @severity = d.severity.value
        @evidence = d.evidence
        @title = d.title
        @proof = d.proof_flow_id
        @urls = AffectedList.of(d.url)
      end

      def repeat(n : Int32) : Nil
        @hits += n
        @added += n
      end

      def hit(d : Probe::Detection, raises : Bool, evidence : String?) : Nil
        repeat(1)
        if longer = @urls.with(d.url)
          @urls = longer
          @longer = @changed = true
        end
        @changed = true if raises || evidence != @evidence
        @evidence = evidence
        # The proof follows the title: kept until a more severe observation brings its own.
        if (proof = d.proof_flow_id) && (@proof.nil? || raises)
          @proof = proof
          @changed = true
        end
        return unless raises
        # Keep the title in sync with the highest-severity observation: a code whose title
        # is severity-dependent (reflected_param: HTML ⇒ Medium "Reflected parameter" vs
        # non-HTML ⇒ Low "…(non-HTML context)") must not show an escalated badge next to the
        # lower-severity title. Adopt the incoming title only when it RAISES severity; for
        # fixed-title codes (the vast majority) this is a no-op.
        @severity = d.severity.value
        @title = d.title
      end

      def write(c : DB::Connection, ts : Int64) : Nil
        if opening = @opening
          insert(c, opening, ts)
        elsif @changed
          c.exec("UPDATE probe_issues SET hit_count = hit_count + ?, affected = COALESCE(?, affected), severity = ?, " \
                 "title = ?, evidence = ?, last_seen = ?, proof_flow_id = ? WHERE id = ?",
            @added, @longer ? @urls.json : nil, @severity, @title, @evidence, ts, @proof, @id)
        else
          c.exec("UPDATE probe_issues SET hit_count = hit_count + ?, last_seen = ? WHERE id = ?", @added, ts, @id)
        end
      end

      private def insert(c : DB::Connection, opening : Opening, ts : Int64) : Nil
        # OR IGNORE: this is a SELECT-then-INSERT across a transaction, so a peer process that
        # inserted the same (code, host) in between would land on the table's UNIQUE — and a
        # RAISE here does not merely lose this detection, it rolls back the whole writer batch
        # and poisons the connection (see `update_scope_rule`). Ignoring is the right outcome
        # anyway: the row exists, and the next detection for it takes the UPDATE branch above.
        done = c.exec("INSERT OR IGNORE INTO probe_issues (code, category, host, title, severity, status, hit_count, " \
                      "affected, sample_flow_id, evidence, first_seen, last_seen, sample_repeater_id, proof_flow_id) " \
                      "VALUES (?,?,?,?,?,0,?,?,?,?,?,?,?,?)",
          opening.code, opening.category, opening.host, @title, @severity, @hits,
          @urls.json, opening.flow_id, @evidence, ts, ts, opening.repeater_id, @proof)
        @id = done.last_insert_id if done.rows_affected > 0
      end
    end
  end
end
