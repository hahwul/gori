require "json"
require "../../raw_json"
require "./rule"
require "../../utf8"
require "../../ascii_bytes"
require "../../proxy/h2/grpc"
require "../../sse"

module Gori
  module Probe
    module Passive
      # Technology / protocol fingerprints (category "tech", Info). These also feed the
      # project's "representative technologies" summary. Runs on every flow (not response-gated):
      # several signals live on the request side or on a 101 upgrade.
      class Tech < Rule
        # Lowercase needles for the allocation-free byte gates in graphql? (AsciiBytes.contains_ci?
        # requires an already-lowercase needle). Held as constants so the slices are built once
        # for the process, not per flow.
        private GRAPHQL_PATH = "/graphql".to_slice
        private JSON_CT      = "json".to_slice
        private QUERY_KEY    = %("query").to_slice
        # The two request families the JSON gate below excludes by construction, and which a
        # GraphQL API accepts just as happily: the raw-document / `+json` content-types, and a
        # `query=…` urlencoded body. Both are what a JSON-content-type filter is bypassed with,
        # so the endpoint least likely to be fingerprinted was the one being attacked.
        private GRAPHQL_CT  = "graphql".to_slice
        private FORM_CT     = "x-www-form-urlencoded".to_slice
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
          if (pb = r.headers.get?("X-Powered-By")) && !pb.blank?
            acc << tech(ctx, "tech_powered_by", "X-Powered-By: #{pb.strip}", pb.strip)
          end
          FRAMEWORK_HEADERS.each do |header, code|
            if (v = r.headers.get?(header)) && !v.blank?
              acc << tech(ctx, code, "#{header}: #{v.strip}", v.strip)
            end
          end
        end

        # GraphQL is identified by the path, or by a JSON request body whose `query` field is a
        # STRING holding a GraphQL document. Requiring a string value keeps Elasticsearch /
        # OpenSearch query DSL bodies (where `query` is an OBJECT) out of the match.
        private def graphql?(ctx : Context, req_ct : String?) : Bool
          # Byte scans over the borrowed slices (String#to_slice is a view): the target can carry
          # a multi-KB query string, and downcasing it — plus the Content-Type — allocated a full
          # copy of each on every flow just to run two case-insensitive substring tests.
          return true if AsciiBytes.contains_ci?(ctx.req.target.to_slice, GRAPHQL_PATH)
          ct = req_ct || return false
          body = ctx.detail.request_body
          return false unless body
          return other_ct_graphql?(ct, body) unless AsciiBytes.contains_ci?(ct.to_slice, JSON_CT)
          # 8 KB truncated mid-JSON on real GraphQL requests (a sizeable `variables` object),
          # which then fails JSON.parse and mis-classified them as non-GraphQL; allow up to 256 KB.
          capped = body[0, {body.size, 256 * 1024}.min]
          # A GraphQL request body always carries a top-level `"query"` key; a cheap substring
          # check lets the overwhelming majority of non-GraphQL JSON POSTs skip the full
          # JSON.parse (a tree build over ≤256 KB) on the shared passive-scan fiber. Conservative:
          # a `"query"` appearing only inside a value still parses, then the as_h?/as_s? guards reject.
          #
          # Scan the RAW BYTES, before materialising `text`. The gate was already here, but it ran
          # against a String that had just been copied+scrubbed out of those same ≤256 KB — so an
          # ordinary JSON API POST still paid a full-body copy and a UTF-8 validation pass to be
          # told "not GraphQL". Gating first makes the common case allocation-free. Byte-scanning
          # is case-insensitive where `includes?` was exact, which only ever opens the gate wider
          # (scrub cannot create or destroy an ASCII `"query"`), and the as_h?/as_s? guards below
          # still decide the outcome — so no detection is lost.
          return false unless AsciiBytes.contains_ci?(capped, QUERY_KEY)
          text = Utf8.text(capped)
          q = begin
            RawJson.parse(text).as_h?.try(&.["query"]?).try(&.as_s?) # numbers of any size (#1200)
          rescue JSON::ParseException
            nil
          end
          return false unless q
          doc = q.lstrip
          doc.starts_with?('{') || doc.starts_with?("query") || doc.starts_with?("mutation") ||
            doc.starts_with?("subscription") || doc.starts_with?("fragment")
        end

        # The non-JSON GraphQL request families, decided by `Gori::Graphql` rather than by a
        # second hand-rolled shape check — it already knows every shape a real API exposes, and
        # a fingerprint that disagreed with the decoded pane about what GraphQL is would be the
        # same drift this predicate's JSON branch was written to avoid. Byte prefilters first so
        # an ordinary form POST never reaches the parser.
        private def other_ct_graphql?(ct : String, body : Bytes) : Bool
          ctb = ct.to_slice
          capped = body[0, {body.size, 256 * 1024}.min]
          return false unless AsciiBytes.contains_ci?(ctb, GRAPHQL_CT) ||
                              (AsciiBytes.contains_ci?(ctb, FORM_CT) &&
                              AsciiBytes.contains_ci?(capped, QUERY_PARAM))
          !Graphql.from_body(capped, ct).nil?
        end

        # Client-side framework/library fingerprints from the response BODY (headers rarely
        # name these). Each {marker, code, label, has_version}: has_version marks a pattern that
        # defines capture group 1 (a version we surface in evidence — a CVE aid and the scope
        # for prototype-pollution / clobbering findings). Info, and each doubles as a project
        # tech fact via FIXED_TECH_LABELS. Nuxt implies Vue and Next implies React by design —
        # both are reported when both markers are present.
        class_getter framework_markers : Array({Regex, String, String, Bool}) do
          ([
            {/\bdata-reactroot\b|__REACT_DEVTOOLS_GLOBAL_HOOK__|\breact-dom(?:[.-][\w.]*)?\.js\b/, "tech_react", "React", false},
            {/\b__NEXT_DATA__\b|\/_next\/static\//, "tech_nextjs", "Next.js", false},
            {/\bwindow\.__NUXT__\b|\/_nuxt\//, "tech_nuxt", "Nuxt", false},
            {/\bdata-v-[0-9a-f]{6,10}\b|\b__VUE__\b|\bVue\.createApp\b/, "tech_vue", "Vue", false},
            {/\bng-version\s*=\s*"([^"]+)"|\bng-app\b|\[ng-version\]/, "tech_angular", "Angular", true},
            {/\bjquery[-.](\d+\.\d+(?:\.\d+)?)(?:\.min)?\.js\b|\bjQuery\.fn\.jquery\b|\/jquery(?:\.min)?\.js\b/, "tech_jquery", "jQuery", true},
            {/<meta\s+name="generator"\s+content="WordPress\s+(\d+\.\d+(?:\.\d+)?)"|\/wp-(?:content|includes)\//, "tech_wordpress", "WordPress", true},
          ] of {Regex, String, String, Bool}).map { |(re, code, label, has_version)| {Utf8.tolerant(re), code, label, has_version} }
        end

        private def check_frameworks(ctx : Context, acc : Array(Detection)) : Nil
          return unless ctx.html? || ctx.js?
          text = ctx.body_text
          return if text.nil? || text.empty?
          Tech.framework_markers.each do |(re, code, label, has_version)|
            next unless m = re.match(text)
            ver = has_version ? m[1]? : nil
            # The first hit may be a version-less alternative (WordPress prints its
            # `/wp-content/` stylesheets before the generator meta), so look further for one.
            text.scan(re) { |mm| break ver = mm[1] if mm[1]? } if has_version && ver.nil?
            title = ver ? "#{label} #{ver}" : label
            acc << tech(ctx, code, title, ver)
          end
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
