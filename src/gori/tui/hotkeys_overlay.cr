require "./screen"
require "./shortcut"
require "./theme"
require "./frame"
require "./keybind"
require "./overlay"
require "../verb"
require "../hotkeys"
require "../settings"

module Gori::Tui
  # The Key Bindings editor (settings.hotkeys). A scrollable, scope-grouped list of
  # rebindable verbs; press a key on a row to rebind it. Edits a WORKING COPY — committed
  # on ↵, discarded on esc — like the settings:* family. Two sub-modes: :browse (navigate
  # the list) and :capture (the next key becomes the new binding). Conflict + reserved-key
  # checks block a bad capture inline. An OS default profile (auto/macOS/Linux/Windows) is
  # cycled with ←/→. Reads every effective chord through Gori::Hotkeys so the view never
  # drifts from the live keymap.
  class HotkeysOverlay < Overlay
    # A rendered line: a scope :header or a rebindable verb :binding.
    record Row, kind : Symbol, verb_id : String, scope : Verb::Scope, title : String

    # Injected at the open-site (Runner#open_settings): ^P leaves the modal stack for the
    # command palette. ↵ persists + rebuilds the live keymap via the base `on_commit`.
    property on_palette : Proc(Nil)?

    SCOPE_LABEL = {
      Verb::Scope::Global          => "GLOBAL",
      Verb::Scope::Sidebar         => "TAB BAR",
      Verb::Scope::Body            => "HISTORY",
      Verb::Scope::HistoryDetail   => "FLOW DETAIL",
      Verb::Scope::Repeater        => "REPEATER",
      Verb::Scope::Fuzzer          => "FUZZER",
      Verb::Scope::Sitemap         => "SITEMAP",
      Verb::Scope::Issues          => "ISSUES",
      Verb::Scope::IssuesDetail    => "ISSUE DETAIL",
      Verb::Scope::Intercept       => "INTERCEPT",
      Verb::Scope::Comparer        => "COMPARER",
      Verb::Scope::Diff            => "RETEST DIFF",
      Verb::Scope::Params          => "PARAMS",
      Verb::Scope::ProjectDesc     => "PROJECT DESCRIPTION",
      Verb::Scope::Project         => "PROJECT SCOPE",
      Verb::Scope::Env             => "PROJECT ENV",
      Verb::Scope::ProjectActivity => "ACTIVITY",
      Verb::Scope::PaletteOpen     => "PALETTE",
    }

    def initialize(@registry : Verb::Registry)
      @rows = [] of Row
      @overrides = {} of String => Verb::Chord?
      @profile = "auto"
      @selected = 0
      @mode = :browse
      @all_indices = [] of Int32
      @visible = @all_indices
      @search_query = ""
      @search_qcx = 0
      @search_preedit = ""
      @search_origin = 0
      @feedback = nil.as(String?)
      @feedback_kind = :hint
      reset
    end

    # Rebuild the working copy from persisted Settings (called when the overlay opens), so
    # esc-discarded edits from a prior session don't linger.
    def reset : Nil
      @rows = build_rows
      # Filtering replaces @visible, so entering or leaving search can reuse this list.
      @all_indices = Array.new(@rows.size) { |i| i }
      @overrides = load_overrides
      invalidate_preview
      @profile = Hotkeys.os_profile
      @selected = @rows.index { |r| r.kind == :binding } || 0
      @mode = :browse
      @visible = @all_indices
      @search_query = ""
      @search_qcx = 0
      @search_preedit = ""
      @search_origin = @selected
      @feedback = nil
      @feedback_kind = :hint
      @discard_armed = false
    end

    @discard_armed = false

    # Whether the working copy differs from what Settings holds, i.e. esc would lose something.
    def unsaved? : Bool
      return true if @profile != Hotkeys.os_profile
      saved = Hotkeys.rebindable_overrides(@registry)
      return true if saved.size != @overrides.size
      # An absent override and an explicit unbind (nil) are different edits.
      saved.any? { |id, chords| !@overrides.has_key?(id) || @overrides[id] != chords.first? }
    end

    private def build_rows : Array(Row)
      rows = Array(Row).new(@registry.size)
      Verb::Scope.values.each do |scope|
        first = true
        @registry.each_visible(scope) do |verb|
          next unless Hotkeys.rebindable?(verb)
          if first
            rows << Row.new(:header, "", scope, SCOPE_LABEL[scope]? || scope.to_s.upcase)
            first = false
          end
          rows << Row.new(:binding, verb.id, scope, verb.title)
        end
      end
      rows
    end

    private def load_overrides : Hash(String, Verb::Chord?)
      # rebindable_overrides (not raw chord_overrides): drop stale overrides for now-FIXED/hidden
      # verb ids that build_keymap ignores, so the editor's conflict check can't report a phantom
      # "already bound" for a chord live dispatch never actually claims.
      Hotkeys.rebindable_overrides(@registry).transform_values(&.first?)
    end

    # --- working-copy queries the Runner / render use ---
    def capturing? : Bool
      @mode == :capture
    end

    def searching? : Bool
      @mode == :search
    end

    def to_working : {Hash(String, Verb::Chord?), String}
      {@overrides, @profile}
    end

    # --- Overlay contract (see overlay.cr) ---
    def key : OverlayKind
      OverlayKind::Hotkeys
    end

    def title : String
      "KEY BINDINGS"
    end

    def shortcut_hints : HintRow
      return HintRow.discard if @discard_armed && !searching? && !capturing?
      row = HintRow.new
      if capturing?
        row.note("Press a key to bind", :essential, compact: "Press a key")
      elsif searching?
        row.note("Type to search")
        if selected_visible_binding?
          row.arrows("Select", :primary)
          row.enter("Jump", :essential)
        end
      else
        row.arrows("Select")
        row.add("/", "Search")
        row.add("e/Space", "Rebind", :primary, compact: "e")
        row.add("x/Backspace", "Unbind", :primary, compact: "x")
        row.add("r", "Reset", :secondary)
        row.add("Shift+R", "Reset all", :extra, compact: "⇧R")
        row.arrows("Profile", horizontal: true)
        row.enter("Save", :essential)
      end
      row.add("Esc", searching? ? "Clear" : "Cancel", :exit)
      row
    end

    # In :capture the shell must route EVERY key here before its own pre-filter, so a
    # chord like ^C/^D can be recorded as a binding instead of arming the global quit
    # (reserved.cr then rejects it inline with "Ctrl-C/D quits gori" while staying in
    # capture). That precedence is the whole reason capture mode needs a shell carve-out.
    def raw_key_capture? : Bool
      capturing?
    end

    # Only the search bar takes text. In browse a pasted `e` or space arms capture (the next
    # pasted key becomes the binding) and `x`/`r` unbind or reset; capture itself takes one key
    # as a chord, which a clipboard is not.
    def takes_pasted?(ev : Termisu::Event::Key) : Bool
      searching? && super
    end

    def handle_key(ev : Termisu::Event::Key) : Symbol
      return handle_capture_key(ev) if capturing?
      return handle_search_key(ev) if searching?
      handle_browse_key(ev)
    end

    # :capture — the next key IS the new binding.
    private def handle_capture_key(ev : Termisu::Event::Key) : Symbol
      if ev.key.escape?
        cancel_capture
      elsif chord = Keybind.from_event(ev)
        apply_capture(chord) # reserved/conflict → inline error, stays in capture
      end
      # an unmappable key (non-ASCII / a bare modifier) is ignored — capture stays open
      :stay
    end

    # ↵ saves; esc discards the working copy. A rebind answers "✓ bound to z", which read as
    # done, and the one key that leaves threw it away without a word (the hint that says "esc
    # cancel" is cut off under 160 columns). So esc over unsaved changes asks once, as
    # Preferences does.
    private def escape_browse(armed : Bool) : Symbol
      return :cancel if armed || !unsaved? # discard the working copy
      @discard_armed = true
      @feedback_kind = :hint
      @feedback = "not saved yet — ↵ saves · esc again discards"
      :stay
    end

    # ^P leaves the card as surely as esc does, so it asks the same question first
    # (Preferences does too); a second ^P, like a second esc, goes.
    private def palette_or_ask(armed : Bool) : Nil
      on_palette.try(&.call) if escape_browse(armed) == :cancel
    end

    # :browse — navigate/edit the list. ↵ saves+applies, esc discards the working copy.
    private def handle_browse_key(ev : Termisu::Event::Key) : Symbol
      key = ev.key
      armed = @discard_armed
      @discard_armed = false
      if ev.ctrl? && key.lower_p?
        palette_or_ask(armed)
      elsif key.escape?
        return escape_browse(armed)
      elsif key.enter?
        return :commit
      elsif key.up?
        move(-1)
      elsif key.down?
        move(1)
      elsif page_key(ev)
        # PgUp/PgDn/Home/End — the list contract, `Overlay#page_key`
      elsif key.left?
        cycle_profile(-1)
      elsif key.right?
        cycle_profile(1)
      elsif key.backspace?
        unbind_selected
      elsif c = bare_char(ev)
        handle_char(c)
      end
      :stay
    end

    # :search — live-filter the visible binding rows. Enter accepts the current match and
    # returns to the full editor at that binding; esc cancels back to the row search started
    # from. Unlike capture, this mode never asks the shell for raw chords.
    private def handle_search_key(ev : Termisu::Event::Key) : Symbol
      key = ev.key
      armed = @discard_armed
      @discard_armed = false
      if ev.ctrl? && key.lower_p?
        palette_or_ask(armed)
      elsif key.escape?
        cancel_search
      elsif key.enter?
        accept_search
      elsif key.up?
        move(-1)
      elsif key.down?
        move(1)
      elsif search_edit(ev)
      elsif key.backspace?
        search_backspace
      elsif c = LineEdit.typed_char(ev)
        search_insert(c)
      end
      :stay
    end

    # The printable char of an UNMODIFIED key — nil for a Ctrl/Alt chord. Load-bearing, not
    # defensive noise: `Event::Key#char` falls back to `key.to_char`, so the plain
    # `c = ev.char` this replaces read every Ctrl+letter as the bare letter. ^X ran
    # unbind_selected, setting the highlighted verb to an explicit unbind that ↵ then
    # persisted — and ^X is stop/hex in six scopes, pure muscle memory. Same leak on ^R
    # (reset), ^E (arm capture) and ^J/^K (move). Every sibling dispatcher already guards
    # this — Runner#handle_palette_key, #handle_space_menu_key,
    # TabController#handle_subtab_filter_key — with the inline `&& !ev.ctrl? && !ev.alt?`;
    # it is a method here only to keep the browse/search handlers under the complexity bar.
    #
    # It cannot reach CAPTURE mode, where a Ctrl chord is legitimate input being recorded:
    # handle_key forks on capturing? first, so this runs only in :browse/:search. ^P is
    # claimed by an earlier branch, and Shift is untouched, so ⇧R (reset all) still lands.
    private def bare_char(ev : Termisu::Event::Key) : Char?
      return nil if ev.ctrl? || ev.alt?
      ev.char
    end

    private def handle_char(c : Char) : Nil
      case c
      when '/'      then begin_search
      when 'e', ' ' then begin_capture
      when 'x'      then unbind_selected
      when 'r'      then reset_selected
      when 'R'      then reset_all
      when 'k'      then move(-1)
      when 'j'      then move(1)
      end
    end

    private def begin_search : Nil
      @search_origin = @selected
      @mode = :search
      @search_query = ""
      @search_qcx = 0
      @search_preedit = ""
      @visible = @all_indices
      @feedback = nil
    end

    private def cancel_search : Nil
      @selected = @search_origin
      finish_search
    end

    private def accept_search : Nil
      return unless selected_visible_binding?
      finish_search # keep @selected: it is the accepted full-list destination
    end

    private def finish_search : Nil
      @mode = :browse
      @search_query = ""
      @search_qcx = 0
      @search_preedit = ""
      @visible = @all_indices
    end

    @search_undo = LineUndo.new

    private def search_insert(ch : Char) : Nil
      @search_preedit = ""
      @search_query, @search_qcx = LineEdit.insert(ch, @search_query, @search_qcx, @search_undo)
      refilter
    end

    private def search_backspace : Nil
      return if @search_qcx == 0
      @search_preedit = ""
      @search_query, @search_qcx = LineEdit.apply(:backspace, @search_query, @search_qcx, @search_undo)
      refilter
    end

    # The caret's other moves — ⌃/⌥←→ by word, Home/End, Delete, ⌥⌫ (`LineEdit`) and the
    # bare ←/→, which the search row has no other use for (browse mode's ←/→ cycle the
    # profile, and that is a different ladder).
    private def search_edit(ev : Termisu::Event::Key) : Bool
      key = ev.key
      if act = LineEdit.action(ev)
        @search_query, @search_qcx = LineEdit.apply(act, @search_query, @search_qcx, @search_undo)
        @search_preedit = ""
        refilter if LineEdit.mutating?(act)
      elsif key.left?
        @search_qcx = LineEdit.move(@search_query, @search_qcx, -1)
      elsif key.right?
        @search_qcx = LineEdit.move(@search_query, @search_qcx, 1)
      else
        return false
      end
      true
    end

    private record SearchRow, binding : Verb::Chord?, text : String
    @search_rows : Array(SearchRow)?
    @search_key : {UInt32, String, Bool}?

    # The registry is fixed for the life of this working copy. Staged edits
    # invalidate the preview, and a profile, keyset or glyph change alters labels.
    private def search_rows : Array(SearchRow)
      key = {Settings.keymap_revision, @profile, ConsoleGlyphs.ascii?}
      if (rows = @search_rows) && @search_key == key
        return rows
      end
      @search_key = key
      scope = ""
      @search_rows = @rows.map do |row|
        if row.kind == :header
          scope = row.title
          next SearchRow.new(nil, "")
        end
        binding = effective_chord(row.verb_id)
        chord = chord_label(row.verb_id, chord: binding)
        SearchRow.new(binding, "#{scope} #{row.title} #{chord} #{binding.try(&.label)}".downcase)
      end
    end

    # Match only text the row visibly presents: its scope heading, action title and current
    # effective binding label. A surviving binding keeps its scope header, while empty scopes
    # disappear. @visible stores canonical @rows indices so every action still addresses the
    # same verb after filtering.
    private def refilter : Nil
      if @search_query.empty?
        @visible = @all_indices
        return
      end
      needle = @search_query.downcase
      wanted = Shortcut.search_chord(needle)
      index = search_rows
      out = [] of Int32
      header = nil.as(Int32?)
      @rows.each_with_index do |row, i|
        if row.kind == :header
          header = i
          next
        end
        entry = index[i]
        next unless (wanted && entry.binding == wanted) || entry.text.includes?(needle)
        if h = header
          out << h
          header = nil
        end
        out << i
      end
      @visible = out
      return if selected_visible_binding?
      @selected = out.find { |i| @rows[i].kind == :binding } || @search_origin
    end

    private def visible_position : Int32?
      return @selected if @visible[@selected]? == @selected
      @visible.index(@selected)
    end

    private def selected_visible_binding? : Bool
      !visible_position.nil? && selected_binding?
    end

    # IME composition belongs only to the explicit search input. Browse is mnemonic-driven,
    # and capture consumes committed raw chords rather than text composition.
    def set_preedit(text : String) : Nil
      @search_preedit = text if searching?
    end

    # A click outside dismisses (discards the working copy, like esc); a row click selects
    # that binding (rebind/unbind/reset stay keyboard-driven).
    def handle_click(area : Rect, mx : Int32, my : Int32) : Symbol
      box = overlay_box(area)
      armed = @discard_armed
      @discard_armed = false
      # A click outside dismisses, which discards like esc and so asks like esc.
      return escape_browse(armed) if box.nil? || !box.contains?(mx, my)
      if idx = row_at(box, mx, my)
        set_selected(idx)
      end
      :stay
    end

    # A double-click's second press must not answer the question its first press just asked:
    # the base hands a miss back as an ordinary click, and that one would discard unseen —
    # the same hole `DiscardGuard#handle_double_click` closes for the forms.
    def handle_double_click(area : Rect, mx : Int32, my : Int32) : Symbol
      box = overlay_box(area)
      return :stay if @discard_armed && (box.nil? || !box.contains?(mx, my))
      super
    end

    private def selected_id : String
      @rows[@selected]?.try(&.verb_id) || ""
    end

    # True when @selected points at a real binding row (the row-mutating verbs gate on this).
    private def selected_binding? : Bool
      (r = @rows[@selected]?) ? r.kind == :binding : false
    end

    # Resolve the staged bindings just like the running app, including
    # borrowed keys and defaults displaced by another action in this scope.
    @preview : Hash(String, Array(Verb::Chord))?

    private def invalidate_preview : Nil
      @preview = nil
      @search_rows = nil
    end

    private def effective_chord(id : String) : Verb::Chord?
      working = @preview ||= Hotkeys.as_chord_overrides(@overrides)
      Hotkeys.binding_for(@registry, id, working, @profile)
    end

    # The verb whose key `id` borrows (`Definition#chord_of`), unless the operator bound `id`
    # itself.
    private def via_of(id : String) : String?
      return nil if @overrides.has_key?(id)
      @registry[id]?.try(&.chord_of)
    end

    # Use the preview profile while editing. Persistence and legacy search
    # still use Chord#label.
    private def display_chord(chord : Verb::Chord) : String
      Shortcut.chord(chord, os: Verb::OsProfile.resolve(@profile)).full
    end

    # The chord column: `Ctrl+X (via Toggle hex edit)` for a borrowed key, `(unbound)` for none.
    private def chord_label(id : String, room : Int32 = Int32::MAX, *, chord : Verb::Chord? = effective_chord(id)) : String
      return "(unbound)" unless chord
      os = Verb::OsProfile.resolve(@profile)
      unless via = via_of(id)
        return Shortcut.fit_chord(chord, room, os) || "…"
      end
      key = Shortcut.chord(chord, os: os)
      suffix = " (via #{@registry[via]?.try(&.title) || via})"
      if label = key.fit(room - Screen.draw_width(suffix))
        return label + suffix
      end
      key.fit(room) || "…"
    end

    # A borrowed key is its owner's to move: rebinding, unbinding or resetting the borrower
    # would change nothing the operator presses (the owner's chord still reaches it), so the
    # row says where the key lives instead.
    private def refuse_borrowed? : Bool
      return false unless via = via_of(selected_id)
      @feedback_kind = :error
      @feedback = "this key follows #{@registry[via]?.try(&.title) || via}: change that row"
      true
    end

    private def overridden?(id : String) : Bool
      @overrides.has_key?(id)
    end

    # --- navigation ---
    def move(d : Int32) : Nil
      pos = visible_position
      step = d < 0 ? -1 : 1
      unless pos
        pos = d < 0 ? @visible.size : -1
        d = step
      end
      # Move by bindings, not by visual rows. Only commit a complete jump.
      until d.zero?
        pos += step
        return unless 0 <= pos < @visible.size
        d -= step if @rows[@visible[pos]].kind == :binding
      end
      @selected = @visible[pos]
      @feedback = nil
    end

    # Click target: snap to the row, or the nearest binding when a header is hit.
    def entry_count : Int32
      @visible.size
    end

    def set_selected(idx : Int32) : Nil
      idx = idx.clamp(0, {@rows.size - 1, 0}.max)
      return if @rows.empty?
      if @rows[idx].kind == :binding
        @selected = idx
        return
      end
      down = (idx...@rows.size).find { |i| @rows[i].kind == :binding }
      up = (0..idx).reverse_each.find { |i| @rows[i].kind == :binding }
      @selected = down || up || @selected
    end

    # --- capture sub-mode ---
    def begin_capture : Nil
      return unless selected_binding?
      return if refuse_borrowed?
      @mode = :capture
      @feedback_kind = :hint
      @feedback = "press a key to bind · esc cancel"
    end

    def cancel_capture : Nil
      @mode = :browse
      @feedback = nil
      @feedback_kind = :hint
    end

    # Validate + commit a captured chord; stays in capture (with an error) on a bad key.
    def apply_capture(chord : Verb::Chord) : Nil
      if reason = Hotkeys.reserved?(chord)
        @feedback_kind = :error
        @feedback = reason
        return
      end
      if msg = conflict_message(selected_id, chord)
        @feedback_kind = :error
        @feedback = msg
        return
      end
      @overrides[selected_id] = chord
      invalidate_preview
      @feedback_kind = :ok
      @feedback = "bound to #{display_chord(chord)} — ↵ saves"
      @mode = :browse
    end

    private def conflict_message(id : String, chord : Verb::Chord) : String?
      working = Hotkeys.as_chord_overrides(@overrides)
      return nil unless c = Hotkeys.conflict(@registry, id, chord, working, @profile)
      other = @registry[c.verb_id]?
      label = SCOPE_LABEL[c.scope]? || c.scope.to_s
      "#{display_chord(chord)} conflicts with #{other.try(&.title) || c.verb_id} (#{label})"
    end

    def unbind_selected : Nil
      return unless selected_binding?
      return if refuse_borrowed?
      @overrides[selected_id] = nil
      invalidate_preview
      @feedback_kind = :ok
      @feedback = "unbound"
    end

    def reset_selected : Nil
      return unless selected_binding?
      return if refuse_borrowed?
      @overrides.delete(selected_id)
      invalidate_preview
      @feedback_kind = :ok
      @feedback = "reset to default"
    end

    def reset_all : Nil
      @overrides.clear
      invalidate_preview
      @feedback_kind = :ok
      @feedback = "all bindings reset to default"
    end

    # Back to the "auto" OS profile. Deliberately NOT folded into `reset_all`, whose footer
    # promises the BINDINGS ("⇧R reset all") and has never claimed the profile pin — an
    # operator who pinned Linux on a mac did so on purpose. The Preferences modal's ^R does
    # claim it ("drop every rebinding and the OS profile pin"), so that arm calls both.
    def reset_profile : Nil
      @profile = Settings::DEFAULT_KEYMAP_OS
      @feedback_kind = :ok
      @feedback = "OS profile back to #{Hotkeys.profile_label(Settings::DEFAULT_KEYMAP_OS)}"
    end

    def cycle_profile(d : Int32) : Nil
      i = Hotkeys::PROFILES.index(@profile) || 0
      @profile = Hotkeys::PROFILES[(i + d) % Hotkeys::PROFILES.size]
      @feedback_kind = :hint
      @feedback = "profile: #{Hotkeys.profile_label(@profile)}"
    end

    # --- geometry (mirrors TabsOverlay; reserves the last interior row for the footer) ---
    def overlay_box(area : Rect) : Rect?
      area.card?(56, @rows.size + 5, 32, 7) # h: top border + search/divider + list + footer + bottom border
    end

    private def list_capacity(box : Rect) : Int32
      {box.bottom - 2 - (box.y + 3), 0}.max # list ends at box.bottom-3; footer at box.bottom-2
    end

    private def list_window(cap : Int32) : Int32
      return 0 if cap <= 0 || @visible.size <= cap
      selected = visible_position || 0
      { {selected - cap + 1, 0}.max, @visible.size - cap }.min
    end

    def render(screen : Screen, area : Rect) : Nil
      box = overlay_box(area)
      unless box
        # No card, but the overlay still owns the screen: clear the caret the pane underneath
        # drew, or it blinks on through the "larger window" message.
        screen.desired_cursor = nil
        Overlay.too_small(screen, area, "Key Bindings needs a larger window")
        return
      end
      Frame.card(screen, box, "KEY BINDINGS", border: Theme.border_focus)
      prof = "profile: #{Hotkeys.profile_label(@profile)}"
      screen.text({box.right - prof.size - 2, box.x + 12}.max, box.y, prof, Theme.muted, Theme.panel)
      render_search(screen, box)
      Frame.tee_divider(screen, box, box.y + 2)

      top = box.y + 3
      cap = list_capacity(box)
      @list_last_h = cap
      start = list_window(cap)
      if @visible.empty?
        screen.text(box.x + 3, top, "no key bindings match", Theme.muted, Theme.panel)
        render_footer(screen, box)
        return
      end
      cap.times do |row|
        vi = start + row
        break if vi >= @visible.size
        i = @visible[vi]
        r = @rows[i]
        up = row == 0 && start > 0
        down = row == cap - 1 && vi < @visible.size - 1
        if r.kind == :header
          draw_header(screen, box, r, top + row)
          # The boundary viewport row can land on a header; still show the ▲/▼ affordance
          # (it was previously swallowed whenever the top/bottom row was a header).
          draw_scroll_marker(screen, box.right - 2, top + row, Theme.panel, up: up, down: down)
        else
          draw_binding(screen, box, i, top + row, up: up, down: down)
        end
      end
      render_footer(screen, box)
    end

    private def render_search(screen : Screen, box : Rect) : Nil
      unless searching?
        screen.text(box.x + 2, box.y + 1, "/ search", Theme.muted, Theme.panel, width: {box.w - 4, 1}.max)
        screen.desired_cursor = nil # the card is browsing, even if the pane underneath edits
        return
      end
      px = screen.text(box.x + 2, box.y + 1, "search › ", Theme.accent, Theme.panel)
      screen.input_line(px, box.y + 1, @search_query, @search_qcx, @search_preedit,
        Theme.text_bright, Theme.panel, width: {box.right - 2 - px, 1}.max)
    end

    private def draw_header(screen : Screen, box : Rect, r : Row, ry : Int32) : Nil
      screen.text(box.x + 2, ry, r.title, Theme.accent, Theme.panel, attr: Attribute::Bold, width: {box.w - 4, 1}.max)
    end

    private def draw_binding(screen : Screen, box : Rect, i : Int32, ry : Int32, *, up : Bool, down : Bool) : Nil
      r = @rows[i]
      sel = i == @selected
      bg = Frame.row_band(screen, box, ry, sel, prefilled: true)
      ov = overridden?(r.verb_id)
      screen.cell(box.x + 3, ry, ov ? '●' : '·', ov ? Theme.accent : Theme.muted, bg)

      mark_x = box.right - 2
      clabel = chord_label(r.verb_id, {box.w - 17, 1}.max)
      unbound = clabel == "(unbound)"
      cx = mark_x - 1 - Screen.draw_width(clabel)
      name_w = {cx - (box.x + 5) - 1, 1}.max
      screen.text(box.x + 5, ry, r.title, sel ? Theme.text_bright : Theme.text, bg, width: name_w)
      ccol = unbound ? Theme.yellow : (ov ? Theme.accent : (sel ? Theme.text_bright : Theme.muted))
      screen.text(cx, ry, clabel, ccol, bg, Attribute::Bold) if cx > box.x + 5
      draw_scroll_marker(screen, mark_x, ry, bg, up: up, down: down)
    end

    private def draw_scroll_marker(screen : Screen, mark_x : Int32, ry : Int32, bg : Color, *, up : Bool, down : Bool) : Nil
      glyph = if up && down
                '↕'
              elsif up
                '▲'
              elsif down
                '▼'
              else
                return
              end
      screen.cell(mark_x, ry, glyph, Theme.muted, bg)
    end

    private def render_footer(screen : Screen, box : Rect) : Nil
      ry = box.bottom - 2
      if fb = @feedback
        # `✓` / `✗`, the vocabulary the notification centre already owns — and the glyph is the
        # point, not the hue. Both outcomes used to print the same `•` and differ only by
        # green-vs-yellow, which is the CLOSEST pair in several shipped palettes (GRUVBOX
        # #b8bb26/#fabd2f, DRACULA #50fa7b/#f1fa8c, MATRIX #00ff41/#eaff4d): whether a rebind
        # was accepted or rejected came down to a hue discrimination the theme may not offer.
        # `:error` was yellow here and red everywhere else for the same symbol name, too.
        mark, color = case @feedback_kind
                      when :error then {'✗', Theme.red}
                      when :ok    then {'✓', Theme.green}
                      else             {'·', Theme.muted}
                      end
        screen.text(box.x + 2, ry, "#{mark} #{fb}", color, Theme.panel, width: {box.w - 4, 1}.max)
      elsif selected_visible_binding? && (r = @rows[@selected]?) && (v = @registry[r.verb_id]?)
        # Retagged: a description may name a claimed chord (settings.editor's "opened by ^E"),
        # and this is the one surface that renders verb descriptions.
        screen.text(box.x + 2, ry, Hotkeys.retag(v.description), Theme.muted, Theme.panel, width: {box.w - 4, 1}.max)
      end
    end

    # Flat row index under (mx,my) — nil for header rows / outside the list.
    def row_at(box : Rect, mx : Int32, my : Int32) : Int32?
      return nil unless box.contains?(mx, my)
      cap = list_capacity(box)
      row = my - (box.y + 3)
      return nil if row < 0 || row >= cap
      vi = list_window(cap) + row
      return nil unless i = @visible[vi]?
      @rows[i].kind == :binding ? i : nil
    end
  end
end
