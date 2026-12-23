require "uri"
require "./types"
require "./insertion_points"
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
      # It flags High for a parameter ONLY when a region from that parameter's opening canary to its
      # closing one contains `49` in A AND `56` in B. Three FP guards stack:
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
      # `#{}` Pug, Spring EL templates; `<%= %>` ERB, EJS; `@()` Razor. Known misses:
      # Mako evaluates `${}` but rejects the whole template at the `<%=` python block, so it never
      # renders; Thymeleaf evaluates only inside `[[…]]` or an attribute; Go templates, Django and
      # Handlebars have no inline arithmetic; Smarty, Velocity and Liquid spell arithmetic in forms
      # this polyglot does not carry. Each would need its own expression.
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

        def info : RuleInfo
          RuleInfo.new("ssti", "Server-side template injection",
            "Injects a template arithmetic polyglot (Jinja2, Twig, FreeMarker, ERB, Razor and others) and flags a parameter whose value is evaluated.",
            Category::ACTIVE)
        end

        def requests_per_flow : Range(Int32, Int32)
          1..2 # product-49 probe, then the product-56 probe once 49 came back
        end

        # No parameter evaluated the first product, so the second has nothing to confirm.
        def stop_after?(plan : Plan, results : Array(Repeater::Result)) : Bool
          a = results.first
          return true unless a.ok?
          body = decoded_text(a)
          plan.params.none? { |p| evaluated?(p.canary, body, PRODUCT_A) }
        end

        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          s = InsertionPoints.enumerate(detail, opts, InsertionPoints::DEFAULT_LOCATIONS) || return nil
          return nil unless diff_method_allowed?(s.method, opts)
          slots = batch_slots(s, detail, opts) || return nil
          InsertionPoints.dedup_key("ssti", detail, s.method, s.path, slots)
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          s = InsertionPoints.enumerate(detail, opts, InsertionPoints::DEFAULT_LOCATIONS) || return nil
          return nil unless diff_method_allowed?(s.method, opts)
          slots = batch_slots(s, detail, opts) || return nil

          params = [] of Param
          changes_a = [] of {InsertionPoints::Slot, InsertionPoints::Change}
          changes_b = [] of {InsertionPoints::Slot, InsertionPoints::Change}
          slots.each do |slot|
            canary = Miner::Canary.fresh
            params << Param.new(slot.loc.label, slot.name, canary, minted: true)
            changes_a << {slot, InsertionPoints::Change.new(replace: polyglot(canary, EXPR_A))}
            changes_b << {slot, InsertionPoints::Change.new(replace: polyglot(canary, EXPR_B))}
          end
          probe_a = InsertionPoints.build(detail, changes_a)
          probe_b = InsertionPoints.build(detail, changes_b)
          key = InsertionPoints.dedup_key("ssti", detail, s.method, s.path, slots)
          Plan.new(probe_a, params, key, [probe_b])
        end

        # Flag a parameter with a canary region that evaluated BOTH products (49 in A, 56 in B).
        def detections_all(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          a = results[0]?
          b = results[1]?
          return [] of Detection unless a && a.ok? && b && b.ok?
          a_body = decoded_text(a)
          b_body = decoded_text(b)
          return [] of Detection if a_body.empty? || b_body.empty?
          hits = evaluated_params(plan.params, a_body, b_body)
          return [] of Detection if hits.empty?
          [Detection.new("ssti", Category::ACTIVE, detail.row.host, detail.row.url,
            "Server-side template injection (arithmetic evaluated)", Store::Severity::High,
            hits.join(", ")[0, 120], detail.row.id)]
        rescue
          [] of Detection
        end

        # Names of the params with a region that evaluated BOTH products (49 in A, 56 in B), deduped.
        # Any copy of the value counts: a page may print it raw in an attribute and render it elsewhere.
        private def evaluated_params(params : Array(Param), a_body : String, b_body : String) : Array(String)
          hits = [] of String
          params.each do |p|
            hits << p.name if evaluated?(p.canary, a_body, PRODUCT_A) && evaluated?(p.canary, b_body, PRODUCT_B)
          end
          hits.uniq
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
          at = text.byte_index(canary)
          stop = text.byte_index(close)
          while at && stop
            from = at + canary.bytesize
            # Looked up again only once passed, so a body of openings is still one walk.
            stop = text.byte_index(close, from) if stop < from
            at = text.byte_index(canary, from)
            next if stop.nil? || (at && at < stop)
            return true if text.byte_slice(from, stop - from).includes?(product)
          end
          false
        end

        # The closing canary of an opening one: the same `gq` + 8 hex shape with every digit
        # complemented, so it is derived rather than carried and can never equal its opening.
        private def closing(canary : String) : String
          "gq" + canary[2..].tr("0123456789abcdef", "fedcba9876543210")
        end

        # The template polyglot `<open>{{E}}${E}#{E}<%= E %>@(E)<close>` for expression E, built
        # by concatenation so Crystal never interprets the `#{` as its own interpolation. `@(E)`
        # follows `%>` rather than the alphanumeric canary, so no letter or digit precedes its `@`.
        private def polyglot(canary : String, expr : String) : String
          canary + "{{" + expr + "}}" + "${" + expr + "}" + "\#{" + expr + "}" + "<%= " + expr + " %>" +
            "@(" + expr + ")" + closing(canary)
        end
      end
    end
  end
end
