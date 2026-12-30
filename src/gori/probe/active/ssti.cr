require "uri"
require "./types"
require "./evidence"
require "./client_template"
require "./insertion_points"
require "../../ascii_bytes"
require "../../media_type"
require "../../miner/types"
require "../../proxy/codec/http1"
require "../../proxy/codec/content_decode"

module Gori
  module Probe
    module Active
      # Active server-side template injection (SSTI) probe. When user input is concatenated into a
      # server-side template (`render("Hello #{name}")` with a real template engine), an attacker's
      # `{{7*7}}` is EVALUATED, not printed — frequently a path to RCE. This is the highest-FP check in
      # the active set, so its confirmation is deliberately strict.
      #
      # For one in-scope flow it replaces each query-parameter value with a template-polyglot
      # arithmetic marker between a unique per-parameter canary pair, and sends TWO requests:
      #   A: <open>{{7*7}}${7*7}#{7*7}<%= 7*7 %>@(7*7)<close>   (product 49)
      #   B: <open>{{7*8}}${7*8}#{7*8}<%= 7*8 %>@(7*8)<close>   (product 56)
      # It flags High for a parameter when a region from that parameter's opening canary to its
      # closing one contains `49` in A AND `56` in B, or when both answers are the parse error of an
      # engine without arithmetic, each with its own operand (`REFUSED`). Three FP guards stack:
      #   * canary-region anchoring — the product is read only between our fresh per-request canaries,
      #     never elsewhere on the page, so a stray `49` in unrelated content can't trigger it. The
      #     two canaries DIFFER because a page often prints a value more than once and cuts it short:
      #     with one canary at both ends, two truncated copies read as a pair and everything the page
      #     had between them (`$49.99`) counted as the evaluated region;
      #   * we NEVER send `49`/`56` literally (only `7*7`/`7*8`), so their appearance in the region is
      #     proof of arithmetic evaluation, not reflection (a verbatim echo carries `7*7`, never `49`);
      #   * the DOUBLE product — a coincidental constant would have to read `49` in A and `56` in B at
      #     the same canary region, which distinct fresh canaries make impossible.
      #
      # Engines covered: `{{}}` Jinja2, Twig, Tornado, Pebble, Nunjucks; `${}` FreeMarker, JSP EL;
      # `#{}` Pug, Spring EL templates; `<%= %>` ERB, EJS; `@()` Razor; Django and Go templates by
      # their error, where the page prints it.
      #
      # An engine may evaluate one of the five and reject the whole template at another, as Mako does
      # at `<%=`, which it takes for a python block. All the page shows of that is a 500. So a group
      # answered with one is asked again with `${E}` alone, which Smarty reads too, as `{E}` behind a
      # dollar sign.
      # Known misses: Thymeleaf evaluates only inside `[[…]]` or an attribute, Handlebars has no
      # inline arithmetic, and Velocity and Liquid spell it in forms of their own.
      #
      # The first answer is also read for the templates of the BROWSER (`ClientTemplate`): a page of AngularJS
      # or Vue that prints `{{7*7}}` where the framework reads it evaluates it there, however well the server
      # escaped the value. That is reported as `client_template_injection`, and costs no request.
      #
      # Gated to body-comparable methods (GET by default, HEAD out; Options#allow_unsafe widens), since
      # the confirmation reads response bodies. Insertion points come from the shared
      # `InsertionPoints` model (query today).
      class Ssti < Rule
        # Fresh-canary-wrapped polyglot values are built per param; these are the two arithmetic
        # products (chosen away from common page constants like 7 / 100).
        EXPR_A    = "7*7"
        PRODUCT_A = "49"
        EXPR_B    = "7*8"
        PRODUCT_B = "56"

        # A plan holds one request per group of parameters in each round: the polyglot for either product,
        # then the expression that stands alone for either.
        ROUNDS = 4

        def info : RuleInfo
          RuleInfo.new("ssti", "Server-side and client-side template injection",
            "Injects a template arithmetic polyglot (Jinja2, Twig, FreeMarker, ERB, Razor and others) and flags a parameter whose value is evaluated, " \
            "or printed where AngularJS or Vue evaluates it in the browser.",
            Category::ACTIVE)
        end

        # As many as `ReflectedParam` for product 49, and again for product 56 where 49 came back.
        def requests_per_flow : Range(Int32, Int32)
          1..(2 * MAX_GROUPS)
        end

        # No parameter evaluated the first product, so the second has nothing to confirm, and no group
        # made the server fail, so there is nothing to ask in another way.
        def stop_after?(plan : Plan, results : Array(Repeater::Result)) : Bool
          groups = group_count(plan)
          results.size == groups && results.none? { |r| parsed_first?(plan, r) || server_error?(r) }
        end

        # Nor has the second product anything to confirm in a group that did not show the first. The
        # expression alone is for a group that made the server fail, as long as no parameter was found.
        def needless?(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Bool
          groups = group_count(plan)
          round, group = results.size.divmod(groups)
          return false if round == 0
          return !parsed_first?(plan, results[results.size - groups]) if round.odd?
          !failed(plan, results, detail).includes?(group) || results.any? { |result| parsed_first?(plan, result) }
        end

        private def group_count(plan : Plan) : Int32
          (plan.followups.size + 1) // ROUNDS
        end

        # The groups whose polyglot made the server fail. One that was split up for that (`marked`)
        # leaves it to those of its parts that failed as well. A part of its own parameters, that is: one
        # that takes numbers only waits for this group too, and says nothing about the rest of it.
        private def failed(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Int32)
          failed = (0...group_count(plan)).select { |i| server_error?(results[i]) && probe_status(results[i]) != detail.row.status }
          failed.reject do |group|
            failed.any? { |part| part > 0 && plan.standby[part - 1]? == group && (names_in(plan, part) - names_in(plan, group)).empty? }
          end
        end

        private def server_error?(result : Repeater::Result) : Bool
          Evidence.answered?(result) && probe_status(result) >= 500
        end

        # Whether an engine evaluated the first expression, or refused it.
        private def parsed_first?(plan : Plan, result : Repeater::Result) : Bool
          return false unless result.ok?
          body = decoded_text(result)
          REFUSED[EXPR_A].matches?(body) || plan.params.any? { |p| evaluated?(p.canary, body, PRODUCT_A) }
        end

        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          s = InsertionPoints.enumerate(detail, opts, InsertionPoints::DEFAULT_LOCATIONS) || return nil
          return nil unless diff_method_allowed?(s.method, opts)
          groups = batch_groups(s, detail, opts) || return nil
          InsertionPoints.dedup_key("ssti", detail, s.method, s.path, groups.flatten)
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          s = InsertionPoints.enumerate(detail, opts, InsertionPoints::DEFAULT_LOCATIONS) || return nil
          return nil unless diff_method_allowed?(s.method, opts)
          groups = batch_groups(s, detail, opts) || return nil

          batch = marked(groups, payload: 130, respelled: true)
          requests = [polyglot(EXPR_A), polyglot(EXPR_B), alone(EXPR_A), alone(EXPR_B)].flat_map do |payload|
            batch.groups.map_with_index do |slots, i|
              InsertionPoints.build(detail, slots.map do |(slot, canary)|
                {slot, in_place(slot, "#{canary}#{payload}#{closing(canary)}", again: i >= batch.spares)}
              end)
            end
          end
          key = InsertionPoints.dedup_key("ssti", detail, s.method, s.path, groups.flatten)
          Plan.new(requests[0], batch.params, key, requests[1..], standby: batch.standby(rounds: ROUNDS))
        end

        # Flag a parameter with a canary region that evaluated BOTH products (49 in A, 56 in B) of one
        # expression.
        def detections_all(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          found = on_the_server(plan, results, detail)
          found.empty? ? in_the_browser(plan, results, detail) : found
        rescue
          [] of Detection
        end

        # The parameters that a page prints where a framework evaluates them.
        private def in_the_browser(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          results.first(group_count(plan)).each_with_index do |result, leg|
            next unless result.ok? && !(300..399).includes?(probe_status(result)) && Gori::MediaType.html_document?(response_content_type(result))
            page = decoded_text(result)
            read_by = ClientTemplate.frameworks(page, plan.params.map(&.canary), EXPR_A)
            hits = plan.params.zip(read_by).compact_map { |(param, name)| {param, name} if name }
            next if hits.empty?
            names = hits.map { |(param, _)| "#{param.name} (#{param.location})" }.uniq!.join(", ")
            return [Detection.new("client_template_injection", Category::ACTIVE, detail.row.host, detail.row.url,
              "Client-side template injection (#{hits.first[1]} evaluates the value)", Store::Severity::Medium,
              names[0, 120], detail.row.id, leg: leg)]
          end
          [] of Detection
        end

        private def on_the_server(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          groups = group_count(plan)
          return [] of Detection if groups == 0 || results.size <= groups
          if refusal = refusal(plan, results, detail)
            return [refusal]
          end
          answers = answers(results).in_slices_of(groups)
          # Any copy of the value counts: a page may print it raw in an attribute and render it elsewhere.
          hits = plan.params.compact_map do |p|
            leg = answers.each_slice(2).with_index.compact_map do |(first, second), pair|
              at = first.index { |body| evaluated?(p.canary, body, PRODUCT_A) }
              2 * pair * groups + at if at && second.try(&.any? { |body| evaluated?(p.canary, body, PRODUCT_B) })
            end.first?
            {p.name, leg} if leg
          end
          return [] of Detection if hits.empty?
          [Detection.new("ssti", Category::ACTIVE, detail.row.host, detail.row.url,
            "Server-side template injection (arithmetic evaluated)", Store::Severity::High,
            hits.map(&.[0]).uniq!.join(", ")[0, 120], detail.row.id, leg: hits.first[1])]
        end

        # What Django and Go's `text/template` say of either expression: they have no arithmetic, so no
        # product ever comes back. Django quotes the operand, which a page about the message (a search
        # that finds it) has for one expression at most.
        REFUSED = {EXPR_A, EXPR_B}.to_a.to_h do |expr|
          {expr, Utf8.tolerant(/Could not parse the remainder: (?:'|&#x27;|&#0?39;)\*#{expr[-1]}|unexpected (?:"|&#0?34;|&quot;|\\"|\\u0022)\*(?:"|&#0?34;|&quot;|\\"|\\u0022) in operand/)}
        end

        # The finding for an engine that refused both expressions of a group, of several the group with
        # the fewest parameters, since the message does not say which of them it read.
        private def refusal(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Detection?
          groups = group_count(plan)
          refused = (0...groups).select { |i| refused?(results[i]?, EXPR_A) && refused?(results[groups + i]?, EXPR_B) }
          return nil if refused.empty?
          head = detail.response_head
          return nil if head && REFUSED[EXPR_A].matches?(decoded_text(head, detail.response_body))
          names = refused.to_h { |i| {i, names_in(plan, i)} }
          leg = refused.min_by { |i| names[i].size }
          Detection.new("ssti", Category::ACTIVE, detail.row.host, detail.row.url,
            "Server-side template injection (the template engine parsed the value)", Store::Severity::High,
            "#{"one of " if names[leg].size > 1}#{names[leg].join(", ")}"[0, 120], detail.row.id, leg: leg)
        end

        private def refused?(result : Repeater::Result?, expr : String) : Bool
          !!result && result.ok? && REFUSED[expr].matches?(decoded_text(result))
        end

        # The parameters that request `leg` carries an expression in.
        private def names_in(plan : Plan, leg : Int32) : Array(String)
          text = (leg == 0 ? plan.request : plan.followups[leg - 1])
          plan.params.select { |p| AsciiBytes.index_ci(text, p.canary.to_slice) }.map(&.name).uniq!
        end

        # The answers' text, "" for one that failed so an index still names its request.
        private def answers(results : Array(Repeater::Result)) : Array(String)
          results.map { |r| r.ok? ? decoded_text(r) : "" }
        end

        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          detections_all(plan, [result], detail)
        end

        # Does `product` appear between an opening `canary` and the closing one that follows it, with
        # no other opening in between? A copy cut short never closes, so its region is skipped
        # rather than run on into the next copy. By byte offset, for the reason
        # `HostHeaderInjection#authority_reflection?` gives.
        private def evaluated?(canary : String, text : String, product : String) : Bool
          close = closing(canary)
          at = AsciiBytes.index(text.to_slice, canary.to_slice)
          stop = AsciiBytes.index(text.to_slice, close.to_slice)
          while at && stop
            from = at + canary.bytesize
            # Looked up again only once passed, so a body of openings is still one walk.
            stop = AsciiBytes.index(text.to_slice, close.to_slice, from) if stop < from
            at = AsciiBytes.index(text.to_slice, canary.to_slice, from)
            next if stop.nil? || (at && at < stop)
            return true if text.byte_slice(from, stop - from).gsub(UNCONSUMED, "").includes?(product)
          end
          false
        end

        # A product still inside its delimiters. A template engine consumes them, while a calculator
        # or a search box that evaluates `7*7` wherever it stands leaves `{{49}}`.
        UNCONSUMED = /\{\{(?:49|56)\}\}|[$#]\{(?:49|56)\}|%= (?:49|56) %|@\((?:49|56)\)/

        # The closing canary of an opening one: the same `gq` + 8 hex shape with every digit
        # complemented, so it is derived rather than carried and can never equal its opening.
        private def closing(canary : String) : String
          "gq" + canary[2..].tr("0123456789abcdef", "fedcba9876543210")
        end

        # `{{E}}${E}#{E}<%= E %>@(E)` for expression E, built by concatenation so Crystal never
        # interprets the `#{` as its own interpolation. `@(E)` follows `%>` rather than the
        # alphanumeric canary, so no letter or digit precedes its `@`.
        private def polyglot(expr : String) : String
          "{{" + expr + "}}" + "${" + expr + "}" + "\#{" + expr + "}" + "<%= " + expr + " %>" + "@(" + expr + ")"
        end

        private def alone(expr : String) : String
          "${" + expr + "}"
        end
      end
    end
  end
end
