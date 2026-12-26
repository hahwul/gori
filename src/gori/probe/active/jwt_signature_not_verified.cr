require "./types"
require "./evidence"
require "../../jwt"
require "../../proxy/codec/http1"
require "./differential"
require "../passive/jwt"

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
      class JwtSignatureNotVerified < Rule
        # The JWS compact shape: a `{"`-opening header, a payload and a NON-empty signature. An
        # already-unsigned token has nothing to strip; a five-part JWE never matches.
        JWS = /\AeyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]{8,}\z/

        # A revalidating capture answered 304 would decline at the baseline, which must be a 2xx.
        VALIDATORS = {"if-none-match", "if-modified-since"}

        # Some apps store the header value in the cookie: `"Bearer eyJ…"`, `Bearer%20eyJ…`.
        COOKIE_PREFIX = /\A"?(?:Bearer(?:\s|%20|\+))?/i

        # Where the token rides: the header's lower-case name, and for a cookie its crumb's name, or
        # the parameter's name as it is spelled in the query.
        record Slot, token : String, header : String, cookie : String? = nil, query : String? = nil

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

        # What goes out as NO_TOKEN.
        NOT_A_TOKEN = "gori-no-jwt"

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

        private def served?(result : Repeater::Result) : Bool
          Evidence.complete?(result) && (200..299).includes?(probe_status(result))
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
          slot = bearer_slot(req) || header_slot(req)
          slot ||= cookie_slot(req) || query_slot(req, detail) unless static_file?(detail)
          return nil unless slot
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
          JWS.matches?(token) ? Slot.new(token, "authorization") : nil
        end

        # A header that is there to carry a token, sent once.
        private def header_slot(req : Proxy::Codec::RawRequest) : Slot?
          req.headers.each do |header|
            name = Passive::JwtWeaknesses.token_header(header.name) || next
            next unless req.headers.get_all(name).size == 1 && header.value.valid_encoding?
            token = header.value.strip.sub(/\ABearer\s+/i, "")
            return Slot.new(token, name) if JWS.matches?(token)
          end
          nil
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
            {name.strip, cookie_token(value.strip)} unless eq.empty?
          end
          found = pairs.select do |(name, token)|
            token && pairs.count { |(other, _)| other == name } == 1
          end
          name, token = found.min_by? { |(crumb, _)| cookie_rank(crumb) } || return nil
          Slot.new(token, "cookie", name) if token
        end

        private def cookie_token(value : String) : String?
          return nil unless value.valid_encoding?
          token = value.sub(COOKIE_PREFIX, "").rchop('"')
          token if JWS.matches?(token)
        end

        # The one parameter of a data answer whose value is a JWS.
        private def query_slot(req : Proxy::Codec::RawRequest, detail : Store::FlowDetail) : Slot?
          query = split_target(req.target)[1]
          return nil unless query.includes?("eyJ") && query.valid_encoding? && data_answer?(detail.row)
          pairs = query.split('&').map(&.partition('='))
          name, _, token = pairs.find { |(key, _, value)| JWS.matches?(value) && cookie_rank(key) < LAST_RANK } || return nil
          Slot.new(token, "", query: name) if pairs.one?(&.[0].==(name))
        end

        # A 2xx that is neither a page nor a stream, which would hold each request until it times out.
        private def data_answer?(row : Store::FlowRow) : Bool
          return false unless (status = row.status) && (200..299).includes?(status)
          type = row.content_type.try(&.downcase) || return false
          !type.includes?("html") && !type.starts_with?("text/event-stream")
        end

        # An app often sets several JWTs. The page is served by the access token; removing the id,
        # refresh or CSRF one changes nothing, so the control would not be rejected and the rule
        # would stay silent about the token that matters.
        private def cookie_rank(name : String) : Int32
          n = name.downcase
          return LAST_RANK if {"refresh", "csrf", "xsrf", "state", "nonce", "id_token", "idtoken", "id-token"}.any? { |w| n.includes?(w) }
          return 0 if n.includes?("access")
          {"auth", "session", "token", "jwt"}.any? { |w| n.includes?(w) } ? 1 : 2
        end

        LAST_RANK = 3

        # `Param#location` of a token in the query starts with this.
        IN_QUERY = "query "

        private def in_query?(plan : Plan) : Bool
          plan.params.first?.try(&.location.starts_with?(IN_QUERY)) || false
        end

        private def location(slot : Slot) : String
          return "cookie #{slot.cookie}" if slot.cookie
          return "#{IN_QUERY}#{slot.query}" if slot.query
          slot.header == "authorization" ? "Authorization bearer" : "header #{slot.header}"
        end

        private def key_string(detail : Store::FlowDetail, method_up : String, path : String, slot : Slot) : String
          tag = if crumb = slot.cookie
                  "cookie:#{crumb}"
                elsif name = slot.query
                  "query:#{name}"
                else
                  slot.header == "authorization" ? "bearer" : "header:#{slot.header}"
                end
          endpoint_key(detail, method_up, fold_ids(path), tag: tag)
        end

        # Change the signature's first character to another base64url character.
        private def corrupted(token : String) : String
          dot = token.rindex!('.')
          c = token[dot + 1]
          "#{token[0..dot]}#{c == 'A' ? 'B' : 'A'}#{token[(dot + 2)..]}"
        end

        # The request with the token replaced by `token`, or removed when nil: a header drops its
        # line, a cookie drops its crumb (and the Cookie line if nothing is left). Another header or
        # cookie that holds the same token goes with it: left valid, it would answer for the tampered
        # one, and an app that sets the cookie and sends the bearer has both. So does a parameter.
        # Every other byte is the captured one; the body is untouched, so no Content-Length resync.
        private def with_token(head : Bytes, body : Bytes?, slot : Slot, token : String?) : Bytes
          rebuild(head, body) do |lines|
            origin_form_request_line!(lines)
            lines[0] = with_query_token(lines[0], slot, token) if lines[0].includes?(slot.token)
            (1...lines.size).reverse_each { |i| lines.delete_at(i) if VALIDATORS.includes?(header_name(lines[i])) }
            (1...lines.size).reverse_each do |i|
              next unless lines[i].includes?(slot.token)
              if token
                lines[i] = lines[i].gsub(slot.token, token)
              elsif header_name(lines[i]) == "cookie"
                rest = without_crumbs(lines[i], slot)
                rest ? (lines[i] = rest) : lines.delete_at(i)
              else
                lines.delete_at(i)
              end
            end
          end
        end

        # The request line with the token of its query replaced, or its parameters removed.
        private def with_query_token(line : String, slot : Slot, token : String?) : String
          method, _, rest = line.partition(' ')
          target, _, version = rest.rpartition(' ')
          path, query = split_target(target)
          return line unless query.includes?(slot.token)
          kept = query.split('&').compact_map do |pair|
            next pair unless pair.includes?(slot.token)
            pair.gsub(slot.token, token) if token
          end
          "#{method} #{path}#{"?#{kept.join('&')}" unless kept.empty?} #{version}"
        end

        # The Cookie line without the crumbs that hold the token, nil when none is left.
        private def without_crumbs(line : String, slot : Slot) : String?
          colon = line.index!(':')
          rest = line[(colon + 1)..].split(';').reject do |crumb|
            crumb.partition('=')[0].strip == slot.cookie || crumb.includes?(slot.token)
          end
          "#{line[0..colon]}#{rest.join(';')}" unless rest.empty?
        end

        # The baseline when [0] and [1] are complete, 2xx and the same page; else nil.
        private def stable_baseline(results : Array(Repeater::Result)) : Differential::Baseline?
          a, b = results[ORIGINAL]?, results[ORIGINAL + 1]?
          return nil unless a && b && Evidence.complete?(a) && Evidence.complete?(b)
          first, second = fingerprint(a), fingerprint(b)
          return nil unless (200..299).includes?(first.status) && first.same?(second)
          Differential::Baseline.new(first, first.same_shape?(second))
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

        # Whether the pages alone tell a token from none. Where every page that a token got has one
        # shape, no page without one may have it, and those are one page too or have something to say of
        # their own (`says_more?`). Where they vary, the two kinds have to be further apart
        # than any two of one kind: a block drawn at random is as far off with a token as without. The
        # non-token may be refused in its own way. A page may print what it was sent, so that goes first.
        private def told_by_page?(plan : Plan, results : Array(Repeater::Result)) : Bool
          base = stable_baseline(results) || return false
          hits = accepted(plan, results, base)
          return false if hits.empty?
          refused = [results[CONTROL]] + results[CONTROL_AGAIN..]
          return false unless refused.all? { |r| Evidence.answered?(r) }
          held = ([ORIGINAL, ORIGINAL + 1] + hits).map { |i| shown(results[i]) }
          bare = refused.map { |r| shown(r) }
          exact = held.all?(&.same_shape?(held[0]))
          if exact
            return false if bare.any?(&.same_shape?(held[0]))
            return bare[0].same_shape?(bare[1]) || says_more?(refused, results[ORIGINAL])
          end
          apart = held.min_of { |a| bare.min_of { |b| Differential.distance(a, b) } }
          apart > Differential::SIMHASH_DISTANCE && apart > spread(held) && apart > spread(bare.first(2))
        end

        # Whether both pages without a token have a word that the one with it lacks. A sign-in page changes
        # as well (a quote, a `state=` in a link), and still says "Sign in" each time. Two blocks drawn at
        # random for a page that is the same with and without a token seldom have such a word in common.
        # The non-token may get a page of its own ("Session expired").
        private def says_more?(refused : Array(Repeater::Result), held : Repeater::Result) : Bool
          again, known = words(refused[1]), words(held)
          words(refused[0]).any? { |word| !known.includes?(word) && again.includes?(word) }
        end

        # The words of an answer, as hashes: a page of 250 KB has tens of thousands.
        private def words(result : Repeater::Result) : Set(UInt64)
          found = Set(UInt64).new
          hash = seed = 0xcbf29ce484222325_u64
          (decoded_body(result.head, result.body) || Bytes.empty).each do |b|
            if b >= 0x80 || b.unsafe_chr.ascii_alphanumeric?
              hash = (hash ^ b) &* 0x100000001b3_u64
            elsif hash != seed
              found << hash
              hash = seed
            end
          end
          found << hash if hash != seed
          found
        end

        # The largest distance between two of `pages`.
        private def spread(pages : Array(Differential::Page)) : Int32
          pages.each_combination(2).max_of { |(a, b)| Differential.distance(a, b) }
        end

        # An answer's page without the token it was asked with.
        private def shown(result : Repeater::Result) : Differential::Page
          page_of(result, [NOT_A_TOKEN]) do |body|
            text = Utf8.text(body)
            text = text.gsub(Gori::Jwt::SCAN_RE, "") if text.includes?("eyJ")
            Differential.steady(text.gsub(NOT_A_TOKEN, "").to_slice)
          end
        end

        private def crashed?(result : Repeater::Result) : Bool
          Evidence.answered?(result) && probe_status(result) >= 500
        end

        private def fingerprint(result : Repeater::Result) : Differential::Page
          page_of(result, [] of String) { |body| Differential.steady(body) }
        end

        private def same?(page : Differential::Page, base : Differential::Baseline) : Bool
          page.near?(base.page) || (base.exact && page.same_shape?(base.page))
        end
      end
    end
  end
end
