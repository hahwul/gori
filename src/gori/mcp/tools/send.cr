require "json"
require "base64"
require "../../store"
require "../../host_overrides"
require "../../rules"
require "../../repeater/engine"
require "../../repeater/h2_engine"
require "../../repeater/flow_request"
require "../../repeater/plan"
require "../../repeater/send_error"
require "../../repeater/request_rules"
require "../../repeater/send_persistence"
require "../../repeater/timing"
require "../../repeater/ws_engine"
require "../../repeater/draft_markers"
require "../../flow_mapper"
require "../../proxy/codec/http1"
require "../../env"
require "../../scope"
require "../request_builder"
require "../serialize"
require "../../probe"

module Gori
  module MCP
    class Tools
      # --- action / write tools (gated) ---------------------------------------

      @[Tool("send_request", gated: true, agent_action: true, env_refresh: true, permission: "send", feature: "repeater")]
      private def send_request(h) : Result
        return err("request cancelled", "CANCELLED") if cancelled?
        # FIRST, ahead of every other read: the one refusal whose entire value is its
        # position in this method. See `send_source_conflict`.
        conflict = send_source_conflict(h)
        return conflict if conflict
        # SECOND, and before any argument that costs a store write or a socket: a DRAFT session
        # carrying `§…§` is one the Repeater tab sends differently (#1068). Up here rather than
        # in `send_plan_options`' `repeater_id` branch so it is a coded INVALID_ARGUMENT naming
        # the field, like `minimize_repeater`'s twin refusal, instead of a bare exception string.
        markers = send_draft_marker_refusal(h)
        return markers if markers
        save = bool_arg(h, "save_as_repeater", false)
        record_history = bool_arg(h, "record_history", true)
        # `include_sensitive` is the spelling every OTHER tool that redacts uses (get_flow,
        # compare_flows, intercept_get, get_repeater_context, list_env, … — ten of them).
        # This tool alone said `include_sensitive_headers`, so an agent that learned the name
        # from the tool it read the flow with got INVALID_ARGUMENT from the tool it replays
        # with — on the one call whose whole point is reading back the Set-Cookie it just
        # earned. Both spellings are accepted; either one alone turns redaction off.
        include_sensitive_headers = bool_arg(h, "include_sensitive_headers", false) ||
                                    bool_arg(h, "include_sensitive", false)
        # Read BEFORE the send, not on the way out with the reply it shapes. These two only
        # affect how much of the RESPONSE is inlined, so reading them late looked free — and
        # was, right up until an unreadable value became a refusal instead of a silent
        # default. Then `max_body_bytes:"all"` put the request on the wire, wrote the History
        # flow and the saved repeater, and STILL answered `isError:true` — which an agent reads
        # as "nothing was sent", so it fixes the argument and sends a second real request with
        # a second repeater row behind it. Same rule `minimize_repeater` states for `apply`:
        # every argument is validated before the sends are spent.
        # The smaller default cap only when the rest of the body will be pageable afterwards —
        # from the History flow this send records, or the repeater it saves. With neither, a cut
        # would leave the tail unreachable, so an unrecorded send keeps the full default.
        body_auto = body_auto?(h) && (record_history || save)
        body_opts = body_return_opts(h, auto: body_auto)
        return body_opts if body_opts.is_a?(Result)
        body_cap, body_omit = body_opts
        issue_id = send_issue_id(h, save)
        return issue_id if issue_id.is_a?(Result)
        follow = send_follow_redirects(h)
        return follow if follow.is_a?(Result)

        # Layer 1's policy is chosen here (`Outbound.agent`) and handed to the builder — the
        # builder must never pick it, or MCP's strict "no scope ⇒ refuse" default would
        # silently become whichever policy got hard-coded there (DESIGN.md §7).
        ob = outbound(bool_arg(h, "allow_unscoped", false))
        # The digest a written-back response is stamped with: the row's request as it is sent,
        # read BEFORE the send — a TUI edit landing during it must not be credited with this answer.
        sent_row_digest = sent_repeater_digest(h)
        built_plan = build_send_plan(h, ob)
        return built_plan if built_plan.is_a?(Result)
        plan, request_line_rewritten = built_plan
        if follow > 0 && plan.websocket?
          return err("'follow_redirects' follows HTTP redirects — this request is a WebSocket handshake",
            "INVALID_ARGUMENT", field: "follow_redirects")
        end
        # OPT-IN Match&Replace parity (before the scope gate + History write so the
        # recorded/effective request == the wire); byte-exact by default.
        plan, applied_rules = maybe_apply_request_rules(h, plan)
        # A field-native send has no h1-text source: its `built.bytes` is the FAITHFUL
        # pseudo-explicit dump (`H2Engine.field_dump`), so the recorded/reported request shows
        # `:scheme` and every duplicate pseudo the h1 projection drops (F11). The byte path is
        # untouched — `plan.bytes` is still the operator's text there.
        built =
          if fields = plan.h2_fields
            RequestBuilder::Built.new(Repeater::H2Engine.field_dump(fields, plan.h2_body),
              plan.scheme, plan.host, plan.port)
          else
            RequestBuilder::Built.new(plan.bytes, plan.scheme, plan.host, plan.port)
          end
        # The saved session is a Repeater tab, so this is `create_repeater`'s gate, asked before
        # the send: a refusal must not follow a request that went out.
        saves_chain = save ? saved_chain(plan, built.bytes) : nil
        denied = exec_refusal(saves_chain) if saves_chain
        return denied if denied
        gate = send_gate(ob, plan)
        return gate if gate.is_a?(Result)
        sc = gate
        http2 = plan.http2?
        http3 = plan.http3?
        # The SEND SEAM's output, taken once: `plan.bytes` is the assembled draft, and the two
        # passes that turn it into the message (the `$NAME` binding pass and the active session
        # slot's header overlay) used to run out of sight inside `plan.send`. So the recorded
        # flow and `effective_request` — this tool's "what actually went out" — described a
        # request without the identity the socket carried. Sent through `send_wire`, so the
        # bytes reported and the bytes written are the same slice.
        #
        # The project budget's slot first (#1601): a wait for the rate must not age what the wire
        # pass mints (a `$GEN.TOTP`), and a send the budget refuses never left gori, so it gets
        # no History row. Every return below that does not send hands the slot back.
        if reason = plan.admit(cancel_signal)
          return err("request cancelled", "CANCELLED") if cancelled?
          return budget_refused(reason)
        end
        h1_wire = plan.wire_bytes
        # With a session slot active the row holds the wire, so a header the slot sets, or a value
        # bound from a response, can bring a chain the draft did not have.
        if save && !saves_chain && plan.h2_fields.nil? &&
           (commands = saved_chain(plan, plan.replay_request(h1_wire))) && (denied = exec_refusal(commands))
          discard_wire(ob)
          return denied
        end
        wire = wire_request(plan, built, h1_wire)
        recorded_flow_id = nil.as(Int64?)
        if record_history
          id = record_outbound_request(built, wire, plan.http_version, plan.h2_fields,
            source_ref: send_seed_ref(h), rewrite: plan.rewrite)
          # BEFORE the send, and it stays that way: `record_history` defaults to true and is an
          # audit promise, so a row that cannot be written means this request must not go out
          # unaudited. `insert_flow` answers 0 rather than blocking when it loses SQLite's single
          # writer slot to a capturing peer (Store#insert_flow) — momentary, and PROJECT_BUSY /
          # retryable is what an agent's error policy can act on. It used to raise `Gori::Error`,
          # which the rescue below coded INVALID_ARGUMENT: "fix your arguments" for a call whose
          # arguments were fine, so the agent rewrote a correct request instead of retrying it.
          if id <= 0
            discard_wire(ob)
            return busy("could not record this request in History — the project's writer is busy " \
                        "(a gori capturing beside this server holds SQLite's single writer slot). " \
                        "NOTHING was sent. Retry in a moment, or pass record_history=false only if " \
                        "an unaudited send is intentional.")
          end
          recorded_flow_id = id
        end
        if cancelled?
          discard_wire(ob)
          # The row above was written for a send that is not going to happen.
          recorded_flow_id.try { |fid| store.delete_flow(fid) }
          return err("request cancelled", "CANCELLED")
        end
        result = plan.send_wire(h1_wire, cancel_signal, admitted: true)
        # The active session slot's `$NAME` that `plan.wire_bytes` shipped LITERALLY, drained
        # here because this tool IS the run summary for a synchronous send. Without it the only
        # trace was a `Log.warn` line on the server's STDERR, which no agent reads — so a call
        # under `set_active_session_slot` whose binding was never minted came back as an
        # ordinary 401/200 with nothing saying the session was absent from the bytes. One
        # sentence with the three `gori run` surfaces (`CLI::Run.unbound_overlay_note`).
        unbound_overlay = CLI::Run.unbound_overlay_note(Env.take_unbound_overlay)
        flow_response_saved = recorded_flow_id ? record_outbound_response(recorded_flow_id, result) : false
        # After both: the request left, so a cancel still finalizes its History row (it stayed
        # Pending for good) and drains the overlay (the next send reported this one's names).
        return err("request cancelled", "CANCELLED") if cancelled?
        # `follow_redirects`: the hops off this answer, each recorded like this send. `result`
        # stays the answer to the request the caller named — the repeater write-back and the
        # saved session pair with it — and `final` is the last real response, the one reported.
        chain = nil.as(Repeater::Redirect::Chain?)
        final = result
        final_flow_id, final_flow_saved = recorded_flow_id, flow_response_saved
        if follow > 0
          chain = follow_send_redirects(plan, h1_wire, result, follow, record_history)
          final = chain.final
          if last = chain.steps.reverse.find { |s| s.error.nil? }
            final_flow_id, final_flow_saved = last.flow_id, last.response_saved
          end
        end
        per_send_edit = per_send_edit(h, applied_rules)
        write_back_repeater_response(h, result, per_send_edit, sent_row_digest)
        # Audit trail on STDERR — never STDOUT (reserved for JSON-RPC).
        Log.info { "send_request #{built.scheme}://#{built.host}:#{built.port} http2=#{http2} http3=#{http3} scope=#{sc.decision} flow_id=#{recorded_flow_id || "none"} -> #{result.ok? ? "ok" : result.error}" }

        repeater_id, repeater_response_saved = persist_send_repeater(h, save, built,
          plan.h2_fields ? built.bytes : plan.replay_request(h1_wire), http2, result,
          issue_id, recorded_flow_id, plan.h2_fields,
          sni: plan.sni, auto_cl: send_persist_auto_cl(h), tls_preset: plan.tls_preset, http3: http3)
        # Issue links come from MCP-only arguments, so that relation stays in this adapter; the
        # shared seam persists the Repeater row and its response evidence. The request already
        # went out, so the refusal names where its response is.
        if issue_id && repeater_id && !link_issue_repeater(issue_id, repeater_id)
          return busy("request sent#{recorded_flow_id ? " (flow #{recorded_flow_id})" : ""} and repeater ##{repeater_id} " \
                      "saved, but its issue link NOT written (store busy or unwritable); " \
                      "retry with update_issue(id: #{issue_id}, repeater_id: #{repeater_id})")
        end

        # Chosen before the send, confirmed after it: when neither the History record nor the
        # saved repeater landed there is nowhere to page a cut body from, so it goes out whole.
        # After a followed chain the body is the LAST hop's, so only its own History row can page
        # it; the saved repeater holds the first answer.
        body_more = body_auto ? send_body_more(final_flow_saved ? final_flow_id : nil,
          repeater_response_saved && !chain.try(&.steps.any?(&.error.nil?)) ? repeater_id : nil) : nil
        body_cap = Serialize::MAX_TEXT if body_auto && body_more.nil?
        Result.new(send_result_json(final, recorded_flow_id, repeater_id,
          include_sensitive_headers, sc, built, wire, plan.http_version, body_cap, body_omit,
          bool_arg(h, "apply_rules", false) ? applied_rules : nil, plan.h2_fields,
          request_line_rewritten, plan.websocket?, unbound_overlay,
          # h1 ONLY, and asked of `h1_wire` rather than of `wire`. A blank-line head
          # terminator is an HTTP/1.1 wire fact: `wire` on h2 is the HPACK dump, which has no
          # such thing to look for, and neither does the field-native form. And the h2 BYTE
          # path is not merely unanswerable but exempt — `H2Engine` re-encodes `h1_wire` as a
          # field list in which the missing line was never represented, so the request that
          # reaches the socket is well-formed and the note would describe bytes nothing sent.
          # See `CLI::Run.unterminated_head?`, which argues it at length.
          head_unterminated: plan.h2_fields.nil? && !plan.field_framed? && !Env.head_terminated?(h1_wire),
          # https only: a plaintext leg sends no ClientHello, so naming a preset there would
          # report a handshake that did not happen.
          tls_preset: plan.scheme == "https" ? plan.tls_preset : nil,
          body_more: body_more, via: Proxy::Upstream.via(plan.host, plan.scheme, plan.port),
          kept_repeater: per_send_edit && result.ok? ? int(h, "repeater_id").try { |rid| {rid, per_send_edit} } : nil,
          freeze_ref: if repeater_id && repeater_response_saved
            %(ref_kind:"repeater" ref_id:#{repeater_id})
          elsif recorded_flow_id && flow_response_saved
            %(ref_kind:"flow" ref_id:#{recorded_flow_id})
          end, redirects: chain,
          transformed: plan.transformed, rule_report: plan),
          is_error: !final.ok?, event_flow_id: recorded_flow_id, event_note: send_event_note(built, result))
      rescue ex : Gori::Error
        # Bad input (missing/invalid url, illegal header, …) — return a clean
        # actionable message instead of letting call()'s generic "tool error:"
        # wrapper swallow it, matching fuzz_start's FuzzArgError handling.
        Result.new(ex.message || "invalid request arguments", is_error: true)
      end

      # Fire several saved HTTP repeaters as ONE synchronized multi-endpoint race (#1236): N
      # distinct requests on the wire in one narrow window (h1 last-byte-sync, h2 single-packet)
      # to hit a TOCTOU across DISTINCT endpoints. The headless counterpart of the TUI's
      # send card's At once; the first multi-request send tool on MCP (`send_request` is one
      # request). All members must resolve to ONE origin and share the transport.
      @[Tool("race_requests", gated: true, agent_action: true, env_refresh: true,
        requires: ["get_job", "stop_job"], permission: "send", feature: "repeater")]
      private def race_requests(h) : Result
        members = race_member_ids(h)
        return members if members.is_a?(Result)
        forced = race_transport_arg(h)
        verbatim = bool_arg(h, "verbatim", false)
        insecure = bool_arg(h, "insecure", false)
        timeout = fuzz_timeout(h)
        ob = outbound(bool_arg(h, "allow_unscoped", false))
        ob.halt = cancel_signal # a cancel also ends a wait for the project budget

        built = build_race_plan(members, forced, insecure, verbatim, timeout, store, ob)
        return built if built.is_a?(Result)
        plan, labels = built

        gate = send_gate(ob, plan, members)
        return gate if gate.is_a?(Result)

        run_or_background(h, "race_requests", "#{plan.scheme}://#{plan.host}:#{plan.port}") do |cancel|
          race_run(ob, plan, members, labels, cancel)
        end
      end

      # The race itself, past every refusal: inline, or on a `background:true` job's fiber.
      # `send_race` polls nothing, so a stop only ends a wait for the project budget.
      private def race_run(ob : Outbound, plan : Repeater::Plan, members : Array(Int64), labels : Array(String),
                           cancel : Proc(Bool)?) : Result
        ob.halt = cancel
        results = plan.send_race
        Log.info { "race_requests #{plan.scheme}://#{plan.host}:#{plan.port} x#{results.size} (#{plan.http3? ? "h3" : (plan.http2? ? "h2" : "h1")}) -> #{results.count(&.ok?)} ok" }
        Result.new(race_result_json(members, labels, results, plan))
      end

      # The validated race member ids, or the error Result to return as-is: an array of at least
      # two integers, capped at the race ceiling.
      private def race_member_ids(h) : Array(Int64) | Result
        ids_json = h["repeater_ids"]?.try(&.as_a?)
        unless ids_json && ids_json.size >= 2
          return err("'repeater_ids' must be an array of at least two saved HTTP repeater ids — a race of one proves nothing",
            "INVALID_ARGUMENT", field: "repeater_ids")
        end
        members = [] of Int64
        ids_json.each do |v|
          id = v.as_i64?
          return err("'repeater_ids' must be integers", "INVALID_ARGUMENT", field: "repeater_ids") unless id
          members << id
        end
        if members.size > Repeater::MAX_RACE_MEMBERS
          return err("#{members.size} members exceeds the #{Repeater::MAX_RACE_MEMBERS}-member race ceiling",
            "INVALID_ARGUMENT", field: "repeater_ids")
        end
        members
      end

      # The ready-to-send race plan and its per-member labels, or the error Result to return:
      # loads every session, resolves the transport (forced, or the sessions' shared one),
      # asserts one origin across the group, and builds ONE plan over every member's request.
      private def build_race_plan(members : Array(Int64), forced : {Bool, Bool}?, insecure : Bool,
                                  verbatim : Bool, timeout : Time::Span?, st : Store,
                                  ob : Outbound, what : String = "a race") : {Repeater::Plan, Array(String)} | Result
        loaded = [] of {Int64, Store::RepeaterRecord}
        seeds = Set(Int64).new # the members still holding their flow seed's bytes (#1670)
        members.each do |id|
          rec = st.get_repeater(id)
          return not_found("no repeater with id #{id}") unless rec
          # §…§ markers render through their ¦chain on a Repeater send; this path cannot, so a
          # live one would put the literal § bytes on the wire — refuse it exactly as
          # send_request's repeater_id replay does. `verbatim` waives it, the same way.
          if !verbatim && Repeater::DraftMarkers.live?(st, rec)
            return err("#{Repeater::DraftMarkers.refusal(id, MARKER_REMEDY)} NOTHING was sent.",
              "INVALID_ARGUMENT", field: "repeater_ids")
          end
          seeds << id if Repeater::DraftMarkers.evidence?(st, rec)
          loaded << {id, rec}
        end
        overrides = Gori::HostOverrides.load(st)

        mode = forced || race_shared_transport(loaded)
        return mode if mode.is_a?(Result)

        # The dial SIGNATURE every member must share (this also validates each target / env): the
        # group rides ONE Sender built from the anchor, so a member whose origin, Content-Length
        # policy, SNI or TLS preset differs would be silently sent under the anchor's — refuse
        # instead of flattening it. `verbatim` folds the CL column uniform, so it only fires on a
        # real stored difference.
        sigs = [] of Repeater::RaceSignature
        wires = [] of Bytes
        labels = [] of String
        loaded.each do |(id, rec)|
          probe = race_member_probe(id, rec, race_member_options([rec.request], rec, insecure, overrides,
            verbatim, timeout, session_transport(rec), seeds.includes?(id)), ob)
          return probe if probe.is_a?(Result)
          sigs << Repeater.race_signature(probe.scheme, probe.host, probe.port,
            !verbatim && rec.auto_content_length?, rec.sni, rec.tls_preset)
          wires << rec.request
          labels << "##{id} #{race_member_request_line(rec.request)}"
        end
        if differs = Repeater.race_signature_difference(sigs)
          return err("the sessions differ in #{differs} — a race rides one connection shape (origins: #{sigs.map { |(s, ho, po, _, _, _)| "#{s}://#{ho}:#{po}" }.uniq!.join(", ")})",
            "INVALID_ARGUMENT", field: "repeater_ids")
        end

        # One plan, one provenance (#1670): see `DraftMarkers.mixed_group_refusal`.
        group = loaded.map { |(id, rec)| Repeater::DraftMarkers::GroupMember.new(id, rec.request, seeds.includes?(id)) }
        if why = Repeater::DraftMarkers.mixed_group_refusal(group, verbatim, what)
          return err(why, "INVALID_ARGUMENT", field: "repeater_ids")
        end
        anchor = loaded.first[1]
        plan = begin
          Repeater::Plan.build(race_member_options(wires, anchor, insecure, overrides, verbatim, timeout, mode,
            group.all?(&.captured)), ob)
        rescue ex : Repeater::PlanError
          return send_plan_error(ex, "repeater_ids")
        end
        {plan, labels}
      end

      # One member's own plan (which validates its target / env), or the refusal to return.
      private def race_member_probe(id : Int64, rec : Store::RepeaterRecord, options : Repeater::PlanOptions,
                                    ob : Outbound) : Repeater::Plan | Result
        probe = Repeater::Plan.build(options, ob)
        # As `send_request{repeater_id}` refuses it: a handshake session's exchange is framed,
        # and a race would send it as a plain request and report its 101 as the answer.
        if probe.websocket? && !rec.ws_http_only?
          return err("repeater #{id} is a WebSocket handshake — use send_websocket. NOTHING was sent.",
            "INVALID_ARGUMENT", field: "repeater_ids")
        end
        probe
      rescue ex : Repeater::PlanError
        send_plan_error(ex, "repeater_ids")
      end

      # PlanOptions for one race member (or the whole group, when `requests` carries every
      # member's bytes and `rec` is the anchor). Mirrors the CLI's `session_plan_options`.
      private def race_member_options(requests : Array(Bytes), rec : Store::RepeaterRecord,
                                      insecure : Bool, overrides : Gori::HostOverrides?,
                                      verbatim : Bool, timeout : Time::Span?, transport : {Bool, Bool},
                                      evidence : Bool) : Repeater::PlanOptions
        Repeater::PlanOptions.new(requests, evidence: evidence,
          default_target: rec.target, http2: transport[0], http3: transport[1], sni: rec.sni, timeout: timeout,
          expand_request: !verbatim, expand_bindings: !verbatim, preserve_field_case: verbatim,
          auto_content_length: !verbatim && rec.auto_content_length?, verify: !insecure && @verify_upstream,
          overrides: overrides, tls_preset: rec.tls_preset)
      end

      # The transport every loaded session shares, or the refusal when they mix (a session's
      # transport is one of three: `http3?` wins over `http2?`, as on a send).
      private def race_shared_transport(loaded : Array({Int64, Store::RepeaterRecord})) : {Bool, Bool} | Result
        modes = loaded.map { |(_, rec)| session_transport(rec) }.uniq!
        return modes.first if modes.size == 1
        names = modes.map { |(h2, h3)| h3 ? "HTTP/3" : (h2 ? "HTTP/2" : "HTTP/1.1") }.sort!
        err("the sessions mix #{names.join(" and ")} — pass http2:true, http3:true, or both false to force one",
          "INVALID_ARGUMENT", field: modes.any?(&.[1]) ? "http3" : "http2")
      end

      # A saved session's transport as `{http2, http3}`: `http3?` wins, as it does on a send.
      private def session_transport(rec : Store::RepeaterRecord) : {Bool, Bool}
        rec.http3? ? {false, true} : {rec.http2?, false}
      end

      # The transport a race/timing call FORCES, or nil to take the sessions' shared one. Either
      # flag forces: `http3:true`, `http2:true`, and an explicit false on either (the other one
      # absent) all name the protocol every member rides.
      private def race_transport_arg(h) : {Bool, Bool}?
        return nil unless present?(h, "http2") || present?(h, "http3")
        transport_arg(h)
      end

      # The `transport` a race or timing reply reports.
      private def race_transport_label(plan : Repeater::Plan) : String
        return "single-packet h3" if plan.http3?
        plan.http2? ? "single-packet h2" : "last-byte-sync h1"
      end

      private def race_member_request_line(request : Bytes) : String
        line = String.new(request[0, {request.size, 200}.min]).lines.first?.try(&.strip)
        line && !line.empty? ? line : "(no request line)"
      end

      # One race's per-member results as JSON: status, size and RELEASE-RELATIVE timing (each
      # member's duration is measured from the synchronized release), plus `won_2xx` as a NEUTRAL
      # count (how many members answered 2xx). Whether that count is a finding is the agent's to
      # judge from the endpoints raced — for a multi-endpoint race each endpoint may legitimately
      # answer 2xx, so this does not editorialize.
      #
      # Each member also carries its session `id`, its `head` (redacted as send_request's headers
      # are) and its `body` (#1678): when every side answers 200 the body is the only evidence of
      # which request won. A race is not stored, so there is no chunk tool to page either from —
      # so each member gets an equal share of the reply budget, half for its body (a floor large
      # heads cannot eat) and a quarter for its head (`head_truncated` past it). JSON escaping and
      # base64 can still outgrow a share, so the reply is measured and both caps halved until it fits.
      private def race_result_json(ids : Array(Int64), labels : Array(String), results : Array(Repeater::Result),
                                   plan : Repeater::Plan) : String
        share = REPLY_ROWS_BUDGET // {results.size, 1}.max
        head_cap, body_cap = share // 4, share // 2
        loop do
          json = race_result_json(ids, labels, results, plan, head_cap, body_cap)
          return json if json.bytesize <= REPLY_ROWS_BUDGET || body_cap == 0
          head_cap //= 2
          body_cap //= 2
        end
      end

      private def race_result_json(ids : Array(Int64), labels : Array(String), results : Array(Repeater::Result),
                                   plan : Repeater::Plan, head_cap : Int32, body_cap : Int32) : String
        won = results.count { |r| r.ok? && (s = r.response.try(&.status)) && 200 <= s < 300 }
        JSON.build do |j|
          j.object do
            j.field "target", "#{plan.scheme}://#{plan.host}:#{plan.port}"
            j.field "transport", race_transport_label(plan)
            j.field "responded", results.count(&.ok?)
            j.field "won_2xx", won
            j.field "members" do
              j.array do
                labels.each_with_index do |label, i|
                  r = results[i]?
                  j.object do
                    j.field "id", ids[i]
                    j.field "label", label
                    j.field "ok", r.try(&.ok?) || false
                    j.field "status", r.try(&.response.try(&.status))
                    j.field "size", r.try { |x| (x.head.size + (x.body.try(&.size) || 0)) }
                    j.field "duration_us", r.try(&.duration_us)
                    j.field "incomplete", r.try(&.incomplete?) || false
                    j.field "error", r.try(&.error)
                    emit_race_member_message(j, r, head_cap, body_cap) if r
                  end
                end
              end
            end
          end
        end
      end

      # One member's `head` — redacted BEFORE the cut, so a cut cannot split a credential out of
      # the redaction's reach — and its `body`.
      private def emit_race_member_message(j : JSON::Builder, r : Repeater::Result, head_cap : Int32, body_cap : Int32) : Nil
        head = Serialize.redact_head(String.new(r.head).scrub, false)
        if head.bytesize > head_cap
          j.field "head", head.byte_slice(0, head_cap).scrub
          j.field "head_truncated", true
          j.field "head_size", head.bytesize
        else
          j.field "head", head
        end
        Serialize.emit_body(j, "body", "target", r.head, r.body, false, body_cap)
      end

      @[Tool("timing_requests", gated: true, agent_action: true, env_refresh: true,
        requires: ["get_job", "stop_job"], permission: "send", feature: "repeater")]
      private def timing_requests(h) : Result
        members = timing_member_ids(h)
        return members if members.is_a?(Result)
        forced = race_transport_arg(h)
        verbatim = bool_arg(h, "verbatim", false)
        insecure = bool_arg(h, "insecure", false)
        timeout = fuzz_timeout(h)
        # The shared bounded reader: an unreadable value is INVALID_ARGUMENT (not the default), and
        # one past Int32 is clamped rather than raising OverflowError as INTERNAL.
        iterations = bounded_int_arg(h, "count", Repeater::Timing::Stats::DEFAULT_ITERATIONS.to_i64,
          min: 1, max: Repeater::Timing::Stats::MAX_ITERATIONS.to_i64).to_i
        warmup = bounded_int_arg(h, "warmup", Repeater::Timing::Stats::DEFAULT_WARMUP.to_i64,
          min: 0, max: (iterations - 1).to_i64).to_i
        interleaved = bool_arg(h, "interleaved", false)
        ob = outbound(bool_arg(h, "allow_unscoped", false))

        # The same origin/transport unification the race uses — a differential pair rides one
        # connection shape too, so a mismatch is refused rather than flattened.
        built = build_race_plan(members, forced, insecure, verbatim, timeout, store, ob, "a timing run")
        return built if built.is_a?(Result)
        plan, labels = built

        gate = send_gate(ob, plan, members)
        return gate if gate.is_a?(Result)

        run_or_background(h, "timing_requests", "#{plan.scheme}://#{plan.host}:#{plan.port}") do |cancel|
          timing_run(plan, labels, iterations, warmup, interleaved, cancel)
        end
      end

      # The pairs themselves, past every refusal: inline, or on a `background:true` job's fiber.
      private def timing_run(plan : Repeater::Plan, labels : Array(String), iterations : Int32, warmup : Int32,
                             interleaved : Bool, cancel : Proc(Bool)?) : Result
        mode = interleaved ? Repeater::Timing::Mode::Interleaved : Repeater::Timing::Mode::Auto
        rep = Repeater::Timing.run(plan, iterations: iterations, mode: mode, warmup: warmup,
          cancel: -> { !!cancel.try(&.call) })
        transport = interleaved ? "interleaved" : race_transport_label(plan)
        Log.info { "timing_requests #{plan.scheme}://#{plan.host}:#{plan.port} x#{rep.iterations} (#{transport}) -> #{rep.verdict}" }
        subject = Repeater::Timing::Present::Subject.new(
          a_label: labels[0]? || "A", b_label: labels[1]? || "B",
          origin: "#{plan.scheme}://#{plan.host}:#{plan.port}", transport: transport, mode: mode.to_s.underscore,
          warmup: warmup)
        Result.new(JSON.build { |j| Repeater::Timing::Present.report_object(j, rep, subject) })
      end

      # Timing analysis compares EXACTLY two variants (a differential oracle, not an N-way race).
      private def timing_member_ids(h) : Array(Int64) | Result
        ids_json = h["repeater_ids"]?.try(&.as_a?)
        unless ids_json && ids_json.size == 2
          return err("'repeater_ids' must be an array of exactly two saved HTTP repeater ids — timing analysis compares a pair (A vs B)",
            "INVALID_ARGUMENT", field: "repeater_ids")
        end
        members = [] of Int64
        ids_json.each do |v|
          id = v.as_i64?
          return err("'repeater_ids' must be integers", "INVALID_ARGUMENT", field: "repeater_ids") unless id
          members << id
        end
        members
      end

      # The two arguments that name a request gori has ALREADY stored. Exactly one may be given.
      SEND_SOURCE_ARGS = %w[flow_id repeater_id]

      # The arguments that DEFINE the request bytes. A stored source carries every one of them
      # already, so naming one beside a source describes a second, different request.
      # `verbatim`, `http2`, `http3`, `sni`, `tls_preset`, `reframe_grpc`, `grpc_fields`, `change_method`, `body_as`,
      # `timeout_ms`, `insecure` and `keep_request_line` are deliberately NOT here: each one modifies how the stored request
      # is sent, which is exactly what a per-send override is for. (`keep_request_line` is read
      # only by the `flow_id` branch, as its own schema text says — it combines with a source
      # without describing a different request, which is the line this constant draws.)
      SEND_SHAPING_ARGS = %w[url method headers body body_base64 raw raw_base64 h2_fields]

      # The shaping arguments that EDIT the request a `flow_id` names, for this send only, as
      # `gori run repeater <flow-id> -X/--path/-H/--rm-header/-d` does (`send_flow_edits.cr`).
      # `path` and `remove_headers` mean nothing without a flow, so they are refused beside any
      # other source. `url` is NOT an edit: it can name another origin, and the capture's own
      # cookies and tokens would go there.
      SEND_FLOW_EDIT_ARGS = %w[method path headers remove_headers body body_base64]

      # The refusal for a `send_request` whose arguments describe more than one request, or nil
      # when they describe exactly one. Returned before anything is read, built, recorded or
      # dialled.
      #
      # This used to be a REPORT: the stored source won the precedence, the send went out, and
      # `ignored_fields` + `precedence_warning` named the dropped arguments in the reply. On a
      # GET that is merely confusing. On the state-changing request an agent was trying to
      # REPLACE — a saved POST it meant to re-aim at a harmless path with a harmless body — the
      # stored request executes for real a second time, and the explanation arrives after the
      # side effect (#906). A warning cannot un-create the resource it describes.
      #
      # A `flow_id` with only `SEND_FLOW_EDIT_ARGS` beside it is not a conflict: those are merged
      # into the capture, so what goes out is what the call describes.
      #
      # So it is a refusal, which costs the caller one round-trip and zero requests, and it is
      # the rule every neighbouring pair already follows: `flow_id` + `repeater_id` here,
      # `fuzz_start`'s "pass ONE template source", `gori run fuzz`'s "<flow-id> and
      # --flow/--repeater/--request cannot be combined". Refusing is also the direction that
      # stays open: a later release may choose to APPLY overrides onto a stored source
      # (`gori run repeater <flow-id> -H/-b/--target` already does), and a caller written
      # against the refusal keeps working. The reverse is not true — teaching agents that the
      # pair means "my overrides are ignored" and later honouring them silently re-aims live
      # traffic.
      private def send_source_conflict(h) : Result?
        sources = SEND_SOURCE_ARGS.select { |f| present?(h, f) }
        if sources != %w[flow_id] && (stray = %w[path remove_headers].find { |f| describes?(h, f) })
          return err("'#{stray}' edits the request a flow_id names, and this call names #{sources.empty? ? "no flow" : sources.join(" + ")}. " \
                     "NOTHING was sent. #{sources.empty? ? "Put the path in url, and leave out headers you do not want." : "Edit a saved session with update_repeater."}",
            "INVALID_ARGUMENT", field: stray)
        end
        return nil if sources.empty?
        # `describes?` and not `present?` — see its own comment. An `url: ""` from a client
        # that fills every declared property names no request, and refusing it would make this
        # gate fire on a call that means exactly one thing.
        shaping = SEND_SHAPING_ARGS.select { |f| describes?(h, f) || (f == "body" && empty_body_named?(h)) }
        return nil if sources.size == 1 && shaping.empty?
        return nil if sources == %w[flow_id] && (shaping - SEND_FLOW_EDIT_ARGS).empty?
        err(send_conflict_message(sources, shaping), "INVALID_ARGUMENT",
          # The SOURCE, never one of the overrides, and this is the one field on the refusal
          # with a safety argument behind it. `field` is what a client rendering a single
          # argument tells the model to remove — and removing an override is the resolution
          # that RE-SENDS the stored request, which is the side effect this whole gate exists
          # to prevent. Dropping the source sends what the caller described instead, which is
          # inert if the caller was wrong.
          field: sources.first,
          # BOTH halves, always: the two-source branch used to return before `shaping` was
          # computed, so `{flow_id, repeater_id, url, body}` was refused twice, for a
          # different reason each time.
          details: JSON.parse({"conflicting_fields" => sources + shaping}.to_json))
      end

      # The sentence for `send_source_conflict`: what was named, that nothing was sent, and
      # the way out — which is NOT one sentence for both conflicts. An `h2_fields` caller is
      # deliberately bypassing the h1 text carrier (a duplicate pseudo, a leading-space value),
      # so telling it to "describe the request with url/method/headers/body" prescribes the
      # one carrier that cannot hold its test.
      private def send_conflict_message(sources : Array(String), shaping : Array(String)) : String
        named =
          if sources.size > 1
            "two stored requests (#{sources.join(" + ")})"
          else
            "the request stored under #{sources.first}"
          end
        named += ", and #{shaping.size == 1 ? "an argument that describes" : "arguments that describe"} " \
                 "another (#{shaping.join(", ")})" unless shaping.empty?
        remedy =
          if shaping.includes?("h2_fields")
            "Drop #{sources.join(" and ")} and pass url + h2_fields to send the field-native request."
          elsif shaping.empty?
            "Pass whichever one you meant."
          elsif sources == %w[flow_id]
            "To send the stored request with changes, keep flow_id and pass only #{SEND_FLOW_EDIT_ARGS.join("/")} " \
            "(path, not url: a flow goes to its own origin). To send a different request, drop flow_id and " \
            "describe it with url/method/headers/body or raw; get_flow returns the stored bytes to start from " \
            "(include_sensitive:true, and follow `request_read_more` if it is capped)."
          else
            "Either drop #{shaping.join(", ")} to send #{sources.first} as stored, or drop " \
            "#{sources.join(" and ")} and describe the request yourself with url/method/headers/body. " \
            "#{sources.includes?("flow_id") ? "get_flow" : "get_repeater_context"} returns the stored " \
            "bytes to start from — pass include_sensitive:true and follow `request_read_more` if it " \
            "is capped, or you will rebuild a redacted or truncated copy of them."
          end
        "this call names #{named}. NOTHING was sent. #{remedy}"
      end

      # The way out, in the vocabulary an agent has. NOT `fuzz_start{repeater_id}`: that seed
      # escapes a stored `§` to the `§§` literal on purpose, so it would sweep auto-marked
      # positions and silently un-mark the operator's — see `Repeater::DraftMarkers.refusal`.
      MARKER_REMEDY = "Remove them with update_repeater, pass the marked request to " \
                      "fuzz_start as `template` (the one seed that reads §…§ as positions), or " \
                      "pass verbatim:true to say the stored bytes ARE the message and send " \
                      "them as they are."

      # The refusal for a DRAFT repeater whose stored request holds `§…§` markers, or nil to
      # proceed. Everything it knows lives in `Repeater::DraftMarkers` — the Repeater tab
      # renders those markers before sending and this tool cannot, so the two surfaces put
      # different bodies on the wire under different Content-Lengths, and this one reported
      # `isError:false` with a status for the request nobody wrote (#1068).
      #
      # Silent on a WebSocket handshake, deliberately: `send_plan_options` refuses it by name
      # ("use send_websocket"), which is the more specific answer, and a framed WS send takes
      # markers as a documented sweep input — a different contract (#1068 scopes it out).
      # Silent, too, on a session gori cannot find: `no repeater with id N` is that call's
      # answer and this gate must not pre-empt it with a sentence about markers.
      private def send_draft_marker_refusal(h) : Result?
        return nil unless present?(h, "repeater_id")
        id = int(h, "repeater_id")
        return nil unless id
        rec = store.get_repeater(id)
        return nil unless rec
        return nil if Repeater::WsEngine.replayable?(String.new(rec.request))
        # `verbatim` WAIVES it — the same waiver `gori run repeater send --verbatim` makes, and
        # for the reason that comment gives: the one population this gate can be wrong about is
        # a session whose `§` really is data with no capture behind it, and "these stored bytes
        # ARE the message" is exactly what this argument already says. Named in the refusal, so
        # the divergence is never silent.
        return nil if RequestBuilder.verbatim?(h)
        return nil unless Repeater::DraftMarkers.live?(store, rec)
        err("#{Repeater::DraftMarkers.refusal(id, MARKER_REMEDY)} NOTHING was sent.",
          "INVALID_ARGUMENT", field: "repeater_id")
      end

      # The bytes that actually reach the origin, as head text.
      #
      # On h1 they ARE `built.bytes` — `Engine` writes them byte-exact (P7). On h2 the bytes
      # are only the SOURCE: `H2Engine` resolves `:path` from the request line, folds `Host:`
      # into `:authority` and (unless `verbatim`) lowercases field names. Deriving the report
      # and the History row from the source therefore described a request gori never sent —
      # MCP answered `target: "/mcp-noversion"` with `Transfer-Encoding` in the recorded head
      # while `GET /` went out, and `run show <id> --format raw` printed those bytes back. An
      # agent-driven scan reads exactly this.
      #
      # Falls back to the source when the encoding raises: `plan.send` hits the same refusal
      # and reports it as the error, and a report is not the place to raise a second time.
      #
      # `h1_wire` is `Plan#wire_bytes` — the byte path's request AFTER the send seam's binding
      # pass and session-slot overlay, which is what `plan.send_wire` will write. Reading
      # `built.bytes` here instead described the pre-seam draft.
      private def wire_request(plan : Repeater::Plan, built : RequestBuilder::Built,
                               h1_wire : Bytes) : Bytes
        # Field-native: `built.bytes` is already the faithful field dump — the fields go on the
        # wire verbatim, so there is no h1-text to re-encode and nothing to project away.
        return built.bytes if plan.h2_fields
        plan.recorded_request(h1_wire)
      end

      # The request actually put on the wire, parsed back from the encoded bytes, so
      # a caller can confirm scheme/host/port/method/target/version independently
      # of which inputs it supplied (flow_id vs url/raw).
      private def emit_effective_request(j : JSON::Builder, built : RequestBuilder::Built,
                                         wire : Bytes, http_version : String?,
                                         h2_fields : Array({String, String})? = nil) : Nil
        # Field-native: the wire is a pseudo-explicit dump whose first line is `:method: …`,
        # not a request line — derive method/target from the FIELDS a receiver routes on (the
        # first `:method`/`:path`), so `effective_request` describes the shape actually sent
        # rather than mis-reading the dump's leading pseudo line.
        # `split` (no arg) collapses whitespace runs so a malformed request line with a
        # doubled space still reports the real method/target/version (see Outbound.request_target).
        parts = (String.new(wire).each_line.first? || "").split
        if fields = h2_fields
          method = Proxy::H2::HeadCodec.pseudo(fields, ":method") || ""
          target = Proxy::H2::HeadCodec.pseudo(fields, ":path") || "/"
        else
          method = parts[0]? || ""
          target = parts[1]? || "/"
        end
        j.field "effective_request" do
          j.object do
            j.field "scheme", built.scheme
            j.field "host", Serialize.text(built.host)
            j.field "port", built.port
            # A `raw` send is byte-exact by contract (P7), so the request line here can hold
            # any octet the caller typed — scrub the ECHO without touching the wire bytes.
            j.field "method", Serialize.text(method)
            j.field "target", Serialize.text(target)
            # NULL, not a substituted "HTTP/1.1", when the request line carried no version.
            # This field's contract is "what actually went out": a `verbatim` send of
            # `GET /old09\r\n\r\n` is the HTTP/0.9 handling probe, and answering it with a
            # version that was never on the wire tells the agent its own test did not happen.
            j.field "http_version", http_version || parts[2]?.try { |v| Serialize.text(v) }
          end
        end
      end

      # The FAITHFUL field list a field-native send put on the wire, in order, pseudo-headers
      # and duplicates included — the report `H2Engine.field_dump` used to carry by being the
      # stored head. It moved here because History and the Repeater have to hold a REPLAYABLE
      # projection (see `Repeater::SendPersistence.replayable_request`), and that projection
      # cannot show a duplicate `:method` or a `:scheme` disagreeing with the connection.
      # `history_head_projected`
      # says so out loud, so an agent reading the recorded flow back never mistakes the
      # projection for the wire.
      private def emit_sent_h2_fields(j : JSON::Builder, h2_fields : Array({String, String})?) : Nil
        return unless fields = h2_fields
        j.field "sent_h2_fields" do
          j.array do
            fields.each do |(n, v)|
              j.array { j.string Serialize.text(n); j.string Serialize.text(v) }
            end
          end
        end
        j.field "history_head_projected", true
        j.field "history_head_note",
          "the recorded flow / saved repeater holds the HTTP/1.1 projection of these fields " \
          "(so it can be replayed); `sent_h2_fields` above is what went on the wire"
      end

      # Resolve + validate the optional issue_id for a save-linked send. Returns
      # the id (or nil when absent), or an error Result the caller returns as-is.
      # `follow_redirects`: how many 3xx hops to follow (0 = off), capped at
      # `Repeater::Redirect::MAX_LIMIT`, or the refusal. HTTP only, so it is refused beside the
      # arguments it cannot apply to rather than ignored — a field-native or gRPC send, and an
      # event-stream bound. Read before anything is sent.
      private def send_follow_redirects(h) : Int32 | Result
        n = bounded_int_arg(h, "follow_redirects", 0_i64, min: 0_i64, max: Repeater::Redirect::MAX_LIMIT.to_i64).to_i
        return 0 if n == 0
        clash = {"h2_fields", "grpc_fields", "sse_max_events", "sse_max_ms"}.find { |k| present?(h, k) }
        if clash
          return err("'follow_redirects' follows HTTP redirects and does not combine with '#{clash}'",
            "INVALID_ARGUMENT", field: "follow_redirects")
        end
        n
      end

      # The chain off `result` (`Repeater::Redirect.follow`). A hop to an origin the caller did
      # not name is judged by the strict agent gate WITHOUT `allow_unscoped`: the waiver was
      # given for the target in the call, never for one the response chose. Each hop is recorded
      # to History BEFORE it goes out when the send itself is — the audit promise `record_history`
      # makes for the first request holds for every hop, so a row that cannot be written stops
      # the chain there.
      private def follow_send_redirects(plan : Repeater::Plan, wire : Bytes, result : Repeater::Result,
                                        limit : Int32, record_history : Bool) : Repeater::Redirect::Chain
        strict = -> { outbound(false).tap(&.waiver=(nil)) }
        before = record_history ? ->(hop_plan : Repeater::Plan, hop_wire : Bytes) do
          built = RequestBuilder::Built.new(hop_plan.bytes, hop_plan.scheme, hop_plan.host, hop_plan.port)
          id = record_outbound_request(built, wire_request(hop_plan, built, hop_wire), hop_plan.http_version)
          id > 0 ? id : "could not record the hop in History (the project's writer is busy), so it was not sent"
        end : nil
        # `record_outbound_response`, not the bare write: it reads the row back (so `more` is never
        # pointed at a row still `Pending`) and rescues a store failure, which must not escape
        # the chain after its requests went out.
        Repeater::Redirect.follow(plan, wire, result, limit, strict, cancel_signal, before) do |_, _, _, hop_result, id|
          id.try { |fid| {fid, record_outbound_response(fid, hop_result)} }
        end
      end

      private def send_issue_id(h, save : Bool) : Int64? | Result
        issue_id = int(h, "issue_id")
        return err(id_error(h, "issue_id"), "INVALID_ARGUMENT", field: "issue_id") if issue_id.nil? && present?(h, "issue_id")
        if issue_id
          return err("issue_id requires save_as_repeater=true", "INVALID_ARGUMENT", field: "issue_id") unless save
          return not_found("no issue with id #{issue_id}") unless store.get_issue(issue_id)
        end
        issue_id
      end

      # BOTH gate layers for a one-shot send, resolved before any outbound byte or History
      # write — a refused send records nothing. Returns the gated dialer plus the verdict to
      # report, or the refusal Result.
      #
      # Layer 1 (`Outbound#check`) is the scope allowlist, waivable with allow_unscoped. The
      # scope URL is anchored on the DIAL target (built.host — what the engine connects to),
      # see request_scope_url: deliberately spoofing the request-line/Host to a DIFFERENT
      # host (Host-header attacks, cache poisoning, SSRF via absolute-form) is a legitimate
      # test and is NOT blocked — the bytes still go out verbatim; we just scope on the host
      # we dial, so a send can't reach an out-of-scope host while the gate matched the
      # (spoofed) request-line host instead.
      #
      # Layer 2 (`Repeater::Sender#refusal`) is Sandbox mode, a hard containment gate that
      # allow_unscoped does NOT lift — the TUI and `gori run repeater` have always enforced
      # it that way, and MCP used to let allow_unscoped:true walk straight past it. It used to
      # carry the unbound-binding rule too; that rule is gone (see `Env.unbound`), so every
      # refusal reaching here is a Sandbox one again.
      #
      # Layer 1 is asked of EVERY request in the plan, like Layer 2 (`Plan#refusal`): a race or
      # timing group shares one origin but not one path, so gating on the first member alone
      # let an out-of-scope path ride behind an in-scope one. One blocked member refuses the
      # group; the first member's verdict is the one reported. Each member is judged as the
      # binding pass will send it (`Plan#scope_requests`), and the refusal names it by number
      # only: the expanded target may carry a live bound value.
      # `members` is a race/timing group's repeater ids, so a refusal names the session to fix.
      private def send_gate(ob : Outbound, plan : Repeater::Plan, members : Array(Int64)? = nil) : ScopeCheck | Result
        requests = plan.scope_requests
        first = requests.first? || plan.bytes
        sc = ob.check(request_scope_url(plan, first), plan.host, request_exclude_url(plan, first), plan.port)
        return scope_blocked(sc, members.try { |m| "repeater ##{m[0]}" }, passes_exclude: ob.send_passes_exclude?) if sc.blocked?
        requests.each_with_index do |req, i|
          next if i == 0
          member = ob.check(request_scope_url(plan, req), plan.host, request_exclude_url(plan, req), plan.port)
          what = members.try(&.[i]?).try { |id| "repeater ##{id}" } || "member #{i + 1}"
          return scope_blocked(member, what, passes_exclude: ob.send_passes_exclude?) if member.blocked?
        end
        if reason = plan.refusal
          return sandbox_blocked(reason, plan.host, "url")
        end
        sc
      end

      # The TLS SNI for one send: an explicit `sni` argument OVERRIDES whatever the stored source
      # carries (`stored` is `flow.sni` / `rec.sni`, or nil on the direct-dial branch). That is
      # the rule `gori run repeater <flow-id> --sni` already applies
      # (`sni_override.presence || built.sni`).
      #
      # Until this argument existed, `send_request` was the one send surface in gori with no
      # route to an SNI at all — every sibling takes it and their schemas name it "the
      # vhost-confusion / domain-fronting test" (`create_repeater`, `update_repeater`,
      # `fuzz_start`, `mine_start`, `sequence_start`, `discover_start`, `gori run
      # repeater/fuzz/mine/sequence/discover --sni`, four TUI tabs). So replaying a flow dialled
      # with a ClientHello the CLI could change and an agent could not: same stored bytes, two
      # different handshakes depending on the surface.
      #
      # `.presence` so an empty string means "no override" rather than an empty ServerName. One
      # function rather than the expression inlined per branch, so the precedence is stated once.
      private def send_sni(h, stored : String? = nil) : String?
        str(h, "sni").presence || stored
      end

      # The PER-SEND TLS fingerprint override (#844): the argument wins, else what the stored
      # source (a repeater tab) was saved with, else none.
      #
      # `present?`, NOT `.presence ||` — and that is the whole reason this is not spelled like
      # `send_sni` above. The schema documents `""` as "drop the tab's fingerprint for this
      # send", which is how an agent takes the BASELINE half of a fingerprint A/B against a tab
      # that carries an override. `.presence` folds `""` to nil, so the fallback fired and the
      # baseline send went out as `chrome` too — two identical handshakes, a result set that
      # named `chrome` on both, and an agent concluding the origin is fingerprint-insensitive
      # from an experiment that never happened. `send_sni` keeps `.presence` because its schema
      # promises nothing of the kind (it says "omit to keep the stored one" and no more).
      #
      # An unknown name is NOT normalised away here. `Repeater::Plan.build` refuses it, so the
      # agent gets an INVALID_ARGUMENT naming the presets rather than a send that silently went
      # out with gori's bare hello under a tool result claiming Chrome's.
      private def send_tls_preset(h, stored : String? = nil) : String?
        return str(h, "tls_preset").try(&.strip.presence) if present?(h, "tls_preset")
        stored
      end

      # The project budget's refusal (#1601), on every tool that admits: BUDGET_EXHAUSTED, or a
      # retryable PROJECT_BUSY when the database would not lease a slot.
      private def budget_refused(reason : String) : Result
        code = Repeater::SendError.code(Repeater::SendError.kind(reason))
        err(reason, code, retryable: Repeater::SendError.retryable?(code, false))
      end

      # The classifier moved to `Repeater::SendError` when `gori run send --format json` grew the
      # same three fields (#1384); these names stay so MCP's own call sites and the specs that
      # pin the contract keep reading as they did.
      EXCHANGE_BUDGET_PHRASE = Repeater::SendError::EXCHANGE_BUDGET_PHRASE

      private def network_error_kind(message : String?) : String?
        Repeater::SendError.kind(message)
      end

      def self.network_error_kind(message : String?) : String?
        Repeater::SendError.kind(message)
      end

      # The structured-error pair for a failed send.
      #
      # "protocol" is gori refusing a message it can prove is malformed: NOT retryable and not
      # a network fault — retrying reproduces it exactly, and the refusal itself is the
      # finding. "truncated_request" is the origin answering early (RFC 9113 §8.1): also not
      # retryable, but for the opposite reason — the answer is real and complete, it is the
      # REQUEST that is partial, and re-sending would put the whole body back on the wire.
      # Everything else keeps the transient NETWORK_ERROR contract callers already apply
      # policy against. `retryable` is the field to branch on; the code names the cause.
      #
      # `delivered` is the SECOND term, and it is the one the error CODE cannot carry. The
      # code is a pure function of gori's own sentence, and two failures with the same
      # sentence shape — "the origin said nothing" vs "the origin answered an interim 1xx
      # and THEN said nothing" — differ in the only fact a retry policy needs. gori writes a
      # request in full before it reads, so ANY response byte (even a 100/103) proves the
      # origin has the whole request and has had its chance to act on it. Both engines
      # compute exactly that (`H2Engine.exchange`'s `delivered: reply.status != 0`,
      # `Engine.exchange`'s rescue `delivered: !head.nil?`) and it reached NO surface, so MCP
      # answered `retryable: true` for the very failures round 4 documented as "the origin
      # already has the whole request … re-sending would double a side effect". Emitted
      # alongside `retryable` so an agent sees WHY it may not retry, not only that it may not.
      private def emit_send_error_code(j : JSON::Builder, kind : String?, delivered : Bool) : Nil
        code = Tools.send_error_code(kind)
        j.field "error_code", code
        j.field "retryable", Tools.send_retryable?(code, delivered)
        j.field "delivered", delivered
      end

      def self.send_error_code(kind : String?) : String
        Repeater::SendError.code(kind)
      end

      def self.send_retryable?(code : String, delivered : Bool) : Bool
        Repeater::SendError.retryable?(code, delivered)
      end

      # The auto-Content-Length flag to persist on a save_as_repeater row. Hard-coded true
      # re-framed every later replay of a CL-desync evidence capture. Prefer the source
      # session's setting when replaying a repeater; otherwise default OFF (byte-exact),
      # overridable by an explicit auto_content_length arg.
      private def send_persist_auto_cl(h) : Bool
        if present?(h, "auto_content_length")
          return bool_arg(h, "auto_content_length", false)
        end
        if present?(h, "repeater_id") && (id = int(h, "repeater_id")) && (rec = store.get_repeater(id))
          # …unless THIS send was verbatim, which sent with the resync off (`send_plan_options`).
          # A saved row is meant to reproduce the request whose response is stored beside it, so
          # inheriting the source tab's `auto_cl: true` here would hand the operator a tab that
          # re-frames a deliberately-wrong `Content-Length: 3` to the body's real length the
          # first time the TUI or `gori run repeater send` replays it — a different request than
          # the one on record.
          return rec.auto_content_length? && !RequestBuilder.verbatim?(h)
        end
        false
      end

      # What made this send's bytes differ from the saved row, or nil (the CLI's `per_send_edits`).
      private def per_send_edit(h, applied_rules : Bool) : String?
        return "Match & Replace rewrote this send" if applied_rules
        return "change_method/body_as rewrote this send" if bool_arg(h, "change_method", false) || present?(h, "body_as")
        "grpc_fields edited this send" unless str_list(h, "grpc_fields").empty?
      end

      # A `repeater_id` send's answer, written back onto the session it ran — what the TUI's
      # send and `gori run repeater send` both do, and what the tab's response pane and the next
      # `repeater send --diff` read as "the last response". Without it an MCP send left the
      # session showing whatever answered before, beside a History flow that said otherwise.
      #
      # The CLI's rules, for its reasons: only on `ok?` (a failed resend must not wipe a good
      # stored response), digested over the ROW's request as read before the send (the drift
      # check compares the row, not the wire, so `$NAME` expansion and the slot overlay do not
      # count), and not when this send's bytes differ from the row's by more than that —
      # `per_send_edit` names what changed them (`apply_rules`, `grpc_fields`).
      private def write_back_repeater_response(h, result : Repeater::Result, per_send_edit : String?,
                                               digest : String?) : Nil
        return unless result.ok? && per_send_edit.nil? && digest
        return unless id = int(h, "repeater_id")
        return if store.update_repeater_response(id, result.head, result.body, result.error,
                    result.duration_us, request_sha256: digest, incomplete: result.incomplete?)
        Log.warn { "send_request: repeater #{id}'s response was not written back (store busy or unwritable)" }
      end

      private def sent_repeater_digest(h) : String?
        return nil unless present?(h, "repeater_id")
        (id = int(h, "repeater_id")) && store.get_repeater(id).try { |rec| Evidence.request_digest(rec.request) }
      end

      # For a request whose wire was assembled and then not sent: hands the budget slot back, and
      # drops the overlay's unbound names, which the next send would report as its own.
      private def discard_wire(ob : Outbound) : Nil
        ob.refund(1)
        Env.take_unbound_overlay
      end

      # Whether the session `persist_send_repeater` would store from `request` runs a command.
      private def saved_chain(plan : Repeater::Plan, request : Bytes) : String?
        stored = Repeater::SendPersistence.replayable_request(plan.h2_fields, plan.scheme, plan.host,
          plan.port, request, http3: plan.http3?)
        marker_commands(String.new(stored))
      end

      private def persist_send_repeater(h, save : Bool, built : RequestBuilder::Built,
                                        request : Bytes, http2 : Bool, result : Repeater::Result,
                                        issue_id : Int64?, recorded_flow_id : Int64?,
                                        h2_fields : Array({String, String})? = nil,
                                        *, sni : String? = nil, auto_cl : Bool = false,
                                        tls_preset : String? = nil, http3 : Bool = false) : {Int64?, Bool}
        return {nil, false} unless save
        flow_id = kept_source_flow(h) || recorded_flow_id
        # These projections are shared with the CLI save path so both create a replayable row
        # and keep the original dial target and request bytes intact.
        # Prefer the Plan's expanded SNI (what this send actually used); the fallback retains
        # an explicit argument. Calling bare `send_sni(h)` as the only source dropped a
        # stored SNI because it passed no stored value.
        persisted = Repeater::SendPersistence.persist(store, built.scheme, built.host, built.port,
          request, http2, auto_cl, flow_id || unrecorded_capture_ref(h, request), result, h2_fields,
          sni: sni.presence.try { |s| Repeater::FlowRequest.escape_sni(s) } || send_sni(h), tls_preset: tls_preset, http3: http3)
        repeater_id = persisted.id
        return {nil, false} unless repeater_id

        if (name = str(h, "name")) && !name.empty?
          # `set_repeater_name` answers whether it committed, and the answer is deliberately
          # not propagated HERE (unlike create_repeater/update_repeater, which echo the name):
          # this reply carries `saved_repeater_id` and no name field, so a rolled-back label
          # leaves the row saved and unlabelled rather than a claim the caller can act on.
          store.set_repeater_name(repeater_id, Env.mask_secrets(name))
        end

        if result.response
          probe_scan_saved_repeater(repeater_id, persisted.masked_target, persisted.masked_request, http2, flow_id,
            result.head, result.body, result.duration_us, http3)
        end
        {repeater_id, persisted.response_saved?}
      end

      # The flow a saved send came from, while it still holds the bytes sent; otherwise the tab
      # links to the newly recorded History evidence. An EDITED or converted flow does not
      # (`DraftMarkers.evidence?`): a conversion decodes a `$NAME` the source spelled `%24NAME`.
      private def kept_source_flow(h) : Int64?
        return nil if !flow_edits(h).empty? || describes?(h, "body_as") || bool_arg(h, "change_method", false)
        int(h, "flow_id")
      end

      # What the row says about its bytes with neither flow to name (`Store.captured_ref`). After a
      # conversion every name in it counts as the capture's, since a decoded one looks typed.
      private def unrecorded_capture_ref(h, request : Bytes) : Int64?
        source = int(h, "flow_id") || return nil
        text = String.new(request)
        return Store.captured_ref(text, text) if describes?(h, "body_as")
        flow = store.get_flow(source)
        Store.captured_ref(flow.try { |f| "#{String.new(f.request_head)}#{f.request_body.try { |b| String.new(b) }}" }, text)
      end

      # `wire` — not `built.bytes` — is the evidence: History is what `run show --format raw`
      # and `get_flow` replay from, and on h2 the source text is not what went out. See
      # `wire_request`.
      #
      # Returns the new flow id, or 0 when the row did not commit (see the tail).
      # The saved repeater a send was seeded FROM, as the recorded flow's `source_ref` — so a
      # History row can be traced back to the session an agent executed. `build_send_plan` has
      # already validated the argument by the time this runs, so reading it here cannot refuse
      # anything that has not refused already.
      private def send_seed_ref(h) : String?
        return nil unless present?(h, "repeater_id")
        int(h, "repeater_id").try(&.to_s)
      end

      # `http_version` is the plan's (`Plan#http_version`): "HTTP/3" / "HTTP/2" for a
      # field-framed send, nil for HTTP/1.x, whose row takes the version off its request line.
      private def record_outbound_request(built : RequestBuilder::Built, wire : Bytes, http_version : String?,
                                          h2_fields : Array({String, String})? = nil,
                                          source_ref : String? = nil,
                                          rewrite : Store::Rewrite? = nil) : Int64
        # `http3:` so the row's head line says `HTTP/3` like its version column
        # (`Repeater::HistoryRecord` files a field-native h3 send the same way).
        head, body = Env.split_head_body(Repeater::SendPersistence.replayable_request(
          h2_fields, built.scheme, built.host, built.port, wire, http3: http_version == "HTTP/3"))
        # Field-native: `head` is the h1 PROJECTION, not the pseudo-explicit dump, so the
        # method/target COLUMNS (list_history / QL / sitemap read them) come off the FIELDS a
        # receiver routes on and agree with the head text. See
        # `Repeater::SendPersistence.replayable_request`.
        if fields = h2_fields
          method = Proxy::H2::HeadCodec.pseudo(fields, ":method") || ""
          target = Proxy::H2::HeadCodec.pseudo(fields, ":path") || "/"
          version = http_version || "HTTP/2"
        else
          # Not `parse_request_head`: these bytes are the caller's, and under `verbatim` a bare-LF
          # terminator is the payload. See `Http1.authored_start_line` for why the shared parser
          # must stay strict, and `FlowMapper.authored_request` for an unframable line (#1423).
          method, target, version = FlowMapper.authored_request(head, http2: !http_version.nil?)
        end
        captured = Store::CapturedRequest.new(
          created_at: Time.utc.to_unix_ms * 1000_i64,
          scheme: built.scheme,
          host: built.host,
          port: built.port,
          method: method,
          target: target,
          http_version: http_version || version,
          head: head,
          body: body,
          body_size: body.try(&.size.to_i64),
          # `repeater` and not a source of its own: an agent driving `send_request` is doing
          # exactly what the Repeater tab does — one hand-shaped request at a time. The SURFACE
          # is what separates "an agent sent this" from "the operator did", which is the
          # distinction worth keeping, and it has its own column.
          source: Gori::FlowSource::Kind::Repeater,
          source_surface: Gori::FlowSource::Surface::Mcp,
          source_ref: source_ref,
        )
        captured.rewrite = rewrite
        # 0 (or less) means the row did NOT commit — the caller turns that into PROJECT_BUSY and
        # refuses the send. Answered rather than raised: `send_request`'s `Gori::Error` rescue is
        # for genuine argument mistakes, and a held writer is not one of those.
        store.insert_flow(captured)
      end

      # Finalize the History flow a send recorded, and answer whether the response LANDED on it.
      # `Store#update_response` returns nothing and degrades quietly on a closed or failed
      # writer, so the row is read back: a flow still `Pending` holds no response, and the
      # default body cap must not point an agent at it (`send_body_more`).
      private def record_outbound_response(flow_id : Int64, result : Repeater::Result) : Bool
        write_outbound_response(flow_id, result)
        store.flow_row(flow_id).try { |row| !row.state.pending? } || false
      rescue ex
        Log.error(exception: ex) { "send_request: failed to read back History flow #{flow_id}" }
        false
      end

      private def write_outbound_response(flow_id : Int64, result : Repeater::Result) : Nil
        # A client cancel aborts the exchange from OUR side; the transport then reports a closed
        # stream, which on the History row read as the origin hanging up.
        failure = cancelled? && result.error ? "cancelled after the request was sent (MCP client cancel or server shutdown)" : result.error
        if response = result.response
          error = failure
          # A bound gori chose to stop at is not a failed response (#1631).
          error ||= "upstream response body was incomplete" if result.incomplete? && !result.bounded
          state = error ? Store::FlowState::Error : Store::FlowState::Complete
          captured = FlowMapper.response(response,
            flow_id: flow_id,
            body: result.body,
            # A stream gori stopped at its own bound is Complete and still only a prefix, as
            # `Repeater::HistoryRecord` files it.
            body_truncated: result.incomplete?,
            duration_us: result.duration_us,
            state: state,
            error: error,
            body_size: result.body.try(&.size.to_i64))
          captured.event_times = result.packed_event_times
          store.update_response(captured)
        else
          # `head`: the bytes of a head gori could not frame are the finding (see
          # `Repeater::HistoryRecord#record`).
          store.update_response(FlowMapper.error_response(flow_id,
            failure || "request failed before a response was received", result.duration_us,
            head: result.head))
        end
      rescue ex
        # The request already left the host. Keep its result usable, but surface
        # a failed evidence update on STDERR (never the JSON-RPC channel).
        Log.error(exception: ex) { "send_request: failed to finalize History flow #{flow_id}" }
      end

      # OPT-IN Match&Replace parity (`Repeater::RequestRules`, shared with `gori run send
      # --apply-rules`). Returns the (possibly rewritten) plan and whether a rule changed it.
      private def maybe_apply_request_rules(h, plan : Repeater::Plan) : {Repeater::Plan, Bool}
        return {plan, false} unless bool_arg(h, "apply_rules", false)
        Repeater::RequestRules.apply(plan, Gori::Rules.load(store))
      end

      # The agent-action feed line for one send: the origin dialled and what came back. The
      # origin and not the request line — the method and target are operator bytes that may
      # carry anything (a query-string token, a crafted method), and the recorded flow the
      # event links to already holds them verbatim.
      private def send_event_note(built : RequestBuilder::Built, result : Repeater::Result) : String
        origin = "#{built.scheme}://#{Gori::Url.authority(built.scheme, built.host, built.port)}"
        outcome = result.response.try(&.status.to_s) || (result.error ? "error" : "no response")
        "#{origin} → #{outcome}"
      end

      # What the project's rules did around this send: the rewrite rules `apply_rules` could not
      # apply, the extract rules that bound or missed on the answer, and the `$BIND` references
      # that went out as text. Each has an event row or none at all, and nothing in the response
      # points there, so a 401 for a missing session read like the target's own.
      private def emit_rule_report(j : JSON::Builder, plan : Repeater::Plan) : Nil
        unless plan.skipped_rules.empty?
          j.field "skipped_rules" do
            j.array do
              plan.skipped_rules.each do |s|
                j.object do
                  j.field "rule_id", s.rule_id
                  j.field "rule", Serialize.text(s.rule)
                  j.field "reason", Serialize.text(s.reason)
                end
              end
            end
          end
        end
        unless plan.extracted.empty?
          held = Env.binding_values
          j.field "extracted" do
            j.array do
              plan.extracted.each do |name, why|
                j.object do
                  j.field "name", name
                  # Whether the next send has a value, which a miss does not take away.
                  kept = !why.nil? && held.has_key?(name)
                  j.field "bound", why.nil? || kept
                  j.field "reason", "#{Serialize.text(why)}#{"; the earlier value is kept" if kept}" if why
                end
              end
            end
          end
        end
        emit_sent_as_text(j, plan.unresolved_bind)
      end

      # The `$BIND` references a send or a whole run carried as text, absent when there were none.
      private def emit_sent_as_text(j : JSON::Builder, names : Array(String)) : Nil
        j.field "sent_as_text", names unless names.empty?
      end

      private def send_result_json(result : Repeater::Result, recorded_flow_id : Int64?,
                                   repeater_id : Int64?, include_sensitive_headers : Bool,
                                   sc : ScopeCheck, built : RequestBuilder::Built, wire : Bytes,
                                   http_version : String?, body_cap : Int32, body_omit : Bool,
                                   applied_rules : Bool? = nil,
                                   h2_fields : Array({String, String})? = nil,
                                   request_line_rewritten : Bool = false,
                                   websocket_handshake : Bool = false,
                                   unbound_overlay : String? = nil,
                                   head_unterminated : Bool = false,
                                   tls_preset : String? = nil, body_more : String? = nil,
                                   via : String? = nil, kept_repeater : {Int64, String}? = nil,
                                   freeze_ref : String? = nil,
                                   redirects : Repeater::Redirect::Chain? = nil,
                                   transformed : Array(String)? = nil,
                                   rule_report : Repeater::Plan? = nil) : String
        JSON.build do |j|
          j.object do
            emit_scope(j, sc, slot: h2_fields.nil?)
            # `change_method` / `body_as` only: what was rewritten before the send, so the caller
            # knows `effective_request` is not the request it named. `gori run send`'s key.
            CLI::Run.emit_transformed_json(j, transformed)
            # `follow_redirects` only — the CLI's `-L --json` shape (`CLI::Run.emit_redirects_json`).
            # The response fields below are the last real response's; `effective_request` and
            # `recorded_flow_id` stay the request the caller named.
            CLI::Run.emit_redirects_json(j, redirects) if redirects
            # The egress this send took — upstream proxy, environment proxy or direct, and the
            # setting that chose it (`Proxy::Upstream.via`, `gori run send`'s `via:`, #1625).
            j.field "via", via if via
            emit_effective_request(j, built, wire, http_version, h2_fields)
            emit_sent_h2_fields(j, h2_fields)
            # Only when it FIRED: gori changed the operator's stored bytes, so the surface
            # that reports the send has to say so (`effective_request.target` then shows the
            # origin-form line that actually went out). Absent means nothing was rewritten.
            j.field "request_line_rewritten", true if request_line_rewritten
            # Beside `effective_request`, which is where the bytes are: an agent that reads
            # only the response cannot tell a `400` about its own request from a `400` about
            # a head that never terminated, and until #1075 nothing but the origin ever
            # mentioned it. gori still SENT it — see `CLI::Run.unterminated_head_note`.
            emit_head_unterminated(j, head_unterminated)
            emit_placeholder_warning(j, wire)
            # `false` only when `apply_rules` was asked for: the rules ran and changed nothing.
            j.field "match_replace_applied", applied_rules unless applied_rules.nil?
            rule_report.try { |p| emit_rule_report(j, p) }
            # `write_back_repeater_response` keeps the tab's old answer when this send's bytes
            # differ from its row, and said nothing — so the next `freeze_evidence` on the tab
            # froze a response this send never got, under a request it never sent.
            if kept = kept_repeater
              id, why = kept
              j.field "repeater_response_written", false
              j.field "repeater_response_note",
                "#{why}, so repeater ##{id} keeps its PREVIOUS response; " \
                "freeze_evidence on the repeater freezes that older exchange, not this one — " +
                (freeze_ref ? "freeze #{freeze_ref} instead" : "re-send with record_history or save_as_repeater to freeze this one")
            end
            # Beside `effective_request`, which is where the literal `$NAME` is visible in the
            # bytes — an agent that reads the response alone cannot tell this send from one
            # that carried the session. Absent when every reference resolved.
            j.field "unbound_overlay_warning", unbound_overlay if unbound_overlay
            # WHICH HANDSHAKE produced this response — absent when no override was in play, so
            # a run of two sends that differ only here is legible from the results alone. It
            # names the preset gori APPLIED, not a JA3 it can prove: see the argument's own
            # schema text, and #822 on why these are approximations.
            j.field "tls_preset", tls_preset if tls_preset
            # `send_request` has always sent an RFC 6455 upgrade as an ordinary HTTP request —
            # it dials `Engine`/`H2Engine` and reads the 101 as a response, where the TUI and
            # `gori run repeater send` would perform the framed exchange. That is a useful
            # thing to be able to do (it is what the TUI's `^V` now exposes), but it was
            # unnamed: a caller expecting frames got a bodyless 101 and nothing said why.
            if websocket_handshake
              j.field "websocket_handshake", true
              j.field "websocket_note",
                "this request is a WebSocket upgrade; send_request performed the HTTP round-trip only " \
                "(the response is the handshake). Use send_websocket with a repeater_id for the framed exchange."
            end
            j.field "recorded_flow_id", recorded_flow_id
            if repeater_id && repeater_id > 0
              j.field "saved_repeater_id", repeater_id
              # Where the new tab landed in the strip, so `save_as_repeater` does not have to
              # be followed by a listing to find out what the operator will call it.
              repeater_tui_index(repeater_id).try { |n| j.field "saved_repeater_tui_index", n }
            end
            unless result.ok?
              kind = network_error_kind(result.error)
              # `Serialize.text`: a send failure quotes bytes the ORIGIN chose (a malformed
              # status line, a header the codec refused), so it is captured data — which is why
              # `Serialize.fuzz_result` and `Serialize.flow_detail` both already wrap their own
              # `error`. Raw here would put invalid UTF-8 on a stdio JSON-RPC line.
              j.field "error", Serialize.text(result.error)
              j.field "error_kind", kind
              # Structured-error contract inside the payload (the payload IS the
              # structuredContent) so a caller can apply policy without string-matching the
              # message — including "do not retry this, report it" (see emit_send_error_code).
              emit_send_error_code(j, kind, result.delivered?)
            end
            redacted = false
            if response = result.response
              j.field "status", response.status
              # The status line and every header come straight off the REMOTE socket —
              # the least trustworthy source on this surface for JSON-RPC UTF-8 validity.
              j.field "reason", Serialize.text(response.reason)
              j.field "http_version", Serialize.text(response.version)
              j.field "headers" do
                j.array do
                  response.headers.each do |header|
                    sensitive = Redact.sensitive_header?(header.name) && !include_sensitive_headers
                    redacted ||= sensitive
                    j.object do
                      j.field "name", Serialize.text(header.name)
                      if sensitive
                        j.field "value", Redact.redacted_value(header.name, header.value)
                      else
                        # The BODY already had a base64 fallback for bytes JSON cannot carry;
                        # a header value did not, so an 8-bit byte here came back as `�` and
                        # was unrecoverable through MCP entirely — two different invalid bytes
                        # rendered identically. Header values are remote bytes too.
                        Serialize.emit_lossy_text(j, "value", header.value)
                      end
                    end
                  end
                end
              end
            end
            j.field "duration_us", result.duration_us
            # `incomplete: true` alone said only THAT the body was short, never why, so an
            # agent could not tell gori's own capture ceiling from an origin that closed
            # from a read deadline that expired — three different next moves. The CLI has
            # named them since round 3; this is the same classifier, not a second one — and,
            # with `bounded` (#1631), the same emitter.
            CLI::Run.emit_incomplete_json(j, result)
            trailers_redacted = Serialize.emit_body(j, "body", "target", result.head, result.body, false,
              body_cap, body_omit, include_sensitive: include_sensitive_headers, more: body_more)
            Serialize.emit_sensitive_headers(j, redacted || trailers_redacted)
          end
        end
      end

      # The chunk source for a send's response under the default cap: the History flow it
      # recorded, else the repeater it saved. nil when neither landed — then there is nothing to
      # point at, and `body_auto` only ever chose the small cap when one was going to.
      private def send_body_more(recorded_flow_id : Int64?, repeater_id : Int64?) : String?
        return body_more_hint("flow_id: #{recorded_flow_id}") if recorded_flow_id
        return body_more_hint("repeater_id: #{repeater_id}") if repeater_id && repeater_id > 0
        nil
      end

      # Execute a stored WebSocket repeater from MCP. Unlike send_request, this runs
      # `WsEngine`'s framed message exchange and therefore returns the inbound transcript
      # instead of stopping at the handshake's own response — the 101 of an RFC 6455 upgrade,
      # or the 2xx of an RFC 8441 extended CONNECT (#733).
      @[Tool("send_websocket", gated: true, agent_action: true, env_refresh: true, permission: "send", feature: "repeater")]
      private def send_websocket(h) : Result
        return err("request cancelled", "CANCELLED") if cancelled?
        found = ws_repeater(h)
        return found if found.is_a?(Result)
        repeater_id, repeater = found

        issue_id = int(h, "issue_id")
        return Result.new(id_error(h, "issue_id"), is_error: true) if issue_id.nil? && present?(h, "issue_id")
        # Validate the issue now, but DON'T create the link yet — it must not persist
        # if the scope gate below refuses the send. The link is created after the gate.
        return not_found("no issue with id #{issue_id}") if issue_id && !store.get_issue(issue_id)

        idle_ms = int(h, "idle_ms")
        return Result.new(id_error(h, "idle_ms"), is_error: true) if idle_ms.nil? && present?(h, "idle_ms")
        idle = (idle_ms || 3000_i64).clamp(100_i64, 60_000_i64).milliseconds

        # ONE list, whether it came from the call or from the session, so the shape handling
        # below cannot diverge between them. `messages` now accepts every form
        # `ws_out_messages` does — a bare string is still a plain TEXT frame, and the object /
        # `WsFrameSpec` forms are what make a PING, a CLOSE with a chosen code, an unmasked
        # client frame or a lying length header expressible from MCP at all. Until now every
        # entry became `OutMsg.new(1, …)`, so this tool could send exactly one frame shape.
        source = [] of Store::WsOutMessage
        field = "repeater_id"
        notice_dropped = 0
        # `describes?`, not `present?`: a schema-filling client's `"messages":""` or `[]` is
        # absent, so the session's stored frames go out instead of none at all.
        if describes?(h, "messages")
          parsed = ws_call_messages(h)
          return parsed if parsed.is_a?(Result)
          source = parsed
          field = "messages"
        else
          # A `[gori]` advisory captured on the out direction is gori talking about the
          # socket, not a frame the client sent — and the drop is reported, not silent.
          rows, notice_dropped = CLI::Run.ws_seed_rows(store.ws_messages_for_repeater(repeater_id))
          source = rows.map { |m| Store::WsOutMessage.new(m.opcode, m.payload, m.shape) }
        end
        # PROVENANCE, keyed on the session's `captured?` exactly as `gori run repeater send`
        # keys it: stored rows of a flow-seeded session are the CLIENT's captured frames, so
        # a `$where` / `$ref` / `$filter` in one is a byte the origin saw. Expanding them
        # made a MongoDB-injection capture unreplayable from here at all — the refusal fired
        # with no `verbatim` to escape it, and setting the env vars it recommends sent
        # `{"WHEREVAL":…}`. A `messages` argument is the agent's draft and is unaffected.
        seeded = field == "repeater_id" && repeater.captured?
        verbatim = bool_arg(h, "verbatim", false)
        # No `.scrub`: `Env.expand` scans BYTES and copies every span that is not a matched
        # token through unchanged, so an invalid-UTF-8 TEXT payload — the §8.1/§5.6 validation
        # test case — reaches the wire as the operator captured it. Scrubbing rewrote it to
        # U+FFFD, changing 9 bytes into 13, and sent that with no warning.
        out_messages = ws_out_msgs(source, seeded || verbatim, seeded)
        return out_messages if out_messages.is_a?(Result)

        # The session's stored setting, overridable per call — a handshake test wants to run
        # it both ways against the same session without editing the session. Read up here with
        # the other flags so an unintelligible value refuses before the issue link is written.
        keep_key = bool_arg(h, "keep_sec_websocket_key", repeater.ws_keep_key?)
        gated = ws_gated_plan(h, repeater, verbatim)
        return gated if gated.is_a?(Result)
        plan, sc = gated
        host = plan.host
        return err("request cancelled", "CANCELLED") if cancelled?
        # Scope passed — now it's safe to persist the issue link.
        if issue_id && !link_issue_repeater(issue_id, repeater_id)
          return busy("issue link NOT written (store busy or unwritable); nothing was sent — try again")
        end
        result = plan.send_ws(out_messages, idle, keep_key, cancel_signal)
        return err("request cancelled", "CANCELLED") if cancelled?

        # ONLY when the origin ANSWERED (see `WsEngine::Result#answered?`). This surface wrote
        # unconditionally, so one `send_websocket` at a session whose target had moved (or an
        # origin that was momentarily down) replaced the stored 101 with an empty head —
        # measured: `length(response_head)` 129 → 0, and with it the TUI tab's handshake card
        # and `repeater send --diff`'s baseline. The row is not this call's report; the result
        # below is, and it carries the failure in full.
        # `repeater.request` is the handshake this send used and the bytes the row still
        # holds — `send_websocket` never writes the request side — so it is the right half of
        # the pair to digest (Schema V28).
        store.update_repeater_response(repeater_id, result.handshake_head, Bytes.empty,
          result.error, result.duration_us,
          request_sha256: Evidence.request_digest(repeater.request)) if result.answered?
        Log.info { "send_websocket #{plan.scheme}://#{host}:#{plan.port} repeater_id=#{repeater_id} -> #{result.ok? ? "ok" : result.error}" }

        payload = JSON.build do |j|
          j.object do
            emit_scope(j, sc)
            j.field "repeater_id", repeater_id
            repeater_tui_index(repeater_id).try { |n| j.field "tui_index", n }
            j.field "upgraded", result.upgraded?
            j.field "duration_us", result.duration_us
            j.field "close_code", result.close_code if result.close_code
            j.field "note", Env.mask_secrets(result.note.not_nil!) if result.note
            # A cap truncated the inbound transcript: the `messages` array below also carries a
            # synthetic NOTICE_PREFIX row, but an agent reading only the envelope needs the fact
            # too. The sentence is gori-authored (no operator bytes), but mask it anyway for the
            # same one-rule reason the payloads are masked — this surface never emits raw.
            j.field "truncated", Env.mask_secrets(result.truncated.not_nil!) if result.truncated
            # Only when it FIRED: the session's stored list held gori's own advisory rows and
            # this send is one frame per row short of the capture. See `CLI::Run.ws_seed_rows`.
            if notice_dropped > 0
              j.field "ws_notice_rows_dropped", notice_dropped
              j.field "ws_notice_note", CLI::Run.ws_notice_dropped_note(notice_dropped)
            end
            if err = result.error
              kind = network_error_kind(err)
              j.field "error", Env.mask_secrets(err)
              j.field "error_kind", kind
              # Any answer to the handshake IS delivery on this surface: the origin has the
              # request. `answered?`, not `upgraded?` — a handshake refused with 200/403/426 was
              # delivered too, and reporting it `delivered:false, retryable:true` told the agent
              # to retry a stable refusal. It is the predicate the persist above already uses.
              emit_send_error_code(j, kind, result.answered?)
            end
            unless result.handshake_head.empty?
              response = begin
                Proxy::Codec::Http1.parse_response_head(result.handshake_head)
              rescue
                nil
              end
              j.field "handshake_status", response.status if response
            end
            j.field "messages" do
              j.array do
                # The engine appends an "out" row as it writes each message, in
                # `out_messages` order, so this counter is a safe index back into what was
                # HANDED to it. It counts only "out" rows for that reason: the replay is
                # INTERLEAVED, so the server's answers sit between them, and an early stop
                # (peer CLOSE / dead socket / a cap) simply leaves the tail of `source`
                # unvisited rather than misaligning what is here.
                out_seen = 0
                result.messages.each do |message|
                  authored = if message.direction == "out"
                               src = source[out_seen]?
                               out_seen += 1
                               src
                             end
                  emit_ws_message(j, message, authored)
                end
              end
            end
          end
        end
        Result.new(payload, is_error: !result.ok?)
      rescue ex : Gori::Error
        Result.new(ex.message || "invalid WebSocket request arguments", is_error: true)
      end

      # The WebSocket repeater `repeater_id` names, or the refusal to return as-is. Shared by
      # `send_websocket` and `ws_session_open`, so the two refuse the same rows alike.
      private def ws_repeater(h) : {Int64, Store::RepeaterRecord} | Result
        repeater_id = int(h, "repeater_id")
        return Result.new(id_error(h, "repeater_id"), is_error: true) unless repeater_id
        repeater = store.get_repeater(repeater_id)
        return not_found("no repeater with id #{repeater_id}") unless repeater
        repeater_request_text = String.new(repeater.request)
        # `replayable?`: both handshakes qualify — an RFC 6455 `Upgrade:` head and an RFC 8441
        # extended CONNECT over h2 (#733). `WsEngine` reads the transport off these same bytes.
        unless Repeater::WsEngine.replayable?(repeater_request_text)
          return Result.new("repeater #{repeater_id} is not a WebSocket handshake (neither an " \
                            "RFC 6455 `Upgrade:` request nor an RFC 8441 extended CONNECT)",
            is_error: true)
        end
        if repeater.ws_http_only?
          return err("repeater #{repeater_id} is stored as HTTP-only (ws_http_only): its handshake is sent " \
                     "as an ordinary request — use send_request{repeater_id}, or update_repeater " \
                     "{ws_http_only:false} for the framed exchange", "INVALID_ARGUMENT", field: "repeater_id")
        end
        {repeater_id, repeater}
      end

      # A call's `messages` argument: an array of `ws_out_message_item` entries, or a string
      # of TEXT lines. Shared by `send_websocket` and `ws_session_send`.
      private def ws_call_messages(h) : Array(Store::WsOutMessage) | Result
        if arr = h["messages"]?.try(&.as_a?)
          arr.map do |item|
            msg, perr = ws_out_message_item(item)
            return Result.new(ws_entry_error("messages", item, perr), is_error: true) unless msg
            msg
          end
        elsif text = str(h, "messages")
          ws_text_lines(text)
        else
          Result.new("invalid 'messages' (expected a string or an array of strings or objects)", is_error: true)
        end
      end

      # The frames to hand the engine: TEXT payloads take `Env.expand` unless `literal`, refusing an
      # `$ENV.X` with no value as `send_request` does (#1666) rather than framing it literally.
      # `evidence` marks captured bytes, which the send seam's binding pass leaves alone.
      # `escape` is the caller's way to send a frame as written: `send_websocket` takes `verbatim`
      # per call, a live session only when it is opened.
      private def ws_out_msgs(source : Array(Store::WsOutMessage), literal : Bool,
                              evidence : Bool = false,
                              escape : String = "verbatim:true sends the frames and handshake as written") : Array(Repeater::WsEngine::OutMsg) | Result
        source.map do |m|
          payload = m.text? && !literal ? Repeater::UrlRequest.expand(String.new(m.payload)).to_slice : m.payload
          Repeater::WsEngine::OutMsg.new(m.opcode, payload, m.shape, evidence)
        end
      rescue ex : Repeater::PlanError
        # Which bytes named it: only frames reach here (the handshake is its plan's to refuse) —
        # the call's `messages`, or the session's stored ones when none was given.
        err("a WebSocket frame: #{send_plan_message(ex)}; #{escape}",
          "INVALID_ARGUMENT", field: "messages")
      end

      # The repeater's handshake as a plan, through Layer 1 (scope) and Layer 2 (sandbox), or
      # the refusal. Shared by `send_websocket` and `ws_session_open`: a session's later
      # messages ride the socket this one verdict admitted.
      private def ws_gated_plan(h, repeater : Store::RepeaterRecord, verbatim : Bool) : {Repeater::Plan, ScopeCheck} | Result
        # Scope gate before the outbound handshake (same policy as send_request).
        ob = outbound(bool_arg(h, "allow_unscoped", false))
        verify = !bool_arg(h, "insecure", false) && @verify_upstream
        plan = begin
          Repeater::Plan.build(Repeater::PlanOptions.new([repeater.request],
            ws_deflate: bool_arg(h, "ws_deflate", false),
            # An untouched flow seed's handshake is evidence, as on `send_request` (#1670).
            evidence: Repeater::DraftMarkers.evidence?(store, repeater),
            default_target: repeater.target, sni: repeater.sni, verify: verify,
            # `verbatim` reaches the handshake HEAD, exactly as `gori run repeater send`
            # threads it through `session_plan_options`. (The head deliberately does NOT take
            # the `seeded` provenance the MESSAGES take: `repeaters.request` is rewritable by
            # `update_repeater` while `flow_id` persists, so a flow id is not evidence that
            # THOSE bytes are still the capture's — while nothing but a flow seed ever writes
            # a captured `ws_messages` row's payload. `evidence?` above compares the bytes
            # themselves, which is what the flow id alone could not say.)
            expand_request: !verbatim,
            # …and its send-seam half, which the head needs for the same reason the MESSAGES
            # above needed `!verbatim`: `expand_request` stops the builder's env var pass, and
            # a DECLARED session binding resolves one layer further down, inside
            # `Repeater::Sender`. Without this a `verbatim` handshake carrying `$TOKEN` — a
            # captured `Sec-WebSocket-Protocol`, an operator's own probe — went out with the
            # live value spliced in. `expand_messages` reads the same flag off the Sender, so
            # the handshake and the frames of one exchange answer alike.
            expand_bindings: !verbatim,
            # The session's stored fingerprint (#844), overridable per call the way `sni` and
            # `keep_sec_websocket_key` are. WS is a real TLS dial on `wss://`, so a session
            # saved as `chrome` has to hand its handshake to `WsEngine` too — leaving it out
            # here would make this the one send surface that ignored the tab's own choice.
            tls_preset: send_tls_preset(h, repeater.tls_preset),
            overrides: HostOverrides.load(store)), ob)
        rescue ex : Repeater::PlanError
          return send_plan_error(ex, "repeater_id")
        end
        host = plan.host
        # Anchor on the same scheme://host/TARGET url send_request uses (Outbound.scope_url).
        # Checking a bare "/" made a path-scoped include (e.g. string:/chat) refuse the very
        # WS repeater it was written to allow, while the identical send_request passed.
        upgrade = plan.scope_requests.first? || plan.bytes
        sc = ob.check(request_scope_url(plan, upgrade), host, request_exclude_url(plan, upgrade), plan.port)
        return scope_blocked(sc, passes_exclude: ob.send_passes_exclude?) if sc.blocked?
        # Layer 2 (Sandbox) — allow_unscoped does not lift it; refuse before the link write.
        if reason = plan.refusal
          return sandbox_blocked(reason, host, "repeater_id")
        end
        {plan, sc}
      end

      # One transcript row of a WebSocket exchange. `authored` is the operator's frame before
      # expansion, for an "out" row whose source is known; `seq` / `auto` are a live session's
      # (`WsSession::Entry`). Shared with `gori run repeater ws --format json` (#1660) via
      # `Repeater::WsSession.emit_message_json`; MCP passes `mask_secrets: true`.
      private def emit_ws_message(j : JSON::Builder, message : Repeater::WsEngine::Message,
                                  authored : Store::WsOutMessage? = nil, *, seq : Int64? = nil,
                                  auto : Bool = false) : Nil
        Repeater::WsSession.emit_message_json(j, message, authored,
          seq: seq, auto: auto, mask_secrets: true)
      end

      # The refusal for a `send_websocket` whose TEXT payloads still name a var that resolves
      # to nothing, or nil when they all resolve. Each frame is expanded on its own AFTER
      # `Repeater::Plan` built the handshake, so the builder's check (#519) never sees a
      # message payload — this is that gate for the payloads (#524), run before the dial.
      #
      # The ready-to-send plan for one `send_request`, or the error Result to return as-is.
      # `Repeater::Plan` owns the assembly (env expansion, the Content-Length policy, target
      # parsing, SNI, host overrides, the gated dialer); everything left here is MCP's own
      # argument parsing.
      private def build_send_plan(h, ob : Outbound) : {Repeater::Plan, Bool} | Result
        transform = send_transform(h)
        return transform if transform.is_a?(Result)
        opts, rewrote = present?(h, "h2_fields") ? {field_native_plan_options(h), false} : send_plan_options(h)
        opts.transform = transform
        # After the source is resolved, so a flow, a saved session and a `raw` request all take
        # it — through the same `Protobuf::Edit.set` as `gori run repeater send --grpc-field`.
        unless (specs = str_list(h, "grpc_fields")).empty?
          if present?(h, "h2_fields")
            return err("'grpc_fields' edits a framed gRPC body and cannot combine with h2_fields", "INVALID_ARGUMENT", field: "grpc_fields")
          end
          edited = opts.requests.map do |r|
            e = Repeater::GrpcFields.apply(r, specs)
            return err("grpc_fields #{e}", "INVALID_ARGUMENT", field: "grpc_fields") if e.is_a?(String)
            e
          end
          opts.requests = edited
        end
        {Repeater::Plan.build(opts, ob), rewrote}
      rescue ex : Repeater::PlanError
        send_plan_error(ex, ex.reason.transform? ? transform_field(h) : flow_edits(h).first? || "url")
      end

      # `change_method` / `body_as` → the transform `Plan.build` applies (`Repeater::Transform`),
      # nil for none, or the refusal. `verbatim` (and `raw_base64`, which implies it) is refused
      # beside them, as `gori run send --verbatim` is: "these bytes are the message" and "rewrite
      # these bytes" cannot both hold. The rewritten body is always framed (`sync_length`).
      private def send_transform(h) : Repeater::Transform::Spec? | Result
        change_method = bool_arg(h, "change_method", false)
        encoding = nil.as(Repeater::Transform::Encoding?)
        if name = str(h, "body_as")
          encoding = Repeater::Transform.parse_encoding(name) ||
                     return err("invalid 'body_as' #{name.inspect} (expected #{Repeater::Transform::ENCODING_NAMES.keys.join(" | ")})",
                       "INVALID_ARGUMENT", field: "body_as")
        end
        return nil unless change_method || encoding
        if RequestBuilder.verbatim?(h)
          return err("verbatim sends the bytes exactly as given, so it cannot combine with change_method/body_as, " \
                     "which rewrite them. NOTHING was sent.", "INVALID_ARGUMENT", field: transform_field(h))
        end
        Repeater::Transform::Spec.new(change_method: change_method, body_as: encoding)
      end

      private def transform_field(h) : String
        present?(h, "body_as") ? "body_as" : "change_method"
      end

      # MCP's wording for a builder refusal. Exhaustive on `Reason` so a new builder failure
      # reaches the agent as a coded INVALID_ARGUMENT rather than a bare exception string.
      private def send_plan_error(ex : Repeater::PlanError, field : String) : Result
        err(send_plan_message(ex), "INVALID_ARGUMENT", field: field)
      end

      private def send_plan_message(ex : Repeater::PlanError) : String
        detail = ex.detail
        case ex.reason
        in Repeater::PlanError::Reason::NoRequest then "the request is empty"
        in Repeater::PlanError::Reason::NoTarget  then "'url' is required"
        in Repeater::PlanError::Reason::BadTarget then ex.message || "could not parse a target host from #{detail.inspect}"
        in Repeater::PlanError::Reason::UnsupportedScheme
          # `http3` on an http:// target (or a build without QUIC) is refused under this reason
          # too; "only http/https" would tell the agent its scheme was the mistake.
          ex.http3_refusal || "unsupported scheme: #{detail} (only http/https)"
        in Repeater::PlanError::Reason::UnresolvedEnv
          # The operator is named first: a second-factor secret is better set in gori than
          # handed to an agent, and a global env var stays out of project exports.
          ex.mint_refusal.try { |note| "#{note} — ask the operator to set it (a global env var stays out of project exports), or set it with set_env_var, or remove the token" } ||
            env_unresolved_error(detail)
        in Repeater::PlanError::Reason::TlsPreset then ex.message || "unknown tls_preset"
        in Repeater::PlanError::Reason::Transform
          # The reason can quote body text, which `RequestBuilder` already expanded on the
          # `url`/`raw` path: masked like this tool's other errors that carry sent bytes.
          "#{Env.mask_secrets(ex.message.to_s)} — NOTHING was sent"
        end
      end

      # Either replays a persisted repeater (repeater_id), repeaters a captured flow
      # (flow_id), or builds from url/raw/method args — normalized to the one option set
      # `Repeater::Plan` consumes. Raises `Gori::Error` on bad arguments (`send_request`
      # turns that into a clean message).
      # Parse the `h2_fields` argument into the exact HPACK field list to encode. Accepts a
      # JSON array of two-element `[name, value]` arrays (or a JSON-encoded string of the same,
      # since LLM clients vary). NOTHING is normalized — a leading colon (`:scheme`), a leading
      # space in a value, an uppercase name, a repeated pseudo are all kept verbatim: they are
      # the payload. Raises `Gori::Error` (a clean message) on a shape that is not a pair list.
      private def parse_h2_fields(h) : Array({String, String})
        raw = h["h2_fields"]?
        arr = raw.try(&.as_a?)
        if arr.nil? && (s = raw.try(&.as_s?))
          arr = (JSON.parse(s).as_a? rescue nil)
        end
        raise Gori::Error.new("'h2_fields' must be an array of [name, value] pairs") unless arr
        Repeater::FieldList.pairs(arr)
      rescue ex : Repeater::FieldList::Error
        raise Gori::Error.new("'h2_fields': #{ex.message}")
      end

      # The request body for a field-native send: `body` as UTF-8, or `body_base64` for raw
      # bytes (a body an operator wants to send exactly, e.g. a protobuf/gRPC frame). Verbatim
      # — no `$VAR` expansion, matching the "the fields ARE the message" contract of this path.
      #
      # `strict_str`, NOT `str`: these two arguments are the SAME two the url/HTTP-1.1 path
      # reads through `RequestBuilder.wire_str`, which refuses a non-string by name for the
      # reason `base64_str` states — `12345678` coerces to a string that DECODES to six
      # octets, so a `body_base64` the caller never wrote would go on the wire. Reading them
      # leniently here made the identical call refused on one path and sent on the other:
      # `send_request{url, body_base64: 12345678}` answered INVALID_ARGUMENT while the same
      # argument alongside `h2_fields` reached the socket with `isError:false`.
      private def h2_body_arg(h) : Bytes?
        if b64 = strict_str(h, "body_base64")
          return Base64.decode(b64) rescue raise Gori::Error.new("'body_base64' is not valid base64")
        end
        strict_str(h, "body", expected: "a JSON string; use body_base64 for exact octets").try(&.to_slice)
      end

      # The option set for a field-native h2 send — dispatched from `build_send_plan` so it is
      # NOT another branch inside `send_plan_options`. `url` still resolves the DIAL origin
      # (host/port/scheme), but every pseudo-header and field goes on the wire as given — so a
      # `:scheme` that disagrees with the connection, a duplicate `:method`, an out-of-order or
      # unknown pseudo, `:protocol` and a leading-space value are all sendable, none of which
      # the h1-text carrier can hold (F7/F8/F11). It cannot ride with a stored source
      # (flow_id/repeater_id replay their own bytes) — `send_source_conflict` refuses that pair
      # before `send_request` reaches this, which is why there is no second check here.
      private def field_native_plan_options(h) : Repeater::PlanOptions
        # Read for its REFUSAL, not its value: a field list is already the exact message, so
        # there is no normalization here for `verbatim` to switch off. But it is a declared
        # argument on this tool, and leaving the only branch that never reads it meant
        # `{h2_fields, verbatim:"yes"}` sent with `isError:false` while `{raw, verbatim:"yes"}`
        # was refused by name — one argument, two answers, which is the whole complaint this
        # method's caller was fixed for.
        RequestBuilder.verbatim?(h)
        fields = parse_h2_fields(h)
        scheme, host, port = RequestBuilder.origin(h)
        Repeater::PlanOptions.new(
          h2_fields: fields, h2_body: h2_body_arg(h),
          origin: Repeater::Origin.new(scheme, host, port),
          http2: true, http3: bool_arg(h, "http3", false),
          verify: !bool_arg(h, "insecure", false) && @verify_upstream,
          timeout: fuzz_timeout(h), overrides: HostOverrides.load(store),
          tls_preset: send_tls_preset(h), sse: sse_bound(h, Repeater::StreamBound::SEND))
      end

      # The option set plus "did gori rewrite the stored request line?" — the second half is
      # not derivable from `PlanOptions`, and `send_request` has to report it (see the
      # `flow_id` branch below).
      #
      # Exactly one of the three branches below applies: `send_source_conflict` has already
      # refused a call that named two of them (#906), so the ordering here selects rather than
      # arbitrates.
      private def send_plan_options(h) : {Repeater::PlanOptions, Bool}
        verify = !bool_arg(h, "insecure", false) && @verify_upstream
        timeout = fuzz_timeout(h)
        sse = sse_bound(h, Repeater::StreamBound::SEND)
        # Read up front, not inside the `flow_id` branch that uses it: an argument validated in
        # one branch and ignored in another is the same silent-substitution trap one level up.
        keep_request_line = bool_arg(h, "keep_request_line", false)
        # Read up here for the same reason, and applied to ALL THREE branches below: an
        # argument that worked for `raw` and was silently ignored for `repeater_id` is the
        # parity gap this builder exists to prevent. Default false — see
        # `Repeater::PlanOptions#reframe_grpc?`.
        reframe_grpc = bool_arg(h, "reframe_grpc", false)
        # And that gap is exactly what `verbatim` was, until #906: read only inside the `raw`
        # branch, so `send_request{repeater_id, verbatim:true}` expanded `$NAME` and resynced
        # Content-Length anyway — where `gori run repeater send --verbatim` and
        # `send_websocket{repeater_id, verbatim}` (one screen up in this very file) have always
        # honoured it on a stored session. Hoisted so all three branches read the SAME answer.
        #
        # `RequestBuilder.verbatim?` and not `bool_arg`: it is the one reading of "these bytes
        # are literal", and it also treats `raw_base64` as verbatim, since encoding octets IS
        # saying they are the message. Reading the argument a second time here let the builder
        # and this gate disagree about the same call.
        verbatim = RequestBuilder.verbatim?(h)
        # Honor the project's host overrides on the direct-dial path (parity with the live
        # proxy). nil/empty is behaviorally identical to no override.
        overrides = HostOverrides.load(store)

        if present?(h, "repeater_id")
          id = int(h, "repeater_id")
          raise Gori::Error.new(id_error(h, "repeater_id")) unless id
          rec = store.get_repeater(id)
          raise Gori::Error.new("no repeater with id #{id}") unless rec
          # A session stored `ws_http_only` (the TUI's ^V, `repeater create --ws-http-only`) is
          # one whose handshake goes out as an ordinary request with its own answer read as the
          # response — how the TUI and `gori run repeater send` both send it. Refusing it here
          # left the setting this surface stores with no tool that honours it.
          if !rec.ws_http_only? && Repeater::WsEngine.replayable?(String.new(rec.request))
            raise Gori::Error.new("repeater #{id} is a WebSocket handshake — use send_websocket")
          end
          # Respect the repeater's auto-Content-Length setting (the TUI Repeater does):
          # only recompute CL when it's on, so a deliberately hand-set CL is preserved.
          #
          # The three `verbatim` flags are `CLI::Run::Repeater.session_plan_options`, because
          # this is the same act, and the cost of dropping the flag here was the request's
          # PAYLOAD rather than its destination: a session whose stored body IS
          # `{"$where":"1==1"}` was sent with the value of a project env var substituted into
          # it — reported as a clean send of bytes the operator never wrote — or refused
          # outright, naming a variable nobody had typed.
          h2, h3 = transport_arg(h, rec.http2?, rec.http3?)
          return {Repeater::PlanOptions.new([rec.request], default_target: rec.target,
            http2: h2, http3: h3, sni: send_sni(h, rec.sni),
            # An unedited flow seed is a capture, not a draft: its `$ENV`/`$GEN` tokens go out
            # literally, as in the Repeater tab and `gori run repeater send` (#1670).
            evidence: Repeater::DraftMarkers.evidence?(store, rec),
            expand_request: !verbatim,
            # The SEND-seam half of the promise, and the one that was missing on all three
            # verbatim surfaces at once (#910): `expand_request` reaches the builder, while a
            # DECLARED session binding is deliberately deferred PAST the builder and was being
            # substituted into the stored bytes regardless — a stored `GET /api?$TOKEN=1` sent
            # as `GET /api?SECRETTOKEN123=1`, the request nobody wrote, with a live credential
            # in the target's access log. See `PlanOptions#expand_bindings?`.
            expand_bindings: !verbatim,
            # The h2 half of the same promise — see the `raw` branch below and
            # `PlanOptions#preserve_field_case?`.
            preserve_field_case: verbatim,
            auto_content_length: !verbatim && rec.auto_content_length?, verify: verify,
            reframe_grpc: reframe_grpc, tls_preset: send_tls_preset(h, rec.tls_preset),
            timeout: timeout, overrides: overrides, sse: sse), false}
        end
        if present?(h, "flow_id")
          id = int(h, "flow_id")
          raise Gori::Error.new(id_error(h, "flow_id")) unless id
          detail = store.get_flow(id)
          raise Gori::Error.new("no flow with id #{id}") unless detail
          # A stored ABSOLUTE-form request line is a proxy artifact on a proxy capture and the
          # PAYLOAD on a flow gori recorded from a direct send — routing / cache-poisoning /
          # SSRF probes are written that way, and MCP's own `send_request{raw, verbatim}` can
          # produce one. So the rewrite stays the default (every plaintext-HTTP capture needs
          # it), but it is now REPORTED (`request_line_rewritten`) and `keep_request_line`
          # turns it off — the same pair `gori run repeater --keep-request-line` has. Without
          # it an agent had no route to the probe at all: the rewrite was silent and there was
          # no argument to prevent it.
          flow = Repeater::FlowRequest.build(detail, rewrite_absolute_form: !keep_request_line)
          edits = edited_flow_request(h, id, flow.bytes, verbatim)
          flow_h2, flow_h3 = transport_arg(h, flow.http2, flow.http3)
          # Default to how the flow was captured, but honor an EXPLICIT http2/http3 either way —
          # `transport_arg` returns the flow's version only when the args are absent, so
          # `http2:false` can now downgrade an h2 capture to h1 (it used to be silently ignored
          # because `false || flow.http2` kept h2), and `http3:false` an h3 one. Carry the captured SNI so an origin where
          # SNI ≠ Host (domain fronting / multi-cert vhost) presents the right certificate,
          # matching `gori run repeater`.
          # `auto_content_length` is deliberately OFF here (it used to default ON, silently):
          # this tool documents a flow replay as byte-exact, and a captured
          # `Content-Length: 99` over a 2-byte body is the CL-desync probe the operator
          # wants re-sent, not a mistake to correct. `resync_cl_after_expansion` keeps the
          # one case that must still recompute — a `$KEY` in the body changing its length.
          #
          # `expand_request` is off here for the one reason `auto_content_length` already was:
          # a captured flow's bytes are EVIDENCE, and the operator authored none of them. It
          # ran `Env.expand_wire`, whose head pass PROMOTES a bare LF to
          #     CRLF. A bare-LF header terminator is a front-end/back-end desync primitive gori
          #     can already produce (`verbatim`) and stores byte-exact; replay silently
          #     destroyed it and still reported a clean send.
          # With expansion off there is no expansion to resync a Content-Length after, so
          # `resync_cl_after_expansion` goes with it: the stored framing ships exactly as
          # captured, which is what a CL/TE desync capture is for.
          # `evidence: true` ALONGSIDE the two flags, not instead of them, and this is the
          # second time that distinction has cost a round. The flags reach the BUILDER;
          # `evidence` is what reaches the SENDER, where a DECLARED session binding is
          # deliberately deferred to (`expand_requests`' own comment says so). Without it an
          # extract rule named `TOKEN`/`filter`/`where` rewrote a stored `GET /api?$TOKEN=1`
          # into `GET /api?SECRETTOKEN123=1` on the wire while this tool still reported the
          # stored target — the exact thing `expand_request: false` was added to stop, one
          # layer further down. `gori run repeater <flow-id>` already passed `evidence: true`,
          # so the two surfaces reached "the same end state" by different mechanisms and only
          # one of them was actually byte-exact.
          #
          # The flags stay because they are NOT implied: `expand_request: false` is also what
          # keeps `downgrade_request_line` off this path, and an `HTTP/2` version line in a
          # capture is the operator's to replay.
          # A capture is replayed byte-exact WITHOUT the flag — `expand_request` and
          # `auto_content_length` are already off below — so field case is the only thing
          # `verbatim` is left to promise here, and only on h2, where `H2Engine` otherwise
          # lowercases every name. Wiring it means the argument is never accepted and dropped
          # on either stored-source path (#906); it cannot loosen an h1 replay.
          {Repeater::PlanOptions.new([edits.bytes], default_target: flow.target,
            # `expand_bindings: !verbatim` beside `evidence: true`, not instead of it. Today
            # `evidence` alone already makes `resolve_bindings?` false, so this changes nothing
            # — which is exactly why it is here. This branch was the one of the four carrying
            # `verbatim` that reached the end state by a DIFFERENT mechanism, and the paragraph
            # above records what that costs: if `evidence` ever becomes conditional here (the
            # CLI flow path already merges operator `-H` overrides into a replay), `verbatim`
            # silently stops reaching the send seam again, on this branch alone.
            expand_request: false, evidence: true, expand_bindings: !verbatim,
            # With no edits, nil and false: the blanket rule above. With them, the capture's own
            # token names stay literal and one the caller typed resolves (`gori run repeater`).
            evidence_literals: edits.literals, resync_cl_after_expansion: edits.resync_cl,
            preserve_field_case: verbatim,
            auto_content_length: false, reframe_grpc: reframe_grpc,
            http2: flow_h2, http3: flow_h3, sni: send_sni(h, flow.sni), verify: verify,
            tls_preset: send_tls_preset(h),
            timeout: timeout, overrides: overrides, sse: sse), flow.rewrote_request_line}
        else
          # `RequestBuilder` already expanded, framed and range-checked this one, with
          # sharper messages than a re-parse could give — so the origin is handed over
          # pre-resolved and the bytes are taken verbatim (a second `Env.expand_wire` would
          # double-expand a `$KEY` whose value itself looks like a token).
          built = RequestBuilder.build(h)
          url_h2, url_h3 = transport_arg(h)
          {Repeater::PlanOptions.new([built.bytes], expand_request: false,
            # `expand_request` is off here whether or not the call is verbatim (the builder
            # already expanded), so this is the ONLY field on this branch that carries the
            # flag's "these bytes are literal" promise down to the send seam. `RequestBuilder`
            # hands back `raw` untouched under `verbatim` — and the seam then resolved a
            # declared `$NAME` in it anyway, which is how a hand-authored `raw` probe went out
            # carrying the session token. See `PlanOptions#expand_bindings?`.
            expand_bindings: !verbatim,
            auto_content_length: false, reframe_grpc: reframe_grpc,
            # The h2 half of the verbatim promise: `verbatim` means the bytes ARE the message, so
            # an uppercase field name is the RFC 9113 §8.2.1 conformance probe and not a
            # copy-paste artifact to repair. See `PlanOptions#preserve_field_case?`.
            preserve_field_case: verbatim,
            origin: Repeater::Origin.new(built.scheme, built.host, built.port),
            # The direct-dial branch carried no SNI at all, so the domain-fronting test this
            # argument exists for — an IP or a fronting host in `url`, a different name in the
            # ClientHello — was unreachable even with the argument present. `Repeater::Plan`
            # owns the `Env.expand` over it (`PlanOptions#sni`), so it goes in raw.
            sni: send_sni(h),
            tls_preset: send_tls_preset(h),
            http2: url_h2, http3: url_h3, verify: verify,
            timeout: timeout, overrides: overrides, sse: sse), false}
        end
      end

      # The scope decision for one active MCP request, built through the ONE seam every
      # surface shares. `Outbound.agent` is the strict Layer-1 policy an agent-driven
      # surface needs: a target the scope doesn't INCLUDE — or a project with no scope at
      # all, the most dangerous case since there is no guardrail — is refused unless the
      # caller passed allow_unscoped:true, which becomes a NAMED Unscoped(Operator) decision
      # that still leaves Layer 2 (Sandbox / exclude) in force.
      #
      # Every caller reads the flag through `bool_arg`, not `bool(…) || false`. The `|| false`
      # form erased the difference between "absent" and "unintelligible", so `allow_unscoped: 1`
      # came back as a SCOPE_BLOCKED whose remedy was the flag the caller had just passed, and
      # `insecure: 1` came back as a retryable NETWORK_ERROR — sending an agent into a retry
      # loop over an argument mistake. Same reasoning as `RequestBuilder.verbatim?`.
      private def outbound(allow_unscoped : Bool) : Outbound
        agent_outbound(Scope.load(store), allow_unscoped)
      end

      # A refusal to send an active request outside (or without) scope.
      # SCOPE_BLOCKED is not retryable — the caller must add a scope include rule
      # or pass allow_unscoped:true.
      # `what` names the request when it is not the first of a group: a path rule can refuse a
      # later race/timing member on a host the first one was allowed, and "target host is outside
      # the scope" would send the agent to add a host include that changes nothing.
      #
      # `passes_exclude` is a hand-authored send's (`Outbound#send_passes_exclude?`), whose
      # remedy may then name allow_unscoped:true for an excluded target too (#1694).
      private def scope_blocked(sc : ScopeCheck, what : String? = nil, field : String = "url",
                                passes_exclude : Bool = false) : Result
        return host_approval(sc) if sc.pending?
        reason = if sc.unscoped?
                   "no scope is configured for this project, so active requests are refused by default"
                 elsif rule = sc.exclude_rule
                   # The host may well be included: "outside the scope" sent the agent to add an
                   # include that changes nothing. Name the exclude that refused it.
                   "#{what || "the target"} on #{sc.host} matches scope EXCLUDE rule #{rule}"
                 elsif what
                   "#{what} on #{sc.host} is outside the project's configured scope"
                 else
                   "target host #{sc.host} is outside the project's configured scope"
                 end
        err("#{reason}; #{scope_remedy(sc, passes_exclude)}",
          "SCOPE_BLOCKED", field: field,
          details: JSON.parse({"scope_decision" => sc.decision, "host" => sc.host}.to_json))
      end

      # A SANDBOX refusal at the socket seam. Distinct from `scope_blocked`: Sandbox is a
      # HARD containment gate that allow_unscoped deliberately does NOT lift (the TUI and
      # `gori run repeater` have always enforced it that way; MCP used to let
      # allow_unscoped:true walk straight past it), so the message must not offer that flag
      # as the fix.
      private def sandbox_blocked(reason : String, host : String, field : String) : Result
        # With the scope writers switched off the agent can do neither, so it is told who can.
        fix = serves?("set_sandbox") ? "turn Sandbox off or add a scope include rule" : "ask the operator to turn Sandbox off or add a scope include rule"
        err("#{reason} — Sandbox mode blocks every request outside the scope allowlist; #{fix}",
          "SCOPE_BLOCKED", field: field,
          details: JSON.parse({"scope_decision" => "sandbox", "host" => host}.to_json))
      end

      # The request-target (path) from the first line of a raw request, for
      # building the scheme://host/target URL the scope string/regex rules see.
      private def request_target(bytes : Bytes) : String
        Outbound.request_target(bytes)
      end

      # The URL the scope gate evaluates, anchored on the DIAL target rather than the request
      # LINE's host. The rule itself now lives in the seam (`Outbound.scope_url`) so the sweep
      # and Repeater paths get the same absolute-form handling this used to have alone.
      private def request_scope_url(plan : Repeater::Plan, bytes : Bytes = plan.bytes) : String
        Outbound.scope_url(plan.scheme, plan.host, request_target(bytes))
      end

      # The same url WITH the plan's dial port, which the EXCLUDE side reads, or nil on a
      # default port where there is no second spelling to ask about (#884).
      private def request_exclude_url(plan : Repeater::Plan, bytes : Bytes = plan.bytes) : String?
        Outbound.exclude_url(plan.scheme, plan.host, request_target(bytes), plan.port)
      end

      # Passive-scan a just-saved Repeater send into probe_issues when mode is Passive/Active.
      private def probe_scan_saved_repeater(repeater_id : Int64, target : String, request : String,
                                            http2 : Bool, flow_id : Int64?, head : Bytes, body : Bytes?,
                                            duration_us : Int64, http3 : Bool = false) : Nil
        return unless store.probe_mode.scanning?
        return if head.empty?
        rec = Store::RepeaterRecord.new(
          repeater_id, target, request.to_slice, http2, true, flow_id, 0,
          head, body, nil, duration_us, nil, nil, http3: http3)
        return unless detail = Probe.detail_from_repeater(rec, sent_at: Time.utc)
        # The operator's Rules config, as every other scan surface reads it: a built-in they
        # switched off stays off here, and their custom rules run.
        rules = Probe::Scan::RuleConfig.load(store)
        found = Probe::Passive.analyze(detail, disabled: rules.disabled, custom: rules.custom,
          planted: Probe::Planted.lookup(store))
        store.upsert_probe_issues(found.map { |d| Probe.with_source(d, flow_id: flow_id, repeater_id: repeater_id) })
      rescue
        # Probe must never break send_request
      end

      # The tools/list schemas for the active-send tools, kept beside the handlers that
      # implement them. `Tools#list` composes every one of these; the action gate is applied
      # here rather than around one long block, so a new write tool cannot be added on the
      # wrong side of it by landing in the wrong place in a 1,300-line method.
      private def list_send_tools(j : JSON::Builder) : Nil
        return unless @allow_actions

        tool j, "send_request",
          "Send an HTTP request and return the response. ACTIVE: a real outbound request. " \
          "Source: `flow_id` (byte-exact resend; method/path/headers/remove_headers/body* change only " \
          "that part of it), `repeater_id` (HTTP repeater; send_websocket " \
          "for WS), `url` + method/headers/body (Host, Content-Length added if omitted), or " \
          "`raw`. Two sources, or repeater_id plus request fields, are " \
          "REFUSED (INVALID_ARGUMENT, `details.conflicting_fields`), nothing sent. `effective_request` is what " \
          "went out. On failure check `retryable` (REQUEST_TRUNCATED still carries the response). " \
          "By default the inline response body is capped at #{AUTO_BODY_BYTES} bytes when recorded " \
          "or saved, otherwise #{Serialize::MAX_TEXT} bytes. `max_body_bytes` is clamped to #{Serialize::MAX_TEXT}." do |s|
          s.field "flow_id", intprop("captured flow ID")
          s.field "keep_request_line", boolprop("flow_id only: keep an absolute-form line (default false: origin form, `request_line_rewritten:true`)")
          s.field "repeater_id", intprop("saved HTTP repeater ID. Draft §…§ markers require verbatim:true")
          s.field "url", strprop("absolute URL; required without flow_id/repeater_id")
          s.field "method", strprop("HTTP method (default GET, or the flow's)")
          s.field "path", strprop("flow_id only: replacement path and query")
          s.field "headers", header_map_prop("name-value map or [{\"name\":\"Cookie\",\"value\":\"a=1\"}]")
          s.field "remove_headers", strarrprop("flow_id only: header names to drop")
          s.field "body", strprop("request body as-is")
          s.field "body_base64", strprop("binary body, base64; overrides body. No $ENV; $BIND/$GEN resolve unless verbatim:true")
          s.field "raw", strprop("HTTP/1.1 bytes, replacing method/headers/body. url says where to dial")
          s.field "raw_base64", strprop("base64 raw request for binary headers or body. Implies verbatim")
          s.field "verbatim", boolprop("default false. Keep $ENV/$BIND/$GEN and $$ literal, preserve newlines, Content-Length and case. Session headers and URL expansion still apply")
          s.field "reframe_grpc", boolprop("recompute unary gRPC length prefix (default false)")
          s.field "grpc_fields", strarrprop("gRPC: set/add unary message fields, each \"path=value\": a declared name with a .proto (role=ROLE_ADMIN) or number:type (7:varint=1); \"-path\" removes one. Reframed")
          s.field "h2_fields", h2fieldsprop
          s.field "http2", boolprop("HTTP/2 (default: the stored version)")
          s.field "http3", boolprop("HTTP/3, https only")
          s.field "timeout_ms", intprop("connect + idle timeout (1-600000 ms); a network error carries error_kind")
          sse_props(s, Repeater::StreamBound::SEND)
          s.field "sni", strprop("TLS SNI, independent of Host")
          s.field "tls_preset", strprop("ClientHello fingerprint: #{Settings::TLS_PRESET_NAMES.join(" | ")}; overrides a repeater's (\"\" drops it). Approximate, not exact JA3; https only")
          s.field "insecure", boolprop("skip upstream TLS verification (default false)")
          s.field "apply_rules", boolprop("apply enabled request Match & Replace rules (default false)")
          s.field "record_history", boolprop("save exchange to History (default true)")
          s.field "save_as_repeater", boolprop("save exchange as a repeater (default false)")
          s.field "include_sensitive_headers", boolprop("unredact credential response headers (default false)")
          s.field "include_sensitive", boolprop("alias for include_sensitive_headers")
          s.field "body_mode", enumprop("inline response bytes. Follow `more` for get_response_body_chunk", BODY_MODES)
          s.field "max_body_bytes", intprop("inline byte cap, clamped to #{Serialize::MAX_TEXT}. Nonpositive = default")
          s.field "allow_unscoped", boolprop("REQUIRED to send out of scope or with no scope configured (refused by default)")
          s.field "change_method", boolprop("GET/HEAD to POST with query as form body, else GET with form body as query. See `transformed`")
          s.field "body_as", enumprop("convert body and Content-Type/Length before change_method (after if bodyless). Lossy is refused", Repeater::Transform::ENCODING_NAMES.keys)
          s.field "follow_redirects", intprop("3xx hops (default 0, max #{Repeater::Redirect::MAX_LIMIT}). Returns last response and `redirects`. Cross-origin drops Cookie/Authorization and requires scope even with allow_unscoped")
          s.field "name", strprop("saved name (save_as_repeater only)")
          s.field "issue_id", intprop("linked issue (save_as_repeater only)")
        end

        tool j, "race_requests",
          "Fire several DISTINCT saved HTTP repeaters as ONE synchronized race (multi-endpoint " \
          "TOCTOU). ACTIVE: real outbound requests. All must share ONE origin and transport, " \
          "else REFUSED. Per member: `id`, status, size, timing, `head` (redacted), `body` " \
          "(shared budget; not stored, nothing pages the rest). `won_2xx` is a NEUTRAL 2xx " \
          "count; whether it is a finding depends on the endpoints." do |s|
          s.field "repeater_ids", JSON.parse(%({"type":"array","description":"saved HTTP repeater ids to race together","items":{"type":"integer"},"minItems":2})), required: true
          s.field "http2", boolprop("race over HTTP/2 (single-packet); default: the sessions' shared stored setting (refused if they disagree)")
          s.field "http3", boolprop("race over HTTP/3 (single-packet), like http2")
          s.field "verbatim", boolprop("send each member's bytes EXACTLY: no token expansion, no Content-Length resync (default false)")
          s.field "timeout_ms", intprop("per-operation connect + idle timeout, ms (1-600000)")
          s.field "insecure", boolprop("skip upstream TLS verification (default false)")
          s.field "allow_unscoped", boolprop("send even when the origin is outside (or without) a configured scope; the Sandbox still applies (default false)")
          s.field "background", background_prop
        end

        tool j, "timing_requests",
          "Differential TIMING of TWO saved HTTP repeaters (A vs B): send the pair together many " \
          "times and judge which is CONSISTENTLY slower by response ORDER. ACTIVE: real outbound " \
          "requests. Both must share ONE origin and transport, else REFUSED. Reply: a VERDICT " \
          "(a_slower, b_slower, no_difference, inconclusive), p-value, quartiles (µs), histograms." do |s|
          s.field "repeater_ids", JSON.parse(%({"type":"array","description":"the A and B saved HTTP repeater ids","items":{"type":"integer"},"minItems":2,"maxItems":2})), required: true
          s.field "count", intprop("A/B pairs to send after warm-up (1-#{Repeater::Timing::Stats::MAX_ITERATIONS}; default #{Repeater::Timing::Stats::DEFAULT_ITERATIONS}). Below #{Repeater::Timing::Stats::SMALL_SAMPLE} usable pairs the verdict is clamped to inconclusive")
          s.field "warmup", intprop("initial pairs discarded before measuring (default #{Repeater::Timing::Stats::DEFAULT_WARMUP})")
          s.field "interleaved", boolprop("send A and B sequentially instead of together: noisier fallback (default false)")
          s.field "http2", boolprop("send over HTTP/2 (single-packet); default: the sessions' shared stored setting (refused if they disagree)")
          s.field "http3", boolprop("send over HTTP/3 (single-packet), like http2")
          s.field "verbatim", boolprop("send each member's bytes EXACTLY: no token expansion, no Content-Length resync (default false)")
          s.field "timeout_ms", intprop("per-operation connect + idle timeout, ms (1-600000)")
          s.field "insecure", boolprop("skip upstream TLS verification (default false)")
          s.field "allow_unscoped", boolprop("send even when the origin is outside (or without) a configured scope; the Sandbox still applies (default false)")
          s.field "background", background_prop
        end

        tool j, "send_websocket",
          "Execute a saved WebSocket repeater: open the socket with its stored handshake (h1 " \
          "Upgrade or h2 extended CONNECT), send its messages (or `messages`), return inbound " \
          "frames. ACTIVE: a real outbound connection. Saves the handshake response on the " \
          "repeater; stored messages are unchanged." do |s|
          s.field "repeater_id", intprop("WebSocket repeater database id"), required: true
          s.field "messages", ws_out_messages_prop("overrides the stored messages")
          s.field "ws_deflate", boolprop("offer permessage-deflate without context takeover for this scripted send; default false. Plain messages are compressed; explicit frame shapes stay verbatim")
          s.field "keep_sec_websocket_key", boolprop("send the request's OWN Sec-WebSocket-Key, not a fresh one (default: stored setting). HTTP/1.1 handshakes only")
          s.field "tls_preset", strprop("ClientHello fingerprint: #{Settings::TLS_PRESET_NAMES.join(" | ")} (default: stored setting). Approximate, NOT byte-exact JA3; wss:// only")
          s.field "idle_ms", intprop("server-silence timeout after the first inbound frame (100-60000 ms; default 3000)")
          s.field "insecure", boolprop("skip upstream TLS verification (default false)")
          s.field "allow_unscoped", boolprop("connect even when the target host is outside (or without) a configured scope (default false)")
          s.field "issue_id", intprop("issue to link to this repeater before sending")
          # Parity with `gori run repeater send --verbatim`. Without it a `messages`
          # payload carrying a literal `$where`/`$IFS`/`$user.name` — a NoSQL, shell or
          # SSTI probe — could not be expressed from MCP at all: the token was either
          # substituted or the call was refused. (Stored frames of a flow-seeded session
          # are evidence and are already sent byte-exact without this flag.)
          s.field "verbatim", boolprop("send bytes EXACTLY: $ENV/$BIND/$GEN tokens stay literal in the handshake and frames; no LF→CRLF or Content-Length resync. The session slot's header overlay still applies (default false)")
        end
      end
    end
  end
end
