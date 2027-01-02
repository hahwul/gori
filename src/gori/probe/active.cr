require "./active/types"
require "./active/evidence"
require "./active/answers"
require "./active/insertion_points"
require "./active/reflected_param"
require "./active/error_based_sqli"
require "./active/boolean_sqli"
require "./active/time_based_sqli"
require "./active/cors_reflection"
require "./active/forbidden_bypass"
require "./active/nginx_alias_traversal"
require "./active/backslash_powered"
require "./active/backend_request_injection"
require "./active/graphql_introspection"
require "./active/graphql_batching"
require "./active/graphql_csrf"
require "./active/csrf_token_unchecked"
require "./active/nextjs_middleware_bypass"
require "./active/java_deserialization_oast"
require "./active/lfi_param_traversal"
require "./active/open_redirect"
require "./active/host_header_injection"
require "./active/crlf_injection"
require "./active/path_normalization_bypass"
require "./active/url_rewrite_bypass"
require "./active/ssti"
require "./active/request_smuggling"
require "./active/ssrf_oast"
require "./active/xxe_oast"
require "./active/cmd_injection_oast"
require "./active/cmd_injection"
require "./active/cmd_injection_time_based"
require "./active/rfi_oast"
require "./active/ratelimit_bypass"
require "./active/forbidden_method_bypass"
require "./active/insecure_http_methods"
require "./active/jwt_signature_not_verified"
require "./active/jwt_key_confusion"
require "./active/nosql_operator_injection"
require "./active/exposed_files"
require "./active/ops_endpoints"
require "./active/api_docs_active"
require "./active/websocket_origin_active"
require "./active/verbose_error"
require "./active/oauth_redirect_uri"
require "./active/log4shell_oast"
require "./active/sourcemap_active"
require "./active/reflected_context"
require "./active/reflected_query"
require "./active/ssrf_error"
require "./active/identity_header_bypass"
require "./active/api_version_bypass"
require "./active/signed_url_unchecked"
require "./active/reflected_path"
require "./active/reflected_navigation"
require "./active/path_segment_traversal"
require "./active/jsonp_active"
require "./active/csrf_unprotected"
require "./active/csrf_as_get"
require "./active/directory_listing_active"
require "./active/cloud_bucket_listing_active"
require "./active/coverage"
require "./active/breaker"
require "./active/host_queue"
require "./active/wire_sender"
require "./proof"
require "../outbound"
require "../scope"
require "../fuzz/engine"
require "../host_overrides"

module Gori
  module Probe
    # The lightweight active scanner. Each check is a self-contained `Active::Rule` in its own
    # file under `active/`; the analyzer iterates RULES, sending each rule's probe and folding
    # its detections. To add a check: drop a new `Rule` subclass in `active/` and append it here.
    module Active
      # The primary rule, first in the registry.
      PRIMARY = ReflectedParam.new

      # The empty "nothing turned off" set — a shared constant so the `disabled` default in
      # .analyze does not allocate a Set per call. Mirrors Passive::NO_DISABLED (kept local so
      # active.cr need not require passive.cr).
      NO_DISABLED = Set(String).new

      RULES = [PRIMARY, CorsReflection.new, CorsNullOrigin.new, ForbiddenBypass.new,
               NginxAliasTraversal.new, BackslashPowered.new,
               ErrorBasedSqli.new, BooleanBlindSqli.new, TimeBlindSqli.new,
               GraphqlIntrospection.new, LfiParamTraversal.new,
               OpenRedirect.new, HostHeaderInjection.new,
               CrlfInjection.new, PathNormalizationBypass.new,
               UrlRewriteBypass.new, Ssti.new,
               RequestSmuggling.new,
               SsrfOast.new, CmdInjectionOast.new, XxeOast.new, RfiOast.new,
               RateLimitBypass.new, ForbiddenMethodBypass.new,
               InsecureHttpMethods.new, JwtSignatureNotVerified.new,
               NosqlOperatorInjection.new, ExposedFiles.new, OpsEndpoints.new,
               Log4ShellOast.new, ApiDocsActive.new,
               WebSocketOriginActive.new, VerboseError.new,
               OAuthRedirectUri.new, SourcemapActive.new,
               CmdInjection.new, CmdInjectionTimeBased.new, GraphqlBatching.new,
               NextjsMiddlewareBypass.new, JavaDeserializationOast.new,
               GraphqlCsrf.new, JwtKeyConfusion.new, BackendRequestInjection.new,
               CsrfTokenUnchecked.new, ReflectedContext.new, ReflectedQuery.new, SsrfError.new,
               IdentityHeaderBypass.new, ApiVersionBypass.new, SignedUrlUnchecked.new,
               DirectoryListingActive.new, CloudBucketListingActive.new,
               ReflectedPath.new, ReflectedNavigation.new, PathSegmentTraversal.new,
               JsonpActive.new, CsrfUnprotected.new, CsrfAsGet.new] of Rule

      # The WHOLE probe request, marked as bytes the session-binding pass must copy through
      # untouched (`Fuzz::Backend#send`'s `verbatim`). Not a convenience — the provenance of
      # every byte in `plan.request` is "something other than an operator writing a `$NAME`":
      #
      #   * Every rule in `active/` builds its request from the CAPTURED request
      #     (`detail.request_head` / `detail.request_body` / `detail.row`) and splices in its
      #     own gori-generated canary. Real captured traffic is full of `$NAME`-shaped bytes
      #     nobody typed — Mongo `$ne`/`$gt`/`$where`, JSON Schema `$ref`/`$schema`, and a
      #     GraphQL operation, which is MADE of `$variable` references (we ship a GraphQL rule
      #     precisely because we expect to see them). The `$`+`[A-Za-z_]`+`[A-Za-z0-9_]*`
      #     grammar has no delimiter requirement, so with an extract rule named `id` up, the
      #     captured `query GetUser($id: ID!)` went out as
      #     `query GetUser(<live session token>: ID!)` — a real credential in the target's
      #     access log, inside a request nobody authored (and no longer valid GraphQL, so the
      #     rule's differential measured a parse error), while the scan reported itself clean.
      #   * No rule authors a `$NAME` of its own: `grep '\$[A-Za-z_]' active/*.cr` is empty
      #     outside comments. And no operator STRING reaches a rule at all — `Options` is two
      #     Bools (allow_unsafe, aggressive). This is an automated sweep over stored evidence,
      #     not an operator draft: there is no editor, no `--payloads`, no template here.
      #
      # So there is nothing in this buffer that is eligible to expand, and one span covering
      # it is the honest description — not a blunt instrument standing in for per-rule spans.
      # (The miner's `Inject.apply_with_spans` marks the INJECTED material verbatim and lets
      # the captured seed resolve; here the polarity is inverted, because here the captured
      # request IS the test case rather than the template around it.)
      #
      # The one caller carrying operator-authored bytes is `Scan.scan_repeaters`, whose
      # `detail_from_repeater` blob is a MIX of editor text and a captured seed with no
      # provenance marks anywhere in the store — there is no span to track, so the choice is
      # expand-everything or expand-nothing. Nothing is load-bearing on that path today
      # anyway: it bypasses `Repeater::Plan`, so an env var `$KEY` already goes out literal
      # and only a session binding ever resolved. Erring to "nothing expands" costs a visible
      # 401 on a probe; erring the other way costs a live credential on the wire, silently.
      # Widening this back is a provenance signal on FlowDetail, never a re-widening here.
      #
      # Spelled as `Fuzz::Backend.all_verbatim` at every call site — including the SECOND send
      # loop in `Probe::Analyzer#execute_active` (the live TUI path, which never enters
      # `.analyze`). The reason this defect survived is that the two loops look
      # interchangeable, so they share one spelling and cannot drift again.
      #
      # Probe marks whole-buffer AT THE CALL SITE rather than taking `Fuzz::Sender`'s
      # `evidence:` flag, because of the inverted polarity argued above: the flag says "this
      # engine's buffer is a capture", which is true here, but probe reaches the sender through
      # `Scan.scan_repeaters` too, whose blob is mixed. Marking at the call site keeps the
      # decision next to the reasoning for it.
      #
      # (This block documents the `Fuzz::Backend.all_verbatim` call in `Breaker::Turn#send`, which
      # both send loops reach through `ask` below. It used to document a `Probe::Active.all_verbatim`
      # twin of the same one-liner; the two were collapsed onto `Fuzz::Backend`'s, which is the
      # type every call site already holds.)

      # Compact per-flow request-count label for the Rules sub-tab + manual-run estimate:
      # "1 req/flow" for the fixed-cost rules, "4–8 req/flow" for the differential BackslashPowered.
      def self.estimate_label(rng : Range(Int32, Int32)) : String
        rng.begin == rng.end ? "#{rng.begin} req/flow" : "#{rng.begin}–#{rng.end} req/flow"
      end

      # A flow no probe may be built from: one a Match&Replace stub answered (#511), or the
      # proof of an earlier finding (`Probe::Proof`), whose request already carries gori's own
      # payload. Re-probing the second would grow History by a proof per proof.
      def self.refused_flow?(row : Store::FlowRow) : Bool
        row.short_circuited? || row.probe_proof?
      end

      # Nor one that the edge answered with a challenge for the browser: the application was not asked, and
      # is not when the request goes out again.
      def self.refused_flow?(detail : Store::FlowDetail) : Bool
        refused_flow?(detail.row) || (detail.response_head.try { |head| CHALLENGES.any? { |name| AsciiBytes.contains_ci?(head, name) } } || false)
      end

      private CHALLENGES = {"\ncf-mitigated: challenge".to_slice, "\nx-amzn-waf-action: challenge".to_slice, "\nx-amzn-waf-action: captcha".to_slice}

      # Attach to each detection the exchange its rule decided on (`Detection#leg`, an index into
      # `results`). Shared by both send loops. The bytes are the ones the sender put on the wire;
      # a backend that reports none (a spec double) falls back to what the plan built.
      def self.with_proof(dets : Array(Detection), plan : Plan, results : Array(Repeater::Result),
                          detail : Store::FlowDetail) : Array(Detection)
        return dets if dets.empty?
        followups = results.size - 1 - plan.pipeline.size
        sent = [plan.request] + plan.followups.first({followups, 0}.max) + plan.pipeline
        dets.map do |d|
          result = results[d.leg]? || next d
          request = result.wire || sent[d.leg]? || next d
          d.copy_with(proof: Proof.new(request, result, detail.row, transport(detail)))
        end
      end

      # Would `analyze` with this `seen` set send anything for `detail`? True when at least one
      # enabled rule applies (non-nil `dedup_key`) to a surface not already probed. Cheap —
      # `dedup_key` builds no canary and no request — so a headless scan asks it before charging
      # its active budget, and a flow that only repeats probed surfaces costs no budget unit.
      #
      # A short-circuited flow is NOT fresh: `analyze` refuses it outright (#511, the guard
      # below) and never sends or records anything, so charging the budget for one would let
      # repeat Match&Replace-stubbed captures exhaust `active_limit` before a real endpoint is
      # reached — the exact "cap spent on one surface" failure `seen` exists to prevent. The TUI
      # path skips these the same way (`maybe_enqueue_active`).
      def self.fresh?(detail : Store::FlowDetail, opts : Options, disabled : Set(String),
                      seen : Set(String)) : Bool
        return false if refused_flow?(detail)
        RULES.any? do |rule|
          next false if Probe.rule_disabled?(rule.info.id, disabled)
          key = rule.dedup_key(detail, opts)
          !key.nil? && !seen.includes?(key)
        rescue
          true # a rule that raises is analyze's to isolate and report, not this gate's to hide
        end
      end

      # Take for `detail` every surface of it that is still free. Returns all of its surfaces, and
      # whether one of them was free. `fresh?` for a scan that queues its flows: it has to know
      # before the flows ahead of this one were probed. Hashes, because the keys of a whole
      # capture are kept.
      def self.claim(detail : Store::FlowDetail, opts : Options, disabled : Set(String),
                     claimed : Set(UInt64)) : {Array(UInt64), Bool}
        keys = [] of UInt64
        return {keys, false} if refused_flow?(detail)
        fresh = false
        RULES.each do |rule|
          next if Probe.rule_disabled?(rule.info.id, disabled)
          next unless key = rule.dedup_key(detail, opts).try(&.hash)
          keys << key
          fresh = true if claimed.add?(key)
        rescue
          fresh = true # `analyze`'s to isolate and report, as in `fresh?`
        end
        {keys, fresh}
      end

      # The plan `analyze` should send for one rule, or nil to skip it. When a `seen` set is
      # given, a surface already probed (its `dedup_key` in the set) is rejected before the plan
      # is built, and the key of a plan that WILL be sent is recorded — the headless twin of the
      # analyzer's `@active_seen`. Without a set, every rule with a plan is sent.
      # `whole`: what is asked about this very request is asked again (see `analyze`).
      private def self.planned(rule : Rule, detail : Store::FlowDetail, opts : Options,
                               seen : Set(String)?, whole : Bool) : Plan?
        seen = nil if whole && !rule.origin_wide?
        if seen
          key = rule.dedup_key(detail, opts)
          return nil if key.nil? || seen.includes?(key)
        end
        plan = rule.plan(detail, opts)
        return nil unless plan
        seen.try &.<<(plan.dedup_key)
        plan
      end

      # What origins answered earlier scans, which spares the next one a question. A server that was fixed or
      # is reached by another address since may answer otherwise, so a scan that was asked for starts anew.
      def self.forget_origins : Nil
        NginxAliasTraversal::REFUSED.clear
        CrlfInjection::ASKED.clear
        JwtKeyConfusion::KEYLESS.clear
        UrlRewriteBypass::ROOTS.clear
        CloudBucketListingActive::REFUSED.clear
      end

      # The followups, in order, until the rule says the results so far settle it
      # (`Rule#stop_after?`). One that cannot change the verdict is not sent, and `Evidence::UNSENT`
      # keeps its place in `results`. One home for both send loops: `analyze` below and
      # `Analyzer#execute_active`.
      def self.send_followups(rule : Rule, plan : Plan, turn : Breaker::Turn, results : Array(Repeater::Result),
                              detail : Store::FlowDetail, answers : Answers) : Nil
        plan.followups.each_index do |i|
          break if rule.stop_after?(plan, results)
          waits_for = plan.standby[i]?
          if (waits_for && !rule.turned_down?(plan, results[waits_for], detail)) || rule.needless?(plan, results, detail)
            results << Evidence::UNSENT
          elsif made = rule.followup(plan, results, detail, i)
            plan.followups[i] = made # what `with_proof` reads
            results << ask(plan, i + 1, made, turn, answers)
          else
            results << Evidence::UNSENT
          end
        end
      end

      # The answer to request `index` of `plan` (0 is the primary), from an earlier check of the same
      # flow where the plan allows that. Both send loops go through here. The captured request is
      # asked anew unless it is a GET: a login that succeeds is what clears the count of those that
      # did not.
      def self.ask(plan : Plan, index : Int32, request : Bytes, turn : Breaker::Turn, answers : Answers) : Repeater::Result
        get = request[0, 4]? == "GET ".to_slice
        return answers.another(request) { turn.send(request, plan.timed) } if get && plan.again == index
        answers.fetch(request, index < plan.shared && (index > 0 || get)) { turn.send(request, plan.timed) }
      end

      # The `{http2, http3}` pair an active probe of `detail` rides. A rule picks its craft
      # family from the flow's transport (`RequestSmuggling` sends H2.CL / H2.TE for a
      # field-framed flow), so the sender has to ride the transport the rule planned for: the
      # same crafts over HTTP/1.1 make an ordinary server wait for the declared body, and that
      # wait is exactly the signal the rule reports.
      def self.transport(detail : Store::FlowDetail) : {Bool, Bool}
        row = detail.row
        Repeater::H3Engine.replay_transport(detail.http_version, row.scheme, row.host, row.port)
      end

      # The sender one active scan of `detail` uses. `analyze` here and the live `Analyzer`
      # both build it, so the two loops dial the same way.
      #
      # Keep-alive, because this ONE sender then serves a whole RULES loop — every rule's
      # primary probe, its followups and its pipeline, all to the same origin. The comment on
      # `Fuzz::Sender#initialize` used to file Probe Active under "nothing to amortise"; that
      # was written for a one-shot sender and is the opposite of what these loops do.
      # `idle_conns: 1` because both loops are sequential: one socket is the most that can
      # ever be checked out. The caller closes it. `wire` is what the senders of a scan share, see
      # `WireSender`.
      def self.sender(detail : Store::FlowDetail, outbound : Outbound, verify_upstream : Bool,
                      timeout : Time::Span, overrides : Gori::HostOverrides?, wire : Wire) : Fuzz::Sender
        row = detail.row
        http2, http3 = transport(detail)
        WireSender.new(Fuzz::Origin.new(row.scheme, row.host, row.port), outbound, http2,
          verify_upstream, wire, timeout: timeout, keep_alive: true, idle_conns: 1,
          overrides: overrides, http3: http3)
      end

      # A refused or failed send is NOT an exception — `Fuzz::Sender` returns an
      # errored Result for a sandbox block, an unbound binding, a connect failure —
      # so `analyze`'s rescue cannot see it and `next` alone made it invisible. With
      # Sandbox on and nothing in scope, EVERY probe was refused and the operator
      # read `0 issues` / MCP emitted no `scan_errors` key at all: indistinguishable
      # from a clean target. `Miner::Engine#first_error` and the TUI analyzer's
      # `emit_active_error` both name this; probe active is the one automated sweep
      # that never got the #491 treatment.
      #
      # Deduped per flow per reason: 14 rules refused for the same cause would
      # otherwise push 14 identical rows at the caller for one flow.
      private def self.report_refusal(result : Repeater::Result, detail : Store::FlowDetail, refusals : Set(String),
                                      on_error : Proc(String, Exception, Nil)?) : Nil
        err = result.error
        if err && refusals.add?(err)
          on_error.try &.call("flow #{detail.row.id}", Gori::Error.new(err))
        end
      end

      # Synchronously execute enabled Active rules against a flow (for headless / CLI scans).
      # `outbound` is the REQUIRED scope decision (Gori::Outbound): a Sandbox block or an
      # explicit exclude rule HARD-blocks the probe at the socket seam even when the caller
      # bypassed its own include gate (--allow-unscoped). Required rather than optional
      # precisely so a new caller cannot forget it.
      # `overrides` is the project's HOST OVERRIDES table, and it is REQUIRED for exactly the
      # same reason — retroactively. It was `Fuzz::Sender`'s optional trailing argument, this
      # method never named it at all, and so every probe gori has ever sent from a headless
      # scan dialed whatever DNS resolved while the operator's routing table sat there being
      # ignored. Nothing failed and nothing was logged: the probes went out, the findings were
      # real findings about the WRONG host. Optionality is what made that possible, so it is
      # gone. Nil is still a legitimate value (a spec with an injected backend has no project),
      # but it is now a value someone chose.
      #
      # It cannot widen containment. The override moves only the TCP connect target;
      # `Fuzz::Origin`'s host is what `outbound` judged and what SNI, the certificate check and
      # the `Host` header keep carrying, so the scope verdict above is computed on the name the
      # operator scoped, never on the address gori ends up dialing.
      # `backend` overrides the default Fuzz::Sender so specs can drive the rules without a
      # socket; it is wrapped in Fuzz::GatedBackend so an injected backend is gated too.
      # `opts` widens the method gate / raises caps (manual unsafe opt-in, AGGRESSIVE mode).
      # `disabled` holds the RuleInfo#ids the operator turned off in the Rules sub-tab — the same
      # set the TUI analyzer filters on before enqueueing (analyzer.cr's maybe_enqueue_active), so
      # a headless scan honours that config too instead of silently running every built-in.
      # `on_error` (optional) is called with the failing rule's id when a rule raises; see the
      # per-rule rescue below for why that isolation exists at all.
      # `on_oob` (optional) receives each OUT-OF-BAND candidate a plan planted, once its probe
      # actually went out. It is a callback rather than a Store write because this module is
      # deliberately Store-free (rules depend only on the codec, the body decoder and the
      # sender); the caller that owns a Store — `Probe::Scan`, the TUI analyzer — persists it.
      # A caller that passes nothing simply does not participate in out-of-band checks.
      # `on_plant` (optional) receives the rule id and the params of each plan whose probe went
      # out, under the same condition and for the same reason: the caller that owns a Store
      # records the canaries (`Probe::Planted.record`) for the second-order reflection rule.
      # `coverage` (optional) collects the checks that got no usable answer; see `Coverage`.
      # `breaker` ends this flow's checks once the origin no longer answers; a scan passes its own,
      # shared by every flow of it. The caller asks it `held?` before calling. `on_give_up`
      # (optional) says that this flow was cut short.
      # `wire` is shared by everything a scan sends at the same time, see `WireSender`.
      # `stop` (optional) is asked between two checks: a flow can have minutes of them left.
      # `seen` (optional) is a caller-owned set of `Plan#dedup_key`s already probed. When given,
      # a rule whose key is in it is skipped and every key this call probes is added, so a scan
      # over many captures of one endpoint probes it once — the headless twin of the analyzer's
      # `@active_seen`. Nil keeps the old one-flow-in-isolation behaviour. With `whole` only the rules
      # whose question is about the origin look at it (`Rule#origin_wide?`), for a request that somebody
      # composed and is worth its own answers.
      def self.analyze(detail : Store::FlowDetail, verify_upstream : Bool = true,
                       timeout : Time::Span = 10.seconds, *, outbound : Outbound,
                       overrides : Gori::HostOverrides?,
                       backend : Fuzz::Backend? = nil, opts : Options = Options::DEFAULT,
                       disabled : Set(String) = NO_DISABLED,
                       on_error : Proc(String, Exception, Nil)? = nil,
                       on_oob : Proc(String, OutOfBand::Candidate, Nil)? = nil,
                       on_plant : Proc(String, Array(Param), Nil)? = nil,
                       seen : Set(String)? = nil,
                       whole : Bool = false,
                       coverage : Coverage? = nil,
                       breaker : Breaker = Breaker.new(timeout),
                       on_give_up : Proc(Nil)? = nil,
                       wire : Wire = Wire.new,
                       stop : Proc(Bool)? = nil) : Array(Detection)
        # A short-circuited flow is refused before a single probe is sent (#511). Its baseline
        # response came from a Match&Replace stub, not from the origin, so every differential
        # this builds would be measuring the rule — and the probes themselves WOULD reach the
        # origin (Active dials directly, not through the proxy), so the comparison is between
        # two different responders. Same refusal, same reason, as `Passive.analyze`.
        return [] of Detection if refused_flow?(detail)
        out = [] of Detection
        # Fuzz::Sender gates itself, so it is never double-wrapped; only an injected
        # backend needs GatedBackend to reach the same decision. Closed in the ensure below.
        sender = if base = backend
                   Fuzz::GatedBackend.new(base, outbound).as(Fuzz::Backend)
                 else
                   Active.sender(detail, outbound, verify_upstream, timeout, overrides, wire)
                 end

        # Send-refusal reasons already reported for THIS flow (see the `result.ok?` branch).
        refusals = Set(String).new
        turn = breaker.turn(Breaker.origin(detail.row, overrides), detail, sender)
        answers = Answers.new
        RULES.each do |rule|
          break if turn.over? || stop.try(&.call)
          # `rule_disabled?` (not a bare `disabled.includes?`) so a DEFAULT-OFF rule is skipped
          # on a fresh project even though its id is absent from the set — see DEFAULT_DISABLED_RULES.
          next if Probe.rule_disabled?(rule.info.id, disabled)
          # ISOLATE each rule. Without this, one rule raising in plan/detections_all took down
          # the whole scan — every rule after it AND (via Scan.scan_flows) every remaining flow,
          # discarding findings already collected. The TUI path has always had this: the analyzer
          # wraps each rule in its own rescue (analyzer.cr's execute_active), so the same rule
          # that merely gets skipped in the TUI used to kill a `gori run probe` / MCP probe_scan
          # batch outright. Send FAILURES are not exceptions (Fuzz returns an errored Result and
          # `result.ok?` skips), so what this catches is a rule bug on hostile input.
          begin
            # `seen` is the scan's surface dedup — the same `dedup_key` set the TUI analyzer
            # keeps in `@active_seen`. `planned` rejects a repeat surface WITHOUT building its
            # plan, and records the key before the send, so a surface whose probe failed is not
            # retried by every later capture of it. nil ⇒ nothing to send for this rule.
            plan = planned(rule, detail, opts, seen, whole)
            next unless plan
            result = ask(plan, 0, plan.request, turn, answers)
            record_planted(rule, plan, result, on_oob, on_plant)
            turn.note(result, answers.replayed?)
            unless result.ok?
              answers.unanswered(rule, plan)
              coverage.try &.judged(rule, detail, [result], found: false)
              report_refusal(result, detail, refusals, on_error)
              next
            end
            results = [result]
            # Same verbatim marking as the primary above — a followup is built by the same
            # rule from the same captured request, so a differential whose baseline resolved
            # `$id` and whose followup did not would be measuring the substitution.
            send_followups(rule, plan, turn, results, detail, answers)
            answered = results.dup
            # THEN the pipeline group (if any): a same-connection sequence sent on ONE dedicated
            # socket via `send_pipeline`, results appended in order so `detections_all` sees
            # `[primary, followups…, pipeline…]`. Only the request-smuggling / desync rule ships
            # one; empty for every other rule = a strict no-op. Kept BYTE-IDENTICAL to the
            # analyzer's twin loop (`execute_active`) — `active_binding_provenance_spec` exists so
            # the two cannot drift, the reason the followup marking sits on both.
            results.concat(sender.send_pipeline(plan.pipeline, plan.probe_timeout)) unless plan.pipeline.empty?
            dets = rule.detections_all(plan, results, detail)
            coverage.try &.judged(rule, detail, answered, found: !dets.empty?)
            out.concat(with_proof(dets, plan, results, detail))
          rescue ex
            on_error.try &.call(rule.info.id, ex)
          end
        end
        answers.give_back(seen, turn)
        on_give_up.try(&.call) if turn.over?
        out
      ensure
        # Release the keep-alive pool's parked socket. In the ensure so a rule that escapes
        # the per-rule rescue above still cannot leak an fd. A no-op on the injected-backend
        # path, whose `close` is empty.
        sender.try(&.close)
      end

      # The primary carried whatever payloads this plan planted, and it went out — so the
      # probes are now OUTSTANDING and must be recorded before anything else can fail.
      # Recorded here rather than at plan time because a payload that never reached the
      # target is not outstanding, and a row for it would sit unmatched forever, reading
      # as "we asked and nothing answered" when in fact nobody was ever asked. A read
      # timeout DID reach it (the write finished first), so it is outstanding too.
      private def self.record_planted(rule : Rule, plan : Plan, result : Repeater::Result,
                                      on_oob : Proc(String, OutOfBand::Candidate, Nil)?,
                                      on_plant : Proc(String, Array(Param), Nil)?) : Nil
        return unless result.ok? || result.timed_out?
        plan.oob.each { |c| on_oob.try &.call(rule.info.id, c) }
        on_plant.try &.call(rule.info.id, plan.params)
      end
    end
  end
end
