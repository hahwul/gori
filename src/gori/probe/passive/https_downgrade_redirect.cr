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
      # the response), and a redirect to a loopback address (RFC 8252 §7.3 has native OAuth
      # clients receive their code at `http://127.0.0.1`, which never leaves the machine).
      #
      # A browser also refuses for itself when this very response sends HSTS (RFC 6797 §8.1,
      # §8.3): it notes the policy before following the redirect, so an http URL on the same
      # host, or on a subdomain under `includeSubDomains`, is upgraded before any byte leaves.
      # That exemption needs a browser: a request with no `Sec-Fetch-*` header and no `Mozilla/`
      # User-Agent (OkHttp, curl, a mobile SDK) keeps no HSTS state and still fires.
      #
      # Known FNs: a `Refresh` header or `<meta http-equiv=refresh>` to http, and a script
      # redirect. Known FP left open: a target host on the HSTS preload list, or covered by
      # another response's `includeSubDomains`, is upgraded by a browser, and this flow does not
      # show it.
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
          return if browser?(ctx.req.headers) && upgraded_by_hsts?(resp.headers, own, host)
          evidence = host == own ? "same host" : "to #{evidence_text(host)}"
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

        # Does this response's own HSTS cover `host`: the request host itself, or a subdomain
        # of it under `includeSubDomains`? The first header counts, as in `SecurityHeaders`, and
        # an IP-literal host is never noted (RFC 6797 §8.1).
        private def upgraded_by_hsts?(headers : Proxy::Codec::HeaderList, own : String, host : String) : Bool
          return false if Socket::IPAddress.valid?(own)
          return false unless value = headers.get_all("Strict-Transport-Security").first?
          return false unless (SecurityHeaders.hsts_max_age(value) || 0) > 0
          host == own || (host.ends_with?(".#{own}") && include_subdomains?(value))
        end

        private def include_subdomains?(value : String) : Bool
          value.split(';').any? { |d| d.strip.compare("includeSubDomains", case_insensitive: true) == 0 }
        end

        # A browser keeps HSTS state; another client follows the redirect in cleartext.
        private def browser?(headers : Proxy::Codec::HeaderList) : Bool
          return true if {"Sec-Fetch-Site", "Sec-Fetch-Mode", "Sec-Fetch-Dest"}.any? { |h| headers.has?(h) }
          headers.get?("User-Agent").try(&.includes?("Mozilla/")) || false
        end

        private def loopback?(host : String) : Bool
          return true if host == "localhost" || host.ends_with?(".localhost") || host == "::1"
          Socket::IPAddress.valid_v4?(host) && host.starts_with?("127.")
        end
      end
    end
  end
end
