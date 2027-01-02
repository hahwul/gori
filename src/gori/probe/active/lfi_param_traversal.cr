require "uri"
require "./types"
require "./evidence"
require "./insertion_points"
require "./recent"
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
      #     file=doc.pdf  ->  file=x/../doc.pdf   (then an encoded  x/%2e%2e/  and a doubled  x/....//,
      #                                            which is  x/../  once a filter has taken  ../  out)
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
      # A timestamp is ten digits or more, and folding it is what lets two renders of one page
      # match. An ordinary number is content: two reports that differ only in their figures are
      # different files, and a shape that folded those figures away read the fold's other report
      # as the capture. Those shorter runs are compared as written, after the same needles.
      # The control is judged by the SAME comparator, so a catch-all whose renders differ only by
      # such tokens, or that echoes the value, stays suppressed. A control answered with another
      # status than the capture's is a different answer whatever its body.
      #
      # "The control differs" has to mean the server refused THAT value, not that something else got
      # in the way of one request. So a control that was throttled, timed out or cut short proves
      # nothing, and a candidate is confirmed by three more requests: a second nonexistent directory
      # that must be refused in the same words, and the captured value again, as it was and under a
      # URL no cache has seen, which must both still return the capture. A page that ignores the
      # parameter and changes between renders, whether or not a cache in front hides it, or a limiter
      # that trips mid-scan, fails one of them.
      #
      # A server that takes `..` as a client may write it and keeps the result inside its root
      # (Go `http.Dir`, Node `path.join("/", p)`, a CMS that looks pages up by path) stops at that root
      # however many `..` there are. So the next request climbs out for certain,
      # `docs/../../../../../../../../docs/a.pdf`: whoever still returns the capture has confined it. One
      # that refuses such a path instead may do it with a status of its own (Express 403, Django 400,
      # both 404 for a missing file). So may a firewall that counts the `..`, so the next request has
      # the same run of them without leaving the root, `docs/docs/…/../../…/docs/a.pdf`: whoever
      # returns the capture for it knows its root and keeps to it. That root can lie above the files
      # (ASP.NET's `MapPath` and a JSP forward keep to the application, whose `web.config` is then one
      # step away), so a last one goes a single step up, `docs/../../docs/a.pdf`: a missing file there
      # was looked for. A server that refuses with the status of a missing file (werkzeug `safe_join`)
      # answers like one that looked outside and found nothing, so what is left is Medium: `..` was
      # folded, and only the AGGRESSIVE legs can prove that a read escaped.
      #
      # An absolute value (`file=/srv/app/docs/a.pdf`) comes back from that climb on every server,
      # since the kernel stops at `/` as well. Its last requests ask for
      # `/proc/self/root/srv/app/docs/a.pdf` instead, then for the same behind the value's own directory
      # and a climb out of it, since a handler may look at how the value starts. On Linux that is the
      # same file, also for a handler that resolves the path before it checks it, or that cuts the value
      # where its own directory begins. So the same is asked below a directory that no system has: one of
      # those returns the capture again, or refuses it with another status than a missing file. Then
      # `/dev/null`, which holds nothing: the page without its content, where a missing file gets another
      # one, is a read outside of every directory (High). Where the same file did not come back that way
      # (no Linux, or a server that keeps to its root), one that a climb to `/` and down again does not
      # reach either, or that alone, is confined. What is left is Medium when the value names a directory
      # that systems really have, and nothing when it does not, since `/docs/a.pdf` is then most likely a
      # page of the site.
      #
      # Known misses: a control that differs from the capture only in a timestamp or another
      # ten-digit run, under the same status, suppresses the finding; and on a real filesystem
      # `x/../doc` answers ENOENT, because the kernel looks `x` up before applying `..`. So the
      # fold goes through the value's OWN first directory when it has one (`docs/a.pdf` ->
      # `docs/../docs/a.pdf`), which exists, and through the last one of an absolute path
      # (`/srv/docs/a.pdf` -> `/srv/docs/../docs/a.pdf`), which a check of its beginning lets pass. That
      # one may be a link, whose `..` is elsewhere, so the encoded fold takes its first. A bare file name has no such directory: only the AGGRESSIVE legs below can test that on a
      # real filesystem, and `limits` says so.
      #
      # AGGRESSIVE adds reads of /etc/passwd in place of the value (`PASSWD_LEGS`): eight `../` as they
      # are, percent-encoded once and twice, and doubled; the absolute path (a handler that JOINS paths
      # drops its base for one); and the climb behind the value's own directory. They are judged on the
      # file's own first line, not on a comparison, so a hit proves the read left its directory.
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
        # One step up: as it is, encoded (defeats a literal-".." filter), and doubled (one that takes `../`
        # out once). In front of the value behind a directory, each is a fold that names the same file.
        STEPS      = {"../", "%2e%2e/", "....//"}
        STEP_NAMES = {"literal", "encoded", "doubled"}
        # In its place, a real subdirectory that cannot normalize back, and the same question again,
        # asked only to confirm a candidate.
        MISSES = {"zzznope/", "zzzgone/"}
        NO_DIR = "x" # the made-up directory in front of a bare file name
        CLIMB  = 8   # deeper than any document root lies

        # Statuses that say "not now", never "no such file": timed out, throttled, or a front end
        # with no backend. A 500 is not here, since an unhandled file-not-found answers exactly that.
        NOT_AN_ANSWER = {408, 425, 429, 502, 503, 504}

        # The AGGRESSIVE legs, by the wording their evidence uses. Each replaces the value.
        PASSWD_LEGS = [
          {"../ x8", "../" * 8 + "etc/passwd"},
          {"encoded ../ x8", "%2e%2e%2f" * 8 + "etc%2fpasswd"},
          {"absolute path", "/etc/passwd"},
          {"doubled ../ x8", "....//" * 8 + "etc/passwd"},
          {"twice encoded ../ x8", "%252e%252e%252f" * 8 + "etc%252fpasswd"},
        ]
        # And behind the value's own directory, when it has one.
        PASSWD_IN_DIR = "../ x8 behind its directory"
        # results = [one fold per STEPS entry, (under AGGRESSIVE) the passwd legs, control, control2,
        # captured value, captured value uncached, and what tells whether the value is confined]. The
        # names count from the first control. Each of the last ones is there once per spelling of a climb
        # (`spelling`), the first three of an absolute value for PROC_ROOT alone as well.
        PASSWD_START = STEPS.size
        CONFIRMING   = 4
        # Of a relative value: past any root, as many steps below it, and one step above.
        CLIMB_LEG     = CONFIRMING
        LEVEL_LEG     = CLIMB_LEG + 2
        ABOVE_LEG     = LEVEL_LEG + 2
        RELATIVE_LEGS = ABOVE_LEG + 2
        # Of an absolute one: the same file, a missing one and `/dev/null`, and the same file by way of `/`.
        SAME_LEG      = CONFIRMING
        GONE_LEG      = SAME_LEG + 3
        NULL_LEG      = GONE_LEG + 3
        BACK_LEG      = NULL_LEG + 3
        ABSOLUTE_LEGS = BACK_LEG + 2
        # Anywhere a page or a JSON string can put it: `<pre>root:x:0:0:`, `"content":"root:x:0:0:`.
        PASSWD_LINE = Utf8.tolerant(/(?:(?<![\w.\-])|(?<=\\n))root:[^:\r\n]{0,128}:0:0:/)
        # The root of the file system once more, by a path that no document root has.
        PROC_ROOT = "/proc/self/root"
        # The raw value of an absolute path, in any location's encoding, and one below a directory
        # that a system has. A site has pages under some of those names too, so these need one more.
        ABSOLUTE   = /\A(?:\\?\/|%2F)/i
        SYSTEM_DIR = /\A(?:\\?\/|%2F)(?:(?:etc|mnt|opt|private|srv|tmp|usr|var)|(?:app|data|home|media|root|users|www)(?:\\?\/|%2F)[^\/%\\]+)(?:\\?\/|%2F)/i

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
        # What DataTables sends as such.
        private SEARCH_VALUE = /\Asearch(?:\[|%5B|[.\/])value(?:\]|%5D)?\z/i

        # Whether the field `name`, with `key` as the last part of that, is what a search looks for.
        def self.search?(key : String, name : String) : Bool
          SEARCH_PARAMS.includes?(key.downcase) || SEARCH_VALUE.matches?(name.scrub)
        end

        # File-extension tells. The extension must not be followed by another word character, so
        # `.js` no longer matches inside `.json` and `.md` no longer matches inside `.mdx` — the
        # old plain `includes?` treated both as file-like.
        FILE_EXT = begin
          office = "docx?|docm|xlsx?|xlsm|pptx?|od[tsp]|rtf|hwpx?|epub"
          packed = "zip|rar|7z|t?gz|tar|bz2|bak|sql"
          media = "webp|bmp|ico|tiff?|mp[34]|m4[av]|webm|mov|avi|wav|ogg"
          /\.(?:pdf|js|css|png|jpe?g|gif|svg|txt|json|xml|html?|php|log|csv|md|ya?ml|ini|conf|#{office}|#{packed}|#{media})(?![0-9a-z])/i
        end
        # A value that is only digits is an identifier, never a traversal-useful filename. Guards
        # the NAME-based branch, where the value is otherwise unconstrained (`?doc=1234`).
        NUMERIC_VALUE = /\A\d+\z/

        def info : RuleInfo
          RuleInfo.new("lfi_param_traversal", "Parameter path traversal",
            "Re-fetches a file parameter through a folded `..` (file=docs/../docs/a.pdf) and flags the same content coming back, unless the server keeps to its root.",
            Category::ACTIVE)
        end

        def requests_per_flow : Range(Int32, Int32)
          # The folds until one is served, then on a candidate two controls, two confirming requests, and
          # up to four that tell whether the value is confined. AGGRESSIVE adds PASSWD_LEGS (the default
          # posture is reported).
          2..STEPS.size + CONFIRMING + 4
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
          "#{own_dir(spelled(slot)) ? "|dir" : ""}#{opts.aggressive ? "|aggr" : ""}"
        end

        def limits(detail : Store::FlowDetail, opts : Options) : String?
          return nil if opts.aggressive
          _, slot = gate(detail, opts) || return nil
          if own_dir(spelled(slot)).nil?
            "a bare file name gives no directory to climb out of on a real filesystem; aggressive also asks for /etc/passwd"
          elsif ABSOLUTE.matches?(slot.raw_value.scrub) && !SYSTEM_DIR.matches?(slot.raw_value.scrub)
            "a path from `/` can be told from a page of the site only on Linux; aggressive also asks for /etc/passwd"
          end
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          s, slot = gate(detail, opts) || return nil
          text = spelled(slot)
          values = values(text, verbatim?(slot))
          sent = values.folds.dup
          sent.concat(passwd_values(text)) if opts.aggressive
          followups = (sent + values.controls).map { |value| replaced(detail, slot, value) }
          captured = InsertionPoints.build(detail, [{slot, InsertionPoints::Change.new(prefix: "")}])
          followups << captured << uncached(captured)
          values.last.each { |value| followups << replaced(detail, slot, value) }
          key = key_string(detail, s, slot, opts)
          # `canary` carries the captured value as spelled: detections_all masks it and the sent variants.
          Plan.new(followups.shift, [Param.new(slot.loc.label, slot.name, text)], key, followups)
        end

        # Everything sent in place of a captured value, ready for the wire: the folds, the controls, and what
        # follows the confirming requests.
        private record Values, folds : Array(String), controls : Array(String), last : Array(String) do
          def each(& : String ->) : Nil
            {folds, controls, last}.each(&.each { |value| yield value })
          end
        end

        # All of them share the directory that they fold through, so a router that picks its content by
        # it (`?page=en/home`) answers the control like the fold and is not reported.
        private def values(text : String, verbatim : Bool) : Values
          above, name, rest = own_dir(text) || {"", NO_DIR, text}
          dir = "#{above}#{name}"
          up = {verbatim ? STEPS[0] : STEPS[1], STEPS[2]}
          folds = STEPS.map { |step| "#{dir}/#{step}#{rest}" }.to_a
          if absolute?(text)
            TOP_DIR.match(text).try { |m| folds[1] = "#{m[0]}/#{up[0].rchop('/')}#{text}" }
            out = up.map { |step| "#{dir}/#{step * climb(dir)}" }
            same = {PROC_ROOT, out[0] + PROC_ROOT.lchop('/'), out[1] + PROC_ROOT.lchop('/')}
            gone = {"/", *out}.map { |start| "#{start}#{MISSES[0].rchop('/')}#{text}" }
            last = [*same.map { |start| "#{start}#{text}" }, *gone, *same.map { |start| "#{start}/dev/null" },
                    *out.map { |start| "#{start.rchop('/')}#{text}" }]
          else
            level = up.map { |step| "#{"#{name}/" * CLIMB}#{step * CLIMB}#{text}" }
            last = [*up.map { |step| "#{dir}/#{step * CLIMB}#{text}" }, *level, *up.map { |step| "#{dir}/#{step * 2}#{text}" }]
          end
          Values.new(folds, MISSES.map { |miss| "#{dir}/#{miss}#{rest}" }.to_a, last)
        end

        # The steps that lead from `dir` to the root of the file system.
        private def climb(dir : String) : Int32
          {CLIMB, dir.scan(SEPARATOR).size}.max
        end

        # The directory of `text` to fold through, as what is above it, its name, and what has to follow the
        # `..`. nil when it names none that is plain: the first of a relative path, the last of an absolute one.
        private def own_dir(text : String) : {String, String, String}?
          return nil if ABSOLUTE_URL.matches?(text)
          return FIRST_DIR.match(text).try { |m| {"", m[1], text} } unless absolute?(text)
          last = nil
          text.scan(ANY_DIR) { |m| last = m }
          last.try { |m| {text.byte_slice(0, m.byte_begin(1)), m[1], text.byte_slice(m.byte_begin(1))} }
        end

        # Directory names safe to repeat in any location's encoding, between separators as a request
        # spells them.
        SEPARATOR = Utf8.tolerant(/\/|%2F/i)
        FIRST_DIR = Utf8.tolerant(/\A(?!\.(?:\/|%2F))([A-Za-z0-9._~-]+)(?:\/|%2F)/i)
        ANY_DIR   = Utf8.tolerant(/(?:\/|%2F)(?!\.(?:\/|%2F))([A-Za-z0-9._~-]+)(?=\/|%2F)/i)
        TOP_DIR   = Utf8.tolerant(/\A(?:\/|%2F)(?!\.(?:\/|%2F))[A-Za-z0-9._~-]+(?=\/|%2F)/i)

        private def absolute?(text : String) : Bool
          ABSOLUTE.matches?(text.scrub)
        end

        # What `values` starts from: the value as the request spells it, or its text (`verbatim?`).
        private def spelled(slot : InsertionPoints::Slot) : String
          verbatim?(slot) ? slot.value : slot.raw_value
        end

        # The value of each passwd leg, PASSWD_IN_DIR last.
        private def passwd_values(text : String) : Array(String)
          legs = PASSWD_LEGS.map(&.[1])
          own_dir(text).try { |(above, name, _)| legs << "#{above}#{name}/#{STEPS[0] * climb(above)}etc/passwd" }
          legs
        end

        # A JSON string or a multipart part, which no server percent-decodes: `%2e%2e` stays as it is
        # spelled, so the whole value is replaced by its text.
        private def verbatim?(slot : InsertionPoints::Slot) : Bool
          slot.loc.json? || slot.loc.multipart?
        end

        # `path` in place of the value, wire-ready as spelled.
        private def replaced(detail : Store::FlowDetail, slot : InsertionPoints::Slot, path : String) : Bytes
          return InsertionPoints.build(detail, [{slot, InsertionPoints::Change.new(replace: path)}]) if verbatim?(slot)
          InsertionPoints.build(detail, [{slot.copy_with(raw_value: ""), InsertionPoints::Change.new(prefix: path)}])
        end

        # A confirming leg that was left out means that nothing after it matters (`needless?`).
        def stop_after?(plan : Plan, results : Array(Repeater::Result)) : Bool
          (1..CONFIRMING).includes?(results.size - control_index(plan)) && Evidence.unsent?(results.last)
        end

        # The next fold once one returned the capture; the next passwd leg once one is settled by it, and the
        # controls then or when no fold did; the confirming ones once the first control failed, and of the
        # rest all but the one that `verdict` asks for.
        def needless?(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Bool
          control = control_index(plan)
          at = results.size - control
          param = plan.params.first? || return true
          base_body = decoded_body(detail.response_head, detail.response_body) || return true
          passwd = !passwd_leg(results[PASSWD_START...control]? || [] of Repeater::Result, base_body).nil?
          return passwd if passwd || (at < 0 && results.size >= PASSWD_START)
          needles = needles(param)
          base = shape(base_body, needles) || return true
          fold = matching_fold(results, base, needles)
          return !fold.nil? if at < 0
          fold.nil? || needless_leg?(at, results.skip(control), fold, param, base_body, {detail.row.status, base}, needles)
        end

        private def needless_leg?(at : Int32, legs : Array(Repeater::Result), fold : Int32, param : Param, base_body : Bytes,
                                  capture : {Int32?, Int64?}, needles : Array(Bytes)) : Bool
          case at
          when 0              then false
          when 1...CONFIRMING then refusal(legs[0], needles).in?(nil, capture)
          else                     !confirmed?(legs, capture, needles) || verdict(param, legs, fold, base_body, capture, needles) != at
          end
        end

        # Kept inside some root, or served from wherever the path leads, or neither is known.
        private enum Verdict
          Confined
          Folded
          Anywhere
        end

        # What the legs behind the confirming ones say, or the one to send next.
        private def verdict(param : Param, legs : Array(Repeater::Result), fold : Int32, base_body : Bytes,
                            capture : {Int32?, Int64?}, needles : Array(Bytes)) : Verdict | Int32
          return relative_verdict(legs, spelling(fold), capture, needles) unless absolute?(param.canary)
          same = same_leg(legs, spelling(fold), capture, needles)
          return same if legs[same]?.nil?
          if returned?(legs[same], capture, needles)
            escape_verdict(legs, same - SAME_LEG, base_body, capture, needles)
          elsif SYSTEM_DIR.matches?(param.canary.scrub)
            back_verdict(legs, spelling(fold), capture, needles)
          else
            Verdict::Confined
          end
        end

        private def relative_verdict(legs : Array(Repeater::Result), spelling : Int32, capture : {Int32?, Int64?},
                                     needles : Array(Bytes)) : Verdict | Int32
          climb = legs[CLIMB_LEG + spelling]? || return CLIMB_LEG + spelling
          return Verdict::Confined if returned?(climb, capture, needles)
          return Verdict::Folded unless told_apart?(climb, legs[0])
          level = legs[LEVEL_LEG + spelling]? || return LEVEL_LEG + spelling
          return Verdict::Folded unless returned?(level, capture, needles)
          above = legs[ABOVE_LEG + spelling]? || return ABOVE_LEG + spelling
          Evidence.answered?(above) && !told_apart?(above, legs[0]) ? Verdict::Folded : Verdict::Confined
        end

        # The leg that asks for the same file below PROC_ROOT, alone and then behind a climb.
        private def same_leg(legs : Array(Repeater::Result), spelling : Int32, capture : {Int32?, Int64?},
                             needles : Array(Bytes)) : Int32
          first = legs[SAME_LEG]?
          first.nil? || returned?(first, capture, needles) ? SAME_LEG : SAME_LEG + 1 + spelling
        end

        # `way` is how the same file came back: 0 below PROC_ROOT alone, else behind a climb.
        private def escape_verdict(legs : Array(Repeater::Result), way : Int32, base_body : Bytes,
                                   capture : {Int32?, Int64?}, needles : Array(Bytes)) : Verdict | Int32
          gone = legs[GONE_LEG + way]? || return GONE_LEG + way
          return Verdict::Confined if returned?(gone, capture, needles) || told_apart?(gone, legs[0])
          null = legs[NULL_LEG + way]? || return NULL_LEG + way
          emptied?(null, legs[0], base_body, needles) ? Verdict::Anywhere : Verdict::Folded
        end

        # Climbs to `/` and back down to the file. A server that checks where a path leads allows that and
        # refuses the way out; one that hangs the rest below its root finds nothing there.
        private def back_verdict(legs : Array(Repeater::Result), spelling : Int32, capture : {Int32?, Int64?},
                                 needles : Array(Bytes)) : Verdict | Int32
          gone = legs[GONE_LEG + 1 + spelling]? || return GONE_LEG + 1 + spelling
          back = legs[BACK_LEG + spelling]? || return BACK_LEG + spelling
          refused = told_apart?(gone, legs[0])
          return refused ? Verdict::Confined : Verdict::Folded if returned?(back, capture, needles)
          refused || !Evidence.answered?(back) || told_apart?(back, legs[0]) ? Verdict::Folded : Verdict::Confined
        end

        # Which climb goes with the fold that was served.
        private def spelling(fold : Int32) : Int32
          fold == 2 ? 1 : 0
        end

        # Whether a path outside was refused with another status than a missing file is.
        private def told_apart?(leg : Repeater::Result, control : Repeater::Result) : Bool
          Evidence.answered?(leg) && probe_status(leg) != probe_status(control)
        end

        # Whether an answer is the captured page with nothing where the file was, and not the one for a
        # missing file.
        private def emptied?(leg : Repeater::Result, control : Repeater::Result, base_body : Bytes, needles : Array(Bytes)) : Bool
          return false unless Evidence.complete?(leg) && served?(leg) && page(leg, needles) != page(control, needles)
          body = decoded_body(leg.head, leg.body) || Bytes.empty
          EMPTIED.fetch({needles, base_body, body}) { cut_out?(masked(base_body, needles), masked(body, needles)) }
        end

        # Asked again for each leg behind this one, and a large page takes milliseconds to mask.
        private EMPTIED = Recent({Array(Bytes), Bytes, Bytes}, Bool).new(4)

        # Whether `rest` is `whole` without one piece of it.
        private def cut_out?(whole : Bytes, rest : Bytes) : Bool
          return false unless rest.size < whole.size
          head = rest.each_with_index.take_while { |(byte, i)| byte == whole[i] }.size
          (head...rest.size).all? { |i| rest[i] == whole[whole.size - rest.size + i] }
        end

        private def masked(body : Bytes, needles : Array(Bytes)) : Bytes
          mask_needles(Differential.without_tokens(Utf8.text(body)), needles).to_slice
        end

        private def returned?(leg : Repeater::Result?, capture : {Int32?, Int64?}, needles : Array(Bytes)) : Bool
          !leg.nil? && Evidence.complete?(leg) && page(leg, needles) == capture
        end

        # Where the first control sits.
        private def control_index(plan : Plan) : Int32
          absolute = plan.params.first?.try { |param| absolute?(param.canary) }
          plan.followups.size + 1 - (absolute ? ABSOLUTE_LEGS : RELATIVE_LEGS)
        end

        private def served?(result : Repeater::Result) : Bool
          result.ok? && (200..299).includes?(probe_status(result))
        end

        # The differential: flag iff a folded variant (literal or encoded `..`) returned the same
        # content as the CAPTURED baseline, both controls did not, the captured value still does, and
        # the last requests do not say that the value is confined. See PASSWD_START for the order of
        # `results`.
        def detections_all(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          base_body = decoded_body(detail.response_head, detail.response_body)
          return [] of Detection if base_body.nil? || base_body.empty?
          param = plan.params.first? || return [] of Detection
          control = control_index(plan)
          passwd_detection(results[PASSWD_START...control]? || [] of Repeater::Result, base_body, param.name, detail).try { |d| return [d] }
          fold_detections(results, control, base_body, param, detail)
        rescue
          [] of Detection
        end

        private def passwd_detection(legs : Array(Repeater::Result), base_body : Bytes, name : String,
                                     detail : Store::FlowDetail) : Detection?
          return nil unless i = passwd_leg(legs, base_body)
          Detection.new("lfi_param_traversal", Category::ACTIVE, detail.row.host, detail.row.url,
            "Parameter path traversal (read /etc/passwd)", Store::Severity::Critical,
            "param `#{name}`: #{PASSWD_LEGS[i]?.try(&.[0]) || PASSWD_IN_DIR} returned /etc/passwd"[0, 120], detail.row.id, leg: PASSWD_START + i)
        end

        private def fold_detections(results : Array(Repeater::Result), control : Int32, base_body : Bytes,
                                    param : Param, detail : Store::FlowDetail) : Array(Detection)
          needles = needles(param)
          base = shape(base_body, needles) || return [] of Detection
          capture = {detail.row.status, base}
          legs = results.skip(control)
          return [] of Detection unless confirmed?(legs, capture, needles)
          leg = matching_fold(results, base, needles) || return [] of Detection
          case verdict(param, legs, leg, base_body, capture, needles)
          when Verdict::Confined
            [] of Detection
          when Verdict::Anywhere
            [proc_detection(param.name, detail, control + same_leg(legs, spelling(leg), capture, needles))]
          else
            [Detection.new("lfi_param_traversal", Category::ACTIVE, detail.row.host, detail.row.url,
              "Parameter path traversal (folded `..`, escape not proven)", Store::Severity::Medium,
              "param `#{param.name}`: folded `..` (#{step_name(param, leg)}) returned the same content; control differs"[0, 120],
              detail.row.id, leg: leg)]
          end
        end

        # The encoded fold of an absolute value is sent as it is where nothing would decode it (`values`).
        private def step_name(param : Param, fold : Int32) : String
          fold == 1 && param.location.in?(VERBATIM) && absolute?(param.canary) ? STEP_NAMES[0] : STEP_NAMES[fold]
        end

        private def proc_detection(name : String, detail : Store::FlowDetail, leg : Int32) : Detection
          Detection.new("lfi_param_traversal", Category::ACTIVE, detail.row.host, detail.row.url,
            "Parameter path traversal (reads any path)", Store::Severity::High,
            "param `#{name}`: the same file came back through #{PROC_ROOT}, and /dev/null came back empty"[0, 120], detail.row.id, leg: leg)
        end

        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          detections_all(plan, [result], detail)
        end

        # The index of the first fold whose 2xx response matches the captured baseline's shape, or nil
        # if none did.
        private def matching_fold(results : Array(Repeater::Result), base : Int64, needles : Array(Bytes)) : Int32?
          (0...PASSWD_START).find do |i|
            r = results[i]?
            next false unless r && served?(r)
            shape(decoded_body(r.head, r.body), needles) == base
          end
        end

        # The first `PASSWD_LEGS` entry answered with a passwd file, or nil. Not on an endpoint
        # whose captured page already shows that line (a tutorial, a log viewer).
        private def passwd_leg(legs : Array(Repeater::Result), base_body : Bytes) : Int32?
          hit = legs.index do |r|
            next false unless r.ok?
            body = decoded_body(r.head, r.body)
            !body.nil? && passwd?(body)
          end
          hit unless hit.nil? || passwd?(base_body)
        end

        private def passwd?(body : Bytes) : Bool
          PASSWD_LINE.matches?(String.new(body).scrub)
        end

        # `legs` = [control, control2, captured value, captured value uncached, …]. Both controls got one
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
        # content is compared, and `decoded_body` already capped it at ANSWER_CAP. A token that the
        # page draws anew for every request is no content. Digit runs shorter than a timestamp
        # stay in the key: `Fuzz::Shape` folds every number, and two reports of one layout differ
        # in nothing else.
        private def shape(body : Bytes?, needles : Array(Bytes)) : Int64?
          return nil unless body
          SHAPES.fetch({needles, body}) do
            shown = Differential.without_tokens(Utf8.text(body)).to_slice
            base = Fuzz::Shape.compute(200, nil, nil, false, false, Bytes.empty, shown, needles, Int32::MAX)
            mix_short_digits(base, shown, needles)
          end
        end

        # Unix seconds are 10 digits and milliseconds are 13. A shorter run is a figure the
        # document is about, so two bodies that disagree on one are different files.
        SHORT_DIGITS = 10

        private def mix_short_digits(base : Int64, body : Bytes, needles : Array(Bytes)) : Int64
          text = mask_needles(String.new(body), needles)
          h = base.to_u64! ^ 0x9e3779b97f4a7c15_u64
          i = 0
          bytes = text.to_slice
          while i < bytes.size
            unless bytes[i].unsafe_chr.ascii_number?
              i += 1
              next
            end
            start = i
            while i < bytes.size && bytes[i].unsafe_chr.ascii_number?
              i += 1
            end
            # A timestamp stays folded. A digit run inside an id (`a1b2c3d4`, a UUID) stays
            # folded too: `Fuzz::Shape` already treats that token as one value, and mixing
            # its digits would split two renders of the same page.
            next if i - start >= SHORT_DIGITS || letter_beside?(bytes, start, i)
            h = h &* 0x100000001b3_u64
            (start...i).each { |k| h = (h ^ bytes[k]) &* 0x100000001b3_u64 }
            h = (h ^ 0xff) &* 0x100000001b3_u64
          end
          h.to_i64!
        end

        private def letter_beside?(bytes : Bytes, start : Int32, stop : Int32) : Bool
          (start > 0 && bytes[start - 1].unsafe_chr.ascii_letter?) ||
            (stop < bytes.size && bytes[stop].unsafe_chr.ascii_letter?)
        end

        private def mask_needles(text : String, needles : Array(Bytes)) : String
          needles.sort_by { |needle| -needle.size }.each do |needle|
            next if needle.size < Fuzz::Shape::MIN_NEEDLE
            piece = String.new(needle)
            text = text.gsub(piece, "") if text.includes?(piece)
          end
          text
        end

        # `needless?` and the verdict read every answer again.
        private SHAPES = Recent({Array(Bytes), Bytes}, Int64).new(16)

        # The captured value and every value this rule sent, raw, decoded, encoded as a link has it, and as
        # PHP writes a slash in JSON. One list for every body, so all four are masked alike. A folded value starts before the captured value it
        # contains, so the left-to-right scan masks it as one span.
        private def needles(param : Param) : Array(Bytes)
          text = param.canary
          list = [text]
          values(text, param.location.in?(VERBATIM)).each { |value| list << value }
          plain = list.map { |value| decode(value) }
          # The controls' own directory alone, for an error that spells the path its own way.
          list.concat(plain).concat(plain.map { |value| URI.encode_www_form(value) })
            .concat(plain.map(&.gsub("/", "\\/"))).concat(MISSES.map(&.rchop('/')))
          list.uniq.select { |v| v.bytesize >= Fuzz::Shape::MIN_NEEDLE }.map(&.to_slice)
        end

        # `Param#location` of a `verbatim?` slot.
        VERBATIM = {Miner::Location::Json.label, Miner::Location::Multipart.label}

        private def decode(s : String) : String
          URI.decode_www_form(s)
        rescue
          s
        end

        # Shared gate for plan + dedup_key. Returns {surface, the path-like slot (name scrubbed for
        # PCRE/evidence safety)} for an eligible flow, else nil. One slot is probed (`file_rank`). The scrub stays here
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
          fitting = probe_slots(s.slots, detail, opts).select { |slot| fits?(slot, s.path, opts) }
          found = fitting.min_by? do |slot|
            name, value = slot.key.scrub, slot.value.scrub
            path_like?(name, value) ? file_rank(name, value) : 4 # `lang=en` after `file=report`
          end
          return nil unless found
          {s, found.copy_with(name: found.name.scrub)}
        end

        private def fits?(slot : InsertionPoints::Slot, path : String, opts : Options) : Bool
          return false if slot.raw_value.empty? || slot.value.bytesize > PATH_MAX
          name, value = slot.key.scrub, slot.value.scrub
          return false if value.includes?("..") # already-traversing / degenerate
          return false if !opts.aggressive && ABSOLUTE_URL.matches?(value)
          path_like?(name, value) || included?(path, name, value)
        end

        # The longest path that a system opens. A longer value is a text with slashes.
        PATH_MAX = 4096

        # A value that looks like a path under a name that says file, then one that ends like a file, then
        # one with a slash. A bare word goes last, whatever its name (`download=true`, `dir=asc`).
        private def file_rank(name : String, value : String) : Int32
          return 3 if ABSOLUTE_URL.matches?(value)
          file = FILE_EXT.matches?(value)
          return 3 unless file || value.includes?('/')
          return 0 if KNOWN_FILE_PARAMS.includes?(name.downcase)
          file ? 1 : 2
        end

        # Read from another host or not at all: `x/../https://…` names nothing. Nor does `//cdn.acme.test/`.
        ABSOLUTE_URL = Utf8.tolerant(/\A(?:(?!file:)[a-z][a-z0-9+.\-]*:\/\/|\/\/[a-z0-9\-]+(?:\.[a-z0-9\-]+)+[:\/])/i)

        # By the subtype: `text/intro` is a page in a directory.
        private MEDIA_TYPE = "image\\/(?:png|jpe?g|gif|webp|avif|bmp|svg\\+xml|\\*)|text\\/(?:plain|html|css|csv|xml|javascript|markdown|\\*)|" \
                             "audio\\/(?:mpeg|ogg|wav|mp4|webm|aac|\\*)|video\\/(?:mp4|webm|ogg|mpeg|quicktime|\\*)|font\\/(?:woff2?|ttf|otf)|" \
                             "multipart\\/(?:form-data|mixed)|application\\/(?:(?:[\\w.-]+\\+)?(?:json|xml|zip)|pdf|javascript|octet-stream|vnd\\.[\\w.+-]+|x-[\\w.+-]+)"

        # Values with a slash that name no file: a media type, a date, padded base64 and a time zone.
        NO_PATH = Utf8.tolerant(/\A(?:(?:#{MEDIA_TYPE})|\d{1,2}\/\d{1,2}\/\d{2,4}|\d{4}\/\d{1,2}\/\d{1,2}|(?=[^\/]*\/)[A-Za-z0-9+\/]{14,}={1,2}|(?:Asia|Europe|America|Africa|Australia|Pacific|Atlantic|Indian|Antarctica|Etc)\/\w+(?:\/\w+)?)\z/)

        # `index.php?page=about` and `/?view=home`: a word that a PHP site puts between a directory and
        # `.php`. PHP takes `..` out of a path before it opens it, so the fold through a made-up
        # directory works there. The names are ordinary ones, so the path has to look like it too.
        PAGE_PARAMS = Set{"page", "view", "p", "inc", "content", "section", "module", "load", "pg"}
        PART_PARAMS = Set{"lang", "language", "locale", "theme", "skin", "layout"}
        WORD        = /\A[a-z][\w-]{1,40}\z/i

        private def included?(path : String, name : String, value : String) : Bool
          return false unless WORD.matches?(value)
          php = path.ends_with?(".php")
          PAGE_PARAMS.includes?(name.downcase) ? php || path == "/" : php && PART_PARAMS.includes?(name.downcase)
        end

        # Path-like: the value carries a `/` or a file-extension tell, or the name is a conventional
        # file/path parameter AND the value is not a bare identifier.
        private def path_like?(name : String, value : String) : Bool
          return value.starts_with?('/') if SEARCH_PARAMS.includes?(name.downcase)
          return true if value.includes?('/') && !NO_PATH.matches?(value)
          return true if FILE_EXT.matches?(value)
          KNOWN_FILE_PARAMS.includes?(name.downcase) && !NUMERIC_VALUE.matches?(value)
        end
      end
    end
  end
end
