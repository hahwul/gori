require "db"

module Gori
  class Store
    # --- Repeater workbench tabs (persisted + cross-session synced) -------------
    # Writes go through exec_task on the long-lived writer connection. That IS a
    # different connection from the read pool, so PRAGMA data_version (polled on a
    # pool connection) DOES bump for our own commits — the TUI's apply_external_change
    # / reconcile must soft-sync and skip unchanged rows, not assume "own writes are
    # invisible". Callers that full-restore on every poll self-clobber.

    # `repeaters.request` is declared TEXT (schema.cr) but every CURRENT insert/update
    # binds it as `Bytes`, which SQLite stores as BLOB regardless of the column's
    # declared affinity — see the V2 migration's `CAST(request AS BLOB)` comment for the
    # history (an older gori bound it as a Crystal `String`, producing TEXT-storage-class
    # rows that silently truncated at an embedded NUL on read). That migration fixed data
    # existing at upgrade time, but it can't protect a row written LATER by a mismatched
    # writer — e.g. a `gori mcp`/TUI process still running an out-of-date binary against
    # an already-migrated project db, which is exactly how gori is meant to be run
    # long-lived alongside a dev rebuild. Every read below casts defensively so a
    # TEXT-storage-class value coerces to Bytes instead of `rs.read(Bytes)` raising an
    # unhandled DB::ColumnTypeMismatchError — which, left unhandled, doesn't just fail
    # that one row: `repeaters`/`repeaters_meta`/`repeaters_mcp` read ALL rows in a single
    # query, so one bad row crashed the entire CLI/TUI/MCP process and blocked every
    # Repeater operation for the project. CAST is a documented no-op on an
    # already-BLOB-storage value, so this never changes behavior for the common case.
    REQUEST_COL = "CAST(request AS BLOB) AS request"

    # The request-side columns every projection below starts with, read by `read_head`.
    HEAD_COLS = "id, target, #{REQUEST_COL}, http2, auto_content_length, flow_id, position"
    # A whole row, response BLOBs included, read by `read_full`.
    FULL_COLS = "#{HEAD_COLS}, response_head, response_body, response_error, response_duration_us, " \
                "name, sni, tags, ws_keep_key, ws_http_only, tls_preset, response_request_sha256, http3, response_incomplete"

    # Full repeater rows INCLUDING the persisted response BLOBs. Used once at project
    # open to seed each tab's last response (V11). NOT for the recurring reconcile
    # poll — use `repeaters_meta` there to avoid re-materializing every tab's
    # (potentially multi-MB) response on each cross-session commit.
    def repeaters : Array(RepeaterRecord)
      list = [] of RepeaterRecord
      @db.query("SELECT #{FULL_COLS} FROM repeaters ORDER BY position, id") do |rs|
        rs.each { list << read_full(rs) }
      end
      list
    end

    # Request-side metadata only (no response BLOBs) — for the 750ms reconcile poll,
    # which only converges target/request/flags/position and never reads the
    # response (responses are personal per session). Response fields stay nil.
    def get_repeater(id : Int64) : RepeaterRecord?
      repeater_row(@db, id)
    end

    private def repeater_row(db : DB::Database | DB::Connection, id : Int64) : RepeaterRecord?
      db.query("SELECT #{HEAD_COLS}, sni, name, ws_keep_key, ws_http_only, tls_preset, http3 FROM repeaters WHERE id = ?", id) do |rs|
        return RepeaterRecord.new(*read_head(rs),
          sni: rs.read(String?), name: rs.read(String?), ws_keep_key: rs.read(Int32) != 0,
          ws_http_only: rs.read(Int32) != 0, tls_preset: rs.read(String?),
          http3: rs.read(Int32) != 0) if rs.move_next
      end
      nil
    end

    # One full Repeater row including its persisted response body.
    def get_repeater_full(id : Int64) : RepeaterRecord?
      @db.query("SELECT #{FULL_COLS} FROM repeaters WHERE id = ?", id) do |rs|
        return read_full(rs) if rs.move_next
      end
      nil
    end

    # The pager needs only the saved answer. A missing row and an
    # existing tab with no answer (nil head) have different diagnostics.
    def repeater_response_parts(id : Int64) : {Bytes?, Bytes?}?
      @db.query_one?("SELECT response_head, response_body FROM repeaters WHERE id = ?", id,
        as: {Bytes?, Bytes?})
    end

    # The request side of every row, and whether it was answered (`response_body_size` or
    # `response_error`, as `repeaters_mcp` reads them) without the answer itself.
    def repeaters_meta : Array(RepeaterRecord)
      list = [] of RepeaterRecord
      @db.query("SELECT #{HEAD_COLS}, sni, ws_keep_key, ws_http_only, tls_preset, name, tags, http3, response_error, " \
                "IFNULL(length(response_body), CASE WHEN length(response_head) > 0 THEN 0 END), response_request_sha256, " \
                "response_duration_us, response_incomplete " \
                "FROM repeaters ORDER BY position, id") do |rs|
        rs.each do
          list << RepeaterRecord.new(*read_head(rs),
            sni: rs.read(String?), ws_keep_key: rs.read(Int32) != 0, ws_http_only: rs.read(Int32) != 0,
            tls_preset: rs.read(String?), name: rs.read(String?), tags: rs.read(String?),
            http3: rs.read(Int32) != 0, response_error: rs.read(String?), response_body_size: rs.read(Int64?),
            response_request_sha256: rs.read(String?), response_duration_us: rs.read(Int64?),
            response_incomplete: rs.read(Int64?).try(&.!=(0)))
        end
      end
      list
    end

    # Every tab's id in strip order, and nothing else.
    def repeater_ids : Array(Int64)
      @db.query_all("SELECT id FROM repeaters ORDER BY position, id", as: Int64)
    end

    # Which stored frames session `id` holds, as {newest row, when it was written}, or nil when
    # it has none. Every write replaces the whole set, so this moves whenever they do. The time
    # is needed beside the id: a deleted newest row hands its id to the next insert.
    def repeater_frames_stamp(id : Int64) : {Int64, Int64}?
      @db.query_one?("SELECT id, created_at FROM ws_messages WHERE repeater_id = ? ORDER BY id DESC LIMIT 1",
        id, as: {Int64, Int64})
    end

    # Persisted repeater tabs for MCP: request-side fields plus the last response HEAD
    # (no response body, only its `length()`, which SQLite answers without reading the BLOB).
    # An empty body is stored as NULL (an empty `Bytes` binds as NULL), so an ANSWERED row
    # with no body — a 204, a 101 — is sized 0 by its head rather than read as never sent.
    def repeaters_mcp : Array(RepeaterRecord)
      list = [] of RepeaterRecord
      @db.query(
        "SELECT #{HEAD_COLS}, sni, name, tags, response_head, response_error, response_duration_us, " \
        "ws_keep_key, ws_http_only, tls_preset, " \
        "IFNULL(length(response_body), CASE WHEN length(response_head) > 0 THEN 0 END), http3 FROM repeaters ORDER BY position, id") do |rs|
        rs.each do
          list << RepeaterRecord.new(*read_head(rs),
            sni: rs.read(String?), name: rs.read(String?), tags: rs.read(String?),
            response_head: rs.read(Bytes?), response_error: rs.read(String?), response_duration_us: rs.read(Int64?),
            ws_keep_key: rs.read(Int32) != 0, ws_http_only: rs.read(Int32) != 0, tls_preset: rs.read(String?),
            response_body_size: rs.read(Int64?), http3: rs.read(Int32) != 0)
        end
      end
      list
    end

    # The `HEAD_COLS` of the current row, in order, as `RepeaterRecord.new`'s leading positionals.
    private def read_head(rs : DB::ResultSet)
      {rs.read(Int64), rs.read(String), rs.read(Bytes),
       rs.read(Int32) != 0, rs.read(Int32) != 0, rs.read(Int64?), rs.read(Int32)}
    end

    private def read_full(rs : DB::ResultSet) : RepeaterRecord
      RepeaterRecord.new(*read_head(rs),
        rs.read(Bytes?), rs.read(Bytes?), rs.read(String?), rs.read(Int64?), rs.read(String?), rs.read(String?),
        tags: rs.read(String?), ws_keep_key: rs.read(Int32) != 0, ws_http_only: rs.read(Int32) != 0,
        tls_preset: rs.read(String?), response_request_sha256: rs.read(String?),
        http3: rs.read(Int32) != 0, response_incomplete: rs.read(Int64?).try(&.!=(0)))
    end

    # The position a NEW tab appends at: one past the highest in use — the same
    # `COALESCE(MAX(position), -1) + 1` every other ordered table here computes
    # (`color_rules`, `match_rules`, `display_columns`).
    #
    # Every caller used to pass the row COUNT instead, which is the same number only while
    # the space is dense — and it was not, because nothing renumbered after a close. A
    # workbench left holding positions {0, 5, 9} handed the next tab position 3, dropping it
    # into the MIDDLE of a strip the operator had arranged. `set_repeater_positions` keeps the
    # space dense from here on; this makes an already-sparse project append correctly too.
    def next_repeater_position : Int32
      # Saturate rather than `.to_i32`-overflow. A caller can store `position: Int32::MAX`
      # (MCP `create_repeater` accepts the whole Int32 range), and `MAX(position) + 1` then
      # overflows `Int32` — an `OverflowError` that crashed the very next "new tab" on EVERY
      # surface, the TUI's `persist_new_repeater` (no rescue) included. Saturating parks the
      # new row at the end instead; a reorder renumbers the space dense again.
      nxt = @db.scalar("SELECT COALESCE(MAX(position), -1) + 1 FROM repeaters").as(Int64)
      nxt > Int32::MAX ? Int32::MAX : nxt.to_i32
    end

    # Returns the new row id (or 0 if the store is closing — the caller normalizes
    # 0 → nil so a later update never targets a bogus row).
    def insert_repeater(target : String, request : Bytes, http2 : Bool,
                        auto_cl : Bool, flow_id : Int64?, position : Int32, sni : String? = nil,
                        ws_keep_key : Bool = false, ws_http_only : Bool = false,
                        tls_preset : String? = nil, http3 : Bool = false) : Int64
      # A stale-grammar process must not mix two grammars into one database — see
      # `store/env_write_guard.cr`. Skipped for an EVIDENCE row (`flow_id`): a capture expands
      # nothing, so its `$id` is a byte the origin sent and re-spelling it would edit the record.
      if flow_id.nil? && (w = env_write)
        request = w.call(request, EnvMigration::Kind::Request)
        target = w.call(target, EnvMigration::Kind::Dial)
        sni = w.call(sni, EnvMigration::Kind::Dial)
      end
      ts = now_us
      exec_task ->(c : DB::Connection) {
        c.exec("INSERT INTO repeaters (created_at, updated_at, target, request, http2, auto_content_length, flow_id, position, sni, ws_keep_key, ws_http_only, tls_preset, http3) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)",
          ts, ts, target, request, http2 ? 1 : 0, auto_cl ? 1 : 0, flow_id, position, sni, ws_keep_key ? 1 : 0, ws_http_only ? 1 : 0, tls_preset, http3 ? 1 : 0)
        nil
      }
    end

    # Returns whether the write committed (false = store busy/locked/closing).
    #
    # `expected` is the row as the caller last read it. When another writer changed its request
    # side since, nothing is written and the answer is false, so an editor that was open the
    # whole time cannot overwrite an edit it never showed. Checked in the write's own
    # transaction. The caller tells this from a busy store by reading the row again.
    def update_repeater(id : Int64, target : String, request : Bytes, http2 : Bool, auto_cl : Bool,
                        sni : String? = nil, ws_keep_key : Bool = false,
                        ws_http_only : Bool = false, tls_preset : String? = nil,
                        http3 : Bool = false, *, edited : Bool = false, typed_over : Bool = false,
                        expected : RepeaterRecord? = nil) : Bool
      # Same guard as `insert_repeater`. The provenance has to be READ here (the caller does not
      # pass it), which is why the grammar comparison comes first: on the overwhelmingly common
      # write — this process and this database agreeing — `env_write` answers nil and no extra query
      # is made at all.
      if w = env_write
        if repeater_flow_id(id).nil?
          request = w.call(request, EnvMigration::Kind::Request)
          target = w.call(target, EnvMigration::Kind::Dial)
          sni = w.call(sni, EnvMigration::Kind::Dial)
        end
      end
      # `edited`: a headless edit of the request, which makes a capture with no flow left a draft
      # again, as `DraftMarkers.evidence?` reads an edited one that has its flow. `typed_over`: a TUI
      # tab's save, which does so only once the tab holds something typed (`Store.typed_over?`).
      #
      # `exec_task_row`, not `exec_task_ok`: a minimize `--apply` (CLI and MCP) reads this row,
      # spends seconds sending, and writes back — a peer that closed the tab in between must not
      # be answered "applied". See `update_repeater_response` for the same window on a send.
      stale = false
      written = exec_task_row ->(c : DB::Connection) {
        stale = request_side_moved?(c, id, expected)
        unless stale
          release_captured_ref(c, "repeaters", id) if typed_over
          if edited
            c.exec("UPDATE repeaters SET flow_id = NULL WHERE id = ? AND flow_id = #{CAPTURED} AND CAST(request AS BLOB) <> ?", id, request)
          end
          c.exec("UPDATE repeaters SET target = ?, request = ?, http2 = ?, auto_content_length = ?, sni = ?, ws_keep_key = ?, ws_http_only = ?, tls_preset = ?, http3 = ?, updated_at = ? WHERE id = ?",
            target, request, http2 ? 1 : 0, auto_cl ? 1 : 0, sni, ws_keep_key ? 1 : 0, ws_http_only ? 1 : 0, tls_preset, http3 ? 1 : 0, now_us, id)
        end
        nil
      }
      written && !stale # `changes()` still counts the statement before, when this one was not run
    end

    private def request_side_moved?(c : DB::Connection, id : Int64, expected : RepeaterRecord?) : Bool
      return false unless expected
      repeater_row(c, id).try(&.request_side) != expected.request_side
    end

    # Does a session row with this id exist right now? A narrow read for a caller that was just
    # answered false by one of the row-checked writes above and has to say WHICH of the two
    # things happened — the store refused the write, or the row is gone.
    def repeater_exists?(id : Int64) : Bool
      !@db.query_one?("SELECT 1 FROM repeaters WHERE id = ?", id, as: Int64).nil?
    rescue
      false
    end

    # The `flow_id` of one tab, or nil for a draft (and for an id that is gone). A narrow read for
    # the provenance question alone — `get_repeater` would pull the request blob with it.
    private def repeater_flow_id(id : Int64) : Int64?
      @db.query_one?("SELECT flow_id FROM repeaters WHERE id = ?", id, as: Int64?)
    rescue
      nil
    end

    # Set (or clear, with nil) a repeater tab's custom name — its own UPDATE, separate
    # from the request-side update_repeater so a rename never rewrites the request.
    #
    # Returns whether the write committed (false = store busy/locked/closing), like
    # update_repeater above: every surface that reports the new name back has to be able to
    # tell a commit from a rolled-back batch, which exec_task's rowid reply cannot.
    def set_repeater_name(id : Int64, name : String?) : Bool
      exec_task_ok ->(c : DB::Connection) {
        c.exec("UPDATE repeaters SET name = ?, updated_at = ? WHERE id = ?", name, now_us, id)
        nil
      }
    end

    # Set (or clear, with nil) a repeater tab's flat tags (V31) — its own narrow UPDATE,
    # like set_repeater_name, so tagging never rewrites the request. `tags` is the
    # space-joined token set; nil/blank clears it.
    #
    # Returns whether the write committed (false = store busy/locked/closing), like
    # set_repeater_name.
    def set_repeater_tags(id : Int64, tags : String?) : Bool
      exec_task_ok ->(c : DB::Connection) {
        c.exec("UPDATE repeaters SET tags = ?, updated_at = ? WHERE id = ?", tags, now_us, id)
        nil
      }
    end

    # Renumber the workbench DENSELY, in the given order: `ids[0]` becomes position 0 and so
    # on. The only writer of `position` other than `insert_repeater`.
    #
    # ONE batch, deliberately. A half-applied reorder is a scrambled strip and nothing else
    # would repair it — `position` had no UPDATE at all until this method, so a partial write
    # would be the workbench's permanent order.
    #
    # Renumbering rather than shifting one row is also a REPAIR. `insert_repeater`'s callers
    # pass the row COUNT as the new position, so closing a tab left a gap and the next insert
    # landed on a value a live row already held; `ORDER BY position, id` then broke the tie by
    # id, which SQLite REUSES (see `delete_repeater`). The strip stayed deterministic, but the
    # column stopped meaning "rank". Every caller here hands the full ordered id list, so it
    # does.
    #
    # Ids not present in `repeaters` are simply not matched by their UPDATE — the caller
    # decides whether an unknown id is an error, because a reorder and a post-delete
    # renumbering want opposite answers.
    #
    # Returns whether the write committed (false = store busy/locked/closing), like the two
    # label writes above.
    def set_repeater_positions(ids : Array(Int64)) : Bool
      set_session_positions("repeaters", ids)
    end

    # The same whole-strip renumbering for each table that holds a tool tab's sessions.
    private def set_session_positions(table : String, ids : Array(Int64)) : Bool
      exec_task_ok ->(c : DB::Connection) {
        ts = now_us
        ids.each_with_index do |id, i|
          c.exec("UPDATE #{table} SET position = ?, updated_at = ? WHERE id = ?", i, ts, id)
        end
        nil
      }
    end

    # Persist a repeater tab's LAST send result (V11) so it survives a reopen. Kept
    # separate from update_repeater (the request side) — called once each send
    # completes. `head` is the response head bytes (empty on error), `error` is set
    # only when the send failed. Via the writer connection, so this DOES bump the TUI
    # data_version poll; Repeater reconcile soft-syncs around it.
    #
    # Answers whether THIS ROW now holds the response: false for a rolled-back batch (store
    # busy/locked/closing) AND for an id no row has. The second half matters because every
    # headless send closes the store, dials for as long as the origin takes, and reopens to
    # write — `gori run repeater delete`, a TUI closing the tab or MCP `delete_repeater` can
    # remove the row inside that window, and an `UPDATE … WHERE id = ?` that matched nothing
    # used to commit and answer true, so the operator was told the response was on a tab that
    # no longer existed. `repeater_exists?` tells the two apart when the caller has to say which.
    #
    # `request_sha256` (V28) is `Evidence.request_digest` of the SAVED request bytes this
    # row held when the send went out — the request half of the pair this response completes.
    # Every send surface saves the tab BEFORE it dials (the TUI's `save_repeater_tab`, and
    # the CLI/MCP which send what the row already holds), so that digest is the row's own
    # request at that instant; a later edit changes the request and not the response, which
    # is exactly what `Evidence.from_repeater` reports as drift.
    #
    # KEYWORD-ONLY and WITHOUT a default, for the reason `Repeater::Result`'s tail states: a
    # silently-defaulted nil here is a response whose request cannot be checked, and the
    # failure mode is a freeze that says nothing rather than an error anyone sees. nil is
    # still passable — and is the honest value for a caller that genuinely does not know the
    # bytes — but it has to be written down.
    def update_repeater_response(id : Int64, head : Bytes, body : Bytes?, error : String?,
                                 duration_us : Int64, *, request_sha256 : String?, incomplete : Bool = false) : Bool
      exec_task_row ->(c : DB::Connection) {
        c.exec("UPDATE repeaters SET response_head = ?, response_body = ?, response_error = ?, response_duration_us = ?, response_request_sha256 = ?, response_incomplete = ?, updated_at = ? WHERE id = ?",
          head, body, error, duration_us, request_sha256, incomplete ? 1 : 0, now_us, id)
        nil
      }
    end

    # Returns whether the write committed (false = store busy/locked/closing).
    #
    # Cascades `entity_links`, unlike the deliberately-dangling FLOW case, and the difference
    # was id REUSE. Until V40 `repeaters.id` was `INTEGER PRIMARY KEY` without AUTOINCREMENT,
    # and repeaters are routinely deleted at the TOP of the id space — closing the newest tab —
    # which reset the counter immediately. So a link left pointing at repeater #1 read
    # `#1 (gone)` for as long as it took to open one more tab, and then resolved,
    # `stale: false`, to an UNRELATED request: an issue's evidence pointer confidently naming a
    # different URL, in the TUI overlay, both exports and MCP `list_links`. V40 made the id
    # permanent; the cascades stay, because a pointer at a tab that is gone still points at
    # nothing an operator can open.
    #
    # A flow link left dangling by retention pruning cannot re-bind: both prune paths delete
    # from the bottom (`WHERE id <= cutoff`), so `MAX(id)` survives and the next insert is
    # `max + 1`. Explicit History deletes and clears remove their links in the same transaction
    # because those paths can reuse ids. "Gone" is genuinely more informative than absent
    # THERE. Here it is a pointer that silently starts lying, which is worse than either.
    #
    # An issue's retest steps name repeaters with the same `ref_kind`/`ref_id` pair and had
    # the same hole (#1160): the step read "repeater #1 no longer exists" until the next tab
    # took id 1, then `retest run` sent that UNRELATED request and recorded a verdict on the
    # issue. They are DETACHED here rather than deleted: a step carries the operator's role
    # and assertion, and silently dropping one on a tab close shrinks the retest — a run of
    # the steps left can then PASS an issue its missing step would have failed. A detached
    # step keeps its row and keeps refusing as missing until it is removed and re-added; see
    # `Store::RetestStep#detached?` for the encoding.
    #
    # A Probe finding raised by a Repeater send names its tab in `sample_repeater_id`, and
    # promoting the finding links the new issue to that id. Left behind, it linked whatever tab
    # took the id next; it is cleared here, and the finding keeps its host, URLs and evidence.
    def delete_repeater(id : Int64) : Bool
      ts = now_us
      exec_task_ok ->(c : DB::Connection) {
        c.exec("DELETE FROM ws_messages WHERE repeater_id = ?", id)
        c.exec("DELETE FROM entity_links WHERE ref_kind = 'repeater' AND ref_id = ?", id)
        c.exec("UPDATE probe_issues SET sample_repeater_id = NULL WHERE sample_repeater_id = ?", id)
        c.exec("UPDATE issue_retest_steps SET ref_id = -ref_id, updated_at = ? " \
               "WHERE ref_kind = 'repeater' AND ref_id = ? AND ref_id > 0", ts, id)
        # A session slot's REFRESH steps (#1233) name repeaters by id too, and are detached the
        # same way and in the same transaction: a refresh that re-bound to whatever tab took
        # this id next would send an unrelated request as a login, automatically, before a
        # send. The slot keeps the step in its place, negated, and refuses to run it.
        raw = c.query_one?("SELECT value FROM settings WHERE key = ?", SESSION_SLOTS_KEY, as: String)
        if detached = SessionSlot.detach_refresh(raw, id)
          c.exec("UPDATE settings SET value = ? WHERE key = ?", detached, SESSION_SLOTS_KEY)
        end
        c.exec("DELETE FROM repeaters WHERE id = ?", id)
        nil
      }
    end

    # Replace a repeater session's outbound WebSocket messages.
    #
    # The author's payload is persisted VERBATIM — a store row is a claim that those exact
    # bytes are the author's, so a value that happens to match a session binding must NOT be
    # masked to `$KEY` here. `Env.mask_secrets` is a draft-/display-time transform; running
    # it on this WRITE path rewrote a live value the author typed (or, when seeded from a
    # `--flow`, a capture's own bytes) into `$CTOK`, which every later send (the TUI evidence
    # path, `gori run`, MCP) then put on the wire instead of what the author wrote. Binding
    # substitution belongs at the SEND seam (`Repeater::Sender#expand_messages` /
    # `RepeaterView#ws_out_messages`), which expands `$KEY` unless the frame is evidence.
    # This mirrors `insert_repeater` (request bytes stored verbatim) and `insert_ws_one`
    # (a captured frame stored verbatim).
    #
    # The V7 shape columns ride along, through the same `bind_ws_shape` the capture writer
    # uses. A session is the only place a `declared_len` can live at all — a length header
    # that disagrees with its payload cannot be read back off a wire, so it is authored once
    # and has to survive the round trip through here or it is not expressible twice.
    #
    # Returns whether the write committed (false = store busy/locked/closing). It matters
    # more here than on the two label writes: the batch opens with `DELETE FROM ws_messages`,
    # so a rollback leaves the session holding its PREVIOUS frames while the caller has
    # already reported the new count — the next send puts the old bytes on the wire.
    def update_repeater_ws_messages(id : Int64, messages : Array(WsOutMessage)) : Bool
      exec_task_ok ->(conn : DB::Connection) {
        conn.exec("DELETE FROM ws_messages WHERE repeater_id = ?", id)
        messages.each do |msg|
          ts = now_us
          # See insert_ws_one: an empty payload binds SQL NULL and violates the NOT NULL
          # column (an empty repeater message text hits this), so store X'' for it.
          slice = msg.payload
          empty = slice.empty?
          args = [0_i64, id, ts, "out", msg.opcode] of DB::Any
          args << slice unless empty
          Store.bind_ws_shape(args, msg.shape)
          conn.exec(
            "INSERT INTO ws_messages (flow_id, repeater_id, created_at, direction, opcode, payload, " \
            "fin, rsv, masked, mask_key, frames, declared_len) " \
            "VALUES (?,?,?,?,?,#{empty ? "X''" : "?"},?,?,?,?,?,?)", args: args
          )
        end
        nil
      }
    end
  end
end
