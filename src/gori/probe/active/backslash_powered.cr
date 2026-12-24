require "uri"
require "./types"
require "./differential"
require "./insertion_points"
require "./recent"
require "../../utf8"
require "../../miner/types"
require "../../proxy/codec/http1"
require "../../proxy/codec/content_decode"

module Gori
  module Probe
    module Active
      # Backslash-powered scanning (James Kettle, PortSwigger 2016 —
      # https://portswigger.net/research/backslash-powered-scanning-hunting-unknown-vulnerability-classes).
      # The idea: tell whether a parameter is treated as inert DATA or is fed to a server-side
      # string INTERPRETER (SQL, a template/expression engine, a shell, …) — without relying on a
      # specific error message — by exploiting how a backslash escapes.
      #
      # For each parameter it sends three requests that carry the param's ORIGINAL value with a
      # suffix appended:
      #   baseline  value          (unchanged)
      #   single    value\         (a lone trailing backslash)
      #   double    value\\        (an escaped, i.e. literal, backslash)
      # A value that is pure data is unaffected by either suffix, so all three responses match. But
      # inside a string interpreter the LONE `\` escapes the next character (often the closing
      # delimiter) and breaks parsing, while the DOUBLED `\\` is just a literal backslash and parses
      # cleanly. So the tell is an ASYMMETRY: `single` differs from `baseline` while `double` matches
      # it. That asymmetry — not any single error string — is what flags a probable injection surface.
      #
      # The comparison assumes the endpoint answers the same request the same way twice, so it sends
      # the baseline TWICE and reports nothing unless the two agree: on an endpoint that varies on
      # its own (an intermittent 503, a rate limiter, a rotating backend) noise landing on a `\` leg
      # but not its `\\` leg reproduces this exact asymmetry, once per probed param. Measuring the
      # endpoint against itself turns "we cannot tell" into a decline instead of a finding.
      #
      # A parameter that shows the asymmetry is then asked once more: its `\` leg is repeated and
      # must get the same answer again, and the captured request must still get its page, all under
      # URLs no cache has seen (`Differential::Baseline#held?`). One stray 503, or a page that draws
      # a random block for every URL a cache does not hold, does not repeat.
      #
      # This is the active scanner's first DIFFERENTIAL (multi-probe) rule: `plan` builds two
      # baselines plus a `\`/`\\` pair per param into `Plan.followups`, the analyzer sends them all,
      # and `detections_all` compares the responses. The differential compares BODIES, so HEAD is always
      # out; by default GET only (POST/PUT/… are never auto-probed — they mutate state), but an
      # explicit opt-in (Options#allow_unsafe: the manual per-flow scan or AGGRESSIVE mode) widens
      # it to any body-bearing method. Capped at MAX_PROBE_PARAMS params (raised under AGGRESSIVE)
      # so a wide param set can't blow up the request count. Insertion points come from the shared
      # `InsertionPoints` model (query today).
      class BackslashPowered < Rule
        # Probe at most this many params per flow (in enumeration order, across all locations).
        # Bounds the request count and keeps the automatic scan light-touch; a wider set is still
        # covered for its first params. AGGRESSIVE (opts.aggressive) raises the cap.
        MAX_PROBE_PARAMS            =  3
        MAX_PROBE_PARAMS_AGGRESSIVE = 10

        # Appended (URL-encoded, wire-ready, so it decodes to a real backslash server-side).
        SINGLE = "%5C"    # one backslash  →  value\
        DOUBLE = "%5C%5C" # two backslashes →  value\\
        # SINGLE as the repeat sends it: the same byte to every server, under a URL no cache has seen.
        SINGLE_AGAIN = "%5c"

        # How often the captured request is sent again, uncached, once a parameter shows the asymmetry.
        CONTROLS = 3

        def info : RuleInfo
          RuleInfo.new("backslash_powered", "Backslash-powered scanning",
            "Appends \\ and \\\\ to each query, form or JSON parameter; flags a parameter where the lone backslash " \
            "perturbs the response but the doubled one does not (server-side string interpretation).",
            Category::ACTIVE)
        end

        # TWO baselines + a (`\`, `\\`) pair per probed param: 1 param → 4 requests,
        # MAX_PROBE_PARAMS → 8, plus three controls and the repeated `\` legs when one of them shows
        # the asymmetry (`stop_after?`). Static annotation for the Rules sub-tab + the manual-run estimate
        # (the analyzer sends the exact count for the flow at hand).
        def requests_per_flow : Range(Int32, Int32)
          4..(2 + CONTROLS + 3 * MAX_PROBE_PARAMS)
        end

        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          s, slots = injectables(detail, opts, MAX_PROBE_PARAMS, MAX_PROBE_PARAMS_AGGRESSIVE) || return nil
          InsertionPoints.dedup_key("backslash_powered", detail, s.method, s.path, slots)
        end

        def limits(detail : Store::FlowDetail, opts : Options) : String?
          param_cap_limit(detail, opts, MAX_PROBE_PARAMS, MAX_PROBE_PARAMS_AGGRESSIVE)
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          s, slots = injectables(detail, opts, MAX_PROBE_PARAMS, MAX_PROBE_PARAMS_AGGRESSIVE) || return nil
          baseline = InsertionPoints.build(detail, InsertionPoints::NO_CHANGES)
          # A SECOND, identical baseline, sent first among the follow-ups. The whole rule is a
          # difference test against the baseline fingerprint, which silently assumed the endpoint
          # answers the same request the same way twice. When it does not — an intermittent 503, a
          # rate limiter kicking in, a health-checked backend rotating — noise that happens to land
          # on a `\` leg and not its `\\` leg reproduces the exact asymmetry this rule reports, and
          # every param gets its own roll of that die. Measuring the endpoint against itself costs
          # one request and turns "we cannot tell" into a decline instead of a finding.
          followups = [InsertionPoints.build(detail, InsertionPoints::NO_CHANGES)]
          params = [] of Param
          slots.each do |slot|
            # Order matters: single (`\`) then double (`\\`) — detections_all reads them back at
            # results[2 + 2*i] / results[3 + 2*i] for the i-th param (results[0] and results[1]
            # are the two baselines).
            followups << InsertionPoints.build(detail, [{slot, InsertionPoints::Change.new(suffix: SINGLE)}])
            followups << InsertionPoints.build(detail, [{slot, InsertionPoints::Change.new(suffix: DOUBLE)}])
            params << Param.new(slot.loc.label, slot.name, slot.raw_value)
          end
          # The controls, then the repeated `\` leg per param, each under a URL of its own.
          CONTROLS.times { followups << uncached(baseline) }
          slots.each { |slot| followups << InsertionPoints.build(detail, [{slot, InsertionPoints::Change.new(suffix: SINGLE_AGAIN)}]) }
          key = InsertionPoints.dedup_key("backslash_powered", detail, s.method, s.path, slots)
          Plan.new(baseline, params, key, followups)
        end

        # At two baselines that disagree, which nothing can be measured against; after the pairs
        # when no param shows the asymmetry; after the controls when the page did not hold; and
        # after each repeated leg, unless a param still waits for its own.
        def stop_after?(plan : Plan, results : Array(Repeater::Result)) : Bool
          pairs = 2 + 2 * plan.params.size
          repeated = results.size - pairs - CONTROLS
          # Asked after every request, and a page costs milliseconds to read, so first whether this
          # is a point to decide at.
          return false unless results.size.in?(2, pairs) || repeated >= 0
          base = baseline(results) || return true
          return false if results.size == 2
          return !held?(results, pairs, base) if repeated == 0
          repeated = {repeated, 0}.max
          (repeated...plan.params.size).none? { |i| broken_by_single(results, i, base) }
        end

        # Compare the responses: for each probed param, fire when the lone `\` changed the response
        # (status, a surfaced interpreter error, or the page's shape) AND the doubled `\\` reverted
        # to baseline AND the repeated `\` got the first one's answer again. One grouped Detection
        # per host, listing the affected params.
        # results = [baseline, baseline2, single_0, double_0, single_1, double_1, …, control ×3, again_0, again_1, …].
        def detections_all(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          base = baseline(results) || return [] of Detection
          pairs = 2 + 2 * plan.params.size
          return [] of Detection unless held?(results, pairs, base)
          hits = [] of String
          leg = nil.as(Int32?)
          plan.params.each_with_index do |param, i|
            single = broken_by_single(results, i, base) || next
            again = results[pairs + CONTROLS + i]?
            next unless again && Evidence.complete?(again) && base.same?(answer(again), single)
            hits << "#{param.name}#{describe_break(base.answer, single)}"
            leg ||= 2 + 2 * i
          end
          return [] of Detection if hits.empty?
          [Detection.new("backslash_powered", Category::ACTIVE, detail.row.host, detail.row.url,
            "Server-side string interpretation (backslash escaping)", Store::Severity::Medium,
            hits.join(", ")[0, 120], detail.row.id, leg: leg || 0)]
        rescue
          [] of Detection
        end

        # The `\` leg's answer when param `i` shows the asymmetry that marks an escape being
        # interpreted, else nil. A reflecting/echoing endpoint changes for BOTH the `\` and `\\`
        # forms (no asymmetry) and is never flagged here.
        #
        # A TRUNCATED leg (origin closed early, or the capture ceiling) is `ok?` but carries a short
        # body, so its answer is not the whole response: a flake landing on the `\` leg and not
        # its `\\` twin would reproduce the exact asymmetry with no escaping involved.
        private def broken_by_single(results : Array(Repeater::Result), i : Int32, base : Baseline) : Answer?
          single = results[2 + 2 * i]?
          double = results[3 + 2 * i]?
          return nil unless single && double && Evidence.complete?(single) && Evidence.complete?(double)
          broken = answer(single)
          broken if !base.same?(broken, base.answer) && base.same?(answer(double), base.answer)
        end

        # Single-response fallback (module facade / a one-shot caller): the differential needs the
        # follow-up probes, so one response alone yields nothing. The analyzer always calls
        # detections_all with the full set.
        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          detections_all(plan, [result], detail)
        end

        # One response as this rule compares it: its status and page, and a coarse interpreter-error
        # class (nil when the body shows none). `size` is for the evidence line alone.
        record Answer, page : Differential::Page, error : String?, size : Int32

        # The captured request's answer, and whether both baselines had one shape. An endpoint that
        # answers itself word for word once numbers, ids and dates are normalised is compared by
        # that shape, which sees a body that changes completely with no status flip and no error
        # text; one that does not is compared on the status and the error class alone, rather than
        # losing the check entirely.
        record Baseline, answer : Answer, exact : Bool do
          def same?(a : Answer, b : Answer) : Bool
            a.page.status == b.page.status && a.error == b.error && (!exact || a.page.shape == b.page.shape)
          end
        end

        # nil when either baseline is missing, truncated or failed to send, or when the two disagree
        # even without the shape: an endpoint whose answer to one request varies on its own cannot
        # support a difference test, so every asymmetry would be a coin flip.
        private def baseline(results : Array(Repeater::Result)) : Baseline?
          first, second = results[0]?, results[1]?
          return nil unless first && second && Evidence.complete?(first) && Evidence.complete?(second)
          a, b = answer(first), answer(second)
          base = Baseline.new(a, a.page.same_shape?(b.page))
          base if base.same?(a, b)
        end

        private def held?(results : Array(Repeater::Result), at : Int32, base : Baseline) : Bool
          controls = results[at, CONTROLS]? || return false
          return false unless controls.size == CONTROLS && controls.all? { |r| Evidence.answered?(r) }
          answers = controls.map { |r| answer(r) }
          first = answers.first
          return false unless answers.all? { |other| base.same?(first, other) }
          base.same?(first, base.answer) || first.page.names_buster || first.page.refused?(base.answer.page)
        end

        private def answer(result : Repeater::Result) : Answer
          body = decoded_text(result)
          error = ERRORS.fetch(body) { error_signature_of(body) }
          Answer.new(Differential.answer(probe_status(result), result.head, body), error, body.bytesize)
        end

        private ERRORS = Recent(String, String?).new(8)

        # Known server-side interpreter/parser error fingerprints. Presence is a strong signal, but
        # it only STRENGTHENS the differential (severity/evidence) — the rule fires on the `\` vs
        # `\\` asymmetry whether or not a signature matched (e.g. a bare 200→500 flip).
        ERROR_SIGNATURES = {
          "SQL"    => Utf8.tolerant(/you have an error in your sql syntax|sqlstate|unclosed quotation mark|quoted string not properly terminated|unterminated quoted string|warning: mysql|mysqli|pg::|psql|ora-0|odbc|sqlite/i),
          "syntax" => Utf8.tolerant(/unterminated string|unexpected end of|unexpected token|syntaxerror|parse error|invalid escape|eol while scanning/i),
        }

        private def error_signature_of(body : String) : String?
          ERROR_SIGNATURES.each { |label, pattern| return label if pattern.matches?(body) }
          nil
        end

        # A short human tag for the evidence line: prefer the interpreter-error class, else the
        # status flip, else nothing (a difference the fingerprint can't name).
        private def describe_break(base : Answer, single : Answer) : String
          if err = single.error
            " (#{err} error)"
          elsif single.page.status != base.page.status
            " (#{base.page.status}→#{single.page.status})"
          else
            # Same status, no recognised error string, but another page.
            " (body #{base.size}→#{single.size} bytes)"
          end
        end
      end
    end
  end
end
