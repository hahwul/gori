require "./types"
require "./evidence"
require "../passive/exposed_config"
require "../passive/ops_endpoint"
require "../../proxy/codec/http1"

module Gori
  module Probe
    module Active
      # The active complement of the passive `exposed_config` rule. That rule reads artifacts
      # someone already fetched; Discover finds them only when the operator runs a wordlist. This
      # asks every origin once, automatically, for a short fixed list of the deployment leftovers
      # that are most often the shortest path to credentials.
      #
      # Each path is accepted only on ITS OWN structural signature (the passive rule's patterns,
      # which a page merely discussing the artifact does not carry), on a 2xx. What else could put
      # that signature in the response: a catch-all origin that answers every path with the same
      # page. The first request is a random path that cannot exist; when it carries any signature,
      # the origin is not telling files apart and every hit is dropped.
      #
      # Findings fold into the passive rule's `exposed_config` issue (the `graphql_introspection`
      # pattern), so an active confirmation joins the passive one instead of duplicating it. The
      # operations endpoints (`server-status`, `/metrics`, `/actuator`, `/debug/pprof/`) are
      # confirmed by the passive `ops_endpoint_exposed` formats and fold into that issue instead.
      # Only index pages are asked for: never a heap dump or a CPU profile, which make the target
      # do real work and can run to hundreds of megabytes.
      #
      # It sends an anonymous GET (`anonymous_get`: Host, User-Agent and `Accept: */*`, no body)
      # for paths the capture never asked for, so the finding is "readable without credentials"
      # and the captured method, body and framing never ride along. Any well-formed capture
      # therefore seeds it, a POST-only origin included. One probe set per origin.
      class ExposedFiles < Rule
        private alias Ops = Passive::OpsEndpoint

        # `ops`: the endpoint format that confirms the path, for an operations endpoint.
        record Target, path : String, label : String, ops : Ops::Kind? = nil

        TARGETS = [
          Target.new("/.git/config", ".git/config"),
          Target.new("/.env", ".env file"),
          Target.new("/.DS_Store", ".DS_Store"),
          Target.new("/server-status", Ops::APACHE.label, Ops::APACHE),
          Target.new("/actuator/env", "Spring actuator env"),
          Target.new("/.htpasswd", ".htpasswd credentials"),
          Target.new("/phpinfo.php", "phpinfo() output"),
          Target.new("/metrics", Ops::PROMETHEUS.label, Ops::PROMETHEUS),
          Target.new("/actuator", Ops::ACTUATOR.label, Ops::ACTUATOR),
          Target.new("/debug/pprof/", Ops::PPROF.label, Ops::PPROF),
        ]

        # The one artifact neither passive rule has a signature for: `.DS_Store` opens with its
        # Bud1 buddy-allocator magic.
        DS_STORE_MAGIC = Bytes[0, 0, 0, 1, 0x42, 0x75, 0x64, 0x31]

        def info : RuleInfo
          RuleInfo.new("exposed_files_active", "Exposed configuration files (active)",
            "Requests a short list of leftover files (.git/config, .env, .DS_Store, server-status, " \
            "actuator/env, .htpasswd, phpinfo, metrics, actuator, debug/pprof) once per origin; " \
            "confirms each by its own signature against a random-path control.",
            Category::INFOLEAK)
        end

        def requests_per_flow : Range(Int32, Int32)
          n = TARGETS.size + 1
          n..n
        end

        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          origin_seed?(detail) ? key_string(detail) : nil
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          return nil unless origin_seed?(detail)
          control = "/gori-#{Random::Secure.hex(8)}.txt"
          followups = TARGETS.map { |t| anonymous_get(detail.request_head, t.path) }
          Plan.new(anonymous_get(detail.request_head, control), [Param.new("path", control, "")], key_string(detail), followups)
        end

        # [control, one per TARGETS entry].
        def detections_all(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          control = results[0]?
          return [] of Detection unless control && Evidence.complete?(control)
          control_body = body(control)
          return [] of Detection if served?(control) && TARGETS.any? { |t| matches?(t, control, control_body) }
          base = origin_url(detail.row.url)
          out = [] of Detection
          TARGETS.each_with_index do |t, i|
            r = results[i + 1]?
            next unless r && Evidence.complete?(r) && served?(r)
            next unless matches?(t, r, body(r))
            out << if kind = t.ops
              Detection.new("ops_endpoint_exposed", Category::INFOLEAK, detail.row.host, base + t.path,
                Ops::TITLE, kind.severity, t.label, detail.row.id)
            else
              Detection.new("exposed_config", Category::INFOLEAK, detail.row.host, base + t.path,
                "Server configuration or diagnostic file exposed", severity(t), t.label, detail.row.id)
            end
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

        private def matches?(t : Target, result : Repeater::Result, body : Bytes) : Bool
          if kind = t.ops
            return Ops.kind(Utf8.text(body), response_content_type(result)) == kind
          end
          case t.label
          when ".DS_Store"
            body.size >= DS_STORE_MAGIC.size && body[0, DS_STORE_MAGIC.size] == DS_STORE_MAGIC
          when ".env file"
            ct = response_content_type(result)
            !ct.includes?("html") && !ct.includes?("javascript") && Passive::ExposedConfig.dotenv.matches?(text(body))
          else
            sig = Passive::ExposedConfig.signatures.find { |s| s[1] == t.label }
            !sig.nil? && sig[0].matches?(text(body))
          end
        end

        private def severity(t : Target) : Store::Severity
          case t.label
          when ".DS_Store" then Store::Severity::Low
          when ".env file" then Store::Severity::High
          else
            Passive::ExposedConfig.signatures.find { |s| s[1] == t.label }.try(&.[2]) || Store::Severity::Medium
          end
        end

        private def served?(result : Repeater::Result) : Bool
          (200..299).includes?(probe_status(result))
        end

        private def body(result : Repeater::Result) : Bytes
          decoded_body(result.head, result.body) || Bytes.empty
        end

        # The leading SCAN_PREFIX bytes, scrubbed: every signature sits at the top of its file.
        private def text(body : Bytes) : String
          String.new(body[0, {body.size, Passive::ExposedConfig::SCAN_PREFIX}.min]).scrub
        end
      end
    end
  end
end
