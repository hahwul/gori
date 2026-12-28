require "./types"
require "./evidence"
require "../../jwt"
require "../../proxy/codec/http1"
require "./differential"
require "./jwt_token_rule"

module Gori
  module Probe
    module Active
      # A server that decodes a JWT without verifying its signature lets anyone forge any claim
      # (another user's `sub`, `role: admin`). Passive analysis sees only the token; it cannot tell
      # a verifying server from one that merely base64-decodes.
      #
      # For a request that authenticated with a JWT (an `Authorization: Bearer` value, a token header
      # such as `X-Access-Token`, one Cookie crumb, or a query parameter) this sends, in order:
      #   [0] the request as captured        — the live baseline, which must be 2xx
      #   [1] the same request again         — stability: an endpoint that answers itself
      #                                         differently cannot support a difference test
      #   [2] the token REMOVED              — the negative control
      #   [3] the signature corrupted        — its FIRST character changed. Never the last: the
      #                                         final base64url character of an HS256 signature
      #                                         carries unused bits a lenient decoder drops, so a
      #                                         changed last character can decode to the same
      #                                         signature and verify.
      #   [4] `alg: none`, empty signature   — via `Jwt.attacks`, other header members kept
      #
      # It flags when [3] or [4] matches the baseline AND the control [2] is rejected. What else
      # could make a tampered token succeed: the endpoint is public, or the identity actually rides
      # on another cookie and this token is decoration. The control rules both out, because without
      # the token such an endpoint still answers like the baseline and the rule stays silent. The
      # control is sent before the tampered legs so a rate limiter tripping mid-sequence can only
      # spoil the tampered legs (decline), never manufacture a rejected control. A control counts as
      # rejected only on an auth-shaped answer: 400/401/403, a 3xx, or the baseline status with a
      # different page. The last one is asked for again at the end and must be the same page, or a
      # public page with rotating content reads as a refusal. Then a value that is no token at all is
      # sent as well ([6]): a public page that prints the token, or greets whoever has the cookie, is
      # another page without it too, but not with that value (`told_by_page?`). A 429 or 404 proves
      # nothing about authentication and declines.
      #
      # So does a 5xx on its own: `req.headers.authorization.split(' ')[1]` crashes without the header
      # on a page that is public otherwise. Only when the non-token fails too did the server read the
      # token.
      #
      # A token in the query (`/ws/poll?token=eyJ…`, a download link) is asked about where no page came
      # back: a reset or a verify link draws its form for any token and says so later. And whatever
      # refuses it missing has to refuse the non-token as well, since a parameter may be required and
      # never read.
      #
      # The comparison is body-based, so HEAD is out; GET by default, body-bearing methods only
      # under allow_unsafe (`diff_method_allowed?`).
      class JwtSignatureNotVerified < JwtTokenRule
        def info : RuleInfo
          RuleInfo.new("jwt_signature_not_verified", "JWT signature not verified",
            "Re-sends a JWT-authenticated request with a corrupted signature and with alg:none; flags " \
            "a tampered token served like the original while a token-less control is rejected.",
            Category::ACTIVE)
        end

        # Where each request's answer is in `results`. The tampered tokens go first: a server that
        # checks them refuses both, and nothing more is asked of it.
        CORRUPTED     = 0
        UNSIGNED      = 1
        CONTROL       = 2
        ORIGINAL      = 3 # twice
        CONTROL_AGAIN = 5
        NO_TOKEN      = 6

        # The two tampered tokens, the token-less control, two baselines, and the control again and a
        # non-token when its page alone told it apart, the server crashed on it, or the token is a
        # parameter.
        def requests_per_flow : Range(Int32, Int32)
          2..7
        end

        # Stops at the first leg that rules a finding out: two refused tokens, a page that is the same
        # with no token, then a baseline that is not a complete 2xx or not reproducible.
        def stop_after?(plan : Plan, results : Array(Repeater::Result)) : Bool
          case results.size
          when 2
            results.none? { |r| served?(r) }
          when 3
            public?(results)
          when 4
            !served?(results[ORIGINAL])
          when 5
            base = stable_baseline(results)
            return true if base.nil? || !turned_away?(results[CONTROL], base) || accepted(plan, results, base).empty?
            !told_twice?(plan, results[CONTROL], base.page.status)
          when 6
            return !crashed?(results[CONTROL_AGAIN]) if crashed?(results[CONTROL])
            probe_status(results[CONTROL]) == probe_status(results[ORIGINAL]) && !told_by_page?(plan, results)
          else
            false
          end
        end

        # Whether the control without a token is asked for again: its status alone does not say that it
        # was turned away, or the parameter may only have to be there.
        private def told_twice?(plan : Plan, control : Repeater::Result, status : Int32?) : Bool
          probe_status(control) == status || crashed?(control) || in_query?(plan)
        end

        # Whether each tampered token that was served got what the control got, to the shape. A
        # baseline cannot be like the one and not like the other then.
        private def public?(results : Array(Repeater::Result)) : Bool
          return false unless served?(results[CONTROL])
          control = fingerprint(results[CONTROL])
          TAMPERED.each_key.all? { |i| !served?(results[i]) || fingerprint(results[i]).same_shape?(control) }
        end

        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          method_up, path, slot = gate(detail, opts) || return nil
          key_string(detail, method_up, path, slot)
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          method_up, path, slot = gate(detail, opts) || return nil
          none = Jwt.attacks(slot.token).find { |a| a.name == "alg=none" } || return nil
          head, body = detail.request_head, detail.request_body
          followups = [
            with_token(head, body, slot, none.token),
            with_token(head, body, slot, nil),
            with_token(head, body, slot, slot.token),
            with_token(head, body, slot, slot.token),
            with_token(head, body, slot, nil),
            with_token(head, body, slot, NOT_A_TOKEN),
          ]
          Plan.new(with_token(head, body, slot, corrupted(slot.token)), [Param.new(location(slot), "jwt", "")],
            key_string(detail, method_up, path, slot), followups)
        end

        def detections_all(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          base = stable_baseline(results) || return [] of Detection
          control = results[CONTROL]? || return [] of Detection
          return [] of Detection unless turned_away?(control, base)
          hits = accepted(plan, results, base)
          return [] of Detection if hits.empty? || !refusal_holds?(plan, results, control, base)
          where = plan.params.first?.try(&.location) || "token"
          [Detection.new("jwt_signature_not_verified", Category::ACTIVE, detail.row.host, detail.row.url,
            "JWT signature not verified", Store::Severity::High,
            "#{where}: #{hits.join(" and ") { |i| TAMPERED[i] }} accepted like the original; token removed → #{probe_status(control)}"[0, 120],
            detail.row.id, leg: hits.first)]
        rescue
          [] of Detection
        end

        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          detections_all(plan, [result], detail)
        end

        # The tampered legs by their index in `results`.
        TAMPERED = {CORRUPTED => "corrupted signature", UNSIGNED => "alg=none"}

        # Those of them that got the original's page.
        private def accepted(plan : Plan, results : Array(Repeater::Result), base : Differential::Baseline) : Array(Int32)
          control = fingerprint(results[CONTROL])
          TAMPERED.keys.select do |i|
            r = results[i]?
            next false unless r && Evidence.complete?(r)
            page = fingerprint(r)
            # A control told apart by its page alone: the leg is held to the measure that did it.
            like = control.status == base.page.status && base.exact ? page.same_shape?(base.page) : same?(page, base)
            like && !token_reissued?(plan, r, results[ORIGINAL])
          end
        end

        private def key_string(detail : Store::FlowDetail, method_up : String, path : String, slot : Slot) : String
          endpoint_key(detail, method_up, fold_ids(path), tag: slot_tag(slot))
        end

        # Change the signature's first character to another base64url character.
        private def corrupted(token : String) : String
          dot = token.rindex!('.')
          c = token[dot + 1]
          "#{token[0..dot]}#{c == 'A' ? 'B' : 'A'}#{token[(dot + 2)..]}"
        end

        private def stable_baseline(results : Array(Repeater::Result)) : Differential::Baseline?
          baseline_of(results[ORIGINAL]?, results[ORIGINAL + 1]?)
        end

        private def rejected?(control : Differential::Page, base : Differential::Baseline) : Bool
          status = control.status
          return true if {400, 401, 403}.includes?(status) || (300..399).includes?(status)
          status == base.page.status && !(base.exact ? control.same_shape?(base.page) : control.near?(base.page))
        end

        private def turned_away?(control : Repeater::Result, base : Differential::Baseline) : Bool
          Evidence.complete?(control) && (crashed?(control) || rejected?(fingerprint(control), base))
        end

        # What a control needs beside it: one that crashed, a second crash and a non-token that is
        # turned away too; one told apart by its page alone, the same page again and with a non-token.
        private def refusal_holds?(plan : Plan, results : Array(Repeater::Result), control : Repeater::Result,
                                   base : Differential::Baseline) : Bool
          again = results[CONTROL_AGAIN]?
          if crashed?(control)
            no_token = results[NO_TOKEN]?
            return !!(again && no_token && crashed?(again) && turned_away?(no_token, base))
          end
          if probe_status(control) != base.page.status
            return !in_query?(plan) || (results[NO_TOKEN]?.try { |r| turned_away?(r, base) } || false)
          end
          results.size > NO_TOKEN && told_by_page?(plan, results)
        end

        # Whether the page of the control alone tells it from the tokens that were served.
        private def told_by_page?(plan : Plan, results : Array(Repeater::Result)) : Bool
          base = stable_baseline(results) || return false
          hits = accepted(plan, results, base)
          return false if hits.empty?
          told_apart?(([ORIGINAL, ORIGINAL + 1] + hits).map { |i| results[i] }, [results[CONTROL]] + results[CONTROL_AGAIN..])
        end
      end
    end
  end
end
