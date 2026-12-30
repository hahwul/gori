require "./types"
require "./evidence"
require "../../json_spans"
require "../../proxy/codec/body"
require "../../proxy/codec/content_decode"

module Gori
  module Probe
    module Active
      # The active complement of the passive `api_docs_exposed` spec check. That rule sees a spec
      # only when someone already fetched it; this asks every origin once for the paths the
      # common generators serve by default (Swashbuckle, springdoc, springfox, FastAPI and friends).
      #
      # A hit is the document itself: a 2xx whose decoded body is one JSON object with a
      # top-level `openapi` (3.x) or `swagger` (2.x) version string and a top-level `paths`
      # object. Nothing that merely mentions either word qualifies, nor does a nested copy, an
      # HTML page, a redirect to a login, a top level cut short, or one wider than any spec
      # (MAX_TOP_LEVEL). The whole decoded top level is read, not a capped prefix, because a
      # generator that sorts keys (kin-openapi marshals through a map) puts a large `components`
      # ahead of `openapi`; values below it are stepped over, not validated. A UTF-8 BOM is skipped.
      # A random `.json` path goes first: when it answers with a spec too, the origin serves one
      # for every path and nothing is reported.
      #
      # Hits fold into `api_docs_exposed` with the passive rule's label and severity, so an
      # active confirmation lands on the passive row rather than beside it.
      #
      # Like `exposed_files_active`, the paths sit at the origin root, so they can fall outside a
      # path-prefix scope include: the capture put the origin in scope, and only the Sandbox or an
      # explicit exclude (`Outbound#sweep_block`, judged on the probe's own target) stops them.
      # Anonymous GET (`anonymous_get`), never the captured method, body, credentials or Accept,
      # so any well-formed capture seeds it (`origin_seed?`): a POST-only GraphQL or RPC host is
      # asked too.
      #
      # Known misses: a YAML spec (the passive rule reads JSON only, so there is nothing to fold
      # into), a spec under any other path, one behind authentication, and one larger than the
      # sender's 8 MiB read ceiling, which arrives incomplete.
      class ApiDocsActive < Rule
        PATHS = ["/openapi.json", "/swagger.json", "/v3/api-docs", "/v2/api-docs", "/swagger/v1/swagger.json",
                 "/openapi/v1.json", "/api-json", "/swagger/doc.json"]

        def info : RuleInfo
          RuleInfo.new("api_docs_active", "API documentation exposed (active)",
            "Requests eight well-known OpenAPI/Swagger spec paths once per origin; confirms each by the " \
            "document's top-level version key and paths object against a random-path control.",
            Category::INFOLEAK)
        end

        def origin_wide? : Bool
          true
        end

        def requests_per_flow : Range(Int32, Int32)
          1..PATHS.size + 1
        end

        # A control that never came, or that is a spec itself, drops every hit. So does one that is
        # redirected with its path (`sent_along?`).
        def stop_after?(plan : Plan, results : Array(Repeater::Result)) : Bool
          results.size == 1 && (!Evidence.complete?(results[0]) || spec?(results[0]) || sent_along?(results[0], plan.params[0].name))
        end

        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          origin_seed?(detail) ? key_string(detail) : nil
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          return nil unless origin_seed?(detail)
          control = "/gori-#{Random::Secure.hex(8)}.json"
          followups = PATHS.map { |p| anonymous_get(detail.request_head, p) }
          Plan.new(anonymous_get(detail.request_head, control), [Param.new("path", control, "")], key_string(detail), followups)
        end

        # [control, one per PATHS entry].
        def detections_all(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          control = results[0]?
          return [] of Detection unless control && Evidence.complete?(control)
          return [] of Detection if spec?(control)
          base = origin_url(detail.row.url)
          out = [] of Detection
          PATHS.each_with_index do |path, i|
            r = results[i + 1]?
            next unless r && spec?(r)
            out << Detection.new("api_docs_exposed", Category::INFOLEAK, detail.row.host, base + path,
              "API documentation or schema exposed", Store::Severity::Low, "OpenAPI/Swagger specification", detail.row.id,
              leg: i + 1)
          end
          out
        rescue
          [] of Detection
        end

        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          detections_all(plan, [result], detail)
        end

        private def key_string(detail : Store::FlowDetail) : String
          row = detail.row
          "#{info.id}|#{row.scheme}://#{row.host}:#{row.port}"
        end

        # A real spec has about a dozen top-level fields (openapi, info, servers, paths,
        # components, tags, x-… extensions); a top level wider than this is not one.
        MAX_TOP_LEVEL = 64
        BOM           = Bytes[0xEF, 0xBB, 0xBF]

        # One byte pass over at most the sender's 8 MiB read ceiling per 2xx answer, one for
        # each path and the control, reading only the top level (`JsonSpans.shallow_members`).
        private def spec?(result : Repeater::Result) : Bool
          return false unless Evidence.complete?(result) && (200..299).includes?(probe_status(result))
          decoded, _ = Proxy::Codec::ContentDecode.decode(result.head, result.body, Proxy::Codec::Body::CAPTURE_READ_MAX)
          bytes = decoded || result.body || return false
          bytes = bytes[BOM.size..] if bytes.size >= BOM.size && bytes[0, BOM.size] == BOM
          members = JsonSpans.shallow_members(bytes, MAX_TOP_LEVEL) || return false
          version = paths = false
          members.each do |(key, from, to)|
            case String.new(key)
            when "openapi" then version ||= string_starting?(bytes, from, to, '3')
            when "swagger" then version ||= string_starting?(bytes, from, to, '2')
            when "paths"   then paths ||= bytes[from] == '{'.ord
            end
          end
          version && paths
        end

        private def string_starting?(bytes : Bytes, from : Int32, to : Int32, major : Char) : Bool
          bytes[from] == '"'.ord && to - from > 2 && bytes[from + 1] == major.ord
        end
      end
    end
  end
end
