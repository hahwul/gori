require "base64"
require "digest/md5"
require "digest/sha1"
require "digest/sha256"
require "json"
require "./rule"
require "./account_step"
require "./auth_secret_in_response"
require "../secret_params"

module Gori
  module Probe
    module Passive
      # A token of an account link (a password reset, an invitation, an e-mail confirmation) that is not
      # random (category "infoleak"). Two kinds can be told from one flow:
      #   * a UUID of version 1, which is the time it was made and the address of the machine. Ask for a
      #     reset of an account of one's own before and after the victim's, and the victim's token is one
      #     of the few between the two;
      #   * the MD5, SHA-1, SHA-256 or Base64 of an address, a user name or an id that is in the same
      #     request (`?email=a@b.c&token=<md5 of it>`): anybody can compute it.
      #
      # The place has to say that the value is such a token (`AccountStep`): a name that says so itself
      # (`resetToken`), the name of any token under a path that does (`/reset-password?token=`), or the end
      # of such a path (`/invite/<uuid>`). MySQL's `UUID()` is of version 1, so half the ids of some
      # applications are: one behind `/order/confirm/` or ahead of another segment is a record's.
      #
      # A signature beside the value covers it (Laravel's `/email/verify/7/<sha1>?signature=`), and beside
      # a digest another token is the secret.
      #
      # Evidence names the place and never the token.
      class PredictableToken < Rule
        def info : RuleInfo
          RuleInfo.new("predictable_token", "Predictable account token",
            "Flags a password reset, invitation or confirmation token that is a time-based UUID, or a digest or Base64 of an address or id in the same request.",
            Category::INFOLEAK)
        end

        # The middle comes first, which is what the matcher can skip to; the ends are read around it.
        class_getter time_uuid : Regex { Utf8.tolerant(/(?<=[0-9a-fA-F]{8}-)[0-9a-fA-F]{4}-1[0-9a-fA-F]{3}-[89abAB][0-9a-fA-F]{3}-[0-9a-fA-F]{12}(?![0-9a-zA-Z\-])/) }

        # The one before a value: of a query or form pair, of a JSON member.
        class_getter pair_before : Regex { /(?:\A|[?&;])([\w\-.\[\]%]{1,64})=\z/ }
        class_getter member_before : Regex { /\\?"([\w\-. ]{1,64})\\?"\s{0,8}:\s{0,8}\\?"\z/ }

        IDENTITY = Set{"email", "mail", "emailaddress", "useremail", "user", "username", "login", "loginid", "account",
                       "id", "uid", "userid", "memberid", "customerid", "accountid", "member"}

        # A signature over the URL that a value is in.
        class_getter signed : Regex { /[?&;](?:x-(?:[\w\-]{1,20}-)?)?(?:sign(?:ature)?|sig|hmac|mac)=[^&\s"'<>]{16}/i }
        # What another field is called that may be the real secret, the short codes among them.
        SECRETS = Set{"signature", "sign", "sig", "hmac", "mac", "hash", "digest", "token", "key", "secret"}
        CODES   = Set{"otp", "code", "pin", "passcode"}

        # Not the code of a country.
        ONE_TIME = CODES + Set{"verification", "verify", "confirmation", "auth", "sms", "email", "mail", "one", "time", "two", "factor", "mfa", "totp", "login", "security"}
        # What makes a token none of the user's.
        NO_SECRET = Set{"captcha", "recaptcha", "api", "client", "site", "public"}

        LOOK_AROUND = 300
        MAX_UUIDS   =  64

        alias Step = {AccountStep::Kind, String}

        # The step that the request is, read once and only when a value asks for it.
        private class Request
          getter ctx : Context
          getter acc : Array(Detection)
          getter target : String
          getter(step : Step) { AccountStep.of_path(@target.partition('?')[0]) }

          def initialize(@ctx, @acc)
            @target = Utf8.subject(ctx.req.target)
          end
        end

        def check(ctx : Context, acc : Array(Detection)) : Nil
          request = Request.new(ctx, acc)
          uuids(request, request.target)
          ctx.request_body_text.try { |body| uuids(request, body) }
          derived(request)
          return unless resp = ctx.response
          resp.headers.get?("Location").try { |location| uuids(request, Utf8.subject(location)) }
          return unless ctx.html? || Gori::MediaType.json_document?(ctx.content_type)
          ctx.body_text.try { |text| uuids(request, text, page: ctx.html?) }
        end

        # The fields of a `page` are its scripts' and widgets': only a name or a link that says the step
        # itself counts there.
        private def uuids(request : Request, text : String, page : Bool = false) : Nil
          left = MAX_UUIDS
          text.scan(PredictableToken.time_uuid) do |m|
            return if (left -= 1) < 0
            from = m.byte_begin(0) - 9
            next unless PredictableToken.recent?(text.byte_slice(from, 36), request.ctx.answered_at)
            start = {from - LOOK_AROUND, 0}.max
            before = Utf8.subject(text.byte_slice(start, from - start)).gsub("\\/", "/")
            behind = Utf8.subject(text.byte_slice(from + 36, LOOK_AROUND)).gsub("\\/", "/")
            next unless place = PredictableToken.place(before, behind) { page ? AccountStep::Kind::None : request.step[0] }
            add(request, Store::Severity::Medium, "#{evidence_text(place)}: UUID v1 (time-based)")
          end
        end

        # A UUID v1 without its dashes, as `uuid.uuid1().hex` writes it.
        class_getter bare_uuid : Regex { /\A([0-9a-f]{8})([0-9a-f]{4})(1[0-9a-f]{3})([89ab][0-9a-f]{3})([0-9a-f]{12})\z/i }
        YEAR = 31_536_000

        # One MD5 in thirteen thousand has the two fixed digits and a time since 2005, so the time has to be
        # one of the last twelve months.
        def self.bare_uuid?(value : String, now : Time) : Bool
          return false unless m = bare_uuid.match(value)
          recent?("#{m[1]}-#{m[2]}-#{m[3]}-#{m[4]}-#{m[5]}", now, now.to_unix - YEAR)
        end

        # Whether the 60 bits of its time are a time this token can have been made at. A random value has
        # one of those once in two hundred.
        def self.recent?(uuid : String, now : Time, since : Int64 = 1_104_537_600_i64) : Bool
          ticks = (uuid[15, 3].to_i64(16) << 48) | (uuid[9, 4].to_i64(16) << 32) | uuid[0, 8].to_i64(16)
          seconds = (ticks - 0x01B21DD213814000_i64) // 10_000_000
          since <= seconds <= now.to_unix + 172_800
        rescue ArgumentError
          false
        end

        # The scheme and host of a link.
        class_getter site : Regex { /\A[a-z][a-z0-9+.\-]{0,20}:\/\/[^\/?#]*/i }

        # What the text around a value calls it, when that is a token of an account link. The block gives the
        # step of the request, for a field of its body or of its answer.
        def self.place(before : String, behind : String, & : -> AccountStep::Kind) : String?
          if m = member_before.match(before)
            return names?(m[1]) { yield } ? m[1] : nil
          end
          run = before[/[^\s"'`<>(),\\]*\z/]
          rest = behind[/\A[^\s"'`<>(),\\]*/]
          return nil if signed.matches?(run) || signed.matches?(rest)
          host = run[site]?
          run = run.lchop(host) if host
          m = pair_before.match(run) || return last_segment(run, rest)
          name = URI.decode(m[1]).scrub
          path, query, _ = run.partition('?')
          own = host || !(path.empty? || query.empty?)
          names?(name) { own ? AccountStep.of_path(path)[0] : yield } ? name : nil
        end

        # Whether `name` is that of such a token, by itself or for the step that the block gives.
        private def self.names?(name : String, & : -> AccountStep::Kind) : Bool
          !AccountStep.of_name(name).none? || AccountStep.token_name?(name, yield)
        end

        # The path in front of a value that ends it, when the step it names is one of an account.
        def self.last_segment(run : String, rest : String) : String?
          return nil if !run.ends_with?('/') || run.includes?('?') || rest.matches?(/\A\/[^?#]/)
          kind, label = AccountStep.of_path(run)
          kind < AccountStep::Kind::Strong || record?(run, label) ? nil : label
        end

        # An invitation or a user that an API or an admin page names: `/api/users/reset-password/<id>`.
        private def self.record?(run : String, label : String) : Bool
          return true if run.includes?("/admin")
          run.includes?("/api/") && (label.in?("/invite/", "/invitation/") || run.matches?(/\/(?:users|members|accounts|customers|employees|staff)\//i))
        end

        # The tokens of the request that are one of its other values, digested or encoded.
        private def derived(request : Request) : Nil
          fields = fields_of(request.ctx)
          return if fields.size > 64
          tokens = tokens_of(request, fields)
          tokens.each do |(name, token, _)|
            next unless PredictableToken.bare_uuid?(token, request.ctx.answered_at)
            add(request, Store::Severity::Medium, "#{evidence_text(name)}: UUID v1 (time-based)")
          end
          return if tokens.empty?
          names = fields.select { |(name, value)| IDENTITY.includes?(AuthSecretInResponse.bare(AccountStep.base(name))) && value.bytesize.in?(1..256) }
          return if names.empty?
          tokens.each do |(name, token, kind)|
            next if fields.any? { |(other, value)| other != name && value != token && secret?(other, value) }
            found = source_of(token, names) || next
            add(request, kind.takeover? ? Store::Severity::High : Store::Severity::Medium,
              "#{evidence_text(name)}: #{found[0]} of \"#{evidence_text(found[1])}\"")
          end
        end

        private def source_of(token : String, names : Array({String, String})) : {String, String}?
          names.each do |(source, value)|
            PredictableToken.made_of(token, value).try { |how| return {how, source} }
          end
        end

        # The fields of the request that are a token, with the step each is for, and the last segment of a
        # path that ends in one.
        private def tokens_of(request : Request, fields : Array({String, String})) : Array({String, String, AccountStep::Kind})
          found = [] of {String, String, AccountStep::Kind}
          fields.each do |(name, value)|
            next unless value.bytesize.in?(4..512) && AccountStep.token_end.matches?(name)
            own = AccountStep.of_name(name)
            here = {request.step[0], own}.max
            found << {name, value, here} if !own.none? || AccountStep.token_name?(name, here)
          end
          path, _, last = request.target.partition('?')[0].rpartition('/')
          if last.bytesize.in?(16..512) && (label = PredictableToken.last_segment("#{path.byte_slice({path.bytesize - LOOK_AROUND, 0}.max).scrub}/", ""))
            found << {label, last, request.step[0]}
          end
          found
        end

        # Whether another field may be what the server checks.
        private def secret?(name : String, value : String) : Bool
          return false if value.bytesize < 4 || SecretParams.anti_csrf?(name)
          words = AccountStep.words(AccountStep.base(name))
          return false if words.any? { |word| NO_SECRET.includes?(word) }
          last = words.last? || return false
          (CODES.includes?(last) && words.all? { |word| ONE_TIME.includes?(word) }) || (SECRETS.includes?(last) && value.bytesize >= 16)
        end

        # How `token` was made of `value`, nil when it was not.
        def self.made_of(token : String, value : String) : String?
          if token.each_char.all?(&.hex?) && (digest = DIGESTS[token.bytesize]?)
            hex = token.downcase
            return digest[0] if {value, value.downcase}.any? { |text| digest[1].call(text) == hex }
          end
          return nil if token.bytesize < value.bytesize
          plain = Base64.decode_string(token)
          rest = plain.lchop?(value) || return nil
          "Base64" if rest.empty? || (value.size > 3 && rest.matches?(/\A[:|,;_\-]\d{1,13}\z/))
        rescue Base64::Error | ArgumentError
          nil
        end

        DIGESTS = {
          32 => {"MD5", ->(text : String) { Digest::MD5.hexdigest(text) }},
          40 => {"SHA-1", ->(text : String) { Digest::SHA1.hexdigest(text) }},
          64 => {"SHA-256", ->(text : String) { Digest::SHA256.hexdigest(text) }},
        }

        # The query pairs and the fields of the body, decoded.
        private def fields_of(ctx : Context) : Array({String, String})
          fields = ctx.query_pairs.map { |(name, value)| {decoded(name), decoded(value)} }
          body = ctx.request_body_text
          return fields if body.nil? || body.empty? || body.bytesize > 16_384
          type = ctx.req.headers.get?("Content-Type")
          if Gori::MediaType.json_document?(type)
            JSON.parse(body).as_h?.try { |root| members(root, fields) }
          elsif Gori::MediaType.essence(type) == "application/x-www-form-urlencoded"
            body.split('&') do |pair|
              name, _, value = pair.partition('=')
              fields << {decoded(name), decoded(value)}
            end
          end
          fields
        rescue JSON::ParseException
          fields || [] of {String, String}
        end

        # The strings and numbers of an object, and of the objects in it.
        private def members(object : Hash(String, JSON::Any), fields : Array({String, String}), nested : Bool = false) : Nil
          object.each do |name, value|
            if value.as_s? || value.as_i64?
              fields << {name, value.to_s}
            elsif !nested && (inner = value.as_h?)
              members(inner, fields, true)
            end
          end
        end

        private def decoded(text : String) : String
          text.includes?('%') || text.includes?('+') ? URI.decode_www_form(text).scrub : text
        rescue ArgumentError
          text
        end

        private def add(request : Request, severity : Store::Severity, evidence : String) : Nil
          ctx, acc = request.ctx, request.acc
          return if acc.any? { |d| d.code == "predictable_token" && d.evidence == evidence }
          acc << Detection.new("predictable_token", Category::INFOLEAK, ctx.host, ctx.url,
            "Account token can be predicted", severity, evidence, ctx.fid)
        end
      end
    end
  end
end
