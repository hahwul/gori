require "uri"
require "./types"
require "./evidence"
require "./insertion_points"
require "./differential"
require "../../miner/types"
require "../../proxy/codec/http1"
require "../../proxy/codec/content_decode"
require "../../fuzz/shape"
require "../../utf8"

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
      # shape reads the whole decoded body the rule keeps (ANSWER_CAP), not the fuzz window, so a
      # long shared layout cannot hide the part that differs. Each value the rule sent, and the
      # captured one, is masked as a needle, so a page that prints its own URL still matches.
      # The control is judged by the SAME comparator, so a catch-all whose renders differ only by
      # such tokens, or that echoes the value, stays suppressed. A control answered with another
      # status than the capture's is a different answer whatever its body.
      #
      # "The control differs" has to mean the server refused THAT value, not that something else got
      # in the way of one request. So a control that was throttled, timed out or cut short proves
      # nothing, and a candidate is confirmed by three more requests (`stop_after?` skips them
      # otherwise): a second nonexistent directory that must be refused in the same words, and the
      # captured value again, as it was and under a URL no cache has seen, which must both still
      # return the capture. A page that ignores the parameter and changes between renders, whether or
      # not a cache in front hides it, or a limiter that trips mid-scan, fails one of them.
      #
      # Known false positives: a fold refused with another document that differs from the
      # capture only in numbers reads as the same file; and a server that normalises `..` and
      # then confines the result (werkzeug `safe_join`, Go `http.Dir`) is reported, since the rule
      # proves `..` was folded, not that the read escaped.
      # Known misses: a control that differs from the capture only in numbers under the same
      # status suppresses the finding; and on a real filesystem `x/../doc` answers ENOENT, because
      # the kernel looks `x` up before applying `..`. So the fold goes through the value's OWN
      # first directory when it has one (`docs/a.pdf` -> `docs/../docs/a.pdf`), which exists. A
      # bare file name has no such directory: only the AGGRESSIVE legs below can test that on a
      # real filesystem, and `limits` says so.
      #
      # AGGRESSIVE adds three reads of /etc/passwd in place of the value: eight literal `../`, the
      # same percent-encoded, and the absolute path (a handler that JOINS paths drops its base
      # for one). They are judged on the file's own first line, not on a comparison, so a hit
      # proves the read left its directory.
      #
      # Non-intrusive: it re-reads a file the browser already fetched (`/etc/passwd` under AGGRESSIVE only). Gated hard:
      #   * GET by default (the confirmation compares BODIES → HEAD out); Options#allow_unsafe widens
      #     to other body-bearing methods for a deliberate manual/AGGRESSIVE run.
      #   * 2xx captured status with a non-empty body — there must be a real served resource + baseline.
      #   * a PATH-LIKE parameter (value holds a `/` or a file extension, or a known file-ish name) whose
      #     value does not already contain `..` — so arbitrary params aren't probed. Not a search box:
      #     `q=TCP/IP` and `q=TCP/../TCP/IP` are the same words to a search engine, while the control
      #     adds a word that no document has.
      # Insertion points come from the shared `InsertionPoints` model (query today).
      class LfiParamTraversal < Rule
        FOLD     = "x/../"      # value -> x/../value          (literal ..)
        ENC_FOLD = "x/%2e%2e/"  # value -> x/%2e%2e/value      (encoded .. — defeats a literal-".." filter)
        CONTROL  = "x/zzznope/" # value -> x/zzznope/value     (a real subdir that cannot normalize back)
        CONTROL2 = "x/zzzgone/" # the same question again, asked only to confirm a candidate

        # Statuses that say "not now", never "no such file": timed out, throttled, or a front end
        # with no backend. A 500 is not here, since an unhandled file-not-found answers exactly that.
        NOT_AN_ANSWER = {408, 425, 429, 502, 503, 504}

        # The AGGRESSIVE legs, by the wording their evidence uses. Each replaces the value.
        PASSWD_LEGS = [
          {"../ x8", "../" * 8 + "etc/passwd"},
          {"encoded ../ x8", "%2e%2e%2f" * 8 + "etc%2fpasswd"},
          {"absolute path", "/etc/passwd"},
        ]
        # results = [fold, enc-fold, (under AGGRESSIVE) one per PASSWD_LEGS entry, control, control2,
        # captured value, captured value uncached]. The controls come last, so `stop_after?` can drop
        # them alone.
        PASSWD_START = 2
        # Anywhere a page or a JSON string can put it: `<pre>root:x:0:0:`, `"content":"root:x:0:0:`.
        PASSWD_LINE = Utf8.tolerant(/(?:(?<![\w.\-])|(?<=\\n))root:[^:\r\n]{0,128}:0:0:/)
        # A directory name safe to repeat in any location's encoding.
        PLAIN_SEGMENT = /\A[A-Za-z0-9._~-]+\z/

        # Param names that conventionally carry a filesystem path/filename — and little else.
        # `name`, `url`, `view`, `page`, and `load` were dropped: `?name=John`, `?view=grid`, and
        # `?page=2` are ordinary application parameters, and this name list is checked REGARDLESS
        # of the value, so each of them alone sent three probes at a large share of all traffic.
        # Nothing is lost by dropping them — a genuinely file-shaped value under any name still
        # qualifies through the `/` or file-extension tests below.
        KNOWN_FILE_PARAMS = Set{"file", "filename", "filepath", "path", "template", "doc",
                                "document", "download", "include", "dir", "folder"}
        # Names of a search term. A value that opens with `/` is a path under any name.
        SEARCH_PARAMS = Set{"q", "query", "s", "search", "keyword", "keywords", "term", "terms", "kw"}
        # File-extension tells. The extension must not be followed by another word character, so
        # `.js` no longer matches inside `.json` and `.md` no longer matches inside `.mdx` — the
        # old plain `includes?` treated both as file-like.
        FILE_EXT = /\.(?:pdf|js|css|png|jpe?g|gif|svg|txt|json|xml|html?|php|log|csv|md|ya?ml|ini|conf)(?![0-9a-z])/i
        # A value that is only digits is an identifier, never a traversal-useful filename. Guards
        # the NAME-based branch, where the value is otherwise unconstrained (`?doc=1234`).
        NUMERIC_VALUE = /\A\d+\z/

        def info : RuleInfo
          RuleInfo.new("lfi_param_traversal", "Parameter path traversal",
            "Re-fetches a file parameter through a folded `..` (file=docs/../docs/a.pdf) and flags the same content coming back.",
            Category::ACTIVE)
        end

        def requests_per_flow : Range(Int32, Int32)
          # fold + encoded-fold, a control once one was served, then three confirming requests on a
          # candidate. AGGRESSIVE adds PASSWD_LEGS (the default posture is reported).
          2..6
        end

        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          s, slot = gate(detail, opts) || return nil
          key_string(detail, s, slot, opts)
        end

        # `|dir` for a value with a directory of its own: that fold tests what a bare file name
        # cannot, so an earlier `?file=a.pdf` must not stand for a later `?file=docs/a.pdf`.
        # `|aggr` as the sibling rules mark it: the backfill after a switch to AGGRESSIVE must
        # not skip a surface whose passwd legs never ran.
        private def key_string(detail : Store::FlowDetail, s : InsertionPoints::Surface,
                               slot : InsertionPoints::Slot, opts : Options) : String
          "#{InsertionPoints.dedup_key("lfi_param_traversal", detail, s.method, s.path, [slot])}" \
          "#{folds(slot)[0] == FOLD ? "" : "|dir"}#{opts.aggressive ? "|aggr" : ""}"
        end

        def limits(detail : Store::FlowDetail, opts : Options) : String?
          return nil if opts.aggressive
          _, slot = gate(detail, opts) || return nil
          return nil unless folds(slot)[0] == FOLD
          "a bare file name gives no directory to climb out of on a real filesystem; aggressive also asks for /etc/passwd"
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          s, slot = gate(detail, opts) || return nil
          fold, enc_fold, control, control2 = folds(slot)
          primary = with_prefix(detail, slot, fold)
          followups = [with_prefix(detail, slot, enc_fold)]
          PASSWD_LEGS.each { |(_, path)| followups << replaced(detail, slot, path) } if opts.aggressive
          followups << with_prefix(detail, slot, control) << with_prefix(detail, slot, control2)
          captured = InsertionPoints.build(detail, [{slot, InsertionPoints::Change.new(prefix: "")}])
          followups << captured << uncached(captured)
          key = key_string(detail, s, slot, opts)
          # `canary` carries the captured raw value: detections_all masks it and the sent variants.
          Plan.new(primary, [Param.new(slot.loc.label, slot.name, slot.raw_value)], key, followups)
        end

        # The two folded prefixes for `slot` and their two controls: through the value's own first
        # directory when it has a plain one, else through a made-up `x`. `/var/www/a` keeps its
        # leading slash. All four share that first segment, so a router that picks its content by
        # it (`?page=en/home`) answers the control like the fold and is not reported.
        private def folds(slot : InsertionPoints::Slot) : {String, String, String, String}
          value = slot.value.scrub
          lead = value.starts_with?('/') ? "/" : ""
          dir, slash, _ = value.lchop('/').partition('/')
          return {FOLD, ENC_FOLD, CONTROL, CONTROL2} if slash.empty? || !PLAIN_SEGMENT.matches?(dir) || dir == "."
          # An absolute value brings its own separator after the `..`.
          tail = lead.empty? ? "/" : ""
          {"#{lead}#{dir}/..#{tail}", "#{lead}#{dir}/%2e%2e#{tail}", "#{lead}#{dir}/zzznope#{tail}", "#{lead}#{dir}/zzzgone#{tail}"}
        end

        # A JSON string or a multipart part, which no server percent-decodes: `%2e%2e` stays as it is
        # spelled, so the whole value is replaced by its text.
        private def verbatim?(slot : InsertionPoints::Slot) : Bool
          slot.loc.json? || slot.loc.multipart?
        end

        # The value behind `prefix`.
        private def with_prefix(detail : Store::FlowDetail, slot : InsertionPoints::Slot, prefix : String) : Bytes
          change = verbatim?(slot) ? InsertionPoints::Change.new(replace: prefix + slot.value) : InsertionPoints::Change.new(prefix: prefix)
          InsertionPoints.build(detail, [{slot, change}])
        end

        # `path` in place of the value, wire-ready as spelled.
        private def replaced(detail : Store::FlowDetail, slot : InsertionPoints::Slot, path : String) : Bytes
          return InsertionPoints.build(detail, [{slot, InsertionPoints::Change.new(replace: path)}]) if verbatim?(slot)
          InsertionPoints.build(detail, [{slot.copy_with(raw_value: ""), InsertionPoints::Change.new(prefix: path)}])
        end

        # Before the controls when neither fold was served. After the first control unless it was
        # refused: the capture is not visible here, but a finding needs a fold that matches it and a
        # control that does not, so a control that matches every served fold rules one out.
        def stop_after?(plan : Plan, results : Array(Repeater::Result)) : Bool
          control = control_index(plan)
          return results.first(2).none? { |r| served?(r) } if results.size == control
          return false unless results.size == control + 1
          needles = needles(plan.params.first?.try(&.canary) || "")
          refused = refusal(results[control], needles) || return true
          results.first(2).none? do |r|
            served?(r) && page(r, needles) != refused
          end
        end

        # Where the first control sits: fourth from the end of the full set.
        private def control_index(plan : Plan) : Int32
          plan.followups.size - 3
        end

        private def served?(result : Repeater::Result) : Bool
          result.ok? && (200..299).includes?(probe_status(result))
        end

        # The differential: flag High iff a folded variant (literal or encoded `..`) returned the
        # same content as the CAPTURED baseline, both controls did not, and the captured value still
        # does. See PASSWD_START for the order of `results`.
        def detections_all(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          base_body = decoded_body(detail.response_head, detail.response_body)
          return [] of Detection if base_body.nil? || base_body.empty?
          name = plan.params.first?.try(&.name) || "?"
          control = control_index(plan)
          passwd_detection(results[PASSWD_START...control]? || [] of Repeater::Result, base_body, name, detail).try { |d| return [d] }
          fold_detections(results, results.skip(control), base_body, needles(plan.params.first?.try(&.canary) || ""), name, detail)
        rescue
          [] of Detection
        end

        private def passwd_detection(legs : Array(Repeater::Result), base_body : Bytes, name : String,
                                     detail : Store::FlowDetail) : Detection?
          return nil unless i = passwd_leg(legs, base_body)
          Detection.new("lfi_param_traversal", Category::ACTIVE, detail.row.host, detail.row.url,
            "Parameter path traversal (read /etc/passwd)", Store::Severity::Critical,
            "param `#{name}`: #{PASSWD_LEGS[i][0]} returned /etc/passwd"[0, 120], detail.row.id, leg: PASSWD_START + i)
        end

        private def fold_detections(results : Array(Repeater::Result), controls : Array(Repeater::Result),
                                    base_body : Bytes, needles : Array(Bytes),
                                    name : String, detail : Store::FlowDetail) : Array(Detection)
          base = shape(base_body, needles) || return [] of Detection
          return [] of Detection unless confirmed?(controls, {detail.row.status, base}, needles)
          leg = matching_fold(results, base, needles) || return [] of Detection
          hit = leg == 0 ? "literal" : "encoded"

          [Detection.new("lfi_param_traversal", Category::ACTIVE, detail.row.host, detail.row.url,
            "Parameter path traversal (file read via folded `..`)", Store::Severity::High,
            "param `#{name}`: folded `..` (#{hit}) returned the same content; control differs"[0, 120],
            detail.row.id, leg: leg)]
        end

        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          detections_all(plan, [result], detail)
        end

        # The index of the first folded variant (literal or encoded `..`) whose 2xx response
        # matches the captured baseline's shape, or nil if neither did.
        private def matching_fold(results : Array(Repeater::Result), base : Int64, needles : Array(Bytes)) : Int32?
          (0..1).find do |i|
            r = results[i]?
            next false unless r && served?(r)
            shape(decoded_body(r.head, r.body), needles) == base
          end
        end

        # The first `PASSWD_LEGS` entry answered with a passwd file, or nil. Not on an endpoint
        # whose captured page already shows that line (a tutorial, a log viewer).
        private def passwd_leg(legs : Array(Repeater::Result), base_body : Bytes) : Int32?
          return nil if legs.empty? || passwd?(base_body)
          legs.index do |r|
            next false unless r.ok?
            body = decoded_body(r.head, r.body)
            !body.nil? && passwd?(body)
          end
        end

        private def passwd?(body : Bytes) : Bool
          PASSWD_LINE.matches?(String.new(body).scrub)
        end

        # `legs` = [control, control2, captured value, captured value uncached]. Both controls got one
        # refusal, and the captured value still returns `capture`. A catch-all that serves the
        # capture for a control (a nonexistent subdir) has no traversal signal: the fold match would
        # fire on everything. A server that refuses the cache buster itself is not held to it, nor is
        # one that got one status for it and another for the captured request.
        private def confirmed?(legs : Array(Repeater::Result), capture : {Int32?, Int64?}, needles : Array(Bytes)) : Bool
          controls = [legs[0]?, legs[1]?].map { |r| r && refusal(r, needles) }
          return false if controls.any? { |answer| answer.nil? || answer == capture } || controls.uniq.size > 1
          live, uncached = legs[2]?, legs[3]?
          return false unless live && uncached && Evidence.complete?(live) && page(live, needles) == capture
          return false unless Evidence.answered?(uncached)
          probe_status(uncached) != capture[0] || page(uncached, needles) == capture
        end

        # A control's answer as {status, shape}, or nil when it is no answer about the file.
        private def refusal(control : Repeater::Result, needles : Array(Bytes)) : {Int32, Int64?}?
          return nil unless Evidence.complete?(control)
          return nil if NOT_AN_ANSWER.includes?(probe_status(control))
          page(control, needles)
        end

        private def page(result : Repeater::Result, needles : Array(Bytes)) : {Int32, Int64?}
          body = decoded_body(result.head, result.body).try { |bytes| Differential.without_buster(bytes) }
          {probe_status(result), shape(body, needles)}
        end

        # The body's shape alone, over all of it: status and head are held fixed, since only
        # content is compared, and `decoded_body` already capped it at ANSWER_CAP.
        private def shape(body : Bytes?, needles : Array(Bytes)) : Int64?
          return nil unless body
          Fuzz::Shape.compute(200, nil, nil, false, false, Bytes.empty, body, needles, Int32::MAX)
        end

        # The captured value and every value this rule sent, raw and decoded. One list for every
        # body, so all four are masked alike. A folded value starts before the captured value it
        # contains, so the left-to-right scan masks it as one span.
        private def needles(raw : String) : Array(Bytes)
          values = [raw, decode(raw)]
          own = decode(raw).scrub.lchop('/').partition('/')[0]
          prefixes = [FOLD, ENC_FOLD, CONTROL, CONTROL2, ""]
          # The controls' own directory alone, for an error that spells the path its own way.
          values.concat({"zzznope", "zzzgone"})
          {"..", "%2e%2e", "zzznope", "zzzgone"}.each { |up| prefixes << "#{own}/#{up}/" << "/#{own}/#{up}" }
          list = prefixes.flat_map { |pre| values.map { |v| pre + v } }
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
            path_like?(slot.key.scrub, v)
          end
          return nil unless found
          {s, found.copy_with(name: found.name.scrub)}
        end

        # Path-like: the value carries a `/` or a file-extension tell, or the name is a conventional
        # file/path parameter AND the value is not a bare identifier.
        private def path_like?(name : String, value : String) : Bool
          return value.starts_with?('/') if SEARCH_PARAMS.includes?(name.downcase)
          return true if value.includes?('/')
          return true if FILE_EXT.matches?(value)
          KNOWN_FILE_PARAMS.includes?(name.downcase) && !NUMERIC_VALUE.matches?(value)
        end
      end
    end
  end
end
