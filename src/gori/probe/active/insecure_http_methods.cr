require "./types"
require "./evidence"
require "../../static_asset"
require "../../miner/types"
require "../../miner/inject"
require "../../proxy/codec/http1"

module Gori
  module Probe
    module Active
      # Active insecure-HTTP-methods probe. Two long-standing server misconfigurations:
      #   * TRACE enabled — the classic Cross-Site Tracing (XST) primitive: TRACE echoes the request
      #     (headers, cookies) back in the response body, so script that can force a TRACE reads
      #     headers a victim's browser would otherwise keep from it.
      #   * OPTIONS advertising write / otherwise-dangerous verbs (PUT, DELETE, CONNECT, PATCH,
      #     TRACE) in its Allow list — a signpost for an unlocked WebDAV / upload surface. A REST
      #     resource lists PUT, PATCH and DELETE by design, so those alone are Info; next to a
      #     WebDAV verb, or with CONNECT or TRACE, the list is Low.
      #
      # The rule sends ONLY OPTIONS and TRACE — both safe, idempotent, body-less — so it never
      # mutates state regardless of the captured method, and runs by default. It self-attributes the
      # TRACE finding with a random header the request carries and the server echoes back, so a
      # static page that merely contains the word "TRACE" cannot false-fire. Deduped per (host,
      # PATH): TRACE is server-wide, but the OPTIONS Allow list is per-resource — a write surface
      # like /api/upload advertising PUT/DELETE would be missed if only one path per host were
      # probed — so each captured path is checked once, `/users/1` and `/users/2` as one, and so
      # are the static files of one directory and the paths in it that were not found.
      class InsecureHttpMethods < Rule
        # A random header the TRACE request carries; a reflecting server echoes it into the body,
        # proving the echo is OURS.
        TRACE_HEADER = "X-Gori-Trace"

        TRACE_ECHO = /^TRACE \S+ HTTP\/\d/m

        # Methods whose presence in an Allow / Public list is worth reporting.
        DANGEROUS = %w[PUT DELETE CONNECT PATCH TRACE]
        # The ones a REST resource supports by design.
        REST = %w[PUT DELETE PATCH]
        # A file server open to writes lists these too; a REST resource never does.
        WEBDAV = %w[PROPFIND PROPPATCH MKCOL COPY MOVE LOCK]

        def info : RuleInfo
          RuleInfo.new("insecure_http_methods", "Insecure HTTP methods",
            "Sends OPTIONS and TRACE to flag Cross-Site Tracing (TRACE) and dangerous methods " \
            "advertised in the Allow header.",
            Category::ACTIVE)
        end

        # OPTIONS probe + TRACE probe.
        def requests_per_flow : Range(Int32, Int32)
          2..2
        end

        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          _, target, malformed = Proxy::Codec::Http1.parse_request_line(detail.request_head)
          return nil if malformed
          key_string(detail, target)
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          _, target, malformed = Proxy::Codec::Http1.parse_request_line(detail.request_head)
          return nil if malformed
          canary = Miner::Canary.fresh
          options_req = rebuild(detail.request_head, "OPTIONS", nil)
          trace_req = rebuild(detail.request_head, "TRACE", canary)
          # The TRACE canary rides a Param so detections_all can read it back positionally; the
          # location "trace" is a label, not an injection surface.
          Plan.new(options_req, [Param.new("trace", "trace", canary, minted: true)], key_string(detail, target), [trace_req])
        end

        # One file of a kind stands for its directory: the web server that hands `/js/a.js` out allows
        # on `/js/b.js` what it allows there, and a page load brings dozens. So does one path that was not
        # found, of which a crawl or a word list leaves hundreds: what a server would let a client create
        # there is a setting of the directory. A route that only takes another method answers a GET with 404
        # as well, so its `Allow` is missed behind such a path; not where that method was captured.
        private def key_string(detail : Store::FlowDetail, target : String) : String
          path = path_only(Active.origin_form(target))
          if detail.row.status == 404 && detail.row.method.in?("GET", "HEAD")
            path = "#{path.rpartition('/')[0]}/*"
          elsif static_file?(detail)
            path = "#{path.rpartition('/')[0]}/*.#{StaticAsset.extension(target)}"
          end
          "insecure_http_methods|#{detail.row.host}:#{detail.row.port}|#{fold_ids(path)}"
        end

        # results = [OPTIONS, TRACE]. Up to two independent detections.
        def detections_all(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          acc = [] of Detection
          if (opt = results[0]?) && opt.ok?
            listed = advertised(opt)
            dangerous = DANGEROUS & listed
            # The other leg asked: a complete answer that does not echo says TRACE is off.
            dangerous.delete("TRACE") if (tr = results[1]?) && Evidence.answered?(tr) &&
                                         !trace_reflected?(tr, plan.params.first?.try(&.canary))
            unless dangerous.empty?
              acc << methods_detection(dangerous, rest: (dangerous - REST).empty? && (listed & WEBDAV).empty?, detail: detail)
            end
          end
          if (tr = results[1]?) && tr.ok? && trace_reflected?(tr, plan.params.first?.try(&.canary))
            acc << Detection.new("trace_enabled", Category::ACTIVE, detail.row.host, detail.row.url,
              "HTTP TRACE enabled (Cross-Site Tracing)", Store::Severity::Medium,
              "TRACE echoed the request", detail.row.id, leg: 1)
          end
          acc
        rescue
          [] of Detection
        end

        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          detections_all(plan, [result], detail)
        end

        private def methods_detection(methods : Array(String), rest : Bool, detail : Store::FlowDetail) : Detection
          Detection.new("dangerous_methods_allowed", Category::ACTIVE, detail.row.host, detail.row.url,
            rest ? "HTTP write methods advertised" : "Dangerous HTTP methods advertised",
            rest ? Store::Severity::Info : Store::Severity::Low,
            "Allow: #{methods.join(", ")}"[0, 120], detail.row.id)
        end

        # The methods listed in the response's Allow / Public headers, upcased.
        private def advertised(result : Repeater::Result) : Array(String)
          resp = result.response || Proxy::Codec::Http1.parse_response_head(result.head)
          listed = (resp.headers.get_all("Allow") + resp.headers.get_all("Public")).join(",")
          listed.upcase.split(',').map(&.strip).reject(&.empty?)
        rescue
          [] of String
        end

        # A 2xx TRACE response whose body echoes our canary header proves TRACE is enabled (XST).
        # The echo must be the request MESSAGE (RFC 9110 §9.3.8), so its request line too: an app
        # that answers every method and prints the request's headers in JSON is not running TRACE.
        private def trace_reflected?(result : Repeater::Result, canary : String?) : Bool
          return false unless canary
          status = (result.response || Proxy::Codec::Http1.parse_response_head(result.head)).status
          return false unless (200..299).includes?(status)
          body = result.body
          return false unless body && !body.empty?
          text = String.new(body)
          text.includes?(canary) && TRACE_ECHO.matches?(text.scrub)
        rescue
          false
        end

        # Rebuild the captured request as `method_up` on the origin-form path, body dropped (so no
        # Content-Length / Transfer-Encoding is sent), optionally adding the TRACE reflection canary.
        private def rebuild(head : Bytes, method_up : String, canary : String?) : Bytes
          hbytes, _, eol = Miner::Inject.split(head)
          lines = String.new(hbytes).split(eol)
          out = [] of String
          lines.each_with_index do |l, i|
            if i == 0
              rl = l.split(' ')
              out << (rl.size == 3 ? "#{method_up} #{Active.origin_form(rl[1])} #{rl[2]}" : l)
              next
            end
            next if drop_header?(l) # no body is sent
            out << l
          end
          out << "#{TRACE_HEADER}: #{canary}" if canary
          io = IO::Memory.new
          io << out.join(eol) << eol << eol
          io.to_slice
        end

        private def drop_header?(line : String) : Bool
          c = line.index(':') || return false
          name = line[0...c].strip.downcase
          name == "content-length" || name == "transfer-encoding"
        end
      end
    end
  end
end
