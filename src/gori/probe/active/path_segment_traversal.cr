require "./types"
require "./differential"
require "./evidence"
require "./insertion_points"
require "../../miner/types"
require "../../proxy/codec/http1"

module Gori
  module Probe
    module Active
      # An id in the path that the application pastes, decoded, into a path of its own: that of a request to an
      # internal service, or of a file. `/orders/17` works there, and so does `/orders/gq…%2F..%2F17`, which
      # is one segment to the router and three to whatever resolves the pasted path. With more `..` in front
      # the caller leaves `/internal/orders/` for any other route or file.
      #
      # The proof is the captured page behind that detour, with controls that must not get it:
      #
      #   /orders/gq…%2Faa%2F17           the same with a name in place of `..`. A handler that takes the last
      #                                   part of the value, or the number in it, serves both.
      #   /gq…%2F..%2Forders/17           the detour around the route's own name. A server that decodes and
      #                                   resolves the whole path before it routes serves both, and nothing is
      #                                   wrong with that.
      #   /orders/gq…%2F..%2F..%2F..%2Forders%2F17   past the root and back to the whole captured path. A front
      #                                   end that routes by how a path begins sends the second control
      #                                   elsewhere. A server behind it that resolves the whole path stops at
      #                                   the root and serves this one. A path of the application's own is
      #                                   left that way.
      #   /orders/gq…%2F..%2F..%2Forders%2F17   to the root alone, where the one before got a 400 or a server
      #                                   error: nginx and Tomcat say so to a path that leaves the root, and
      #                                   so may an internal service.
      #
      # So an id with no name in front of it is not asked about, and an application that asks its internal
      # service for the very path it was asked for is not found, nor behind such a front end one whose own path
      # ends in it (`/srv/orders/17`). The slash goes percent-encoded once, and where
      # that got something else twice, for an application that decodes once more what its server left. The
      # detour and its first control go out twice more with other names, since a page may come and go by
      # itself, and the captured request once more.
      #
      # Medium, and "possible": which routes or files are within reach is for the tester to find out.
      # `backend_request_injection` asks whether `#` and `?` end the same value.
      class PathSegmentTraversal < Rule
        SLASHES = {"%2F", "%252F"}

        # The requests about one spelling of the slash, in order, and whether each has to get the captured page.
        enum Leg
          Detour
          Name
          Route
          PastRoot
          Root
          DetourAgain
          NameAgain
          DetourOnceMore
          NameOnceMore

          def like? : Bool
            detour? || detour_again? || detour_once_more?
          end
        end

        LEGS = Leg.values.size

        def info : RuleInfo
          RuleInfo.new("path_segment_traversal", "Path traversal in a URL segment",
            "Asks for a record through an encoded `..` inside its own path segment (/orders/x%2F..%2F17); flags the same " \
            "page coming back when a name in place of `..`, or the same detour around the route, does not get it.",
            Category::ACTIVE)
        end

        # What a leg has in front of the id or the name, in whatever spelling a page prints the slash. A page
        # with links of its own record has it in each.
        DETOUR = begin
          slash = "(?:\\\\?/|%(?:25)*2F|\\\\u002F|&#(?:x2F|0?47);)"
          Utf8.tolerant(/gq[0-9a-f]{8}(?:#{slash}(?:\.\.|aa))+#{slash}/i)
        end

        # The captured request and the detour in either spelling where nothing resolves it. Every leg goes out
        # for the one spelling that works.
        def requests_per_flow : Range(Int32, Int32)
          1 + SLASHES.size..1 + SLASHES.size + LEGS
        end

        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          gate(detail, opts).try { |(method, path, _, _)| endpoint_key(detail, method, Route.titles(detail, path)) }
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          method, path, slot, name = gate(detail, opts) || return nil
          captured = InsertionPoints.build(detail, InsertionPoints::NO_CHANGES)
          query = split_target(Proxy::Codec::Http1.parse_request_line(captured)[1])[1]
          segments = path.split('/')
          paths = SLASHES.to_a.flat_map do |slash|
            Leg.values.map do |leg|
              copy, at = segments.dup, leg.route? ? name : slot.index
              way = case leg
                    when .past_root?     then Array.new(at + 1, "..") + segments[1...at]
                    when .root?          then Array.new(at, "..") + segments[1...at]
                    when .like?, .route? then [".."]
                    else                      ["aa"]
                    end
              copy[at] = ([Miner::Canary.fresh] + way + [copy[at]]).join(slash)
              copy.join('/')
            end
          end
          requests = paths.map { |made| rebuild_target(captured, nil, "#{made}#{"?#{query}" unless query.empty?}") }
          params = [Param.new(slot.place, slot.name, slot.raw_value)]
          Plan.new(captured, params, endpoint_key(detail, method, Route.titles(detail, path)), requests + [uncached(captured)], shared: 1)
        end

        def stop_after?(plan : Plan, results : Array(Repeater::Result)) : Bool
          results.size == 1 && !(Evidence.complete?(results[0]) && (200..299).includes?(probe_status(results[0])))
        end

        def needless?(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Bool
          at = results.size - 1
          return spelling(plan, results).nil? if at == LEGS * SLASHES.size
          slash, leg = at.divmod(LEGS)
          return (0...slash).any? { |other| like?(plan, results, other, Leg::Detour) } if leg == 0
          # The legs before the last one held, or it had not been sent.
          !holds?(plan, results, slash, Leg.new(leg - 1)) || (Leg.new(leg).root? && !refused?(results, slash))
        end

        def detections_all(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          slash = spelling(plan, results) || return [] of Detection
          again = results[1 + LEGS * SLASHES.size]? || return [] of Detection
          other = page(plan, results, 1 + LEGS * slash + Leg::Name.value)
          return [] of Detection unless Evidence.answered?(again) && known(plan, results, slash).held?([page(plan, results, 1 + LEGS * SLASHES.size)], other)
          [Detection.new("path_segment_traversal", Category::ACTIVE, detail.row.host, detail.row.url,
            "Possible path traversal in a URL segment (`..` works inside the value)", Store::Severity::Medium,
            "path segment `#{plan.params.first.name.scrub}`: x#{SLASHES[slash]}..#{SLASHES[slash]} in front gets the same page"[0, 120],
            detail.row.id, leg: 1 + LEGS * slash)]
        rescue
          [] of Detection
        end

        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          [] of Detection
        end

        # The spelling of the slash for which every request got what it has to.
        private def spelling(plan : Plan, results : Array(Repeater::Result)) : Int32?
          SLASHES.size.times.find { |slash| Leg.values.all? { |leg| holds?(plan, results, slash, leg) } }
        end

        private def holds?(plan : Plan, results : Array(Repeater::Result), slash : Int32, leg : Leg) : Bool
          return like?(plan, results, slash, leg) if leg.like?
          refused = refused?(results, slash)
          return true if leg.past_root? && refused
          return holds?(plan, results, slash, Leg::PastRoot) if leg.root? && !refused
          at = 1 + LEGS * slash + leg.value
          result = results[at]? || return false
          # An application may answer both with 502 for an error of its service.
          return true if leg.root? && probe_status(result).in?(GATEWAY) && probe_status(results[at - 1]) == probe_status(result)
          (Evidence.answered?(result) || passed_on?(results, slash, result)) && known(plan, results, slash).unlike?(page(plan, results, at))
        end

        # An application in front of a service may have one of these for whatever that refuses, a 404 as well.
        GATEWAY = 502..504

        # Whether `result` is that: the name in place of `..` got the same. One request in a few that fails by
        # itself would have to spare the detours each time.
        private def passed_on?(results : Array(Repeater::Result), slash : Int32, result : Repeater::Result) : Bool
          name = results[1 + LEGS * slash + Leg::Name.value]? || return false
          Evidence.complete?(result) && probe_status(result).in?(GATEWAY) && probe_status(name) == probe_status(result)
        end

        # Whether something on the way takes a path that leaves the root for an error.
        private def refused?(results : Array(Repeater::Result), slash : Int32) : Bool
          result = results[1 + LEGS * slash + Leg::PastRoot.value]? || return false
          (Evidence.complete?(result) && probe_status(result).in?(400, 500, 502)) || passed_on?(results, slash, result)
        end

        # The captured page, with what the detour's shows of how much it changes by itself.
        private def known(plan : Plan, results : Array(Repeater::Result), slash : Int32) : Differential::Baseline
          Differential::Baseline.between(page(plan, results, 0), page(plan, results, 1 + LEGS * slash))
        end

        private def like?(plan : Plan, results : Array(Repeater::Result), slash : Int32, leg : Leg) : Bool
          at = 1 + LEGS * slash + leg.value
          result = results[at]? || return false
          Evidence.complete?(result) && page(plan, results, at).same?(page(plan, results, 0))
        end

        # Answer `at` without the detour and the path that was asked for, which many a page prints, and the
        # captured one, which the server may have made of it.
        private def page(plan : Plan, results : Array(Repeater::Result), at : Int32) : Differential::Page
          asked = at == 0 ? plan.request : plan.followups[at - 1]
          page_without(results[at], [plan.request, asked].map { |request| path_of(request).gsub(DETOUR, "") }.uniq!, DETOUR)
        end

        # {METHOD, path, the last id in it, where the name in front of that stands} of an answer that was served.
        private def gate(detail : Store::FlowDetail, opts : Options) : {String, String, InsertionPoints::Slot, Int32}?
          surface = InsertionPoints.enumerate(detail, opts, InsertionPoints::DEFAULT_LOCATIONS) || return nil
          return nil unless diff_method_allowed?(surface.method, opts)
          slot = InsertionPoints.path_slots(detail, surface.path, names: false).last? || return nil
          segments = surface.path.split('/')
          name = (0...slot.index).reverse_each.find { |i| !segments[i].empty? && fold_ids(segments[i]) == segments[i] } || return nil
          {surface.method, surface.path, slot, name}
        end
      end
    end
  end
end
