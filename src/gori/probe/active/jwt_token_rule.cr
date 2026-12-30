require "./types"
require "./evidence"
require "./differential"
require "../../jwt"
require "../../proxy/codec/http1"
require "../passive/jwt"

module Gori
  module Probe
    module Active
      # What the rules that change a request's JWT share (`JwtSignatureNotVerified`,
      # `JwtKeyConfusion`): where the token rides, the request with another one in its place, and
      # whether two answers are one page.
      abstract class JwtTokenRule < Rule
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

        # A value that is no token at all.
        NOT_A_TOKEN = "gori-no-jwt"

        # {METHOD, path, slot} for a body-diffable request carrying a decodable, signed JWT that was
        # accepted. A refused capture (an expired token) would else use up the one time its path is asked.
        private def gate(detail : Store::FlowDetail, opts : Options) : {String, String, Slot}?
          return nil unless detail.row.status.try { |status| (200..299).includes?(status) || status == 304 }
          head = detail.request_head
          return nil if Proxy::Codec::Http1.obfuscated_header?(head)
          req = Proxy::Codec::Http1.parse_request_head(head)
          return nil if req.malformed?
          method_up = req.method.upcase
          return nil unless diff_method_allowed?(method_up, opts)
          # A browser attaches the session cookie to every script and image, and none of those checks
          # it. A bearer on a file was put there by the page, so that one is probed.
          slot = bearer_slot(req) || header_slot(req) { |name| Passive::JwtWeaknesses.token_header(name) }
          slot ||= cookie_slot(req) unless static_file?(detail)
          # A less common header may name the device or the application beside the session of the user.
          slot ||= header_slot(req) { |name| Passive::JwtWeaknesses.carrier(name) }
          slot ||= query_slot(req, detail) unless static_file?(detail)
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
        private def header_slot(req : Proxy::Codec::RawRequest, & : String -> String?) : Slot?
          req.headers.each do |header|
            name = yield(header.name) || next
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
          return nil unless query.includes?("eyJ") && query.valid_encoding? && data_answer?(detail.row.status, detail.row.content_type)
          pairs = query.split('&').map(&.partition('='))
          name, _, token = pairs.find { |(key, _, value)| JWS.matches?(value) && cookie_rank(key) < LAST_RANK } || return nil
          Slot.new(token, "", query: name) if pairs.one?(&.[0].==(name))
        end

        # A 2xx that is neither a page nor a stream, which would hold each request until it times out.
        private def data_answer?(status : Int32?, content_type : String?) : Bool
          return false unless status && (200..299).includes?(status)
          type = content_type.try(&.scrub.downcase) || return false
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

        # The slot as a dedup key spells it.
        private def slot_tag(slot : Slot) : String
          if crumb = slot.cookie
            "cookie:#{crumb}"
          elsif name = slot.query
            "query:#{name}"
          else
            slot.header == "authorization" ? "bearer" : "header:#{slot.header}"
          end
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

        private def served?(result : Repeater::Result) : Bool
          Evidence.complete?(result) && (200..299).includes?(probe_status(result))
        end

        private def crashed?(result : Repeater::Result) : Bool
          Evidence.answered?(result) && probe_status(result) >= 500
        end

        # The baseline when both answers to the captured request are complete, 2xx and one page; else nil.
        private def baseline_of(a : Repeater::Result?, b : Repeater::Result?) : Differential::Baseline?
          return nil unless a && b && Evidence.complete?(a) && Evidence.complete?(b)
          first, second = fingerprint(a), fingerprint(b)
          return nil unless (200..299).includes?(first.status) && first.same?(second)
          Differential::Baseline.new(first, first.same_shape?(second))
        end

        # Whether the pages alone tell the answers to a good token (`held`, the captured one's first) from
        # those to none or to a refused one (`refused`, one request twice first). Where every page of
        # `held` has one shape, no page of `refused` may have it, and those are one page too or have
        # something to say of their own (`says_more?`). Where they vary, the two kinds have to be further
        # apart than any two of one kind: a block drawn at random is as far off with a token as without.
        # Any further one of `refused` may be turned away in its own way. A page may print what it was
        # sent, so that goes first.
        private def told_apart?(held : Array(Repeater::Result), refused : Array(Repeater::Result)) : Bool
          return false unless refused.all? { |r| Evidence.answered?(r) }
          kept = held.map { |r| shown(r) }
          bare = refused.map { |r| shown(r) }
          if kept.all?(&.same_shape?(kept[0]))
            return false if bare.any?(&.same_shape?(kept[0]))
            return bare[0].same_shape?(bare[1]) || says_more?(refused, held[0])
          end
          apart = kept.min_of { |a| bare.min_of { |b| Differential.distance(a, b) } }
          apart > Differential::SIMHASH_DISTANCE && apart > spread(kept) && apart > spread(bare.first(2))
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
