require "uri"
require "json"
require "./types"
require "../../ascii_bytes"
require "./insertion_points"
require "../../miner/types"
require "../../fuzz/engine"
require "../../media_type"
require "../../proxy/codec/http1"
require "../../proxy/codec/content_decode"

module Gori
  module Probe
    module Active
      # Reflected parameters. For one in-scope flow it replaces each existing parameter value
      # (query / form / JSON) with a distinct canary, sends ONE request, and reports the
      # parameters whose canary echoes back — grading each by whether the echo was ENCODED.
      # Gated to safe methods so an automatic probe never mutates server state.
      #
      # Insertion points come from the shared `InsertionPoints` model (query + form + JSON); the
      # rule keeps its own method gate + param cap + canary-grading. A GET/HEAD rarely carries a
      # body, so the form/JSON surfaces materialize almost only under `allow_unsafe` (which admits
      # body-bearing methods) — the method gate, not a special case, does that.
      #
      # The canary carries a MARKER of the four characters that decide whether a reflection is
      # exploitable: `"`, `'`, `<`, `>`. An alphanumeric canary on its own cannot answer that
      # question — it survives HTML-escaping unchanged, so "the value came back" was reported
      # identically for a raw injection point and for output a template escaped correctly. Since
      # correct escaping is the norm, that made the common case the finding: nearly every
      # reflecting endpoint scored Medium.
      #
      # Reading which marker characters came back VERBATIM, immediately after the canary, splits
      # them apart:
      #   * `<` survived        — tag injection is possible; the classic XSS candidate.
      #   * only `"` / `'`      — an attribute-context break, exploitable only in some sinks.
      #   * none survived       — the value was escaped, stripped, or encoded. Still worth knowing
      #                           as a reflection point, so it is reported at Info rather than
      #                           dropped, but it is not an XSS finding.
      # A partial survival is read in order, so `"'&lt;&gt;` reports `"'`. An escaped character
      # is stepped over and never counted, so `\"'<>` reports `'<>`; any other byte ends the run.
      class ReflectedParam < Rule
        # Appended to every canary. Sent URL-encoded (query/form) or JSON-escaped (body), so the
        # server decodes real characters; what comes back tells us what its output layer did with
        # them. Order matters: `survived` reads this prefix-wise.
        MARKER = "\"'<>"

        # The full value sent for a canary. Public so specs (and a manual re-send) can reproduce
        # the exact bytes the probe put in the parameter.
        def self.probe_value(canary : String) : String
          canary + MARKER
        end

        def info : RuleInfo
          RuleInfo.new("reflected_param", "Reflected parameter",
            "Sends a canary in query, form and JSON parameters and flags unencoded reflection (potential XSS).",
            Category::ACTIVE)
        end

        # One, another for JSON values below the root, one more for a parameter that holds such a
        # document, and others with fewer values when the server refused the first (`marked`).
        def requests_per_flow : Range(Int32, Int32)
          1..MAX_GROUPS + 1
        end

        # The dedup key WITHOUT generating canaries or rebuilding the request — derived from the
        # same `InsertionPoints.enumerate` gate `plan` uses (same skip rules, same cap), so it is
        # byte-identical to `plan(detail).dedup_key` and nil in exactly the same cases.
        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          s = InsertionPoints.enumerate(detail, opts, InsertionPoints::DEFAULT_LOCATIONS) || return nil
          return nil unless method_allowed?(s.method, opts)
          groups = batch_groups(s, detail, opts, documents: true) || return nil
          InsertionPoints.dedup_key("reflected_param", detail, s.method, s.path, groups.flatten)
        end

        # Build a probe from a captured flow, or nil if there is nothing reflectable.
        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          s = InsertionPoints.enumerate(detail, opts, InsertionPoints::DEFAULT_LOCATIONS) || return nil
          return nil unless method_allowed?(s.method, opts)
          groups = batch_groups(s, detail, opts, documents: true) || return nil

          batch = marked(groups, payload: 24, respelled: true)
          requests = batch.groups.map_with_index do |slots, i|
            InsertionPoints.build(detail, slots.map do |(slot, canary)|
              {slot, in_place(slot, ReflectedParam.probe_value(canary), again: i >= batch.spares)}
            end)
          end
          key = InsertionPoints.dedup_key("reflected_param", detail, s.method, s.path, groups.flatten)
          Plan.new(requests[0], batch.params, key, requests[1..], standby: batch.standby)
        end

        def detections_all(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          strongest(plan, results, detail)
        end

        # Interpret the probe's response: at most ONE Detection, graded by the strongest echo seen
        # (one grouped row per host).
        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          # JSON escapes the quote and nothing else of the marker, so an API that answers in JSON and
          # did so has escaped the value for where it stands.
          type = response_content_type(result)
          json = type.try { |media| Gori::MediaType.json?(media) }
          hits = reflections(result, plan.params).map { |(p, s, page)| json && !s.includes?('"') ? {p, "", ""} : {p, s, page} }
          return [] of Detection if hits.empty?
          # A raw `<` is a tag only in a page the browser shows: not in a header, nor in the "click
          # here" body behind a redirect.
          shown = Gori::MediaType.html_document?(type) && !(300..399).includes?(probe_status(result))
          in_page = shown ? hits.select { |(_, _, page)| tier_of(page) == 2 } : [] of {Param, String, String}
          # Grade on the strongest echo: a raw `<` anywhere outranks a bare quote, which outranks
          # an escaped echo. Only the params at that tier are named, so the evidence describes the
          # finding rather than mixing an injection point in with correctly-escaped output.
          tier, sev, title = grade(hits, html: !in_page.empty?)
          if tier == 1 && shown && !(open = breakouts(decoded_text(result), hits)).empty?
            hits, sev, title = open, Store::Severity::Medium, "Reflected parameter (a quote ends the attribute or script string it stands in)"
          end
          names = (in_page.empty? ? hits.select { |(_, s, _)| tier_of(s) == tier } : in_page)
            .map { |(p, s, _)| "#{p.name} (#{p.location}#{s.empty? ? "" : ", #{s} survived"})" }
          names.uniq!
          [Detection.new("reflected_param", Category::ACTIVE, detail.row.host, detail.row.url,
            title, sev, names.join(", ")[0, 120], detail.row.id)]
        end

        # 2 = a raw `<` (tag injection), 1 = a quote only (attribute context), 0 = escaped/stripped.
        private def tier_of(survived : String) : Int32
          return 2 if survived.includes?('<')
          survived.empty? ? 0 : 1
        end

        # The hits whose value stands between the very quotes that came back raw.
        private def breakouts(body : String, hits : Array({Param, String, String})) : Array({Param, String, String})
          bytes = body.to_slice
          hits.select do |(param, _, page)|
            next false if page.empty?
            from = seen = 0
            found = false
            while !found && (seen += 1) <= MAX_ECHOES && (at = AsciiBytes.index(bytes, param.canary.to_slice, from))
              from = at + param.canary.bytesize
              quote = enclosing_quote(bytes, at)
              found = !quote.nil? && marker_read(bytes, from).includes?(quote)
            end
            found
          end
        end

        MAX_ECHOES =  16
        BEFORE     = 400

        # `<input value='`, and `var q = "` or `f('` on the line of a script.
        ATTRIBUTE_OPEN = Utf8.tolerant(/<[a-z][^<>]*=\s*(["'])[^"'<>]*\z/i)
        STRING_OPEN    = Utf8.tolerant(/<script\b(?:(?!<\/script).)*[=(,:\[+?]\s*(["'])[^"'\\\n]*\z/im)

        # A script tag of a data block (`application/ld+json`, a template), which no browser runs.
        DATA_BLOCK = Utf8.tolerant(/<script\b[^>]*\btype\s*=\s*["']?(?!["']|module\b|(?:text|application)\/(?:x-)?(?:java|ecma)script)[^>]*>(?:(?!<\/script).)*\z/im)

        # An HTML comment that is still open, and a line of a script that is one.
        COMMENT_OPEN = Utf8.tolerant(/<!--(?:(?!-->).)*\z/m)
        COMMENT_LINE = Utf8.tolerant(/^[ \t]*(?:\/\/|\/?\*)[^\n]*\z/m)

        # `STRING_OPEN` for a script that opened further back than `BEFORE`.
        STRING_LINE  = Utf8.tolerant(/[=(,:\[+?]\s*(["'])[^"'\\\n]*\z/)
        SCRIPT_REACH = 64 * 1024

        # Whether `from` stands in a script, which did not close in the `BEFORE` bytes behind it either.
        private def in_script?(bytes : Bytes, from : Int32) : Bool
          return false if AsciiBytes.index_ci(bytes[from, BEFORE], "</script".to_slice)
          (from - 1).downto({from - SCRIPT_REACH, 0}.max) do |i|
            next unless bytes[i] == '<'.ord
            rest = bytes[i, {1024, bytes.size - i}.min]
            return false if AsciiBytes.starts_with_ci?(rest, "</script".to_slice)
            next unless AsciiBytes.starts_with_ci?(rest, "<script".to_slice)
            tag = rest.index('>'.ord.to_u8) || return false
            return !DATA_BLOCK.matches?(Utf8.text(rest[0..tag]))
          end
          false
        end

        private def enclosing_quote(bytes : Bytes, at : Int32) : Char?
          start = {at - BEFORE, 0}.max
          before = Utf8.text(bytes[start, at - start])
          found = ATTRIBUTE_OPEN.match(before)
          found ||= STRING_OPEN.match(before) unless DATA_BLOCK.matches?(before) || COMMENT_LINE.matches?(before)
          if found.nil? && start > 0 && (line = STRING_LINE.match(before)) && !COMMENT_LINE.matches?(before)
            found = line if in_script?(bytes, start)
          end
          found[1][0] if found && !COMMENT_OPEN.matches?(before)
        end

        # {tier, severity, title} for the strongest echo present. Only a raw `<` in an HTML
        # response keeps the historic Medium; an escaped echo is Info — a reflection point worth
        # knowing, not a vulnerability.
        private def grade(hits : Array({Param, String, String}), html : Bool) : {Int32, Store::Severity, String}
          tier = hits.max_of { |(_, s, _)| tier_of(s) }
          case tier
          when 2
            if html
              {2, Store::Severity::Medium, "Reflected parameter (unencoded, tag injection possible)"}
            else
              {2, Store::Severity::Low, "Reflected parameter (unencoded, non-HTML context)"}
            end
          when 1
            {1, Store::Severity::Low, "Reflected parameter (quote survived, attribute context)"}
          else
            {0, Store::Severity::Info, "Reflected parameter (escaped or filtered)"}
          end
        end

        # {param, surviving marker characters, those of the body alone} for every param whose canary
        # echoed back. Scans BOTH
        # the response head (reflected Location/Set-Cookie/custom headers) and the decoded body —
        # header reflections (e.g. open-redirect Location) are invisible to a body-only scan.
        private def reflections(result : Repeater::Result, params : Array(Param)) : Array({Param, String, String})
          found = [] of {Param, String, String}
          # NOTE: not `out` — that is a Crystal keyword (C-binding output parameters), and
          # `return out unless …` parses as the keyword, not the local.
          return found unless result.ok?
          head = String.new(result.head).scrub
          # Canary search only reads the first ANSWER_CAP bytes; `decoded_text` caps the inflate to match.
          body = decoded_text(result)
          recased = nil.as(Hash(String, String)?)
          params.each do |p|
            # Search head and body separately: concatenating them allocated a full copy of both
            # (up to ANSWER_CAP + head) on every probe just to run one substring scan per param.
            # Take the BEST of the two — a value echoed into several contexts (escaped in the
            # page text, raw inside a script block or a header) is only as safe as its weakest
            # sink, so grading on whichever context preserved the most characters is the correct
            # reading, not merely the first one found.
            page = survived(body, p.canary) ||
                   (recased ||= recased(body))[p.canary]?.try { |canary| survived(body, canary) }
            best = [survived(head, p.canary), page].compact.max_by? { |s| rank(s) }
            found << {p, best, page || ""} if best
          end
          found
        end

        # A canary (`Miner::Canary`) in capitals, in whole (`strtoupper`) or only the first (a title).
        ANY_CASE = Utf8.tolerant(/gq[0-9a-f]{8}/i)

        # The canaries that `body` spells otherwise, by how they were sent.
        private def recased(body : String) : Hash(String, String)
          body.scan(ANY_CASE).map(&.[0]).uniq!.reject! { |found| found == found.downcase }.to_h { |found| {found.downcase, found} }
        end

        # The MARKER characters that came back VERBATIM right after `canary` in `hay`, read
        # prefix-wise; "" when the canary echoed but every marker character was escaped, stripped,
        # or re-encoded. nil when the canary does not appear at all.
        #
        # Every occurrence is examined, not just the first: the same value routinely lands in more
        # than one place in one response, and the first hit is as likely to be the escaped one as
        # the raw one. Returns the longest surviving prefix across them. Occurrences of a 10-char
        # random canary are few, but a hostile origin can echo it thousands of times, so offsets
        # are BYTES: a char-offset `index` walks from the start of a non-ASCII body on every hit.
        # MARKER is ASCII, so its n-th byte is its n-th char.
        #
        # A marker character the output layer ESCAPED is stepped over rather than ending the read:
        # `json_encode` into a `<script>` block returns `canary\"'<>`, and PHP's `addslashes`
        # returns `canary\"\'<>`. Both escaped the quotes and left `<` raw, which is a live
        # `</script>` or tag breakout, yet the plain prefix read stopped at the backslash and
        # graded it Info. Only a recognised escape of the EXPECTED character is skipped, never an
        # arbitrary byte, so the page's own markup after the reflection cannot be read as ours.
        private def survived(hay : String, canary : String) : String?
          from = 0
          best = nil.as(String?)
          bytes = hay.to_slice
          while i = AsciiBytes.index(bytes, canary.to_slice, from)
            tail = i + canary.bytesize
            raw = marker_read(bytes, tail)
            best = raw if best.nil? || rank(raw) > rank(best)
            break if raw.size == MARKER.size # nothing can beat a full survival
            from = tail
          end
          best
        end

        # How dangerous a survival string is: its tier first, then how much of the marker came
        # back. With escapes stepped over a survival is a subsequence, not a prefix, so its length
        # alone no longer orders sinks (`"'>` is longer than `<>` and far safer).
        private def rank(survived : String) : {Int32, Int32}
          {tier_of(survived), survived.size}
        end

        # Encoded spellings of each MARKER character, matched case-insensitively (ASCII only).
        ESCAPES = {
          '"'  => {"\\\"", "&quot;", "&#34;", "&#x22;", "%22", "\\u0022", "\\x22"},
          '\'' => {"\\'", "&#39;", "&#x27;", "&apos;", "%27", "\\u0027", "\\x27"},
          '<'  => {"&lt;", "&#60;", "&#x3c;", "%3c", "\\u003c", "\\x3c"},
          '>'  => {"&gt;", "&#62;", "&#x3e;", "%3e", "\\u003e", "\\x3e"},
        }

        # The MARKER characters reflected after `at`. Only trusted when EVERY marker position is
        # accounted for — each one raw or a recognised escape — in which case the raw ones are the
        # survival (an escaped position is a filtered character, dropped). When the walk breaks
        # before all four, a trailing raw byte it did read may be the page's own markup rather than
        # ours (`CANARY&quot;&#39;</p>` would otherwise read the `<` of `</p>` as a reflected tag),
        # so only the leading RAW prefix is kept — the strict reading `survived` used before #review.
        private def marker_read(bytes : Bytes, at : Int32) : String
          io = String::Builder.new
          pos = at
          consumed = 0
          MARKER.each_char do |c|
            if bytes[pos]? == c.ord
              io << c
              pos += 1
            elsif esc = ESCAPES[c].find { |e| AsciiBytes.starts_with_ci?(bytes[pos, {e.bytesize, bytes.size - pos}.min], e.to_slice) }
              pos += esc.bytesize
            else
              break
            end
            consumed += 1
          end
          return io.to_s if consumed == MARKER.size
          tag_after?(bytes, at) ? "<>" : raw_prefix(bytes, at)
        end

        # A filter that drops or doubles the quotes leaves the `<>` behind them, which no page writes itself.
        private def tag_after?(bytes : Bytes, at : Int32) : Bool
          TAG_AFTER.matches?(Utf8.text(bytes[at, {TAG_REACH, bytes.size - at}.min]))
        end

        TAG_AFTER = Utf8.tolerant(/\A(?:["'\\]|&quot;|&#0?3[49];){0,6}<>/)
        TAG_REACH = 40

        # The leading run of MARKER characters following `at` verbatim, with no escape stepping.
        private def raw_prefix(bytes : Bytes, at : Int32) : String
          String.build do |io|
            MARKER.each_char_with_index do |c, i|
              break unless bytes[at + i]? == c.ord
              io << c
            end
          end
        end
      end
    end
  end
end
