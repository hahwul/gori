require "base64"
require "./types"
require "./evidence"
require "../passive/websocket_origin"
require "../../url"
require "../../proxy/codec/http1"

module Gori
  module Probe
    module Active
      # The active complement of the passive `websocket_origin` rule, which can only report a
      # cross-site handshake a browser actually made. This re-sends an accepted, cookie-bearing
      # HTTP/1.1 handshake the way a page on another site would: a foreign `Origin`, the
      # `Sec-Fetch-*` a browser stamps on it, the captured cookies, and only the headers a page's
      # `new WebSocket()` can make a browser send. No frame is ever written: the sender reads the
      # 101 head as a bodyless reply and closes the socket (an `Upgrade` request is never pooled).
      #
      # Two handshakes, both from the foreign origin, each with a fresh key:
      #   1. with the cookies: must come back 101 with the upgrade completed for THAT key, so a
      #      canned or cached 101 does not count;
      #   2. without them (bar edge cookies, see EDGE_COOKIE_PREFIXES): must be REFUSED outright.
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
      # One foreign origin is enough. `.example` is reserved, so no allowlist entry legitimately
      # covers it, and a host-substring allowlist keyed on the target cannot match a host that
      # shares no label with it. A server that accepts it accepts arbitrary origins.
      #
      # Severity follows the passive rule (Info): whether a browser attaches the cookie
      # cross-site depends on its SameSite attribute, which this flow does not show.
      #
      # Known misses: a socket that upgrades every handshake and tells users apart in-band or by a
      # guest session (both legs 101, refused above), WebSocket over HTTP/2 extended CONNECT, and a
      # handshake authenticated by a one-time ticket the capture already spent. Known false
      # positive: an edge cookie this list does not name, required on an otherwise public socket.
      class WebSocketOriginActive < Rule
        PROBE_ORIGIN = "https://gori-ws-probe.example"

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
          path = eligible_path(detail) || return nil
          endpoint_key(detail, "GET", path)
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          path = eligible_path(detail) || return nil
          with_cookie = new_key
          without = new_key
          Plan.new(handshake(detail.request_head, with_cookie, true),
            [Param.new("header", "Sec-WebSocket-Key", with_cookie), Param.new("header", "Sec-WebSocket-Key", without)],
            endpoint_key(detail, "GET", path), [handshake(detail.request_head, without, false)])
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

        # The query-less origin-form path of an HTTP/1.1 GET handshake the origin answered 101
        # that carried a cookie, else nil.
        private def eligible_path(detail : Store::FlowDetail) : String?
          return nil unless detail.http_version == "HTTP/1.1" && detail.row.status == 101 && detail.websocket?
          head = detail.request_head
          return nil if Proxy::Codec::Http1.obfuscated_header?(head)
          req = Proxy::Codec::Http1.parse_request_head(head)
          return nil if req.malformed? || req.method != "GET"
          return nil unless req.headers.get_all("Cookie").any? { |v| Passive::WebSocketOrigin.cookie_present?(v) }
          path_only(Active.origin_form(req.target))
        end

        # The cookie-less leg keeps these: a bot-management or load-balancer cookie that the edge
        # demands on an otherwise public socket would otherwise read as the credential.
        EDGE_COOKIE_PREFIXES = {"cf_clearance", "__cf", "awsalb", "incap_ses_", "visid_incap_", "nlbi_",
                                "datadome", "_abck", "bm_s", "ak_bmsc", "__ddg"}

        private def handshake(head : Bytes, key : String, cookies : Bool) : Bytes
          rebuild(head, nil) do |lines|
            (lines.size - 1).downto(1) do |i|
              name = header_name(lines[i])
              lines[i] = edge_cookies_only(lines[i]) if name == "cookie" && !cookies
              keep = name && (BROWSER_HEADERS.includes?(name) || (name == "cookie" && !lines[i].empty?))
              lines.delete_at(i) unless keep
            end
            origin_form_request_line!(lines)
            ["Origin: #{PROBE_ORIGIN}", "Sec-WebSocket-Key: #{key}", "Sec-Fetch-Site: cross-site",
             "Sec-Fetch-Mode: websocket"].each_with_index { |l, i| lines.insert(1 + i, l) }
          end
        end

        # The Cookie line with only its edge crumbs, or "" when none remain.
        private def edge_cookies_only(line : String) : String
          crumbs = line.partition(':')[2].split(';').select do |crumb|
            crumb_name = crumb.partition('=')[0].strip.downcase
            EDGE_COOKIE_PREFIXES.any? { |p| crumb_name.starts_with?(p) }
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
