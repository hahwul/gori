require "./types"
require "./evidence"
require "./breaker"
require "./recent"
require "./differential"
require "./jwt_token_rule"
require "./look_alike"
require "../../jwt"
require "../../jwt/jwk"
require "../../raw_json"

module Gori
  module Probe
    module Active
      # A server that verifies a JWT's signature can still be told which key to verify it with. Two ways,
      # each of which lets anyone sign any claims:
      #
      #   * Algorithm confusion. An RS/PS/ES/EdDSA token is re-signed HS256 with the server's PUBLIC key
      #     as the HMAC secret. A server that takes the algorithm from the token hands its key to HMAC.
      #   * `kid` as a path. An HS* token's `kid` becomes `../../dev/null`, signed with an empty key. A
      #     server that reads the key from a file of that name reads nothing.
      #
      # `jwt_signature_not_verified` asks whether the signature is checked at all; here it is.
      #
      # The public key comes from the origin itself, `/.well-known/jwks.json` or the `jwks_uri` of its
      # OpenID configuration, and counts only when the captured token verifies with it. So nothing is
      # forged with another issuer's key, and an origin that publishes none costs two requests per
      # resource. The key set of another host is not asked for: a scan of one origin sends nothing
      # elsewhere.
      #
      # The control is the same forged header and claims under a random key, alike to the byte but for the
      # signature. It rules out a server that checks no signature, one that ignores the token, and a
      # public page. So a finding needs the forged token served like the captured one, twice, and the
      # control turned away, three times. Order, from the first forged token on:
      #
      #   [forged ×1-2, control, captured, captured, forged, control, control]
      #
      # The last two are neighbours, so that one bad node of four does not get them all.
      #
      # Asked once per resource (`/api/v1/users/7` and `/api/users`), since one check guards every path
      # below it, and an API's first request often goes to a path that is open to anyone.
      class JwtKeyConfusion < JwtTokenRule
        JWKS_PATH   = "/.well-known/jwks.json"
        OPENID_PATH = "/.well-known/openid-configuration"

        # Requests that look for the key: the key set, the OpenID configuration, the set that it names.
        LOOKUPS = 3
        # The PEM with its last newline, as a file has it, and without, as a variable often does.
        SPELLINGS = 2
        # What follows the forged tokens.
        CHECKS = 6

        NULL_KID = "kid=/dev/null"

        def info : RuleInfo
          RuleInfo.new("jwt_key_confusion", "JWT key confusion",
            "Re-signs a captured JWT with a key anyone can know (HS256 with the server's own public key, or an " \
            "empty key behind a kid of /dev/null); flags one accepted while the same token under a random key is not.",
            Category::ACTIVE)
        end

        def requests_per_flow : Range(Int32, Int32)
          1..LOOKUPS + SPELLINGS + CHECKS
        end

        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          method_up, path, slot = asked(detail, opts) || return nil
          key_string(detail, method_up, path, slot)
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          method_up, path, slot = asked(detail, opts) || return nil
          head, body = detail.request_head, detail.request_body
          captured = with_token(head, body, slot, slot.token)
          requests = if Jwt::Asym.alg?(Jwt.token_alg(slot.token).to_s)
                       # The tokens wait for the key (`followup`).
                       openid = "#{issuer_path(detail, slot.token)}#{OPENID_PATH}"
                       [anonymous_get(head, JWKS_PATH), anonymous_get(head, openid), captured] + Array.new(SPELLINGS) { captured }
                     else
                       forged = forgeries(slot.token, nil).first? || return nil
                       [with_token(head, body, slot, forged.token)]
                     end
          requests += Array.new(CHECKS) { captured }
          # The token, for the steps that have no flow to read it from. It is not minted, so not recorded.
          Plan.new(requests[0], [Param.new(location(slot), "jwt", slot.token)],
            key_string(detail, method_up, path, slot), requests[1..])
        end

        def followup(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail, index : Int32) : Bytes?
          at, control = results.size, control_at(plan)
          if at < lookups(plan)
            return plan.followups[index] unless at == LOOKUPS - 1
            path = key_set_path(detail, results.last)
            return path && anonymous_get(detail.request_head, path)
          end
          return plan.followups[index] if at.in?(control + 1, control + 2)
          tokens = forgeries(plan.params[0].canary, public_key(plan, results))
          token = tokens[(at < control ? at : hit(plan, results) || return nil) - lookups(plan)]?.try(&.token) || return nil
          token = under_another_key(token) if at.in?(control, control + 4, control + 5)
          slot = token_slot(detail) || return nil
          with_token(detail.request_head, detail.request_body, slot, token)
        end

        # A key set that has the key ends the search.
        def needless?(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Bool
          results.size < lookups(plan) && !public_key(plan, results).nil?
        end

        def stop_after?(plan : Plan, results : Array(Repeater::Result)) : Bool
          at, control = results.size, control_at(plan)
          return true if at == lookups(plan) && public_key(plan, results).nil?
          case at - control
          when 0 then hit(plan, results).nil?
          when 1 then !Evidence.answered?(results[control]) || open_to_all?(plan, results)
          when 2 then !served?(results[control + 1])
          when 3, 4
            base = baseline(plan, results) || return true
            leg = at == control + 3 ? hit(plan, results) : control + 3
            !accepted?(plan, results, base, leg) || fingerprint(results[control]).same_shape?(base.page)
          when 5 then !Evidence.answered?(results[control + 4])
          else
            false
          end
        end

        def detections_all(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          note_keyless(plan, results, detail)
          control = control_at(plan)
          leg = hit(plan, results)
          base = baseline(plan, results)
          return [] of Detection unless leg && base && results.size == control + CHECKS
          return [] of Detection unless accepted?(plan, results, base, leg) && accepted?(plan, results, base, control + 3)
          return [] of Detection unless turned_away?(plan, results, base, leg)
          how = if lookups(plan).zero?
                  "#{NULL_KID} with an empty key"
                else
                  "HS256 with the public key of #{key_source(plan, results)}"
                end
          [Detection.new("jwt_key_confusion", Category::ACTIVE, detail.row.host, detail.row.url,
            "JWT accepted under a key anyone can know", Store::Severity::High,
            "#{plan.params[0].location}: #{how} accepted; a random key → #{probe_status(results[control])}"[0, 120],
            detail.row.id, leg: leg)]
        rescue
          [] of Detection
        end

        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          detections_all(plan, [result], detail)
        end

        # `gate` for a token that one of the two ways applies to.
        private def asked(detail : Store::FlowDetail, opts : Options) : {String, String, Slot}?
          found = gate(detail, opts) || return nil
          token = found[2].token
          alg = Jwt.token_alg(token) || return nil
          return keyless?(detail, token) ? nil : found if Jwt::Asym.alg?(alg) && issued_here?(detail, token)
          # A server that looks keys up by `kid` hands out tokens that have one.
          kid = Jwt.claim_s(token.partition('.')[0], "kid").try(&.presence)
          found if kid && Jwt::HMAC_DIGEST.has_key?(alg) && !forgeries(token, nil).empty?
        end

        # A token's slot in the captured request, for the steps after `plan`.
        private def token_slot(detail : Store::FlowDetail) : Slot?
          gate(detail, Options.new(allow_unsafe: true)).try(&.[2])
        end

        private def key_string(detail : Store::FlowDetail, method_up : String, path : String, slot : Slot) : String
          area = fold_ids(path).split('/', remove_empty: true).reject!(&.matches?(API_VERSION)).first(2)
          endpoint_key(detail, method_up, "/#{area.join('/')}", tag: slot_tag(slot))
        end

        API_VERSION = /\Av\d{1,3}\z/i

        # Not a token of another company's identity provider, whose keys this origin does not publish. A
        # name of an internal network, on either side, says nothing about that.
        private def issued_here?(detail : Store::FlowDetail, token : String) : Bool
          host, _ = issuer(token).try { |url| Active.url_authority(url) } || return true
          own = detail.row.host.downcase
          internal?(host) || internal?(own) || LookAlike.base_domain(host) == LookAlike.base_domain(own)
        end

        INTERNAL_SUFFIXES = {".local", ".internal", ".localhost", ".test", ".lan", ".corp", ".intranet", ".svc", ".home.arpa"}

        private def internal?(host : String) : Bool
          host = host.rchop('.').lchop('[').rchop(']')
          !host.includes?('.') || INTERNAL_SUFFIXES.any? { |suffix| host.ends_with?(suffix) } || Socket::IPAddress.valid?(host)
        end

        private def issuer(token : String) : String?
          Jwt.claim_s(token.split('.')[1], "iss")
        end

        # The path of an issuer on this origin (`/realms/shop`), which its OpenID configuration is below.
        private def issuer_path(detail : Store::FlowDetail, token : String) : String
          path = issuer(token).try { |url| own_path(detail, url) } || return ""
          path_only(path).rchop('/')
        end

        # Where the OpenID configuration says the keys are, when that is on this origin.
        private def key_set_path(detail : Store::FlowDetail, configuration : Repeater::Result) : String?
          return nil unless served?(configuration)
          url = RawJson.parse(decoded_text(configuration)).as_h?.try(&.["jwks_uri"]?).try(&.as_s?) || return nil
          path = own_path(detail, url)
          path unless path == JWKS_PATH
        rescue JSON::ParseException
          nil
        end

        # The path of an absolute `url` on the captured origin, nil for another one. The server chose
        # these bytes, so one that would break the request line is refused.
        private def own_path(detail : Store::FlowDetail, url : String) : String?
          host, port = Active.url_authority(url) || return nil
          return nil unless host == detail.row.host.downcase && (port.nil? || port == detail.row.port)
          path = Active.origin_form(url).partition('#')[0]
          path if path.starts_with?('/') && path.valid_encoding? && Proxy::Codec::Http1.request_token_safe?(path)
        end

        private def lookups(plan : Plan) : Int32
          plan.followups.size == CHECKS ? 0 : LOOKUPS
        end

        private def control_at(plan : Plan) : Int32
          lookups(plan).zero? ? 1 : LOOKUPS + SPELLINGS
        end

        # The PEM of the published key that the captured token verifies with.
        private def public_key(plan : Plan, results : Array(Repeater::Result)) : String?
          key_lookup(plan, results).try(&.[1])
        end

        private def key_source(plan : Plan, results : Array(Repeater::Result)) : String
          at = key_lookup(plan, results).try(&.[0]) || return JWKS_PATH
          path_of(at.zero? ? plan.request : plan.followups[at - 1])
        end

        # Which lookup had the key, and the key.
        private def key_lookup(plan : Plan, results : Array(Repeater::Result)) : {Int32, String}?
          return nil if lookups(plan).zero?
          {0, LOOKUPS - 1}.each do |at|
            result = results[at]? || next
            next unless served?(result)
            pem = Jwt::Jwk.signer(decoded_text(result), plan.params[0].canary)
            return {at, pem} if pem
          end
          nil
        end

        # The tokens to try, as the JWT workbench writes them.
        private def forgeries(token : String, public_key : String?) : Array(Jwt::Attack)
          Jwt.attacks(token, public_key).select { |a| public_key ? a.category == "alg-confusion" : a.name == NULL_KID }
        end

        # `token` with its signature made with a key nobody has.
        private def under_another_key(token : String) : String
          input = token.rpartition('.')[0]
          "#{input}.#{Jwt.sign(input, Jwt.token_alg(token) || "HS256", Random::Secure.hex(32))}"
        end

        # The forged tokens that were served.
        private def served(plan : Plan, results : Array(Repeater::Result)) : Array(Int32)
          (lookups(plan)...control_at(plan)).select { |i| results[i]?.try { |r| served?(r) } }
        end

        # The one that worked. A server may refuse a token with a page of its own and a 200, so once
        # the captured page is known it decides.
        private def hit(plan : Plan, results : Array(Repeater::Result)) : Int32?
          found = served(plan, results)
          base = baseline(plan, results) || return found.first?
          found.find { |i| accepted?(plan, results, base, i) } || found.first?
        end

        # Whether the control got what each forged token got, to the shape.
        private def open_to_all?(plan : Plan, results : Array(Repeater::Result)) : Bool
          control = results[control_at(plan)]
          return false unless served?(control)
          page = fingerprint(control)
          served(plan, results).all? { |i| fingerprint(results[i]).same_shape?(page) }
        end

        private def baseline(plan : Plan, results : Array(Repeater::Result)) : Differential::Baseline?
          control = control_at(plan)
          baseline_of(results[control + 1]?, results[control + 2]?)
        end

        # Whether the forged token of leg `at` got the captured one's page.
        private def accepted?(plan : Plan, results : Array(Repeater::Result), base : Differential::Baseline, at : Int32?) : Bool
          result = at.try { |i| results[i]? }
          return false unless result && Evidence.complete?(result)
          control = control_at(plan)
          page = fingerprint(result)
          # A control told apart by its page alone: the leg is held to the measure that did it.
          by_page = probe_status(results[control]) == base.page.status && base.exact
          (by_page ? page.same_shape?(base.page) : same?(page, base)) && !token_reissued?(plan, result, results[control + 1])
        end

        # Origins, each with an issuer on it, that had no key set where one is looked for. Every resource
        # of an API would ask them again.
        KEYLESS = Remembered({String, String}).new

        private def keyless?(detail : Store::FlowDetail, token : String) : Bool
          KEYLESS.includes?({Breaker.origin(detail.row), issuer_path(detail, token)})
        end

        private def note_keyless(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Nil
          return unless results.size == lookups(plan) && results.size > 0 && public_key(plan, results).nil?
          return unless results.all? { |r| Evidence.unsent?(r) || (Evidence.answered?(r) && probe_status(r).in?(404, 410)) }
          KEYLESS << {Breaker.origin(detail.row), issuer_path(detail, plan.params[0].canary)}
        end

        # Whether every control was refused: by their status, whichever the application has for it, since
        # nothing but the signature differs, or by a page that tells them from the tokens that were served.
        private def turned_away?(plan : Plan, results : Array(Repeater::Result), base : Differential::Baseline, leg : Int32) : Bool
          control = control_at(plan)
          refused = [results[control], results[control + 4], results[control + 5]]
          return false unless refused.all? { |r| Evidence.answered?(r) }
          return true if refused.all? { |r| probe_status(r) != base.page.status }
          told_apart?([control + 1, control + 2, leg, control + 3].map { |i| results[i] }, refused)
        end
      end
    end
  end
end
