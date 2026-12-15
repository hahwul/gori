require "../tab_controller"
require "../project_view"
require "../hint_row"
require "../clipboard"
require "../../env"
require "../env_syntax_seam"
require "../../plural"

module Gori::Tui
  # The Project tab: the project overview plus five SUB-TABS (DESCRIPTION · SCOPE · HOST
  # OVERRIDES · ENV · PROJECT SETTINGS). Owns ProjectView. The Scope object itself is
  # session-global (shared with History/Sitemap filters), so this controller edits it through
  # @host.session.scope; the cross-tab scope quick-actions (add-host, toggle-lens,
  # jump-to-editor) are shell mediators.
  class ProjectController < TabController
    def initialize(host : Host)
      super(host)
      s = @host.session
      @project_view = ProjectView.new(s.scope, s.host_overrides)
      @project_view.registry = s.registry
      @project_view.on_activity_scroll = -> { page_activity }
      # The exact peer description an `esc` overwrite may replace (see `save_desc_or_report`).
      @desc_overwrite_armed = nil.as(String?)
    end

    def view : ProjectView
      @project_view
    end

    def tab : Symbol
      :project
    end

    # The SCOPE rule list is a navigable area with its own action menu (Project scope). The
    # NETWORK settings pane owns every key, so its scope registers no verb: it must not be
    # History's Body, whose rows and `>` would otherwise reach its space menu.
    def command_scope : Verb::Scope
      case @project_view.pane
      when :scope     then Verb::Scope::Project
      when :overrides then Verb::Scope::HostOverrides
      when :env       then Verb::Scope::Env
      when :activity  then Verb::Scope::ProjectActivity
      when :desc      then Verb::Scope::ProjectDesc
      else                 Verb::Scope::ProjectSettings # :settings, the pane left
      end
    end

    def body_badge : Symbol # the description INS editor, add-row capture text, and settings text fields capture keys; the lists/toggle are nav
      editing = (@project_view.pane == :desc && @project_view.desc_insert_mode?) ||
                @project_view.ov_adding? || @project_view.env_adding? || @project_view.env_prefix_editing? ||
                (@project_view.pane == :settings && @project_view.settings_text_row?) ||
                (@project_view.pane == :activity && @project_view.activity_querying?)
      editing ? :editor : :body
    end

    # Hints depend on the focused sub-tab (SCOPE rule list / HOST OVERRIDES list / their
    # add-rows vs the DESC editor). Switching cards is the STRIP's job (esc / ↑-at-top go
    # back up to it), so no hint advertises a sideways jump between panes any more.
    def shortcut_hints(menu : HintRow::Menu? = nil) : HintRow
      return description_hints if editor_pane?
      return activity_hints(menu) if @project_view.pane == :activity
      return HintRow.input("Save", "Cancel", "Type prefix") if @project_view.env_prefix_editing?
      return HintRow.input("Save", "Cancel", "KEY VALUE") if @project_view.env_adding?
      return HintRow.input("Save", "Cancel", "IP host") if @project_view.ov_adding?
      return settings_hints if @project_view.pane == :settings
      list_hints(menu)
    end

    private def list_hints(menu : HintRow::Menu?) : HintRow
      row = HintRow.new(@host.session.registry, menu: menu)
      case @project_view.pane
      when :scope
        row.verb("scope.add-rule", "Add")
        if @project_view.selected_rule
          row.arrows("Select")
          row.enter("Edit")
          row.verb("scope.copy-rule", "Copy", :secondary)
          row.verb("scope.delete-rule", "Delete", :secondary)
        end
      when :env
        row.verb("env.add-var", "Add")
        if @project_view.selected_env_key
          row.arrows("Select")
          row.enter("Edit")
          row.verb("env.copy-var", "Copy", :secondary)
          row.verb("env.delete-var", "Delete", :secondary)
        end
      when :overrides
        row.verb("hostoverride.add-entry", "Add")
        if @project_view.selected_override_host
          row.arrows("Select")
          row.enter("Edit")
          row.verb("hostoverride.copy-entry", "Copy", :secondary)
          row.verb("hostoverride.delete-entry", "Delete", :secondary)
        end
      end
      row.menu_exit("Strip")
      row
    end

    def feedback_hints(message : String) : HintRow?
      HintRow.conflict if message.same?(DESC_CONFLICT) && description_conflict?
    end

    private def activity_hints(menu : HintRow::Menu?) : HintRow
      return HintRow.input("Keep", "Clear") if activity_querying?
      view = @project_view
      row = HintRow.new(@host.session.registry, menu: menu)
      if event = view.activity_selected_row
        row.arrows("Select", :primary) if view.activity_rows.size > 1 || view.activity_more?
        row.verb("activity.open", "Open") if ProjectView.activity_target(event)
        row.verb("activity.copy", "Copy", :secondary)
      end
      row.verb("activity.find", "Filter")
      row.verb("activity.clear-filters", "Reset filters", :secondary) if view.activity_filtered?
      row.verb("activity.filter-source", "Source", :extra)
      row.verb("activity.filter-level", "Level", :extra)
      row.verb("activity.filter-actor", "Actor", :extra)
      row.verb("activity.clear", "Clear all") unless view.activity_feed_empty?
      row.add("Space", "Menu", :essential)
      # Esc clears a committed text query first. The filter chips survive it.
      row.add("Esc", view.activity_filter_field.value.empty? ? "Strip" : "Clear query", :exit)
      row
    end

    private def settings_hints : HintRow
      view = @project_view
      pending = view.settings_dirty? || view.protos_dirty?
      row = HintRow.new
      if view.settings_text_row?
        row.enter("Apply")
        row.arrows("Cursor", horizontal: true)
      elsif view.settings_protocol_row? || view.settings_auth_row?
        row.add("Left/Right/Space", view.settings_protocol_row? ? "Protocol" : "Proxy auth", compact: "←→/Space")
        row.note("SOCKS5 local DNS · SOCKS5H proxy DNS") if view.settings_protocol_row?
      elsif view.settings_sandbox_row?
        row.add("Space/Enter", "Sandbox", compact: "Space/↵")
        row.note("ON blocks ALL out-of-scope traffic", :context, warning: true, compact: "ON blocks out-of-scope")
      elsif view.settings_toggle_row?
        row.add("Space/Enter", "Toggle lens", compact: "Space/↵")
      else
        row.note("Inactive with current proxy settings")
      end
      row.arrows("Move")
      row.escape(pending ? settings_cancel_label : "Strip")
      row
    end

    private def settings_cancel_label : String
      @project_view.settings_sandbox_row? || @project_view.settings_toggle_row? ? "Cancel edits" : "Cancel"
    end

    def goto_symbol : Symbol? # only the DESCRIPTION editor (not the scope list)
      @project_view.pane == :desc ? :project : nil
    end

    # --- sub-tab strip (the five cards ARE the sub-tabs) ---------------------
    # Promoting them off the body's Tab ring is what makes this tab navigate like every other
    # one: the strip owns ←/→, and the card underneath stays UNFOCUSED until you drop in with
    # ↓/↵/Tab. While they were body panes, arriving at DESCRIPTION could land straight in the
    # INS editor, where the arrows are caret movement and there was no way back out sideways.
    def subtab_labels : Array(String)?
      ProjectView::PANE_LABELS
    end

    def subtab_index : Int32
      @project_view.pane_index
    end

    # A FIXED chip set — no ^N/^W create/close, no rename (the shell drops those hint tokens).
    def subtabs_fixed? : Bool
      true
    end

    # ProjectView draws the strip itself, UNDER the OVERVIEW band rather than at the body's
    # top edge, so the shell's strip hit-test would claim OVERVIEW rows instead. handle_click
    # owns chip clicks here (see the strip_chip_at branch below).
    def subtab_strip_self_drawn? : Bool
      true
    end

    # A REFUSED step is inert; SETTLING one is not. `settle_subtab` drops the ACTIVITY text
    # filter and `settle_activity_entry` re-reads page one, so `→` on the last chip used to
    # throw away every page the operator had walked in (500 rows back to 200) and re-seat the
    # cursor, by `clamp_act_sel`, on a different event — the exact "stale but in range" failure
    # the id anchor exists to prevent, triggered by an arrow key that moves nothing. Peek
    # first, so the strip's clamp costs nothing beyond not moving.
    def move_subtab(dir : Int32) : Nil
      return unless @project_view.pane_can_advance?(dir)
      settle_subtab
      @project_view.pane_advance(dir) # clamps at both ends, like the chips read
      settle_activity_entry
    end

    def jump_subtab(idx : Int32) : Nil
      return unless pane = ProjectView::PANES[idx]?
      return if pane == @project_view.pane
      settle_subtab
      @project_view.focus_pane(pane)
      settle_activity_entry
    end

    # Every route ONTO the ACTIVITY card re-reads the feed. Two independent reasons, and the
    # pane is wrong without either:
    #
    #   * `settle_subtab` drops the text filter on the way past, so the rows left behind are
    #     narrowed by a filter that no longer exists;
    #   * `on_external_change` refreshes only while the pane is SHOWING, so every commit made
    #     while another sub-tab was open is one this card has not seen. Arriving to a stale
    #     snapshot — at worst the "no activity recorded yet" card over a feed that has since
    #     filled — is the one thing a log must never do.
    private def settle_activity_entry : Nil
      reload_activity if @project_view.pane == :activity
    end

    # Everything a sub-tab change has to settle, wherever it came from (strip ←/→, ^1-9, a
    # chip click). Persist the description + any pending network edit, drop half-composed
    # inline rows, and — the invariant that keeps the reported bug fixed — return the
    # DESCRIPTION editor to READ mode. @desc_mode is sticky, so without this you'd only have
    # to enter INS once for every later visit to that chip to land in the editor again.
    private def settle_subtab : Nil
      settle_pane_modes
      @project_view.activity_filter_cancel
      @project_view.cancel_ov_add
      @project_view.cancel_env_add
      @project_view.cancel_env_prefix_edit
    end

    # Persist settings and leave Description INS mode before focusing the sub-tab strip.
    private def settle_pane_modes : Nil
      commit_project_settings(on_leave: true)
      save
      @project_view.exit_desc_insert!
    end

    def render_body(screen : Screen, rect : Rect, focus : Symbol) : Nil
      # Self-frames its OVERVIEW band, the sub-tab strip, and the active card.
      endpoint = @host.session.capture_endpoint
      # `live_bind` feeds the settings pane's "this run" note, which is about this window's
      # own listener: another gori's port is not a run of these settings.
      @project_view.render(screen, rect, focused: focus == :body, strip_focused: focus == :subtabs,
        capturing: endpoint.listening, proxy: {endpoint.host, endpoint.port},
        live_bind: endpoint.peer? ? nil : {endpoint.host, endpoint.port})
    end

    # Every field on the Project tab that takes characters: the description editor in INS, the
    # HOST OVERRIDES / ENV inline add rows, a text row in SETTINGS, and the ACTIVITY `/` bar.
    # The same set `set_preedit` accepts — an IME composes into exactly the fields a digit is
    # a character in — so the two are written as one expression rather than drifting apart.
    def body_takes_text? : Bool
      project_text_field_focused?
    end

    def handle_body_key(ev : Termisu::Event::Key) : Bool
      # The SCOPE / HOST OVERRIDES panes defer their action keys (a/e/d → verbs, space →
      # action menu, Global chords → capture/rules/…) to the keymap by returning false;
      # the DESCRIPTION editor swallows everything (text).
      case @project_view.pane
      when :scope     then handle_project_scope_key(ev)
      when :overrides then handle_project_overrides_key(ev)
      when :env       then handle_project_env_key(ev)
      when :activity  then handle_project_activity_key(ev)
      when :settings
        handle_project_settings_key(ev)
        true
      else
        handle_project_desc_key(ev)
      end
    end

    def handle_click(rect : Rect, mx : Int32, my : Int32) : Bool
      @press_on_desc = false
      # Chip strip FIRST: it sits inside this tab's body rect (under the OVERVIEW band), so a
      # chip click reads as a body click unless it's claimed here. It lands on the STRIP, not
      # in the card — clicking "Description" selects the sub-tab, it doesn't open the editor.
      if chip = @project_view.strip_chip_at(rect, mx, my)
        if chip == @project_view.pane
          settle_pane_modes
          reload_activity if @project_view.activity_filter_cancel
        else
          jump_subtab(ProjectView::PANES.index(chip) || 0)
        end
        @host.request_focus(:subtabs)
        return true
      end
      return true unless pane = @project_view.pane_at(rect, mx, my)
      @host.focus_body
      # Clicking OUT of the settings pane applies any pending edit (mirrors the keyboard
      # leave paths); idempotent + dirty-guarded, so a same-pane click is a no-op.
      commit_project_settings(on_leave: true) if @project_view.pane == :settings && pane != :settings
      case pane
      when :scope
        @project_view.focus_pane(:scope)
        # The card's scroll gauge rides its right hairline, which `scope_row_at` excludes.
        if row = @project_view.scope_gauge_row(rect, mx, my)
          @project_view.select_scope(row)
        elsif idx = @project_view.scope_row_at(rect, mx, my)
          @project_view.select_scope(idx)
        end
      when :overrides
        @project_view.focus_pane(:overrides)
        # A press inside the open add/edit row is a CARET, not a row pick — the row is text.
        return true if @project_view.ov_field.try(&.click_to_cursor(mx, my))
        # Leaving an open row for the list is a SAVE, the way the web reads a blur and the way
        # this tab's SETTINGS pane already applies a pending edit on a click out of it. A row
        # the store refuses stays open with its reason on the strip, and the pick is dropped —
        # the operator is looking at the field, not at the row they grazed.
        return true if @project_view.ov_adding? && !leave_override_row
        # The card's scroll gauge rides its right hairline, which `ov_row_at` excludes.
        if row = @project_view.ov_gauge_row(rect, mx, my)
          @project_view.select_override(row)
        elsif idx = @project_view.ov_row_at(rect, mx, my)
          @project_view.select_override(idx)
        end
      when :env
        @project_view.focus_pane(:env)
        return true if @project_view.env_field.try(&.click_to_cursor(mx, my)) # caret — see :overrides
        return true if env_row_open? && !leave_env_row                        # blur = save — see :overrides
        # The card's scroll gauge rides its right hairline, which `env_row_at` excludes.
        if row = @project_view.env_gauge_row(rect, mx, my)
          @project_view.select_env(row)
        elsif idx = @project_view.env_row_at(rect, mx, my)
          @project_view.select_env(idx)
        end
      when :activity
        @project_view.focus_pane(:activity)
        # The card's scroll gauge rides its right hairline, which `activity_row_at` excludes.
        # BOTH branches page. This is the one Project list whose rows are a PAGE rather than
        # the whole set, so a gauge grab that lands on the last loaded row has to pull the next
        # one exactly as `↓` does — without it the gauge stopped dead at the end of page one
        # while the keyboard walked straight past it.
        if row = @project_view.activity_gauge_row(rect, mx, my)
          @project_view.activity_select_at(row)
          page_activity
        elsif idx = @project_view.activity_row_at(rect, mx, my)
          @project_view.activity_select_at(idx)
          page_activity
        end
      when :desc
        @project_view.focus_pane(:desc)
        # READ/INS chip on the DESCRIPTION card border toggles insert (same as ↵ / esc).
        if desc = @project_view.desc_card_rect(rect)
          if Frame.mode_badge_hit(mx, my, desc.y, desc.right - 1, desc.x + 2,
               @project_view.desc_insert_mode?)
            if @project_view.desc_insert_mode?
              @project_view.exit_desc_insert!
            else
              @project_view.enter_desc_insert!
            end
            return true
          end
          # The card's TEXT takes the caret; its BORDER just took the focus above.
          # `pane_at` answers `:desc` for the whole card, borders included, and
          # `desc_click_to_cursor` clamps rather than refusing — so without this a press on
          # the bottom hairline placed the caret on the last visible line and armed a drag
          # there. `IssuesController#handle_detail_click` carries the same test.
          if desc.inset(1, 1).contains?(mx, my)
            @press_on_desc = true # the motion that continues this press belongs to the editor
            @project_view.desc_click_to_cursor(rect, mx, my)
          end
        end
      when :settings
        handle_project_settings_click(rect, mx, my)
      end # :overview band → just take body focus
      true
    end

    private def handle_project_settings_click(rect : Rect, mx : Int32, my : Int32) : Nil
      @project_view.focus_pane(:settings)
      return unless idx = @project_view.set_row_at(rect, mx, my)
      @project_view.select_setting(idx)
      case idx
      when ProjectView::SETTINGS_SCOPE_ROW    then @host.toggle_scope_lens
      when ProjectView::SETTINGS_SANDBOX_ROW  then @host.toggle_sandbox
      when ProjectView::SETTINGS_PROTOCOL_ROW then @project_view.cycle_settings_protocol
      when ProjectView::SETTINGS_AUTH_ROW     then @project_view.toggle_settings_auth
      else                                         @project_view.setting_click_to_cursor(rect, mx, my)
      end
    end

    # Whether the last press landed IN the DESCRIPTION card rather than on the chip strip
    # above it or on the READ/INS badge its own border carries. `supports_drag?` is asked with
    # no coordinates — `drag_press_target?` runs it right after the click — so the click is
    # what has to record where it began; `IssuesController#@detail_press` is the same guard.
    #
    # The bare `pane == :desc` it replaces was honest only while `desc_drag_to_cursor` refused
    # every gesture the card was not already in INSERT for. That refusal is gone (#1124), and
    # without this a press on the "Description" chip — or on the mode badge — followed by a
    # twitch would drag a band open from a cell outside the text, and under `settings:mouse`
    # drag-copy put it on the clipboard.
    @press_on_desc = false

    # --- mouse drag + double-click (see TabController#supports_drag?) ---
    # A drag extends a selection over TEXT: the DESCRIPTION, or the HOST OVERRIDES / ENV row
    # while one is open. The lists themselves have no text to extend over — a drag there is a
    # fast repeated select — so they answer false. No focus/save side effects — the press that
    # began the gesture already ran them.
    def supports_drag? : Bool
      # Answered the way `handle_drag` DISPATCHES — by the focused pane — because that is what
      # the motion will actually run. As a flat disjunction the three disagreed: `focus_pane`
      # only assigns `@pane` and never closes an open HOST OVERRIDES / ENV row, so with one of
      # those still open a press on the DESCRIPTION card's mode badge armed a drag through
      # `env_row_open?`, and `handle_drag`'s `:desc` arm then opened a band from the border
      # cell the press landed on.
      case @project_view.pane
      when :desc      then @press_on_desc
      when :overrides then @project_view.ov_adding?
      when :env       then env_row_open?
      else                 false
      end
    end

    def handle_drag(rect : Rect, mx : Int32, my : Int32) : Nil
      case @project_view.pane
      when :desc      then @project_view.desc_drag_to_cursor(rect, mx, my)
      when :overrides then @project_view.ov_field.try(&.click_to_cursor(mx, my, selecting: true))
      when :env       then @project_view.env_field.try(&.click_to_cursor(mx, my, selecting: true))
      end
    end

    # A pair on a row does what ↵ does there — the universal list gesture, and the same
    # method the key and the `e` verb run, so the three cannot drift: SCOPE opens the rule
    # popup, HOST OVERRIDES / ENV open the row's inline editor, ACTIVITY jumps to what the
    # event names. On the DESCRIPTION (and on an open row's text) the pair selects a word.
    # False off every row, so the shell delivers the second press as an ordinary click; the
    # SETTINGS pane declines outright because a single click already activates its rows.
    def handle_double_click(rect : Rect, mx : Int32, my : Int32) : Bool
      return false if @project_view.strip_chip_at(rect, mx, my) # a chip is a button, not text
      case @project_view.pane_at(rect, mx, my)
      when :desc      then desc_double_click(rect, mx, my)
      when :scope     then double_click_scope(rect, mx, my)
      when :overrides then double_click_override(rect, mx, my)
      when :env       then double_click_env(rect, mx, my)
      when :activity  then double_click_activity(rect, mx, my)
      else                 false
      end
    end

    # The DESCRIPTION card's TEXT, and only it. `pane_at` answers `:desc` for the whole card
    # including its border rows, and `desc_select_word` hit-tests nothing — it clamps through
    # `card.inset(1, 1)` — so a pair of presses on the bottom hairline took a word off the last
    # visible line. That used to force INSERT; since #1124 it paints a READ band instead, which
    # `y` copies and a toast reports — a selection the operator never pointed at, now
    # observable. The press half carries the same test.
    private def desc_double_click(rect : Rect, mx : Int32, my : Int32) : Bool
      return false unless card = @project_view.desc_card_rect(rect)
      return false unless card.inset(1, 1).contains?(mx, my)
      @project_view.desc_select_word(rect, mx, my)
    end

    private def double_click_scope(rect : Rect, mx : Int32, my : Int32) : Bool
      return false unless idx = @project_view.scope_row_at(rect, mx, my)
      @project_view.select_scope(idx)
      scope_edit_rule
      true
    end

    # Backspace an open add/edit row; false when the ROW is empty (the caller then closes it)
    # — never merely because the caret sits at 0, which discarded a typed line the operator
    # had only moved the caret inside (← to the start of "TOKEN abc123", one ⌫ closed the row
    # with the text unsaved). A caret at 0 with text behind it is an ordinary no-op. Public for its spec.
    def self.backspace_row(field : TextField?) : Bool
      return false if field.nil? || field.value.empty?
      field.backspace
      true
    end

    private def double_click_override(rect : Rect, mx : Int32, my : Int32) : Bool
      return true if @project_view.ov_field.try(&.select_word_at(mx, my))
      # An open row the pair did not land on: the first press already tried to leave it
      # (`handle_click`) and was refused with a reason on the strip. Say nothing twice.
      return true if @project_view.ov_adding?
      return false unless idx = @project_view.ov_row_at(rect, mx, my)
      @project_view.select_override(idx)
      hostov_edit_entry
      true
    end

    private def double_click_env(rect : Rect, mx : Int32, my : Int32) : Bool
      return true if @project_view.env_field.try(&.select_word_at(mx, my))
      return true if env_row_open? # as above
      return false unless idx = @project_view.env_row_at(rect, mx, my)
      @project_view.select_env(idx)
      env_edit_var
      true
    end

    private def double_click_activity(rect : Rect, mx : Int32, my : Int32) : Bool
      return false unless idx = @project_view.activity_row_at(rect, mx, my)
      @project_view.activity_select_at(idx)
      @host.activity_open
      true
    end

    # Whether an ENV sub-mode row (add/edit or prefix) is open — the two share the field.
    private def env_row_open? : Bool
      @project_view.env_adding? || @project_view.env_prefix_editing?
    end

    # Save-on-leave for the HOST OVERRIDES row: true when the row is gone (committed, or empty
    # and so cancelled) and the pick that prompted it may proceed; false when the store or the
    # parser refused, in which case `commit_override` has already said why and the row stays.
    private def leave_override_row : Bool
      case commit_override
      when :ok, :updated then true
      when :empty
        @project_view.cancel_ov_add
        true
      else false
      end
    end

    private def leave_env_row : Bool
      if @project_view.env_prefix_editing?
        case commit_project_env_prefix
        when :ok then true
        when :empty
          @project_view.cancel_env_prefix_edit
          true
        else false
        end
      else
        case commit_project_env
        when :ok then true
        when :empty
          @project_view.cancel_env_add
          true
        else false
        end
      end
    end

    # A wheel notch scrolls the card UNDER the pointer without focusing it first, so a long
    # DESCRIPTION scrolls into view on a plain wheel-over. The DESCRIPTION viewport-scrolls
    # (cursor follows) instead of spilling past the card; the lists move their selection
    # (selection-follow, like the keyboard). A notch over the chip strip is inert — pane_at
    # answers with the CHIP's pane there, and scrolling a card the body isn't even drawing
    # would move an invisible selection.
    def handle_wheel_at(step : Int32, mx : Int32, my : Int32, rect : Rect) : Bool
      return true if @project_view.strip_chip_at(rect, mx, my)
      case @project_view.pane_at(rect, mx, my)
      when :desc      then @project_view.desc_scroll(step)
      when :scope     then @project_view.scope_select(step)
      when :overrides then @project_view.ov_select(step)
      when :env       then @project_view.env_select(step)
      when :settings  then @project_view.set_select(step)
      when :activity
        @project_view.activity_select(step)
        page_activity
      end # :overview band / outside → nothing to scroll
      true
    end

    def set_preedit(text : String) : Bool
      return false unless project_text_field_focused?
      @project_view.set_preedit(text)
      true
    end

    # The Project panes that take CHARACTERS. Read by `set_preedit` (an IME composes into a
    # text field and nothing else) and by `body_takes_text?` (a digit is a character in a text
    # field and nothing else) — the same question twice, so it is written once.
    private def project_text_field_focused? : Bool
      (@project_view.pane == :desc && @project_view.desc_insert_mode?) ||
        @project_view.ov_adding? ||
        @project_view.env_adding? || @project_view.env_prefix_editing? ||
        (@project_view.pane == :settings && @project_view.settings_text_row?) ||
        (@project_view.pane == :activity && @project_view.activity_querying?)
    end

    def project_desc_read_mode? : Bool
      @project_view.pane == :desc && !@project_view.desc_insert_mode?
    end

    def description_conflict? : Bool
      editor_pane? && @project_view.desc_insert_mode? && !@desc_overwrite_armed.nil?
    end

    def description_hints : HintRow
      return HintRow.conflict if description_conflict?

      row = HintRow.new(@host.session.registry)
      if project_desc_read_mode?
        row.binding("editor.insert-enter", "Edit")
        row.binding("project.copy", "Copy", selection_active? ? HintRow::Priority::Context : HintRow::Priority::Secondary)
      else
        row.add("Ctrl+Y", "Copy", :secondary, compact: "^Y")
      end
      row.editor_navigation(@project_view.desc_insert_mode?)
      row.command("e", "Editor", :extra)
      if project_desc_read_mode?
        row.add("Space", "Menu", :essential)
        row.add("Esc", selection_active? ? "Unmark" : "Strip", :exit)
      else
        row.add("Esc", "Save", :exit)
      end
      row
    end

    def selection_active? : Bool
      @project_view.desc_selection?
    end

    def select_line : Nil
      @project_view.desc_select_line
    end

    def clear_selection : Nil
      @project_view.desc_clear_selection
    end

    # Editor-style Tab: while typing the DESCRIPTION, forward Tab types a tab rather than
    # advancing the focus ring (esc / arrows at the edges still cross to the other panes).
    def editor_captures_tab? : Bool
      @project_view.pane == :desc && @project_view.desc_insert_mode?
    end

    def handle_editor_tab(ev : Termisu::Event::Key) : Bool
      return false unless editor_captures_tab?
      @project_view.insert('\t')
      @project_view.set_preedit("")
      true
    end

    # --- focus ring ----------------------------------------------------------
    # Each sub-tab is a single card, so the body ring has nowhere further to step: settle the
    # card and answer false, and the shell wraps Tab back to the tab bar. Cycling CARDS is the
    # strip's ←/→ now, not Tab's. (focus_first/focus_last are deliberately NOT overridden —
    # the shell calls them on every :body focus, and re-picking a pane there would override
    # the chip the user just selected on the strip.)
    def pane_advance(_dir : Int32) : Bool
      settle_subtab
      false
    end

    def on_enter : Nil
      reload
    end

    def commit : Bool
      saved = save
      commit_project_settings(on_leave: false) # a refused exit must leave the pending fields editable
      saved && !@project_view.settings_dirty? && !@project_view.protos_dirty?
    end

    def commit_on_exit : Bool
      commit && !@project_view.inline_edit_dirty?
    end

    # True while an inline add/edit row (HOST OVERRIDES or ENV) is composing — the
    # shell's focus ring keeps Tab inert then (the row owns it) instead of switching panes.
    # SCOPE uses a modal popup, so Tab is not owned by the list while that overlay is open.
    def scope_adding? : Bool
      (@project_view.pane == :overrides && @project_view.ov_adding?) ||
        (@project_view.pane == :env && (@project_view.env_adding? || @project_view.env_prefix_editing?)) ||
        (@project_view.pane == :activity && @project_view.activity_querying?)
    end

    def focus_scope : Nil
      @project_view.focus_scope
    end

    def reload : Nil
      @project_view.reload(@host.session.project, @host.session.store)
      reload_activity
    end

    # The ACTIVITY page. Split out from `reload` because the two other routes to it — a filter
    # change and the external-change poll — must NOT re-snapshot the whole tab.
    #
    # A failed read is a TOAST, not an empty list. `events_recent` deliberately does not rescue:
    # the pane's rows ARE the answer, so degrading to `[]` here would render an unreadable feed
    # as "nothing has happened" — the one reading that tells the operator to stop looking.
    def reload_activity : Nil
      @project_view.reload_activity(@host.session.store)
    rescue ex : DB::Error | SQLite3::Exception
      Log.warn(exception: ex) { "activity: event feed read failed" }
      @host.status("could not read the event feed — see gori.log")
    end

    # Runner#apply_external_change already refreshed the live Scope / HostOverrides objects
    # this view renders straight out of; all that is left is to put the two list selections
    # back on the rows they were on, by id, in a list another process may have shifted or
    # SHRUNK — so the highlight (and the `d`/`e`/`y` it drives) neither slides onto a
    # neighbour nor sits on a row that no longer exists.
    #
    # ENV is the one pane that keeps its OWN copy of the data (it writes one key per edit),
    # so it needs the copy re-seeded here rather than only on tab entry — see
    # `ProjectView#reload_env_vars` for what that copy going stale does to the store.
    def on_external_change : Nil
      @project_view.reanchor_selections
      @project_view.reload_env_vars
      # `insert_event` is an ordinary insert, so a peer's write (an attached agent's tool call,
      # most of all) moves `PRAGMA data_version` and lands here. Refresh only while the pane is
      # showing: the poll runs on every commit, including our own captures, and re-reading a
      # card nobody is looking at would put a query on the render fiber for nothing.
      # HEAD refresh, not a reload: `data_version` moves on our own captures as well as on a
      # peer's write, so re-reading page one here would snap a deeply-paged list back to 200
      # rows several times a second during live capture. See `ProjectView#refresh_activity`.
      refresh_activity if @project_view.pane == :activity
      announce_peer_description
    end

    # A draft over a description another session has since rewritten. Said while the operator
    # is still typing, once per peer value, as the Issues notes pane does
    # (`IssuesController#on_external_change`): otherwise the first sign is the refusal at `esc`.
    private def announce_peer_description : Nil
      return unless @project_view.desc_peer_changed?(@host.session.store)
      @host.status(DESC_PEER_CHANGED)
    rescue DB::Error | SQLite3::Exception
      nil # a busy read only delays the notice; `esc` still checks inside the write
    end

    # As `reload_activity`, but keeps the pages already loaded. Same rescue, same reason: the
    # rows ARE the answer, so a swallowed read error must not render as a quiet feed.
    def refresh_activity : Nil
      @project_view.refresh_activity(@host.session.store, @host.list_cursor_held?)
    rescue ex : DB::Error | SQLite3::Exception
      Log.warn(exception: ex) { "activity: event feed refresh failed" }
      @host.status("could not read the event feed — see gori.log")
    end

    # Every passive save (a sub-tab change, ↑ off the top, a tab switch, ^P). NOT armable from
    # here: moving away is not a save key, so a refusal names the pane's own key rather than
    # turning an unrelated keypress into a write over a peer. `IssuesController#commit_notes`.
    def save : Bool
      saved = @project_view.save(@host.session.store)
      if @project_view.desc_conflict?
        @host.status(DESC_REFUSED)
      elsif saved
        @desc_overwrite_armed = nil
      end
      saved
    end

    # `esc` in INS, the pane's save key. A refusal arms the NEXT `esc` with the stored value
    # it reported, so a second press writes the draft over that one version — a guard here
    # can only be an interruption, never a veto (the Issues notes rule, #1980). The store
    # compares those bytes inside the write, so a newer peer edit refuses and re-arms.
    private def save_desc_or_report : Nil
      overwrite = @desc_overwrite_armed
      @desc_overwrite_armed = nil
      if @project_view.save(@host.session.store, overwrite: overwrite)
        @project_view.exit_desc_insert!
      elsif @project_view.desc_conflict?
        @desc_overwrite_armed = @project_view.desc_conflict_current
        @host.status(DESC_CONFLICT)
      else
        @host.status(DESC_BUSY)
      end
    end

    # The description's conflict toasts, word for word the Issues notes ones, each held to the
    # 59-column status budget (`spec/tui/controllers/project_controller_spec.cr`). Only the
    # esc refusal names `^W`, because only that refusal arms it.
    DESC_PEER_CHANGED = "description changed elsewhere — esc checks first"
    DESC_REFUSED      = "description NOT saved — changed elsewhere (esc in it)"
    DESC_CONFLICT     = "NOT saved — changed elsewhere · esc overwrites, ^W theirs"
    DESC_BUSY         = "description NOT saved — project busy · esc retries"

    # `^W` in INS while a refusal is armed: take the stored text as ONE undoable edit, so `^Z`
    # brings the draft back. Disarms on the way out, so an arm granted for a refusal answered
    # this way cannot spend itself on the NEXT edit's conflict.
    private def take_theirs_desc : Nil
      @desc_overwrite_armed = nil
      @project_view.take_stored_desc(@host.session.store)
    rescue DB::Error | SQLite3::Exception
      @host.status("could not read the saved description — draft kept")
    end

    # Re-sync the SETTINGS pane's inherited network fields after a global settings:network
    # save changed the effective config — but not while the user has an uncommitted edit in
    # the pane (settings_dirty?), so their in-progress typing survives.
    def refresh_network : Nil
      @project_view.refresh_settings unless @project_view.settings_dirty?
    end

    # Leave the card for the sub-tab strip above it (esc, or ↑ off the top row) — the same
    # one-step-up gesture Notes/Repeater use, so the chips are always one key away and ←/→
    # switch cards again. esc from the strip then reaches the tab bar.
    private def leave_to_strip : Nil
      save
      @project_view.exit_desc_insert! # never sit on the strip over a live INS editor
      @host.request_focus(:subtabs)
    end

    # --- DESCRIPTION pane: READ/INS multi-line editing ---
    # Returns false when the key should fall through to the shell keymap — see the `^Y` arm.
    private def handle_project_desc_key(ev : Termisu::Event::Key) : Bool
      key = ev.key
      c = ev.char || key.to_char
      if ev.ctrl? && key.lower_p?
        save
        @host.open_palette
      elsif desc_leave_key(ev, key)
        nil
      elsif (ev.ctrl? || ev.alt?) && !ev.ctrl_z? && !editing_motion?(ev)
        # Any OTHER modified chord defers to the central keymap so it stays rebindable —
        # `^Y` Copy above all, which is the only way to copy an INS selection (bare `y` is a
        # literal character here, and typing it would REPLACE the selection instead). ^Z and
        # ⌥/⌃ motion belong to this editor and are handled below.
        return false
      elsif @project_view.desc_insert_mode?
        edit_desc_insert(ev, key, c)
      else
        return handle_desc_read(ev, key, c)
      end
      true
    end

    # The two keys that end a visit to the editor: esc steps out one level (INS saves, READ goes
    # up to the strip), and ^W in INS takes the stored text — but only while a conflict refusal
    # is armed, the Issues notes pair. Unarmed, ^W falls through to the keymap as it always did:
    # it is a delete-word reflex, and a whole draft must not go on one key.
    private def desc_leave_key(ev : Termisu::Event::Key, key) : Bool
      insert = @project_view.desc_insert_mode?
      if key.escape?
        insert ? editor_exit_insert : leave_to_strip
      elsif insert && @desc_overwrite_armed && ev.ctrl? && key.lower_w?
        take_theirs_desc
      else
        return false
      end
      true
    end

    # ⇧←/→ SELECT here, they no longer h-scroll. The description is a navigable pane with a
    # caret and `follow_x`, so moving the caret sideways scrolls the view anyway — the
    # dedicated h-scroll chord was shadowing the selection every other text pane gives
    # ⇧arrows (and the `key.left? && selecting` branches below it were already dead code).
    # Returns false when the key should fall through to the keymap. `↵`/`i` (INSERT), `x`
    # (select line) and `y` (copy) used to be arms here; they are now `editor.insert` /
    # `editor.insert-enter` in `Scope::Editor` and `project.select-line` / `project.copy` in
    # `Scope::ProjectDesc`, whose chords this handler was what made dead (KEY_AUDIT §2e).
    private def handle_desc_read(ev : Termisu::Event::Key, key, c : Char?) : Bool
      return true.tap { @host.open_space_menu } if key.space? && !ev.ctrl? && !ev.alt?
      selecting = ev.shift?
      growing = selecting || editor_line_held? # vertical arms only: see RepeaterController
      case
      when key.enter? then return false # editor.insert-enter
      when nav_up?(ev)
        # ⇧↑ stays in the pane: leaving mid-extend abandons a selection being built.
        (@project_view.at_top? && !growing) ? leave_to_strip : @project_view.desc_read_move(-1, 0, selecting: selecting)
      when nav_down?(ev)                          then @project_view.desc_read_move(1, 0, selecting: selecting)
      when editor_read_sideways(ev)               then nil # ←/→ h/l, ⌥ by word
      when @project_view.desc_read_motion_key(ev) then nil # Home/End/Page — the shared editor set
      else
        return false # i INSERT, x select-line, y copy, Global breath keys …
      end
      true
    end

    # --- Verb::Scope::Editor — the DESCRIPTION pane ---
    def editor_pane? : Bool
      @project_view.pane == :desc
    end

    def editor_text_buffer : {TextArea, TextReadState}?
      editor_pane? ? @project_view.read_edit_buffer : nil
    end

    def editor_enter_insert : Bool
      return false unless editor_pane?
      @project_view.enter_desc_insert!
      true
    end

    def editor_exit_insert : Bool
      return false unless editor_pane?
      save_desc_or_report
      true
    end

    def editor_undo : Bool
      editor_pane? && @project_view.desc_read_undo
    end

    private def edit_desc_insert(ev : Termisu::Event::Key, key, c : Char?) : Nil
      case
      when key.enter? then @project_view.newline
      when ev.ctrl_z? then @project_view.undo
        # Before plain ⌫, which would swallow the modified form as a one-character delete.
      when @project_view.desc_word_delete_key?(ev) then @project_view.desc_motion_key(ev)
      when key.backspace?                          then @project_view.backspace
      when key.up?
        (@project_view.at_top? && !ev.shift?) ? leave_to_strip : @project_view.desc_motion_key(ev)
        # ⇧arrows select, Page keys, ⌥←/→ by word — TextArea#handle_motion_key.
      when @project_view.desc_motion_key(ev) then nil
      else
        if c && !ev.ctrl? && !ev.alt?
          @project_view.insert(c)
          report_replaced(@project_view.last_replaced) # a printable over a selection REPLACES it
          @project_view.set_preedit("")
        end
      end
    end

    def project_copy : Nil
      text = @project_view.desc_copy_text
      copy_text(text)
    end

    # The description selection (or current line) text without copying — "Send selection to".
    def selection_text : String
      @project_view.desc_copy_text
    end

    def project_copy_all : Nil
      # Outside the description, `y` copies the LIST row the pane holds.
      case @project_view.pane
      when :env       then return copy_text(@project_view.selected_env_line || "")
      when :overrides then return copy_text(@project_view.selected_override_line || "")
      when :scope
        rule = @project_view.selected_rule
        return copy_text(rule ? "#{rule.kind} #{rule.match_type} #{rule.pattern}" : "")
      end
      text = @project_view.desc_copy_all
      if text.empty?
        @host.status("nothing to copy")
        return
      end
      written = Clipboard.copy(text)
      @host.status("copied description to clipboard (#{written}b)#{Clipboard.note(written, text)}")
    end

    # --- SCOPE pane: browse the rule list; a/e open the Miner-style popup overlay ---
    # Returns true when consumed; false defers to the keymap — a/e/d fire the scope.*-rule
    # verbs, space opens the action menu, and Global chords (capture/rules/…) work here too
    # (the list is navigable, like History).
    private def handle_project_scope_key(ev : Termisu::Event::Key) : Bool
      list_pane_key(ev, @project_view.scope_at_top?) do |delta|
        # ↵ (nil) opens the same popup as 'e'
        delta ? @project_view.scope_select(delta) : scope_edit_rule
      end
    end

    # The browse ladder the SCOPE / HOST OVERRIDES / ENV lists share. The block moves the
    # selection by its delta, or runs the pane's ↵ action when handed nil. Returns true when
    # consumed; false defers to the keymap — a/e/d (the pane's verbs), space (action menu),
    # Global chords.
    private def list_pane_key(ev : Termisu::Event::Key, at_top : Bool, &) : Bool
      key = ev.key
      if ev.ctrl? && key.lower_p?
        save
        @host.open_palette
      elsif key.escape?
        leave_to_strip
      elsif key.up? || key.lower_k?
        if at_top
          leave_to_strip
        else
          yield -1
        end
      elsif key.down? || key.lower_j?
        yield 1
      elsif key.left? || key.right?
        # Inert: ←/→ belong to the STRIP one tier up, so they must not silently swap cards
        # from inside one. Swallowed rather than deferred so the keymap can't rebind them here.
      elsif key.enter?
        yield nil
      else
        return false
      end
      true
    end

    # --- ACTIVITY pane (#864) ---------------------------------------------------------
    #
    # Read-only: the pane holds nothing to commit, so unlike its four siblings there is no
    # settle path and `esc` is free to mean "close the filter bar, then leave".
    private def handle_project_activity_key(ev : Termisu::Event::Key) : Bool
      key = ev.key
      if ev.ctrl? && key.lower_p?
        @host.open_palette
      elsif key.escape?
        # esc peels one layer at a time: an open filter first (clearing it), then the card.
        #
        # Releasing a filter MUST re-query. `activity_filter_cancel` clears the query and the
        # cursor but leaves the narrowed `@act_rows` — and the paging cursor that goes with
        # them — so without this the pane shows a subset as if it were the whole feed, under a
        # filter bar that says nothing is on, and paging from that cursor drops the events in
        # between.
        if @project_view.activity_filter_cancel
          reload_activity
        else
          leave_to_strip
        end
      elsif key.up? || key.lower_k?
        @project_view.activity_at_top? ? leave_to_strip : @project_view.activity_select(-1)
      elsif key.down? || key.lower_j?
        @project_view.activity_select(1)
        page_activity
      elsif key.left? || key.right?
        # Inert: ←/→ belong to the STRIP one tier up (see the SCOPE handler).
      else
        # ↵ included: it is the second chord on `activity.open` (the shape `discover.open-flow`
        # already uses), so it reaches the verb through the keymap and stays rebindable rather
        # than being a hard-coded twin the Hotkeys editor cannot see.
        return false # ↵/o, s, l, a, /, r, ⇧X (activity.* verbs), space (menu), Global chords
      end
      true
    end

    # The filter bar owns keys while it is editing; claimed by the shell before the keymap so a
    # typed "s" filters instead of cycling the source chip. ↵ keeps the query and leaves edit
    # mode, esc clears it — the OAST callback-filter contract, so `/` means one thing app-wide.
    def activity_querying? : Bool
      @project_view.pane == :activity && @project_view.activity_querying?
    end

    def handle_activity_query_key(ev : Termisu::Event::Key) : Bool
      if ev.key.enter?
        @project_view.activity_filter_commit
        reload_activity
      elsif ev.key.escape?
        @project_view.activity_filter_cancel
        reload_activity
      else
        return false unless @project_view.activity_filter_field.handle_edit_key(ev)
        # Re-query per keystroke, like History's QL bar: the narrowing is the whole point of
        # typing, and a bar that only answered on ↵ would hide what the operator is aiming at.
        reload_activity
      end
      true
    end

    # Pull the next page once the cursor reaches the end of what is loaded. A short page does
    # NOT mean the feed ended — `events_recent` bounds each call to a scan window, so
    # `next_before` is the only thing that may be read as "that is all of it".
    private def page_activity : Nil
      return unless @project_view.activity_at_end? && @project_view.activity_more?
      @project_view.activity_load_more(@host.session.store)
    rescue ex : DB::Error | SQLite3::Exception
      Log.warn(exception: ex) { "activity: paging the event feed failed" }
      @host.status("could not read more of the event feed — see gori.log")
    end

    # --- ACTIVITY verbs (`s` `l` `a` `/` `r` `⇧X` via the keymap + the pane's action menu) ---
    def activity_filter_source : Nil
      @project_view.focus_pane(:activity)
      @project_view.activity_cycle_source
      reload_activity
      src = @project_view.activity_source
      @host.status(src ? "activity: source #{src}" : "activity: all sources")
    end

    def activity_filter_level : Nil
      @project_view.focus_pane(:activity)
      @project_view.activity_cycle_level
      reload_activity
      lvl = @project_view.activity_level
      @host.status(lvl ? "activity: level #{lvl}" : "activity: all levels")
    end

    def activity_filter_actor : Nil
      @project_view.focus_pane(:activity)
      @project_view.activity_cycle_actor
      reload_activity
      act = @project_view.activity_actor
      @host.status(act ? "activity: actor #{ProjectView.act_actor_label(act)}" : "activity: all actors")
    end

    def activity_clear_filters : Nil
      @project_view.focus_pane(:activity)
      unless @project_view.activity_clear_filters
        @host.status("activity: no filters set")
        return
      end
      reload_activity
      @host.status("activity: filters cleared")
    end

    def activity_find : Nil
      @project_view.focus_pane(:activity)
      @host.focus_body
      @project_view.activity_filter_start
    end

    def activity_refresh : Nil
      @project_view.focus_pane(:activity)
      reload_activity
    end

    # Selection-driven lists get PageUp/PageDown/Home/End by moving the cursor a screenful.
    # `ProjectController` has never overridden `body_scroll`, so those keys were dead on every
    # Project pane; a log is the one card where an operator reaches for them by reflex.
    def body_scroll(delta : Int32) : Bool
      return false unless @project_view.pane == :activity
      @project_view.activity_select(delta)
      page_activity
      true
    end

    # --- SCOPE rule verbs (a/e/d via the keymap + the Project action menu) ---
    # Opens the centered popup (kind ←/→ · type ←/→ · pattern · Save), same model as Miner.
    def scope_add_rule : Nil
      @project_view.focus_pane(:scope)
      @host.open_scope_rule_editor(nil, "include", "host", "")
    end

    # Says what is missing, like `scope_delete_rule` below and like every rule list in gori.
    # `e` on an empty list used to be a dead key: the guard was here, it just never spoke, so
    # the pane answered a keypress with nothing at all while `d` two methods down explained
    # itself. Three panes on this tab had the same split.
    def scope_edit_rule : Nil
      rule = @project_view.selected_rule || return @host.status("no scope rule selected")
      @project_view.focus_pane(:scope)
      @host.open_scope_rule_editor(rule.id, rule.kind, rule.match_type, rule.pattern)
    end

    # Deleting a scope rule CONFIRMS, the way deleting a rewrite, colour or probe rule already
    # did. These three project lists were the only policy rules `d` removed outright — and of
    # the four, a scope rule is the one whose loss changes what the proxy lets through, so an
    # accidental keypress here is the most expensive of the set.
    def scope_delete_rule : Nil
      rule = @project_view.selected_rule || return @host.status("no scope rule selected")
      label = "#{rule.include? ? "incl" : "excl"} #{rule.match_type} #{rule.pattern}"
      @host.confirm("DELETE SCOPE RULE", "Delete “#{label}”? This can't be undone.",
        confirm_label: "delete", danger: true) do
        # By the id the question named: the modal stops the operator's keys, not the
        # data_version tick, so a peer's write can move the selection while this is open.
        # And the store's answer, not an assumption: a rolled-back batch leaves the rule
        # gating traffic, and reporting "removed" over one that still gates is the failure
        # this branch exists to prevent.
        case @project_view.scope_delete(rule.id)
        when :ok then @host.status("scope rule deleted: #{rule.pattern}#{scope_blackhole_note}")
          # The peer's delete can black-hole the sandbox exactly as ours would have.
        when :gone then @host.status("scope rule already removed elsewhere: #{rule.pattern}#{scope_blackhole_note}")
        else            @host.status("scope rule NOT removed (project busy) — it still gates traffic")
        end
      end
    end

    # The warning to append to a scope-rule WRITE that has just left Sandbox holding an
    # empty allowlist — i.e. the proxy now refuses everything. The danger-confirm at
    # Runner#toggle_sandbox only fires on the ENABLE edge, so a scope already ON was never
    # re-checked and deleting the last include reported a plain "removed scope rule" while
    # black-holing every request. The live "no scope → ALL blocked" note on the PROJECT
    # SETTINGS card cannot cover this: one pane card renders at a time, so it is off-screen
    # while you are editing rules on the SCOPE pane.
    private def scope_blackhole_note : String
      scope = @host.session.scope
      return "" unless scope.sandbox? && scope.include_count == 0
      " — ⚠ sandbox ON with NO include rules: ALL traffic is now blocked"
    end

    # Apply a rule from the SCOPE popup. Returns true when the overlay should close
    # (success); false keeps it open and toasts the reason (empty / invalid / dup).
    def apply_scope_rule(edit_id : Int64?, kind : String, match_type : String, pattern : String) : Bool
      case @project_view.commit_scope_rule(kind, match_type, pattern, edit_id)
      when :empty
        @host.status("scope: empty pattern")
        false
      when :invalid
        @host.status("scope: #{Scope.validation_error(match_type, pattern.strip) || "invalid pattern"}")
        false
      when :dup
        @host.status("scope: duplicate rule")
        false
      when :failed
        # The store refused the write (busy/locked/closing). Distinct from :dup on purpose —
        # the scope is UNCHANGED and still gating traffic, and a retry is worth making, which
        # is the opposite of what "duplicate rule" tells the operator to do.
        @host.status("scope rule NOT saved (store busy or unwritable) — the scope is unchanged")
        false
      when :ok
        n = @host.session.scope.size
        edited = !edit_id.nil?
        verb = edited ? "updated" : "added"
        # Confirm the write AND say what the lens would do, since it is still off (the common
        # "I added a rule but nothing filtered" confusion). Kept under the 59 columns an 80×24
        # status row has, where a longer clause lost the whole hint.
        msg = "scope rule #{verb} — #{Gori.plural(n, "rule")}"
        unless @host.session.scope.enabled? || edited
          msg += Hotkeys.expand_menu_paths(@host.session.registry, " · {space:scope.lens-toggle} filters to scope")
        end
        # An EDIT can black-hole the proxy too (flip the last include to an exclude), so
        # this path re-asks the same question the delete path does.
        msg += scope_blackhole_note
        @host.status(msg)
        true
      else
        false
      end
    end

    # Feedback after a scope-lens change — editing scope never feels like a silent no-op.
    # Public so the History scope-lens quick-toggle (a shell mediator) reuses it.
    def toast_scope_state : Nil
      scope = @host.session.scope
      n = scope.size
      @host.status(
        if !scope.enabled?
          # Probe's list is issues, not flows (the lens filters it too — `ProbeView#set_scope`).
          "scope lens OFF — showing all #{@host.active_tab == :probe ? "findings" : "flows"}"
        elsif n == 0
          # Signpost the add path for where the toggle fired: 'a' on the Project scope
          # pane itself, else point at the Project tab from History/Sitemap.
          @host.active_tab == :project ? "scope lens ON, but no rules yet — add one here (a)" : "scope lens ON, but no rules yet — add some in the Project tab"
        else
          "scope lens ON — showing in-scope only (#{Gori.plural(n, "rule")})"
        end
      )
    end

    # Feedback after a sandbox change — a BLOCKING toggle must never be silent, and the
    # empty-scope case (ON blocks EVERYTHING) has to be called out loudly. Public so the
    # Runner's toggle_sandbox reuses it after both the plain flip and the danger-confirm path.
    def toast_sandbox_state : Nil
      scope = @host.session.scope
      @host.status(
        if !scope.sandbox?
          "sandbox OFF — all captured traffic passes through"
        elsif scope.include_count == 0
          # Signpost the add path for where the toggle fired (mirrors toast_scope_state): 'a' on
          # the Project scope pane itself, else point at the Project tab. The palette's
          # scope.toggle-sandbox fires this from ANY tab, where "here, a" adds nothing.
          @host.active_tab == :project ? "⚠ sandbox ON but NO scope include rules — ALL traffic is blocked (add an include here, a)" : "⚠ sandbox ON but NO scope include rules — ALL traffic is blocked (add one in the Project tab)"
        else
          "sandbox ON — only in-scope traffic passes; everything else is blocked"
        end
      )
    end

    # --- HOST OVERRIDES pane: browse the override list (or route to the add/edit row) ---
    # Returns true when consumed; false defers to the keymap — a/e/d fire the
    # hostoverride.*-entry verbs, space opens the action menu, and Global chords work too.
    # The add-row sub-mode swallows everything (text).
    private def handle_project_overrides_key(ev : Termisu::Event::Key) : Bool
      return (handle_project_ov_add_key(ev); true) if @project_view.ov_adding?
      list_pane_key(ev, @project_view.ov_at_top?) do |delta|
        delta ? @project_view.ov_select(delta) : @project_view.ov_edit_start
      end
    end

    # The inline "add"/"edit" row: type "IP host", ↵ commits, ⌫ on an empty input
    # cancels, esc cancels. (No kind/type chips — unlike the SCOPE add-row.)
    private def handle_project_ov_add_key(ev : Termisu::Event::Key) : Nil
      key = ev.key
      if key.escape?
        @project_view.cancel_ov_add
      elsif key.enter?
        commit_override
      elsif key.backspace?
        # ⌫ on an already-empty row means "I am done here", so the empty check comes BEFORE
        # the field sees the key — `TextField#backspace` on an empty value is a silent no-op
        # and the row would sit there with no way out but esc.
        @project_view.cancel_ov_add unless ProjectController.backspace_row(@project_view.ov_field)
      elsif key.tab?
        # ↹ types the IP/host separator rather than jumping focus. There is nowhere to jump
        # to: this row is one field holding two values, and the pair is what `ov_commit`
        # parses. Same in the ENV row below and in both global editors under Settings.
        @project_view.ov_field.try(&.insert(' '))
      else
        # Everything else goes through the shared editor: caret motion, word jumps, Home/End,
        # selection, ⌥⌫, Delete and ^Z — the keys this row used to answer with ←/→ alone.
        @project_view.ov_field.try(&.handle_edit_key(ev))
      end
    end

    # --- HOST OVERRIDES verbs (a/e/d via the keymap + the action menu) ---
    # Each takes body focus first: the space menu also reaches these from the sub-tab STRIP,
    # and an inline row that opens while focus sits a tier up would draw a caret nothing types
    # into (the strip swallows plain keys). Raw focus_body — the pane is already the right one.
    def hostov_add_entry : Nil
      @host.focus_body
      @project_view.ov_add_start
    end

    def hostov_edit_entry : Nil
      return @host.status("no host override selected") unless @project_view.selected_override_host
      @host.focus_body
      @project_view.ov_edit_start
    end

    def hostov_delete_entry : Nil
      entry = @project_view.selected_override || return @host.status("no host override selected")
      host = entry.host
      @host.confirm("DELETE HOST OVERRIDE", "Delete the override for “#{host}”? This can't be undone.",
        confirm_label: "delete", danger: true) do
        # By id, for the reason `scope_delete_rule` gives: the tick runs under the modal.
        case @project_view.ov_delete(entry.id)
        when :ok   then @host.status("host override deleted: #{host}")
        when :gone then @host.status("host override already removed elsewhere: #{host}")
        else            @host.status("host override NOT deleted (project busy) — it is still in effect")
        end
      end
    end

    # Toasts the outcome and returns it, so the pointer's leave-to-save path can tell a row
    # that closed from one that stayed.
    private def commit_override : Symbol
      outcome = @project_view.ov_commit
      case outcome
      when :empty   then @host.status("host override: empty")
      when :invalid then @host.status(%(host override: need "IP host" — a valid IP + a hostname))
      when :dup     then @host.status("host override: host already mapped — edit it (e)")
      when :failed  then @host.status("host override NOT saved (store busy or unwritable) — nothing changed")
      when :updated then @host.status("host override updated — #{@host.session.host_overrides.size} total")
      when :ok      then @host.status("host override added — #{@host.session.host_overrides.size} total")
      end
      outcome
    end

    # --- ENV pane: browse the var list (or route to an inline add/edit or prefix row).
    # Returns true when consumed; false defers to the keymap — a/e/d fire the env.*-var
    # verbs, space opens the action menu (Env scope: add/edit/delete + change prefix),
    # and Global chords work here too. The add/prefix sub-modes swallow everything (text).
    private def handle_project_env_key(ev : Termisu::Event::Key) : Bool
      return (handle_project_env_add_key(ev); true) if @project_view.env_adding?
      return (handle_project_env_prefix_key(ev); true) if @project_view.env_prefix_editing?
      list_pane_key(ev, @project_view.env_at_top?) do |delta|
        delta ? @project_view.env_select(delta) : @project_view.env_edit_start
      end
    end

    # --- ENV verbs (a/e/d via the keymap + the Env action menu) ---
    # Body focus first, for the same reason as the HOST OVERRIDES verbs above.
    def env_add_var : Nil
      @host.focus_body
      @project_view.env_add_start
    end

    def env_edit_var : Nil
      return @host.status("no env var selected") unless @project_view.selected_env_key
      @host.focus_body
      @project_view.env_edit_start
    end

    def env_delete_var : Nil
      key = @project_view.selected_env_key || return @host.status("no env var selected")
      # The KEY, never the value — a confirm is a modal an operator may be sharing a screen on.
      @host.confirm("DELETE ENV VAR", "Delete “#{key}”? This can't be undone.",
        confirm_label: "delete", danger: true) do
        if removed = @project_view.env_delete(key)
          # Whether the write COMMITTED, like the host-override sibling above and like MCP's
          # `delete_env_var` / `gori run project env delete`. A dropped write reported as
          # "deleted" stayed convincing for the whole session, and the var came back at the
          # next launch.
          ok = persist_env_vars(removed) == :ok
          @project_view.reload_env_vars
          @host.status(ok ? "env var deleted: #{removed}" : "env var NOT deleted (project busy or unwritable) — try again")
        else
          @host.status("env var #{key} was already removed")
        end
      end
    end

    # Persist ONE edit, the way MCP's `set_env_var` / `delete_env_var` and `gori run project env`
    # do: the read happens inside the write transaction (`Env.mutate_project`), so a key a peer
    # added or deleted while this pane was open is neither dropped nor resurrected. Writing the
    # pane's whole copy back did both.
    #
    # `upsert` holds the original key, new key and value for an edit. Nil deletes `key`.
    # An edit that renames its row replaces the old key in place.
    private def persist_env_vars(key : String, upsert : {String?, String, String}? = nil) : Symbol
      store = @host.session.store
      duplicate = false
      ok = Env.mutate_project(store) do |vars|
        next vars.reject! { |(k, _)| k == key } unless upsert
        orig, _, val = upsert
        # Check the destination against the transaction's table. A peer can claim it
        # while the pane is editing.
        duplicate = orig != key && vars.any? { |(k, _)| k == key }
        next nil if duplicate
        i = orig.try { |o| vars.index { |(k, _)| k == o } }
        next vars << {key, val} unless i
        vars[i] = {key, val}
        vars.each_with_index.reject { |(k, _), j| k == key && j != i }.map(&.[0]).to_a
      end
      return :failed unless ok
      return :dup if duplicate
      Env.log_saved(store, Settings.project_env_vars)
      :ok
    end

    def env_edit_prefix : Nil
      @host.focus_body
      @project_view.env_prefix_edit_start
    end

    def env_var_selected? : Bool
      @project_view.env_vars.size > 0
    end

    # Mirrors `handle_project_ov_add_key`, including the ⌫-closes-an-empty-row rule and the
    # separator on ↹.
    private def handle_project_env_add_key(ev : Termisu::Event::Key) : Nil
      key = ev.key
      if key.escape?
        @project_view.cancel_env_add
      elsif key.enter?
        commit_project_env
      elsif key.backspace?
        @project_view.cancel_env_add unless ProjectController.backspace_row(@project_view.env_field)
      elsif key.tab?
        @project_view.env_field.try(&.insert(' ')) # Tab types the KEY/VALUE separator, not a pane jump
      else
        @project_view.env_field.try(&.handle_edit_key(ev))
      end
    end

    # Returns the outcome too — see `commit_override`.
    private def commit_project_env : Symbol
      outcome = @project_view.env_commit { |row| persist_env_vars(row[1], row) }
      case outcome
      when :empty then @host.status("env var: empty")
      when :invalid then @host.status( # The KEY rule spelled out, as the global editor's copy of this message already did — a
      # rejected entry is usually a key with a dash or a leading digit, so naming the shape is
      # the difference between one retry and three.
%(env var: need "KEY VALUE" or "KEY=value" — KEY is [A-Za-z_][A-Za-z0-9_]*))
      when :dup    then @host.status("env var: KEY already defined")
      when :failed then @host.status("env var NOT saved (project busy or unwritable) — ↵ to retry")
      when :ok
        @project_view.reload_env_vars(saved_key: @project_view.selected_env_key)
        @host.status("env var saved — #{@project_view.env_vars.size} total")
      end
      outcome
    end

    # The one-line prefix editor: type the sigil, ↵ commits, ⌫ on an empty input
    # cancels, esc cancels. Mirrors the add-row, but the prefix is a GLOBAL setting.
    private def handle_project_env_prefix_key(ev : Termisu::Event::Key) : Nil
      key = ev.key
      if key.escape?
        @project_view.cancel_env_prefix_edit
      elsif key.enter?
        commit_project_env_prefix
      elsif key.backspace?
        @project_view.cancel_env_prefix_edit unless ProjectController.backspace_row(@project_view.env_field)
      else
        @project_view.env_field.try(&.handle_edit_key(ev)) # a sigil has no separator, so ↹ is the field's no-op
      end
    end

    # Persist the prefix to GLOBAL Settings (it's not per-project) + refresh highlight so
    # every editor re-tints the new sigil immediately. Failure to write settings.json is
    # surfaced but the in-memory prefix still applies for the session.
    private def commit_project_env_prefix : Symbol
      kind, prefix = @project_view.env_prefix_commit
      case kind
      when :empty then @host.status("env prefix: empty")
      when :ok
        # The SIGIL is global and shares the `env` section with the grammar, which the merge
        # rewrites whole: follow the file's grammar first so this write says nothing about it
        # (`EnvSyntaxSeam`, the same seam the Settings env card's saves take). FOLLOW, not just
        # adopt — a peer's switch re-spells this project's stored tokens, and the notices go in
        # the ring beside the open-time ones rather than being swallowed by a prefix save.
        EnvSyntaxSeam.announce(EnvSyntaxSeam.follow(@host.session), @host.notifications)
        Settings.env_prefix = prefix
        ok = Settings.save
        Env.bump_highlight_rev if ok
        @host.status(ok ? "env prefix saved — #{prefix.inspect}" : "env prefix applied — could not save to #{Settings.path}")
      end
      kind
    end

    # --- NETWORK pane: scope-lens toggle (row 0) + inline network fields (rows 1-3).
    # handle_body_key returns true for it, so the pane OWNS every key — space toggles the lens
    # on its row, and the text fields accept letters, so nothing falls through to the keymap.
    private def handle_project_settings_key(ev : Termisu::Event::Key) : Nil
      key = ev.key
      if ev.ctrl? && key.lower_p?
        commit_project_settings(on_leave: true)
        save
        @host.open_palette
      elsif key.escape?
        cancel_settings_to_strip
      elsif key.up?
        settings_move(-1)
      elsif key.down?
        settings_move(1)
      else
        handle_project_settings_action(ev)
      end
    end

    # ↑ off row 0 pops up to the sub-tab strip; ↓ off the last row clamps (the strip is the
    # single way out, so there's no second exit to hunt for). ONLY ↑/↓ move rows — the text
    # fields need j/k as input.
    private def settings_move(dir : Int32) : Nil
      if dir < 0 && @project_view.set_at_top?
        leave_settings_to_strip
      else
        @project_view.set_select(dir) # clamps at the last row
      end
    end

    # Leaving the NETWORK card always applies its pending edit first (the on_leave contract:
    # an invalid field is dropped rather than kept half-typed).
    private def leave_settings_to_strip : Nil
      commit_project_settings(on_leave: true)
      leave_to_strip
    end

    # esc is the one leave that does NOT apply: it drops every unapplied edit (network and proto
    # halves) back to what is stored, pin state included, and then leaves as before. Nothing is
    # committed, so the live proxy is never rebound by an esc. ↵, ↑ off the top, Tab and a click
    # out still apply.
    private def cancel_settings_to_strip : Nil
      @project_view.set_preedit("")
      @project_view.refresh_settings
      @project_view.refresh_protos
      leave_to_strip
    end

    # Both halves of the pane, each on its OWN dirty check. Editing the proto-schema path must
    # not re-apply (and re-BIND) six unchanged network values, and saving a bind port must not
    # re-parse descriptor sets — so they are two commits behind one entry point rather than one
    # commit over a seven-field tuple.
    #
    # Neither may swallow the other's sentence. They share ONE status line, so both toasts are
    # joined rather than raced: a bad bind port and a loaded schema in the same ↵ used to leave
    # only the schema on screen, with the field the operator has to fix saying nothing about
    # why it was refused. Proto runs first so a network REFUSAL reads last.
    private def commit_project_settings(on_leave : Bool = false) : Nil
      proto = commit_project_protos
      net = commit_project_network(on_leave: on_leave)
      said = [proto, net].compact
      @host.status(said.join(" · ")) unless said.empty?
    end

    # Persist + load this project's gRPC `.proto` schema (#823), returning its toast (nil when
    # the field is unchanged). No validation gate: a path is not "invalid", it either resolves
    # to descriptor sets or it does not, and the loader answers that in the toast (and in the
    # row's own marker) far more usefully than a refusal would. A blank field means the
    # convention directory.
    private def commit_project_protos : String?
      return nil unless @project_view.protos_dirty?
      line, saved = @host.apply_project_protos(@project_view.protos_value)
      @project_view.refresh_protos if saved # NOT refresh_settings — that would reset the network fields
      line
    end

    private def handle_project_settings_action(ev : Termisu::Event::Key) : Nil
      if @project_view.settings_protocol_row?
        handle_project_settings_protocol_key(ev)
      elsif @project_view.settings_auth_row?
        handle_project_settings_auth_key(ev)
      elsif @project_view.settings_toggle_row?
        handle_project_settings_toggle_key(ev)
      elsif @project_view.settings_text_row?
        handle_project_settings_field_key(ev)
      end
    end

    private def handle_project_settings_protocol_key(ev : Termisu::Event::Key) : Nil
      key = ev.key
      if key.left?
        @project_view.cycle_settings_protocol(-1)
      elsif key.right? || key.enter? || key.space?
        @project_view.cycle_settings_protocol(1)
      end
    end

    # The two toggle rows (scope lens, sandbox): space/↵ flips whichever is selected. ↑/↓ are
    # handled by settings_move before we get here; ←/→ belong to the strip, so they're inert.
    private def handle_project_settings_toggle_key(ev : Termisu::Event::Key) : Nil
      key = ev.key
      if key.enter? || key.space?
        @project_view.settings_sandbox_row? ? @host.toggle_sandbox : @host.toggle_scope_lens
      end
    end

    private def handle_project_settings_auth_key(ev : Termisu::Event::Key) : Nil
      key = ev.key
      if key.enter? || key.space? || key.left? || key.right?
        @project_view.toggle_settings_auth
      end
    end

    # Text rows (bind / proxy / credentials / timeouts / capture cap / proto schema): type to
    # edit, ↵ applies,
    # ←/→ move the caret (clamped — they no longer escape the card sideways).
    private def handle_project_settings_field_key(ev : Termisu::Event::Key) : Nil
      key = ev.key
      if key.enter?
        commit_project_settings(on_leave: false)
      elsif key.left?
        @project_view.set_move_cursor(-1)
      elsif key.right?
        @project_view.set_move_cursor(1)
      elsif key.backspace?
        @project_view.set_backspace
      elsif c = LineEdit.typed_char(ev)
        @project_view.set_input(c)
        @project_view.set_preedit("") # commit any preedit
      end
    end

    # Validate + apply the pane's network fields to THIS project (persist to its DB + live
    # rebind). `on_leave` = the commit fired because the pane is being left (Tab/arrow/click;
    # esc cancels instead, see `cancel_settings_to_strip`) rather than an explicit ↵: a leave with an invalid field drops the bad edit, while
    # ↵ keeps it so the user can fix it. Dirty-guarded so an unchanged pane never re-applies.
    #
    # "Drops the bad edit" means THAT field, not the card. A leave applies (DESIGN.md §7
    # 2026-11-19), so the operator's other edits in the same visit are applied without it, and
    # the toast names each field it dropped. Reloading every field here (the old shape)
    # threw away a valid connect timeout beside an invalid capture limit and said nothing.
    # Each round either clears its refusal by reverting a changed field or drops everything,
    # so the loop ends.
    private def commit_project_network(on_leave : Bool = false) : String?
      return nil unless @project_view.settings_dirty?
      dropped = [] of String
      loop do
        checked = project_network_config
        if checked.is_a?(Settings::ProjectNetworkConfig)
          line = persist_project_network(checked)
          return dropped.empty? ? line : "#{dropped.join(" · ")} — dropped · #{line.sub(/\Aproject network /, "network ")}"
        end
        return settings_invalid(checked.message) unless on_leave
        unless label = revert_blamed_group(checked)
          # No single edit can be blamed: the refusal stands with every changed group reverted
          # in turn (a broken inherited upstream, say), so drop them all and say so.
          @project_view.refresh_settings
          return "#{(dropped << checked.groups.first[0]).uniq.join(" · ")} — all network edits dropped"
        end
        dropped << label unless dropped.includes?(label) # a toast never repeats a refusal
        return "#{dropped.join(" · ")} — dropped" unless @project_view.settings_dirty?
      end
    end

    # Revert the first of the refusal's groups whose revert CLEARS that refusal, and keep the
    # rest of the card as typed. A group whose revert leaves the same refusal standing is put
    # back as it was: blaming it would drop a valid edit (a fixed username beside a proxy turned
    # off) and then refuse anyway.
    # Answers the reverted group's toast label, or nil when no revert clears the refusal.
    private def revert_blamed_group(refusal : NetworkRefusal) : String?
      refusal.groups.each do |label, group|
        before = @project_view.settings_snapshot
        next unless @project_view.revert_settings_fields(group)
        again = project_network_config
        return label unless again.is_a?(NetworkRefusal) && again.message == refusal.message
        @project_view.restore_settings_snapshot(before)
      end
      nil
    end

    # A network refusal: the full sentence ↵ shows, and the field groups to blame, in the order
    # a leave should try them, each with the short label a leave's toast names it by.
    private record NetworkRefusal, message : String, groups : Array({String, Array(Int32)})

    # The pane's network fields as a config to apply, or the first refusal. Grouped because
    # three of the fields only mean something together (proxy kind + host + port, auth + its
    # credentials).
    private def project_network_config : Settings::ProjectNetworkConfig | NetworkRefusal
      host, port_s, _protocol, _proxy_host, _proxy_port, destination, auth_s, username, password, connect_s, idle_s, cap_s =
        @project_view.settings_values
      if err = bind_host_problem(host)
        return refusal(err, "bind IP", host, [0])
      end
      port = port_s.to_i?
      unless port && 0 <= port <= 65535
        return refusal("invalid bind port #{port_s.inspect}", "bind port", port_s, [ProjectView::SETTINGS_BIND_PORT_INDEX])
      end
      upstream, proxy_error = @project_view.settings_upstream_proxy
      if proxy_error
        return refusal(proxy_error, "upstream proxy", nil, PROXY_FIELDS)
      end
      if err = Settings.upstream_proxy_error(upstream)
        return refusal(err, "upstream proxy", nil, PROXY_FIELDS)
      end
      if err = Settings.upstream_destination_error(destination)
        return refusal(err, "destination", destination, [ProjectView::SETTINGS_DESTINATION_INDEX])
      end
      auth, auth_error = Settings.build_project_proxy_auth(upstream, auth_s == "on", username, password)
      return auth_refusal(auth_error, upstream) if auth_error
      connect = positive_secs(connect_s)
      return refusal("invalid connect timeout #{connect_s.inspect} (seconds, min 1)", "connect timeout", connect_s, [CONNECT_FIELD]) unless connect
      idle = positive_secs(idle_s)
      return refusal("invalid idle timeout #{idle_s.inspect} (seconds, min 1)", "idle timeout", idle_s, [CONNECT_FIELD + 1]) unless idle
      cap = positive_secs(cap_s)
      return refusal("invalid capture limit #{cap_s.inspect} (MiB, min 1)", "capture limit", cap_s, [CONNECT_FIELD + 2]) unless cap
      cap = cap.clamp(1, Settings::MAX_CAPTURE_MAX_MIB) # keep cap*1024*1024 inside Int32
      Settings::ProjectNetworkConfig.new(host, port, upstream, auth, connect, idle, cap, destination)
    end

    # A proxy that is off or unusable is what an "auth requires an upstream proxy" refusal is
    # about, so the proxy change is blamed first; any other auth refusal is the auth row's own.
    # `revert_blamed_group` moves on when the first guess does not clear it.
    private def auth_refusal(message : String, upstream : String) : NetworkRefusal
      route = Settings.parse_upstream_proxy(upstream)
      proxy = {"upstream proxy invalid for auth", PROXY_FIELDS}
      own = {"proxy auth invalid", AUTH_FIELDS}
      NetworkRefusal.new(message, route.direct? || route.configuration_error ? [proxy, own] : [own, proxy])
    end

    # A one-group refusal whose toast label quotes the typed value, cut so a leave's toast fits
    # the status line (`capture limit "abc" invalid — dropped · network saved`).
    private def refusal(message : String, field : String, value : String?, group : Array(Int32)) : NetworkRefusal
      label = value ? %(#{field} "#{value.size > 6 ? "#{value[0, 5]}…" : value}" invalid) : "#{field} invalid"
      NetworkRefusal.new(message, [{label, group}])
    end

    # Field indices (`ProjectView#settings_values` order) for the groups above.
    private PROXY_FIELDS = [ProjectView::SETTINGS_PROTOCOL_INDEX, ProjectView::SETTINGS_PROXY_HOST_ROW - ProjectView::SETTINGS_FIELD_BASE,
                            ProjectView::SETTINGS_PROXY_PORT_INDEX]
    private AUTH_FIELDS = [ProjectView::SETTINGS_AUTH_INDEX, ProjectView::SETTINGS_USERNAME_INDEX,
                           ProjectView::SETTINGS_PASSWORD_INDEX]
    private CONNECT_FIELD = ProjectView::SETTINGS_PASSWORD_INDEX + 1 # then idle, then capture limit

    private def persist_project_network(config : Settings::ProjectNetworkConfig) : String
      line, saved = @host.apply_project_network(config)
      @project_view.refresh_settings if saved
      line
    end

    # Why `host` cannot be this project's bind address, or nil. Beyond "required", the same check
    # the global editor, the wizard and `gori run project network set` run: a typo'd address
    # stored here fails every rebind and every later open of this project.
    private def bind_host_problem(host : String) : String?
      host.empty? ? "bind IP is required" : Settings.bind_host_error(host)
    end

    # A whole number of at least 1, or nil. Shared by the three numeric project fields so they
    # reject the same things (blank, non-numeric, 0, negative) with the same wording.
    private def positive_secs(value : String) : Int32?
      n = value.strip.to_i?
      n && n >= 1 ? n : nil
    end

    # The refusal SENTENCE, handed back so `commit_project_settings` can place it beside the
    # proto half's rather than have one overwrite the other.
    private def settings_invalid(msg : String) : String
      msg.starts_with?("settings:") ? msg : "project network: #{msg}"
    end
  end
end
