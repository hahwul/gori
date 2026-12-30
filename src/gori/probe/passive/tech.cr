require "json"
require "../../raw_json"
require "./rule"
require "../../utf8"
require "../../ascii_bytes"
require "../../proxy/h2/grpc"
require "../../sse"
require "../../media_type"
require "../active/look_alike"

module Gori
  module Probe
    module Passive
      # Technology / protocol fingerprints (category "tech", Info). These also feed the
      # project's "representative technologies" summary. Runs on every flow (not response-gated):
      # several signals live on the request side or on a 101 upgrade.
      class Tech < Rule
        # Lowercase needle for the allocation-free byte gate in graphql? (AsciiBytes.contains_ci?
        # requires an already-lowercase needle).
        #
        # The request families outside the JSON-document branch that a GraphQL API accepts just as
        # happily: a raw GraphQL document and a `query=…` urlencoded body. `+json` envelopes stay
        # on the JSON branch and are handled by the same top-level query check.
        private QUERY_PARAM = "query=".to_slice

        def info : RuleInfo
          RuleInfo.new("tech", "Technology fingerprints",
            "Identifies server software, frameworks, and protocols (WebSocket, gRPC, GraphQL, SSE, HTTP/2, HTTP/3) from headers and bodies.",
            Category::TECH)
        end

        def check(ctx : Context, acc : Array(Detection)) : Nil
          check_protocols(ctx, acc)
          check_alt_svc(ctx, acc)
          check_tech_headers(ctx, acc)
          check_frameworks(ctx, acc)
        end

        # An `Alt-Svc` advertising HTTP/3 (h3 or h3-*). An origin advertising h3 may take a
        # browser without --disable-quic onto QUIC/UDP, bypassing the TCP proxy.
        #
        # `Gori::AltSvc` is the one home for the parse now that the proxy strips what this rule
        # reports (settings `network.strip_alt_svc`). Two spellings of "advertises h3" would
        # mean a flow flagged for a header gori had already removed, or a header removed with
        # nothing saying so.
        #
        # Not on a flow that is itself HTTP/3 (#825): its client is already on QUIC and gori
        # is reading it, so "may bypass the proxy" would be said of the one exchange that
        # did not. That flow says `HTTP/3` instead (`check_protocols`).
        private def check_alt_svc(ctx : Context, acc : Array(Detection)) : Nil
          return if ctx.detail.http_version.starts_with?("HTTP/3")
          return unless resp = ctx.raw_response
          return unless resp.headers.has?("Alt-Svc")
          resp.headers.get_all("Alt-Svc").each do |alt_svc|
            if ev = Gori::AltSvc.h3_evidence(alt_svc)
              acc << tech(ctx, "tech_http3", H3_ADVERTISED, ev)
              break
            end
          end
        end

        # The title of the ADVERTISEMENT finding. `Analyzer#persist` announces a host by it,
        # and must not announce one whose HTTP/3 gori carried.
        H3_ADVERTISED = "HTTP/3 advertised via Alt-Svc"

        private def check_protocols(ctx : Context, acc : Array(Detection)) : Nil
          detail = ctx.detail
          req_ct = ctx.req.headers.get?("Content-Type")
          resp_ct = ctx.content_type
          resp = ctx.raw_response
          if websocket?(ctx, resp)
            path = websocket_path(ctx.req.target)
            proto = ctx.req.headers.get?("Sec-WebSocket-Protocol").try(&.strip).presence
            evidence = String.build do |io|
              io << "WebSocket"
              io << " " << path unless path.empty? || path == "/"
              io << " (" << proto << ")" if proto
            end
            title = path.empty? || path == "/" ? "WebSocket endpoint" : "WebSocket endpoint #{path}"
            acc << tech(ctx, "tech_websocket", title, evidence)
          end
          if Proxy::H2::Grpc.grpc?(req_ct) || Proxy::H2::Grpc.grpc?(resp_ct)
            acc << tech(ctx, "tech_grpc", "gRPC service")
          elsif connect?(ctx, req_ct, resp_ct)
            # Connect (#1632) is gRPC's schema and status model over plain HTTP: the same finding.
            acc << tech(ctx, "tech_grpc", "Connect RPC service", "Connect")
          end
          acc << tech(ctx, "tech_graphql", "GraphQL endpoint") if graphql?(ctx, req_ct)
          # `resp_ct` is the response Content-Type the capture already parsed out of the head
          # (the same value grpc? consumes above), so ask Sse directly instead of re-parsing the
          # raw head bytes: event_stream? would copy the whole head to a String and split it into
          # per-header Strings on EVERY flow just to read a header we are already holding.
          acc << tech(ctx, "tech_sse", "Server-Sent Events stream") if Sse.sse?(resp_ct)
          # `h2_conn_id` links a flow to its frame log, which HTTP/3 flows have as well (#825).
          if detail.http_version.starts_with?("HTTP/3")
            acc << tech(ctx, "tech_http3", "HTTP/3")
          elsif detail.http_version.starts_with?("HTTP/2") || !detail.h2_conn_id.nil?
            acc << tech(ctx, "tech_http2", "HTTP/2")
          end
        end

        # A socket gori actually saw open, plus one tolerance for messy origins.
        #
        # `ctx.websocket?` is `Store::FlowDetail#websocket?` — the ONE predicate that answers this
        # across BOTH transports: RFC 6455's `Upgrade:`/101 handshake and RFC 8441's extended
        # CONNECT over HTTP/2, which is answered `200` and carries no `Upgrade` header at all. The
        # `status == 101 && Upgrade` spelling this replaced knew only the first, so an application
        # whose WebSocket rides h2 — the shape every HTTP/2-only origin uses — was never recorded
        # as having a WebSocket endpoint at all.
        #
        # The two arms after it are the tolerances this rule always had, kept verbatim so the
        # predicate only ever WIDENS: a 101 where either side names the upgrade (the strict one
        # additionally requires it on the REQUEST), and a request that asked to upgrade paired
        # with a response that agreed on any status (an origin that answers 200 to an h1
        # upgrade, or a capture whose status was lost).
        private def websocket?(ctx : Context, resp : Proxy::Codec::RawResponse?) : Bool
          return true if ctx.websocket?
          req_ws = upgrades_to_ws?(ctx.req.headers)
          resp_ws = !!resp.try { |r| upgrades_to_ws?(r.headers) }
          (ctx.row.status == 101 && (req_ws || resp_ws)) || (req_ws && resp_ws)
        end

        # `Upgrade` names the `websocket` token. A LIST-valued field (RFC 9110 §7.8), so a
        # `Upgrade: websocket, h2c` — and a second `Upgrade:` line — carries it just as much as
        # the bare value the equality test this replaced demanded.
        private def upgrades_to_ws?(headers : Proxy::Codec::HeaderList) : Bool
          headers.lists?("Upgrade", "websocket")
        end

        # Path-only form of the request target (strip query / absolute-form origin).
        private def websocket_path(target : String) : String
          t = target
          if t.starts_with?("http://") || t.starts_with?("https://")
            # absolute-form: keep path+query after authority
            if slash = t.index('/', t.index("://").try(&.+(3)) || 0)
              t = t[slash..]
            else
              t = "/"
            end
          end
          qi = t.index('?')
          qi ? t[0...qi] : t
        end

        # Response headers that name a framework/runtime (often with an exact version → a
        # CVE-matching aid) and serve no client purpose. Each is recorded as a project tech fact
        # like Server/X-Powered-By, so an analyst sees the stack without opening a flow.
        FRAMEWORK_HEADERS = {
          "X-AspNet-Version"       => "tech_aspnet",
          "X-AspNetMvc-Version"    => "tech_aspnetmvc",
          "X-Generator"            => "tech_generator",
          "X-Drupal-Dynamic-Cache" => "tech_drupal",
        }

        private def check_tech_headers(ctx : Context, acc : Array(Detection)) : Nil
          return unless r = ctx.raw_response
          if (server = r.headers.get?("Server")) && !server.blank?
            acc << tech(ctx, "tech_server", "Server: #{server.strip}", server.strip)
          end
          # Every one: `Express` behind `ASP.NET` are two facts about the stack.
          r.headers.get_all("X-Powered-By").each do |pb|
            acc << tech(ctx, "tech_powered_by", "X-Powered-By: #{pb.strip}", pb.strip) unless pb.blank?
          end
          FRAMEWORK_HEADERS.each do |header, code|
            if (v = r.headers.get?(header)) && !v.blank?
              acc << tech(ctx, code, "#{header}: #{v.strip}", v.strip)
            end
          end
        end

        # GraphQL is identified by the path, or by a request body that is one (`Gori::Graphql`
        # decides both, for this fingerprint and for the active GraphQL probes alike).
        private def graphql?(ctx : Context, req_ct : String?) : Bool
          return true if Graphql.endpoint_path?(ctx.req.target) && endpoint_there?(ctx)
          ct = req_ct || return false
          body = ctx.detail.request_body
          return false unless body
          return other_ct_graphql?(ct, body) unless Gori::MediaType.json_document?(ct)
          # 8 KB truncated mid-JSON on real GraphQL requests (a sizeable `variables` object),
          # which then fails JSON.parse and mis-classified them as non-GraphQL; allow up to 256 KB.
          Graphql.json_request?(body[0, {body.size, 256 * 1024}.min])
        end

        # The answer is not that there is nothing there, nor the page an application gives for every path.
        private def endpoint_there?(ctx : Context) : Bool
          return true unless resp = ctx.response
          return Gori::MediaType.json_document?(ctx.content_type) if resp.status.in?(404, 410)
          return true unless resp.status == 200 && ctx.html? && ctx.req.method == "GET"
          Tech.graphql_page.matches?(ctx.body_text || "")
        end

        class_getter graphql_page : Regex { Utf8.tolerant(/graphi?ql|altair|apollo|playground/i) }

        # The non-JSON GraphQL request families, decided by `Gori::Graphql` rather than by a
        # second hand-rolled shape check — it already knows every shape a real API exposes, and
        # a fingerprint that disagreed with the decoded pane about what GraphQL is would be the
        # same drift this predicate's JSON branch was written to avoid. Byte prefilters first so
        # an ordinary form POST never reaches the parser.
        private def other_ct_graphql?(ct : String, body : Bytes) : Bool
          capped = body[0, {body.size, 256 * 1024}.min]
          return false unless Gori::MediaType.graphql_document?(ct) ||
                              (Gori::MediaType.essence(ct) == "application/x-www-form-urlencoded" &&
                              AsciiBytes.contains_ci?(capped, QUERY_PARAM))
          !Graphql.from_body(capped, ct).nil?
        end

        # Client-side framework/library fingerprints from the response BODY (headers rarely
        # name these). Each {marker, code, label, has_version}: has_version marks a pattern that
        # defines capture group 1 (a version we surface in evidence — a CVE aid and the scope
        # for prototype-pollution / clobbering findings). Info, and each doubles as a project
        # tech fact via FIXED_TECH_LABELS. Nuxt implies Vue and Next implies React by design —
        # both are reported when both markers are present.
        #
        # The markers are a list, any one of which is enough. React's and Vue's share no opening
        # literal, so as one alternation each they left PCRE nothing to skip on (7.3µs and 10.4µs
        # over an 18 KB page, 1.6µs and 1.4µs apart). The others do and stay one pattern; one with
        # a version must, since the version is read from its first match that has one.
        class_getter framework_markers : Array({Array(Regex), String, String, Bool}) do
          ([
            {[/\bdata-reactroot\b(?!\])/, /__REACT_DEVTOOLS_GLOBAL_HOOK__/, /-dom(?<=\breact-dom)(?:[.-][\w.]*)?\.js\b/], "tech_react", "React", false},
            {/\b__NEXT_DATA__\b|\/_next\/static\//, "tech_nextjs", "Next.js", false},
            {/\bwindow\.__NUXT__\b|\/_nuxt\//, "tech_nuxt", "Nuxt", false},
            {[/\bdata-v-[0-9a-f]{6,10}\b/, /\b__VUE__\b/, /\bVue\.createApp\b/], "tech_vue", "Vue", false},
            {/\bng-version\s*=\s*"([^"]+)"|"ng-version",\s*"(\d[^"]*)"|\bng-app\b(?!\])/, "tech_angular", "Angular", true},
            {/\bj(?:query(?:[-.](\d+\.\d+(?:\.\d+)?)(?:\.slim)?(?:\.min)?\.js\b|(?<![.\-]jquery)(?<!types\/jquery)(?:@(\d+\.\d+(?:\.\d+)?)(?![\w.-])|\/(\d+\.\d+(?:\.\d+)?)\/(?:dist\/)?jquery(?:\.slim)?(?:\.min)?\.js\b)|(?<=\/wp-includes\/js\/jquery\/jquery)(?:\.min)?\.js\?ver=(\d+\.\d+(?:\.\d+)?)|(?<=\/jquery)(?:\.slim)?(?:\.min)?\.js\b)|Query\.fn\.jquery\b)/, "tech_jquery", "jQuery", true},
            {/<meta\s+name="generator"\s+content="WordPress\s+(\d+\.\d+(?:\.\d+)?)"|\/wp-(?:content|includes)\//, "tech_wordpress", "WordPress", true},
          ] of {Regex | Array(Regex), String, String, Bool}).map do |(markers, code, label, has_version)|
            {(markers.is_a?(Regex) ? [markers] : markers).map { |re| Utf8.tolerant(re) }, code, label, has_version}
          end
        end

        class_getter wordpress_path : Regex { Utf8.tolerant(/\/wp-(?:content|includes)\//) }
        class_getter url_host : Regex { Utf8.tolerant(/\/\/([^\/"'\s<>(),\\]+)[^"'\s<>(),]*\z/) }

        # Only a WordPress says where its API is, or loads the scripts of one.
        class_getter wordpress_page : Regex { Utf8.tolerant(/https:\/\/api\.w\.org\/|\/wp-(?:includes\\?\/(?:js|css|blocks|fonts)|json)\\?\//) }

        # A page may show the pictures of a WordPress on another host, which made nothing of this one. Its own name
        # may stand anywhere in the address, as a CDN has it (`i0.wp.com/acme.com/…`, `cdn.acme.net`).
        private def own_wordpress?(ctx : Context, text : String) : Bool
          return true if Tech.wordpress_page.matches?(text)
          own = Active::LookAlike.base_domain(ctx.host.downcase).partition('.')[0]
          seen = 0
          text.scan(Tech.wordpress_path) do |m|
            return true if (seen += 1) > MAX_PATHS
            from = {m.byte_begin(0) - 200, 0}.max
            url = Tech.url_host.match(Utf8.text(text.to_slice[from, m.byte_begin(0) - from]).gsub("\\/", "/"))
            return true if url.nil? || url[0].downcase.includes?(own)
          end
          false
        end

        MAX_PATHS = 200

        private def check_frameworks(ctx : Context, acc : Array(Detection)) : Nil
          return unless ctx.html? || ctx.js?
          Tech.framework_markers.each do |(markers, code, label, has_version)|
            # The text is asked for behind the sieve: of a long script it is one more copy.
            next unless re = markers.find { |marker| ctx.sieve.may?(marker) && ctx.body_text.try { |body| marker.matches?(body) } }
            text = ctx.body_text || next
            ver = has_version ? version_in(text, re) : nil
            next if ver.nil? && code == "tech_wordpress" && !own_wordpress?(ctx, text)
            title = ver ? "#{label} #{ver}" : label
            acc << tech(ctx, code, title, ver)
          end
        end

        # The first hit may be a version-less alternative (WordPress prints its
        # `/wp-content/` stylesheets before the generator meta), so look past it for one.
        private def version_in(text : String, marker : Regex) : String?
          text.scan(marker) { |m| m.captures.compact.first?.try { |version| return version } }
          nil
        end

        # A Connect stream by either side's content type, or a unary call by the request's
        # `connect-protocol-version` — a plain `application/json` request is not one.
        private def connect?(ctx : Context, req_ct : String?, resp_ct : String?) : Bool
          Proxy::H2::Connect.streaming?(req_ct) || Proxy::H2::Connect.streaming?(resp_ct) ||
            !ctx.req.headers.get?("Connect-Protocol-Version").nil?
        end

        private def tech(ctx : Context, code : String, title : String, evidence : String? = nil) : Detection
          Detection.new(code, Category::TECH, ctx.host, ctx.url, title, Store::Severity::Info, evidence, ctx.fid)
        end
      end
    end
  end
end
