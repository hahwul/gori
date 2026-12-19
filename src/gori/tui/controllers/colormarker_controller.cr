require "../tab_controller"
require "../colormarker_view"
require "../custom_colors_view"
require "../../store"
require "../../settings"
require "../../colormarker"
require "../viewport"
require "../row_filter"
require "../../plural"

module Gori::Tui
  # The Colormarker tab: two stacked panes. The POLICY list on top manages this project's
  # History row-colour rules (the shared Colormarker engine History's row loop reads live);
  # the CUSTOM COLORS list below manages the global palette of user-defined colours those rules
  # can paint with. Add/edit on either pane opens a modal (ColormarkerRuleOverlay /
  # CustomColorOverlay), wired in the runner like the Rewriter rule editor.
  #
  # Multi-pane like the Rewriter, and for the same reasons: `@focus` names the pane the keyboard
  # points at, the rule verbs' chords are gated on the policy pane being focused (a chord has no
  # `section:` to hide behind), and the colours pane's a/e/d are handled HERE rather than as
  # verbs — the two panes share `Verb::Scope::Colormarker`, and the keymap holds one verb per
  # chord per scope, so a/e/d could not bind twice.
  class ColormarkerController < TabController
    def initialize(host : Host)
      super(host)
      @view = ColormarkerView.new
      @colors_view = CustomColorsView.new
      @sel = 0
      # The rule under the cursor as `restore_selection` restores it: last drawn (for
      # `on_enter`) or noted by `before_external_change` (for the tick).
      @drawn_rule = nil.as({Store::RuleScope, Int64}?)
      @tick_anchor = nil.as({Store::RuleScope, Int64}?)
      @scroll = 0
      @color_sel = 0
      @color_scroll = 0
      @focus = :rules       # :rules | :colors
      @colors_shown = false # whether the body is tall enough to host the colours pane
      @last_body = Rect.new(0, 0, 0, 0)
      @filter = RowFilter.new # the POLICY list's `/` bar
      @view.on_scroll = ->(pos : Scrollbars::Position) do
        @focus = :rules
        @sel, @scroll = pos.row, pos.top
        nil
      end
      @colors_view.on_scroll = ->(pos : Scrollbars::Position) do
        @focus = :colors
        @color_sel, @color_scroll = pos.row, pos.top
        nil
      end
    end

    # --- the POLICY list's `/` filter ------------------------------------------------------
    # A LENS over `Colormarker#rules`: `rule_list` is what the cursor, the draw loop and every
    # verb walk, and every mutation below acts on the selected rule's ID, so a narrowing cannot
    # send one to the wrong row. The one exception is REORDERING, which is refused while a
    # query is held — "move up" over a list with rows hidden between the visible ones would
    # move the rule somewhere the screen cannot show, and precedence is the one thing on this
    # tab an operator reorders by watching it happen.
    def list_filter_editing? : Bool
      @focus == :rules && @filter.editing?
    end

    def handle_list_filter_key(ev : Termisu::Event::Key) : Bool
      prev = selected_rule_key
      @filter.handle_key(ev)
      restore_selection(prev)
      true
    end

    def set_preedit(text : String) : Bool
      @filter.set_preedit(text)
    end

    def body_takes_text? : Bool
      list_filter_editing?
    end

    def colormarker_filter : Nil
      return @host.status("no colour rules to filter — a adds one") if !@filter.active? && rule_list.empty?
      @focus = :rules
      @filter.start
    end

    def tab : Symbol
      :colormarker
    end

    def command_scope : Verb::Scope
      Verb::Scope::Colormarker
    end

    # The space menu's CONTEXT section: the pane the keyboard points at. `:rules` shows the
    # policy actions, `:colors` the custom-colour ones — two `section:`s that never render
    # together, so each may reuse a/e/d without `validate_menu_keys!` seeing them twice.
    def command_section : Symbol
      @focus == :colors ? :colors : :rules
    end

    private def engine : Colormarker
      @host.session.colormarker
    end

    # The FILTERED list — what the pane shows and what `@sel` indexes. `engine.rules` stays the
    # source of truth for everything that writes.
    # Render, hints and verb availability all consult this projection. Keep one
    # snapshot, including the unfiltered count, until the engine or query changes.
    @list_key : {Colormarker, UInt64, String}?
    @visible_rules = [] of Store::ColorRule
    @rule_count = 0

    private def rule_list : Array(Store::ColorRule)
      cm = engine
      key = {cm, cm.revision, @filter.text}
      if key != @list_key
        list = cm.rules
        @rule_count = list.size
        query = @filter.query
        list.select! { |r| rule_haystack(r).downcase.includes?(query) } unless query.empty?
        @visible_rules = list
        @sel = @sel.clamp(0, {list.size - 1, 0}.max)
        @list_key = key
      end
      @visible_rules
    end

    # Name, the match filter itself and the scope word — the three things a row shows.
    private def rule_haystack(rule : Store::ColorRule) : String
      "#{rule.name} #{rule.match_filter} #{rule.color} #{rule.global? ? "global" : "project"}"
    end

    private def custom_colors : Array(Settings::ColormarkerColor)
      Settings.colormarker_colors
    end

    # `y`: the selected rule's match filter — the QL that paints the row, pasteable into a bar.
    def colormarker_copy : Nil
      copy_text(selected_rule.try(&.match_filter) || "")
    end

    def selected_rule : Store::ColorRule?
      rule_list[@sel]?
    end

    def rule_selected? : Bool
      !selected_rule.nil?
    end

    # The FOCUS half of the rule-verb gate: the policy list is the thing the keyboard points at.
    # Both `rule_selected?` and this are needed, exactly as on the Rewriter — the colours pane
    # sits in the same body and a bare `x`/`s`/⇧J there would otherwise act on the rule behind it.
    def rule_list_focused? : Bool
      @focus == :rules
    end

    def global_rule_selected? : Bool
      selected_rule.try(&.global?) == true
    end

    def selected_color : Settings::ColormarkerColor?
      custom_colors[@color_sel]?
    end

    def color_selected? : Bool
      !selected_color.nil?
    end

    def colors_focused? : Bool
      @focus == :colors
    end

    # Pull external (MCP / CLI / other-instance) rule edits when the tab becomes active.
    def on_enter : Nil
      engine.reload
      restore_selection(@drawn_rule)
      restore_color(@drawn_color)
    end

    # Noted BEFORE `Runner#apply_external_change` reloads the shared engine: by
    # `on_external_change` the list is already the peer's.
    def before_external_change : Nil
      @tick_anchor = selected_rule_key
      @tick_color = selected_color.try(&.name)
    end

    def on_external_change : Nil
      prev = @tick_anchor || selected_rule_key
      @tick_anchor = nil
      restore_selection(prev)
      restore_color(@tick_color)
      @tick_color = nil
    end

    @tick_color : String?
    @drawn_color : String?

    private def restore_color(name : String?) : Nil
      colors = custom_colors
      @color_sel = colors.index { |c| c.name == name } || @color_sel.clamp(0, {colors.size - 1, 0}.max)
    end

    private def selected_rule_key : {Store::RuleScope, Int64}?
      selected_rule.try { |r| {r.scope, r.id} }
    end

    # The highlight follows the RULE, not the index: after a peer's reorder or delete the next
    # ⇧J / d acted on whichever rule slid into the old slot. (Scope too — a global and a project
    # rule can share an id.)
    private def restore_selection(prev : {Store::RuleScope, Int64}?) : Nil
      list = rule_list
      @sel = (prev ? list.index { |r| {r.scope, r.id} == prev } : nil) || @sel
      @sel = @sel.clamp(0, {list.size - 1, 0}.max)
    end

    # --- render ---
    # Cards on the canvas, no outer frame (`BodyChrome.framed`).
    def body_shell? : Bool
      false
    end

    def render_body(screen : Screen, rect : Rect, focus : Symbol) : Nil
      body_focused = focus == :body
      # No outer frame (#body_shell?): each pane gilds its own border.
      BodyChrome.framed(screen, rect, false, shell: body_shell?) do |inner|
        @last_body = inner
        rules_r, colors_r = @view.pane_rects(inner)
        @colors_shown = !colors_r.empty?
        @focus = :rules unless @colors_shown # can't rest on a pane that is not drawn

        @filter.render_bar(screen, Rect.new(rules_r.x + 1, rules_r.y, rules_r.w - 2, 1)) if filter_row?(rules_r)
        rules_r = rules_list_rect(rules_r)
        rlist = rule_list
        @sel = @sel.clamp(0, {rlist.size - 1, 0}.max)
        @drawn_rule = rlist[@sel]?.try { |r| {r.scope, r.id} }
        ensure_visible(rules_r, rlist.size)
        empty = @filter.no_match_line("colour rules", "clear the filter") if rlist.empty? && @filter.active?
        @view.render(screen, rules_r, rlist, @sel, @scroll, @rule_count,
          body_focused && @focus == :rules, empty)
        # At rest the filter rides the rules card's (untitled) border, short of its tally. No
        # tally means no card was drawn, and then there is no border to ride.
        @view.meta_x.try do |mx|
          @filter.render_label(screen, Frame.after_title(rules_r, nil), rules_r.y, RowFilter.label_limit(rules_r, mx), @rule_count, key: {@host.session.registry, "colormarker.filter"})
        end

        if @colors_shown
          clist = custom_colors
          @color_sel = @color_sel.clamp(0, {clist.size - 1, 0}.max)
          @drawn_color = clist[@color_sel]?.try(&.name)
          ensure_color_visible(colors_r, clist.size)
          @colors_view.render(screen, colors_r, clist, @color_sel, @color_scroll,
            body_focused && @focus == :colors)
        end
      end
    end

    # The `/` bar takes the POLICY card's top row while it is shown. ONE definition, read by
    # render and by both hit-tests, so a click can never resolve to a row the bar is sitting on.
    private def filter_row?(rules_r : Rect) : Bool
      @filter.shown? && rules_r.h > 1
    end

    private def rules_list_rect(rules_r : Rect) : Rect
      return rules_r unless filter_row?(rules_r)
      Rect.new(rules_r.x, rules_r.y + 1, rules_r.w, rules_r.h - 1)
    end

    # Both counts are the arrays the caller hands straight to the matching view — `rule_list`
    # for the POLICY pane, `custom_colors` for the COLOURS pane — so each window and its draw
    # walk the same list by construction. `row_capacity` takes the count because the pane's
    # usable height depends on how many rows it has to place.
    private def ensure_visible(rect : Rect, count : Int32) : Nil
      @scroll = Viewport.scroll_to_show(@sel, @scroll, @view.row_capacity(rect, count), count)
    end

    private def ensure_color_visible(rect : Rect, count : Int32) : Nil
      @color_scroll = Viewport.scroll_to_show(@color_sel, @color_scroll,
        @colors_view.row_capacity(rect, count), count)
    end

    # `esc` on BOTH panes, and it does not mean the same thing on the two. From the colours
    # pane `handle_colors_key` puts focus back on the RULES list — the hint said "esc tabs"
    # there, which is where the SECOND press lands, so the line promised a jump that took two
    # keys and named the wrong destination for the one it described. The rules line named no
    # exit at all.
    def shortcut_hints(menu : HintRow::Menu? = nil) : HintRow
      return HintRow.input("Keep", "Clear") if list_filter_editing?
      row = HintRow.new(@host.session.registry, menu: menu)
      colors = colors_focused?
      selected = colors ? color_selected? : rule_selected?
      row.arrows("Select") if selected
      row.verb("colormarker.add", "Add")
      if colors
        row.add("Enter/e", "Edit", compact: "↵") if selected
      else
        if selected
          row.verb("colormarker.edit", "Edit")
          row.verb("colormarker.toggle", "On/off")
          row.verb("colormarker.copy", "Copy", :secondary)
        end
        row.verb("colormarker.filter", "Filter")
        row.tab("Colours", :secondary) if @colors_shown
      end
      row.verb("colormarker.delete", "Delete", :secondary) if selected
      row.menu_exit(colors ? "Rules" : "Tabs")
      row
    end

    # --- focus ring (Tab/Shift-Tab) ---
    def pane_advance(dir : Int32) : Bool
      order = @colors_shown ? [:rules, :colors] : [:rules]
      idx = order.index(@focus) || 0
      nidx = idx + dir
      return false unless 0 <= nidx < order.size
      @focus = order[nidx]
      true
    end

    def focus_first : Nil
      @focus = :rules
    end

    def focus_last : Nil
      @focus = @colors_shown ? :colors : :rules
    end

    def body_scroll(delta : Int32) : Bool
      if @focus == :colors
        @color_sel = (@color_sel + delta).clamp(0, {custom_colors.size - 1, 0}.max)
        return true
      end
      move_sel(delta)
      true
    end

    # --- keys ---
    def handle_body_key(ev : Termisu::Event::Key) : Bool
      key = ev.key
      if key.space? && !ev.ctrl? && !ev.alt?
        @host.open_space_menu
        return true
      end
      # Every modified chord defers to the keymap, the same gate the ten sibling controllers
      # open with. Both pane handlers below read `ev.char || key.to_char`, and termisu decodes
      # Ctrl+A as `(LowerA, Modifier::Ctrl)` while `Event::Key#char` falls back to
      # `key.to_char` — so without this line `^A` arrived carrying `'a'` and the colours pane's
      # `c == 'a'` arm opened ADD CUSTOM COLOUR. `^E` is worse than a surprise: it is in
      # `Hotkeys::CLAIMED_CTRL_LETTERS` (the global "open in $EDITOR"), whose contract is that
      # a controller may only hardcode Ctrl guards listed there. `^A`/`^X` are neither claimed
      # nor reserved, so the hotkey editor binds them and the binding was shadowed here.
      # This tab has no text editor, so nothing below needs to see a modified chord — except
      # the colours pane's two REBINDABLE chords, checked first because a `chord_of?` match is
      # exact, modifiers included, so a rebind onto a Ctrl chord still reaches its action.
      return true if @focus == :colors && handle_colors_chord(ev)
      return false if ev.ctrl? || ev.alt?
      @focus == :colors ? handle_colors_key(ev, key) : handle_rules_key(ev, key)
    end

    # The chords the colours strip names for add/delete — `{colormarker.add} add ·
    # {colormarker.delete} delete` — not the literal letters, which stopped matching the
    # strip the moment either verb was rebound (`TabController#chord_of?`).
    private def handle_colors_chord(ev : Termisu::Event::Key) : Bool
      if chord_of?(ev, "colormarker.add")
        customcolor_add
      elsif chord_of?(ev, "colormarker.delete")
        customcolor_delete
      else
        return false
      end
      true
    end

    private def handle_rules_key(ev : Termisu::Event::Key, key) : Bool
      c = ev.char || key.to_char
      case
      when key.escape?         then @host.request_focus(:menu)
      when key.up?, c == 'k'   then rules_up
      when key.down?, c == 'j' then rules_down
      else
        # a/↵/e/d/x/⇧X/s/⇧J/⇧K defer to the central keymap — the rule actions are REBINDABLE and
        # dispatch through the same `available?` gate the menu uses, now focus-aware
        # (`rule_list_focused?`) so `x`/`s` here can never fire while the colours pane is up.
        return false
      end
      true
    end

    private def handle_colors_key(ev : Termisu::Event::Key, key) : Bool
      c = ev.char || key.to_char
      case
      when key.escape?          then @focus = :rules
      when key.up?, c == 'k'    then colors_up
      when key.down?, c == 'j'  then colors_down
      when key.enter?, c == 'e' then customcolor_edit
        # `a`/`d` — the add/delete chords — are answered in `handle_colors_chord` above.
      else
        # Defer everything else to the keymap. A rule chord (x/s/⇧J/…) resolves to a verb whose
        # `available?` is gated on the POLICY pane being focused, so it is a no-op here rather
        # than acting on the list behind this pane — and deferring (not consuming) is what keeps
        # global chords (^R/^P/quit) working while this pane holds focus.
        return false
      end
      true
    end

    # ↑/k at the top of the policy list releases focus back to the tab bar.
    private def rules_up : Nil
      @sel <= 0 ? @host.request_focus(:menu) : move_sel(-1)
    end

    # ↓/j past the last rule (or on an empty list) drops into the colours pane when it is shown.
    private def rules_down : Nil
      n = rule_list.size
      if (n == 0 || @sel >= n - 1) && @colors_shown
        @focus = :colors
      else
        move_sel(1)
      end
    end

    private def colors_up : Nil
      @color_sel <= 0 ? (@focus = :rules) : move_color_sel(-1)
    end

    private def colors_down : Nil
      move_color_sel(1)
    end

    private def move_sel(d : Int32) : Nil
      n = rule_list.size
      return if n == 0
      @sel = (@sel + d).clamp(0, n - 1)
    end

    private def move_color_sel(d : Int32) : Nil
      n = custom_colors.size
      return if n == 0
      @color_sel = (@color_sel + d).clamp(0, n - 1)
    end

    # --- mouse ---
    def handle_click(rect : Rect, mx : Int32, my : Int32) : Bool
      @host.focus_body
      inner = BodyChrome.frame_inner(rect, shell: body_shell?)
      @last_body = inner
      rules_r, colors_r = @view.pane_rects(inner)
      rules_r = rules_list_rect(rules_r)
      if !colors_r.empty? && colors_r.contains?(mx, my)
        @focus = :colors
        n = custom_colors.size
        if row = @colors_view.gauge_row_at(colors_r, mx, my, n)
          @color_sel = row
        elsif idx = @colors_view.row_at(colors_r, my, @color_scroll, n)
          @color_sel = idx.clamp(0, {n - 1, 0}.max)
        end
        return true
      end
      @focus = :rules
      # The scroll gauge on the card's right hairline, which `row_at` excludes by construction.
      if row = @view.gauge_row_at(rules_r, mx, my, rule_list.size)
        @sel = row
        return true
      end
      if idx = @view.row_at(rules_r, my, @scroll, rule_list.size)
        @sel = idx.clamp(0, {rule_list.size - 1, 0}.max)
      end
      true
    end

    # Opens the row only when the pair landed ON one — the Rewriter's rule list's shape — so a
    # double-click in a card's empty space or on its scroll gauge does not edit whatever was
    # highlighted. False hands the second press back to the shell as a click.
    def handle_double_click(rect : Rect, mx : Int32, my : Int32) : Bool
      rules_r, colors_r = @view.pane_rects(BodyChrome.frame_inner(rect, shell: body_shell?))
      if !colors_r.empty? && colors_r.contains?(mx, my)
        return false unless colors_r.w >= 6 && colors_r.inset(1, 1).contains?(mx, my)
        return false unless @colors_view.row_at(colors_r, my, @color_scroll, custom_colors.size)
      else
        rules_r = rules_list_rect(rules_r)
        return false unless rules_r.inset(1, 1).contains?(mx, my)
        return false unless @view.row_at(rules_r, my, @scroll, rule_list.size)
      end
      handle_click(rect, mx, my)
      @focus == :colors ? customcolor_edit : colormarker_edit
      true
    end

    # The SELECTION, like every other selection-carrying list in the tree — render's
    # ensure_visible brings the viewport along.
    def handle_wheel(step : Int32) : Bool
      @focus == :colors ? move_color_sel(step) : move_sel(step)
      true
    end

    # RULES and COLOURS sit side by side, so the notch goes to the pane under the pointer,
    # not the focused one (#956); off both panes it falls back to the focused pane.
    def handle_wheel_at(step : Int32, mx : Int32, my : Int32, rect : Rect) : Bool
      inner = BodyChrome.frame_inner(rect, shell: body_shell?)
      rules_r, colors_r = @view.pane_rects(inner)
      if !colors_r.empty? && colors_r.contains?(mx, my)
        move_color_sel(step)
      elsif !rules_r.empty? && rules_r.contains?(mx, my)
        move_sel(step)
      else
        return handle_wheel(step)
      end
      true
    end

    # --- policy actions (also the ExecContext verbs) ---

    def colormarker_add : Nil
      @host.open_colormarker_rule_editor(nil)
    end

    def colormarker_edit : Nil
      if rule = selected_rule
        @host.open_colormarker_rule_editor(rule)
      else
        @host.status("no colour rule selected")
      end
    end

    def colormarker_delete : Nil
      rule = selected_rule || return @host.status("no colour rule selected")
      label = rule.name.empty? ? rule.match_filter : rule.name
      # A global rule is deleted out of EVERY project, and the prompt has to say so — the row
      # differs from a project rule's by one badge, and the confirm is the last place to notice.
      note = rule.global? ? " It is a GLOBAL rule — this removes it from every project." : ""
      @host.confirm("DELETE COLOUR RULE", "Delete “#{label}”?#{note} This can't be undone.",
        confirm_label: "delete", danger: true) do
        ok = engine.remove(rule.id, rule.scope)
        @sel = @sel.clamp(0, {rule_list.size - 1, 0}.max)
        @host.status(ok ? "colour rule deleted: #{label}" : "colour rule NOT deleted (project busy) — the row colour is unchanged")
      end
    end

    # `x` toggles the rule HERE. For a project rule that is the row itself; for a global one it
    # is this project's override of the library's default, which is why the toast says where the
    # change lands.
    def colormarker_toggle : Nil
      rule = selected_rule || return @host.status("no colour rule selected")
      unless engine.toggle(rule.id, rule.scope)
        return @host.status("enable/disable NOT applied (project busy) — the row colour is unchanged")
      end
      state = rule.enabled? ? "disabled" : "enabled"
      @host.status(rule.global? ? "global colour rule #{state} in this project" : "colour rule #{state}")
    end

    # ⇧X: the global DEFAULT — what every project that has not overridden this rule follows.
    def colormarker_toggle_default : Nil
      rule = selected_rule || return @host.status("no colour rule selected")
      return @host.status("only a global rule has a default — this one is project-scoped") unless rule.global?
      unless engine.toggle_default(rule.id, rule.scope)
        return @host.status("default NOT changed (settings not writable) — the rule is unchanged")
      end
      after = rule_list.find { |r| r.global? && r.id == rule.id }
      note = after.try(&.overridden?) ? " (this project still overrides it)" : ""
      @host.status("global colour rule default flipped for every project#{note}")
    end

    # Reordering here changes WHICH rule paints a row (first enabled match wins), so the toast
    # says that rather than leaving an operator to infer it from a list that merely shuffled.
    def colormarker_move(dir : Int32) : Nil
      rule = selected_rule || return @host.status("no colour rule selected")
      # Precedence is read off the list, and a filtered list is not the order the engine holds.
      return @host.status("clear the filter (esc on the / bar) to reorder — precedence is the whole list's order") if @filter.active?
      if engine.move(rule.id, dir, rule.scope)
        move_sel(dir)
        @host.status("precedence changed — the first enabled match paints the row")
      elsif !at_scope_edge?(rule, dir)
        # Not an edge, so the reorder was refused by the store / settings write. Say so: a
        # silent no-op here reads exactly like "the rule is already at the top".
        @host.status("precedence NOT changed (project busy or settings not writable)")
      end
    end

    # Whether the rule already sits at the first/last slot of its own scope block, where `move`
    # legitimately answers false without attempting a write.
    private def at_scope_edge?(rule : Store::ColorRule, dir : Int32) : Bool
      scoped = rule_list.select { |r| r.scope == rule.scope }
      i = scoped.index { |r| r.id == rule.id }
      return true unless i
      j = i + (dir < 0 ? -1 : 1)
      j < 0 || j >= scoped.size
    end

    # The copy carries the ORIGINAL's enabled state, exactly as `rewriter_duplicate` does — and
    # here dropping it did more than surprise: `add` defaults to enabled, so duplicating a rule
    # the operator had deliberately switched off produced an ARMED copy that started painting
    # rows on the next frame. For a global rule it was worse still, since the copy's state is
    # the LIBRARY DEFAULT: a rule switched off in this project came back on in every other one.
    #
    # For a global rule `enabled?` is this project's EFFECTIVE answer, which may be an override
    # rather than the library's default, and that is the deliberate reading — the same one
    # `set_scope` already applies when it promotes a rule across the boundary. The row the
    # operator is duplicating shows THIS project's answer, so the copy reproducing that row is
    # the least surprising thing in the surface where the gesture happens. The price, stated so
    # it is a choice rather than an accident: a global rule this project overrode ON is copied
    # with its default ON, which arms the copy in every other project too. Taking the library
    # default instead would trade that for the worse half — it would un-fix the case above,
    # where an operator watches a rule they just switched off come back armed in front of them.
    def colormarker_duplicate : Nil
      rule = selected_rule || return @host.status("no colour rule selected")
      name = rule.name.empty? ? "" : "#{rule.name} copy"
      unless engine.add(rule.match_filter, rule.color, rule.style, name,
               scope: rule.scope, enabled: rule.enabled?)
        return @host.status("colour rule NOT duplicated (project busy or settings not writable)")
      end
      # Land on the copy: it is appended to the END of its scope block, which on a list longer
      # than the card is off screen, so the highlight (and the `e` that a duplicate is almost
      # always followed by) stayed on the original.
      scope = rule.global? ? "global " : ""
      if land_on(appended(rule.scope), {rule.scope, rule.id}) == 0
        @host.status("#{scope}colour rule duplicated#{rule.enabled? ? "" : " (disabled, like the original)"}")
      else
        report_hidden("#{scope}colour rule copied#{rule.enabled? ? "" : " (off)"}")
      end
    end

    # `s`: move the selected rule between the global library and this project.
    def colormarker_scope_toggle : Nil
      rule = selected_rule || return @host.status("no colour rule selected")
      to = rule.global? ? Store::RuleScope::Project : Store::RuleScope::Global
      unless engine.set_scope(rule, to)
        return @host.status("scope NOT changed (project busy or settings not writable) — the rule is unchanged")
      end
      announce_scope(to, land_on(appended(to), nil))
    end

    def colormarker_reload : Nil
      before_external_change
      Settings.reload_colormarker_from_disk
      sync_custom_marks
      on_external_change
      @host.status("colour rules reloaded")
    end

    # Commit the rule editor overlay: add a new rule or update the edited one, then re-select it.
    #
    # False KEEPS THE FORM OPEN — `Runner#dispatch_overlay_key` closes the overlay only on a true
    # commit — so a refused write answers false, not merely a status line: the condition, colour
    # and name in the fields are the operator's only copy of what they just typed, and a closed
    # form leaves them retyping it from a one-line toast. Same contract, same reason, as
    # `ProbeController#apply_custom_rule`.
    def apply_color_rule(ov : ColormarkerRuleOverlay) : Bool
      return false unless ov.valid?
      (id = ov.edit_id) ? apply_color_edit(ov, id) : apply_color_add(ov)
    end

    private def apply_color_edit(ov : ColormarkerRuleOverlay, id : Int64) : Bool
      from = ov.edit_scope || Store::RuleScope::Project
      unless engine.update(id, ov.condition, ov.color, ov.style, ov.name, scope: from)
        # Return rather than fall through: `rule_list` still holds the PRE-EDIT row, so the
        # re-home below would move that stale rule to the other scope and succeed, dropping
        # the edit while reporting nothing.
        @host.status("rule NOT saved (project busy or settings not writable) — it is unchanged")
        return false
      end
      if from == ov.scope
        # The rule keeps its row, but an edit can stop it matching a standing `/` query: then
        # `@sel` named whichever rule slid up into its slot, silently.
        report_hidden("colour rule saved") if land_on([{from, id}], nil) > 0
        return true
      end
      # `engine.rules`, not the filtered `rule_list`: an edit that stops matching a standing
      # `/` query would read as a peer delete after the field edit had already committed.
      moved = engine.rules.find { |r| r.scope == from && r.id == id }
      if moved.nil?
        # The update reported a COMMIT, not a row — `Store#update_color_rule` answers through
        # `exec_task_ok`, so an `UPDATE … WHERE id = ?` against an id a peer deleted while
        # this card was open commits and matches nothing. Falling through here reported
        # nothing and closed the form, so the operator watched a promotion they never got.
        @host.status("rule is gone (deleted elsewhere) — nothing was saved or moved")
        return false
      end
      unless engine.set_scope(moved, ov.scope)
        @host.status("rule saved, but the scope change did not commit — it is still #{from.label}")
        return true
      end
      # Follow the rule into its new block, exactly as `colormarker_scope_toggle` does.
      # A re-home moves the row across the global/project boundary, so leaving `@sel` where
      # it was left the highlight — and every rule action behind it — pointing at whichever
      # unrelated rule slid into that index.
      # And it says so, in the same words the `s` gesture uses: a promotion reaches every
      # other project, which is not something to infer from a badge that changed.
      announce_scope(ov.scope, land_on(appended(ov.scope), nil))
      true
    end

    private def apply_color_add(ov : ColormarkerRuleOverlay) : Bool
      prev = selected_rule_key
      unless engine.add(ov.condition, ov.color, ov.style, ov.name, scope: ov.scope)
        # Report rather than re-select: with nothing added there is no row to land on.
        @host.status("rule NOT added (project busy or settings not writable)")
        return false
      end
      # The row the cursor lands on is the answer to "did it work"; only a rule the `/`
      # query hides needs words.
      report_hidden(ov.scope.global? ? "global colour rule added" : "colour rule added") if land_on(appended(ov.scope), prev) > 0
      true
    end

    # Put the cursor on a rule a write just produced and answer what the toast adds about it —
    # `RewriterController#land_on`, for the same defect: "the last row of the scope block" read
    # off the FILTERED list landed on whatever visible row closed the block, so under a `/`
    # query that hid the new rule the form closed silently and the highlight (and the next `e`)
    # sat on an unrelated rule while the new one painted rows off screen. A hidden target
    # leaves the cursor on `prev` (nil when that is the rule now hidden, which clamps), and the
    # answer — how many targets the query hides — is for the caller's `report_hidden`.
    private def land_on(targets : Array({Store::RuleScope, Int64}), prev : {Store::RuleScope, Int64}?) : Int32
      list = rule_list
      shown = targets.compact_map { |key| list.index { |r| {r.scope, r.id} == key } }
      @sel = shown.max? || prev.try { |key| list.index { |r| {r.scope, r.id} == key } } ||
             @sel.clamp(0, {list.size - 1, 0}.max)
      targets.size - shown.size
    end

    # A scope move's toast: the `s` gesture's words, or the short form when the query hides
    # the moved rule.
    private def announce_scope(to : Store::RuleScope, hidden : Int32) : Nil
      if hidden == 0
        @host.status(to.global? ? "colour rule is now GLOBAL — it applies in every project" : "colour rule is now project-scoped")
      else
        report_hidden(to.global? ? "colour rule now GLOBAL (all projects)" : "colour rule now project-scoped")
      end
    end

    # `head · hidden by /` on the status row, sized for its 59 columns at 80×24, and the long
    # form — which filter, how to clear it — in the Notifications card.
    private def report_hidden(head : String) : Nil
      key = keys("{colormarker.filter}")
      @host.status(head + RowFilter.hidden_suffix(key))
      @host.notifications.push(:info, "Colormarker: #{head}, hidden by the filter", source: "colormarker",
        detail: @filter.hidden_detail(key))
    end

    # The rule a write just appended to `scope`'s block: both stores append, so it is the
    # block's last row in the WHOLE list — an exact answer where matching on the fields would
    # pick the wrong twin among duplicates (`add` and `set_scope` answer only whether they
    # committed).
    private def appended(scope : Store::RuleScope) : Array({Store::RuleScope, Int64})
      rule = engine.rules.reverse_each.find { |r| r.scope == scope }
      rule ? [{rule.scope, rule.id}] : [] of {Store::RuleScope, Int64}
    end

    # --- custom-colour actions (colours pane) ---

    def customcolor_add : Nil
      @host.open_colormarker_color_editor(nil)
    end

    def customcolor_edit : Nil
      if c = selected_color
        @host.open_colormarker_color_editor(c)
      else
        @host.status("no custom colour selected")
      end
    end

    def customcolor_delete : Nil
      c = selected_color || return @host.status("no custom colour selected")
      # A colour still named by a rule is NOT cascaded away — those rows fall back to a visible
      # default. The prompt says how many, so the deletion is not a surprise.
      #
      # `engine.rules` is THIS project's merged list (global library + project rules), and the
      # colour being deleted is global, so rules in OTHER projects can name it and are not
      # counted — reaching them would mean opening every project DB from a confirm prompt. The
      # wording says "in this project" rather than implying a total, and the tail is
      # unconditional so a count of zero still does not read as "nothing references this".
      in_use = engine.rules.count { |r| r.color == c.name }
      note = in_use > 0 ? " #{Gori.plural(in_use, "rule")} in this project still name it;" : " No rule in this project names it, but"
      note += " rules in other projects may too — those rows fall back to a default colour."
      @host.confirm("DELETE CUSTOM COLOUR", "Delete “#{c.name}”?#{note} This can't be undone.",
        confirm_label: "delete", danger: true) do
        if Settings.delete_colormarker_color(c.name)
          sync_custom_marks
          @color_sel = @color_sel.clamp(0, {custom_colors.size - 1, 0}.max)
          @host.status("custom colour deleted: #{c.name}")
        else
          @host.status("custom colour NOT deleted (settings not writable)")
        end
      end
    end

    # Commit the custom-colour editor. The settings registry is the arbiter of uniqueness and hex
    # validity — a non-nil message means it refused, and the form stays open showing it.
    def apply_custom_color(ov : CustomColorOverlay) : Bool
      err =
        if orig = ov.original_name
          Settings.update_colormarker_color(orig, ov.name, ov.hex)
        else
          Settings.add_colormarker_color(ov.name, ov.hex)
        end
      if err
        @host.status(err)
        return false
      end
      sync_custom_marks
      if idx = custom_colors.index { |c| c.name == ov.name.strip.downcase }
        @focus = :colors if @colors_shown
        @color_sel = idx
      end
      true
    end

    # Re-prime the render-side custom-mark map and bump the Colormarker revision so History
    # repaints — a custom-colour edit changes no rule, so `Colormarker#reload` is what carries
    # the change (its refresh compares the registry too).
    private def sync_custom_marks : Nil
      Theme.set_custom_marks(Settings.colormarker_color_map)
      engine.reload
    end
  end
end
