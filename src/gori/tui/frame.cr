require "./screen"
require "./theme"
require "./shortcut"

module Gori::Tui
  # The one place cards/overlays get their frame. A single rounded-corner card
  # renderer (Grok Build feel) shared by every overlay — replaces the per-file
  # `draw_border` copies, which composed hline+vline and left broken `│` corners.
  #
  #   ╭─ TITLE ──────────────╮
  #   │ …content…            │
  #   ├──────────────────────┤   (Frame.tee_divider)
  #   │ …list…               │
  #   ╰──────────────────────╯
  module Frame
    TL = '╭'; TR = '╮'; BL = '╰'; BR = '╯'
    H  = '─'; V     = '│'
    TEE_L = '├'; TEE_R = '┤'

    # Fills `rect` with `bg`, then frames it with a rounded hairline. When `title`
    # is given it rides the top edge as ` TITLE ` (bright/bold) with breathing
    # room. `border` colours the outline — pass FOCUS_GOLD for the focused pane,
    # BORDER_FOCUS for an active modal, BORDER (default) at rest.
    def self.card(screen : Screen, rect : Rect, title : String? = nil, *,
                  bg : Color = Theme.panel, border : Color = Theme.border) : Nil
      return if rect.w < 2 || rect.h < 2
      # Every border cell is overwritten below, including both
      # corners of a two-column card. Clear only the interior.
      screen.fill(rect.inset(1, 1), bg)

      x0, y0 = rect.x, rect.y
      x1, y1 = rect.right - 1, rect.bottom - 1

      # corners
      screen.cell(x0, y0, TL, border, bg)
      screen.cell(x1, y0, TR, border, bg)
      screen.cell(x0, y1, BL, border, bg)
      screen.cell(x1, y1, BR, border, bg)
      # edges
      screen.hline(x0 + 1, y0, rect.w - 2, H, border, bg)
      screen.hline(x0 + 1, y1, rect.w - 2, H, border, bg)
      screen.rule_column(x0, y0 + 1, rect.h - 2, border, bg)
      screen.rule_column(x1, y0 + 1, rect.h - 2, border, bg)

      if title && !title.empty? && rect.w > 6
        screen.text(x0 + 2, y0, " #{title} ", Theme.text_bright, bg, Attribute::Bold, width: rect.w - 4)
      end
    end

    # The breadcrumb a detail drill-in rides on its top-left border, where `Frame.card`
    # would put a title: ` ‹ HISTORY · 12/123 · GET api.demo.test/v1/me `. `inner` is the
    # framed interior (the frame sits one column outside it, as produced by
    # BodyChrome.framed / rect.inset(1, 1)).
    #
    # It replaces a bare ` ‹ list `, which named neither WHERE you were nor WHAT you had
    # opened — the drill-in's whole identity problem. Once the detail replaces the tab body
    # the card loses its title and the tab bar renders exactly as it does over the list, so
    # nothing on screen said "this is one row of History". The old hint also advertised a
    # control that did not exist: no tab hit-tested those cells, and in History `←` did not
    # even close (it walked panes and clamped), so the one glyph pointing the way out named
    # a key that did nothing there.
    #
    # `pos` is the cursor's place in the list behind ("12/123"). It is also the affordance
    # for the item step — without a visible position, stepping is a key nobody finds.
    record Crumb, tab : String, subject : String, pos : String? = nil, badge : String? = nil do
      # The full run, padded the way every other border decoration in this module pads
      # itself. ONE derivation, read by the draw AND by the click hit-test, so the `‹`
      # cannot be drawn in cells the pointer misses.
      def text : String
        String.build do |io|
          io << " ‹ " << @tab
          io << " · " << @pos if @pos
          io << " · " << @badge if @badge
          io << " · " << @subject unless @subject.empty?
          io << ' '
        end
      end

      # Keep an identifier whole. Drop the list position first, then the badge
      # if even the tab and badge alone would show a misleading partial ID.
      def fit_badge(limit : Int32) : {Crumb, Int32?}
        badge = @badge || return {self, nil}
        start = 3 + Screen.draw_width(@tab) + 3     # " ‹ " + tab + " · "
        last = limit - Screen.draw_width(badge) - 1 # trailing space
        return {copy_with(badge: nil), nil} if start > last
        if pos = @pos
          offset = start + Screen.draw_width(pos) + 3
          return {copy_with(pos: nil), start} if offset > last
          start = offset
        end
        {self, start}
      end
    end

    # Where the crumb lands: the border row above `inner`. nil when there is no room — so a
    # narrow pane simply has no crumb rather than a clipped one that overwrites the frame's
    # top-right ╮ (at inner.x + inner.w).
    #
    # There is no `row` parameter and there must not be: the crumb rides `inner.y - 1`, which
    # IS the list rail's divider when a rail is up and the card's own top border when it is
    # not (see DrillIn.rail_split), so no caller has to be rail-aware to place it.
    def self.crumb_rect(inner : Rect, crumb : Crumb) : Rect?
      crumb_layout(inner, crumb).try(&.first)
    end

    private def self.crumb_layout(inner : Rect, crumb : Crumb) : {Rect, String, Int32?}?
      y = inner.y - 1
      return nil if y < 0 || inner.w <= 8
      limit = inner.w - 2
      fitted, badge_x = crumb.fit_badge(limit)
      text = fitted.text
      w = {Screen.draw_width_upto(text, limit), limit}.min
      return nil if w < 6
      {Rect.new(inner.x + 1, y, w, 1), text, badge_x}
    end

    # The CLICKABLE run within that: ` ‹ TAB `, and not the position or the subject after it.
    #
    # The hit rect used to be the whole crumb — 45-60 columns of muted label — so a click
    # anywhere on the path text left the drill-in, while the only part drawn as a control was
    # the accent `‹` and the bright tab name. A button you cannot see is as wrong as a label
    # that acts like one; this is the run that LOOKS pressable, so it is the run that is.
    def self.crumb_hit_rect(inner : Rect, crumb : Crumb) : Rect?
      r = crumb_rect(inner, crumb) || return nil
      Rect.new(r.x, r.y, {Screen.draw_width_upto(crumb.tab, r.w) + 4, r.w}.min, 1)
    end

    # Draws it. Call AFTER the frame, like every border decoration here — it overwrites the
    # hairline. The `‹` is accent-bold because it IS the button (its hit-test is
    # `crumb_hit_rect`, the run this draws bright); the subject stays muted so it does
    # not compete with the content underneath.
    #
    # `meta` rides the same row, right-aligned: the keys that CHANGE the position the crumb
    # just printed. It is what the drill-in shows when there is no list rail to hang those
    # keys off (the rail prints them in its own gutter, beside the row each one lands on), so
    # the affordance does not depend on the terminal being tall enough for a rail. Dropped
    # whole when it would collide with the crumb, like every other border decoration here.
    def self.crumb(screen : Screen, inner : Rect, crumb : Crumb, bg : Color = Theme.bg,
                   meta : String? = nil) : Nil
      r, text, badge_x = crumb_layout(inner, crumb) || return
      screen.text(r.x, r.y, text, Theme.muted, bg, width: r.w)
      screen.text(r.x + 1, r.y, "‹", Theme.accent, bg, Attribute::Bold)
      screen.text(r.x + 3, r.y, crumb.tab, Theme.text_bright, bg, Attribute::Bold,
        width: {r.w - 3, 0}.max)
      if badge_x && (badge = crumb.badge)
        screen.text(r.x + badge_x, r.y, badge, Theme.focus_gold, bg, Attribute::Bold)
      end
      return unless meta && !meta.empty?
      mx = inner.right - 1 - Screen.draw_width(meta) - 2
      return if mx <= r.right
      screen.text(mx, r.y, " #{meta} ", Theme.muted, bg)
    end

    # A short right-aligned annotation riding a card's TOP border, right of the title —
    # "2/2 enabled", "lens:off · 3", "4 entries". Rides the hairline the way `crumb`
    # does, so it costs no interior row.
    #
    # Every card that wanted one used to hand-roll this, and the copies had drifted into
    # different magic numbers for the same layout: the Rewriter list guarded on
    # `rect.w > meta.size + 20` and floored at `rect.x + 18`, its Colormarker twin at `+ 18`
    # and `+ 16`, so the two lists dropped their count at different widths. Neither number
    # was derived from anything — the title they were protecting is right there. `Frame.card`
    # draws its title as ` TITLE ` from `rect.x + 2`, which is the only fact this needs, and
    # it is now stated once.
    #
    # Draws nothing when the card is too narrow to hold the meta clear of the title, which is
    # what makes it safe to call unconditionally.
    # `min_x` overrides the left stop for a card whose border carries more than a title —
    # the Repeater's RESPONSE header runs a left-anchored `chip` cluster there, so the meta
    # has to clear the chips rather than the (shorter) title. Callers pass the x their own
    # chrome ended at; everyone else lets the title decide.
    #
    # Returns the x it drew at, or nil when it drew nothing — so a caller can CHAIN something
    # further left (the Repeater hangs an `⚠ incomplete` marker off the meta it just placed)
    # without re-deriving a position this method already computed.
    # The annotation rides the hairline as ` META `, the same padded run `Frame.card` gives
    # its title and every badge helper below gives its label. Unpadded it butted straight into
    # the dashes on both sides — `╭─ COLORMARKER ─────8/9 enabled─╮`, and a one-token meta
    # (`╭─ PREVIEW INPUT ────REQ─╮`, `╭─ FINDINGS ─────0─╮`) read as debris on the border
    # rather than as a label. This was the ONLY border decoration in the module that did not
    # pad itself.
    def self.border_meta(screen : Screen, rect : Rect, title : String, meta : String,
                         bg : Color = Theme.bg, fg : Color = Theme.muted,
                         min_x : Int32? = nil, right_edge : Int32? = nil) : Int32?
      return nil if meta.empty? || rect.w < 4
      stop = min_x || (rect.x + 2 + (title.empty? ? 0 : Screen.draw_width(title) + 2))
      x = border_meta_x(rect, meta, right_edge)
      return nil if x <= stop
      screen.text(x, rect.y, " #{meta} ", fg, bg)
      x
    end

    # A list filter at REST, riding the border or hairline above the rows it narrows: idle it
    # is ` / filter ` (the key that opens it), holding a query it is ` : query ` — the same
    # two faces the History bar has, without a row of their own. Only TYPING opens a row.
    # One helper so the sub-tab strips, the list cards and the Issues, OAST and Help filters
    # cannot each grow a different dress for it (DESIGN.md §7, 2026-11-12).
    #
    # Drawn from `x`, never reaching `max_x` (exclusive). `tail` is a second hint kept beside
    # it (the strip's ` · f find`). `key` is the bar's own word: `/ filter`, or Help's
    # `/ search`. Returns the x past the label, or `x` when even the idle form does not fit.
    def self.filter_label(screen : Screen, x : Int32, y : Int32, max_x : Int32, query : String, *,
                          key : String | {Verb::Registry?, String} = "/ filter", tail : String = "",
                          colors : Array(Color)? = nil, bg : Color = Theme.bg) : Int32
      room = max_x - x
      if query.blank?
        key = Shortcut.filter_prompt(key[0], key[1], room - 2) unless key.is_a?(String)
        text = " #{key}#{tail} "
        text = " #{key} " if Screen.draw_width(text) > room
        return x if Screen.draw_width(text) > room
        return screen.text(x, y, text, Theme.muted, bg)
      end
      # ` : ` + at least three columns of query + the closing space.
      return x if room < 7
      keep = Screen.draw_width(tail) + 1 <= room - 7 ? tail : ""
      cx = screen.text(x, y, " : ", Theme.muted, bg)
      cx = screen.styled_text(cx, y, query, colors, Theme.text, bg, width: max_x - cx - Screen.draw_width(keep) - 1)
      screen.text(cx, y, "#{keep} ", Theme.muted, bg)
    end

    # The x a label may start at on a card's top border: past the title `Frame.card` drew,
    # with one cell of hairline between them, or where the title would have started.
    def self.after_title(rect : Rect, title : String?) : Int32
      t = title || ""
      rect.x + 2 + (t.empty? ? 0 : Screen.draw_width(t) + 3)
    end

    # Where `border_meta` puts that run's left edge — padding included, and the x it returns.
    # Exposed so a caller whose own chrome must stop clear of the meta reads the number off
    # the same derivation instead of rebuilding it (the gRPC transcript's ` p: ` chip limit
    # did, and would have drifted by the padding).
    #
    # `right_edge` (exclusive) for a border that ALREADY carries a badge: the meta right-aligns
    # to the left of it instead of to the card's corner. Discover's RUNS card is the case —
    # `border_meta` ran before the run badge and was simply overpainted by it.
    def self.border_meta_x(rect : Rect, meta : String, right_edge : Int32? = nil) : Int32
      (right_edge || (rect.right - 2)) - Screen.draw_width(meta) - 2
    end

    # Solid cell on the existing border. Matching ink and paper keeps the
    # handle continuous across font line gaps and on ASCII-only consoles.
    # A line-only sidebar uses the heavy stroke on the canvas instead.
    def self.scroll_gauge(screen : Screen, content : Rect, total : Int32, top : Int32,
                          focused : Bool, bg : Color = Theme.bg, *, solid : Bool = true) : Scrollbars::Track?
      return nil unless 0 <= content.right < screen.width
      track = Scrollbars::Track.for(content, total, top) || return nil
      thumb = focused ? Theme.focus_gold : Theme.muted
      thumb = Theme.accent if screen.scrollbars.try(&.grabbed?(content))
      rail = Theme.blend(Theme.muted, bg, 0.65)
      first = content.y + track.offset
      last = first + track.length
      screen.rule_column(content.right, content.y, track.offset, rail, bg)
      screen.rule_column(content.right, first, track.length, thumb, solid ? thumb : bg, heavy: true)
      screen.rule_column(content.right, last, content.bottom - last, rail, bg)
      track
    end

    def self.scroll_gauge(screen : Screen, content : Rect, total : Int32, top : Int32,
                          focused : Bool, bg : Color = Theme.bg, *, native_click : Bool = false, solid : Bool = true,
                          &seek : Scrollbars::Position ->) : Nil
      if track = scroll_gauge(screen, content, total, top, focused, bg, solid: solid)
        screen.scrollbars.try(&.add(track, native_click, seek))
      end
    end

    # ` ▾ ` at the right end of the bottom border: rows continue below the last one drawn. The
    # gauge counts logical lines, so it reads "at the end" over one wrapped line that still has
    # pages to go. `content` is the card's `inset(1, 1)`, as for the gauge.
    MORE_BELOW = " ▾ "

    def self.more_below(screen : Screen, content : Rect, focused : Bool, bg : Color = Theme.bg) : Nil
      return if content.w < MORE_BELOW.size
      screen.text(content.right - MORE_BELOW.size, content.bottom, MORE_BELOW,
        focused ? Theme.focus_gold : Theme.muted, bg)
    end

    def self.scroll_gauge_top(content : Rect, total : Int32, mx : Int32, my : Int32) : Int32?
      track = Scrollbars::Track.for(content, total) || return nil
      track.click(my).top if track.hit?(mx, my)
    end

    def self.scroll_gauge_row(content : Rect, total : Int32, mx : Int32, my : Int32) : Int32?
      track = Scrollbars::Track.for(content, total) || return nil
      track.click(my).row if track.hit?(mx, my)
    end

    # A `├───┤` divider across a card's interior at absolute row `y` — the seam
    # between an input/header band and the list below it.
    # `border` matches the enclosing card's outline, so a seam under a FOCUSED strip can light
    # with it instead of staying a stray grey hairline — the same reason `inner_divider` takes
    # one. Defaults to the resting hairline, so every existing caller is unchanged.
    def self.tee_divider(screen : Screen, rect : Rect, y : Int32, bg : Color = Theme.panel,
                         border : Color = Theme.border) : Nil
      return if rect.w < 2 || y <= rect.y || y >= rect.bottom - 1
      screen.cell(rect.x, y, TEE_L, border, bg)
      screen.hline(rect.x + 1, y, rect.w - 2, fg: border, bg: bg)
      screen.cell(rect.right - 1, y, TEE_R, border, bg)
    end

    # A tee-connected section divider for content rendered INSIDE a frame, where
    # `inner` is the framed interior and the frame sits exactly one column outside
    # it (as produced by the Runner's `rect.inset(1, 1)`). Lands ├ / ┤ on the
    # frame's side borders so a header/section seam joins the card cleanly instead
    # of butting `─` straight into `│`. When the view is rendered un-framed (specs
    # pass the full rect) the tees fall off-grid and are harmlessly clipped.
    #
    # `border` should match the enclosing card's outline so the seam stays one
    # colour — pass `pane_border(focused)` so a focused pane's divider lights gold
    # with its frame instead of staying a stray grey hairline.
    #
    # The `y` bound is the same one `tee_divider` carries, and for the same reason: the
    # callers compute the seam row by walking down from their own top (`hdr_y + 1`, `rect.y + 3`,
    # a detail split's `detail_y`) and none of them checks the result against the interior they
    # were given. On a SHORT pane that arithmetic runs off the bottom, and a divider drawn at
    # `inner.bottom` lands on the shell's status row — the operator sees `├────────┤` over
    # their key hints. Seen at a 40x9 terminal on History, Issues and the Sitemap, whose
    # interior is one row tall there; the empty-state cards reach the same arithmetic.
    #
    # Clamped here rather than in nine callers: the divider is the thing that knows which rect
    # it belongs to, and a per-caller guard is the shape that already drifted into different
    # magic numbers once (see `border_meta`). Contract:
    # `spec/tui/contract_render_bounds_spec.cr`.
    def self.inner_divider(screen : Screen, inner : Rect, y : Int32, bg : Color = Theme.bg,
                           border : Color = Theme.border) : Nil
      return if inner.w <= 0 || y < inner.y || y >= inner.bottom
      screen.cell(inner.x - 1, y, TEE_L, border, bg) # left frame border
      screen.hline(inner.x, y, inner.w, fg: border, bg: bg)
      screen.cell(inner.right, y, TEE_R, border, bg) # right frame border
    end

    # The outline colour for a body pane: subtle gold when focused, hairline grey
    # at rest. The one place this mapping lives.
    def self.pane_border(focused : Bool) : Color
      focused ? Theme.focus_gold : Theme.border
    end

    OPTION_CUE       = " ‹/›"
    OPTION_CUE_WIDTH = Screen.draw_width(OPTION_CUE)

    def self.options_fit?(options : Array(String), room : Int32) : Bool
      options.each do |option|
        room -= 2 # pads
        return false if room < 0
        room -= Screen.draw_width_upto(option, room + 1)
        return false if room < 0
      end
      true
    end

    # One `label: opt opt opt ‹/›` option row — the control every rule form and config popup
    # uses for a choice the ←/→ keys walk. Returns the x past what it drew.
    #
    # Three dialects had grown for this. Four rule forms carried a byte-identical private copy
    # (the strip below); the OAST provider form and the Scope form's `kind:` row drew ONLY the
    # lit value, so an operator could not see that other choices existed; and the Miner and
    # Sequencer configs drew the value with `‹/›` in the value's own colour, unconditionally.
    #
    # The rule this settles on is neither "always a strip" nor "always the value". A strip is
    # how a choice advertises itself, so it wins WHEN IT FITS — but `MAX_REQ_CHOICES` is eight
    # numbers plus `uncapped`, and forcing that into a 72-column card would push the row off
    # its own edge. So: measure, draw the strip if there is room, otherwise fall back to the
    # lit value alone. One renderer, one look wherever the width allows it, and the fallback is
    # a width response rather than a per-file opinion.
    #
    # `right` is the exclusive right edge the row may use (a card's `box.right - 2`).
    # The `‹/›` cue is drawn ONLY when the row has focus — it names keys that do nothing
    # anywhere else, and several of these forms used to show it on every row at once.
    # `value_x` pins the options to a fixed column instead of letting them follow the label.
    # Only the Sequencer's config passes one: its rows share a value column with a text field,
    # and dropping the alignment to gain the shared renderer would have been a trade in the
    # wrong direction. Where a form has no such column — everywhere else — the options sit one
    # cell past the label, as they always have.
    def self.option_cycle(screen : Screen, x : Int32, y : Int32, right : Int32, bg : Color,
                          label : String, options : Array(String), selected : Int32,
                          focused : Bool, value_x : Int32? = nil,
                          lit : Color? = nil) : Int32
      return x if right <= x
      # Leave room for a wide glyph and the ellipsis when a label or
      # fixed column no longer fits. The optional cue yields first.
      value = options[selected]? || ""
      reserve = Screen.draw_width_upto(value, 3).clamp(1, 3)
      tx = (value_x || x + Screen.draw_width(label) + 1).clamp(x, {x, right - reserve}.max)
      screen.text(x, y, label, Theme.muted, bg, width: tx - x - 1)
      cue_w = OPTION_CUE_WIDTH
      cue_w = 0 unless focused && right - tx >= reserve + cue_w
      # `lit` overrides the colour of the CHOSEN option. One caller needs it: the Probe active
      # scan's `unsafe methods:` row, where the chosen state can put DELETE on the wire and has
      # to shout in red. Passing the colour beats repainting the option afterwards, which would
      # mean re-deriving the x this method already knows.
      lit_col = lit || (focused ? Theme.text_bright : Theme.accent)
      if options_fit?(options, right - tx - cue_w)
        options.each_with_index do |opt, i|
          on = i == selected
          tx = screen.text(tx, y, " #{opt} ", on ? lit_col : Theme.muted, bg,
            on ? Attribute::Bold : Attribute::None)
        end
      else
        # Clipped to the room left of the cue: a value wider than the row (a long Discover
        # start path) otherwise ran over the card border (#1373).
        tx = screen.text(tx, y, value, lit_col, bg, Attribute::Bold, width: right - tx - cue_w)
      end
      cue_w.zero? ? tx : screen.text(tx, y, OPTION_CUE, Theme.muted, bg)
    end

    # A right-anchored run of BARE text chips — no fill, one column of gap, each dropped
    # whole when it would cross `min_x`. `chips` is right-to-left: the first entry is the
    # rightmost, matching `right_badge_hit`'s convention. Returns the leftmost x actually
    # drawn, or `right_edge + 1` when nothing fit, so the caller can size what sits left of it.
    #
    # This is the filter-bar cluster four views had each written out: History's
    # `count · s scope · ⌁follow`, Sitemap's `count · s scope · g:fold`, and the bare
    # `count · s scope` in Issues and Probe. Same shape, four copies, and they had already
    # drifted on the gap — a TWO-column step after the count, a ONE-column step between the
    # chips, in the same method. `toggle_badge` is not this: it fills a `" NAME "` pill,
    # where these are plain fg-coloured words on the bar.
    def self.right_text_chain(screen : Screen, right_edge : Int32, y : Int32, min_x : Int32,
                              chips : Array({String, Color}), bg : Color = Theme.bg) : Int32
      x = right_edge + 1
      chips.each do |(text, color)|
        w = Screen.draw_width(text)
        left = x - 1 - w
        next if left < min_x # drop this one, keep trying the shorter ones further left
        screen.text(left, y, text, color, bg)
        x = left
      end
      x
    end

    # Hit-test for a `right_text_chain` run. `chips` is `{id, text}` in the SAME right-to-left
    # order the draw takes, so a caller can build ONE tagged list and map it for each. Miss →
    # nil. Pure geometry — no Screen.
    #
    # `next`, not `break`, for the reason `right_badge_hit` spells out: the draw does not stop
    # at the first chip that would cross `min_x`, it drops that one and keeps going, so a
    # shorter chip further left still lands on a narrow bar and must still be clickable.
    def self.right_text_chain_hit(mx : Int32, my : Int32, y : Int32, right_edge : Int32,
                                  min_x : Int32, chips : Array({Symbol, String})) : Symbol?
      return nil if my != y
      x = right_edge + 1
      chips.each do |(id, text)|
        w = Screen.draw_width(text)
        left = x - 1 - w
        next if left < min_x
        return id if mx >= left && mx < left + w
        x = left
      end
      nil
    end

    # A filled severity/status pill: the label inked in the canvas colour ON `color`, bold.
    # `Frame.chip`'s lit/muted pair cannot express this — the fill IS the datum here (a
    # severity's own hue), not an on/off state — which is why Issues and Probe each grew a
    # private `chip` for it. They were byte-identical.
    def self.tag_chip(screen : Screen, x : Int32, y : Int32, label : String, color : Color) : Int32
      screen.text(x, y, label, Theme.bg, color, Attribute::Bold)
    end

    # A left-aligned mode/toggle chip at (x,y), returning the x past it. `lit` (active)
    # paints bright text on an accent fill; off is a muted, background-less label. Used
    # for toggle chips on a pane's top border (e.g. the Comparer's ` REQ `/` RES `).
    def self.chip(screen : Screen, x : Int32, y : Int32, label : String, lit : Bool) : Int32
      screen.text(x, y, label, lit ? Theme.text_bright : Theme.muted, lit ? Theme.accent_bg : Theme.bg)
    end

    # One right-aligned toggle badge for a top border, ending just before `right_edge`
    # (exclusive). Renders " NAME ", lit (accent bg) when `on`, muted with NO
    # background when off — so a disabled toggle is a quiet hint of the state it would set. Returns the badge's left x (chain the next badge to its left there), or
    # `right_edge` unchanged when it doesn't fit (nothing drawn).
    def self.toggle_badge(screen : Screen, right_edge : Int32, y : Int32, min_x : Int32,
                          name : String, on : Bool) : Int32
      text = badge_text(name)
      x = right_edge - Screen.draw_width(text)
      return right_edge if x < min_x
      screen.text(x, y, text, on ? Theme.text_bright : Theme.muted, on ? Theme.accent_bg : Theme.bg)
      x
    end

    # A right-chained badge that reports STATE rather than an on/off toggle, so it carries its
    # own colours instead of `toggle_badge`'s lit/muted pair. Same `" NAME "` geometry, so
    # it chains with the others and hit-tests through `right_badge_hit` unchanged.
    #
    # For a chip whose NAME is the state (Repeater's ` WS ` / ` HTTP/1.1 ` transport), muted-when-off is
    # the wrong dress: there is no "off", and a grey chip reads as a disabled one. Callers pass
    # a fill so the resting state is still legible and an exceptional state can shout.
    def self.state_badge(screen : Screen, right_edge : Int32, y : Int32, min_x : Int32,
                         name : String, fg : Color, bg : Color,
                         attr : Attribute = Attribute::None) : Int32
      text = badge_text(name)
      x = right_edge - Screen.draw_width(text)
      return right_edge if x < min_x
      screen.text(x, y, text, fg, bg, attr)
      x
    end

    # READ/INS mode chip on an editor pane's top border (Repeater REQUEST, Decoder INPUT,
    # Notes, …). Both are plain labels of the pane's mode: READ muted, INS lit (the keys that
    # switch them, `i`/↵ and esc, are the footer's job). Clickable via `mode_badge_hit`. Returns
    # the badge's left x for chaining, or `right_edge` when it doesn't fit.
    #
    # `insert` must be the pane's REAL mode — never `focused && insert?`. The two labels are
    # different WIDTHS (" READ " is 6 cells, " INS " is 5), and `mode_badge_hit` is called from a
    # click handler that has no idea which pane had focus when the frame was drawn; every caller's
    # hit-test therefore passes the bare mode. Gating the label on focus desynchronised the two:
    # a pane that retained INS while focus moved away (no view exits insert on a focus change)
    # drew the wider READ chip over a 5-cell hit rect — dead cells on its left — and a click
    # on a chip reading "READ" ran the INS branch and turned insert OFF. Focus belongs in the
    # BORDER (`Frame.pane_border(focused, insert:)`), not in this label.
    def self.mode_badge(screen : Screen, right_edge : Int32, y : Int32, min_x : Int32,
                        insert : Bool) : Int32
      text = mode_badge_label(insert)
      x = right_edge - Screen.draw_width(text)
      return right_edge if x < min_x
      if insert
        screen.text(x, y, text, Theme.text_bright, Theme.accent_bg)
      else
        screen.text(x, y, text, Theme.muted, Theme.bg)
      end
      x
    end

    UNSAVED_LABEL = " ● unsaved "

    # An editor's text could not be stored, ending at `right_edge`. Returns the x it starts at,
    # or `right_edge` when it does not fit. Says a state and takes no click.
    def self.unsaved_badge(screen : Screen, right_edge : Int32, y : Int32, min_x : Int32) : Int32
      x = right_edge - Screen.draw_width(UNSAVED_LABEL)
      return right_edge if x < min_x
      screen.text(x, y, UNSAVED_LABEL, Theme.yellow, Theme.bg)
      x
    end

    # Label drawn by `mode_badge` / measured by `mode_badge_hit`. Keep geometry in one place —
    # every caller derives its x, its hit rect and its chained neighbours from this string, so
    # the width is free to change here and nowhere else.
    #
    # READ, not the "NOR" this used to paint. The rest of gori — the Help tab, the tutorial, the
    # CLI's own `--help` — has always called this mode READ, in seventeen user-facing strings,
    # while the only place a user ever SAW the name spelled it NOR. The tutorial is where the
    # two met: its Edit lesson teaches "Editors open in READ … esc returns to READ" with this
    # badge painted a few cells away reading "↵:NOR", which is a poor first lesson in a
    # vocabulary. One name, and it is the one the prose already uses.
    def self.mode_badge_label(insert : Bool) : String
      insert ? " INS " : " READ "
    end

    # The padded run every border badge draws and hit-tests: ` NAME `. A badge used to spell
    # its chord too (` ^R:SEND `, ` ⇧D:DIFF `, ` ␣Pt:TLS default `), so three panes' borders
    # carried a dozen keys in five notations before any data. The border now states what IS
    # (the protocol, the mode, a lit toggle); the key that changes it is the focused pane's
    # footer's job, through `{verb.id}` tokens that follow a rebind.
    def self.badge_text(name : String) : String
      " #{name} "
    end

    private def self.badge_width(name : String) : Int32
      Screen.printable_ascii?(name) ? name.bytesize + 2 : Screen.draw_width(badge_text(name))
    end

    # Hit-test for a single `mode_badge` at the same geometry as draw. Miss → false.
    def self.mode_badge_hit(mx : Int32, my : Int32, y : Int32, right_edge : Int32,
                            min_x : Int32, insert : Bool) : Bool
      return false if my != y
      text = mode_badge_label(insert)
      x = right_edge - Screen.draw_width(text)
      return false if x < min_x
      mx >= x && mx < right_edge
    end

    # Left edge after a `mode_badge` — the right_edge for whatever chains further left of it.
    # Mirrors `mode_badge`'s own return, unchanged edge and all, so a hit-test can follow the
    # chain past the mode chip the way the Repeater's ` ^K:MARK ` is drawn past it.
    def self.mode_badge_edge(right_edge : Int32, min_x : Int32, insert : Bool) : Int32
      x = right_edge - Screen.draw_width(mode_badge_label(insert))
      x < min_x ? right_edge : x
    end

    # Left edge after a right-chained `toggle_badge`/`action_badge` run — the right_edge
    # to pass the next (leftward) badge, including `mode_badge`. Same skip-past-min_x rule
    # as draw/hit. Pure geometry for chrome hit-tests that need to chain mode after others.
    def self.right_badge_edge(right_edge : Int32, min_x : Int32,
                              badges : Array({Symbol, String})) : Int32
      edge = right_edge
      badges.each do |(_, name)|
        x = edge - badge_width(name)
        next if x < min_x # `next`, not `break` — see right_badge_hit
        edge = x
      end
      edge
    end

    # The one PRIMARY-action badge on a pane's top border — the button that actually fires
    # the request: Repeater's ` SEND `, Fuzzer's ` RUN `. Geometry + text are identical
    # to `toggle_badge` (same " NAME " string), so a click still hit-tests through
    # `right_badge_hit` and neighbours chain off the returned left x unchanged. Only the
    # dress differs: a solid gold pill with auto-contrast ink + bold when `ready`, so the
    # trigger reads as a filled button that stands apart from the muted toggles beside it;
    # a recessed accent-band pill (shortcut still legible) while the action is in flight, so
    # ^R/^X stay discoverable. Returns the badge's left x, or `right_edge` when it doesn't fit.
    def self.action_badge(screen : Screen, right_edge : Int32, y : Int32, min_x : Int32,
                          name : String, ready : Bool) : Int32
      text = badge_text(name)
      x = right_edge - Screen.draw_width(text)
      return right_edge if x < min_x
      if ready
        screen.text(x, y, text, Theme.ink_on(Theme.focus_gold), Theme.focus_gold, Attribute::Bold)
      else
        screen.text(x, y, text, Theme.muted, Theme.accent_bg)
      end
      x
    end

    # Hit-test for a left-to-right run of `Frame.chip` labels. `chips` is
    # `{id, label}` in draw order; each chip is followed by a 1-col gap (matching
    # the `+ 1` callers use after `Frame.chip`). Miss → nil. Pure geometry — no Screen.
    #
    # `limit` (exclusive) mirrors a caller that STOPS drawing at the first chip which would
    # cross it. `Frame.chip` does not clip itself, so most runs have no limit and none is
    # passed; the Repeater's RESPONSE cluster does, because that pane is half-width and the
    # run used to spill through the card's own '╮'. Without this the hit walked all three
    # chips regardless, so below ~88 columns ` ^X:hex ` and ` p:pretty ` kept 9 and 10 live
    # cells on and past a border with nothing painted on them.
    def self.left_chip_hit(mx : Int32, my : Int32, y : Int32, start_x : Int32,
                           chips : Array({Symbol, String}), limit : Int32? = nil) : Symbol?
      return nil if my != y
      x = start_x
      chips.each do |(id, label)|
        stop = x + Screen.draw_width(label)
        break if limit && stop > limit
        return id if mx >= x && mx < stop
        x = stop + 1
      end
      nil
    end

    # Hit-test for a right-chained `Frame.toggle_badge` run. `badges` is
    # `{id, name}` in **right-to-left** order (first entry is rightmost,
    # matching successive `toggle_badge` calls that pass the previous return as
    # the next right_edge). Labels are `badge_text(name)`. A badge that
    # would sit left of `min_x` is skipped (same as draw). Miss → nil.
    #
    # `next`, not `break`, and that is the whole point: `toggle_badge` returns its
    # `right_edge` UNCHANGED when it does not fit, so the chain keeps going and a shorter
    # badge further along still draws at that same edge. This loop used to `break` while
    # claiming "(same as draw)" in the line above — so on the Repeater's request border, at a
    # width where ` SEND ` (6) does not fit but ` CL ` (4) does, CL was drawn and
    # un-clickable, and every badge left of it hit-tested against an edge that never moved.
    def self.right_badge_hit(mx : Int32, my : Int32, y : Int32, right_edge : Int32, min_x : Int32,
                             badges : Array({Symbol, String})) : Symbol?
      return nil if my != y
      edge = right_edge
      badges.each do |(id, name)|
        x = edge - badge_width(name)
        next if x < min_x
        return id if mx >= x && mx < edge
        edge = x
      end
      nil
    end

    # The theme swatch: a strip in the theme's OWN palette (not the active one), its canvas
    # colour framing five accent ticks, so a theme is previewed without making it active.
    SWATCH_W = 7

    def self.theme_swatch(screen : Screen, x : Int32, y : Int32, name : String) : Nil
      pal = Theme.palette(name)
      return unless pal
      ticks = {pal.accent, pal.green, pal.yellow, pal.red, pal.syn_header}
      screen.cell(x, y, ' ', pal.bg, pal.bg)
      ticks.each_with_index { |c, i| screen.cell(x + 1 + i, y, '█', c, pal.bg) }
      screen.cell(x + 6, y, ' ', pal.bg, pal.bg)
    end

    # The selection band on row `y` of a bordered card `box`: the row inside the border filled
    # with the accent band when `selected` (the panel otherwise) and the `▎` bar in its first
    # cell. Returns that fill, for the row's own text.
    # Pass prefilled only for a fresh panel row already cleared by Frame.card.
    def self.row_band(screen : Screen, box : Rect, y : Int32, selected : Bool, *, prefilled : Bool = false) : Color
      bg = selected ? Theme.accent_bg : Theme.panel
      return bg if box.w < 3 || y <= box.y || y >= box.bottom - 1
      screen.fill(Rect.new(box.x + 1, y, box.w - 2, 1), bg) if selected || !prefilled
      screen.cell(box.x + 1, y, selected ? '▎' : ' ', Theme.accent, bg)
      bg
    end

    # One row of a theme picker `w` cells wide: the selection band and bar, a radio, the name,
    # and the swatch right-aligned — one cell short of the row's end when `gauge_col` leaves
    # its last column to a scroll gauge drawn inside the list.
    def self.theme_row(screen : Screen, x : Int32, y : Int32, w : Int32, name : String,
                       selected : Bool, gauge_col : Bool = false) : Nil
      bg = selected ? Theme.accent_bg : Theme.panel
      room = w - (gauge_col ? 1 : 0)
      return if room <= 0
      screen.fill(Rect.new(x, y, room, 1), bg)
      screen.cell(x, y, selected ? '▎' : ' ', Theme.accent, bg)
      return if room < 3
      screen.cell(x + 2, y, selected ? '◉' : '◯', selected ? Theme.accent : Theme.muted, bg)
      name_w = room - 4
      swatch = name_w >= SWATCH_W + 2 # one name cell and a gap
      name_w -= SWATCH_W + 1 if swatch
      screen.text(x + 4, y, name, selected ? Theme.text_bright : Theme.text, bg, width: name_w)
      theme_swatch(screen, x + room - SWATCH_W, y, name) if swatch
    end
  end
end
