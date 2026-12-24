require "./types"
require "./evidence"
require "../passive/exposed_config"
require "../passive/ops_endpoint"
require "../../media_type"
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
      # `server-status` is confirmed by the passive `ops_endpoint_exposed` format and folds into
      # that issue instead; the other operations endpoints are `ops_endpoints_active`'s, which
      # reuses this rule's plumbing with its own targets.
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
        ]

        # The paths one plan asks for after its control, in order.
        def targets : Array(Target)
          TARGETS
        end

        # The one artifact neither passive rule has a signature for: `.DS_Store` opens with its
        # Bud1 buddy-allocator magic.
        DS_STORE_MAGIC = Bytes[0, 0, 0, 1, 0x42, 0x75, 0x64, 0x31]

        def info : RuleInfo
          RuleInfo.new("exposed_files_active", "Exposed configuration files (active)",
            "Requests a short list of leftover files (.git/config, .env, .DS_Store, server-status, " \
            "actuator/env, .htpasswd, phpinfo) once per origin; confirms each by its own signature " \
            "against a random-path control.",
            Category::INFOLEAK)
        end

        def requests_per_flow : Range(Int32, Int32)
          1..targets.size + 1
        end

        # A control that never came, or that has one of the formats, drops every hit.
        def stop_after?(plan : Plan, results : Array(Repeater::Result)) : Bool
          results.size == 1 && !usable_control?(results[0])
        end

        private def usable_control?(control : Repeater::Result) : Bool
          return false unless Evidence.complete?(control)
          return true unless served?(control)
          body = body(control)
          targets.none? { |t| matches?(t, control, body) }
        end

        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          origin_seed?(detail) ? key_string(detail) : nil
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          return nil unless origin_seed?(detail)
          control = "/gori-#{Random::Secure.hex(8)}.txt"
          followups = targets.map { |t| anonymous_get(detail.request_head, t.path) }
          Plan.new(anonymous_get(detail.request_head, control), [Param.new("path", control, "")], key_string(detail), followups)
        end

        # [control, one per TARGETS entry].
        def detections_all(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          control = results[0]?
          return [] of Detection unless control && usable_control?(control)
          base = origin_url(detail.row.url)
          out = [] of Detection
          targets.each_with_index do |t, i|
            r = results[i + 1]?
            next unless r && Evidence.complete?(r) && served?(r)
            next unless matches?(t, r, body(r))
            out << if found = ops_kind(t, r, body(r))
              Detection.new("ops_endpoint_exposed", Category::INFOLEAK, detail.row.host, base + t.path,
                Ops::TITLE, found.severity, t.label, detail.row.id, leg: i + 1)
            else
              Detection.new("exposed_config", Category::INFOLEAK, detail.row.host, base + t.path,
                "Server configuration or diagnostic file exposed", severity(t), t.label, detail.row.id, leg: i + 1)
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
          return !ops_kind(t, result, body).nil? if t.ops
          case t.label
          when ".DS_Store"
            body.size >= DS_STORE_MAGIC.size && body[0, DS_STORE_MAGIC.size] == DS_STORE_MAGIC
          when ".env file"
            ct = response_content_type(result)
            return dotenv_lines?(text(body)) if Gori::MediaType.html_document?(ct)
            !Gori::MediaType.javascript?(ct) && dotenv_file?(text(body))
          else
            sig = Passive::ExposedConfig.signatures.find { |s| s[1] == t.label }
            !sig.nil? && sig[0].matches?(text(body))
          end
        end

        # A line of a `.env`: a comment, or `KEY=value` with an optional `export`.
        ENV_LINE   = /\A(?:export\s+)?([A-Z][A-Z0-9_]*)\s*=\s*(.*)\z/i
        ENV_SECRET = /SECRET|PASSWORD|PASSWD|_PASS\z|TOKEN|_KEY\z|_URI\z|DATABASE_URL|_DSN\z/i

        # The body answered to `/.env` itself, so its structure can speak where the passive rule,
        # which sees every text response, needs one of a few well-known keys: at least two
        # assignments, nothing that is not one, and one of them a secret that has a value. That holds
        # under any label, and a server whose default type is `text/html` sends it as HTML.
        private def dotenv_file?(text : String) : Bool
          Passive::ExposedConfig.dotenv.matches?(text) || dotenv_lines?(text)
        end

        private def dotenv_lines?(text : String) : Bool
          lines = text.lines.map(&.strip).reject { |l| l.empty? || l.starts_with?('#') }
          # The scan prefix may have cut the last line.
          lines.pop if lines.size > 2 && text.bytesize >= Passive::ExposedConfig::SCAN_PREFIX
          return false if lines.size < 2
          secret = quoted = false
          lines.each do |line|
            # A value in double quotes may run over lines (a PEM key).
            if quoted
              quoted = !line.ends_with?('"')
              next
            end
            m = ENV_LINE.match(line) || return false
            quoted = m[2].starts_with?('"') && m[2].count('"') == 1
            value = m[2].strip(%q('" ))
            secret ||= ENV_SECRET.matches?(m[1]) && !value.empty? && value != "null" && !value.starts_with?('#')
          end
          secret
        end

        # The format the body has when it is the one `t` expects. A kind may vary its severity
        # by content (an actuator index that adds only metrics endpoints), so the label decides.
        #
        # `/metrics` was asked for, so the format is enough: an application that prints it itself
        # (Flask's `return generate_latest()`) sends it as HTML.
        private def ops_kind(t : Target, result : Repeater::Result, body : Bytes) : Ops::Kind?
          text = Utf8.text(body)
          return Ops::PROMETHEUS if t.ops == Ops::PROMETHEUS && Ops.prometheus?(text)
          found = Ops.kind(text, response_content_type(result))
          found if found && found.label == t.ops.try(&.label)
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
