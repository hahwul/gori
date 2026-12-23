require "./types"
require "./evidence"
require "../../jwt"
require "../../proxy/codec/http1"
require "../../discover/fingerprint"

module Gori
  module Probe
    module Active
      # A server that decodes a JWT without verifying its signature lets anyone forge any claim
      # (another user's `sub`, `role: admin`). Passive analysis sees only the token; it cannot tell
      # a verifying server from one that merely base64-decodes.
      #
      # For a request that authenticated with a JWT (an `Authorization: Bearer` value or one Cookie
      # crumb) this sends, in order:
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
      # different page. A 429, 404 or 5xx proves nothing about authentication and declines.
      #
      # The comparison is body-based, so HEAD is out; GET by default, body-bearing methods only
      # under allow_unsafe (`diff_method_allowed?`).
      class JwtSignatureNotVerified < Rule
        # The JWS compact shape: a `{"`-opening header, a payload and a NON-empty signature. An
        # already-unsigned token has nothing to strip; a five-part JWE never matches.
        JWS = /\AeyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]{8,}\z/

        # Same radius `sqli_boolean_based` uses for "the same page modulo dynamic tokens".
        SIMHASH_DISTANCE = 3

        # A revalidating capture answered 304 would decline at the baseline, which must be a 2xx.
        VALIDATORS = {"if-none-match", "if-modified-since"}

        # Where the token rides. `cookie` is nil for a bearer token, else the crumb name.
        record Slot, token : String, cookie : String?

        def info : RuleInfo
          RuleInfo.new("jwt_signature_not_verified", "JWT signature not verified",
            "Re-sends a JWT-authenticated request with a corrupted signature and with alg:none; flags " \
            "a tampered token served like the original while a token-less control is rejected.",
            Category::ACTIVE)
        end

        # Two baselines, the token-less control, then the two tampered tokens.
        def requests_per_flow : Range(Int32, Int32)
          1..5
        end

        # Stops at the first leg that rules a finding out: a baseline that is not a complete 2xx or
        # not reproducible, then a control the server answers like the original.
        def stop_after?(plan : Plan, results : Array(Repeater::Result)) : Bool
          case results.size
          when 1
            !(Evidence.complete?(results[0]) && (200..299).includes?(probe_status(results[0])))
          when 2
            stable_baseline(results).nil?
          when 3
            base = stable_baseline(results)
            !(base && Evidence.complete?(results[2]) && rejected?(fingerprint(results[2]), base))
          else
            false
          end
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
            with_token(head, body, slot, slot.token),
            with_token(head, body, slot, nil),
            with_token(head, body, slot, corrupted(slot.token)),
            with_token(head, body, slot, none.token),
          ]
          Plan.new(with_token(head, body, slot, slot.token), [Param.new(location(slot), "jwt", "")],
            key_string(detail, method_up, path, slot), followups)
        end

        def detections_all(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          base = stable_baseline(results) || return [] of Detection
          control = results[2]?
          return [] of Detection unless control && Evidence.complete?(control)
          control_fp = fingerprint(control)
          return [] of Detection unless rejected?(control_fp, base)
          hits = TAMPERED.keys.select { |i| accepted?(plan, results, i, base) }
          return [] of Detection if hits.empty?
          where = plan.params.first?.try(&.location) || "token"
          [Detection.new("jwt_signature_not_verified", Category::ACTIVE, detail.row.host, detail.row.url,
            "JWT signature not verified", Store::Severity::High,
            "#{where}: #{hits.join(" and ") { |i| TAMPERED[i] }} accepted like the original; token removed → #{control_fp[0]}"[0, 120],
            detail.row.id, leg: hits.first)]
        rescue
          [] of Detection
        end

        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          detections_all(plan, [result], detail)
        end

        # The tampered legs by their index in `results`.
        TAMPERED = {3 => "corrupted signature", 4 => "alg=none"}

        private def accepted?(plan : Plan, results : Array(Repeater::Result), i : Int32, base : {Int32, UInt64}) : Bool
          r = results[i]? || return false
          Evidence.complete?(r) && same?(fingerprint(r), base) && !token_reissued?(plan, r, results[0])
        end

        # The server answered a tampered cookie by SETTING that cookie, which it did not do for the
        # original: it rejected the token and minted a new one from another credential, usually a
        # refresh cookie, so the page that came back says nothing about the signature. A server that
        # reissues on every response (a sliding session) does so for the original too.
        private def token_reissued?(plan : Plan, result : Repeater::Result, original : Repeater::Result) : Bool
          name = plan.params.first?.try(&.location).try(&.lchop?("cookie ")) || return false
          sets_cookie?(result, name) && !sets_cookie?(original, name)
        end

        private def sets_cookie?(result : Repeater::Result, name : String) : Bool
          resp = Proxy::Codec::Http1.parse_response_head(result.head)
          resp.headers.get_all("Set-Cookie").any? { |c| c.partition('=')[0].strip == name }
        end

        # {METHOD, path, slot} for a body-diffable request carrying a decodable, signed JWT.
        private def gate(detail : Store::FlowDetail, opts : Options) : {String, String, Slot}?
          head = detail.request_head
          return nil if Proxy::Codec::Http1.obfuscated_header?(head)
          req = Proxy::Codec::Http1.parse_request_head(head)
          return nil if req.malformed?
          method_up = req.method.upcase
          return nil unless diff_method_allowed?(method_up, opts)
          # A browser attaches the session cookie to every script and image, and none of those checks
          # it. A bearer on a file was put there by the page, so that one is probed.
          slot = bearer_slot(req) || (cookie_slot(req) unless static_file?(detail)) || return nil
          alg = Jwt.token_alg(slot.token) || return nil
          return nil if alg.downcase == "none"
          {method_up, path_only(Active.origin_form(req.target)), slot}
        end

        private def bearer_slot(req : Proxy::Codec::RawRequest) : Slot?
          values = req.headers.get_all("Authorization")
          return nil unless values.size == 1
          # Some stacks spell the scheme `JWT` or `Token`, and some send the token alone.
          scheme, space, token = values.first.strip.partition(' ')
          return nil unless space.empty? || scheme.downcase.in?("bearer", "jwt", "token")
          token = space.empty? ? scheme : token.strip
          # `valid_encoding?` before PCRE: `JWS.matches?` raises on invalid UTF-8, which would make
          # `dedup_key` report an error for the flow instead of probing it. A JWS is pure ASCII, so
          # an invalid-encoding value is never one.
          return nil unless token.valid_encoding?
          JWS.matches?(token) ? Slot.new(token, nil) : nil
        end

        # The crumb of a single Cookie header whose value is a JWS, the likeliest access token
        # first (`cookie_rank`), and never a name that is repeated. A duplicate name (the same
        # cookie set at two paths/domains) is ambiguous: the
        # tamper legs rewrite one copy while the control removes every copy, so a server reading a
        # surviving second copy would look like a signature-ignoring bypass. Decline it.
        private def cookie_slot(req : Proxy::Codec::RawRequest) : Slot?
          values = req.headers.get_all("Cookie")
          return nil unless values.size == 1
          pairs = values.first.split(';').compact_map do |crumb|
            name, eq, value = crumb.partition('=')
            {name.strip, value.strip} unless eq.empty?
          end
          found = pairs.select do |(name, value)|
            value.valid_encoding? && JWS.matches?(value) && pairs.count { |(other, _)| other == name } == 1
          end
          found.min_by? { |(name, _)| cookie_rank(name) }.try { |(name, value)| Slot.new(value, name) }
        end

        # An app often sets several JWTs. The page is served by the access token; removing the id,
        # refresh or CSRF one changes nothing, so the control would not be rejected and the rule
        # would stay silent about the token that matters.
        private def cookie_rank(name : String) : Int32
          n = name.downcase
          return 3 if {"refresh", "csrf", "xsrf", "state", "nonce", "id_token", "idtoken", "id-token"}.any? { |w| n.includes?(w) }
          return 0 if n.includes?("access")
          {"auth", "session", "token", "jwt"}.any? { |w| n.includes?(w) } ? 1 : 2
        end

        private def location(slot : Slot) : String
          (c = slot.cookie) ? "cookie #{c}" : "Authorization bearer"
        end

        private def key_string(detail : Store::FlowDetail, method_up : String, path : String, slot : Slot) : String
          crumb = slot.cookie
          endpoint_key(detail, method_up, path, tag: crumb ? "cookie:#{crumb}" : "bearer")
        end

        # Change the signature's first character to another base64url character.
        private def corrupted(token : String) : String
          dot = token.rindex!('.')
          c = token[dot + 1]
          "#{token[0..dot]}#{c == 'A' ? 'B' : 'A'}#{token[(dot + 2)..]}"
        end

        # The request with the token replaced by `token`, or removed when nil: a bearer drops the
        # Authorization line, a cookie drops its crumb (and the Cookie line if nothing is left).
        # Every other byte is the captured one; the body is untouched, so no Content-Length resync.
        private def with_token(head : Bytes, body : Bytes?, slot : Slot, token : String?) : Bytes
          name = slot.cookie ? "cookie" : "authorization"
          rebuild(head, body) do |lines|
            origin_form_request_line!(lines)
            (1...lines.size).reverse_each { |i| lines.delete_at(i) if VALIDATORS.includes?(header_name(lines[i])) }
            idx = (1...lines.size).find { |i| header_name(lines[i]) == name } || next
            line = lines[idx]
            if token
              lines[idx] = line.sub(slot.token, token)
            elsif crumb = slot.cookie
              colon = line.index!(':')
              rest = line[(colon + 1)..].split(';').reject { |c| c.partition('=')[0].strip == crumb }
              rest.empty? ? lines.delete_at(idx) : (lines[idx] = "#{line[0..colon]}#{rest.join(';')}")
            else
              lines.delete_at(idx)
            end
          end
        end

        # The baseline fingerprint when [0] and [1] are complete, 2xx and the same page; else nil.
        private def stable_baseline(results : Array(Repeater::Result)) : {Int32, UInt64}?
          a, b = results[0]?, results[1]?
          return nil unless a && b && Evidence.complete?(a) && Evidence.complete?(b)
          fa = fingerprint(a)
          return nil unless (200..299).includes?(fa[0])
          same?(fa, fingerprint(b)) ? fa : nil
        end

        private def rejected?(control : {Int32, UInt64}, base : {Int32, UInt64}) : Bool
          status = control[0]
          return true if {400, 401, 403}.includes?(status) || (300..399).includes?(status)
          status == base[0] && !same?(control, base)
        end

        private def fingerprint(result : Repeater::Result) : {Int32, UInt64}
          {probe_status(result), Discover::Fingerprint.simhash(decoded_body(result.head, result.body) || Bytes.empty, skip_mixed_tokens: false)}
        end

        private def same?(a : {Int32, UInt64}, b : {Int32, UInt64}) : Bool
          a[0] == b[0] && Discover::Fingerprint.hamming(a[1], b[1]) <= SIMHASH_DISTANCE
        end
      end
    end
  end
end
