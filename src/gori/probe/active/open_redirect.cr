require "html"
require "uri"
require "./types"
require "./look_alike"
require "./ssrf_oast"
require "../../miner/inject"
require "../../fuzz/content_length"
require "../../proxy/codec/http1"
require "../../ascii_bytes"
require "../../media_type"
require "../../url"
require "../../utf8"
require "../../proxy/codec/content_decode"

module Gori
  module Probe
    module Active
      # Active open-redirect probe. When a redirect endpoint builds its `Location` from a request
      # parameter (`/login?next=https://app.example/…` → `Location: https://app.example/…`), an
      # attacker can point that parameter at their own host and turn the trusted link into an
      # arbitrary redirect (phishing, OAuth token theft). Passive analysis cannot prove the parameter
      # *controls* the target.
      #
      # For one in-scope flow whose captured response was a 3xx AND whose `Location` a query
      # parameter demonstrably DROVE — the param's value carries the same authority as an absolute
      # `Location`, or IS the path of a relative one — it re-sends ONE request with that parameter
      # replaced by a synthetic external host, and flags High only when the response `Location`
      # redirects to OUR probe host. Only when that answer is negative does it send a SECOND, the
      # same host scheme-relative (`//gori-redir-probe.example`): the common return-URL guard
      # refuses a value with a scheme and follows anything starting with `/`, and a browser
      # resolves `Location: //host` off-site. More follow two negatives, for the guard the
      # captured value suggests: `/\host` where a path was allowed and `//` was not (a browser reads
      # the backslash as a slash) and then `////host`, `@host` where the application wrote its own origin in
      # front of the value, and `LookAlike`'s host where one was compared by how it starts, ends or what it
      # contains. A parameter that holds a bare host name (`to=example.com`) gets the probe
      # host bare, behind the allowed one, and after its `@`. 1..4 requests per flow.
      #
      # A page can send the browser on as well, by a `Refresh` header or `<meta http-equiv="refresh">`,
      # which is what a "you are being redirected" page has. `destination` reads all three. One that
      # leaves time to read the page is Low (`NOTICE`). A script that sets `location` is not read (a
      # known miss).
      #
      # Low-FP by construction:
      #   * gated to a parameter whose value already accounts for the captured redirect target — a
      #     stray reflected value that doesn't drive the redirect is never probed;
      #   * confirmation parses the response `Location`'s OWN authority (Active.url_authority), so a
      #     relative `Location: /go?next=…probe…` (probe host only in a sub-param) and the
      #     `https://probe@evil.test/` userinfo trick are both correctly rejected;
      #   * the probe host is a reserved `.example` (RFC 2606) that never resolves — only ever a
      #     header value, never dialed.
      class OpenRedirect < Rule
        PROBE_HOST = "gori-redir-probe.example"
        # The probe host as an absolute URL, in two forms. The encoded form is a valid query value a
        # server url-decodes before building its Location; the literal form reaches a server that
        # passes the parameter through verbatim (no decode). `plan` mirrors the captured value's form.
        PROBE_LITERAL = "https://gori-redir-probe.example"
        PROBE_VALUE   = "https%3A%2F%2Fgori-redir-probe.example"
        # The same host scheme-relative, for the second leg. Same encoding choice as above.
        RELATIVE_LITERAL = "//gori-redir-probe.example"
        RELATIVE_VALUE   = "%2F%2Fgori-redir-probe.example"

        # And behind a slash and a backslash, for the third leg of a parameter that held a path.
        BACKSLASH_LITERAL = "/\\gori-redir-probe.example"
        BACKSLASH_VALUE   = "%2F%5Cgori-redir-probe.example"
        # And as what follows the application's own origin (`https://acme.test` + value).
        USERINFO_LITERAL = "@gori-redir-probe.example"
        USERINFO_VALUE   = "%40gori-redir-probe.example"
        # And behind four slashes (`path_value`).
        SLASHES_LITERAL = "////gori-redir-probe.example"
        SLASHES_VALUE   = "%2F%2F%2F%2Fgori-redir-probe.example"
        TAG             = "gori-redir" # of `LookAlike.host`
        # How the evidence names each leg.
        # By what `Param#location` says of the parameter: it holds a URL, a bare host, a path the
        # application writes as it is, or one it puts its own origin in front of.
        LEGS = {
          "query"          => ["", " (scheme-relative)", " (look-alike)"],
          "query host"     => ["", " (look-alike)", " (userinfo)"],
          "query path"     => ["", " (scheme-relative)", " (backslash)", " (four slashes)"],
          "query own path" => ["", " (scheme-relative)", " (backslash)", " (userinfo)"],
        }

        REDIRECT_STATUSES = {301, 302, 303, 307, 308}

        def info : RuleInfo
          RuleInfo.new("open_redirect", "Open redirect",
            "Replaces a redirect parameter with an external host (absolute, scheme-relative, then a look-alike) and flags a Location or a page refresh that follows it.",
            Category::ACTIVE)
        end

        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          g = gate(detail, opts) || return nil
          key_string(detail, g[0], g[1], g[4])
        end

        def requests_per_flow : Range(Int32, Int32)
          1..4 # absolute probe, then two or three spellings the captured value suggests, each only after a negative
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          g = gate(detail, opts) || return nil
          method_up, path, pairs, idx, name, to = g
          raw = pairs[idx].partition('=')[2]
          # `url=home.php` is spelled like a host as well: only where the redirect went tells.
          bare = bare_host(decode(raw).scrub).try { |host| host if host == to }
          alike = LookAlike.host(bare || url_host(raw) || PROBE_HOST, TAG) || PROBE_HOST
          values = bare ? [PROBE_HOST, alike, "#{bare}%40#{PROBE_HOST}"] : url_values(raw, alike)
          kind = bare ? "query host" : "query"
          if !bare && decode(raw).starts_with?('/')
            kind = to && !decode(raw).starts_with?("//") ? "query own path" : "query path"
            values << path_value(literal?(raw), kind)
          end
          requests = values.map { |value| rebuild_query(detail.request_head, detail.request_body, path, with_replaced(pairs, idx, value)) }
          Plan.new(requests[0], [Param.new(kind, name, alike)], key_string(detail, method_up, path, name), requests[1..])
        end

        # An absolute `Location` on the own host is the origin with the path glued to it, where only `@`
        # leaves the host, or what resolved the path against it (`new URL(next, origin)`). A path written
        # as it is passes for one with four slashes in front too: `urlsplit`, `java.net.URI` and Ruby's
        # `URI` see no host there, and a browser does.
        private def path_value(literal : Bool, kind : String) : String
          return literal ? SLASHES_LITERAL : SLASHES_VALUE if kind == "query path"
          literal ? USERINFO_LITERAL : USERINFO_VALUE
        end

        private def url_values(raw : String, alike : String) : Array(String)
          literal = literal?(raw)
          [literal ? PROBE_LITERAL : PROBE_VALUE, literal ? RELATIVE_LITERAL : RELATIVE_VALUE, lookalike(raw, alike, literal)]
        end

        # `example.com`, of a value that holds no more than that or a port and a path behind it.
        private def bare_host(value : String) : String?
          BARE_HOST_NAME.match(value).try(&.[1].downcase)
        end

        BARE_HOST_NAME = Utf8.tolerant(/\A((?:[a-z0-9](?:[a-z0-9\-]{0,61}[a-z0-9])?\.){1,8}[a-z]{2,24})(?::\d{1,5})?(?:\/[^\s]*)?\z/i)

        # The third leg's value: a host that looks like the captured absolute URL's (`alike`), else
        # ours behind `/\`.
        private def lookalike(raw : String, alike : String, literal : Bool) : String
          return literal ? BACKSLASH_LITERAL : BACKSLASH_VALUE unless url_host(raw)
          scheme = decode(raw).lstrip.downcase.starts_with?("http://") ? "http" : "https"
          literal ? "#{scheme}://#{alike}" : "#{scheme}%3A%2F%2F#{alike}"
        end

        private def url_host(raw : String) : String?
          Active.url_authority(decode(raw).scrub).try(&.[0]).try { |host| host if LOOKALIKE_HOST.matches?(host) }
        end

        # A plain host name, safe to repeat in a query as it is.
        LOOKALIKE_HOST = /\A[a-z0-9.\-]{1,200}\z/

        # The page's scheme is not in reach here and decides how `https:/host` reads, so this stops
        # only on a hit under both readings. A hit under one costs the next leg, never a finding.
        def stop_after?(plan : Plan, results : Array(Repeater::Result)) : Bool
          results.any? { |r| {"http", "https"}.all? { |scheme| redirects_to(plan, r, scheme) } }
        end

        # Mirror the captured value's encoding: an unencoded delimiter in the driving value means
        # the app reads the parameter without url-decoding it, so send the literal probe URL;
        # otherwise send the percent-encoded form.
        #
        # The test is a bare `/`, not `://`. Both are unencoded-delimiter evidence and the absolute
        # driving values this rule used to be limited to always carried both (`https://acme.test/cb`
        # has a `/` too, so those keep choosing the literal exactly as before). But a RELATIVE
        # driving value — `next=/dashboard`, now that those are gated in — has a `/` and no `://`,
        # and would have been sent percent-encoded to an app that just proved it does not decode:
        # the probe would land in `Location` as a literal `https%3A%2F%2F…`, which parses to no
        # authority at all, and the rule would report clean on an endpoint it never really asked.
        private def literal?(raw : String) : Bool
          raw.includes?('/')
        end

        # results = [absolute probe, scheme-relative probe?, look-alike probe?]; a leg is absent when
        # one before it already redirected to the probe host (`stop_after?`).
        def detections_all(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          leg = results.index { |r| redirects_to(plan, r, detail.row.scheme) } || return [] of Detection
          param = plan.params.first? || return [] of Detection
          name = param.name
          label = LEGS[param.location]?.try(&.[leg]?)
          delay = target(results[leg]).try(&.delay)
          notice = delay && delay >= NOTICE
          [Detection.new("open_redirect", Category::ACTIVE, detail.row.host, detail.row.url,
            "Open redirect (parameter controls #{delay ? "the page's refresh" : "Location"})",
            notice ? Store::Severity::Low : Store::Severity::High,
            "param `#{name}` redirected to #{redirects_to(plan, results[leg], detail.row.scheme)}#{label}#{" after #{delay} s" if notice}"[0, 120], detail.row.id, leg: leg)]
        end

        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          detections_all(plan, [result], detail)
        end

        private def target(result : Repeater::Result) : Destination?
          destination(probe_status(result), result.head, result.body)
        end

        # The host of OURS that a 3xx has as its `Location`'s own authority, as a browser resolves it.
        private def redirects_to(plan : Plan, result : Repeater::Result, page_scheme : String) : String?
          return nil unless result.ok?
          to = target(result).try { |found| Url.redirect_target(found.url, page_scheme) } || return nil
          return nil unless to[0].in?("http", "https")
          to[1] if to[1] == PROBE_HOST || to[1] == plan.params.first?.try(&.canary) || to[1].ends_with?(".#{PROBE_HOST}")
        rescue
          nil
        end

        # Where an answer sends the browser, and after how many seconds when it is a page that does.
        private record Destination, url : String, delay : Int32? = nil

        # The `Location` of a 3xx, or the refresh of a page.
        private def destination(status : Int32, head : Bytes, body : Bytes?) : Destination?
          headers = Proxy::Codec::Http1.parse_response_head(head).headers
          return headers.get?("Location").try { |url| Destination.new(url) } if REDIRECT_STATUSES.includes?(status)
          return nil unless (200..299).includes?(status)
          if refresh = headers.get?("Refresh")
            return refresh(refresh)
          end
          return nil unless body && Gori::MediaType.essence(headers.get?("Content-Type")).in?(HTML_TYPES)
          page = Proxy::Codec::ContentDecode.decode(head, body, META_WITHIN)[0] || body
          page = page[0, {page.size, META_WITHIN}.min]
          AsciiBytes.contains_ci?(page, REFRESH_NAME) ? meta_refresh(Utf8.text(page)) : nil
        end

        private def meta_refresh(page : String) : Destination?
          page.scan(META) do |tag|
            next unless REFRESH.matches?(tag[0])
            content = CONTENT.match(tag[0]) || next
            return refresh(HTML.unescape(content[1]? || content[2]? || content[3]? || ""))
          end
          nil
        end

        ADDRESS = Utf8.tolerant(/[.\/]|%2[EF]/i)

        # How far into a page its refresh is looked for: it belongs in the head.
        META_WITHIN  = 32 * 1024
        HTML_TYPES   = {"text/html", "application/xhtml+xml"}
        REFRESH_NAME = "refresh".to_slice
        # A `<meta>`, or what can hold the text of one that is no element of the page. Not `<noscript>`: its
        # refresh stands beside a script that does the same.
        META    = /<!--.*?(?:-->|\z)|<(script|style|template|textarea|title|xmp|iframe|noframes)\b.*?(?:<\/\1|\z)|<meta\s[^<>]+>/im
        REFRESH = /\A<meta\s(?:[^<>]*\s)?http-equiv\s*=\s*(?:["']\s*)?refresh["'\s\/>]/i
        CONTENT = /\scontent\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+))/i

        # `0; url=/home` or `0;/home`, as HTML's "shared declarative refresh steps" read it. nil for a page
        # that only loads itself again.
        private def refresh(value : String) : Destination?
          m = REFRESH_URL.match(value.scrub) || return nil
          url = (m[2]? || m[3]? || m[4]?).try(&.strip).presence || return nil
          Destination.new(url, m[1].to_i? || (m[1].empty? ? 0 : Int32::MAX))
        end

        REFRESH_URL = /\A\s*(?=[\d.])(\d*+)[\d.]*+(?:\s*[;,]\s*|\s+)(?:url\s*=\s*)?(?:"([^"]*)|'([^']*)|(.+))/im

        # From this many seconds on, the page is one to read: "you are leaving us".
        NOTICE = 3

        # Shared gate for plan + dedup_key. Returns {METHOD, path, query pairs, index of the param
        # whose value's authority == the captured Location's authority, that param's DECODED name,
        # the host of that Location when it names one}, or nil. Both paths funnel here so they cannot
        # drift.
        private def gate(detail : Store::FlowDetail, opts : Options) : {String, String, Array(String), Int32, String, String?}?
          method, target, malformed = Proxy::Codec::Http1.parse_request_line(detail.request_head)
          return nil if malformed
          method_up = method.upcase
          return nil unless method_allowed?(method_up, opts)
          status = detail.row.status || return nil
          rhead = detail.response_head || return nil
          path, query = split_target(Active.origin_form(target))
          # A page is read only where some value could be an address.
          return nil if query.empty? || (status < 300 && !ADDRESS.matches?(query))
          loc = destination(status, rhead, detail.response_body).try(&.url) || return nil
          pairs = query.split('&')
          found = first_driving_param(pairs, loc, detail.row.host, path) || return nil
          {method_up, path, pairs, found[0], found[1], Active.url_authority(loc).try(&.[0])}
        end

        # {index, decoded name} of the first query param that demonstrably DROVE the captured
        # redirect, or nil. Two shapes, because a redirect target is written both ways:
        #
        #   * `Location` is ABSOLUTE — the param whose value carries the same authority host, or is it.
        #   * `Location` is RELATIVE — the param whose value IS that path. This is the shape the
        #     rule used to skip entirely (the gate demanded `url_authority(loc)`), and it is the
        #     COMMON one: `/login?next=/dashboard` → `Location: /dashboard` is how nearly every
        #     framework's post-login return works, and it is exactly the endpoint worth asking
        #     whether it will also follow an absolute host. Requiring the captured redirect to
        #     already point off-site meant the rule mostly confirmed redirects that were external
        #     before we touched them.
        #
        # A third is an absolute `Location` on the request's OWN host, which is what a framework
        # that builds full URLs makes of `next=/dashboard`: its path is then read as the relative
        # one would be.
        #
        # Widening this widens only WHAT IS PROBED, never what is reported: `detections` still
        # fires solely when the probe response's `Location` parses to PROBE_HOST as its own
        # authority. So a wrong guess here costs one request, not a false finding.
        private def first_driving_param(pairs : Array(String), loc : String, own_host : String, own : String) : {Int32, String}?
          loc = loc.strip
          host = Active.url_authority(loc).try(&.[0])
          local = host ? own_path(loc, host, own_host, own) : loc
          best = nil
          said = Claim::None
          pairs.each_with_index do |pair, i|
            raw_name, _, raw_value = pair.partition('=')
            next if raw_name.empty? || raw_value.empty?
            claim = claim(raw_name, raw_value, loc, host, local)
            best, said = {i, decode(raw_name)}, claim if claim > said
            break if claim.target?
          end
          best
        end

        # How sure a parameter is to have driven the redirect.
        private enum Claim
          None
          Home    # `/`, where the name says it is one (`navigation?`)
          Word    # a word or a bare host
          Address # a host and a path
          Target  # a URL or a path
        end

        private def claim(raw_name : String, raw_value : String, loc : String, host : String?, local : String?) : Claim
          value = decode(raw_value)
          # The raw value too: an app that does not decode puts `/a%20b` in `Location` as sent.
          path = local && {value, raw_value}.any? { |v| relative_driver?(local, v) }
          by_host = host_claim(value, host, loc)
          return by_host if by_host.target?
          return PATH_LIKE.matches?(value) ? Claim::Target : Claim::Word if path
          return by_host unless by_host.none?
          value == "/" && loc == "/" && navigation?(decode(raw_name)) ? Claim::Home : Claim::None
        end

        # The same of a value that names the host of the redirect. `shop.test/` may stand for the site alone,
        # where another parameter holds the address.
        private def host_claim(value : String, host : String?, loc : String) : Claim
          return Claim::None unless host
          return Claim::Target if Active.url_authority(value).try(&.[0]) == host
          return Claim::None unless bare_host(value) == host
          value.includes?('/') && relative_driver?(loc.partition("//")[2], value) ? Claim::Address : Claim::Word
        end

        # `next=/`, what a login page is given for the home page. It says nothing by itself, since `/`
        # is also where a handler goes that reads no parameter, so the name has to.
        private def navigation?(name : String) : Bool
          SsrfOast::NAVIGATION.includes?(name.scrub.downcase.delete("-_"))
        end

        # What tells a path from a word that happens to name one: `tab=home&next=/home` is driven by
        # `next`, and `client=acme.test&next=https://acme.test/cb` likewise. A word or a bare host
        # counts when no other parameter does.
        PATH_LIKE = Utf8.tolerant(/[.\/]/)

        # The path and query of an absolute `Location` on the request's own host, or on another one of its
        # site (a login host sends back to `www`), else nil. There the path `own` of the request itself
        # says that the page moved.
        private def own_path(loc : String, host : String, own_host : String, own : String) : String?
          same = host.compare(own_host, case_insensitive: true) == 0
          return nil unless same || LookAlike.base_domain(host) == LookAlike.base_domain(own_host.downcase)
          from = loc.index("//") || return nil
          slash = loc.index('/', from + 2) || return nil
          loc[slash..] if same || path_only(loc[slash..]) != own
        end

        # Does this DECODED parameter value account for a RELATIVE `Location`? Only a path-shaped
        # value counts, and it must be the whole target or its path part:
        #   `next=/dashboard` → `Location: /dashboard`        (equal)
        #   `next=/dashboard` → `Location: /dashboard?ok=1`   (app appended its own query)
        # The `size >= 2` floor keeps a bare `/` — which prefixes every relative Location there is
        # — from nominating whichever parameter happens to come first (`navigation?` has the case
        # that counts).
        #
        #   `next=/a?b=1`     → `Location: /a?b=1&ok=1`       (the same, behind a query of its own)
        #
        # A value without the leading `/` (`url=home.php`, `next=dashboard`) counts only as the whole
        # target. Either may have gained a trailing slash.
        private def relative_driver?(target : String, value : String) : Bool
          return false unless value.size >= 2
          return true if target == value || target == "#{value}/"
          return value.size >= 3 && target.lchop('/').rchop('/') == value.rchop('/') unless value.starts_with?('/')
          return false unless target.starts_with?(value)
          nxt = target[value.size]?
          nxt == '#' || nxt == (value.includes?('?') ? '&' : '?')
        end

        private def key_string(detail : Store::FlowDetail, method_upcase : String, path : String, name : String) : String
          endpoint_key(detail, method_upcase, Route.key(detail, path), tag: "#{name.bytesize}:#{name}")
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
