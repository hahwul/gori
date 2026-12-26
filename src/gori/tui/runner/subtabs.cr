# The sub-tab strip: entry gate, key handling, and the new/close/commit/move verbs —
# reopens Gori::Tui::Runner (see tui/runner.cr for the event loop, Host facade, overlays,
# and rendering). Each controller decides its own `subtab_strip_shown?` threshold; the
# shell only routes.
class Gori::Tui::Runner < Gori::Verb::ExecContext
  # Check again at activation because the last match can disappear while
  # a menu is open, for example after another window renames a note.
  private def no_matching_subtabs? : Bool
    @tabs[@active_tab]?.try(&.subtab_no_match?) || false
  end

  # Empty results own input until cleared. Even when a peer removes the last
  # match while focus is inside an editor, no key should reach that hidden tab.
  private def handle_strip_filter_key(ev : Termisu::Event::Key) : Bool
    return false unless @overlay.none? && (ctl = @tabs[@active_tab]?)
    if ctl.subtab_filter_editing?
      # Enter can re-anchor the selection directly in the controller.
      @subtab_find_focus = false
      ctl.handle_subtab_filter_key(ev)
      return true
    end
    return false unless ctl.subtab_no_match?
    if ev.key.escape?
      ctl.clear_subtab_filter
    elsif ev.char == '/' && !ev.ctrl? && !ev.alt?
      ctl.start_subtab_filter
    end
    true
  end

  # A navigable sub-tab strip is showing — gates entry into :subtabs (and the strip
  # click/rename paths). Each controller decides its own threshold (Repeater/Fuzzer/
  # Notes/Decoder ≥1 so a single session is still labelled + space-menu reachable).
  private def subtabs_shown? : Bool
    @tabs[@active_tab]?.try(&.subtab_strip_shown?) || false
  end

  # Project draws its own strip and handles its chip clicks in the controller.
  private def subtab_strip_self_drawn? : Bool
    @tabs[@active_tab]?.try(&.subtab_strip_self_drawn?) || false
  end

  # Whether the strip carve includes its hairline (must match framed_body). Repeater
  # returns false so clicks on the filter/divider rows fall through to the body.
  private def subtab_strip_divider? : Bool
    (t = @tabs[@active_tab]?) ? t.subtab_strip_divider? : true
  end

  # Whether the active tab draws the outer body frame (`TabController#body_shell?`): the strip
  # sits one cell further out when it does not.
  private def body_shell? : Bool
    (t = @tabs[@active_tab]?) ? t.body_shell? : true
  end

  private def subtab_sidebar(body : Rect) : SubtabSidebar?
    return unless Settings.subtab_sidebars.includes?(@active_tab.to_s) && subtabs_shown?
    inner = BodyChrome.frame_inner(body, shell: !subtab_strip_self_drawn? && body_shell?)
    SubtabSidebar.layout(@active_tab, inner)
  end

  private def sidebar_shown? : Bool
    return false unless Settings.subtab_sidebars.includes?(@active_tab.to_s)
    w, h = @backend.size
    !subtab_sidebar(Layout.compute(w, h, statusline_active?).body).nil?
  end

  # Rotate the four unmodified directions only while the list has focus.
  # Modified letters belong to the keymap (notably Ctrl/Alt+H/J/K/L).
  def self.subtab_motion(ev : Termisu::Event::Key, sidebar : Bool) : Symbol?
    return if ev.ctrl? || ev.alt? || ev.shift?
    key = ev.key
    case
    when key.left?, key.lower_h?  then sidebar ? :menu : :previous_or_find
    when key.right?, key.lower_l? then sidebar ? :body : :next
    when key.down?, key.lower_j?  then sidebar ? :next : :body
    when key.up?, key.lower_k?    then sidebar ? :previous : :menu
    end
  end

  # The focusable sub-tab strip for Repeater/Fuzzer/Notes/Decoder (@focus == :subtabs). Mirrors the
  # tab bar's idiom one level down: ←/→ switch sub-tabs, ↓/↵/Tab enter the editor,
  # ↑/esc pop to the tab bar. ^1-9 jumps and stays on the strip; ^N/^W create/close.
  # `t`/`⇧T` mark chips and `^W` then closes every marked one — see the multi-select block
  # at the foot of this file.
  #
  # One stop left of the first chip is the ⌕ affordance, where ↵ opens the sub-tab picker.
  # Its arm sits BELOW the chords and above the arrows on purpose: everything above it still
  # acts on the ACTIVE chip — which is unchanged, and still legible in the receded gold — so
  # the affordance is a stop on the strip rather than a mode with a keymap of its own.
  # Splitting the two would cost more than the small oddity of `^W` closing the active
  # session from there.
  #
  # `f` opens that same picker from ANY chip. Walking `←` to the affordance is a fine gesture
  # from chip 1 and a poor one from chip 15 — which is the strip the picker exists for — and
  # on a terminal too narrow to draw the pill it was not a gesture at all.
  private def handle_subtabs_key(ev : Termisu::Event::Key) : Nil
    key = ev.key
    c = ev.char || key.to_char
    case
    when ev.ctrl? && key.lower_n?
      subtab_new # creates + drops to :body
    when ev.ctrl? && key.lower_w?
      subtab_close # each controller re-resolves focus inside its own close (see resolve_subtab_focus)
    when ev.ctrl? && key.lower_p?
      subtab_commit
      open_palette
    when ev.ctrl? && c && '1' <= c <= '9'
      jump_subtab(c.to_i - 1) # switch + stay on the strip
    when rename_chord?(ev)
      open_rename(current_subtab_index) # rename the active sub-tab (Repeater/Fuzzer/Decoder/Miner)
    when @active_tab == :repeater && ev.ctrl? && key.lower_r?
      repeater_controller.repeater_send # send from the strip too — not just :body focus
    when mark_all_chord?(ev)
      subtab_mark_all # ⇧T — every chip the `/` filter leaves on screen
    when mark_chord?(ev)
      toggle_subtab_mark # `t` — mark this chip and step right, so `t t t` marks a run
    when !ev.ctrl? && !ev.alt? && c == '/' && @tabs[@active_tab]?.try(&.subtab_filter_shown?)
      subtab_filter_open
    when find_subtab_chord?(ev)
      subtab_search_open # `f` — the ⌕ picker, reachable from any chip (see the note above)
    when find_affordance_key?(ev) && subtab_find_focused?
      handle_find_affordance_key(key)
    when motion = Runner.subtab_motion(ev, sidebar_shown?)
      case motion
      when :previous_or_find then step_left_or_find
      when :previous         then move_subtab(-1)
      when :next             then move_subtab(1)
      when :body             then focus_pane(:body)
      when :menu             then focus_pane(:menu)
      end
    when key.enter?, key.tab?
      focus_pane(:body) # drop into the editor
    when key.escape? && subtab_marked_count > 0
      # esc unwinds one layer at a time, the way it does over History's and the Sitemap's
      # marks: drop the selection first, leave the strip only on the second press. `↑`/`k`
      # (←/h in a sidebar) go straight to the tab bar with marks intact.
      subtab_mark_clear
    when key.escape?
      focus_pane(:menu) # pop to the tab bar
    when key.space?
      open_space_menu # the active tab's command menu, reachable from the strip
    else
      # Strip-local keys stay claimed; only an actual Global chord may pass through.
      fuzzer_strip_hint(ev) unless dispatch_global_chord(ev)
    end
  end

  # A Fuzzer chord pressed on its strip (^R run, ^A mark, ^O sets — what the empty RESULTS card
  # advertises) acts on the session, and the strip returns before the keymap, so it did nothing
  # and said nothing. Said, not rerouted.
  private def fuzzer_strip_hint(ev : Termisu::Event::Key) : Nil
    return unless @active_tab == :fuzzer && ev.ctrl? && !ev.alt?
    chord = Keybind.from_event(ev)
    return unless ev.key.lower_o? || (chord && resolve_verb_id(chord, Verb::Scope::Fuzzer))
    status(sidebar_shown? ? "that key works inside the session — → enters it" : "that key works inside the session — ↓ enters it")
  end

  # Sub-tab new/close/commit dispatched across the multi-session tabs. The active
  # tab is matched explicitly (NOT an `else → notes`): tabs with a FIXED strip
  # (Help) also expose subtab_labels, so a stray ^N/^W/^P-commit from their strip
  # must no-op here, never leak into Notes. :miner is intentionally absent — mining
  # sessions are seeded by a background job (History/Repeater → "Mine parameters"),
  # not created in-place, so ^N is a deliberate no-op on the Miner strip (its
  # body_hint never advertises it). Rename/close still work.
  private def subtab_new : Nil
    case @active_tab
    when :repeater then repeater_controller.repeater_new
    when :fuzzer   then fuzzer_controller.fuzz_new
    when :steps    then steps_controller.steps_new
    when :decoder  then decoder_controller.decoder_new
    when :jwt      then jwt_controller.new_session
    when :cookie   then cookie_controller.new_session
    when :notes    then notes_controller.notes_new
    when :comparer then comparer_controller.comparer_new
    end
  end

  # The strips where ^N creates a sub-tab (mirrors subtab_new's cases). Miner is excluded
  # — its sessions are seeded by a background job, not ^N — so the strip hint omits ^N new.
  private def subtab_new_supported? : Bool
    case @active_tab
    when :repeater, :fuzzer, :steps, :decoder, :jwt, :cookie, :notes, :comparer then true
    else                                                                             false
    end
  end

  # The strips where ^W closes a sub-tab (mirrors subtab_close's cases) — all nine, which is
  # why this is spelled as the complement of "has no strip" rather than a second list to keep
  # in step with the one below.
  private def subtab_close_supported? : Bool
    case @active_tab
    when :repeater, :fuzzer, :steps, :miner, :sequencer, :decoder, :jwt, :cookie, :notes, :comparer then true
    else                                                                                                 false
    end
  end

  private def subtab_close : Nil
    case @active_tab
    when :repeater  then repeater_controller.request_close
    when :fuzzer    then fuzzer_controller.request_close
    when :steps     then steps_controller.request_close
    when :miner     then miner_controller.request_close
    when :sequencer then sequencer_controller.request_close
    when :decoder   then decoder_controller.decoder_close
    when :jwt       then jwt_controller.close_session
    when :cookie    then cookie_controller.close_session
    when :notes     then notes_controller.notes_close
    when :comparer  then comparer_controller.comparer_close
    end
  end

  private def subtab_commit : Nil
    case @active_tab
    when :project   then project_controller.commit # description + a pending network edit
    when :repeater  then repeater_controller.save_current_repeater
    when :fuzzer    then fuzzer_controller.save_current
    when :miner     then miner_controller.save_current
    when :sequencer then sequencer_controller.save_current
    when :decoder   then decoder_controller.commit
    when :notes     then notes_controller.save_notes
    end
  end

  # Move the active sub-tab by ±1 (clamped, no wrap — matches the chips), saving
  # the outgoing tab first so a cross-session reconcile can't clobber its edits.
  private def move_subtab(dir : Int32) : Nil
    # A horizontal find stop may be hidden by a resize into sidebar mode.
    @subtab_find_focus = false
    @tabs[@active_tab]?.try(&.move_subtab(dir))
  end

  # `f` on the strip: open the ⌕ picker wherever the operator is standing. Gated on the
  # SAME predicate the pill's render and click hit-test read (`subtab_find_shown?`), so the
  # key and the glyph exist on exactly the eight strips — and NOT on `subtab_find_icon_rect`,
  # which answers "does the pill fit at this width". A narrow terminal is the one place the
  # `←` route already fails; a key that disappeared with the glyph would leave it failing.
  private def find_subtab_chord?(ev : Termisu::Event::Key) : Bool
    return false if ev.ctrl? || ev.alt?
    ev.key.lower_f? && (@tabs[@active_tab]?.try(&.subtab_find_shown?) || false)
  end

  # The three keys the ⌕ affordance takes over. Asked FIRST so `subtab_find_focused?` —
  # which recomputes the layout to answer whether the pill is on screen — runs once per
  # keypress rather than once per arm.
  private def find_affordance_key?(ev : Termisu::Event::Key) : Bool
    return false if ev.ctrl? || ev.alt?
    k = ev.key
    k.enter? || k.left? || k.right? || k.lower_h? || k.lower_l?
  end

  # What those keys do while the affordance holds the strip. `↵` is its whole job; `→`
  # steps back onto the chips; `←` is the hard stop the first chip used to be, mirroring
  # the tab bar's leftmost tab.
  private def handle_find_affordance_key(key : Termisu::Input::Key) : Nil
    if key.enter?
      # The flag deliberately SURVIVES the open. Picking a session clears it on the way to
      # the body (subtab_search_open's on_commit), while cancelling clears nothing — so esc
      # out of the picker lands back on the affordance the operator opened it from, rather
      # than dropping them onto chip 1 as if they had never pressed anything.
      subtab_search_open
    elsif key.right? || key.lower_l?
      # Only if there ARE chips: with the `/` filter hiding every one, leaving the
      # affordance would strand focus on an empty row with no way back to clear the filter.
      @subtab_find_focus = false if visible_subtab_count > 0
    end
  end

  # `←` off the FIRST visible chip steps onto the ⌕ affordance instead of stopping dead.
  #
  # "Am I on the first chip?" is answered by whether the move HAPPENED, not by comparing
  # the index to 0. Two reasons: the `/` filter can hide chip 0, so index 0 is the wrong
  # question; and `visible_indices.first` — the obvious alternative — RAISES when the
  # filter has hidden every chip. `move_subtab` is already a true no-op at either edge
  # (TabController#step_visible returns nil), including on a one-chip strip, so a lone
  # session reaches the affordance too.
  #
  # Guarded on the pill actually being drawn: on a terminal too narrow for it, `←` stays
  # the quiet no-op it is today rather than advertising a stop nobody can see.
  private def step_left_or_find : Nil
    before = current_subtab_index
    move_subtab(-1)
    return unless current_subtab_index == before
    @subtab_find_focus = true if subtab_find_icon_rect
  end

  # Chips the `/` filter currently leaves on screen (all of them when unfiltered).
  private def visible_subtab_count : Int32
    @tabs[@active_tab]?.try(&.visible_indices.size) || 0
  end

  # Jump to an absolute sub-tab index (^1-9 on the strip) and STAY on the strip.
  private def jump_subtab(idx : Int32) : Nil
    @subtab_find_focus = false # a jump always lands on a chip; ^1-9 skips focus_pane
    @tabs[@active_tab]?.try(&.jump_subtab(idx))
  end

  # `subtab.posN` (⇧1-⇧9): jump to the Nth sub-tab of the ACTIVE tab, 1-based, from wherever
  # the digit family reaches — the strip, the body, a read-only pane — not just the strip the
  # `^1-9` alias is bound to. Focus is left where it is on purpose: ⇧3 while editing session 1
  # means "show me session 3", not "and put me back on the chip row".
  #
  # ONE implementation for the seven strips, like `subtab_search_open`: the controller the
  # shell is already routing to owns `jump_subtab`, which clamps and saves the outgoing
  # session itself, so an out-of-range N is a safe no-op rather than nine guards.
  def subtab_jump(n : Int32) : Nil
    jump_subtab(n - 1)
  end

  # ===== multi-select on the strip (issue #683) ==============================
  # `t` marks, exactly as it does in History, Issues, the Intercept queue and the Sitemap —
  # mutt's tag key, and the same many-times-per-minute gesture that earns it a bare letter
  # there. The Repeater strip's `t` used to open the tag prompt; that moves to the space menu
  # (`space ▸ t`), which is where `sitemap.tag` already lives for the same reason: a letter
  # that means "mark" in four lists and "type a memo" in a fifth is the one shape
  # "Stop keys meaning different things in sibling tabs" was about.
  #
  # These live in this hand-written table rather than as verb chords because a chord could
  # not work here and WOULD work where it must not: `@focus == :subtabs` returns before the
  # keymap (runner.cr), so a `Chord.new("t")` in Scope::Repeater would never fire on the
  # strip — and would fire in the response pane, marking a sub-tab while the operator reads
  # a body. The menu entries carry no chords for the same reason.
  private def mark_chord?(ev : Termisu::Event::Key) : Bool
    return false if ev.ctrl? || ev.alt?
    ev.key.lower_t? && subtab_marks_shown?
  end

  # ⇧T. Read as its OWN key, not `shift? && lower_t?`: a terminal delivers a typed capital as
  # the character itself with no shift modifier (Keybind.from_event says so in as many words),
  # so the modifier form is dead code — and unlike a verb chord, a raw handler has no
  # `validate_chords!` to raise on a dead capital at boot. Asked before the `t` arm.
  private def mark_all_chord?(ev : Termisu::Event::Key) : Bool
    return false if ev.ctrl? || ev.alt?
    ev.key.upper_t? && subtab_marks_shown?
  end

  # Whether the ACTIVE tab's strip marks at all (fixed and self-drawn strips do not).
  private def subtab_marks_shown? : Bool
    @tabs[@active_tab]?.try(&.subtab_marks_enabled?) || false
  end

  # How many chips are marked on the active tab's strip — 0 for a strip that never marks.
  # Drives the esc ladder, the strip hint, the space menu's banner and the `Clear marks`
  # entry's availability gate.
  def subtab_marked_count : Int32
    @tabs[@active_tab]?.try(&.subtab_mark_count) || 0
  end

  # `t`: flip the active chip's mark, then step right — the horizontal form of History's
  # "mark and move to the next row", so a run of chips is marked without a hand moving.
  private def toggle_subtab_mark : Nil
    return unless t = @tabs[@active_tab]?
    t.toggle_subtab_mark(current_subtab_index)
    move_subtab(1)
  end

  # Reopen closed tab (`*.reopen`): the one tab closed in this window at once, or a pick when
  # there are more, newest first.
  def reopen_closed_subtab : Nil
    return unless tab = @tabs[@active_tab]?
    closed = tab.closed_subtabs
    entries = closed.entries
    return @toast = "no closed tab in this window" if entries.empty?
    return closed.reopen(entries.first) if entries.size == 1
    choices = entries.map_with_index do |entry, i|
      ChoicePicker::Choice.new(entry.label, nil, Theme.text, i, "  #{Fmt.ago_phrase(Time.instant - entry.at)}")
    end
    picker = ChoicePicker.new("REOPEN CLOSED TAB", choices, -1, :closed_tab)
    open_choice_picker(picker) { |p| closed.reopen(entries[p.selected_value]) }
  end

  # The menu's Mark sub-tab row (#1274): the strip's `t` on the active chip, WITHOUT the step
  # right. From the strip the step is what makes `t t t` mark a run; from a pane it would
  # switch the sub-tab you are editing out from under you.
  def subtab_mark_toggle : Nil
    return unless t = @tabs[@active_tab]?
    t.toggle_subtab_mark(current_subtab_index)
  end

  # The rest of the menu-reachable gesture: mark every chip, clear the marks.
  def subtab_mark_all : Nil
    @tabs[@active_tab]?.try(&.mark_all_subtabs)
  end

  def subtab_mark_clear : Nil
    @tabs[@active_tab]?.try(&.clear_subtab_marks)
  end

  # After a close the chip count may drop below 2 (strip gone) or to 0 (Repeater/Fuzzer) —
  # re-resolve focus so we never sit on an invisible strip.
  #
  # PUBLIC, and called from inside the close rather than beside it (Host#resolve_subtab_focus).
  # Every workbench close is confirm-gated and `Runner#confirm` defers its action to
  # `on_close`, so the old call site — right after `subtab_close` returned — ran against the
  # strip as it was BEFORE the operator confirmed, and resolved nothing. Survivable while a
  # close took one chip at a time; "close every marked" routinely empties the strip, and then
  # focus sat on a row that was no longer drawn.
  def resolve_subtab_focus : Nil
    case @active_tab
    when :repeater  then resolve_emptiable_subtab(repeater_controller.empty?)
    when :fuzzer    then resolve_emptiable_subtab(fuzzer_controller.empty?)
    when :steps     then resolve_emptiable_subtab(steps_controller.empty?)
    when :miner     then resolve_emptiable_subtab(miner_controller.empty?)
    when :sequencer then resolve_emptiable_subtab(sequencer_controller.empty?)
    else                 focus_pane(:body) unless subtabs_shown? # Notes/Decoder always keep ≥1 session
    end
  end

  private def resolve_emptiable_subtab(empty : Bool) : Nil
    if empty
      focus_pane(:menu)
    elsif !subtabs_shown?
      focus_pane(:body)
    end
  end
end
