require "./screen"
require "./theme"
require "../env"
require "../utf8"
require "../ascii_bytes"
require "termisu"

module Gori::Tui
  # Syntax highlighting for the request/response panes (History detail, Repeater,
  # Intercept). Turns raw HTTP message text into styled spans so every view
  # colours the request line, status line, header names, and structured bodies
  # (JSON / form-encoded / markup) the same way instead of re-implementing it.
  #
  # The cardinal rule: the styled output is always 1:1 in line count with the
  # plain `split('\n')` the views used before, and the concatenation of a line's
  # span texts equals the original line. That keeps scroll bounds and the editor
  # cursor aligned and guarantees no character is ever dropped or duplicated —
  # highlighting is purely a colour overlay on top of the exact same glyphs.
  module Highlight
    # A run of same-styled text within one rendered line.
    record Span, text : String, fg : Color, attr : Attribute = Attribute::None

    # One rendered line: an ordered partition of the source line into spans.
    alias Line = Array(Span)
    alias DecodedRange = {Int32, Int32, Int32} # body line, first character, one-past-last character

    # --- public entry points -------------------------------------------------

    # Highlight a full HTTP message held as separate head/body byte slices (the
    # History detail and Repeater response shapes): styled head, then exactly ONE
    # blank line, then the styled body.
    def self.message(head : Bytes?, body : Bytes?, request : Bool) : Array(Line)
      head_lines = to_lines(head)
      # Drop the trailing "" entries the CRLFCRLF head terminator leaves behind
      # (see `message_windowed`) so the head ends on its last header, not on 1–2
      # blank lines.
      while head_lines.size > 1 && head_lines[-1].empty?
        head_lines.pop
      end
      has_body = !(body.nil? || body.empty?)
      body_lines = has_body ? to_lines(body) : [] of String
      kind = body_kind(content_type_in(head_lines))

      out = [] of Line
      in_headers = true
      head_lines.each_with_index do |raw, i|
        if i == 0
          out << start_line(raw, request)
        elsif raw.empty?
          in_headers = false
          out << blank
        elsif in_headers
          out << header_line(raw)
        else
          out << plain(raw)
        end
      end
      if has_body
        out << blank
        body_lines.each { |bl| out << body_line(bl, kind) }
      end
      out
    end

    # Lazy line store for a (possibly multi-MiB) body. Scans once for LF offsets so
    # open/scroll can index by line number without allocating N String objects up
    # front; individual lines are materialised (scrub + rstrip CR) only when read.
    # Matches `String#split('\n').map(&.rstrip('\r'))` semantics of `to_lines`.
    struct BodyLines
      # Shared empty instance — body-less windowed messages.
      EMPTY = BodyLines.new(Bytes.empty, [] of Int32, nil)

      def self.empty : BodyLines
        EMPTY
      end

      # Build from wire/display bytes without splitting into strings. Empty bytes have no line.
      # `verbatim` gives exactly what splitting them gives: one empty line for empty bytes, and
      # bytes that are not UTF-8 as they are, for a pane whose copy must be the message's own (P7).
      def self.from_bytes(bytes : Bytes, protected_linefeeds : Array(Int32) = [] of Int32, *,
                          verbatim : Bool = false) : BodyLines
        return empty if bytes.empty? && !verbatim
        starts = Array(Int32).new
        starts << 0
        # `Slice#index(byte, offset)` is memchr; the byte-at-a-time loop this replaces ran
        # one iteration per body byte, so opening a 10 MB response walked 10M times in
        # Crystal. Same result, and the scan is now the libc one.
        pos = 0
        protected_i = 0
        while nl = bytes.index(0x0A_u8, pos)
          if protected_i < protected_linefeeds.size && protected_linefeeds[protected_i] == nl
            protected_i += 1
          else
            starts << (nl + 1)
          end
          pos = nl + 1
        end
        new(bytes, starts, nil, verbatim)
      end

      # Wrap an already-split body (Intercept `from_lines_windowed` path).
      def self.from_array(lines : Array(String)) : BodyLines
        return empty if lines.empty?
        new(Bytes.empty, [] of Int32, lines)
      end

      # The last line materialised, shared by every copy of this struct (they share the bytes).
      # ^F and the drill both re-read the line they are on, and on a minified multi-MB body that
      # was a full scrub per access — two thirds of a ^F keystroke.
      private class Memo
        property i = -1
        property line = ""
      end

      def initialize(@bytes : Bytes, @starts : Array(Int32), @lines : Array(String)?, @verbatim : Bool = false)
        @memo = Memo.new
      end

      def size : Int32
        if lines = @lines
          lines.size
        else
          @starts.size
        end
      end

      # The display bytes the lines are cut from (empty when built from an array), for a reader
      # that searched them as one run and has offsets rather than lines.
      getter bytes : Bytes

      # The line holding byte `offset`.
      def line_of(offset : Int32) : Int32
        (@starts.bsearch_index { |start| start > offset } || @starts.size) - 1
      end

      # Where line `i` begins, and where its text ends (before its line feed).
      def bounds(i : Int32) : {Int32, Int32}
        {@starts[i], (i + 1 < @starts.size) ? (@starts[i + 1] - 1) : @bytes.size}
      end

      # The same CR-trimmed slice as [] before UTF-8 repair. Readers can
      # use it directly for ASCII. Array-backed lines have no byte range.
      def line_bytes(i : Int32) : Bytes?
        trimmed_bytes(i) unless @lines
      end

      private def trimmed_bytes(i : Int32) : Bytes
        start, finish = bounds(i)
        # CR cannot be part of a multibyte character. Trim the view before
        # materializing it so a CRLF row only needs one string.
        while finish > start && @bytes[finish - 1] == 0x0d
          finish -= 1
        end
        @bytes[start, finish - start]
      end

      # Same text as joining the materialised lines with LF. A protected
      # LF inside a line stays in place. Repair invalid bytes as [] does.
      def write_text(io : IO) : Nil
        if lines = @lines
          lines.join(io, '\n')
          return
        end
        direct = @verbatim || Utf8.valid?(@bytes)
        if direct && !@bytes.includes?(0x0d_u8)
          io.write(@bytes)
          return
        end
        size.times do |i|
          io << '\n' if i > 0
          direct ? io.write(trimmed_bytes(i)) : io << self[i]
        end
      end

      # Materialise line `i` (0-based). Same scrub/rstrip rules as `to_lines`, unless verbatim.
      def [](i : Int32) : String
        if lines = @lines
          return lines[i]
        end
        return @memo.line if i >= 0 && @memo.i == i
        bytes = trimmed_bytes(i)
        return "" if bytes.empty?
        line = @verbatim ? String.new(bytes) : Utf8.text(bytes)
        @memo.i = i
        @memo.line = line
      end
    end

    # A message split for WINDOWED rendering: the head is small and pre-styled, but
    # the body can be up to the capture cap (many 10k–100k+ lines), so it's returned as
    # lazy `BodyLines` + the body `kind`. The caller styles only the visible window via
    # `body_styled` — opening a huge response never freezes the UI highlighting
    # off-screen lines, and never allocates a String per off-screen line on open.
    # `head` includes the blank head/body separator, so the styled output is
    # `head ++ body.map { body_styled }` — identical to `message`.
    # `env_tokens` applies the `$KEY` overlay per line, the way `from_lines` applies it to the
    # whole array for a request. It is opt-IN rather than derived from `request`, so the
    # read-only windowed callers that never had the overlay keep rendering exactly as they do.
    record Windowed, head : Array(Line), body : BodyLines, kind : Symbol,
      env_tokens : Bool = false, literal : Set(String)? = nil,
      decoded_ranges : Array(DecodedRange) = [] of DecodedRange,
      fences : Array(Int32)? = nil do
      def total : Int32
        head.size + body.size
      end

      # The styled line at absolute index `i` (head pre-styled, body styled lazily).
      def line_at(i : Int32) : Line
        if i < head.size
          line = head[i]
        else
          body_i = i - head.size
          line = if marks = fences
                   Highlight.markdown_styled(body[body_i], marks, body_i)
                 else
                   Highlight.body_styled(body[body_i], kind)
                 end
          ranges = Highlight.decoded_ranges_for(decoded_ranges, body_i)
          line = Highlight.emphasize(line, ranges) unless ranges.empty?
        end
        env_tokens ? Highlight.with_env_tokens(line, literal) : line
      end

      # The line's own characters, colour dropped — WITHOUT styling it. A body line is already
      # a String in `body`, so `Highlight.plain(line_at(i))` was tokenising it and then throwing
      # every span colour away; the head is pre-styled, so there it is only the join.
      # Mirrors `HistoryView::DetailView#line_text`, and is exact for the same reason: spans
      # partition the line in order and carry no inserted padding, and the `env_tokens` overlay
      # only SPLITS spans — so the concatenation is the source line either way.
      #
      # The seam a pane needs when its only source is styled but it addresses text: ReadPane's
      # caret, selection, search and copy all read this, once per drawn logical line.
      def plain_at(i : Int32) : String
        i < head.size ? Highlight.plain(head[i]) : body[i - head.size]
      end
    end

    # `kind` overrides the content-type-derived styling (used by Pretty when its
    # output is no longer the content-type's language, e.g. GraphQL/JWT → :text).
    def self.message_windowed(head : Bytes?, body : Bytes?, request : Bool, kind : Symbol? = nil,
                              *, decoded_ranges : Array(DecodedRange) = [] of DecodedRange,
                              protected_linefeeds : Array(Int32) = [] of Int32) : Windowed
      head_lines = to_lines(head)
      # A captured head ends with the CRLFCRLF terminator, which `to_lines` turns
      # into trailing "" entries ("…\r\n\r\n" → […, "", ""]). Drop them so the
      # single separator appended below renders as exactly ONE blank line between
      # the head and the body, not the 2–3 the terminator would otherwise leave.
      while head_lines.size > 1 && head_lines[-1].empty?
        head_lines.pop
      end
      has_body = !(body.nil? || body.empty?)
      kind = kind || body_kind(content_type_in(head_lines))
      styled = [] of Line
      in_headers = true
      head_lines.each_with_index do |raw, i|
        if i == 0
          styled << start_line(raw, request)
        elsif raw.empty?
          in_headers = false
          styled << blank
        elsif in_headers
          styled << header_line(raw)
        else
          styled << plain(raw)
        end
      end
      styled << blank if has_body # the head/body separator
      Windowed.new(styled, has_body ? BodyLines.from_bytes(body.not_nil!, protected_linefeeds) : BodyLines.empty, kind,
        decoded_ranges: decoded_ranges)
    end

    # Style a single body line (the public seam for windowed rendering).
    def self.body_styled(raw : String, kind : Symbol) : Line
      body_line(raw, kind)
    end

    # Underline characters produced by on-demand JSON escape decoding. The ranges address the
    # decoded source text, before Screen turns any invisible codepoints into display badges.
    def self.emphasize(line : Line, ranges : Array({Int32, Int32})) : Line
      return line if ranges.empty?
      ordered = ranges.select { |(a, b)| a < b }
      ordered.sort_by!(&.[0])
      return line if ordered.empty?

      out = [] of Span
      range_i = 0
      offset = 0
      line.each do |span|
        text = span.text
        len = text.size
        finish = offset + len
        # Cut through one forward cursor per span: a char-index `text[a...b]` on non-ASCII text
        # walks from the span's start every time, and one decoded escape per range made a line
        # of CJK escapes O(ranges × line) — seconds per frame on a 100 KB body.
        cur = Wrap::Offsets.new(text)
        pos = 0
        while pos < len
          range = ordered[range_i]?
          while range && range[1] <= offset + pos
            range_i += 1
            range = ordered[range_i]?
          end

          if range.nil? || range[0] >= finish
            out << Span.new(pos == 0 ? text : cur.slice(text, pos, len), span.fg, span.attr)
            pos = len
          elsif offset + pos < range[0]
            stop = {range[0] - offset, len}.min
            out << Span.new(cur.slice(text, pos, stop), span.fg, span.attr)
            pos = stop
          else
            stop = {range[1] - offset, len}.min
            out << Span.new(cur.slice(text, pos, stop), Theme.accent, span.attr | Attribute::Underline) if stop > pos
            pos = stop
            range_i += 1 if offset + pos >= range[1]
          end
        end
        offset = finish
      end
      out
    end

    # Decoded ranges are appended in source order. Binary-search their first body line so drawing
    # one visible line does not scan every decoded escape in a multi-megabyte response.
    def self.decoded_ranges_for(ranges : Array(DecodedRange), line_i : Int32) : Array({Int32, Int32})
      low = 0
      high = ranges.size
      while low < high
        middle = (low + high) // 2
        if ranges[middle][0] < line_i
          low = middle + 1
        else
          high = middle
        end
      end

      selected = [] of {Int32, Int32}
      while low < ranges.size && ranges[low][0] == line_i
        range = ranges[low]
        selected << {range[1], range[2]}
        low += 1
      end
      selected
    end

    # Highlight a message held as one combined text blob (Intercept's byte-exact
    # `raw`, and the Repeater/Intercept editors). Splits head from body at the
    # first blank line and stays strictly 1:1 with `text.split('\n')`, so it can
    # back an editable buffer where each styled line must line up with the
    # cursor's line.
    # `literal` names the `$KEY`s the CALLER will not substitute (an evidence buffer's
    # captured tokens); they paint as unknown, because on this buffer that is what they are.
    def self.from_lines(all : Array(String), request : Bool, literal : Set(String)? = nil) : Array(Line)
      sep = all.index("")
      kind = body_kind(content_type_in(all))
      lines = all.map_with_index do |raw, i|
        if i == 0
          start_line(raw, request)
        elsif sep.nil?
          header_line(raw) # no blank line yet → everything after the start line is a header
        elsif i < sep
          header_line(raw)
        elsif i == sep
          blank # the head/body separator
        else
          body_line(raw, kind)
        end
      end
      request ? lines.map { |line| with_env_tokens(line, literal) } : lines
    end

    # Per-character colours for a filter/QL query, so its boolean structure reads apart
    # from the values being matched — `(host:a OR host:b) -method:GET` should show at a
    # glance which words are operators and where the group closes.
    #
    # Classification comes from FilterAst's own lexer, so the colour is a truthful
    # preview of how the query will be PARSED: a lowercase `or`, a quoted "AND", and a
    # `(` sitting inside a value all stay plain, because none of them group anything.
    # Characters no span covers (the whitespace between terms) keep `base`.
    # `seps` must match what the BACKEND behind this bar actually splits on — only QL and the
    # intercept gate implement `~`, so the bars over Probe, Issues and the Repeater sub-tabs pass
    # `SEPS_FIELD` and `title~admin` stays plain there, because that is how it will be matched
    # (as free text). The intercept bar used to pass `SEPS_FIELD` too, from before its backend
    # learned `~`, and painted `host~^api\.` as a plain word while the gate ran it as a regex.
    # `known` is the backend's field vocabulary, asked per separator — see `FilterAst.spans`.
    # Without it an unrecognised `hsot:` renders in the same confident blue as a real field,
    # which is the one visible signal an operator has while typing, and it says the opposite of
    # the truth.
    # `shaped` is what keeps a pasted URL out of the muted colour: `known` alone cannot tell
    # `hsot:acme` (a typo) from `http://acme.test/x` (a token the backend free-texts by design
    # and reports as naming no field), because it never sees the value. See `FilterAst.spans`.
    def self.filter_query(query : String, base : Color = Theme.text,
                          seps : String = FilterAst::SEPS_FIELD_REGEX,
                          known : Proc(String, Char, Bool)? = nil,
                          shaped : Proc(String, Char, String, Bool)? = nil) : Array(Color)
      colors = Array(Color).new(query.size, base)
      FilterAst.spans(query, seps, known, shaped).each do |span|
        fg = case span.kind
             in .operator? then Theme.syn_keyword
             in .paren?    then Theme.syn_keyword
             in .field?    then Theme.syn_header
               # Deliberately the FREE-TEXT colour, not an error red: the token is not broken, it
               # is being read as a plain word — which is precisely what the backend will do with
               # it. Painting it as an error would overstate a `time:12:00` that the operator meant
               # literally, while this just declines to promise a field match.
             in .unknown_field? then Theme.muted
             in .value?         then Theme.text_bright
             in .quote?         then Theme.syn_string
             in .plain?         then base
             end
        (span.start...(span.start + span.size)).each { |i| colors[i] = fg if i < colors.size }
      end
      colors
    end

    # Single-line env overlay (TARGET fields, ENV pane values).
    def self.env_line(raw : String, base_fg : Color = Theme.text, attr : Attribute = Attribute::None) : Line
      with_env_tokens([Span.new(raw, base_fg, attr)])
    end

    def self.with_env_tokens(line : Line, literal : Set(String)? = nil) : Line
      # Check once per line. Keep an independent array, even when every
      # span passes through unchanged, for callers that edit the result.
      prefix = Settings.env_prefix
      return line.dup if prefix.empty? || line.none?(&.text.includes?(prefix))
      spans = Line.new(line.size)
      line.each do |span|
        if span.text.includes?(prefix)
          append_env_spans(spans, span, prefix, literal)
        else
          spans << span
        end
      end
      spans
    end

    private def self.append_env_spans(spans : Line, span : Span, prefix : String, literal : Set(String)?) : Nil
      text, base_fg, attr = span.text, span.fg, span.attr
      # `regions` and not `token_regions`: the NAMESPACE is what decides which table answered
      # `known`, and it is also the half the literal set has to be asked about. The 3-tuple
      # projection drops it, so this read the name out of the painted text with a `plen` slice
      # — which under the namespaced grammar sliced `ENV.HOST` and matched nothing.
      regions = Env.regions(text, prefix)
      if regions.empty?
        spans << span
        return
      end
      pos = 0
      cur = Wrap::Offsets.new(text) # one forward walk for every cut — see `emphasize`
      regions.each do |r|
        spans << Span.new(cur.slice(text, pos, r.start), base_fg, attr) if r.start > pos
        # A name the caller ships literally is not resolvable ON THIS BUFFER, whatever the
        # global var table says — paint what the wire will carry, not what it could have.
        # Keyed QUALIFIED when the token names a namespace, so an evidence `$ENV.id` cannot be
        # dimmed by a literal `$BIND.id` the same buffer carried.
        known = r.known
        if known && literal
          ns = r.ns
          known = false if literal.includes?(ns ? Env.qualify(ns, r.name) : r.name)
        end
        spans << Span.new(cur.slice(text, r.start, r.stop), known ? Theme.env_known : Theme.env_unknown, known ? attr : (attr | Attribute::Italic))
        pos = r.stop
      end
      spans << Span.new(cur.slice(text, pos, text.size), base_fg, attr) if pos < text.size
    end

    # Windowed variant of `from_lines` for a combined-text message (Intercept's
    # held bytes): the head (start line + headers + the blank separator) is styled
    # eagerly, the body kept RAW + styled per visible line — so a multi-MiB held
    # body doesn't freeze the UI on selection.
    def self.from_lines_windowed(all : Array(String), request : Bool,
                                 env_tokens : Bool = false, literal : Set(String)? = nil) : Windowed
      sep = all.index("") || return Windowed.new(text_head(all, request), BodyLines.empty,
        body_kind(content_type_in(all)), env_tokens, literal)
      Windowed.new(text_head(all[0..sep], request), BodyLines.from_array(all[(sep + 1)..]),
        body_kind(content_type_in(all)), env_tokens, literal)
    end

    # `from_lines_windowed` over the message's bytes. The body stays bytes, and a line of it is
    # cut out when it is drawn. Nothing is scrubbed: the pane's copy is the held message's bytes.
    def self.from_bytes_windowed(raw : Bytes, request : Bool) : Windowed
      head = [] of String
      pos = 0
      nl = nil.as(Int32?)
      loop do
        nl = raw.index(0x0A_u8, pos)
        head << String.new(raw[pos...(nl || raw.size)]).rstrip('\r')
        break if nl.nil? || head.last.empty?
        pos = nl + 1
      end
      body = nl ? BodyLines.from_bytes(raw[(nl + 1)..], verbatim: true) : BodyLines.empty
      Windowed.new(text_head(head, request), body, body_kind(content_type_in(head)))
    end

    # The start line, the headers and the blank line that ends them, styled.
    private def self.text_head(lines : Array(String), request : Bool) : Array(Line)
      lines.map_with_index { |raw, i| i == 0 ? start_line(raw, request) : (raw.empty? ? blank : header_line(raw)) }
    end

    # --- Markdown (Notes / Project description) ------------------------------
    # Colour-overlay highlighting for prose notes. The markdown SYNTAX stays
    # visible (markers are coloured, not hidden/rendered) and the output is strictly
    # 1:1 with the input lines + span texts, so the editable buffer's cursor stays
    # aligned. Fenced code blocks (``` / ~~~) are tracked across lines.
    #
    # Only the fences reach past their own line, so the window carries where they are and
    # styles the rest a visible line at a time.
    def self.markdown_windowed(all : Array(String)) : Windowed
      fences = [] of Int32
      all.each_with_index { |raw, i| fences << i if md_fence?(raw) }
      Windowed.new([] of Line, BodyLines.from_array(all), :markdown, fences: fences)
    end

    # Line `i` of a note whose fence lines are `fences`, ascending. An odd number of them above
    # it means the line sits inside a block.
    def self.markdown_styled(raw : String, fences : Array(Int32), i : Int32) : Line
      above = fences.bsearch_index { |f| f >= i } || fences.size
      if fences[above]? == i
        raw.empty? ? Line.new : [Span.new(raw, Theme.syn_number)]
      elsif above.odd?
        raw.empty? ? Line.new : [Span.new(raw, Theme.syn_string)]
      else
        md_line(raw)
      end
    end

    # Runs over every line of a note after each edit, so the byte that rules out nearly all of
    # them is read before anything is stripped.
    private def self.md_fence?(raw : String) : Bool
      first = raw.to_slice[0]?
      return false if first.nil? || (first.in?(0x21_u8..0x7f_u8) && first != 0x60_u8 && first != 0x7e_u8)
      t = raw.lstrip
      t.starts_with?("```") || t.starts_with?("~~~")
    end

    # One non-fence markdown line → styled spans (block-level dispatch, then inline).
    private def self.md_line(raw : String) : Line
      return Line.new if raw.empty?
      return plain(raw) if raw.bytesize > MAX_HL_LINE
      t = raw.lstrip
      indent = raw.bytesize - t.bytesize
      return [Span.new(raw, Theme.text_bright, Attribute::Bold)] if md_heading?(t)  # # .. ######
      return [Span.new(raw, Theme.muted, Attribute::Italic)] if t.starts_with?('>') # blockquote
      return [Span.new(raw, Theme.muted)] if md_hr?(t)                              # --- *** ___
      if (m = md_list_marker(t)) > 0
        cut = indent + m
        return [Span.new(raw.byte_slice(0, cut), Theme.accent)] + md_inline(raw.byte_slice(cut), Theme.text)
      end
      md_inline(raw, Theme.text)
    end

    private def self.md_heading?(t : String) : Bool
      b = t.to_slice
      h = 0
      while h < 7 && b[h]? == 0x23_u8 # '#'
        h += 1
      end
      1 <= h <= 6 && (h == b.size || b[h] == 0x20_u8)
    end

    # Leading list marker length within `t` (lstripped), incl. the trailing space:
    # "- "/"* "/"+ " → 2, "12. " → 4. 0 when the line isn't a list item.
    private def self.md_list_marker(t : String) : Int32
      return 2 if t.starts_with?("- ") || t.starts_with?("* ") || t.starts_with?("+ ")
      b = t.to_slice
      d = 0
      while (x = b[d]?) && ascii_digit?(x)
        d += 1
      end
      d > 0 && b[d]? == 0x2e_u8 && b[d + 1]? == 0x20_u8 ? d + 2 : 0
    end

    private def self.md_hr?(t : String) : Bool
      # The caller has stripped leading whitespace. Only a rule marker
      # can start a rule, so ordinary prose needs no further scans.
      marker = t.to_slice[0]?
      return false unless marker.in?(0x2d, 0x2a, 0x5f)
      count = 0
      t.rstrip.each_byte do |b|
        next if b == 0x20
        return false unless b == marker
        count += 1
      end
      count >= 3
    end

    # Where a marker next closes, for callers that ask from ever later offsets. The answer is
    # kept: a line of openers that share one distant closer, or have none, would otherwise be
    # read to its end once per opener.
    private struct Closer
      def initialize(@text : String, @marker : String)
        @at = 0.as(Int32?)
        @asked = false
      end

      def from(offset : Int32) : Int32?
        at = @at
        return at if @asked && (at.nil? || at >= offset)
        @asked = true
        @at = offset > @text.bytesize ? nil : @text.byte_index(@marker, offset)
      end
    end

    # Inline spans for one line's text: bold **, italic *, code `, strike ~~, links
    # [t](u). Every byte is emitted exactly once (1:1). Markers kept visible (coloured),
    # not stripped. `_` is intentionally NOT emphasis (avoids snake_case false positives).
    #
    # By BYTE offset: every marker is ASCII, and `text[i]` walks a line that is not from its
    # start, so 240 KB on one line held the UI, and the proxy with it, for a minute.
    private def self.md_inline(text : String, base : Color) : Line
      spans = Line.new
      b = text.to_slice
      n = b.size
      tick, bold, star = Closer.new(text, "`"), Closer.new(text, "**"), Closer.new(text, "*")
      strike, bracket, paren = Closer.new(text, "~~"), Closer.new(text, "]"), Closer.new(text, ")")
      run = 0
      i = 0
      while i < n
        # Only backtick, star, tilde and opening bracket start inline markup.
        i = AsciiBytes.index_any(b, i, 0x60_u8, 0x2a_u8, 0x7e_u8, 0x5b_u8)
        break if i == n
        e = -1
        col = base
        at = Attribute::None
        following = b[i + 1]?
        case b.unsafe_fetch(i)
        when 0x60_u8 # '`'
          if j = tick.from(i + 1)
            e = j + 1
            col = Theme.syn_string
          end
        when 0x2a_u8 # '*'
          if following == 0x2a_u8
            if k = bold.from(i + 2)
              e = k + 2
              at = Attribute::Bold
            end
          elsif following && following != 0x20_u8 && (k = star.from(i + 1))
            e = k + 1
            at = Attribute::Italic
          end
        when 0x7e_u8 # '~'
          if following == 0x7e_u8 && (k = strike.from(i + 2))
            e = k + 2
            col = Theme.muted
            at = Attribute::Strikethrough
          end
        when 0x5b_u8 # '['
          if (rb = bracket.from(i + 1)) && b[rb + 1]? == 0x28_u8 && (rp = paren.from(rb + 2))
            e = rp + 1
            col = Theme.syn_header
            at = Attribute::Underline
          end
        end
        if e > i
          spans << Span.new(text.byte_slice(run, i - run), base) if i > run
          spans << Span.new(text.byte_slice(i, e - i), col, at)
          run = i = e
        else
          i += 1
        end
      end
      spans << Span.new(text.byte_slice(run), base) if n > run
      spans
    end

    # Draw a styled line at (x, y), clipped to `width` columns (default: to the
    # right edge). Truncation matches `Screen#fit` glyph-for-glyph and in the
    # returned x, so toggling highlighting never shifts a cell: wider-than-1
    # overflow keeps `limit - 1` glyphs plus a trailing ellipsis, while a 1-wide
    # slot shows the first glyph alone (an ellipsis there would hide all real
    # content — exactly Screen#fit's `w == 1` special case). Returns the x just
    # past the drawn text.
    #
    # Verbatim, so a classic console does not rewrite the payload. Styled text
    # is captured or edited bytes; chrome stays on the substituting path.
    def self.draw(screen : Screen, x : Int32, y : Int32, line : Line,
                  bg : Color = Theme.bg, width : Int32? = nil, *, start_col : Int32 = 0) : Int32
      screen.verbatim { draw_cells(screen, x, y, line, bg, width, start_col) }
    end

    private def self.draw_cells(screen : Screen, x : Int32, y : Int32, line : Line,
                                bg : Color, width : Int32?, start_col : Int32) : Int32
      limit = {width || screen.width - x, screen.width - x}.min
      return x if limit <= 0
      col = 0
      each_visible_glyph(line, start_col, limit) do |glyph, style, cols, more|
        # One glyph of lookahead distinguishes an exact fit from a line
        # needing an ellipsis. A single column retains a narrow first glyph.
        if col + cols > limit || (limit > 1 && col + cols == limit && more)
          if limit == 1
            screen.cell(x, y, '…', style.fg, bg, style.attr)
          else
            screen.cell(x + col, y, '…', Theme.muted, bg)
          end
          return x + col + 1
        end
        screen.cell(x + col, y, glyph, style.fg, bg, style.attr)
        col += cols
        break if col == limit
      end
      x + col
    end

    # Equivalent to drawing slice_left(line, skip), without copying
    # the entire remaining string on every horizontal scroll. The extra
    # byte checked by printable_prefix? rules out a combining mark at the cut.
    private def self.each_visible_glyph(line : Line, skip : Int32, limit : Int32, &) : Nil
      if skip == 0 && line.size == 1 && Screen.printable_prefix?(line[0].text, limit)
        span = line[0]
        bytes = span.text.to_slice
        Math.min(bytes.size, limit).times do |i|
          yield bytes[i].unsafe_chr, span, 1, i + 1 < bytes.size
        end
        return
      end
      start_byte = 0
      if skip > 0 && line.size == 1 && Screen.printable_prefix?(line[0].text, skip)
        start_byte = Math.min(skip, line[0].text.bytesize)
        skip = 0
      end
      each_glyph(line, start_byte) do |glyph, style, next_span, _|
        cols = glyph_cols(glyph)
        more = next_span < line.size
        if skip > 0
          skip -= cols
          # The left edge crossed a wide glyph or control badge.
          (-skip).times { |i| yield ' ', style, 1, more || i + 1 < -skip } if skip < 0
        else
          yield glyph, style, cols, more
        end
      end
    end

    private def self.glyph_cols(glyph : Char | String) : Int32
      return 1 if glyph.is_a?(Char) && ' ' <= glyph <= '~'
      Screen.grapheme_cols(glyph)
    end

    # A colour change can fall anywhere inside a cluster. Carry the same
    # Unicode break state as String#each_grapheme across span boundaries,
    # without joining or measuring an entire long line to draw its prefix.
    # Yield the first character's style and the next cluster's source
    # position (span, byte offset). Only compound glyphs need a builder.
    private def self.each_glyph(line : Line, start_byte : Int32 = 0, &) : Nil
      state = previous = String::Grapheme::Property::Start
      first = '\0'
      owner = -1
      cluster = nil.as(String::Builder?)
      size = 1
      line.each_with_index do |span, index|
        reader = Char::Reader.new(span.text, index == 0 ? start_byte : 0)
        while reader.has_next?
          ch = reader.current_char
          prop = ' ' <= ch <= '~' ? String::Grapheme::Property::Any : String::Grapheme::Property.from(ch)
          boundary, state = String::Grapheme.break?(previous, prop, state)
          if boundary
            yield cluster.try(&.to_s) || first, line[owner], index, reader.pos if owner >= 0
            first = ch
            owner = index
            cluster = nil
            size = 1
          elsif (size += 1) <= UnicodeReveal::SCREEN_MAX
            cluster ||= String::Builder.new << first
            cluster << ch
          end
          previous = prop
          reader.next_char
        end
      end
      yield cluster.try(&.to_s) || first, line[owner], line.size, 0 if owner >= 0
    end

    # Keep the surviving runs intact. A cut through a wide glyph or a
    # badge leaves blanks in the style that owned the displaced glyph.
    def self.slice_left(line : Line, start_col : Int32) : Line
      return line if start_col <= 0
      # Long unstyled runs can jump straight to the cut. With multiple
      # runs, even a final ASCII letter may join the next run's first mark.
      if line.size == 1 && Screen.printable_prefix?(line[0].text, start_col)
        span = line[0]
        return Line.new if start_col >= span.text.bytesize
        return [Span.new(span.text.byte_slice(start_col), span.fg, span.attr)]
      end
      out = Line.new
      col = 0
      each_glyph(line) do |glyph, style, index, offset|
        col += glyph_cols(glyph)
        next if col < start_col
        out << Span.new(" " * (col - start_col), style.fg, style.attr) if col > start_col
        if offset > 0
          span = line[index]
          out << Span.new(span.text.byte_slice(offset), span.fg, span.attr)
          index += 1
        end
        while index < line.size
          out << line[index]
          index += 1
        end
        break
      end
      out
    end

    # The plain-string counterpart of `slice_left` — same straddling-glyph handling,
    # for the read-only panes that draw raw `String` lines (no syntax overlay) rather
    # than a styled `Line`. Identity when start_col <= 0.
    def self.slice_left_text(s : String, start_col : Int32) : String
      return s if start_col <= 0
      if Screen.printable_prefix?(s, start_col)
        return start_col >= s.bytesize ? "" : s.byte_slice(start_col)
      end
      # Stop at the cut. Measure the display glyph but slice the source,
      # even when a malformed byte joined a preceding Unicode character.
      Screen.each_measured_grapheme(s) do |_, width, offset|
        start_col -= {width, 1}.max
        return s.byte_slice(offset) if start_col == 0
        if start_col < 0
          return String.build(s.bytesize - offset - start_col) do |io|
            io << " " * -start_col
            io.write(s.to_slice[offset..])
          end
        end
      end
      ""
    end

    # Delete the character ranges `ranges` (line-LOCAL char offsets, each `[a, b)`
    # within `[0, line-char-count]`, sorted ascending and non-overlapping) from a
    # styled line, keeping every surviving character's exact styling. The result's
    # span texts concatenate to the source line with those ranges removed — the
    # concealment counterpart to the module's 1:1 invariant. Used by TextArea to hide
    # the `¦chain` segment of a §…§ marker inline while the chain stays in the editable
    # buffer. Identity when `ranges` is empty (the hot path for every other line).
    def self.conceal(line : Line, ranges : Array({Int32, Int32})) : Line
      return line if ranges.empty?
      out = Line.new
      off = 0 # char offset of the current span's first char within the whole line
      line.each do |span|
        t = span.text
        len = t.size
        pos = 0                    # local index of the next unemitted char in `t`
        cur = Wrap::Offsets.new(t) # one forward walk for every cut — see `emphasize`
        ranges.each do |(a, b)|
          la = a - off
          lb = b - off
          next if lb <= pos || la >= len # range fully behind the cursor / after this span
          la = {la, pos}.max
          lb = {lb, len}.min
          next if la >= lb
          out << Span.new(cur.slice(t, pos, la), span.fg, span.attr) if la > pos
          pos = lb
        end
        out << Span.new(pos == 0 ? t : cur.slice(t, pos, len), span.fg, span.attr) if pos < len
        off += len
      end
      out
    end

    # A single wrapped JSON line can have thousands of spans. Keep the
    # end offsets of one immutable line so later rows can seek to a span.
    class SpanIndex
      getter line : Line
      @ends : Array(Int32)

      def initialize(@line)
        offset = 0
        @ends = @line.map { |span| offset += span.text.size }
      end

      def start_at(a : Int32) : {Int32, Int32}
        first = @ends.bsearch_index { |last| last > a } || @ends.size
        {first, first.zero? ? 0 : @ends[first - 1]}
      end
    end

    # The styled `[a, b)` CHARACTER slice of a line, keeping every surviving character's
    # exact styling — the soft-wrap counterpart of `conceal`, and the same 1:1 invariant:
    # the result's span texts concatenate to `line`'s text over that range, no more and no
    # less. One visual row of a wrapped logical line is exactly this slice.
    #
    # Char offsets, not display columns, and that is deliberate: `Wrap::Layout` decides
    # where the break falls by walking CLUSTERS and hands back char indices, so slicing by
    # column here would re-derive the break with a second measure — the drift this codebase
    # keeps paying for. Because the break is always a cluster boundary, no span can be cut
    # mid-cluster and no straddling-glyph padding is needed (unlike `slice_left`, which cuts
    # at an arbitrary caller-supplied column).
    def self.slice_chars(line : Line, a : Int32, b : Int32, *, index : SpanIndex? = nil) : Line
      # Identity when the slice covers the whole line — the common case for every
      # unwrapped line, and it must not allocate a copy per row per frame. O(spans), and
      # deliberately NOT "materialise the plain text and compare lengths": that would
      # rebuild a multi-MB body line on the hot render path.
      return line if a <= 0 && b >= line.sum(&.text.size)
      sliced = Line.new
      return sliced if a >= b
      first, off = index && index.line.same?(line) ? index.start_at(a) : {0, 0}
      (first...line.size).each do |i|
        span = line[i]
        t = span.text
        len = t.size
        if off + len <= a # span entirely before the slice
          off += len
          next
        end
        break if off >= b # span entirely after it — spans are ordered, so we're done
        la = {a - off, 0}.max
        lb = {b - off, len}.min
        sliced << Span.new(la == 0 && lb == len ? t : cut(t, la, lb), span.fg, span.attr) if la < lb
        off += len
      end
      sliced
    end

    # `text[a...b]` for a row of a wrapped line, without counting from the first character: 44
    # rows near the end of one long line counted the whole line 44 times a frame.
    def self.cut(text : String, a : Int32, b : Int32) : String
      return text if a <= 0 && b >= text.size
      return text[a...b] if text.bytesize < CharSeek::MIN_BYTES || text.single_byte_optimizable?
      from = Screen.byte_offset(text, a)
      text.byte_slice(from, Screen.byte_offset(text, {b, text.size}.min) - from)
    end

    # The styled line's own characters, colour dropped. The bridge for a pane whose ONLY source
    # is styled — the windowed message views (`Windowed#line_at` returns a `Line`) — into
    # anything that addresses text: `ReadPane`'s caret and selection, a copy, a search. Spans
    # partition the line in order and carry no inserted padding, so this is the exact string the
    # draw put on screen.
    def self.plain(line : Line) : String
      return line[0].text if line.size == 1
      return "" if line.empty?
      String.build(line.sum(&.text.bytesize)) { |io| line.each { |span| io << span.text } }
    end

    # --- line builders -------------------------------------------------------

    private def self.start_line(raw : String, request : Bool) : Line
      request ? request_line(raw) : status_line(raw)
    end

    # `METHOD target HTTP/x.x` — method coloured by verb, the target broken into
    # path + query (see `target_spans`), the version muted. Spaces are preserved
    # verbatim as their own muted spans so the partition is exact regardless of odd
    # spacing.
    private def self.request_line(raw : String) : Line
      first = raw.index(' ')
      return [Span.new(raw, Theme.method_color(raw), Attribute::Bold)] unless first
      method = raw[0...first]
      spans = [Span.new(method, Theme.method_color(method), Attribute::Bold)]
      last = raw.rindex(' ')
      if last && last > first
        spans << Span.new(raw[first...first + 1], Theme.muted) # space
        target_spans(raw[first + 1...last]).each { |s| spans << s }
        spans << Span.new(raw[last...last + 1], Theme.muted) # space
        spans << Span.new(raw[last + 1..], Theme.muted)      # version
      else
        spans << Span.new(raw[first...first + 1], Theme.muted) # space
        target_spans(raw[first + 1..]).each { |s| spans << s }
      end
      spans
    end

    # Break a request target into `path[?query][#fragment]`: the path (incl. any
    # absolute-form `scheme://host`) stays bright; `?`/`#` and the query's `&`/`=`
    # mute; query keys accent (syn_header), values body text — reusing `form_line`.
    # Byte/index-based so the spans still concatenate to the exact target. Identity
    # (one bright span) when there's no query string — the common case.
    private def self.target_spans(t : String) : Line
      qi = t.index('?')
      return [Span.new(t, Theme.text_bright)] unless qi
      spans = [] of Span
      spans << Span.new(t[0...qi], Theme.text_bright) if qi > 0 # path
      spans << Span.new("?", Theme.muted)
      fi = t.index('#', qi + 1)
      query = fi ? t[(qi + 1)...fi] : t[(qi + 1)..]
      form_line(query).each { |s| spans << s } unless query.empty?
      spans << Span.new(t[fi..], Theme.muted) if fi # '#fragment'
      spans
    end

    # `HTTP/x.x CODE reason` — version muted, code coloured by status class,
    # reason in body text.
    private def self.status_line(raw : String) : Line
      first = raw.index(' ')
      return [Span.new(raw, Theme.muted)] unless first
      spans = [Span.new(raw[0...first], Theme.muted)]
      spans << Span.new(raw[first...first + 1], Theme.muted) # space
      second = raw.index(' ', first + 1)
      if second
        code = raw[first + 1...second]
        spans << Span.new(code, Theme.status_color(code.to_i?), Attribute::Bold)
        spans << Span.new(raw[second...second + 1], Theme.muted) # space
        spans << Span.new(raw[second + 1..], Theme.text)         # reason
      else
        code = raw[first + 1..]
        spans << Span.new(code, Theme.status_color(code.to_i?), Attribute::Bold)
      end
      spans
    end

    # `Name: value` — field name accented, the colon muted, the value tokenised by
    # `header_value_spans`. The first colon is the separator (values may themselves
    # contain ':').
    private def self.header_line(raw : String) : Line
      colon = raw.index(':')
      return plain(raw) unless colon
      spans = [Span.new(raw[0...colon], Theme.syn_header)]
      spans << Span.new(raw[colon...colon + 1], Theme.muted) # ":"
      rest = raw[colon + 1..]
      unless rest.empty?
        header_value_spans(raw[0...colon].downcase, rest).each { |s| spans << s }
      end
      spans
    end

    # Well-known Set-Cookie attribute names (lowercased) — coloured as keywords so the
    # cookie's own name/value pairs stand out from the flags that follow.
    COOKIE_ATTRS = %w[path domain expires max-age samesite secure httponly partitioned priority]

    # Colour a header value by header name: cookies and auth get dedicated tokenisers,
    # everything else a light param lexer. `v` keeps the leading space after the colon
    # so the spans concatenate back to the exact value. Guarded against a pathological
    # multi-KB header the same way body lines are.
    private def self.header_value_spans(name_lc : String, v : String) : Line
      return [Span.new(v, Theme.text)] if v.bytesize > MAX_HL_LINE
      case name_lc
      when "cookie", "set-cookie"                 then cookie_value_spans(v)
      when "authorization", "proxy-authorization" then auth_value_spans(v)
      else                                             generic_value_spans(v)
      end
    end

    # `scheme credential` (Bearer …, Basic …, Digest …): the scheme keyword-coloured,
    # the credential as a string. Leading whitespace kept as its own muted span.
    private def self.auth_value_spans(v : String) : Line
      b = v.to_slice
      n = b.size
      i = 0
      while i < n && b.unsafe_fetch(i) == 0x20_u8
        i += 1
      end
      return [Span.new(v, Theme.text)] if i >= n
      s0 = i
      while i < n && b.unsafe_fetch(i) != 0x20_u8
        i += 1
      end
      spans = [] of Span
      spans << Span.new(v.byte_slice(0, s0), Theme.muted) if s0 > 0  # leading space(s)
      spans << Span.new(v.byte_slice(s0, i - s0), Theme.syn_keyword) # scheme
      spans << Span.new(v.byte_slice(i), Theme.syn_string) if i < n  # space + credential
      spans
    end

    # `name=value; name=value; Attr` (Cookie / Set-Cookie): names accented, values
    # body text, `=`/`;` muted, known Set-Cookie attributes keyword-coloured.
    private def self.cookie_value_spans(v : String) : Line
      spans = [] of Span
      b = v.to_slice
      n = b.size
      i = 0
      expect_name = true
      while i < n
        c = b.unsafe_fetch(i)
        if c == 0x3b_u8 # ';'
          spans << Span.new(v.byte_slice(i, 1), Theme.muted)
          i += 1
          expect_name = true
        elsif c == 0x3d_u8 # '='
          spans << Span.new(v.byte_slice(i, 1), Theme.muted)
          i += 1
          expect_name = false
        else
          start = i
          while i < n && b.unsafe_fetch(i) != 0x3b_u8 && b.unsafe_fetch(i) != 0x3d_u8
            i += 1
          end
          tok = v.byte_slice(start, i - start)
          color = if expect_name
                    COOKIE_ATTRS.includes?(tok.strip.downcase) ? Theme.syn_keyword : Theme.syn_header
                  else
                    Theme.text
                  end
          spans << Span.new(tok, color)
        end
      end
      spans
    end

    # Generic header value: a single plain span when there's no structure (Host, Date,
    # User-Agent, …), else a light param lexer — quoted strings syn_string, param keys
    # (a token immediately before '=') syn_header, `=`/`;`/`,` muted, the rest body text.
    # Bare numbers/dates are intentionally NOT highlighted (too noisy across headers).
    private def self.generic_value_spans(v : String) : Line
      return [Span.new(v, Theme.text)] unless v.includes?('=') || v.includes?('"')
      spans = [] of Span
      b = v.to_slice
      n = b.size
      i = 0
      while i < n
        c = b.unsafe_fetch(i)
        if c == 0x22_u8 # '"' — quoted string (to the next quote or EOL)
          start = i
          i += 1
          while i < n
            d = b.unsafe_fetch(i)
            i += 1
            break if d == 0x22_u8
          end
          spans << Span.new(v.byte_slice(start, {i, n}.min - start), Theme.syn_string)
        elsif c == 0x3d_u8 || c == 0x3b_u8 || c == 0x2c_u8 # '=' ';' ','
          spans << Span.new(v.byte_slice(i, 1), Theme.muted)
          i += 1
        else
          start = i
          while i < n
            d = b.unsafe_fetch(i)
            break if d == 0x22_u8 || d == 0x3d_u8 || d == 0x3b_u8 || d == 0x2c_u8
            i += 1
          end
          key = i < n && b.unsafe_fetch(i) == 0x3d_u8 # a token right before '=' is a param key
          spans << Span.new(v.byte_slice(start, i - start), key ? Theme.syn_header : Theme.text)
        end
      end
      spans
    end

    # --- body dispatch -------------------------------------------------------

    # Per-line ceiling for structured highlighting. The json/form/markup
    # tokenizers do `raw.chars` (materializing the whole line as an Array(Char)),
    # so a single very long line — e.g. a minified multi-MB JSON/HTML body that
    # decodes to ONE line — would freeze the UI fiber for seconds and spike memory.
    # Above this, fall back to a single plain span (line count is unchanged, so the
    # styled/plain 1:1 invariant the views rely on still holds).
    MAX_HL_LINE = 64 * 1024

    private def self.body_line(raw : String, kind : Symbol) : Line
      return blank if raw.empty?
      return plain(raw) if raw.bytesize > MAX_HL_LINE
      case kind
      when :json       then json_line(raw)
      when :form       then form_line(raw)
      when :xml, :html then markup_line(raw)
      when :graphql    then graphql_line(raw)
      else                  plain(raw)
      end
    end

    # JSON, tokenised per line (valid JSON never splits a string across a raw
    # newline, so a line-local pass is sufficient for both pretty and minified
    # bodies). Object keys (a string immediately followed by ':') are accented
    # distinctly from string values.
    # Byte-scanned (not `raw.chars`): all token boundaries are ASCII bytes, and every UTF-8
    # multibyte byte is ≥0x80 (never a boundary byte), so it falls into the text/value/else
    # runs exactly as a non-ASCII Char did — output is byte-identical, spans still concat to
    # the exact line (a cut only ever lands on an ASCII byte = a char boundary, so byte_slice
    # never splits a codepoint). Removes the per-line Array(Char) + the per-span sub-array+join.
    private def self.json_line(raw : String) : Line
      spans = [] of Span
      b = raw.to_slice # view over the UTF-8 bytes, no copy
      n = b.size
      # JSONC line comment: a line whose first non-space bytes are `//` is a comment
      # (the JWT decoder emits `// header` / `// payload` markers around JSON segments).
      # Real JSON never starts a line with `//`, so this is safe for genuine bodies.
      ws = 0
      while ws < n && ascii_ws?(b.unsafe_fetch(ws))
        ws += 1
      end
      if ws + 1 < n && b.unsafe_fetch(ws) == 0x2f_u8 && b.unsafe_fetch(ws + 1) == 0x2f_u8
        return [Span.new(raw, Theme.syn_comment)]
      end
      i = 0
      while i < n
        c = b.unsafe_fetch(i)
        if c == 0x22_u8 # '"'
          start = i
          i += 1
          while i < n
            d = b.unsafe_fetch(i)
            if d == 0x5c_u8 # backslash: skip the escaped byte
              i += 2
            elsif d == 0x22_u8
              i += 1
              break
            else
              i += 1
            end
          end
          str = raw.byte_slice(start, {i, n}.min - start) # i may overshoot on a trailing '\'
          k = i
          while k < n && ascii_ws?(b.unsafe_fetch(k))
            k += 1
          end
          key = k < n && b.unsafe_fetch(k) == 0x3a_u8 # ':'
          spans << Span.new(str, key ? Theme.syn_header : Theme.syn_string)
        elsif ascii_digit?(c) || (c == 0x2d_u8 && i + 1 < n && ascii_digit?(b.unsafe_fetch(i + 1)))
          start = i
          i += 1
          while i < n && (ascii_digit?(b.unsafe_fetch(i)) || num_cont?(b.unsafe_fetch(i)))
            i += 1
          end
          spans << Span.new(raw.byte_slice(start, i - start), Theme.syn_number)
        elsif ascii_letter?(c)
          start = i
          i += 1
          while i < n && ascii_letter?(b.unsafe_fetch(i))
            i += 1
          end
          word = raw.byte_slice(start, i - start)
          spans << Span.new(word, %w[true false null].includes?(word) ? Theme.syn_literal : Theme.text)
        elsif json_struct?(c)
          spans << Span.new(raw.byte_slice(i, 1), Theme.muted)
          i += 1
        else
          start = i
          i += 1
          while i < n
            d = b.unsafe_fetch(i)
            break if d == 0x22_u8 || ascii_letter?(d) || ascii_digit?(d) || json_struct?(d) ||
                     (d == 0x2d_u8 && i + 1 < n && ascii_digit?(b.unsafe_fetch(i + 1)))
            i += 1
          end
          spans << Span.new(raw.byte_slice(start, i - start), Theme.text)
        end
      end
      spans
    end

    # ASCII byte classifiers (mirror the Char#ascii_* predicates the tokenizers used).
    private def self.ascii_digit?(x : UInt8) : Bool
      x >= 0x30_u8 && x <= 0x39_u8
    end

    private def self.ascii_letter?(x : UInt8) : Bool
      (x >= 0x41_u8 && x <= 0x5a_u8) || (x >= 0x61_u8 && x <= 0x7a_u8)
    end

    # Char#ascii_whitespace?: space or 0x09..0x0d.
    private def self.ascii_ws?(x : UInt8) : Bool
      x == 0x20_u8 || (x >= 0x09_u8 && x <= 0x0d_u8)
    end

    # JSON number continuation: one of `+ - . e E`.
    private def self.num_cont?(x : UInt8) : Bool
      x == 0x2b_u8 || x == 0x2d_u8 || x == 0x2e_u8 || x == 0x65_u8 || x == 0x45_u8
    end

    # JSON structural punctuation: one of `{ } [ ] : ,`.
    private def self.json_struct?(x : UInt8) : Bool
      x == 0x7b_u8 || x == 0x7d_u8 || x == 0x5b_u8 || x == 0x5d_u8 || x == 0x3a_u8 || x == 0x2c_u8
    end

    # GraphQL operation keywords (styled distinctly from `true`/`false`/`null` literals).
    GRAPHQL_KEYWORDS = %w[query mutation subscription fragment on]

    # GraphQL query language (the Pretty/decoded display form): `#` comments, operation
    # keywords, `$variables`, `@directives`, strings, numbers, and field/type names (an
    # identifier immediately before `:` / `(` / `{`). Byte-scanned and line-local like
    # the other body tokenizers, so the spans concatenate back to the exact line.
    private def self.graphql_line(raw : String) : Line
      spans = [] of Span
      b = raw.to_slice
      n = b.size
      i = 0
      while i < n
        c = b.unsafe_fetch(i)
        if c == 0x23_u8 # '#' — comment to end of line
          spans << Span.new(raw.byte_slice(i, n - i), Theme.syn_comment)
          i = n
        elsif c == 0x22_u8 # '"' — string (to the next unescaped quote or EOL)
          start = i
          i += 1
          while i < n
            d = b.unsafe_fetch(i)
            if d == 0x5c_u8
              i += 2
            elsif d == 0x22_u8
              i += 1
              break
            else
              i += 1
            end
          end
          spans << Span.new(raw.byte_slice(start, {i, n}.min - start), Theme.syn_string)
        elsif c == 0x24_u8 # '$' — variable
          start = i
          i += 1
          while i < n && gql_name?(b.unsafe_fetch(i))
            i += 1
          end
          spans << Span.new(raw.byte_slice(start, i - start), Theme.syn_literal)
        elsif c == 0x40_u8 # '@' — directive
          start = i
          i += 1
          while i < n && gql_name?(b.unsafe_fetch(i))
            i += 1
          end
          spans << Span.new(raw.byte_slice(start, i - start), Theme.syn_keyword)
        elsif ascii_digit?(c) || (c == 0x2d_u8 && i + 1 < n && ascii_digit?(b.unsafe_fetch(i + 1)))
          start = i
          i += 1
          while i < n && (ascii_digit?(b.unsafe_fetch(i)) || num_cont?(b.unsafe_fetch(i)))
            i += 1
          end
          spans << Span.new(raw.byte_slice(start, i - start), Theme.syn_number)
        elsif gql_name_start?(c)
          start = i
          i += 1
          while i < n && gql_name?(b.unsafe_fetch(i))
            i += 1
          end
          word = raw.byte_slice(start, i - start)
          k = i
          while k < n && ascii_ws?(b.unsafe_fetch(k))
            k += 1
          end
          nxt = k < n ? b.unsafe_fetch(k) : 0_u8
          color = if GRAPHQL_KEYWORDS.includes?(word)
                    Theme.syn_keyword
                  elsif word == "true" || word == "false" || word == "null"
                    Theme.syn_literal
                  elsif nxt == 0x3a_u8 || nxt == 0x28_u8 || nxt == 0x7b_u8 # ':' '(' '{' → field/arg/type
                    Theme.syn_header
                  else
                    Theme.text
                  end
          spans << Span.new(word, color)
        elsif gql_punct?(c)
          spans << Span.new(raw.byte_slice(i, 1), Theme.muted)
          i += 1
        else
          start = i
          i += 1
          while i < n
            d = b.unsafe_fetch(i)
            break if d == 0x23_u8 || d == 0x22_u8 || d == 0x24_u8 || d == 0x40_u8 ||
                     gql_name_start?(d) || ascii_digit?(d) || gql_punct?(d) ||
                     (d == 0x2d_u8 && i + 1 < n && ascii_digit?(b.unsafe_fetch(i + 1)))
            i += 1
          end
          spans << Span.new(raw.byte_slice(start, i - start), Theme.text)
        end
      end
      spans
    end

    # GraphQL name start byte: ASCII letter or `_`.
    private def self.gql_name_start?(x : UInt8) : Bool
      ascii_letter?(x) || x == 0x5f_u8
    end

    # GraphQL name continuation byte: letter, digit, or `_`.
    private def self.gql_name?(x : UInt8) : Bool
      ascii_letter?(x) || ascii_digit?(x) || x == 0x5f_u8
    end

    # GraphQL punctuation: one of `{ } ( ) [ ] : ! = , |`.
    private def self.gql_punct?(x : UInt8) : Bool
      x == 0x7b_u8 || x == 0x7d_u8 || x == 0x28_u8 || x == 0x29_u8 ||
        x == 0x5b_u8 || x == 0x5d_u8 || x == 0x3a_u8 || x == 0x21_u8 ||
        x == 0x3d_u8 || x == 0x2c_u8 || x == 0x7c_u8
    end

    # `application/x-www-form-urlencoded` — keys accented, `=`/`&` muted, values
    # in body text.
    private def self.form_line(raw : String) : Line
      spans = [] of Span
      b = raw.to_slice
      n = b.size
      i = 0
      expect_key = true
      while i < n
        c = b.unsafe_fetch(i)
        if c == 0x26_u8 # '&'
          spans << Span.new(raw.byte_slice(i, 1), Theme.muted)
          i += 1
          expect_key = true
        elsif c == 0x3d_u8 # '='
          spans << Span.new(raw.byte_slice(i, 1), Theme.muted)
          i += 1
          expect_key = false
        else
          start = i
          while i < n && b.unsafe_fetch(i) != 0x26_u8 && b.unsafe_fetch(i) != 0x3d_u8
            i += 1
          end
          spans << Span.new(raw.byte_slice(start, i - start), expect_key ? Theme.syn_header : Theme.text)
        end
      end
      spans
    end

    # HTML/XML — tag delimiters muted, tag names accented, attributes tokenised (see
    # `attr_spans`), text in body colour. `<!-- -->` comments and `<!DOCTYPE>`/`<?xml?>`
    # declarations get their own colours. Line-local: a tag (or comment) split across
    # lines simply isn't recognised on the continuation line (cosmetic only; text is
    # never altered).
    private def self.markup_line(raw : String) : Line
      spans = [] of Span
      b = raw.to_slice
      n = b.size
      i = 0
      while i < n
        if b.unsafe_fetch(i) == 0x3c_u8 # '<'
          # Comment: '<!-- … -->' (line-local — an unterminated comment runs to EOL).
          if i + 3 < n && b.unsafe_fetch(i + 1) == 0x21_u8 && b.unsafe_fetch(i + 2) == 0x2d_u8 && b.unsafe_fetch(i + 3) == 0x2d_u8
            close = find_seq(b, i + 4, n)
            stop = close ? close + 3 : n
            spans << Span.new(raw.byte_slice(i, stop - i), Theme.syn_comment)
            i = stop
            next
          end
          gt = i + 1
          while gt < n && b.unsafe_fetch(gt) != 0x3e_u8 # '>'
            gt += 1
          end
          closed = gt < n # found a '>'
          j = i + 1
          # A declaration ('<!DOCTYPE …') or processing instruction ('<?xml …?>'): the
          # name reads as a keyword; a closing tag keeps the '/' in the delimiter.
          decl = false
          if j < n && (b.unsafe_fetch(j) == 0x21_u8 || b.unsafe_fetch(j) == 0x3f_u8) # '!' or '?'
            decl = true
            j += 1
          elsif j < n && b.unsafe_fetch(j) == 0x2f_u8 # '/' closing tag
            j += 1
          end
          spans << Span.new(raw.byte_slice(i, j - i), Theme.muted) # '<' / '</' / '<!' / '<?'
          name = j
          while name < gt && tag_name?(b.unsafe_fetch(name))
            name += 1
          end
          spans << Span.new(raw.byte_slice(j, name - j), decl ? Theme.syn_keyword : Theme.syn_header) if name > j
          if name < gt
            if decl
              spans << Span.new(raw.byte_slice(name, gt - name), Theme.text)
            else
              attr_spans(raw.byte_slice(name, gt - name)).each { |s| spans << s }
            end
          end
          spans << Span.new(raw.byte_slice(gt, 1), Theme.muted) if closed # '>'
          i = closed ? gt + 1 : gt
        else
          start = i
          i += 1
          while i < n && b.unsafe_fetch(i) != 0x3c_u8
            i += 1
          end
          spans << Span.new(raw.byte_slice(start, i - start), Theme.text)
        end
      end
      spans
    end

    # Byte offset of the first `-->` at or after `from` (comment terminator), or nil.
    private def self.find_seq(b : Bytes, from : Int32, n : Int32) : Int32?
      k = from
      while k + 2 < n
        return k if b.unsafe_fetch(k) == 0x2d_u8 && b.unsafe_fetch(k + 1) == 0x2d_u8 && b.unsafe_fetch(k + 2) == 0x3e_u8
        k += 1
      end
      nil
    end

    # The attribute region between a tag name and '>': attribute names → syn_number (the
    # palette's reserved "tag attribute names" slot), '=' muted, quoted values ("…"/'…')
    # → syn_string, '/' (self-close) muted, whitespace/other → body text. `after_eq`
    # keeps an UNQUOTED value (e.g. `type=text`) body-coloured rather than as a name.
    private def self.attr_spans(seg : String) : Line
      spans = [] of Span
      b = seg.to_slice
      n = b.size
      i = 0
      after_eq = false
      while i < n
        c = b.unsafe_fetch(i)
        if c == 0x22_u8 || c == 0x27_u8 # '"' / '\'' quoted value (to the matching quote or EOL)
          quote = c
          start = i
          i += 1
          while i < n && b.unsafe_fetch(i) != quote
            i += 1
          end
          i += 1 if i < n # include the closing quote
          spans << Span.new(seg.byte_slice(start, {i, n}.min - start), Theme.syn_string)
          after_eq = false
        elsif c == 0x3d_u8 # '='
          spans << Span.new(seg.byte_slice(i, 1), Theme.muted)
          i += 1
          after_eq = true
        elsif c == 0x2f_u8 # '/' self-closing
          spans << Span.new(seg.byte_slice(i, 1), Theme.muted)
          i += 1
        elsif tag_name?(c)
          start = i
          i += 1
          while i < n && tag_name?(b.unsafe_fetch(i))
            i += 1
          end
          spans << Span.new(seg.byte_slice(start, i - start), after_eq ? Theme.text : Theme.syn_number)
          after_eq = false
        else
          start = i
          i += 1
          while i < n
            d = b.unsafe_fetch(i)
            break if d == 0x22_u8 || d == 0x27_u8 || d == 0x3d_u8 || d == 0x2f_u8 || tag_name?(d)
            i += 1
          end
          spans << Span.new(seg.byte_slice(start, i - start), Theme.text)
          after_eq = false
        end
      end
      spans
    end

    # A tag-name byte: ASCII letter/digit or one of `- _ :`.
    private def self.tag_name?(x : UInt8) : Bool
      ascii_letter?(x) || ascii_digit?(x) || x == 0x2d_u8 || x == 0x5f_u8 || x == 0x3a_u8
    end

    # --- helpers -------------------------------------------------------------

    private def self.plain(raw : String) : Line
      [Span.new(raw, Theme.text)]
    end

    private def self.blank : Line
      Array(Span).new
    end

    private def self.to_lines(bytes : Bytes?) : Array(String)
      return [] of String unless bytes
      # `.scrub` maps invalid UTF-8 to U+FFFD (width-1, printable) so a body with stray
      # bytes never feeds raw invalid sequences into width/search math — mirrors the
      # `.scrub` the Fuzzer/Repeater/Comparer views already apply on their byte→line seam.
      Utf8.text(bytes).split('\n').map(&.rstrip('\r'))
    end

    # The media type from the first `Content-Type` header, lowercased and
    # stripped of parameters. Scans only the header block (stops at the first
    # blank line) so a body that happens to contain the word never matches.
    private def self.content_type_in(lines : Array(String)) : String?
      lines.each do |line|
        break if line.empty?
        colon = line.index(':')
        next unless colon
        next unless line[0...colon].downcase == "content-type"
        value = line[colon + 1..].strip.downcase
        semi = value.index(';')
        return semi ? value[0...semi].strip : value
      end
      nil
    end

    private def self.body_kind(content_type : String?) : Symbol
      return :text unless ct = content_type
      return :json if ct.includes?("json")
      return :form if ct.includes?("x-www-form-urlencoded")
      return :xml if ct.includes?("xml")
      return :html if ct.includes?("html")
      :text
    end
  end
end
