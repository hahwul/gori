require "base64"
require "socket"
require "./rule"
require "./secrets"

module Gori
  module Probe
    module Passive
      # Cleartext HTTP authentication (category "headers"): HTTP Basic sends the credentials as
      # Base64 — reversible, effectively plaintext — so over `http://` they are exposed to any
      # network observer. Two shapes are flagged, both HTTP-only (over TLS the transport protects
      # them, so HTTPS is never flagged):
      #   * request `Authorization: Basic …`  — the client already transmitted credentials in the
      #     clear (High: a live secret went over the wire).
      #   * response `WWW-Authenticate: Basic` — the server challenges for Basic over cleartext, so
      #     the browser will send credentials in the clear on the next request (Medium).
      # Bearer tokens are reusable credentials too (RFC 6750 §5.3), even when opaque rather
      # than JWT-shaped, and so is one under the schemes `Token` (Django REST Framework, Rails) and
      # `JWT`, or a JWT with no scheme at all. Report the observed cleartext submission without recording the token.
      class Auth < Rule
        def info : RuleInfo
          RuleInfo.new("auth", "Insecure authentication",
            "Flags Basic authentication and Bearer token submission over cleartext http://.",
            Category::HEADERS)
        end

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless ctx.scheme == "http" # over TLS the credentials are transport-protected
          # Loopback HTTP is potentially trustworthy to browsers and has no network observer;
          # report only credentials that cross a non-local cleartext link.
          return if loopback?(ctx.host)

          if scheme = ctx.req.headers.get_all("Authorization").each { |v| (s = bearer_scheme(v)) && break s }
            acc << Detection.new("insecure_bearer_auth", Category::HEADERS, ctx.host, ctx.url,
              "Bearer token sent over cleartext HTTP", Store::Severity::High,
              "request Authorization: #{scheme} (token redacted)", ctx.fid)
          end

          if ctx.req.headers.get_all("Authorization").any? { |v| basic_credentials?(v) }
            # get_all, not get? (last-only): a duplicated Authorization header could hide the
            # real Basic credential behind a later Bearer, mirroring the response-side WWW-Auth check.
            acc << det(ctx, "HTTP Basic credentials sent over cleartext HTTP",
              Store::Severity::High, "request Authorization: Basic")
            return # one issue per flow is enough; the request side is the stronger signal
          end

          return unless resp = ctx.response
          if resp.headers.get_all("WWW-Authenticate").any? { |v| offers_basic?(v) }
            acc << det(ctx, "HTTP Basic authentication challenged over cleartext HTTP",
              Store::Severity::Medium, "WWW-Authenticate: Basic")
          end
        end

        # The scheme of a header that carries a reusable token, as this rule spells it, or nil.
        private def bearer_scheme(value : String) : String?
          scheme, separator, token = value.strip.partition(' ')
          if separator.empty?
            return scheme.starts_with?("eyJ") && scheme.count('.') == 2 ? "a JWT with no scheme" : nil
          end
          {"Bearer", "Token", "JWT"}.find { |s| scheme.compare(s, case_insensitive: true) == 0 } unless unset?(token)
        end

        # What a page sends before anyone signed in, when it builds the header from a variable that
        # holds nothing yet: `Bearer undefined`, `Bearer null`, `Bearer [object Object]`.
        private def unset?(value : String) : Bool
          v = value.strip.downcase
          v.empty? || v.in?("[object object]", "nan") || Secrets::PLACEHOLDER_VALUES.includes?(v)
        end

        # A WWW-Authenticate header may list several comma-separated challenges
        # ("Negotiate, Basic realm=…"); Basic counts if it is the scheme of ANY of them, not only
        # the first. (Auth-param values can also carry commas, but a real Basic challenge's scheme
        # token still opens one of the comma segments.)
        private def offers_basic?(value : String) : Bool
          split_challenges(value).any? { |seg| basic?(seg) }
        end

        # Split on TOP-LEVEL commas only — a comma inside a quoted auth-param value (e.g.
        # `Digest realm="a, basic mode off"`) must not spawn a bogus "basic …" challenge segment.
        private def split_challenges(value : String) : Array(String)
          segs = [] of String
          in_quote = false
          start = 0
          # By byte offset: `value[start...i]` is a char index, which walks from the start of a
          # non-ASCII value on every comma — quadratic over a 256 KiB header.
          value.each_byte.with_index do |b, i|
            if b == '"'.ord
              in_quote = !in_quote
            elsif b == ','.ord && !in_quote
              segs << value.byte_slice(start, i - start)
              start = i + 1
            end
          end
          segs << value.byte_slice(start)
          segs
        end

        # An auth header/challenge whose scheme token is `Basic` (case-insensitive, leading
        # whitespace tolerated). A bare "basic" prefix would false-match e.g. "BasicAuth", so the
        # scheme must be delimited by a space or end the value.
        private def basic?(value : String) : Bool
          v = value.lstrip.downcase
          v == "basic" || v.starts_with?("basic ")
        end

        private def basic_credentials?(value : String) : Bool
          scheme, separator, credentials = value.strip.partition(' ')
          return false unless scheme.compare("Basic", case_insensitive: true) == 0 && !separator.empty?
          credentials = credentials.strip
          !credentials.empty? && !credentials.in?(EMPTY_BASIC)
        end

        # `:`, `undefined:undefined` and `null:null`, no name and no password.
        private EMPTY_BASIC = {":", "undefined:undefined", "null:null"}.map { |pair| Base64.strict_encode(pair) }

        private def loopback?(host : String) : Bool
          h = host.downcase
          h == "localhost" || h.ends_with?(".localhost") || h == "::1" || h == "[::1]" ||
            Socket::IPAddress.valid_v4?(h) && h.starts_with?("127.")
        end

        private def det(ctx : Context, title : String, sev : Store::Severity, evidence : String) : Detection
          Detection.new("insecure_basic_auth", Category::HEADERS, ctx.host, ctx.url, title, sev, evidence, ctx.fid)
        end
      end
    end
  end
end
