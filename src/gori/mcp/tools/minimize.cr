require "json"
require "../../store"
require "../../scope"
require "../../repeater/minimize"
require "../../repeater/flow_request"
require "../../repeater/ws_engine"
require "../../env"
require "../../fuzz/template"

module Gori
  module MCP
    class Tools
      # minimize_repeater — strip cosmetic headers, tracking-cookie crumbs, and unused
      # query/body params from a saved repeater request while keeping the response within
      # tolerance of a calibrated baseline (Caido-"squash"-style). Drives the same
      # `Repeater::Minimize` engine as the TUI's Space→M and `gori run repeater minimize`.
      #
      # ACTIVE: sends many real outbound requests, so it is write-gated AND scope-gated
      # (the Gori::Outbound decision its Fuzz::Sender carries hard-blocks a Sandbox/exclude
      # at the socket seam).
      # The candidate → wire bytes proc `minimize_repeater` hands the engine (see the comments at
      # its call). An untouched flow seed (`evidence`) gets only the head's CRLF, as the TUI
      # minimize resolves it, so its captured tokens stay literal (#1670).
      private def minimize_resolve(text : String, verbatim : Bool, evidence : Bool,
                                   auto_cl : Bool) : Proc(String, Bytes)
        stored_crlf = Repeater::Minimize.head_crlf?(text)
        ->(t : String) do
          raw = if verbatim
                  stored_crlf ? Repeater::Minimize.restore_eol(t, true).to_slice : t.to_slice
                else
                  evidence ? Env.normalize_wire(t) : Env.expand_wire(t)
                end
          auto_cl ? Repeater::FlowRequest.resync_content_length(raw) : raw
        end
      end

      @[Tool("minimize_repeater", gated: true, agent_action: true, env_refresh: true,
        requires: ["get_job", "stop_job"], permission: "send", feature: "repeater")]
      private def minimize_repeater(h) : Result
        # `id` — the spelling `delete_repeater` / `update_repeater` use — arrives here folded
        # into `repeater_id` by `ARG_ALIASES`.
        id = required_id(h, "repeater_id")
        rec = store.get_repeater(id)
        return not_found("no repeater with id #{id}") unless rec

        text = String.new(rec.request)
        ob = outbound(bool_arg(h, "allow_unscoped", false))
        # `send_repeater --verbatim` exists because a session can hold EVIDENCE (seeded from a
        # capture). Minimize is a search over that same request, so it needs the same knob:
        # without it the one flag that makes such a session sendable made it un-minimizable —
        # a captured `$top` was refused outright, and a captured `$where` was minimized against
        # substituted bytes with a reframed Content-Length, i.e. against a request that a later
        # `--verbatim` send would never put on the wire.
        verbatim = bool_arg(h, "verbatim", false)
        # An untouched flow seed is minimized as captured, its tokens literal (#1670).
        evidence = Repeater::DraftMarkers.evidence?(store, rec)
        # Read BEFORE the search, not after: `apply` used to be parsed once the sends were
        # already spent, so an unintelligible value would refuse a run that had put up to 250
        # real requests on the wire.
        apply = bool_arg(h, "apply", false)
        include_sensitive = bool_arg(h, "include_sensitive", false)
        target = minimize_target(id, rec, text, ob)
        return target if target.is_a?(Result)
        scheme, host, port = target

        # The SEARCH's Auto-CL, not the session's — `send_repeater --verbatim` reads
        # `auto_content_length: !verbatim && rec.auto_content_length?`, and this has to agree
        # with it or the minimized request is not the request a verbatim send would produce.
        # Under verbatim a body param stops being a removal candidate, which is the honest
        # consequence: removing one requires reframing Content-Length, and verbatim is the
        # operator saying do not reframe. The session's own stored setting is untouched (the
        # apply-back below still writes `rec.auto_content_length?`).
        auto_cl = !verbatim && rec.auto_content_length?
        # Mirrors the TUI/CLI resolve: env-expand, then Content-Length resync only when
        # Auto-CL is on (the same gate that lets body params be removed at all). `verbatim`
        # drops the whole draft pass — no `$VAR` substitution and no `$`-refusal — exactly as
        # `--verbatim`/`expand_request: false` does on the send path.
        #
        # It does NOT drop the head's line terminators, which is what `t.to_slice` used to do:
        # `Minimize.run` hands this proc its head-LF working form, so a CRLF-stored session
        # went on the wire bare-LF — verbatim INVENTING the very desync primitive the flag
        # exists to preserve. `gori run repeater minimize --verbatim` fixed this on its side
        # in #556; this is the same restore, through the engine's own (idempotent) helper, so
        # the report's already-CRLF text round-trips through it unchanged. The BODY is byte
        # for byte either way — `restore_eol` is head-only.
        resolve = minimize_resolve(text, verbatim, evidence, auto_cl)
        # Minimize dials Fuzz::Sender directly (many capped probe sends) rather than through
        # Repeater::Plan, so it needs the project's host overrides threaded by hand — without
        # them this was the one repeater send path left resolving the target for real while
        # every other surface honoured the operator's pin (#367).
        # `evidence: verbatim` is the SEND-seam half of the flag the resolver above already
        # honours. `verbatim` means "the stored bytes ARE the message", and the resolver duly
        # stops expanding `$KEY` — but the session-binding pass lives one seam later, inside
        # `Fuzz::Sender`, and ran anyway. A repeater seeded from a capture whose body carries
        # `$id`/`$ne`/`$ref` therefore had a live session token spliced into every probe:
        # measured at 12 copies of the token across 6 sends of one `minimize_repeater
        # {verbatim: true}` call, with the tool reporting a clean minimization. See
        # `Fuzz::Sender#evidence?`.
        # Keep-alive — see the CLI twin in `cli/run/repeater_minimize.cr`. The three minimize
        # surfaces build the same stack, so they get the same transport.
        backend = Fuzz::CappedBackend.new(
          Fuzz::Sender.new(Fuzz::Origin.new(scheme, host, port), ob, rec.http2? && !rec.http3?,
            @verify_upstream, rec.sni.try { |v| Env.expand(v) }, timeout: 10.seconds,
            overrides: HostOverrides.load(store), evidence: verbatim || evidence,
            preserve_field_case: verbatim, # as a `--verbatim` send of the same tab
            # …and the tab's own TLS fingerprint (#844). A minimize is a SEND path — up to
            # SEND_CAP probes at the origin — so it has to dial the handshake the tab dials, or
            # every candidate is judged by an answer the tab will never get: an origin that
            # 403s a bare OpenSSL hello (which is the reason to set a preset at all) refuses
            # them uniformly, the bisection reads that as "every header is removable", and
            # `--apply` then rewrites the stored request from responses no real send produced.
            tls_preset: rec.tls_preset,
            keep_alive: true, idle_conns: 1, http3: rec.http3?),
          Repeater::Minimize::SEND_CAP)

        run_or_background(h, "minimize_repeater", "#{scheme}://#{host}:#{port}") do |cancel|
          minimize_run(id, rec, text, ob, backend, resolve, auto_cl, apply, include_sensitive, cancel)
        end
      end

      # The search and the apply-back, past every refusal: inline with the call's cancel
      # predicate, or on a `background:true` job's fiber with its stop.
      private def minimize_run(id : Int64, rec : Store::RepeaterRecord, text : String, ob : Outbound,
                               backend : Fuzz::CappedBackend, resolve : Proc(String, Bytes), auto_cl : Bool,
                               apply : Bool, include_sensitive : Bool, cancel : Proc(Bool)?) : Result
        # `Stop` polls the cancellation predicate immediately before every send, so a
        # cancelled call stops at the next candidate instead of riding SEND_CAP out at the
        # origin (#1103). This is the same token the TUI arms on pane close and `gori run
        # repeater minimize` arms on SIGINT — MCP was the third surface and the only one that
        # had no way to reach it.
        ob.halt = cancel # …and a budget wait (#1601)
        report = begin
          Repeater::Minimize.run(text, auto_cl: auto_cl, resolve: resolve, backend: backend,
            stop: Repeater::Minimize::Stop.new(cancel)) { }
        ensure
          backend.close # release the parked socket even if the run raises
        end

        applied = false
        # `!cancel` (the call's cancel, or a background job's stop_job) is the extra
        # condition, and it is NOT covered by `aborted`: a stop
        # during CALIBRATION aborts (nothing was verified), but a stop mid-search returns
        # `aborted: false` with the removals proven so far — and applying those would rewrite
        # the stored request under a caller who is owed no response and will never learn the
        # session changed. Every removal in `removed` is individually sound; a silent mutation
        # behind a client that walked away is not. The report is thrown away either way.
        #
        # This is the CLI twin's decision, spelled the same way: `cli/run/repeater_minimize.cr`
        # computes `apply && !interrupted_run && !report.aborted && …`, on the reasoning that a
        # destructive write is where a cancelled sweep parts company with a capped one. There
        # the operator is told `--apply` was skipped; here there is no one left to tell.
        changed = false
        if apply && !report.aborted && !report.removed.empty? && !cancel.try(&.call)
          # The run read `rec` once, at the call, and the write below puts every column back.
          # An edit (or a second minimize) that landed meanwhile — likely under
          # `background:true`, possible on any run — would be silently undone, and the stored
          # request replaced by one minimized from text that is no longer there. So the write
          # happens only if the row still holds what the run started from.
          changed = !repeater_unchanged?(rec, store.get_repeater(id))
          unless changed
            # ws_keep_key/ws_http_only/tls_preset for the reason the CLI twin gives:
            # update_repeater's SQL sets every one of those columns unconditionally and its
            # signature defaults them, so omitting one CLEARS a session that carried it.
            applied = store.update_repeater(id: id, target: rec.target,
              request: report.minimized_text.to_slice, http2: rec.http2?, http3: rec.http3?,
              auto_cl: rec.auto_content_length?, sni: rec.sni,
              ws_keep_key: rec.ws_keep_key?, ws_http_only: rec.ws_http_only?,
              tls_preset: rec.tls_preset)
          end
        end
        # The rewritten request is what a slot's refresh step sends, as with `update_repeater`.
        disarmed = applied ? disarm_slots_refreshing(id) : [] of String

        Result.new(JSON.build do |j|
          j.object do
            j.field "repeater_id", id
            # The number the operator reads off the sub-tab chip, beside the id this tool
            # takes — the same pair every repeater reply carries (see `repeater_tui_index`).
            repeater_tui_index(id).try { |n| j.field "tui_index", n }
            j.field "aborted", report.aborted
            j.field "note", report.note
            j.field "sends", report.sends
            j.field("removed") do
              j.array do
                report.removed.each do |r|
                  j.object { j.field "kind", r.kind.to_s.downcase; j.field "label", r.label }
                end
              end
            end
            j.field "removed_count", report.removed.size
            j.field "applied", applied
            j.field "apply_skipped", "repeater #{id} changed during the run (or was deleted); the minimized request was not saved" if changed
            # As `update_repeater` reports it: the minimized bytes are no longer the seed's.
            if applied && (fid = rec.flow_id)
              j.field "flow_id", fid
              j.field "derived_from_flow_note", Repeater::DraftMarkers.derived_from_flow_note(id, fid)
            end
            emit_auto_refresh_disarmed(j, disarmed)
            # The session's own credentials, masked as every other read of a stored request is.
            j.field "minimized_request", Serialize.redact_head(report.minimized_text, include_sensitive)
            Serialize.emit_sensitive_headers(j,
              Serialize.header_values_redacted?(include_sensitive, [report.minimized_text]))
          end
        end)
      end

      # Does `now` still hold every column the apply-back writes, as `rec` read them?
      private def repeater_unchanged?(rec : Store::RepeaterRecord, now : Store::RepeaterRecord?) : Bool
        return false unless now
        now.target == rec.target && now.request == rec.request && now.http2? == rec.http2? &&
          now.http3? == rec.http3? &&
          now.auto_content_length? == rec.auto_content_length? && now.sni == rec.sni &&
          now.ws_keep_key? == rec.ws_keep_key? && now.ws_http_only? == rec.ws_http_only? &&
          now.tls_preset == rec.tls_preset
      end

      # The validated {scheme, host, port} to minimize against, or a refusal Result. Split out
      # of minimize_repeater to keep it under the cyclomatic-complexity bar.
      private def minimize_target(id : Int64, rec : Store::RepeaterRecord, text : String,
                                  ob : Outbound) : {String, String, Int32} | Result
        if Repeater::WsEngine.replayable?(text)
          return err("repeater #{id} is a WebSocket handshake — minimize works on plain HTTP requests",
            "INVALID_ARGUMENT", field: "repeater_id")
        end
        # The TUI refuses this too (RepeaterView#minimize_refusal). A saved request holding
        # §fuzz§ markers is a TEMPLATE, not a request: minimizing it would send 250 requests
        # containing literal § bytes (garbage the origin answers uniformly, which then lets
        # real headers look removable) and apply:true would overwrite the marked-up template.
        unless Fuzz::Template.marker_regions(text).empty?
          return err("repeater #{id} contains §fuzz§ markers — remove them first, or use fuzz_start to sweep them",
            "INVALID_ARGUMENT", field: "repeater_id")
        end
        # The TUI refuses this too (repeater_view.cr#minimize_refusal). A saved request
        # holding a lone `%%%` line is SEVERAL requests: minimize reads it as one, strips
        # lines out of the operator's second request and reports them as removals from the
        # first — and apply:true then stores the remnant over the session. An agent calling
        # this would destroy the operator's group and be told it optimised it.
        if Repeater::Minimize.group_document?(text)
          return err("repeater #{id} holds a %%% separator — it is several requests, and minimize would read them as one (apply:true would store the remnant); split them into one session each",
            "INVALID_ARGUMENT", field: "repeater_id")
        end
        # Minimize dials `Fuzz::Sender` directly rather than through `Repeater::Plan`, by
        # design, so the builder's dial-tuple refusal never runs for it and this is the only
        # place that check can happen (#524). Checked BEFORE the target parse: an unresolved
        # `$HOST` survives `Env.expand` as the literal host, which would otherwise surface as
        # an unparseable-target error naming no variable at all.
        #
        # The REQUEST is no longer checked at all. A `$NAME` with no value is a literal string
        # on the wire everywhere now (see `Env::Escape`), so a captured OData `$filter`, a
        # Mongo `$where` or a GraphQL `$id` in a query string minimizes as authored. Only the
        # TARGET and SNI are refused — `$` is not a legal byte in a hostname, and a literal one
        # there comes back as an unparseable target or an out-of-scope block, naming the wrong
        # gate. The CLI and TUI minimize paths carry the same two checks.
        # `deferred: nil`, like every other dial tuple. The default suppresses a DECLARED binding
        # name on the argument that a later pass resolves it — true of a request body, false of a
        # target: `Env.expand` resolves a dial tuple with `resolve: Owns::Env` alone and nothing
        # re-scans it, so a `$BIND.HOST` here reaches DNS spelled `$BIND.HOST`.
        names = Env.unresolved(rec.target, deferred: nil) |
                (rec.sni.try { |s| Env.unresolved(s, deferred: nil) } || [] of String)
        unless names.empty?
          return err(env_unresolved_error(Env.token_list(names)), "INVALID_ARGUMENT", field: "repeater_id")
        end
        scheme, host, port = Repeater::FlowRequest.parse_target(Env.expand(rec.target))
        return err("could not determine a target host for repeater #{id}", "INVALID_ARGUMENT", field: "repeater_id") if host.empty?
        unless scheme.in?("http", "https")
          return err("unsupported target scheme '#{scheme}' (use http or https)", "INVALID_ARGUMENT", field: "repeater_id")
        end
        # A session saved as HTTP/3 is minimized over HTTP/3. `Fuzz::Sender` is dialled directly,
        # so the `Plan.build` refusal never runs: asked here, in the engine's words.
        if rec.http3? && (why = Repeater::H3Engine.plan_refusal(scheme))
          return err("repeater #{id}: #{why}", "INVALID_ARGUMENT", field: "repeater_id")
        end
        if gate = scope_refusal(ob, scheme, host, port, text)
          return gate
        end
        {scheme, host, port}
      end

      # The same two-layer gate the other active tools use, now expressed through the one
      # seam: the sandbox first — a hard containment gate allow_unscoped does NOT lift, and
      # the one answer that is right when it also falls outside the scope — then Layer 1's
      # allowlist, which allow_unscoped does lift and whose refusal carries the remedy. Last, the
      # excludes a waived Layer 1 no longer looks at: every candidate goes through
      # Fuzz::Sender's sweep gate, which holds them. The engine reports any of these as a
      # refusal too; this only lets minimize refuse with a precise message before it starts.
      private def scope_refusal(ob : Outbound, scheme : String, host : String, port : Int32, text : String) : Result?
        target = Outbound.request_target(text)
        reason = ob.send_block(scheme, host, target, port)
        unless reason
          sc = ob.check_request(scheme, host, target, port)
          return scope_blocked(sc, field: "repeater_id") if sc.blocked?
          reason = ob.sweep_block(scheme, host, target, port) || return
        end
        err("#{reason} — minimize refuses to send", "SCOPE_BLOCKED",
          field: "repeater_id", details: JSON.parse({"scope_decision" => Outbound.refusal_decision(reason)}.to_json))
      end

      # The tools/list schemas for the request-minimizer tools, kept beside the handlers that
      # implement them. `Tools#list` composes every one of these; the action gate is applied
      # here rather than around one long block, so a new write tool cannot be added on the
      # wrong side of it by landing in the wrong place in a 1,300-line method.
      private def list_minimize_tools(j : JSON::Builder) : Nil
        return unless @allow_actions

        tool j, "minimize_repeater",
          "Strip cosmetic headers, tracking-cookie crumbs and unused query/body params from a " \
          "saved repeater request while keeping the response within tolerance of a calibrated " \
          "baseline. ACTIVE: sends MANY real requests (capped at 250), scope-gated. Returns the " \
          "trimmed request and what was removed; apply:true also saves it back." do |s|
          s.field "repeater_id", intprop("repeater database id"), required: true
          s.field "apply", boolprop("write the minimized request back into the session (default false)")
          s.field "verbatim", boolprop("search with the stored bytes EXACTLY: no token expansion, bare-LF->CRLF promotion or Content-Length resync (body params stop being removal candidates). For a capture-seeded session whose stored $filter/$top is evidence, not a reference. Default false")
          s.field "allow_unscoped", boolprop("minimize outside (or without) a configured scope (default false)")
          s.field "include_sensitive", boolprop("show Authorization/Cookie/etc values in minimized_request instead of [REDACTED]")
          s.field "background", background_prop
        end
      end
    end
  end
end
