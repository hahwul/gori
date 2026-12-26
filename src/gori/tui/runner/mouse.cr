# Mouse dispatch: press / drag / double-click / right-click routing and the scroll wheel —
# reopens Gori::Tui::Runner (see tui/runner.cr for the event loop, Host facade, overlays,
# and rendering). Mouse coords are 1-based and Rect is 0-based, so they are decoded once on
# the way in and every helper below takes 0-based mx/my.
class Gori::Tui::Runner < Gori::Verb::ExecContext
  # --- mouse dispatch ------------------------------------------------------
  # Mouse coords are 1-based; Rect is 0-based → decoder once (mx/my). We recompute
  # Layout.compute from the LIVE size (identical to render), so the click geometry
  # can't drift from what was drawn. The click path mirrors handle_key's precedence:
  # the space menu → centered modal overlays → tab bar → sub-tab strip →
  # per-tab body. Wheel is routed separately. NOTE: enabling mouse takes over the
  # terminal's alternate-scroll (which used to arrive as ↑/↓ key bursts), so wheel
  # MUST be handled here or list scrolling silently dies.
  private def handle_mouse(ev : Termisu::Event::Mouse) : Nil
    @detail_pin = nil # see Runner#history_target_flow_id — the pin lives for one event only
    return unless ev.press? || ev.wheel? || ev.motion? || ev.button.release?
    w, h = @backend.size
    return unless Layout.usable?(w, h)
    layout = Layout.compute(w, h, statusline_active?)
    mx, my = ev.x - 1, ev.y - 1
    # The filter owns the keyboard even when a click would put an editor in
    # INS. Keep the body (including its scrollbars) inert until Enter or Esc.
    if filter_captures_pointer?(layout, mx, my, ev)
      @quit_armed = false
      cancel_pointer_gesture
      return
    end
    # A notch scrolls a viewport; it is not "the next action", so it does not clear the
    # toast the way a keypress or a press does — the message stays readable while the
    # operator scrolls past what it names. (The quit arm still drops: any input disarms.)
    if ev.wheel?
      @scrollbars.try(&.cancel)
      @quit_armed = false
      return unless ev.button.wheel_up? || ev.button.wheel_down?
      handle_wheel(layout, mx, my, ev.button.wheel_up? ? -1 : 1)
    elsif ev.motion?
      dispatch_drag(layout, mx, my) # button held + pointer moved → extend a selection
    elsif ev.button.release?
      finish_drag
    elsif ev.button.right?
      @quit_armed = false
      cancel_pointer_gesture
      handle_right_click(layout, mx, my)
    else
      @quit_armed = false
      press_left(layout, mx, my) if ev.button.left?
    end
  end

  private def filter_captures_pointer?(layout : Layout, mx : Int32, my : Int32, ev : Termisu::Event::Mouse) : Bool
    return false unless @overlay.none? && !pointer_capture_elsewhere?
    return false unless ctl = @tabs[@active_tab]?
    if layout.body.contains?(mx, my)
      return ctl.subtab_filter_editing? || ctl.subtab_no_match?
    end
    # An explicit return to the top bar cancels an unfinished query like Esc.
    # Otherwise the next digit would be typed into the filter under TABS.
    if ctl.subtab_filter_editing? && ev.press? && ev.button.left? && layout.menu.contains?(mx, my)
      ctl.clear_subtab_filter
    end
    false
  end

  # --- press / drag / double-click ----------------------------------------
  #
  # A second press in the SAME cell within this window is a double-click. Time-based like
  # every other UI's, because a terminal reports two independent presses and nothing that
  # says they belong together — the cell test is what keeps a fast click on one word and
  # then another from reading as a double.
  DOUBLE_CLICK_WINDOW = 400.milliseconds

  @last_press = nil.as({Int32, Int32, Time::Instant}?)
  # A drag is in flight: the press landed on a body pane that took it, so motion extends a
  # selection instead of being ignored. Cleared on release, and on any press that did not
  # land somewhere draggable — otherwise a click on the tab bar would leave the flag set and
  # the next stray motion would extend a selection the operator had moved on from.
  @dragging = false
  # The press just dispatched opened, closed or committed a modal (see `modal_layer`), or
  # ran a space-menu row. Set by `press_left` after every ordinary press, so it describes only
  # the press immediately before the next one.
  @modal_pressed = false
  # Whether the press just dispatched reached the ACTIVE TAB'S BODY — i.e. whether
  # `click_body` ran and the controller got a `handle_click` at all.
  #
  # `drag_press_target?` re-derives `dispatch_click`'s precedence approximately, and the two
  # had drifted: the SUB-TAB STRIP tier consumes any press on the chip row (`click_subtab_strip`
  # returns true "even between chips") and only moves focus when a press lands ON a chip — so a
  # press on the empty half of that row leaves `@focus == :body`, never reaches the tab, and was
  # then offered to `supports_drag?` anyway. Every controller answers that from state its own
  # `handle_click` maintains, so the answer was the PREVIOUS press's: a click in a note, then one
  # on the strip's empty half, then a twitch, extended the editor's band — and under
  # `settings:mouse` drag-copy put it on the clipboard. The companion and top-bar tiers have the
  # same shape.
  #
  # Recorded rather than re-derived, so a tier added to `dispatch_click` tomorrow is covered
  # without a second copy of its precedence here.
  @click_reached_body = false

  @scrollbars : Scrollbars?
  @scroll_layer : UInt64?

  # A modal can open between mouse events, including before its first draw.
  private def scroll_layer : UInt64
    {@active_tab, @overlay, modal_layer, prompt_picker.try(&.object_id), @backend.size}.hash
  end

  private def press_scrollbar(layout : Layout, mx : Int32, my : Int32) : Bool
    bars = @scrollbars || return false
    bars.cancel
    return false unless @scroll_layer == scroll_layer
    return false unless bars.press(mx, my) { |x| dispatch_click(layout, x, my) }
    @dragging = false
    @last_press = nil
    @modal_pressed = false
    true
  end

  private def cancel_pointer_gesture : Nil
    @scrollbars.try(&.cancel)
    @dragging = false
    @last_press = nil
    @modal_pressed = false
  end

  # Button up. Under `settings:mouse` Drag release = "select + copy" this also puts the band
  # the drag just built on the clipboard — the primary-selection gesture a terminal gives you
  # natively, and the one gori took away by claiming the mouse in the first place.
  #
  # Three guards, all load-bearing. A plain CLICK ends in a release too, and `read_copy` with
  # nothing selected copies the WHOLE PANE (`read_selection_active? ? x_copy : x_copy_all`) —
  # so without `@dragging` every click would dump the pane to the clipboard, and without
  # `read_selection_active?` a press-and-jiggle that selected nothing would do the same.
  #
  # The third is `active_overlay`, and it is about WHOSE band this is. `dispatch_drag` resolves
  # the migrated overlay FIRST, so a drag inside one extends that modal's own `TextField` /
  # `TextArea` — while `read_selection_active?` / `read_copy` dispatch on `@active_tab` and
  # cannot see it. A copy on that release would not be the band the operator just dragged: it
  # would be whatever selection the tab UNDERNEATH still had (a Repeater REQUEST band left live
  # before opening a modal, say), announced in a toast as though it were. Written as a guard
  # rather than as a fix for something observed — driving the built TUI, no modal was found
  # whose `supports_drag?` press actually armed `@dragging` — but the two dispatches disagree
  # about who owns a drag, and only one of them is allowed to end in a clipboard write.
  #
  # The History detail is deliberately NOT excluded by this: it is the `@overlay.detail?` enum
  # state, not an `active_overlay`, which is why `read_copy` has an arm for it and why a drag
  # there copies (verified against the built binary).
  #
  # Otherwise routed through `read_copy`, the identical seam the `y` / `^Y` verbs use, so what
  # "copy" means on each tab — and the wording of the toast that confirms it — cannot drift
  # from the keyboard path.
  private def finish_drag : Nil
    @scrollbars.try(&.cancel)
    if @dragging && Settings.mouse_drag_copy? && active_overlay.nil? &&
       !pointer_capture_elsewhere? && !@overlay.palette? && read_selection_active?
      @quit_armed = false
      read_copy
    end
    @dragging = false
  end

  private def press_left(layout : Layout, mx : Int32, my : Int32) : Nil
    now = Time.instant
    prev = @last_press
    double = prev && (now - prev[2]) <= DOUBLE_CLICK_WINDOW && prev[0] == mx && prev[1] == my
    # A double-click consumes the pair: a THIRD press in the same cell starts a new pair
    # rather than reading as another double (and, on the way, as a triple nobody asked for).
    @last_press = double ? nil : {mx, my, now}
    # THE SECOND PRESS OF A DOUBLE-CLICK BELONGS TO WHATEVER THE FIRST PRESS DID. A picker
    # row, a space-menu row and a confirm button act on a single click and close their card;
    # a top-bar chip, Miss Ring and the `0:Tabs` pill open one. The paired press then found a
    # different screen under the same cell: the list behind a closed card (the cursor jumped
    # to a row the operator never chose, and the next `d`/`s` acted on it), or click-away on
    # the card just opened (the button read as doing nothing). So the pair's second press is
    # swallowed whole, and it does not wipe the toast the first press's action left — that
    # toast is the only word on what the click did. Scoped to the press that PAIRS with one
    # that changed the modal layer, never to geometry, so no cell of a card goes dead.
    if double && @modal_pressed
      @modal_pressed = false
      @dragging = false
      return
    end
    @toast = nil
    @toast_seen = nil # as a key does: a click repeating the same toast is fresh feedback
    return if press_scrollbar(layout, mx, my)
    before = modal_layer
    @modal_pressed = false # click_space_menu re-arms it for a row it ran
    if double && dispatch_double_click(layout, mx, my)
      @dragging = false
    else
      dispatch_click(layout, mx, my)
      @dragging = drag_press_target?(layout, mx, my)
    end
    @modal_pressed ||= modal_layer != before
  end

  # What captures the pointer right now — compared across one press by `press_left` to tell
  # whether that press opened, closed or swapped a modal. The History detail is deliberately
  # absent: it is a body drill-in, not a capturing modal, and a double-click on a list row
  # that drills in on the first press is the gesture working, not a second press to swallow.
  private def modal_layer
    {@space_menu_open, copy_as_shown?, send_to_shown?, active_overlay.try(&.object_id),
     @overlay.palette?, @goto_open, @search_open, @rename_open, @tag_edit_open}
  end

  # Whether a press at these coords landed somewhere that can extend a selection — i.e.
  # whether the motion that follows means anything.
  #
  # TWO tiers, in `dispatch_click`'s order, because whatever took the PRESS is what the
  # motion continuing it has to reach: the migrated modal on top when it opts in
  # (`Overlay#supports_drag?`), otherwise the active tab's body pane. Everything that
  # captures a click without owning selectable text answers false — the space menu, the
  # copy-as / send-to pickers, the bottom prompts, and the two un-migrated modals.
  #
  # The overlay tier is new. It used to read "nothing else (tab bar, sub-tab strip,
  # overlays, the bottom prompts) drags", which made the modals that embed a full
  # multi-line editor the one class of text box where the keyboard could select and the
  # pointer could not.
  #
  # `!modal_overlay?` on the TAB tier and NOT `@overlay.none?`, mirroring `dispatch_click`'s
  # own precedence: `:detail` is a History body drill-in rather than a capturing modal, so a
  # press inside it reaches the tab — and so must the drag and the double-click that follow,
  # or the request/response text is the one place selection works by keyboard and not by mouse.
  # The contexts that swallow a press without owning any geometry a pointer gesture could
  # continue into — the space menu, the copy-as / send-to pickers, and the four bottom
  # prompts. Shared by the drag and double-click tiers so the two can't drift apart.
  private def pointer_capture_elsewhere? : Bool
    @space_menu_open || copy_as_shown? || send_to_shown? ||
      @goto_open || @search_open || @rename_open || @tag_edit_open
  end

  private def drag_press_target?(layout : Layout, mx : Int32, my : Int32) : Bool
    return false if pointer_capture_elsewhere?
    # An overlay hit-tests its own card, so the shell asks only whether it opts in — it owns
    # no geometry inside the modal to test against.
    if ov = active_overlay
      return false unless ov.overlay_box(layout.body).try { |box| !box.empty? }
      return ov.supports_drag?
    end
    return false if modal_overlay? # palette / more menu: capture without dragging
    return false unless @focus == :body
    # The press has to have REACHED the tab. A controller answers `supports_drag?` from what
    # its own `handle_click` recorded, so asking after a press an earlier tier consumed gets
    # the last press's answer — see `@click_reached_body`.
    return false unless @click_reached_body
    layout.body.contains?(mx, my) && (@tabs[@active_tab]?.try(&.supports_drag?) || false)
  end

  private def dispatch_drag(layout : Layout, mx : Int32, my : Int32) : Nil
    if bars = @scrollbars
      bars.cancel unless @scroll_layer == scroll_layer
      return if bars.drag(my)
    end
    return unless @dragging
    if pointer_capture_elsewhere? || @overlay.palette?
      @dragging = false
      return
    end
    # Re-resolved per motion rather than captured at the press: a modal that opened mid-drag
    # must take the motion from the tab underneath it, not let the tab keep extending a
    # selection the operator can no longer see.
    if ov = active_overlay
      ov.handle_drag(layout.body, mx, my)
      return
    end
    @tabs[@active_tab]?.try(&.handle_drag(layout.body, mx, my))
  end

  # Whether a double-click can reach the thing under the pointer at all: the same context
  # rejections as `drag_press_target?`, and NOT its two `supports_drag?` questions.
  #
  # Those are different questions, and gating on the drag one made a whole gesture silently
  # dead: `ColormarkerController#handle_double_click` opens the rule editor, and Colormarker
  # — a list, with no text to extend a selection over — answers `supports_drag?` false, so
  # the shell never asked. A double-click there read as two selects. The default
  # `handle_double_click` returns false and `press_left` then falls through to the ordinary
  # click, so a tab that implements nothing is unaffected by being offered the pair.
  private def double_click_target?(layout : Layout, mx : Int32, my : Int32) : Bool
    return false if pointer_capture_elsewhere?
    return true if active_overlay # hit-tests its own card; the shell owns no geometry inside
    return false if modal_overlay?
    return false unless @focus == :body
    layout.body.contains?(mx, my)
  end

  private def dispatch_double_click(layout : Layout, mx : Int32, my : Int32) : Bool
    return false unless double_click_target?(layout, mx, my)
    # The first press of the pair already placed the caret and focused the pane, so the
    # word selection lands where the operator is looking.
    if ov = active_overlay
      # An OUTCOME, applied the way a click's is: a list card whose ↵ hands off to a form
      # answers `:cancel` here and closes into it. `:pass` = not taken → the ordinary click.
      outcome = ov.handle_double_click(layout.body, mx, my)
      return false if outcome == :pass
      apply_overlay_outcome(ov, outcome)
      return true
    end
    return false if subtab_sidebar(layout.body).try(&.rect.contains?(mx, my))
    tab_double_click(layout, mx, my)
  end

  # The active tab's half of a double-click — split out so the overlay half above can be
  # driven on its own (spec/tui/runner/mouse_spec.cr).
  private def tab_double_click(layout : Layout, mx : Int32, my : Int32) : Bool
    @tabs[@active_tab]?.try(&.handle_double_click(layout.body, mx, my)) || false
  end

  # Right-click: rename a Repeater/Fuzzer/Decoder/Miner sub-tab chip (the one context menu we have).
  # Only acts on the sub-tab strip; anywhere else is a no-op (no left-click side effects).
  private def handle_right_click(layout : Layout, mx : Int32, my : Int32) : Nil
    return if modal_overlay?
    if @goto_open || @search_open || @rename_open || @tag_edit_open
      # A right-click dismisses an open bottom prompt (like left-click/esc), so it can't
      # stack a second orthogonal prompt on top of the first.
      close_goto if @goto_open
      close_search if @search_open
      close_rename if @rename_open
      close_tag_edit if @tag_edit_open
      return
    end
    return unless renameable_subtabs? && @overlay.none? && !@space_menu_open && !copy_as_shown? && !send_to_shown? && !@rename_open && !@tag_edit_open && subtabs_shown?
    if sidebar = subtab_sidebar(layout.body)
      sidebar_index_at(sidebar, mx, my).try { |idx| open_rename(idx) }
      return
    end
    sub_rect = BodyChrome.strip_rect(layout.body, strip: true, strip_divider: subtab_strip_divider?, shell: body_shell?)
    return unless sub_rect && sub_rect.contains?(mx, my)
    icon, chips = subtab_strip_split(sub_rect)
    # A right-click on the ⌕ pill renames nothing. Stated rather than left to fall out of
    # the narrowed rect: without the narrowing the pill's columns sit inside chip 1, and the
    # gesture would silently open the WRONG session's rename prompt.
    return if icon.try(&.contains?(mx, my))
    if seg = Chrome.strip_segments(chips, subtab_labels, current_subtab_index, current_subtab_start, current_subtab_hidden).find { |(_, r)| r.contains?(mx, my) }
      open_rename(seg[0])
    end
  end

  # Route a click in tier order. :detail is NOT a capturing modal — it's a History
  # body drill-in, so it falls through to the tab bar + body (the bar stays live,
  # like the keyboard). Centered modals capture every click (outside → dismiss).
  private def dispatch_click(layout : Layout, mx : Int32, my : Int32) : Nil
    @click_reached_body = false
    unless @overlay.confirm?
      return if @space_menu_open && click_space_menu(layout, mx, my)
      return if copy_as_shown? && click_copy_as(layout.body, mx, my) # modal while up — floats over @overlay
      return if send_to_shown? && click_send_to(layout.body, mx, my) # ditto
    end
    # A confirm card over a prompt takes the click (its buttons, or click-away to cancel),
    # the same precedence the key path gives it; the prompt is still there afterwards.
    if (@goto_open || @search_open || @rename_open || @tag_edit_open) && !@overlay.confirm?
      return click_search_prompt(layout.status, mx, my) if @search_open
      close_goto if @goto_open
      close_rename if @rename_open
      close_tag_edit if @tag_edit_open
      return
    end
    # The ⌕ pill is inert while the picker it opened is up. Without this it is click-AWAY
    # like any other cell outside the card, so the second press of a double-click on the
    # pill dismisses what the first press opened — the gesture reads as "the button does
    # nothing". Sits above the modal tier because that tier is what would cancel.
    return if active_overlay && subtab_find_pill_hit?(layout.body, mx, my)
    if modal_overlay?
      handle_overlay_click(layout, mx, my)
      return
    end
    return if click_top_bar(layout.topbar, mx, my)
    return click_menu(layout.menu, mx, my) if layout.menu.contains?(mx, my)
    return if subtabs_shown? && !subtab_strip_self_drawn? && click_subtab_strip(layout.body, mx, my)
    return if click_companion(layout, mx, my)
    return unless layout.body.contains?(mx, my)
    @click_reached_body = true
    click_body(layout.body, mx, my)
  end

  # Miss Ring is a click target in both placements. She is the notification ring's FACE —
  # the bubble she speaks is the newest note, and reacting to notes is most of what she
  # does — so pressing her opens the ring, exactly as the top bar's unread chip does. It is
  # the affordance the feature was missing: everything she reports had to be chased through
  # a chord the reader had to already know.
  #
  # ABOVE the body tier because she PAINTS above it: render_companion runs after
  # render_body, so without this a press on her sprite reached whatever list row she is
  # standing on — a click that visibly lands on a mascot and selects a flow behind her.
  #
  # Both branches ask the DRAWING code where she is (Companion.hit_rect off the same
  # Companion.place the render uses; Chrome.status_bar_chip_at off the same chip run
  # render_status lays out), so the target cannot drift from the pixels.
  private def click_companion(layout : Layout, mx : Int32, my : Int32) : Bool
    return false unless Settings.companion?
    return false unless frame = @companion.frame # not drawn yet, or dropped while disabled
    if @companion.in_bar?
      return false unless companion_in_bar_shown? # yielded to the row, and hidden as `body` would be
      return false unless Chrome.status_bar_chip_at(layout.status, mx, my, focus: focus_label,
                            hints: status_hints,
                            activity: activity_chip, resource: @resource.label,
                            time: clock_label, companion: frame, live: ws_live_chip?) == :companion
    else
      # The same gate render_companion uses: under an overlay or a body editor she is not
      # drawn, and a hit rect over a widget the operator can see would be a trap.
      return false unless companion_visible?
      # Frame in hand, because .draw paints her bubble as well as her sprite and the bubble
      # is the half with the text on it.
      return false unless Companion.hit?(layout.body, frame, mx, my)
    end
    open_notifications # opens the ring, so `press_left` swallows the double-click's other half
    true
  end

  # The overlays that fully capture input (a centered card); Detail and None do not.
  # Migrated modals are absent: they answer through `active_overlay` instead (Overlay seam),
  # so a migration DELETES its member here. One member per line on purpose — this is the
  # input-capture gate every migration batch edits, and five parallel batches deleting from
  # a single packed line would conflict on every merge.
  MODAL_OVERLAYS = {
    OverlayKind::Palette,
  }

  private def modal_overlay? : Bool
    return true if active_overlay # migrated modals capture input via the Overlay seam
    MODAL_OVERLAYS.includes?(@overlay)
  end

  # Click the top tab bar: switch to the clicked tab and land focus on the bar
  # (TABS level) — clicking a tab selects the tab, it does not drill into the body.
  private def click_menu(rect : Rect, mx : Int32, my : Int32) : Nil
    tabs, _, slots = effective_bar
    # ONE geometry for the whole row: the pill and the segments come from the same pass the
    # render used, so a click can never land on a tab the bar drew somewhere else.
    geo = Chrome.menu_geometry(rect, @active_tab, tabs: tabs,
      intercept_count: @session.interceptor.pending_count,
      numbered: Settings.tab_numbers?, slots: slots)
    # The `0:Tabs` pill opens the Go-to picker — the same card the `0` key and the bar's own
    # far-right stop open.
    if (mb = geo.more) && mb.contains?(mx, my)
      focus_pane(:menu) # land on the bar (clears any stale overlay / saves edits)
      open_tab_goto
      return
    end
    seg = geo.segments.find { |(_, r)| r.contains?(mx, my) }
    if seg
      seg[0] == @active_tab ? focus_pane(:menu) : focus_tab(seg[0], focus: :menu)
    else
      focus_pane(:menu) # empty menu area: land on the tab bar like the keyboard (clears a stale overlay, saves repeater edits)
    end
  end

  # A deliberate rail click or drag selects a row just like a chip click.
  private def seek_subtab(index : Int32, top : Int32) : Nil
    return unless @overlay.none? && !pointer_capture_elsewhere?
    return unless ctl = @tabs[@active_tab]?
    return if ctl.subtab_filter_editing? || ctl.subtab_hidden.try(&.includes?(index))
    jump_subtab(index)
    return unless current_subtab_index == index
    # Use the thumb's viewport even if the selected row was already visible.
    ctl.subtab_start = top
    focus_pane(:subtabs)
  end

  # Click and rename resolve the same filtered row at the current scroll offset.
  private def sidebar_index_at(sidebar : SubtabSidebar, mx : Int32, my : Int32) : Int32?
    sidebar.index_at(mx, my, subtab_labels.size, current_subtab_index, current_subtab_start, current_subtab_hidden)
  end

  private def click_subtab_strip(body : Rect, mx : Int32, my : Int32) : Bool
    if sidebar = subtab_sidebar(body)
      return false unless sidebar.rect.contains?(mx, my)
      if sidebar.header.contains?(mx, my) && @tabs[@active_tab]?.try(&.subtab_find_shown?)
        open_subtab_find_from_click
      elsif idx = sidebar_index_at(sidebar, mx, my)
        jump_subtab(idx)
        focus_pane(:subtabs)
      end
      return true
    end
    sub_rect = BodyChrome.strip_rect(body, strip: subtabs_shown?, strip_divider: subtab_strip_divider?, shell: body_shell?)
    return false unless sub_rect && sub_rect.contains?(mx, my)
    # The strip owns its CHIP row; the hairline under it is the body's top boundary, and
    # `BodyChrome.tab_row`'s own comment already says hit-tests ignore the divider. Swallowing
    # that row (this method consumes anything inside sub_rect) made every control a tab draws
    # there dead — a drill-in's `‹` back button rides exactly that hairline whenever no list
    # rail is up, so on Probe it silently worked or did not depending on how many findings
    # the filter left.
    return false unless my == BodyChrome.tab_row(sub_rect).y
    icon, chips = subtab_strip_split(sub_rect)
    if icon.try(&.contains?(mx, my))
      open_subtab_find_from_click
      return true
    end
    if seg = Chrome.strip_segments(chips, subtab_labels, current_subtab_index, current_subtab_start, current_subtab_hidden).find { |(_, r)| r.contains?(mx, my) }
      jump_subtab(seg[0])
      focus_pane(:subtabs)
    end
    true # consume any click on the strip row, even between chips
  end

  # Clicking the ⌕ pill opens the picker, like the tab bar's `0:Tabs` stop opens the
  # hidden-tabs menu. ORDER IS LOAD-BEARING: focus_pane clears @overlay, so opening first
  # would have the focus hop close the picker it just opened.
  private def open_subtab_find_from_click : Nil
    focus_pane(:subtabs)
    subtab_search_open
  end

  # Whether (mx, my) is on the ⌕ pill of the active tab's strip. Only asked while a modal
  # is up (see dispatch_click); the ordinary path reaches the same rect through
  # `click_subtab_strip`, which owns the strip row outright.
  private def subtab_find_pill_hit?(body : Rect, mx : Int32, my : Int32) : Bool
    return false unless subtabs_shown? && !subtab_strip_self_drawn?
    if sidebar = subtab_sidebar(body)
      return sidebar.header.contains?(mx, my) && (@tabs[@active_tab]?.try(&.subtab_find_shown?) || false)
    end
    sub_rect = BodyChrome.strip_rect(body, strip: true, strip_divider: subtab_strip_divider?, shell: body_shell?)
    return false unless sub_rect
    subtab_strip_split(sub_rect)[0].try(&.contains?(mx, my)) || false
  end

  # {⌕ pill, chips} for a carved strip — the one place the shell splits that row, so a
  # click can only ever land on what render drew there. Render reads the same
  # `BodyChrome.find_icon_split`; passing a bare `tab_row` to `Chrome.strip_segments` is
  # what would put chip 1 under the pill's columns.
  private def subtab_strip_split(sub_rect : Rect) : {Rect?, Rect}
    BodyChrome.find_icon_split(BodyChrome.tab_row(sub_rect), subtab_labels,
      current_subtab_hidden, show: @tabs[@active_tab]?.try(&.subtab_find_shown?) || false)
  end

  # Labels for the active tab's sub-tab strip — built identically to render_body.
  private def subtab_labels : Array(String)
    @tabs[@active_tab]?.try(&.subtab_labels) || [] of String
  end

  private def current_subtab_index : Int32
    @tabs[@active_tab]?.try(&.subtab_index) || 0
  end

  private def current_subtab_start : Int32
    @tabs[@active_tab]?.try(&.subtab_start) || 0
  end

  # Absolute chip indices hidden by the active tab's sub-tab filter (Repeater only);
  # nil = show all. Threaded into every strip_segments/render call so click hit-tests
  # skip filtered chips exactly like rendering does.
  private def current_subtab_hidden : Set(Int32)?
    @tabs[@active_tab]?.try(&.subtab_hidden)
  end

  # Per-tab body click. Every tab has a controller; the fallback just takes focus
  # defensively if somehow none is registered for the active tab.
  private def click_body(body : Rect, mx : Int32, my : Int32) : Nil
    if c = @tabs[@active_tab]? # controller owns its body clicks
      c.handle_click(body, mx, my)
      return
    end
    @focus = :body # defensive: no controller for the active tab — just take focus
  end

  # Sitemap: a click selects the row; a click on the ▾/▸ marker toggles it
  # (expand/collapse is single-click, per the locked model).

  # (click_project moved to ProjectController#handle_click)

  # The space menu floats over everything: a click on an entry runs it, a click
  # OUTSIDE the card dismisses it, and a click inside that isn't an entry (a group
  # header, a column-break filler, the gap between columns, the border) is inert —
  # matching every other centered modal. That last case matters now the card is
  # centered and multi-column: it carries real header rows the operator can plausibly
  # click, and dismissing on those would throw away the menu mid-decision.
  # Always consumes the click (returns true).
  private def click_space_menu(layout : Layout, mx : Int32, my : Int32) : Bool
    if idx = @space_menu.row_at(layout.body, mx, my)
      @space_menu.set_selected(idx)
      # Armed by hand: a sticky family's card closes and reopens, and a family row descends
      # within the same open menu, so `modal_layer` reads the same before and after — yet the
      # paired press would land on a different row (or run the same toggle twice).
      @modal_pressed = true
      activate_space_entry(@space_menu.selected_entry)
    elsif !@space_menu.box(layout.body).contains?(mx, my)
      close_space_menu
    end
    true
  end

  # Centered modal overlays: fan out by kind. Each dismisses on a click outside its
  # box (or on the [x]); list overlays run/select on a row click.
  private def handle_overlay_click(layout : Layout, mx : Int32, my : Int32) : Nil
    area = layout.body
    if ov = active_overlay # migrated modals hit-test + dismiss themselves
      dispatch_overlay_click(ov, area, mx, my)
      return
    end
    case @overlay
    when .palette? then click_palette(area, mx, my)
    end
  end

  # Click a top-bar chip: the notification badge (`notify:N`, left of scope) opens
  # the center; the scope chip (`scope:on(N)` / `scope:off`) flips the lens — the same
  # action as the global `s` chord; the probe chip opens the SET PROBE MODE picker
  # (the `m` chord inside the Probe tab); `bypass:N` opens the TLS-passthrough list; the
  # listen chip toggles capture; `session:NAME` opens the session-slot picker; the far-right
  # `⌘`/`⚙` glyphs open the command palette
  # (Ctrl/Cmd-P) / the Preferences modal (Ctrl+,). Returns true when consumed.
  #
  # One `top_bar_chip_at` pass resolves the tag from the SAME tagged source render
  # uses (so a click can't drift), replacing the four full chip-list rebuilds this
  # used to do — one per candidate tag.
  private def click_top_bar(rect : Rect, mx : Int32, my : Int32) : Bool
    tag = Chrome.top_bar_chip_at(rect, mx, my, scope: scope_label, probe: probe_label,
      rules: rules_label, intercept: intercept_label, sandbox: sandbox_label,
      listen: listen_chip_label,
      unread: @notifications.unread, capturing: @session.capture_endpoint.listening,
      write_failures: @session.store.write_failures, bypass: Settings.passthrough_count,
      listeners: listener_chip_count, listener_errors: @session.listener_errors.size,
      authorize: authorize_chip_label, dom: dom_chip_label, session: session_slot_chip,
      agents: agent_chip, asks: answerable_questions.size, project: @session.project.name)
    return false unless tag
    run_top_bar_chip(tag)
    true
  end

  # What a top-bar chip does when pressed, by its tag — split from the hit test above so each
  # stays one decision.
  private def run_top_bar_chip(tag : Symbol) : Nil
    case tag
    when :notify    then open_notifications
    when :scope     then scope_toggle_lens
    when :probe     then probe_set_mode
    when :bypass    then open_passthrough
    when :listeners then open_listeners
    when :session   then open_session_slots
    when :agents    then open_agents
    when :ask       then answer_agent_question
    when :listen    then toggle_capture
    when :palette   then open_palette
    when :settings  then open_preferences
    else                 focus_tab(tag) # `:dom`, the one chip named for the tab it opens
    end
  end

  private def click_palette(area : Rect, mx : Int32, my : Int32) : Nil
    box = @palette.overlay_box(area)
    return close_overlay if box.empty? || dismiss_zone?(box, mx, my)
    return unless idx = @palette.row_at(box, mx, my)
    @palette.set_selected(idx)
    if verb = @palette.selected_verb
      run_palette_verb(verb)
    end
  end

  # True when a click should dismiss a modal: anywhere outside its box (click-away
  # is the universal close affordance — every modal also still closes on esc).
  private def dismiss_zone?(box : Rect, mx : Int32, my : Int32) : Bool
    !box.contains?(mx, my)
  end

  # Apply the persisted Mouse setting to the live terminal (both calls are
  # idempotent — they guard on the current state), so toggling Mouse off in
  # settings restores native text selection without a restart.
  private def reconcile_mouse : Nil
    if Settings.mouse
      @term.enable_mouse
      MouseDrag.enable # motion reports (drag-to-select) — see MouseDrag; ordered AFTER 1000
    else
      MouseDrag.disable # cleared FIRST, so no motion report outlives the tracking mode
      @term.disable_mouse
    end
  end

  # --- scroll wheel --------------------------------------------------------
  # ±3 per notch. Lists move the SELECTION (selection-follow, matches the keyboard);
  # free-scroll panes (History detail, Repeater response) scroll independently.
  private def handle_wheel(layout : Layout, mx : Int32, my : Int32, dir : Int32) : Nil
    step = dir * 3
    if @space_menu_open
      @space_menu.move(step) unless @space_menu.box(layout.body).empty?
      return
    end
    picker = prompt_picker
    return wheel_overlay(step, layout.body, picker) if picker || modal_overlay?
    return unless layout.body.contains?(mx, my)
    if (sidebar = subtab_sidebar(layout.body)) && sidebar.rect.contains?(mx, my)
      # A wheel event never transfers focus. Only an already focused list
      # may switch documents, and a bottom prompt still owns its target.
      return unless @focus == :subtabs
      return if pointer_capture_elsewhere? || @tabs[@active_tab]?.try(&.subtab_filter_editing?)
      move_subtab(dir)
      return
    end
    # Pass the pointer + body rect so a multi-pane tab (Project) scrolls the pane
    # under the cursor; single-target tabs ignore the coords (base delegates to handle_wheel).
    @tabs[@active_tab]?.try(&.handle_wheel_at(step, mx, my, layout.body))
  end

  # Use live geometry so a wheel event after a resize can't move an unseen selection.
  private def wheel_overlay(step : Int32, area : Rect, picker : Overlay?) : Nil
    if ov = picker || active_overlay
      ov.handle_wheel(step) if ov.overlay_box(area).try { |box| !box.empty? }
      return
    end
    @palette.move(step) if @overlay.palette? && !@palette.overlay_box(area).empty?
  end
end
