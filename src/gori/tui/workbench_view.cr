require "./screen"
require "./theme"
require "./frame"
require "./text_area"
require "./input_mode"
require "./text_read_state"
require "../hotkeys"
require "./subtab_marks"

module Gori::Tui
  # What a key card says about the token or cookie in INPUT.
  enum KeyState
    None      # nothing to check with, or nothing to check
    Unusable  # the key does not load, or no key could verify this token; the note says why
    NoMatch   # the key did not sign it
    Verified  # the key signed it
    Searching # a wordlist search is running
  end

  # A key card's contents for one frame: the JWT tab's KEY, the Cookie tab's SECRET. `hint` is
  # the empty field's placeholder. While a search runs, `stop` (the key that ends it) takes the
  # place of `note`.
  record KeyCard,
    text : String = "",
    cx : Int32 = 0,
    pre : String = "",
    state : KeyState = KeyState::None,
    note : String? = nil,
    hint : String = "",
    tried : Int64 = 0_i64,
    stop : String? = nil

  # What the JWT and Cookie renderers have in common: a two-lens workbench whose DECODE lens
  # opens with an INPUT editor (INS/READ) over a read-only DECODED card, and whose second lens
  # ends in a read-only OUTPUT card. This holds the sub-tab identity (`name`, the mark), the two
  # cards' scroll state, the INPUT card with its READ/INS badge and the lens chip, and the
  # read-only text card both lenses draw from, and the key card. The lens layouts, the second
  # lens's editors and the OPTIONS card are each tool's own.
  abstract class WorkbenchView
    include SubtabRef # a sub-tab strip may hold a mark on this view (#683)

    # A read-only card's text as lines, split once per text: the card is redrawn far more often
    # than its text changes. The array is shared, so a caller that adds a line copies it first.
    private class CardLines
      @text : String = ""
      @lines : Array(String) = [""]

      def of(text : String) : Array(String)
        return @lines if @text.same?(text)
        @text = text
        @lines = text.split('\n')
      end
    end

    @dec_text = CardLines.new
    @out_text = CardLines.new
    @registry : Verb::Registry? = nil
    # Custom sub-tab chip label (nil = derive from the token / cookie); set by rename.
    property name : String? = nil

    def set_registry(registry : Verb::Registry) : Nil
      @registry = registry
    end

    # Left stop for the INPUT card's border chrome. `Frame.card` draws its title as ` TITLE `
    # from card.x + 2, so ` INPUT ` ends at card.x + 8 — one past it is where a right-chained
    # badge may start. The number was a literal 8 in the draw and a second literal 8 in the
    # controller's hit-test, which let the mode badge take the title's last cell at ~17
    # columns; both now read it here.
    INPUT_MIN_X = 9

    @dec_scroll : Int32 = 0
    @dec_h : Int32 = 0
    @dec_lines : Int32 = 0
    @out_scroll : Int32 = 0
    @out_h : Int32 = 0
    @out_lines : Int32 = 0

    # ` →ENCODE ` / ` →FORGE ` — where the lens chip GOES from `mode`.
    private abstract def lens_name(mode : Symbol) : String
    # The left stop for the second lens's top card (HEADER / PAYLOAD), where the chip takes
    # the border's right edge on its own.
    private abstract def encode_card_min_x : Int32
    # The DECODED card's one-line empty state.
    private abstract def decoded_placeholder : String

    # ---- INPUT (editable, INS/READ like the Decoder input) ----
    private def render_input(screen : Screen, card : Rect, input : TextArea, active : Bool,
                             mode : InputMode, read : TextReadState) : Nil
      reading = active && mode == InputMode::Read
      insert = active && mode == InputMode::Insert
      Frame.card(screen, card, "INPUT", bg: Theme.bg, border: Frame.pane_border(active))
      # `mode`, not `insert` — the badge states the pane's own mode, and the controller
      # hit-tests exactly that. Gating the draw on `active` (and passing the focus-folded
      # `insert`) left a live 8-cell target on an unpainted border: with focus on another card,
      # clicking the INPUT card's top-right corner toggled insert. See the same fix in
      # notes_view / fuzzer_view; focus stays in the border colour.
      Frame.mode_badge(screen, card.right - 1, card.y, card.x + INPUT_MIN_X, mode == InputMode::Insert)
      # …and the lens chip chains LEFT of it (`draw_lens_chip` re-derives that edge rather
      # than taking this return, so the hit-test can compute it the same way).
      draw_lens_chip(screen, card, :decode, mode == InputMode::Insert)
      body = card.inset(1, 1)
      input.render(screen, body, cursor: insert, gauge: true, gauge_focused: active)
      paint_read_chrome(screen, body, input, read) if reading
    end

    # ---- the lens chip: the ONE control on these tabs with no other trace on screen ----
    # ` ^T:→ENCODE ` on the DECODE lens' INPUT card, ` ^T:→DECODE ` on the second lens' top
    # card — the top card either way, where the eye lands when the tab opens. Each lens is a
    # complete workbench, so nothing inside one said the other existed: `^T` was named in
    # Help and in the footer and nowhere on the panes themselves.
    #
    # The NAME is where `^T` GOES, and the `→` says so. Naming the CURRENT lens — the way
    # the sibling ` READ ` chip names its own mode — would repeat what the card titles
    # under it already state, and ` ^T:DECODE ` riding a decoding pane reads as "^T decodes
    # this", i.e. as a key that does something else. `chord` comes from the keymap, so a
    # rebind moves this and the footer together — and `lens_chord:` is REQUIRED on both
    # render entry points rather than defaulting to `"^T"`, so a second render path cannot
    # quietly paint the default at someone who rebound the switch.
    #
    # Never lit: a two-way switch has no "on" state to light (the Fuzzer's sort chip passes
    # `false` for the same reason).
    #
    # `{right_edge, min_x}` for the chip. Draw and hit-test both derive from this one pair,
    # so the chip cannot drift off its own click target. On DECODE it chains left of INPUT's
    # READ/INS chip; on the other lens the top card's border carries nothing else, so it
    # takes the edge.
    private def lens_chip_geom(card : Rect, mode : Symbol, insert : Bool) : {Int32, Int32}
      if mode == :decode
        min_x = card.x + INPUT_MIN_X
        {Frame.mode_badge_edge(card.right - 1, min_x, insert), min_x}
      else
        {card.right - 1, card.x + encode_card_min_x}
      end
    end

    private def draw_lens_chip(screen : Screen, card : Rect, mode : Symbol,
                               insert : Bool = false) : Nil
      edge, min_x = lens_chip_geom(card, mode, insert)
      Frame.toggle_badge(screen, edge, card.y, min_x, lens_name(mode), false)
    end

    # Hit-test the lens chip on the lens' top card — the controller's `handle_click` runs it
    # for INPUT in DECODE and the top card of the other lens. `insert` is INPUT's REAL mode
    # (the chip chains past a badge whose two labels differ in width), and is unread on the
    # other side.
    def lens_chip_hit(card : Rect, mx : Int32, my : Int32, mode : Symbol,
                      insert : Bool = false) : Bool
      edge, min_x = lens_chip_geom(card, mode, insert)
      !Frame.right_badge_hit(mx, my, card.y, edge, min_x,
        [{:lens, lens_name(mode)}] of {Symbol, String}).nil?
    end

    # ---- read-only scrollable text card (DECODED / OUTPUT) ----
    # Returns {body_height, clamped_scroll} so the caller can persist the clamped scroll
    # (the mutators only floor at 0; the true upper bound is known here, at render).
    private def draw_text_card(screen : Screen, card : Rect, title : String, lines : Array(String),
                               scroll : Int32, focused : Bool, fg : Color = Theme.text, &seek : Int32 ->) : {Int32, Int32}
      Frame.card(screen, card, title, bg: Theme.bg, border: Frame.pane_border(focused))
      body = card.inset(1, 1)
      return {0, scroll} if body.h <= 0
      top = scroll.clamp(0, {lines.size - body.h, 0}.max)
      (0...body.h).each do |i|
        line = lines[top + i]?
        break unless line
        # muted `// header` / `// format:` comment markers from the decoders, red WARNING lines.
        lfg = line.starts_with?("//") ? (line.includes?("WARNING") ? Theme.red : Theme.muted) : fg
        screen.text(body.x, body.y + i, line, lfg, Theme.bg, width: body.w)
      end
      Frame.scroll_gauge(screen, body, lines.size, top, focused) { |pos| seek.call(pos.top) }
      {body.h, top}
    end

    private def decoded_lines(decoded : String) : Array(String)
      decoded.empty? ? [decoded_placeholder] : @dec_text.of(decoded)
    end

    private def output_lines(output : String, ok : Bool) : Array(String)
      ok ? @out_text.of(output) : ["✗ #{output}"]
    end

    # The shared over-paint — see `TextReadState#paint_chrome`, which carries the reasoning
    # (including the `sync_from` this pane's own copy omitted: `^L` clears the INPUT buffer
    # without resetting the read cursor, so a caret parked on line >= 1 then indexed off the
    # end of the one-line snapshot and took the render down every tick until the tick-error
    # breaker exited the session). Routing here also makes the band wrap-correct, by
    # inverting the row list the editor actually drew instead of assuming `li - scroll`.
    private def paint_read_chrome(screen : Screen, rect : Rect, ed : TextArea, read : TextReadState) : Nil
      read.paint_chrome(screen, rect, ed)
    end

    # ---- the key card: a single-line field, and what it says about INPUT's signature ----
    # The verdict rides the border; the reason for it shares the row, on the right.
    private def render_key(screen : Screen, card : Rect, title : String, key : KeyCard, active : Bool) : Nil
      Frame.card(screen, card, title, bg: Theme.bg, border: Frame.pane_border(active))
      badge, color = key_badge(key)
      Frame.border_meta(screen, card, title, badge, fg: color) unless badge.empty?
      c = card.inset(1, 1)
      return if c.h <= 0
      screen.text(c.x, c.y, "› ", Theme.accent, Theme.bg)
      # A pasted PEM is many lines, and a wordlist entry may not be UTF-8.
      text = key.text.scrub.gsub(/[[:cntrl:]]/, ' ')
      vw = {c.w - 2, 1}.max
      if note = key.state.searching? ? key.stop : key.note
        room = {vw * 3 // 5, vw - Screen.draw_width(text) - 4}.max
        nw = {Screen.draw_width(note), room}.min
        screen.text(c.right - nw - 1, c.y, note, Theme.muted, Theme.bg, width: nw)
        vw = {vw - nw - 3, 1}.max
      end
      fg = active ? Theme.text_bright : Theme.text
      if active
        screen.input_line(c.x + 2, c.y, text, key.cx, key.pre, fg, Theme.bg, width: vw)
      else
        screen.text(c.x + 2, c.y, text, fg, Theme.bg, width: vw)
      end
      return unless text.empty? && key.pre.empty? && note.nil?
      screen.text(c.x + 3, c.y, key.hint, Theme.muted, Theme.bg, width: {vw - 1, 1}.max)
    end

    private def key_badge(key : KeyCard) : {String, Color}
      case key.state
      in .verified?         then {"VERIFIED", Theme.green}
      in .no_match?         then {"NO MATCH", Theme.red}
      in .searching?        then {"FINDING #{key.tried.format}", Theme.accent}
      in .none?, .unusable? then {"", Theme.muted}
      end
    end

    # ---- scroll mutators (called by the controller) ----
    def scroll_decoded(step : Int32) : Nil
      nxt = {@dec_scroll + step, 0}.max
      @dec_scroll = @dec_h > 0 ? nxt.clamp(0, {@dec_lines - @dec_h, 0}.max) : nxt
    end

    def scroll_output(step : Int32) : Nil
      nxt = {@out_scroll + step, 0}.max
      @out_scroll = @out_h > 0 ? nxt.clamp(0, {@out_lines - @out_h, 0}.max) : nxt
    end

    def decoded_at_top? : Bool
      @dec_scroll <= 0
    end

    # True when the DECODED card has no more lines below the viewport (or content fits).
    # A short decode uses this so ↓ leaves to the next card instead of a no-op scroll.
    def decoded_at_bottom? : Bool
      return true if @dec_h <= 0
      @dec_scroll >= {@dec_lines - @dec_h, 0}.max
    end

    def output_at_top? : Bool
      @out_scroll <= 0
    end

    def output_at_bottom? : Bool
      return true if @out_h <= 0
      @out_scroll >= {@out_lines - @out_h, 0}.max
    end

    def reset_decoded_scroll : Nil
      @dec_scroll = 0
    end

    def reset_output_scroll : Nil
      @out_scroll = 0
    end
  end
end
