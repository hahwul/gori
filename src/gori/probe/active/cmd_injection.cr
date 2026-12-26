require "uri"
require "./types"
require "./insertion_points"
require "../../ascii_bytes"
require "../../miner/types"

module Gori
  module Probe
    module Active
      # In-band OS command injection, confirmed by shell arithmetic the way `ssti` confirms a
      # template: each parameter gets a fresh canary, the payload carries `$((a*b))` and never its
      # product, and TWO requests with two different products must each show their own product
      # between that parameter's canaries. A verbatim echo carries `a*b`, never the product; a
      # stray number elsewhere on the page sits outside the canaries; and a constant cannot read
      # as product A in one response and product B in the other. The operands are random four-digit
      # numbers per plan, so a product is an eight-digit value no page carries by chance. The
      # region, without whitespace and `<br>`, must BE the product: a shell consumed `$((`, `*` and
      # `set /a`, so an origin that merely evaluates `a*b` or `((a*b))` in place, leaving a `$`,
      # a parenthesis or the command around its product, is refused.
      #
      # The payload is APPENDED to the parameter's own value (a RAW suffix), so a wrapped command
      # still receives its argument. One string reaches these contexts:
      #
      #   `&echo W&set /a a*b&echo W&`  cmd.exe, unquoted: `set /a` prints the product
      #   `I$((a*b))I`                  sh, unquoted or double-quoted argument, expanded in place;
      #                                 seen when the command echoes or errors on its argument
      #   `|echo P$((a*b))P`            sh, unquoted, pipe
      #   `;echo U$((a*b))U`            sh, unquoted, sequence
      #   newline `echo N$((a*b))N`     sh, unquoted, a second line
      #   ` #`                          sh, unquoted: the rest of the line is a comment
      #   `";echo D$((a*b))D;#`         sh, double-quoted: closes the quote, then a comment
      #   `';echo S$((a*b))S;#`         sh, single-quoted: closes the quote, then a comment
      #
      # The comments are what keep one string valid in all three sh contexts: unquoted, the ` #`
      # hides the two quote breaks; double-quoted, the `'` is literal and the comment after `"`
      # hides the trailing quote; single-quoted, every `"` is literal. Each form has its own canary
      # (the parameter's canary plus a letter), so when several fire at once each region is read
      # on its own. In sh the Windows form is harmless: `&` backgrounds, `set /a` only resets the
      # positional parameters, and its two `echo W` lines carry no product.
      #
      # Not reached: cmd.exe inside double quotes, PowerShell (`$((` is not its syntax), a value
      # passed as an argv element without a shell (not injectable), a command whose output and
      # errors never reach the response (the blind case: `cmd_injection_time_based` and
      # `cmd_injection_oast`), and a context that strips `$` or the separators. A command
      # substitution form (`` ` `` or `$(…)`) adds nothing here: it expands where `$((…))` already
      # does.
      #
      # Budget and gates are `ssti`'s: two requests covering every slot at once, a body-comparable
      # method (GET by default, `allow_unsafe` widens), the shared `InsertionPoints` surface. A 5xx
      # or an errored send on either leg declines the flow.
      class CmdInjection < Rule
        FORMS = {'w', 'i', 'p', 'u', 'n', 'd', 's'}

        # The `Param` that carries the two products (`name` is A's, `canary` B's) from `plan` to
        # `detections_all`. They are never in a request.
        PRODUCTS = "products"

        def info : RuleInfo
          RuleInfo.new("cmd_injection", "OS command injection",
            "Appends a shell arithmetic polyglot (sh separators, quote breaks and cmd.exe) to each " \
            "parameter and flags one whose two different products appear between its canaries.",
            Category::ACTIVE)
        end

        # As many as `ReflectedParam` for the first product, and again for the second where the first
        # came back.
        def requests_per_flow : Range(Int32, Int32)
          1..(2 * MAX_GROUPS)
        end

        def stop_after?(plan : Plan, results : Array(Repeater::Result)) : Bool
          groups = (plan.followups.size + 1) // 2
          results.size == groups && results.none? { |r| first_product?(plan, r) }
        end

        # Nor has the second product anything to confirm in a group that did not show the first.
        def needless?(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Bool
          group = results.size - (plan.followups.size + 1) // 2
          group >= 0 && !first_product?(plan, results[group])
        end

        private def first_product?(plan : Plan, result : Repeater::Result) : Bool
          products = plan.params.find(&.location.==(PRODUCTS)) || return false
          bodies = answers([result])
          plan.params.any? do |p|
            p.location != PRODUCTS && printed?(p, bodies) &&
              FORMS.any? { |f| evaluated?("#{p.canary}#{f}", bodies[0], products.name) }
          end
        end

        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          s, groups = gate(detail, opts) || return nil
          InsertionPoints.dedup_key("cmd_injection", detail, s.method, s.path, groups.flatten)
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          s, groups = gate(detail, opts) || return nil
          a = operands
          b = operands
          while b[0] * b[1] == a[0] * a[1]
            b = operands
          end
          batch = marked(groups, payload: 440)
          requests = [a, b].flat_map do |pair|
            batch.groups.map do |slots|
              InsertionPoints.build(detail, slots.map { |(slot, canary)| {slot, suffix(CmdInjection.payload(canary, *pair))} })
            end
          end
          key = InsertionPoints.dedup_key("cmd_injection", detail, s.method, s.path, groups.flatten)
          params = batch.params << Param.new(PRODUCTS, (a[0] * a[1]).to_s, (b[0] * b[1]).to_s)
          Plan.new(requests[0], params, key, requests[1..], standby: batch.standby(rounds: 2))
        end

        def detections_all(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          groups = (plan.followups.size + 1) // 2
          return [] of Detection if groups == 0 || results.size <= groups
          a_bodies = answers(results.first(groups))
          b_bodies = answers(results[groups..])
          products = plan.params.find(&.location.==(PRODUCTS)) || return [] of Detection
          hits = [] of String
          leg = nil.as(Int32?)
          plan.params.each do |p|
            next if p.location == PRODUCTS || !printed?(p, a_bodies)
            FORMS.each do |f|
              c = "#{p.canary}#{f}"
              at = a_bodies.index { |body| evaluated?(c, body, products.name) } || next
              next unless b_bodies.any? { |body| evaluated?(c, body, products.canary) }
              hits << p.name
              leg ||= at
              break
            end
          end
          return [] of Detection if hits.empty?
          [Detection.new("cmd_injection", Category::ACTIVE, detail.row.host, detail.row.url,
            "OS command injection (shell arithmetic evaluated)", Store::Severity::Critical,
            hits.uniq.join(", ")[0, 120], detail.row.id, leg: leg || 0)]
        rescue
          [] of Detection
        end

        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          detections_all(plan, [result], detail)
        end

        # The polyglot for one canary and one product's operands. Built by concatenation so `#`
        # and `$` never meet Crystal interpolation.
        def self.payload(canary : String, x : Int32, y : Int32) : String
          e = "$((" + "#{x}*#{y}" + "))"
          w = canary + "w"
          "&echo #{w}&set /a #{x}*#{y}&echo #{w}&" +
            canary + "i" + e + canary + "i" +
            "|echo " + canary + "p" + e + canary + "p" +
            ";echo " + canary + "u" + e + canary + "u" +
            "\necho " + canary + "n" + e + canary + "n" + " #" +
            "\";echo " + canary + "d" + e + canary + "d" + ";#" +
            "';echo " + canary + "s" + e + canary + "s" + ";#"
        end

        private def gate(detail : Store::FlowDetail, opts : Options) : {InsertionPoints::Surface, Array(Array(InsertionPoints::Slot))}?
          s = InsertionPoints.enumerate(detail, opts, InsertionPoints::DEFAULT_LOCATIONS) || return nil
          return nil unless diff_method_allowed?(s.method, opts)
          groups = batch_groups(s, detail, opts) || return nil
          {s, groups}
        end

        # Is there anything to read for this parameter: one walk of a page, not one per form.
        private def printed?(param : Param, bodies : Array(String)) : Bool
          bodies.any? { |body| AsciiBytes.index(body.to_slice, param.canary.to_slice) }
        end

        # The text of each usable answer, "" for another so an index still names its request.
        private def answers(results : Array(Repeater::Result)) : Array(String)
          results.map { |r| usable?(r) ? decoded_text(r) : "" }
        end

        # Two four-digit operands whose product has eight digits, the width no operand, port,
        # year or canary hex run shares.
        private def operands : {Int32, Int32}
          loop do
            x = Random::Secure.rand(3163..9999)
            y = Random::Secure.rand(3163..9999)
            return {x, y} if x * y >= 10_000_000
          end
        end

        private def suffix(payload : String) : InsertionPoints::Change
          InsertionPoints::Change.new(suffix: URI.encode_www_form(payload, space_to_plus: false))
        end

        private def usable?(result : Repeater::Result) : Bool
          result.ok? && probe_status(result) < 500
        end

        # The region is the product and nothing else once its whitespace and HTML line breaks
        # are dropped: every shell form prints it alone between its canaries (cmd.exe's `set /a`
        # on the line after the first `echo`, which an ASP page may render as `<br>` and a JSON API as
        # `\r\n` or one string per line). An origin
        # that only evaluates `a*b` in place (a calculator, an eval-style search) leaves the
        # syntax around its product and is refused.
        #
        # Every neighbouring pair of canaries is read, not only the first: a page that prints the
        # value (the search box above the ping output) puts the payload's own two in front.
        private def evaluated?(canary : String, text : String, product : String) : Bool
          at = AsciiBytes.index(text.to_slice, canary.to_slice)
          while at
            from = at + canary.bytesize
            at = AsciiBytes.index(text.to_slice, canary.to_slice, from) || return false
            region = text.byte_slice(from, at - from)
            return true if region.bytesize <= REGION_MAX && region.gsub(LINE_BREAK, "") == product
          end
          false
        end

        LINE_BREAK = /\s|<br\s*\/?>|\\[rnt]|",\s*"/i

        # A product is eight digits; the rest is room for line breaks.
        REGION_MAX = 256
      end
    end
  end
end
