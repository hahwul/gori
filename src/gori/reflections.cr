require "html"
require "json"
require "./ascii_bytes"
require "./entity"
require "./error"
require "./media_type"
require "./params"

module Gori
  # Where a response repeats what its request sent, and in what state: which value, what it landed
  # in (a header, text, an attribute, a script), and which of its quotes and angle brackets came
  # back as sent. The one engine behind the TUI's Reflected values view, `gori run show
  # --reflected` and MCP `get_flow reflected:true`.
  #
  # Like the Params tab's `↩`, an OBSERVATION and not a finding. It goes further than that mark in
  # one way: a value is found through the escapes a server writes (`&quot;`, `%22`, `\u0022`), one
  # character at a time, so a value that came back half escaped is one hit that says which half.
  #
  # Nothing here runs on the proxy path. It reads one exchange somebody opened, within WINDOW,
  # VALUES_MAX, HITS_MAX and WORK_MAX, on the scheduler the proxy shares (P6). What it does not
  # find: a value whose case the server changed, or that it cut short or reordered.
  module Reflections
    extend self

    # The first bytes of the decoded response body that are searched, as `ParamInventory` does.
    WINDOW = 256 * 1024
    # The shortest value looked for, the Params tab's own default: `1` and `ok` are in every page.
    MIN_BYTES = 4
    # The longest. A pasted document is not a value an operator is tracing.
    MAX_BYTES     = 8 * 1024
    VALUES_MAX    =  64
    HITS_MAX      = 500
    PER_VALUE_MAX = 200
    # Character comparisons spent on one search. A response the origin chose can hold a value's
    # first word at every offset, and each one costs a comparison of the whole value.
    WORK_MAX = 6_000_000

    # What a hit landed in. Decides which characters could end it there, and so which are worth
    # calling out (`kept?`).
    enum Context
      Header
      Text
      Attribute
      Comment
      Script
      Style
      Json

      def label : String
        to_s.downcase
      end
    end

    enum Fate
      AsSent  # nothing in the value needed escaping, and nothing was
      Encoded # what needed escaping came back escaped
      Raw     # a quote, an angle bracket… came back as sent

      def label : String
        to_s.underscore
      end
    end

    # How one character of a value was spelled in the response.
    enum Form : UInt8
      Raw
      Html
      Url
      Js        # `\u0022`, `\x22`, `\n`
      Backslash # `\"`: the character itself is still there, behind a backslash
    end

    # One value the request carried, under every name that carried it.
    record Value, inputs : Array({Miner::Location, String}), text : String do
      def location : Miner::Location
        inputs[0][0]
      end

      def name : String
        inputs[0][1]
      end

      # `q`, or `q +1` when another input sent the same value: the response cannot say which of
      # the two it repeated.
      def label : String
        inputs.size > 1 ? "#{name} +#{inputs.size - 1}" : name
      end
    end

    # `value` indexes `Report#values`; `at`/`size` are bytes into the head (`head`) or the decoded
    # body. `kept` holds the characters that came back as sent, each once; `encoding` names how
    # the others were spelled, nil when nothing was.
    record Hit, value : Int32, head : Bool, at : Int32, size : Int32, context : Context,
      fate : Fate, kept : String, encoding : String?

    # `cut` — a cap or the window ended the search with response left, so a count is a floor.
    record Report, values : Array(Value), hits : Array(Hit), cut : Bool do
      def counts : Array(Int32)
        counts = Array(Int32).new(values.size, 0)
        hits.each { |h| counts[h.value] += 1 }
        counts
      end
    end

    EMPTY = Report.new([] of Value, [] of Hit, false)

    # The reflections of one exchange. `resp_body` is the stored wire body, `truncated` when the
    # capture cap cut it; a caller that already decoded it passes `find` the entity instead.
    def of(req_head : Bytes, req_body : Bytes?, resp_head : Bytes?, resp_body : Bytes?, truncated : Bool = false) : Report
      entity = Entity.bytes(resp_head, resp_body, Params::DECODE_MAX)
      report = find(values(req_head, req_body), resp_head, entity)
      truncated ? report.copy_with(cut: true) : report
    end

    # The values a summary names, as `{index, count}`: what came back first, in request order,
    # then what did not, since a `0` answers "is it reflected" as much as a count does. A cookie
    # or a header is named only when it came back: every request carries them.
    def summary(report : Report, counts : Array(Int32) = report.counts) : Array({Int32, Int32})
      found, missing = counts.map_with_index { |n, i| {i, n} }.partition { |(_, n)| n > 0 }
      missing.reject! { |(i, _)| (loc = report.values[i].location).headers? || loc.cookies? }
      found + missing
    end

    # What a summary with no value to name says instead.
    def empty_summary(report : Report) : String
      report.values.empty? ? "nothing sent to look for" : "none reflected"
    end

    # What a request carried that is worth looking for, in request order, one entry per distinct
    # value. A credential in a cookie or a header is looked for like any other; a surface names
    # the input and never prints the value.
    def values(head : Bytes, body : Bytes?) : Array(Value)
      found = {} of String => Value
      Params.each(head, body) do |p|
        next unless p.reflectable? && MIN_BYTES <= p.value.bytesize <= MAX_BYTES
        input = {p.loc, p.name}
        if seen = found[p.value]?
          seen.inputs << input unless seen.inputs.includes?(input)
        elsif found.size < VALUES_MAX
          found[p.value] = Value.new([input], p.value)
        end
      end
      found.values
    end

    def find(values : Array(Value), head : Bytes?, body : Bytes?) : Report
      return EMPTY if values.empty?
      search = Search.new(values)
      hits = [] of Hit
      if head && !head.empty?
        search.run(head).each { |m| hits << hit(m, true, Context::Header) }
      end
      cut = false
      if body && !body.empty?
        window = body[0, Math.min(body.size, WINDOW)]
        cut = window.size < body.size
        matches = search.run(window)
        contexts = Contexts.new(head, window, matches.last?.try(&.at) || 0)
        matches.each { |m| hits << hit(m, false, contexts.at(m.at)) }
      end
      Report.new(values, hits, cut || search.cut?)
    end

    # The same values in a PROJECTION of the body `report` was read from (the pretty view, the
    # `\u`-decoded one), each paired with the hit it shows. The projection decides only where a
    # hit is drawn: a view that decodes `\u0022` shows a bare quote the response never sent, so
    # what survived is always the original bytes' answer. A value only the projection spells out
    # is not one the response repeated, and is left out.
    def project(report : Report, shown : Bytes) : Array({Hit, Int32, Int32})
      placed = [] of {Hit, Int32, Int32}
      truth = Array(Array(Hit)).new(report.values.size) { [] of Hit }
      report.hits.each { |h| truth[h.value] << h unless h.head }
      return placed if truth.all?(&.empty?)
      # A reflow only ever makes the text longer, so its window is larger than the original's.
      window = shown[0, Math.min(shown.size, WINDOW * 4)]
      matches = Search.new(report.values, reflowed: true).run(window)
      seen = Array(Int32).new(report.values.size, 0)
      totals = Array(Int32).new(report.values.size, 0)
      matches.each { |m| totals[m.value] += 1 }
      matches.each do |m|
        hits = truth[m.value]
        nth = seen[m.value]
        seen[m.value] += 1
        # Both walk the document in order, so the nth is the nth. When the projection lost one
        # (it rendered part of the body as something else) which one is unknown: the one that
        # reads the same, else the least alarming.
        hit = if totals[m.value] >= hits.size
                hits[nth]? || next
              else
                same = hits[0]? || next
                own = hit(m, false, same.context)
                hits.find { |h| h.kept == own.kept && h.encoding == own.encoding } || hits.min_by(&.fate.value)
              end
        placed << {hit, m.at, m.stop - m.at}
      end
      placed
    end

    # The report as both headless surfaces print it. Names and positions only, never a value, so
    # it needs no redaction. `offset` is into the decoded body, as `get_response_body_chunk` and
    # `gori run show --find` count.
    def emit_json(j : JSON::Builder, report : Report) : Nil
      j.field "reflected" do
        j.object do
          counts = report.counts
          j.field "values" do
            j.array do
              report.values.each_with_index do |v, i|
                j.object do
                  emit_input(j, v)
                  if v.inputs.size > 1
                    j.field "also" do
                      j.array { v.inputs[1..].each { |(loc, name)| j.string "#{loc.label}:#{name.scrub}" } }
                    end
                  end
                  j.field "count", counts[i]
                end
              end
            end
          end
          j.field "hits" do
            j.array { report.hits.each { |h| emit_hit(j, report.values[h.value], h) } }
          end
          j.field "truncated", true if report.cut
        end
      end
    end

    private def emit_input(j : JSON::Builder, v : Value) : Nil
      j.field "name", v.name.scrub
      j.field "location", v.location.label
    end

    private def emit_hit(j : JSON::Builder, v : Value, h : Hit) : Nil
      j.object do
        emit_input(j, v)
        j.field "part", h.head ? "head" : "body"
        j.field "offset", h.at
        j.field "length", h.size
        j.field "context", h.context.label
        j.field "state", h.fate.label
        unless h.kept.empty?
          j.field "kept" do
            j.array { h.kept.each_char { |c| j.string c } }
          end
        end
        j.field "encoding", h.encoding if h.encoding
      end
    end

    # One hit in words, as the TUI's border and `gori run show --reflected` put it:
    # `script · raw " >`, `attribute · HTML-encoded`, `header · as sent`.
    def describe(h : Hit) : {String, String}
      state = case h.fate
              in .raw?     then "raw #{kept_label(h.kept)}"
              in .encoded? then h.encoding || "encoded"
              in .as_sent? then "as sent"
              end
      {h.context.label, state}
    end

    def kept_label(kept : String) : String
      kept.each_char.join(' ') do |c|
        case c
        when '\r' then "CR"
        when '\n' then "LF"
        else           c.to_s
        end
      end
    end

    private def hit(m : Match, head : Bool, context : Context) : Hit
      kept = String.build do |io|
        seen = [] of Char
        m.specials.each do |(char, form)|
          next if seen.includes?(char) || !kept?(char, form, context)
          seen << char
          io << char
        end
      end
      encoding = encoding_label(m, context)
      fate = if !kept.empty?
               Fate::Raw
             elsif encoding
               Fate::Encoded
             else
               Fate::AsSent
             end
      Hit.new(m.value, head, m.at, m.stop - m.at, context, fate, kept, encoding)
    end

    # Whether one character of a value survived in a way that matters where it landed. A
    # backslash escapes a quote only where something reads backslashes: in HTML `\"` is a
    # backslash and then the quote that ends the attribute, which is how `addslashes` output is
    # broken out of. A bare backslash ends nothing outside a string literal, and a line break
    # nothing outside a header.
    private def kept?(char : Char, form : Form, context : Context) : Bool
      case char
      when '\\'
        form.raw? && (context.script? || context.style?)
      when '\r', '\n'
        form.raw? && context.header?
      else
        form.raw? || (form.backslash? && (context.text? || context.attribute? || context.comment?))
      end
    end

    private def encoding_label(m : Match, context : Context) : String?
      names = [] of String
      m.forms.each do |form|
        name = case form
               in .raw?             then next
               in .html?            then "HTML"
               in .url?             then "URL"
               in .js?, .backslash? then context.json? ? "JSON" : "JS"
               end
        names << name unless names.includes?(name)
      end
      return if names.empty?
      return "#{names.join('+')}-encoded" unless names == ["JS"] || names == ["JSON"]
      "#{names[0]}-escaped"
    end

    # One value found at `[at, stop)`. `specials` are the characters worth naming, in value
    # order, with how each was spelled; `forms` every spelling the match used.
    # :nodoc:
    record Match, value : Int32, at : Int32, stop : Int32, specials : Array({Char, Form}), forms : Array(Form)

    # The matcher. A value is a list of characters, and each may be spelled as itself or as any
    # escape a server writes; a match is a place where all of them follow one another.
    # :nodoc:
    class Search
      SPECIALS = {'"', '\'', '<', '>', '`', '\\', '\r', '\n'}
      # An escape is at most this long: `\ud83d\ude00`, `&#x0001F600;`.
      ESCAPE_MAX = 12
      # How far before a value's first plain word its start is looked for.
      REACH_MAX = 1024

      # `char` is nil for a byte that is not valid UTF-8, which has no escape but `%XX`.
      private record Unit, bytes : Bytes, char : Char?

      # `anchor` is the value's first plain word (nothing escapes ASCII letters and digits) and
      # `before` the characters ahead of it. nil: the value has none, and every byte that could
      # start it is tried.
      private record Needle, index : Int32, bytes : Bytes, units : Array(Unit), anchor : Bytes?, before : Int32

      getter? cut = false
      @work = 0

      def initialize(values : Array(Value), @reflowed : Bool = false)
        @needles = values.map_with_index { |v, i| needle(v.text, i) }.as(Array(Needle))
      end

      # Every match in `hay`, by offset, none overlapping: where one value holds another
      # (`/home` and `home`) the longer is the one that was repeated.
      def run(hay : Bytes) : Array(Match)
        found = [] of Match
        @needles.each { |n| scan(hay, n, found) }
        found.sort_by! { |m| {m.at, -m.stop} }
        last = 0
        found.select! { |m| m.at >= last && (last = m.stop) }
        @cut = true if found.size > HITS_MAX
        found.truncate(0, HITS_MAX) if found.size > HITS_MAX
        found
      end

      private def needle(text : String, index : Int32) : Needle
        units = [] of Unit
        bytes = text.to_slice
        reader = Char::Reader.new(text)
        while reader.pos < bytes.size
          char = reader.error ? nil : reader.current_char
          units << Unit.new(bytes[reader.pos, reader.current_char_width], char)
          reader.next_char
        end
        anchor, before = word(units, bytes)
        Needle.new(index, bytes, units, anchor, before)
      end

      # The first run of MIN_BYTES letters and digits, else the longest of two or more.
      private def word(units : Array(Unit), bytes : Bytes) : {Bytes?, Int32}
        best = {0, 0} # {first unit, units}
        first = 0
        while first < units.size
          stop = first
          while stop < units.size && units[stop].char.try(&.ascii_alphanumeric?)
            stop += 1
          end
          best = {first, stop - first} if stop - first > best[1]
          break if best[1] >= MIN_BYTES
          first = stop + 1
        end
        return {nil, 0} if best[1] < 2
        at = units[0, best[0]].sum(&.bytes.size)
        {bytes[at, best[1]], best[0]}
      end

      private def scan(hay : Bytes, n : Needle, found : Array(Match)) : Nil
        from = 0
        count = 0
        while from < hay.size && (m = next_match(hay, n, from))
          found << m
          from = m.stop
          count += 1
          return @cut = true if count >= PER_VALUE_MAX
        end
      end

      private def next_match(hay : Bytes, n : Needle, from : Int32) : Match?
        anchor = n.anchor || return first_from(hay, n, from)
        at = from
        while word = AsciiBytes.index(hay, anchor, at)
          return if spent?
          if m = around(hay, n, from, word)
            return m
          end
          at = word + 1
        end
      end

      # The match whose first plain word sits at `word`. The leftmost start wins, so an escape
      # before the word is read as one (`&quot;abcd` is not `;abcd`).
      private def around(hay : Bytes, n : Needle, from : Int32, word : Int32) : Match?
        return match(hay, n, word) if n.before == 0
        reach = n.before * ESCAPE_MAX + (@reflowed ? REACH_MAX : 0)
        start = Math.max(from, word - Math.min(reach, REACH_MAX * 2))
        while start < word
          m = match(hay, n, start)
          return m if m && m.stop > word
          return if spent?
          start += 1
        end
      end

      # A value with no plain word (`"><`, `한국어`): every byte it could start at is tried.
      private def first_from(hay : Bytes, n : Needle, from : Int32) : Match?
        first = n.units[0].bytes[0]
        at = from
        while at < hay.size
          @work += 1
          byte = hay.unsafe_fetch(at)
          if byte == first || byte == '&'.ord || byte == '%'.ord || byte == '\\'.ord || byte == '+'.ord
            return if spent?
            if m = match(hay, n, at)
              return m
            end
          end
          at += 1
        end
      end

      private def spent? : Bool
        return false if @work < WORK_MAX
        @cut = true
      end

      # The whole value at exactly `at`: byte for byte first, then reading escapes wherever one
      # is there, then only where the character itself is not. The last two differ on a value
      # that holds an escape's own text (`&amp;`), and between them cover both readings.
      private def match(hay : Bytes, n : Needle, at : Int32) : Match?
        first = hay[at]? || return
        @work += 1
        if first == n.bytes[0] && at + n.bytes.size <= hay.size
          @work += n.bytes.size >> 4
          return verbatim(n, at) if hay[at, n.bytes.size] == n.bytes
        end
        walk(hay, n, at, true) || walk(hay, n, at, false)
      end

      private def verbatim(n : Needle, at : Int32) : Match
        specials = [] of {Char, Form}
        n.units.each { |u| (c = u.char) && SPECIALS.includes?(c) && specials << {c, Form::Raw} }
        Match.new(n.index, at, at + n.bytes.size, specials, [Form::Raw])
      end

      private def walk(hay : Bytes, n : Needle, at : Int32, escapes_first : Bool) : Match?
        specials = nil
        forms = 0_u8
        pos = at
        n.units.each_with_index do |unit, i|
          @work += 1
          pos = skip_reflow(hay, pos, unit) if @reflowed && i > 0
          form, pos = spelled(hay, pos, unit, escapes_first, n.units[i + 1]?) || return
          forms |= 1_u8 << form.value
          if (c = unit.char) && SPECIALS.includes?(c)
            (specials ||= [] of {Char, Form}) << {c, form}
          end
        end
        Match.new(n.index, at, pos, specials || [] of {Char, Form}, Form.values.select { |f| forms.bit(f.value) == 1 })
      end

      # The line break and indent a reflow put between two tags, inside a value that held both.
      # It replaced the value's own space there when it had one, so one is left to match.
      private def skip_reflow(hay : Bytes, pos : Int32, unit : Unit) : Int32
        return pos unless hay[pos]? == '\n'.ord && unit.char != '\n'
        stop = pos + 1
        while hay[stop]? == ' '.ord
          stop += 1
        end
        unit.char == ' ' && stop > pos + 1 ? stop - 1 : stop
      end

      # `unit` as spelled at `pos`: how, and where it ends.
      private def spelled(hay : Bytes, pos : Int32, unit : Unit, escapes_first : Bool, following : Unit?) : {Form, Int32}?
        byte = hay[pos]? || return
        if escapes_first
          escaped(hay, pos, byte, unit) || plain(hay, pos, byte, unit, following)
        else
          plain(hay, pos, byte, unit, following) || escaped(hay, pos, byte, unit)
        end
      end

      private def plain(hay : Bytes, pos : Int32, byte : UInt8, unit : Unit, following : Unit?) : {Form, Int32}?
        bytes = unit.bytes
        if byte == bytes[0]
          return {Form::Raw, pos + 1} if bytes.size == 1
          return {Form::Raw, pos + bytes.size} if pos + bytes.size <= hay.size && hay[pos, bytes.size] == bytes
        end
        # A line break the server normalized one way or the other.
        case unit.char
        when '\n' then {Form::Raw, pos + 2} if byte == '\r'.ord && hay[pos + 1]? == '\n'.ord
        when '\r' then {Form::Raw, pos} if byte == '\n'.ord && following.try(&.char) == '\n'
        end
      end

      private def escaped(hay : Bytes, pos : Int32, byte : UInt8, unit : Unit) : {Form, Int32}?
        case byte
        when '&'.ord  then entity(hay, pos, unit).try { |stop| {Form::Html, stop} }
        when '%'.ord  then percent(hay, pos, unit).try { |stop| {Form::Url, stop} }
        when '+'.ord  then {Form::Url, pos + 1} if unit.char == ' '
        when '\\'.ord then backslash(hay, pos, unit)
        end
      end

      private def entity(hay : Bytes, pos : Int32, unit : Unit) : Int32?
        char = unit.char || return
        stop = pos + 2
        limit = Math.min(hay.size, pos + ESCAPE_MAX + 4)
        while stop < limit && hay.unsafe_fetch(stop) != ';'.ord
          byte = hay.unsafe_fetch(stop)
          return unless byte == '#'.ord || byte.unsafe_chr.ascii_alphanumeric?
          stop += 1
        end
        return unless stop < limit
        stop + 1 if entity_char(hay[pos, stop + 1 - pos]) == char
      end

      private def entity_char(text : Bytes) : Char?
        case text
        when "&quot;".to_slice then '"'
        when "&lt;".to_slice   then '<'
        when "&gt;".to_slice   then '>'
        when "&amp;".to_slice  then '&'
        else
          decoded = HTML.unescape(String.new(text))
          decoded[0]? if decoded.size == 1
        end
      end

      private def percent(hay : Bytes, pos : Int32, unit : Unit) : Int32?
        unit.bytes.each do |byte|
          return unless hay[pos]? == '%'.ord && hex(hay, pos + 1, 2) == byte
          pos += 3
        end
        pos
      end

      private def backslash(hay : Bytes, pos : Int32, unit : Unit) : {Form, Int32}?
        return if escaped_backslash?(hay, pos)
        char = unit.char || return
        code = hay[pos + 1]? || return
        # `\"`, `\/`, `\\`. A letter after the backslash is a code of its own, never itself.
        return {Form::Backslash, pos + 2} if char.ord == code && char.ascii? && !char.ascii_alphanumeric?
        case code
        when 'u'.ord then unicode(hay, pos, char).try { |stop| {Form::Js, stop} }
        when 'x'.ord then {Form::Js, pos + 4} if hex(hay, pos + 2, 2) == char.ord
        else              {Form::Js, pos + 2} if CONTROL_ESCAPES[code]? == char
        end
      end

      CONTROL_ESCAPES = {'n'.ord.to_u8 => '\n', 'r'.ord.to_u8 => '\r', 't'.ord.to_u8 => '\t'}

      # A backslash that is itself escaped starts nothing: in `\\"` the quote is bare. Counted
      # back over a bounded run, since the origin chose how long it is.
      private def escaped_backslash?(hay : Bytes, pos : Int32) : Bool
        run = 0
        while run < 64 && pos - run > 0 && hay.unsafe_fetch(pos - run - 1) == '\\'.ord
          run += 1
        end
        run.odd?
      end

      # `\u0022`, `\u{22}`, or a surrogate pair.
      private def unicode(hay : Bytes, pos : Int32, char : Char) : Int32?
        return braced(hay, pos, char) if hay[pos + 2]? == '{'.ord
        unit = hex(hay, pos + 2, 4) || return
        return pos + 6 if unit == char.ord
        pos + 12 if 0xd800 <= unit <= 0xdbff && surrogates(unit, low_surrogate(hay, pos + 6)) == char.ord
      end

      private def braced(hay : Bytes, pos : Int32, char : Char) : Int32?
        stop = pos + 3
        while stop < pos + 9 && hay[stop]?.try(&.unsafe_chr.hex?)
          stop += 1
        end
        stop + 1 if hay[stop]? == '}'.ord && stop > pos + 3 && hex(hay, pos + 3, stop - pos - 3) == char.ord
      end

      private def low_surrogate(hay : Bytes, pos : Int32) : Int32?
        return unless hay[pos]? == '\\'.ord && hay[pos + 1]? == 'u'.ord
        low = hex(hay, pos + 2, 4)
        low if low && 0xdc00 <= low <= 0xdfff
      end

      private def surrogates(high : Int32, low : Int32?) : Int32?
        low.try { |l| 0x10000 + ((high - 0xd800) << 10) + (l - 0xdc00) }
      end

      private def hex(hay : Bytes, at : Int32, digits : Int32) : Int32?
        return if at + digits > hay.size
        value = 0
        digits.times do |i|
          value = (value << 4) | (hay.unsafe_fetch(at + i).unsafe_chr.to_i?(16) || return)
        end
        value
      end
    end

    # What each offset of a body sits in, by one pass over its tags. The HTML tokenizer's shape
    # and no more: where a tag, a comment, a script and a style begin and end.
    # :nodoc:
    class Contexts
      @regions = [] of {Int32, Context}

      # Read up to `last`, the last offset that will be asked about.
      def initialize(head : Bytes?, body : Bytes, last : Int32)
        type = MediaType.of(head)
        if MediaType.json?(type)
          @regions << {0, Context::Json}
        elsif MediaType.javascript?(type)
          @regions << {0, Context::Script}
        elsif MediaType.essence(type) == "text/css"
          @regions << {0, Context::Style}
        elsif untyped_json?(type, body)
          @regions << {0, Context::Json}
        else
          @regions << {0, Context::Text}
          markup(body, last) if MediaType.markup?(type)
        end
      end

      def at(offset : Int32) : Context
        after = @regions.bsearch_index { |(from, _)| from > offset } || @regions.size
        @regions[Math.max(after - 1, 0)][1]
      end

      # A browser sniffs a response that names no type, and never reads a JSON document as a page.
      private def untyped_json?(type : String?, body : Bytes) : Bool
        return false if MediaType.essence(type)
        first = body.find { |b| !b.unsafe_chr.ascii_whitespace? }
        first == '{'.ord || first == '['.ord
      end

      private def markup(body : Bytes, last : Int32) : Nil
        pos = 0
        while pos <= last && (open = body.index('<'.ord.to_u8, pos)) && open <= last
          if letter?(body, open + 1) || (body[open + 1]? == '/'.ord && letter?(body, open + 2))
            pos = tag(body, open)
          elsif body[open + 1]? == '!'.ord || body[open + 1]? == '?'.ord
            pos = comment_end(body, open)
            @regions << {open, Context::Comment} << {pos, Context::Text}
          else
            pos = open + 1
          end
        end
      end

      private def letter?(body : Bytes, at : Int32) : Bool
        !!body[at]?.try(&.unsafe_chr.ascii_letter?)
      end

      private def comment_end(body : Bytes, open : Int32) : Int32
        dashed = body.size >= open + 4 && body[open, 4] == "<!--".to_slice
        ending = dashed ? "-->".to_slice : ">".to_slice
        found = AsciiBytes.index(body, ending, dashed ? open + 2 : open + 1)
        found ? found + ending.size : body.size
      end

      # The tag at `open`, and the raw text after it when it opens a script, a style, or a
      # title or textarea, whose content is text no tag starts in. Where to read on from.
      private def tag(body : Bytes, open : Int32) : Int32
        stop = tag_end(body, open + 1)
        @regions << {open, Context::Attribute}
        raw = case
              when named?(body, open + 1, "script")   then {Context::Script, "</script"}
              when named?(body, open + 1, "style")    then {Context::Style, "</style"}
              when named?(body, open + 1, "textarea") then {Context::Text, "</textarea"}
              when named?(body, open + 1, "title")    then {Context::Text, "</title"}
              end
        @regions << {stop, raw ? raw[0] : Context::Text}
        return stop unless raw
        AsciiBytes.index_ci(body, raw[1].to_slice, stop) || body.size
      end

      private def named?(body : Bytes, at : Int32, name : String) : Bool
        stop = at + name.bytesize
        stop < body.size && AsciiBytes.range_eq_ci?(body, at, stop, name.to_slice) && !letter?(body, stop)
      end

      # Past the `>` that ends the tag. A quote holds one only where a value begins with it.
      private def tag_end(body : Bytes, pos : Int32) : Int32
        while pos < body.size
          byte = body.unsafe_fetch(pos)
          pos += 1
          return pos if byte == '>'.ord
          next unless byte == '='.ord
          while body[pos]?.try(&.unsafe_chr.ascii_whitespace?)
            pos += 1
          end
          if (quote = body[pos]?) && (quote == '"'.ord || quote == '\''.ord)
            pos = (body.index(quote, pos + 1) || return body.size) + 1
          else
            while pos < body.size && !(b = body.unsafe_fetch(pos).unsafe_chr).ascii_whitespace? && b != '>'
              pos += 1
            end
          end
        end
        body.size
      end
    end
  end
end
