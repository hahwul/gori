require "html"
require "uri"
require "./types"
require "./evidence"
require "./insertion_points"
require "./markup_context"
require "./payload_rounds"
require "../../ascii_bytes"
require "../../media_type"
require "../../utf8"

module Gori
  module Probe
    module Active
      # Reflected XSS where escaping `"'<>` does not help, which is what `reflected_param` reads: it sees
      # a value come back escaped and calls it Info. Five things a page does with such a value:
      #
      #   * it is the start of a link (`<a href="…">`, a form's action) or of an address that a script
      #     goes to, and `javascript:` holds no character that escaping changes;
      #   * it stands in a string of a script or of an `onclick`. There a `\` in front of the quote may be
      #     left as it is, so that the pair the server makes of `\'` is `\\'`; an attribute's `&#39;` is a
      #     quote again before the script runs; and a template's `${…}` holds no quote at all;
      #   * it stands in a script outside of any string (`var page = 2;`), where a word is code;
      #   * it is the value of an attribute without quotes, which a space ends;
      #   * it is decoded once more behind the escaping, percent-encoded (`%3C`) or as the full-width
      #     characters (`＜`) that Unicode normalisation folds into the ASCII ones.
      #
      # It asks about the parameters whose captured value stands in the captured page, and what it sends
      # follows from where that is. One request changes several of them, each its own way, and every other
      # parameter stays as captured, so the page still renders. Those that stand in one of the first four
      # places go first, and all of them with the last item of the list after that, so one that stands in plain
      # text costs a single request. None goes out after a hit.
      #
      # Where the server refuses a request, or answers with a page that shows none of what was sent, the
      # parameters are asked about in smaller sets (`PayloadRounds`).
      #
      # A hit is read off the answer: the canary's own place there, and the characters behind it that the
      # server did not touch. The page's own markup cannot stand in for them.
      #
      # The payloads run nothing: `javascript:` and a word, a call of a function that does not exist, a
      # quote, a number.
      #
      # Known misses: a value shorter than MIN_VALUE, or one that the page shows changed (in capitals,
      # shortened); a page that a script draws; a link behind a check for `http`.
      class ReflectedContext < Rule
        # A shorter value stands in every page.
        MIN_VALUE = 3
        # Of the parameters that the page shows.
        MAX_SHOWN = 8
        # Payloads for one parameter.
        ROUNDS = 4
        # Requests for one page.
        MAX_REQUESTS = 6
        # Places read of one value.
        MAX_PLACES = 256

        alias Kind = MarkupContext::Kind
        alias Place = MarkupContext::Place

        def info : RuleInfo
          RuleInfo.new("reflected_context", "Reflected parameter in a script or link",
            "For a parameter whose value the page shows, sends what is dangerous in that place (javascript: in a link, " \
            "a quote in a script string, a space in a bare attribute, encoded brackets) and flags it coming back live.",
            Category::ACTIVE)
        end

        def requests_per_flow : Range(Int32, Int32)
          1..MAX_REQUESTS
        end

        # A parameter with the places of its value in the captured page.
        private alias Shown = {InsertionPoints::Slot, Array(Place)}

        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          surface, shown = gate(detail, opts) || return nil
          key_string(detail, surface, shown)
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          surface, shown = gate(detail, opts) || return nil
          params = [] of Param
          changes = shown.flat_map do |(slot, places)|
            payloads(slot, places).map do |payload|
              canary = Miner::Canary.fresh
              params << Param.new(slot.loc.label, slot.name, canary, minted: true)
              {slot, payload.gsub(CANARY, canary)}
            end
          end
          request = request(detail, changes, next_changes(changes, params, [] of Repeater::Result))
          # Each is made when it is its turn.
          followups = Array.new({changes.size, MAX_REQUESTS}.min - 1, request) if shown.size == 1
          Plan.new(request, params, key_string(detail, surface, shown), followups || Array.new(MAX_REQUESTS - 1, request), changes: changes)
        end

        def followup(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail, index : Int32) : Bytes?
          picked = next_changes(plan.changes, plan.params, results)
          request(detail, plan.changes, picked) unless picked.empty?
        end

        private def request(detail : Store::FlowDetail, changes : Array({InsertionPoints::Slot, String}), picked : Array(Int32)) : Bytes
          InsertionPoints.build(detail, picked.map { |i| {changes[i][0], InsertionPoints::Change.new(replace: changes[i][1])} })
        end

        # Which of `changes` the next request makes, after the answers so far.
        private def next_changes(changes : Array({InsertionPoints::Slot, String}), params : Array(Param), results : Array(Repeater::Result)) : Array(Int32)
          slots = changes.each_index.to_a.group_by { |i| changes[i][0] }
          entries = slots.map { |slot, own| PayloadRounds::Entry.new(own.size, typed?(slot)) }
          own = slots.values
          rounds = PayloadRounds.new(entries)
          results.each { |result| rounds.answered(refused?(result, rounds.next.map { |(i, n)| {params[own[i][n]], changes[own[i][n]][0]} })) }
          rounds.next.map { |(i, n)| own[i][n] }
        end

        # Turned down by status, or with a page that shows none of the values where the captured one had them all.
        # One that still has all the captured ones has them from elsewhere (the `<option>`s of a filter), and
        # does not care.
        private def refused?(result : Repeater::Result, sent : Array({Param, InsertionPoints::Slot})) : Bool
          return true if Evidence.refused?(result, nil)
          return false unless Evidence.complete?(result) && (200..299).includes?(probe_status(result))
          page = decoded_text(result)
          return false if sent.any? { |(param, _)| AsciiBytes.index(page.to_slice, param.canary.to_slice) }
          sent.any? { |(_, slot)| echoes(page, slot.value).empty? }
        end

        # One that shows a payload live settles it.
        def stop_after?(plan : Plan, results : Array(Repeater::Result)) : Bool
          !hit(plan, results.last).nil? || next_changes(plan.changes, plan.params, results).empty?
        end

        def detections_all(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          results.each_with_index do |result, leg|
            param, how = hit(plan, result) || next
            return [Detection.new("reflected_context", Category::ACTIVE, detail.row.host, detail.row.url,
              "Reflected parameter (#{TITLES[how]})", Store::Severity::Medium,
              "#{param.name} (#{param.location}): #{EVIDENCE[how]}"[0, 120], detail.row.id, leg: leg)]
          end
          [] of Detection
        rescue
          [] of Detection
        end

        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          detections_all(plan, [result], detail)
        end

        # What came back live.
        enum How
          Link
          Address
          Escaped
          Bare
          Template
          Code
          Decoded
          Normalized
        end

        TITLES = {
          How::Link       => "a link takes a javascript: address",
          How::Address    => "a script goes to a javascript: address",
          How::Escaped    => "a quote ends the script string it stands in",
          How::Bare       => "a space ends the attribute it stands in",
          How::Template   => "a template string of a script evaluates it",
          How::Code       => "it is code in a script",
          How::Decoded    => "decoded again after escaping, tag injection possible",
          How::Normalized => "normalized after escaping, tag injection possible",
        }

        EVIDENCE = {
          How::Link       => "a link starts with the javascript: address sent",
          How::Address    => "location is set to the javascript: address sent",
          How::Escaped    => "the quote sent closes the string",
          How::Bare       => "the space sent ends an attribute without quotes",
          How::Template   => "${…} came back in a template string",
          How::Code       => "the call sent stands outside of any string",
          How::Decoded    => "%3C came back as <",
          How::Normalized => "＜ (U+FF1C) came back as <",
        }

        # Stands for the canary in the payloads below.
        CANARY = "\u{1}"

        # What a value that starts a link is replaced with, and for a captured URL the form that also has
        # its host, which is what a check of `parse_url(...).host` asks for.
        ADDRESS = "javascript:"
        # Behind the canary where it is code, in a template string and in an attribute without quotes.
        CALL     = "(7)"
        TEMPLATE = "${7}"
        BARE     = " q9z=1"
        # The brackets, each before a word no page writes, and both quotes for an attribute. With a `/`, since
        # `</script>` is what ends a script, and an encoder that writes `<\/` allows none.
        ENCODED    = "%3C/q7z%22%27"
        FULL_WIDTH = "\u{FF1C}/q8z\u{FF02}\u{FF07}"

        # The quote as it is and behind a `\` of its own: escaped alone the first comes back as `\'`, and
        # the second as `\\'`, which is a backslash and the end of the string.
        private def quoted(quote : Char) : String
          "#{CANARY}#{quote}x\\#{quote}"
        end

        # What to send in place of `slot`'s value, one per request, the most telling first.
        private def payloads(slot : InsertionPoints::Slot, places : Array(Place)) : Array(String)
          found = [] of String
          if places.any? { |place| place.kind.link? || place.kind.address? }
            found << "#{ADDRESS}#{CANARY}"
            Active.url_authority(slot.value).try { |(host, _)| found << "#{ADDRESS}//#{host}/%0A#{CANARY}" }
          end
          found << "#{CANARY}#{CALL}" if places.any?(&.kind.code?)
          found << "#{CANARY}#{BARE}" if places.any?(&.bare?)
          quotes = places.select { |place| place.kind.quoted? || place.kind.address? }.compact_map(&.quote).uniq!
          found << "#{CANARY}#{TEMPLATE}" if quotes.delete('`')
          quotes.each { |quote| found << quoted(quote) }
          found.first(ROUNDS - 1) << "#{CANARY}#{ENCODED}#{FULL_WIDTH}"
        end

        # The parameter whose payload came back live, and how; nil when none did.
        private def hit(plan : Plan, result : Repeater::Result) : {Param, How}?
          return nil unless Evidence.complete?(result) && !(300..399).includes?(probe_status(result))
          return nil unless Gori::MediaType.html_document?(response_content_type(result))
          page = decoded_text(result)
          bytes = page.to_slice
          marks = marks(bytes, plan)
          return nil if marks.empty?
          # An address is read where it starts, everything else at the canary, and so is an address around
          # the canary before.
          before = 0
          starts = marks.map do |(at, _)|
            start = address_start(bytes, at)
            start = at if start.nil? || start < before
            before = at
            start
          end
          MarkupContext.places(page, starts).each_with_index do |place, i|
            at, param = marks[i]
            how = live(bytes, starts[i], at + param.canary.bytesize, place) || next
            return {param, how}
          end
          nil
        end

        # Where the page holds which canary of the plan.
        private def marks(bytes : Bytes, plan : Plan) : Array({Int32, Param})
          params = plan.params.to_h { |param| {param.canary, param} }
          seen = Hash(String, Int32).new(0)
          marks = [] of {Int32, Param}
          Miner::Canary.each_token(bytes) do |at|
            canary = String.new(bytes[at, Miner::Canary::LEN])
            param = params[canary]? || next
            marks << {at, param} if (seen[canary] += 1) <= MAX_PLACES
          end
          marks
        end

        # Where the `javascript:` in front of a canary at `at` starts, as the server printed it.
        private def address_start(bytes : Bytes, at : Int32) : Int32?
          from = {at - ADDRESS_REACH, 0}.max
          before = Utf8.text(bytes[from, at - from])
          ADDRESS_BEFORE.match(before).try { |m| from + m.byte_begin(0) }
        end

        # A `:` or a `/` that was escaped is decoded with the attribute, or by the script.
        ADDRESS_BEFORE = Utf8.tolerant(/javascript(?::|&#(?:58|x3a);|&colon;)(?:(?:\\?\/|&#(?:47|x2f);){2}[^\s"'<>]{1,255}?(?:%0a|\n|&#10;|\\n))?\z/i)
        ADDRESS_REACH  = 400

        # How far behind the canary its payload is looked for.
        REACH = 160

        # What the bytes from `from` on, behind the canary, do in `place`.
        private def live(bytes : Bytes, start : Int32, from : Int32, place : Place) : How?
          rest = Utf8.text(bytes[from, {REACH, bytes.size - from}.min])
          if start < from - Miner::Canary::LEN
            return How::Link if place.kind.link?
            return How::Address if place.kind.address?
          end
          return How::Bare if place.bare? && BARE_LIVE.matches?(rest)
          in_script(rest, place) || decoded(rest, place)
        end

        BARE_LIVE = Utf8.tolerant(/\A[ \t\r\n\f]q9z=/)

        # The same in a script, as it is when it runs.
        private def in_script(rest : String, place : Place) : How?
          rest = HTML.unescape(rest) if place.handler
          rest = URI.decode(rest).scrub if place.url
          return (How::Code if rest.starts_with?(CALL)) if place.kind.code?
          return nil unless place.kind.quoted? || place.kind.address?
          quote = place.quote || return nil
          return (How::Template if rest.starts_with?(TEMPLATE)) if quote == '`'
          How::Escaped if ends_string?(rest, quote, place.handler)
        end

        # Whether a quote of the payload closes the string, which it does behind an even number of `\`. A
        # bare one in a `<script>` is `reflected_param`'s; in an attribute it may be the last payload's.
        private def ends_string?(rest : String, quote : Char, handler : Bool) : Bool
          return true if handler && ENCODED_LIVE.match(rest).try(&.[2].includes?(quote))
          slashes = QUOTES[quote]?.try(&.match(rest)) || return false
          first = slashes[1].size
          return handler if first == 0
          first.even? || slashes[2]?.try(&.size.even?) || false
        end

        QUOTES = {
          '\'' => Utf8.tolerant(/\A(\\*+)'x(?:(\\*+)')?/),
          '"'  => Utf8.tolerant(/\A(\\*+)"x(?:(\\*+)")?/),
        }

        # Whether the encoded brackets came back as such where a tag can start or end: in an attribute only
        # with the quote that ends it, and in a script or a `<textarea>` with the `/` of its end tag.
        private def decoded(rest : String, place : Place) : How?
          return nil if place.kind.nowhere? || place.handler
          {ENCODED_LIVE => How::Decoded, FULL_WIDTH_LIVE => How::Normalized}.each do |live, how|
            _, slash, quotes = live.match(rest).try(&.to_a.map(&.to_s)) || next
            next if slash != "/" && !place.kind.in?(Kind::Text, Kind::Attribute, Kind::Link)
            next if place.kind.in?(Kind::Attribute, Kind::Link) && !place.quote.try { |quote| quotes.includes?(quote) }
            return how
          end
          nil
        end

        ENCODED_LIVE    = Utf8.tolerant(/\A<(\\?\/|&#(?:47|x2f);|%2F)q7z((?:"|&quot;|&#0?34;|%22)?(?:'|&#0?39;|&#x27;|&apos;|%27)?)/i)
        FULL_WIDTH_LIVE = Utf8.tolerant(/\A(?:<|&lt;|&#60;|%3C|%253C)(?:\\?\/|&#(?:47|x2f);|%(?:25)?2F)q7z[^<>]{0,60}<(\\?\/|&#(?:47|x2f);|%2F)q8z(["']{0,2})/i)

        # {surface, the parameters whose value the captured page shows}.
        private def gate(detail : Store::FlowDetail, opts : Options) : {InsertionPoints::Surface, Array(Shown)}?
          row = detail.row
          return nil unless (200..299).includes?(row.status || 0) && Gori::MediaType.html_document?(row.content_type)
          surface = InsertionPoints.enumerate(detail, opts, InsertionPoints::DEFAULT_LOCATIONS) || return nil
          return nil if surface.slots.empty? || !diff_method_allowed?(surface.method, opts)
          page = shown_page(detail) || return nil
          slots = probe_slots(InsertionPoints.application_slots(surface.slots), detail, opts).first(opts.max_params)
          shown = shown(page, slots)
          shown.empty? ? nil : {surface, shown}
        end

        # In one walk over the page, those with a payload of their own first. The name of a tag or an
        # attribute shows nothing.
        private def shown(page : String, slots : Array(InsertionPoints::Slot)) : Array(Shown)
          marks = slots.each_with_index.flat_map { |slot, i| echoes(page, slot.value).map { |at| {at, i} } }.to_a
          return [] of Shown if marks.empty?
          marks.sort_by!(&.[0])
          places = slots.map { [] of Place }
          MarkupContext.places(page, marks.map(&.[0])).each_with_index do |place, i|
            places[marks[i][1]] << place unless place.kind.nowhere?
          end
          shown = slots.zip(places.map(&.uniq!)).reject(&.[1].empty?)
          shown.sort_by! { |(slot, at)| payloads(slot, at).size > 1 ? 0 : 1 }.first(MAX_SHOWN)
        end

        private def shown_page(detail : Store::FlowDetail) : String?
          detail.response_head.try { |head| decoded_text(head, detail.response_body) }.presence
        end

        # Where `page` shows `value`: as it is, HTML-escaped, or with a `/` that was escaped as well.
        private def echoes(page : String, value : String) : Array(Int32)
          return [] of Int32 unless value.bytesize >= MIN_VALUE && value.valid_encoding? && !value[0].whitespace?
          html = HTML.escape(value)
          slash = html.gsub("/", "&#x2F;")
          spelled = {value, html, value.gsub("/", "\\/"), value.gsub("/", "\\u002F"), html.gsub("/", "&#47;"), slash, slash.gsub("=", "&#x3D;")}
          bytes = page.to_slice
          spelled.to_a.uniq!.flat_map { |text| offsets(bytes, text.to_slice) }.uniq!.sort!.first(MAX_PLACES)
        end

        # The first MAX_PLACES offsets of `needle` where it is no part of a longer word.
        private def offsets(bytes : Bytes, needle : Bytes) : Array(Int32)
          found = [] of Int32
          from = 0
          while found.size < MAX_PLACES && (at = AsciiBytes.index(bytes, needle, from))
            from = at + needle.size
            next if (at > 0 && word?(bytes[at - 1]) && word?(needle[0])) || ((b = bytes[from]?) && word?(b) && word?(needle[-1]))
            found << at
          end
          found
        end

        private def word?(byte : UInt8) : Bool
          byte >= 0x80 || byte.unsafe_chr.ascii_alphanumeric? || byte == '_'.ord
        end

        private def key_string(detail : Store::FlowDetail, surface : InsertionPoints::Surface,
                               shown : Array(Shown)) : String
          InsertionPoints.dedup_key(info.id, detail, surface.method, surface.path, shown.map(&.[0]))
        end
      end
    end
  end
end
