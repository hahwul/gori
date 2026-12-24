require "../ascii_bytes"
require "../env"
require "../captured_text"

module Gori
  class Store
    # What a Repeater, Fuzzer, Miner or Sequencer row's `flow_id` holds for a capture that names no
    # flow here: its flow was deleted, or it came from a frozen copy or another tool's result. A
    # record reads it back as `flow_id` nil and `captured?` true.
    CAPTURED = 0_i64

    # Each session table with the column that holds its request.
    private SESSION_TABLES = {"repeaters" => "request", "fuzz_sessions" => "template",
                              "miner_sessions" => "request", "sequencer_sessions" => "request"}
    private MARKER = "§".to_slice

    # Whether a draft would send this captured request as anything else: a `$ENV`/`$BIND`/`$GEN`
    # filled in, a `§…§` rendered, a bare LF in the head made CRLF. Or could once a marker closes
    # over it: a `¦` starts a command chain, whichever way it is spelled (`CapturedText`). For every
    # other capture the two readings are the same bytes, and its row becomes a draft when the flow
    # goes: marking it as well would only leave the `$ENV.TOKEN` the operator typed into it unfilled.
    #
    # `parts` go out beside the head: the body, and the WebSocket frames that came with it.
    def self.draft_reads_otherwise?(head : Bytes, parts : Array(Bytes) = [] of Bytes) : Bool
      token_or_marker?(head) || parts.any? { |part| token_or_marker?(part) } ||
        Env.normalize_wire(String.new(head)) != head
    end

    private def self.token_or_marker?(bytes : Bytes) : Bool
      Env.may_contain_tokens?(bytes) || marker?(bytes) || chain?(bytes)
    end

    private def self.marker?(bytes : Bytes) : Bool
      !AsciiBytes.index(bytes, MARKER).nil?
    end

    private def self.chain?(bytes : Bytes) : Bool
      CapturedText.spells?(bytes, '¦')
    end

    # The `flow_id` of a new row holding `text`, whose `captured` part no flow here holds. nil for a
    # draft. `frames` and `markers` as in the two questions it asks.
    def self.captured_ref(captured : String?, text : String, frames : Array(Bytes) = [] of Bytes, *,
                          markers : Bool = true) : Int64?
      return nil if captured.nil? || typed_over?(text, captured, markers: markers)
      CAPTURED if draft_reads_otherwise?((captured.empty? ? text : captured).to_slice, frames)
    end

    # Whether `text` holds a name, or a `§`, that `captured` did not bring, so that the operator
    # typed it. A row says one thing for all of its text, and what they typed has to keep working:
    # such a session is a draft once its flow is gone. `markers: false` for a Fuzzer template, whose
    # `§` are its positions. `captured` is "" where that part is unknown, and a `§` may then be its.
    #
    # But never a draft with a marker and a capture's `¦` in it: that chain may be the page's, and
    # a draft runs it.
    def self.typed_over?(text : String, captured : String, *, markers : Bool = true) : Bool
      if markers && marker?(text.to_slice)
        return false if chain?(captured.to_slice)
        return true if !captured.empty? && !marker?(captured.to_slice)
      end
      names = Env.literal_keys(text)
      !names.empty? && !names.subset_of?(Env.literal_keys(captured))
    end

    # Before the flows in `ids` (nil: all of them) go, mark the sessions that still hold only what
    # their capture brought, where that has to stay one. `detach_flow_refs` then clears the rest.
    # Asked now, while there is a flow to tell what was typed into the session since.
    private def keep_captured_refs(conn : DB::Connection, ids : Array(Int64)?) : Nil
      args = (ids || [] of Int64).map(&.as(DB::Any))
      named = ids ? "flow_id IN (#{(1..ids.size).join(", ") { |i| "?#{i}" }})" : "flow_id > 0"
      linked = [] of Int64
      conn.query(SESSION_TABLES.keys.join(" UNION ") { |t| "SELECT flow_id FROM #{t} WHERE typeof(flow_id) = 'integer' AND #{named}" },
        args: args) { |rs| rs.each { linked << rs.read(Int64) } }
      linked.each do |id|
        next unless captured = flow_text_kept(conn, id)
        SESSION_TABLES.each do |table, column|
          rows = [] of Int64
          conn.query("SELECT id, CAST(#{column} AS BLOB) FROM #{table} WHERE flow_id = ?", id) do |rs|
            rs.each do
              row = rs.read(Int64)
              text = String.new(rs.read(Bytes?) || Bytes.empty)
              rows << row unless Store.typed_over?(text, captured, markers: table == "repeaters")
            end
          end
          rows.each { |row| conn.exec("UPDATE #{table} SET flow_id = #{CAPTURED} WHERE id = ?", row) }
        end
      end
    end

    # A session whose capture has no flow left, saved with something the operator typed.
    private def release_captured_ref(conn : DB::Connection, table : String, id : Int64) : Nil
      conn.exec("UPDATE #{table} SET flow_id = NULL WHERE id = ? AND flow_id = #{CAPTURED}", id)
    end

    # The request of flow `id` as text, or nil when a draft would send it as it is.
    private def flow_text_kept(conn : DB::Connection, id : Int64) : String?
      row = conn.query_one?("SELECT CAST(request_head AS BLOB), CAST(request_body AS BLOB) FROM flows WHERE id = ?", id,
        as: {Bytes?, Bytes?})
      return nil unless row
      head = row[0] || Bytes.empty
      parts = [row[1]].compact
      # Its client's frames too: a session copies them as its own messages.
      conn.query("SELECT CAST(payload AS BLOB) FROM ws_messages WHERE flow_id = ? AND repeater_id IS NULL " \
                 "AND direction = 'out'", id) { |rs| rs.each { rs.read(Bytes?).try { |p| parts << p } } }
      "#{String.new(head)}#{row[1].try { |body| String.new(body) }}" if Store.draft_reads_otherwise?(head, parts)
    end
  end
end
