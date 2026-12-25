# `gori run authorize` — replay captured requests under several identities and read the
# responses against a baseline (broken access control), the headless equivalent of the TUI
# Authorize tab.
module Gori
  module CLI
    module Run
      @[Subcommand("authorize", help: [
        {"authorize [<id>…]", "Replay requests under several identities to find broken access control"},
      ])]
      private def self.cmd_authorize(args : Array(String)) : Nil
        proj = ProjectFlags.new
        flow_ids = [] of Int64
        query : String? = nil
        limit = Authorize::Plan::DEFAULT_LIMIT
        identities_file : String? = nil
        unsafe_methods = false
        object_param : String? = nil
        object_owners = [] of {String, String}
        allow_unscoped = false
        insecure = false
        lenient = false
        strict = false
        timeout = Authorize::ACTIVE_TIMEOUT
        format = :text

        # `-q '-path:/x'` reads as another flag unless it is rewritten to `--query=…` first —
        # the same normalization history/probe do. (Negation terms are NOT lifted out of argv
        # here the way they are there: a positional on this command is a flow id, not a query,
        # so a bare `-path:/x` is a usage error rather than a term to fold in.)
        positional = parse_args(prepare_query_args(args, positional_negations: false)[1], "gori run authorize") do |p|
          p.banner = "Usage: gori run authorize [<flow-id>…] [options]\n\n" \
                     "Replay each selected flow under every IDENTITY — a header overlay standing in\n" \
                     "for an admin session, a low-privilege user, an anonymous client — and judge\n" \
                     "each response against the baseline's. An identity that is served what the\n" \
                     "baseline was served is a likely access-control BYPASS. An answer that is only\n" \
                     "similar reads review: it may be the identity's own data.\n\n" \
                     "Identities come from the project (the TUI Authorize tab's list) unless\n" \
                     "--identities names a JSON file:\n" \
                     "  [{\"name\":\"anonymous\",\"remove\":[\"Cookie\",\"Authorization\"]},\n" \
                     "   {\"name\":\"low-priv\",\"set\":[{\"name\":\"Cookie\",\"value\":\"session=…\"}]}]\n" \
                     "The request as captured is the baseline unless an entry claims \"baseline\".\n\n" \
                     "Only safe methods (GET/HEAD/OPTIONS) are replayed without --unsafe-methods:\n" \
                     "every other method re-runs its side effect once per identity.\n\n" \
                     "With --param and --owns, one GET is tested for another user's object instead:\n" \
                     "each identity with an id asks for every id, and so does a request without\n" \
                     "credentials. An identity with no id is not tested.\n" \
                     "  gori run authorize 12 --param path:2 --owns low-priv=2077"
          p.on("--flow=ID", "Replay this captured flow (repeatable; same as a positional id)") { |v| flow_ids << parse_flow_id(v, "gori run authorize") }
          p.on("-qQL", "--query=QL", "Also replay every flow matching this QL query (host: path: status: …)") { |v| query = once(query, v, "-q/--query") }
          p.on("--lenient", "Don't refuse a query naming an unknown field — search that token as text") { lenient = true }
          p.on("--strict", "Refuse a query with a term QL would drop (an invalid value) instead of warning — MCP's strict:true") { strict = true }
          p.on("-nN", "--limit=N", "Max flows --query may contribute (default #{Authorize::Plan::DEFAULT_LIMIT})") { |v| limit = parse_count(v, "--limit") }
          p.on("--identities=FILE", "Identity set as JSON ('-' = stdin, which needs a pipe or a redirect — a terminal is refused); default: the project's saved set") { |v| identities_file = v }
          project_options(p, proj, "read")
          p.on("--unsafe-methods", "Also replay POST/PUT/PATCH/DELETE — each identity re-runs the side effect") { unsafe_methods = true }
          p.on("--param=WHERE", "Test object ids: where the id is, path:N (the Nth path segment) or a query parameter's name") { |v| object_param = once(object_param, v, "--param") }
          p.on("--owns NAME=ID", "Test object ids: identity NAME's own id (repeatable; the baseline owns the captured one)") { |v| object_owners << parse_object_owner(v) }
          p.on("--allow-unscoped", "Send even if the target is outside the project scope (Sandbox/exclude still apply)") { allow_unscoped = true }
          p.on("-k", "--insecure-upstream", "Do not verify upstream TLS certificates") { insecure = true }
          p.on("--timeout=SEC", "Per-request connect + idle timeout (seconds)") { |v| timeout = parse_count(v, "--timeout").seconds }
          format_flag(p, [:text, :json, :jsonl], "Output: text (default) | json (one array at the end) | jsonl (streamed)") { |f| format = f }
        end
        refresh_verify_upstream(!insecure)
        positional.each { |s| flow_ids << parse_flow_id(s, "gori run authorize") }
        # An unrecognized/uncompilable term makes the selection BROADER than asked, and every
        # extra row here is `identities.size` more requests on a target.
        Run.refuse_unknown_query_fields("authorize", query, lenient)
        query.try { |q| Run.warn_query_terms("authorize", q, strict) }

        # …and ABOVE the read, because the read can block: "no flow id and no --query" is
        # complete the moment the arguments are parsed, and reporting it after a `-` pipe has
        # been drained (and the project opened, and scope loaded) spends the operator's
        # generator on a verdict nothing in it could change. The condition has one home in the
        # builder and the sentence one home below, so neither is re-derived here.
        if Authorize::Plan.no_selection?(flow_ids, query)
          authorize_plan_abort(Authorize::Plan.no_target_error)
        end

        # Read the identity file BEFORE opening anything: an unreadable path is the operator's
        # typo, and it should not cost a project open (or a scope load) to hear about it.
        identities_json = identities_file.try { |path| read_authorize_identities(path) }
        if (raw = identities_json) && (why = Authorize.explicit_json_error(raw))
          abort "gori run authorize: --identities: #{why}"
        end

        project = resolve_read_project(proj.name, proj.db)
        store = open_store(project)
        # Authorize ALWAYS has a project in play (the flows and the identities both come out of
        # one), so this is `project_outbound`, never the optional variant: an omitted --project
        # resolves the most-recently-active project, which is exactly the case where
        # short-circuiting on "no --project given" would drop Sandbox containment.
        outbound = project_outbound(project, allow_unscoped)
        plan = begin
          # `overrides` is a SNAPSHOT off the read connection already open here, not a second
          # `open_store` the way `cli_host_overrides` does it for fuzz/mine/sequence: those
          # commands can run project-less (`--request`/stdin) and so have to decide whether a
          # project is in play at all, while authorize always has one (the flows AND the
          # identities both come out of it). Taken before `store.close` below, and it holds
          # its rows in memory, so the run keeps dialing the operator's table after the read
          # connection is gone.
          Authorize::Plan.build(Authorize::PlanOptions.new(store,
            flow_ids: flow_ids, query: query, limit: limit, identities_json: identities_json,
            unsafe_methods: unsafe_methods, verify: !insecure, timeout: timeout,
            overrides: Gori::HostOverrides.load(store),
            object_param: object_param, object_owners: object_owners), outbound)
        rescue ex : Authorize::PlanError
          store.close
          outbound.close
          authorize_plan_abort(ex, format)
        end
        # The plan holds every target's FlowDetail already, and nothing downstream reads the DB
        # again — so the read connection goes now rather than being held for the whole run.
        # (`outbound` keeps its OWN connection open on purpose: that is what lets a mid-run
        # scope/Sandbox change stop an in-flight sweep.)
        store.close
        # The QUERY's own row count, not the size of the whole selection. `--limit` caps only
        # what the query contributes, so counting the explicit ids alongside it warned about a
        # cap that never applied: `gori run authorize 2 3 4 -q 'path:/soft' -n 4` announced that
        # a one-row query had been truncated, and raising --limit changed nothing.
        if plan.query_capped?(limit)
          STDERR.puts "gori run authorize: --query was capped at --limit #{limit} — " \
                      "matching flows past that were not replayed (raise --limit to include them)"
        end
        begin
          run_authorize(plan, format)
        ensure
          outbound.close
        end
      end

      # `NAME=ID`, at the first `=`: an id may hold one, base64 padding for one.
      private def self.parse_object_owner(spec : String) : {String, String}
        name, sep, id = spec.partition('=')
        abort "gori run authorize: --owns takes NAME=ID (got #{spec.inspect})" if name.empty? || sep.empty?
        {name, id}
      end

      private def self.read_authorize_identities(path : String) : String
        read_input_file(path, "gori run authorize", stdin: true,
          noun: "identity set", flag: "--identities=-").lchop('\uFEFF')
      end

      # Replay the plan, reporting as each request lands.
      #
      # Skips are stated UP FRONT, per flow: "gori sent nothing for this one" and "there was
      # nothing there" are different answers and the operator has to be able to tell them apart
      # (DESIGN.md §7). A partial refusal is otherwise invisible — the run just looks smaller
      # than the selection.
      private def self.run_authorize(plan : Authorize::Plan, format : Symbol) : Nil
        total = plan.targets.size
        STDERR.puts authorize_opening(plan)
        report_authorize_skips(plan.skipped)

        buffered = [] of Authorize::Target
        done = 0
        tally = Hash(Symbol, Int32).new(0) # requests by `authorize_tally_key`
        blocked_runs = 0
        blocked_reason : String? = nil
        # Requests that reached the socket and got nothing back. Counted for the same reason
        # `blocked_runs` is: with no bypass and no review to report, a run made of these ends
        # in "0 possible bypasses", which reads as a clean result for a host this machine
        # could not reach. See `Authorize::Target#unanswered?`.
        unanswered = 0
        unanswered_reason : String? = nil
        baseline_only_answered = 0 # of `unanswered`: the baseline did answer
        # Requests whose BASELINE was refused. Counted for the third time in the same shape as
        # the two above: nothing here could be judged, so a run made of these also ends in
        # "0 possible bypasses" — and the cause is almost always one stale credential rather
        # than N quiet endpoints. See `Authorize::Target#baseline_denied?`.
        baseline_denied = 0
        stopping = false
        # `--format json` buffers every target and prints ONCE after the loop, so a bare SIGINT
        # threw away the whole run. The stop is polled between requests AND handed to the engine
        # (see `Authorize::Plan#run`), so the emit below covers the interrupted path too.
        interrupted = Run.install_interrupt_trap("authorize-interrupt",
          "interrupted — stopping and reporting the requests already compared…") { stopping = true }
        # One flow that cannot be replayed is not the end of the selection. Reported per flow,
        # on STDERR, as it happens — the alternative was the raise escaping `plan.run`, which
        # took every remaining flow AND the whole buffered `--format json` array with it.
        failed = 0
        untested = 0 # identities never sent for a request (`Target#untested_count`)
        signed_out = Authorize::SignedOut.new(plan.identities)
        wire = 0 # `Target#sent_count`: a `NoEffect` identity or a gate refusal never reached the wire
        on_error = ->(detail : Store::FlowDetail, ex : Exception) {
          failed += 1
          report_authorize_failure(detail, ex)
        }
        sent = plan.run(-> { stopping }, on_error) do |_detail, target|
          tally[authorize_tally_key(target)] += 1
          wire += target.sent_count
          untested += target.untested_count
          signed_out.add(target)
          if target.fully_blocked?
            blocked_runs += 1
            blocked_reason ||= target.blocked_reason
          elsif target.unanswered?
            unanswered += 1
            unanswered_reason ||= target.trials.each.compact_map(&.summary.error).first?
            baseline_only_answered += 1 if target.baseline_only_answered?
          elsif target.baseline_denied?
            baseline_denied += 1
          end
          emit_authorize_target(target, format, done, buffered)
          done += 1
          authorize_progress(done, total, tally[:bypass], format)
        end
        puts CLI::Output.authorize_array_json(buffered) if format == :json
        authorize_done(sent, total, wire, tally[:bypass], tally[:review], failed, unanswered, baseline_denied, untested)
        signed_out.note.try { |note| STDERR.puts "note: #{CLI::Output.term_safe(note)}" }
        # …and, on the same summary, any identity whose `$NAME` went out LITERALLY. This is the
        # surface the drain exists for: a slot overlay that resolved to nothing sends the
        # identity UNAUTHENTICATED, the resource answers 401 exactly as it does for anonymous,
        # and the row aggregates to `enforced` — the one direction `Authorize::Identity`'s doc
        # says this tool must not fail in, reported as a clean result. Ahead of the exits below
        # so an all-refused or interrupted run says it too. See `Run.unbound_overlay_note`.
        report_unbound_slot_overlay("authorize")
        # Before the all-refused check below — see `Run.report_interrupted` for why the order
        # matters: a run stopped early has not demonstrated that every send was refused.
        Run.report_interrupted(sent, "request", "replayed") if interrupted.call
        exit 1 if report_authorize_empty_handed(sent, blocked_runs, blocked_reason,
                    unanswered, unanswered_reason, baseline_only_answered)
        # Nothing was replayed and the reason was not a stop or the gate: every selected flow
        # raised. Same rule as `report_authorize_empty_handed` — a run that sent nothing must
        # not exit 0 with a summary that reads like a clean result.
        exit 1 if sent == 0 && failed > 0 && !interrupted.call
      end

      # The verdict a request is counted under. A `review` that comes from a denied baseline is
      # counted apart, since the summary has its own words for it. Only a `review`: an object id
      # test has one baseline per owner, so one can be denied while another shows a bypass.
      private def self.authorize_tally_key(target : Authorize::Target) : Symbol
        verdict = CLI::Output.authorize_verdict(target)
        verdict == :review && target.baseline_denied? ? :baseline_denied : verdict
      end

      private def self.authorize_opening(plan : Authorize::Plan) : String
        sends = Gori.plural(plan.total_sends, "send")
        if test = plan.object_test
          owners = test.owners.map { |(name, id)| "#{name} #{id}" }.join(", ")
          return "testing #{test.owners.size} object ids in #{CLI::Output.term_safe(test.position.label)} " \
                 "(#{CLI::Output.term_safe(owners)}) — #{sends}, one per id without credentials" +
            (plan.left_out.empty? ? "" : " · not tested (no --owns): #{CLI::Output.term_safe(plan.left_out.map(&.name).join(", "))}")
        end
        "authorizing #{Gori.plural(plan.targets.size, "request")} × #{plan.identities.size} identities " \
        "(#{CLI::Output.term_safe(plan.identities.map(&.name).join(", "))}) — #{sends}, " \
        "an identity that changes nothing about a request is not sent"
      end

      # A run that produced NO evidence, reported as such — and answered `true`, which the
      # caller turns into a non-zero exit. Nothing was compared, so `0 possible bypasses` is a
      # statement about responses that never arrived, and a script gating on the exit code
      # must not read a Sandbox refusal or a dead host as an endpoint that held.
      #
      # Two arms, kept apart because they are fixed differently: the gate refused to send (a
      # scope rule), or gori sent and got nothing back (a route). `Authorize::Target#blocked`
      # names the first as the worst way this tool can fail; the second fails the same way.
      private def self.report_authorize_empty_handed(sent : Int32, blocked_runs : Int32,
                                                     blocked_reason : String?,
                                                     unanswered : Int32,
                                                     unanswered_reason : String?,
                                                     baseline_only_answered : Int32) : Bool
        return false if sent.zero?
        if blocked_runs == sent
          STDERR.puts "authorize: every send was refused before the socket — " \
                      "#{CLI::Output.term_line(blocked_reason || "blocked by the project's Sandbox or an exclude rule")}"
          return true
        end
        return false unless unanswered + blocked_runs == sent
        what = baseline_only_answered == unanswered ? "the baseline answered but every other identity's send failed" : "nothing came back — every send failed"
        STDERR.puts "authorize: #{what}" \
                    "#{unanswered_reason.try { |r| " (#{CLI::Output.term_line(r)})" }}. Nothing was compared, " \
                    "so this is not evidence that access control works"
        true
      end

      # One flow that could not be replayed, as it happens. The in-place meter is cleared
      # first, exactly as `authorize_done` does: `--format json`/`jsonl` leave
      # `[authorize] 3/10 requests …` on this line with no newline after it, and the failure
      # would otherwise be appended to the end of it.
      private def self.report_authorize_failure(detail : Store::FlowDetail, ex : Exception) : Nil
        STDERR.print "\r\e[K" if STDERR.tty?
        STDERR.puts "  #{authorize_failure_text(detail, ex)}"
      end

      # "  #12  GET     acme.test/orders   — could not be replayed: <why>"
      private def self.authorize_failure_text(detail : Store::FlowDetail, ex : Exception) : String
        row = detail.row
        String.build do |io|
          io << '#' << row.id.to_s.ljust(6)
          io << CLI::Output.term_safe(row.method).ljust(7)
          io << CLI::Output.term_safe(row.url)
          io << "  — could not be replayed: " << CLI::Output.term_safe(ex.message || ex.class.name)
        end
      end

      private def self.report_authorize_skips(skipped : Array(Authorize::Skipped)) : Nil
        return if skipped.empty?
        STDERR.puts "skipped #{Gori.plural(skipped.size, "flow")} · #{Authorize::Plan.skip_tally(skipped)}"
        skipped.each { |s| STDERR.puts "  #{authorize_skip_text(s)}" }
      end

      # "  #12  POST    acme.test/orders   not a safe method to repeat"
      private def self.authorize_skip_text(s : Authorize::Skipped) : String
        String.build do |io|
          io << '#' << s.flow_id.to_s.ljust(6)
          io << CLI::Output.term_safe(s.method).ljust(7)
          io << CLI::Output.term_safe(s.url)
          io << "  — " << s.label
        end
      end

      # `json` buffers and emits ONE array after the drain; `jsonl` streams an object per
      # request. The two are NOT aliases here — that split belongs to `capture`/`history`, and
      # every run-producing tool (fuzz, mine, discover, sequence) draws it this way.
      private def self.emit_authorize_target(t : Authorize::Target, format : Symbol, index : Int32,
                                             buffered : Array(Authorize::Target)) : Nil
        # `json` holds every target until the drain ends, so it keeps only what
        # `authorize_array_json` prints — the request and body bytes are the TUI's
        # (`Target#without_bytes`).
        case format
        when :jsonl then puts CLI::Output.authorize_target_json(t)
        when :json  then buffered << t.without_bytes
        else
          puts "" if index > 0
          puts CLI::Output.authorize_target_text(t)
        end
      end

      # The in-place meter, for the formats that show nothing until the end. NOT drawn in text
      # mode: there each request prints its own block as it lands (so the meter says nothing new),
      # and a `\r`-redrawn STDERR line between two STDOUT blocks lands ON one of them when both go
      # to the same terminal.
      private def self.authorize_progress(done : Int32, total : Int32, bypasses : Int32,
                                          format : Symbol) : Nil
        return if format == :text
        return unless STDERR.tty? # the \r-redrawn meter only makes sense on a terminal
        STDERR.print "\r[authorize] #{done}/#{total} requests · #{bypasses} possible bypass#{bypasses == 1 ? "" : "es"}"
        STDERR.flush
      end

      private def self.authorize_done(sent : Int32, total : Int32, wire : Int32, bypasses : Int32,
                                      reviews : Int32, failed : Int32, unanswered : Int32,
                                      baseline_denied : Int32, untested : Int32,
                                      io : IO = STDERR) : Nil
        io.print "\r\e[K" if io.tty? # clear the in-place meter before the summary
        # "1 of 3 requests" — the noun agrees with the SELECTION, not with how much of it ran, so
        # an interrupted run does not read as "1 of 3 request".
        of = sent == total ? "" : " of #{total}"
        # A page that answers with a fresh token each time reads `review` even when it leaks, so
        # "0 possible bypasses" must not be the last word on it.
        judge = reviews > 0 ? " · #{reviews} to review" : ""
        # The flows that could not be replayed ride on the summary line too: a selection that
        # shrank mid-run and one that was fully replayed must not read the same.
        unreplayable = failed > 0 ? " · #{failed} could not be replayed" : ""
        # And the requests that went out and got nothing back. Without this the bypass count
        # speaks for them: "0 possible bypasses" is a statement about responses, and these
        # requests produced none.
        unreached = unanswered > 0 ? " · #{unanswered} could not be reached" : ""
        # And the requests whose BASELINE was refused, for the third time in the same shape:
        # the bypass count speaks for them too, and "0 possible bypasses" over a stale
        # credential is a clean bill of health nothing earned. See `Target#baseline_denied?`.
        anchored = baseline_denied > 0 ? " · #{baseline_denied} had a denied baseline" : ""
        # An identity that changes nothing in a request was not sent, so no verdict covers it.
        skipped = untested > 0 ? " · #{Gori.plural(untested, "identity check")} not tested" : ""
        io.puts "done · #{sent}#{of} request#{total == 1 ? "" : "s"} replayed · #{Gori.plural(wire, "send")} · " \
                "#{bypasses} possible bypass#{bypasses == 1 ? "" : "es"}#{judge}#{unreached}#{anchored}#{skipped}#{unreplayable}"
      end

      # Refuse a selection that cannot become a run, listing what it reached first: `skipped` is
      # populated for `NothingToSend`, and a per-reason tally alone cannot say WHICH flow was
      # dropped for which reason. `NoFlows` with no query is every named id naming no flow: the
      # not-found every reader answers with (`not_found_abort`).
      private def self.authorize_plan_abort(ex : Authorize::PlanError, format : Symbol = :text) : NoReturn
        report_authorize_skips(ex.skipped)
        not_found_abort("gori run authorize", authorize_plan_error(ex), format) if ex.reason.no_flows? && ex.detail.nil?
        abort "gori run authorize: #{authorize_plan_error(ex)}"
      end

      # `gori run authorize`'s wording for a selection the options cannot run. The builder
      # reports the machine-readable `reason`; the sentence — and the flags it names — is ours,
      # and every arm ends in the next thing to type. Exhaustive `in` on purpose: a new
      # `PlanError::Reason` must not compile until this surface has an answer for it.
      private def self.authorize_plan_error(ex : Authorize::PlanError) : String
        case ex.reason
        in Authorize::PlanError::Reason::NoTarget
          "no request selected — name one or more captured flow ids (`gori run authorize 42 43`, " \
          "or --flow 42), or select them with --query (e.g. --query 'host:acme.test method:GET'). " \
          "List what is there with `gori run history`"
        in Authorize::PlanError::Reason::NoFlows
          if q = ex.detail
            "nothing to replay: no captured flow matches #{q.inspect} (nor any --flow id given — " \
            "a pruned or unknown id contributes nothing). Check the selection with " \
            "`gori run history --query #{q.inspect}`"
          else
            "nothing to replay: this project has no captured flow with that id — it was never " \
            "captured, or retention has pruned it. List the ids with `gori run history`"
          end
        in Authorize::PlanError::Reason::BadQuery
          "#{ex.message} — fix it and try it on `gori run history --query …` first. It is refused " \
          "rather than run because a query that compiles to no clause matches EVERY captured " \
          "flow, and each one would be replayed under every identity"
        in Authorize::PlanError::Reason::NoIdentities
          if ex.detail == "json"
            "--identities resolved to fewer than two identities — every trial is judged against a " \
            "baseline, so name at least one identity besides it, e.g. " \
            "[{\"name\":\"anonymous\",\"remove\":[\"Cookie\"]}]. An entry with no \"name\" is " \
            "skipped and a malformed file reads as empty, so check the JSON parsed"
          else
            # Identities ARE session slots (`Authorize::Identity`), so the headless way to save
            # one is `session add` — named first, because a CLI user reading this has no TUI open.
            "this project has no identities saved besides the baseline — add them with " \
            "`gori run session add --name NAME --set 'Cookie: …'` or `--remove Cookie` (every session slot is an identity; " \
            "`gori run session list` shows them) or in the TUI Authorize tab, or pass " \
            "--identities FILE with at least one, e.g. [{\"name\":\"anonymous\",\"remove\":[\"Cookie\"]}]"
          end
        in Authorize::PlanError::Reason::DuplicateIdentity
          "two identities are called #{(ex.detail || "?").inspect} — in --identities, or in the " \
          "project's saved set when you passed none (`gori run session list`). The name is what " \
          "tells the rows of the results table apart, so give one of them a different one. Names " \
          "are compared case-insensitively (`admin` and `Admin` are one identity here)"
        in Authorize::PlanError::Reason::MultipleBaselines
          "more than one identity claims the baseline (#{ex.detail}) — exactly one may carry " \
          "\"baseline\":true, because it is the single response every other identity is judged " \
          "against. Clear the flag on all but one (omit it everywhere to make the request AS " \
          "CAPTURED the baseline). Run as-is, every row would BE the baseline and nothing would " \
          "be compared"
        in Authorize::PlanError::Reason::NothingToSend
          "every selected flow was skipped (#{ex.detail}), so nothing was sent — replay " \
          "POST/PUT/PATCH/DELETE with --unsafe-methods, reach a host outside the project scope " \
          "with --allow-unscoped, and note that a flow NO identity would change is skipped on " \
          "purpose (add an identity that sets or drops the header that carries the session)"
        in Authorize::PlanError::Reason::BadObjectTest
          "#{ex.message} — e.g. `gori run authorize 12 --param path:2 --owns low-priv=2077`: --param is " \
          "path:N or a query parameter's name, --owns names an identity and its own id"
        end
      end
    end
  end
end
