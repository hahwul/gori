require "db"

module Gori
  class Store
    # --- HTTP/2 raw-frame log ------------------------------------------------

    def insert_h2_connection(host : String, port : Int32, alpn : String) : Int64
      ts = now_us
      exec_insert("INSERT INTO h2_connections (created_at, host, port, alpn) VALUES (?,?,?,?)", ts, host, port, alpn)
    end

    # Records one raw h2 frame, FIRE-AND-FORGET — never blocks the caller (the h2
    # relay pump). The frame queues to the writer (batched there); if the writer is
    # saturated it is DROPPED and a counter bumped, rather than backpressuring the
    # relay's forwarding loop. No reply is awaited (the relay never needs the id).
    def insert_h2_frame(conn_id : Int64, direction : String, type : UInt8, flags : UInt8,
                        stream_id : UInt32, payload : Bytes) : Nil
      # A frame with no connection row to hang off is not a log entry, it is landfill, and it
      # is the ONE kind of row the retention sweep can never take back: the sweep reaps
      # `h2_frames WHERE conn_id IN (SELECT id FROM h2_connections WHERE <stale>)`, and there is
      # no `h2_connections` row with id 0 for it to select. Measured: 6 such frames survived a
      # sweep that took the flow table from 20 rows to 2, and they stay for the life of the file
      # (only `compact --h2-frames`, which drops the whole log, gets rid of them).
      #
      # 0 arrives two ways, and both mean "do not log": `FlowSink#on_h2_open`'s default returns
      # it for a sink that keeps no frame log, and `StoreSink#on_h2_open` returns it when
      # `insert_h2_connection` did not commit. Guarded here rather than in the sink so every
      # caller is covered by one rule — the sink's two siblings, `on_response` and
      # `on_ws_message`, already refuse a non-positive parent id for the same reason.
      #
      # NOT counted in `h2_frames_dropped`: that number is labelled "the writer was saturated"
      # where the TUI shows it, and this is not that.
      enqueue_frame(conn_id, direction, type.to_i64, flags.to_i32, stream_id.to_i64, payload)
    end

    # One HTTP/3 frame of an intercepted connection (#825), into the SAME log: the connection
    # row says `alpn = h3` and the pane reads the type by that. Fire-and-forget like its
    # twin. A separate entry because the type is a varint (a reserved "grease" type is far
    # past one octet), a QUIC stream id is 62 bits, and an HTTP/3 frame has no flags.
    def insert_h3_frame(conn_id : Int64, direction : String, type : UInt64, stream_id : Int64,
                        payload : Bytes) : Nil
      enqueue_frame(conn_id, direction, type.to_i64, 0, stream_id, payload)
    end

    private def enqueue_frame(conn_id : Int64, direction : String, type : Int64, flags : Int32,
                              stream_id : Int64, payload : Bytes) : Nil
      return if conn_id <= 0
      op = InsertH2Frame.new(conn_id, now_us, direction, type, flags, stream_id, payload)
      select
      when @writes.send(op)
        # queued
      else
        @h2_frames_dropped.add(1) # writer saturated — drop the raw frame, keep the flow
      end
    rescue Channel::ClosedError
      # store closing (Store#close closed @writes) — drop the late frame instead of
      # raising on the relay fiber mid-shutdown
    end

    # The connection's raw frame log. With `limit`, returns the MOST RECENT `limit`
    # frames (still ascending for display) so the detail view can bound memory on a
    # pathological connection — the caller shows a count-based "older not loaded"
    # note (see count_h2_frames). nil limit = all. A metadata-only read leaves payloads empty.
    def h2_frames(conn_id : Int64, limit : Int32? = nil, *, include_payload : Bool = true) : Array(H2Frame)
      list = [] of H2Frame
      cols = h2_frame_cols(include_payload)
      q, args = if lim = limit
                  {"SELECT #{cols} FROM h2_frames WHERE conn_id = ? ORDER BY id DESC LIMIT ?",
                   [conn_id, lim.to_i64] of DB::Any}
                else
                  {"SELECT #{cols} FROM h2_frames WHERE conn_id = ? ORDER BY id", [conn_id] of DB::Any}
                end
      @db.query(q, args: args) do |rs|
        rs.each { list << read_h2_frame(rs) }
      end
      # The index supplies the newest rows directly. Reverse them without a SQLite sort.
      limit ? list.reverse! : list
    end

    # The newest `limit` frames and the connection's full count, or nil when `held`, a window
    # read earlier with its `held_total`, is still the answer. Only frames past `held`'s last id
    # are read when they account for the whole difference in count; anything else (a retention
    # sweep took old ones) reads the window again.
    def h2_frame_window(conn_id : Int64, limit : Int32, *, held : Array(H2Frame)? = nil,
                        held_total : Int32 = 0) : {Array(H2Frame), Int32}?
      if held && (last = held.last?)
        added = [] of H2Frame
        total, newest = @db.query_one("SELECT COUNT(*), COALESCE(MAX(id), 0) FROM h2_frames WHERE conn_id = ?",
          conn_id, as: {Int64, Int64})
        grew = total - held_total
        return nil if grew == 0 && newest == last.id
        if 0 < grew < limit
          @db.query("SELECT #{h2_frame_cols(false)} FROM h2_frames WHERE conn_id = ? AND id > ? AND id <= ? ORDER BY id",
            conn_id, last.id, newest) { |rs| rs.each { added << read_h2_frame(rs) } }
          if added.size == grew
            return {held[{held.size + added.size - limit, 0}.max..] + added, total.to_i}
          end
        end
      end
      {h2_frames(conn_id, limit, include_payload: false), count_h2_frames(conn_id)}
    end

    private def h2_frame_cols(include_payload : Bool) : String
      "id, conn_id, created_at, direction, stream_id, type, flags, length, #{include_payload ? "payload" : "X''"}"
    end

    private def read_h2_frame(rs : DB::ResultSet) : H2Frame
      H2Frame.new(
        rs.read(Int64), rs.read(Int64), rs.read(Int64), rs.read(String),
        rs.read(Int64), rs.read(Int64), rs.read(Int32), rs.read(Int32), rs.read(Bytes))
    end

    def count_h2_frames(conn_id : Int64) : Int32
      @db.scalar("SELECT COUNT(*) FROM h2_frames WHERE conn_id = ?", conn_id).as(Int64).to_i
    end

    # The column list every `ws_messages` read shares: the six V7 shape columns in
    # `Store.read_ws_shape`'s order, then V51's `origin`. It was spelled out three times, and a
    # fourth omission here is how a reader silently starts handing back `Shape::DEFAULT` for a
    # frame that had RSV1 set.
    WS_MESSAGE_COLS = "id, flow_id, repeater_id, created_at, direction, opcode, payload, " \
                      "fin, rsv, masked, mask_key, frames, declared_len, origin"

    private def read_ws_messages(q : String, args : Array(DB::Any), db : DB::Database | DB::Connection = @db) : Array(WsMessage)
      msgs = [] of WsMessage
      db.query(q, args: args) do |rs|
        rs.each do
          msgs << WsMessage.new(rs.read(Int64), rs.read(Int64), rs.read(Int64?), rs.read(Int64),
            rs.read(String), rs.read(Int32), rs.read(Bytes), Store.read_ws_shape(rs), rs.read(String?))
        end
      end
      msgs
    end

    record WsHistoryWindow, messages : Array(WsMessage), total : Int32, matches : Int32, append : Bool

    # History keeps the newest window. If its count and the rows after its last ID agree,
    # only those new rows need to cross the SQLite boundary. Read both in one snapshot.
    def ws_history_window(flow_id : Int64, limit : Int32, match : QL::SqlTerm? = nil,
                          *, cursor : {Int64, Int32}? = nil) : WsHistoryWindow
      where, args = ws_where(flow_id, match)
      @db.transaction do |tx|
        conn = tx.connection
        total = conn.scalar("SELECT COUNT(*) FROM ws_messages WHERE flow_id = ?", flow_id).as(Int64).to_i
        matches = match ? conn.scalar("SELECT COUNT(*) FROM ws_messages WHERE #{where}", args: args).as(Int64).to_i : total
        if cursor && matches > 0
          last_id, previous_count = cursor
          added = matches - previous_count
          if 0 <= added < limit
            delta = ws_history_tail(conn, "#{where} AND id > ?", args + [last_id] of DB::Any, limit)
            next WsHistoryWindow.new(delta, total, matches, true) if delta.size == added
          end
        end
        rows = matches == 0 ? [] of WsMessage : ws_history_tail(conn, where, args, limit)
        WsHistoryWindow.new(rows, total, matches, false)
      end || raise DB::Error.new("WebSocket History read was rolled back")
    end

    private def ws_history_tail(conn : DB::Connection, where : String, args : Array(DB::Any), limit : Int32) : Array(WsMessage)
      # The flow index supplies the newest rows first. Reverse only the selected rows.
      read_ws_messages("SELECT #{WS_MESSAGE_COLS} FROM ws_messages WHERE #{where} ORDER BY id DESC LIMIT ?",
        args + [limit.to_i64] of DB::Any, conn).reverse!
    end

    # The flow's captured WS message log. With `limit`, returns the MOST RECENT
    # `limit` messages (ascending for display) to bound the detail view; nil = all.
    # `match` (a `QL.ws_message_cond` / `QL.ws_match` clause) narrows the log in SQL, so the
    # narrowed list reaches messages older than any display window.
    def ws_messages(flow_id : Int64, limit : Int32? = nil, match : QL::SqlTerm? = nil) : Array(WsMessage)
      cols = WS_MESSAGE_COLS
      where, args = ws_where(flow_id, match)
      q = if lim = limit
            args << lim.to_i64
            "SELECT * FROM (SELECT #{cols} FROM ws_messages WHERE #{where} ORDER BY id DESC LIMIT ?) ORDER BY id"
          else
            "SELECT #{cols} FROM ws_messages WHERE #{where} ORDER BY id"
          end
      read_ws_messages(q, args)
    end

    # `flow_id = ?`, ANDed with a `match` clause when there is one.
    private def ws_where(flow_id : Int64, match : QL::SqlTerm?) : {String, Array(DB::Any)}
      args = [flow_id] of DB::Any
      return {"flow_id = ?", args} unless match
      args.concat(match[1])
      {"flow_id = ? AND #{match[0]}", args}
    end

    # Frames on a flow with id AFTER `after_id`, OLDEST-first, up to `limit`. Lets the Probe WS
    # rescan page forward from its per-flow high-water-mark and cover every frame exactly once,
    # even when more than a full window accumulated unscanned (a dropped-event burst) or the flow
    # was evicted from the analyzed-set and re-scanned.
    # `payload_max` cuts each payload in SQL for a reader that only wants its start: a frame is
    # up to 16 MiB, so a page of them read whole is not bounded by `limit`.
    def ws_messages_after(flow_id : Int64, after_id : Int64, limit : Int32,
                          match : QL::SqlTerm? = nil, *, payload_max : Int32? = nil) : Array(WsMessage)
      where, args = ws_where(flow_id, match)
      args << after_id << limit.to_i64
      cols = ws_message_cols(args, payload_max)
      read_ws_messages("SELECT #{cols} FROM ws_messages WHERE #{where} AND id > ? ORDER BY id LIMIT ?", args)
    end

    # `WS_MESSAGE_COLS` with the payload cut to `payload_max`, whose arguments go in FRONT of
    # `args`. Not a bare `substr`, which answers NULL for an empty blob.
    private def ws_message_cols(args : Array(DB::Any), payload_max : Int32?) : String
      return WS_MESSAGE_COLS unless payload_max
      args.unshift(payload_max, payload_max)
      WS_MESSAGE_COLS.sub("payload", "CASE WHEN length(payload) > ? THEN substr(payload, 1, ?) ELSE payload END")
    end

    # Frames on a REPEATER tab with id AFTER `after_id`, OLDEST-first, up to `limit` — the
    # repeater twin of `ws_messages_after`, and it exists for the same reason: the limited form
    # of `ws_messages_for_repeater` below returns the NEWEST `limit` rows (that bound is for the
    # detail VIEW), which is the wrong end for a scanner. The headless probe scan asked for 200
    # and so read only the tail of the tab.
    #
    # Be precise about what that covers today, because the rows here are not a captured
    # transcript: `update_repeater_ws_messages` is their ONLY writer and it hardcodes
    # `direction "out"`, so a repeater tab holds the operator's authored SEND script and
    # nothing else — `WsEngine::Result#messages` (what the origin answered) is rendered by the
    # surfaces and never persisted. So this fixes a send script longer than 200 messages, and
    # the server frames of a Repeater-driven socket remain outside the headless scan's reach
    # entirely. Closing that needs a writer for the inbound side, not a different read.
    def ws_messages_for_repeater_after(repeater_id : Int64, after_id : Int64, limit : Int32,
                                       *, payload_max : Int32? = nil) : Array(WsMessage)
      args = [repeater_id, after_id, limit.to_i64] of DB::Any
      cols = ws_message_cols(args, payload_max)
      read_ws_messages("SELECT #{cols} FROM ws_messages WHERE repeater_id = ? AND id > ? ORDER BY id LIMIT ?", args)
    end

    def ws_messages_for_repeater(repeater_id : Int64, limit : Int32? = nil) : Array(WsMessage)
      cols = WS_MESSAGE_COLS
      q, args = if lim = limit
                  {"SELECT * FROM (SELECT #{cols} FROM ws_messages WHERE repeater_id = ? ORDER BY id DESC LIMIT ?) ORDER BY id",
                   [repeater_id, lim.to_i64] of DB::Any}
                else
                  {"SELECT #{cols} FROM ws_messages WHERE repeater_id = ? ORDER BY id", [repeater_id] of DB::Any}
                end
      read_ws_messages(q, args)
    end

    def count_ws_messages(flow_id : Int64, match : QL::SqlTerm? = nil) : Int32
      where, args = ws_where(flow_id, match)
      @db.scalar("SELECT COUNT(*) FROM ws_messages WHERE #{where}", args: args).as(Int64).to_i
    end
  end
end
