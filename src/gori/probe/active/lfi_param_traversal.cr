require "uri"
require "./types"
require "./evidence"
require "./insertion_points"
require "../../miner/types"
require "../../proxy/codec/http1"
require "../../proxy/codec/content_decode"
require "../../fuzz/shape"

module Gori
  module Probe
    module Active
      # Active parameter path-traversal / LFI probe (a self-referential byte differential, sibling of
      # NginxAliasTraversal but keyed on a PARAMETER value instead of the URL path). When a
      # parameter names a file the server reads off disk (`?file=doc.pdf`, `?page=home.html`), an
      # un-canonicalized read resolves `..` segments — the local-file-inclusion / path-traversal
      # class. Passive analysis cannot tell such a parameter apart from any other string.
      #
      # For one in-scope flow whose captured response was a 2xx with a body, it re-fetches THE SAME
      # resource through a folded `..` in the parameter value:
      #     file=doc.pdf  ->  file=x/../doc.pdf   (and an encoded  x/%2e%2e/  variant)
      # plus a CONTROL that cannot normalize back:
      #     file=x/zzznope/doc.pdf
      # On a vulnerable server the folded value resolves to the very same file and returns the same
      # content as the captured baseline, while the control (a real, non-existent subdirectory) does
      # NOT. That control is the crucial guard a bare diff on a *value* needs: a catch-all / SPA
      # router that returns the same page for EVERY value would match the fold with no traversal
      # bug — but it also matches the control, so `control != baseline` suppresses it.
      #
      # "The same content" is the body's `Fuzz::Shape`: exact equality once digit runs, ids, hex
      # and long random tokens are folded. A byte compare missed every included page that renders
      # a CSRF token, a nonce or a timestamp, since no two renders of it are byte-identical. It is
      # still equality, not a near-duplicate radius: one changed word is a different page. The
      # shape reads the whole decoded body the rule keeps (BODY_CAP), not the fuzz window, so a
      # long shared layout cannot hide the part that differs. Each value the rule sent, and the
      # captured one, is masked as a needle, so a page that prints its own URL still matches.
      # The control is judged by the SAME comparator, so a catch-all whose renders differ only by
      # such tokens, or that echoes the value, stays suppressed. A control answered with another
      # status than the capture's is a different answer whatever its body.
      #
      # "The control differs" has to mean the server refused THAT value, not that something else got
      # in the way of one request. So a control that was throttled, timed out or cut short proves
      # nothing, and a candidate is confirmed by two more requests (`stop_after?` skips them
      # otherwise): a second nonexistent directory that must be refused as well, and the captured
      # value again, which must still return the capture. A page that ignores the parameter and
      # changes between renders, or a limiter that trips mid-scan, fails one of them.
      #
      # Known false positives: a fold refused with another document that differs from the
      # capture only in numbers reads as the same file; and a server that normalises `..` and
      # then confines the result (werkzeug `safe_join`, Go `http.Dir`) is reported, since the rule
      # proves `..` was folded, not that the read escaped.
      # Known misses: a control that differs from the capture only in numbers under the same
      # status suppresses the finding; and a handler that opens BASE + value on a real filesystem
      # answers `x/../doc` with ENOENT, because the kernel looks `x` up before applying `..`.
      #
      # Non-intrusive: it re-reads a file the browser already fetched (no `/etc/passwd`). Gated hard:
      #   * GET by default (the confirmation compares BODIES → HEAD out); Options#allow_unsafe widens
      #     to other body-bearing methods for a deliberate manual/AGGRESSIVE run.
      #   * 2xx captured status with a non-empty body — there must be a real served resource + baseline.
      #   * a PATH-LIKE parameter (value holds a `/` or a file extension, or a known file-ish name) whose
      #     value does not already contain `..` — so arbitrary params aren't probed.
      # Insertion points come from the shared `InsertionPoints` model (query today).
      class LfiParamTraversal < Rule
        FOLD     = "x/../"      # value -> x/../value          (literal ..)
        ENC_FOLD = "x/%2e%2e/"  # value -> x/%2e%2e/value      (encoded .. — defeats a literal-".." filter)
        CONTROL  = "x/zzznope/" # value -> x/zzznope/value     (a real subdir that cannot normalize back)
        CONTROL2 = "x/zzzgone/" # the same question again, asked only to confirm a candidate

        # Statuses that say "not now", never "no such file": timed out, throttled, or a front end
        # with no backend. A 500 is not here, since an unhandled file-not-found answers exactly that.
        NOT_AN_ANSWER = {408, 425, 429, 502, 503, 504}

        # Param names that conventionally carry a filesystem path/filename — and little else.
        # `name`, `url`, `view`, `page`, and `load` were dropped: `?name=John`, `?view=grid`, and
        # `?page=2` are ordinary application parameters, and this name list is checked REGARDLESS
        # of the value, so each of them alone sent three probes at a large share of all traffic.
        # Nothing is lost by dropping them — a genuinely file-shaped value under any name still
        # qualifies through the `/` or file-extension tests below.
        KNOWN_FILE_PARAMS = Set{"file", "filename", "filepath", "path", "template", "doc",
                                "document", "download", "include", "dir", "folder"}
        # File-extension tells. The extension must not be followed by another word character, so
        # `.js` no longer matches inside `.json` and `.md` no longer matches inside `.mdx` — the
        # old plain `includes?` treated both as file-like.
        FILE_EXT = /\.(?:pdf|js|css|png|jpe?g|gif|svg|txt|json|xml|html?|php|log|csv|md|ya?ml|ini|conf)(?![0-9a-z])/i
        # A value that is only digits is an identifier, never a traversal-useful filename. Guards
        # the NAME-based branch, where the value is otherwise unconstrained (`?doc=1234`).
        NUMERIC_VALUE = /\A\d+\z/

        def info : RuleInfo
          RuleInfo.new("lfi_param_traversal", "Parameter path traversal",
            "Re-fetches a file parameter through a folded `..` (file=x/../doc) and flags the same content coming back.",
            Category::ACTIVE)
        end

        def requests_per_flow : Range(Int32, Int32)
          2..5 # fold + encoded-fold, a control once one was served, then two confirming requests on a candidate
        end

        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          s, slot = gate(detail, opts) || return nil
          InsertionPoints.dedup_key("lfi_param_traversal", detail, s.method, s.path, [slot])
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          s, slot = gate(detail, opts) || return nil
          fold = InsertionPoints.build(detail, [{slot, InsertionPoints::Change.new(prefix: FOLD)}])
          followups = [
            InsertionPoints.build(detail, [{slot, InsertionPoints::Change.new(prefix: ENC_FOLD)}]),
            InsertionPoints.build(detail, [{slot, InsertionPoints::Change.new(prefix: CONTROL)}]),
            InsertionPoints.build(detail, [{slot, InsertionPoints::Change.new(prefix: CONTROL2)}]),
            InsertionPoints.build(detail, [{slot, InsertionPoints::Change.new(prefix: "")}]),
          ]
          key = InsertionPoints.dedup_key("lfi_param_traversal", detail, s.method, s.path, [slot])
          # `canary` carries the captured raw value: detections_all masks it and the sent variants.
          Plan.new(fold, [Param.new(slot.loc.label, slot.name, slot.raw_value)], key, followups)
        end

        # After the folds when neither was served. After the control unless it was refused: the capture is not
        # visible here, but a finding needs a fold that matches it and a control that does not, so
        # a control that matches every served fold rules one out.
        def stop_after?(plan : Plan, results : Array(Repeater::Result)) : Bool
          return results.none? { |r| served?(r) } if results.size == 2
          return false unless results.size == 3
          needles = needles(plan.params.first?.try(&.canary) || "")
          refused = refusal(results[2], needles) || return true
          results.first(2).none? do |r|
            served?(r) && page(r, needles) != refused
          end
        end

        private def served?(result : Repeater::Result) : Bool
          result.ok? && (200..299).includes?(probe_status(result))
        end

        # The differential: flag High iff a folded variant (literal or encoded `..`) returned the
        # same content as the CAPTURED baseline, both controls did not, and the captured value still
        # does. results = [fold, enc-fold, control, control2, captured value].
        def detections_all(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          base_body = decoded_body(detail.response_head, detail.response_body)
          return [] of Detection if base_body.nil? || base_body.empty?
          needles = needles(plan.params.first?.try(&.canary) || "")
          base = shape(base_body, needles) || return [] of Detection
          return [] of Detection unless confirmed?(results, {detail.row.status, base}, needles)
          hit = matching_fold(results, base, needles) || return [] of Detection

          name = plan.params.first?.try(&.name) || "?"
          [Detection.new("lfi_param_traversal", Category::ACTIVE, detail.row.host, detail.row.url,
            "Parameter path traversal (file read via folded `..`)", Store::Severity::High,
            "param `#{name}`: folded `..` (#{hit}) returned the same content; control differs"[0, 120],
            detail.row.id)]
        rescue
          [] of Detection
        end

        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          detections_all(plan, [result], detail)
        end

        # The label of the first folded variant (literal or encoded `..`) whose 2xx response
        # matches the captured baseline's shape, or nil if neither did.
        private def matching_fold(results : Array(Repeater::Result), base : Int64, needles : Array(Bytes)) : String?
          [{results[0]?, FOLD}, {results[1]?, ENC_FOLD}].each do |(r, label)|
            next unless r && served?(r)
            return label if shape(decoded_body(r.head, r.body), needles) == base
          end
          nil
        end

        # Both controls were refused, and the captured value still returns `capture`. A catch-all that
        # serves the capture for a control (a nonexistent subdir) has no traversal signal: the fold
        # match would fire on everything.
        private def confirmed?(results : Array(Repeater::Result), capture : {Int32?, Int64?}, needles : Array(Bytes)) : Bool
          controls = [results[2]?, results[3]?].map { |r| r && refusal(r, needles) }
          return false if controls.any? { |answer| answer.nil? || answer == capture }
          live = results[4]?
          !!live && Evidence.complete?(live) && page(live, needles) == capture
        end

        # A control's answer as {status, shape}, or nil when it is no answer about the file.
        private def refusal(control : Repeater::Result, needles : Array(Bytes)) : {Int32, Int64?}?
          return nil unless Evidence.complete?(control)
          return nil if NOT_AN_ANSWER.includes?(probe_status(control))
          page(control, needles)
        end

        private def page(result : Repeater::Result, needles : Array(Bytes)) : {Int32, Int64?}
          {probe_status(result), shape(decoded_body(result.head, result.body), needles)}
        end

        # The body's shape alone, over all of it: status and head are held fixed, since only
        # content is compared, and `decoded_body` already capped it at BODY_CAP.
        private def shape(body : Bytes?, needles : Array(Bytes)) : Int64?
          return nil unless body
          Fuzz::Shape.compute(200, nil, nil, false, false, Bytes.empty, body, needles, Int32::MAX)
        end

        # The captured value and every value this rule sent, raw and decoded. One list for every
        # body, so all four are masked alike. A folded value starts before the captured value it
        # contains, so the left-to-right scan masks it as one span.
        private def needles(raw : String) : Array(Bytes)
          values = [raw, decode(raw)]
          list = [FOLD, ENC_FOLD, CONTROL, CONTROL2, ""].flat_map { |pre| values.map { |v| pre + v } }
          list.uniq.select { |v| v.bytesize >= Fuzz::Shape::MIN_NEEDLE }.map(&.to_slice)
        end

        private def decode(s : String) : String
          URI.decode_www_form(s)
        rescue
          s
        end

        # Shared gate for plan + dedup_key. Returns {surface, the first path-like slot (name
        # scrubbed for PCRE/evidence safety)} for an eligible flow, else nil. The scrub stays here
        # rather than in InsertionPoints: `path_like?` runs PCRE (`FILE_EXT`/`NUMERIC_VALUE`) over
        # the value, and Crystal's Regex RAISES on non-UTF-8; the module keeps values UNSCRUBBED so
        # rules that re-send them (all the others) preserve bytes, and lfi scrubs at the point of use.
        private def gate(detail : Store::FlowDetail, opts : Options) : {InsertionPoints::Surface, InsertionPoints::Slot}?
          s = InsertionPoints.enumerate(detail, opts, InsertionPoints::DEFAULT_LOCATIONS) || return nil
          return nil unless diff_method_allowed?(s.method, opts)
          status = detail.row.status
          return nil unless status && (200..299).includes?(status)
          rb = detail.response_body
          return nil if rb.nil? || rb.empty?
          found = s.slots.find do |slot|
            next false if slot.raw_value.empty?
            v = slot.value.scrub
            next false if v.includes?("..") # already-traversing / degenerate
            path_like?(slot.name.scrub, v)
          end
          return nil unless found
          {s, found.copy_with(name: found.name.scrub)}
        end

        # Path-like: the value carries a `/` or a file-extension tell, or the name is a conventional
        # file/path parameter AND the value is not a bare identifier.
        private def path_like?(name : String, value : String) : Bool
          return true if value.includes?('/')
          return true if FILE_EXT.matches?(value)
          KNOWN_FILE_PARAMS.includes?(name.downcase) && !NUMERIC_VALUE.matches?(value)
        end
      end
    end
  end
end
