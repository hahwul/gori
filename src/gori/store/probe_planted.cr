require "db"
require "json"

module Gori
  class Store
    # --- planted probe tokens (V57) ------------------------------------------
    #
    # The ledger behind second-order reflection (#2273): one row per marker an active check put
    # in a request. See the V57 migration comment for why it outlives the scan.

    # Newest rows kept. A probed surface plants one token per parameter per rule, so this is a
    # few hundred surfaces; it also bounds the odds that a token-shaped string a target emits
    # on its own equals a live row (cap / 2^32).
    PROBE_PLANTED_CAP = 20_000
    # A token older than this neither matches nor stays.
    PROBE_PLANTED_MAX_AGE = 30.days

    record PlantedToken,
      id : Int64,
      created_at : Int64,
      token : String,
      rule_id : String,
      location : String,
      name : String,
      host : String,
      flow_id : Int64?

    # Record the tokens one request carried, as {token, location, name}, and evict past the
    # count and age bounds in the same write. INSERT OR IGNORE on the UNIQUE token: a token is
    # minted once, so a collision is the same plant recorded twice.
    def insert_probe_planted(marks : Array({String, String, String}), rule_id : String,
                             host : String, flow_id : Int64?,
                             cap : Int32 = PROBE_PLANTED_CAP) : Nil
      return if marks.empty?
      ts = now_us
      exec_task ->(c : DB::Connection) {
        marks.each do |(token, location, name)|
          c.exec("INSERT OR IGNORE INTO probe_planted_tokens (created_at, token, rule_id, " \
                 "location, name, host, flow_id) VALUES (?,?,?,?,?,?,?)",
            ts, token, rule_id, location, name, host, flow_id)
        end
        # AUTOINCREMENT ids only grow and both evictions take the oldest rows, so the ids
        # above `MAX(id) - cap` are exactly the newest `cap`.
        c.exec("DELETE FROM probe_planted_tokens WHERE created_at < ? " \
               "OR id <= (SELECT MAX(id) FROM probe_planted_tokens) - ?",
          ts - PROBE_PLANTED_MAX_AGE.total_microseconds.to_i64, cap)
        nil
      }, background: true
    end

    # The live ledger rows among `tokens`, oldest plant first, in ONE keyed read: a response
    # that holds many token-shaped strings costs a statement, not one per string. The tokens
    # ride one JSON parameter, so the statement text (and its cached plan) is the same for
    # any count. `max_age: nil` also answers for a row past its age that no later insert has
    # evicted yet, for a reader that only names the plant.
    def probe_planted(tokens : Array(String), max_age : Time::Span? = PROBE_PLANTED_MAX_AGE) : Array(PlantedToken)
      rows = [] of PlantedToken
      return rows if tokens.empty?
      floor = max_age ? now_us - max_age.total_microseconds.to_i64 : Int64::MIN
      @db.query("SELECT id, created_at, token, rule_id, location, name, host, flow_id " \
                "FROM probe_planted_tokens WHERE token IN (SELECT value FROM json_each(?)) " \
                "AND created_at >= ? ORDER BY id", tokens.to_json, floor) do |rs|
        rs.each do
          rows << PlantedToken.new(rs.read(Int64), rs.read(Int64), rs.read(String), rs.read(String),
            rs.read(String), rs.read(String), rs.read(String), rs.read(Int64?))
        end
      end
      rows
    end
  end
end
