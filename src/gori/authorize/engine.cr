require "../store/models"
require "../fuzz/engine"
require "../host_overrides"
require "../repeater/exchange_meta"
require "../repeater/flow_request"
require "../outbound"
require "../session_refresh/hook"
require "./body_diff"
require "./identity"
require "./lane"
require "./passive"
require "./patience"
require "./round"
require "./verdict"

module Gori
  module Authorize
    ACTIVE_TIMEOUT = 15.seconds

    # The conditional request header fields (RFC 9110 §13), dropped from a SAFE request's
    # replay (see `Engine#drop_conditional_headers`).
    #
    # ALL FIVE, not just the two cache validators a browser sends on a revalidation. Every one
    # of them hands the SERVER a precondition to evaluate, and the answer to that precondition
    # depends on state THE CAPTURE happened to hold — never on who is asking. That is the same
    # split the two-header version was written to remove, arriving through the other three:
    #
    #   * `If-Range` on a resumed download replays as `206 Partial Content` for whoever still
    #     matches the recorded validator and `200` + the whole entity for whoever does not.
    #     Two status classes, wildly different sizes, and the row reads `Review`.
    #   * `If-Match` / `If-Unmodified-Since` answer `412 Precondition Failed` once the
    #     validator has moved on — a `4xx` against the baseline's `2xx`, which is the exact
    #     shape a real enforcement looks like.
    #
    # Either way the run's verdict is decided by a PRECONDITION rather than by access control,
    # which is precisely what `drop_conditional_headers` says it exists to prevent.
    CONDITIONAL_HEADERS = ["If-None-Match", "If-Modified-Since", "If-Match",
                           "If-Unmodified-Since", "If-Range"]

    # One (request × identity) outcome: the metrics a row shows, the verdict against the
    # baseline, and the bytes that let the detail pane diff this response against the
    # baseline's. `request` is the exact overlaid bytes sent, kept as evidence.
    struct Trial
      # What happened on the wire past what the row shows, for the History row an issue files
      # (`HistoryRecord`). `refused`: gori's own gate stopped the request before the socket, so
      # there was no exchange. `incomplete`: the body held is not all of it
      # (`Repeater::Result#incomplete?`), other than at a bound gori chose.
      record Exchange, sent_at : Time, refused : Bool = false, incomplete : Bool = false

      getter identity : String
      getter? baseline : Bool
      getter meta : Repeater::ExchangeMeta
      getter verdict : Verdict
      getter delta : String? # `ExchangeMeta.delta` vs baseline; nil for the baseline row
      getter summary : ResponseSummary
      getter request : Bytes
      getter response_head : Bytes?
      getter response_body : Bytes?
      # The object id this trial asked for, on an object id test (`ObjectIds`); nil elsewhere.
      # Such a target holds one baseline PER id, so a trial is read against the baseline that
      # carries the same one (`Target#baseline_for`).
      getter object : String?
      # The object id test's credential-less request: the measure of "public", not an identity
      # under test, so `Target#compared` leaves it out.
      getter? control : Bool
      # Why this verdict is weaker than the comparison alone would make it, in a few words.
      getter note : String?
      # nil for an identity that was not sent (`Verdict::NoEffect`).
      getter exchange : Exchange?

      def initialize(@identity, @baseline, @meta, @verdict, @delta, @summary,
                     @request, @response_head, @response_body,
                     @object : String? = nil, @control : Bool = false, @note : String? = nil,
                     @exchange : Exchange? = nil)
      end

      # Did this identity's request reach the socket?
      def sent? : Bool
        !@verdict.no_effect? && !not_asked? && !@exchange.try(&.refused)
      end

      # The error of an identity left out because the baseline got no answer (`Round#leave_out`).
      # `Patience::SILENT` is that of a whole request.
      NOT_ASKED = "not sent: the baseline got no answer, so there is nothing to compare with"

      def not_asked? : Bool
        @summary.error.in?(NOT_ASKED, Patience::SILENT)
      end

      # Did the answer ask for a sign-in, by its status, where it leads or what it is? A 403 does not:
      # it knows who asked.
      def asked_to_sign_in? : Bool
        @summary.unauthenticated? || @note.in?(Round::SIGN_IN_NOTES)
      end

      def copy_with(*, verdict : Verdict = @verdict, object : String? = @object,
                    control : Bool = @control, note : String? = @note) : Trial
        Trial.new(@identity, @baseline, @meta, verdict, @delta, @summary,
          @request, @response_head, @response_body, object, control, note, @exchange)
      end

      # This trial without the bytes only the TUI's detail pane reads: the sent request and the
      # response body (up to the body cap each) are dropped, the response HEAD is kept (cache
      # deception classifies it). Every field a verdict, a row or a summary reads — `meta`,
      # `verdict`, `delta`, `summary` — was computed off those bytes already and is carried
      # unchanged. For a headless surface that HOLDS its targets (`--format json`, an MCP job),
      # where keeping bodies nobody will ever print is what made a run's memory grow with it.
      def without_bytes : Trial
        Trial.new(@identity, @baseline, @meta, @verdict, @delta, @summary,
          Bytes.empty, @response_head, nil, @object, @control, @note, @exchange)
      end
    end

    # Every identity's trial for ONE seeded request.
    struct Target
      getter flow_id : Int64?
      getter method : String
      getter url : String
      getter trials : Array(Trial)
      # Sends the OUTBOUND gate refused before the socket — Sandbox mode, or an explicit
      # EXCLUDE rule — and the first refusal's text. Carried because a run where every send
      # was refused otherwise reports as `ran N · no identity matched the baseline`: a clean
      # bill of health for traffic that never left. `Fuzz::Backend#blocked`'s own comment names
      # that false negative as the worst way this can fail.
      getter blocked : Int64
      getter blocked_reason : String?
      # Which part of the request held the object id (`path 2`, `?user_id`), on an object id
      # test. nil for an ordinary run.
      getter object_position : String?
      # Sends that are no identity's trial: the baseline asked once more (`Round#settle`), and those a
      # rate limit turned away before the one that counts (`Patience`).
      getter repeats : Int32

      def initialize(@flow_id, @method, @url, @trials, @blocked = 0_i64, @blocked_reason = nil,
                     @object_position : String? = nil, *, @repeats : Int32 = 0)
      end

      # Every trial `without_bytes` — see there. Nothing a verdict or a count reads changes.
      def without_bytes : Target
        Target.new(@flow_id, @method, @url, @trials.map(&.without_bytes), @blocked, @blocked_reason,
          @object_position, repeats: @repeats)
      end

      # Nothing in this request actually reached the origin.
      def fully_blocked? : Bool
        @blocked > 0 && @trials.reject(&.verdict.no_effect?).all?(&.meta.errored?)
      end

      # NOT ONE non-baseline identity produced a comparison: every one of their sends failed —
      # or there was no non-baseline identity to send — so this request is evidence of nothing.
      #
      # This needs saying because the absence of a finding looks exactly like a clean one. A
      # request whose every trial errored has `same_count == 0` and no `review` verdict, so a
      # summary built out of those two counts calls it ENFORCED — "no identity matched the
      # baseline · access control appears enforced" — about a target that answered nothing at
      # all. It is the false negative `blocked` exists to keep out of the report, arriving
      # through the other door: "the server held" and "we could not reach the server" are
      # opposite findings and must never share a word.
      #
      # An EMPTY non-baseline set answers true, and the `!non.empty? &&` guard that used to
      # stand here is why it did not. The split this predicate names is exclusive — a request
      # either produced a comparison or it did not — so it has to be decided by the SUM of the
      # comparisons, not by first counting the rows: with every trial flagged baseline (two
      # identities both carrying `baseline:true`, which nothing refused) there were zero
      # comparisons and zero rows to count, the guard returned false, and MCP's
      # `authorize_verdict` fell past every arm to `enforced` — the strongest clean bill of
      # health this tool can give, for a request that compared nothing at all. `Plan` now
      # refuses that identity set outright (`MultipleBaselines`) and `order_baseline_first`
      # cannot build one; this is the third layer, and the one that holds for any caller.
      def uncompared? : Bool
        compared.all?(&.verdict.error?)
      end

      # The non-baseline trials that were actually sent — what an aggregate verdict reads. A
      # `NoEffect` trial is neither a match nor a difference: it compared nothing. Nor does an
      # object id test's credential-less control count: it is not an identity under test.
      def compared : Array(Trial)
        @trials.reject { |t| t.baseline? || t.control? || t.verdict.no_effect? }
      end

      # Identities this request says nothing about: their overlay changes no byte of it, so
      # nothing was sent for them. Counted because the aggregate reads only `compared`, and an
      # `enforced` row must not speak for an identity that was never tried.
      def untested_count : Int32
        @trials.count { |t| t.verdict.no_effect? && !t.baseline? && !t.control? }
      end

      # Requests that reached the wire: a `no_effect` trial and one without a baseline to compare it
      # with are never sent, and a gate-refused one never left gori.
      def sent_count : Int32
        @trials.count { |t| !t.verdict.no_effect? && !t.not_asked? } + @repeats - @blocked.to_i
      end

      # `uncompared?` for the reason a NETWORK gives — the socket-level twin of
      # `fully_blocked?`. The two are split because an operator fixes them differently (a
      # scope rule versus a route), and `fully_blocked?` wins when both apply: gori refusing
      # to send is the more specific fact about a send that never happened.
      def unanswered? : Bool
        !fully_blocked? && uncompared?
      end

      # `unanswered?` where the BASELINE did answer: the host is reachable, and only the other
      # identities' sends failed — so "check the host is reachable" is the wrong next step.
      def baseline_only_answered? : Bool
        unanswered? && !compared.empty? && @trials.any? { |t| t.baseline? && t.summary.error.nil? }
      end

      def baseline : Trial?
        @trials.find(&.baseline?)
      end

      # The baseline `trial` was judged against: the only one, or the one for the same object id.
      def baseline_for(trial : Trial) : Trial?
        @trials.find { |t| t.baseline? && t.object == trial.object }
      end

      # The BASELINE was refused (4xx), faulted (5xx) or sent to sign in, so this request anchors nothing:
      # `Judge.verdict` demotes every comparison against it to `Review` rather than letting a
      # matching denial read as a bypass. Surfaced so a surface can SAY that, because the
      # demotion is otherwise invisible — the row simply stops being red, and an operator
      # whose baseline credential expired needs to be told which fact to go fix.
      def baseline_denied? : Bool
        !baseline_denied_reason.nil?
      end

      # What it answered, for a surface writing the sentence ("the baseline itself answered 403")
      # — read off the SAME field the predicate tests, so the two can never disagree.
      def baseline_denied_reason : String?
        denied = @trials.find { |t| t.baseline? && t.summary.denied? }.try(&.summary) || return nil
        denied.denial || "answered #{denied.status}"
      end

      # Non-baseline identities whose response matched the baseline — the rows worth a look,
      # since a low-privilege identity seeing baseline content is a likely access-control bypass.
      def same_count : Int32
        @trials.count { |t| !t.baseline? && t.verdict.same? }
      end
    end

    # Replays a captured request under a set of identities and judges each against the
    # baseline. Headless and backend-injectable: the default backend dials through a real
    # `Fuzz::Sender` (scope-gated, capture-bypassing — exactly Probe active's path), while a
    # spec passes a factory returning a fake `Fuzz::Backend`.
    class Engine
      alias BackendFactory = Proc(Fuzz::Origin, Bool, String?, Fuzz::Backend)
      # The backend for a flow captured over HTTP/3, when the engine has one. Separate from
      # `BackendFactory` so that a spec's three-argument factory stays the whole contract for
      # everything else: without it such a flow is replayed through `BackendFactory` as HTTP/2.
      alias H3BackendFactory = Proc(Fuzz::Origin, String?, Fuzz::Backend)

      # The live engine's Outbound, so a run's `stop` also ends a wait for the project budget.
      def initialize(@backend_factory : BackendFactory, @outbound : Gori::Outbound? = nil,
                     @h3_backend_factory : H3BackendFactory? = nil,
                     @lane_factory : BackendFactory? = nil, *, @timeout : Time::Span = ACTIVE_TIMEOUT,
                     @pause : Time::Span = Patience::PAUSE)
        @patience = {} of Fuzz::Origin => Patience
      end

      # One per origin for all the flows of a run: a limit one of them trips holds the others too.
      private def patience(origin : Fuzz::Origin, stop : Proc(Bool)?) : Patience
        patience = @patience[origin] ||= Patience.new(@timeout, @pause)
        patience.stop = stop
        patience
      end

      # Connections for one worker of a run over many flows, which closes it. Without a factory
      # for them (a spec's fake) each is made the way a single run makes its own.
      def lane : Lane
        Lane.new(@lane_factory || @backend_factory)
      end

      # The live engine: sends through `Fuzz::Sender`, scope-gated by `outbound`.
      #
      # `overrides` is the project's HOST OVERRIDES table, and it is a REQUIRED keyword for
      # the same reason `Probe::Active.analyze`'s `outbound` is: it was optional, every one of
      # this seam's callers forgot it, and the result was silent. A nil here is a legitimate
      # answer (no project in play, a spec that never dials) but it has to be an answer someone
      # gave. It only moves the TCP connect target — SNI, the certificate hostname, the Host
      # header and the scope verdict all keep the ORIGIN's own host — so it can neither widen
      # the scope decision `outbound` already made nor disguise where a send went.
      #
      # Which OBJECT to pass differs by surface, and the difference is load-bearing (see
      # `HostOverrides`' constructor): a live TUI passes `session.host_overrides`, the ONE
      # mutex-guarded instance the Project tab edits in place, so an override the operator
      # fixed a moment ago is honoured by the next replay. A headless CLI/MCP call passes its
      # own `HostOverrides.load(store)` snapshot, which is all a one-shot run can observe
      # anyway and is what every sibling headless sender already does.
      def self.live(outbound : Gori::Outbound, verify_upstream : Bool,
                    timeout : Time::Span = ACTIVE_TIMEOUT,
                    *, overrides : Gori::HostOverrides?) : Engine
        # keep_alive: FALSE for one flow on its own, unlike every other sweep in gori. A run over
        # many keeps connections in a `Lane`, one set per identity. The whole point of the second
        # request is that it carries different credentials, and connection-oriented auth
        # (NTLM, Negotiate — ordinary on internal engagements) authenticates the CONNECTION,
        # not the message: reusing the socket would serve an identity that DROPS Cookie /
        # Authorization the baseline's content anyway, and the run would report a bypass that
        # does not exist. A handshake per identity is the price of the property under test.
        #
        # slot_overlay: FALSE, for the same property and the same failure. Every other send
        # seam wears the ACTIVE session slot; this one supplies the identity itself, once per
        # send, and the comparison IS the measurement. With the active slot writing over the
        # top, the "anonymous" identity keeps the slot's Cookie, the baseline stops carrying
        # its own, every response matches, and the tab reports a bypass on every queued row —
        # a finding manufactured entirely out of the operator having picked a send context in
        # another tab. `Fuzz::Backend.all_verbatim` cannot express this: it excludes bytes
        # from SUBSTITUTION, and the overlay writes whole header lines.
        new(->(origin : Fuzz::Origin, http2 : Bool, sni : String?) {
          Fuzz::Sender.new(origin, outbound, http2, verify_upstream, sni, timeout: timeout,
            slot_overlay: false, overrides: overrides).as(Fuzz::Backend)
        }, outbound, ->(origin : Fuzz::Origin, sni : String?) {
          Fuzz::Sender.new(origin, outbound, false, verify_upstream, sni, timeout: timeout,
            slot_overlay: false, overrides: overrides, http3: true).as(Fuzz::Backend)
        }, ->(origin : Fuzz::Origin, http2 : Bool, sni : String?) {
          Fuzz::Sender.new(origin, outbound, http2, verify_upstream, sni, timeout: timeout,
            slot_overlay: false, overrides: overrides, keep_alive: true, idle_conns: 1).as(Fuzz::Backend)
        }, timeout: timeout)
      end

      # Replay `detail` under every identity — baseline first, so the others can be judged
      # against it — each on a connection no other identity uses (see `live`). Identities beyond the baseline
      # are sent in the given order.
      #
      # `stop` is polled BEFORE each identity's send, so an operator's stop takes effect between
      # identities rather than only between requests. That distinction is a correctness one, not
      # a latency one — the same argument `Repeater`'s fuzzer view makes at `request_stop`: with
      # five identities configured, a stop that is only honoured between requests still puts
      # four more requests on a target the operator has already asked gori to leave alone (P4).
      #
      # Returns nil when `stop` fired before every identity had been sent. A PARTIAL set of
      # trials must not become a Target: the aggregate verdict reads "enforced" when every
      # non-baseline identity differed, and claiming that from identities that were never tried
      # says a resource is protected on the strength of a test that did not run — worse than a
      # false positive. The traffic that did go out is reported by the caller's run summary.
      #
      # `similar` is what an answer that is alike but not identical to the baseline's counts as
      # (`Judge.verdict`).
      def run(detail : Store::FlowDetail, identities : Array(Identity),
              stop : Proc(Bool)? = nil, *, request_target : String? = nil,
              similar : Verdict = Verdict::Review, lane : Lane? = nil) : Target?
        @outbound.try(&.halt=(stop)) if stop
        row = detail.row
        ordered = order_baseline_first(identities)
        origin = Fuzz::Origin.new(row.scheme, row.host, row.port)
        http2, http3 = Repeater::H3Engine.replay_transport(detail.http_version, row.scheme, row.host, row.port)
        base_bytes = shared_bytes(detail, request_target)
        # The captured SNI when it is not just the host (vhost routing, fronting): a replay without
        # it reaches a different virtual host and judges a request the capture never made.
        sni = Repeater::FlowRequest.captured_sni(detail)
        backend = (http3 ? @h3_backend_factory : nil).try(&.call(origin, sni)) ||
                  @backend_factory.call(origin, http2 || http3, sni)
        url = (target = request_target) ? Store::FlowRow.url_of(row.scheme, row.host, row.port, target) : row.url
        lane = nil if http3
        backend_for = ->(id : Identity, bytes : Bytes) {
          if lane && Lane.reusable?(row.method.upcase, bytes)
            lane.backend(origin, http2, sni, id.name)
          else
            backend
          end
        }
        round = Round.new(base_bytes, backend_for, origin, row.method.upcase, url, similar,
          request_target ? nil : detail, patience(origin, stop))
        begin
          return nil unless play(round, ordered, stop) # stopped part-way — see the note above
        ensure
          backend.close
        end
        Target.new(row.id > 0 ? row.id : nil, row.method, row.url, round.trials,
          round.blocked, round.blocked_reason, repeats: round.repeats)
      end

      # Every identity's send, then what the answers still need. False when `stop` cut it short.
      private def play(round : Round, ordered : Array(Identity), stop : Proc(Bool)?) : Bool
        ordered.each do |id|
          return false if stop.try(&.call)
          if why = round.pointless
            round.leave_out(id, why)
            next
          end
          # nil: the stop ended this identity's wait for the project budget, so it was never
          # sent and the set is partial (an Error trial here completed it).
          round.send(id) || return false
        end
        round.settle unless stop.try(&.call)
        true
      end

      # What every identity's request is built from.
      #
      # The REPLAYABLE bytes, not `request_head` + `request_body` glued together: a flow
      # captured through the proxy carries an ABSOLUTE-FORM request line
      # ("GET http://h/p HTTP/1.1"), which an origin dialed directly reads as a path of its
      # own — every identity then gets the origin's catch-all page and the verdicts describe
      # a request nobody made. `FlowRequest.build` is the one home for that rewrite (plus the
      # truncated-body re-frame and the h2 pseudo-header refusal).
      private def shared_bytes(detail : Store::FlowDetail, request_target : String?) : Bytes
        bytes = Repeater::FlowRequest.build(detail).bytes
        if request_target
          bytes = Repeater::FlowRequest.replace_request_target(bytes, request_target) ||
                  raise Gori::Error.new("the captured request has no replaceable request-target")
        end
        drop_conditional_headers(bytes, detail.row.method)
      end

      # The captured request minus its conditional headers, for a SAFE method.
      #
      # A browser capture almost always carries `If-None-Match` / `If-Modified-Since`, and
      # replaying them verbatim asks a question about a CACHE rather than about access control.
      # The baseline revalidates and gets `304` with no body; another identity — whose ETag the
      # capture never held, or for whom the resource renders differently — gets `200` and the
      # whole entity. Same request, opposite answers, for a reason that has nothing to do with
      # authorization: the status classes differ, the row read `Different`, and a run in which
      # an anonymous client was handed the full response aggregated to `enforced` with exit 0.
      #
      # Stripped from the SHARED base, so every identity asks the identical unconditional
      # question — the property under test is what the identity changes, and a header that
      # makes one identity's answer a 304 is noise in the measurement. This is a replay, not a
      # capture: the bytes actually sent are kept verbatim on each `Trial#request` (P7 is about
      # what gori RECORDS, and the recording is untouched).
      #
      # `Range` is NOT dropped with them, and the difference is what the whole strip is for.
      # A conditional header's answer turns on state the capture held; a `Range` is evaluated
      # the same way for every caller, so the identical one rides the shared base into every
      # identity's send and cannot by itself make two identities disagree for a
      # non-authorization reason. Where it does make them disagree — `206` for one and `416
      # Range Not Satisfiable` for another — the two representations really are different
      # lengths, which is the signal this run is looking for and not noise over it. Dropping it
      # would also pull the FULL entity once per identity on exactly the captures that carry
      # one (resumed downloads of large files), which buys no measurement.
      #
      # SAFE methods only. On the rest, these are PRECONDITIONS and not cache hints —
      # `If-None-Match: *` on a PUT means "create only if absent" and `If-Match` guards a
      # lost update — so dropping one turns a refused write into a real one, once per identity.
      # `--unsafe-methods` already replays side effects; it must not also disarm their guards.
      # Widening the list to all five conditional headers widens that hazard in step, which is
      # why the safe-method gate stays the FIRST thing this method does.
      private def drop_conditional_headers(bytes : Bytes, method : String) : Bytes
        return bytes unless Passive::SAFE_METHODS.includes?(method.upcase)
        SessionSlot.overlay_wire(bytes, Identity.new("conditional-headers", remove_headers: CONDITIONAL_HEADERS))
      end

      # Put the baseline first. Marks the first identity baseline when none is (a run always
      # needs an anchor), DEMOTES any further one, and keeps the rest in order.
      #
      # Demotion, because "the baseline" is a singular the rest of this engine assumes: a
      # second identity carrying the flag produces a second `Verdict::Baseline` row, which is
      # a row compared against nothing. With two identities and both flagged that was the whole
      # run — zero comparisons — and the surfaces then disagreed about what to call it (the CLI
      # `[x] error`, the TUI `review`, MCP `enforced`). `Plan` refuses such a set up front, and
      # the flag can only be moved one-at-a-time in the TUI list (`SessionSlot#with_baseline`);
      # this keeps the property for any caller that reaches the engine directly. The FIRST flag
      # wins, which is the same identity `Array#index` already chose as the anchor.
      private def order_baseline_first(identities : Array(Identity)) : Array(Identity)
        return [Identity.as_captured] if identities.empty?
        base_idx = identities.index(&.baseline?)
        if base_idx
          rest = (identities[...base_idx] + identities[(base_idx + 1)..])
            .map { |id| id.baseline? ? id.with_baseline(false) : id }
          [identities[base_idx]] + rest
        else
          # `with_baseline`, not a re-`new` from three of the five fields: an identity IS a
          # `SessionSlot` and a hand-rolled copy silently drops whatever the constructor call
          # does not name — `rules`, the extract-rule membership that decides which binding
          # table this identity's `$NAME` resolves out of. That is the same field the TUI form
          # dropped (see `AuthorizeController#apply_identity`), and it fails the same silent
          # way: the run goes out under an identity that looks right and is missing half of
          # itself. The struct owns the copy so a sixth field cannot be forgotten here.
          [identities[0].with_baseline(true)] + identities[1..]
        end
      end
    end
  end
end
