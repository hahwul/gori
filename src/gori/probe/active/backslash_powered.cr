require "html"
require "uri"
require "./types"
require "./differential"
require "./insertion_points"
require "./paired_rule"
require "./boolean_sqli"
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
      # The order of the requests, and what keeps an endpoint that varies on its own (an intermittent
      # 503, a rate limiter, a rotating backend) from reproducing this exact asymmetry, are
      # `PairedRule`'s: `\` is the leg that must be unlike the captured page and `\\` the one that must
      # be like it. A page is also told from another by the error message it shows, which is one word
      # on a page of many KB.
      #
      # The differential compares BODIES, so HEAD is always out; by default GET only (POST/PUT/… are
      # never auto-probed — they mutate state), but an explicit opt-in (Options#allow_unsafe: the
      # manual per-flow scan or AGGRESSIVE mode) widens it to any body-bearing method. Capped at
      # MAX_PROBE_PARAMS params (raised under AGGRESSIVE) so a wide param set can't blow up the request
      # count. Insertion points come from the shared `InsertionPoints` model.
      class BackslashPowered < PairedRule
        include QuotedFirst

        # Probe at most this many params per flow (in enumeration order, across all locations).
        # Bounds the request count and keeps the automatic scan light-touch; a wider set is still
        # covered for its first params. AGGRESSIVE (opts.aggressive) raises the cap.
        MAX_PROBE_PARAMS            =  6
        MAX_PROBE_PARAMS_AGGRESSIVE = 10

        # Appended (URL-encoded, wire-ready, so it decodes to a real backslash server-side): one
        # backslash and two, as each round spells them. The bytes are the same to every server, and
        # the URL is one no cache has seen, except the last single one, which has no third spelling.
        SUFFIXES = [{"%5C", "%5C%5C"}, {"%5c", "%5c%5c"}, {"%5C", "%5C%5c"}]

        def info : RuleInfo
          RuleInfo.new("backslash_powered", "Backslash-powered scanning",
            "Appends \\ and \\\\ to each query, form or JSON parameter; flags a parameter where the lone backslash " \
            "perturbs the response but the doubled one does not (server-side string interpretation).",
            Category::ACTIVE)
        end

        # One request for the captured page and one per param that nothing interprets;
        # `PairedRule` has what a candidate adds. Static annotation for the Rules sub-tab + the
        # manual-run estimate (the analyzer sends the exact count for the flow at hand).
        def requests_per_flow : Range(Int32, Int32)
          2..PairedRule.most(MAX_PROBE_PARAMS, gates: MAX_PROBE_PARAMS)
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
          pair = ->(slot : InsertionPoints::Slot, round : Int32) do
            SUFFIXES[round].map { |suffix| InsertionPoints.build(detail, [{slot, InsertionPoints::Change.new(suffix: suffix)}]) }
          end
          followups = paired_followups(detail, slots.map { |slot| pair.call(slot, 0) },
            slots.flat_map { |slot| (1..REPEATS).map { |round| pair.call(slot, round) } }, ErrorBasedSqli.quotes(detail, slots))
          Plan.new(InsertionPoints.build(detail, InsertionPoints::NO_CHANGES),
            slots.map { |slot| Param.new(slot.loc.label, slot.name, slot.value) },
            InsertionPoints.dedup_key("backslash_powered", detail, s.method, s.path, slots), followups, shared: 1 + slots.size, again: 1 + slots.size)
        end

        # What refuses a number with quotes behind it as no number has no use for one with a backslash.
        private def barred?(plan : Plan, results : Array(Repeater::Result), index : Int32) : Bool
          return true if super
          quotes = results[1 + index]?
          !quotes.nil? && Evidence.complete?(quotes) && probe_status(quotes).in?(400, 422) &&
            probe_status(results[0]) != probe_status(quotes) && BooleanBlindSqli::NUMERIC_VALUE.matches?(plan.params[index].canary.scrub)
        end

        # One grouped Detection per host, listing the params whose lone `\` changed the response
        # (status, a surfaced interpreter error, or the page) every time while the doubled `\\` did
        # not. A reflecting/echoing endpoint changes for BOTH forms and is never flagged here.
        def detections_all(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          hits = confirmed(plan, results)
          return [] of Detection if hits.empty?
          base = page(plan, results[0])
          names = hits.map { |i| "#{plan.params[i].name}#{describe_break(base, page(plan, results[unlike_leg(plan, i)]))}" }
          [Detection.new("backslash_powered", Category::ACTIVE, detail.row.host, detail.row.url,
            "Server-side string interpretation (backslash escaping)", Store::Severity::Medium,
            names.join(", ")[0, 120], detail.row.id, leg: unlike_leg(plan, hits.first))]
        rescue
          [] of Detection
        end

        # Single-response fallback (module facade / a one-shot caller): the differential needs the
        # follow-up probes, so one response alone yields nothing. The analyzer always calls
        # detections_all with the full set.
        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          detections_all(plan, [result], detail)
        end

        # A 503 or 504 stays a signal here: it is how Envoy and Varnish report the worker that the
        # backslash killed. A limiter that answers so would have to strike the three `\` legs alone.
        private def no_answer?(status : Int32) : Bool
          status.in?(408, 429)
        end

        private def page(plan : Plan, result : Repeater::Result) : Differential::Page
          body = decoded_text(result)
          error = ERRORS.fetch(body) { error_signature_of(body) }
          text = without_echo(plan, BooleanBlindSqli.without_quotes(body))
          Differential.answer(probe_status(result), result.head, text).copy_with(error: error)
        end

        # The page without the backslashes behind a parameter's own value. A results page that prints
        # the search term is else another page for `\\` as well, which hides the asymmetry.
        private def without_echo(plan : Plan, body : String) : String
          values = plan.params.map(&.canary.scrub).reject! { |v| v.blank? || v.bytesize > LONGEST_ECHO }
          return body if values.empty? || !BACKSLASH.matches?(body)
          spelled = values.flat_map { |v| [v, HTML.escape(v), URI.encode_www_form(v), URI.encode_path(v)] }.uniq!.sort_by! { |v| -v.bytesize }
          SILENT.fetch({body, spelled}) do
            body.gsub(Utf8.tolerant(/(#{spelled.join('|') { |v| Regex.escape(v) }})(?:#{BACKSLASH.source})++/), "\\1")
          end
        end

        private SILENT = Recent({String, Array(String)}, String).new(8)

        # A longer value is a document, which no page prints back, and PCRE has a limit for a pattern.
        LONGEST_ECHO = 256

        # The spellings a page prints a backslash in.
        BACKSLASH = Utf8.tolerant(/\\|%5C|&#0?92;|&#x5C;|&bsol;/i)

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
        private def describe_break(base : Differential::Page, single : Differential::Page) : String
          if err = single.error
            " (#{err} error)"
          elsif single.status != base.status
            " (#{base.status}→#{single.status})"
          else
            # Same status, no recognised error string, but another page.
            " (body #{base.size}→#{single.size} bytes)"
          end
        end
      end
    end
  end
end
