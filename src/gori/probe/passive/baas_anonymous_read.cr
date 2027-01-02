require "uri"
require "./rule"
require "./secret_in_url"
require "../../media_type"

module Gori
  module Probe
    module Passive
      # A backend-as-a-service database that answers a caller with no identity (category "infoleak").
      # Firebase and Supabase let the page talk to the database directly, and only the project's rules
      # (Firebase security rules, Postgres row-level security) stand in between. Leaving them open is
      # the default of a tutorial, and it is the whole breach: the key in the page reads every row.
      #
      # Recognised by the service's own address and answer, and only when the request proves no user:
      #   * Firebase Realtime Database: `<db>.firebaseio.com/<path>.json` with no `auth` and no
      #     `access_token`, answered with anything but `null`;
      #   * Firestore's REST API with no `Authorization`, answered with documents. An API key is not an
      #     identity;
      #   * Supabase (PostgREST under `/rest/v1/`) where the bearer is the project's public key,
      #     answered with rows.
      #
      # A table can be public on purpose (a product list, Hacker News' API), so what the rows hold
      # sets the severity: High with a credential or an identity number in them, Medium with contact
      # details, Low otherwise.
      #
      # Known misses: what the web SDKs read. Realtime Database's uses a WebSocket, and Firestore's a
      # `Listen/channel` pair where one request carries the sign-in and another brings the documents.
      class BaasAnonymousRead < Rule
        def info : RuleInfo
          RuleInfo.new("baas_anonymous_read", "Firebase or Supabase data readable without sign-in",
            "Flags Firebase Realtime Database, Firestore and Supabase answers that return data to a request with no user identity.",
            Category::INFOLEAK)
        end

        FIREBASE_HOSTS = {".firebaseio.com", ".firebasedatabase.app"}
        SUPABASE_HOSTS = {".supabase.co", ".supabase.in", ".supabase.red"}
        REST_PATH      = "/rest/v1/"

        # {column names, severity}. The value must be there: a string, a number, or Firestore's typed
        # wrapper of one, with the digit or the `@` that a label (`"email":"Email address"`) does not
        # have. A short number is a flag or a count (`"has_password":1`, `"mobile":85`). An `address`
        # that opens on `0x` is a contract's.
        class_getter columns : Array({Regex, Store::Severity}) do
          value = %q("\s*:\s*(?:(?:\{\s*"stringValue"\s*:\s*)?"(?!0x)[^"\d@]{0,64}[\d@]|(?:\{\s*"integerValue"\s*:\s*)?"?\d{6}))
          prefix = %q("(?:[A-Za-z]{1,20}?[_\-]?)??)
          [
            {/#{prefix}((?i:password|passwd|password_?hash|secret|access_?token|refresh_?token|auth_?token|reset_?token|api_?key|private_?key|ssn|social_?security_?number|passport_?(?:number|no)|national_?id|card_?number|iban|cvv))#{value}/, Store::Severity::High},
            {/#{prefix}((?i:e?mail|email_?address|phone|phone_?number|mobile|telephone|street|address|address_?line_?1|birth_?date|date_?of_?birth|birthday|dob|ip_?address))#{value}/, Store::Severity::Medium},
          ].map { |(rx, severity)| {Utf8.tolerant(rx), severity} }
        end

        # A table of shops or of what a site says of itself, whose telephone and address are there to be found. Not
        # `contact_info`, where those who wrote to it stand.
        class_getter premises : Regex { /\A\/?(?:(?:site|website|app|company|business|shop|store|restaurant|clinic|hotel)_?(?:settings?|configs?|info|information|details)|settings|stores?|shops?|branch(?:es)?|restaurants?|clinics?|hospitals?|locations|offices|venues?|hotels?|dealers?|pharmac(?:y|ies))\z/i }
        class_getter persons : Regex do
          # In a field of its own or in a record inside: `"ownerPhone":"010…"`, `"owner":{"name":…}`.
          who = %q((?:owner|ceo|birth|dob|user|manager|customer|member|staff|person|representative|doctor|employee|seller|resident|profile(?!_?(?:ima?ge?|photo|pic))|author|created_?by|first_?name|last_?name|contact_?name))
          leaf = %q("(?:string|integer|double|boolean|null|timestamp|reference|geoPoint)Value")
          Utf8.tolerant(/"(?:[a-z]{1,20}_?)??#{who}[a-z_]{0,20}"\s{0,4}:\s{0,4}(?:\{\s{0,4}(?!#{leaf})"|(?:\{\s{0,4}#{leaf}\s{0,4}:\s{0,4})?(?:"[^"]{1,200}[@\d]|\d{6}))|
            "(?:first|last|contact)_?name"\s{0,4}:\s{0,4}(?:\{\s{0,4}#{leaf}\s{0,4}:\s{0,4})?"[^"]/ix)
        end

        class_getter firestore : Regex { Utf8.tolerant(/"name"\s*:\s*"projects\/[^"\/]{1,64}\/databases\/[^"\/]{1,64}\/documents\/([^"\/]{1,128})\/[^"]{1,1500}"\s*,\s*"(?:fields|createTime)"\s*:/) }

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless (resp = ctx.response) && resp.status.in?(200, 206)
          return unless found = source(ctx)
          service, place = found
          text = ctx.body_text || return
          held = held(text)
          severity = held.try(&.[1]) || (place == "/" ? Store::Severity::Medium : Store::Severity::Low)
          severity = Store::Severity::Low if severity.medium? && BaasAnonymousRead.premises.matches?(place) && !BaasAnonymousRead.persons.matches?(text)
          # The names are joined by spaces: the store splits evidence at ", ".
          evidence = "#{service} #{evidence_text(place, 80)}"
          evidence += " (#{held[0]})" if held
          acc << Detection.new("baas_anonymous_read", Category::INFOLEAK, ctx.host, ctx.url,
            "Database readable without sign-in", severity, evidence, ctx.fid)
        end

        # {service, table or path} when this is one of them answering nobody in particular.
        private def source(ctx : Context) : {String, String}?
          host = ctx.host.downcase
          path = Utf8.subject(ctx.req.target.partition('?')[0])
          if FIREBASE_HOSTS.any? { |suffix| host.ends_with?(suffix) }
            {"Firebase Realtime Database", path.rchop(".json")} if realtime?(ctx, path)
          elsif host == "firestore.googleapis.com"
            firestore(ctx)
          elsif path.starts_with?(REST_PATH)
            supabase(ctx, host, path)
          end
        end

        private def realtime?(ctx : Context, path : String) : Bool
          return false unless ctx.req.method == "GET" && path.ends_with?(".json") && ctx.anonymous?
          return false if named?(ctx, "auth") || named?(ctx, "access_token")
          # `null` is what an empty path answers, and `/.settings/` belongs to the owner alone.
          text = ctx.body_text.try(&.strip)
          !text.nil? && !text.in?("", "null", "{}", "[]") && Gori::MediaType.json_document?(ctx.content_type)
        end

        private def firestore(ctx : Context) : {String, String}?
          # A POST to the collection creates a document and answers with it: a contact form.
          path = ctx.req.target.partition('?')[0]
          return unless ctx.req.method == "GET" || path.ends_with?(":runQuery") || path.ends_with?(":batchGet")
          return unless ctx.anonymous? && !named?(ctx, "access_token")
          return unless (text = ctx.body_text) && (m = BaasAnonymousRead.firestore.match(text))
          {"Firestore collection", m[1]}
        end

        # The table's name follows the prefix. `rpc/` is a function, whose answer is its own affair.
        private def supabase(ctx : Context, host : String, path : String) : {String, String}?
          return unless ctx.req.method == "GET" && public_key_only?(ctx, host)
          table = path.byte_slice(REST_PATH.bytesize)
          return if table.empty? || table.includes?('/')
          return unless ctx.body_text.try(&.lstrip.matches?(/\A\[?\s*\{\s*"/))
          {"Supabase table", table}
        end

        # The bearer, when there is one, is the key every visitor's page holds. A signed-in user's own
        # token takes its place there. On a domain of the project's own the `apikey` header tells.
        private def public_key_only?(ctx : Context, host : String) : Bool
          headers = ctx.req.headers
          key = headers.get?("apikey") || ctx.query_pairs.find { |(name, _)| name == "apikey" }.try(&.[1])
          return false unless key || SUPABASE_HOSTS.any? { |suffix| host.ends_with?(suffix) }
          bearer = headers.get?("Authorization").try(&.strip.lchop("Bearer ").strip)
          {key, bearer}.all? { |value| value.nil? || value.empty? || public_key?(value) }
        end

        private def public_key?(value : String) : Bool
          value.starts_with?("sb_publishable_") || SecretInUrl.supabase_anon?(value)
        end

        private def named?(ctx : Context, name : String) : Bool
          ctx.query_pairs.any? { |(key, value)| key == name && !value.empty? }
        end

        # The most telling columns with a value, and what they are worth.
        private def held(text : String) : {String, Store::Severity}?
          names = [] of String
          top = nil.as(Store::Severity?)
          BaasAnonymousRead.columns.each do |(rx, severity)|
            text.scan(rx) do |m|
              name = m[1].downcase
              names << name unless names.includes?(name)
              top ||= severity
              break if names.size >= 4
            end
          end
          top.try { |severity| {names.first(4).join(' '), severity} }
        end
      end
    end
  end
end
