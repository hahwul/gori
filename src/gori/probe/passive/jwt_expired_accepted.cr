require "base64"
require "uri"
require "./rule"
require "./jwt"
require "./cacheable_api"
require "./cleartext_credentials"
require "./secret_in_url"
require "../../cache_status"
require "../../jwt"
require "../../media_type"
require "../../raw_json"
require "../../sign_in"

module Gori
  module Probe
    module Passive
      # A JWT that had expired when it was sent, and that the server answered as if it had not (category
      # "headers"). A token that is never too old cannot be waited out: one from a log, a backup or a lost
      # device works for good. Sending an old capture again from the Repeater is the usual way to see this.
      #
      # A public endpoint answers any token, so the answer has to show that this one was read: it holds the
      # token's own subject, e-mail address or user name, which the request says nowhere else. An address or a
      # random id counts anywhere in the answer. A short one (`7`, `ann`) is a product's or a word's as well, so
      # it has to be the id or the name of the record that is the caller's: in `user`, `me` or `account`, or the
      # whole answer of `/me`.
      #
      # And nothing else in the request may have signed the caller in: no second token that is still good, no
      # session cookie, no API key, no password.
      #
      # A public list that names its authors by such an id can still hold the caller's.
      #
      # Left out: a refresh, which takes an expired token by design and answers with a new one; a copy from a
      # cache; up to ten minutes past the end, since libraries allow for clocks that differ (five minutes in
      # .NET); and a saved Repeater tab whose answer has no `Date`, since the token may have been good then.
      class JwtExpiredAccepted < Rule
        def info : RuleInfo
          RuleInfo.new("jwt_expired_accepted", "Expired JWT accepted",
            "Flags a request whose only credential is an expired JWT and whose 2xx response returns that token's own user.",
            Category::HEADERS)
        end

        LEEWAY = 600_i64
        # Past this an `exp` counts milliseconds.
        MAX_SECONDS = 100_000_000_000_i64
        MAX_TOKENS  =                   8

        # Names of the claims that say who, without `_`. .NET writes some as the end of a URL
        # (`http://schemas.xmlsoap.org/…/nameidentifier`).
        SUBJECTS = Set{"sub", "id", "email", "preferredusername", "upn", "userid", "uid", "username", "uniquename", "nameid",
                       "nameidentifier", "emailaddress", "login"}
        # Members that name a record, and the ones that hold the caller's.
        NAMES  = %w[id _id sub uid user_id userId username user_name login email]
        OWN    = %w[user me account profile member customer viewer currentUser current_user]
        AROUND = %w[data result response payload]
        ITEM   = %w[id _id title]

        MAX_CLAIMS = 12

        class_getter refresh : Regex { /refresh|renew|token|log-?_?(?:in|out|on)|sign-?_?(?:in|out)|revoke|auth(?:enticate|orize)/i }
        class_getter own_path : Regex { /\/(?:me|self|profile|account|user_?-?info|who_?-?am_?-?i|session|(?:get|current)?_?-?user|users?\/current|user[_\-\/]?(?:profile|details))\/?\z/i }
        # Spring's `accountNonExpired` says the opposite.
        class_getter refused : Regex { Utf8.tolerant(/(?<!non)(?<!non_)expired(?!"\s*+:\s*+(?:false|null)|_?(?:at|on)\b)|unauthori[sz]ed|not[ _\-]?authenticated|invalid[ _\-]?(?:token|session)|"(?:success|ok|authenticated)"\s*+:\s*+(?:false|0)|"error"\s*+:\s*+(?:"[^"]|true|\{)/i) }
        class_getter naming : Regex { /\Acookie\z|user(?!-?agent)|account|member|(?:\A|-)(?:id|uid|sub)\z/i }
        class_getter anti_forgery : Regex { /csrf|xsrf/i }
        # A value that means one user and nothing else: an address, or an id with digits and letters in it.
        class_getter telling : Regex { /\A(?:[^\s@]+@[^\s@]+|(?=[^\d]*\d)(?=[^A-Za-z]*[A-Za-z])\S{8,})\z/ }

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless ctx.jwt_in_head? && answers?(ctx) && ctx.dated? && (found = expired(ctx)) && (text = answer(ctx, found[1]))
          location, token, claims, exp = found
          path = Utf8.subject(ctx.req.target.partition('?')[0])
          return if JwtExpiredAccepted.refresh.matches?(path) || other_credential?(ctx, token)
          return unless answered_for?(ctx, text, token, subjects(claims), path)
          acc << Detection.new("jwt_expired_accepted", Category::HEADERS, ctx.host, ctx.url,
            "Expired JWT accepted", Store::Severity::Medium,
            "#{evidence_text(location)}: expired #{age(ctx.answered_at.to_unix - exp)} before", ctx.fid)
        end

        # A page or data, given. Asked before the time is, so that a script is not read again each time it
        # comes (`Repeats`).
        private def answers?(ctx : Context) : Bool
          return false unless (resp = ctx.response) && (200..299).includes?(resp.status)
          ctx.html? || Gori::MediaType.json_document?(ctx.content_type)
        end

        # The body of an answer that says yes, came from the server and brings no new token.
        private def answer(ctx : Context, token : String) : String?
          return unless (resp = ctx.response) && !CacheStatus.classify(resp.headers).hit?
          text = ctx.body_text || return
          # A page that asks for the password again may greet by name.
          return if ctx.html? && SignIn.password_field.matches?(text)
          text unless JwtExpiredAccepted.refused.matches?(text[0, 2048]) || renewed?(resp, text, token)
        end

        # The expired token of the request; nil when it has none, or has another that may still be good.
        private def expired(ctx : Context) : {String, String, Hash(String, JSON::Any), Int64}?
          now = ctx.answered_at.to_unix
          found = nil.as({String, String, Hash(String, JSON::Any), Int64}?)
          left = MAX_TOKENS
          JwtWeaknesses.each_request_token(ctx.req.headers) do |location, token|
            return if (left -= 1) < 0
            next unless claims = JwtExpiredAccepted.claims(token)
            exp = seconds(claims["exp"]?)
            return unless exp && exp + LEEWAY < now
            found ||= {location, token, claims, exp}
          end
          found
        end

        def self.claims(token : String) : Hash(String, JSON::Any)?
          SecretInUrl.claims(token).try { |text| Gori::RawJson.claims(text) }
        end

        private def seconds(exp : JSON::Any?) : Int64?
          return unless exp
          value = exp.as_i64? || exp.as_f?.try { |f| f.abs < MAX_SECONDS ? f.to_i64 : nil } || return
          value if 0 < value < MAX_SECONDS
        end

        private def other_credential?(ctx : Context, token : String) : Bool
          return true if ctx.req.headers.any? { |header| header_credential?(header.name, header.value, token) }
          return true if ctx.query_pairs.any? { |(name, value)| !value.empty? && !value.includes?(token) && SecretInUrl.credential_name?(name) }
          return true if other_jwt?(ctx.req.target, token)
          return false unless body = ctx.request_body_text
          CleartextCredentials.password_gate.matches?(body) || other_jwt?(body, token)
        end

        private def header_credential?(name : String, value : String, token : String) : Bool
          if name.compare("Cookie", case_insensitive: true) == 0
            value.split(';').any? do |pair|
              !pair.includes?(token) && CacheableApi.session_cookie?(pair) && !JwtExpiredAccepted.anti_forgery.matches?(Utf8.subject(pair.partition('=')[0]))
            end
          else
            !value.includes?(token) && Context.credential_header.matches?(Utf8.subject(name)) &&
              !Context.no_credential.matches?(Utf8.subject(value))
          end
        end

        # A JWT that is not the one in question. `XSRF-TOKEN=eyJpdiI6…` is Laravel's encryption and none.
        private def other_jwt?(text : String, token : String) : Bool
          return false unless text.includes?("eyJ")
          left = MAX_TOKENS
          Utf8.subject(text).scan(Gori::Jwt::SCAN_RE) do |m|
            next if m[0].starts_with?(token) || SecretInUrl.claims(m[0]).nil?
            # Past a few there is one that counts.
            return true if (left -= 1) < 0 || JwtExpiredAccepted.claims(m[0])
          end
          false
        end

        # The answer brings a new token.
        private def renewed?(resp : Proxy::Codec::RawResponse, text : String, token : String) : Bool
          resp.headers.any? { |header| other_jwt?(header.value, token) } || other_jwt?(text, token)
        end

        # What the claims say the caller is, in the token itself or in the `user` in it.
        private def subjects(claims : Hash(String, JSON::Any)) : Array(String)
          found = [] of String
          ([claims] + objects(claims, OWN) + objects(claims, AROUND)).each do |object|
            object.each do |name, value|
              next unless SUBJECTS.includes?(name.rpartition('/')[2].downcase.delete("_"))
              text = (value.as_s? || value.as_i64?.try(&.to_s) || next).strip
              found << text unless text.empty? || text.bytesize > 256
            end
          end
          found.uniq!.first(MAX_CLAIMS)
        end

        # Does the answer name the caller, when the request does not outside the token?
        private def answered_for?(ctx : Context, text : String, token : String, subjects : Array(String), path : String) : Bool
          telling, short = subjects.partition { |value| JwtExpiredAccepted.telling.matches?(value) }
          named = telling.select { |value| whole?(text, value) }
          named.concat(short & own_names(text, path)) unless short.empty?
          return false if named.empty?
          # Whoever asks for a user by id gets the name as well.
          asked = "#{ctx.req.target}\n#{ctx.request_body_text}"
          said = request_text(ctx, token, asked)
          named.none? do |value|
            next whole?(said, value) if JwtExpiredAccepted.telling.matches?(value)
            whole?(asked.scrub.gsub(token, ""), value) || header_names?(ctx, value)
          end
        end

        # `X-User-Id: 7` or `uid=7` in a cookie. A `7` in any other header is a version or a weight.
        private def header_names?(ctx : Context, value : String) : Bool
          ctx.req.headers.any? do |header|
            JwtExpiredAccepted.naming.matches?(Utf8.subject(header.name)) &&
              header.value.split(';').any? { |pair| (pair.partition('=')[2].presence || pair).strip == value }
          end
        end

        # `value` in `text`, and not as a part of a longer word.
        private def whole?(text : String, value : String) : Bool
          return false unless text.includes?(value)
          text.matches?(/(?<![A-Za-z0-9])#{Regex.escape(value)}(?![A-Za-z0-9])/)
        end

        # The ids and names of the caller's own record.
        private def own_names(text : String, path : String) : Array(String)
          return [] of String unless root = Gori::RawJson.claims(text)
          own = JwtExpiredAccepted.own_path.matches?(path)
          outer = [root] + objects(root, AROUND)
          # The `user` of an article is who wrote it.
          records = outer.reject { |object| !own && ITEM.any? { |name| object.has_key?(name) } }.flat_map { |object| objects(object, OWN) }
          records.concat(outer) if own
          records.flat_map { |record| NAMES.compact_map { |name| record[name]?.try { |value| value.as_s? || value.as_i64?.try(&.to_s) } } }
        end

        private def objects(object : Hash(String, JSON::Any), names : Array(String)) : Array(Hash(String, JSON::Any))
          names.compact_map { |name| object[name]?.try(&.as_h?) }
        end

        # What the request says besides the token.
        private def request_text(ctx : Context, token : String, asked : String) : String
          said = String.build do |io|
            io << asked
            ctx.req.headers.each { |header| io << '\n' << header.value }
          end.scrub.gsub(token, "")
          said.includes?('%') ? "#{said}\n#{URI.decode(said).scrub}" : said
        end

        private def age(seconds : Int64) : String
          case seconds
          when .>=(172_800) then "#{seconds // 86_400} days"
          when .>=(7_200)   then "#{seconds // 3_600} hours"
          else                   "#{seconds // 60} minutes"
          end
        end
      end
    end
  end
end
