require "./types"
require "./evidence"
require "./differential"
require "./path_normalization_bypass"
require "./served_data"
require "../../proxy/codec/http1"

module Gori
  module Probe
    module Active
      # A check added to `/api/v2/admin/users` is often missing from `/api/v1/admin/users`, which nobody
      # calls any more and nobody took down. For a refused (401/403) path with a version of 2 or more in it,
      # the same request goes to the version before and to the first one.
      #
      # An old version that is refused, gone or redirected costs that one request (two from version 3 on).
      # A 2xx is explained first, in this order: the path as captured must still be refused; a version that
      # never was must not get the same page (a catch-all); nor may a path the old version cannot have (one
      # notice for everything below `/v1/`); then the refusal, the old version and the refusal once more, since a
      # limiter or a pool with an odd backend gives such a pair by itself. In that order, so that a pool of up
      # to four that are asked in turn does not, whichever of them deny.
      #
      # An old API may answer everything with a 200, so what it says has to be data (`ServedData`).
      #
      # Medium: that the old version answers is certain, that it should not is not. It may be public there.
      class ApiVersionBypass < Rule
        def info : RuleInfo
          RuleInfo.new("api_version_bypass", "Access-control bypass (older API version)",
            "Re-requests a denied (401/403) API path under an older version (/v2/ → /v1/) and flags a 2xx that " \
            "neither a version nor a path that does not exist gets.",
            Category::ACTIVE)
        end

        # Where each answer is in `results`; the second old version only from version 3 on.
        FIRST_OLD       = 0
        SECOND_OLD      = 1
        CONTROL         = 2
        UNKNOWN_VERSION = 3
        UNKNOWN_PATH    = 4
        CONTROL_AGAIN   = 5
        OLD_AGAIN       = 6
        CONTROL_LAST    = 7

        def requests_per_flow : Range(Int32, Int32)
          1..8
        end

        # `v2`, `v2.1`, and a bare `2` behind `api` or `rest` (`/rest/api/3/issue`).
        VERSION  = /\A(v)(\d{1,2})(\.\d{1,3})?\z/i
        BARE     = /\A()(\d{1,2})(\.\d{1,3})?\z/
        API_DIRS = {"api", "rest"}

        # Added to the captured version for one that does not exist.
        FAR_OFF = 90

        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          method, path, _ = gate(detail, opts) || return nil
          endpoint_key(detail, method, fold_ids(path))
        end

        # The params hold the paths of the old versions, as `canary`.
        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          method, path, version = gate(detail, opts) || return nil
          number = version[:number]
          old = {number - 1, 1}.to_a.uniq!.map { |n| Param.new("path", spelled(version, n), at_version(path, version, n)) }
          unknown = at_version(path, version, number + FAR_OFF)
          paths = [old[0].canary, old[-1].canary, path, unknown, PathNormalizationBypass.unknown_path(old[0].canary), path, old[0].canary, path]
          requests = paths.map { |to| at(detail, to) }
          Plan.new(requests[0], old, endpoint_key(detail, method, fold_ids(path)), requests[1..])
        end

        # At the first answer that rules a finding out.
        def stop_after?(plan : Plan, results : Array(Repeater::Result)) : Bool
          last = results.last
          case results.size - 1
          when FIRST_OLD       then plan.params.size == 1 && !opened?(last)
          when SECOND_OLD      then old_version(plan, results).nil?
          when CONTROL         then !denied?(last)
          when UNKNOWN_VERSION then !unlike?(plan, results, UNKNOWN_VERSION)
          when UNKNOWN_PATH    then !unlike?(plan, results, UNKNOWN_PATH) || !repeats?(plan)
          when CONTROL_AGAIN   then !denied?(last)
          when OLD_AGAIN       then !opened?(last)
          else                      true
          end
        end

        def needless?(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Bool
          results.size == SECOND_OLD && (plan.params.size == 1 || opened?(results[FIRST_OLD]))
        end

        # The legs about the old version ask for the one that answered.
        def followup(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail, index : Int32) : Bytes?
          path = old_version(plan, results).try { |i| plan.params[i].canary } || return plan.followups[index]
          case index + 1
          when UNKNOWN_PATH then at(detail, PathNormalizationBypass.unknown_path(path))
          when OLD_AGAIN    then at(detail, path)
          else                   plan.followups[index]
          end
        end

        def detections_all(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          leg = old_version(plan, results)
          return [] of Detection unless leg && results.size > (repeats?(plan) ? CONTROL_LAST : UNKNOWN_PATH) && denied?(results[CONTROL])
          return [] of Detection unless unlike?(plan, results, UNKNOWN_VERSION) && unlike?(plan, results, UNKNOWN_PATH)
          return [] of Detection if repeats?(plan) && !(denied?(results[CONTROL_AGAIN]) && opened?(results[OLD_AGAIN]) && denied?(results[CONTROL_LAST]))
          [Detection.new("api_version_bypass", Category::ACTIVE, detail.row.host, detail.row.url,
            "Access control missing on an older API version", Store::Severity::Medium,
            "#{detail.row.status} → #{probe_status(results[leg])} under #{plan.params[leg].name}; " \
            "still #{probe_status(results[CONTROL])} as captured"[0, 120], detail.row.id, leg: leg)]
        rescue
          [] of Detection
        end

        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          detections_all(plan, [result], detail)
        end

        # Which old version answered, by its place in `results` and in the params.
        private def old_version(plan : Plan, results : Array(Repeater::Result)) : Int32?
          (0...plan.params.size).find { |i| results[i]?.try { |r| opened?(r) } }
        end

        # A 2xx with something in it.
        private def opened?(result : Repeater::Result) : Bool
          return false unless Evidence.complete?(result) && (200..299).includes?(probe_status(result))
          !failed?(result) && ServedData.held?(decoded_text(result))
        end

        private def denied?(result : Repeater::Result) : Bool
          Evidence.complete?(result) && probe_status(result).in?(401, 403)
        end

        # Whether the control in `results[control]` was answered, and not with the old version's page.
        private def unlike?(plan : Plan, results : Array(Repeater::Result), control : Int32) : Bool
          leg = old_version(plan, results) || return false
          other = results[control]
          return false unless Evidence.answered?(other)
          return true unless (200..299).includes?(probe_status(other))
          paths = [path_of(plan.followups[control - 1]), plan.params[leg].canary]
          !page_without(other, paths).same?(page_without(results[leg], paths))
        end

        # A request that changes something goes out once per leg.
        private def repeats?(plan : Plan) : Bool
          SAFE_METHODS.includes?(Proxy::Codec::Http1.parse_request_line(plan.request)[0].upcase)
        end

        private alias Version = NamedTuple(index: Int32, letter: String, number: Int32, minor: Bool)

        # {METHOD, path, where its version is} of a refused request.
        private def gate(detail : Store::FlowDetail, opts : Options) : {String, String, Version}?
          return nil unless detail.row.status.in?(401, 403)
          method, target, malformed = Proxy::Codec::Http1.parse_request_line(detail.request_head)
          return nil if malformed || !diff_method_allowed?(method.upcase, opts)
          path = path_only(Active.origin_form(target))
          return nil unless path.starts_with?('/') && path.valid_encoding? && !path.includes?("..")
          version = version_of(path) || return nil
          {method.upcase, path, version}
        end

        # The first segment that is a version, when it is not the first one and a path follows.
        private def version_of(path : String) : Version?
          parts = path.split('/')
          parts.each_with_index do |part, i|
            next if i == 0
            m = VERSION.match(part) || (parts[i - 1].downcase.in?(API_DIRS) ? BARE.match(part) : nil) || next
            number = m[2].to_i
            return nil if number < 2 || parts[i + 1..].all?(&.empty?)
            return {index: i, letter: m[1], number: number, minor: !m[3]?.nil?}
          end
          nil
        end

        private def spelled(version : Version, number : Int32) : String
          "#{version[:letter]}#{number}#{".0" if version[:minor]}"
        end

        private def at_version(path : String, version : Version, number : Int32) : String
          parts = path.split('/')
          parts[version[:index]] = spelled(version, number)
          parts.join('/')
        end

        # The captured request for another path, its query kept.
        private def at(detail : Store::FlowDetail, path : String) : Bytes
          _, target, _ = Proxy::Codec::Http1.parse_request_line(detail.request_head)
          query = split_target(Active.origin_form(target))[1]
          rebuild_target(detail.request_head, detail.request_body, query.empty? ? path : "#{path}?#{query}")
        end
      end
    end
  end
end
