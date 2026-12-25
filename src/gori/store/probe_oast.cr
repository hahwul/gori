require "db"

module Gori
  class Store
    # --- probe OAST probes (V12) ---------------------------------------------
    #
    # The durable half of an out-of-band active check: a payload gori planted in a target and
    # the finding it promotes to if that payload ever calls home. See the V12 migration comment
    # for why this state has to outlive the scan that created it.

    # How many outstanding probes one sweep considers. Outstanding means "sent, never called
    # back", which for a real assessment is tens of rows — but a project that probed a large
    # surface with no listener behind it accumulates them without bound, and the sweep runs on a
    # timer. Newest-first so the cap drops the OLDEST unanswered probes, which are also the ones
    # least likely to still be live (a callback usually lands within seconds).
    PROBE_OAST_PENDING_CAP = 1000

    # One outstanding (or already promoted) OAST probe.
    record ProbeOastRecord,
      id : Int64,
      created_at : Int64,
      token : String,
      payload : String,
      session_id : Int64,
      rule_id : String,
      code : String,
      category : String,
      title : String,
      severity : Severity,
      host : String,
      url : String,
      evidence : String?,
      flow_id : Int64?,
      matched_at : Int64?

    PROBE_OAST_COLS = "id, created_at, token, payload, session_id, rule_id, code, category, " \
                      "title, severity, host, url, evidence, flow_id, matched_at"

    # Record a payload that just went out. INSERT OR IGNORE on the UNIQUE token: a re-planned
    # probe mints a fresh token every time, so a collision means the same payload was recorded
    # twice (a retried send) and the first row already carries everything the second would.
    def insert_probe_oast_probe(token : String, payload : String, session_id : Int64,
                                rule_id : String, code : String, category : String,
                                title : String, severity : Severity, host : String,
                                url : String, evidence : String?, flow_id : Int64?) : Nil
      ts = now_us
      exec_task ->(c : DB::Connection) {
        c.exec("INSERT OR IGNORE INTO probe_oast_probes (created_at, token, payload, session_id, " \
               "rule_id, code, category, title, severity, host, url, evidence, flow_id) " \
               "VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)",
          ts, token, payload, session_id, rule_id, code, category, title, severity.value,
          host, url, evidence, flow_id)
        # Evict OUTSTANDING probes past the pending cap in the same write. Un-answered rows are
        # the unbounded axis (a project probing a large surface with no listener behind it plants
        # one per surface and nothing ever matches them); the sweep already only reads the newest
        # cap-worth, so anything older is dead weight the DB would otherwise carry forever.
        # PROMOTED rows are left alone — they are bounded by real findings and are the audit trail
        # tying a callback back to the parameter that drew it.
        c.exec("DELETE FROM probe_oast_probes WHERE matched_at IS NULL AND id NOT IN " \
               "(SELECT id FROM probe_oast_probes WHERE matched_at IS NULL ORDER BY id DESC LIMIT ?)",
          PROBE_OAST_PENDING_CAP)
        nil
      }, background: true
    end

    # Probes still waiting for a callback, newest first (see PROBE_OAST_PENDING_CAP).
    def probe_oast_pending(limit : Int32 = PROBE_OAST_PENDING_CAP) : Array(ProbeOastRecord)
      list = [] of ProbeOastRecord
      @db.query("SELECT #{PROBE_OAST_COLS} FROM probe_oast_probes WHERE matched_at IS NULL " \
                "ORDER BY id DESC LIMIT ?", limit) do |rs|
        rs.each { list << read_probe_oast(rs) }
      end
      list
    end

    # Promote matched probes: stamp each one claimed AND write its finding, in ONE writer
    # transaction. The guard in the WHERE clause makes the claim idempotent: two sweeps racing
    # the same callback (the TUI's timer and a headless scan against the same project) both find
    # the row pending, and only the first UPDATE takes. As two writes, a committed claim followed
    # by a rolled-back upsert (a busy or locked store) left the probe matched with no issue, and
    # no later sweep looks at a matched probe, so the finding was gone for good.
    #
    # The claim also names the probe's token (UNIQUE): a clear empties the table and ids restart,
    # so a sweep that read its pending rows before the clear must not claim a NEW probe that
    # happens to reuse the id.
    #
    # Answers the detections that were claimed AND written (a suppressed (code, host) is claimed
    # but not written), or nil when the batch rolled back, which leaves every probe pending for
    # the next sweep.
    def promote_probe_oast(matches : Array({Int64, String, Probe::Detection})) : Array(Probe::Detection)?
      promoted = [] of Probe::Detection
      return promoted if matches.empty?
      ts = now_us
      ok = exec_task_ok ->(c : DB::Connection) {
        matches.each do |(id, token, d)|
          # `rows_affected` read INSIDE the writer closure: exec_task's own return is
          # last_insert_rowid, which says nothing about a conditional UPDATE.
          next unless c.exec("UPDATE probe_oast_probes SET matched_at = ? WHERE id = ? AND token = ? AND matched_at IS NULL",
                        ts, id, token).rows_affected > 0
          promoted << d if upsert_probe_issues_in(c, StaticArray[d], ts)
        end
        nil
      }
      return nil unless ok
      bump_probe_generation unless promoted.empty?
      promoted
    end

    private def read_probe_oast(rs : DB::ResultSet) : ProbeOastRecord
      ProbeOastRecord.new(
        rs.read(Int64), rs.read(Int64), rs.read(String), rs.read(String), rs.read(Int64),
        rs.read(String), rs.read(String), rs.read(String), rs.read(String),
        Severity.stored(rs.read(Int32)), rs.read(String), rs.read(String), rs.read(String?),
        rs.read(Int64?), rs.read(Int64?))
    end
  end
end
