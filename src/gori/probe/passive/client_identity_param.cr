require "./rule"
require "./cacheable_api"
require "./sent"

module Gori
  module Probe
    module Passive
      # An application that says who its user is, or what they may do, in a header or a plain cookie:
      # `X-User-Id: 48213`, `X-User-Role: customer`, `role=user`. Written by the page's own script, it is as
      # good as any other value there; a server behind a gateway that trusts it takes the next one too. Low:
      # change it and compare. `client_state_unsigned` covers roles in a cookie that holds JSON.
      #
      # An id nobody could guess (a UUID) counts only beside a login, since a visitor nobody signed in gets
      # one as well. Ids of a client, an account or a tenant are left out: too many public sites send them.
      class ClientIdentityParam < Rule
        def info : RuleInfo
          RuleInfo.new("client_identity_param", "User identity or role in a request header or cookie",
            "Flags a header such as X-User-Id or X-User-Role, or a cookie such as role=user, that names the user or a role.",
            Category::HEADERS)
        end

        # What stands before the name: `X-Hasura-Role`, `X-Current-User-Id`.
        LEAD = "(?:x[-_])?(?:(?:auth(?:enticated)?|hasura|current|active|impersonated?|remote|forwarded)[-_]?)?"
        class_getter person : Regex { /\A#{LEAD}(?:user[-_]?(?:id|name|e?mail|no)|uid|login[-_]?id|(?:member|customer|employee|staff)[-_]?(?:id|no))\z|\Ax[-_](?:hasura|current|impersonated?|remote|forwarded)[-_]?user\z/i }
        class_getter right : Regex { /\A#{LEAD}(?:(?:user|member|account)[-_]?)?(?:roles?|permissions?|is[-_]?admin|admin|user[-_]?type|access[-_]?level)\z/i }
        class_getter cookie : Regex { /(?:\A|;\s{0,4})((?:user[-_]?)?(?:roles?|permissions?)|user[-_]?type|is[-_]?(?:super[-_]?)?(?:admin|user|staff)|admin|(?:user[-_]?)?access[-_]?level|(?:user|login|member|customer|employee)[-_]?(?:id|no))=([^;]{1,64})/i }
        # A `user_type` is as often a shop's word for whom it has before it, `buyer` or `member`.
        class_getter kind : Regex { /admin|staff|manager|super|operator|moderator|employee|\A\d{1,2}\z/i }
        # `roles=["ROLE_USER"]`, as it is or percent-encoded.
        class_getter list : Regex { /\A\[\s?"([\w\-.:]{1,40})"(?:\s?,\s?"[\w\-.:]{1,40}"){0,8}\s?\]\z/ }
        # The number of a user. A `uid` is a device's as often.
        class_getter id_name : Regex { /(?:id|no)\z/i }
        class_getter user_number : Regex { /\A(?!0+\z)\d{1,12}\z/ }

        class_getter nobody : Regex { /\A(?:-1|null|undefined|none|nil|nan|unknown|unauth(?:enticated|orized)?|not[-_ ]?logged[-_ ]?in|logged[-_ ]?out|\[object object\]|(?:role[-_])?(?:anonymous|anon|guest|visitor|public)(?:[-_].*)?)?\z/i }
        # An id of nobody: a right of 0 is still one.
        class_getter zero : Regex { /\A(?:[0\-]+|false)\z/i }
        # A long id, or the time in milliseconds that a page took for one.
        class_getter opaque : Regex { /\A(?:(?=[^\d]{0,64}\d)[A-Za-z0-9_\-+\/=.:|]{16,}|1[5-9]\d{11})\z/ }

        # Not JSON, which `client_state_unsigned` reads.
        class_getter word : Regex { /\A(?:[\w\-.,|: ]|%2C|%20)+\z/i }

        # What names a role or answers yes or no. Anything else may be a key or a signed token, and only its
        # header or cookie is named.
        class_getter plain : Regex { /\A(?:\d{1,4}|(?=.{1,64}\z)\p{L}{1,24}(?:(?:[_\-.,|:; ]|%2[Cc]|%20){1,2}\p{L}{1,24}){0,8})\z/ }

        MAX_REPORTED = 3

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return if !(app = ctx.app) || app.req.method == "OPTIONS"
          found = headers(app)
          cookies(app, found)
          return if found.empty? || !Sent.taken?(app) || Sent.report?(app)
          acc << Detection.new("client_identity_param", Category::HEADERS, ctx.host, ctx.url,
            "Client names its user or role", Store::Severity::Low, found.uniq!.first(MAX_REPORTED).join(", "), ctx.fid)
        end

        private def headers(app : Context) : Array(String)
          found = [] of String
          app.req.headers.each do |header|
            next unless (3..32).includes?(header.name.bytesize)
            name = Utf8.subject(header.name)
            if ClientIdentityParam.right.matches?(name)
              value = Utf8.subject(header.value).strip
              found << label("#{name} header", value) unless ClientIdentityParam.nobody.matches?(value) || value.bytesize > 256
            elsif ClientIdentityParam.person.matches?(name) && !checked?(app, name)
              # Whose id it is stays out of the finding.
              found << evidence_text("#{name} header") if somebody?(app, Utf8.subject(header.value).strip)
            end
          end
          found
        end

        private def label(place : String, value : String) : String
          evidence_text(ClientIdentityParam.plain.matches?(value) ? "#{place}: #{value}" : place)
        end

        # An id that the server checks with the token beside it: Rocket.Chat's two headers, and the three of
        # devise_token_auth.
        private def checked?(app : Context, name : String) : Bool
          return true if name.compare("x-user-id", case_insensitive: true) == 0 && app.req.headers.get?("X-Auth-Token") && app.req.headers.get?(name).try(&.strip.matches?(/\A[A-Za-z0-9]{17}\z/))
          name.compare("uid", case_insensitive: true) == 0 && {"access-token", "client"}.all? { |other| app.req.headers.get?(other) }
        end

        private def somebody?(app : Context, value : String) : Bool
          return false if ClientIdentityParam.nobody.matches?(value) || ClientIdentityParam.zero.matches?(value) || value.bytesize > 256
          !ClientIdentityParam.opaque.matches?(value) || app.session_sent? || CacheableApi::AUTH_HEADERS.any? { |name| CacheableApi.caller_header?(app, name) }
        end

        private def cookies(app : Context, found : Array(String)) : Nil
          app.req.headers.each do |header|
            next unless header.name.compare("Cookie", case_insensitive: true) == 0
            Utf8.subject(header.value).scan(ClientIdentityParam.cookie) do |m|
              value = plain_value(m[2])
              if ClientIdentityParam.id_name.matches?(m[1])
                found << evidence_text("#{m[1]} cookie") if ClientIdentityParam.user_number.matches?(value)
                next
              end
              next if m[1].matches?(/type\z/i) && !ClientIdentityParam.kind.matches?(value)
              next if m[1].downcase.starts_with?("permission") && value.matches?(/\A(?:granted|denied|default|prompt)\z|necessary|analytics|marketing/i)
              next if ClientIdentityParam.nobody.matches?(value) || ClientIdentityParam.opaque.matches?(value) || !ClientIdentityParam.word.matches?(value)
              found << label("#{m[1]} cookie", value)
            end
          end
        end

        # Without the quotes and brackets of JSON.
        private def plain_value(text : String) : String
          value = text.includes?("%22") ? URI.decode(text).scrub : text
          value = value.strip
          return value.strip('"') unless ClientIdentityParam.list.matches?(value)
          value.strip("[]").delete("\" ")
        end
      end
    end
  end
end
