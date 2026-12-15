require "html"
require "uri"
require "./types"
require "./evidence"
require "./insertion_points"
require "../passive/body_leaks"
require "../passive/debug_mode_exposed"
require "../../utf8"

module Gori
  module Probe
    module Active
      # Information disclosure, not injection: one request in which the first query, form or JSON
      # parameter arrives as an ARRAY instead of a scalar (`name%5B%5D=value`, or `"name":["value"]`),
      # every other byte the captured one. The value itself is the captured one, so no payload
      # is sent. It fires when the answer carries a server stack trace or a framework debug page
      # that the captured response for the same request did not.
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
      #     that echoes a captured value shaped like a trace does not count.
      # Status is not read: a framework that renders its trace on a 200 counts.
      #
      # GET by default, and never HEAD, whose answer has no body to read; any other method only
      # under allow_unsafe. One probe per endpoint and parameter set.
      #
      # Known misses: a trace past the first 64 KiB of the answer, a server that ignores the
      # first parameter (the others are not tried, to stay at one request), and a stack whose
      # error page matches no signature in the shared tables.
      class VerboseError < Rule
        # {prefilter, pattern, label}; the prefilter is the debug table's own, nil for a pattern
        # PCRE already anchors on a literal.
        class_getter signatures : Array({Regex?, Regex, String}) do
          Passive::BodyLeaks.error_signatures.map { |(pattern, label)| {nil.as(Regex?), pattern, label} } +
            Passive::DebugModeExposed.signatures.map { |(prefilter, pattern, label, _)| {prefilter, pattern, label} }
        end

        def info : RuleInfo
          RuleInfo.new("verbose_error", "Verbose error on malformed input",
            "Sends one query, form or JSON parameter as an array instead of a scalar; flags a server " \
            "stack trace or framework debug page that the captured response did not show.",
            Category::INFOLEAK)
        end

        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          s, slots = gate(detail, opts) || return nil
          InsertionPoints.dedup_key(info.id, detail, s.method, s.path, slots)
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          s, slots = gate(detail, opts) || return nil
          slot = slots.first
          Plan.new(reshaped(detail, s.path, slot, "%5B%5D", "[", "]"),
            [Param.new(slot.loc.label, slot.name, slot.raw_value)],
            InsertionPoints.dedup_key(info.id, detail, s.method, s.path, slots))
        end

        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          return [] of Detection unless Evidence.complete?(result)
          param = plan.params.first? || return [] of Detection
          sent = String.new(plan.request).scrub
          label = signature(views(decoded_text(result)), views(url_decoded(sent)) + [sent]) || return [] of Detection
          [Detection.new("verbose_error", Category::INFOLEAK, detail.row.host, detail.row.url,
            "Verbose error on malformed input", Store::Severity::Low,
            "#{param.location} param `#{param.name}` sent as an array: #{label}"[0, 120], detail.row.id)]
        rescue
          [] of Detection
        end

        private def gate(detail : Store::FlowDetail, opts : Options) : {InsertionPoints::Surface, Array(InsertionPoints::Slot)}?
          found = injectables(detail, opts, MAX_PARAMS, MAX_PARAMS_AGGRESSIVE) || return nil
          clean_baseline?(detail) ? found : nil
        end

        # The first signature present in some view of the answer and in no view of `refused`.
        private def signature(answer : Array(String), refused : Array(String)) : String?
          VerboseError.signatures.each do |(prefilter, pattern, label)|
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
            @memo_clean = signature(views(text), [] of String).nil?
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
