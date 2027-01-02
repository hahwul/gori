# `gori run repeater minimize` — strip the noise out of a saved repeater request while
# keeping the response essentially the same (Caido-"squash"-style). Drives the same
# `Repeater::Minimize` engine as the TUI's Space→M, so a CLI run and a TUI run produce the
# same trimmed request for the same session.
module Gori
  module CLI
    module Run
      private def self.cmd_repeater_minimize(args : Array(String)) : Nil
        proj = ProjectFlags.new
        insecure = false
        apply = false
        verbatim = false
        format = :text
        allow_unscoped = false
        slot : String? = nil

        positional = parse_args(args, "gori run repeater minimize") do |p|
          p.banner = "Usage: gori run repeater minimize <repeater-id> [options]\n\n" \
                     "Strip cosmetic headers, tracking-cookie crumbs, and unused query/body params\n" \
                     "from a saved repeater request, keeping the response within tolerance of a\n" \
                     "calibrated baseline. SENDS MANY REAL REQUESTS (capped at #{Repeater::Minimize::SEND_CAP}).\n" \
                     "Prints the trimmed request; pass --apply to also save it back to the session."
          project_options(p, proj, "read")
          p.on("--apply", "Write the minimized request back into the repeater session") { apply = true }
          p.on("--verbatim", "Send the stored bytes as-is: no token expansion ($ENV.KEY / $BIND.NAME / $GEN.UUID — bare syntax $KEY / $NAME — stay literal), no Content-Length resync (same meaning as `repeater send --verbatim`; body params stop being candidates because their framing could not be kept honest)") { verbatim = true }
          p.on("-k", "--insecure-upstream", "Do not verify the upstream TLS certificate") { insecure = true }
          p.on("--allow-unscoped", "Minimize even if the target is outside the project scope (Sandbox/exclude still apply)") { allow_unscoped = true }
          p.on("--slot=NAME", "Send as this SESSION SLOT — its header overlay, and its binding table for $BIND.NAME tokens (bare syntax: $NAME)") { |v| slot = v.strip }
          format_flag(p, [:text, :json], "Output: text (default) | json") { |f| format = f }
        end
        refresh_verify_upstream(!insecure)

        abort "gori run repeater minimize: too many arguments (expected one <repeater-id>, got: #{positional.join(" ")})" if positional.size > 1
        id_s = positional.first? || abort("gori run repeater minimize: <repeater-id> is required")
        id = id_value(id_s) || abort("gori run repeater minimize: invalid repeater id #{id_s.inspect}")

        # Resolved ONCE and reused by the `--apply` write below. `resolve_read_project` with no
        # --project/--db falls through to `registry.list.first`, and that list is sorted by
        # `Project#last_modified` — the newer of the db file's mtime and its write-ahead log's,
        # so it moves WHILE a peer session is writing rather than only when one closes and
        # checkpoints. The "most-recently-active" project can therefore change identity while
        # this command runs, and a minimize is minutes long (up to SEND_CAP real sends).
        # Re-resolving at apply time therefore let a peer's write steer the UPDATE into a
        # DIFFERENT project's `repeaters` row #id.
        project = resolve_read_project(proj.name, proj.db)
        store = open_store(project)
        # HostOverrides.load snapshots rows into memory, so it is safe to keep past the close.
        # Loaded from the SAME open that fetched `rec` rather than via cli_host_overrides,
        # which returns nil without an explicit --project/--db — a repeater session always
        # belongs to a resolved project, so the overrides must not depend on the flag.
        # `evidence`: an untouched flow seed is minimized as captured, its tokens literal (#1670).
        rec, host_overrides, evidence = begin
          r = store.get_repeater(id)
          {r, Gori::HostOverrides.load(store), r ? Repeater::DraftMarkers.evidence?(store, r) : false}
        ensure
          store.close
        end
        not_found_abort("gori run repeater minimize", "no repeater session ##{id}", format) unless rec
        activate_slot(slot, "gori run repeater minimize")
        outbound = project_outbound(project, allow_unscoped)

        text = String.new(rec.request)
        scheme, host, port = minimize_target_or_abort(id, rec, text, outbound)
        # Refused once, before the first candidate, as `Plan.build` refuses a send: an HTTP/3
        # session this binary or this target cannot run would otherwise fail every probe alike.
        if rec.http3? && (why = Repeater::H3Engine.plan_refusal(scheme))
          outbound.close
          abort "gori run repeater minimize: session ##{id}: #{why}"
        end
        # `--verbatim` means exactly what it means on `repeater send`: the stored bytes ARE
        # the message. So the resolver stops expanding AND stops re-framing, and `auto_cl`
        # goes off with it — which also takes body params out of the candidate set, because
        # removing one without re-lengthing the body would put a request on the wire whose
        # Content-Length disagreed with it for a reason the operator did not choose.
        # (`session_plan_options` folds the same two flags together the same way.)
        auto_cl = !verbatim && rec.auto_content_length?
        resolve = minimize_resolver(id, text, verbatim, auto_cl, evidence)
        # Fuzz::Sender applies the Outbound gate (Sandbox / exclude) at the socket seam;
        # CappedBackend bounds total sends. Same stack the TUI builds.
        # `evidence: verbatim` is the SEND-seam half of the same flag `resolve` honours just
        # above — see `Fuzz::Sender#evidence?`. Without it `--verbatim` stopped `$KEY`
        # expansion and then let the session-binding pass substitute a live token into the
        # captured body of every one of up to SEND_CAP probes.
        # Keep-alive: a minimize is a greedy bisection that fires up to SEND_CAP candidate
        # requests at ONE origin, one after another. It is sequential by construction, so
        # `idle_conns: 1` is the whole need — but sequential is exactly why the handshakes
        # dominated: nothing else was in flight to hide them behind.
        backend = Fuzz::CappedBackend.new(
          Fuzz::Sender.new(Fuzz::Origin.new(scheme, host, port), outbound, rec.http2? && !rec.http3?,
            !insecure, rec.sni.try { |v| Env.expand(v) }, timeout: 10.seconds,
            overrides: host_overrides, evidence: verbatim || evidence,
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

        # Ctrl-C, the same way `fuzz`/`mine`/`sequence`/`discover` take it (Run.install_interrupt_trap).
        # This was the last long ACTIVE sweep on this surface without it, and it is the one that
        # buffers hardest: a minimize is up to SEND_CAP real sends against one origin — minutes —
        # and NOTHING is printed until `report_repeater_minimize` at the very end, so a raw SIGINT
        # threw the whole run away, removals already proven and all. `Minimize::Stop` exists for
        # exactly this (the TUI wires it on pane close) and `Minimize.run` reads it immediately
        # before every send, returning the removals confirmed so far as a NON-aborted report — the
        # same partial-but-sound shape a SEND_CAP-capped run returns, so the interrupted path
        # prints the ordinary report. It does NOT take the `--apply` write with it; see the
        # `interrupted_run` guard below for why a destructive write is where this parts company
        # with `discover`.
        stop = Repeater::Minimize::Stop.new
        outbound.halt = -> { stop.stopped? } # …and a budget wait (#1601)
        interrupted = Run.install_interrupt_trap("minimize-interrupt",
          "interrupted — stopping after the probe in flight; reporting what was removed so far") { stop.stop }
        meter = STDERR.tty?
        report = begin
          Repeater::Minimize.run(text, auto_cl: auto_cl, resolve: resolve, backend: backend, stop: stop) do |progress|
            if meter
              STDERR.print "\r[minimize] #{progress.done}/#{progress.total} candidates"
              STDERR.flush
            end
          end
        ensure
          backend.close # release the parked socket even if the run raises
        end
        STDERR.print "\r\e[K" if meter
        outbound.close

        # `--apply` writes the minimized REQUEST back — and only that. `auto_cl` above folds in
        # `--verbatim`, which is a PER-SEND choice ("same meaning as `repeater send
        # --verbatim`", per its own help), so persisting it here turned one
        # `minimize --apply --verbatim` into a PERMANENT Auto-Content-Length OFF on the
        # session: `session_plan_options` reads `rec.auto_content_length?`, so every later
        # non-verbatim `repeater send <id>` — and the TUI — silently stopped resyncing
        # Content-Length after `$KEY` expansion, framing an expanded body under the stale
        # length. Confirmed on the binary (`auto_content_length` 1 → 0). The MCP twin already
        # writes the stored value and says so in a parenthetical (mcp/tools/minimize.cr); this
        # makes the two agree.
        #
        # The store also answers whether the write COMMITTED, and dropping that let a
        # busy/locked project print "saved back to session #N" — and report `"applied": true`
        # to a script — over a session still holding the un-minimized request. Same reason
        # `history delete`, `issues delete` and `project scope enable` all check theirs.
        applied = false
        # An INTERRUPTED run does not apply, and that is the one place this parts company with
        # `discover`, which saves the findings it had collected. Discover's write is ADDITIVE —
        # rows appear that were not there. `--apply` OVERWRITES the operator's stored request
        # with a partially-minimized one they never got to look at, and it would land under
        # `exit 130`: a destructive write reported with a failure status, so a scripted
        # `… || die` fires and the operator concludes nothing happened while session #id was
        # rewritten. Ctrl-C is the operator saying stop; the report still prints, so nothing is
        # lost but the write they can now choose to make.
        interrupted_run = interrupted.call
        withheld = report.withheld if apply
        wanted_apply = apply && !interrupted_run && report.applicable?
        STDERR.puts "gori run repeater minimize: --apply skipped, session ##{id} still holds the " \
                    "original request: #{CLI::Output.term_line(withheld)}" if withheld
        if apply && interrupted_run
          STDERR.puts "gori run repeater minimize: interrupted — --apply skipped, session ##{id} " \
                      "still holds the original request (the trimmed request is on STDOUT)"
        end
        if wanted_apply
          w = open_store(project)
          begin
            # EVERY column `update_repeater` writes comes off the stored row. Its SQL sets
            # ws_keep_key, ws_http_only and tls_preset unconditionally and its signature
            # defaults all three, so omitting one CLEARS it — and a session can hold either WS
            # flag with a request that is not a WebSocket upgrade (`repeater create
            # --ws-http-only -f plain.txt`), which is exactly the shape
            # `minimize_target_or_abort` lets through. `tls_preset` joined the list in #844
            # and would otherwise make `--apply` silently drop the tab's fingerprint; `http3`
            # (#825) would turn an HTTP/3 session into an HTTP/1.1 one.
            applied = w.update_repeater(id: id, target: rec.target, request: report.minimized_text.to_slice,
              http2: rec.http2?, auto_cl: rec.auto_content_length?, sni: rec.sni,
              ws_keep_key: rec.ws_keep_key?, ws_http_only: rec.ws_http_only?,
              tls_preset: rec.tls_preset, http3: rec.http3?,
              # Only over the request the search started from: an edit made meanwhile is not
              # written over by one trimmed from text that is no longer there (MCP checks it too).
              expected: rec)
            kept = applied ? nil : minimize_not_applied(w, rec)
          ensure
            w.close
          end
          if applied && (fid = rec.flow_id)
            STDERR.puts "gori run repeater minimize: note: #{Repeater::DraftMarkers.derived_from_flow_note(id, fid)}"
          end
          STDERR.puts "gori run repeater minimize: --apply did NOT commit: #{kept}" if kept
        end
        # The report is rendered through the SAME resolver the search used, so the request
        # shown is the request that was tested. It used to print `minimized_text` raw — the
        # SOURCE form — which on a session holding a captured `$where`/CL-22 body printed a
        # 2-byte body under a Content-Length of 22: neither what went on the wire during the
        # search nor what a later `repeater send` would produce. `--apply` still stores the
        # source form (that is what the session row holds, and re-resolving it on every send
        # is the point of storing it).
        report_repeater_minimize(id, report, format, applied, resolve, interrupted_run)
        # LAST, after the report: `--slot NAME` whose overlay resolved to nothing means the
        # calibration AND every candidate probe carried `$SESSION` itself instead of a session,
        # so the whole search judged "same response" against an ANONYMOUS baseline — under which
        # a header the session-bearing request needs looks removable, and `--apply` writes that
        # trimmed request back over the operator's. Same drain, same sentence, as fuzz/discover.
        report_unbound_slot_overlay("gori run repeater minimize")
        report_unresolved_bind("gori run repeater minimize", report.sent_as_text)
        # Before the `report.aborted` check below, for the reason `Run.report_interrupted`
        # records: a run cut short has not demonstrated that calibration failed, so falling
        # through would print a diagnosis of the wrong cause. A refused `--apply` has already
        # said so on STDERR just above, and 130 is non-zero, so a `… || die` still fires.
        Run.report_interrupted(report.removed.size, "candidate", "removed") if interrupted_run
        # A refused `--apply` is a failed mutation, so it must not exit 0 — but the report is
        # printed first either way: the search already spent real sends, and throwing its
        # result away would cost the operator the run as well as the write.
        exit 1 if report.aborted || withheld || (wanted_apply && !applied)
      end

      # The editor-text → wire-bytes step `Minimize` sends through, and the ONE thing
      # `--verbatim` changes about this command.
      #
      # Draft (default): mirrors the TUI's resolve — env-expand, then a Content-Length resync
      # only when the session has Auto-CL on (the same gate that lets body params be removed
      # at all). VERBATIM: neither, because the operator has said the stored bytes ARE the
      # message — `repeater send --verbatim` means exactly this, and without it a session
      # holding a capture was either refused outright or minimized against bytes that differ
      # from what a later send would put on the wire.
      #
      # `Minimize.run` hands this proc the request LF-NORMALIZED (its text helpers are written
      # against that form) and restores the operator's terminator only on the REPORT.
      # `Env.expand_wire` re-terminates the head with CRLF, so the draft path never noticed; a
      # verbatim resolver that simply took the bytes would have put a CRLF-stored session on
      # the wire bare-LF, inventing the very desync primitive the flag exists to preserve.
      private def self.minimize_resolver(id : Int64, text : String, verbatim : Bool,
                                         auto_cl : Bool, evidence : Bool = false) : Proc(String, Bytes)
        # HEAD only, and the same question `Minimize.run` asks: a CRLF pair inside a multipart
        # body says nothing about how the operator terminated their header lines, and reading
        # it as if it did would re-terminate an LF-headed session on the way out.
        stored_crlf = Repeater::Minimize.head_crlf?(text)
        # The one case that restore cannot carry: a head whose lines DISAGREE (some CRLF, some
        # bare LF) is itself a smuggling shape, and minimize's LF round-trip flattens it to
        # all-CRLF. Nothing here can undo that — the algorithm rebuilds the head — so say it
        # rather than let `--verbatim` imply a byte-exactness it is not delivering.
        if verbatim && stored_crlf && mixed_line_endings?(text)
          STDERR.puts "gori run repeater minimize: session ##{id}'s head mixes CRLF and bare-LF " \
                      "line endings; minimize rebuilds the head, so every line is sent CRLF-terminated. " \
                      "Use `gori run repeater send #{id} --verbatim` for a byte-exact replay."
        end
        ->(t : String) do
          if verbatim
            stored_crlf ? restore_head_crlf(t) : t.to_slice
          else
            # Evidence owes the wire its CRLF and nothing else, as the TUI minimize resolves it.
            raw = evidence ? Env.normalize_wire(t) : Env.expand_wire(t)
            auto_cl ? Repeater::FlowRequest.resync_content_length(raw) : raw
          end
        end
      end

      # Put CRLF terminators back on the HEAD of a `Minimize` working text, leaving the body
      # byte-exact. The same split, and the same reason, as `Env.expand_wire`'s: in the head a
      # 0x0A is a line ending, in the body it is a byte.
      #
      # Needed because `Minimize` hands its `resolve` proc two different forms — the
      # head-LF-normalized working text during the search, and `restore_eol`'s already-CRLF
      # text in the report — so the step has to be idempotent. It is: `Env.normalize_crlf`
      # never emits `\r\r\n`, which is why `Minimize.restore_eol` can be reused verbatim here.
      #
      # It used to whole-string `gsub("\r\n", "\n")` first, to undo `restore_eol`'s blanket
      # `gsub("\n", "\r\n")` over the BODY. `Minimize` no longer touches the body at all, so
      # that pre-pass is not merely unnecessary — it would now flatten a multipart body's own
      # CRLF boundaries on the way to the wire.
      private def self.restore_head_crlf(text : String) : Bytes
        Repeater::Minimize.restore_eol(text, true).to_slice
      end

      # Does the HEAD carry both CRLF- and bare-LF-terminated lines? Head only: a raw 0x0A in
      # a body is a byte, not a line ending (`Env.expand_wire` splits on the same boundary and
      # for the same reason), and judging the whole request would flag every binary body.
      private def self.mixed_line_endings?(text : String) : Bool
        head = String.new(text.to_slice[0...Env.head_body_boundary(text.to_slice)])
        crlf = false
        lf = false
        pos = 0
        while nl = head.index('\n', pos)
          (nl > 0 && head[nl - 1] == '\r') ? (crlf = true) : (lf = true)
          pos = nl + 1
        end
        crlf && lf
      end

      # Why `--apply` left the row alone, when `update_repeater` answered false. The search took
      # seconds: a peer may have edited the session or closed it meanwhile.
      def self.minimize_not_applied(store : Store, rec : Store::RepeaterRecord) : String
        now = store.get_repeater(rec.id)
        return "session ##{rec.id} was deleted during the search" unless now
        return "session ##{rec.id} was edited during the search, and keeps that edit" if now.request_side != rec.request_side
        "project busy; session ##{rec.id} still holds the original request"
      end

      # The validated {scheme, host, port} to minimize against, or an abort. Split out of
      # cmd_repeater_minimize to keep it under the cyclomatic-complexity bar.
      private def self.minimize_target_or_abort(id : Int64, rec : Store::RepeaterRecord,
                                                text : String,
                                                outbound : Gori::Outbound) : {String, String, Int32}
        if Repeater::WsEngine.replayable?(text)
          abort "gori run repeater minimize: session ##{id} is a WebSocket handshake — minimize works on plain HTTP requests"
        end
        # The TUI refuses this too (RepeaterView#minimize_refusal). A saved request holding
        # §fuzz§ markers is a TEMPLATE, not a request: minimizing it would send 250 requests
        # containing literal § bytes (garbage the origin answers uniformly, which then lets
        # real headers look removable) and --apply would overwrite the user's marked-up
        # template with the mangled result.
        unless Fuzz::Template.marker_regions(text).empty?
          abort "gori run repeater minimize: session ##{id} contains §fuzz§ markers — remove them first, or use `gori run fuzz` to sweep them"
        end
        # The TUI refuses this too (RepeaterView#minimize_refusal). An old `%%%` session is
        # SEVERAL requests: read as one, minimize strips lines out of the second and --apply
        # then stores the remnant over the session.
        if Repeater::LegacyGroup.group?(text)
          abort "gori run repeater minimize: session ##{id} holds several requests separated by %%%, and minimize would read them as one (--apply would store the remnant); save each one as its own session"
        end
        # Minimize dials `Fuzz::Sender` directly rather than through `Repeater::Plan`, by
        # design, so the builder's dial-tuple refusal never runs for it and this is the only
        # place that check can happen (#524). Checked BEFORE the target parse: an unresolved
        # `$HOST` survives `Env.expand` as the literal host, which would otherwise surface as
        # an unparseable-target abort naming no variable at all.
        #
        # The REQUEST is no longer checked at all. A `$NAME` with no value is a literal string
        # on the wire everywhere now (see `Env::Escape`), so a captured OData `$filter`, a
        # Mongo `$where` or a GraphQL `$id` in a query string minimizes as authored. Only the
        # TARGET and SNI are refused — `$` is not a legal byte in a hostname, and a literal one
        # there comes back as an unparseable target or an out-of-scope block, naming the wrong
        # gate. The MCP and TUI minimize paths carry the same two checks.
        # `deferred: nil`, like every other dial tuple. The default suppresses a DECLARED binding
        # name on the argument that a later pass resolves it — true of a request body, false of a
        # target: `Env.expand` resolves a dial tuple with `resolve: Owns::Env` alone and nothing
        # re-scans it, so a `$BIND.HOST` here reaches DNS spelled `$BIND.HOST`.
        names = Env.unresolved(rec.target, deferred: nil) |
                (rec.sni.try { |s| Env.unresolved(s, deferred: nil) } || [] of String)
        unless names.empty?
          abort "gori run repeater minimize: " +
                env_unresolved_error(Env.token_list(names), " for session ##{id}")
        end
        scheme, host, port = Repeater::FlowRequest.parse_target(Env.expand(rec.target))
        abort "gori run repeater minimize: could not determine a target host for session ##{id}" if host.empty?
        abort "gori run repeater minimize: unsupported target scheme #{scheme.inspect} (use http:// or https://)" unless scheme.in?("http", "https")
        target = Gori::Outbound.request_target(text)
        # Layer 1 (include list): the configured project scope, waivable with --allow-unscoped —
        # mirrors fuzz/mine/sequence and MCP minimize's scope_refusal (#406).
        verdict = outbound.check_request(scheme, host, target, port)
        if verdict.blocked?
          scope_abort("gori run repeater minimize", "#{host} is out of the project scope — #{Gori::Outbound.remedy(verdict, "--allow-unscoped")}")
        end
        # Layer 2 (Sandbox / exclude): applies even under --allow-unscoped, in the sweep form every
        # candidate send is held to (Fuzz::Sender), so an excluded target is refused up front.
        if reason = outbound.sweep_block(scheme, host, target, port)
          scope_abort("gori run repeater minimize", reason)
        end
        {scheme, host, port}
      end

      # `resolve` is the SAME proc the search sent through, so `minimized_request` is the
      # request that was actually tested rather than the pre-resolution source text.
      #
      # `applied` is the OUTCOME of the write, not the `--apply` flag: the caller already
      # folded in "aborted", "nothing removed" AND "the store committed it", so re-deriving
      # the first two here would report a refused write as a successful one.
      private def self.report_repeater_minimize(id : Int64, report : Repeater::Minimize::Report,
                                                format : Symbol, applied : Bool,
                                                resolve : Proc(String, Bytes),
                                                interrupted : Bool = false) : Nil
        wire = resolve.call(report.minimized_text)
        if format == :json
          puts(JSON.build do |j|
            j.object do
              j.field "repeater_id", id
              j.field "aborted", report.aborted
              # `aborted` means CALIBRATION failed and the request was left untouched; a run cut
              # short is a different thing and reports `aborted: false` with a real `removed`
              # list, so without this field a truncated run is byte-for-byte the shape of a
              # complete one. A consumer that redirects STDOUT and parses the file — the common
              # pattern, since the exit code is easy to drop once the JSON parses — had only the
              # free-text `note` to string-match on.
              j.field "interrupted", interrupted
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
              j.field "sent_as_text", report.sent_as_text unless report.sent_as_text.empty?
              # The RESOLVED wire, plus the source form the session stores, because they are
              # different questions and the operator needs both: the first is what was sent,
              # the second is what `--apply` writes back and what a later send re-resolves.
              # `scrub` for the same reason the repeater's `head` field does it — a minimized
              # request can carry a binary body, and JSON cannot hold an 8-bit octet.
              j.field "minimized_request", String.new(wire).scrub
              unless String.new(wire).valid_encoding?
                j.field "minimized_request_lossy", true
                j.field "minimized_request_base64", Base64.strict_encode(wire)
              end
              j.field "minimized_source", report.minimized_text.scrub
            end
          end)
          return
        end
        # `report.note` already ends in the send count (every one of `Minimize`'s three notes
        # states it, because that note is the whole sentence the TUI notification prints), so
        # appending it here read `minimized: removed 2 cookies, 3 params (8 sends) · 8 sends`.
        # The JSON form keeps its own `sends` field — a script should not have to parse prose.
        STDERR.puts report.note
        # The labels and the wire are the TARGET's bytes (a cookie name, a header value). On a
        # live terminal they are badged like every other captured text view; piped, the wire
        # stays byte-exact — the same split `gori run decoder` draws.
        report.removed.each { |r| STDERR.puts "  - [#{r.kind.to_s.downcase}] #{CLI::Output.term_line(r.label)}" }
        STDERR.puts "saved back to session ##{id}" if applied
        if STDOUT.tty?
          CLI::Output.write_value(STDOUT, CLI::Output.term_safe_multiline(String.new(wire)), true)
        else
          CLI::Output.write_value(STDOUT, wire, false)
        end
      end
    end
  end
end
