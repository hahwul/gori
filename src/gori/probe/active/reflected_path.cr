require "./types"
require "./insertion_points"
require "./reflected_param"

module Gori
  module Probe
    module Active
      # `reflected_param`'s question about an id in the path (`/users/17`). A page that is asked for a record
      # that does not exist names what it was asked for, and such a page is often written apart from the
      # templates that escape: the router's "Cannot find …", a plain error handler.
      #
      # A browser sends `<` in a path percent-encoded, as this does, so a page that prints the path as it
      # came is no finding. One that prints it raw has decoded it.
      #
      # One request for each of the last two ids, once per route, and in an aggressive scan one for a name at
      # the end, and for each that a script prints with a raw `<` one more (`END_TAG`). Only a raw `<` in a page and a quote that ends the attribute it stands in are reported, under
      # `reflected_param`'s own code, as in `ReflectedQuery`.
      class ReflectedPath < ReflectedParam
        def info : RuleInfo
          RuleInfo.new("reflected_path", "Reflected path segment",
            "Puts a canary in place of an id in the path, once per route, and flags a page that prints it unencoded " \
            "(\"not found\" and error pages).",
            Category::ACTIVE)
        end

        def requests_per_flow : Range(Int32, Int32)
          1..InsertionPoints::MAX_SEGMENTS * 2
        end

        protected def end_tags(plan : Plan) : Int32
          plan.params.size
        end

        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          gate(detail, opts).try { |(path, slots)| key_string(detail, path, slots) }
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          path, slots = gate(detail, opts) || return nil
          params = slots.map { |slot| Param.new(slot.place, slot.name, Miner::Canary.fresh, minted: true) }
          requests = slots.map_with_index do |slot, i|
            InsertionPoints.build(detail, [{slot, InsertionPoints::Change.new(replace: ReflectedParam.probe_value(params[i].canary))}])
          end
          Plan.new(requests[0], params, key_string(detail, path, slots), requests[1..] + requests,
            changes: slots.map_with_index { |slot, i| {slot, params[i].canary} })
        end

        protected def graded(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail, closed : Set(String)) : Array(Detection)
          super.select { |found| found.severity >= Store::Severity::Medium }
        end

        private def key_string(detail : Store::FlowDetail, path : String, slots : Array(InsertionPoints::Slot)) : String
          endpoint_key(detail, "GET", Route.titles(detail, path), tag: slots.join(',', &.index))
        end

        # {path, its ids, the last one first}
        private def gate(detail : Store::FlowDetail, opts : Options) : {String, Array(InsertionPoints::Slot)}?
          return nil unless detail.row.method == "GET"
          surface = InsertionPoints.enumerate(detail, opts, InsertionPoints::DEFAULT_LOCATIONS) || return nil
          slots = InsertionPoints.path_slots(detail, surface.path, opts.aggressive)
          {surface.path, slots.reverse} unless slots.empty?
        end
      end
    end
  end
end
