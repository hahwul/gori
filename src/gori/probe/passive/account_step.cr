module Gori
  module Probe
    module Passive
      # Whether a path or a name is about a step that a mailed link takes on an account: a new password,
      # an invitation, a confirmed address. Read by words, so that `presetKey` is no `reset`, and
      # `resetPassword`, `reset-password`, `resetpassword` and `/password/reset` are one.
      module AccountStep
        enum Kind
          None
          # A word for the step, and nothing that says of what: `/confirm`, `/auth/verify`.
          Weak
          # An invitation, or a confirmed address.
          Strong
          # A new password or a login without one: the account itself.
          Takeover
        end

        RENEW    = Set{"reset", "forgot", "forgotten", "recover", "recovery"}
        SET      = Set{"set", "change", "new", "create", "update"}
        PASSWORD = Set{"password", "passwd", "pwd", "passphrase"}
        CONFIRM  = Set{"verify", "verification", "confirm", "confirmation", "activate", "activation"}
        ADDRESS  = Set{"email", "mail", "account"}
        INVITE   = Set{"invite", "invitation"}
        INVITES  = Set{"invites", "invitations"}
        ACCEPT   = Set{"accept", "join"}
        LOGIN    = Set{"link", "login", "signin", "token"}
        TOKEN    = Set{"token", "code", "key", "hash", "secret"}
        # What may stand beside a step in a path without saying that it is another one, and in the name of
        # a token.
        ABOUT = Set{"auth", "user", "users", "account", "accounts", "member", "members", "team", "login", "one", "time",
                    "link", "my", "api", "app", "www", "web", "public", "id", "passwords", "register", "registration", "signup", "signin",
                    "sign", "up", "in", "php", "html", "aspx", "jsp", "do"}
        BESIDE = Set{"auth", "account", "member", "user", "team", "one", "time", "magic"}

        # All that the path of such a step is made of.
        STEPS = RENEW + SET + PASSWORD + CONFIRM + ADDRESS + INVITE + INVITES + ACCEPT + LOGIN + TOKEN + ABOUT + Set{"magic", "passwordless"}

        KNOWN = STEPS.to_a.sort_by! { |word| -word.size }
        class_getter word : Regex { /[A-Z]+(?![a-z])|[A-Z]?[a-z]+|\d+/ }
        class_getter known : Regex { /#{KNOWN.join('|')}/ }
        class_getter run : Regex { /\A(?:#{KNOWN.join('|')}){2,4}\z/ }

        # How the name of a token ends, to pass over the other fields of a request at once.
        class_getter token_end : Regex { /(?:token|code|key|hash|secret|\A[tkh])\]?\z/i }

        # A name longer than this is none that a person gave.
        MAX_NAME = 64

        # `resetToken`, `reset_token` and `resettoken` as their words, in lower case.
        def self.words(name : String) : Array(String)
          found = [] of String
          return found if name.bytesize > MAX_NAME
          name.scan(word) do |m|
            part = m[0].downcase
            run.matches?(part) ? part.scan(known) { |piece| found << piece[0] } : found << part
          end
          found
        end

        # The step that the end of a path names, with the segments that do: `{Takeover, "/password/reset/"}`.
        # The ids behind them are left out (`/reset-password/42/`).
        def self.of_path(path : String) : {Kind, String}
          segments = tail(path)
          while segments.size > 1 && id?(segments[-1])
            segments.pop
          end
          last = segments[-1]? || return NOWHERE
          words = words(last)
          kind = strong(words)
          return {kind, "/#{last}/"} unless kind.none?
          before = segments[-2]?.try { |segment| words(segment) } || [] of String
          return NOWHERE if words.empty? || !words.all? { |word| STEPS.includes?(word) }
          kind = strong(before + words)
          return {kind, "/#{segments[-2]}/#{last}/"} unless kind.none?
          weak?(before, words) ? {Kind::Weak, "/#{last}/"} : NOWHERE
        end

        NOWHERE = {Kind::None, ""}

        # The step that the name of a token says itself: `resetPasswordToken`, `invitation_code`.
        def self.of_name(name : String) : Kind
          words = words(base(name))
          return Kind::None unless names_token?(words)
          kind = strong(words)
          # `confirmationCode` is a booking's as well, `activation_key` a licence's.
          return kind unless kind.none? && words.last == "token"
          return Kind::Takeover if any?(words, RENEW)
          any?(words, CONFIRM) ? Kind::Strong : Kind::None
        end

        # Whether `name` is that of a token whose use only the step it is given to can tell: `token`, `code`.
        def self.token_name?(name : String, kind : Kind) : Bool
          return false if kind.none?
          name = base(name)
          return kind >= Kind::Strong && name.in?("t", "k", "h", "T", "K", "H") if name.size == 1
          words = words(name)
          return false unless names_token?(words)
          return true if words.last == "token" || any?(words, RENEW) || any?(words, CONFIRM)
          # `email_hash` is a picture's, and the `key` of `/activate` a licence's.
          words.size == 1 && (kind >= Kind::Strong || words[0].in?("code", "hash"))
        end

        private def self.names_token?(words : Array(String)) : Bool
          return false unless (last = words.last?) && TOKEN.includes?(last)
          words.all? { |word| {TOKEN, RENEW, SET, PASSWORD, CONFIRM, ADDRESS, INVITE, LOGIN, BESIDE}.any?(&.includes?(word)) }
        end

        # The innermost name of a nested field: `token` of `user[token]`.
        def self.base(name : String) : String
          return name unless name.ends_with?(']') && (open = name.rindex('['))
          name[open + 1...-1]
        end

        # `/email-campaign/activate` and `/password-policy/update` are about something else, which a word
        # that is none of these says.
        private def self.strong(words : Array(String)) : Kind
          return Kind::None unless words.all? { |word| STEPS.includes?(word) }
          return Kind::Takeover if takeover?(words)
          return Kind::Strong if any?(words, INVITE) || (any?(words, INVITES) && any?(words, ACCEPT))
          any?(words, CONFIRM) && any?(words, ADDRESS) ? Kind::Strong : Kind::None
        end

        private def self.takeover?(words : Array(String)) : Bool
          renews = any?(words, RENEW)
          return true if any?(words, PASSWORD) && (renews || any?(words, SET))
          return true if words.includes?("account") && renews
          words.includes?("passwordless") || (words.includes?("magic") && any?(words, LOGIN))
        end

        private def self.weak?(before : Array(String), words : Array(String)) : Bool
          return false unless any?(words, RENEW) || any?(words, CONFIRM)
          words.all? { |word| {RENEW, CONFIRM, ABOUT, TOKEN}.any?(&.includes?(word)) } &&
            before.all? { |word| ABOUT.includes?(word) || word.size <= 2 || word.to_i? }
        end

        private def self.any?(words : Array(String), set : Set(String)) : Bool
          words.any? { |word| set.includes?(word) }
        end

        # The last four segments of `path`.
        private def self.tail(path : String) : Array(String)
          bytes = path.to_slice
          segments = [] of String
          stop = bytes.size
          while segments.size < 4 && stop > 0
            slash = bytes.rindex('/'.ord.to_u8, stop - 1)
            from = slash ? slash + 1 : 0
            segments.unshift(path.byte_slice(from, stop - from)) if stop > from
            stop = slash || 0
          end
          segments
        end

        private def self.id?(segment : String) : Bool
          segment.matches?(/\A(?:\d+|(?=\D*\d)[0-9a-fA-F\-]{8,64})\z/)
        end
      end
    end
  end
end
