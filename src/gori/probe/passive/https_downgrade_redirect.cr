require "./rule"
require "./security_headers"

module Gori
  module Probe
    module Passive
      # An HTTPS response that redirects to cleartext HTTP (category "headers"). The browser
      # follows it, so the next request, its cookies without `Secure`, and whatever the user
      # types on the landing page cross the network in the clear, where anyone on the path can
      # read or rewrite them. HSTS stops it only for a host that already sent the header.
      #
      # Signals, all required:
      #   * the request was made over `https`;
      #   * a 301, 302, 303, 307 or 308 response with exactly one distinct `Location`;
      #   * that Location is an `http:` URL, scheme in any case, after leading space. From an
      #     https page the browser reads `http:/host` and `http:\\host` as `http://host` too.
      #
      # Evidence says whether the redirect stays on the request's host or goes elsewhere, and
      # names the other host. Never the path or query, which can carry a token.
      #
      # Refused look-alikes: a relative or scheme-relative (`//host`) Location (it inherits
      # `https`), an `https://` Location carrying `http://` inside its query (a `next=` value,
      # not the redirect), a request already made over `http` (nothing to downgrade), a Location
      # on a non-redirect status (a 201, a 200), two different Location headers (browsers refuse
      # the response), a same-host redirect whose own response sends HSTS (the browser upgrades
      # it before sending), and a redirect to a loopback host (RFC 8252 §7.3 has native OAuth
      # clients receive their code at `http://127.0.0.1`, which never leaves the machine).
      #
      # Known FNs: a `Refresh` header or `<meta http-equiv=refresh>` to http, and a script
      # redirect. Known FP left open: a target host on the HSTS preload list, or one an earlier
      # response's `includeSubDomains` covers, is upgraded by the browser, and one flow cannot
      # show either.
      class HttpsDowngradeRedirect < Rule
        def info : RuleInfo
          RuleInfo.new("https_downgrade_redirect", "HTTPS to HTTP redirect",
            "Flags an https response that redirects the browser to a cleartext http:// URL.",
            Category::HEADERS)
        end

        REDIRECTS = {301, 302, 303, 307, 308}

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless ctx.scheme == "https"
          return unless (resp = ctx.response) && REDIRECTS.includes?(resp.status)
          return unless location = single_location(resp.headers)
          return unless host = http_host(location)
          return if loopback?(host)
          own = ctx.host.downcase.lchop('[').rchop(']').rchop('.')
          same = host == own
          return if same && hsts?(resp.headers) && !Socket::IPAddress.valid?(own)
          evidence = same ? "same host" : "to #{evidence_text(host)}"
          acc << Detection.new("https_downgrade_redirect", Category::HEADERS, ctx.host, ctx.url,
            "HTTPS response redirects to HTTP", Store::Severity::Low, evidence, ctx.fid)
        end

        private def single_location(headers : Proxy::Codec::HeaderList) : String?
          values = headers.get_all("Location")
          return if values.empty?
          first = values.first.strip
          first if values.all? { |v| v.strip == first }
        end

        # The host an `http:` Location sends the browser to, lowercased and without brackets;
        # nil for any other scheme. From an https page the WHATWG parser skips every `/` or `\`
        # after `http:` (the scheme differs from the base), so `http:/host` and `http:\\host`
        # land on `host` as well, and the authority ends at the first `/`, `\`, `?` or `#`.
        private def http_host(location : String) : String?
          return unless location.size > 5 && location[0, 5].compare("http:", case_insensitive: true) == 0
          authority = location.scrub[5..].lstrip("/\\")
          if cut = authority.index(/[\/\\?#]/)
            authority = authority[0, cut]
          end
          authority = authority[(authority.rindex('@').try(&.+(1)) || 0)..]
          host = if authority.starts_with?('[')
                   authority[1, (authority.index(']') || authority.size) - 1]
                 else
                   authority.split(':', 2)[0]
                 end
          host = host.downcase.rchop('.')
          host.empty? ? nil : host
        end

        # RFC 6797 §8.1 and §8.3: the browser notes the HSTS policy of this secure response before
        # it follows the redirect, so the http:// URL on the same host is upgraded before any
        # byte leaves. The first header counts, as in `SecurityHeaders`; an IP-literal host is
        # never noted, so the caller skips this for one.
        private def hsts?(headers : Proxy::Codec::HeaderList) : Bool
          return false unless value = headers.get_all("Strict-Transport-Security").first?
          (SecurityHeaders.hsts_max_age(value) || 0) > 0
        end

        private def loopback?(host : String) : Bool
          host == "localhost" || host.ends_with?(".localhost") || host.starts_with?("127.") || host == "::1"
        end
      end
    end
  end
end
