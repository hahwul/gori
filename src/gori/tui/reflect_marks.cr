require "../reflections"
require "./highlight"
require "./screen"
require "./theme"
require "./wrap"

module Gori::Tui
  # Where a response pane draws what `Gori::Reflections` found: the bands over the body, the
  # read-out on the pane's bottom border, and the stops an empty ^F steps through. Built once per
  # response view and shared by the Repeater's RESPONSE pane and the History detail, which show
  # the same lines (a styled head, then the body as `Highlight::BodyLines`).
  class ReflectMarks
    # One piece of a hit on one line, in characters.
    private record Span, line : Int32, from : Int32, to : Int32, mark : Int32

    # Every hit in document order, and where each begins as `{line, character}`.
    getter hits = [] of Reflections::Hit
    getter positions = [] of {Int32, Int32}
    @spans = [] of Span

    # `head_at` is the line the head starts on. `body` is what the pane shows and `source` the
    # decoded body it was made from; when they are not the same bytes (pretty, `\u` decode) the
    # hits are placed by reading the shown text again (`Reflections.project`).
    def initialize(@report : Reflections::Report, head : Bytes, head_at : Int32,
                   body : Highlight::BodyLines, body_at : Int32, source : Bytes?)
      in_head, in_body = @report.hits.partition(&.head)
      place_head(in_head, head, head_at)
      shown = body.bytes
      same = source && shown.to_unsafe == source.to_unsafe && shown.size == source.size
      placed = same ? in_body.map { |h| {h, h.at, h.size} } : Reflections.project(@report, shown)
      place_body(placed, body, body_at)
    end

    # The marks of a pane, or nil for a request nothing could be looked for from.
    def self.for(request : {Bytes, Bytes?}?, head : Bytes, head_at : Int32, body : Highlight::BodyLines,
                 body_at : Int32, source : Bytes?) : self
      values = request ? Reflections.values(request[0], request[1]) : [] of Reflections::Value
      new(Reflections.find(values, head, source), head, head_at, body, body_at, source)
    end

    # The mark under `{line, cx}`.
    def at(line : Int32, cx : Int32) : Int32?
      each_on(line) { |span| return span.mark if span.from <= cx < span.to }
      nil
    end

    # Whether line `li` has anything to draw.
    def on?(li : Int32) : Bool
      each_on(li) { return true }
      false
    end

    # Overdraw the bands on one drawn row: characters `[a, b)` of line `li`, whose styled text for
    # that range is `styled`, drawn from `x` with `xoff` columns panned off to the left and `width`
    # columns to draw in. The block hands the whole line's text, asked for only on a marked line. The band keeps the syntax colours, except where a character came back as
    # sent: that one has to be found by eye on a page full of the others.
    def paint(screen : Screen, x : Int32, y : Int32, styled : Highlight::Line,
              li : Int32, a : Int32, b : Int32, width : Int32, xoff : Int32 = 0, & : -> String) : Nil
      return unless on?(li)
      plain = yield
      walked, edge = a, -xoff # the column of character `walked`, carried from mark to mark
      each_on(li) do |span|
        from, to = Math.max(span.from, a), Math.min(span.to, b)
        next unless from < to
        edge += Wrap.row_col(plain, nil, walked, from)
        walked = from
        break if edge >= width # they only move right
        text, col = Highlight.slice_chars(styled, from - a, to - a), edge
        text, col = Highlight.slice_left(text, -edge), 0 if edge < 0
        next if text.empty?
        raw = @hits[span.mark].fate.raw?
        text = text.map { |s| Highlight::Span.new(s.text, Theme.text_bright, Attribute::Bold) } if raw
        Highlight.draw(screen, x + col, y, text, raw ? ReflectMarks.raw_band : ReflectMarks.band, width: width - col)
      end
    end

    def self.raw_band : Color
      Theme.blend(Theme.orange, Theme.bg, 0.45)
    end

    def self.band : Color
      Theme.blend(Theme.muted, Theme.bg, 0.35)
    end

    # The read-out, right-aligned on border row `y`: the mark under the caret when there is one,
    # else how often each value came back. Neither goes left of `min_x`, except that a mark, which
    # was asked for by moving onto it, may cover what the border says from `over` on.
    def draw_readout(screen : Screen, y : Int32, min_x : Int32, right : Int32, caret : {Int32, Int32}? = nil,
                     over : Int32 = min_x) : Nil
      mark = caret.try { |(line, cx)| at(line, cx) }
      line = (mark && mark_line(mark, right - Math.min(over, min_x))) || summary_line(right - min_x) || return
      x = right - width_of(line)
      screen.cell(x - 1, y, '…', Theme.muted) if x < min_x
      Highlight.draw(screen, x, y, line, width: right - x)
    end

    private def width_of(line : Highlight::Line) : Int32
      line.sum { |s| Screen.draw_width(s.text) }
    end

    # ` 7/7 q · script · raw " > `, giving up its words from the middle on a narrow pane: which
    # one it is and what survived are the last to go.
    private def mark_line(mark : Int32, room : Int32) : Highlight::Line?
      hit = @hits[mark]
      context, state = Reflections.describe(hit)
      count = span("#{mark + 1}/#{@hits.size}")
      name = Highlight::Span.new(name_of(hit.value), Theme.text_bright, Attribute::Bold)
      fate = hit.fate.raw? ? Highlight::Span.new(state, Theme.orange, Attribute::Bold) : span(state)
      gap, dot = span(" "), span(" · ")
      [
        [gap, count, gap, name, dot, span(context), dot, fate, gap],
        [gap, count, gap, name, dot, fate, gap],
        [gap, count, gap, fate, gap],
      ].find { |line| width_of(line) <= room }
    end

    # ` q 5 · next 2 · sort 0 `, as many as fit (`Reflections.summary` says which and in what order).
    private def summary_line(room : Int32) : Highlight::Line?
      return note(Reflections.empty_summary(@report), room) if summary.empty?
      items = [] of String
      width = 2
      summary.each do |item|
        cost = Screen.draw_width(item) + (items.empty? ? 0 : 3)
        if width + cost > room
          items << "…" if !items.empty? && width + 4 <= room
          break
        end
        items << item
        width += cost
      end
      items.empty? ? nil : note(items.join(" · "), room)
    end

    private def note(text : String, room : Int32) : Highlight::Line?
      Screen.draw_width(text) + 2 <= room ? [span(" #{text} ")] : nil
    end

    @summary : Array(String)?

    private def summary : Array(String)
      @summary ||= begin
        counts = Array(Int32).new(@report.values.size, 0)
        @hits.each { |h| counts[h.value] += 1 }
        items = Reflections.summary(@report, counts).map { |(i, n)| "#{name_of(i)} #{n}" }
        items << "partial" if @report.cut && !items.empty?
        items
      end
    end

    private def name_of(value : Int32) : String
      Screen.fit(@report.values[value].label.scrub, 24)
    end

    private def span(text : String) : Highlight::Span
      Highlight::Span.new(text, Theme.muted)
    end

    private def each_on(line : Int32, & : Span ->) : Nil
      i = @spans.bsearch_index { |s| s.line >= line } || return
      while (span = @spans[i]?) && span.line == line
        yield span
        i += 1
      end
    end

    private def place_head(hits : Array(Reflections::Hit), head : Bytes, head_at : Int32) : Nil
      return if hits.empty?
      starts = [0]
      head.each_with_index { |b, i| starts << i + 1 if b == 0x0a }
      columns = Columns.new(head)
      hits.each do |hit|
        line = (starts.bsearch_index { |s| s > hit.at } || starts.size) - 1
        place(hit, line, head_at, hit.at, hit.size, columns) do |i|
          {starts[i]? || head.size, (starts[i + 1]? || head.size + 1) - 1}
        end
      end
    end

    private def place_body(placed : Array({Reflections::Hit, Int32, Int32}), body : Highlight::BodyLines, body_at : Int32) : Nil
      columns = Columns.new(body.bytes)
      placed.each do |(hit, at, size)|
        place(hit, body.line_of(at), body_at, at, size, columns) { |i| body.bounds(i) }
      end
    end

    # One hit's pieces, a line at a time. The indent a reflow put in front of a continued line is
    # not part of what came back.
    private def place(hit : Reflections::Hit, line : Int32, base : Int32, at : Int32, size : Int32,
                      columns : Columns, & : Int32 -> {Int32, Int32}) : Nil
      mark = @hits.size
      stop = at + size
      first = at
      while first < stop
        start, finish = yield line
        first = columns.past_indent(start, finish) if start > at
        last = Math.min(stop, columns.text_end(start, finish))
        if first < last
          from = columns.of(start, first)
          @positions << {base + line, from} if @positions.size == mark
          @spans << Span.new(base + line, from, columns.of(start, last), mark)
        end
        first = finish + 1
        line += 1
      end
      # A hit that is nothing but line breaks has no cell to draw in and no place to stop at.
      @hits << hit if @positions.size > mark
    end

    # Byte offsets to character columns, for offsets asked in order: one minified line can hold
    # every hit of a body, and counting each from the line's start would be quadratic in it.
    private class Columns
      @line = -1
      @byte = 0
      @char = 0

      def initialize(@bytes : Bytes)
      end

      # The column of byte `offset` on the line that starts at `start`, as the pane's scrubbed
      # text counts characters.
      def of(start : Int32, offset : Int32) : Int32
        @line, @byte, @char = start, start, 0 if start != @line || offset < @byte
        run = @bytes[@byte, offset - @byte]
        @char += AsciiBytes.ascii_only?(run) ? run.size : String.new(run).scrub.size
        @byte = offset
        @char
      end

      def past_indent(start : Int32, finish : Int32) : Int32
        while start < finish && @bytes[start] == 0x20
          start += 1
        end
        start
      end

      # The pane drops the carriage returns that end a line.
      def text_end(start : Int32, finish : Int32) : Int32
        while finish > start && @bytes[finish - 1] == 0x0d
          finish -= 1
        end
        finish
      end
    end
  end
end
