require "uri"
require "./rule"
require "./secrets"

module Gori
  module Probe
    module Passive
      # Sensitive data carried in the query string (category "infoleak"): it leaks via logs,
      # browser history, and the Referer header. Names are matched NORMALIZED (lowercased with
      # '-'/'_' stripped) so hyphen/underscore/case variants collapse to one form, and a
      # JWT-shaped value under ANY name is flagged regardless of the name.
      class SecretInUrl < Rule
        def info : RuleInfo
          RuleInfo.new("secret_in_url", "Secrets in URL",
            "Flags credentials, tokens, and JWTs carried in the request URL, where they leak via logs, history, and Referer.",
            Category::INFOLEAK)
        end

        HIGH_PARAMS = Set{"token", "accesstoken", "refreshtoken", "idtoken", "authtoken",
                          "secret", "clientsecret", "secretkey", "password", "passwd", "pwd",
                          "pass", "passphrase",
                          "jwt", "apikey", "authorization", "bearer", "sessiontoken",
                          "privatetoken", "accesskey", "apitoken", "apisecret"}
        MED_PARAMS = Set{"session", "sessionid", "sid"} # session identifiers
        LOW_PARAMS = Set{"sig", "signature"}            # signed-URL params (frequently intentional)

        # All three segments ≥6 chars: the old 1-char-signature tail (`[...]+`) matched dotted
        # non-JWT values like `eyJx.yy.z`. A real signed JWT's signature is far longer.
        class_getter jwt_value : Regex { /\beyJ[A-Za-z0-9_\-]{6,}\.[A-Za-z0-9_\-]{6,}\.[A-Za-z0-9_\-]{6,}/ }

        # Name tiers in priority order (High > Medium > Low); the highest present wins. Built
        # once at load — was a fresh Hash literal allocated on every flow just to iterate it.
        TIERS = [
          {Store::Severity::High, HIGH_PARAMS},
          {Store::Severity::Medium, MED_PARAMS},
          {Store::Severity::Low, LOW_PARAMS},
        ]

        # Google Analytics' own `sid`, on the collect URL gtag calls: the time the visit started,
        # next to the property it reports to. It opens nothing.
        class_getter analytics_property : Regex { /\AG-[A-Z0-9]{4,}\z/ }

        private def analytics_sid?(pairs : Array({String, String}), value : String) : Bool
          return true if value.size == 10 && value.each_char.all?(&.ascii_number?) &&
                         pairs.any? { |(n, v)| n == "tid" && SecretInUrl.analytics_property.matches?(v) }
          # Microsoft Ads (`bat.bing.com/action/0?ti=…&Ver=2&mid=…&sid=…`) and the Snowplow tracker
          # (`/i?e=pv&tv=js-3…&duid=…&sid=…`) name their visit the same way.
          named?(pairs, "ti", "Ver", "mid") || named?(pairs, "e", "tv", "duid")
        end

        private def named?(pairs : Array({String, String}), *names : String) : Bool
          names.all? { |name| pairs.any? { |(n, _)| n == name } }
        end

        # A key the vendor issues to be read by every visitor: a Google `AIza…` key (Firebase sign-in
        # and Maps load with it, and `secrets` rates it Low in a body for the same reason).
        class_getter public_google_key : Regex { /\AAIza[0-9A-Za-z_\-]{35}\z/ }

        # A Mapbox PUBLIC token. It is JWT-shaped after `pk.`; the secret kind starts `sk.`.
        MAPBOX_PUBLIC = "pk.eyJ"

        # What this parameter's value is worth, given what its name says (`tier`); nil for a value
        # that opens nothing.
        private def severity(ctx : Context, pairs : Array({String, String}), idx : Int32, name : String,
                             tier : Store::Severity) : Store::Severity?
          value = pairs[idx][1]
          return if placeholder?(value) || value.starts_with?(MAPBOX_PUBLIC)
          return Store::Severity::Low if SecretInUrl.public_google_key.matches?(value) || firebase_download?(ctx, pairs)
          return tier unless name == "sid"
          return if analytics_sid?(pairs, value)
          # Engine.IO names the polling transport it is on (Socket.IO sends this on every request).
          # The id dies with the connection and is no login, but it does address a live one.
          named?(pairs, "EIO", "transport") ? Store::Severity::Info : tier
        end

        # A Firebase Storage download link: its `token` is what makes the link work, like the
        # signature of a signed URL.
        private def firebase_download?(ctx : Context, pairs : Array({String, String})) : Bool
          ctx.host.compare("firebasestorage.googleapis.com", case_insensitive: true) == 0 &&
            pairs.any? { |(n, v)| n == "alt" && v == "media" }
        end

        # The severity of a JWT under `name`, or nil when the protocol puts one there that opens
        # nothing: OAuth's `state`, which providers sign as a JWT (Supabase), a signed authorization
        # request (RFC 9101 `request`), and the login page of Cloudflare Access. `id_token_hint` is
        # what OIDC logout sends; it is no credential but it does leak its claims.
        private def jwt_severity(ctx : Context, pairs : Array({String, String}), name : String) : Store::Severity?
          case name
          when "id_token_hint" then Store::Severity::Low
          when "state"
            {"client_id", "response_type", "code", "error"}.any? { |n| named?(pairs, n) } ? nil : Store::Severity::High
          when "request" then named?(pairs, "client_id") ? nil : Store::Severity::High
          when "meta"    then ctx.req.target.includes?("/cdn-cgi/access/") ? nil : Store::Severity::High
          else                Store::Severity::High
          end
        end

        def check(ctx : Context, acc : Array(Detection)) : Nil
          pairs = query_pairs(ctx.req.target)
          return if pairs.empty?
          # A JWT-shaped value under any name is the strongest, lowest-FP signal — flag High.
          best = jwt_param(ctx, pairs)
          best = named_param(ctx, pairs, best) unless best && best[1].high?
          emit(acc, ctx, best[0], best[1]) if best
        end

        private def jwt_param(ctx : Context, pairs : Array({String, String})) : {String, Store::Severity}?
          best = nil.as({String, Store::Severity}?)
          pairs.each do |(n, v)|
            next unless SecretInUrl.jwt_value.matches?(v) && !v.starts_with?(MAPBOX_PUBLIC)
            next unless sev = jwt_severity(ctx, pairs, n)
            best = {n, sev} if best.nil? || sev > best[1]
          end
          best
        end

        # The parameter with the highest name tier (High > Medium > Low), or `best` when that ranks
        # at least as high.
        private def named_param(ctx : Context, pairs : Array({String, String}),
                                best : {String, Store::Severity}?) : {String, Store::Severity}?
          # Normalize each name ONCE up front: the tier loop used to re-normalize every param
          # for every tier, so a URL with no sensitive name (the common case) ran `normalize` —
          # a decode + downcase + character strip — three times per parameter.
          # A named slot with nothing in it carries no secret: `?token=` on a failed callback, or the
          # `?token=undefined` / `?jwt=null` an SPA builds before its state is set. Same screen as
          # RefererCredentials, so the two rules agree on what a credential value is.
          # The value is screened only for a parameter whose name already matched: screening
          # every value decoded and downcased each one on every flow with a query
          # (bench/probe_passive_bench --rules, `302 redirect`).
          norms = pairs.map { |(n, _)| normalize(n) }
          TIERS.each do |(tier, names)|
            norms.each_with_index do |nm, idx|
              next unless names.includes?(nm) || (tier.high? && password_param?(nm))
              next unless sev = severity(ctx, pairs, idx, nm, tier)
              best = {pairs[idx][0], sev} if best.nil? || sev > best[1]
            end
            break if best && best[1] >= tier
          end
          best
        end

        # A field that names what a page DOES about a password holds no password.
        class_getter password_action : Regex { /forgot|lost|reset|show|hide|remember|recover/ }

        private def password_param?(norm : String) : Bool
          (norm.includes?("pass") || norm.includes?("pwd")) &&
            SecretInUrl.password_name?(norm) && !SecretInUrl.password_action.matches?(norm)
        end

        # A name once lowercased and stripped of punctuation: the password words themselves with
        # whatever stands in front (`confirm_password`, `user[pwd]`), a number or a role behind
        # (`password1`, `password_new`), and `pass` only behind a word that makes it a password
        # (`user_pass`, `txtPass`; `bypass` and `boarding_pass` are not). `password_hint` and
        # `password_strength` stay out.
        class_getter password_word : Regex { /(?:(?:password|passwd|pwd)(?:new|old|current|confirm(?:ation)?|conf|again|repeat)?|(?:\A|user|usr|login|admin|root|auth|acc(?:oun)?t|member|db|sql|smtp|mail|ftp|http|proxy|wifi|wlan|pppo?e?|txt|new|old|cur|current|conf(?:irm)?|repeat|my|pass)pass|passphrase)\d?\z/ }

        def self.password_name?(name : String) : Bool
          SecretInUrl.password_word.matches?(name.downcase.delete("^a-z0-9"))
        end

        private def emit(acc : Array(Detection), ctx : Context, name : String, sev : Store::Severity) : Nil
          acc << Detection.new("secret_in_url", Category::INFOLEAK, ctx.host, ctx.url,
            "Sensitive parameter in URL", sev, display_name(name), ctx.fid)
        end

        # Lowercase + strip '-'/'_' so hyphen/underscore/case variants collapse to one form.
        # `delete` takes a char SET and is exactly equivalent to the old `gsub(/[-_]/, "")`,
        # without spinning up a PCRE match per parameter name.
        private def placeholder?(value : String) : Bool
          v = decode(value).strip
          v.empty? || Secrets::PLACEHOLDER_VALUES.includes?(v.downcase)
        end

        private def normalize(name : String) : String
          SecretInUrl.normalize(name)
        end

        def self.normalize(name : String) : String
          (URI.decode_www_form(name) rescue name).scrub.downcase.delete("-_")
        end

        # A parameter name that marks its value as a credential or session id (High or Medium tier).
        def self.credential_name?(name : String) : Bool
          n = normalize(name)
          HIGH_PARAMS.includes?(n) || MED_PARAMS.includes?(n) || password_name?(n)
        end

        private def display_name(name : String) : String
          decode(name).downcase
        end

        private def decode(name : String) : String
          # scrub: percent-decoding RE-introduces invalid UTF-8 (e.g. `%80`) even when the raw
          # target was already scrubbed in query_pairs, so normalize's gsub(/[-_]/) would raise.
          # A real secret/param name is ASCII, so scrubbing can't hide a match. (rescue → `name`,
          # which query_pairs already scrubbed, so both branches yield valid UTF-8.)
          URI.decode_www_form(name).scrub
        rescue
          name
        end

        # {name, raw value} for each query pair; bare flags carry an empty value.
        private def query_pairs(target : String) : Array({String, String})
          # Byte-level fast guard: '?' (0x3f) is < 0x80, so in UTF-8 it is ALWAYS a standalone
          # '?' char (never a lead/continuation byte), and scrub only maps invalid sequences to
          # U+FFFD (EF BF BD) — it can neither add nor drop a 0x3f byte. So a query-less URL
          # early-outs here with the SAME [] result, skipping scrub's full-URL UTF-8 decode.
          # This rule runs on EVERY flow (not response-gated) and most flows are query-less.
          return [] of {String, String} unless target.to_slice.index(0x3f_u8)
          # The target comes from parse_request_head unscrubbed, so it can carry invalid
          # UTF-8 (legacy Shift-JIS/Latin-1 GET forms, binary tokens, mojibake). PCRE
          # raises on the first illegal byte, which would propagate up and make the whole
          # flow's passive+active scan silently skip. Scrub once here (a JWT/secret is
          # ASCII, so dropping non-UTF-8 bytes elsewhere can't hide a real match).
          target = target.scrub
          qi = target.index('?')
          return [] of {String, String} unless qi
          target[(qi + 1)..].split('&').compact_map do |pair|
            next if pair.empty?
            eq = pair.index('=')
            eq ? {pair[0...eq], pair[(eq + 1)..]} : {pair, ""}
          end
        end
      end
    end
  end
end
