require "uri"
require "./rule"
require "./secrets"

module Gori
  module Probe
    module Passive
      # A framework session identifier carried in the request URL (category "infoleak"). Unlike a
      # generic `session`/`sid` param (which `secret_in_url` owns), these are the EXACT cookie
      # names a specific stack issues — PHPSESSID, JSESSIONID, ASP.NET_SessionId, … — so their
      # presence in a query string (or a `;jsessionid=` path parameter) is a strong session-in-URL / session-fixation signal: the live
      # session token leaks through logs, browser history, and the Referer header, and a link that
      # sets it can fix a victim's session.
      #
      # A whitelist of well-known names only (not an entropy/shape heuristic), so this stays
      # essentially FP-free and DISJOINT from `secret_in_url` (which owns the generic
      # token/JWT/credential and session/sid names). Names compare case-insensitively; the value
      # is NEVER recorded.
      class SessionIdInUrl < Rule
        def info : RuleInfo
          RuleInfo.new("session_id_in_url", "Session identifier in URL",
            "Flags a known framework session identifier (PHPSESSID, JSESSIONID, ASP.NET_SessionId, …) " \
            "carried in the request URL, where it leaks via logs, history, and Referer.",
            Category::INFOLEAK)
        end

        # Exact framework session-cookie names (lower-cased). Kept disjoint from secret_in_url's
        # generic session/sessionid/sid set so the two rules never double-report one parameter.
        # ASPSESSIONID carries a random suffix (ASPSESSIONIDSCASBQTC), matched by prefix below.
        SESSION_NAMES = Set{"phpsessid", "jsessionid", "asp.net_sessionid", ".aspxauth", "aspxauth",
                            "cfid", "cftoken", "connect.sid", "laravel_session", "ci_session"}

        # ASP.NET with `cookieless` sessions puts the id in a path segment of its own,
        # `/app/(S(lit3py55t21z5v55vlm25s55))/Orders.aspx`, next to a ticket or a cookie-support flag
        # (`(A(…)S(…)F(…))`, `(X(1)S(…))`): 24 characters of a fixed 32-letter alphabet.
        class_getter aspnet_segment : Regex { %r{/\((?:[A-Z]\([^()/]*\))*S\([a-z0-5]{24}\)(?:[A-Z]\([^()/]*\))*\)(?:/|\z)} }

        def check(ctx : Context, acc : Array(Detection)) : Nil
          target = ctx.req.target
          # '?' (0x3f), ';' (0x3b) and '(' (0x28) are always standalone bytes in UTF-8, so a URL with
          # none of them early-outs here without the full-URL scrub (this rule runs on every flow).
          slice = target.to_slice
          paren = slice.index(0x28_u8)
          query_at = slice.index(0x3f_u8)
          return unless paren || query_at || slice.index(0x3b_u8) || target.includes?("%3B") || target.includes?("%3b")
          name = path_session(query_at ? target.byte_slice(0, query_at) : target) ||
                 ctx.query_pairs.each { |(raw, value)| (found = session_param(raw, value)) && break found }
          return unless name
          acc << Detection.new("session_id_in_url", Category::INFOLEAK, ctx.host, ctx.url,
            "Session identifier in URL", Store::Severity::Medium, name, ctx.fid) # one per flow is enough
        end

        private def path_session(path : String) : String?
          path = Utf8.subject(path)
          return "asp.net_sessionid (path)" if path.includes?('(') && SessionIdInUrl.aspnet_segment.matches?(path)
          path = path.gsub(/%3b/i, ";") if path.includes?('%')
          return unless path.includes?(';')
          # Servlet URL rewriting (`encodeURL`) puts the id in a PATH parameter,
          # `/cart;jsessionid=0A1B`, never the query — the canonical shape this rule names first.
          path.split(';').skip(1).each do |pair|
            raw, _, value = pair.partition('=')
            found = session_param(raw, value)
            return found if found
          end
          nil
        end

        # The name `raw` when it is a framework's session id with a value.
        private def session_param(raw : String, value : String) : String?
          return if raw.empty? || value.empty?
          name = decode(raw).downcase
          return unless session_name?(name)
          value = decode(value).strip.downcase
          name unless value.empty? || Secrets::PLACEHOLDER_VALUES.includes?(value)
        end

        private def session_name?(name : String) : Bool
          SESSION_NAMES.includes?(name) || name.starts_with?("aspsessionid")
        end

        private def decode(name : String) : String
          return name unless name.includes?('%') || name.includes?('+')
          URI.decode_www_form(name).scrub
        rescue
          name
        end
      end
    end
  end
end
