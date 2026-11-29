require "db"

module Gori
  class Store
    # Each rule: {id, kind (include|exclude), match_type (host|string|regex), pattern}.
    # ORDER BY id so the TUI list is stable (insertion order); Scope owns the semantics.
    def scope_rules : Array({Int64, String, String, String})
      rules = [] of {Int64, String, String, String}
      @db.query("SELECT id, kind, match_type, pattern FROM scope_rules ORDER BY id") do |rs|
        rs.each { rules << {rs.read(Int64), rs.read(String), rs.read(String), rs.read(String)} }
      end
      rules
    end

    # The scope rules and the `keys` settings as ONE read: a single SELECT is one SQLite snapshot,
    # so a reader (a capture's 2 s reload) never pairs the rules from before a `scope sync` with
    # the sandbox flag or bypass list from after it. Settings absent from the table are absent
    # from the hash.
    def scope_snapshot(keys : Array(String)) : {Array({Int64, String, String, String}), Hash(String, String)}
      rules = [] of {Int64, String, String, String}
      settings = {} of String => String
      marks = keys.map { "?" }.join(", ")
      sql = "SELECT 0, id, kind, match_type, pattern FROM scope_rules " \
            "UNION ALL SELECT 1, 0, key, value, '' FROM settings WHERE key IN (#{marks}) ORDER BY 1, 2"
      @db.query(sql, args: keys.map(&.as(DB::Any))) do |rs|
        rs.each do
          table = rs.read(Int64)
          id = rs.read(Int64)
          a, b, c = rs.read(String?), rs.read(String?), rs.read(String?)
          if table == 0
            rules << {id, a || "", b || "", c || ""}
          elsif a && b
            settings[a] = b
          end
        end
      end
      {rules, settings}
    end

    # The scope GENERATION: a counter in `settings` bumped, in the same transaction, by every
    # write that changes the scope rules, the scope lens, the Sandbox or the bypass list. A host
    # reads it after a `scope sync` and waits for a running capture to report it as applied
    # (`.capture.status` / `--ready-file` `applied_generation`) instead of sleeping out the reload.
    # Bumped by this build's writers only: a change made by an older gori reloads as before but
    # leaves the number where it was.
    SCOPE_GENERATION_KEY = "scope_generation"
    # `Scope::SETTING_ENABLED`, `SETTING_SANDBOX`, `SETTING_BYPASS`, spelled here because the
    # store loads before the Scope (spec/scope_spec.cr holds them equal).
    SCOPE_GENERATION_SETTINGS = {"scope_enabled", "scope_sandbox", "scope_bypass_hosts"}
    BUMP_SCOPE_GENERATION     = "INSERT INTO settings (key, value) VALUES ('#{SCOPE_GENERATION_KEY}', '1') " \
                                "ON CONFLICT(key) DO UPDATE SET value = CAST(CAST(value AS INTEGER) + 1 AS TEXT)"

    # The current scope generation (0 before any change by this build).
    def scope_generation : Int64
      setting(SCOPE_GENERATION_KEY).try(&.to_i64?) || 0_i64
    end

    def add_scope_rule(kind : String, match_type : String, pattern : String) : Nil
      exec_task ->(c : DB::Connection) {
        added = c.exec("INSERT OR IGNORE INTO scope_rules (kind, match_type, pattern) VALUES (?, ?, ?)", kind, match_type, pattern)
        c.exec(BUMP_SCOPE_GENERATION) if added.rows_affected > 0
        nil
      }
    end

    # Returns whether the rule was actually changed (false = no such id, the store was
    # busy/locked/closing, or the new triple is already another rule's).
    #
    # `UPDATE OR IGNORE`, and that is not cosmetic. A plain UPDATE colliding with the table's
    # UNIQUE(kind, match_type, pattern) RAISES inside the writer's transaction, and the cost of
    # that raise is out of all proportion to the edit: it rolls back the whole BATCH — the
    # captured flows the writer happened to group with it — and it leaves the driver's cached
    # prepared statement holding an error that sqlite only reports when the statement is
    # FINALIZED, which is when the writer hands its connection back at `Store#close`. That
    # raise, in the teardown, is what used to make gori hang on exit (see writer_loop). OR
    # IGNORE turns the collision into a no-op, so nothing is poisoned and nothing unrelated is
    # lost; `changes()` inside the same transaction is what still reports it as not applied.
    def update_scope_rule(id : Int64, kind : String, match_type : String, pattern : String) : Bool
      # The bump runs only when the UPDATE changed a row, so `changes()` (which `exec_task_row`
      # reads after the closure) still answers for the edit itself.
      exec_task_row ->(c : DB::Connection) {
        changed = c.exec("UPDATE OR IGNORE scope_rules SET kind = ?, match_type = ?, pattern = ? WHERE id = ?", kind, match_type, pattern, id)
        c.exec(BUMP_SCOPE_GENERATION) if changed.rows_affected > 0
        nil
      }
    end

    # Returns whether the write committed (false = store busy/locked/closing).
    def remove_scope_rule(id : Int64) : Bool
      exec_task_ok ->(c : DB::Connection) {
        c.exec(BUMP_SCOPE_GENERATION) if c.exec("DELETE FROM scope_rules WHERE id = ?", id).rows_affected > 0
        nil
      }
    end

    # Make the rule set exactly `rules` ({kind, match_type, pattern}) and set the given scope
    # settings, in ONE transaction (`gori run project scope sync`). A rule already present keeps
    # its row and id; only the difference is written. `rules` nil leaves the rules exactly as they
    # are in the store at commit time — a peer's edit made meanwhile included — rather than
    # rewriting them from a copy read earlier. A reader — a capture's 2 s reload, the TUI poll —
    # sees the old scope or the new one, never one part-way between, which matters because the
    # Sandbox gates every captured request on it. The generation moves once. True when it
    # committed.
    def sync_scope_rules(rules : Array({String, String, String})?, settings : Array({String, String})) : Bool
      exec_task_ok ->(c : DB::Connection) {
        if wanted = rules
          sync_rule_rows(c, wanted)
        end
        settings.each do |(key, value)|
          c.exec("INSERT INTO settings (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = ?", key, value, value)
        end
        c.exec(BUMP_SCOPE_GENERATION)
        nil
      }
    end

    private def sync_rule_rows(c : DB::Connection, rules : Array({String, String, String})) : Nil
      current = [] of {Int64, String, String, String}
      c.query("SELECT id, kind, match_type, pattern FROM scope_rules") do |rs|
        rs.each { current << {rs.read(Int64), rs.read(String), rs.read(String), rs.read(String)} }
      end
      wanted = rules.to_set
      current.each do |(id, kind, type, pattern)|
        c.exec("DELETE FROM scope_rules WHERE id = ?", id) unless wanted.includes?({kind, type, pattern})
      end
      have = current.map { |(_, kind, type, pattern)| {kind, type, pattern} }.to_set
      rules.each do |rule|
        next if have.includes?(rule)
        c.exec("INSERT OR IGNORE INTO scope_rules (kind, match_type, pattern) VALUES (?, ?, ?)", *rule)
      end
    end
  end
end
