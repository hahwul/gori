require "./types"
require "./insertion_points"
require "../../proxy/codec/http1"
require "../../proxy/codec/content_decode"
require "./differential"

module Gori
  module Probe
    module Active
      # Boolean-based blind SQL injection. Where `error_based_sqli` needs the backend to LEAK a
      # verbose parser diagnostic, this rule confirms an injection that produces NO error and NO
      # visible reflection — the classic blind case — by asking the endpoint a pair of questions
      # whose only difference is a SQL truth value.
      #
      # For each param it appends a breakout that keeps the statement valid but forces the injected
      # predicate TRUE (`… AND '1'='1`) and, separately, FALSE (`… AND '1'='2`). If the value is
      # concatenated into a SQL WHERE, the TRUE leg returns the SAME rows as the baseline (the extra
      # always-true clause is a no-op) while the FALSE leg returns a DIFFERENT page (typically empty
      # / "not found"). The tell is that differential BETWEEN the two probe legs — not probe-vs-
      # baseline, which `error_based_sqli` already covers and which a blind injection never trips.
      #
      # "The same page" is `Differential`'s question: a SimHash within the crawler's radius, which
      # tolerates a page that varies a little and sees "full vs empty", or an equal `Fuzz::Shape`
      # when both baselines had one, which sees a single missing row on a page of any size. The
      # payload's own echo (raw, HTML-escaped, percent-encoded or JSON-escaped) is taken out of the
      # body before the second one, so a results page that prints the search term still compares.
      #
      # Four false-positive guards stack (the first two in the shape `backslash_powered` uses):
      #   * a SECOND identical baseline (results[1]) proves the endpoint answers the same request
      #     the same way twice. A self-varying page (an A/B split, a rotating backend, a rate
      #     limiter) whose two baselines already disagree cannot support a difference test, so the
      #     whole flow DECLINES rather than reading its own jitter as a boolean oracle.
      #   * the TRUE leg must match the baseline. That is what suppresses REFLECTION: an endpoint
      #     that echoes the payload renders the `AND '1'='1` text into its body, so the TRUE leg
      #     differs from the baseline and the param is skipped. It also suppresses an INERT param,
      #     whose TRUE and FALSE legs are both unchanged, so the FALSE leg matches the baseline and
      #     the differential is empty. Only "TRUE == baseline AND FALSE != baseline" fires.
      #   * a FALSE leg answered 408/429/503/504 declines its pair. Each leg is sent once, so a
      #     single transient refusal on the FALSE leg alone would read as the oracle. 404, 500 and
      #     502 stay signals: a handler that crashes on an empty result is a 502 behind API Gateway,
      #     an ALB or nginx in front of a dying worker.
      #
      #   * a candidate is asked again with other literals (`'3'='3` / `'3'='4`) and must answer the
      #     same way. A page that rotates between variants can hand the FALSE leg alone the odd one
      #     once, and a search engine can rank on the literal `2`. Those requests are sent only on
      #     a candidate (`stop_after?`), so an ordinary parameter still costs one pair.
      #
      # A confirmed blind injection is a stronger, more directly exploitable result than a single
      # error echo, so this reports Critical — outranking `error_based_sqli`'s High. Insertion
      # points come from the shared `InsertionPoints` model (query/form/json). The differential
      # reads BODIES, so HEAD is always out; by default GET only, widened to body-bearing methods
      # under `allow_unsafe` (manual per-flow scan / AGGRESSIVE), exactly like the sibling rules.
      class BooleanBlindSqli < Rule
        # Probe at most this many params per flow (enumeration order, across all locations). The
        # default keeps the automatic scan light-touch and — with the single default breakout —
        # bounds a flow without a candidate at 2 baselines + 2 legs × 3 params = 8 requests, the
        # same ceiling the other default-ON differential rules hold to. AGGRESSIVE raises both the
        # cap and the breakout set (below).
        MAX_PROBE_PARAMS            =  3
        MAX_PROBE_PARAMS_AGGRESSIVE = 10

        # Statuses a limiter or an overloaded gateway answers with.
        TRANSIENT_STATUSES = {408, 429, 503, 504}

        # A value that sits in SQL unquoted, where only `NUMERIC_CTX` lands (see `limits`).
        NUMERIC_VALUE = /\A-?\d+(?:\.\d+)?\z/

        # A TRUE/FALSE breakout pair, URL-encoded (wire-ready) so `InsertionPoints::Change#suffix`
        # splices it onto the param's raw value with no re-encode (the RAW strategy). The two legs
        # differ ONLY in the trailing digit (`1` vs `2`), so a reflected pair moves the body by a
        # single token in BOTH legs — which the TRUE-leg-matches-baseline guard rejects before the
        # legs are ever compared to each other.
        # `confirm_*` ask the same question with other literals. `echo` matches the decoded
        # payload in any of the four, as a page may print it.
        record Breakout, label : String, truthy : String, falsy : String,
          confirm_truthy : String, confirm_falsy : String, echo : Regex

        # The spellings a page prints one payload byte in.
        private QUOTE = %q((?:'|&#0?39;|&#x27;|&apos;|%27|\\u0027))
        private GAP   = %q((?: |\+|%20|&nbsp;))
        private EQUAL = %q((?:=|%3D|&#x3D;|\\u003d))

        # Single-quote STRING context: `' AND '1'='1` / `' AND '1'='2`. Chosen as the sole default
        # because quoted-string parameters (search, name/username lookups, filters) are the blind-
        # SQLi surface `error_based_sqli` most often misses: a break there frequently returns rows,
        # not a parser error, so the loud rule stays silent. A numeric-context value wrapped in this
        # breakout errors out (`42' AND '1'='1`), so the TRUE leg diverges from the baseline and the
        # param declines — no false positive, just no coverage, which AGGRESSIVE's numeric breakout
        # fills.
        STRING_CTX = Breakout.new("string",
          "%27%20AND%20%271%27%3D%271", # ' AND '1'='1
          "%27%20AND%20%271%27%3D%272", # ' AND '1'='2
          "%27%20AND%20%273%27%3D%273", # ' AND '3'='3
          "%27%20AND%20%273%27%3D%274", # ' AND '3'='4
          /#{QUOTE}#{GAP}AND#{GAP}#{QUOTE}[13]#{QUOTE}#{EQUAL}#{QUOTE}[1-4]/i        )

        # LIKE '%…%' context: `%' AND '1%'='1` / `%' AND '1%'='2`. The usual shape of a search box,
        # where STRING_CTX cannot land: the `%'` the query itself appends closes the last literal,
        # so `'1'='1%'` is false and its TRUE leg returns nothing. AGGRESSIVE-only, for its cost.
        LIKE_CTX = Breakout.new("like",
          "%25%27%20AND%20%271%25%27%3D%271", # %' AND '1%'='1
          "%25%27%20AND%20%271%25%27%3D%272", # %' AND '1%'='2
          "%25%27%20AND%20%273%25%27%3D%273", # %' AND '3%'='3
          "%25%27%20AND%20%273%25%27%3D%274", # %' AND '3%'='4
          /(?:%25|%)#{QUOTE}#{GAP}AND#{GAP}#{QUOTE}[13](?:%25|%)#{QUOTE}#{EQUAL}#{QUOTE}[1-4]/i        )

        # NUMERIC context: ` AND 1=1` / ` AND 1=2`. AGGRESSIVE-only (each breakout adds a pair per
        # parameter), for `id=42`-style numeric parameters where the string breakout above cannot land.
        NUMERIC_CTX = Breakout.new("numeric",
          "%20AND%201%3D1", #  AND 1=1
          "%20AND%201%3D2", #  AND 1=2
          "%20AND%203%3D3", #  AND 3=3
          "%20AND%203%3D4", #  AND 3=4
          /#{GAP}AND#{GAP}[13]#{EQUAL}[1-4]/i        )

        def info : RuleInfo
          RuleInfo.new("sqli_boolean_based", "Boolean-based blind SQL injection",
            "Appends an always-true and an always-false SQL predicate to each parameter; flags a " \
            "parameter whose true leg matches the baseline while its false leg diverges (blind " \
            "injection with no error and no reflection).",
            Category::ACTIVE)
        end

        # 2 baselines + a (false, true) pair per param per breakout, and as much again to confirm a
        # candidate. Default (one breakout, ≤3 params) → 4..8, up to 14 with a candidate; AGGRESSIVE
        # sends more (three breakouts, ≤10 params) but the sub-tab annotation reports the default
        # posture, like the sibling rules.
        def requests_per_flow : Range(Int32, Int32)
          2 + 2..(2 + 4 * MAX_PROBE_PARAMS)
        end

        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          s, slots = injectables(detail, opts, MAX_PROBE_PARAMS, MAX_PROBE_PARAMS_AGGRESSIVE) || return nil
          key_string(detail, s.method, s.path, slots, opts)
        end

        def limits(detail : Store::FlowDetail, opts : Options) : String?
          _, slots = injectables(detail, opts, MAX_PROBE_PARAMS, MAX_PROBE_PARAMS_AGGRESSIVE) || return nil
          numeric = !opts.aggressive && slots.any? { |s| NUMERIC_VALUE.matches?(s.value.scrub) }
          context = "a numeric value was tested as a quoted string only; aggressive adds the numeric form" if numeric
          [param_cap_limit(detail, opts, MAX_PROBE_PARAMS, MAX_PROBE_PARAMS_AGGRESSIVE), context].compact.join("; ").presence
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          s, slots = injectables(detail, opts, MAX_PROBE_PARAMS, MAX_PROBE_PARAMS_AGGRESSIVE) || return nil
          breakouts = breakouts(opts)
          # results[0] = baseline; results[1] = a second identical baseline (the stability guard).
          baseline = InsertionPoints.build(detail, InsertionPoints::NO_CHANGES)
          followups = [InsertionPoints.build(detail, InsertionPoints::NO_CHANGES)]
          # Per param, one (false, true) pair per breakout, laid out CONTIGUOUSLY so
          # detections_all can read a param's legs as a run without knowing which breakout set
          # was used (it derives the per-param leg count from the plan; see `layout`).
          # FALSE goes first: a rate limiter or WAF that trips mid-sequence can then only make
          # the LATER leg (TRUE) diverge, which declines, instead of forging the oracle.
          # The confirming pairs follow all of them, in the same order.
          {false, true}.each do |confirm|
            slots.each do |slot|
              breakouts.each do |b|
                {confirm ? b.confirm_falsy : b.falsy, confirm ? b.confirm_truthy : b.truthy}.each do |suffix|
                  followups << InsertionPoints.build(detail, [{slot, InsertionPoints::Change.new(suffix: suffix)}])
                end
              end
            end
          end
          params = slots.map { |slot| Param.new(slot.loc.label, slot.name, slot.raw_value) }
          key = key_string(detail, s.method, s.path, slots, opts)
          Plan.new(baseline, params, key, followups)
        end

        # After the baselines when they disagree, after the first pairs when none is a candidate,
        # and between two confirming pairs once no candidate is left to confirm.
        def stop_after?(plan : Plan, results : Array(Repeater::Result)) : Bool
          return false if results.size < 2
          return baseline(results).nil? if results.size == 2
          per = layout(plan) || return true
          pairs = plan.params.size * per
          sent = results.size - 2
          return false if sent < 2 * pairs || sent.odd?
          base = baseline(results) || return true
          (sent // 2 - pairs...pairs).none? { |i| oracle?(results, i, per, base) }
        end

        # results[0], results[1] are the two baselines; a param's legs follow contiguously as
        # (false, true) pairs, one pair per breakout, then the confirming pairs in the same order.
        # Fire a param when ANY of its breakouts shows TRUE≈baseline AND FALSE≉baseline both times.
        # One grouped Critical Detection per host.
        def detections_all(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          base = baseline(results) || return [] of Detection
          per = layout(plan) || return [] of Detection
          pairs = plan.params.size * per
          hits = [] of String
          leg = nil.as(Int32?)
          plan.params.each_with_index do |param, i|
            at = (i * per...(i + 1) * per).find { |k| oracle?(results, k, per, base) && oracle?(results, pairs + k, per, base) } || next
            hits << "param `#{param.name}`"
            leg ||= 2 + 2 * at # the false leg of that pair
          end
          return [] of Detection if hits.empty?
          [Detection.new("sqli_boolean_based", Category::ACTIVE, detail.row.host, detail.row.url,
            "Boolean-based blind SQL injection (true/false differential)", Store::Severity::Critical,
            hits.join(", ")[0, 120], detail.row.id, leg: leg || 0)]
        rescue
          [] of Detection
        end

        # Single-response fallback (module facade / one-shot caller): the differential needs the
        # two baselines + the leg pairs, so one response alone declines. The analyzer always calls
        # detections_all with the full set.
        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          detections_all(plan, [result], detail)
        end

        # Breakouts per param: half its legs are pairs, and half of those are the confirming ones.
        private def layout(plan : Plan) : Int32?
          legs = legs_per_param(plan) || return nil
          legs.divisible_by?(4) ? legs // 4 : nil
        end

        # Whether pair `index` (counted from the first one after the baselines) shows the boolean
        # oracle. A failed/truncated leg makes the comparison unreliable, so it is no oracle.
        private def oracle?(results : Array(Repeater::Result), index : Int32, per : Int32,
                            base : Differential::Baseline) : Bool
          falsy = results[2 + index * 2]?
          truthy = results[3 + index * 2]?
          return false unless truthy && falsy && Evidence.complete?(truthy) && Evidence.complete?(falsy)
          return false if TRANSIENT_STATUSES.includes?(probe_status(falsy))
          echo = BREAKOUTS[index % per].echo
          base.oracle?(page(truthy, echo), page(falsy, echo))
        end

        # nil to DECLINE the whole flow: a missing/failed/truncated baseline, or two baselines that
        # disagree, where every boolean differential below would be a coin flip.
        private def baseline(results : Array(Repeater::Result)) : Differential::Baseline?
          a, b = results[0]?, results[1]?
          return nil unless a && b && Evidence.complete?(a) && Evidence.complete?(b)
          Differential.baseline(page(a), page(b))
        end

        private def page(result : Repeater::Result, echo : Regex? = nil) : Differential::Page
          body = decoded_body(result.head, result.body) || Bytes.empty
          text = Utf8.text(body)
          text = text.gsub(echo, "") if echo
          Differential.page(probe_status(result), body, text.to_slice)
        end

        # The breakout set for this scan: the string-context pair by default, plus the numeric and
        # LIKE ones under AGGRESSIVE. A default scan's is a prefix of BREAKOUTS, so a pair's place
        # in its param's run names its breakout.
        BREAKOUTS = [STRING_CTX, NUMERIC_CTX, LIKE_CTX]

        private def breakouts(opts : Options) : Array(Breakout)
          opts.aggressive ? BREAKOUTS : BREAKOUTS.first(1)
        end

        # Suffix with |aggr under aggressive opts: aggressive introduces numeric breakout
        # contexts (not just string contexts), so the ACTIVE↔AGGRESSIVE backfill re-arm must
        # not suppress an already-seen surface before the wider breakouts run.
        private def key_string(detail : Store::FlowDetail, method : String, path : String,
                               slots : Array(InsertionPoints::Slot), opts : Options) : String
          "#{InsertionPoints.dedup_key("sqli_boolean_based", detail, method, path, slots)}#{opts.aggressive ? "|aggr" : ""}"
        end
      end
    end
  end
end
