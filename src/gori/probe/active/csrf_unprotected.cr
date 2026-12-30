require "./csrf_token_unchecked"

module Gori
  module Probe
    module Active
      # A POST that carries no anti-CSRF token. Something else may protect it (the `Origin`, a custom header, a
      # JSON body that only JSON's own type is accepted for), so it is sent as `CsrfTokenUnchecked` sends one
      # without its token: as a form on another site does, JSON as `text/plain`. A server that answers it as it
      # answered the capture, and otherwise without the session, has none of these.
      #
      # It repeats the captured action, and runs only where unsafe methods are allowed.
      #
      # What may be a token under a name of its own (`save-account-details-nonce`, `formhash`) is one here: the
      # request would hold what no other site knows.
      #
      # Whether the request changes anything cannot be told from the outside. One whose name says that it reads
      # (`/search`, `getUsers`) is not asked. Medium where its name or its answer speaks for a change, Low else,
      # for a page (`Writes`), and for JSON sent as text whose answer has nothing of it: a server that does not
      # read that type may say `{"ok":true}` all the same.
      class CsrfUnprotected < CsrfTokenUnchecked
        GUARD = Utf8.tolerant(/nonce|token|(?<![a-z])form_?(?:hash|key)|sec_?tok|security_?id/i)
        # What another site has as well, one of its own.
        GIVEN = Utf8.tolerant(/(?:device|fcm|apns|push|stripe|card|payment|invit(?:e|ation))[-_]?(?:id[-_]?)?token/i)
        # Of a value that a cookie holds too: not a time zone, a name or an address.
        SECRET = /\A[\w\-.+=~][\w\-.+=~\/]{15,}\z/
        # A token in the path, as cPanel and servlets without cookies have it.
        IN_PATH = Utf8.tolerant(/\/cpsess\d+(?:\/|\z)|;jsessionid=/i)

        # As many values of a body as are looked for in the answer.
        MAX_SAID = 32

        def info : RuleInfo
          RuleInfo.new("csrf_unprotected", "No CSRF protection",
            "Sends a cookie-authenticated POST that has no anti-CSRF token again from another origin, JSON as text/plain; " \
            "flags a server that answers as before. Repeats the captured action.",
            Category::ACTIVE)
        end

        # The forged request, and the control without the session.
        def requests_per_flow : Range(Int32, Int32)
          1..2
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          surface, _ = gate(detail, opts) || return nil
          forged = cross_site(InsertionPoints.build(detail, InsertionPoints::NO_CHANGES))
          Plan.new(forged, [] of Param, key_string(detail, surface), [forged]) # the control, replaced by `followup`
        end

        private def finding(plan : Plan, detail : Store::FlowDetail, answer : CsrfAnswer, taken : Int32) : Detection
          as_text = AsciiBytes.contains_ci?(plan.request, "\r\ncontent-type: text/plain".to_slice)
          severity = as_text && !answer.status.in?(201, 302, 303) && !told_back?(detail, answer) ? Store::Severity::Low : Writes.severity(detail, answer)
          Detection.new(info.id, Category::ACTIVE, detail.row.host, detail.row.url,
            "Possible CSRF: nothing ties this request to the site", severity,
            "no token#{", body as text/plain" if as_text}: #{answer.status} as captured (check that it changes something)", detail.row.id, leg: taken)
        end

        # Whether the answer repeats a value of the body, which has arrived then.
        private def told_back?(detail : Store::FlowDetail, answer : CsrfAnswer) : Bool
          surface = InsertionPoints.enumerate(detail, Options.new(allow_unsafe: true), InsertionPoints::DEFAULT_LOCATIONS) || return false
          answer.says_any?(surface.slots.select { |slot| slot.loc.json? && slot.value.bytesize >= 3 }.first(MAX_SAID).map(&.value.scrub))
        end

        private def gate(detail : Store::FlowDetail, opts : Options) : {InsertionPoints::Surface, Tokens}?
          surface, req = post(detail, opts) || return nil
          return nil if token_somewhere?(surface, req) || Writes.reads?(surface, captured_answer(detail))
          {surface, Tokens.new([] of InsertionPoints::Slot, [] of {String, String})}
        end

        private def token_somewhere?(surface : InsertionPoints::Surface, req : Proxy::Codec::RawRequest) : Bool
          return true if IN_PATH.matches?(surface.path)
          cookies = cookie_values(req)
          (surface.slots + surface.numbers).any? { |slot| PAGE_STATE.includes?(slot.name.downcase) || guard?(slot, cookies) } ||
            req.headers.any? { |header| token?(header.name, header.value) }
        end

        # A token, by the longer list of names or since a cookie holds the same (a double submit).
        private def guard?(slot : InsertionPoints::Slot, cookies : Set(String)) : Bool
          return true if token?(slot.key, slot.value)
          return false if slot.value.bytesize < MIN_TOKEN
          return true if GUARD.matches?(slot.name) && !GIVEN.matches?(slot.name)
          cookies.includes?(slot.value) && SECRET.matches?(slot.value.scrub) && CsrfAnswer.generated?(slot.value)
        end

        private def cookie_values(req : Proxy::Codec::RawRequest) : Set(String)
          values = req.headers.get_all("Cookie").flat_map(&.split(';')).map(&.partition('=')[2].strip)
          (values + values.map { |value| URI.decode(value) }).to_set
        end

        # What a request does, as far as its names say.
        module Writes
          # Names of what only reads or counts: `/orders/search`, `getUsers`, `userSearch`, `check-email`.
          READS = begin
            verbs = "get|fetch|load|list|search|query|find|filter|lookup|suggest|autocomplete|typeahead|validate|verify|check(?!-?(?:out|in)(?![a-z]))|" \
                    "preview|count|stats|track|logs?|collect|beacon|metrics|telemetry|analytics|heartbeat|ping|poll"
            Utf8.tolerant(/(?:\A|[\/._-])(?i:#{verbs})(?=\z|[\/._-]|[A-Z])|(?<=[a-z])(?:Get|Search|Query|Find|List|Filter|Lookup|Preview|Count)(?=\z|[\/._-])/)
          end
          # Of what changes something.
          VERBS = "add|create|update|edit|change|save|set|delete|remove|destroy|send|submit|buy|upload|enable|disable|activate|" \
                  "approve|reject|unsubscribe|grant|revoke|assign|join|publish|clear|rename"
          # And of what is a thing as well: `/api/followList`, `/transfer/history`.
          THINGS = "transfer|pay|purchase|check-?out|invite|share|import|cancel|subscribe|follow|block|leave|withdraw|vote|redeem|confirm|reset"
          # `/posts/new` and `/new-post` make one, `/new-arrivals` does not.
          NEW     = "\\/new(?:[-_](?![a-z]*s(?![a-z]))[a-z]+)?(?=[\\/?]|\\z)"
          ACTS    = Utf8.tolerant(/(?<![a-z])(?:#{VERBS})(?![a-z])|#{NEW}/i)
          CHANGES = Utf8.tolerant(/(?<![a-z])(?:#{VERBS}|#{THINGS})(?![a-z])|#{NEW}/i)
          # And of what people do not have changed for them.
          OWN = Utf8.tolerant(/(?<![a-z])(?:settings?|profile|password|email|preferences|account|limits?)(?![a-z])/i)
          # A request for one page of a list. The first ones name other things as well, unless they are numbers.
          COUNTS = Set{"page", "limit", "offset"}
          PAGING = Set{"pagesize", "page_size", "per_page", "perpage", "pageindex", "pagenum", "pageno", "page_no",
                       "cursor", "sortby", "sort_by", "orderby", "order_by"}

          # `answer` is the captured one: data speaks for the thing where a name may be either.
          def self.reads?(surface : InsertionPoints::Surface, answer : CsrfAnswer?) : Bool
            path = URI.decode(surface.path).scrub
            last = path.split('/').reverse_each.find(&.each_char.any?(&.ascii_letter?)) || ""
            changes = answer.try(&.data?) ? ACTS : CHANGES
            return true if pages?(surface, path, last, changes)
            does = surface.slots.select { |slot| ACTION.includes?(slot.name.downcase) && slot.value.bytesize <= 64 }
            reads?(last, changes) || (does.map(&.value.scrub) << path).any? { |name| READS.matches?(name) && !changes.matches?(apart(name)) }
          end

          # `getDeletedItems` and `check-email` do, `deleteList` does not.
          private def self.reads?(name : String, changes : Regex) : Bool
            at = READS.match(name).try(&.begin(0)) || return false
            at == 0 || !changes.matches?(apart(name))
          end

          # Two such names, or one where nothing says that it is what the request sets (`/account/transfer-limit`).
          private def self.pages?(surface : InsertionPoints::Surface, path : String, last : String, changes : Regex) : Bool
            names = (surface.slots + surface.numbers).select do |slot|
              name = slot.key.downcase
              PAGING.includes?(name) || (COUNTS.includes?(name) && slot.value.each_char.all?(&.ascii_number?))
            end
            names.size > 1 || (names.size == 1 && !changes.matches?(apart(path)) && !OWN.matches?(apart(last)))
          end

          # `updateEmail` as `update-Email`.
          def self.apart(name : String) : String
            name.gsub(/(?<=[a-z])(?=[A-Z])/, "-")
          end

          def self.severity(detail : Store::FlowDetail, answer : CsrfAnswer) : Store::Severity
            return Store::Severity::Low if answer.page?
            target = apart(detail.row.target.scrub)
            changed = answer.status.in?(201, 204, 302, 303) || CHANGES.matches?(target) || (OWN.matches?(target) && !answer.data?)
            changed ? Store::Severity::Medium : Store::Severity::Low
          end
        end
      end
    end
  end
end
