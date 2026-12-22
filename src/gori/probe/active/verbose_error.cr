require "html"
require "uri"
require "./types"
require "./evidence"
require "./insertion_points"
require "../passive/body_leaks"
require "../passive/debug_mode_exposed"
require "../secret_params"
require "../../utf8"

module Gori
  module Probe
    module Active
      # Information disclosure, not injection: one request in which every query, form or JSON
      # parameter arrives as an ARRAY instead of a scalar (`name%5B%5D=value`, `"name":["value"]`),
      # every other byte the captured one. The values are the captured ones, so no payload is sent.
      # It fires when the answer carries a server stack trace or a framework debug page that the
      # captured response for the same request did not.
      #
      # Every parameter at once, not the first: the first is often inert (`utm_source`, `page`, a
      # cache-buster) and the one the handler reads may be any of them. A validator that rejects
      # on the first bad parameter answers the same either way. The one stack where reshaping all
      # of them is worse is an anti-CSRF token: a broken token is refused (403/419/422) before the
      # handler that would have crashed runs, so those names (`SecretParams.anti_csrf?`) stay
      # scalar. In a JSON
      # body every top-level member is wrapped, numbers, booleans, null and nested values included:
      # `[v]` is valid JSON for any `v`, and a typed binder trips on an int field as surely as on a
      # string one.
      #
      # Why the array shape and not an empty or oversized value: it breaks the type every common
      # stack assumes, in one request. PHP, Express (qs) and Rails parse `name[]` as an array, which
      # reaches string code as a TypeError / NoMethodError; Spring, Django, Flask and ASP.NET
      # bind `name[]` as a different key, so the scalar they expected is missing
      # (MissingServletRequestParameterException, MultiValueDictKeyError). In a JSON body a string
      # turned into an array trips every typed binder (Jackson, System.Text.Json, Go, pydantic).
      # An empty value is usually valid input and an oversized one is usually truncated or
      # rejected by a generic 413/400 before any handler runs.
      #
      # The signatures are the passive tables (`error_stack_leak`, `debug_mode_exposed`), shared,
      # not copied. Each is matched against the raw body and against its HTML- and JSON-unescaped
      # views, so a trace inside a JSON error envelope or an escaped HTML page counts. It refuses:
      #   * a captured response that is missing, cut short, a 304, or already shows a signature;
      #   * a signature that the request itself carries (percent-decoded too), so an error page
      #     that echoes a captured value shaped like a trace does not count;
      #   * a trace, exception or debug page (`Shown::OnError`) on a 1xx/2xx/3xx answer. A key
      #     reshaped into `name[]` is simply absent to Spring, Django, Flask, ASP.NET and Go, so an
      #     optional filter drops out and the handler renders its unfiltered default, which on a
      #     tracker, forum or log viewer quotes user-written traces. A runtime diagnostic printed
      #     into the page (`Shown::Inline`: PHP display_errors, SQLSTATE) still counts on a 2xx.
      #
      # Body slots exist only for a body the probe can rebuild (`InsertionPoints.body_rebuildable?`).
      #
      # GET by default, and never HEAD, whose answer has no body to read; any other method only
      # under allow_unsafe. One probe per endpoint and parameter set.
      #
      # Known misses: a trace past the first 64 KiB of the answer, a handler whose parameters all
      # sit past the cap or that accepts arrays for every one it reads, a JSON body with no string
      # member (no slot, so nothing gates it in), a stack whose error page matches no signature
      # in the shared tables, and an API that returns its trace inside a 200 envelope (refused
      # above with the unfiltered listing it cannot be told apart from).
      class VerboseError < Rule
        alias Shown = Passive::BodyLeaks::Shown

        # {prefilter, pattern, label, where it shows}; the prefilter is the debug table's own, nil
        # for a pattern PCRE already anchors on a literal. A debug page is an error page.
        class_getter signatures : Array({Regex?, Regex, String, Shown}) do
          Passive::BodyLeaks.error_signatures.map { |(pattern, label, shown)| {nil.as(Regex?), pattern, label, shown} } +
            Passive::DebugModeExposed.signatures.map { |(prefilter, pattern, label, _)| {prefilter, pattern, label, Shown::OnError} }
        end

        def info : RuleInfo
          RuleInfo.new("verbose_error", "Verbose error on malformed input",
            "Sends every query, form or JSON parameter as an array instead of a scalar, in one request; flags a server " \
            "stack trace or framework debug page that the captured response did not show.",
            Category::INFOLEAK)
        end

        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          s, slots = gate(detail, opts) || return nil
          InsertionPoints.dedup_key(info.id, detail, s.method, s.path, slots)
        end

        def limits(detail : Store::FlowDetail, opts : Options) : String?
          param_cap_limit(detail, opts, MAX_PARAMS, MAX_PARAMS_AGGRESSIVE)
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          s, slots = gate(detail, opts) || return nil
          request = reshaped(detail, s.path, slots, "%5B%5D", "[", "]") { |m, _| !SecretParams.anti_csrf?(m.key) }
          Plan.new(request, slots.map { |slot| Param.new(slot.loc.label, slot.name, slot.raw_value) },
            InsertionPoints.dedup_key(info.id, detail, s.method, s.path, slots))
        end

        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          return [] of Detection unless Evidence.complete?(result)
          return [] of Detection if plan.params.empty?
          sent = String.new(plan.request).scrub
          error = probe_status(result) >= 400
          label = signature(views(decoded_text(result)), views(url_decoded(sent)) + [sent], error) || return [] of Detection
          [Detection.new("verbose_error", Category::INFOLEAK, detail.row.host, detail.row.url,
            "Verbose error on malformed input", Store::Severity::Low,
            "#{label}, #{sent_as_arrays(plan.params)}"[0, 120], detail.row.id)]
        rescue
          [] of Detection
        end

        private def gate(detail : Store::FlowDetail, opts : Options) : {InsertionPoints::Surface, Array(InsertionPoints::Slot)}?
          s, slots = injectables(detail, opts, MAX_PARAMS, MAX_PARAMS_AGGRESSIVE) || return nil
          slots = slots.reject { |slot| SecretParams.anti_csrf?(slot.name) }
          return nil if slots.empty? || !clean_baseline?(detail)
          {s, slots}
        end

        # "3 params sent as arrays (query: q, page; json: name)".
        private def sent_as_arrays(params : Array(Param)) : String
          by_loc = params.group_by(&.location).map { |loc, ps| "#{loc}: #{ps.map(&.name).join(", ")}" }
          sent = params.size == 1 ? "1 param sent as an array" : "#{params.size} params sent as arrays"
          "#{sent} (#{by_loc.join("; ")})"
        end

        # The first signature present in some view of the answer and in no view of `refused`; an
        # `OnError` one only when the answer is an error (`error`).
        private def signature(answer : Array(String), refused : Array(String), error : Bool) : String?
          VerboseError.signatures.each do |(prefilter, pattern, label, shown)|
            next if shown.on_error? && !error
            next unless answer.any? { |t| (prefilter.nil? || prefilter.matches?(t)) && pattern.matches?(t) }
            return label unless refused.any? { |t| pattern.matches?(t) }
          end
          nil
        end

        @memo_body : Bytes? = nil
        @memo_clean = false

        # Asked by both `dedup_key` and `plan` for one flow, so the last body's answer is kept; the
        # key is the identity of bytes that are never written in place (P7).
        private def clean_baseline?(detail : Store::FlowDetail) : Bool
          head = detail.response_head || return false
          return false if detail.response_body_truncated? || detail.row.status == 304
          body = detail.response_body
          return true if body.nil? || body.empty?
          memo = @memo_body
          unless memo && memo.to_unsafe == body.to_unsafe && memo.size == body.size
            @memo_body = body
            text = Utf8.text(decoded_body(head, body) || Bytes.empty)
            @memo_clean = signature(views(text), [] of String, true).nil?
          end
          @memo_clean
        end

        private def views(text : String) : Array(String)
          out = [text]
          out << HTML.unescape(text) if text.includes?('&')
          out << json_unescaped(text) if text.includes?('\\')
          out
        end

        private def json_unescaped(text : String) : String
          text.gsub("\\n", "\n").gsub("\\t", "\t").gsub("\\r", "\r").gsub("\\\"", "\"").gsub("\\/", "/")
        end

        private def url_decoded(text : String) : String
          URI.decode_www_form(text)
        rescue
          text
        end
      end
    end
  end
end
