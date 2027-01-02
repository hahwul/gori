require "uri"
require "json"
require "./types"
require "../../ascii_bytes"
require "./insertion_points"
require "./markup_context"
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
        # them. Order matters: `marker_read` reads this prefix-wise.
        MARKER = "\"'<>"

        # Behind the marker when a script printed the `<`: no end tag ends one whose encoder writes `<\/`
        # (`json_encode`).
        END_TAG = "</x"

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
        # document, others with fewer values when the server refused the first (`marked`), and the `END_TAG`.
        def requests_per_flow : Range(Int32, Int32)
          1..MAX_GROUPS + 2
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

          batch = marked(groups, payload: 25, respelled: true)
          requests = batch.groups.map_with_index do |slots, i|
            InsertionPoints.build(detail, slots.map do |(slot, canary)|
              {slot, in_place(slot, ReflectedParam.probe_value(canary), again: i >= batch.spares)}
            end)
          end
          key = InsertionPoints.dedup_key("reflected_param", detail, s.method, s.path, groups.flatten)
          # The last one is made up once an answer asks for it (`followup`).
          Plan.new(requests[0], batch.params, key, requests[1..] << requests[0], standby: batch.standby,
            changes: batch.groups.first(batch.spares).flatten)
        end

        # How many of the follow-ups are for the `END_TAG`, the last ones.
        protected def end_tags(plan : Plan) : Int32
          1
        end

        # How many answers there are to the other requests.
        private def asked(plan : Plan) : Int32
          plan.followups.size + 1 - end_tags(plan)
        end

        def needless?(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Bool
          index = results.size - asked(plan)
          index >= 0 && in_script(plan, results)[index]?.nil?
        end

        # The request whose answer has the `<` in a script once more: with other values beside it, the page may be
        # another one.
        def followup(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail, index : Int32) : Bytes?
          nth = index - plan.followups.size + end_tags(plan)
          return super if nth < 0
          at, canaries = in_script(plan, results)[nth]? || return nil
          requests = [plan.request] + plan.followups
          changes = plan.changes.select { |(_, canary)| AsciiBytes.index(requests[at], canary.to_slice) }
          # The first requests change each parameter once (`marked`).
          again = requests.first(at).any? { |request| changes.any? { |(_, canary)| AsciiBytes.index(request, canary.to_slice) } }
          InsertionPoints.build(detail, changes.map do |(slot, canary)|
            {slot, in_place(slot, "#{ReflectedParam.probe_value(canary)}#{END_TAG if canaries.includes?(canary)}", again: again)}
          end)
        end

        # The answers that have a raw `<` in a script alone, by index, with the canaries of the parameters it is of.
        protected def in_script(plan : Plan, results : Array(Repeater::Result)) : Array({Int32, Set(String)})
          results.first(asked(plan)).each_with_index.compact_map do |(result, i)|
            canaries = tags(result, plan.params).select(&.script).map(&.param.canary).to_set
            {i, canaries} unless canaries.empty?
          end.to_a
        end

        def detections_all(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          sent = in_script(plan, results)
          closed = Set(String).new
          results.skip(asked(plan)).each_with_index { |result, i| sent[i]?.try { |(_, canaries)| closed.concat(closed(plan, result, canaries)) } }
          strongest(results.first(asked(plan))) { |result| graded(plan, result, detail, closed) }
        end

        # Which of `canaries` a script of the page has with a raw `<` again, and everywhere with an escaped slash
        # behind it. Any other page or place says nothing, and nor does a slash that is gone: a server that
        # shortens a path takes the last one only.
        private def closed(plan : Plan, result : Repeater::Result, canaries : Set(String)) : Set(String)
          return Set(String).new unless result.ok? && shown?(result)
          text = decoded_text(result)
          bytes, found = text.to_slice, [] of {Int32, String}
          each_canary(bytes, plan.params) do |at, i|
            canary = plan.params[i].canary
            found << {at, canary} if found.size < MAX_ECHOES && canaries.includes?(canary) && marker_read(bytes, at).includes?('<')
          end
          raw, escaped = Set(String).new, Set(String).new
          MarkupContext.places(text, found.map { |(at, _)| at - Miner::Canary::LEN }).each_with_index do |place, k|
            at, canary = found[k]
            next unless script?(place)
            (ESCAPED_END.matches?(Utf8.text(bytes[at, {TAG_REACH, bytes.size - at}.min])) ? escaped : raw) << canary
          end
          escaped - raw
        end

        private def script?(place : MarkupContext::Place) : Bool
          !place.handler && (place.kind.quoted? || place.kind.address? || place.kind.code? || place.kind.raw_text?)
        end

        # `<\/x` behind the marker, in any spelling.
        ESCAPED_END = Utf8.tolerant(/\A(?:\\{0,4}["'<>]|&#?\w{2,6};|\\{1,4}(?:u00|x)\w\w|%\w\w){0,8}?<(?:\\{1,4}(?:\/|u002f|x2f)|%2f|&(?:#47|#x2f|sol);)x/i)

        # How one parameter came back: what of the marker, and what of it in the page alone ("" where the
        # page has none of it live), with whether a quote of it ends the attribute or string it stands in, and
        # whether the page has a `<` of it in scripts alone.
        record Hit, param : Param, survived : String, page : String, opens : Bool, script : Bool

        # What came back of a marker, as in `Hit`.
        record Echo, raw : String, opens : Bool = false, script : Bool = false

        # Interpret the probe's response: at most ONE Detection, graded by the strongest echo seen
        # (one grouped row per host).
        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          graded(plan, result, detail, Set(String).new)
        end

        # A raw `<` is a tag only in a page the browser shows: not in a header, nor in the "click here" body
        # behind a redirect.
        private def shown?(result : Repeater::Result) : Bool
          Gori::MediaType.html_document?(response_content_type(result)) && !(300..399).includes?(probe_status(result))
        end

        # The parameters that put a raw `<` into the page.
        private def tags(result : Repeater::Result, params : Array(Param)) : Array(Hit)
          shown?(result) ? reflections(result, params, Set(String).new).select { |hit| tier_of(hit.page) == 2 } : [] of Hit
        end

        # `detections` once it is known what is `closed`.
        protected def graded(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail, closed : Set(String)) : Array(Detection)
          type, shown = response_content_type(result), shown?(result)
          hits = reflections(result, plan.params, closed)
          return [] of Detection if hits.empty?
          # JSON escapes the quote and nothing else of the marker, so an API that answers in JSON and
          # did so has escaped the value for where it stands.
          if type.try { |media| Gori::MediaType.json?(media) }
            hits = hits.map { |hit| hit.survived.includes?('"') ? hit : hit.copy_with(survived: "") }
          end
          # Grade on the strongest echo: a raw `<` anywhere outranks a bare quote, which outranks
          # an escaped echo. Only the params at that tier are named, so the evidence describes the
          # finding rather than mixing an injection point in with correctly-escaped output.
          if !(tags = shown ? hits.select { |hit| tier_of(hit.page) == 2 } : [] of Hit).empty?
            sev, title = Store::Severity::Medium, "Reflected parameter (unencoded, tag injection possible)"
            names = tags.map { |hit| named(hit, hit.page) }
          elsif !(open = shown ? hits.select(&.opens) : [] of Hit).empty?
            sev, title = Store::Severity::Medium, "Reflected parameter (a quote ends the attribute or script string it stands in)"
            names = open.map { |hit| named(hit, hit.page) }
          else
            tier = hits.max_of { |hit| tier_of(hit.survived) }
            sev, title = grade(tier)
            names = hits.select { |hit| tier_of(hit.survived) == tier }.map { |hit| named(hit, hit.survived) }
          end
          names.uniq!
          [Detection.new("reflected_param", Category::ACTIVE, detail.row.host, detail.row.url,
            title, sev, names.join(", ")[0, 120], detail.row.id)]
        end

        private def named(hit : Hit, survived : String) : String
          "#{hit.param.name} (#{hit.param.location}#{survived.empty? ? "" : ", #{survived} survived"})"
        end

        # 2 = a raw `<` (tag injection), 1 = a quote only (attribute context), 0 = escaped/stripped.
        private def tier_of(survived : String) : Int32
          return 2 if survived.includes?('<')
          survived.empty? ? 0 : 1
        end

        # Copies of one canary whose place is read.
        MAX_ECHOES = 64
        # How much in front of a copy `PAGE_ATTR` reads.
        BEFORE = 400

        # An attribute whose value is a page of its own.
        PAGE_ATTR = Utf8.tolerant(/\bsrcdoc\s*=\s*["'][^"']*\z/i)

        # What of the marker at `at`, behind a canary, can do something in `place`, and whether a quote of it
        # ends what the value stands in. `closed`: no end tag comes back in a script.
        private def live(bytes : Bytes, at : Int32, place : MarkupContext::Place, closed : Bool) : Echo
          raw = marker_read(bytes, at)
          if place.handler || place.kind.attribute? || place.kind.link?
            raw, opens = in_attribute(bytes, at, raw, place)
            return Echo.new(raw, opens)
          end
          opens = (place.kind.quoted? || place.kind.address?) && !!place.quote.try { |quote| raw.includes?(quote) }
          script = script?(place)
          # Outside of a string, the value is code without any tag.
          raw = raw.delete("<>") if script && closed && !place.kind.code?
          Echo.new(raw, opens, script && raw.includes?('<'))
        end

        # Only its own quote leads out of an attribute, and there HTML knows no backslash (`\"\'<>`). In one that
        # is a script, the quote of the string does as much.
        private def in_attribute(bytes : Bytes, at : Int32, raw : String, place : MarkupContext::Place) : {String, Bool}
          around = place.handler ? place.around : place.quote
          markup = marker_read(bytes, at, markup: true)
          return {markup, false} if around.nil?
          return {markup, true} if markup.includes?(around)
          return {raw.delete("<>"), true} if place.handler && place.quote.try { |quote| raw.includes?(quote) }
          start = {at - Miner::Canary::LEN - BEFORE, 0}.max
          page = PAGE_ATTR.matches?(Utf8.text(bytes[start...(at - Miner::Canary::LEN)]))
          {page ? markup : "", false}
        end

        # {severity, title} of an echo that no browser runs as it is. An escaped one is Info: a reflection point
        # worth knowing, not a vulnerability.
        private def grade(tier : Int32) : {Store::Severity, String}
          case tier
          when 2 then {Store::Severity::Low, "Reflected parameter (unencoded, non-HTML context)"}
          when 1 then {Store::Severity::Low, "Reflected parameter (quote survived, attribute context)"}
          else        {Store::Severity::Info, "Reflected parameter (escaped or filtered)"}
          end
        end

        # Every param whose canary echoed back. Reads BOTH the response head (reflected Location/
        # Set-Cookie/custom headers) and the decoded body — header reflections (e.g. open-redirect
        # Location) are invisible to a body-only scan — and takes the BEST of the two: a value echoed into
        # several contexts is only as safe as its weakest sink.
        private def reflections(result : Repeater::Result, params : Array(Param), closed : Set(String)) : Array(Hit)
          return [] of Hit unless result.ok?
          html = Gori::MediaType.html_document?(response_content_type(result))
          head = echoes(Utf8.text(result.head), params, closed, html: false)
          # Canary search only reads the first ANSWER_CAP bytes; `decoded_text` caps the inflate to match.
          page = echoes(decoded_text(result), params, closed, html: html)
          params.each_with_index.compact_map do |(param, i)|
            survived = [head[i], page[i]].compact.max_by? { |echo| rank(echo) } || next
            shown = page[i] || Echo.new("")
            Hit.new(param, survived.raw, shown.raw, shown.opens, shown.script)
          end.to_a
        end

        # What came back of the marker behind the canary of each parameter, and whether a quote of it ends what
        # the value stands in; nil for a canary that `text` does not have.
        #
        # Every occurrence is examined, not just the first: the same value routinely lands in more
        # than one place in one response, and the first hit is as likely to be the escaped one as
        # the raw one. In a page, one that lost a part of the marker is worth what it can do where it
        # stands (`live`). A hostile origin can echo a canary thousands of times, so offsets are BYTES and
        # no more than MAX_ECHOES places are read.
        private def echoes(text : String, params : Array(Param), closed : Set(String), html : Bool) : Array(Echo?)
          bytes = text.to_slice
          best = Array(Echo?).new(params.size, nil)
          unsure = [] of {Int32, Int32}
          seen = Array(Int32).new(params.size, 0)
          each_canary(bytes, params) do |at, i|
            raw = marker_read(bytes, at)
            if html && raw.size < MARKER.size && (!raw.empty? || !marker_read(bytes, at, markup: true).empty?)
              # One too many counts as it came back.
              if (seen[i] += 1) <= MAX_ECHOES
                unsure << {at, i}
                raw = ""
              end
            end
            best[i] = worse(best[i], Echo.new(raw))
          end
          unsure.reject! { |(_, i)| best[i].try(&.raw.size) == MARKER.size } # nothing can beat a full survival
          return best if unsure.empty?
          places = MarkupContext.places(text, unsure.map { |(at, _)| at - Miner::Canary::LEN })
          unsure.each_with_index do |(at, i), k|
            best[i] = worse(best[i], live(bytes, at, places[k], closed.includes?(params[i].canary)))
          end
          best
        end

        # The more dangerous echo of the two.
        private def worse(known : Echo?, echo : Echo) : Echo
          known.nil? || rank(echo) > rank(known) ? echo : known
        end

        # The end of every canary of `params` in `bytes`, in ascending order, and whose it is. One that the
        # server spelled in capitals, in whole (`strtoupper`) or only the first (a title), counts as well.
        private def each_canary(bytes : Bytes, params : Array(Param), & : Int32, Int32 ->) : Nil
          at = [] of Int32
          Miner::Canary.each_token(bytes) { |offset| at << offset }
          Miner::Canary.each_recased_token(bytes) { |offset| at << offset }
          return if at.empty?
          at.sort!
          index = params.each_with_index.to_h { |(param, i)| {param.canary, i} }
          at.each do |offset|
            i = index[String.new(bytes[offset, Miner::Canary::LEN]).downcase]? || next
            yield offset + Miner::Canary::LEN, i
          end
        end

        # How dangerous an echo is: its tier first, then whether a quote of it ends what it stands in, then
        # how much of the marker came back, and where. With escapes stepped over a survival is a subsequence, not a
        # prefix, so its length alone no longer orders sinks (`"'>` is longer than `<>` and far safer).
        private def rank(echo : Echo) : {Int32, Int32, Int32, Int32}
          {tier_of(echo.raw), echo.opens ? 1 : 0, echo.script ? 0 : 1, echo.raw.size}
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
        # so only the leading RAW prefix is kept.
        #
        # An escape is stepped over rather than ending the read: `json_encode` into a `<script>` block returns
        # `canary\"'<>`, and PHP's `addslashes` returns `canary\"\'<>`. Both escaped the quotes and left `<`
        # raw, which is a live `</script>` or tag breakout. Only a recognised escape of the EXPECTED character is
        # skipped, never an arbitrary byte, so the page's own markup after the reflection cannot be read as
        # ours. With `markup`, as the value of an attribute is read: a quote behind a backslash is a quote.
        private def marker_read(bytes : Bytes, at : Int32, markup : Bool = false) : String
          io = String::Builder.new
          pos = at
          consumed = 0
          MARKER.each_char do |c|
            pos += 1 if markup && bytes[pos]? == '\\'.ord && bytes[pos + 1]? == c.ord && c.in?('"', '\'')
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
          before_tag(bytes, at, markup) || raw_prefix(bytes, at)
        end

        # A filter that drops or doubles the quotes leaves the `<>` behind them, which no page writes itself.
        # That, with the quotes in front of it that came back as they are.
        private def before_tag(bytes : Bytes, at : Int32, markup : Bool) : String?
          found = TAG_AFTER.match(Utf8.text(bytes[at, {TAG_REACH, bytes.size - at}.min])) || return nil
          quotes = markup ? found[1] : found[1].gsub(/\\./, "")
          MARKER.chars.select { |char| char.in?('<', '>') || quotes.includes?(char) }.join
        end

        TAG_AFTER = Utf8.tolerant(/\A((?:["'\\]|&quot;|&#0?3[49];){0,6})<>/)
        TAG_REACH = 40

        # The leading run of MARKER characters following `at` verbatim, with no escape stepping. The last
        # one is the page's own where it opens the next tag, or is the quote behind a value that lost
        # its own. Behind both quotes, either one is the page's: `'{"q":"VALUE"}'`.
        private def raw_prefix(bytes : Bytes, at : Int32) : String
          size = MARKER.each_char.with_index.take_while { |(c, i)| bytes[at + i]? == c.ord }.size
          behind = bytes[at + size]?
          case MARKER[size - 1]?
          when '<'
            size -= 1 if behind && (behind.unsafe_chr.ascii_letter? || behind.unsafe_chr.in?('/', '!', '?'))
          when '"', '\''
            size -= 1 unless QUOTE_BEHIND[size - 1].matches?(Utf8.text(bytes[at + size, {TAG_REACH, bytes.size - at - size}.min]))
          end if size > 0
          MARKER[0, size]
        end

        # The page's own quote behind the first or both of ours, with what a filter made of the `<>` between them.
        QUOTE_BEHIND = {"\"", "[\"']"}.map { |quote| Utf8.tolerant(/\A(?:[ _*?.\-()>＜＞]|\[\w{0,12}\]|&#?\w{2,6};){0,2}#{quote}/) }
      end
    end
  end
end
