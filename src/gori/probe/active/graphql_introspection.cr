require "json"
require "../../raw_json"
require "../../utf8"
require "./types"
require "./evidence"
require "./cross_site"
require "../../ascii_bytes"
require "../../miner/inject"
require "../../fuzz/content_length"
require "../../proxy/codec/http1"
require "../../proxy/codec/content_decode"

module Gori
  module Probe
    module Active
      # Active GraphQL introspection probe. The passive `graphql_introspection` rule can only flag
      # introspection the browser already triggered; this ACTIVELY asks a GraphQL endpoint for its
      # schema, catching servers that leave introspection enabled even though nothing on the page
      # ever queried it. It folds into the SAME `{code, host}` issue as the passive rule (shared
      # code `graphql_introspection`, category INFOLEAK), so an active confirmation upgrades — rather
      # than duplicates — a passive suspicion.
      #
      # DELIBERATE SAFE_METHODS EXCEPTION. The active scan is GET/HEAD-only by default because
      # re-sending a captured POST could replay a mutation. This rule may send a POST anyway — BUT it
      # NEVER replays the captured body: it substitutes a fixed, side-effect-free introspection query
      # (`{__schema{queryType{name}}}`), so the concrete hazard SAFE_METHODS guards against (a real
      # server-side mutation) does not apply. The probe method MIRRORS the captured one — a captured
      # GET graphql endpoint is probed with GET, a captured GraphQL POST with POST — so a POST-only
      # server (the common production shape) is still covered by the automatic scan. A GET that is
      # refused, or answered with the explorer page, is followed by the same POST. This mirrors the
      # sanctioned AGGRESSIVE-mode auto-unsafe override: a reasoned, documented exception, not a
      # blanket one.
      #
      # Gated to keep it quiet and low-FP: only GraphQL endpoints (a `/graphql` or `/gql` path, or a
      # captured body that is a GraphQL request, by the same predicate as Passive::Tech), and confirmation is the binary `"__schema":{` anchor (a query echo, where
      # `__schema` is unquoted, never matches). A server with introspection disabled answers with an
      # error and is never flagged.
      class GraphqlIntrospection < Rule
        def info : RuleInfo
          RuleInfo.new("graphql_introspection_active", "GraphQL introspection (active)",
            "Sends an introspection query to a GraphQL endpoint and confirms the schema is exposed.",
            Category::INFOLEAK)
        end

        # Lowercase byte needles for the allocation-free gate.
        JSON_CT = "json".to_slice
        # The two request families the JSON gate excludes and a GraphQL API still accepts: the
        # raw-document / `+json` content-types, and a `query=…` urlencoded body. Same widening
        # as `Passive::Tech#graphql?` — the two predicates are deliberately the same predicate.
        GRAPHQL_CT  = "graphql".to_slice
        FORM_CT     = "x-www-form-urlencoded".to_slice
        QUERY_PARAM = "query=".to_slice

        # The minimal introspection document, as a GET query value (URL-encoded braces) and a POST
        # JSON body. `{__schema{queryType{name}}}` — enough to force the `"__schema":{` result
        # envelope while staying tiny and read-only.
        INTROSPECTION_GET_QUERY = "%7B__schema%7BqueryType%7Bname%7D%7D%7D"
        INTROSPECTION_POST_BODY = %({"query":"{__schema{queryType{name}}}"})

        # The introspection RESULT anchor — a QUOTED `"__schema"` key opening an object, the shape
        # of `{"data":{"__schema":{…}}}`. Mirrors Passive::GraphqlIntrospection.introspection_result
        # (kept local so the active rule stays self-contained): it rejects a mere query echo (there
        # `__schema` is unquoted) and sits at the body start, surviving the 64 KiB cap.
        INTROSPECTION_RESULT = /"__schema"\s*:\s*\{/

        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          g = gate(detail, opts) || return nil
          key_string(detail, g[0], g[1])
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          g = gate(detail, opts) || return nil
          probe_method, path = g
          post = GraphqlIntrospection.post(detail.request_head, path, INTROSPECTION_POST_BODY)
          key = key_string(detail, probe_method, path)
          return Plan.new(post, [] of Param, key) if probe_method == "POST"
          Plan.new(build_get(detail.request_head, path), [] of Param, key, [post])
        end

        def requests_per_flow : Range(Int32, Int32)
          1..2
        end

        # No POST after a GET that was answered as GraphQL answers, or that was refused for who asked.
        def stop_after?(plan : Plan, results : Array(Repeater::Result)) : Bool
          first = results.first
          !Evidence.answered?(first) || probe_status(first).in?(401, 403) || graphql_answer?(first)
        end

        # A `data` or `errors` envelope under a status that speaks of the query, which `405` does not, and
        # whose text speaks of it too: gqlgen answers a GET that it was not set up for with
        # `{"errors":[{"message":"transport not supported"}],"data":null}`.
        private def graphql_answer?(result : Repeater::Result) : Bool
          return false unless probe_status(result) == 400 || (200..299).includes?(probe_status(result))
          text = decoded_text(result)
          ENVELOPE.matches?(text) && ANSWERED.matches?(text)
        end

        ENVELOPE = Utf8.tolerant(/\A\s*\{\s*"(?:data|errors|extensions)"\s*:/)
        ANSWERED = Utf8.tolerant(/"data"\s*:\s*\{|__schema|introspect/i)

        def detections_all(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          results.each_with_index do |result, i|
            found = detections(plan, result, detail)
            return found.map(&.copy_with(leg: i)) unless found.empty?
          end
          [] of Detection
        end

        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          return [] of Detection unless result.ok?
          return [] of Detection unless (200..299).includes?(probe_status(result))
          return [] of Detection unless introspection_response?(result)
          [Detection.new("graphql_introspection", Category::INFOLEAK, detail.row.host, detail.row.url,
            "GraphQL introspection enabled (confirmed by probe)", Store::Severity::Medium,
            "confirmed by probe", detail.row.id)]
        rescue
          [] of Detection
        end

        # A 2xx JSON-ish (some servers label it application/graphql-response+json) body carrying the
        # `"__schema":{` result envelope. An unknown content type is allowed. A page or a text is not, unless it
        # is the envelope and nothing else: a handler that sets no type gets one that its server guessed.
        private def introspection_response?(result : Repeater::Result) : Bool
          ct = response_content_type(result)
          bytes = decoded_body(result.head, result.body)
          return false unless bytes
          return false unless ct.empty? || Gori::MediaType.json_document?(ct) || (ct.starts_with?("text/") && ENVELOPE.matches?(Utf8.text(bytes)))
          # `Utf8.text` rather than `String#scrub` — same repair, but a valid body (which a JSON
          # introspection result always is) skips the character walk. See `Gori::Utf8`.
          INTROSPECTION_RESULT.matches?(Utf8.text(bytes))
        end

        # The shared gate both `plan` and `dedup_key` funnel through, returning {probe_method,
        # path-without-query} or nil. `probe_method` mirrors the captured method: POST stays POST
        # (the documented read-only exception), GET/HEAD become GET (HEAD returns no body to scan).
        private def gate(detail : Store::FlowDetail, opts : Options) : {String, String}?
          method, target, malformed = Proxy::Codec::Http1.parse_request_line(detail.request_head)
          return nil if malformed
          mu = method.upcase
          return nil unless mu == "GET" || mu == "HEAD" || mu == "POST"
          return nil unless GraphqlIntrospection.endpoint?(detail, target)
          probe_method = mu == "POST" ? "POST" : "GET"
          {probe_method, path_only(Active.origin_form(target))}
        end

        # rule + host:PORT + probe-METHOD + path (no query — introspection is per-endpoint). Keying on
        # the PROBE method folds a HEAD and a GET graphql endpoint into one GET probe while keeping a
        # POST endpoint distinct.
        private def key_string(detail : Store::FlowDetail, probe_method : String, path : String) : String
          "graphql_introspection|#{detail.row.host}:#{detail.row.port}|#{probe_method}|#{path}#{"|user" if CrossSite.signed_in?(detail)}"
        end

        # A GraphQL endpoint: a `/graphql` or `/gql` path, or a captured request body that is a
        # GraphQL request (`Gori::Graphql`, as in Passive::Tech). Cheap path check first, so the
        # common `/graphql` case never parses the body.
        def self.endpoint?(detail : Store::FlowDetail, target : String) : Bool
          Graphql.endpoint_path?(target) || graphql_body?(detail)
        end

        # A captured request body that is one GraphQL operation, a batch of them or a persisted
        # query. Cheap byte prefilters before any parse.
        private def self.graphql_body?(detail : Store::FlowDetail) : Bool
          body = detail.request_body
          return false if body.nil? || body.empty?
          req = Proxy::Codec::Http1.parse_request_head(detail.request_head)
          ct = req.headers.get?("Content-Type")
          return false unless ct
          capped = body[0, {body.size, 256 * 1024}.min]
          # The non-JSON families are decided by `Gori::Graphql` — it already knows every shape
          # a real API exposes, and a second hand-rolled check here would be one more place for
          # the answer to drift from the decoded pane's.
          ctb = ct.to_slice
          unless AsciiBytes.contains_ci?(ctb, JSON_CT)
            return false unless AsciiBytes.contains_ci?(ctb, GRAPHQL_CT) ||
                                (AsciiBytes.contains_ci?(ctb, FORM_CT) &&
                                AsciiBytes.contains_ci?(capped, QUERY_PARAM))
            return !Graphql.from_body(capped, ct).nil?
          end
          Graphql.json_request?(capped)
        end

        # GET <path>?query=<introspection> — drop any body-framing headers (this probe carries none),
        # normalize to origin-form. HEAD collapses to GET here (we need the response body).
        private def build_get(head : Bytes, path : String) : Bytes
          hbytes, _, eol = Miner::Inject.split(head)
          lines = String.new(hbytes).split(eol)
          return head if lines.empty?
          version = GraphqlIntrospection.request_version(lines[0])
          kept = ["GET #{path}?query=#{INTROSPECTION_GET_QUERY} #{version}"]
          lines[1..].each do |l|
            kept << l unless GraphqlIntrospection.body_framing_header?(l)
          end
          # Apollo Server refuses a GET it takes for a cross-site form (no JSON content type, no
          # such header) before it looks at the query, which read as introspection being off.
          kept << "Apollo-Require-Preflight: true"
          kept << (GraphqlIntrospection.accept(lines) || ACCEPT)
          io = IO::Memory.new
          io << kept.join(eol) << eol << eol
          Fuzz::ContentLength.sync(io.to_slice, false)
        end

        # POST <path> with a fixed JSON `body` and a normalized Content-Type; Content-Length is
        # resynced to the new body. NEVER carries the captured body (see the class comment).
        # Drops the captured Transfer-Encoding too: a chunked source request would otherwise keep
        # `Transfer-Encoding: chunked` while we write a flat body (ContentLength.sync no-ops on chunked),
        # producing an unframed probe the origin misparses.
        def self.post(head : Bytes, path : String, body : String) : Bytes
          hbytes, _, eol = Miner::Inject.split(head)
          lines = String.new(hbytes).split(eol)
          return head if lines.empty?
          version = request_version(lines[0])
          kept = ["POST #{path} #{version}"]
          lines[1..].each do |l|
            kept << l unless body_framing_header?(l)
          end
          kept.insert_all(1, ["Content-Type: application/json", accept(lines) || ACCEPT])
          io = IO::Memory.new
          io << kept.join(eol) << eol << eol
          io << body
          Fuzz::ContentLength.sync(io.to_slice, true)
        end

        def self.request_version(request_line : String) : String
          parts = request_line.split(' ')
          parts.size == 3 ? parts[2] : "HTTP/1.1"
        end

        # A browser that opened the endpoint asks for HTML, and a server then answers with its
        # explorer page, or refuses.
        ACCEPT = "Accept: application/graphql-response+json, application/json;q=0.9"

        # The captured `Accept` line of a client that is no browser page: an API may insist on its own type.
        def self.accept(lines : Array(String)) : String?
          line = lines.find { |l| l.partition(':')[0].strip.compare("accept", case_insensitive: true) == 0 }
          line unless line.nil? || line.downcase.includes?("text/html")
        end

        # Content-Length / Content-Type / Transfer-Encoding / Content-Encoding: the framing headers this
        # rule sets or drops itself; keeping a captured one would misframe the fixed probe body, which
        # is not compressed either. And Accept, and the handshake of a subscription's WebSocket.
        def self.body_framing_header?(line : String) : Bool
          return false unless c = line.index(':')
          name = line[0...c].strip.downcase
          return line.downcase.includes?("upgrade") if name == "connection"
          name.starts_with?("sec-websocket-") ||
            name.in?("content-length", "content-type", "transfer-encoding", "content-encoding", "accept", "upgrade")
        end
      end
    end
  end
end
