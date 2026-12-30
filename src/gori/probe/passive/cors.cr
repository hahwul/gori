require "socket"
require "./rule"
require "./cache_control"
require "./cacheable_api"
require "../active/look_alike"
require "../../media_type"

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
            acc << null_origin(ctx, resp, creds) if readable_data?(ctx, resp)
          elsif creds && (origin = ctx.request_origin) && Cors.cross_origin?(origin, ctx) &&
                acao == origin.strip && readable_data?(ctx, resp)
            # The server echoes a CROSS-ORIGIN request Origin AND allows credentials — the classic
            # exploitable reflected-origin CORS misconfiguration. A same-origin echo (the page's
            # own scheme+host+port) is legitimate and suppressed to avoid the common false positive.
            acc << (public_file?(ctx, resp) ? on_a_file(ctx, origin) : reflected(ctx, origin))
          end
        end

        private def null_origin(ctx : Context, resp : Proxy::Codec::RawResponse, creds : Bool) : Detection
          note = creds ? "with credentials" : nil
          if public_file?(ctx, resp)
            return cors(ctx, "cors_null_origin", "CORS allows the null origin on a static file", Store::Severity::Info, note)
          end
          cors(ctx, "cors_null_origin", "CORS allows the null origin", creds ? Store::Severity::High : Store::Severity::Medium, note)
        end

        # A font, a stylesheet or a script that everyone is given holds nothing to read. That the server
        # says so to any origin is still worth knowing: its API may be set up the same way.
        private def on_a_file(ctx : Context, origin : String) : Detection
          cors(ctx, "cors_reflected_origin", "CORS allows a cross-origin Origin with credentials on a static file",
            Store::Severity::Info, origin.strip[0, 80])
        end

        class_getter file_type : Regex { /\A(?:font\/|application\/(?:x-)?font|(?:text\/css|application\/wasm|application\/vnd\.ms-fontobject)\z)/ }
        class_getter media_type : Regex { /\A(?:image|audio|video)\// }

        # Is the body the same for everyone? A font, a stylesheet and a module are by their type. A script,
        # an image or a recording is when the answer is one a shared cache may keep for a day: it says so,
        # or it is a file by its name, says nothing else (`max-age=31536000, must-revalidate`) and has
        # nothing to do with a session or a cookie.
        private def public_file?(ctx : Context, resp : Proxy::Codec::RawResponse) : Bool
          type = Gori::MediaType.essence(ctx.ct_low || "") || return typeless_file?(ctx)
          return true if Cors.file_type.matches?(type) || (type.ends_with?("octet-stream") && typeless_file?(ctx))
          return false unless ctx.js? || Cors.media_type.matches?(type)
          parts = ctx.cache_control
          return false unless CacheControl.shared_storeable?(parts) || plain_file?(ctx, resp, parts)
          (CacheControl.int(parts, "s-maxage") || CacheControl.int(parts, "max-age") || 0) >= PUBLIC_FILE_AGE
        end

        # S3 gives a font or a wasm module no type of its own. By its first bytes, since a name can be made up.
        FILE_STARTS = {"wOFF".to_slice, "wOF2".to_slice, "OTTO".to_slice, Bytes[0, 1, 0, 0], Bytes[0, 0x61, 0x73, 0x6d]}

        private def typeless_file?(ctx : Context) : Bool
          body = ctx.body_start(4)
          !body.nil? && body.in?(FILE_STARTS)
        end

        KEPT_BACK = {"private", "no-store", "no-cache"}
        class_getter file_name : Regex { /\.(?:m?js|png|jpe?g|gif|webp|avif|svg|ico|mp[34]|webm)\z/i }

        private def plain_file?(ctx : Context, resp : Proxy::Codec::RawResponse, parts : Array(String)) : Bool
          Cors.file_name.matches?(Utf8.subject(ctx.req.target.partition('?')[0])) &&
            KEPT_BACK.none? { |name| CacheControl.directive?(parts, name) } &&
            !CacheableApi.kept_under?(resp, "Cookie") && !CacheableApi.authenticated?(ctx, resp)
        end

        PUBLIC_FILE_AGE = 86_400

        # A site's own front end calling its API (`app.acme.com` → `api.acme.com`) gets the same
        # answer from a sound allowlist, so that one is Low. So does a front end on another domain
        # (`app.hubspot.com` → `api.hubapi.com`): a page the browser really loaded asked, and nothing
        # says whether a page of someone else's would be told the same, so that one is Medium. The
        # active `cors_reflection` asks with a foreign Origin and reports a server that trusts any as
        # High.
        private def reflected(ctx : Context, origin : String) : Detection
          title, severity =
            if sibling_origin?(origin, ctx)
              {"CORS allows a same-site Origin with credentials", Store::Severity::Low}
            elsif page_asked?(origin, ctx)
              {"CORS allows another site's Origin with credentials", Store::Severity::Medium}
            else
              {"CORS reflects a cross-origin request Origin with credentials", Store::Severity::High}
            end
          cors(ctx, "cors_reflected_origin", title, severity, origin.strip[0, 80])
        end

        # The request came from a page of that origin: the browser calls it cross-site and names the
        # page, or the asset host's own stylesheet or script that asked for it. An Origin edited by hand
        # leaves a Referer that says otherwise. A page may keep its Referer to itself
        # (`Referrer-Policy: no-referrer`): then its `fetch` still says `Sec-Fetch-Mode: cors`.
        private def page_asked?(origin : String, ctx : Context) : Bool
          return false unless ctx.req.headers.get_all("Sec-Fetch-Site") == ["cross-site"]
          referer = ctx.req.headers.get?("Referer").try(&.strip) || return ctx.req.headers.get_all("Sec-Fetch-Mode") == ["cors"]
          return true if under?(referer, origin.strip)
          ctx.js? && under?(referer, Url.request_url(ctx.scheme, ctx.host, "/", ctx.row.port).rchop('/'))
        end

        private def under?(referer : String, origin : String) : Bool
          referer.starts_with?(origin) && (referer.bytesize == origin.bytesize || referer.byte_at(origin.bytesize) === '/')
        end

        # The browser says so (it knows the public suffixes, and that http and https are two sites),
        # and the names agree: a request whose Origin was edited by hand still carries the old
        # `Sec-Fetch-Site`. A browser does not send that header to a plain http host, so there the
        # names decide alone when the page is http as well.
        private def sibling_origin?(origin : String, ctx : Context) : Bool
          m = origin.strip.scrub.downcase.match(%r{\A(https?)://(\[[^\]]+\]|[^/:]+)(?::\d+)?\z}) || return false
          said = ctx.req.headers.get_all("Sec-Fetch-Site")
          return false unless said == ["same-site"] || (said.empty? && ctx.scheme == "http" && m[1] == "http")
          host, own = {m[2], ctx.host.downcase}.map(&.lchop('[').rchop(']'))
          return true if host == own
          return false if Socket::IPAddress.valid?(host) || Socket::IPAddress.valid?(own)
          Active::LookAlike.base_domain(host) == Active::LookAlike.base_domain(own)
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
          return true if ctx.detail.response_body.try { |body| !body.empty? } && !pixel?(ctx)
          safe = Set{"cache-control", "content-language", "content-length", "content-type",
                     "expires", "last-modified", "pragma", "set-cookie", "set-cookie2"}
          resp.headers.get_all("Access-Control-Expose-Headers").any? do |value|
            value.split(',').any? { |name| n = name.strip.downcase; !n.empty? && n != "*" && !safe.includes?(n) }
          end
        end

        # The transparent dot a beacon is answered with.
        private def pixel?(ctx : Context) : Bool
          (ctx.detail.response_body.try(&.size) || 0) <= PIXEL && !!ctx.ct_low.try(&.starts_with?("image/")) && !ctx.ct_low.try(&.includes?("svg"))
        end

        PIXEL = 100

        # The request Origin is a DIFFERENT origin (scheme, host, OR port) from the page.
        # CORS same-origin requires all three equal; comparing host alone (the old check)
        # missed a credentialed reflection of a cross-SCHEME (http↔https) or cross-PORT
        # same-host origin, which is genuinely exploitable. Unparsable → treat as cross.
        def self.cross_origin?(origin : String, ctx : Context) : Bool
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
