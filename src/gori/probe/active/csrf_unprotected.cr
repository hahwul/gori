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
      # request would hold what no other site knows. A generated value under a name that says as little as `key`
      # or `verify`, and Joomla's hash for a name, is likely one, so it is left out.
      #
      # Whether the request changes anything cannot be told from the outside. One whose name says that it reads
      # (`/search`, `getUsers`) is not asked, and one that got its data to the letter a second time, with nothing
      # of what it sent and no name that speaks for a change, only read it (`only_read?`). Medium where its name or its answer speaks for a
      # change, Low else, for a page (`Writes`), and for JSON sent as text whose answer has nothing of it: a
      # server that does not read that type may say `{"ok":true}` all the same.
      #
      # Known miss: a custom header without which the server answers in another format, as some do for
      # `X-Requested-With`, looks like one that it checks.
      class CsrfUnprotected < CsrfTokenUnchecked
        GUARD = Utf8.tolerant(/nonce|token|(?<![a-z])form_?(?:hash|key)|sec_?tok|security_?id/i)
        # What another site has as well, one of its own.
        GIVEN = Utf8.tolerant(/(?:device|fcm|apns|push|stripe|card|payment|invit(?:e|ation))[-_]?(?:id[-_]?)?token/i)
        # Of a value that a cookie holds too: not a time zone, a name or an address.
        SECRET = /\A[\w\-.+=~][\w\-.+=~\/]{15,}\z/
        # Names as vague as that of a token nobody is to notice. Anything else says what its value is of: an
        # account (`iban`), a record (`board`), a code for a discount.
        VAGUE = begin
          names = "key|hash|sid|icsid|verify|verifier|verification|ticket|state|crumb|uh|s|ck|chk|check|sign(?:ature)?|sig|hmac|mac|digest|auth|stamp|salt|seal|secure|rand(?:om)?|challenge"
          Utf8.tolerant(/\A[_-]*(?:#{names})\z|(?<![a-z])sess(?:ion)?[-_]?(?:id|key|code|hash|no)?\z|_ck\z/i)
        end
        # Of a file, which a `key` may be: `uploads/2026/ab12cd34/report-7.pdf`.
        FILE_PATH = /\/.*\.[A-Za-z]\w{1,4}\z/
        # A UUID, the id of a Mongo record, and an id that says what of (`pm_1Nq…`).
        RECORD_ID = /\A(?:[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}|[0-9a-f]{24}|[a-z]{2,8}_[0-9A-Za-z]+)\z/i
        # A name that is the token, and that of Liferay, whose values are short.
        NAMED = /\A(?:[0-9a-f]{32}|p_auth)\z/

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
          surface, maybe = gate(detail, opts) || return nil
          forged = cross_site(without(detail, maybe.slots))
          Plan.new(forged, [] of Param, key_string(detail, surface), [forged]) # the control, replaced by `followup`
        end

        private def finding(plan : Plan, detail : Store::FlowDetail, answer : CsrfAnswer, taken : Int32) : Detection
          as_text = AsciiBytes.contains_ci?(plan.request, "\r\ncontent-type: text/plain".to_slice)
          severity = as_text && !answer.status.in?(201, 302, 303) && !told_back?(detail, answer) ? Store::Severity::Low : Writes.severity(detail, answer)
          Detection.new(info.id, Category::ACTIVE, detail.row.host, detail.row.url,
            "Possible CSRF: nothing ties this request to the site", severity,
            "no token#{", body as text/plain" if as_text}: #{answer.status} as captured (check that it changes something)", detail.row.id, leg: taken)
        end

        private def accepted(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Int32?
          taken = super || return nil
          taken unless only_read?(detail, answer_of(results[taken]))
        end

        # Whether `answer` is the captured data to the letter, with nothing that says that the request did more
        # than ask for it.
        private def only_read?(detail : Store::FlowDetail, answer : CsrfAnswer) : Bool
          return false unless answer.status == 200 && answer.served? && !Writes.changes?(detail) && !uploads?(detail)
          return false unless captured_answer(detail).try { |captured| answer.unchanged?(captured) }
          surface = InsertionPoints.enumerate(detail, Options.new(allow_unsafe: true), InsertionPoints::DEFAULT_LOCATIONS) || return true
          !Writes.says?(surface) && !told_back?(surface, answer)
        end

        # A form with a file in it, whose field was not left empty.
        private def uploads?(detail : Store::FlowDetail) : Bool
          return false unless InsertionPoints.body_eligible?(detail, multipart: true)
          FILE.matches?(Utf8.text(detail.request_body || Bytes.empty))
        end

        FILE = Utf8.tolerant(/^content-disposition:[^\r\n]{0,400}?;\s?filename\*?=(?:"[^"\r\n]|[^"\s;])/mi)

        private def told_back?(detail : Store::FlowDetail, answer : CsrfAnswer) : Bool
          surface = InsertionPoints.enumerate(detail, Options.new(allow_unsafe: true), InsertionPoints::DEFAULT_LOCATIONS) || return false
          told_back?(surface, answer)
        end

        # Whether the answer repeats a value of the body, which has arrived then.
        private def told_back?(surface : InsertionPoints::Surface, answer : CsrfAnswer) : Bool
          own = (surface.slots + surface.numbers).select { |slot| !slot.loc.query? && !slot.value.empty? }
          short, long = own.first(MAX_SAID).partition { |slot| slot.value.bytesize < 3 }
          answer.says_any?(long.map(&.value.scrub)) || short.any? { |slot| !ASKS.matches?(slot.key) && answer.member?(slot.key.scrub, slot.value.scrub) }
        end

        # What a request that only reads gives and gets back: which record, which page of them, in what language.
        ASKS = Utf8.tolerant(/(?:id|no|num|nr|seq|idx|index|key|code|cd|page|size|limit|offset|type|lang|locale|sort|order|date|year|month|day|draw)\z/i)

        private def gate(detail : Store::FlowDetail, opts : Options) : {InsertionPoints::Surface, Tokens}?
          surface, req = post(detail, opts) || return nil
          return nil if token_somewhere?(surface, req) || Writes.reads?(surface, captured_answer(detail))
          {surface, Tokens.new(one_of_many?(surface) ? [] of InsertionPoints::Slot : surface.slots.select { |slot| maybe?(slot) }, [] of {String, String})}
        end

        # `/files/delete` with a `hash` and nothing else, which says what file then.
        private def one_of_many?(surface : InsertionPoints::Surface) : Bool
          (surface.slots + surface.numbers).count { |slot| !slot.value.empty? } == 1 && ONE_OF_MANY.matches?(surface.path)
        end

        ONE_OF_MANY = Utf8.tolerant(/[a-z]{2}(?<!setting)s\/(?:delete|remove|revoke|cancel|close|destroy|unlink)(?:\.[a-z]{2,4})?\/?\z/i)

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

        # One that could be a token by its looks alone.
        private def maybe?(slot : InsertionPoints::Slot) : Bool
          # In JSON, `session_id` is that of a chat, and a token has a header of its own.
          return false if slot.nested || slot.loc.json?
          name, value = slot.key.scrub, slot.value.scrub
          return true if NAMED.matches?(name) && (name.size == 32 ? value == "1" : value.bytesize >= MIN_TOKEN)
          return false unless SECRET.matches?(value) && CsrfAnswer.generated?(value) && !RECORD_ID.matches?(value)
          # SMF has a generated name as well.
          VAGUE.matches?(name) ? !FILE_PATH.matches?(value) : name.matches?(/\A[0-9a-f]{7,}\z/) && CsrfAnswer.generated?(name)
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

          # What a table asks its server for (DataTables).
          TABLE = {"draw", "start", "length"}
          # And the words of a search form, which answers with a page.
          WORDS = Utf8.tolerant(/\A(?:q|query|keywords?|search(?:[-_]?(?:word|keyword|text|term|query|value|condition|type|field|key))?)\z/i)

          # `answer` is the captured one: data speaks for the thing where a name may be either.
          def self.reads?(surface : InsertionPoints::Surface, answer : CsrfAnswer?) : Bool
            path = URI.decode(surface.path).scrub
            last = path.split('/').reverse_each.find(&.each_char.any?(&.ascii_letter?)) || ""
            changes = answer.try(&.data?) ? ACTS : CHANGES
            return true if pages?(surface, path, last, changes)
            return true if answer.try(&.page?) && !changes.matches?(apart(path)) && searches?(surface)
            does = surface.slots.select { |slot| ACTION.includes?(slot.name.downcase) && slot.value.bytesize <= 64 }
            reads?(last, changes) || (does.map(&.value.scrub) << path).any? { |name| READS.matches?(name) && !changes.matches?(apart(name)) }
          end

          # A search form that holds nothing else than words and filters: a board sends the search one came from
          # along with every post that is written, and a product has keywords.
          private def self.searches?(surface : InsertionPoints::Surface) : Bool
            return false if says?(surface)
            fields = surface.slots + surface.numbers
            return false if fields.none? { |slot| WORDS.matches?(slot.name) && !slot.value.empty? } && of_one?(fields)
            fields.any? { |slot| WORDS.matches?(slot.name) } &&
              fields.all? { |slot| slot.value.empty? || WORDS.matches?(slot.name) || apart(slot.key.scrub).split(/[^A-Za-z]+/, remove_empty: true).all? { |part| FILTERS.matches?(part) } }
          end

          # The new state or price of one record, beside a search field that was left empty.
          private def self.of_one?(fields : Array(InsertionPoints::Slot)) : Bool
            names = fields.reject(&.value.empty?).map(&.name.downcase)
            names.any?(&.in?("id", "no", "key", "cd")) && names.any?(&.in?("status", "state", "price"))
          end

          # The words in the names of the other fields that a search has.
          FILTERS = begin
            pages = "page|p|pg|limit|offset|size|rows|per|index|sort|order|dir|asc|desc|by|view|mode|lang|locale"
            which = "search|filter|from|to|start|end|begin|since|until|date|year|month|day|category|categories|cat|cate|ca|tags?|type|gubun|kind|status|state|" \
                    "fields?|sfl|stx|sca|sst|sod|sop|spt|bo|table|board|bbs|menu|region|area|country|brand|colou?r|min|max|price|cnd|wrd|val|cd|id|no|key|option|submit|btn|button|x|y"
            /\A(?:#{pages}|#{which})\z/i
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
            return true if !changes.matches?(apart(path)) && TABLE.all? { |name| (surface.slots + surface.numbers).any? { |slot| slot.name == name && slot.value.each_char.all?(&.ascii_number?) } }
            names.size > 1 || (names.size == 1 && !changes.matches?(apart(path)) && !OWN.matches?(apart(last)))
          end

          # `updateEmail` as `update-Email`.
          def self.apart(name : String) : String
            name.gsub(/(?<=[a-z])(?=[A-Z])/, "-")
          end

          # Whether the address speaks for a change.
          def self.changes?(detail : Store::FlowDetail) : Bool
            target = apart(detail.row.target.scrub)
            CHANGES.matches?(target) || OWN.matches?(target)
          end

          # And that are things in front of others: a path ends with one (`/posts/7/like`, `/insertArticle.do`).
          LAST = begin
            verbs = "write|insert|modify|regist(?:er)?|proc|process|toggle|favou?rite|like|mark|archive|ban|lock|unlock|promote|demote|accept|decline|store|" \
                    "restart|start|stop|restore|generate|rotate|purge|unlink|post|apply|switch|ship|forbid|move|role|book|notify|complete|close|open|onsale|" \
                    "connect|disconnect|pin|unpin|mute|hide|merge|sync|run|execute|install|del|mod|upd|ins|upvote|downvote|recommend|bookmark|star|unstar|react|coupon|sell|consent|impersonate|bet|" \
                    "deploy|reboot|shutdown|kick|eliminar|guardar|l(?:oe|ö)schen|speichern|supprimer|enregistrer|(?:likes|follows|votes|favou?rites|bookmarks|reactions)\\z"
            Utf8.tolerant(/(?<![a-z])(?:#{verbs})(?![a-z])/i)
          end
          # `updateprofile`, `boardwrite_ok.php`. Not `address`, `additional` or `updates`.
          TOGETHER = begin
            front = "add(?!ress|on|it|ed)|update(?![sd]|able)|delete(?!d)|remove(?!d)|insert|create(?!d)|modify|regist|save(?!d)|change(?![sd]|log)"
            Utf8.tolerant(/(?<![a-z])(?:#{front})[a-z]{3,}|(?<![a-z])[a-z]{3,}(?:update|delete|insert|modify|write|regist|remove|save)(?:[-_]?(?:proc|ok|process|action|form))?(?![a-z])/i)
          end
          # What a message is, once somebody has seen it.
          # And what one record of several is made.
          SEEN = Utf8.tolerant(/(?<![a-z])(?:notification|message|alert|mail|inbox)[^?]{0,40}\/(?:read|seen)-?(?:all)?\/?(?=\?|\z)|\/(?:\d+|[0-9a-f]{8}-[0-9a-f-]{27})\/(?:default|primary)\/?(?=\?|\z)/i)
          # Fields that set something, whatever the address says: `{"qty":2}`. Not for a price.
          WORKS_OUT = Utf8.tolerant(/calculat|comput|estimat|quot(?:e|ation)|simulat|convert|preview|pric(?:e|ing)|shipping|availab|check/i)
          SETS      = Utf8.tolerant(/(?:\A|_|(?<=[a-z])(?=[A-Z]))(?i:qty|quantity|enabled|rating|priority|checked|role|use_?yn)\z/)
          # `mode=D`
          CRUD = Utf8.tolerant(/\A(?:mode|oper|crud|work|proc|cmd)_?(?:type|mode|cd|gb)?\z/i)

          # Whether the end of the address, a field or the value of one that says what to do speaks for a change.
          def self.says?(surface : InsertionPoints::Surface) : Bool
            last = apart(URI.decode(surface.path).scrub.split('/').reverse_each.find(&.each_char.any?(&.ascii_letter?)) || "")
            return true if verb?(last) || SEEN.matches?(apart(surface.path.scrub))
            sets = !WORKS_OUT.matches?(last)
            (surface.slots + surface.numbers).any? do |slot|
              next true if (sets && SETS.matches?(slot.key) && !slot.value.empty?) || (slot.value.in?("C", "I", "U", "D") && CRUD.matches?(slot.key))
              value = slot.value.bytesize <= 64 ? apart(slot.value.scrub) : next false
              ACTION.includes?(slot.name.downcase) ? CHANGES.matches?(value) || verb?(value) : value.matches?(ALONE)
            end
          end

          private def self.verb?(name : String) : Bool
            LAST.matches?(name) || TOGETHER.matches?(name)
          end

          # `mode=delete`
          ALONE = Utf8.tolerant(/\A(?:#{VERBS}|del|mod|upd|ins)\z/i)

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
