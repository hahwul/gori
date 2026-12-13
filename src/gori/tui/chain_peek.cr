require "./screen"
require "./theme"
require "./env_peek"
require "./hint_row"

module Gori::Tui
  # A caret-anchored tooltip that reveals the CONCEALED `¦chain` of the §…§ marker under
  # the cursor — the read-time counterpart to inline concealment (only `§value§` is drawn
  # in the editor; the transform chain rides here). Modelled on EnvPeek: anchored at the
  # caret cell, flipping above/below by available room. Adds a `^Q edit` affordance so the
  # (otherwise hidden) edit path stays discoverable. The owning TextArea decides whether
  # the caret sits in a chained marker and feeds the chain via `set`; this holds only open
  # state + drawing.
  class ChainPeek
    getter? open : Bool = false
    @chain = ""
    @hint : HintRow? = nil

    # Resolve only when the caret has a marker. In INSERT a bare rebind
    # types text. The Fuzzer also has a structural command for Sets.
    def self.hints(registry : Verb::Registry?, *, fuzzer : Bool, typing : Bool, empty : Bool = false) : HintRow
      row = HintRow.new(registry, typing: typing)
      row.note("no chain yet") if empty
      if registry
        row.binding(fuzzer ? "fuzz.attach-chain" : "repeater.attach-chain", "Edit")
      else
        row.chord(Verb::Chord.new("q", ctrl: true), "Edit")
      end
      row.command("o", "Sets") if fuzzer
      row
    end

    # Show the chain of the marker under the caret (opens the peek). An empty chain still
    # opens — the marker is concealment-eligible, the hint invites attaching a chain.
    def set(chain : String, hint : HintRow? = nil) : Nil
      @chain = chain
      @hint = hint
      @open = true
    end

    def close : Nil
      @open = false
    end

    # Draw the tooltip anchored at the caret cell (ax, ay), preferring the row below and
    # flipping above when there's more room, clamped inside `bounds` (the editor content
    # rect) so it never paints past the pane.
    def render(screen : Screen, ax : Int32, ay : Int32, bounds : Rect) : Nil
      return if !@open || bounds.w < 8 || bounds.h < 2
      w = box_width(bounds)
      return unless at = EnvPeek.place(ax, ay, w, bounds)
      draw_row(screen, at[0], at[1], w)
    end

    private def shown : String
      @chain.empty? ? "no chain yet" : @chain
    end

    # Box width = ▸ + chain + the right-aligned hint, floored so short chains still read.
    private def box_width(bounds : Rect) : Int32
      ({Screen.display_width(shown) + (@hint.try(&.width) || 0) + 6, 16}.max).clamp(1, bounds.w)
    end

    # One tooltip row: a fill band, the accent ▸ chain glyph, the chain spec, then the
    # muted `^Q edit` hint pushed to the right edge (mirrors an EnvComplete/EnvPeek row so
    # the peek reads as the same surface).
    private def draw_row(screen : Screen, x : Int32, y : Int32, w : Int32) : Nil
      bg = Theme.elevated
      screen.fill(Rect.new(x, y, w, 1), bg)
      cx = screen.text(x + 1, y, "▸ ", Theme.marker_accent, bg, width: {w - 1, 1}.max)
      hint = @hint
      # Always leave space for the concealed value itself.
      fitted = hint.try(&.fit({w - 6 - {Screen.draw_width(shown), 12}.min, 0}.max))
      hint_x = x + w - (fitted.try(&.width) || 0) - 1
      screen.text(cx, y, shown, @chain.empty? ? Theme.muted : Theme.text_bright, bg, width: {hint_x - 1 - cx, 0}.max)
      hint.draw(screen, hint_x, y, fitted, bg: bg) if hint && fitted
    end
  end
end
