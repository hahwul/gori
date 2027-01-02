require "./types"
require "./insertion_points"
require "./open_redirect"
require "../../miner/types"
require "../../proxy/codec/http1"

module Gori
  module Probe
    module Active
      # Active CRLF / response-header injection probe. When a request value flows unsanitized into a
      # response header (a `Location`, a `Set-Cookie`, a custom header), an attacker who smuggles a
      # `\r\n` splits the response: injecting arbitrary headers (cache-poisoning keys, cookies) or,
      # in older stacks, a whole second response. Passive analysis cannot see a header the browser
      # never provoked.
      #
      # It appends a URL-encoded `\r\nGori-Probe: <canary>` to EVERY injectable value in ONE request,
      # each value carrying a DISTINCT canary, across the shared InsertionPoints surfaces: query by
      # default, plus form/JSON bodies once `allow_unsafe` admits body-bearing methods (mirrors
      # reflected_param — a GET rarely has a body, so form/JSON materialize under the same method
      # gate, not a special case). It flags High for a value whose canary comes back as a REAL parsed
      # response header `Gori-Probe: <canary>`. Confirmation is binary and self-attributing:
      #   * a distinct per-value canary tells exactly which parameter split the response, and can
      #     never collide with a pre-existing static `Gori-Probe: 1`;
      #   * the value is read from the PARSED response header list, so a body that merely echoes the
      #     literal `Gori-Probe:` text never counts.
      # A server that percent-decodes but header-sanitizes (the correct behavior) reflects nothing.
      # Gated to safe methods (GET/HEAD) unless allow_unsafe, so an automatic probe never mutates state.
      #
      # A redirect that repeats the request's own path, with its query as it was or without (nginx's
      # `return 301 https://$host$uri;`, where `$uri` is decoded) is asked the same through the path,
      # once per top-level directory and redirect host: nginx decides per `location` block. One with parameters is
      # asked through both, since a sign-in may send on to its own path on another host as well. Of those, `ASKED`
      # knows which directories were.
      class CrlfInjection < Rule
        # The URL-encoded CR LF + header appended to each value. `%0d%0a` decodes to CRLF
        # server-side; `%20` is the space after the colon. `Gori-Probe` is a benign, unique header
        # name — its mere presence in the response proves a split.
        INJECT      = "%0d%0aGori-Probe:%20"
        HEADER_NAME = "Gori-Probe"
        # What `Param#location` says of the request's own path.
        PATH = "path"

        def info : RuleInfo
          RuleInfo.new("crlf_injection", "CRLF header injection",
            "Injects an encoded CRLF + header in request parameters (query/form/JSON) and flags a " \
            "reflected response header.",
            Category::ACTIVE)
        end

        # One, another for JSON values below the root, others without the typed values when the
        # server refused the first (`marked`), and one for the path.
        def requests_per_flow : Range(Int32, Int32)
          1..MAX_GROUPS + 2
        end

        # The dedup key WITHOUT generating canaries or rebuilding the request — derived from the
        # same `InsertionPoints.enumerate` gate `plan` uses (same skip rules, same cap), so it is
        # byte-identical to `plan(detail).dedup_key` and nil in exactly the same cases.
        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          s = InsertionPoints.enumerate(detail, opts, InsertionPoints::DEFAULT_LOCATIONS)
          groups = s && method_allowed?(s.method, opts) ? batch_groups(s, detail, opts, documents: true) : nil
          return InsertionPoints.dedup_key("crlf_injection", detail, s.method, s.path, groups.flatten) if s && groups
          repeated_path(detail).try { |target| path_key(detail, target) }
        end

        # {path, host, query} of a GET that was sent on to the same path elsewhere, with its query or without.
        private def repeated_path(detail : Store::FlowDetail) : {String, String, String}?
          return nil unless OpenRedirect::REDIRECT_STATUSES.includes?(detail.row.status)
          method, target, malformed = Proxy::Codec::Http1.parse_request_line(detail.request_head)
          path, query = split_target(Active.origin_form(target))
          return nil if malformed || method != "GET" || !path.starts_with?('/') || target.includes?('#')
          head = detail.response_head || return nil
          location = Proxy::Codec::Http1.parse_response_head(head).headers.get?("Location") || return nil
          rest = location.strip.lchop("https:").lchop("http:")
          rest = rest.rchop("?#{query}") unless query.empty?
          return nil unless rest.starts_with?("//") && rest[2..].index('/') == rest.size - 2 - path.size && rest.ends_with?(path)
          {path, rest[2, rest.size - 2 - path.size].downcase, query}
        end

        private def path_key(detail : Store::FlowDetail, target : {String, String, String}) : String
          dir, slash, _ = target[0].lchop('/').partition('/')
          endpoint_key(detail, "GET", slash.empty? ? "/*" : "/#{dir}/*", tag: "path:#{target[1]}")
        end

        private def in_path(detail : Store::FlowDetail, target : {String, String, String}) : {Bytes, Param}
          canary = Miner::Canary.fresh
          request = rebuild_target(detail.request_head, detail.request_body, "#{target[0]}#{INJECT}#{canary}#{"?#{target[2]}" unless target[2].empty?}")
          {request, Param.new(PATH, "URL path", canary, minted: true)}
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          target = repeated_path(detail)
          path = target.try { |found| in_path(detail, found) }
          s = InsertionPoints.enumerate(detail, opts, InsertionPoints::DEFAULT_LOCATIONS)
          groups = s && method_allowed?(s.method, opts) ? batch_groups(s, detail, opts, documents: true) : nil
          unless s && groups
            return target && path ? Plan.new(path[0], [path[1]], path_key(detail, target)) : nil
          end

          batch = marked(groups, payload: 36)
          requests = batch.groups.map do |slots|
            InsertionPoints.build(detail, slots.map do |(slot, canary)|
              # RAW suffix: wire-ready, single-encoded — the encoded CRLF stays `%0d%0a` on the query/
              # form wire (server percent-decodes it), and the JSON path URL-decodes it into the string
              # value; either way the server sees a real CRLF only if it fails to sanitize.
              {slot, InsertionPoints::Change.new(suffix: "#{INJECT}#{canary}")}
            end)
          end
          key = InsertionPoints.dedup_key("crlf_injection", detail, s.method, s.path, groups.flatten)
          requests << path[0] if path
          Plan.new(requests[0], batch.params + [path.try(&.[1])].compact, key, requests[1..], standby: batch.standby)
        end

        # The request for the path is the last one.
        def needless?(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Bool
          results.size == plan.followups.size && plan.params.last.location == PATH &&
            (repeated_path(detail).try { |target| ASKED.includes?(path_key(detail, target)) } || false)
        end

        ASKED = Remembered(String).new

        # A list with nothing in it has no less of a head.
        def turned_down?(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Bool
          return false unless super
          Evidence.refused?(result, detail.row.status) ||
            plan.params.compact_map(&.was).any? { |value| !Echoes.of(Utf8.text(detail.response_head || Bytes.empty), value, 1).empty? }
        end

        def detections_all(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          if plan.params.last.location == PATH && results.size > plan.followups.size && Evidence.answered?(results.last)
            repeated_path(detail).try { |target| ASKED << path_key(detail, target) }
          end
          strongest(plan, results, detail)
        end

        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          return [] of Detection unless result.ok?
          # Read by the line: a filter that drops the CR alone leaves an LF, which ends one as well.
          injected = String.new(result.head).scrub.lines.select do |line|
            line.partition(':')[0].rstrip.compare(HEADER_NAME, case_insensitive: true) == 0
          end
          return [] of Detection if injected.empty?
          # Substring, not equality: a param reflected mid-header (`Location: <value>/dashboard`) makes
          # the split header `Gori-Probe: <canary>/dashboard`, so the canary is a substring, not the
          # whole value. The 10-char random canary keeps a substring match essentially FP-free.
          split = plan.params.select { |p| injected.any?(&.includes?(p.canary)) }
          return [] of Detection if split.empty?
          hits = split.map(&.name).uniq!
          place = split[0].location == PATH ? "URL path" : "parameter"
          [Detection.new("crlf_injection", Category::ACTIVE, detail.row.host, detail.row.url,
            "CRLF header injection (response split via #{place})", Store::Severity::High,
            hits.join(", ")[0, 120], detail.row.id)]
        rescue
          [] of Detection
        end
      end
    end
  end
end
