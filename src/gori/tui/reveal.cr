require "./highlight"
require "./theme"
require "./screen"
require "../unicode_reveal"

module Gori::Tui
  # Renders text with whitespace / control characters made VISIBLE — space ·, tab →,
  # CR ␍, LF ␊, and every other control byte as its own Unicode "control picture"
  # (ESC ␛, BEL ␇, NUL ␀, DEL ␡, …). For inspecting exact wire framing (CRLF vs LF,
  # trailing spaces, tabs) AND spotting injected control bytes in request-smuggling
  # tests — a space and an ESC must NOT look alike here. Content stays readable in the
  # normal colour; the markers are dimmed. Toggle in the req/res views.
  module Reveal
    SPACE = '·'
    TAB   = '→'
    CR    = '␍'
    LF    = '␊'
    CTRL  = '␦' # generic fallback (C1 / unmapped control); distinct from SPACE's '·'

    # Raw bytes → display lines, split on LF but KEEPING any CR so it shows as ␍.
    # (Decoded as UTF-8, lossy on invalid bytes — use the hex view for byte-exact.)
    # `.scrub` maps invalid UTF-8 to U+FFFD so stray bytes never reach width/search math,
    # matching the same seam in Highlight.to_lines (control bytes are glyph-marked below).
    def self.lines(bytes : Bytes) : Array(String)
      String.new(bytes).scrub.split('\n')
    end

    # One revealed, styled line: content runs in `fg`, whitespace markers dimmed.
    # `lf` appends the ␊ newline marker. Stops at `max_cols` columns so a huge
    # minified line never builds spans past the pane width.
    def self.styled(line : String, lf : Bool, max_cols : Int32, fg : Color = Theme.text) : Highlight::Line
      return [] of Highlight::Span if max_cols <= 0
      if Screen.printable_prefix?(line, max_cols)
        return styled_ascii(line, lf, max_cols, fg)
      end
      styled_graphemes(line, lf, max_cols, fg)
    end

    # Every visible byte occupies one cell. Keep each space as a separate
    # muted span, just as styled_graphemes does, but copy text by run.
    private def self.styled_ascii(line : String, lf : Bool, max_cols : Int32,
                                  fg : Color) : Highlight::Line
      spans = [] of Highlight::Span
      draw = {line.bytesize, max_cols}.min
      start = 0
      line.to_slice[0, draw].each_with_index do |byte, i|
        next unless byte == 0x20
        spans << Highlight::Span.new(line.byte_slice(start, i - start), fg) if start < i
        spans << Highlight::Span.new(SPACE.to_s, Theme.muted)
        start = i + 1
      end
      spans << Highlight::Span.new(line.byte_slice(start, draw - start), fg) if start < draw
      spans << Highlight::Span.new(LF.to_s, Theme.muted) if lf && draw < max_cols
      spans
    end

    private def self.styled_graphemes(line : String, lf : Bool, max_cols : Int32,
                                      fg : Color) : Highlight::Line
      spans = [] of Highlight::Span
      run = [] of String # printable graphemes; joined once when a marker flushes it
      cols = 0
      line.each_grapheme do |grapheme|
        source = grapheme.to_s
        marker = visible_grapheme(source)
        width = shown_cols(source, marker)
        if cols + width > max_cols
          lf = false # the actual line ending is beyond the clipped glyph
          break
        end
        if marker
          unless run.empty?
            spans << Highlight::Span.new(run.join, fg)
            run.clear
          end
          spans << Highlight::Span.new(marker, Theme.muted)
        else
          run << source
        end
        cols += width
      end
      spans << Highlight::Span.new(run.join, fg) unless run.empty?
      spans << Highlight::Span.new(LF.to_s, Theme.muted) if lf && cols < max_cols
      spans
    end

    # Drawn width of a source grapheme in reveal mode. Wrap, caret and search use this same
    # representation measure when whitespace is expanded to one-cell markers.
    def self.grapheme_cols(grapheme : String) : Int32
      shown_cols(grapheme, visible_grapheme(grapheme))
    end

    # `Screen.draw_width(marker || source)` for one source grapheme, without classifying it a
    # second time: `Screen.draw_width` reveals every cluster it measures, and a grapheme that
    # took no marker here would take none there, so it measures as Termisu draws it, floored
    # to one column the way `Screen.grapheme_cols` floors it.
    private def self.shown_cols(source : String, marker : String?) : Int32
      return Screen.draw_width(marker) if marker
      return source.size if Screen.printable_ascii?(source)
      {Termisu::UnicodeWidth.grapheme_width(source).to_i32, 1}.max
    end

    def self.draw_width(text : String) : Int32
      return text.size if Screen.printable_ascii?(text)
      width = 0
      text.each_grapheme { |grapheme| width += grapheme_cols(grapheme.to_s) }
      width
    end

    def self.draw_width_upto(text : String, limit : Int32) : Int32
      return 0 if text.empty? || limit <= 0
      return {text.bytesize, limit}.min if Screen.printable_prefix?(text, limit)
      width = 0
      text.each_grapheme do |grapheme|
        width += grapheme_cols(grapheme.to_s)
        return width if width >= limit
      end
      width
    end

    def self.rendered_text(text : String) : String
      String.build do |io|
        text.each_grapheme do |grapheme|
          source = grapheme.to_s
          io << (visible_grapheme(source) || source)
        end
      end
    end

    # Return display text, including when no columns are skipped. Cut
    # through the visible letters of a named badge like the styled row,
    # padding only the clipped part of an indivisible wide glyph.
    def self.slice_left_text(text : String, start_col : Int32) : String
      return rendered_text(text) if start_col <= 0
      skip = start_col
      String.build do |io|
        text.each_grapheme do |grapheme|
          source = grapheme.to_s
          marker = visible_grapheme(source)
          shown = marker || source
          if skip > 0
            width = shown_cols(source, marker)
            io << Highlight.slice_left_text(shown, skip) if skip < width
            skip -= width
          else
            io << shown
          end
        end
      end
    end

    # The visible marker for one control byte. C0 controls (0x00..0x1F) map to their
    # Unicode "Control Pictures" (U+2400..U+241F: ␀…␟), DEL (0x7F) to ␡ (U+2421) — the
    # same block CR/LF already draw from — so ESC, BEL, NUL, etc. each read distinctly
    # instead of collapsing to one glyph (and never to SPACE's '·'). A C1 or otherwise
    # unmapped control byte falls back to the generic CTRL marker.
    def self.control_picture(c : Char) : Char
      o = c.ord
      if 0x00 <= o <= 0x1f
        (0x2400 + o).chr
      elsif o == 0x7f
        '␡'
      else
        CTRL
      end
    end

    def self.visible_grapheme(grapheme : String) : String?
      case grapheme
      when " "  then SPACE.to_s
      when "\t" then TAB.to_s
      when "\r" then CR.to_s
      else
        if grapheme.size == 1
          char = grapheme[0]
          return control_picture(char).to_s if char.ord < 0x20 || char.ord == 0x7f
        end
        UnicodeReveal.visible(grapheme)
      end
    end
  end
end
