require "json"
require "base64"
require "../../store"
require "../../agent_presence"
require "../serialize"
require "../../proxy/codec/http1"
require "../../redact/policy"
require "../../redact/wire"

module Gori
  module MCP
    class Tools
      # What decides whether this server may send, in `list_scope`'s words. The waiver is named
      # only where it is served (`waiver_spelling`).
      private def active_send_gate_note(configured : Bool) : String
        unless_waived = waiver_spelling.try { |w| " unless you pass #{w}" }
        if configured
          "active requests (send_request, send_websocket, fuzz_*, mine_*, probe active) are matched against " \
          "the rules below whatever `enabled` says; an unmatched target is refused SCOPE_BLOCKED#{unless_waived}"
        else
          "no scope rules are configured, so EVERY active request is refused SCOPE_BLOCKED#{unless_waived} — " \
          "#{add_scope_rule_hint} to change that"
        end
      end

      @[Tool("list_scope")]
      private def list_scope : Result
        scope = Scope.load(store)
        Result.new(JSON.build do |j|
          j.object do
            j.field "enabled", scope.enabled?
            j.field "sandbox", scope.sandbox?
            # The state `set_sandbox` and `delete_scope_rule` both report on the WRITE that
            # causes it. Reading it back was the one place it disappeared: `sandbox: true` beside
            # three exclude rules is a proxy refusing every captured request, and nothing in this
            # payload said so — a caller would have to know that the allowlist deliberately reads
            # an empty include set as "block all" rather than "allow all" to derive it.
            j.field "blocks_all", scope.sandbox? && scope.include_count.zero?
            # `enabled` is the CAPTURE-side lens (the Target/Sitemap `s` filter). The gate that
            # decides whether THIS server may send — send_request, send_websocket, fuzz, mine,
            # probe active — is `Outbound`, and it keys off `Scope#configured?`, which reads the
            # rules "REGARDLESS of the enabled flag". So `enabled:false` beside a populated rule
            # list did not mean "sends are ungated"; it meant the opposite of what the schema
            # said ("whether the scope lens/gate ... [is] enabled"), and an agent whose send was
            # refused would reach for `set_scope_enabled` — the one call that cannot fix it.
            j.field "active_send_gate", scope.configured? ? "rules" : "unscoped"
            j.field "active_send_gate_note", active_send_gate_note(scope.configured?)
            j.field "rules" do
              j.array do
                store.scope_rules.each do |(id, kind, match_type, pattern)|
                  {id: id, kind: kind, match_type: match_type, pattern: pattern}.to_json(j)
                end
              end
            end
          end
        end)
      end

      # Binding metadata is present even when selection failed. Only an open
      # project has a description and counts. A new project has no timestamps.
      private PROJECT_INFO_OUTPUT = {
        type:       "object",
        required:   %w[bound project project_slug project_id db_path selection_source workspace_root workspace_bound read_only],
        properties: {
          bound:                   {type: "boolean"},
          project:                 {type: %w[string null]},
          project_slug:            {type: %w[string null]},
          project_id:              {type: %w[string null]},
          db_path:                 {type: %w[string null]},
          selection_source:        {type: %w[string null]},
          workspace_root:          {type: %w[string null]},
          workspace_bound:         {type: "boolean"},
          read_only:               {type: "boolean"},
          description:             {type: %w[string null]},
          description_note:        {type: "string"},
          tags:                    {type: "array", items: {type: "string"}},
          flows:                   {type: "integer"},
          issues:                  {type: "integer"},
          total_bytes:             {type: "integer"},
          earliest_created_at:     {type: %w[integer null]},
          latest_created_at:       {type: %w[integer null]},
          earliest_created_at_iso: {type: "string"},
          latest_created_at_iso:   {type: "string"},
          bind_error:              {type: "string"},
          note:                    {type: "string"},
        },
      }

      @[Tool("project_info", unbound: true)]
      private def project_info : Result
        Result.new(JSON.build do |j|
          j.object do
            j.field "bound", !unbound?
            j.field "project", @project_name
            j.field "project_slug", @project_slug
            j.field "project_id", @project_id
            j.field "db_path", @db_path
            j.field "selection_source", @selection_source
            j.field "workspace_root", @workspace_root
            j.field "workspace_bound", !@workspace_root.nil?
            j.field "read_only", !@allow_actions
            if s = @store
              emit_project_description(j)
              # The registry's `.tags` sidecar; a `--db` database has no registry slug and no tags.
              if (db = @db_path) && @project_slug
                j.field "tags", ProjectRegistry.new(Paths.projects_dir).tags_of(Project.new(@project_name || "", db))
              end
              j.field "flows", s.count
              j.field "issues", s.count_issues
              j.field "total_bytes", s.total_size
              # BOTH ends of the capture window. `earliest` alone was the only timestamp here,
              # and project_info is the orienting call — an agent asking "how fresh is this
              # capture" was handed the OLDEST flow in the project and nothing else, which for
              # a long-running engagement is off by the whole length of it.
              j.field "earliest_created_at", s.earliest_created_at
              if ea = s.earliest_created_at
                j.field "earliest_created_at_iso", Gori.iso_micros(ea)
              end
              j.field "latest_created_at", s.latest_created_at
              if la = s.latest_created_at
                j.field "latest_created_at_iso", Gori.iso_micros(la)
              end
            elsif reason = @bind_error
              # Unbound because the configured project FAILED to open, not because none was
              # chosen. project_info is the tool an agent calls to orient itself, so the
              # distinction (and the reason) belongs in its answer as a field, not only in
              # the prose note.
              j.field "bind_error", reason
              j.field "note", "The configured project could not be opened (#{reason}); " \
                              "#{project_recovery}."
            else
              # The recovery names only the binders THIS server advertises (#1136) — the
              # same sentence `no_project` writes, so the tool an agent calls to orient
              # itself and the error it is orienting itself out of cannot disagree.
              j.field "note", "No project bound; #{project_recovery}."
            end
          end
        end)
      end

      # What the operator is viewing AND has selected in the gori TUI, recorded cross-process
      # to the project store (Store::UI_STATE_KEY) by the running TUI. Read-only. The ui-state
      # lives in THIS project's db, so it always describes this project — not a name
      # comparison that would skew on display-name-vs-slug.
      #
      # Two independent signals, and they answer different questions (#1091): `age_seconds`
      # says when the view last MOVED (the TUI writes only on change — there is still no
      # heartbeat, deliberately), and the `tui` block says whether a window is attached RIGHT
      # NOW, off the flock marker directory beside the database. Neither corrects the other.
      @[Tool("get_current_context", requires: [
        "list_history", "get_issue", "list_sitemap", "get_repeater_context",
      ])]
      private def get_current_context : Result
        raw = store.setting(Store::UI_STATE_KEY)
        parsed = raw.try do |r|
          obj = JSON.parse(r)
          # Must decode to a JSON OBJECT: valid-but-wrong-shape JSON (an array,
          # scalar, or null) would make `parsed["active_tab"]?` below raise a raw
          # "Expected Hash for #[]?" cast error — treat it as unreadable instead.
          obj if obj.as_h?
        rescue
          nil
        end
        windows = live_tui_windows
        Result.new(JSON.build do |j|
          j.object do
            j.field "project", @project_name # the project/db this server serves
            # ABOVE the available/unavailable fork on purpose: "a window is attached but has
            # not recorded a view yet" is a real state — a TUI opened seconds ago, or one
            # sitting on a tab that publishes nothing — and it used to come out as "the gori
            # TUI may not have run against it", which is a different and wrong claim.
            emit_tui_presence(j, windows)
            if parsed.nil?
              j.field "available", false
              j.field "note", no_ui_state_note(raw, windows)
            else
              j.field "available", true
              # NB: "project" is emitted once, above this branch — repeating it here put a
              # DUPLICATE key in the object (first/last-wins varies by parser, strict ones
              # reject it). Only the slug/id belong in the available branch.
              j.field "project_slug", @project_slug
              j.field "project_id", @project_id
              j.field "active_tab", parsed["active_tab"]?.try(&.as_s?)
              j.field "focus_pane", parsed["focus_pane"]?.try(&.as_s?)
              # Whether the window that recorded this was the one holding capture. A view-only
              # window publishes only when no UI-bearing holder is (Runner#may_publish_ui_state?),
              # which is the common `gori run capture` + TUI deployment — so `false` is a normal
              # answer, not a degraded one. Omitted for a row written before this field existed,
              # where "unknown" is the honest reading rather than a guessed `false`.
              # `.nil?`, never a truthiness test: `false` is the answer this field exists to
              # carry, and `if hc = ...` would drop exactly that case on the floor.
              hc = parsed["holds_capture"]?.try(&.as_bool?)
              j.field "holds_capture", hc unless hc.nil?
              if fid = parsed["selected_flow_id"]?.try(&.as_i64?)
                j.field "selected_flow_id", fid
              end
              if st = parsed["subtab"]?.try(&.as_i64?)
                j.field "subtab", st
              end
              emit_active_repeater(j, parsed)
              # The operator's SELECTION (#1091), relayed VERBATIM rather than field-by-field.
              # A deliberate break from the hand-picked shape around it, for two reasons: the
              # TUI owns this schema (a tab that learns to publish a selection must not also
              # be a change here, with a silent drop as its failure mode), and there is nothing
              # to redact — ids, node paths and chip numbers, no header bytes. The precedent is
              # `emit_tui_repeater`, which only rebuilds its subtree because that one carries
              # credentials. Size is already bounded by the writer's SELECTION_ID_CAP.
              if sel = parsed["selection"]?
                j.field "selection", sel
                # The one thing only this side knows: which tool turns the selection into data.
                emit_selection_next_call(j, sel)
              end
              if elsewhere = parsed["marks_elsewhere"]?
                j.field "marks_elsewhere", elsewhere
              end
              emit_recorded_at(j, parsed, windows)
            end
          end
        end)
      end

      # The open Repeater tab as every repeater tool names one. `subtab` beside it counts from 0,
      # and an agent that read it as `tui_index` acted on the tab next door.
      private def emit_active_repeater(j : JSON::Builder, ui : JSON::Any) : Nil
        return unless ui["active_tab"]?.try(&.as_s?) == "repeater"
        id = ui["repeater"]?.try(&.as_h?).try(&.["active"]?).try(&.as_h?).try(&.["db_id"]?).try(&.as_i64?)
        return unless id
        ordered = store.repeaters_meta
        return unless row = ordered.find(&.id.==(id))
        j.field "active_repeater" do
          j.object do
            j.field "id", id
            j.field "tui_index", repeater_tui_index(id, ordered)
            j.field "name", row.name || ""
          end
        end
      end

      # `query` (substring) and `filter` (the sub-tab language) applied together — both must
      # match, the way `list_history{view}` ANDs with its own `query` rather than replacing it.
      private def repeater_narrow(rows : Array(Store::RepeaterRecord), rx : Regex?,
                                  filter : Repeater::SubtabFilter?) : Array(Store::RepeaterRecord)
        if rx
          rows = rows.select do |r|
            # scrub: target/name/request can be invalid UTF-8 (seeded from a captured request
            # without scrubbing); an unscrubbed matches? raises and fails the WHOLE response
            # whenever a query meets any such repeater. Scrub is lossless for a filter match.
            r.target.scrub.matches?(rx) ||
              r.name.try(&.scrub.matches?(rx)) ||
              String.new(r.request).scrub.matches?(rx)
          end
        end
        return rows unless (f = filter) && !f.empty?
        rows.select { |r| f.matches?(Repeater::SubtabFilter::Subject.from_row(r)) }
      end

      # The `filter` argument, compiled by the ONE matcher the TUI's `/` uses, or the Result
      # that refuses it. An unparseable filter is REPORTED — a listing that answered "no such
      # sessions" for a syntax error would read as a finding about the workbench.
      private def repeater_filter_arg(text : String) : Repeater::SubtabFilter | Result
        Repeater::SubtabFilter.parse(text)
      rescue ex
        err("invalid 'filter': #{ex.message}. Fields are " \
            "#{Repeater::SubtabFilter::FIELDS.map { |x| "#{x}:" }.join(" ")}; " \
            "a bare word searches name/summary/target/tags",
          "QUERY_SYNTAX", field: "filter")
      end

      # `query` as a case-folded literal. PCRE2 refuses a pattern past its size limit (an
      # escaped query of ~35k chars) with ArgumentError, which the blanket rescue coded INTERNAL:
      # an oversized argument is the caller's to shorten, not a broken server.
      private def repeater_query_regex(q : String) : Regex | Result
        Regex.new(Regex.escape(q), Regex::Options::IGNORE_CASE)
      rescue ArgumentError
        err("'query' is too long to search (#{q.bytesize} bytes); shorten it", "INVALID_ARGUMENT", field: "query")
      end

      REPEATER_CONTEXT_LIMIT = PageLimit.new(50, 500)

      @[Tool("get_repeater_context", requires: ["get_response_body_chunk"], feature: "repeater")]
      private def get_repeater_context(h) : Result
        ui = parse_ui_state
        repeater_id = int(h, "id")
        return Result.new(id_error(h, "id"), is_error: true) if repeater_id.nil? && present?(h, "id")
        include_content = bool_arg(h, "include_content", false)
        include_sensitive = bool_arg(h, "include_sensitive", false)
        pg = page_args(h, REPEATER_CONTEXT_LIMIT)
        query_str = str(h, "query").try(&.strip)
        query_rx = query_str.try { |q| q.empty? ? nil : repeater_query_regex(q) }
        return query_rx if query_rx.is_a?(Result)
        include_response_body = bool_arg(h, "include_response_body", false)
        req_body_cap = optional_int_arg(h, "max_body_bytes")
        body_cap = clamp(req_body_cap, MCP_REPEATER_BODY_DEFAULT, MCP_REPEATER_BODY_MAX)
        # The project's default body redaction (#1035), as `get_flow` applies it. A Repeater
        # request is authored, but the credential in it came from the traffic — the TUI's copy
        # menu sanitizes it for the same reason. `include_sensitive` turns it off.
        tally = include_sensitive ? nil : Redact::Policy.ambient(store).try { |m| BodyTally.new(m) }

        # The sub-tab filter the operator types into the TUI's `/`, over the SAME grammar
        # (`tag:` `name:` `host:`/`target:` `method:`/`verb:` `status:`, `-` to negate, bare
        # words as free text). ANDed with `query` rather than replacing it, the way
        # `list_history{view}` is ANDed with its own — two narrowings are two narrowings.
        filter_str = str(h, "filter").try(&.strip).presence
        filter = filter_str.try { |f| repeater_filter_arg(f) }
        return filter if filter.is_a?(Result)

        ordered = store.repeaters_mcp
        # The chip number is a rank in the WHOLE workbench, so it is taken here — before the
        # id lookup, the query and the filter each narrow the list. Deriving it from the
        # returned page instead would renumber the tabs a filter happened to keep, which is
        # exactly what the TUI's own strip refuses to do (`Chrome.chip_zones`: a filtered
        # strip reads 2, 5, 7).
        tui_index = {} of Int64 => Int32
        ordered.each_with_index { |r, i| tui_index[r.id] = i + 1 }

        all_repeaters = ordered
        if repeater_id && !all_repeaters.any? { |r| r.id == repeater_id }
          return not_found("no repeater with id #{repeater_id}")
        end
        all_repeaters = all_repeaters.select { |r| r.id == repeater_id } if repeater_id

        filtered_repeaters = repeater_narrow(all_repeaters, query_rx, filter)

        total_count = filtered_repeaters.size
        paginated_repeaters = if pg.offset >= filtered_repeaters.size
                                [] of Store::RepeaterRecord
                              else
                                filtered_repeaters[pg.offset, Math.min(pg.limit, filtered_repeaters.size - pg.offset)]
                              end

        # Response bodies are the one field on this tool that costs a BLOB read per row
        # (`repeaters_mcp` deliberately leaves `response_body` out), so they are hydrated for
        # a bounded head of the page and the shortfall is NAMED. Silently dropping them for
        # rows 11+ would read as "those tabs have no body".
        body_ids = if include_response_body
                     paginated_repeaters.first(MCP_REPEATER_BODY_ROWS).map(&.id).to_set
                   else
                     Set(Int64).new
                   end

        # The page under REPLY_ROWS_BUDGET (#1649), by hand rather than through `fit_rows`: a
        # session's serializer counts its redactions into `tally`, and the one row rendered past
        # the budget is dropped, so its counts are rolled back with it. The header mark is the
        # same walk: the envelope flag is written after it, and only when a value was replaced.
        budget = RowBudget.new
        headers = Serialize::HeaderMark.new
        paginated_repeaters.each do |r|
          saved = tally.try(&.snapshot)
          saved_headers = headers.snapshot
          part = JSON.build do |rj|
            emit_repeater_session(rj, r, include_content, include_sensitive,
              tui_index: tui_index[r.id]?,
              response_body_cap: body_ids.includes?(r.id) ? body_cap : nil, tally: tally,
              headers: headers)
          end
          next if budget.add(part)
          tally.try { |t| saved.try { |s| t.restore(s) } }
          headers.restore(saved_headers)
          break
        end
        sessions = budget.parts
        cut = budget.cut?
        paginated_repeaters = paginated_repeaters.first(sessions.size)

        Result.new(JSON.build do |j|
          j.object do
            j.field "project", @project_name
            j.field "project_slug", @project_slug
            j.field "db_path", @db_path
            on_repeater = ui.try { |u| u["active_tab"]?.try(&.as_s?) == "repeater" } || false
            j.field "tui_on_repeater_tab", on_repeater
            if ui
              if rec = ui["recorded_at"]?.try(&.as_i64?)
                j.field "ui_recorded_at", rec
                iso = begin
                  Time.unix_ms(rec).to_rfc3339
                rescue
                  nil
                end
                if iso
                  j.field "ui_recorded_at_iso", iso
                  j.field "ui_age_seconds", (Time.utc.to_unix_ms - rec) // 1000
                end
              end
              if include_content && (repeater = ui["repeater"]?)
                emit_tui_repeater(j, repeater, include_sensitive, tally, headers)
              elsif ui["repeater"]?
                j.field "tui_repeater_available", true
              end
            end
            j.field "content_included", include_content
            Serialize.emit_sensitive_headers(j, headers.redacted?) if include_content
            j.field "total_count", total_count
            j.field "offset", pg.offset
            j.field "limit", pg.limit
            emit_clamp(j, pg.req_off, pg.offset, pg.req_lim, pg.limit)
            emit_cut(j, cut)
            # A filter string whose every term was dropped narrows NOTHING, and a listing that
            # answered "here is everything" while the caller believed it had filtered is the
            # shape `ql_explain` was fixed for. Named, not silently applied.
            if (f = filter) && f.empty? && (fs = filter_str) && !fs.empty?
              j.field "filter_ignored", true
              j.field "filter_ignored_note",
                "filter #{fs.inspect} produced no usable term, so it narrowed nothing — these are ALL " \
                "the project's sessions. Fields are #{Repeater::SubtabFilter::FIELDS.map { |x| "#{x}:" }.join(" ")}"
            end
            if include_response_body && paginated_repeaters.size > body_ids.size
              j.field "response_bodies_omitted", paginated_repeaters.size - body_ids.size
              j.field "response_bodies_omitted_note",
                "last_response_body is hydrated for the first #{MCP_REPEATER_BODY_ROWS} rows of a page only " \
                "(each is a separate BLOB read) — narrow with id/filter, or page, to read the rest"
            end
            emit_more(j, pg.offset + paginated_repeaters.size < total_count, pg.offset + paginated_repeaters.size)
            j.field("sessions") { raw_rows(j, sessions) }
            Serialize.emit_redaction_note(j, tally.try(&.note)) if include_content || include_response_body
            unless on_repeater
              j.field "note", "TUI is not on the Repeater tab — `tui_repeater` may be stale; use `sessions` for persisted tabs."
            end
          end
        end)
      end

      private def emit_repeater_session(j : JSON::Builder, r : Store::RepeaterRecord,
                                        include_content : Bool = false,
                                        include_sensitive : Bool = false,
                                        tui_index : Int32? = nil,
                                        response_body_cap : Int32? = nil,
                                        tally : BodyTally? = nil,
                                        headers : Serialize::HeaderMark? = nil) : Nil
        j.object do
          # `id` is the name every repeater tool takes it under (`update_repeater{id}`, and what
          # `create_repeater` returns); `db_id` is the older spelling, kept beside it so a caller
          # that learned it keeps working (#1393).
          j.field "id", r.id
          j.field "db_id", r.id
          # The number the operator reads off the sub-tab chip ("6:POST /api"), beside the id
          # every tool here takes. Both, always, because holding one and needing the other is
          # the round trip this field exists to remove — and because acting on the wrong tab
          # is how an audit trail gets polluted. `position` below is the ORDERING COLUMN, not
          # a rank: it is what sorts the strip, not what the chip says.
          j.field "tui_index", tui_index if tui_index
          j.field "position", r.position
          # target/name/tags/sni are seeded from a captured request without scrubbing, so
          # they can carry invalid UTF-8 into the JSON-RPC line (see Serialize.text).
          j.field "target", Serialize.text(r.target)
          j.field "http2", r.http2?
          j.field "http3", r.http3?
          j.field "auto_content_length", r.auto_content_length?
          j.field "flow_id", r.flow_id if r.flow_id
          # Always present, "" when unnamed: the spelling create/update_repeater reply with.
          j.field "name", Serialize.text(r.name) || ""
          r_request_text = String.new(r.request).scrub
          # What tells two unnamed tabs on one origin apart, without include_content (#1561).
          j.field "summary", repeater_summary(r_request_text)
          j.field "tags", Serialize.text(r.tags) if r.tags
          j.field "sni", Serialize.text(r.sni) if r.sni
          # The tab's own TLS fingerprint (#844), when it has one. Absent means "the
          # destination's outbound_tls policy" — which is what every tab meant before it
          # existed, so a listing of untouched sessions is unchanged. An agent replaying one
          # through `send_request{repeater_id}` inherits this unless it passes its own.
          j.field "tls_preset", r.tls_preset if r.tls_preset
          # Beside the settings, because it is the one field here that is not one: the stored
          # bytes of an unterminated request render identically to a well-formed one in every
          # view gori has (#1075), so a listing is the only place an agent can find the odd
          # session out before it replays it and reads the origin's bare 400.
          emit_head_unterminated(j, CLI::Run.unterminated_head?(r.request,
            ws_http_only: r.ws_http_only?, http2: r.http2? || r.http3?))
          if include_content
            request = String.new(r.request)
            more = %(get_response_body_chunk(repeater_id: #{r.id}, part: "request", offset: …))
            if (t = tally) && (clean = redacted_wire(request, t))
              request = clean
              more = nil # the chunk tool pages the stored, unredacted bytes
            end
            headers.try &.consider(include_sensitive, request)
            emit_capped_text(j, "request", Serialize.redact_head(request, include_sensitive),
              raw: r.request, include_sensitive: include_sensitive, read_more: more)
            # What the credential headers are WIRED to, with the credentials still withheld —
            # `redact_head` above blanks `Authorization: Bearer $AUTH` and a live token
            # identically, so without this the operator cannot confirm an env binding without
            # asking for the secret. See `Serialize.env_header_shapes`.
            shapes = Serialize.env_header_shapes(r_request_text)
            unless shapes.empty?
              j.field("env_headers") do
                j.array do
                  shapes.each do |(name, shape)|
                    j.object { j.field "name", name; j.field "shape", shape }
                  end
                end
              end
            end
          end

          if Repeater::WsEngine.replayable?(r_request_text)
            ws_msgs = store.ws_messages_for_repeater(r.id)
            if include_content && (t = tally)
              ws_msgs, frames = Redact::Wire.ws_messages(ws_msgs, t.matcher)
              t.ws_frames += frames.size
            end
            j.field "ws_mode", true
            j.field "ws_message_count", ws_msgs.size
            j.field "ws_messages" do
              j.array do
                ws_msgs.each do |m|
                  j.object do
                    j.field "direction", m.direction
                    j.field "opcode", m.opcode
                    j.field "type", Repeater::WsSession.frame_type(m.opcode)
                    j.field "at", m.created_at
                    if m.text?
                      raw = String.new(m.payload)
                      j.field "payload", raw.scrub
                      # A TEXT frame carrying invalid UTF-8 is the RFC 6455 §8.1/§5.6
                      # validation payload, not an accident — see Serialize.emit_ws_messages.
                      unless raw.valid_encoding?
                        j.field "payload_lossy", true
                        j.field "payload_base64", Base64.strict_encode(m.payload)
                      end
                    else
                      # A binary frame carries arbitrary octets; emitting them as a raw
                      # string would put invalid UTF-8 on the stdio JSON-RPC stream (which
                      # must be well-formed UTF-8). Base64 it, like Serialize.emit_ws_messages.
                      j.field "binary", true
                      j.field "payload_base64", Base64.strict_encode(m.payload)
                    end
                  end
                end
              end
            end if include_content
          end

          if err = r.response_error
            j.field "last_error", Serialize.text(err)
          end
          if d = r.response_duration_us
            j.field "last_duration_us", d
          end
          if head = r.response_head
            resp = begin
              Proxy::Codec::Http1.parse_response_head(head)
            rescue
              nil
            end
            if resp
              j.field "last_status", resp.status
              j.field "last_reason", Serialize.text(resp.reason)
            end
            j.field "last_size", r.response_body_size if r.response_body_size
            if include_content
              headers.try &.consider(include_sensitive, String.new(head).scrub)
              j.field "last_response_head", Serialize.redact_head_opt(Serialize.head_text(head), include_sensitive)
              # A response head comes straight off a remote socket — the least trustworthy
              # source on this surface for UTF-8 validity — and `head_text` scrubs it. Same
              # companion `get_flow` already emits for a captured head.
              Serialize.emit_head_base64(j, "last_response_head", head, include_sensitive)
            end
          end
          emit_repeater_response_body(j, r, head, response_body_cap, include_sensitive, tally) if response_body_cap
        end
      end

      # The stored last response BODY, capped and decoded — so "why did tab 6 answer 500?" is
      # one call instead of three.
      #
      # Its own BLOB read (`get_repeater_full`), because `repeaters_mcp` leaves `response_body`
      # out on purpose and a listing must not start pulling megabytes; the caller decides which
      # rows get one and the tool names the ones it skipped.
      #
      # Decoded like `get_response_body_chunk`, through the same `ContentDecode` and reported
      # with the same `representation`/`decode_note` words, so the inline preview and the paged
      # read describe the same bytes the same way.
      private def emit_repeater_response_body(j : JSON::Builder, r : Store::RepeaterRecord,
                                              head : Bytes?, cap : Int32,
                                              include_sensitive : Bool,
                                              tally : BodyTally? = nil) : Nil
        full = store.get_repeater_full(r.id)
        body = full.try(&.response_body)
        # Distinguishes "never sent / no body" from "omitted": the caller ASKED for a body
        # here, so silence would be the only reading left and it is the wrong one.
        if body.nil? || body.empty?
          j.field "last_response_body_absent", true
          return
        end

        decoded, note, decode_complete = Proxy::Codec::ContentDecode.decode_full(head, body)
        # Same rule as the pager: a failed coding returns the captured entity, which is not
        # a decoded document. The note still says why.
        applied = Proxy::Codec::ContentDecode.applied?(decoded, note)
        bytes = decoded || body
        more = %(get_response_body_chunk(repeater_id: #{r.id}, part: "response", offset: …))
        if t = tally
          bytes = redacted_message(head, body, t)
          more = nil # the chunk tool pages the stored, unredacted bytes
        end
        text = String.new(bytes)
        emit_capped_text(j, "last_response_body", text,
          raw: bytes, include_sensitive: include_sensitive, read_more: more, cap: cap)
        emit_repeater_response_meta(j, text, applied, note, decode_complete, more, cap)
      end

      private def emit_repeater_response_meta(j : JSON::Builder, text : String, applied : Bool,
                                              note : String?, decode_complete : Bool,
                                              more : String?, cap : Int32) : Nil
        j.field "last_response_body_representation", applied ? "decoded" : "raw"
        j.field "last_response_body_origin", "target" # as `emit_body` labels it (#1586)
        j.field "last_response_body_decode_note", note if note
        decode_truncated = applied && !decode_complete
        j.field "last_response_body_decode_truncated", true if decode_truncated
        # `emit_capped_text` names a cursor only when it CUT. A body that fits but is not
        # UTF-8 — or whose decode stopped early — still needs the same pointer to read raw bytes.
        if more && (!text.valid_encoding? || decode_truncated) && text.bytesize <= cap
          j.field "last_response_body_read_more", more
        end
      end

      # A Repeater buffer through the body profile, or nil when the profile left it alone. The
      # head is framed as the TUI sends it first — a typed line ends in a bare LF, and
      # `Wire.wire` finds no body without a CRLF blank line — and the sanitized copy is used
      # only when it changed something, because its head is reframed (Content-Length rewritten,
      # a transfer coding undone) and this text is what an agent edits and writes back.
      private def redacted_wire(text : String, tally : BodyTally) : String?
        clean, result, decoded = Redact::Wire.wire(String.new(Env.normalize_wire(text)), tally.matcher)
        return unless result.redacted? || result.withheld?
        tally.bodies += result.count
        tally.decoded = true if decoded
        clean
      end

      # A stored response body as `get_flow` shows it under the profile: sanitized, and a
      # transfer that failed to decode withheld whole rather than a half-inflated prefix. Not a
      # `transfer_decoded`: the head this tool shows beside it is the stored one, not reframed.
      private def redacted_message(head : Bytes?, body : Bytes, tally : BodyTally) : Bytes
        clean = Redact::Wire.message(head, body, tally.matcher)
        tally.bodies += clean.count
        clean.body || Bytes.empty
      end

      # What the body profile did across one `get_repeater_context` answer: the counts and the
      # transfer flag its `body_redaction` reports, gathered from every emitter it passes.
      private class BodyTally
        getter matcher : Redact::Matcher
        property bodies = 0
        property ws_frames = 0
        property? decoded = false

        def initialize(@matcher)
        end

        def note : Serialize::RedactionNote
          Serialize::RedactionNote.new(@matcher.profile.name, @bodies, @ws_frames, decoded?)
        end

        # The counts as they stand, and putting them back: a row rendered and then dropped
        # must not be counted (#1649).
        def snapshot : {Int32, Int32, Bool}
          {@bodies, @ws_frames, @decoded}
        end

        def restore(s : {Int32, Int32, Bool}) : Nil
          @bodies, @ws_frames, @decoded = s
        end
      end

      # A stored text blob, capped for LLM use — plus everything the caller needs to know that
      # what it read is NOT what is stored.
      #
      # `scrub` is mandatory for the transport's UTF-8 contract but it is LOSSY and silently
      # so, and this is the ONLY way to read a repeater's request back. An agent that stored
      # exact octets with `request_base64` read them back U+FFFD-substituted, edited that
      # string, and wrote it home with `update_repeater` — turning a 6-byte body into 10 and
      # having gori recompute Content-Length to match, with `isError:false` throughout. So:
      # `<field>_lossy` + `<field>_base64` whenever scrubbing changed anything, the same
      # convention `Serialize.emit_lossy_text` / `emit_head_base64` already use, and the same
      # `include_sensitive` gate `emit_head_base64` uses — base64 is encoding, not redaction,
      # so emitting it by default would hand back the Authorization/Cookie bytes `redact_head`
      # just removed. A truncated blob gets `<field>_read_more` naming the cursor that serves
      # the rest, because 16 KiB of a 20 KB request with no way to fetch byte 16385 is the
      # same silence in a different shape.
      private def emit_capped_text(j : JSON::Builder, field : String, text : String, *,
                                   raw : Bytes? = nil, include_sensitive : Bool = false,
                                   read_more : String? = nil,
                                   cap : Int32 = MCP_REPEATER_REQUEST_MAX) : Nil
        cut = text.bytesize > cap
        # Compare and cut by BYTES (the cap is a byte budget), then scrub — a slice
        # through a multi-byte UTF-8 sequence would otherwise emit invalid UTF-8 into
        # the JSON-RPC stream, which must be well-formed UTF-8 over the stdio transport.
        j.field field, cut ? text.byte_slice(0, cap).scrub : text.scrub
        if cut
          j.field "#{field}_truncated", true
          j.field "#{field}_total_bytes", text.bytesize
          j.field "#{field}_read_more", read_more if read_more
        end
        return if !cut && text.valid_encoding?
        j.field "#{field}_lossy", true
        return unless include_sensitive && (bytes = raw)
        j.field "#{field}_base64", Base64.strict_encode(bytes)
      end

      # The live-TUI repeater snapshot (ui["repeater"]) is the raw editor state the human is
      # working on; its `request` / `upgrade_request` fields are full HTTP request text whose
      # headers carry Authorization/Cookie. The blob is persisted (and read back) VERBATIM, so
      # — unlike the sessions[] path (emit_repeater_session, which redact_head's its request +
      # response head) — it would bypass redaction if emitted as-is. Rebuild the object here,
      # running redact_head over those two text fields; every other field (summary, status,
      # ws payloads-as-body, timings) passes through unchanged. With include_sensitive the blob
      # is emitted verbatim, matching the sessions policy. The header mark records whether a
      # request or upgrade head in the snapshot had a value replaced (#2106).
      private def emit_tui_repeater(j : JSON::Builder, repeater : JSON::Any, include_sensitive : Bool,
                                    tally : BodyTally?, headers : Serialize::HeaderMark) : Nil
        if include_sensitive
          j.field "tui_repeater", repeater
          return
        end
        j.field("tui_repeater") { redact_tui_repeater(j, repeater, nil, tally, headers) }
      end

      # Re-emit the repeater snapshot with redaction. The raw-HTTP-text fields
      # (`request` / `upgrade_request`) are NESTED under "active" (repeater_controller
      # builds count/active_subtab/active{write_mcp_fields}), so walk recursively and run
      # redact_head over any string reached under one of those keys, at any depth — a
      # top-level-only pass would miss the nested request and leak its headers. Everything
      # else passes through verbatim.
      private def redact_tui_repeater(j : JSON::Builder, value : JSON::Any, key : String?,
                                      tally : BodyTally?, headers : Serialize::HeaderMark) : Nil
        if (key == "request" || key == "upgrade_request") && (s = value.as_s?)
          s = tally.try { |t| redacted_wire(s, t) } || s
          headers.consider(false, s)
          j.string Serialize.redact_head(s, false)
        elsif key == "messages" && (s = value.as_s?) && (t = tally) && (result = t.matcher.body(s.to_slice)).redacted?
          # The WebSocket tab's outgoing-frame editor, sanitized as the stored frames are.
          t.ws_frames += result.count
          j.string result.text
        elsif obj = value.as_h?
          j.object { obj.each { |k, v| j.field(k) { redact_tui_repeater(j, v, k, tally, headers) } } }
        elsif arr = value.as_a?
          j.array { arr.each { |v| redact_tui_repeater(j, v, nil, tally, headers) } }
        else
          value.to_json(j)
        end
      end

      # How old a `ui_state` row has to be before a live window is worth explaining (see the
      # freshness note). A minute: shorter and every ordinary pause earns a sentence.
      STILL_WATCHING_SECONDS = 60

      # The gori TUI windows attached to this project's database, or nil when this server
      # cannot look at all (`--db :memory:`, an unbound start, a spec harness that passed no
      # path). nil and empty are different answers and both reach the payload as such — the
      # same rule `holds_capture` follows, where a guessed `false` would be a claim.
      #
      # Kind-filtered by DIRECTORY (`AgentPresence::KIND_TUI`), which matters: this very
      # process announces its own `mcp` marker the moment it binds, so an unfiltered read is
      # never empty and would report a live TUI in every session forever.
      private def live_tui_windows : Array(AgentPresence::Entry)?
        path = @db_path
        return nil if path.nil? || path.empty?
        AgentPresence.live?(path, kind: AgentPresence::KIND_TUI)
      end

      # When the view last MOVED, and — only when it needs explaining — what an old timestamp
      # means: the operator is idle under a live window, or this is the last recording once
      # that window is gone.
      private def emit_recorded_at(j : JSON::Builder, parsed : JSON::Any,
                                   windows : Array(AgentPresence::Entry)?) : Nil
        rec = parsed["recorded_at"]?.try(&.as_i64?)
        return if rec.nil?
        j.field "recorded_at", rec
        # A corrupt/out-of-range recorded_at must not sink the whole tool: Time.unix_ms raises
        # on out-of-range, so guard it — keep the raw value, drop the derived fields.
        iso = begin
          Time.unix_ms(rec).to_rfc3339
        rescue
          return
        end
        age = (Time.utc.to_unix_ms - rec) // 1000
        j.field "recorded_at_iso", iso
        j.field "age_seconds", age
        # The marker and this timestamp answer DIFFERENT questions and neither corrects the
        # other: one says a window is attached, the other says when the view last MOVED — and
        # the TUI records only on change. A live window over an old row means the operator
        # has not moved. The same old row with no window is the recording that TUI left.
        # `windows` nil cannot tell, so it claims neither. `age_seconds` is never massaged,
        # and the row stays (#2108).
        return unless age > STILL_WATCHING_SECONDS
        if windows && !windows.empty?
          j.field "freshness_note",
            "a gori TUI is attached right now, and this row is old only because the TUI records " \
            "when the view MOVES — the operator has been sitting on this one, not away from it"
        elsif windows
          j.field "freshness_note",
            "no gori TUI is attached, so this is the last recording a window left, not a live selection"
        end
      end

      # Why there is no view to report. A window that is attached but has not published one
      # (just opened, or sitting on a tab that publishes nothing) is a different state from a
      # project the TUI has never been pointed at — and before #1091 both came out as the
      # latter, which is a claim rather than an absence.
      private def no_ui_state_note(raw : String?, windows : Array(AgentPresence::Entry)?) : String
        return "Recorded UI state was unreadable." unless raw.nil?
        return "A gori TUI is attached to this project but has not recorded a view yet." if windows && !windows.empty?
        "No UI state recorded for this project — the gori TUI may not have run against it."
      end

      private def emit_tui_presence(j : JSON::Builder, windows : Array(AgentPresence::Entry)?) : Nil
        j.field("tui") do
          j.object do
            if windows.nil?
              # Not `live:false`: "I cannot see" and "nobody is there" are different, and only
              # one of them is safe to act on. Nil has two causes (`live_tui_windows`): no
              # database path, or a path `AgentPresence.live?` cannot judge (in-memory, or a
              # marker open/lock that failed for a reason other than a live holder). The note
              # has to name the one that happened. Reusing the no-path sentence for both told
              # an in-memory server that it had no database path (#2132).
              j.field "unknown", true
              path = @db_path
              j.field "note", if path.nil? || path.empty?
                "this server has no database path to look beside, so it cannot tell whether a TUI is open"
              else
                "this server cannot tell whether a TUI is open: the database path cannot hold a presence marker, or a marker could not be read"
              end
              next
            end
            j.field "live", !windows.empty?
            j.field "windows", windows.size
            windows.each do |w|
              next unless w.holds_capture
              j.field "holds_capture", true
              w.pid.try { |p| j.field "pid", p }
              break
            end
            if windows.size > 1
              j.field "note",
                "#{windows.size} gori TUI windows are attached to this project and they share ONE " \
                "ui_state row (the window holding capture wins, and a view-only window takes it " \
                "over after a minute of the holder not moving) — this selection may belong to the " \
                "other window"
            end
          end
        end
      end

      # Name the call that turns a selection into data. Only this side knows the tool names,
      # and only History has a one-call form — saying so beats an agent discovering it by
      # calling `get_flow` two hundred times.
      private def emit_selection_next_call(j : JSON::Builder, selection : JSON::Any) : Nil
        kind = selection.as_h?.try { |o| o["kind"]?.try(&.as_s?) }
        note =
          case kind
          when "flow"
            "list_history{ids: selection.ids} returns them all in one call, in this order"
          when "issue"
            if serves?("get_issue")
              "get_issue{id} per id in selection.ids (there is no batch form)"
            else
              "get_issue is not exposed by this server; this issue cannot be read through MCP"
            end
          when "sitemap_node"
            if serves?("list_sitemap")
              "these are SITEMAP NODES, not flow ids — each is a {host, path}. " \
              "list_history{query: \"host:H path:P\"} reaches the traffic behind one; " \
              "list_sitemap{query: \"host:H\"} reads the node"
            else
              "these are SITEMAP NODES, not flow ids — each is a {host, path}. " \
              "list_history{query: \"host:H path:P\"} reaches the traffic behind one " \
              "(list_sitemap is not exposed by this server)"
            end
          when "intercept_item"
            if serves?("intercept_get")
              intercept_note = "intercept_get{item_id} per id in selection.ids, valid only while the hold lasts"
              intercept_note += " (intercept_list says whether the bridge is still live)" if serves?("intercept_list")
              intercept_note
            elsif serves?("intercept_list")
              "intercept_get is not exposed; intercept_list can show this item's preview and metadata, " \
              "but full detail is unavailable"
            else
              "intercept_get is not exposed by this server; this held item cannot be read through MCP"
            end
          end
        j.field "selection_next_call", note if note
      end

      private def parse_ui_state : JSON::Any?
        store.setting(Store::UI_STATE_KEY).try do |r|
          obj = JSON.parse(r)
          obj if obj.as_h?
        rescue
          nil
        end
      end

      # Repeater is the one `requires:` of `get_current_context` its DESCRIPTION names, so it
      # follows `serves?` the way `selection_next_call` does for the other three: with the
      # Repeater feature off (or filtered out) the chips have no MCP tool that resolves them.
      private def subtab_resolution : String
        if serves?("get_repeater_context")
          "resolve via get_repeater_context"
        else
          "no tool on this server resolves them (Repeater is not exposed)"
        end
      end

      # The tools/list schemas for the session-context tools, kept beside the handlers that
      # implement them. `Tools#list` composes every one of these; the action gate is applied
      # here rather than around one long block, so a new write tool cannot be added on the
      # wrong side of it by landing in the wrong place in a 1,300-line method.
      private def list_context_tools(j : JSON::Builder) : Nil
        tool j, "list_scope",
          "List scope include/exclude rules and the gates they feed: `enabled` (the " \
          "capture-side view lens only), `active_send_gate` (what this server may SEND — keyed " \
          "on rules EXISTING, so an unmatched target is refused SCOPE_BLOCKED even with " \
          "`enabled:false`), `sandbox` (hard containment; `blocks_all` when on with no include " \
          "rule)." { }

        recovery = unbindable? ? "restart with --project or --db" : project_recovery
        tool(j, "project_info",
          "Check live project selection, description, totals and read-only status before acting. " \
          "This overrides cached instructions. When unbound (bound:false), #{recovery}.", output_schema: PROJECT_INFO_OUTPUT) { }

        tool j, "get_current_context",
          "What the operator sees in the gori TUI and WHAT THEY SELECTED: tab, pane, sub-tab, " \
          "History-selected flow, and on History/Issues/Sitemap/Intercept a `selection`. " \
          "`selection.ids` = what a TUI batch verb would act on (MARKED rows, else the cursor " \
          "row, else an open detail's flow; `target_source` says which). " \
          "`selection_next_call` names the tool to read them (History: `list_history{ids}`) or " \
          "says none is exposed. SITEMAP selects (host, path) `nodes`, no `ids` (see `kind`). " \
          "`truncated` is the ONLY sign the list was cut — not `marked_count`, which counts " \
          "marks even when `target_source` overrides them; never act on a cut list. " \
          "`marked_hidden_count` = marks the operator's own filter hides. " \
          "`marked_subtabs` are CHIP NUMBERS that shift as sessions change: #{subtab_resolution}. " \
          "`marks_elsewhere` = other tabs holding marks. " \
          "`tui.live`/`tui.windows` = attached TUIs (sharing ONE state row); `tui.unknown` = " \
          "cannot tell. `age_seconds` = since the view last MOVED. Old while a TUI is attached " \
          "means the operator is idle, not away; old with `tui.live:false` is the last " \
          "recording, not a live selection. `available:false` = no recorded TUI view yet." { }

        tool j, "get_repeater_context",
          "The Repeater workbench sessions, metadata only unless include_content. Each reports " \
          "`id` (= `db_id`), the durable address every repeater tool takes, and `tui_index`, " \
          "the 1-based chip number the operator says, which shifts as sessions change." do |s|
          s.field "id", intprop("one repeater DATABASE id (not a tui_index)")
          s.field "limit", limitprop("max rows to return", REPEATER_CONTEXT_LIMIT)
          s.field "offset", intprop("start row (default 0)")
          s.field "query", strprop("case-insensitive SUBSTRING over name, target URL and stored request bytes; ANDed with 'filter'")
          s.field "filter", strprop("TUI sub-tab filter: #{Repeater::SubtabFilter::FIELDS.map { |f| "#{f}:" }.join(" ")}; `-` negates; bare words search name/summary/target/tags; `status:` = LAST send's outcome (a code, `status:4` for any 4xx, `error`, `unsent`)")
          s.field "include_content", boolprop("add request text, WS payloads, response head, credential headers' env-binding shape and the live TUI snapshot (may expose secrets)")
          s.field "include_sensitive", boolprop("with include_content, unredact credential headers and skip the default body redaction profile")
          s.field "include_response_body", boolprop("inline each session's last response BODY, decoded and capped; first #{MCP_REPEATER_BODY_ROWS} rows of a page only (rest omitted: pass 'id' or 'filter'); page further with get_response_body_chunk")
          s.field "max_body_bytes", intprop("cap for each inlined response body (default #{MCP_REPEATER_BODY_DEFAULT}, max #{MCP_REPEATER_BODY_MAX})")
        end
      end
    end
  end
end
