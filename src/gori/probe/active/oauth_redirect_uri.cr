require "uri"
require "./types"
require "./look_alike"
require "./insertion_points"
require "../../url"
require "../../proxy/codec/http1"

module Gori
  module Probe
    module Active
      # An authorization server that redirects to a `redirect_uri` it never registered. RFC 6749
      # §4.1.2.1 says it MUST NOT; RFC 9700 §4.1.3 requires exact matching. The passive `oauth`
      # rule recognises the request (`response_type` + `client_id`); this one re-sends it with
      # ONLY `redirect_uri` changed, the session and every other byte as captured:
      #
      #   1. the registered URI with its host swapped for `gori-oauth-probe.example`, a reserved
      #      name that never resolves: followed means the host is not checked at all;
      #   2. sent only when 1 was refused: the registered host inside a look-alike domain
      #      (`LookAlike`), followed means a prefix, substring or undotted-suffix match.
      #
      # Each keeps the registered scheme, port, path and query, so the only difference is the
      # host. Where both were refused, two more keep the host and change the path, reported apart as
      # `oauth_redirect_path_unchecked`: whoever finds an open redirect, or a page that leaks its own
      # address, anywhere on the registered host gets the code from there.
      #
      #   3. `/gori-oauth-probe` for the whole path. Low, since the client may be registered by its host alone:
      #      that cannot be told from here. A path below the captured one is not asked about, which GitHub
      #      accepts by design. Nor is any where the captured URI has no path;
      #   4. sent only when 3 was refused: `/cb/../gori-oauth-probe`, which begins with the registered URI
      #      and which a browser resolves to another path. Medium: the server does check the path.
      #
      # A leg counts only when the answer is a 301/302/303/307/308 with exactly one distinct
      # `Location` whose host, read as a browser reads it (`Url.redirect_target`: backslashes,
      # one slash, userinfo, case, a trailing dot), is the probe host that leg sent. A code,
      # `access_token` or `id_token` in its query (the pairs after the first `?`) or fragment,
      # other than a pair the sent `redirect_uri` already carried, means a credential went to a
      # host the client does not own. A redirect without one (only `error=`, typically) is the
      # authorization endpoint working as an open redirector (RFC 9700 §4.11.2). Both are High,
      # the rating `open_redirect` gives a followed redirect, so the tool rates one behaviour one
      # way; the title and evidence say which it was. Evidence names the parameters, never their
      # values, and accumulates, so a credential leg found after a redirect-only one is not hidden
      # behind the first evidence.
      #
      # `open_redirect` probes the same parameter on its own and may report beside this rule. It
      # is left to: making it decline here would silently drop its finding whenever an operator
      # switches this rule off, and no rule can see the disabled set.
      #
      # Refused: an exact-match server's 400 or error page; a redirect to the login page with
      # the probe URI nested in a parameter; a redirect to the registered URI that ignored the
      # probe; a relative Location; two different Locations (browsers refuse the response).
      #
      # No plan for: a PAR (`request_uri`) or JAR (`request`) request, whose parameters live
      # elsewhere; two `redirect_uri` parameters (which one the server reads is a guess);
      # `response_mode` other than query or fragment (form_post and web_message answer 200, JARM
      # wraps the code in a JWT); a POST unless unsafe methods are allowed; a malformed or
      # obfuscated request, or a body `InsertionPoints.body_rebuildable?` refuses. And a capture
      # whose answer was not a redirect to the registered `redirect_uri`'s host: a consent page,
      # or the redirect to a login page a browse makes before it has a session, shows the server
      # wants the user before it redirects anywhere, so a request that changes only
      # `redirect_uri` would most likely get the same answer back. Such a capture would also
      # spend the endpoint's dedup key before the signed-in capture that can show the bug.
      #
      # Dedup is per authorization endpoint and `client_id`, so a browse that hits the endpoint
      # thirty times sends the legs once.
      #
      # Side effect: a vulnerable server mints an authorization code for the operator's session
      # and sends it towards the probe host, where nothing receives it (gori never follows the
      # redirect, and the reserved name does not resolve). That code is single-use, expires within
      # minutes (RFC 6749 §4.1.2) and stays unredeemed; the browse that was captured minted one
      # the same way. Acceptable for an authorized test, and it is the finding itself.
      #
      # Known misses: a server that shows a consent page for an unregistered URI, a non-standard
      # server that does not form-decode `redirect_uri`, an allowlist a look-alike cannot pass (an
      # unescaped regex dot), a path below the registered one, a native app's custom-scheme
      # `redirect_uri` (no host for the captured redirect to land on), and a redirect by script
      # or `Refresh`. Known false positive: a client registered with a wildcard host pattern on
      # purpose, which RFC 9700 forbids but some servers allow.
      class OAuthRedirectUri < Rule
        PROBE_HOST = "gori-oauth-probe.example"
        PROBE_PATH = "/gori-oauth-probe"
        REDIRECTS  = {301, 302, 303, 307, 308}
        DELIVERED  = {"code", "access_token", "id_token"}

        # `body` is the form body when it, not the query, carries the parameters.
        record Target, method : String, path : String, query : String, body : String?, client_id : String,
          redirect_uri : String

        def info : RuleInfo
          RuleInfo.new("oauth_redirect_uri", "OAuth redirect_uri not validated",
            "Re-sends a captured authorization request with redirect_uri on a foreign, then a look-alike " \
            "host, then on another path of the registered host, and flags a redirect that follows it.",
            Category::ACTIVE)
        end

        def requests_per_flow : Range(Int32, Int32)
          1..4
        end

        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          t = target(detail, opts) || return nil
          key_string(detail, t)
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          t = target(detail, opts) || return nil
          uris = probe_uris(t.redirect_uri)
          location = t.body ? "body" : "query"
          requests = uris.map { |uri| request_with(detail, t, uri) }
          Plan.new(requests[0], uris.map { |uri| Param.new(location, "redirect_uri", uri) }, key_string(detail, t),
            requests[1..])
        end

        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          detections_all(plan, [result], detail)
        end

        def detections_all(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          row = detail.row
          results.each_with_index do |result, i|
            sent = plan.params[i]?.try(&.canary) || break
            host = probe_host(sent)
            location = landed(result, sent, row.scheme) || next
            where = i == 0 ? "a foreign host" : "a look-alike host (#{host})"
            path = Url.origin_path(row.target).partition('?')[0]
            url = Url.request_url(row.scheme, row.host, path, row.port)
            names = delivered(location, sent)
            return [on_the_host(detail, sent, names, url, i)] if sent.ends_with?(PROBE_PATH)
            return [if names.empty?
              Detection.new("oauth_redirect_unchecked", Category::ACTIVE, row.host, url,
                "OAuth authorization endpoint redirects to an unregistered redirect_uri", Store::Severity::High,
                "redirected to #{where} without a code or token", row.id, leg: i)
            else
              Detection.new("oauth_redirect_unchecked", Category::ACTIVE, row.host, url,
                "OAuth credential sent to an unregistered redirect_uri", Store::Severity::High,
                "#{names.join(" + ")} sent to #{where}", row.id, leg: i)
            end]
          end
          [] of Detection
        rescue
          [] of Detection
        end

        # The finding for another path of the registered host.
        private def on_the_host(detail : Store::FlowDetail, sent : String, names : Array(String), url : String, leg : Int32) : Detection
          past = sent.ends_with?("/..#{PROBE_PATH}")
          credential = names.empty? ? "without a code or token" : "with #{names.join(" + ")}"
          Detection.new("oauth_redirect_path_unchecked", Category::ACTIVE, detail.row.host, url,
            "OAuth redirect_uri accepted with another path#{" (`..` passes the check)" if past}",
            past ? Store::Severity::Medium : Store::Severity::Low,
            "redirected to #{past ? "the registered path + /..#{PROBE_PATH}" : PROBE_PATH} on the registered host #{credential}"[0, 120],
            detail.row.id, leg: leg)
        end

        # Stop at a failed send, and at a hit however the page's scheme reads the Location (the
        # plan does not carry it; `http:/host` is a host from an https page and a path from an
        # http one), so a doubt costs the next leg rather than a finding.
        def stop_after?(plan : Plan, results : Array(Repeater::Result)) : Bool
          last = results.last
          sent = plan.params[results.size - 1]?.try(&.canary) || return true
          !last.ok? || {"http", "https"}.all? { |scheme| landed(last, sent, scheme) }
        end

        private def probe_host(uri : String) : String
          Active.url_authority(uri).try(&.[0]) || PROBE_HOST
        end

        # The Location when `result` redirects a browser on a `base_scheme` page to the host of `sent`, and to
        # its path where that is what was changed, else nil.
        private def landed(result : Repeater::Result, sent : String, base_scheme : String) : String?
          return nil unless result.ok?
          resp = Proxy::Codec::Http1.parse_response_head(result.head)
          return nil unless REDIRECTS.includes?(resp.status)
          location = single_location(resp.headers) || return nil
          to = Url.redirect_target(location, base_scheme) || return nil
          return nil unless to[0].in?("http", "https") && to[1] == probe_host(sent)
          location if !sent.ends_with?(PROBE_PATH) || (resolved(location) == resolved(sent) && !names_uri?(location))
        rescue
          nil
        end

        # Whether the server turned the URI down and told it so (`?error=redirect_uri_mismatch`).
        private def names_uri?(location : String) : Bool
          pairs(location.scrub.partition(/[?#]/)[2].tr("#", "&")).any? { |pair| pair.starts_with?("error") && pair.matches?(/redirect[\w%+]{0,5}uri/i) }
        end

        # The path of an absolute URL as a browser asks for it, its `.` and `..` resolved.
        private def resolved(url : String) : Array(String)
          rest = url.scrub.strip.gsub('\\', '/').partition("//")[2]
          path = rest.partition(/[?#]/)[0].partition('/')[2]
          path.split('/').each_with_object([] of String) do |segment, kept|
            case segment.gsub(/%2e/i, ".")
            when "."  then next
            when ".." then kept.pop?
            else           kept << segment
            end
          end
        end

        # The credential parameter names in the Location's query and fragment, in order, read as
        # a client reads them: `&`-separated pairs after the first `?` and after the `#`. A pair
        # the sent redirect_uri's own query carried was not issued by the server.
        private def delivered(location : String, sent : String) : Array(String)
          own = pairs(sent.partition('#')[0].partition('?')[2])
          head, _, fragment = location.scrub.partition('#')
          (pairs(head.partition('?')[2]) + pairs(fragment)).compact_map do |pair|
            name, _, value = pair.partition('=')
            name if DELIVERED.includes?(name) && !value.empty? && !own.includes?(pair)
          end.uniq!
        end

        private def pairs(s : String) : Array(String)
          s.split('&', remove_empty: true)
        end

        # The redirect_uris to send, in order: the registered URI with its host swapped, then its path. A
        # redirect_uri that is not http(s) gets a foreign https URI and nothing else.
        private def probe_uris(registered : String) : Array(String)
          scheme, _, after = registered.partition("://")
          scheme = scheme.downcase
          auth = Active.url_authority(registered)
          unless scheme.in?("http", "https") && auth
            return ["https://#{PROBE_HOST}/"]
          end
          cut = after.each_char.index(&.in?('/', '?', '#'))
          rest = cut ? after[cut..] : ""
          port = auth[1] || (scheme == "https" ? 443 : 80)
          hosts = [PROBE_HOST, LookAlike.host(auth[0], "gori-oauth")].compact
          hosts.map { |host| "#{scheme}://#{Url.authority(scheme, host, port)}#{rest}" } +
            other_paths("#{scheme}://#{Url.authority(scheme, auth[0], port)}", rest.partition(/[?#]/)[0].rstrip('/'))
        end

        # `path` is the registered one, "" for none.
        private def other_paths(origin : String, path : String) : Array(String)
          return [] of String if path.empty? || path.ends_with?(PROBE_PATH)
          ["#{origin}#{PROBE_PATH}", "#{origin}#{path}/..#{PROBE_PATH}"]
        end

        # The captured request with every `redirect_uri` pair's value replaced, form-encoded.
        private def request_with(detail : Store::FlowDetail, t : Target, uri : String) : Bytes
          if body = t.body
            rebuild_query(detail.request_head, replaced(body, uri).to_slice, t.path, t.query)
          else
            rebuild_query(detail.request_head, detail.request_body, t.path, replaced(t.query, uri))
          end
        end

        private def replaced(pairs : String, uri : String) : String
          pairs.split('&').map do |pair|
            name = pair.partition('=')[0]
            decode(name) == "redirect_uri" ? "#{name}=#{URI.encode_www_form(uri)}" : pair
          end.join('&')
        end

        private def key_string(detail : Store::FlowDetail, t : Target) : String
          endpoint_key(detail, t.method, t.path, tag: "#{t.client_id.bytesize}:#{t.client_id}")
        end

        # The authorization request this rule can probe, else nil; see the class comment.
        private def target(detail : Store::FlowDetail, opts : Options) : Target?
          return nil unless REDIRECTS.includes?(detail.row.status)
          req = request(detail, opts) || return nil
          path, _, query = Active.origin_form(req.target).partition('?')
          body = form_body(detail, req, query)
          client_id, uri = authorization(parse(body || query)) || return nil
          return nil unless redirected_to?(detail, uri)
          Target.new(req.method.upcase, path, query, body, client_id, uri)
        end

        # Did the captured answer redirect to the registered redirect_uri's host?
        private def redirected_to?(detail : Store::FlowDetail, registered : String) : Bool
          rhead = detail.response_head || return false
          location = single_location(Proxy::Codec::Http1.parse_response_head(rhead).headers) || return false
          to = Url.redirect_target(location, detail.row.scheme) || return false
          to[1] == Active.url_authority(registered).try(&.[0])
        end

        # The Location when every Location field agrees (browsers refuse two different ones).
        private def single_location(headers : Proxy::Codec::HeaderList) : String?
          values = headers.get_all("Location")
          location = values.first?.try(&.strip) || return nil
          location if values.all? { |v| v.strip == location }
        end

        # A well-formed GET, or a POST when unsafe methods are allowed.
        private def request(detail : Store::FlowDetail, opts : Options) : Proxy::Codec::RawRequest?
          return nil if Proxy::Codec::Http1.obfuscated_header?(detail.request_head)
          req = Proxy::Codec::Http1.parse_request_head(detail.request_head)
          method = req.method.upcase
          req if !req.malformed? && (method == "GET" || (method == "POST" && opts.allow_unsafe))
        end

        # The form body, when it and not the query carries the request and can be rebuilt.
        private def form_body(detail : Store::FlowDetail, req : Proxy::Codec::RawRequest, query : String) : String?
          in_query = parse(query)
          return nil if in_query.has_key?("response_type") && in_query.has_key?("client_id")
          return nil unless req.method.upcase == "POST" && form?(req) && InsertionPoints.body_rebuildable?(detail)
          detail.request_body.try { |b| String.new(b) }
        end

        # {client_id, redirect_uri} of an authorization request whose redirect this can judge.
        private def authorization(params : URI::Params) : {String, String}?
          return nil if value(params, "request_uri") || value(params, "request") || value(params, "response_type").nil?
          return nil unless value(params, "response_mode").in?(nil, "query", "fragment")
          client_id = value(params, "client_id") || return nil
          uris = params.fetch_all("redirect_uri")
          {client_id, uris[0]} if uris.size == 1 && !uris[0].empty?
        end

        private def form?(req : Proxy::Codec::RawRequest) : Bool
          req.headers.get?("Content-Type").try(&.downcase.includes?("x-www-form-urlencoded")) || false
        end

        # The first non-empty value, as the passive rule reads it.
        private def value(params : URI::Params, name : String) : String?
          params.fetch_all(name).find { |v| !v.empty? }
        end

        # `;` is not a separator to an authorization server (see the passive rule).
        private def parse(query : String) : URI::Params
          URI::Params.parse(query.gsub(';', "%3B"))
        end

        private def decode(s : String) : String
          URI.decode_www_form(s)
        rescue
          s
        end
      end
    end
  end
end
