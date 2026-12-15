require "base64"
require "socket"
require "./types"
require "./evidence"
require "../passive/websocket_origin"
require "../passive/secret_in_url"
require "../secret_params"
require "../../url"
require "../../proxy/codec/http1"

module Gori
  module Probe
    module Active
      # The active complement of the passive `websocket_origin` rule, which can only report a
      # cross-site handshake a browser actually made. This re-sends an accepted, cookie-bearing
      # HTTP/1.1 handshake the way a page on another site would: a foreign `Origin`, the captured
      # cookies, and only the headers a page's `new WebSocket()` can make a browser send.
      # `Sec-Fetch-Site: cross-site` (with the captured mode) goes only on a handshake whose capture
      # carried Fetch Metadata: browsers differ on sending it here, and a server enforcing it would
      # refuse the probe while accepting a browser that omits it. No frame is ever written: the
      # sender reads the 101 head as a bodyless reply and closes the socket (an `Upgrade` request
      # is never pooled). The cookie leg still opens a second socket on the operator's session for
      # that moment, which an app allowing one socket per session may answer by dropping the live one.
      #
      # Two handshakes, both from the foreign origin, each with a fresh key:
      #   1. with the cookies: must come back 101 with the upgrade completed for THAT key, so a
      #      canned or cached 101 does not count;
      #   2. without them (bar edge cookies, see EDGE_COOKIE_NAMES): must be REFUSED outright.
      #      A 101 means the socket opens for anyone and the cookie is not what authenticates it:
      #      a token in the URL or in Sec-WebSocket-Protocol (which a cross-site page cannot
      #      know), an in-band login after the upgrade, or a public feed. None of those is
      #      hijackable through the victim's cookie.
      #
      # "Refused" is a 3xx (the redirect to a login page) or a 4xx other than 408 and 429: the
      # server judged this request and said no. 408, 429 and every 5xx (an overloaded edge's
      # 502/503/504 included) say nothing about the cookie, and a 2xx that is not an upgrade is
      # some other responder (an SPA shell, an edge page) answering the path; all of those refuse
      # the finding. Neither leg is retried, so a refusal that is itself transient yet looks
      # definite (a WAF's momentary 403) cannot be told apart from a real one in one flow; the
      # cookie leg's 101 can, since it must complete the upgrade for the key it sent.
      #
      # One foreign origin, built to pass every weak check an attacker can satisfy and fail the
      # sound ones: `scheme://<host>.gori-ws-<base>` (see `probe_origin`). It starts with
      # `scheme://<host>` (a prefix check), contains the host (a substring check) and ends with the
      # base domain glued to a label (an undotted suffix check); it is not the target's origin and
      # does not end in `.<host>`, so an exact or a dotted-suffix allowlist refuses it, and its own
      # base domain is not the target's, so it is never a sibling a legitimate `*.base` allows.
      # For a host longer than its base domain it ends with the base, not the whole host: no name
      # ends with `api.acme.com` without sitting under `acme.com`. An IP literal gets the prefix
      # and substring forms only, since no registrable name ends in an address.
      #
      # A handshake that carries a secret the page must already hold cannot be replayed
      # cross-site, and both legs would replay it: a URL parameter whose name marks a credential
      # or anti-CSRF value (`SecretParams.secret?`) or whose value is a JWT, or a
      # Sec-WebSocket-Protocol entry shaped like a credential (a JWT, or a 16+ character run of
      # letters and digits; registered subprotocol names are short words). No plan for those.
      #
      # Severity follows the passive rule (Info): whether a browser attaches the cookie
      # cross-site depends on its SameSite attribute, which this flow does not show.
      #
      # Known misses: a socket that upgrades every handshake and tells users apart in-band or by a
      # guest session (both legs 101, refused above), WebSocket over HTTP/2 extended CONNECT, and a
      # handshake authenticated by a one-time ticket the capture already spent, and a
      # cookie-authenticated socket that also carries a secret-named value it never validates.
      # Known false positives: an edge cookie the list does not name, required on an otherwise
      # public socket, and a per-session secret under a neutral name.
      class WebSocketOriginActive < Rule
        # The SockJS transport path `/<server>/<session>/websocket`, random per connection.
        SOCKJS_TAIL = %r{/\d{3}/[^/]+/websocket\z}

        # Second-level labels under a two-letter country code that a registrar sells under
        # (`acme.co.uk`), for `base_domain`.
        SECOND_LEVEL = Set{"co", "com", "net", "org", "gov", "edu", "ac", "ne", "or", "go"}

        # What a page's `new WebSocket(url, protocols)` can make a browser send, besides the
        # cookies and the headers inserted below.
        BROWSER_HEADERS = Set{"host", "user-agent", "accept", "accept-language", "accept-encoding",
                              "cache-control", "pragma", "connection", "upgrade", "sec-websocket-version",
                              "sec-websocket-extensions", "sec-websocket-protocol"}

        def info : RuleInfo
          RuleInfo.new("websocket_origin_active", "Cross-site WebSocket hijacking (active)",
            "Re-sends an accepted, cookie-bearing WebSocket handshake from a foreign Origin; flags it " \
            "when the server completes the upgrade with the cookies but refuses it without them.",
            Category::HEADERS)
        end

        def requests_per_flow : Range(Int32, Int32)
          2..2
        end

        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          _, path = eligible(detail) || return nil
          endpoint_key(detail, "GET", path)
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          req, path = eligible(detail) || return nil
          stamp = ["Origin: #{probe_origin(detail.row)}"]
          unless req.headers.get_all("Sec-Fetch-Site").empty?
            stamp << "Sec-Fetch-Site: cross-site"
            req.headers.get?("Sec-Fetch-Mode").try { |mode| stamp << "Sec-Fetch-Mode: #{mode.strip}" }
          end
          with_cookie = new_key
          without = new_key
          Plan.new(handshake(detail.request_head, with_cookie, true, stamp),
            [Param.new("header", "Sec-WebSocket-Key", with_cookie), Param.new("header", "Sec-WebSocket-Key", without)],
            endpoint_key(detail, "GET", path), [handshake(detail.request_head, without, false, stamp)])
        end

        # `scheme://<host>.gori-ws-<base domain>[:port]`, or for an IP literal
        # `scheme://<ip>.gori-ws-probe.example` (IPv6: no host prefix at all).
        def probe_origin(row : Store::FlowRow) : String
          host = row.host.downcase
          name = if Socket::IPAddress.valid_v6?(host.lchop('[').rchop(']'))
                   "gori-ws-probe.example"
                 elsif Socket::IPAddress.valid_v4?(host)
                   "#{host}.gori-ws-probe.example"
                 else
                   "#{host}.gori-ws-#{base_domain(host)}"
                 end
          default = row.scheme == "https" ? 443 : 80
          row.port == default ? "#{row.scheme}://#{name}" : "#{row.scheme}://#{name}:#{row.port}"
        end

        # [with the cookies, without them].
        def detections_all(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          with_cookie, without = results[0]?, results[1]?
          return [] of Detection unless with_cookie && without && plan.params.size == 2
          return [] of Detection unless Evidence.complete?(with_cookie) && Evidence.complete?(without)
          return [] of Detection unless probe_status(with_cookie) == 101 &&
                                        Passive::WebSocketOrigin.accepts_key?(response_headers(with_cookie), plan.params[0].canary)
          return [] of Detection unless refused?(probe_status(without))
          row = detail.row
          path = Url.origin_path(row.target).partition('?')[0].partition('#')[0]
          [Detection.new("ws_cross_site_cookie", Category::HEADERS, row.host,
            Url.request_url(row.scheme, row.host, path, row.port),
            "Cross-site WebSocket handshake accepted with cookies", Store::Severity::Info,
            "probe: foreign Origin upgraded with the cookies, refused without them", row.id)]
        rescue
          [] of Detection
        end

        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          detections_all(plan, [result], detail)
        end

        # {parsed request, dedup path} for an HTTP/1.1 GET handshake the origin answered 101 that
        # carried a cookie and no secret a cross-site page could not know; else nil. The path is
        # query-less, with a SockJS session tail folded so a reconnect is the same endpoint.
        private def eligible(detail : Store::FlowDetail) : {Proxy::Codec::RawRequest, String}?
          return nil unless detail.http_version == "HTTP/1.1" && detail.row.status == 101 && detail.websocket?
          head = detail.request_head
          return nil if Proxy::Codec::Http1.obfuscated_header?(head)
          req = Proxy::Codec::Http1.parse_request_head(head)
          return nil if req.malformed? || req.method != "GET"
          return nil unless req.headers.get_all("Cookie").any? { |v| Passive::WebSocketOrigin.cookie_present?(v) }
          target = Active.origin_form(req.target)
          return nil if secret_in_query?(target) || req.headers.get_all("Sec-WebSocket-Protocol").any? { |v| credential_protocol?(v) }
          {req, path_only(target).sub(SOCKJS_TAIL, "/{server}/{session}/websocket")}
        end

        private def secret_in_query?(target : String) : Bool
          query = target.partition('?')[2]
          query.split('&').any? do |pair|
            name, _, value = pair.partition('=')
            next false if value.empty?
            SecretParams.secret?(name) || Passive::SecretInUrl.jwt_value.matches?(value.scrub)
          end
        end

        private def credential_protocol?(value : String) : Bool
          value.scrub.split(',').any? do |entry|
            e = entry.strip
            next true if Passive::SecretInUrl.jwt_value.matches?(e)
            e.scan(/[A-Za-z0-9]{16,}/).any? { |m| m[0].each_char.any?(&.ascii_number?) && m[0].each_char.any?(&.ascii_letter?) }
          end
        end

        # ponytail: two or three trailing labels, not the Public Suffix List; a PSL if a target's
        # base domain is ever misread.
        private def base_domain(host : String) : String
          labels = host.split('.')
          n = labels.size >= 3 && labels[-1].size == 2 && SECOND_LEVEL.includes?(labels[-2]) ? 3 : 2
          labels.last(n).join('.')
        end

        # The cookie-less leg keeps these: a bot-management or load-balancer cookie that the edge
        # demands on an otherwise public socket would otherwise read as the credential. Exact
        # names, except where the vendor issues a family under one prefix.
        EDGE_COOKIE_NAMES    = Set{"cf_clearance", "datadome", "bm_sv", "bm_sz", "bm_mi", "bm_so", "bm_s", "bm_ss", "ak_bmsc", "_abck"}
        EDGE_COOKIE_PREFIXES = {"__cf", "awsalb", "incap_ses_", "visid_incap_", "nlbi_", "__ddg"}

        private def handshake(head : Bytes, key : String, cookies : Bool, stamp : Array(String)) : Bytes
          rebuild(head, nil) do |lines|
            (lines.size - 1).downto(1) do |i|
              name = header_name(lines[i])
              lines[i] = edge_cookies_only(lines[i]) if name == "cookie" && !cookies
              keep = name && (BROWSER_HEADERS.includes?(name) || (name == "cookie" && !lines[i].empty?))
              lines.delete_at(i) unless keep
            end
            origin_form_request_line!(lines)
            (stamp + ["Sec-WebSocket-Key: #{key}"]).each_with_index { |l, i| lines.insert(1 + i, l) }
          end
        end

        # The Cookie line with only its edge crumbs, or "" when none remain.
        private def edge_cookies_only(line : String) : String
          crumbs = line.partition(':')[2].split(';').select do |crumb|
            crumb_name = crumb.partition('=')[0].strip.downcase
            EDGE_COOKIE_NAMES.includes?(crumb_name) || EDGE_COOKIE_PREFIXES.any? { |p| crumb_name.starts_with?(p) }
          end
          crumbs.empty? ? "" : "Cookie:#{crumbs.join(';')}"
        end

        private def refused?(status : Int32) : Bool
          (300..399).includes?(status) || ((400..499).includes?(status) && status != 408 && status != 429)
        end

        private def new_key : String
          Base64.strict_encode(Random::Secure.random_bytes(16))
        end

        private def response_headers(result : Repeater::Result) : Proxy::Codec::HeaderList
          (result.response || Proxy::Codec::Http1.parse_response_head(result.head)).headers
        end
      end
    end
  end
end
