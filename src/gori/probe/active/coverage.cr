require "json"
require "../issue"
require "../../plural"
require "../../repeater/engine"
require "./types"

module Gori
  module Probe
    module Active
      # What an active scan did NOT establish. An empty result reads as "nothing is there", and
      # five quite different things used to look exactly like it:
      #
      #   * a check that applied to a captured endpoint and never ran, because it ships switched
      #     off, the operator switched it off, or its method needs the unsafe opt-in or AGGRESSIVE;
      #   * a check that ran and got no usable answer (a timeout, a dropped connection), so its
      #     comparison was never made;
      #   * a check that ran a narrower test than its name says (`Rule#limits`);
      #   * an endpoint the scope gate kept every check away from;
      #   * an endpoint whose origin stopped answering, so its checks were cut short or skipped.
      #
      # Caller-owned and optional, like `Scan::Persist`: a surface hands one in and prints it.
      # Endpoints are counted, not flows, so 200 captures of one URL are one gap.
      class Coverage
        enum Gap
          OffByDefault
          SwitchedOff
          NeedsUnsafe
          NeedsAggressive

          def text : String
            case self
            in OffByDefault    then "off by default"
            in SwitchedOff     then "switched off in this project"
            in NeedsUnsafe     then "needs the unsafe-methods option"
            in NeedsAggressive then "needs an aggressive scan"
            end
          end
        end

        # One failure reason and the checks it cost.
        class Unjudged
          getter reason : String
          getter url = ""
          getter place = Int32::MAX
          getter probes = 0
          @rules = Set(String).new

          def initialize(@reason)
          end

          def add(rule : String, probes : Int32, url : String, place : Int32) : Nil
            @url, @place = url, place if @url.empty? || place < @place
            @rules << rule
            @probes += probes
          end

          def rules : Array(String)
            RULES.map(&.info.id).select { |id| @rules.includes?(id) }
          end
        end

        # Distinct failure reasons kept; the rest are only counted.
        MAX_REASONS = 10

        # {gap, rule id} and {rule id, limit} → endpoints.
        getter not_run = {} of {Gap, String} => Int32
        getter limits = {} of {String, String} => Int32
        getter dropped_reasons = 0
        # Endpoints outside the project scope, and the first of them.
        getter out_of_scope = 0
        getter out_of_scope_url : String? = nil
        # Endpoints given up on (`Active::Breaker`), and the first of them.
        getter given_up = 0
        getter given_up_url : String? = nil
        # Did any probe get a response? While this is false the scan tested nothing, whatever the
        # reason, and a surface must not report it as a clean one.
        getter? answered = false
        @unjudged = {} of String => Unjudged
        # Each endpoint and its place in the scan. Several hosts are probed at once, so the one
        # that fails first says nothing; what is shown as "first" is the first of the scan.
        @endpoints = {} of UInt64 => Int32
        @given_up_place = Int32::MAX
        @outside = Set(UInt64).new
        @silent = Set(UInt64).new

        def empty? : Bool
          @not_run.empty? && @limits.empty? && @unjudged.empty? && @out_of_scope.zero? && @given_up.zero?
        end

        # An item the scope gate refused, so no check will see it.
        def outside(row : Store::FlowRow) : Nil
          return if Active.refused_flow?(row) || !@outside.add?(endpoint(row))
          @out_of_scope += 1
          @out_of_scope_url ||= row.url
        end

        # An item whose origin no longer answers, so its checks stopped early or never started.
        def gave_up(row : Store::FlowRow) : Nil
          return if Active.refused_flow?(row) || !@silent.add?(endpoint(row))
          @given_up += 1
          place = place(row)
          @given_up_url, @given_up_place = row.url, place if @given_up_url.nil? || place < @given_up_place
        end

        def unjudged : Array(Unjudged)
          @unjudged.values.sort_by!(&.place)
        end

        private def place(row : Store::FlowRow) : Int32
          @endpoints[endpoint(row)]? || Int32::MAX
        end

        private def endpoint(row : Store::FlowRow) : UInt64
          target = Active.origin_form(row.target).partition('?')[0]
          {row.method, row.scheme, row.host, row.port, target}.hash
        end

        # Which checks apply to `detail` and will not run, or will run narrowed. Request-free:
        # it asks each rule for its `dedup_key`, once per endpoint.
        def consider(detail : Store::FlowDetail, opts : Options, disabled : Set(String)) : Nil
          row = detail.row
          return if Active.refused_flow?(row)
          key = endpoint(row)
          return if @endpoints.has_key?(key)
          @endpoints[key] = @endpoints.size
          RULES.each do |rule|
            id = rule.info.id
            waits = nil
            waits = waits_for(rule, detail, opts) || next if rule.dedup_key(detail, opts).nil?
            if Probe.rule_disabled?(id, disabled)
              count(@not_run, {DEFAULT_DISABLED_RULES.includes?(id) ? Gap::OffByDefault : Gap::SwitchedOff, id})
            elsif waits
              count(@not_run, {waits, id})
            elsif limit = rule.limits(detail, opts)
              count(@limits, {id, limit})
            end
          rescue
            next # a rule that raises is `Active.analyze`'s to isolate and report
          end
        end

        # What `rule` waits for before it sends anything on `detail`, or nil when it has nothing to ask.
        private def waits_for(rule : Rule, detail : Store::FlowDetail, opts : Options) : Gap?
          return Gap::NeedsAggressive if !opts.aggressive && rule.aggressive_only?(detail)
          return nil if opts.allow_unsafe
          unsafe = Options.new(allow_unsafe: true, aggressive: opts.aggressive, oob: opts.oob)
          rule.dedup_key(detail, unsafe) ? Gap::NeedsUnsafe : nil
        end

        # One rule's results. A rule that reported something was judged; so was one whose every
        # probe was answered. `results` excludes a pipeline group, whose dropped legs are what
        # that technique looks for. A limiter's 429 is no answer to the probe.
        def judged(rule : Rule, detail : Store::FlowDetail, results : Array(Repeater::Result), found : Bool) : Nil
          @answered ||= results.any?(&.ok?)
          return if found
          limited = ->(r : Repeater::Result) { detail.row.status != 429 && Coverage.limited?(r) }
          lost = results.reject { |r| (Evidence.complete?(r) && !limited.call(r)) || Evidence.unsent?(r) }
          return if lost.empty?
          reason = limited.call(lost.first) ? "HTTP 429, rate limited" : Coverage.reason(lost.first)
          entry = @unjudged[reason]?
          unless entry
            return @dropped_reasons += 1 if @unjudged.size >= MAX_REASONS
            entry = @unjudged[reason] = Unjudged.new(reason)
          end
          entry.add(rule.info.id, lost.size, detail.row.url, place(detail.row))
        end

        def self.limited?(result : Repeater::Result) : Bool
          result.ok? && (result.response || Proxy::Codec::Http1.parse_response_head(result.head)).status == 429
        end

        def self.reason(result : Repeater::Result) : String
          return "timed out" if result.timed_out?
          (result.error || "the response was cut short").scrub[0, 160]
        end

        # One sentence per gap, for a text surface. `unsafe` and `aggressive` are how that surface
        # spells those options, `enable` how it turns a rule on, `unscoped` how it waives the scope
        # (nil when it already said that the project has no scope).
        def lines(*, unsafe : String, aggressive : String, enable : String, unscoped : String?) : Array(String)
          out = [] of String
          if unscoped && (url = @out_of_scope_url)
            out << "not probed, outside the project scope — add a scope include rule or #{unscoped}: " \
                   "#{Gori.plural(@out_of_scope, "endpoint")}, first: #{url}"
          end
          if url = @given_up_url
            out << "NOT judged: #{Gori.plural(@given_up, "endpoint")} cut short or skipped, the origin stopped " \
                   "answering even the captured request — first: #{url}"
          end
          Gap.each do |gap|
            rules = @not_run.select { |(g, _), _| g == gap }
            next if rules.empty?
            ids = rules.map { |(_, id), n| "#{id} (#{Gori.plural(n, "endpoint")})" }.join(", ")
            out << case gap
            in .needs_unsafe?     then "not run, unsafe method — add #{unsafe} to include: #{ids}"
            in .needs_aggressive? then "not run, could change other records — add #{aggressive} to include: #{ids}"
            in .off_by_default?, .switched_off?
              "not run, #{gap.text} — turn on with #{enable}: #{ids}"
            end
          end
          @limits.each { |(id, limit), n| out << "partly tested: #{id} on #{Gori.plural(n, "endpoint")} — #{limit}" }
          unjudged.each do |u|
            out << "NOT judged: #{Gori.plural(u.probes, "probe")} got no complete answer (#{u.reason}), " \
                   "so #{u.rules.join(", ")} decided nothing there — first: #{u.url}"
          end
          out << "NOT judged: #{Gori.plural(@dropped_reasons, "more check")} failed for other reasons" if @dropped_reasons > 0
          out
        end

        # The same gaps by rule id alone, for the one-line verdict of a one-flow scan. The end of
        # that line gets cut, so what this request lost comes first and what every scan leaves out
        # comes last.
        def summary : Array(String)
          parts = unjudged.map { |u| "no complete answer (#{u.reason}): #{u.rules.join(", ")}" }
          parts << "partly tested: #{@limits.keys.map(&.[0]).join(", ")}" unless @limits.empty?
          {Gap::NeedsUnsafe, Gap::NeedsAggressive, Gap::SwitchedOff, Gap::OffByDefault}.each do |gap|
            ids = @not_run.keys.select(&.[0].==(gap)).map(&.[1])
            parts << "not run (#{gap.text}): #{ids.join(", ")}" unless ids.empty?
          end
          parts
        end

        def to_json(j : JSON::Builder) : Nil
          j.object do
            if url = @out_of_scope_url
              j.field("out_of_scope") { j.object { j.field "endpoints", @out_of_scope; j.field "first_url", url.scrub } }
            end
            if url = @given_up_url
              j.field("stopped_answering") { j.object { j.field "endpoints", @given_up; j.field "first_url", url.scrub } }
            end
            unless @not_run.empty?
              j.field("not_run") do
                j.array do
                  @not_run.each do |(gap, id), n|
                    j.object { j.field "rule", id; j.field "why", gap.text; j.field "endpoints", n }
                  end
                end
              end
            end
            unless @limits.empty?
              j.field("partly_tested") do
                j.array do
                  @limits.each do |(id, limit), n|
                    j.object { j.field "rule", id; j.field "limit", limit; j.field "endpoints", n }
                  end
                end
              end
            end
            unless @unjudged.empty?
              j.field("not_judged") do
                j.array do
                  unjudged.each do |u|
                    j.object do
                      j.field "reason", u.reason
                      j.field("rules") { j.array { u.rules.each { |id| j.string id } } }
                      j.field "unanswered_probes", u.probes
                      j.field "first_url", u.url
                    end
                  end
                end
              end
            end
            j.field "not_judged_other", @dropped_reasons if @dropped_reasons > 0
          end
        end

        private def count(into : Hash(K, Int32), key : K) : Nil forall K
          into[key] = (into[key]? || 0) + 1
        end
      end
    end
  end
end
