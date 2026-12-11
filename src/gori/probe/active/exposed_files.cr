require "./types"
require "./evidence"
require "../passive/exposed_config"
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
      # pattern), so an active confirmation joins the passive one instead of duplicating it.
      #
      # It sends GET for paths the capture never asked for, without the capture's Cookie or
      # Authorization (the finding is "readable without credentials"), so it never re-sends the
      # captured method or body; it rides only on a captured GET/HEAD, which carries no body
      # framing to strip. One probe set per origin (scheme, host, port).
      class ExposedFiles < Rule
        record Target, path : String, label : String

        TARGETS = [
          Target.new("/.git/config", ".git/config"),
          Target.new("/.env", ".env file"),
          Target.new("/.DS_Store", ".DS_Store"),
          Target.new("/server-status", "Apache server-status"),
          Target.new("/actuator/env", "Spring actuator env"),
          Target.new("/.htpasswd", ".htpasswd credentials"),
          Target.new("/phpinfo.php", "phpinfo() output"),
        ]

        # The two artifacts the passive rule has no signature for. `.DS_Store` opens with its
        # Bud1 buddy-allocator magic; mod_status prints this heading on every status page.
        DS_STORE_MAGIC = Bytes[0, 0, 0, 1, 0x42, 0x75, 0x64, 0x31]
        SERVER_STATUS  = /<h1>Apache Server Status for /

        # The probe is a fresh, anonymous GET, so it keeps only routing and a plausible client
        # identity from the captured flow and drops everything else. An allowlist, not a blocklist:
        # a blocklist cannot name every credential header (`X-Api-Key`, `X-Auth-Token`, …), so a hit
        # would not be "readable without credentials" as the finding claims, and it also leaked the
        # captured flow's framing/conditional/`Upgrade` headers into a probe for a different path.
        KEEP = Set{"host", "user-agent", "accept"}

        def info : RuleInfo
          RuleInfo.new("exposed_files_active", "Exposed configuration files (active)",
            "Requests a short list of leftover files (.git/config, .env, .DS_Store, server-status, " \
            "actuator/env, .htpasswd, phpinfo) once per origin; confirms each by its own signature " \
            "against a random-path control.",
            Category::INFOLEAK)
        end

        def requests_per_flow : Range(Int32, Int32)
          n = TARGETS.size + 1
          n..n
        end

        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          eligible?(detail) ? key_string(detail) : nil
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          return nil unless eligible?(detail)
          control = "/gori-#{Random::Secure.hex(8)}.txt"
          followups = TARGETS.map { |t| fetch(detail.request_head, t.path) }
          Plan.new(fetch(detail.request_head, control), [Param.new("path", control, "")], key_string(detail), followups)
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
            out << Detection.new("exposed_config", Category::INFOLEAK, detail.row.host, base + t.path,
              "Server configuration or diagnostic file exposed", severity(t), t.label, detail.row.id)
          end
          out
        rescue
          [] of Detection
        end

        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          detections_all(plan, [result], detail)
        end

        private def eligible?(detail : Store::FlowDetail) : Bool
          head = detail.request_head
          return false if Proxy::Codec::Http1.obfuscated_header?(head)
          method, _, malformed = Proxy::Codec::Http1.parse_request_line(head)
          !malformed && SAFE_METHODS.includes?(method.upcase)
        end

        private def key_string(detail : Store::FlowDetail) : String
          row = detail.row
          "#{info.id}|#{row.scheme}://#{row.host}:#{row.port}"
        end

        private def fetch(head : Bytes, path : String) : Bytes
          rebuild(head, nil) do |lines|
            (lines.size - 1).downto(1) do |i|
              name = header_name(lines[i])
              lines.delete_at(i) unless name && KEEP.includes?(name)
            end
            rl = lines[0].split(' ')
            lines[0] = "GET #{path} #{rl[2]}" if rl.size == 3
          end
        end

        private def matches?(t : Target, result : Repeater::Result, body : Bytes) : Bool
          case t.label
          when ".DS_Store"
            body.size >= DS_STORE_MAGIC.size && body[0, DS_STORE_MAGIC.size] == DS_STORE_MAGIC
          when "Apache server-status"
            SERVER_STATUS.matches?(text(body))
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
          when ".DS_Store"            then Store::Severity::Low
          when "Apache server-status" then Store::Severity::Medium
          when ".env file"            then Store::Severity::High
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

        # `scheme://authority` of a captured absolute URL.
        private def origin_url(url : String) : String
          start = (url.index("://") || return url) + 3
          (cut = url.index('/', start)) ? url[0...cut] : url
        end
      end
    end
  end
end
