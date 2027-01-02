require "json"
require "socket"
require "./rule"
require "./baas_anonymous_read"
require "./json_objects"
require "./sent"
require "../../url"
require "../../media_type"

module Gori
  module Probe
    module Passive
      # Records of several people in an answer to nobody in particular: a list in which at least two have an
      # e-mail address of their own and, beside it, something that no public list of people gives away. That is
      # when they were born, when and from where they signed in, or an identity number; or a phone number or an
      # address where the records are a shop's customers, orders, bookings or the writers of reviews. Medium.
      #
      # Nothing in the request may name its caller: no login header, no cookie but those of analytics and the
      # edge, no token in the query and no long random part in the path, as a share link has. Somebody whose
      # address the request had is known to the caller, as is a booking that was asked for by its number.
      #
      # Names with an e-mail address are no finding, since staff pages, package registries and commit lists are
      # public, nor are stores, agents and offices with a phone number and an address, also where they can be
      # booked, servers with an address of the network, and animals with a birthday. A page that Next.js and
      # others render brings the same records in a `<script type="application/json">`.
      class PersonalDataAnonymous < Rule
        def info : RuleInfo
          RuleInfo.new("personal_data_anonymous", "Personal data of several people readable without sign-in",
            "Flags a JSON list, or the JSON state in a page, with the e-mail addresses of several people beside a birth date, sign-in data or a customer's phone number, answered to a request without a login.",
            Category::INFOLEAK)
        end

        # All of these see a name in lower case and without `_`.
        class_getter secret : Regex { /\A(?:birth(?:date|day|ymd|dt)?|brthdy|brthymd|dateofbirth|dob|(?:e?mail|phone)(?:verified|confirmed)at|(?:last|current)(?:login|signin|loggedin|logged)(?:at|on|date|time|ip|ipaddress)?|(?:login|signin)(?:count|ip)|ip(?:signup|opt)|(?:last|client|user|remote|register(?:ed)?|registration|signup|created|login)ip(?:addr(?:ess)?)?|ssn|socialsecurity(?:number|no)?|passport(?:number|no)|nationalid(?:number)?|residentnumber|residentregistrationnumber|idcard(?:number|no)?)\z/ }
        class_getter contact : Regex { /\A(?:(?:customer|user|buyer|recipient|shipping|billing|guest|member|patient|passenger|contact|home|work)?(?:phone|phonenumber|phoneno|mobile|mobilephone|mobilenumber|cellphone|tel|telephone|telno)|hpno|mobileno|mbtlnum|(?:customer|user|buyer|recipient|shipping|billing|guest|member|patient|passenger|home|street|full)?address(?:line)?1?|street)\z/ }
        # Of an account, and answered with yes or no.
        class_getter account : Regex { /\A(?:(?:is)?emailverified|(?:is)?emailconfirmed|isadmin|issuperuser|(?:is)?(?:blocked|banned)|(?:is)?(?:twofactor|mfa|2fa|totp)(?:auth)?enabled)\z/ }
        # Of where somebody was, and not of when they were born: this may stand beside the person.
        class_getter seen : Regex { /ip|login|logged|signin/ }
        # What only a public person's record has, and a user's of Gitea, which shows them to anybody.
        class_getter public : Regex { /\A(?:party|partyname|politicalparty|polynm|ward|constituency|electorate|currentrole|jersey(?:number)?|squadnumber|shirtnumber|filmography|loginname|starredreposcount|breed|species|pedigree|horse|dog|cat|pet|partynm|animal|books|publications|bibliography|discography|moniker|domain)\z/ }
        # What such a list is called, in the path and around a record.
        class_getter customers : Regex { /\A(?:customers?|buyers?|passengers?|patients?|subscribers?|guests?|customerlist)\z/ }
        # What they did, which has a place or a shop in it as well: the record has to say that it is one's.
        class_getter deeds : Regex { /\A(?:orders?|bookings?|reservations?|registrations?|sign-?ups?|orderlist)\z/ }
        class_getter deed : Regex { /\A(?:ticket(?:id|no|number|code|type)?|checkedinat|(?:order|booking|reservation|registration|signup)(?:s|ed)?(?:id|no|number|date|code|status|at|items?)|check(?:in|out)(?:date|at)|arrival(?:date)?|departure(?:date)?|paid|payment(?:id|no|status|method|date|at|intent(?:id)?)|total(?:amount)?|amount|quantity|qty|partysize)\z/ }
        class_getter writers : Regex { /\A(?:reviews?|comments?|ratings?|feedbacks?|testimonials?)\z/ }
        class_getter written : Regex { /\A(?:text|comment|content|message|review|reviewtext|body|feedback|contents)\z/ }
        # An address of the network says of whom it is only beside something of theirs.
        class_getter ip : Regex { /\Aip(?:addr(?:ess)?)?\z/ }
        class_getter agent : Regex { /\A(?:useragent|ua|browser)\z/ }
        # A name that says nothing of what is in it, so that the one around it still holds. In a path, too.
        class_getter plain : Regex { /\A(?:items?|data|results?|list|rows?|contents?|edges?|nodes?|records?|entries|docs|documents|hits|values|payload|response|body|collection|embedded|(?:page)?props|initial(?:state|data|props)|state|attributes|source|profile|contact(?:info|details?)?|details?|info|(?:shipping|billing|delivery|home)?(?:address)?|user|author|reviewer|writer|account|member|person|customer|buyer|guest|passenger|patient|recipient|\d+)\z/ }
        class_getter plain_path : Regex { /\A(?:list|all|recent|latest|search|export|index|get|page|query|find|public|items|data|json|v?\d+|[0-9a-f\-]{24,}|)\z/ }
        # What is said there is said of the person around it, too.
        class_getter about : Regex { /\A(?:personal|basic|private|user|account|contact|login|security|meta)(?:info|details?|data)?\z/ }
        # Whose the fields around it are.
        class_getter owner : Regex { /\A(?:user|author|reviewer|writer|customer|member|account|buyer|guest|passenger|patient|recipient|subscriber)\z/ }
        # A name that says itself whose it is: `customerEmail`, `shipping_phone`.
        class_getter customer_name : Regex { /\A(?:customer|buyer|recipient|shipping|billing|guest|passenger|patient)(?:e?mail|phone|mobile|address|tel)/ }

        class_getter mail : Regex { /\A([A-Za-z0-9][\w.+\-']{0,63})@([A-Za-z0-9.\-]{1,190}\.[A-Za-z]{2,24})\z/ }
        class_getter address : Regex { /(?<![\w.+\-'])[\w.+\-']{1,64}+@[A-Za-z0-9.\-]{1,190}\.[A-Za-z]{2,24}/ }
        # A desk's, and one of a sample.
        class_getter desk : Regex { /\A(?:info|support|sales|contact|help(?:desk)?|admin(?:istrator)?|office|hello|no-?_?reply|service|team|marketing|press|media|jobs|careers|hr|billing|webmaster|postmaster|customer-?_?(?:service|care)|enquir(?:y|ies)|inquir(?:y|ies)|reception|abuse|noc|hostmaster|peering|security|domains?|dns|rights|booking|reservations?|orders?|shop|store)\d*\z|\A(?:mail|email|user|name|your-?_?(?:name|email)|john\.?doe|jane\.?doe)\z/i }
        class_getter sample : Regex { /\A(?:(?:[a-z0-9\-]+\.)*example\.(?:com|org|net|edu)|(?:email|domain|yourdomain|company|yourcompany|test|sample|mail)\.com|.+\.(?:example|invalid))\z/i }

        # Without the quote that opens the name, which would be a place to start at on every line of a page.
        class_getter gate : Regex { Utf8.tolerant(/(?:[Mm]ail[^"\\]{0,12}+|EMAIL)\\?"\s{0,4}:\s{0,4}"[^"\s@]{1,64}@/) }
        class_getter state : Regex { Utf8.tolerant(/<script\b[^<>]{0,512}?\btype\s{0,4}=\s{0,4}["']?application\/json\b[^<>]{0,512}>|<script\b[^<>]{0,512}>\s{0,64}window\.(?:__\w{1,40}__|\w{0,24}state)\s{0,4}=\s{0,4}(?=[{\[])/i) }
        class_getter state_end : Regex { Utf8.tolerant(/<\/script/i) }

        # A request that says who may read it, in its address: not `keyword`, `sort_key`, `author`, `design`,
        # `hashtag`, `postal_code` or `preferences`.
        class_getter key_name : Regex { /token|(?<!sort|order|search|filter|group|sort_|order_|search_|filter_|group_)key(?!word)|sig\z|(?<!de)sign\z|(?<!as)signed\z|signature|auth(?!or(?!i[sz]))|session|sid\z|secret|passw|hash(?!tag)|invite|share|ticket|(?<!country|postal|zip|area|language|currency|country_|postal_|zip_|area_|language_|currency_)code|pnr|confirm|(?<!p)reference|booking|last_?name|surname|mail|phone/i }
        # Not the cursor or the filter of a list, which is JSON in base64 as well.
        class_getter jwt : Regex { /\AeyJ[\w\-]+\.(?:eyJ|\.)/ }
        class_getter random : Regex { /\/(?=[A-Za-z_\-]{0,63}\d)(?=[\d_\-]{0,63}[A-Za-z])(?:[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}|[A-Za-z0-9_]{16,})(?=[\/.?]|\z)/i }
        # Made-up people that anybody may read, and pages that show a component with some.
        class_getter demo : Regex { /(?:\A|[\/.\-])(?:jsonplaceholder|fakerapi|reqres|dummyjson|randomuser|mockapi|fakestoreapi|mocky|beeceptor|demos?|docs?|examples?|samples?|storybook|playground|mocks?|(?:demo|mock|fake|dummy|sample)[_\-]?(?:data|api|db)?\d*|test[_\-]?data|councill?ors?|lawmakers?|legislators?|politicians?|fixtures?|tutorials?|openapi|swagger|api-?docs|schemas?)(?:[\/.\-]|\z)/i }

        MAX_PEOPLE  = 200
        MAX_SCRIPTS =   8

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless (resp = ctx.response) && (200..299).includes?(resp.status) && resp.status != 201
          page = !ctx.json_answer?
          return unless (text = readable(ctx, page)) && PersonalDataAnonymous.gate.matches?(text)
          path = Gori::Url.origin_path(Utf8.subject(ctx.req.target)).partition('?')[0]
          return if !ctx.anonymous? || named?(ctx) || demo?(ctx.host, path)
          word = subject(path)
          sent = Set(String).new
          ctx.inputs.each { |input| input.value.scan(PersonalDataAnonymous.address) { |m| sent << m[0].downcase } }
          texts(text, page) do |json|
            next if JsonObjects.described.matches?(json)
            next unless fields = People.new(word, sent).read(json)
            acc << Detection.new("personal_data_anonymous", Category::INFOLEAK, ctx.host, ctx.url,
              "Personal data of several people without sign-in", Store::Severity::Medium, evidence_text("email with #{fields.join(" ")}", 120), ctx.fid)
            break
          end
        end

        # What the path says the records are: `orders` of `/api/orders/recent` and of `/getOrderList.do`.
        private def subject(path : String) : String
          words = Sent.plain(path).split('/').map(&.partition('.')[0].delete("_\\-"))
          (words.reverse_each.find { |word| !PersonalDataAnonymous.plain_path.matches?(word) } || "").lchop("get").rchop("list")
        end

        # The text of an answer in JSON, or of a page that carries its state as JSON.
        private def readable(ctx : Context, page : Bool) : String?
          return unless ctx.sieve.may?(PersonalDataAnonymous.gate)
          return ctx.body_text unless page
          ctx.client_body_text if ctx.html? && ctx.sieve.may?(PersonalDataAnonymous.state)
        end

        private def demo?(host : String, path : String) : Bool
          BaasAnonymousRead::FIREBASE_HOSTS.any? { |suffix| host.downcase.ends_with?(suffix) } || {host, path}.any? { |place| PersonalDataAnonymous.demo.matches?(place) }
        end

        private def named?(ctx : Context) : Bool
          path = Utf8.subject(ctx.req.target).partition('?')[0]
          return true if PersonalDataAnonymous.random.matches?(path) || path.matches?(/;\w{0,24}(?:session|sid)\w{0,24}=/i)
          return true if ctx.query_pairs.any? { |(name, value)| PersonalDataAnonymous.jwt.matches?(value) || (value.size >= 6 && PersonalDataAnonymous.key_name.matches?(name)) }
          ctx.inputs.any? { |input| input.where != "query" && input.value.size >= 6 && input.path.matches?(/token|passw|secret|signature|otp|pnr|confirm|(?<!p)reference|booking_?(?:no|id|code|ref)|last_?name|surname/i) }
        end

        private def texts(text : String, page : Bool, & : String ->) : Nil
          return yield text unless page
          seen = 0
          text.scan(PersonalDataAnonymous.state) do |m|
            break if (seen += 1) > MAX_SCRIPTS
            from = m.byte_end(0)
            to = PersonalDataAnonymous.state_end.match_at_byte_index(text, from).try(&.byte_begin(0)) || text.bytesize
            yield text.byte_slice(from, to - from)
          end
        end

        # Whose records an object is among, as a name around it says.
        private enum Among
          Nobody
          Customers
          Deeds
          Writers
          Users
        end

        # Walks a JSON text for the people in its lists. A text cut short gives up what was read before.
        private class People
          @among : Among

          # What was read of one object: its e-mail address, and the telling fields beside it, those of an
          # object inside it (`address`, `profile`) too.
          private class Record
            property mail : String?
            property owner : String?
            property ip : String?
            getter secrets = [] of String
            getter contacts = [] of String
            property? customer = false
            property? public = false
            # An order's number, which no shop or place has.
            property? deed = false
            # The text of a review: the one beside it is who wrote it.
            property? written = false
            property? agent = false
          end

          # `sent` are the addresses in the request, in lower case: the caller knows those people.
          def initialize(word : String, @sent : Set(String))
            @among = named(word) || Among::Nobody
            # Each list at the outside, by the mail addresses in it.
            @people = {} of String => Array(String)
            @found = nil.as(Array(String)?)
            @lists = 0
          end

          # The names of the fields two people have in one list, nil when there are none.
          def read(json : String) : Array(String)?
            json = json.lstrip
            json = json.sub(JsonObjects.guard, "") unless json[0]?.in?('{', '[')
            begin
              walk(JSON::PullParser.new(json), "", 0, @among)
            rescue JSON::ParseException
              settle
            end
            @found
          end

          MAX_DEPTH = 64

          private def walk(pull : JSON::PullParser, name : String, depth : Int32, among : Among) : Record?
            return pull.skip if depth > MAX_DEPTH
            case pull.kind
            when .begin_object? then object(pull, name, depth, among)
            when .begin_array?  then list(pull, name, depth, among)
            else                     pull.skip
            end
          end

          private def list(pull : JSON::PullParser, name : String, depth : Int32, among : Among) : Nil
            @lists += 1
            pull.read_array do
              walk(pull, name, depth + 1, among)
            end
            settle if (@lists -= 1) == 0
          end

          private def settle : Nil
            @found ||= @people.first_value.first(6) if @people.size > 1
            @people.clear
          end

          private def object(pull : JSON::PullParser, around : String, depth : Int32, among : Among) : Record
            record = Record.new
            pull.read_object do |key|
              name = key.bytesize > 48 ? "" : key.downcase.delete("_\\- ")
              say(record, name)
              case pull.kind
              when .begin_object?, .begin_array?
                walk(pull, name, depth + 1, among(among, name)).try { |inner| merge(record, inner, name) }
              when .string?, .int?, .float? then field(record, key, name, pull)
              when .bool?
                record.secrets << key if PersonalDataAnonymous.account.matches?(name)
                pull.read_next
              else pull.skip
              end
            end
            person(record, around, among)
            record
          end

          # What a name alone says of the record it is in.
          private def say(record : Record, name : String) : Nil
            record.public = true if PersonalDataAnonymous.public.matches?(name)
            record.deed = true if PersonalDataAnonymous.deed.matches?(name)
            record.written = true if PersonalDataAnonymous.written.matches?(name)
            record.agent = true if PersonalDataAnonymous.agent.matches?(name)
          end

          private def named(name : String) : Among?
            return Among::Customers if PersonalDataAnonymous.customers.matches?(name)
            return Among::Deeds if PersonalDataAnonymous.deeds.matches?(name)
            return Among::Writers if PersonalDataAnonymous.writers.matches?(name)
            Among::Users if name.in?("users", "members", "accounts")
          end

          # Does it begin with `name`, or does what holds around that hold in it?
          private def among(holds : Among, name : String) : Among
            named(name) || (PersonalDataAnonymous.plain.matches?(name) ? holds : Among::Nobody)
          end

          # What an object inside of a person says of them. A pet's birthday is not its seller's.
          private def merge(record : Record, inner : Record, name : String) : Nil
            if inner.mail
              record.owner ||= inner.mail if !inner.public? && PersonalDataAnonymous.owner.matches?(name)
              return
            end
            record.public = true if inner.public?
            return unless PersonalDataAnonymous.plain.matches?(name) || PersonalDataAnonymous.about.matches?(name)
            record.secrets.concat(inner.secrets)
            record.contacts.concat(inner.contacts)
          end

          private def field(record : Record, key : String, name : String, pull : JSON::PullParser) : Nil
            number = !pull.kind.string?
            value = number ? pull.raw_value : pull.string_value
            if !number && name.includes?("mail") && PersonalDataAnonymous.mail.matches?(value)
              record.mail ||= somebody(value)
              told = true
            else
              told = tells?(record, key, name, value, number)
            end
            record.customer = true if told && PersonalDataAnonymous.customer_name.matches?(name)
            pull.read_next
          end

          # An address of one person's own.
          private def somebody(mail : String) : String?
            local, _, host = mail.rpartition('@')
            mail.downcase unless PersonalDataAnonymous.desk.matches?(local) || PersonalDataAnonymous.sample.matches?(host)
          end

          private def tells?(record : Record, key : String, name : String, value : String, number : Bool) : Bool
            if PersonalDataAnonymous.contact.matches?(name)
              record.contacts << key if reaches?(name, value)
            elsif PersonalDataAnonymous.ip.matches?(name)
              record.ip = key if telling?("ip", value)
            elsif telling?(name, value, number)
              record.secrets << key
            else
              return false
            end
            true
          end

          # A whole phone number, or an address with a number in it.
          private def reaches?(name : String, value : String) : Bool
            value.size >= 5 && value.count(&.ascii_number?) >= (name.matches?(/addr|street/) ? 1 : 7) && !value.includes?('*')
          end

          # A date, a time, an address of the network, a number: not a label, a mask or an empty one.
          private def telling?(name : String, value : String, number : Bool) : Bool
            return number && value.in?("0", "1") if PersonalDataAnonymous.account.matches?(name)
            PersonalDataAnonymous.secret.matches?(name) && telling?(name, value)
          end

          private def telling?(name : String, value : String) : Bool
            return false if value.includes?('*') || !value.matches?(/[1-9a-f]/i)
            return Socket::IPAddress.valid?(value) && !value.in?("127.0.0.1", "::1") if name.matches?(/ip(?:addr(?:ess)?|signup|opt)?\z/)
            digits = value.count(&.ascii_number?)
            name.ends_with?("count") ? digits > 0 : digits >= 6 && !value.starts_with?(/0001-01-01|1970-01-01T00:00:00/)
          end

          private def person(record : Record, around : String, among : Among) : Nil
            return unless (mail = record.mail || record.owner) && !record.public? && !@sent.includes?(mail)
            return unless @lists > 0 && @people.size < MAX_PEOPLE
            fields = secrets(record, among)
            if record.mail.nil?
              fields = fields.select { |key| PersonalDataAnonymous.seen.matches?(key.downcase) }
            elsif customer?(record, around, among)
              fields += record.contacts
            end
            @people[mail] = fields.uniq unless fields.empty?
          end

          private def secrets(record : Record, among : Among) : Array(String)
            # A sender is blocked as well, and is no user.
            fields = among.users? ? record.secrets : record.secrets.reject(&.matches?(/\A(?:is_?)?(?:blocked|banned)\z/i))
            ip = record.ip || return fields
            !fields.empty? || record.agent? || (among.writers? && record.written?) ? fields + [ip] : fields
          end

          # Is it somebody's own phone number and address, and not the shop's they wrote of or ordered from?
          private def customer?(record : Record, around : String, among : Among) : Bool
            return true if among.customers? || record.customer?
            return false unless among.deeds? || among.writers?
            (among.deeds? ? record.deed? : record.written?) || PersonalDataAnonymous.owner.matches?(around)
          end
        end
      end
    end
  end
end
