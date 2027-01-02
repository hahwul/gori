require "html"
require "uri"
require "./types"
require "./evidence"
require "./insertion_points"
require "../passive/body_leaks"
require "../passive/debug_mode_exposed"
require "../secret_params"
require "../../ascii_bytes"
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
      # or number of its own (no slot, so nothing gates it in), a stack whose error page matches no signature
      # in the shared tables, and an API that returns its trace inside a 200 envelope (refused
      # above with the unfiltered listing it cannot be told apart from).
      class VerboseError < Rule
        alias Shown = Passive::BodyLeaks::Shown

        # {prefilters, pattern, label, where it shows}; the prefilters are the source table's own,
        # none for a pattern PCRE already anchors on a literal. A debug page is an error page.
        class_getter signatures : Array({Array(Regex), Regex, String, Shown}) do
          Passive::BodyLeaks.error_signatures.map { |(pattern, label, shown, gate)| {[gate].compact, pattern, label, shown} } +
            Passive::DebugModeExposed.signatures.map { |(prefilters, pattern, label, _)| {prefilters, pattern, label, Shown::OnError} }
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
          s = InsertionPoints.enumerate(detail, opts, InsertionPoints::DEFAULT_LOCATIONS) || return nil
          return nil if array_slots(s, detail, opts).size <= opts.max_params
          "only the first #{opts.max_params} parameters were probed"
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          s, slots = gate(detail, opts) || return nil
          at = InsertionPoints.arguments_at(s.slots + s.numbers)
          request = reshaped(detail, s.path, slots, "%5B%5D", "[", "]", at.lchop('/')) { |m, _| !SecretParams.anti_csrf?(m.key) }
          Plan.new(request, slots.map { |slot| Param.new(slot.loc.label, slot.name, slot.raw_value) },
            InsertionPoints.dedup_key(info.id, detail, s.method, s.path, slots))
        end

        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          return [] of Detection unless Evidence.complete?(result)
          return [] of Detection if plan.params.empty?
          error = probe_status(result) >= 400
          text = decoded_text(result)
          # The captured page shows none (`clean_baseline?`), and neither does one that is the same.
          return [] of Detection if detail.response_head.try { |head| text == decoded_text(head, detail.response_body) }
          label = signature(views(text), error) do
            sent = String.new(plan.request).scrub
            views(url_decoded(sent)) << sent
          end || return [] of Detection
          [Detection.new("verbose_error", Category::INFOLEAK, detail.row.host, detail.row.url,
            "Verbose error on malformed input", Store::Severity::Low,
            "#{label}, #{sent_as_arrays(plan.params)}"[0, 120], detail.row.id)]
        rescue
          [] of Detection
        end

        private def gate(detail : Store::FlowDetail, opts : Options) : {InsertionPoints::Surface, Array(InsertionPoints::Slot)}?
          s = InsertionPoints.enumerate(detail, opts, InsertionPoints::DEFAULT_LOCATIONS) || return nil
          return nil unless diff_method_allowed?(s.method, opts)
          slots = array_slots(s, detail, opts).first(opts.max_params)
          return nil if slots.empty? || !clean_baseline?(detail)
          {s, slots}
        end

        # The query and form parameters and the JSON body's own arguments, which are what `reshaped`
        # turns into arrays.
        private def array_slots(surface : InsertionPoints::Surface, detail : Store::FlowDetail, opts : Options) : Array(InsertionPoints::Slot)
          all = surface.slots + surface.numbers
          at = InsertionPoints.arguments_at(all)
          slots = all.compact_map do |slot|
            next slot.carrier.try(&.slot) || slot if slot.carrier || !slot.loc.json?
            slot if slot.raw_name.rpartition('/')[0] == at
          end
          probe_slots(slots.uniq!, detail, opts)
        end

        # "3 params sent as arrays (query: q, page; json: name)".
        private def sent_as_arrays(params : Array(Param)) : String
          by_loc = params.group_by(&.location).map { |loc, ps| "#{loc}: #{ps.map(&.name).join(", ")}" }
          sent = params.size == 1 ? "1 param sent as an array" : "#{params.size} params sent as arrays"
          "#{sent} (#{by_loc.join("; ")})"
        end

        # The first signature present in some view of the answer and in no view of `refused`; one
        # that is not `Inline` only when the answer is an error (`error`), and the message of an exception
        # only outside of the page's scripts, which list those they do not report.
        private def signature(answer : Array(String), error : Bool, & : -> Array(String)) : String?
          refused = shown_text = nil.as(Array(String)?)
          VerboseError.signatures.each do |(prefilters, pattern, label, shown)|
            next unless error || shown.inline?
            texts = shown.message? ? (shown_text ||= answer.map { |t| Passive.without_scripts(t) }) : answer
            next unless texts.any? { |t| (prefilters.empty? || prefilters.any?(&.matches?(t))) && pattern.matches?(t) }
            return label unless (refused ||= yield).any? { |t| pattern.matches?(t) }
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
            @memo_clean = signature(views(decoded_text(head, body)), true) { [] of String }.nil?
          end
          @memo_clean
        end

        # A view equal to the raw text is left out: every signature would be asked twice for one
        # answer, and most `&` and `\` in a page or a bundle unescape to nothing new.
        private def views(text : String) : Array(String)
          out = [text]
          if text.byte_index(0x26) # &
            html = HTML.unescape(text)
            out << html unless html == text
          end
          if text.byte_index(0x5C) # \
            json = VerboseError.json_unescaped(text)
            out << json unless json == text
          end
          out
        end

        # `\n \t \r \" \/` as the characters they spell, any other backslash kept. One pass from
        # the left: five `gsub`s over the whole body were most of this rule's gate (48µs a flow).
        def self.json_unescaped(text : String) : String
          src = text.to_slice
          return text if src.empty?
          String.new(src.size) do |buf|
            at = 0
            written = 0
            while at < src.size
              stop = AsciiBytes.index_any(src, at, 0x5C_u8, 0x5C_u8, 0x5C_u8, 0x5C_u8)
              (buf + written).copy_from(src.to_unsafe + at, stop - at)
              written += stop - at
              break if stop >= src.size
              char = stop + 1 < src.size ? json_escape(src[stop + 1]) : nil
              buf[written] = char || 0x5C_u8
              written += 1
              at = stop + (char ? 2 : 1)
            end
            {written, 0}
          end
        end

        private def self.json_escape(byte : UInt8) : UInt8?
          case byte
          when 0x6E_u8          then 0x0A_u8 # n
          when 0x74_u8          then 0x09_u8 # t
          when 0x72_u8          then 0x0D_u8 # r
          when 0x22_u8, 0x2F_u8 then byte    # " /
          end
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
