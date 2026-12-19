require "./rule"

module Gori
  module Probe
    module Passive
      # CORS misconfigurations (category "cors"): wildcard, the null origin, and a credentialed
      # reflection of a CROSS-ORIGIN request Origin (the classic exploitable case). Response-gated.
      class Cors < Rule
        def info : RuleInfo
          RuleInfo.new("cors", "CORS misconfiguration",
            "Flags wildcard, null-origin, and reflected-origin CORS responses.",
            Category::CORS)
        end

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless resp = ctx.response
          # The CORS algorithm requires EXACTLY one ACAO header; with zero or several the
          # browser fails the check and blocks the response, so any "issue" would be a
          # non-exploitable false positive (a common proxy+app double-add misconfig).
          acao_all = resp.headers.get_all("Access-Control-Allow-Origin")
          return unless acao_all.size == 1
          check_acao(ctx, resp, acao_all.first.strip, acc)
        end

        private def check_acao(ctx : Context, resp : Proxy::Codec::RawResponse,
                               acao : String, acc : Array(Detection)) : Nil
          creds = allows_credentials?(resp)
          if acao == "*"
            # `*` shares data only with requests that omit credentials; with credentials it is
            # rejected. That is useful policy context, but by itself does not show exposure of
            # user-specific data, so keep it informational until a sensitive response is proven.
            acc << cors(ctx, "cors_wildcard", "Permissive CORS (Access-Control-Allow-Origin: *)",
              Store::Severity::Info, creds ? "with credentials (browser-rejected combination)" : nil)
          elsif acao == "null"
            return unless readable_data?(ctx, resp)
            sev = creds ? Store::Severity::High : Store::Severity::Medium
            acc << cors(ctx, "cors_null_origin", "CORS allows the null origin",
              sev, creds ? "with credentials" : nil)
          elsif creds && (origin = ctx.request_origin) && cross_origin?(origin, ctx) &&
                acao == origin.strip && readable_data?(ctx, resp)
            # The server echoes a CROSS-ORIGIN request Origin AND allows credentials — the classic
            # exploitable reflected-origin CORS misconfiguration. A same-origin echo (the page's
            # own scheme+host+port) is legitimate and suppressed to avoid the common false positive.
            acc << cors(ctx, "cors_reflected_origin",
              "CORS reflects a cross-origin request Origin with credentials",
              Store::Severity::High, origin.strip[0, 80])
          end
        end

        # https://fetch.spec.whatwg.org/#cors-protocol-and-credentials requires the
        # case-sensitive byte string "true". Repeated fields combine to a rejected comma-list.
        private def allows_credentials?(resp : Proxy::Codec::RawResponse) : Bool
          credentials = resp.headers.get_all("Access-Control-Allow-Credentials")
          credentials.size == 1 && credentials.first.strip == "true"
        end

        # An empty response exposes nothing unless it explicitly makes a custom response header
        # readable. Cookie headers remain forbidden to browser scripts even when listed here.
        private def readable_data?(ctx : Context, resp : Proxy::Codec::RawResponse) : Bool
          return true if ctx.detail.response_body.try { |body| !body.empty? }
          safe = Set{"cache-control", "content-language", "content-length", "content-type",
                     "expires", "last-modified", "pragma", "set-cookie", "set-cookie2"}
          resp.headers.get_all("Access-Control-Expose-Headers").any? do |value|
            value.split(',').any? { |name| n = name.strip.downcase; !n.empty? && n != "*" && !safe.includes?(n) }
          end
        end

        # The request Origin is a DIFFERENT origin (scheme, host, OR port) from the page.
        # CORS same-origin requires all three equal; comparing host alone (the old check)
        # missed a credentialed reflection of a cross-SCHEME (http↔https) or cross-PORT
        # same-host origin, which is genuinely exploitable. Unparsable → treat as cross.
        private def cross_origin?(origin : String, ctx : Context) : Bool
          # Host is a bracketed IPv6 literal ([::1]) OR a normal reg-name/IPv4; either with an
          # optional port. Strip the IPv6 brackets to compare against the bare stored host.
          # scrub: a non-UTF-8 Origin byte would make PCRE raise and drop the whole flow's
          # detections (see secret_in_url); a real origin is ASCII so scrubbing is lossless here.
          m = origin.strip.scrub.downcase.match(%r{\A(https?)://(\[[^\]]+\]|[^/:]+)(?::(\d+))?\z}) || return true
          scheme = m[1]
          host = m[2].lchop('[').rchop(']')
          port = m[3]?.try(&.to_i?) || (scheme == "https" ? 443 : 80)
          !(scheme == ctx.scheme.downcase && host == ctx.host.downcase && port == ctx.row.port)
        end

        private def cors(ctx : Context, code : String, title : String, sev : Store::Severity, evidence : String?) : Detection
          Detection.new(code, Category::CORS, ctx.host, ctx.url, title, sev, evidence, ctx.fid)
        end
      end
    end
  end
end
