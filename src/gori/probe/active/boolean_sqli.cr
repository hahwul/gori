require "./types"
require "./insertion_points"
require "./paired_rule"
require "../../utf8"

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
      #   * a candidate is asked again with other literals (`'3'='3` / `'3'='4`) and must answer the
      #     same way, since a search engine can rank on the literal `2`; and the captured request must
      #     still get its page under a URL no cache has seen (`PairedRule`). Those requests are sent
      #     only on a candidate, so an ordinary parameter costs its first pairs alone.
      #
      # A confirmed blind injection is a stronger, more directly exploitable result than a single
      # error echo, so this reports Critical — outranking `error_based_sqli`'s High. Insertion
      # points come from the shared `InsertionPoints` model (query/form/json). The differential
      # reads BODIES, so HEAD is always out; by default GET only, widened to body-bearing methods
      # under `allow_unsafe` (manual per-flow scan / AGGRESSIVE), exactly like the sibling rules.
      class BooleanBlindSqli < PairedRule
        # Probe at most this many params per flow (enumeration order, across all locations). The
        # default keeps the automatic scan light-touch: a flow without a candidate costs 2 baselines
        # + 2 legs per param, 8 requests for three, and 2 more for each param whose value is a
        # number. AGGRESSIVE raises both the cap and the breakout set (`contexts`).
        MAX_PROBE_PARAMS            =  3
        MAX_PROBE_PARAMS_AGGRESSIVE = 10

        # Statuses a limiter or an overloaded gateway answers with.
        TRANSIENT_STATUSES = {408, 429, 503, 504}

        # A value that may sit in SQL unquoted, where only `NUMERIC_CTX` lands.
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

        # Single-quote STRING context: `' AND '1'='1` / `' AND '1'='2`. Asked of every parameter,
        # because quoted-string parameters (search, name/username lookups, filters) are the blind-
        # SQLi surface `error_based_sqli` most often misses: a break there frequently returns rows,
        # not a parser error, so the loud rule stays silent. A numeric-context value wrapped in this
        # breakout errors out (`42' AND '1'='1`), so the TRUE leg diverges from the baseline and the
        # pair declines — no false positive, just no coverage, which NUMERIC_CTX fills.
        STRING_CTX = Breakout.new("string",
          "%27%20AND%20%271%27%3D%271", # ' AND '1'='1
          "%27%20AND%20%271%27%3D%272", # ' AND '1'='2
          "%27%20AND%20%273%27%3D%273", # ' AND '3'='3
          "%27%20AND%20%273%27%3D%274", # ' AND '3'='4
          Utf8.tolerant(/#{QUOTE}#{GAP}AND#{GAP}#{QUOTE}[13]#{QUOTE}#{EQUAL}#{QUOTE}[1-4]/i)        )

        # LIKE '%…%' context: `%' AND '1%'='1` / `%' AND '1%'='2`. The usual shape of a search box,
        # where STRING_CTX cannot land: the `%'` the query itself appends closes the last literal,
        # so `'1'='1%'` is false and its TRUE leg returns nothing. AGGRESSIVE-only, for its cost.
        LIKE_CTX = Breakout.new("like",
          "%25%27%20AND%20%271%25%27%3D%271", # %' AND '1%'='1
          "%25%27%20AND%20%271%25%27%3D%272", # %' AND '1%'='2
          "%25%27%20AND%20%273%25%27%3D%273", # %' AND '3%'='3
          "%25%27%20AND%20%273%25%27%3D%274", # %' AND '3%'='4
          Utf8.tolerant(/(?:%25|%)#{QUOTE}#{GAP}AND#{GAP}#{QUOTE}[13](?:%25|%)#{QUOTE}#{EQUAL}#{QUOTE}[1-4]/i)        )

        # NUMERIC context: ` AND 1=1` / ` AND 1=2`, for `id=42`-style parameters where the string
        # breakout above cannot land. By default only a value that is a number gets this second
        # pair: `WHERE id = alice` is no query an application runs. A number can sit in quotes too
        # (`WHERE zip = '42'`), so it adds to the string pair rather than replacing it.
        NUMERIC_CTX = Breakout.new("numeric",
          "%20AND%201%3D1", #  AND 1=1
          "%20AND%201%3D2", #  AND 1=2
          "%20AND%203%3D3", #  AND 3=3
          "%20AND%203%3D4", #  AND 3=4
          Utf8.tolerant(/#{GAP}AND#{GAP}[13]#{EQUAL}[1-4]/i)        )

        def info : RuleInfo
          RuleInfo.new("sqli_boolean_based", "Boolean-based blind SQL injection",
            "Appends an always-true and an always-false SQL predicate to each parameter; flags a " \
            "parameter whose true leg matches the baseline while its false leg diverges (blind " \
            "injection with no error and no reflection).",
            Category::ACTIVE)
        end

        # 2 baselines + a (false, true) pair per param per breakout; three controls and as many
        # pairs again to confirm a candidate. Default (≤3 params, two breakouts for a number) →
        # 4..14, up to 29 with a candidate; AGGRESSIVE sends more (three breakouts, ≤10 params) but
        # the sub-tab annotation reports the default posture, like the sibling rules.
        def requests_per_flow : Range(Int32, Int32)
          2 + 2..(2 + CONTROLS + 8 * MAX_PROBE_PARAMS)
        end

        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          s, slots = injectables(detail, opts, MAX_PROBE_PARAMS, MAX_PROBE_PARAMS_AGGRESSIVE) || return nil
          key_string(detail, s.method, s.path, slots, opts)
        end

        def limits(detail : Store::FlowDetail, opts : Options) : String?
          param_cap_limit(detail, opts, MAX_PROBE_PARAMS, MAX_PROBE_PARAMS_AGGRESSIVE)
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          s, slots = injectables(detail, opts, MAX_PROBE_PARAMS, MAX_PROBE_PARAMS_AGGRESSIVE) || return nil
          # Per param, one (false, true) pair per breakout, laid out CONTIGUOUSLY (`owners`).
          first, again = {false, true}.map do |confirm|
            slots.flat_map do |slot|
              contexts(slot.raw_value, opts.aggressive).flat_map do |b|
                [confirm ? b.confirm_falsy : b.falsy, confirm ? b.confirm_truthy : b.truthy].map do |suffix|
                  InsertionPoints.build(detail, [{slot, InsertionPoints::Change.new(suffix: suffix)}])
                end
              end
            end
          end
          params = slots.map { |slot| Param.new(slot.loc.label, slot.name, slot.raw_value) }
          Plan.new(InsertionPoints.build(detail, InsertionPoints::NO_CHANGES), params,
            key_string(detail, s.method, s.path, slots, opts), paired_followups(detail, first, again))
        end

        # Fire a param when ANY of its breakouts shows TRUE≈baseline AND FALSE≉baseline both times.
        # One grouped Critical Detection per host.
        def detections_all(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          owner = owners(plan)
          hits = confirmed(plan, results).uniq! { |pair| owner[pair] }
          return [] of Detection if hits.empty?
          names = hits.map { |pair| "param `#{plan.params[owner[pair]].name}`" }
          [Detection.new("sqli_boolean_based", Category::ACTIVE, detail.row.host, detail.row.url,
            "Boolean-based blind SQL injection (true/false differential)", Store::Severity::Critical,
            names.join(", ")[0, 120], detail.row.id, leg: unlike_leg(hits.first))]
        rescue
          [] of Detection
        end

        # Single-response fallback (module facade / one-shot caller): the differential needs the
        # two baselines + the leg pairs, so one response alone declines. The analyzer always calls
        # detections_all with the full set.
        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          detections_all(plan, [result], detail)
        end

        # The param, by index, that each pair of the plan probes. Only AGGRESSIVE sends every
        # breakout for every param: no value gets the LIKE one by default.
        private def owners(plan : Plan) : Array(Int32)
          every = pair_count(plan) == BREAKOUTS.size * plan.params.size
          plan.params.each_with_index.flat_map { |(param, i)| Array.new(contexts(param.canary, every).size, i) }.to_a
        end

        # Every breakout's echo is taken out, not only the pair's own: the longer ones hold none of
        # the others, so this cannot touch the page.
        private def leg_page(result : Repeater::Result, index : Int32, unlike : Bool) : Differential::Page?
          status = probe_status(result)
          return nil if unlike && TRANSIENT_STATUSES.includes?(status)
          Differential.answer(status, result.head, without_echo(decoded_text(result)))
        end

        private def without_echo(text : String) : String
          return text unless ECHO.matches?(text)
          BREAKOUTS.reduce(text) { |rest, b| rest.gsub(b.echo, "") }
        end

        BREAKOUTS = [STRING_CTX, NUMERIC_CTX, LIKE_CTX]

        # What every `echo` holds. PCRE looks for its first letters far faster than for the many
        # spellings of a quote that the patterns themselves start with.
        ECHO = Utf8.tolerant(/AND#{GAP}#{QUOTE}?[13](?:%25|%)?#{QUOTE}?#{EQUAL}/i)

        # The breakouts one param gets, by its captured value as spelled.
        private def contexts(raw_value : String, aggressive : Bool) : Array(Breakout)
          return BREAKOUTS if aggressive
          BREAKOUTS.first(numeric?(raw_value) ? 2 : 1)
        end

        private def numeric?(raw_value : String) : Bool
          NUMERIC_VALUE.matches?(raw_value.scrub)
        end

        # Suffix with |aggr under aggressive opts: aggressive adds breakouts, so the
        # ACTIVE↔AGGRESSIVE backfill re-arm must not suppress an already-seen surface before the
        # wider breakouts run. By default `|num` names the params that get the numeric pair, so an
        # earlier `?q=alice` does not stand for a later `?q=42`.
        private def key_string(detail : Store::FlowDetail, method : String, path : String,
                               slots : Array(InsertionPoints::Slot), opts : Options) : String
          key = InsertionPoints.dedup_key("sqli_boolean_based", detail, method, path, slots)
          return "#{key}|aggr" if opts.aggressive
          numbers = slots.select { |s| numeric?(s.raw_value) }.map(&.name).sort!
          numbers.empty? ? key : "#{key}|num:#{numbers.join(',')}"
        end
      end
    end
  end
end
