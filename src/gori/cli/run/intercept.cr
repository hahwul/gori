# `gori run intercept` — inspect/drive the live intercept queue of a capturing TUI
# instance. Interceptor is TUI-only (a headless `gori run capture` never holds
# requests), so this is a script's window into a HUMAN's paused queue: read what's
# held, then forward/drop/edit it, or flip catch/filter/direction. Mirrors `gori
# mcp`'s intercept_* tools (src/gori/mcp/tools/intercept.cr) byte-for-byte — both
# drive the one bridge client in store/intercept_bridge.cr (the blob published by
# Runner#publish_intercept_bridge, its liveness gate, and the command-queue round trip
# Store#send_intercept_command) — so a script gets the same outcome whether it drives
# gori through the CLI or MCP.
module Gori
  module CLI
    module Run
      @[Subcommand("intercept", help: [
        {"intercept", "Inspect/drive a live TUI's paused intercept queue (list, forward, drop, edit, …)"},
      ])]
      private def self.cmd_intercept(args : Array(String)) : Nil
        sub = args.first?
        case sub
        when "-h", "--help" then print_intercept_help
        when "get"          then cmd_intercept_get(args[1..])
        when "forward"      then cmd_intercept_forward(args[1..])
        when "drop"         then cmd_intercept_drop(args[1..])
        when "list"         then cmd_intercept_list(args[1..])
        when nil            then cmd_intercept_list(args)
        else                     cmd_intercept2(sub, args)
        end
      end

      # The second half of the subcommand `case` (split from cmd_intercept so each
      # method stays under the cyclomatic-complexity bar). `sub` is non-nil here.
      private def self.cmd_intercept2(sub : String?, args : Array(String)) : Nil
        case sub
        when "edit"      then cmd_intercept_edit(args[1..])
        when "enable"    then cmd_intercept_toggle(true, args[1..])
        when "disable"   then cmd_intercept_toggle(false, args[1..])
        when "filter"    then cmd_intercept_set_filter(args[1..])
        when "direction" then cmd_intercept_set_direction(args[1..])
        when "inject"    then cmd_intercept_inject(args[1..])
        else
          if (s = sub) && s.starts_with?('-')
            cmd_intercept_list(args)
          else
            usage_abort unknown_verb_message("gori run intercept", s || "",
              %w[list get forward drop edit enable disable filter direction inject])
          end
        end
      end

      private def self.print_intercept_help : Nil
        puts <<-HELP
          gori run intercept — inspect/drive the live intercept queue of a capturing TUI instance

          Usage: gori run intercept [<subcommand>] [options]

          Requires an open TUI on this project with intercept catch on — Interceptor is
          TUI-only (a headless `gori run capture` never holds requests). Write subcommands
          round-trip through the project database and bounded-poll for the TUI's ack.

          Subcommands:
            list                                 List held items + intercept state (default)
            get <item-id>                        Full detail for one held item
            forward <item-id>                    Forward a held item byte-exact
            drop <item-id>                       Drop a held item (client gets a canned 502)
            edit <item-id> (--raw=… | --raw-file=PATH)   Forward with edited bytes
            enable                               Turn on live intercept catch
            disable                              Turn off live intercept catch
            filter <query>                       Set the conditional-intercept filter ("" clears)
            direction <both|request|response>    Set which leg(s) intercept holds (default: request)
            inject <flow-id> [--data=… | --file=PATH]    Inject a frame into an open WebSocket flow

          Examples:
            gori run intercept
            gori run intercept get 3 --format json
            gori run intercept forward 3
            gori run intercept edit 3 --raw-file edited.txt
            gori run intercept edit 3 --raw-file desync.txt --no-update-content-length
            gori run intercept direction request
            gori run intercept inject 42 --direction in --data '{"admin":true}'

          See 'gori run intercept <subcommand> --help' for more.
          HELP
      end

      # --- bridge state (read side) -------------------------------------------
      #
      # The bridge itself — the parsed blob, liveness, the held-row lookup and the
      # enqueue-then-poll round trip — is `Store`'s (store/intercept_bridge.cr); this file
      # parses the command line and words the outcome.
      #
      # Every open below is `long_running: true`, and not because any one verb is slow: this
      # subcommand only has a job when a TUI is capturing into the same project, so that peer
      # owning the writer slot is the NORMAL condition here, not a stuck one. The one-second
      # one-shot budget was measured against exactly that peer and refused; a refused `forward`
      # leaves the held request (and the client behind it) hanging, and `enqueue_intercept`
      # holds its handle across the acknowledgement poll besides.

      private def self.cmd_intercept_list(args : Array(String)) : Nil
        proj = ProjectFlags.new
        format = :text
        include_sensitive = false

        leftover = parse_args(args, "gori run intercept") do |p|
          p.banner = "Usage: gori run intercept [list] [options]"
          project_options(p, proj, "read")
          p.on("--include-sensitive", "Show Authorization/Cookie/etc header values instead of [REDACTED]") { include_sensitive = true }
          format_flag(p, [:text, :json], "Output: text (default) | json") { |f| format = f }
        end
        # Both this and the mutating verbs report "no live capturing instance", so the swallowed
        # `intercept --project=X drop 3` was indistinguishable from a real drop that found no TUI
        # — the held request stayed held and the client stayed hung, under exit 0.
        refuse_list_leftovers(leftover, "intercept",
          "get, forward, drop, edit, enable, disable, filter, direction, list")

        project = resolve_read_project(proj.name, proj.db)
        with_store(project, long_running: true) do |store|
          bridge = store.intercept_bridge_state
          unless bridge
            unavailable = "no capturing gori instance is publishing intercept state (open the project's TUI to intercept)"
            if format == :json
              puts(JSON.build { |j| j.object { j.field "available", false; j.field "reason", unavailable } })
            else
              STDERR.puts unavailable
            end
            return
          end

          now_ms = Time.utc.to_unix_ms
          items = store.intercept_held_items(bridge)
          # Stamp viewed_ms so the capturing instance's auto-forward reaper sees this
          # script is watching (mirrors MCP intercept_list).
          store.touch_intercept_held(bridge.token, items.map(&.item_id), now_ms) unless items.empty?
          emit_intercept_list(bridge, items, include_sensitive, now_ms, format)
        end
      end

      private def self.emit_intercept_list(bridge : Store::InterceptBridgeState, items : Array(Store::HeldRow),
                                           include_sensitive : Bool, now_ms : Int64, format : Symbol) : Nil
        live = bridge.live?
        enabled = bridge.enabled?
        direction = bridge.direction
        filter = bridge.filter
        if format == :json
          puts(JSON.build do |j|
            j.object do
              j.field "available", true
              j.field "capturing", live
              j.field "enabled", enabled
              j.field "direction", direction
              j.field "filter", filter
              j.field "heartbeat_age_seconds", bridge.heartbeat_age_seconds(now_ms)
              j.field "pending_count", items.size
              j.field("items") { j.array { items.each { |r| MCP::Serialize.intercept_item_row(j, r, include_sensitive, now_ms) } } }
            end
          end)
        else
          STDERR.puts "intercept: #{live ? "LIVE" : "not live (stale heartbeat)"} · catch #{enabled ? "ON" : "OFF"} · direction #{CLI::Output.term_line(direction)}"
          STDERR.puts "filter: #{filter.empty? ? "(none)" : CLI::Output.term_line(filter)}"
          if items.empty?
            puts "No items currently held."
          else
            items.each do |r|
              # `held_head_and_body`, not `head_and_body(r.raw)`: a WebSocket message has no
              # head to split off, so the HTTP splitter put the whole payload in `head` and
              # this row printed `(0b body)` for every held WS message — the one number a WS
              # row is about. See its doc comment.
              _, body = MCP::Serialize.held_head_and_body(r)
              # method/scheme/host/target are parsed off the wire (a held request's request
              # line / Host header, or a held response) — CLI::Output.term_safe neutralizes
              # any ANSI/OSC/CSI escapes before they hit the live terminal (see its doc
              # comment; same discipline as flow_row_text/print_message_text).
              method = CLI::Output.term_safe(r.method.ljust(6))
              # `[no-edit]` marks a message an edit cannot be applied to, so the state is
              # scannable down a queue listing the way `[stub]` is in History. The sentence
              # itself is `intercept get`'s; a list row has no space for it.
              # `edit_refusal` ONLY, never `head_only`: an h2 hold whose body gori could not
              # buffer is still fully editable in the head, so chipping on that would mark a
              # row uneditable when only its body is out of reach.
              # `[editing]` before `[no-edit]`: the operator having unsaved bytes in a hold is
              # the fact that decides whether a SCRIPT should touch it at all, and the two are
              # not exclusive. `edited` was hardcoded false on the publish side until it was
              # wired to the TUI editor, so this row could never have shown it. (`--format
              # json` names it `operator_editing`, for the reason `Serialize` gives there.)
              chip = r.edited ? "  [editing]" : ""
              chip += "  [no-edit]" if r.edit_refusal
              chip += "  [client gone]" if r.client_gone?
              # How long the client on the other end has been blocked. `--format json` has
              # carried `age_seconds` since #123 (`Serialize.intercept_item_row`) and the TUI
              # queue draws it per row; the text listing — the one a human reads while
              # deciding what to release first — was the surface without a clock.
              puts "##{r.item_id}  [#{CLI::Output.term_line(r.kind)}]  #{method} #{CLI::Output.term_safe(intercept_row_where(r))}  " \
                   "(#{body.size}b body, held #{held_age_label(now_ms - r.held_at_ms)})#{chip}"
            end
          end
        end
      end

      # A held message's waiting age, from the wall-clock delta the bridge row carries. The
      # wording is `Interceptor.age_label`'s — ONE definition, shared with the TUI queue's own
      # column, so a change to the thresholds cannot leave the list a script reads disagreeing
      # with the queue the operator reads. `{ms, 0}.max` before the divide, not after: Crystal
      # floors integer division, so a raw `-5000 // 1000` is -5 and only the clamp keeps a
      # reader whose clock is behind the publishing instance's from printing "held -5s".
      def self.held_age_label(ms : Int64) : String
        Gori::Interceptor.age_label(({ms, 0_i64}.max // 1000).to_i)
      end

      # How much of a held WebSocket payload `intercept get` prints as text. A WS message runs
      # to `WS::Relay::MAX_MESSAGE` (16 MiB) and this goes straight to a terminal; the HTTP
      # branch opposite it is bounded by the head codec's own 256 KiB ceiling, so this makes
      # the same bound explicit rather than inheriting one it does not have.
      WS_PAYLOAD_PRINT_MAX = 256 * 1024

      # The payload of a held WebSocket message, for the text `get`. No-op for anything else —
      # an HTTP hold's head is printed by the caller and its body is deliberately not.
      #
      # Redacted unless `--include-sensitive`, exactly as the head branch beside it is. A WS
      # payload used to be printed THROUGH `redact_head` (it arrived in the `head` slot), so
      # printing it raw here would put a line-oriented protocol's credential on the terminal
      # for a command that did not ask for one — see `Serialize.redact_message_lines`, which
      # is the same rule without the two HTTP-shaped exemptions.
      private def self.emit_ws_payload(row : Store::HeldRow, include_sensitive : Bool) : Nil
        return unless row.ws? && !row.binary?
        raw = row.raw
        cut = raw.size > WS_PAYLOAD_PRINT_MAX
        text = String.new(cut ? raw[0, WS_PAYLOAD_PRINT_MAX] : raw).scrub
        puts CLI::Output.term_safe_multiline(MCP::Serialize.redact_message_lines(text, include_sensitive)).rstrip
        puts "[… truncated at #{WS_PAYLOAD_PRINT_MAX} bytes]" if cut
      end

      # "gori will not apply an edit to this message, and here is why" — printed before the
      # head so the operator reads it before writing one. Silent when the message is editable.
      private def self.emit_edit_warning(r : Store::HeldRow) : Nil
        if refusal = r.edit_refusal
          STDERR.puts "! edits cannot be applied to this message: #{CLI::Output.term_safe(refusal)}"
          STDERR.puts "! it stays held — forward it as it is, drop it, or replay it from the Repeater."
          return
        end
        # Not a refusal: the head IS editable. Said anyway, because the surface that offers an
        # edit is the one that has to name what the edit cannot carry.
        r.head_only_note.try { |n| STDERR.puts "! #{CLI::Output.term_safe(n)}" }
      end

      # WHERE a held item is, for one text row. The escape-neutralizing wrap is the caller's;
      # this is the pure shape so a spec can pin it.
      #
      # `HeldRow#target` carries TWO different things depending on `kind`: a request's target
      # (origin- or absolute-form), or a RESPONSE's status reason (the Item's dual meaning —
      # see `Interceptor::Item#edited_method_target`). The row builder never branched on the
      # kind, so a held response rendered as `http://127.0.0.1200 OK`: a string that looks
      # like a URL, is not one, drops the port, and leaves several held responses to different
      # paths indistinguishable. The flow id is the disambiguator the row has (the request's
      # own path is not carried on a response row), so it is named.
      def self.intercept_row_where(r : Store::HeldRow) : String
        authority = Repeater::FlowRequest.authority(r.scheme, r.host, r.port)
        if r.kind == "response"
          "#{r.scheme}://#{authority} → #{r.target}#{r.flow_id.try { |f| "  (flow ##{f})" }}"
        elsif Store::FlowRow.absolute_form?(r.target)
          # A forward-proxy request is held in ABSOLUTE form (`http://host:port/path` — the
          # wire truth, P7), so prefixing scheme+host doubled it into
          # `http://127.0.0.1http://127.0.0.1:19160/ws`. `FlowRow.absolute_form?` is the
          # canonical test for exactly this.
          r.target
        else
          "#{r.scheme}://#{authority}#{r.target}"
        end
      end

      private def self.cmd_intercept_get(args : Array(String)) : Nil
        proj = ProjectFlags.new
        format = :text
        include_sensitive = false

        positional = parse_args(args, "gori run intercept get") do |p|
          p.banner = "Usage: gori run intercept get <item-id> [options]"
          project_options(p, proj, "read")
          p.on("--include-sensitive", "Also include the full raw message base64 (unredacted)") { include_sensitive = true }
          format_flag(p, [:text, :json], "Output: text (default) | json") { |f| format = f }
        end
        item_id = take_id(positional, "gori run intercept get", "<item-id>", "item id")

        project = resolve_read_project(proj.name, proj.db)
        with_store(project, long_running: true) do |store|
          bridge = store.intercept_bridge_state
          not_found_abort("gori run intercept get", "no capturing gori instance is publishing intercept state",
            format, store) unless bridge
          row = store.intercept_held_item(bridge, item_id)
          not_found_abort("gori run intercept get", "held item #{item_id} is not currently held " \
                                                    "(already forwarded/dropped, or never held)", format, store) unless row
          now_ms = Time.utc.to_unix_ms
          store.touch_intercept_held(bridge.token, [row.item_id], now_ms)

          if format == :json
            puts(JSON.build { |j| MCP::Serialize.intercept_item_detail(j, row, include_sensitive, now_ms) })
          else
            head, body = MCP::Serialize.held_head_and_body(row)
            redacted = MCP::Serialize.redact_head(head, include_sensitive)
            # ABOVE the head, because this is the reason not to start typing one: an edit gori
            # will not apply is decided when the message is HELD, and until it was carried on
            # the row this command printed an ordinary editable message and let the operator
            # find out from `intercept edit`'s exit code.
            emit_edit_warning(row)
            row.client_gone_note.try { |n| STDERR.puts "! #{n}" }
            # A WebSocket message is ALL body, so `redacted` is empty for one and its PAYLOAD
            # is what there is to print. A BINARY frame prints nothing (opcode 2 is
            # protobuf/msgpack/CBOR — a wall of U+FFFD; the TUI answers the same case with a
            # hex editor, and here the byte channel is `--format json --include-sensitive`).
            puts CLI::Output.term_safe_multiline(redacted).rstrip unless redacted.empty?
            emit_ws_payload(row, include_sensitive)
            unless body.empty?
              puts ""
              what = row.ws? ? "payload" : "body"
              puts "[#{body.size} bytes of #{what} — use --format json --include-sensitive for the raw bytes]"
            end
          end
        end
      end

      # Send one command to the project's live capturing instance and wait for its
      # acknowledgement (`Store#send_intercept_command`, the round trip MCP's intercept_* verbs
      # make too), so a script gets a real outcome rather than assuming success on a write that
      # may have been dropped or never drained.
      private def self.enqueue_intercept(project_name : String?, db_path : String?, verb : String, *,
                                         item_id : Int64? = nil, bytes : Bytes? = nil, arg : String? = nil) : {String, String?}
        project = resolve_read_project(project_name, db_path)
        with_store(project, long_running: true) do |store|
          send_or_abort(store, verb, item_id: item_id, bytes: bytes, arg: arg)
        end
      end

      # `enqueue_intercept` for `filter` / `direction`, plus `Interceptor.direction_note` read off
      # the same store's bridge: the half this command does not set is the live one there.
      private def self.enqueue_noted(proj : ProjectFlags, verb : String, arg : String, *,
                                     query : String? = nil, dir : Interceptor::Direction? = nil) : {String, String?, String?}
        project = resolve_read_project(proj.name, proj.db)
        with_store(project, long_running: true) do |store|
          note = intercept_direction_note(store.intercept_bridge_state, query, dir)
          status, detail = send_or_abort(store, verb, arg: arg)
          {status, detail, note}
        end
      end

      # The note for the condition / direction being set, the other half read off `bridge`. Public
      # and pure so a spec can pin it without a live capturing instance.
      def self.intercept_direction_note(bridge : Store::InterceptBridgeState?, query : String?,
                                        dir : Interceptor::Direction?) : String?
        q = query || bridge.try(&.filter) || ""
        d = dir || bridge.try { |b| Interceptor::Direction.from_arg?(b.direction) }
        d.try { |live| Interceptor.direction_note(q, live, "`gori run intercept direction response` (or both) holds them") }
      end

      private def self.send_or_abort(store : Store, verb : String, *, item_id : Int64? = nil,
                                     bytes : Bytes? = nil, arg : String? = nil) : {String, String?}
        outcome = store.send_intercept_command(verb, item_id: item_id, bytes: bytes, arg: arg)
        return {outcome.status, outcome.detail} if outcome.is_a?(Store::InterceptAck)
        # Retryable, as MCP answers it (`PROJECT_BUSY`): an instance may start draining, or ack in time.
        busy_abort("gori run intercept", intercept_send_refusal(outcome), store)
      end

      # This command's words for a command that got no ack. Public and pure so a spec can pin
      # them without a live capturing instance.
      def self.intercept_send_refusal(failure : Store::InterceptSendFailure) : String
        case failure
        in .not_live?
          "no live capturing gori instance is draining intercept commands (open the project's TUI with intercept on)"
        in .not_enqueued?
          "could not enqueue intercept command (store write dropped); retry"
        in .not_confirmed?
          "command not confirmed within #{Store.intercept_ack_budget_ms}ms — the capturing instance may be busy; retry"
        end
      end

      # A refused ack's `{error_kind, error_code}`, coded as MCP's intercept tools code it; nil
      # for a status that is a success.
      INTERCEPT_ACK_FAILURES = {
        "no_such_item" => {"not_found", "NOT_FOUND"},
        "stale"        => {"stale", "SESSION_CHANGED"},
        "refused"      => {"refused", "REFUSED"},
        "error"        => {"error", "INTERNAL"},
      }

      # The `--json` ack. A refusal keeps `status`/`ok`/`detail` and adds the failed-call
      # object's `error`/`error_kind`/`error_code`/`retryable`, so one reader serves every command.
      def self.intercept_ack_json(status : String, detail : String?, note : String? = nil) : String
        failure = INTERCEPT_ACK_FAILURES[status]?
        JSON.build do |j|
          j.object do
            j.field "status", status
            j.field "ok", failure.nil?
            j.field "detail", detail
            j.field "note", note if note
            if failure
              j.field "error", detail || status
              j.field "error_kind", failure[0]
              j.field "error_code", failure[1]
              j.field "retryable", false
            end
          end
        end
      end

      private def self.emit_intercept_ack(status : String, detail : String?, format : Symbol,
                                          note : String? = nil) : Nil
        ok = !INTERCEPT_ACK_FAILURES.has_key?(status)
        if format == :json
          puts intercept_ack_json(status, detail, note)
        else
          # `term_safe`: an edit's receipt names its start line from the operator's own
          # `--raw-file` (#1430), which can carry an ESC the codec never saw. A refusal goes to
          # STDERR, so a pipe reading STDOUT never takes it for a receipt.
          (ok ? STDOUT : STDERR).puts "#{status}#{detail ? ": #{CLI::Output.term_safe(detail)}" : ""}"
          STDERR.puts "note: #{CLI::Output.term_safe(note)}" if note
        end
        exit 1 unless ok
      end

      private def self.cmd_intercept_forward(args : Array(String)) : Nil
        item_id, project_name, db_path, format = parse_intercept_item_args(args, "forward")
        status, detail = enqueue_intercept(project_name, db_path, "forward", item_id: item_id)
        emit_intercept_ack(status, detail, format)
      end

      private def self.cmd_intercept_drop(args : Array(String)) : Nil
        item_id, project_name, db_path, format = parse_intercept_item_args(args, "drop")
        status, detail = enqueue_intercept(project_name, db_path, "drop", item_id: item_id)
        emit_intercept_ack(status, detail, format)
      end

      # Shared option/positional parsing for the single-<item-id> write subcommands
      # (forward/drop) so their bodies stay tiny and identical in shape.
      private def self.parse_intercept_item_args(args : Array(String), verb : String) : {Int64, String?, String?, Symbol}
        proj = ProjectFlags.new
        format = :text

        positional = parse_args(args, "gori run intercept #{verb}") do |p|
          p.banner = "Usage: gori run intercept #{verb} <item-id> [options]"
          project_options(p, proj, "update")
          format_flag(p, [:text, :json], "Output: text (default) | json") { |f| format = f }
        end
        item_id = take_id(positional, "gori run intercept #{verb}", "<item-id>", "item id")
        {item_id, proj.name, proj.db, format}
      end

      private def self.cmd_intercept_edit(args : Array(String)) : Nil
        proj = ProjectFlags.new
        format = :text
        raw : String? = nil
        raw_file : String? = nil
        update_cl = true
        verbatim = false

        positional = parse_args(args, "gori run intercept edit") do |p|
          p.banner = "Usage: gori run intercept edit <item-id> (--raw=RAW | --raw-file=PATH) [options]\n\n" \
                     "Forward a held item with EDITED bytes: the full replacement wire message\n" \
                     "(whichever leg — request or response — is held). The BODY is forwarded\n" \
                     "VERBATIM (no token expansion: an $ENV.KEY / $BIND.NAME / $GEN.UUID token — bare syntax\n" \
                     "$KEY / $NAME — stays literal; no line-ending rewrite); header lines are\n" \
                     "CRLF-terminated (--verbatim keeps them as written) and Content-Length is\n" \
                     "resynced to the new body unless --no-update-content-length holds the value\n" \
                     "you declared (two Content-Length headers are always left as written).\n\n" \
                     "A held WebSocket message has no head at all, so it is taken literally —\n" \
                     "no CRLF rewrite, no Content-Length resync. A BINARY WS frame additionally\n" \
                     "requires --raw-file (the byte-exact channel): --raw is a shell argument\n" \
                     "and cannot carry a byte over 0x7F unchanged."
          project_options(p, proj, "update")
          p.on("--raw=RAW", "Verbatim replacement wire message") { |v| raw = v }
          p.on("--raw-file=PATH", "Read the replacement wire message from FILE") { |v| raw_file = v }
          p.on("--verbatim", "Keep the head's line endings as written (a bare-LF header line survives); with --no-update-content-length the message is byte-exact, like MCP raw_base64") { verbatim = true }
          p.on("--no-update-content-length", "Forward the Content-Length you declared instead of resyncing it to the body (the CL-desync / CL+TE smuggling primitive; mirrors MCP intercept_forward_edit{update_content_length:false})") { update_cl = false }
          format_flag(p, [:text, :json], "Output: text (default) | json") { |f| format = f }
        end
        item_id = take_id(positional, "gori run intercept edit", "<item-id>", "item id")

        # Two replacement messages, one held item: refused like MCP's raw / raw_base64 pair,
        # never settled by which flag happened to win.
        abort "gori run intercept edit: pass --raw or --raw-file, not both" if raw && raw_file
        content = if f = raw_file
                    read_input_file(f, "gori run intercept edit: --raw-file")
                  elsif r = raw
                    r
                  else
                    abort "gori run intercept edit: --raw or --raw-file is required"
                  end
        abort "gori run intercept edit: replacement message must not be empty" if content.empty?

        # A WebSocket message (held row's `kind` is wsout/wsin) is not an HTTP head+body — no
        # start line, no headers, no head/body split — so the CRLF-normalize/Content-Length
        # rewrite below (written for an HTTP head) must never touch it: with no blank line to
        # bound a "header block", the whole payload was treated as one and every bare LF the
        # operator typed got promoted to CRLF. `row` is nil (falls through to the HTTP-shaped
        # path below, harmlessly — `enqueue_intercept` resolves `no_such_item` on its own) when
        # there is no live bridge, no session token, or the item is no longer held.
        row = held_row_for_edit(proj.name, proj.db, item_id)
        bytes =
          if row.try(&.ws?)
            result = ws_edit_bytes(content, item_id, row.try(&.binary?) || false, used_raw_file: !raw_file.nil?)
            abort "gori run intercept edit: #{result}" if result.is_a?(String)
            result
          else
            # CRLF-normalize the HEAD ALONE, bounded by `Env.head_body_boundary` — the split
            # every other edit path on this branch already uses (`Env.expand_wire`, the TUI's
            # `intercept_view`). Only HTTP header lines require CRLF termination; a raw 0x0A in
            # the BODY is a byte (binary data, or a bare LF the operator deliberately wrote),
            # and rewriting it contradicted this subcommand's own "forwarded VERBATIM" contract
            # — `--raw-file` is its byte-exact channel for an HTTP body, and an
            # `alpha\rbeta\ngamma` body came out a byte longer with the LF promoted. (That
            # split, and the Content-Length choice beside it, live in `intercept_edit_bytes` so
            # a spec can pin the exact bytes.)
            intercept_edit_bytes(content, update_cl, verbatim)
          end
        status, detail = enqueue_intercept(proj.name, proj.db, "forward_edit", item_id: item_id, bytes: bytes)
        emit_intercept_ack(status, detail, format)
      end

      # The held row for `item_id`, straight off the #123 bridge — nil when no live bridge, no
      # session token, or the item is no longer held. Mirrors MCP's `held_row_for_edit`; needed
      # here for the identical reason (`kind`/`binary?` before choosing a normalization rule).
      private def self.held_row_for_edit(project_name : String?, db_path : String?, item_id : Int64) : Store::HeldRow?
        project = resolve_read_project(project_name, db_path)
        with_store(project, long_running: true) do |store|
          store.intercept_bridge_state.try { |bridge| store.intercept_held_item(bridge, item_id) }
        end
      end

      # The replacement bytes for a held WS item's `raw`/`raw-file` edit — taken LITERALLY, no
      # CRLF-normalize, no Content-Length resync (a WS message has no head for either to apply
      # to; see the matching comment on MCP's `Tools#intercept_edit_bytes`) — or the refusal
      # message when the channel cannot carry it byte-exact.
      #
      # `--raw-file` reads the FILE's bytes directly (no shell/argv re-encoding), so it is
      # byte-exact for a BINARY WS frame the same way MCP's `raw_base64` is; `--raw` is an argv
      # STRING — already re-encoded as text before this process ever saw it, so a byte over
      # 0x7F is unrecoverable here (the OS/shell owns that re-encoding, not gori). A binary WS
      # item through `--raw` is refused by name rather than forwarding the wrong bytes; the TUI
      # answers the same problem with a byte channel of its own (the hex editor over the held
      # payload, `InterceptView#hex_editing?`), which is what `--raw-file` is here.
      #
      # Public and pure (no store, no process exit) so a spec can pin the decision without a
      # live capturing instance.
      def self.ws_edit_bytes(content : String, item_id : Int64, binary : Bool, *, used_raw_file : Bool) : Bytes | String
        if binary && !used_raw_file
          return "held item #{item_id} is a WebSocket BINARY message — --raw is a shell argument and cannot " \
                 "carry it byte-exact (a byte over 0x7F is already re-encoded before gori sees it); use " \
                 "--raw-file with the exact bytes"
        end
        content.to_slice
      end

      # The exact bytes `edit` enqueues, from the replacement message and the CL choice.
      # Public and pure so a spec can pin them without a live capturing instance.
      #
      # Byte-level, not `.gsub(/\r?\n/, "\r\n")`: content may be an arbitrary binary body read
      # from --raw-file (invalid UTF-8), which a Regex subject cannot accept.
      #
      # The Content-Length resync is a DECLARED choice, default on, mirroring MCP's
      # `intercept_forward_edit{update_content_length}`. It used to be unconditional here,
      # which made a CL desync (CL shorter than the body, CL longer than the body, CL+TE) —
      # *the* canonical reason to hold a request in the first place, and the RFC 9113 §8.1.1
      # probe — unexpressible from the CLI, and made `--raw-file`'s advertised byte-exact
      # channel not byte-exact. The gate on the other end already honours a declared value.
      #
      # `verbatim` (`--verbatim`) skips the head's CRLF rewrite as well, MCP's `raw_base64`:
      # without it a bare-LF header line (`Host: a\nX-Smuggle: 1`, an LF-lenient-origin desync)
      # was the one edit the CLI could not forward, where MCP and the TUI's hex editor can.
      def self.intercept_edit_bytes(content : String, update_content_length : Bool, verbatim : Bool = false) : Bytes
        head = verbatim ? content.to_slice : normalize_head_crlf(content.to_slice)
        return head unless update_content_length
        Fuzz::ContentLength.sync_edit(head)
      end

      # `Env.normalize_crlf` over the HEAD only — through and including the blank-line
      # separator `Env.head_body_boundary` locates — with the body copied through byte for
      # byte. The same shape as `Env.expand_wire`, minus the `$KEY` expansion this subcommand
      # deliberately does not do. Public so a spec can pin the bytes.
      def self.normalize_head_crlf(raw : Bytes) : Bytes
        boundary = Env.head_body_boundary(raw)
        head = Env.normalize_crlf(raw[0, boundary])
        return head if boundary >= raw.size
        head + raw[boundary..]
      end

      # One frame into a live proxied WebSocket (#1630), written by the capturing TUI because
      # only it holds the socket. Mirrors MCP `ws_inject`: Layer 1 is this command's (permissive
      # on an unconfigured project, `--allow-unscoped` past a configured one), and the TUI asks
      # Layer 2 (Sandbox) on the socket. The payload is the operator's: no token expansion.
      private def self.cmd_intercept_inject(args : Array(String)) : Nil
        proj = ProjectFlags.new
        format = :text
        direction = "out"
        kind = "text"
        data : String? = nil
        file : String? = nil
        allow_unscoped = false
        positional = parse_args(args, "gori run intercept inject") do |p|
          p.banner = "Usage: gori run intercept inject <flow-id> [--direction out|in] [--opcode KIND] " \
                     "(--data=TEXT | --file=PATH) [options]\n\n" \
                     "Inject ONE frame into a WebSocket the TUI is still relaying (an HTTP/1.1\n" \
                     "Upgrade flow), on the socket the app already has. The payload goes out\n" \
                     "verbatim: no token expansion, no Match & Replace, ahead of any held message.\n" \
                     "A text/binary frame waits up to 5s for a fragmented message on that side to\n" \
                     "finish, then is refused; a ping/pong/close goes in at once. --file is the\n" \
                     "byte-exact channel for a binary frame. Needs the project's TUI capturing."
          project_options(p, proj, "update")
          p.on("--direction=DIR", "out = client→server (default), in = server→client") { |v| direction = v }
          p.on("--opcode=KIND", "Frame type: #{Proxy::WS::Live::OPCODES.keys.join(" | ")} (default text)") { |v| kind = v }
          p.on("--data=TEXT", "The payload, as text") { |v| data = v }
          p.on("--file=PATH", "Read the payload's exact bytes from FILE") { |v| file = v }
          p.on("--allow-unscoped", "Inject even when the flow's host is outside the configured scope") { allow_unscoped = true }
          format_flag(p, [:text, :json], "Output: text (default) | json") { |f| format = f }
        end
        cmd = "gori run intercept inject"
        flow_id = take_id(positional, cmd, "<flow-id>", "flow id")
        abort "#{cmd}: --direction must be out or in" unless direction.in?("out", "in")
        opcode = Proxy::WS::Live::OPCODES[kind.downcase]? ||
                 abort "#{cmd}: --opcode must be one of #{Proxy::WS::Live::OPCODES.keys.join(", ")}"
        abort "#{cmd}: pass --data or --file, not both" if data && file
        payload = (file.try { |f| read_input_file(f, "#{cmd}: --file") } || data || "").to_slice
        project = resolve_read_project(proj.name, proj.db)
        status, detail = with_store(project, long_running: true) do |store|
          flow = store.get_flow(flow_id) || not_found_abort(cmd, "flow #{flow_id} not found")
          if refusal = Proxy::WS::Live.flow_refusal(String.new(flow.request_head))
            abort "#{cmd}: #{refusal}"
          end
          row = flow.row
          outbound = project_outbound(project, allow_unscoped)
          guard_outbound(outbound, row.scheme, row.host, row.target, row.port, cmd, send: true)
          outbound.close
          outcome = store.send_ws_inject(flow_id, direction, opcode, payload)
          next {outcome.status, outcome.detail} if outcome.is_a?(Store::InterceptAck)
          reason = intercept_inject_refusal(outcome)
          # Not retryable once it was handed over: the write may still land, and a retry injects twice.
          abort_closing(store, "#{cmd}: #{reason}", "failed", "NOT_CONFIRMED") if outcome.not_confirmed?
          busy_abort(cmd, reason, store)
        end
        emit_intercept_ack(status, detail, format)
      end

      # `intercept_send_refusal` with the inject's own budget and the headless case named.
      def self.intercept_inject_refusal(failure : Store::InterceptSendFailure) : String
        case failure
        in .not_live?
          "no live capturing gori instance holds this socket — injection needs the project's TUI capturing " \
          "(a headless `gori run capture` cannot inject)"
        in .not_enqueued?
          "could not enqueue the inject (store write dropped); retry"
        in .not_confirmed?
          "inject not confirmed within #{Store.ws_inject_ack_budget_ms}ms — check the flow's messages before " \
          "retrying, it may still have gone out"
        end
      end

      private def self.cmd_intercept_toggle(enable : Bool, args : Array(String)) : Nil
        proj = ProjectFlags.new
        format = :text
        action = enable ? "enable" : "disable"

        parse_no_positionals(args, "gori run intercept #{action}",
          "`intercept #{action}` takes no positional arguments; the project is named with --project") do |p|
          p.banner = "Usage: gori run intercept #{action} [options]"
          project_options(p, proj, "update")
          format_flag(p, [:text, :json], "Output: text (default) | json") { |f| format = f }
        end

        status, detail = enqueue_intercept(proj.name, proj.db, "toggle", arg: enable ? "true" : "false")
        emit_intercept_ack(status, detail, format)
      end

      private def self.cmd_intercept_set_filter(args : Array(String)) : Nil
        proj = ProjectFlags.new
        format = :text

        positional = parse_args(args, "gori run intercept filter") do |p|
          p.banner = "Usage: gori run intercept filter <query> [options]\n\n" \
                     "Set the conditional-intercept filter (a gori-QL-like query that narrows\n" \
                     "which requests/responses are held). Pass an empty string to clear it."
          project_options(p, proj, "update")
          format_flag(p, [:text, :json], "Output: text (default) | json") { |f| format = f }
        end
        abort "gori run intercept filter: missing <query> (pass \"\" to clear)" if positional.empty?
        abort "gori run intercept filter: too many arguments (expected one <query>)" if positional.size > 1
        # Same refusal MCP's `intercept_set_filter` makes, in the same words: a field the gate
        # refuses compiles to a never-match, so this condition would hold nothing — or, negated,
        # hold every in-flight message — with nothing on any surface to say why.
        if bad = Gori::InterceptFilter.refusal(positional[0])
          abort "gori run intercept filter: #{bad}"
        end

        status, detail, note = enqueue_noted(proj, "set_filter", positional[0], query: positional[0])
        emit_intercept_ack(status, detail, format, note)
      end

      private def self.cmd_intercept_set_direction(args : Array(String)) : Nil
        proj = ProjectFlags.new
        format = :text

        positional = parse_args(args, "gori run intercept direction") do |p|
          p.banner = "Usage: gori run intercept direction <both|request|response> [options]"
          project_options(p, proj, "update")
          format_flag(p, [:text, :json], "Output: text (default) | json") { |f| format = f }
        end
        abort "gori run intercept direction: missing <both|request|response>" if positional.empty?
        abort "gori run intercept direction: too many arguments (expected one)" if positional.size > 1
        dir = Interceptor::Direction.from_arg?(positional[0])
        abort "gori run intercept direction: invalid direction '#{positional[0]}' (expected both|request|response)" unless dir

        status, detail, note = enqueue_noted(proj, "set_direction", dir.arg, dir: dir)
        emit_intercept_ack(status, detail, format, note)
      end
    end
  end
end
