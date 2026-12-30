require "./settings_catalog"
require "./preferences_search"
require "./wallpaper_browser"
require "./settings_view"
require "./frame"
require "./chrome"
require "./overlay"
require "./viewport"
require "./note_detail_overlay"

module Gori::Tui
  # The unified Settings modal — ONE grouped settings surface reachable everywhere:
  # in-app (Ctrl+, / the ⚙ top-bar chip / the "Settings: …" palette entries) and the
  # project picker (Ctrl+,). It replaces both the small per-section overlay card and the
  # (removed) Settings tab, so there is a single settings paradigm — a modal layer — in
  # every context.
  #
  # Groups + sections come from SettingsCatalog. A :form section edits INLINE via a
  # per-section SettingsView (the shared field engine — render_fields_into / toggle_or_move
  # / insert / save), so the modal and any remaining SettingsView surface can't diverge. A
  # :opener section (theme list, tabs/hosts/env/hotkeys editors) is a single "↵ open" row
  # whose action the HOST performs — the view stays self-contained and returns an Outcome
  # the caller acts on, so the SAME view works in the Runner (opens the dedicated overlay,
  # live-applies a save) and the picker. `allowed_openers` gates which opener sections show
  # + fire: nil = all (in-app); the picker passes a small set (just :theme, which it can
  # host as a card) so tabs/hosts/env/hotkeys stay hidden there.
  class PreferencesView
    TITLE        = SettingsCatalog::TITLE.upcase
    GLOBAL_TITLE = "#{TITLE} · global"

    # What a keystroke asks the host to do. :saved / :open / :reset carry the section
    # symbol; :saved also carries the toast the host shows after its own live-apply.
    # :reset is the one the view CANNOT perform itself: an opener row has no working copy
    # here (unlike a form row, whose ^R edits one and waits for ↵), so restoring it means
    # writing to disk — which needs a confirm, and confirms belong to the host.
    record Outcome, kind : Symbol, section : Symbol? = nil, message : String? = nil, sections : Array(Symbol)? = nil
    NONE = Outcome.new(:none)

    @groups : Array({Symbol, String})
    @group_labels : Array(String)
    @sections_by_group = {} of Symbol => Array(SettingsCatalog::Section)

    @search : PreferencesSearch?
    @wallpapers : WallpaperBrowser?
    getter? browsed_wallpapers = false
    @group : Int32 = 0
    @focus : Int32 = 0                        # index into the active group's flat target list
    @scroll : Int32 = 0                       # first visible virtual row (derived — follows @focus)
    @longest_hint_rows = {} of Int32 => Int32 # card width → rows (see #longest_hint_rows)
    @on_strip : Bool = false                  # true = the group strip holds focus (←/→ switch groups)
    @strip_start : Int32 = 0
    @status : String? = nil
    # Whether @status reports a FAILURE (rejected save, blocked opener, unsaved-edit
    # warning) rather than a success. Kept as a flag rather than re-sniffing the string:
    # SettingsView can match on its own short internal status ("invalid port"), but what
    # lands here is `save`'s RETURN message ("settings: invalid bind port …"), so the
    # prefixes it looks for are not present and every failure rendered green.
    @status_warn : Bool = false
    @confirm_discard : Bool = false # an esc landed on unsaved edits; the next one discards

    def initialize(@allowed_openers : Set(Symbol)? = nil)
      # The project picker only allows some editors. Drop empty groups there,
      # keeping clicks, keyboard navigation and section jumps on the same strip.
      @groups = SettingsCatalog::GROUPS.select { |(sym, _)| !sections_of(sym).empty? }
      @group_labels = @groups.map(&.last)

      # One SettingsView per form section, reloaded from live Settings.
      @forms = {} of Symbol => SettingsView
      SettingsCatalog::SECTIONS.each do |s|
        next unless s.kind == :form
        @forms[s.sym] = SettingsView.new(s.sym)
      end
    end

    # The live listener for Network's Bind rows (see SettingsView#live_bind). In-app only:
    # the picker has no proxy.
    def live_bind=(fn : Proc({String, Int32}?)) : Nil
      @forms[:network]?.try(&.live_bind=(fn))
    end

    # Reopen at the default entry (Ctrl+, / ⚙): refresh from disk, land on the group strip
    # so the user picks a group first (then ↓ into fields).
    def open_default : Nil
      reload_all
      @group = 0
      @on_strip = true
      @focus = 0
      @scroll = 0
      sync_focus
    end

    # Reopen positioned at a specific section (the "Settings: Network" palette entries):
    # jump to its group and land on its first field. Falls back to the default.
    def open(section : Symbol) : Nil
      reload_all
      @groups.each_with_index do |g, gi|
        secs = sections_of(g[0])
        next unless secs.any?(&.sym.==(section))
        @group = gi
        @on_strip = false
        @scroll = 0
        @focus = target_index_of(section)
        sync_focus
        return
      end
      open_default
    end

    # Re-pull EVERY section from Settings, unconditionally. `refresh` is the polite version
    # (it yields to unsaved edits); this is the one for after a RESET, where the working
    # copies are not "unsaved edits" worth protecting but stale values that would be written
    # straight back over the defaults the operator just asked for.
    def reload_from_settings : Nil
      reload_all
      sync_focus
    end

    private def reload_all : Nil
      @search = nil
      @wallpapers = nil
      @browsed_wallpapers = false
      @forms.each { |sym, v| v.reload(sym) }
      @status = nil
      @confirm_discard = false
    end

    # Re-pull ONE section from Settings, leaving every other section's working copy alone.
    # Used when a dedicated editor changed something a form row summarizes (the Hostnames
    # editor and Network's "N entries" row), so returning to the modal doesn't show a lie.
    def refresh(section : Symbol) : Nil
      return unless v = @forms[section]?
      return if v.dirty? # never clobber unsaved edits — a stale summary beats losing typed input
      v.reload(section)
      sync_focus
    end

    # The titles of sections edited but not yet saved (↵ saves the focused section only).
    private def dirty_titles : Array(String)
      SettingsCatalog::SECTIONS.compact_map do |s|
        f = @forms[s.sym]?
        s.title if f && f.dirty?
      end
    end

    def dirty? : Bool
      @forms.each_value.any?(&.dirty?)
    end

    # Whether a key that arrived inside a bracketed paste may reach this card: only a printable
    # character, and only while a text field in the body has the keys. A printable key on the
    # group strip, a toggle or a choice is a command (space flips, a letter cycles), so a
    # clipboard pasted there would rewrite settings. Shared by the in-app modal
    # (`PreferencesOverlay#takes_pasted?`) and the project picker's Settings screen.
    def takes_pasted?(ev : Termisu::Event::Key) : Bool
      return false if @wallpapers
      return false if LineEdit.typed_char(ev).nil?
      if search = @search
        return !search.reviewing?
      end
      return false if @on_strip
      !!focused_form.try(&.text_field?)
    end

    # --- input: returns an Outcome the host acts on ---
    def handle_key(ev : Termisu::Event::Key) : Outcome
      key = ev.key
      @status = nil # clear stale save/reset feedback; activate_focus/reset_focused re-set it
      @status_warn = false
      # A discard warning survives exactly one keystroke: the esc that would confirm it.
      confirming, @confirm_discard = @confirm_discard, false
      # Modal-wide chords, claimed before the strip/body split so they work on both:
      # ^P jumps to the palette (as it does from every other overlay), Ctrl+, closes the
      # modal the same chord opened.
      # ^P leaves the modal just as surely as esc does — the host sets @overlay = :none —
      # so it has to pass the same unsaved-edits guard. It was the one exit that didn't,
      # and the pending edits then died silently at the next open's reload_all.
      if ev.ctrl? && key.lower_p?
        return NONE unless close_or_warn(confirming).kind == :close
        return Outcome.new(:palette)
      end
      return close_or_warn(confirming) if ev.ctrl? && key.comma?
      if browser = @wallpapers
        return handle_wallpaper_key(browser, key)
      end
      if search = @search
        return save_pending(search) if search.reviewing? && review_key?(ev)
        return handle_search(search, ev)
      end
      return open_review if review_key?(ev)
      return open_search if search_key?(ev)
      handle_form_key(ev, confirming)
    end

    private def handle_form_key(ev : Termisu::Event::Key, confirming : Bool) : Outcome
      key = ev.key
      c = ev.char || key.to_char
      return handle_strip_key(ev, confirming) if @on_strip

      case
      when key.escape?
        return close_or_warn(confirming)
      when key.up?
        if @focus <= 0
          @on_strip = true # step up to the group strip
        else
          @focus -= 1
          sync_focus
        end
      when key.down?
        if @focus < targets.size - 1
          @focus += 1
          sync_focus
        end
      when key.left?
        focused_form.try(&.toggle_or_move(-1)) # bool flip / choice cycle / caret ←
      when key.right?
        focused_form.try(&.toggle_or_move(1)) # bool flip / choice cycle / caret →
      when key.enter?
        return activate_focus
      when act = SettingsView.edit_action(ev)
        focused_form.try(&.edit(act))
      when ev.ctrl? && key.lower_r?
        return reset_focused
      when c && !c.control? && !ev.ctrl? && !ev.alt? # termisu reads Tab as '\t'
        # Printable (incl. space) → into the focused field, exactly like the overlay:
        # space toggles a bool / cycles a choice / types into text.
        if f = focused_form
          return browse_wallpapers(f) if c == ' ' && f.wallpaper_field?
          f.insert(c)
          f.set_preedit("")
        end
      else
        return NONE
      end
      NONE
    end

    private def handle_wallpaper_key(browser : WallpaperBrowser, key : Termisu::Input::Key) : Outcome
      case key
      when .escape? then @wallpapers = nil
      when .up?     then browser.move(-1)
      when .down?   then browser.move(1)
      when .enter?
        if value = browser.choice
          @forms[:display].wallpaper_value = value
          @wallpapers = nil
        end
      end
      NONE
    end

    private def browse_wallpapers(form : SettingsView) : Outcome
      @wallpapers = WallpaperBrowser.new(form.refresh_wallpapers, form.wallpaper_value)
      @browsed_wallpapers = true
      NONE
    end

    private def open_review : Outcome
      changes = pending_hits
      if changes.empty?
        @status = "No pending changes"
      else
        @search = PreferencesSearch.new(changes, reviewing: true)
      end
      NONE
    end

    private def review_key?(ev : Termisu::Event::Key) : Bool
      ev.ctrl? && !ev.alt? && !ev.shift? && ev.key.lower_s?
    end

    private def pending_hits : Array(PreferencesSearch::Hit)
      hits = [] of PreferencesSearch::Hit
      @groups.each_with_index do |(group, _), gi|
        targets(group).each_with_index do |(sec, index), focus|
          next if index < 0
          next unless change = @forms[sec.sym].pending_change(index)
          label = SettingsView::SECTIONS[sec.sym][index].label
          hits << PreferencesSearch::Hit.new(gi, focus, "#{label} · #{sec.title}", sec.title, change: change)
        end
      end
      hits
    end

    private def save_pending(review : PreferencesSearch) : Outcome
      forms = @forms.values.select(&.dirty?)
      msg, rejected = SettingsView.save_all(forms)
      @search = nil
      if rejected
        # Jump directly to the invalid field, keeping every working copy.
        @groups.each_with_index do |(group, _), gi|
          next unless focus = targets(group).index { |(sec, i)| sec.sym == rejected.section && i == rejected.invalid_field }
          focus_position(gi, focus)
          break
        end
        @status = msg
        @status_warn = true
        return NONE
      end
      @status_warn = !forms.all?(&.saved?)
      @status = @status_warn ? msg : "Saved #{Gori.plural(review.matches.size, "change")}"
      Outcome.new(:saved, message: msg, sections: forms.map(&.section))
    end

    private def search_key?(ev : Termisu::Event::Key) : Bool
      return true if ev.ctrl? && ev.key.lower_f?
      !ev.ctrl? && !ev.alt? && (ev.char || ev.key.to_char) == '/' && slash_search?
    end

    private def slash_search? : Bool
      @on_strip || !focused_form.try(&.text_field?)
    end

    private def open_search(first_key : Termisu::Event::Key? = nil) : Outcome
      search = PreferencesSearch.new(search_hits)
      search.edit(first_key) if first_key
      @search = search
      NONE
    end

    private def search_hits : Array(PreferencesSearch::Hit)
      hits = [] of PreferencesSearch::Hit
      @groups.each_with_index do |(group, title), gi|
        previous = nil.as(Symbol?)
        path = ""
        targets(group).each_with_index do |(sec, index), focus|
          field = SettingsView::SECTIONS[sec.sym][index] if index >= 0
          next if (opener = field.try(&.opener)) && !opener_allowed?(opener)
          label = field.try(&.label) || sec.title
          # Targets are contiguous by section. Share the path across its fields.
          first = previous != sec.sym
          if first
            path = title == sec.title ? title : "#{title} › #{sec.title}"
            previous = sec.sym
          end
          # Alias-only matches lead to the section's first field. Choice names
          # such as vim and helix lead directly to the corresponding selector.
          aliases = first ? sec.keywords.join(' ') : ""
          choices = field.try(&.choices).try(&.join(' '))
          labels = field.try(&.choice_labels).try(&.values.join(' '))
          terms = "#{path} #{label} #{choices} #{labels}".downcase
          description = Hotkeys.retag(field.try(&.hint) || sec.desc)
          hits << PreferencesSearch::Hit.new(gi, focus, label, path, terms, aliases, description)
        end
      end
      hits
    end

    private def handle_search(search : PreferencesSearch, ev : Termisu::Event::Key) : Outcome
      case ev.key
      when .escape? then @search = nil
      when .up?     then search.move(-1)
      when .down?   then search.move(1)
      when .enter?  then search.selected.try { |hit| focus_match(hit) }
      else               search.edit(ev) unless search.reviewing?
      end
      NONE
    end

    private def focus_match(hit : PreferencesSearch::Hit) : Nil
      focus_position(hit.group, hit.focus)
    end

    private def focus_position(group : Int32, focus : Int32) : Nil
      @search = nil
      @group = group
      @focus = focus
      @on_strip = false
      @scroll = 0
      sync_focus
    end

    # ↑ off the top of the strip leaves the card like esc, but it never CONFIRMS a discard:
    # the warning says "esc again discards", and an operator pressing ↑ to climb back to the
    # strip presses it twice without reading anything. Over unsaved edits ↑ only warns.
    private def handle_strip_key(ev : Termisu::Event::Key, confirming : Bool) : Outcome
      key = ev.key
      case
      when key.escape?           then return close_or_warn(confirming)
      when key.up?               then return close_or_warn(false)
      when key.left?             then set_group(@group - 1)
      when key.right?            then set_group(@group + 1)
      when key.down?, key.enter? then @on_strip = false
      when char = LineEdit.typed_char(ev)
        return open_search(ev) unless char.whitespace?
      end
      NONE
    end

    # Closing throws away every unsaved section, and the modal stacks several of them while
    # ↵ saves only the focused one — so a first esc names what would be lost and a second
    # esc discards. Clean (or already-warned) → close straight away.
    private def close_or_warn(confirming : Bool) : Outcome
      dirty = dirty_titles
      return Outcome.new(:close) if confirming || dirty.empty?
      @search = nil
      @wallpapers = nil
      @confirm_discard = true
      @status = "unsaved: #{dirty.join(", ")} — Ctrl+S review, esc again discards"
      @status_warn = true
      NONE
    end

    def set_preedit(text : String) : Bool
      return false if @wallpapers
      if search = @search
        return false if search.reviewing?
        search.query.set_preedit(text)
        return true
      end
      return false if @on_strip
      if f = focused_form
        f.set_preedit(text)
        return true
      end
      false
    end

    def wheel(step : Int32) : Nil
      if browser = @wallpapers
        return browser.move(step)
      end
      if search = @search
        return search.move(step)
      end
      return if @on_strip
      @focus = (@focus + step).clamp(0, {targets.size - 1, 0}.max)
      sync_focus
    end

    private def click_search(search : PreferencesSearch, box : Rect, mx : Int32, my : Int32) : Outcome
      if !box.contains?(mx, my) || (!search.reviewing? && search_button(box).first.contains?(mx, my))
        @search = nil
      elsif search.reviewing? || !search.query.click_to_cursor(mx, my)
        search.at(box, mx, my).try { |hit| focus_match(hit) }
      end
      NONE
    end

    def click(area : Rect, mx : Int32, my : Int32) : Outcome
      box = overlay_box(area)
      if browser = @wallpapers
        if box.contains?(mx, my)
          browser.click(box, mx, my)
        else
          @wallpapers = nil
        end
        return NONE
      end
      if search = @search
        return click_search(search, box, mx, my)
      end
      # Click outside the card → close, through the same unsaved-edits guard as esc (a
      # stray click must not silently drop what was typed; the second click confirms).
      unless box.contains?(mx, my)
        confirming, @confirm_discard = @confirm_discard, false
        return close_or_warn(confirming)
      end
      @confirm_discard = false
      return open_search if search_button(box).first.contains?(mx, my)
      strip = Rect.new(box.x + 2, box.y + 2, box.w - 4, 1)
      if strip.contains?(mx, my)
        if seg = Chrome.strip_segments(strip, @group_labels, @group, @strip_start, nil).find { |(_, r)| r.contains?(mx, my) }
          @on_strip = true
          set_group(seg[0])
        end
        return NONE
      end
      content = content_rect(box, note_lines(box).size)
      if content.contains?(mx, my)
        if idx = target_at_row((my - content.y) + @scroll)
          @on_strip = false
          @focus = idx
          sync_focus
          if (form = focused_form) && form.wallpaper_field?
            return browse_wallpapers(form)
          end
        end
      end
      NONE
    end

    private def set_group(idx : Int32) : Nil
      idx = idx.clamp(0, @group_labels.size - 1)
      return if idx == @group
      @group = idx
      @focus = 0
      @scroll = 0
      @status = nil
      sync_focus
    end

    private def activate_focus : Outcome
      return NONE unless ft = focused_target
      sec = ft[0]
      # An :action row IS its verb — ↵ and ^R ask for the same thing.
      return reset_outcome(sec) if sec.kind == :action
      return open_or_block(sec.sym) if sec.kind == :opener
      form = @forms[sec.sym]
      if opener = form.focused_opener
        return open_or_block(opener) # e.g. Network's "Host overrides" action row
      end
      msg = form.save
      @status = msg # reflect the save in the footer (self-contained feedback for the picker)
      @status_warn = !form.saved?
      # `save` returns its error message and persists NOTHING when validation fails, so a
      # :saved outcome there would be a lie the host acts on — apply_settings_saved
      # rebinds the live proxy and re-pushes upstream/landing settings for input that was
      # just rejected. Report the failure in the footer only. A write that failed AFTER the
      # setters ran is the other case: the change is live, so the host must apply it, or the
      # proxy keeps (say) skipping upstream TLS verification the footer calls applied.
      return NONE unless form.applied?
      Outcome.new(:saved, sec.sym, msg)
    end

    # An opener is actionable only where its editor exists. Where it isn't allowed (the
    # picker has no tabs/hosts/env/hotkeys editors) it's a no-op with a hint instead.
    private def open_or_block(sym : Symbol) : Outcome
      return Outcome.new(:open, sym) if opener_allowed?(sym)
      @status = "open a project to edit this"
      @status_warn = true
      NONE
    end

    private def opener_allowed?(sym : Symbol) : Bool
      (ao = @allowed_openers).nil? || ao.includes?(sym)
    end

    private def reset_focused : Outcome
      if f = focused_form
        f.reset_to_defaults # working copy only — still needs ↵ to persist, so no confirm
        # reset_to_defaults snaps the FORM's own cursor back to field 0, but the modal
        # tracks focus in its own flat index. Without this the highlighted row and the
        # row that actually receives edits drift apart until the next ↑/↓/click.
        sync_focus
        @status = "section reset to defaults — ↵ to save"
        return NONE
      end
      # Not a form row, so there is nothing here to revert in place. The footer advertises
      # ^R on every row, and it used to fall through to silence on exactly these — the Tabs,
      # Theme and Hotkeys openers, each of which HAS a factory default, just not one this
      # view holds.
      return NONE unless ft = focused_target
      reset_outcome(ft[0])
    end

    # Hand the reset to the host, or say why there is nothing to hand over. `resettable` is
    # false for the shared prefix and openers holding operator data: "restore the default"
    # there would mean deleting what the operator typed, which is the full factory reset's
    # job to offer and to warn about — not a quiet side effect of a chord.
    private def reset_outcome(sec : SettingsCatalog::Section) : Outcome
      # Same gate as `open_or_block`, and for the same reason: a restricted host (the project
      # picker) has no shell to confirm in or live-apply into, and its outcome handler has no
      # :reset arm — so without this the picker's Theme row would answer ^R with exactly the
      # silence this whole change set exists to remove.
      unless @allowed_openers.nil?
        @status = "open a project to reset this"
        @status_warn = true
        return NONE
      end
      return Outcome.new(:reset, sec.sym) if sec.resettable
      @status = if sec.sym == :prefix
                  "No row reset for Prefix — press Enter to edit it for all projects"
                else
                  "#{sec.title} holds your own entries — nothing to restore (^R resets defaults)"
                end
      @status_warn = true
      NONE
    end

    # --- rendering ---
    def render(screen : Screen, area : Rect, *, standalone : Bool = true) : Nil
      box = overlay_box(area)
      # Too small for the grouped form. The modal still HOLDS input, so it must not render
      # nothing — that reads as a frozen app. Say why and how to get out instead.
      return render_too_small(screen, area) if box.empty?
      if browser = @wallpapers
        return browser.render(screen, box, standalone)
      end
      render_header(screen, box)
      if search = @search
        return search.render(screen, box, standalone)
      end
      strip = Rect.new(box.x + 2, box.y + 2, box.w - 4, 1)
      # `bg: Theme.panel`: the strip sits inside the card, not on the canvas — the default
      # painted each unselected group label on its own black band.
      @strip_start = Chrome.render_tab_strip(screen, strip, @group_labels, @group, @on_strip, @strip_start, bg: Theme.panel)
      # `tee_divider`, not a bare hline: the seam now lands ├ and ┤ ON the card's side borders
      # instead of butting `─` straight into `│`, which is the whole reason frame.cr grew the
      # helper. Same focus tint as before.
      Frame.tee_divider(screen, box, box.y + 3, Theme.panel,
        @on_strip ? Theme.focus_gold : Theme.border)
      # Wrapped once and handed to both: the form is sized by the note's row count, so the two
      # must read the same lines.
      note = note_lines(box)
      render_group(screen, content_rect(box, note.size), !@on_strip)
      render_footer(screen, box, note, standalone)
    end

    # Keep the global title intact on narrow cards by using the spare row above the strip.
    private def search_button(box : Rect) : {Rect, String, String}
      key, label = @search ? {"Esc", "Back"} : {slash_search? ? "/" : "Ctrl+F", "Search"}
      x = Frame.border_meta_x(box, "#{key} #{label}")
      y = x > box.x + GLOBAL_TITLE.size + 4 ? box.y : box.y + 1
      {Rect.new(x, y, box.right - 2 - x, 1), key, label}
    end

    private def render_header(screen : Screen, box : Rect) : Nil
      if @search.try(&.reviewing?)
        return Frame.card(screen, box, "PENDING CHANGES", border: Theme.border_focus)
      end
      Frame.card(screen, box, GLOBAL_TITLE, border: Theme.border_focus)
      button, key, label = search_button(box)
      if !@search && dirty?
        review = "Ctrl+S Review"
        shown = Frame.border_meta(screen, box, GLOBAL_TITLE, review, fg: Theme.focus_gold, bg: Theme.panel, right_edge: button.x - 1)
        if !shown && button.y == box.y
          screen.text(box.x + 3, box.y + 1, review, Theme.focus_gold, Theme.panel)
        end
      end
      x = screen.text(button.x, button.y, " #{key} ", Theme.focus_gold, Theme.panel, Attribute::Bold)
      screen.text(x, button.y, "#{label} ", Theme.text_bright, Theme.panel)
    end

    private def render_too_small(screen : Screen, area : Rect) : Nil
      return if area.w < 4 || area.h < 3
      w = {area.w - 2, 34}.min
      box = Rect.new(area.x + (area.w - w) // 2, area.y + area.h // 2 - 1, w, 3)
      Frame.card(screen, box, TITLE, border: Theme.border_focus)
      screen.text(box.x + 2, box.y + 1, "terminal too small · esc", Theme.muted, Theme.panel, width: {w - 4, 1}.max)
    end

    # The centred modal card. Height fits the tallest group's content (so switching groups
    # doesn't resize the card) plus the rows the longest description wraps to (so moving
    # between fields doesn't resize the form), capped to the terminal; on a card too short for
    # both, the note takes its rows from the form and the form scrolls.
    # Public because PreferencesOverlay exposes it as the shell's click-away hit-test.
    def overlay_box(area : Rect) : Rect
      # Wide desktops have room for landscape drawings beside the list.
      w = {area.w - 4, @wallpapers ? 146 : 82}.min
      h = {tallest_group + 6 + longest_hint_rows({w - 4, 1}.max), area.h - 2}.min
      # Expose only interactive geometry. A smaller terminal draws the fallback notice.
      return Rect.new(area.x, area.y, 0, 0) if w < 24 || h < 10
      area.center(w, h)
    end

    @tallest_group : Int32?

    private def tallest_group : Int32
      return @groups.max_of { |g| height_of(g[0]) } if @allowed_openers
      @tallest_group ||= @groups.max_of { |g| height_of(g[0]) }
    end

    # Rows the longest field description wraps to at `width`. The descriptions are constants,
    # so one wrap pass per card width is kept.
    private def longest_hint_rows(width : Int32) : Int32
      @longest_hint_rows[width] ||= SettingsView::SECTIONS.each_value.max_of do |fields|
        fields.max_of { |f| NoteDetailOverlay.wrap_text(Hotkeys.retag(f.hint), width).size }
      end
    end

    # Interior content rows (between the strip divider and the footer: the note, then the keys).
    private def content_rect(box : Rect, note_size : Int32) : Rect
      # The note's rows, or the rows the card has beyond its tallest group, whichever is more:
      # on a card with room the form keeps one height whatever is focused.
      note_rows = {note_size, box.h - 6 - tallest_group}.max
      Rect.new(box.x + 2, box.y + 4, box.w - 4, {box.h - 6 - note_rows, 1}.max)
    end

    # The note above the key row: the save status, or the focused row's description, wrapped
    # to the card. A description is the only place a setting says what it does, and most are
    # wider than the card (the modal is 82 columns at most), so one row cut them mid-sentence
    # on every terminal. `overlay_box` reserves the rows for it where the terminal has them.
    # Where it does not, the note takes them from the form above, which scrolls to keep the
    # focused row in view and always keeps `MIN_FORM_ROWS`; a note cut there ends in `…`.
    MIN_FORM_ROWS = 3

    private def note_lines(box : Rect) : Array(String)
      lines = NoteDetailOverlay.wrap_text(Hotkeys.retag(@status || focused_hint(box.w)), {box.w - 4, 1}.max)
      max = {box.h - 6 - MIN_FORM_ROWS, 1}.max
      return [""] if lines.empty?
      return lines if lines.size <= max
      lines[0, max - 1] << "#{lines[max - 1]} …"
    end

    private def render_group(screen : Screen, content : Rect, body_focused : Bool) : Nil
      ensure_scroll(content)
      fsym = nil.as(Symbol?)
      ffield = -1
      if body_focused && (ft = focused_target)
        fsym = ft[0].sym
        ffield = ft[1]
      end
      y = content.y - @scroll
      group_sections.each do |sec|
        draw_subheader(screen, content, sec.title, y, dirty: @forms[sec.sym]?.try(&.dirty?) || false)
        y += 1
        if sec.kind == :form
          fc = field_count(sec.sym)
          focused_idx = fsym == sec.sym ? ffield : -1
          @forms[sec.sym].render_fields_into(screen, Rect.new(content.x, y, content.w, fc), focused_idx, content)
          y += fc
        else
          draw_opener(screen, content, sec, y, fsym == sec.sym)
          y += 1
        end
        y += 1 # spacer between sections
      end
      # This form scrolls (`ensure_scroll` exists for it) and had no indicator at all, so a
      # group taller than the card gave no sign there was more below. `content` is inset TWO
      # columns from the card, so widen by one to land the gauge on the frame's own hairline
      # the way every other list does — `scroll_gauge` draws at `content.right`.
      Frame.scroll_gauge(screen, Rect.new(content.x, content.y, content.w + 1, content.h),
        group_height, @scroll, body_focused, Theme.panel) { |pos| seek_group(pos) }
    end

    # `dirty` appends a ● so an edited-but-unsaved section is visible while you are still in
    # the modal, not only in the esc warning.
    private def draw_subheader(screen : Screen, content : Rect, title : String, y : Int32, dirty : Bool) : Nil
      return unless content.y <= y < content.bottom
      screen.fill(Rect.new(content.x, y, content.w, 1), Theme.panel)
      # `Theme.accent`, not `focus_gold`. Gold is gori's FOCUS colour — a focused pane's
      # outline, the strip above this one when it has the keys — so spending it on a static
      # section heading makes two different things look like the same thing. The Probe rules
      # list already headed its sections in accent; this is the other half of that pair.
      tw = screen.text(content.x, y, title.upcase, Theme.accent, Theme.panel, Attribute::Bold, width: content.w) - content.x
      screen.text(content.x + tw + 1, y, "● unsaved", Theme.yellow, Theme.panel, width: {content.right - content.x - tw - 1, 1}.max) if dirty
    end

    private def draw_opener(screen : Screen, content : Rect, sec : SettingsCatalog::Section, y : Int32, focused : Bool) : Nil
      return unless content.y <= y < content.bottom
      bg = focused ? Theme.accent_bg : Theme.panel
      screen.fill(Rect.new(content.x, y, content.w, 1), bg)
      screen.cell(content.x, y, focused ? '▎' : ' ', Theme.accent, bg)
      lx = content.x + 2
      # An :action row's label is its `desc`: the subheader above already says the title, and
      # "Reset / Reset" would read as a stutter where the row has to say what it will do.
      label = sec.kind == :action ? sec.desc : sec.title
      cue = sec.kind == :action ? "↵ reset" : "↵ open"
      # The cue is pinned to the right edge of the CARD and the label is clipped to what is
      # left of it. It used to be `{content.right - cue.size, lx + title.size + 1}.max`, which
      # pushed the cue PAST the card whenever the label did not fit — `screen.text` clips at
      # the screen, not at the card, so the row overwrote the right border and lost the cue
      # entirely. A 43-character :action label does that under ~61 columns, well above the
      # minimum preferences width.
      cx = {content.right - Screen.draw_width(cue), lx + 1}.max
      screen.text(lx, y, label, focused ? Theme.text_bright : Theme.text, bg, width: {cx - lx - 1, 1}.max)
      # Theme row: preview the CURRENT theme inline — its name + a swatch of its palette —
      # so you see what's selected without opening the card. Both are extras: on a card too
      # narrow to seat them after the label they are dropped rather than drawn over the title
      # or the cue.
      if sec.sym == :theme
        name = Theme.canonical(Settings.theme)
        name_x = lx + Screen.draw_width(label) + 2
        sx = cx - 1 - Frame::SWATCH_W
        if sx >= name_x
          screen.text(name_x, y, name, focused ? Theme.text_bright : Theme.muted, bg, width: {sx - name_x - 1, 1}.max)
          Frame.theme_swatch(screen, sx, y, name)
        end
      end
      screen.text(cx, y, cue, focused ? Theme.accent : Theme.muted, bg, width: {content.right - cx, 1}.max)
    end

    private def render_footer(screen : Screen, box : Rect, note : Array(String), standalone : Bool) : Nil
      hint_y = box.bottom - 2
      iw = {box.w - 4, 0}.max
      # Retagged (in `note_lines`): field hints name claimed chords (the external editor's ^E,
      # the command modifier's own ^P/^N/^W/^1-9), which must read as whichever modifier is
      # configured.
      # Same green/yellow split SettingsView uses — a rejected save must not read as a
      # successful one just because it came through the modal.
      note_fg = @status ? (@status_warn ? Theme.yellow : Theme.green) : Theme.muted
      note.each_with_index do |line, i|
        screen.text(box.x + 2, hint_y - note.size + i, line, note_fg, Theme.panel, width: iw)
      end
      return unless standalone
      hint = nav_hint
      hx = {box.right - hint.size - 2, box.x + 2}.max
      screen.text(hx, hint_y, hint, Theme.muted, Theme.panel, width: {box.right - hx - 1, 0}.max)
    end

    # The keys that work where focus is: the card footer and the status bar both read it, so the
    # status bar cannot say "←/→ group" while ←/→ edits the selected field.
    def nav_hint : String
      return "↑/↓ preview · ↵ choose · esc back" if @wallpapers
      if search = @search
        return "↑/↓ select · ↵ edit · ^S save all · esc back" if search.reviewing?
        return search.matches.empty? ? "esc back" : "↑/↓ select · ↵ focus · esc back"
      end
      return "Space preview · ←/→ edit · ↵ save · ^S review · esc close" if !@on_strip && focused_form.try(&.wallpaper_field?)
      return "^S review · ↵ save/open · esc close" if dirty? && !@on_strip
      @on_strip ? "←/→ group · ↓/↵ enter · / search · esc close" : "↑/↓ field · ←/→ edit · ↵ save/open · ^F search · ^R reset · esc close"
    end

    private def list_hints(search : PreferencesSearch) : HintRow
      row = HintRow.new
      unless search.matches.empty?
        row.arrows("Select")
        row.enter(search.reviewing? ? "Edit" : "Focus", :essential)
        row.add("Ctrl+S", "Save all", :essential, compact: "^S") if search.reviewing?
      end
      row.add("Esc", "Back", :exit)
      row
    end

    def shortcut_hints : HintRow
      if browser = @wallpapers
        return browser.hints
      end
      if search = @search
        return list_hints(search)
      end
      row = HintRow.new
      row.add("Ctrl+S", "Review", :essential, compact: "^S") if dirty?
      row.add("Ctrl+F", "Search", :primary, compact: "^F")
      if @on_strip
        row.arrows("Group", :primary, horizontal: true)
        row.enter("Fields", :essential)
      else
        row.arrows("Field", :primary)
        if form = focused_form
          form.field_shortcuts(row)
          row.add("Ctrl+R", "Reset", compact: "^R")
        elsif target = focused_target
          section = target[0]
          row.enter(section.kind == :action ? "Reset" : "Open", :essential)
          row.add("Ctrl+R", "Reset", compact: "^R") if section.resettable && section.kind != :action
        end
      end
      row.add("Esc", @confirm_discard ? "Discard" : "Close", :exit)
      row
    end

    private def focused_hint(width : Int32) : String
      # On the strip the key row directly below (`nav_hint`) already says `←/→ group · ↓/↵
      # enter`; a sentence restating it one row up was the same hint twice in one card.
      return "" if @on_strip
      return "" unless ft = focused_target
      sec, field = ft
      if sec.kind == :form && field >= 0
        return @forms[sec.sym].field_hint(field, width)
      end
      return "restores every section to its factory default — asks before it writes" if sec.kind == :action
      return "↵ edits global variables · project values take precedence" if sec.sym == :env
      return "↵ edits the variable prefix for all projects" if sec.sym == :prefix
      "↵ opens the #{sec.title} editor"
    end

    # Keep the focused row inside the content viewport (scroll follows focus).
    # `group_height` is the row extent `render_group` lays out (and the number it feeds the
    # scroll gauge), and `focus_rows` is the focused row's index within it.
    private def ensure_scroll(content : Rect) : Nil
      h = {content.h, 1}.max
      field, lead = focus_rows
      # The focused field first, then the row that leads it (its section or subheader), so
      # stepping down into a subsection never leaves the field itself just below the fold.
      @scroll = Viewport.scroll_to_show(field, @scroll, h, group_height)
      @scroll = Viewport.scroll_to_show(lead, @scroll, h, group_height)
    end

    # --- catalog / geometry helpers ---
    private def group_sym : Symbol
      @groups[@group][0]
    end

    # The group's sections, honouring allowed_openers (the picker hides :opener rows it has
    # no editor for — and the :action row with them: the picker has no shell to live-apply a
    # factory reset into, so offering the verb there would half-work).
    private def sections_of(gsym : Symbol) : Array(SettingsCatalog::Section)
      sections = @sections_by_group[gsym] ||= SettingsCatalog.sections_in(gsym)
      return sections unless @allowed_openers
      sections.select { |s| s.kind == :form || opener_allowed?(s.sym) }
    end

    private def group_sections : Array(SettingsCatalog::Section)
      sections_of(group_sym)
    end

    private def field_count(sym : Symbol) : Int32
      SettingsView::SECTIONS[sym]?.try(&.size) || 0
    end

    @targets_by_group = {} of Symbol => Array({SettingsCatalog::Section, Int32})

    private def targets(group : Symbol = group_sym) : Array({SettingsCatalog::Section, Int32})
      # These indices depend on the catalog, not the form values. A restricted
      # picker has a caller-owned set of permitted editors, so check it each time.
      return build_targets(group) if @allowed_openers
      @targets_by_group[group] ||= build_targets(group)
    end

    private def build_targets(group : Symbol) : Array({SettingsCatalog::Section, Int32})
      out = [] of {SettingsCatalog::Section, Int32}
      sections_of(group).each do |sec|
        if sec.kind == :form
          field_count(sec.sym).times { |i| out << {sec, i} unless SettingsView.header?(sec.sym, i) }
        else
          out << {sec, -1}
        end
      end
      out
    end

    private def focused_target : {SettingsCatalog::Section, Int32}?
      t = targets
      return nil if t.empty?
      t[@focus.clamp(0, t.size - 1)]
    end

    private def focused_form : SettingsView?
      return nil unless ft = focused_target
      sec, field = ft
      return nil unless sec.kind == :form && field >= 0
      @forms[sec.sym]
    end

    private def sync_focus : Nil
      return unless ft = focused_target
      sec, field = ft
      @forms[sec.sym].set_field(field) if sec.kind == :form && field >= 0
    end

    # The flat target index of a section's first field/opener within its group.
    private def target_index_of(section : Symbol) : Int32
      targets.index(&.[0].sym.==(section)) || 0
    end

    private def height_of(gsym : Symbol) : Int32
      sections_of(gsym).sum { |sec| 1 + (sec.kind == :form ? field_count(sec.sym) : 1) + 1 }
    end

    private def group_height : Int32
      height_of(group_sym)
    end

    # {focused field's row, the row that leads it}: a section's first field is led by the
    # section header, a field under a subheader by that subheader, any other by itself.
    private def focus_rows : {Int32, Int32}
      return {0, 0} unless ft = focused_target
      fsec, ffield = ft
      row = 0
      group_sections.each do |sec|
        header = row
        row += 1
        if sec.kind == :form
          if sec.sym == fsec.sym
            lead = ffield
            lead -= 1 if lead > 0 && SettingsView.header?(sec.sym, lead - 1)
            return {row + ffield, lead == 0 ? header : row + lead}
          end
          row += field_count(sec.sym)
        else
          # The row that takes focus is the opener UNDER the header (`render_group` draws the
          # subheader, then `draw_opener`). Answering with the header twice kept only the title
          # in view, so on a short card the last section's row was focused below the fold and
          # ↵ on it opened FACTORY RESET with nothing on screen to say so.
          return {row, header} if sec.sym == fsec.sym
          row += 1
        end
        row += 1
      end
      {row, row}
    end

    private def seek_group(pos : Scrollbars::Position) : Nil
      # Headers and spacers have no field. Prefer the next selectable row.
      (0...group_height).each do |distance|
        if idx = target_at_row(pos.row + distance) || target_at_row(pos.row - distance)
          @scroll = pos.top
          @on_strip = false
          @focus = idx
          sync_focus
          return
        end
      end
    end

    private def target_at_row(vrow : Int32) : Int32?
      row = 0
      ti = 0
      group_sections.each do |sec|
        row += 1 # header
        if sec.kind == :form
          fc = field_count(sec.sym)
          fc.times do |i|
            next if SettingsView.header?(sec.sym, i) # a subheader row is not a target
            return ti if row + i == vrow
            ti += 1
          end
          row += fc
        else
          return ti if row == vrow
          ti += 1
          row += 1
        end
        row += 1 # spacer
      end
      nil
    end
  end

  # The unified Settings modal on the Overlay seam (@overlay is :preferences).
  # PreferencesView stays a plain view because the project picker drives it too, with its
  # own `@mode` state machine and no Overlay seam — so the modal is this thin Overlay
  # around it, translating the view's Outcome into the shell's :stay | :commit | :cancel.
  #
  # Only :close ends the modal. A save or an opener row is a side effect that leaves it
  # up: the modal stacks several sections (↵ saves the focused one) and a dedicated editor
  # opened from an opener row returns INTO it — see Overlay#on_close, which the open-site
  # wires for exactly that.
  class PreferencesOverlay < Overlay
    property on_palette : Proc(Nil)?
    property on_saved : Proc(Symbol, String, Nil)?
    property on_open_editor : Proc(Symbol, Nil)?
    # ^R on an opener row / ↵ on the Reset row. Persists on confirm (see PreferencesView's
    # Outcome doc for why the view cannot do it), so the host owns both the dialog and the
    # live-apply that follows.
    property on_reset : Proc(Symbol, Nil)?

    getter view : PreferencesView

    # `section` positions the modal on one section (the "Settings: …" palette entries);
    # nil lands on the group strip (Ctrl+, / the ⚙ top-bar chip).
    def initialize(section : Symbol? = nil)
      @view = PreferencesView.new
      section ? @view.open(section) : @view.open_default
    end

    # Re-pull ONE section after a dedicated editor changed what a form row summarizes —
    # the Hostnames editor moves Network's "N entries" row. Called on the way back in.
    def refresh(section : Symbol) : Nil
      @view.refresh(section)
    end

    # Re-pull every section after a reset the HOST performed behind this modal. Not `refresh`
    # per section: that one protects unsaved edits, and here they are the problem — the modal
    # is restored on top of a settings.json that no longer matches the working copies it built
    # when it opened, so a later ↵ would write the pre-reset values back and re-apply them.
    def reload_from_settings : Nil
      @view.reload_from_settings
    end

    # --- Overlay contract (see overlay.cr) ---
    def key : OverlayKind
      OverlayKind::Preferences
    end

    def title : String
      PreferencesView::TITLE
    end

    def shortcut_hints : HintRow
      @view.shortcut_hints
    end

    def render(screen : Screen, area : Rect) : Nil
      @view.render(screen, area, standalone: false)
    end

    def overlay_box(area : Rect) : Rect?
      @view.overlay_box(area)
    end

    def set_preedit(text : String) : Nil
      @view.set_preedit(text)
    end

    def takes_pasted?(ev : Termisu::Event::Key) : Bool
      @view.takes_pasted?(ev)
    end

    def move(step : Int32) : Nil
      @view.wheel(step)
    end

    def handle_key(ev : Termisu::Event::Key) : Symbol
      apply(@view.handle_key(ev))
    end

    # The view hit-tests itself: a click outside the card runs the same unsaved-edits
    # guard as esc, so a stray click can't silently drop what was typed.
    def handle_click(area : Rect, mx : Int32, my : Int32) : Symbol
      apply(@view.click(area, mx, my))
    end

    private def apply(outcome : PreferencesView::Outcome) : Symbol
      case outcome.kind
      when :close   then return :cancel
      when :palette then on_palette.try(&.call)
      when :saved
        sections = outcome.sections || [outcome.section.not_nil!]
        sections.each { |section| on_saved.try(&.call(section, outcome.message || "")) }
      when :open  then on_open_editor.try(&.call(outcome.section.not_nil!))
      when :reset then on_reset.try(&.call(outcome.section.not_nil!))
      end
      :stay
    end
  end
end
