require "uri"
require "./types"
require "./cross_site"
require "./csrf_answer"
require "./evidence"
require "./graphql_introspection"
require "./insertion_points"
require "./look_alike"
require "../../env"
require "../../fuzz/content_length"
require "../../json_path"
require "../../json_spans"
require "../../proxy/codec/http1"

module Gori
  module Probe
    module Active
      # Whether the server checks the anti-CSRF token it hands out. A captured POST that carries one is
      # sent again as a form on another site would send it: the cookies, a foreign `Origin` and `Referer`,
      # none of the captured custom headers, JSON as `text/plain`, and the token
      #   1. left out, since many servers compare it only when it is there;
      #   2. changed into another of the same length, since some only ask that there is one.
      # A server that answers either as it answered the capture did what the request asks for. It then gets
      # the same request without its session, and must answer that otherwise: an action that anybody may
      # ask for (a sign-up, a newsletter) needs no token.
      #
      # It repeats the captured action, so it runs only where unsafe methods are allowed, and never on a
      # sign-out, which would end the session the rest of the scan runs on, nor where a token is renewed: a
      # server that sees the old one again may take it for stolen. A server that ends the session over a wrong
      # token ends it all the same.
      #
      # Nor is it asked about a request that no other site can write, one that asks for the password again
      # (`Reentry`), or about one that came from another site already and was meant to (a payment that returns,
      # a SAML response).
      #
      # `As it answered the capture` is `CsrfAnswer#as_captured?`. A refusal that a redirect hides in the
      # session cannot be told, which the evidence says. Low when the answer is a page: a form that is shown
      # again, or a page that ignored the request, looks like that too. Not found: a handler that redirects to the
      # `Referer`, since that leads elsewhere now.
      #
      # Asked only where the cookies are what signs the request in (`CrossSite.cookie_signs_in?`). Only a
      # POST: a page of another site cannot send the other methods without a preflight. GraphQL endpoints
      # are `GraphqlCsrf`'s.
      class CsrfTokenUnchecked < Rule
        # Names of anti-CSRF tokens that others give to something else as well.
        TOKENS = Set{"securitytoken", "user_token", "atl_token", "request_token", "__requestdigest", "_authenticator",
                     "my_post_key", "x-wp-nonce", "struts.token"}
        # Names that may be one. They go with the token, and are no reason to ask.
        MAYBE = Set{"nonce", "_nonce", "token", "security"}
        # State of the page, which the server may have bound to the session. The forged request would carry
        # one that no other site has, and without it no such page works.
        PAGE_STATE = Set{"__viewstate", "javax.faces.viewstate", "jakarta.faces.viewstate"}
        # Not a token of a session: the id Drupal keeps a form under.
        FORM_ID = "form_build_id"
        # A shorter value is a flag or a placeholder.
        MIN_TOKEN = 8

        SIGN_OUT = Utf8.tolerant(/(?:log|sign)(?:out|off(?!er|ic))|(?<![a-z])(?:log|sign)[-_ ](?:out|off)(?![a-z])|\/sessions?\/(?:destroy|delete|end|close|terminate|revoke)|end[-_]?session|\/(?:oauth2?|auth|tokens?)\/revoke/i)
        SESSION  = Utf8.tolerant(/\/sessions?(?:\/|\z)/i)
        RENEWAL  = Utf8.tolerant(/(?:(?<![a-z-])(?:(?:access|id|auth|api|user)-)?(?:oauth2?|auth|token|session|jwt|sso|login)\/(?:(?:tokens?|sessions?|jwt|v\d)\/)?|(?:\A|\/(?:api|v\d))\/(?:tokens|sessions)\/)(?:refresh|renew)(?![a-z])|refresh[-_]?token/i)

        # A parameter that says what a request does, where one path does many things.
        ACTION = Set{"action", "act", "do", "op", "operation", "cmd", "command", "task", "route", "r", "method", "_method", "func", "function"}

        # The tokens of a request.
        private record Tokens, slots : Array(InsertionPoints::Slot), headers : Array({String, String}) do
          # Whether `request` still has one, under a name that says nothing. Its cookies may. Joomla's is the
          # name, and its value a `1`.
          def in?(request : Bytes) : Bool
            at, size = Env.head_body_separator(request) || {request.size, 0}
            line = String.new(request[0, at]).scrub.partition('\n')[0]
            body = String.new(request + (at + size)).scrub
            (slots.flat_map { |slot| [slot.value, slot.raw_value] } + headers.map(&.[1])).reject { |value| value.bytesize < MIN_TOKEN }.any? do |value|
              value = value.scrub
              line.includes?(value) || body.includes?(value)
            end
          end

          def names : String
            (slots.map(&.name) + headers.map(&.[0])).uniq!.first(2).join('+').scrub.gsub(/[[:cntrl:]]/, '?')
          end
        end

        def info : RuleInfo
          RuleInfo.new("csrf_token_unchecked", "CSRF token not checked",
            "Sends a cookie-authenticated POST again from another origin with its anti-CSRF token left out, then changed; " \
            "flags a server that answers as before. Repeats the captured action.",
            Category::ACTIVE)
        end

        # One without the token, one with another, and the control without the session.
        def requests_per_flow : Range(Int32, Int32)
          1..3
        end

        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          gate(detail, opts).try { |(surface, _)| key_string(detail, surface) }
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          surface, tokens = gate(detail, opts) || return nil
          requests = [cross_site(without(detail, tokens.slots))]
          return nil if tokens.in?(requests[0])
          unless tokens.slots.empty?
            changes = tokens.slots.map { |slot| {slot, InsertionPoints::Change.new(replace: CsrfTokenUnchecked.another(slot.value))} }
            requests << cross_site(InsertionPoints.build(detail, changes))
          end
          requests << requests[0] # the control, replaced by `followup`
          Plan.new(requests[0], [Param.new("token", tokens.names, "")], key_string(detail, surface), requests[1..])
        end

        # A token of the same length and alphabet, with no letter or digit in its place.
        def self.another(token : String) : String
          hex = token.each_char.all? { |char| char.hex? || !char.ascii_alphanumeric? }
          String.build { |io| token.each_char { |char| io << next_char(char, hex) } }
        end

        private def self.next_char(char : Char, hex : Bool) : Char
          return char unless char.ascii_alphanumeric?
          case char
          when '9' then '0'
          when 'z' then 'a'
          when 'Z' then 'A'
          when 'f' then hex ? 'a' : 'g'
          when 'F' then hex ? 'A' : 'G'
          else          char.succ
          end
        end

        def needless?(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Bool
          taken = !accepted(plan, results, detail).nil?
          results.size < plan.followups.size ? taken : !taken
        end

        # The request that was taken, without its session.
        def followup(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail, index : Int32) : Bytes?
          return plan.followups[index] if index + 1 < plan.followups.size
          taken = accepted(plan, results, detail) || return nil
          rebuild(taken == 0 ? plan.request : plan.followups[taken - 1], nil) do |lines|
            lines.map! { |line| header_name(line) == "cookie" ? CrossSite.without_session(line) : line }.reject!(&.empty?)
          end
        end

        def detections_all(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          none = [] of Detection
          taken = accepted(plan, results, detail) || return none
          control = results[plan.followups.size]? || return none
          answer = answer_of(results[taken])
          return none if !Evidence.answered?(control) || answer_of(control).anyones?(answer)
          [finding(plan, detail, answer, taken)]
        rescue
          [] of Detection
        end

        # `answer` is what the forged request `taken` got.
        private def finding(plan : Plan, detail : Store::FlowDetail, answer : CsrfAnswer, taken : Int32) : Detection
          how = "#{taken == 0 ? "left out" : "changed"}: #{answer.status} as captured (check that it took effect)"
          Detection.new("csrf_token_unchecked", Category::ACTIVE, detail.row.host, detail.row.url,
            "Possible CSRF: anti-CSRF token is not checked", answer.page? ? Store::Severity::Low : Store::Severity::Medium,
            "#{plan.params.first.name[0, 118 - how.size]} #{how}", detail.row.id, leg: taken)
        end

        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          [] of Detection
        end

        # Which of the forged requests the server answered as it did the captured one.
        private def accepted(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Int32?
          captured = captured_answer(detail) || return nil
          (0...plan.followups.size).find do |i|
            (result = results[i]?) && Evidence.answered?(result) && answer_of(result).as_captured?(captured)
          end
        end

        private def answer_of(result : Repeater::Result) : CsrfAnswer
          CsrfAnswer.new(probe_status(result), result.head, decoded_text(result))
        end

        private def captured_answer(detail : Store::FlowDetail) : CsrfAnswer?
          head = detail.response_head || return nil
          CsrfAnswer.new(detail.row.status || 0, head, decoded_text(head, detail.response_body))
        end

        private def gate(detail : Store::FlowDetail, opts : Options) : {InsertionPoints::Surface, Tokens}?
          surface, req = post(detail, opts) || return nil
          tokens = tokens_of(surface, req) || return nil
          {surface, tokens}
        end

        # The captured POST, when it worked and another site could have a browser send it.
        private def post(detail : Store::FlowDetail, opts : Options) : {InsertionPoints::Surface, Proxy::Codec::RawRequest}?
          return nil unless opts.allow_unsafe && detail.row.method.compare("POST", case_insensitive: true) == 0
          return nil if detail.response_body_truncated? || !(200..303).includes?(detail.row.status || 0)
          req = forgeable(detail) || return nil
          surface = InsertionPoints.enumerate(detail, opts, InsertionPoints::DEFAULT_LOCATIONS) || return nil
          return nil if left_alone?(detail, surface, req)
          return nil if GraphqlIntrospection.endpoint?(detail, req.target) || captured_answer(detail).try(&.refusal?) != false
          {surface, req}
        end

        # The request, when nothing but its cookies signs it in and it can be written anew.
        private def forgeable(detail : Store::FlowDetail) : Proxy::Codec::RawRequest?
          return nil if Proxy::Codec::Http1.obfuscated_header?(detail.request_head)
          return nil unless InsertionPoints.body_eligible?(detail, multipart: true)
          req = Proxy::Codec::Http1.parse_request_head(detail.request_head)
          req if !req.malformed? && CrossSite.cookie_signs_in?(req)
        end

        # One that ends or renews the session, or that no other site can write, or that one wrote.
        private def left_alone?(detail : Store::FlowDetail, surface : InsertionPoints::Surface, req : Proxy::Codec::RawRequest) : Bool
          signs_out?(surface) || Reentry.asked?(surface) || sent_elsewhere?(detail, req)
        end

        private def signs_out?(surface : InsertionPoints::Surface) : Bool
          path = URI.decode(surface.path).scrub
          return true if SIGN_OUT.matches?(path) || RENEWAL.matches?(path)
          surface.slots.any? do |slot|
            next true if slot.name.compare("_method", case_insensitive: true) == 0 && slot.value.compare("delete", case_insensitive: true) == 0 && SESSION.matches?(path)
            slot.value.bytesize <= 32 && !slot.value.includes?('/') && {slot.name, slot.value}.any? { |text| SIGN_OUT.matches?(text.scrub) || RENEWAL.matches?(text.scrub) }
          end
        end

        # A form that a page of another site sent here. A script of one (`Sec-Fetch-Mode: cors`) is the site's own
        # front end under another name.
        private def sent_elsewhere?(detail : Store::FlowDetail, req : Proxy::Codec::RawRequest) : Bool
          return false unless FORM_TYPE.matches?(":#{req.headers.get?("Content-Type")}".scrub)
          if site = req.headers.get?("Sec-Fetch-Site")
            return site.strip == "cross-site" && req.headers.get?("Sec-Fetch-Mode").try(&.strip) == "navigate"
          end
          return false unless req.headers.get?("Accept").try(&.lstrip.starts_with?("text/html"))
          origin = Active.url_authority((req.headers.get?("Origin") || "").scrub).try(&.[0]) || return false
          LookAlike.base_domain(origin.downcase) != LookAlike.base_domain(detail.row.host.downcase)
        end

        # A request that holds the password or PIN of who sends it, to make sure of them.
        module Reentry
          CURRENT = Utf8.tolerant(/(?<![a-z])(?:current|old|existing|cur|orig(?:inal)?)[-_]?(?:user[-_]?)?(?:pass(?:word|wd)?|pwd|pw)(?![a-z])|(?<![a-z])(?:pass(?:word|wd)?|pwd)[-_]?(?:current|old)(?![a-z])/i)
          SECRET  = Utf8.tolerant(/(?<![a-z])(?:pass(?:word|wd)?|pwd)(?![a-z])/i)
          # With a code for a value, since `pin` is a switch as well.
          CODE = Utf8.tolerant(/(?<![a-z])(?:pin|otp|passcode)(?![a-z])/i)
          # Beside one of these it signs somebody in, makes an account or is the one of something else.
          WHO = Utf8.tolerant(/user|login|e?mail|account|\Aid\z|name|host|port|server|merchant|\Amid\z|format|city|address/i)
          # That of a server or a shop: `smtp_password`, `pg_pwd`.
          OTHERS = Utf8.tolerant(/(?<![a-z])(?:smtp|pop3?|imap|ftp|db|pg|api|proxy|wifi|zip|pdf|file|share|link|guest|room|client|app|key)[-_]/i)
          # What people are asked for it again for. A new one, the one of a share or of a server is set by others.
          SURE  = Utf8.tolerant(/(?<![a-z])(?:disable|deactivate|delete|remove|destroy|close|leave|cancel|withdraw(?:al)?|transfer|pay(?:ment)?|purchase|confirm|verify|unlock|sudo|re-?auth\w*|elevate|2fa|mfa|totp|two-?factor|(?:recovery|backup)-?codes|e-?mail|phone|export|unlink)(?![a-z])/i)
          OWN   = Utf8.tolerant(/(?<![a-z])(?:pass(?:word|wd)?|pwd|pin|reset)(?![a-z])/i)
          AGAIN = Utf8.tolerant(/confirm[-_]?(?:pass(?:word|wd)?|pwd)(?![a-z])/i)

          def self.asked?(surface : InsertionPoints::Surface) : Bool
            fields = (surface.slots + surface.numbers).reject(&.value.empty?).map { |slot| {slot.key.scrub.gsub(/(?<=[a-z])(?=[A-Z])/, "_"), slot.value.scrub} }
            return true if fields.any? { |(name, _)| CURRENT.matches?(name) }
            secrets, others = fields.partition { |(name, value)| secret?(name, value) }
            return false unless secrets.size == 1 && !secrets[0][0].matches?(/new/i)
            return false if others.any? { |(name, value)| WHO.matches?(name) || value == secrets[0][1] }
            path = URI.decode(surface.path).scrub.gsub(/(?<=[a-z])(?=[A-Z])/, "-")
            AGAIN.matches?(path) || (!OWN.matches?(path) && SURE.matches?(path))
          end

          # `pass=1` is a verdict.
          private def self.secret?(name : String, value : String) : Bool
            return false if OTHERS.matches?(name)
            return !value.each_char.all?(&.ascii_number?) || value.size >= 6 if SECRET.matches?(name)
            CODE.matches?(name) && value.matches?(/\A\d{3,9}\z/)
          end
        end

        # nil when there is none, or when one would stay in the request that no other site has: the state of
        # the page, or a token inside a JSON value or written as a number.
        private def tokens_of(surface : InsertionPoints::Surface, req : Proxy::Codec::RawRequest) : Tokens?
          return nil if surface.slots.any? { |slot| PAGE_STATE.includes?(slot.name.downcase) || (slot.nested && token?(slot.key, slot.value)) }
          return nil if surface.numbers.any? { |slot| token?(slot.key, slot.value) }
          slots = surface.slots.select { |slot| token?(slot.key, slot.value) }
          headers = req.headers.select { |header| token?(header.name, header.value) }.map { |header| {header.name, header.value.strip} }.to_a
          return nil unless (slots.map(&.key) + headers.map(&.[0])).any? { |name| csrf?(parts(name)) }
          Tokens.new(slots, headers)
        end

        private def token?(name : String, value : String) : Bool
          return false unless value.bytesize >= MIN_TOKEN && value.each_char.any?(&.ascii_alphanumeric?)
          parts = parts(name)
          csrf?(parts) || (parts.last?.try { |part| MAYBE.includes?(part) } || false)
        end

        # `data[_Token][key]` as its names, in lower case.
        private def parts(name : String) : Array(String)
          name.scrub.downcase.split(/[\[\]]+/, remove_empty: true)
        end

        private def csrf?(parts : Array(String)) : Bool
          parts.any? { |part| part != FORM_ID && !MAYBE.includes?(part) && (CrossSite.anti_csrf?(part) || TOKENS.includes?(part)) }
        end

        # The requests of one form differ in its values only, but for the one that says what it does.
        private def key_string(detail : Store::FlowDetail, surface : InsertionPoints::Surface) : String
          does = surface.slots.select { |slot| ACTION.includes?(slot.name.downcase) && slot.value.bytesize <= 64 }
          InsertionPoints.dedup_key(info.id, detail, "POST", fold_ids(surface.path), surface.slots) +
            does.map { |slot| "|#{slot.name}=#{slot.value.scrub.gsub(/\d+/, "0")}" }.join
        end

        # The captured request without the fields in `slots`.
        private def without(detail : Store::FlowDetail, slots : Array(InsertionPoints::Slot)) : Bytes
          return InsertionPoints.build(detail, InsertionPoints::NO_CHANGES) if slots.empty?
          path, query = split_target(Active.origin_form(Proxy::Codec::Http1.parse_request_line(detail.request_head)[1]))
          body = detail.request_body || Bytes.empty
          query = pairs_without(query, slots.select(&.loc.query?))
          body = pairs_without(String.new(body), slots.select(&.loc.form?)).to_slice if slots.any?(&.loc.form?)
          parts = slots.select(&.loc.multipart?)
          body = InsertionPoints.drop_parts(detail.request_head, body, parts) unless parts.empty?
          slots.each { |slot| body = JsonSpans.edit(body, [JsonPath::Step.new(key: slot.key)], nil) || body if slot.loc.json? }
          rebuild_query(detail.request_head, body, path, query)
        end

        private def pairs_without(pairs : String, slots : Array(InsertionPoints::Slot)) : String
          return pairs if slots.empty?
          gone = slots.map(&.index).to_set
          pairs.split('&').each_with_index.reject { |(_, i)| gone.includes?(i) }.map(&.[0]).join('&')
        end

        # `request` as a form on a page of another site sends it.
        private def cross_site(request : Bytes) : Bytes
          bytes = rebuild(request, nil) do |lines|
            kept = lines[1..].select { |line| (name = header_name(line)) && (CrossSite::BROWSER_HEADERS.includes?(name) || OWN_HEADERS.includes?(name)) }
            kept.map! { |line| header_name(line) == "content-type" && !FORM_TYPE.matches?(line.scrub) ? "Content-Type: text/plain;charset=UTF-8" : line }
            lines[1..] = kept + FORM_HEADERS
          end
          Fuzz::ContentLength.sync(bytes, true)
        end

        # What the page itself chooses.
        OWN_HEADERS = Set{"accept", "content-type", "content-length"}
        # A type a form can have. Any other needs a preflight, and goes as text.
        FORM_TYPE    = /:\s*(?:application\/x-www-form-urlencoded|multipart\/form-data)/i
        FORM_HEADERS = ["Origin: #{CrossSite::ORIGIN}", "Referer: #{CrossSite::ORIGIN}/", "Sec-Fetch-Site: cross-site",
                        "Sec-Fetch-Mode: navigate", "Sec-Fetch-Dest: document"]
      end
    end
  end
end
