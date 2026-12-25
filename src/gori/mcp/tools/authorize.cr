require "json"
require "../../authorize/plan"
require "../../scope"
require "../../plural"

module Gori
  module MCP
    class Tools
      # --- authorize (broken access control, async job model) ------------------
      #
      # The MCP adapter for `Authorize::Plan` — one of the three surfaces AGENTS.md §2
      # requires for every tool. Everything that decides WHAT runs (resolving flow ids and a
      # QL query to flows, loading the project's identities, the skip rules, the Layer-1
      # verdict, the engine, the send loop) lives in the seam; what is left here is exactly
      # what is MCP's own: argument shapes, the job registry, the JSON a model reads, and
      # resolving `allow_unscoped` into an `Outbound.agent` — the STRICT Layer-1 gate, because
      # nobody eyeballed this target (DESIGN.md §7).
      #
      # The job model (start → status/results → stop) rather than a synchronous call, because
      # all four other active-sending MCP tools are jobs and an authorize run is the longest
      # of them: it dials a FRESH connection per identity on purpose (`Engine.live`), so a
      # ten-flow selection under three identities is thirty handshakes.

      AUTHORIZE_QUERY_LIMIT = PageLimit.new(Authorize::Plan::DEFAULT_LIMIT, AUTHORIZE_MAX_FLOWS)

      @[Tool("authorize_start", gated: true, agent_action: true, env_refresh: true,
        requires: ["authorize_status", "authorize_results", "authorize_stop", "ql_reference"], permission: "send", feature: "authorize")]
      private def authorize_start(h) : Result
        allow_unscoped = bool_arg(h, "allow_unscoped", false)
        ob = outbound(allow_unscoped)
        plan = build_authorize_plan(h, ob)
        return plan if plan.is_a?(Result)
        # The run's size is `flows × identities`, and both halves are caller-supplied — a
        # 500-row query under four identities is two thousand requests on a target from one
        # tool call. Refused up front (naming both factors) rather than truncated: a silently
        # shortened selection would report "enforced" for flows it never sent.
        if plan.send_bound > AUTHORIZE_MAX_SENDS
          return err("this selection could send #{plan.send_bound} requests " \
                     "(#{plan.targets.size} flows × #{plan.identities.size} identities, plus one per GET), over the " \
                     "#{AUTHORIZE_MAX_SENDS} cap — narrow 'query', lower 'limit', or name fewer flow_ids",
            "INVALID_ARGUMENT", field: "limit")
        end
        @job_seq += 1
        id = "az_#{@job_seq}"
        audit = JobAudit.new(authorize_audit_target(plan), nil, 1,
          plan.total_sends.to_i64, Time.utc.to_unix_ms)
        ajob = AuthorizeJob.new(id, plan, audit, @db_path)
        evict_finished_jobs(@authorize_jobs)
        # Follow the registry the eviction just trimmed — a note for a job nobody can look up
        # any more is a leak, and this map has no size bound of its own.
        @authorize_unbound.select! { |jid, _| @authorize_jobs.has_key?(jid) }
        @authorize_jobs[id] = ajob
        Log.info { "authorize_start #{id} flows=#{plan.targets.size} identities=#{plan.identities.size} sends=#{plan.total_sends} skipped=#{plan.skipped.size}" }
        spawn(name: "mcp-authorize-#{id}") { run_authorize_job(ajob) }
        Result.new(JSON.build do |j|
          j.object do
            j.field "job_id", id
            j.field "status", "running"
            j.field "requests", plan.targets.size
            j.field "sends_planned", plan.total_sends
            emit_authorize_identities(j, ajob)
            j.field("hosts") { j.array { authorize_hosts(plan).each { |hst| j.string Serialize.text(hst) } } }
            # Which Layer-1 gate this run is under, stated at start rather than implied by an
            # absent refusal: `allowlist` means an unscoped host was already dropped from the
            # selection (and named in `skipped`), `waived` means the caller took that off.
            j.field "scope_gate", allow_unscoped ? "waived" : "allowlist"
            # The query filled `limit`: matching flows past it were not looked at.
            j.field "query_capped", true if plan.query_capped?
            emit_authorize_skipped(j, plan.skipped)
          end
        end)
      end

      # The whole run on one fiber. `Plan#run` owns the loop (stop polled between requests AND
      # handed to the engine so it is polled between identities); this only accumulates.
      # Identities whose `$NAME` went out LITERALLY, by job id — the drain of
      # `Env.take_unbound_overlay`, held until `authorize_status` / `authorize_results` renders
      # it. It cannot live on `AuthorizeJob` and be read where the CLI reads it (the CLI's run
      # IS its summary; here the summary is a later tool call), and it must not be re-derived at
      # read time: the record is drained once, by the surface that ends the run.
      #
      # Keyed rather than a single field because two jobs can be in flight. The drain itself is
      # process-global, so a concurrent `send_request` under a slot could have its names land on
      # this job's summary instead — the pair carries the SLOT NAME, so the sentence still names
      # the identity to fix, and reporting it on the wrong summary is strictly better than the
      # nothing this said before.
      @authorize_unbound = {} of String => String

      private def run_authorize_job(ajob : AuthorizeJob) : Nil
        ajob.plan.run(-> { ajob.stop_requested? }, ->(detail : Store::FlowDetail, ex : Exception) {
          record_authorize_failure(ajob, detail, ex)
        }) do |_, target|
          apply_authorize_target(ajob, target)
        end
        # A drain rescue may already have failed the job; a clean loop must not revert that
        # (the same rule `terminal_status` states for the event-driven siblings).
        unless ajob.status == :error
          ajob.status = ajob.stop_requested? ? :stopped : :done
        end
        ajob.ended_at_ms = Time.utc.to_unix_ms
      rescue ex
        Log.error(exception: ex) { "authorize job #{ajob.id} crashed" }
        ajob.status = :error
        ajob.error_msg ||= ex.message || "internal authorize job error"
      ensure
        # In the `ensure`, so a crashed or stopped run reports it too: a job that died halfway
        # still sent the identities it sent, and "the overlay resolved to nothing" is the fact
        # that decides whether the rows it did produce mean anything.
        if note = CLI::Run.unbound_overlay_note(Env.take_unbound_overlay)
          @authorize_unbound[ajob.id] = note
        end
        finalize_job(ajob)
      end

      private def apply_authorize_target(ajob : AuthorizeJob, target : Authorize::Target) : Nil
        ajob.replayed += 1
        ajob.sent += target.sent_count
        ajob.errors += target.trials.count { |t| t.meta.errored? && !t.not_asked? }
        ajob.blocked += target.blocked
        ajob.blocked_reason ||= target.blocked_reason
        ajob.fully_blocked += 1 if target.fully_blocked?
        if target.unanswered?
          ajob.unanswered += 1
          ajob.baseline_only_answered += 1 if target.baseline_only_answered?
          ajob.unanswered_reason ||= target.trials.each.compact_map(&.summary.error).first?
        elsif target.baseline_denied?
          ajob.baseline_denied += 1
        elsif !target.fully_blocked?
          ajob.untried += target.compared.count(&.verdict.error?)
        end
        ajob.bypasses += target.same_count
        ajob.reviews += target.compared.count(&.verdict.review?)
        ajob.untested += target.untested_count
        ajob.signed_out.add(target)
        # Stored for the life of the job, and no payload reads the request or body bytes: the
        # counts above were taken from the full target, the stored one keeps only the head.
        stored = target.without_bytes
        ajob.bypassed << stored if target.same_count > 0
        if ajob.results.size < AUTHORIZE_MAX_STORED
          ajob.results << stored
        else
          ajob.truncated = true
        end
      rescue ex
        Log.error(exception: ex) { "authorize job #{ajob.id} drain error" }
        ajob.status = :error if ajob.status == :running
        ajob.error_msg ||= ex.message || "internal authorize drain error"
      end

      # One flow that could not be replayed at all. NOT a job failure: the run goes on and the
      # count travels in every payload, because a selection that quietly shrank and one that
      # was fully replayed must not read the same.
      private def record_authorize_failure(ajob : AuthorizeJob, detail : Store::FlowDetail,
                                           ex : Exception) : Nil
        ajob.failed += 1
        msg = ex.message || ex.class.name
        Log.warn { "authorize job #{ajob.id} could not replay flow #{detail.row.id}: #{msg}" }
        ajob.failures << {detail.row.id, detail.row.url, msg} if ajob.failures.size < AUTHORIZE_MAX_STORED
      end

      # The flows a run reached and could not replay. Always emitted (an empty array when there
      # were none), the same contract `emit_authorize_skipped` states for the same reason, and
      # held to the reply budget the same way (`failed_unshown_ids`).
      private def emit_authorize_failures(j : JSON::Builder, ajob : AuthorizeJob, used : Int32) : Nil
        j.field "failed_count", ajob.failed
        parts = fit_rows(ajob.failures, used) do |rj, (flow_id, url, msg), _|
          {flow_id: flow_id, url: Serialize.text(url), error: Serialize.text(msg)}.to_json(rj)
        end
        j.field("failed") { raw_rows(j, parts) }
        j.field "failed_unshown_ids", ajob.failures[parts.size..].map(&.[0]) if parts.size < ajob.failures.size
      end

      @[Tool("authorize_status", gated: true, read_only: true, permission: "send", feature: "authorize")]
      private def authorize_status(h) : Result
        ajob = lookup_job(h, @authorize_jobs, "authorize", "status", missing_field: "job_id")
        return ajob if ajob.is_a?(Result)
        wait_for_job(ajob, h)
        Result.new(JSON.build do |j|
          j.object do
            j.field "job_id", ajob.id
            j.field "status", ajob.status.to_s
            j.field "requests_total", ajob.plan.targets.size
            j.field "requests_replayed", ajob.replayed
            # Minus the flows that could not be replayed at all: they are not still coming,
            # and a `remaining` that never reaches zero reads as a job that never finished.
            j.field "requests_remaining", {0, ajob.plan.targets.size - ajob.replayed - ajob.failed}.max
            j.field "sends_planned", ajob.plan.total_sends
            j.field "sent", ajob.sent
            j.field "errors", ajob.errors
            # Refused before the socket (Sandbox / an EXCLUDE rule), NOT counted as a finding.
            # Reported separately from `errors` because a caller cannot act on a number that
            # mixes "the target timed out" with "gori never sent this".
            j.field "blocked", ajob.blocked
            j.field "blocked_reason", Serialize.text(ajob.blocked_reason)
            emit_authorize_headline(j, ajob)
            emit_authorize_identities(j, ajob)
            j.field "results_truncated", ajob.truncated?
            j.field "job_complete", ajob.status != :running
            j.field "incomplete_reason", incomplete_reason(ajob.status)
            j.field "error", Serialize.text(ajob.error_msg)
            used = emit_authorize_skipped(j, ajob.plan.skipped)
            emit_authorize_failures(j, ajob, used)
            emit_audit(j, ajob.audit, ajob.ended_at_ms)
          end
        end)
      end

      AUTHORIZE_RESULTS_LIMIT = PageLimit.new(50, 500)

      # The verdicts, per replayed request. The headline fields come FIRST and are computed
      # over the whole job, never over the page: a bypass on request 40 must not be invisible
      # to a caller who read page 1 and stopped.
      @[Tool("authorize_results", gated: true, read_only: true, permission: "send", feature: "authorize")]
      private def authorize_results(h) : Result
        ajob = lookup_job(h, @authorize_jobs, "authorize", "results", missing_field: "job_id")
        return ajob if ajob.is_a?(Result)
        pg = page_args(h, AUTHORIZE_RESULTS_LIMIT)
        wait_for_job(ajob, h)
        page = ajob.results[pg.offset, pg.limit]? || [] of Authorize::Target
        # `bypasses` is never paged, so it spends the reply budget FIRST and `results` gets
        # what is left (#1649). The bypasses that do not fit go out as flow ids: every one is
        # still named, and its detail is a `results` row with `bypass:true`.
        bypasses = fit_rows(ajob.bypassed) { |rj, t, _| authorize_bypass_json(rj, t) }
        unshown = ajob.bypassed[bypasses.size..].map(&.flow_id)
        used = bypasses.sum(&.bytesize)
        parts = fit_rows(page, used) { |rj, t, _| authorize_target_json(rj, t) }
        used += parts.sum(&.bytesize)
        cut = parts.size < page.size
        page = page.first(parts.size)
        Result.new(JSON.build do |j|
          j.object do
            emit_authorize_headline(j, ajob)
            emit_authorize_identities(j, ajob)
            j.field("bypasses") { raw_rows(j, bypasses) }
            j.field "bypasses_unshown_ids", unshown unless unshown.empty?
            j.field("results") { raw_rows(j, parts) }
            # The send-level failure total, here as well as in `authorize_status`: a caller
            # that jumps straight to the verdicts should not have to make a second call to
            # learn how many of the sends behind them never got an answer.
            j.field "errors", ajob.errors
            j.field "blocked", ajob.blocked
            emit_page(j, pg, page.size, cut: cut)
            j.field "total_available", ajob.results.size
            j.field "page_complete", pg.offset + page.size >= ajob.results.size
            emit_more(j, pg.offset + page.size < ajob.results.size, pg.offset + page.size, live: ajob.status == :running)
            j.field "job_complete", ajob.status != :running
            j.field "incomplete_reason", incomplete_reason(ajob.status)
            j.field "results_truncated", ajob.truncated?
            j.field "error", Serialize.text(ajob.error_msg)
            used = emit_authorize_skipped(j, ajob.plan.skipped, used)
            emit_authorize_failures(j, ajob, used)
          end
        end)
      end

      @[Tool("authorize_stop", gated: true, agent_action: true, permission: "send", feature: "authorize")]
      private def authorize_stop(h) : Result
        ajob = lookup_job(h, @authorize_jobs, "authorize", "stop", missing_field: "job_id")
        return ajob if ajob.is_a?(Result)
        stop_and_report(ajob)
      end

      # --- the finding ---------------------------------------------------------

      # THE answer this tool exists to give, in the first fields of every status/results
      # payload. A model reading JSON must not have to derive "broken access control" by
      # cross-referencing per-trial verdicts against which identity it thinks is privileged:
      # `access_control` names the outcome in one token and `summary` says it in a sentence.
      #
      # `nothing_sent` is its own outcome and not a quiet "enforced" (DESIGN.md §7): a run the
      # gate refused before the socket, or one whose every selected flow was skipped, is not a
      # clean bill of health — reporting it as "no identity matched the baseline" would claim a
      # result for traffic that never left.
      private def emit_authorize_headline(j : JSON::Builder, ajob : AuthorizeJob) : Nil
        verdict = authorize_verdict(ajob)
        j.field "access_control", verdict
        j.field "bypass", verdict == "BYPASS"
        j.field "bypass_count", ajob.bypasses
        j.field "review_count", ajob.reviews
        # Identity checks that were never sent: `enforced` does not cover them.
        j.field "not_tested_count", ajob.untested + ajob.plan.left_out.size
        # In the HEADLINE, beside the two counts a caller acts on, and not only in
        # `authorize_status`: a request whose every send failed contributes to neither of
        # them, so a caller that read `authorize_results` alone had no field at all saying
        # part of its selection produced nothing.
        j.field "unanswered_count", ajob.unanswered
        # Beside it, and for the same reason: a request whose baseline was refused compared
        # nothing either, and its rows are `review` with no stated cause. See
        # `Authorize::Target#baseline_denied?`.
        j.field "baseline_denied_count", ajob.baseline_denied
        # In the HEADLINE for the same reason `unanswered_count` is, and it is the stronger
        # claim of the two: an identity whose `$SESSION` never resolved was sent
        # UNAUTHENTICATED, so a `verdict` of `enforced` over it is a statement about anonymous
        # traffic. Absent when every reference resolved — a bound run reads exactly as before.
        if note = @authorize_unbound[ajob.id]?
          j.field "unbound_overlay_warning", note
        end
        summary = authorize_summary(ajob, verdict)
        left_out = ajob.plan.left_out.map(&.name).join(", ")
        # On every verdict: a result about the identities that took part is not one about the rest.
        summary = "#{summary.rchop('.')}. Not tested: #{Serialize.text(left_out)} (no id in 'object_ids')" unless left_out.empty?
        if note = ajob.signed_out.note
          summary = "#{summary.rchop('.')}. #{Serialize.text(note)}"
        end
        j.field "summary", summary
      end

      # `unanswered` is the third refusal to call a run clean, and it sits AFTER the finding
      # arms on purpose: a job where nine requests compared fine and the tenth timed out has
      # a real verdict, and `unanswered_count` carries the tenth. Only when the requests that
      # produced nothing account for the WHOLE run is there no verdict to give — and the word
      # for that is not `enforced`, which is what this returned before: `bypasses` and
      # `reviews` are both zero when every send failed, so a target that answered nothing came
      # back as "access control appears enforced".
      private def authorize_verdict(ajob : AuthorizeJob) : String
        return "nothing_sent" if ajob.replayed.zero?
        return "nothing_sent" if ajob.fully_blocked == ajob.replayed
        return "BYPASS" if ajob.bypasses > 0
        # An identity whose send failed was not held off by anything: `enforced` cannot speak for it.
        return "review" if ajob.reviews > 0 || ajob.untried > 0
        return "error" if ajob.unanswered > 0 && ajob.unanswered + ajob.fully_blocked == ajob.replayed
        "enforced"
      end

      private def authorize_summary(ajob : AuthorizeJob, verdict : String) : String
        case verdict
        when "nothing_sent" then authorize_nothing_sent_summary(ajob)
        when "error"
          why = ajob.unanswered_reason
          why = why ? " (#{Serialize.text(why)})" : ""
          if ajob.baseline_only_answered == ajob.unanswered
            "the baseline answered but every other identity's send failed for #{ajob.unanswered} of " \
            "#{Gori.plural(ajob.replayed, "request")} replayed#{why}. Nothing was compared, so this " \
            "is NOT evidence that access control works — check why those identities' requests fail and re-run"
          else
            "nothing came back — every send failed for #{ajob.unanswered} of " \
            "#{Gori.plural(ajob.replayed, "request")} replayed#{why}. Nothing was compared, so this is NOT " \
            "evidence that access control works — check the host is reachable from here and re-run"
          end
        when "BYPASS"
          if ajob.plan.object_test
            return "BROKEN ACCESS CONTROL: #{Gori.plural(ajob.bypasses, "request")} for another identity's " \
                   "object id got that object. Confirm the identity is not meant to see it, then raise it."
          end
          "BROKEN ACCESS CONTROL: #{ajob.bypasses} identity result#{ajob.bypasses == 1 ? "" : "s"} across " \
          "#{Gori.plural(ajob.bypassed.size, "request")} " \
          "matched the baseline response — a non-baseline identity was served the same resource. " \
          "Confirm the identity is genuinely lower-privilege, then raise it."
        when "review"
          authorize_review_summary(ajob)
        else
          # The requests that answered NOTHING are named right here rather than left to a
          # count further down the payload: "enforced" is a claim about what a target did,
          # and it must not be read as covering requests the target never answered.
          n = ajob.unanswered
          unreached = n > 0 ? " · #{n} of them could not be reached at all and #{n == 1 ? "is" : "are"} " \
                              "evidence of nothing (see `unanswered_count`)" : ""
          untested = ajob.untested > 0 ? " · #{Gori.plural(ajob.untested, "identity check")} not tested: the identity changes " \
                                         "nothing in that request, so nothing was sent (verdict `no_effect`)" : ""
          "#{Gori.plural(ajob.replayed, "request")} replayed · no identity matched the baseline " \
          "(access control appears enforced for the identities tested)#{unreached}#{untested}"
        end
      end

      private def authorize_review_summary(ajob : AuthorizeJob) : String
        if ajob.reviews.zero?
          return "no identity matched the baseline, but #{Gori.plural(ajob.untried, "identity check")} got no " \
                 "answer (verdict `error` in authorize_results), so nothing is known about those. Re-run them"
        end
        if ajob.plan.object_test && ajob.baseline_denied.zero?
          return "no identity was shown to get another identity's object, but " \
                 "#{Gori.plural(ajob.reviews, "result")} need review: each one's `note` or `delta` in " \
                 "authorize_results says why"
        end
        # WHICH review, because the two have opposite next actions. A denied baseline is not
        # an ambiguous body — it is a run anchored on a request that was itself refused, and
        # "look at the bodies" sends the caller the wrong way.
        anchored =
          if (n = ajob.baseline_denied) > 0
            " · #{n} of them had a DENIED baseline (4xx/5xx, sent to sign in, or an error in a 200), so nothing on those " \
            "could be judged — the baseline trial's `note` says which. Refresh its credential if the session " \
            "expired, and re-run"
          else
            ""
          end
        "no identity matched the baseline outright, but #{Gori.plural(ajob.reviews, "result")} " \
        "need review (a tailored denial, a per-user page and an answer that decides nothing look " \
        "alike; a trial's `note` says what is known)#{anchored}"
      end

      # WHY nothing was sent, which is the half that decides what the caller does next: the
      # gate refused it, the flows could not be replayed, or the selection was skipped away.
      # Every arm ends in the same sentence, because none of them is evidence of anything.
      private def authorize_nothing_sent_summary(ajob : AuthorizeJob) : String
        tail = "; this is NOT evidence that access control works"
        if ajob.blocked > 0
          why = ajob.blocked_reason
          return "nothing was sent — #{Gori.plural(ajob.blocked, "request")} were refused " \
                 "before the socket#{why ? " (#{Serialize.text(why)})" : ""}#{tail}"
        end
        if ajob.failed > 0
          return "nothing was replayed — #{ajob.failed} selected flow#{ajob.failed == 1 ? "" : "s"} could " \
                 "not be replayed at all (see `failed`)#{tail}"
        end
        # A job still running, or stopped early, has not skipped anything: it has not finished one yet.
        return "no request has finished yet#{tail}" if ajob.status == :running
        return "stopped before any request finished#{tail}" if ajob.status == :stopped
        "nothing was replayed#{ajob.plan.skipped.empty? ? "" : " — every selected flow was skipped"}#{tail}"
      end

      # The bypasses alone, flat and complete (never paged) — the rows worth acting on, so a
      # caller that reads nothing else still gets them.
      private def authorize_bypass_json(j : JSON::Builder, t : Authorize::Target) : Nil
        return if t.same_count.zero?
        j.object do
          j.field "flow_id", t.flow_id
          j.field "method", Serialize.text(t.method)
          j.field "url", Serialize.text(t.url)
          found = t.trials.select { |tr| !tr.baseline? && tr.verdict.same? }
          j.field("identities") { j.array { found.each { |tr| j.string Serialize.text(tr.identity) } } }
          if t.object_position
            authorize_object_bypass_json(j, t, found)
            next
          end
          j.field "baseline_identity", Serialize.text(t.baseline.try(&.identity))
          j.field "baseline_status", t.baseline.try(&.meta.status)
          j.field "finding", "this resource answered a non-baseline identity with the same status and content " \
                             "as the baseline — likely broken access control"
        end
      end

      # An object id test's half of a bypass row: who got whose object.
      private def authorize_object_bypass_json(j : JSON::Builder, t : Authorize::Target,
                                               found : Array(Authorize::Trial)) : Nil
        j.field "object_position", Serialize.text(t.object_position)
        j.field("objects") do
          j.array do
            found.each do |tr|
              j.object do
                j.field "identity", Serialize.text(tr.identity)
                j.field "object_id", Serialize.text(tr.object)
                j.field "owner", Serialize.text(t.baseline_for(tr).try(&.identity))
              end
            end
          end
        end
        j.field "finding", "an identity asked for another identity's object id and got that identity's object — likely IDOR"
      end

      private def authorize_target_json(j : JSON::Builder, t : Authorize::Target) : Nil
        j.object do
          j.field "flow_id", t.flow_id
          j.field "method", Serialize.text(t.method)
          j.field "url", Serialize.text(t.url)
          t.object_position.try { |where| j.field "object_position", Serialize.text(where) }
          j.field "bypass", t.same_count > 0
          j.field "bypass_count", t.same_count
          j.field "not_tested_count", t.untested_count
          # Why this row can never be a bypass: the baseline was refused, so every comparison
          # on it is `review` by construction (`Authorize::Target#baseline_denied?`).
          j.field "baseline_denied", t.baseline_denied?
          # Sends this target's gate refused before the socket. `fully_blocked` means NOTHING
          # in this row reached the origin, so its verdicts describe no traffic at all.
          j.field "blocked", t.blocked
          j.field "blocked_reason", Serialize.text(t.blocked_reason)
          j.field "fully_blocked", t.fully_blocked?
          j.field("trials") { j.array { t.trials.each { |tr| authorize_trial_json(j, tr) } } }
        end
      end

      private def authorize_trial_json(j : JSON::Builder, tr : Authorize::Trial) : Nil
        j.object do
          # Identity names come from operator-authored JSON (or a project settings blob), so
          # they are outside-gori text on a stdio JSON-RPC transport — see `Serialize.text`.
          j.field "identity", Serialize.text(tr.identity)
          tr.object.try { |id| j.field "object_id", Serialize.text(id) }
          j.field "control", true if tr.control?
          j.field "baseline", tr.baseline?
          j.field "verdict", tr.verdict.label
          # The security reading of `same` depends on the identity's intended privilege, which
          # only the operator knows — so the flag is named for what was OBSERVED, and the
          # headline's `summary` is where the caution lives.
          j.field "matches_baseline", !tr.baseline? && tr.verdict.same?
          j.field "status", tr.meta.status
          j.field "size", tr.meta.size
          j.field "duration_us", tr.meta.duration_us
          j.field "delta", Serialize.text(tr.delta)
          j.field "error", Serialize.text(tr.meta.errored? ? tr.summary.error : nil)
          # Why this verdict is held below `same`.
          tr.note.try { |why| j.field "note", Serialize.text(why) }
          # Every other field is null on such a trial; say why (`Verdict::NoEffect`).
          if tr.verdict.no_effect?
            j.field "note", "this identity's overlay left the request byte-identical to the baseline, " \
                            "so it was not sent — its answer would be the baseline's by construction"
          end
        end
      end

      # Every flow the selection reached and will NOT replay, with the reason. ALWAYS emitted
      # (an empty array when nothing was skipped) so a caller never has to tell "no skips" from
      # "this field does not exist" — and because "gori sent nothing" and "there was nothing
      # there" are different answers an operator has to be able to tell apart (P4).
      #
      # Under REPLY_ROWS_BUDGET (#1659), spending from `used` (what the reply already carries):
      # the rows that do not fit are still named, as flow ids in `skipped_unshown_ids`, and
      # `skipped_summary` tallies every one. Returns the budget spent so far.
      private def emit_authorize_skipped(j : JSON::Builder, skipped : Array(Authorize::Skipped), used : Int32 = 0) : Int32
        j.field "skipped_count", skipped.size
        j.field "skipped_summary", skipped.empty? ? nil : Authorize::Plan.skip_tally(skipped)
        parts = fit_rows(skipped, used) do |rj, s, _|
          {
            flow_id:      s.flow_id,
            method:       Serialize.text(s.method),
            url:          Serialize.text(s.url),
            reason:       s.reason.to_s,
            reason_label: s.label,
          }.to_json(rj)
        end
        j.field("skipped") { raw_rows(j, parts) }
        j.field "skipped_unshown_ids", skipped[parts.size..].map(&.flow_id) if parts.size < skipped.size
        used + parts.sum(&.bytesize)
      end

      private def emit_authorize_identities(j : JSON::Builder, ajob : AuthorizeJob) : Nil
        left_out = ajob.plan.left_out
        j.field("identities") { j.array { (ajob.plan.identities - left_out).each { |i| j.string Serialize.text(i.name) } } }
        j.field("identities_not_tested") { j.array { left_out.each { |i| j.string Serialize.text(i.name) } } } unless left_out.empty?
        j.field "baseline_identity", Serialize.text(ajob.plan.identities.find(&.baseline?).try(&.name))
      end

      # --- plan construction ---------------------------------------------------

      # Normalize the tool args into `Authorize::PlanOptions` and let the shared builder
      # assemble the run. Returns a Result — not a raised FuzzArgError — because these
      # refusals carry DIFFERENT machine codes (a bad query is not a missing argument, and an
      # out-of-scope selection is a SCOPE_BLOCKED an agent's policy acts on).
      private def build_authorize_plan(h, ob : Outbound) : Authorize::Plan | Result
        # Before the builder, because the failure it produces is `NoFlows` — "no captured flows
        # matched query \"methd:GET\" — widen it", which sends the caller to loosen a query whose
        # only problem is a misspelled field name. Same refusal `list_history` gives (see
        # `ql_unknown_field_error`), so the two doors into the same history agree.
        if (q = str(h, "query")) && (unknown = ql_unknown_field_error(h, q))
          return unknown
        end
        options = Authorize::PlanOptions.new(store,
          flow_ids: id_list_arg(h, "flow_ids"),
          query: str(h, "query"),
          limit: bounded_int_arg(h, "limit", AUTHORIZE_QUERY_LIMIT.default.to_i64,
            min: 1_i64, max: AUTHORIZE_QUERY_LIMIT.max.to_i64).to_i,
          identities_json: authorize_identities_json(h),
          unsafe_methods: bool_arg(h, "unsafe_methods", false),
          # Same rule as the sibling sweeps: the tool argument can only make verification
          # STRICTER, never lift a `gori mcp --insecure` the operator set for the process.
          verify: bool_arg(h, "verify", true) && @verify_upstream,
          timeout: fuzz_timeout(h) || Authorize::ACTIVE_TIMEOUT,
          # Per-CALL snapshot of the project's host overrides — the same shape `minimize`,
          # `fuzz`, `mine`, `sequence` and `discover` already use on this surface. An MCP tool
          # call is a one-shot: there is no instance living long enough for the live-object
          # distinction the TUI needs, and a snapshot cannot go stale within one call.
          overrides: HostOverrides.load(store),
          object_param: str(h, "object_param").try(&.presence),
          object_owners: authorize_object_owners(h))
        Authorize::Plan.build(options, ob)
      rescue ex : Authorize::PlanError
        authorize_plan_error(ex, ob)
      end

      # MCP's wording for a run the args can't produce. The builder reports the
      # machine-readable `reason`; the sentence, the argument it names, and the error CODE are
      # ours. Exhaustive by construction (`in`) — `Authorize::PlanError::Reason` documents that
      # every member obligates an arm on all three surfaces, and a `case`/`when` would have let
      # a new member fall through to nil here.
      private def authorize_plan_error(ex : Authorize::PlanError, ob : Outbound) : Result
        case ex.reason
        in Authorize::PlanError::Reason::NoTarget
          err("select what to replay: pass 'flow_ids' (captured flow ids from list_history) " \
              "and/or a 'query' (QL over history, e.g. \"host:api.example.com status:200\")",
            "INVALID_ARGUMENT", field: "flow_ids")
        in Authorize::PlanError::Reason::NoFlows
          detail = ex.detail
          not_found(detail ? "no captured flows matched query #{detail.inspect} — widen it, or check " \
                             "list_history first (a flow id that was pruned or cleared is gone too)" : "none of the given 'flow_ids' exist in this project — check list_history " \
                                                                                                       "(ids are per-project and a cleared history reuses them)")
        in Authorize::PlanError::Reason::BadQuery
          err("invalid 'query': #{ex.message}. An empty filter would replay the WHOLE history " \
              "under every identity, so it is refused instead of run — call ql_reference for the grammar",
            "QUERY_SYNTAX", field: "query")
        in Authorize::PlanError::Reason::NoIdentities
          if ex.detail == "json"
            err("'identities' resolved to fewer than two identities to compare. Pass at least one " \
                "identity besides the baseline, e.g. [{\"name\":\"anonymous\",\"remove\":[\"Cookie\",\"Authorization\"]}] " \
                "— the request as captured is added as the baseline automatically. Each entry needs a " \
                "non-empty \"name\"; \"set\" is [{\"name\",\"value\"}] and \"remove\" is a list of header names",
              "INVALID_ARGUMENT", field: "identities")
          else
            err("this project has no saved authorize identities, so there is nothing to compare the " \
                "capture against. Pass 'identities' on this call, e.g. " \
                "[{\"name\":\"anonymous\",\"remove\":[\"Cookie\",\"Authorization\"]}], or configure them once " \
                "in the TUI Authorize tab (i) and they become the default here",
              "INVALID_ARGUMENT", field: "identities")
          end
        in Authorize::PlanError::Reason::DuplicateIdentity
          err("two identities are called #{(ex.detail || "?").inspect} — in the 'identities' you " \
              "passed, or in this project's saved set when you passed none (list_session_slots). " \
              "The name is the only thing that tells the per-identity rows apart — " \
              "`bypasses[].identities` would name a string you could not resolve back to one — so " \
              "rename one of them. Compared case-insensitively: 'admin' and 'Admin' are one " \
              "identity here",
            "INVALID_ARGUMENT", field: "identities")
        in Authorize::PlanError::Reason::MultipleBaselines
          err("#{ex.detail} both claim \"baseline\":true — exactly one identity may, because the " \
              "baseline is the single response every other identity is judged against. Clear the " \
              "flag on all but one, or omit it everywhere to judge against the request AS " \
              "CAPTURED. Run as passed, every result row would BE the baseline, nothing would be " \
              "compared, and the headline would report on a comparison that never happened",
            "INVALID_ARGUMENT", field: "identities")
        in Authorize::PlanError::Reason::NothingToSend
          authorize_nothing_to_send(ex, ob)
        in Authorize::PlanError::Reason::BadObjectTest
          err("cannot test object ids: #{Serialize.text(ex.message)}. Pass one flow id, 'object_param' " \
              "(\"path:N\" for the Nth path segment, or a query parameter's name) and 'object_ids' " \
              "(each identity's own id by name; the baseline owns the captured one)",
            "INVALID_ARGUMENT", field: "object_param")
        end
      end

      # `object_ids`: {"identity name": "its own id"}. A bare number is the id's digits, the way
      # a model writes one.
      private def authorize_object_owners(h) : Array({String, String})
        none = [] of {String, String}
        v = h["object_ids"]?
        return none if v.nil? || v.raw.nil?
        given = v.as_h? || v.as_s?.try { |s| (JSON.parse(s) rescue nil).try(&.as_h?) }
        raise Gori::Error.new("invalid 'object_ids' (expected an object of identity name to id, e.g. {\"low-priv\":\"2077\"})") unless given
        given.map do |name, id|
          text = id.as_s? || id.raw.as?(Int64).try(&.to_s)
          raise Gori::Error.new("invalid 'object_ids': #{name.inspect} must be a string") unless text
          {name, text}
        end
      end

      # Every selected flow was skipped. When the SCOPE is what refused all of them, this is a
      # scope refusal and has to read like the other four active tools' — same SCOPE_BLOCKED
      # code, same `allow_unscoped:true` remedy — rather than a generic "nothing to send" that
      # names no way forward. `Plan` cannot make that distinction for us: it reports the skips,
      # and which of them means "the gate" is this surface's question, since the gate itself is
      # (`Outbound.agent` — strict Layer 1, unlike `gori run`'s permissive-when-unconfigured).
      private def authorize_nothing_to_send(ex : Authorize::PlanError, ob : Outbound) : Result
        skipped = ex.skipped
        # A `:missing` id is no flow at all, so it neither makes nor breaks a scope refusal.
        flows = skipped.reject(&.reason.==(:missing))
        if !flows.empty? && flows.all? { |s| s.reason == :out_of_scope }
          return authorize_scope_blocked(flows, ob)
        end
        err("every selected flow was skipped, so nothing would be sent: #{ex.detail}. " \
            "A flow is skipped when no identity would change it (add an identity that sets or " \
            "removes the header this endpoint authenticates with), when its method is not " \
            "GET/HEAD/OPTIONS (pass unsafe_methods:true to replay it anyway — it runs the side " \
            "effect again, once per identity), when the capture never completed or gori answered " \
            "it itself, when it is outside the project scope, when it was named twice, or when no " \
            "flow has that id",
          "NOTHING_TO_SEND", field: "flow_ids",
          details: JSON.parse(authorize_skipped_details(skipped)))
      end

      # The scope verdict is re-asked here on ONE of the refused flows so the message can name
      # which of the two refusals fired — "outside the configured scope" and "this project has
      # no scope at all" have different remedies, and `Outbound.remedy` is the one place that
      # knows an EXCLUDE rule cannot be fixed by adding an include.
      private def authorize_scope_blocked(skipped : Array(Authorize::Skipped), ob : Outbound) : Result
        first = skipped.first
        detail = store.get_flow(first.flow_id)
        sc = detail ? ob.check_request(detail.row.scheme, detail.row.host, Url.origin_path(first.url), detail.row.port) : nil
        hosts = skipped.compact_map { |s| URI.parse(s.url).host rescue nil }.uniq!
        reason = if sc.nil?
                   "every selected flow is outside the project's configured scope"
                 elsif sc.unscoped?
                   "no scope is configured for this project, so active requests are refused by default"
                 else
                   "every selected flow's host (#{hosts.join(", ")}) is outside the project's configured scope"
                 end
        # No verdict to phrase from (the first flow is gone): an out-of-scope one reads the same.
        remedy = scope_remedy(sc || ScopeCheck.new(Outbound::OUT_OF_SCOPE, "", nil, true))
        err("#{reason}; #{remedy}", "SCOPE_BLOCKED", field: "allow_unscoped",
          details: JSON.parse({
            "scope_decision" => sc.try(&.decision) || "out_of_scope",
            "hosts"          => hosts,
            "flows"          => skipped.size,
          }.to_json))
      end

      private def authorize_skipped_details(skipped : Array(Authorize::Skipped)) : String
        JSON.build do |j|
          j.object do
            j.field "skipped", skipped.size
            j.field("reasons") do
              counts = Hash(String, Int32).new(0)
              skipped.each { |s| counts[s.reason.to_s] += 1 }
              j.object { counts.each { |(reason, n)| j.field reason, n } }
            end
          end
        end
      end

      # The explicit identity set as the JSON text `SessionSlot.parse_json` reads — the SAME
      # format the TUI's identities pane persists and `gori run authorize --identities FILE`
      # takes, so one shape describes an identity everywhere. An array is accepted inline (the
      # natural tool-call shape) and re-serialized; a string is passed through for a client
      # that stringified it. Nil = fall back to the project's saved set.
      private def authorize_identities_json(h) : String?
        v = h["identities"]?
        return nil if v.nil? || v.raw.nil?
        if arr = v.as_a?
          text = arr.to_json
          Authorize.explicit_json_error(text).try { |why| raise Gori::Error.new("invalid 'identities': #{why}") }
          return text
        end
        if s = v.as_s?
          text = s.strip
          return nil if text.empty?
          # Validated HERE rather than left to `SessionSlot.parse_json`, whose tolerant reader
          # degrades a malformed blob to an EMPTY list — which would surface as "fewer than two
          # identities" and send the caller looking for a missing identity instead of a typo.
          parsed = (JSON.parse(text) rescue nil)
          unless parsed && parsed.as_a?
            raise Gori::Error.new("invalid 'identities' (expected a JSON array of identity objects, " \
                                  "e.g. [{\"name\":\"anonymous\",\"remove\":[\"Cookie\"]}])")
          end
          Authorize.explicit_json_error(text).try { |why| raise Gori::Error.new("invalid 'identities': #{why}") }
          return text
        end
        raise Gori::Error.new("invalid 'identities' (expected an array of identity objects, got " \
                              "#{container_shape(v) || "a scalar"})")
      end

      # The run's audit target. An authorize selection can span hosts (a query does so
      # routinely), so the ONE-string audit field names the first origin and counts the rest
      # rather than pretending the run had a single target.
      private def authorize_audit_target(plan : Authorize::Plan) : String
        origins = plan.targets.map { |d| "#{d.row.scheme}://#{d.row.host}:#{d.row.port}" }.uniq!
        return "unknown" if origins.empty?
        origins.size == 1 ? origins[0] : "#{origins[0]} +#{origins.size - 1} more"
      end

      private def authorize_hosts(plan : Authorize::Plan) : Array(String)
        plan.targets.map(&.row.host).uniq!
      end

      # The tools/list schemas for the Authorize tools, kept beside the handlers that
      # implement them. `Tools#list` composes every one of these; the action gate is applied
      # here rather than around one long block, so a new write tool cannot be added on the
      # wrong side of it by landing in the wrong place in a 1,300-line method.
      private def list_authorize_tools(j : JSON::Builder) : Nil
        return unless @allow_actions

        tool j, "authorize_start",
          "Test for BROKEN ACCESS CONTROL: replay captured requests under several identities " \
          "(admin, low-privilege, anonymous) selected by `flow_ids` and/or `query` (one required), and compare each response with the baseline; the " \
          "SAME status and content as the baseline is a likely bypass. Returns a job_id at once " \
          "(authorize_status, authorize_results, authorize_stop). ACTIVE: sends flows × " \
          "identities real requests, a FRESH connection per identity. Capped at " \
          "#{AUTHORIZE_MAX_SENDS} sends." do |s|
          s.field "flow_ids", id_list_prop("captured flow ids to replay, in order (from list_history): array, single integer, or comma list")
          s.field "query", strprop("QL query over history whose rows are replayed too, after flow_ids (call ql_reference)")
          s.field "lenient", boolprop("treat a `field:` QL does not implement as literal TEXT instead of refusing (a typo then matches nothing)")
          s.field "limit", limitprop("max rows the query may contribute; each row is one request PER identity", AUTHORIZE_QUERY_LIMIT)
          s.field "identities", authorize_identities_prop
          s.field "object_param", strprop("IDOR test on ONE GET flow: which part holds the object id, \"path:N\" (Nth path segment) or a query parameter name. Each identity with an id asks for every id, plus once without credentials; the rest are not tested")
          s.field "object_ids", jsonprop("with object_param: each identity's OWN id by name, e.g. {\"low-priv\":\"2077\"}; the baseline owns the captured one")
          s.field "unsafe_methods", boolprop("also replay non-GET/HEAD/OPTIONS flows and sign-outs: the side effect runs again once per identity. Use only for flows named by id")
          s.field "verify", boolprop("verify upstream TLS certificates (default true)")
          s.field "timeout_ms", intprop("per-request connect + idle timeout (ms, default 15000)")
          s.field "allow_unscoped", boolprop("replay flows outside the configured scope, or when none is configured (else refused, reported in `skipped`)")
        end

        tool j, "authorize_status",
          "State (running|done|stopped|error) and counts of an authorize job: the access_control " \
          "verdict so far (BYPASS|enforced|review|error|nothing_sent; the last two mean NOTHING " \
          "was compared, never a clean bill of health), bypass_count, baseline_denied_count, and " \
          "`skipped`/`failed[]` flows (overflow ids in `skipped_unshown_ids` / " \
          "`failed_unshown_ids`)." do |s|
          s.field "job_id", strprop("id from authorize_start"), required: true
          s.field "wait_ms", job_wait_prop
        end

        tool j, "authorize_results",
          "Verdicts for an authorize job. Read `access_control` and `bypasses` FIRST (requests " \
          "where a non-baseline identity got the baseline's response; never paged, overflow ids " \
          "in `bypasses_unshown_ids`). `results` pages per-identity detail (verdict, status, " \
          "size, delta, error). `unanswered_count`: every send failed, evidence of nothing. " \
          "`baseline_denied_count`: the BASELINE itself got 4xx/5xx, a sign-in or an error, so its rows are `review`, " \
          "not bypasses. `skipped` / `failed[]`: selected flows NOT replayed." do |s|
          s.field "job_id", strprop("id from authorize_start"), required: true
          s.field "wait_ms", job_wait_prop
          s.field "offset", intprop("start row (default 0)")
          s.field "limit", limitprop("max requests per page", AUTHORIZE_RESULTS_LIMIT)
        end

        tool j, "authorize_stop",
          "Stop a running authorize job (between identities or requests). A request cut short " \
          "mid-identity yields NO verdict." do |s|
          s.field "job_id", strprop("id from authorize_start"), required: true
        end
      end

      # The `identities` schema: an array of identity objects, or the same array as a JSON
      # string (LLM clients vary — the same leniency `jsonprop` gives the object-shaped args).
      private def authorize_identities_prop : JSON::Any
        desc = "identities as [{\"name\":\"admin\",\"set\":[{\"name\":\"Cookie\",\"value\":\"s=…\"}]}," \
               "{\"name\":\"anon\",\"remove\":[\"Cookie\"]}]: `set` upserts headers, `remove` strips " \
               "them. At most one \"baseline\":true; with none, the request AS CAPTURED is the " \
               "baseline. Needs at least one non-baseline identity; names must be unique " \
               "(case-insensitive). Omit to use the project's saved identities."
        JSON.parse(%({"description":#{desc.to_json},"oneOf":[{"type":"array","items":{"type":"object"}},{"type":"string"}]}))
      end
    end
  end
end
