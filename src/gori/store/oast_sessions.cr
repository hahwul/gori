require "db"

module Gori
  class Store
    # ---- OAST (out-of-band) providers / sessions / callbacks (V40) ----

    def oast_providers : Array(OastProviderRecord)
      list = [] of OastProviderRecord
      @db.query("SELECT id, name, kind, host, token, enabled, position FROM oast_providers ORDER BY position, id") do |rs|
        rs.each do
          list << OastProviderRecord.new(
            rs.read(Int64), rs.read(String), rs.read(String), rs.read(String),
            rs.read(String?), rs.read(Int32) != 0, rs.read(Int32))
        end
      end
      list
    end

    def insert_oast_provider(name : String, kind : String, host : String, token : String?,
                             enabled : Bool, position : Int32) : Int64
      ts = now_us
      exec_task ->(c : DB::Connection) {
        c.exec("INSERT INTO oast_providers (created_at, updated_at, name, kind, host, token, enabled, position) VALUES (?,?,?,?,?,?,?,?)",
          ts, ts, name, kind, host, token, enabled ? 1 : 0, position)
        nil
      }
    end

    def update_oast_provider(id : Int64, name : String, kind : String, host : String,
                             # `exec_task_ok`: the store answers whether the write COMMITTED, and dropping that made
                             # every caller report the change for a rolled-back batch. Same conversion as `delete_flows`
                             # (`reads.cr`), whose comment states the reasoning once.
                             token : String?, enabled : Bool) : Bool
      exec_task_ok ->(c : DB::Connection) {
        c.exec("UPDATE oast_providers SET name=?, kind=?, host=?, token=?, enabled=?, updated_at=? WHERE id=?",
          name, kind, host, token, enabled ? 1 : 0, now_us, id)
        nil
      }
    end

    def set_oast_provider_enabled(id : Int64, enabled : Bool) : Bool
      exec_task_ok ->(c : DB::Connection) {
        c.exec("UPDATE oast_providers SET enabled=?, updated_at=? WHERE id=?", enabled ? 1 : 0, now_us, id)
        nil
      }
    end

    # Deleting a provider must also cut the sessions that pointed at it loose, in the SAME
    # batch. `oast_sessions.provider_id` carries no foreign key, and `oast_providers.id` is a
    # plain `INTEGER PRIMARY KEY` — no AUTOINCREMENT — so SQLite reuses a deleted row's id for
    # the next insert. A stale pointer then silently re-binds those sessions to whatever
    # provider takes that id next: a different kind, a different endpoint, and a different
    # TOKEN, which `Sessions#bind` would put in an `Authorization:` header aimed at the
    # session's own host. NULLing it puts the rows on the kind+endpoint re-resolution path a
    # global provider's sessions have always used (`Sessions#config_for`), which also means a
    # provider deleted and re-added is found again instead of stranding its sessions.
    #
    # Both statements in one `exec_task_ok` closure so they share the write batch: a commit
    # that dropped the provider but kept the pointers would recreate exactly the dangling row
    # this prevents.
    def delete_oast_provider(id : Int64) : Bool
      exec_task_ok ->(c : DB::Connection) {
        c.exec("UPDATE oast_sessions SET provider_id = NULL WHERE provider_id = ?", id)
        c.exec("DELETE FROM oast_providers WHERE id = ?", id)
        nil
      }
    end

    def oast_sessions : Array(OastSessionRecord)
      list = [] of OastSessionRecord
      @db.query("SELECT id, created_at, provider_id, kind, server_url, correlation_id, secret, private_key_pem, token, last_poll_at, provider_key FROM oast_sessions ORDER BY id") do |rs|
        rs.each { list << read_oast_session(rs) }
      end
      list
    end

    def get_oast_session(id : Int64) : OastSessionRecord?
      @db.query("SELECT id, created_at, provider_id, kind, server_url, correlation_id, secret, private_key_pem, token, last_poll_at, provider_key FROM oast_sessions WHERE id = ?", id) do |rs|
        return read_oast_session(rs) if rs.move_next
      end
      nil
    end

    def insert_oast_session(provider_id : Int64?, kind : String, server_url : String,
                            correlation_id : String, secret : String, private_key_pem : String?,
                            token : String?, provider_key : String? = nil) : Int64
      exec_task ->(c : DB::Connection) {
        c.exec("INSERT INTO oast_sessions (created_at, provider_id, kind, server_url, correlation_id, secret, private_key_pem, token, provider_key) VALUES (?,?,?,?,?,?,?,?,?)",
          now_us, provider_id, kind, server_url, correlation_id, secret, private_key_pem, token, provider_key)
        nil
      }
    end

    # Stamp a session's last_poll_at = now. The TUI OAST controller calls this while a listener is
    # live (at register/resume and on a periodic heartbeat), making last_poll_at a cross-process
    # liveness signal: `OutOfBand::StoreMinter.build` mints OOB probe payloads against the
    # most-recently-polled session rather than merely the newest row, which may have been started
    # and then stopped (its correlation id dead, its payloads unable to call home).
    def touch_oast_session(id : Int64) : Nil
      touch_oast_sessions([id])
    end

    # The same stamp for every live listener at once: one commit, not one per listener.
    def touch_oast_sessions(ids : Array(Int64)) : Nil
      return if ids.empty?
      exec_task ->(c : DB::Connection) {
        ts = now_us
        ids.each { |id| c.exec("UPDATE oast_sessions SET last_poll_at=? WHERE id=?", ts, id) }
        nil
      }
    end

    # Watermark load across ALL sessions: callbacks with id > since_id, oldest first, at most
    # `limit` of them. Reads both raw sides, so a caller that may face a whole table pages with
    # `limit` and the last id it saw.
    def oast_callbacks_since(since_id : Int64, limit : Int32 = -1) : Array(OastCallbackRecord)
      list = [] of OastCallbackRecord
      @db.query("SELECT id, session_id, created_at, provider_uid, protocol, method, source_ip, full_id, raw_request, raw_response " \
                "FROM oast_callbacks WHERE id > ? ORDER BY id LIMIT ?", since_id, limit) do |rs|
        rs.each do
          list << OastCallbackRecord.new(
            rs.read(Int64), rs.read(Int64), rs.read(Int64), rs.read(String), rs.read(String),
            rs.read(String?), rs.read(String?), rs.read(String), rs.read(Bytes), rs.read(Bytes?))
        end
      end
      list
    end

    # The id of the newest callback of any session, 0 with none on file.
    def newest_oast_callback_id : Int64
      @db.query_one("SELECT COALESCE(MAX(id), 0) FROM oast_callbacks", as: Int64)
    end

    # The NEWEST `limit` callbacks past `since_id`, oldest first, without their raw sides. Those
    # come after every column read here, so SQLite never walks a large callback's overflow pages:
    # the cost is the rows shown, not the bytes the far side sent.
    def oast_callback_rows(since_id : Int64, limit : Int32) : Array(OastCallbackRow)
      list = [] of OastCallbackRow
      @db.query("SELECT id, session_id, created_at, provider_uid, protocol, method, source_ip, full_id " \
                "FROM oast_callbacks WHERE id > ? ORDER BY id DESC LIMIT ?", since_id, limit) do |rs|
        rs.each do
          list << OastCallbackRow.new(
            rs.read(Int64), rs.read(Int64), rs.read(Int64), rs.read(String), rs.read(String),
            rs.read(String?), rs.read(String?), rs.read(String))
        end
      end
      list.reverse!
    end

    # One callback's {request, response} as they came off the wire, nil when the row is gone.
    def oast_callback_raw(id : Int64) : {Bytes, Bytes?}?
      @db.query_one?("SELECT raw_request, raw_response FROM oast_callbacks WHERE id = ?", id, as: {Bytes, Bytes?})
    end

    # How many callbacks a session has on file. Counted in SQL rather than by loading rows:
    # `oast_callbacks_since` above reads every raw request/response blob to get it.
    def oast_callback_count(session_id : Int64) : Int32
      @db.query_one("SELECT COUNT(*) FROM oast_callbacks WHERE session_id = ?", session_id, as: Int64).to_i32
    end

    # The same count for every session that has one, up to row `upto_id`: a session LIST wants
    # it beside each row. `+id` keeps this on the (session_id, id) index, which holds both
    # columns; the rowid range would read the table's pages instead.
    def oast_callback_counts(upto_id : Int64 = Int64::MAX) : Hash(Int64, Int32)
      counts = {} of Int64 => Int32
      @db.query("SELECT session_id, COUNT(*) FROM oast_callbacks WHERE +id <= ? GROUP BY session_id", upto_id) do |rs|
        rs.each { counts[rs.read(Int64)] = rs.read(Int64).to_i32 }
      end
      counts
    end

    # The provider uids a session already holds — the dedup seed a resumed listener starts
    # from, so a provider that replays its whole buffer on a poll does not re-announce hits
    # that are already recorded. Uids only, for the same reason as the count above. The newest
    # `limit`, oldest first, so a window seeded from them keeps the newest.
    def oast_callback_uids(session_id : Int64, limit : Int32) : Array(String)
      @db.query_all("SELECT provider_uid FROM (SELECT id, provider_uid FROM oast_callbacks " \
                    "WHERE session_id = ? ORDER BY id DESC LIMIT ?) ORDER BY id",
        session_id, limit.to_i64, as: String)
    end

    # `insert_oast_callbacks` for one: the row it is filed under, 0 when the write was refused.
    def insert_oast_callback(session_id : Int64, provider_uid : String, protocol : String,
                             method : String?, source_ip : String?, full_id : String,
                             raw_request : Bytes, raw_response : Bytes?, created_at : Int64) : Int64
      cb = OastCallbackRecord.new(0_i64, session_id, created_at, provider_uid, protocol, method,
        source_ip, full_id, raw_request, raw_response)
      insert_oast_callbacks([cb]).try(&.first) || 0_i64
    end

    # File a batch (their `id`s are ignored) in ONE commit, `INSERT OR IGNORE` on the
    # UNIQUE(session_id, provider_uid) dedup key, and answer the row each callback is
    # filed under: the one just written, or the one that already held its dedup key. nil when the
    # batch rolled back, which files none of them.
    def insert_oast_callbacks(batch : Array(OastCallbackRecord)) : Array(Int64)?
      ids = [] of Int64
      return ids if batch.empty?
      ok = exec_task_ok ->(c : DB::Connection) {
        batch.each { |cb| ids << insert_oast_callback_in(c, cb) }
        nil
      }
      ok ? ids : nil
    end

    private def insert_oast_callback_in(c : DB::Connection, cb : OastCallbackRecord) : Int64
      # `raw_request` through `Store.blob_slot`. The column is `BLOB NOT NULL`, an empty slice
      # binds SQL NULL, and `OR IGNORE` swallows the violation — so a callback with no raw
      # request was DROPPED. That is not a hypothetical shape: `Interaction#raw_request` is a
      # plain String the providers fill from a `raw-request` field, the interactsh parser
      # already branches on `unless raw.empty?`, and a DNS/SMTP hit need not carry one. The
      # operator saw the hit live (a notification plus the in-memory list) and it was gone
      # after a reload — evidence loss on an out-of-band finding, which is the whole product
      # of this table. Measured: a DNS-only callback and an HTTP one, only the HTTP one kept.
      args = [cb.session_id, cb.created_at, cb.provider_uid, cb.protocol, cb.method, cb.source_ip, cb.full_id] of DB::Any
      slot = Store.blob_slot(args, cb.raw_request)
      args << cb.raw_response
      res = c.exec("INSERT OR IGNORE INTO oast_callbacks (session_id, created_at, provider_uid, protocol, method, source_ip, full_id, raw_request, raw_response) " \
                   "VALUES (?,?,?,?,?,?,?,#{slot},?)", args: args)
      return res.last_insert_id if res.rows_affected > 0
      c.query_one("SELECT id FROM oast_callbacks WHERE session_id = ? AND provider_uid = ?",
        cb.session_id, cb.provider_uid, as: Int64)
    end

    private def read_oast_session(rs : DB::ResultSet) : OastSessionRecord
      OastSessionRecord.new(
        rs.read(Int64), rs.read(Int64), rs.read(Int64?), rs.read(String), rs.read(String),
        rs.read(String), rs.read(String), rs.read(String?), rs.read(String?), rs.read(Int64?),
        rs.read(String?))
    end
  end
end
