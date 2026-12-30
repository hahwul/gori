require "./screen"
require "./theme"
require "./fmt"
require "./frame"
require "./overlay"
require "./clipboard"
require "./notifications"
require "./agents_overlay"
require "./viewport"

module Gori::Tui
  # Shared reader for immutable text snapshots. Resizing, scrolling and
  # copying never read the underlying live selection a second time.
  abstract class TextDetailOverlay < Overlay
    abstract def copy_text : String
    private abstract def border_label : String
    private abstract def list_offset : Int32

    private def draw_head(screen : Screen, box : Rect) : Nil
    end

    private def detail_name : String
      title.downcase
    end

    # Wider than the 60-column ring row it is opened from, and capped like the rule forms at
    # 72: this is prose, and a paragraph re-wrapped to the full width of a 200-column monitor
    # is harder to read than one at a column measure.
    MAX_W = 72
    MIN_W = 32
    MIN_H =  8

    # The copy verdict, shown in the hint until the next key — the same device
    # NotificationsOverlay uses, and for the same reason: this card has no host to toast
    # through, and being unable to put the one long message on the clipboard was the gap.
    @flash : String? = nil

    @lines : Array(String)?

    def initialize(@body_text : String)
      @scroll = 0
      # Before a first frame, page keys measure the widest possible
      # body. A narrow first frame can go straight to its actual width.
      @wrap_w = MAX_W - 4
    end

    # The body as it will be DRAWN at `width` columns, cached: `render`, `entry_count` and
    # `page_key` must agree about how many rows there are, and re-wrapping per call would
    # walk the whole detail on every keystroke.
    def lines(width : Int32) : Array(String)
      if cached = @lines
        return cached if width == @wrap_w
      end
      @wrap_w = width
      @lines = TextDetailOverlay.wrap_text(@body_text, width)
    end

    def scroll : Int32
      @scroll
    end

    def shortcut_hints : HintRow
      row = HintRow.new
      if flash = @flash
        row.feedback(flash)
      end
      row.arrows("Scroll", :primary)
      row.add("PgUp/PgDn", "Page", :secondary, compact: "⇞/⇟")
      row.add("y", "Copy")
      row.add("Esc", "Back", :exit)
      row
    end

    def handle_key(ev : Termisu::Event::Key) : Symbol
      k = ev.key
      c = ev.char
      @flash = nil
      if k.escape?
        return :cancel
      elsif k.up?
        move(-1)
      elsif k.down?
        move(1)
      elsif page_key(ev)
        # ⇞/⇟/Home/End — the list contract, `Overlay#page_key`
      elsif c == 'y' && !ev.ctrl? && !ev.alt?
        copy
      end
      :stay
    end

    # A click on the gauge scrolls; anywhere else inside is inert; outside dismisses. Never
    # :commit — a read-only card that closed itself on a click would look like it had acted.
    def handle_click(area : Rect, mx : Int32, my : Int32) : Symbol
      box = overlay_box(area)
      return :cancel if box.nil? || !box.contains?(mx, my)
      # scroll_gauge_top, not scroll_gauge_row: this card's scroll is an offset the operator
      # owns, not a window derived from a selection.
      if top = Frame.scroll_gauge_top(body_rect(box), entry_count, mx, my)
        @scroll = top
      end
      :stay
    end

    # The list contract (`Overlay#page_key`): the rows are wrapped body lines, and "put the
    # cursor on row idx" is "scroll to it" on a card with no cursor.
    def entry_count : Int32
      lines(@wrap_w).size
    end

    def set_selected(idx : Int32) : Nil
      @scroll = {idx, 0}.max
    end

    # The top is clamped here and the bottom at render, where the body height is known — the
    # same split HelpPopupOverlay uses.
    def move(d : Int32) : Nil
      @scroll = {@scroll + d, 0}.max
    end

    # Sized to the wrapped body (four rows minimum, so a one-line detail still reads as a
    # card), capped by the area. The wrap is asked for at the width this very call settles
    # on — height derived from a wrap at some OTHER width is a card that changes size
    # between the first frame and the second.
    def overlay_box(area : Rect) : Rect?
      w = {area.w - 4, MAX_W}.min
      width = {w - 4, 1}.max
      if w < MIN_W || area.h - 2 < MIN_H
        # Page keys still use this width if asked before the next frame.
        @lines = nil if @wrap_w != width
        @wrap_w = width
        return nil
      end
      rows = {lines(width).size, 4}.max
      h = {area.h - 2, list_offset + rows + 1}.min
      return nil if h < MIN_H
      area.center(w, h)
    end

    def render(screen : Screen, area : Rect) : Nil
      box = overlay_box(area)
      unless box
        Overlay.too_small(screen, area, "#{detail_name} needs a larger window")
        return
      end
      Frame.card(screen, box, title, border: Theme.border_focus)
      Frame.border_meta(screen, box, title, border_label, bg: Theme.panel)
      draw_head(screen, box)
      draw_body(screen, box)
    end

    private def draw_body(screen : Screen, box : Rect) : Nil
      body = body_rect(box)
      @list_last_h = body.h
      return if body.h <= 0
      rows = lines(text_width(box))
      if rows.empty?
        screen.text(body.x + 1, body.y, "(no detail)", Theme.muted, Theme.panel)
        return
      end
      @scroll = Viewport.clamp_scroll(@scroll, body.h, rows.size)
      (0...body.h).each do |i|
        li = @scroll + i
        break if li >= rows.size
        screen.text(box.x + 2, body.y + i, rows[li], Theme.text, Theme.panel, width: text_width(box))
      end
      Frame.scroll_gauge(screen, body, rows.size, @scroll, true, Theme.panel) { |pos| @scroll = pos.top }
    end

    # The card's interior body band: below the divider, above the bottom border. The gauge
    # draws on `body.right`, which is the card's right hairline.
    private def body_rect(box : Rect) : Rect
      Rect.new(box.x + 1, box.y + list_offset, box.w - 2,
        {box.bottom - 1 - (box.y + list_offset), 0}.max)
    end

    # Columns a wrapped line may occupy: the body band less the one-column pad on each side.
    private def text_width(box : Rect) : Int32
      {box.w - 4, 1}.max
    end

    private def copy : Nil
      text = copy_text
      written = Clipboard.copy(text)
      @flash = "copied #{written}b#{Clipboard.note(written, text)}"
    end

    # Also used by the operator prompt for fixed-width, multiline text.
    def self.wrap_text(text : String, width : Int32) : Array(String)
      return [""] if text.empty?
      rows = [] of String
      # LF and CR are single bytes even in a multibyte string. Keep
      # empty fields (including the final one) and chomp just one CR.
      bytes = text.to_slice
      start = 0
      loop do
        stop = bytes.index(0x0a_u8, start) || bytes.size
        last = stop
        last -= 1 if last > start && bytes[last - 1] == 0x0d_u8
        if last == start
          rows << ""
        else
          wrap_line(bytes[start, last - start], width, rows)
        end
        break if stop == bytes.size
        start = stop + 1
      end
      rows
    end

    # Greedy word wrap measured in terminal COLUMNS, not characters, so a CJK reply wraps
    # where it is drawn rather than where its character count happens to land.
    private def self.wrap_line(bytes : Bytes, width : Int32, into : Array(String)) : Nil
      # Split printable text straight from the source. Copy only the rows.
      if width > 0 && bytes.size > width && Screen.printable_ascii?(bytes)
        wrap_ascii(bytes, width, into)
        return
      end
      line = String.new(bytes)
      if width <= 0 || fits?(line, width)
        into << line
        return
      end
      current = [] of String
      current_w = 0
      line.split(' ') do |word|
        each_part(word, width) do |part, pw|
          if !current.empty? && current_w + 1 + pw > width
            into << joined(current)
            current.clear
            current_w = 0
          end
          current_w += current.empty? ? pw : 1 + pw
          current << part
        end
      end
      into << joined(current) unless current.empty?
    end

    # Only the fit decision is needed here. The first overflowing
    # grapheme settles it, including any expanded control label.
    private def self.fits?(line : String, width : Int32) : Bool
      return true if line.bytesize <= width && Screen.printable_ascii?(line)
      used = 0
      Screen.each_measured_grapheme(line) do |_, cols|
        used += cols
        return false if used > width
      end
      true
    end

    private def self.joined(words : Array(String)) : String
      words.size == 1 ? words.first : words.join(' ')
    end

    # The separating space is dropped, even just beyond a full row.
    # Earlier or later spaces stay in their own fields. An unbroken
    # token consumes the whole width without discarding a byte.
    private def self.wrap_ascii(bytes : Bytes, width : Int32, into : Array(String)) : Nil
      start = 0
      while bytes.size - start > width
        space = bytes[start, width + 1].rindex(0x20_u8)
        into << String.new(bytes[start, space || width])
        start += space ? space + 1 : width
      end
      into << String.new(bytes[start..])
    end

    # The common case needs neither a one-element array nor a second
    # measurement of the very same word.
    private def self.each_part(word : String, width : Int32, &) : Nil
      if Screen.printable_ascii?(word)
        if word.bytesize <= width
          yield word, word.bytesize
          return
        end
        offset = 0
        while offset < word.bytesize
          size = {word.bytesize - offset, width}.min
          yield word.byte_slice(offset, size), size
          offset += size
        end
      else
        each_split(word, width) { |part, pw| yield part, pw }
      end
    end

    private def self.each_split(word : String, width : Int32, &) : Nil
      # Measure each cluster once instead of measuring and copying the
      # whole remaining word for each row. Positions are source bytes.
      start = previous = used = 0
      Screen.each_measured_grapheme(word) do |_, cols, stop, chars|
        # A zero-width cluster advances a cell in column_for but adds
        # none to display_width. A wider-than-row compound can require
        # restarting inside the cluster. Preserve those cuts exactly.
        if cols == 0 || (cols > width && chars > 1)
          split_remainder(word.byte_slice(start), width) { |part| yield part, Screen.display_width(part) }
          return
        end
        if used > 0 && cols > width - used
          yield word.byte_slice(start, previous - start), used
          start = previous
          used = 0
        end
        used += cols
        previous = stop
      end
      yield (start.zero? ? word : word.byte_slice(start)), used
    end

    private def self.split_remainder(word : String, width : Int32, &) : Nil
      rest = word
      while Screen.display_width(rest) > width
        cut = {Screen.column_for(rest, width), 1}.max
        yield rest[0, cut]
        rest = rest[cut..]
      end
      yield rest unless rest.empty?
    end
  end

  # One notification's LONG FORM (#1090) — the card ↵ opens on a ring row that carries a
  # `detail`, over the notification center it was opened from.
  #
  # The ring is the sparse interrupt channel: one line per note, clipped to a 60-column row.
  # That is the right shape for "Miner: 3 params found" and the wrong one for an agent's
  # reply, which is the one message in the ring whose VALUE is the paragraph. Before this,
  # anything past the row's width was simply not reachable — the note held it, nothing drew
  # it. So the summary stays the row and the detail gets a card.
  #
  #   ┌ NOTE ──────────────────────── claude-code · warn ┐
  #   │ the login flow still 302s to /sso                │
  #   │ agent · warn · 3s                                │
  #   ├──────────────────────────────────────────────────┤
  #   │ Retried with the captured cookie jar; the Set-…  │
  #
  # READ-ONLY, like AgentsOverlay and the Help popup: `handle_key` never answers :commit,
  # there is no `on_commit`, and a click inside the card scrolls or does nothing. The detail
  # is text an MCP peer wrote, so it is drawn like any other hostile string — `Screen#cell`
  # floors C0 to a space, and the shared wrap measures COLUMNS, not characters.
  class NoteDetailOverlay < TextDetailOverlay
    # The card's interior above the detail: the summary heading (+1), the source/level/age
    # meta row (+2), and the divider that separates them from the body (+3).
    LIST_OFFSET = 4

    # A note with no long form is opened for its one line, which then IS the body. Printing it
    # as the heading too would be the same sentence twice in one card, so that card has no
    # heading row and its body starts one row higher.
    private def bare? : Bool
      (d = @note.detail).nil? || d.empty?
    end

    private def list_offset : Int32
      bare? ? LIST_OFFSET - 1 : LIST_OFFSET
    end

    getter note : Notifications::Note

    def initialize(@note : Notifications::Note)
      detail = @note.detail
      super(detail && !detail.empty? ? detail : @note.message)
    end

    private def border_label : String
      NoteDetailOverlay.source_label(@note.source)
    end

    # What `y` puts on the clipboard: the summary, then the detail under it. The summary
    # alone is what the ring row already showed, and a copy that dropped it would lose the
    # one line naming what the paragraph is about.
    def copy_text : String
      detail = @note.detail
      return @note.message if detail.nil? || detail.empty?
      "#{@note.message}\n\n#{detail}"
    end

    # Who produced the note, in the operator's words. `source` is "app" / "miner" / "agent"
    # or the open-ended "agent:<name>" form (see Notifications::Note#source); the name is the
    # useful half, and it came off an MCP handshake, so it goes through the same scrub the
    # agent list gives a client name.
    def self.source_label(source : String) : String
      return source unless source.starts_with?("agent:")
      AgentsOverlay.safe_client(source["agent:".size..]) || "agent"
    end

    # --- Overlay contract (see overlay.cr) ---
    def key : OverlayKind
      OverlayKind::NoteDetail
    end

    def title : String
      "NOTE"
    end

    private def detail_name : String
      "note detail"
    end

    # The summary as the card's heading, then what the row could only hint at: who, at what
    # level, how long ago.
    private def draw_head(screen : Screen, box : Rect) : Nil
      Frame.tee_divider(screen, box, box.y + list_offset - 1)
      w = {box.w - 4, 1}.max
      meta_y = box.y + list_offset - 2
      unless bare?
        screen.text(box.x + 2, box.y + 1, @note.message, Theme.text_bright, Theme.panel,
          Attribute::Bold, width: w)
      end
      glyph, color = level_glyph
      x = screen.text(box.x + 2, meta_y, glyph.to_s, color, Theme.panel)
      meta = "#{@note.level} · #{NoteDetailOverlay.source_label(@note.source)} · #{Fmt.ago(@note.created_at)}"
      screen.text(x + 1, meta_y, meta, Theme.muted, Theme.panel, width: {box.right - 2 - x - 1, 1}.max)
    end

    private def level_glyph : {Char, Color}
      case @note.level
      when :success then {'✓', Theme.green}
      when :warn    then {'⚠', Theme.yellow}
      when :error   then {'✗', Theme.red}
      else               {'·', Theme.muted}
      end
    end
  end
end
