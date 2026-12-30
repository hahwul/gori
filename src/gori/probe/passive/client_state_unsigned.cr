require "base64"
require "json"
require "uri"
require "./rule"
require "./cacheable_api"

module Gori
  module Probe
    module Passive
      # A cookie that tells the server who the user is, or what they may do, in plain JSON (category
      # "cookies"): `user=%7B%22id%22%3A7%2C%22role%22%3A%22member%22%7D`, or the same in Base64. Nothing
      # in it lets the server notice an edit, so whoever holds it can write `admin` there. Whether the
      # server believes it is for one resend to tell.
      #
      # Medium when it names a role or a right, Low when it only names a user.
      #
      # Nothing is said of a cookie with a signature: a part behind the JSON (Flask, Rails, Express's
      # `s:`), a companion cookie (`session.sig`), a member of its own (`mac`, `iv`), or a token beside the
      # user (Low then, since the server probably goes by that). Nor of the state analytics, consent and
      # chat scripts keep, which is full of user ids of their own.
      #
      # Evidence names the cookie and the members, never a value.
      class ClientStateUnsigned < Rule
        def info : RuleInfo
          RuleInfo.new("client_state_unsigned", "Unsigned user state in a cookie",
            "Flags a cookie that holds a role, permission or user id as plain or Base64 JSON with no signature, which the client can edit.",
            Category::COOKIES)
        end

        # Compared in lower case without `_` and `-`. A role or a right by its name.
        NAMED = Set{"role", "roles", "userrole", "userroles", "permission", "permissions", "privilege", "privileges",
                    "usertype", "accounttype", "authorities"}
        FLAGS = Set{"isadmin", "admin", "isstaff", "isroot", "issuperuser", "superuser", "issuperadmin", "superadmin",
                    "ismoderator", "ispremium", "ispro", "isvip", "isowner", "ismanager"}
        LEVELS = Set{"accesslevel", "authlevel", "userlevel"}
        USER   = Set{"userid", "uid", "username", "loginid", "loginname", "accountid", "customerid", "memberid", "memberno", "userno", "useremail", "email", "login"}
        # What the server checks an edit by.
        SEALS  = Set{"mac", "hmac", "sig", "signature", "sign", "iv", "checksum", "ciphertext"}
        TOKENS = Set{"token", "accesstoken", "refreshtoken", "idtoken", "jwt", "authtoken", "sessiontoken", "apitoken", "session", "sessionid"}
        # What a tracker or a consent script writes beside its own ids.
        TRACKS = Set{"distinctid", "deviceid", "anonymousid", "visitorid", "lasteventtime", "pageviews", "utmsource", "sessionstart", "optout", "consents", "consent"}

        # Beside a number for a role these say whose it is.
        PERSON = Set{"uid", "name", "nickname", "phone", "uuid"}
        NAMES  = Set{"name", "username", "nickname", "firstname", "fullname", "displayname", "email", "useremail", "phone", "loginid", "loginname", "login"}

        # A browser's permission to notify, the order of a column, whether a visitor has been here before.
        NO_RIGHT = Set{"new", "returning", "visitor", "default", "granted", "denied", "prompt", "asc", "desc", "true", "false", "all", "any", "none", "null", "undefined",
                       "guest", "anonymous", "anon"}
        NOBODY = Set{"null", "undefined", "guest", "anonymous", "0"}
        YES_NO = Set{"true", "false", "0", "1", "yes", "no", "y", "n"}

        # Whose members are the user's, however deep the page's store holds them: `{"state":{"user":{…}}}`.
        ACCOUNT   = Set{"user", "currentuser", "userinfo", "account", "profile", "member"}
        MAX_DEPTH = 4
        # A role that is an object says its name in one of these.
        ROLE_NAMES = {"name", "code", "slug", "type", "key"}
        # What roles are called. Any other word, beside nobody's name or id, may be what a visitor said of
        # their work: `{"role":"Marketing","companySize":"11-50"}`.
        class_getter role_word : Regex { /admin|root|super|owner|staff|manag|moderat|editor|author|viewer|reader|writer|member|user|customer|client|sell|vendor|merchant|operat|agent|employee|student|teacher|parent|doctor|patient|subscri|premium|basic|free|vip|partner|supplier|role|contribut|maintain|tenant|driver|buyer|trial|paid|internal|support|\A[A-Z]+_[A-Z_]+\z|\A\d+\z|\A\w+[.:][\w.:*]+\z|관리|회원|직원|管理|会員|会员/i }
        # A long id with digits in it, a UUID among them, which visitors get as well.
        class_getter opaque : Regex { /\A(?=[^\d]{0,64}\d)[A-Za-z0-9_\-]{16,}\z/ }

        # Cookies of scripts that keep a state of their own. A name of consent has permissions too.
        class_getter others : Regex { /consent|didomi|gdpr|ccpa|privacy|cookie_?(?:policy|settings|prefs?|preferences)|amplitude|mixpanel|posthog|segment|hotjar|intercom|hubspot|zendesk|drift|crisp|optimizely|vwo|braze|klaviyo|clevertap|moengage|pendo|heap|_hp2_|fullstory|datadog|borlabs|\Aajs_|(?:\A|[_\-.])(?:ga|gtm|analytics|tracking|utm|visitor|anon\w*|guest|experiments?|abtest|ab|csrf|xsrf|flash|newsletter|freshchat|filters?|columns?|cols?|grid|table|sort(?:ing)?)(?:\z|[_\-.])/i }
        # Names of a page's own state, and of a user's now and then: `subscription`, `chat_user`.
        class_getter vague : Regex { /(?:\A|[_\-.])(?:tour|sidebar|layout|push|notif\w*|subscri\w*|chat|device)(?:\z|[_\-.])/i }

        MAX_COOKIES =   24
        MAX_VALUE   = 4096
        MAX_NAMES   =    4

        # How the value of such a cookie opens: `{`, `j:{`, either percent-encoded, `{"`, `{ "` or `{\n` in
        # Base64, and a percent-encoded `{` in Base64.
        OPENINGS = {"{", "%7B", "%7b", "j:{", "j%3A%7B", "j%3a%7b", "eyJ", "eyAi", "ewog", "ewoJ", "ewoi", "JTdC", "%22%7B"}.map(&.to_slice)

        def check(ctx : Context, acc : Array(Detection)) : Nil
          found = [] of {String, String}
          each_line(ctx) { |line| each_crumb(line) { |name, value| found << {text(name), text(value)} if ClientStateUnsigned.state?(value) } }
          return if found.empty?
          found.uniq!
          found.reject! { |(name, _)| someone_elses?(name) }
          return if found.empty?
          names = Set(String).new
          each_line(ctx) { |line| each_crumb(line) { |name, _| names << text(name) if name.size <= 128 } }
          said = Set(String).new
          found.first(MAX_COOKIES).each { |(name, value)| judge(ctx, acc, name, value, said) unless sealed_by?(name, names) }
        end

        # The cookies of the request, and of each `Set-Cookie`. Over bytes, for the reason
        # `CacheableApi.app_cookie?` gives.
        private def each_line(ctx : Context, & : Bytes ->) : Nil
          ctx.req.headers.each do |header|
            yield header.value.to_slice if header.name.compare("Cookie", case_insensitive: true) == 0
          end
          ctx.response.try &.headers.each do |header|
            next unless header.name.compare("Set-Cookie", case_insensitive: true) == 0
            line = header.value.to_slice
            yield line[0, line.index(';'.ord.to_u8) || line.size]
          end
        end

        private def each_crumb(line : Bytes, & : Bytes, Bytes ->) : Nil
          i = 0
          while i < line.size
            stop = line.index(';'.ord.to_u8, i) || line.size
            crumb = line[i, stop - i]
            if eq = crumb.index('='.ord.to_u8)
              yield AsciiBytes.trim(crumb[0, eq]), AsciiBytes.trim(crumb[eq + 1..])
            end
            i = stop + 1
          end
        end

        # Does the value open like JSON? Python and Tomcat put quotes around one.
        def self.state?(value : Bytes) : Bool
          return false if value.size < 12 || value.size > MAX_VALUE
          value += 1 if value[0] == '"'.ord
          OPENINGS.any? { |opening| value.size >= opening.size && value[0, opening.size] == opening }
        end

        private def text(bytes : Bytes) : String
          String.new(bytes).scrub
        end

        private def judge(ctx : Context, acc : Array(Detection), name : String, value : String, said : Set(String)) : Nil
          return unless members = unsealed(value)
          named = named?(ctx, members)
          ids = members.select { |key, member| id?(bare(key), member) && (named || !visitor?(member)) }.keys
          rights = rights(members, !ids.empty?)
          return if (ids.empty? || rights.empty?) && ClientStateUnsigned.vague.matches?(name)
          token = any?(members, TOKENS) { |member| filled?(member) }
          weak = token || (!named && ids.empty? && hearsay?(members, rights))
          ids.clear if token || any?(members, TRACKS) { true }
          report(ctx, acc, name, rights, ids, weak, said)
        end

        private def unsealed(value : String) : Hash(String, JSON::Any)?
          members(value).try { |members| members unless any?(members, SEALS) { |member| filled?(member) } }
        end

        # Does a session or a name say that somebody signed in?
        private def named?(ctx : Context, members : Hash(String, JSON::Any)) : Bool
          any?(members, NAMES) { |member| !member.as_s?.presence.nil? } || ctx.session_sent? || session_set?(ctx)
        end

        private def session_set?(ctx : Context) : Bool
          ctx.response.try(&.headers.get_all("Set-Cookie").any? { |line| CacheableApi.session_cookie?(line.partition(';')[0]) }) || false
        end

        # An id that nobody could guess says somebody signed in only beside a name or a session.
        private def visitor?(member : JSON::Any) : Bool
          member.as_s?.try { |id| ClientStateUnsigned.opaque.matches?(id) } || false
        end

        # Roles that nobody knows, and no number of a user beside them.
        private def hearsay?(members : Hash(String, JSON::Any), rights : Array(String)) : Bool
          return false if members["id"]?.try(&.raw).is_a?(Int64)
          rights.all? do |key|
            NAMED.includes?(bare(key)) && (members[key].as_s? || role_name(members[key])).try { |word| !ClientStateUnsigned.role_word.matches?(word) }
          end
        end

        private def report(ctx : Context, acc : Array(Detection), name : String, rights : Array(String), ids : Array(String),
                           weak : Bool, said : Set(String)) : Nil
          return if (keys = rights + ids).empty?
          held = "#{evidence_text(name)} (#{keys.first(MAX_NAMES).map { |key| evidence_text(key) }.join("/")})"
          return unless said.add?(held)
          right = !rights.empty?
          acc << Detection.new("client_state_unsigned", Category::COOKIES, ctx.host, ctx.url,
            right ? "Cookie holds an unsigned role or permission" : "Cookie holds an unsigned user id",
            right && !weak ? Store::Severity::Medium : Store::Severity::Low, held, ctx.fid)
        end

        # The members that are a role or a right, a number among them only when another says whose it is.
        private def rights(members : Hash(String, JSON::Any), known : Bool) : Array(String)
          known ||= members.has_key?("id") || any?(members, PERSON) { |member| !member.as_s?.presence.nil? }
          members.select { |key, member| right?(bare(key), member, known) }.keys
        end

        private def any?(members : Hash(String, JSON::Any), names : Set(String), & : JSON::Any -> Bool) : Bool
          members.any? { |key, member| names.includes?(bare(key)) && yield member }
        end

        # A signature or a token, not an empty slot for one nor an object of that name.
        private def filled?(member : JSON::Any) : Bool
          member.as_s?.try { |text| text.bytesize >= 8 } || false
        end

        # The members of the object and of the objects in it: `{"user":{"id":7,"role":"member"}}`.
        private def members(value : String) : Hash(String, JSON::Any)?
          return unless object = object(value)
          members = object.dup
          object.each_value { |member| member.as_h?.try(&.each { |inner, deeper| members[inner] ||= deeper }) }
          accounts(object, members, 1)
          members
        end

        private def accounts(object : Hash(String, JSON::Any), members : Hash(String, JSON::Any), depth : Int32) : Nil
          object.each do |name, member|
            next unless inner = member.as_h?
            inner.each { |key, value| members[key] ||= value } if ACCOUNT.includes?(bare(name))
            accounts(inner, members, depth + 1) if depth < MAX_DEPTH
          end
        end

        private def someone_elses?(name : String) : Bool
          CacheableApi.tracking?(name.to_slice) || ClientStateUnsigned.others.matches?(name)
        end

        SIGNED_BY = {"sig", "sign", "signature", "hash", "mac", "hmac"}.flat_map { |word| {".#{word}", "_#{word}", "-#{word}"}.to_a }

        # `session.sig` beside `session`, as Express's cookie-session signs one.
        private def sealed_by?(name : String, names : Set(String)) : Bool
          SIGNED_BY.any? { |ending| names.includes?("#{name}#{ending}") }
        end

        private def bare(key : String) : String
          key.downcase.delete("_\\-")
        end

        # `known`: something beside it says who has the right, which a number alone does not.
        private def right?(key : String, member : JSON::Any, known : Bool) : Bool
          raw = member.raw
          if FLAGS.includes?(key)
            raw.is_a?(Bool) || raw == 0 || raw == 1 || (raw.is_a?(String) && YES_NO.includes?(raw.downcase))
          elsif LEVELS.includes?(key)
            raw.is_a?(Int64) || (raw.is_a?(String) && 0 < raw.bytesize <= 256)
          else
            NAMED.includes?(key) && named_right?(member, known, key)
          end
        end

        # `"role":{"id":2,"name":"member"}`
        private def role_object?(member : JSON::Any) : Bool
          role_name(member).try { |text| !NO_RIGHT.includes?(text.downcase) } || false
        end

        private def role_name(member : JSON::Any) : String?
          return unless role = member.as_h?
          ROLE_NAMES.each { |name| role[name]?.try(&.as_s?).presence.try { |text| return text } }
        end

        # A name, or a list of them. Consent keeps an object under `permissions`.
        private def named_right?(member : JSON::Any, known : Bool, key : String) : Bool
          case raw = member.raw
          when Int64  then known && raw >= 0
          when String then 0 < raw.bytesize <= 256 && !NO_RIGHT.includes?(raw.downcase)
          when Array  then !raw.empty? && raw.all? { |item| item.as_s? || item.as_i64? || item.as_h? }
          when Hash   then known && key.in?("role", "userrole") && role_object?(member)
          else             false
          end
        end

        private def id?(key : String, member : JSON::Any) : Bool
          return false unless USER.includes?(key)
          case raw = member.raw
          when Int64 then raw > 0 && !key.ends_with?("email")
          when String
            return false if raw.empty? || raw.bytesize > 256 || NOBODY.includes?(raw.downcase)
            # A `uid` that is neither a number nor an address is as often a device's.
            raw.includes?('@') || !(key.ends_with?("email") || (key == "uid" && raw.to_i64?.nil?))
          else false
          end
        end

        # The JSON object that is the whole of `value`, nil when there is anything else in it.
        private def object(value : String) : Hash(String, JSON::Any)?
          return parsed(value) unless value.includes?('%')
          parsed(URI.decode(value).scrub) || (value.includes?('+') ? parsed(URI.decode_www_form(value).scrub) : nil)
        end

        private def parsed(text : String) : Hash(String, JSON::Any)?
          text = unquoted(text[1...-1]) if text.starts_with?('"') && text.ends_with?('"') && text.size > 2
          text = text.lchop("j:")
          text = unquoted(text) if text.starts_with?("{\\\"")
          text = unpacked(text) || return unless text.starts_with?('{')
          Gori::RawJson.claims(text)
        end

        # Python writes a comma in a cookie as `\054`, and both it and Tomcat a quote as `\"`.
        private def unquoted(text : String) : String
          text.gsub(/\\([0-3][0-7]{2}|.)/) { |_, m| m[1].size == 3 ? m[1].to_i(8).chr : m[1] }
        end

        private def unpacked(text : String) : String?
          return unless text.each_byte.all? { |b| b.unsafe_chr.ascii_alphanumeric? || b.unsafe_chr.in?('+', '/', '-', '_', '=') }
          inner = Utf8.text(Base64.decode(text))
          inner = URI.decode(inner).scrub if inner.starts_with?("%7B") || inner.starts_with?("%7b")
          inner if inner.starts_with?('{')
        rescue Base64::Error
          nil
        end
      end
    end
  end
end
