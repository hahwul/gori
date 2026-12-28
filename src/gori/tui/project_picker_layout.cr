require "./geometry"
require "./layout"
require "./brand"
require "./companion"

module Gori::Tui
  # Shared by the picker and the wallpaper preview in both Settings hosts.
  class ProjectPicker
    # The plain header, one project row and the footer and notice rows must fit together.
    MIN_HEIGHT = 13

    MENU_WIDTH = 50

    def self.fits?(w : Int32, h : Int32) : Bool
      Layout.usable?(w, h) && h >= MIN_HEIGHT
    end

    # The rows under the card that `card_metrics` leaves for the cursor project's details.
    DETAIL_ROWS = 2

    # Nudge the whole hero (art + wordmark + card) a hair above dead-centre so the
    # logo reads as the focal point rather than floating mid-screen.
    ART_LIFT = 2
    # Blank rows between the art block and the "gori" wordmark, so the logo has a
    # little breathing room instead of sitting flush on the text.
    ART_GAP = 1

    # The art is a nicety, not load-bearing — only show it when the terminal is
    # tall enough to keep a usable project list beneath the logo and wide enough
    # to fit the block without clipping; otherwise fall back to the wordmark.
    #
    # Both bounds derive from the figure, because it gets redrawn and a literal
    # stops matching it. Height: `card_metrics` spends `ART_H + 4` rows on the
    # brand block, 10 more on the card's chrome and margins and DETAIL_ROWS under it, so
    # `ART_H + 18 + DETAIL_ROWS` is the shortest terminal that still leaves 4 project rows —
    # go lower and the card slides under the hint row. Width: ART_MIN_W plus a little air,
    # so the figure never sits flush against both edges.
    ART_MIN_H = Brand::ART_H + 18 + DETAIL_ROWS
    ART_MIN_W = Brand::ART_MIN_W + 6

    def self.art_shown?(w : Int32, h : Int32) : Bool
      h >= ART_MIN_H && w >= ART_MIN_W
    end

    # Rows reserved above the picker card for the brand block. With the art the
    # stack is [art][ART_GAP][gori][subtitle][gap]; without it just [gori][subtitle][gap].
    def self.brand_h(w : Int32, h : Int32) : Int32
      art_shown?(w, h) ? Brand::ART_H + ART_GAP + 3 : 3
    end

    # The picker card rect + the number of project rows it shows, for `w`×`h`. The
    # ONE source of this geometry — render_list and the mouse hit-test (entry_at)
    # both call it so a click maps to exactly the row that was drawn. The card is laid out
    # with DETAIL_ROWS under it for the cursor project's details.
    def self.card_metrics(w : Int32, h : Int32) : {Rect, Int32}
      cw = {w - 4, MENU_WIDTH}.min
      cx = {(w - cw) // 2, 0}.max
      actions = 3
      bh = brand_h(w, h) # rows reserved above the card for the brand block
      # Keep the notice (h-3) and footer (h-2) below the card, even with one project row.
      art = art_shown?(w, h)
      footer_rows = 3
      card_chrome = actions + 1 + 2 # divider and borders
      max_rows = h - bh - footer_rows - card_chrome - DETAIL_ROWS
      res_rows = (max_rows - (art ? 1 : 0)).clamp(1, 8)
      card_h = card_chrome + res_rows
      # Bias the hero slightly above centre when the art shows, but keep at least
      # one blank row above it so it never slams flush against the top edge.
      lift = art ? ART_LIFT : 0
      floor = art ? 1 : 0
      last_top = {h - bh - card_h - DETAIL_ROWS - footer_rows, floor}.max
      top = ((h - (bh + card_h + DETAIL_ROWS)) // 2 - lift).clamp(floor, last_top)
      {Rect.new(cx, top + bh, cw, card_h), res_rows}
    end

    # The placement rule itself, free of Settings and of any picker instance so a spec can
    # sweep it over terminal sizes — the one thing about her here that geometry can get
    # wrong. `companion_stage` is the rect Companion.place measures from; the caller hands the SAME
    # rect to Companion.draw, so what is tested is what is painted.
    def self.companion_stage(w : Int32, h : Int32) : Rect
      Rect.new(0, 0, w, h - 1)
    end

    def self.companion_place(w : Int32, h : Int32) : Rect?
      return nil unless rect = Companion.place(companion_stage(w, h))
      box, _ = card_metrics(w, h)
      # rect.x - 1: Companion.draw claims a column of plate either side of the sprite.
      # The detail rows are painted before her and she is opaque, so a sprite that
      # merely touches them covers the counts. Same rule as the card.
      return nil if rect.x - 1 < box.right && rect.y < box.bottom + DETAIL_ROWS
      rect
    end
  end
end
