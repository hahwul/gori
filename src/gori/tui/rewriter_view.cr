require "./screen"
require "./subtab_sidebar"
require "./fmt"
require "./theme"
require "./row_filter"
require "./frame"
require "./text_area"
require "./read_pane"
require "../rules/stub"
require "../store"
require "../bindings"

module Gori::Tui
  # The Rewriter tab body: a scrollable Match & Replace rule list on top, and a
  # Caido-style live preview pair underneath (editable sample HTTP | transformed).
  # Stateless for the list (controller owns selection/scroll); layout helpers keep
  # render and click hit-tests on the same geometry.
  class RewriterView
    property on_scroll : Proc(Scrollbars::Position, Nil)?

    # Minimum heights before the preview pair is shown (narrow terminals keep the list only).
    LIST_MIN_H    = 4
    PREVIEW_MIN_H = 6

    # The Rewriter body's sub-tabs (#501). A sub-tab strip rather than a fifth top-level tab:
    # the strip is already carrying four hidden tabs whose order is load-bearing, and this is
    # a REWRITE — `extract` reads a value, `rules` writes it, and `bindings` is the readout
    # that says whether the first one worked. Splitting them across the tab bar would have
    # hidden that they are one workflow.
    SUBS       = [:rules, :extract, :bindings]
    SUB_LABELS = ["Rules", "Extract", "Bindings"]
    SUB_H      = 1
    # The rules card's border title. Named because the controller hangs the resting filter
    # label off its end (`Frame.after_title`).
    RULES_TITLE = "MATCH & REPLACE"
    # Below this the three chips want the row to themselves and the `↹ switch` hint is dropped.
    SUB_HINT_MIN_W = 56

    MIN_WIDTH = 6

    private def drawable?(rect : Rect) : Bool
      rect.w >= MIN_WIDTH && rect.h >= 2
    end

    def initialize(@filter : RowFilter = RowFilter.new)
    end

    # The horizontal filter precedes the strip. In sidebar mode it only
    # takes space from Rules, so opening it cannot move the page targets.
    private def below_filter(rect : Rect, rules : Bool) : Rect
      return rect unless rules && @filter.shown? && rect.h > 1
      Rect.new(rect.x, rect.y + 1, rect.w, rect.h - 1)
    end

    def sub_layout(rect : Rect, *, rules : Bool = true) : {Rect, Rect}
      if sidebar = SubtabSidebar.layout(:rewriter, rect)
        return {sidebar.rect, below_filter(sidebar.content, rules)}
      end
      rect = below_filter(rect, rules)
      empty = Rect.new(rect.x, rect.y, 0, 0)
      return {empty, empty} if rect.w < MIN_WIDTH
      return {empty, rect} if rect.h <= SUB_H + 1
      {Rect.new(rect.x, rect.y, rect.w, SUB_H),
       Rect.new(rect.x, rect.y + SUB_H, rect.w, rect.h - SUB_H)}
    end

    # Split the body into {list, preview_in, preview_out}. Empty preview rects when
    # the body is too short to host both a usable list and a preview pair.
    def layout(outer : Rect) : {Rect, Rect, Rect}
      _, rect = sub_layout(outer)
      empty = Rect.new(rect.x, rect.y, 0, 0)
      return {rect, empty, empty} if rect.w < 20 || rect.h < LIST_MIN_H + PREVIEW_MIN_H
      list_h = {rect.h * 45 // 100, LIST_MIN_H}.max
      list_h = {list_h, rect.h - PREVIEW_MIN_H}.min
      preview_h = rect.h - list_h
      list = Rect.new(rect.x, rect.y, rect.w, list_h)
      prev = Rect.new(rect.x, rect.y + list_h, rect.w, preview_h)
      mid = {prev.w // 2, 10}.max
      mid = prev.w - 10 if mid > prev.w - 10 && prev.w >= 20
      in_r = Rect.new(prev.x, prev.y, mid, prev.h)
      out_r = Rect.new(prev.x + mid, prev.y, {prev.w - mid, 0}.max, prev.h)
      {list, in_r, out_r}
    end

    def preview_shown?(rect : Rect) : Bool
      _, pin, _ = layout(rect)
      pin.w > 0 && pin.h > 0
    end

    # Which pane contains (mx,my): :list | :preview_in | :preview_out | nil.
    def pane_at(rect : Rect, mx : Int32, my : Int32) : Symbol?
      return nil unless drawable?(rect)
      list, pin, pout = layout(rect)
      return :list if list.contains?(mx, my)
      return :preview_in if pin.w > 0 && pin.contains?(mx, my)
      return :preview_out if pout.w > 0 && pout.contains?(mx, my)
      nil
    end

    # `empty_hint` is the empty list's one line. The controller hands it in already resolved
    # through the keymap (`TabController#keys`), because the view has no registry and the
    # line names a chord — the literal default here is for a registry-less render.
    def render(screen : Screen, rect : Rect, rules : Array(Store::MatchRule), sel : Int32,
               scroll : Int32, total : Int32, focus : Symbol, body_focused : Bool,
               preview_input : TextArea, preview_out : ReadPane,
               target : Store::RuleTarget = Store::RuleTarget::Request, host : String = "",
               empty_hint : String = "no rules — a add · p preset") : Nil
      @meta_x = nil
      return unless drawable?(rect)
      if @filter.shown?
        area = SubtabSidebar.layout(:rewriter, rect).try(&.content) || rect
        @filter.render_bar(screen, Rect.new(area.x + 1, area.y, area.w - 2, 1))
      end
      render_sub_strip(screen, rect, :rules)
      list_r, pin_r, pout_r = layout(rect)
      render_list(screen, list_r, rules, sel, scroll, total,
        body_focused && focus == :list, empty_hint)
      unless pin_r.empty?
        render_preview_input(screen, pin_r, preview_input, body_focused && focus == :preview_in, target)
        render_preview_output(screen, pout_r, preview_out, body_focused && focus == :preview_out, target, host)
      end
    end

    # The `extract` sub-tab: one row per extract rule, `NAME ⟵ when ⟵ descriptor @host`.
    # No preview pair — a rule's live answer is the `bindings` sub-tab, which shows whether
    # the selector actually hit rather than what a rewrite would look like.
    def render_extract(screen : Screen, rect : Rect, rules : Array(Store::ExtractRule),
                       bound : Set(String), sel : Int32, scroll : Int32, body_focused : Bool,
                       empty_hint : String = "no extract rules — press a to add one, then log in from a Repeater tab") : Nil
      @meta_x = nil
      return unless drawable?(rect)
      render_sub_strip(screen, rect, :extract)
      _, body = sub_layout(rect, rules: false)
      # No border TITLE: the sub-strip immediately above reads `Extract`. The `Rules` pane keeps
      # its `MATCH & REPLACE` title because that names what the rules DO — it is not the chip
      # said twice, which is the only thing being dropped here.
      Frame.card(screen, body, bg: Theme.bg, border: Frame.pane_border(body_focused))
      inner = body.inset(1, 1)
      return if inner.empty?
      if rules.empty?
        screen.text(inner.x, inner.y, empty_hint, Theme.muted, Theme.bg, width: inner.w)
        return
      end
      (0...inner.h).each do |i|
        idx = scroll + i
        break if idx >= rules.size
        render_extract_row(screen, inner, rules[idx], bound.includes?(rules[idx].name),
          inner.y + i, idx == sel, body_focused)
      end
      Frame.scroll_gauge(screen, inner, rules.size, scroll, body_focused, native_click: true) { |pos| @on_scroll.try(&.call(pos)) }
    end

    # The `bindings` sub-tab: the debugging readout. Name, bound?, descriptor, host scope,
    # when it was last written, and the value MASKED — never in full, and never anywhere a
    # log line or an event message could pick it up.
    def render_bindings(screen : Screen, rect : Rect, rows : Array(Bindings::Row),
                        sel : Int32, scroll : Int32, body_focused : Bool, now : Time) : Nil
      @meta_x = nil
      return unless drawable?(rect)
      render_sub_strip(screen, rect, :bindings)
      _, body = sub_layout(rect, rules: false)
      # No border TITLE — the sub-strip above already reads `Bindings`. See render_extract.
      Frame.card(screen, body, bg: Theme.bg, border: Frame.pane_border(body_focused))
      inner = body.inset(1, 1)
      return if inner.empty?
      if rows.empty?
        screen.text(inner.x, inner.y, "no bindings — an extract rule declares one",
          Theme.muted, Theme.bg, width: inner.w)
        return
      end
      (0...inner.h).each do |i|
        idx = scroll + i
        break if idx >= rows.size
        render_binding_row(screen, inner, rows[idx], inner.y + i, idx == sel, body_focused, now)
      end
      Frame.scroll_gauge(screen, inner, rows.size, scroll, body_focused, native_click: true) { |pos| @on_scroll.try(&.call(pos)) }
    end

    # The same strip Project and Probe draw (`Chrome.render_tab_strip`), so the chips have one
    # look and one hit-test. Never the focused dress: this strip is not a focus stop, the
    # sub-tab ring rides the shell's focus-ring hook (`RewriterController#pane_advance`), which
    # is what the `↹ switch` at the row's far end says.
    private def render_sub_strip(screen : Screen, rect : Rect, active : Symbol) : Nil
      if sidebar = SubtabSidebar.layout(:rewriter, rect)
        sidebar.render(screen, SUB_LABELS, SUBS.index(active) || 0, false, 0)
        screen.text(sidebar.rect.x + 1, sidebar.rect.bottom - 1, "↹ switch", Theme.muted, Theme.panel)
        return
      end
      strip, _ = sub_layout(rect, rules: active == :rules)
      return if strip.empty?
      screen.fill(strip, Theme.bg)
      Chrome.render_tab_strip(screen, strip, SUB_LABELS, SUBS.index(active) || 0, false)
      hint = "↹ switch"
      screen.text(strip.right - hint.size - 1, strip.y, hint, Theme.muted, Theme.bg) if strip.w >= SUB_HINT_MIN_W
    end

    private def render_extract_row(screen : Screen, rect : Rect, rule : Store::ExtractRule,
                                   bound : Bool, py : Int32, selected : Bool, focused : Bool) : Nil
      bg = selected ? (focused ? Theme.accent_bg : Theme.selection_dim) : Theme.bg
      screen.fill(Rect.new(rect.x, py, rect.w, 1), bg)
      screen.cell(rect.x, py, selected ? '▎' : ' ', Theme.accent, bg)
      x = rect.x + 2
      screen.cell(x, py, rule.enabled? ? '✓' : '·', rule.enabled? ? Theme.accent : Theme.muted, bg)
      x += 2
      # The name paints like the `$KEY` token it IS — known once bound, unknown until then,
      # the same two colours the editors use. That is the operator's answer to "did my login
      # actually bind it" without leaving the row.
      nm = Env.spell(rule.name, Env::Namespace::Bind)
      # `width:` like every other run on the row: an unclipped draw of a name the operator
      # typed paints straight through the card's right hairline on a narrow terminal.
      x = screen.text(x, py, nm, bound ? Theme.env_known : Theme.env_unknown, bg,
        bound ? Attribute::None : Attribute::Italic, width: {rect.right - x, 0}.max) + 1
      return if x >= rect.right
      fg = rule.enabled? ? (selected ? Theme.text_bright : Theme.text) : Theme.muted
      render_extract_details(screen, rect, rule, x, py, fg, bg)
    end

    private def render_extract_details(screen : Screen, rect : Rect, rule : Store::ExtractRule,
                                       x : Int32, py : Int32, fg : Color, bg : Color) : Nil
      cond = rule.match_filter.presence || "any message"
      x = clipped(screen, rect, x, py, "⟵ #{display_prefix(cond, rect.right - x)}", fg, bg)
      return if x >= rect.right
      x = clipped(screen, rect, x, py, "⟵ #{rule.token_loc.label}", fg, bg)
      return if x >= rect.right || rule.host.empty?
      clipped(screen, rect, x, py, "@#{display_prefix(rule.host, rect.right - x)}", Theme.muted, bg)
    end

    # Draw one clipped run and answer where the next one starts. Returns `x` unchanged once
    # the row is full, so a following run draws nothing rather than wrapping.
    #
    # Where the next run starts is what `screen.text` RETURNS — the x it reached, in columns.
    # Deriving it again as `x + text.size + 1` counted characters, so a run holding Hangul (a
    # `$세션토큰` binding, a `path:/로그인` filter) advanced by half its cells and the run
    # after it was drawn back over the one before: `$세션 ⟵ path:/로그⟵ jsonpath $.토`.
    private def clipped(screen : Screen, rect : Rect, x : Int32, py : Int32,
                        text : String, fg : Color, bg : Color) : Int32
      return x if x >= rect.right
      screen.text(x, py, text, fg, bg, width: {rect.right - x, 0}.max) + 1
    end

    private def render_binding_row(screen : Screen, rect : Rect, row : Bindings::Row,
                                   py : Int32, selected : Bool, focused : Bool, now : Time) : Nil
      bg = selected ? (focused ? Theme.accent_bg : Theme.selection_dim) : Theme.bg
      screen.fill(Rect.new(rect.x, py, rect.w, 1), bg)
      screen.cell(rect.x, py, selected ? '▎' : ' ', Theme.accent, bg)
      x = rect.x + 2
      nm = Env.spell(row.name, Env::Namespace::Bind)
      x = screen.text(x, py, nm, row.bound? ? Theme.env_known : Theme.env_unknown, bg,
        row.bound? ? Attribute::None : Attribute::Italic, width: {rect.right - x, 0}.max) + 1
      # WHICH TABLE this row is. `rows` emits one row per (rule, table it writes), so a rule
      # two session slots claim is two rows here — and with the slot undrawn they were
      # character-for-character identical apart from a masked preview, which is exactly the
      # pair an operator most needs to tell apart. `as NAME` is the spelling the Repeater's
      # send-context readout already uses; an unclaimed rule has one row and no tag.
      return if x >= rect.right
      if slot = row.slot
        x = clipped(screen, rect, x, py, "as #{display_prefix(slot, rect.right - x)}", Theme.accent, bg)
        return if x >= rect.right
      end
      # `preview`, never the value: this row is the ONE place the operator sees a binding at
      # all, and it is still masked. The full value exists only in the captured traffic it
      # came from, where P7 says it must stay readable.
      x = screen.text(x, py, row.preview, row.bound? ? Theme.text : Theme.muted, bg,
        width: {rect.right - x, 0}.max) + 2
      if x < rect.right
        age = binding_status(row, now)
        x = screen.text(x, py, age, Theme.muted, bg, width: {rect.right - x, 0}.max) + 2
      end
      screen.text(x, py, row.descriptor, Theme.muted, bg, width: {rect.right - x, 0}.max) if x < rect.right
    end

    private def binding_status(row : Bindings::Row, now : Time) : String
      return "rule off" unless row.enabled
      (t = row.bound_at) ? Fmt.ago_phrase(now - t) : "waiting"
    end

    # Visible rows in the extract / bindings list card.
    def sub_row_capacity(rect : Rect) : Int32
      _, body = sub_layout(rect, rules: false)
      {body.inset(1, 1).h, 0}.max
    end

    def sub_row_at(rect : Rect, mx : Int32, my : Int32, scroll : Int32, count : Int32) : Int32?
      _, body = sub_layout(rect, rules: false)
      inner = body.inset(1, 1)
      return nil if inner.empty? || !inner.contains?(mx, my)
      idx = scroll + (my - inner.y)
      idx < count ? idx : nil
    end

    # The row a click on a list's scroll gauge asks for. Three lists here — the RULES list
    # (its own `layout` card, note-aware) and the two flat sub-tab lists — all with a scroll
    # DERIVED from their selection, so all three answer with a selection.
    def gauge_row_at(rect : Rect, mx : Int32, my : Int32, count : Int32) : Int32?
      _, body = sub_layout(rect, rules: false)
      Frame.scroll_gauge_row(body.inset(1, 1), count, mx, my)
    end

    # The RULES list's own gauge: the card is `layout`'s first rect.
    def rules_gauge_row_at(rect : Rect, mx : Int32, my : Int32, count : Int32) : Int32?
      list_r, _, _ = layout(rect)
      inner = list_r.inset(1, 1)
      return nil if inner.empty?
      Frame.scroll_gauge_row(inner, count, mx, my)
    end

    # The sub-tab whose strip label contains (mx,my), or nil.
    # `active` is the sub-tab the strip was drawn for: the chips are laid out around it.
    def sub_at(rect : Rect, mx : Int32, my : Int32, active : Symbol) : Symbol?
      if sidebar = SubtabSidebar.layout(:rewriter, rect)
        return sidebar.index_at(mx, my, SUBS.size, SUBS.index(active) || 0, 0).try { |i| SUBS[i] }
      end
      strip, _ = sub_layout(rect, rules: active == :rules)
      return nil if strip.empty?
      Chrome.strip_segments(strip, SUB_LABELS, SUBS.index(active) || 0).find { |(_, r)| r.contains?(mx, my) }.try { |(i, _)| SUBS[i] }
    end

    # Where the last frame drew the rules card's border count, or nil when it drew no card (or
    # no count). The controller hangs the resting filter label on the same border and keeps it
    # short of this.
    getter meta_x : Int32? = nil

    private def render_list(screen : Screen, rect : Rect, rules : Array(Store::MatchRule),
                            sel : Int32, scroll : Int32, total : Int32,
                            focused : Bool, empty_hint : String) : Nil
      return unless drawable?(rect)
      Frame.card(screen, rect, RULES_TITLE, bg: Theme.bg, border: Frame.pane_border(focused))
      # Every number off ONE list — see `RowFilter.count_meta`. `enabled` counts what rewrites
      # (`active?`): an inert rule is listed, never applied.
      enabled = globals = 0
      rules.each do |rule|
        enabled += 1 if rule.active?
        globals += 1 if rule.global?
      end
      meta = RowFilter.count_meta(enabled, rules.size, total)
      # How many of them come from the global library, so the split is legible even when the
      # list is scrolled past the `G` rows. Only when there ARE any — a project with none
      # should not pay border width to be told "0 global".
      meta = "#{globals} global · #{meta}" if globals > 0
      # Count rides the top border (right of the title), not a list row.
      @meta_x = Frame.border_meta(screen, rect, RULES_TITLE, meta)
      inner = rect.inset(1, 1)
      return if inner.empty?

      # Rows fill the card interior.
      list_top = inner.y
      list_h = inner.h

      if rules.empty?
        screen.text(inner.x, list_top, empty_hint, Theme.muted, Theme.bg, width: inner.w)
        return
      end

      (0...list_h).each do |i|
        idx = scroll + i
        break if idx >= rules.size
        render_row(screen, inner, rules[idx], list_top + i, idx == sel, focused)
      end
      # No-ops when everything fits.
      Frame.scroll_gauge(screen, Rect.new(inner.x, list_top, inner.w, list_h),
        rules.size, scroll, focused, native_click: true) { |pos| @on_scroll.try(&.call(pos)) }
    end

    private def render_row(screen : Screen, rect : Rect, rule : Store::MatchRule, py : Int32,
                           selected : Bool, focused : Bool) : Nil
      w = rect.w
      bg = selected ? (focused ? Theme.accent_bg : Theme.selection_dim) : Theme.bg
      screen.fill(Rect.new(rect.x, py, w, 1), bg)
      screen.cell(rect.x, py, selected ? '▎' : ' ', Theme.accent, bg)
      x = rect.x + 2
      screen.cell(x, py, rule_mark(rule), rule_mark_color(rule), bg)
      x += 2
      x = render_scope_badge(screen, rect, rule, x, py, bg)
      fg = rule.active? ? (selected ? Theme.text_bright : Theme.text) : Theme.muted
      return if x >= rect.right
      side = rule.unknown_target ? "???" : (rule.target.request? ? "REQ" : "RES")
      x = clipped(screen, rect, x, py, side, fg, bg)
      return if x >= rect.right
      x = clipped(screen, rect, x, py, Rules.op_tag(rule), fg, bg)
      render_rule_details(screen, rect, rule, x, py, fg, bg)
    end

    private def render_rule_details(screen : Screen, rect : Rect, rule : Store::MatchRule,
                                    x : Int32, py : Int32, fg : Color, bg : Color) : Nil
      # Column count, not character count — see `clipped` above. A rule named or scoped in
      # Hangul used to have its own name overwritten by the `@host` and the description
      # behind it.
      if x < rect.right && !rule.name.empty?
        x = clipped(screen, rect, x, py, "[#{display_prefix(rule.name, rect.right - x)}]", Theme.accent, bg)
      end
      if x < rect.right && !rule.host.empty?
        x = clipped(screen, rect, x, py, "@#{display_prefix(rule.host, rect.right - x)}", Theme.muted, bg)
      end
      return if x >= rect.right
      width = rect.right - x
      desc = Rules.describe(rule) { |field| display_prefix(field, width) }
      screen.text(x, py, desc, fg, bg, width: width)
    end

    # Keep the final ellipsis decision with Screen.text, after the pieces
    # have been joined. One extra whole grapheme proves overflow even if
    # a wide glyph or a combining sequence straddles the last column.
    private def display_prefix(field : String, width : Int32) : String
      return field if field.bytesize <= width + 1
      return field.byte_slice(0, width + 1) if Screen.printable_prefix?(field, width + 1)
      bytes = 0
      field.each_grapheme.with_index do |g, i|
        bytes += g.bytesize
        break if i == width
      end
      field.byte_slice(0, bytes)
    end

    private def rule_mark(rule : Store::MatchRule) : Char
      return '?' if rule.inert?
      rule.enabled? ? '✓' : '·'
    end

    private def rule_mark_color(rule : Store::MatchRule) : Color
      rule.active? ? Theme.accent : Theme.muted
    end

    # WHERE the rule lives: `G` = the global library (every project), `P` = this project's own
    # table. `G*` means this project overrides the library's default for it — the ✓/· left of
    # the badge is then THIS project's answer, not the rule's, and without the mark two rows
    # meaning opposite things elsewhere would look identical here.
    #
    # Always three columns wide, so every field right of it stays aligned down the list.
    private def render_scope_badge(screen : Screen, rect : Rect, rule : Store::MatchRule, x : Int32,
                                   py : Int32, bg : Color) : Int32
      return x if x >= rect.right
      badge = rule.overridden? ? "#{rule.scope.badge}*" : rule.scope.badge
      screen.text(x, py, badge, rule.global? ? Theme.env_known : Theme.muted, bg, width: rect.right - x)
      x + 3
    end

    # The sample. Its badge is the SIDE the controller read off the sample's own first line
    # (`RewriterController#preview_target`), because that is what decides which half of the
    # rule list runs — and the pane that silently ran only the REQ half is exactly why it is
    # spelled out here rather than left to be inferred from the text.
    private def render_preview_input(screen : Screen, rect : Rect, ed : TextArea, focused : Bool,
                                     target : Store::RuleTarget) : Nil
      return if rect.w < 4 || rect.h < 2
      Frame.card(screen, rect, "PREVIEW INPUT", bg: Theme.bg, border: Frame.pane_border(focused))
      Frame.border_meta(screen, rect, "PREVIEW INPUT", target.request? ? "REQ" : "RES")
      body = rect.inset(1, 1)
      return if body.empty?
      # …and the syntax overlay follows it too: a pasted response painted with the REQUEST
      # highlighter reads its status line as a request line.
      ed.render(screen, body, cursor: focused, highlight: target.request? ? :request : :response,
        gauge: true, gauge_focused: focused)
    end

    # The transformed sample. The pane owns its scroll, caret, selection and gauge — this used
    # to be a plain windowed draw over a `String` with no caret at all, so the one pane that
    # shows what a rule DID to a message was the one you could not copy a line out of.
    private def render_preview_output(screen : Screen, rect : Rect, pane : ReadPane, focused : Bool,
                                      target : Store::RuleTarget, host : String) : Nil
      return if rect.w < 4 || rect.h < 2
      Frame.card(screen, rect, "PREVIEW OUTPUT", bg: Theme.bg, border: Frame.pane_border(focused))
      # Which half of the list ran, and WHICH HOST it ran them for — the two questions that
      # decide whether a rule fires here. `REQ`/`RES` is the same badge every rule ROW carries.
      #
      # The host half is not decoration. An empty host matches ONLY an unscoped rule
      # (`Rules.host_matches?`), and a response head carries no `Host:` line, so a rule scoped
      # `*.example.com` previews as a rule that changed nothing — indistinguishable from a
      # pattern that missed. Saying "unscoped only" is the difference between the pane
      # reporting a result and the pane reporting one it could not produce.
      side = target.request? ? "REQ" : "RES"
      Frame.border_meta(screen, rect, "PREVIEW OUTPUT",
        host.empty? ? "#{side} rules · unscoped only" : "#{side} rules @#{host}")
      body = rect.inset(1, 1)
      return if body.empty?
      pane.render(screen, body, focused)
    end

    # Visible row count inside the list card (for scroll clamping).
    def list_row_capacity(rect : Rect) : Int32
      list_r, _, _ = layout(rect)
      {list_r.inset(1, 1).h, 0}.max
    end

    # The rule index under (mx,my) in the list card.
    def row_at(rect : Rect, mx : Int32, my : Int32, scroll : Int32, count : Int32) : Int32?
      list_r, _, _ = layout(rect)
      inner = list_r.inset(1, 1)
      return nil unless inner.contains?(mx, my)
      idx = scroll + (my - inner.y)
      idx < count ? idx : nil
    end

    # Clickable content rect for the PREVIEW INPUT editor (inside the card border).
    def preview_input_body(rect : Rect) : Rect
      _, pin, _ = layout(rect)
      pin.empty? ? pin : pin.inset(1, 1)
    end

    def preview_output_body(rect : Rect) : Rect
      _, _, pout = layout(rect)
      pout.empty? ? pout : pout.inset(1, 1)
    end
  end
end
