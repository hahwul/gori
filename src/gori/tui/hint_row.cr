require "./screen"
require "./action_context"
require "../hotkeys"

module Gori::Tui
  # A shortcut stays attached to its action when the status row shrinks.
  # Priority decides what fits, insertion order decides where it appears.
  class HintRow
    enum Priority
      Exit
      Essential
      Context
      Primary
      Secondary
      Extra
    end

    private record Item, key : String, short : String, action : String?, priority : Priority,
      width : Int32, short_width : Int32, warning : Bool = false, click : Symbol? = nil

    record Fitted, keys : Array(String?), gap : Int32, width : Int32, warning : String? = nil

    # One frame, one menu view. Check only the fallback routes we need.
    class Menu
      def initialize(@here : ActionContext, @ctx : Verb::ExecContext)
      end

      def includes?(registry : Verb::Registry, id : String) : Bool
        entry(registry, id).try(&.menu_listed?) || false
      end

      def entry(registry : Verb::Registry, id : String) : Verb::Definition?
        registry.for_view(@here.scope, @here.section, @ctx, @here.subtabs, id: id)
      end

      def strip_focus? : Bool
        @here.subtabs && Verb::Registry::SUBTAB_SECTIONS.includes?(@here.section)
      end
    end

    @items = [] of Item
    getter width = 0
    @exit_width = 0
    @instruction_width = 0

    # Short instructions explain why a modal owns the keyboard. Reserve them
    # alongside Esc before the badge and chips claim the rest of the line.
    def required_width : Int32
      return @exit_width + @instruction_width if @exit_width > 0
      @items.min_by?(&.priority).try(&.short_width) || 0
    end

    # A decision row must show all exit choices together or just the warning.
    def initialize(@registry : Verb::Registry? = nil, @ascii : Bool = ConsoleGlyphs.ascii?,
                   *, @warning : String? = nil, @menu : Menu? = nil, @typing : Bool = false)
      @menu = nil if @typing
      @width = @warning.try { |text| Screen.draw_width(text) + 2 } || 0
    end

    # Counts, editing instructions and errors have no key, even if they contain a colon.
    def note(text : String, priority : Priority = :secondary, *, warning : Bool = false,
             compact : String = text) : Nil
      return if text.empty?
      size = Screen.draw_width(text)
      small = compact == text ? size : Screen.draw_width(compact)
      @instruction_width += small + 1 if priority.essential?
      append(Item.new(text, compact, nil, priority, size, small, warning))
    end

    def feedback(text : String) : Nil
      note(text, :essential, compact: Screen.fit(text, 16))
    end

    def enter(action : String, priority : Priority = :primary) : Nil
      add("Enter", action, priority, compact: "↵")
    end

    def tab(action : String, priority : Priority = :primary) : Nil
      add("Tab", action, priority, compact: "↹")
    end

    def escape(action : String) : Nil
      add("Esc", action, :exit)
    end

    def back_tab(action : String, priority : Priority = :secondary) : Nil
      add("Shift+Tab", action, priority, compact: "⇧↹")
    end

    def direction(key : String, action : String, priority : Priority = :primary) : Nil
      chord(Verb::Chord.new(key), action, priority)
    end

    def menu_exit(action : String) : Nil
      add("Space", "Menu", :essential)
      escape(action)
    end

    # The editor has two independently rebindable ways into INSERT. A
    # compact label can use the first live one when the pair is too wide.
    def edit(action : String = "Edit") : Nil
      alternatives("editor.insert-enter", "editor.insert", action)
    end

    def alternatives(first : String, second : String, action : String, priority : Priority = :primary) : Nil
      return unless registry = @registry
      a = Hotkeys.binding_for(registry, first)
      b = Hotkeys.binding_for(registry, second)
      if a && b && a != b
        os = Verb::OsProfile.active
        add("#{key_name(a, os)}/#{key_name(b, os)}", action, priority, compact: compact_key(a))
      elsif key = a || b
        chord(key, action, priority)
      end
    end

    # Shared by the QL bars. Enter and Esc belong to the suggestions
    # while open, even though the text field still owns focus.
    def self.filter(bar, ascii : Bool = ConsoleGlyphs.ascii?) : HintRow
      row = new(ascii: ascii)
      if bar.popup_open?
        row.arrows("Select")
        row.enter("Accept", :essential)
        row.add("Esc", "Close", :exit)
      else
        row.tab("Complete")
        row.add("Down", "Suggestions", :secondary, compact: "↓")
        row.add("?", "Help", :extra) if bar.query.empty?
        row.enter("Apply", :essential)
        row.add("Esc", "Clear", :exit)
      end
      row
    end

    def self.conflict : HintRow
      row = new(warning: "Not saved")
      row.add("Esc", "Overwrite", :exit)
      # Both editors handle the literal Ctrl+W only while a refusal is armed.
      row.add("Ctrl+W", "Theirs", :exit, compact: "^W")
      row
    end

    # Both path dialogs take Tab only inside the dropdown. Enter on a
    # directory drills down, on a file it also submits the destination.
    def self.path(completions, action : String) : HintRow
      row = new
      if completions.open?
        choice = completions.accept
        row.arrows("Browse")
        row.tab("Pick") if choice
        row.enter(choice && choice[1] ? "Open folder" : action, :essential)
        row.add("Esc", "Close", :exit)
      else
        row.note("Type to complete")
        row.enter(action, :essential)
        row.add("Esc", "Cancel", :exit)
      end
      row
    end

    def self.discard : HintRow
      row = new(warning: "Not saved")
      row.enter("Save", :exit)
      row.add("Esc", "Discard", :exit)
      row
    end

    def self.completion : HintRow
      row = new
      row.arrows("Select", :primary)
      row.add("Tab/Enter", "Accept", :essential, compact: "↹/↵")
      row.escape("Close")
      row
    end

    def self.options(action : String, *, options : Bool = true, toggle : Bool = false) : HintRow
      row = new
      row.arrows("Field", :primary)
      row.arrows("Options", :primary, horizontal: true) if options
      row.add("Space", "Toggle", :secondary) if toggle
      row.enter(action, :essential)
      row.escape("Cancel")
      row
    end

    def self.input(action : String, exit : String, note : String? = nil) : HintRow
      row = new
      row.note(note) if note
      row.enter(action, :essential)
      row.add("Esc", exit, :exit)
      row
    end

    def add(key : String, action : String, priority : Priority = :primary, *,
            compact : String = key, click : Symbol? = nil) : Nil
      short = @ascii ? key : compact
      suffix = Screen.draw_width(action) + 1
      size = Screen.draw_width(key) + suffix
      small = short == key ? size : Screen.draw_width(short) + suffix
      append(Item.new(key, short, action, priority, size, small, click: click))
    end

    private def append(item : Item) : Nil
      @width += 2 unless @items.empty?
      @width += item.width
      if item.priority.exit?
        @exit_width += 1 if @exit_width > 0
        @exit_width += item.short_width
      end
      @items << item
    end

    def arrows(action : String, priority : Priority = :secondary, *, horizontal : Bool = false) : Nil
      key = horizontal ? "←→" : "↑↓"
      key = horizontal ? "Left/Right" : "Up/Down" if @ascii
      add(key, action, priority)
    end

    def verb(id : String, action : String, priority : Priority = :primary) : Nil
      return if binding(id, action, priority)
      menu_route(id, action, priority)
    end

    def menu_route(id : String, action : String, priority : Priority = :primary) : Nil
      return unless registry = @registry
      return unless (menu = @menu) && menu.includes?(registry, id)
      if route = Hotkeys.menu_path(registry, id, strip_focus: menu.strip_focus?, steps: true)
        path = @ascii ? route.gsub("→", "->") : route
        add(path, action, priority, compact: Hotkeys.menu_chip(registry, id, strip_focus: menu.strip_focus?))
      end
    end

    def palette(id : String, priority : Priority = :extra) : Nil
      return unless (registry = @registry) && (entry = @menu.try(&.entry(registry, id)))
      return unless entry.palette_only?
      return if binding(id, entry.title, priority)
      return unless key = Hotkeys.binding_for(registry, "app.palette")
      chord(key, "Palette #{@ascii ? "->" : "→"} #{entry.title}", priority)
    end

    # An editor in insert mode consumes Space as text.
    def binding(id : String, action : String, priority : Priority = :primary, *, repeat : Bool = false) : Bool
      return false unless registry = @registry
      return false unless key = Hotkeys.binding_for(registry, id)
      # A text editor handles unmodified and Shift-only keys before the
      # tab keymap. Structural keys such as Esc are added by the pane.
      return false if @typing && !key.ctrl && !key.alt
      chord(key, action, priority, repeat: repeat)
      true
    end

    # Commands claimed by the shell use its configured modifier even when
    # the pane has its own keyset.
    def command(letter : String, action : String, priority : Priority = :primary, *, click : Symbol? = nil) : Nil
      key = Verb::Chord.new(letter, ctrl: true)
      key = Hotkeys.alt_twin(key) || key if Hotkeys.alt_alias?(letter)
      chord(key, action, priority, click: click)
    end

    # READ can use keyset motions such as Vim's slash. In INS those are
    # literal input, and the shell's command chords remain available.
    def editor_navigation(insert : Bool) : Nil
      command("f", "Find") if insert || !binding("editor.find", "Find")
      command("g", "Go to", :secondary) if insert || !binding("editor.goto-line", "Go to", :secondary)
    end

    private def compact_key(key : Verb::Chord) : String
      compact = Hotkeys.display_label(key)
      key.ctrl && key.alt ? "⌥#{compact}" : compact
    end

    def chord(key : Verb::Chord, action : String, priority : Priority = :primary, *,
              repeat : Bool = false, os : Verb::OsProfile::Os = Verb::OsProfile.active, click : Symbol? = nil) : Nil
      if key.key.bytesize == 1 && !key.ctrl && !key.alt && !key.shift
        full = compact = key.key
      else
        full = key_name(key, os)
        compact = compact_key(key)
      end
      if repeat
        full = @ascii ? "#{full} -> #{full}" : "#{full} → #{full}"
        compact = "#{compact}→#{compact}"
      end
      add(full, action, priority, compact: compact, click: click)
    end

    private def key_name(key : Verb::Chord, os : Verb::OsProfile::Os) : String
      String.build do |io|
        io << "Ctrl+" if key.ctrl
        io << Hotkeys.alt_key_name(os) << '+' if key.alt
        io << "Shift+" if key.shift
        if key.key.size > 1
          io << (key.key == "escape" ? "Esc" : key.key.capitalize)
        else
          io << (key.ctrl || key.alt || key.shift ? key.key.upcase : key.key)
        end
      end
    end

    def draw_centered(screen : Screen, y : Int32, width : Int32) : Nil
      fitted = fit(width)
      draw(screen, (width - fitted.width) // 2, y, fitted, bg: Theme.bg)
    end

    def draw(screen : Screen, x : Int32, y : Int32, room : Int32) : Nil
      draw(screen, x, y, fit(room))
    end

    def draw(screen : Screen, x : Int32, y : Int32, fitted : Fitted, *, bg : Color = Theme.panel) : Nil
      if warning = fitted.warning
        screen.text(x, y, warning, Theme.text_bright, bg, Attribute::Bold)
      end
      each_visible(fitted) do |item, key, offset, _|
        unless action = item.action
          screen.text(x + offset, y, key, item.warning ? Theme.yellow : Theme.muted, bg)
          next
        end
        cursor = screen.text(x + offset, y, key, Theme.focus_gold, bg, Attribute::Bold)
        cursor = screen.text(cursor, y, ":", Theme.muted, bg)
        screen.text(cursor, y, action, Theme.text, bg)
      end
    end

    # Offset from the row's actual starting cell. Spaces between pairs,
    # instructions and omitted actions never take a click.
    def click_at(offset : Int32, fitted : Fitted) : Symbol?
      each_visible(fitted) do |item, _, start, width|
        return item.click if start <= offset < start + width
      end
      nil
    end

    private def each_visible(fitted : Fitted, &) : Nil
      start = fitted.warning.try { |warning| Screen.draw_width(warning) + 2 } || 0
      @items.each_with_index do |item, i|
        next unless key = fitted.keys[i]
        width = key.same?(item.key) ? item.width : item.short_width
        yield item, key, start, width
        start += width + fitted.gap
      end
    end

    # First reserve compact keys, then spend spare cells on expanded spellings.
    # Tighten the gap only to save essential actions (e.g. menu + exit at 40 cols).
    def fit(room : Int32) : Fitted
      if room >= @width
        full = Array(String?).new(@items.size) { |i| @items[i].key }
        return Fitted.new(full, 2, @width, @warning)
      end
      keys = Array(String?).new(@items.size, nil)
      if warning = @warning
        if room < required_width
          message = Screen.fit(warning, room)
          return Fitted.new(keys, 2, Screen.draw_width(message), message)
        end
        cost = Screen.draw_width(warning) + 2
        if room >= required_width + cost
          pairs = fit_pairs(keys, room - cost)
          return Fitted.new(keys, pairs.gap, pairs.width + cost, warning)
        end
      end
      fit_pairs(keys, room)
    end

    private def fit_pairs(keys, room) : Fitted
      order = (0...@items.size).to_a.sort_by { |i| {@items[i].priority, i} }
      gap = 2
      used = 0
      order.each_with_index do |i, count|
        item = @items[i]
        break if item.priority.extra?
        needed = used + item.short_width + (count == 0 ? 0 : gap)
        if needed > room && item.priority <= Priority::Essential && gap == 2 && needed - count <= room
          gap = 1
          needed -= count
        end
        break if needed > room
        keys[i] = item.short
        used = needed
      end
      used = expand(keys, order, gap, used, room)
      Fitted.new(keys, gap, used)
    end

    # Extra actions only use space left after restoring readable key names.
    private def expand(keys, order, gap, used, room) : Int32
      abbreviated = false
      order.each_with_index do |i, rank|
        item = @items[i]
        cost = if item.priority.extra?
                 break if abbreviated
                 item.width + (rank.zero? ? 0 : gap)
               elsif keys[i]
                 item.width - item.short_width
               else
                 break
               end
        if used + cost > room
          break if item.priority.extra?
          # A later label can still expand without displacing this pair.
          abbreviated = true
          next
        end
        used += cost
        keys[i] = item.key
      end
      used
    end
  end
end
