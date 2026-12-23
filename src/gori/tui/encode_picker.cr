require "base64"
require "html"
require "uri"
require "./screen"
require "./theme"
require "./frame"
require "./picker_overlay"
require "../decoder"

module Gori::Tui
  # ENCODE SELECTION: the selected text of an editor pane, encoded in place. Each row shows what
  # the pick would write, so the choice between `%20` and base64 is read off the card instead of
  # tried and undone. The replace itself is the open-site's (`Runner#editor_encode_selection`).
  #
  # The Decoder and a `§…§` chain already encode, but one needs a trip to another tab and back
  # and the other encodes on every send. This is the third case: change these bytes, once, here.
  class EncodePicker < PickerOverlay
    record Encoding, label : String, run : Proc(String, String)

    # Every encoder works on bytes, so a selection that is not UTF-8 is not rewritten to U+FFFD.
    ENCODINGS = [
      # A space is `%20`, which a path and a query both read as a space; `+` is one only in a form.
      Encoding.new("URL", ->(s : String) { URI.encode_path_segment(s) }),
      Encoding.new("URL (all)", ->(s : String) { Decoder::Codecs.url_encode_all(s.to_slice) }),
      Encoding.new("Base64", ->(s : String) { Base64.strict_encode(s) }),
      Encoding.new("HTML", ->(s : String) { String.build { |io| HTML.escape(s.to_slice, io) } }),
      Encoding.new("URL decode", ->(s : String) { URI.decode_www_form(s) }),
    ]

    LABEL_W  = ENCODINGS.max_of(&.label.size) + 6
    LIST_TOP =  3 # the selection, divider
    MAX_W    = 76
    MIN_W    = 30
    # A row shows the start of its result, so a selected megabyte body is encoded once, on ↵.
    PREVIEW_CHARS = 200

    getter text : String

    def initialize(@text : String)
      head = @text.size > PREVIEW_CHARS ? @text[0, PREVIEW_CHARS] : @text
      @source = EncodePicker.one_line(head)
      @previews = ENCODINGS.map do |encoding|
        EncodePicker.one_line(encoding.run.call(head))
      end.as(Array(String))
    end

    # The replacement text for the row under the cursor.
    def result : String
      ENCODINGS[@selected].run.call(@text)
    end

    # A line break or a control byte must not move the terminal's cursor, and has to be seen.
    def self.one_line(text : String) : String
      text.scrub.gsub("\r\n", "⏎").gsub(/[\x00-\x1F\x7F]/) { |c| c == "\n" ? "⏎" : "·" }
    end

    def entry_count : Int32
      ENCODINGS.size
    end

    # --- Overlay contract (see overlay.cr) ---
    def key : OverlayKind
      OverlayKind::EncodeSelection
    end

    def title : String
      "ENCODE SELECTION"
    end

    def shortcut_hints : HintRow
      picker_hints("Replace")
    end

    def handle_key(ev : Termisu::Event::Key) : Symbol
      nav_key(ev) || :stay
    end

    # Wide enough for the longest result it can show, so a short selection gets a small card.
    def overlay_box(area : Rect) : Rect?
      widest = {@previews.max_of { |p| Screen.draw_width(p) } + LABEL_W, Screen.draw_width(@source)}.max
      w = {area.w - 4, MAX_W, {widest + 5, title.size + 8, MIN_W}.max}.min
      h = {area.h, LIST_TOP + entry_count + 1}.min
      return nil if w < MIN_W || h < LIST_TOP + 2
      area.center(w, h)
    end

    def row_at(box : Rect, mx : Int32, my : Int32) : Int32?
      i = my - (box.y + LIST_TOP)
      return nil if i < 0 || i >= list_height(box)
      return nil if mx <= box.x || mx >= box.right - 1
      idx = @scroll + i
      idx < entry_count ? idx : nil
    end

    private def list_height(box : Rect) : Int32
      box.h - LIST_TOP - 1
    end

    def render(screen : Screen, area : Rect) : Nil
      box = overlay_box(area) || return Overlay.too_small(screen, area, "the encodings need a larger window")
      Frame.card(screen, box, title, border: Theme.border_focus)
      screen.text(box.x + 3, box.y + 1, @source, Theme.accent, Theme.panel, width: box.w - 5)
      Frame.tee_divider(screen, box, box.y + 2)
      list_h = list_height(box)
      ensure_visible(list_h)
      (0...{list_h, entry_count - @scroll}.min).each { |i| render_row(screen, box, box.y + LIST_TOP + i, @scroll + i) }
    end

    # A row that would change nothing is muted: URL decode on text with nothing to decode.
    private def render_row(screen : Screen, box : Rect, y : Int32, idx : Int32) : Nil
      active = idx == @selected
      bg = Frame.row_band(screen, box, y, active)
      same = @previews[idx] == @source
      screen.text(box.x + 3, y, ENCODINGS[idx].label, active ? Theme.text_bright : Theme.text, bg)
      screen.text(box.x + 3 + LABEL_W, y, @previews[idx], same ? Theme.muted : Theme.text_bright, bg,
        width: box.right - 2 - box.x - 3 - LABEL_W)
    end
  end
end
