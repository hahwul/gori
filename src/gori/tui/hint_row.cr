require "./screen"
require "./shortcut"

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
      width : Int32, short_width : Int32, warning : Bool = false, click : Symbol? = nil,
      compact_action : String? = nil, key_delta : Int32 = 0

    # A single-letter binding can have identical key spellings even when
    # its action shrinks. Painting and hit testing share the chosen form.
    enum Form : UInt8
      Hidden
      Compact
      FullKey
      Full
    end

    record Fitted, forms : Array(Form), gap : Int32, width : Int32, warning : String? = nil

    alias Menu = Shortcut::Menu

    @items = [] of Item
    @order : Array(Int32)?
    @plain : String?
    getter width = 0
    @exit_width = 0
    @instruction_width = 0

    # Short instructions explain why a modal owns the keyboard. Reserve them
    # alongside Esc before the badge and chips claim the rest of the line.
    def required_width : Int32
      return @exit_width + @instruction_width if @exit_width > 0
      @items.min_by?(&.priority).try(&.short_width) || 0
    end

    # The main footer teaches a small set of actions. Dialogs, notices,
    # inline hints and the project picker keep their own complete lists.
    NAVIGATION_LIMIT = 6
    getter preferred_width = 0

    def navigation! : self
      return self if @warning || @typing
      trim_optional_actions
      # Make room for one current action alongside Menu and Esc. A status
      # indicator may still win if even the compact group cannot fit.
      total = 0
      first = nil
      @items.each do |item|
        if item.priority <= Priority::Essential
          total += item.short_width + 1
        elsif !first || item.priority < first.priority
          first = item
        end
      end
      @preferred_width = {total - 1, 0}.max
      if total > 0 && @exit_width > 0 && (action = first) && !action.priority.extra?
        @preferred_width = total + action.short_width
      end
      self
    end

    private def trim_optional_actions : Nil
      excess = @items.size - NAVIGATION_LIMIT
      return unless excess > 0

      if excess == 1
        # A single overflow needs at most two backwards searches.
        index = @items.rindex(&.priority.extra?) || @items.rindex(&.priority.secondary?)
        if index
          @width -= @items.delete_at(index).width + 2
          @order = nil
          @plain = nil
        end
        return
      end

      # Keep the earliest actions in each group. Discard extras before
      # secondary actions, even when they are interleaved in the row.
      extras = secondary = 0
      @items.each do |item|
        extras += 1 if item.priority.extra?
        secondary += 1 if item.priority.secondary?
      end
      return if extras + secondary == 0
      secondary -= {excess - extras, 0}.max
      extras -= excess
      @items.reject! do |item|
        remove = case item.priority
                 when .extra?     then (extras -= 1) < 0
                 when .secondary? then (secondary -= 1) < 0
                 else                  false
                 end
        @width -= item.width + 2 if remove
        remove
      end
      @order = nil
      @plain = nil
    end

    # A decision row must show all exit choices together or just the warning.
    def initialize(@registry : Verb::Registry? = nil, @ascii : Bool = ConsoleGlyphs.ascii?,
                   *, @warning : String? = nil, @menu : Menu? = nil, @typing : Bool = false)
      @menu = nil if @typing
      @warning_width = @warning.try { |text| Screen.draw_width(text) + 2 } || 0
      @width = @warning_width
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
        first_key = Shortcut.chord(a, @ascii, os)
        add("#{first_key.full}/#{Shortcut.chord(b, @ascii, os).full}", action, priority,
          compact: first_key.compact, ascii_compact: first_key.full)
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
        row.add("Up", "Last filter", :primary, compact: "↑") if bar.recall_query?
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
            compact : String = key, ascii_compact : String = key, click : Symbol? = nil,
            compact_action : String? = nil) : Nil
      short = @ascii ? ascii_compact : compact
      suffix = Screen.draw_width(action) + 1
      key_width = Screen.draw_width(key)
      short_width = short == key ? key_width : Screen.draw_width(short)
      small = short_width + (compact_action ? Screen.draw_width(compact_action) + 1 : suffix)
      append(Item.new(key, short, action, priority, key_width + suffix, small, click: click,
        compact_action: compact_action, key_delta: key_width - short_width))
    end

    private def append(item : Item) : Nil
      @width += 2 unless @items.empty?
      @width += item.width
      if item.priority.exit?
        @exit_width += 1 if @exit_width > 0
        @exit_width += item.short_width
      end
      @items << item
      @order = nil
      @plain = nil
    end

    def arrows(action : String, priority : Priority = :secondary, *, horizontal : Bool = false) : Nil
      key = horizontal ? "←→" : "↑↓"
      key = horizontal ? "Left/Right" : "Up/Down" if @ascii
      add(key, action, priority)
    end

    def verb(id : String, action : String, priority : Priority = :primary, *, compact_action : String? = nil) : Nil
      return if binding(id, action, priority, compact_action: compact_action)
      menu_route(id, action, priority, compact_action: compact_action)
    end

    def menu_route(id : String, action : String, priority : Priority = :primary, *, compact_action : String? = nil) : Nil
      return unless registry = @registry
      return unless (menu = @menu) && menu.includes?(registry, id)
      if route = Shortcut.menu(registry, id, strip_focus: menu.strip_focus?, ascii: @ascii)
        add(route.full, action, priority, compact: route.compact, compact_action: compact_action)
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
    def binding(id : String, action : String, priority : Priority = :primary, *, repeat : Bool = false,
                compact_action : String? = nil) : Bool
      return false unless registry = @registry
      return false unless key = Hotkeys.binding_for(registry, id)
      # A text editor handles unmodified and Shift-only keys before the
      # tab keymap. Structural keys such as Esc are added by the pane.
      return false if @typing && !key.ctrl && !key.alt
      chord(key, action, priority, repeat: repeat, compact_action: compact_action)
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

    def chord(key : Verb::Chord, action : String, priority : Priority = :primary, *,
              repeat : Bool = false, os : Verb::OsProfile::Os = Verb::OsProfile.active, click : Symbol? = nil,
              compact_action : String? = nil) : Nil
      label = Shortcut.chord(key, @ascii, os)
      full = label.full
      compact = label.compact
      if repeat
        full = @ascii ? "#{full} -> #{full}" : "#{full} → #{full}"
        compact = "#{compact}→#{compact}"
      end
      add(full, action, priority, compact: compact, click: click, compact_action: compact_action)
    end

    # Plain projection for status consumers that don't paint a row.
    def plain : String
      return "" if @items.empty?
      @plain ||= build_plain
    end

    private def build_plain : String
      # Count UTF-8 bytes here. Display widths include a separate warning
      # and can undercount multibyte labels even when they are short.
      bytes = (@items.size - 1) * 2
      @items.each do |item|
        bytes += item.key.bytesize
        if action = item.action
          bytes += action.bytesize + 1
        end
      end
      String.build(bytes) do |io|
        @items.each_with_index do |item, i|
          io << "  " unless i.zero?
          io << item.key
          io << ':' << item.action if item.action
        end
      end
    end

    def draw_centered(screen : Screen, y : Int32, width : Int32) : Nil
      fitted = fit(width) if width < @width
      used = fitted ? fitted.width : @width
      draw_items(screen, (width - used) // 2, y, fitted, Theme.bg)
    end

    def draw(screen : Screen, x : Int32, y : Int32, room : Int32) : Nil
      draw_items(screen, x, y, room >= @width ? nil : fit(room), Theme.panel)
    end

    def draw(screen : Screen, x : Int32, y : Int32, fitted : Fitted, *, bg : Color = Theme.panel) : Nil
      draw_items(screen, x, y, fitted, bg)
    end

    # A nil fit means all items keep their original labels and spacing.
    private def draw_items(screen, x, y, fitted : Fitted?, bg) : Nil
      return unless 0 <= y < screen.height && x < screen.width
      if warning = fitted ? fitted.warning : @warning
        screen.text(x, y, warning, Theme.text_bright, bg, Attribute::Bold)
      end
      each_visible(fitted) do |item, key, offset, _, action|
        break if x + offset >= screen.width
        unless action
          screen.text(x + offset, y, key, item.warning ? Theme.yellow : Theme.muted, bg)
          next
        end
        cursor = screen.text(x + offset, y, key, Theme.focus_gold, bg, Attribute::Bold)
        next if cursor >= screen.width
        screen.cell(cursor, y, ':', Theme.muted, bg)
        screen.text(cursor + 1, y, action, Theme.text, bg)
      end
    end

    # Offset from the row's actual starting cell. Spaces between pairs,
    # instructions and omitted actions never take a click.
    def click_at(offset : Int32, fitted : Fitted) : Symbol?
      return unless 0 <= offset < fitted.width
      each_visible(fitted) do |item, _, start, width|
        return if offset < start
        return item.click if offset < start + width
      end
      nil
    end

    private def each_visible(fitted : Fitted?, &) : Nil
      gap = fitted ? fitted.gap : 2
      message = fitted ? fitted.warning : @warning
      start = message.try do |warning|
        warning == @warning ? @warning_width : Screen.draw_width(warning) + 2
      end || 0
      @items.each_with_index do |item, i|
        form = fitted ? fitted.forms[i] : Form::Full
        next if form.hidden?
        key = form.compact? ? item.short : item.key
        action = form.full? ? item.action : item.compact_action || item.action
        item_width = width_for(item, form)
        yield item, key, start, item_width, action
        start += item_width + gap
      end
    end

    private def width_for(item : Item, form : Form) : Int32
      return item.width if form.full?
      return item.short_width unless form.full_key?
      item.short_width + item.key_delta
    end

    # First reserve compact keys, then spend spare cells on expanded spellings.
    # Tighten the gap only to save essential actions (e.g. menu + exit at 40 cols).
    def fit(room : Int32) : Fitted
      if room >= @width
        full = Array(Form).new(@items.size, Form::Full)
        return Fitted.new(full, 2, @width, @warning)
      end
      forms = Array(Form).new(@items.size, Form::Hidden)
      if warning = @warning
        required = required_width
        if room < required
          message = Screen.fit(warning, room)
          return Fitted.new(forms, 2, Screen.draw_width(message), message)
        end
        cost = @warning_width
        if room >= required + cost
          pairs = fit_pairs(forms, room - cost)
          return Fitted.new(forms, pairs.gap, pairs.width + cost, warning)
        end
      end
      fit_pairs(forms, room)
    end

    private def fit_pairs(forms, room) : Fitted
      order = @order ||= Array.new(@items.size) { |i| i }.sort! do |a, b|
        # Stable sort preserves the original order for equal priorities.
        @items[a].priority <=> @items[b].priority
      end
      gap = 2
      used = 0
      order.each_with_index do |i, count|
        item = @items[i]
        break if item.priority.extra?
        needed = used + item.short_width + (count == 0 ? 0 : gap)
        if needed > room && gap == 2 && needed - count <= room && (item.priority <= Priority::Essential || needed - count == @preferred_width)
          gap = 1
          needed -= count
        end
        break if needed > room
        forms[i] = Form::Compact
        used = needed
      end
      used = expand(forms, order, gap, used, room)
      Fitted.new(forms, gap, used)
    end

    # Extra actions only use space left after restoring readable key names.
    private def expand(forms, order, gap, used, room) : Int32
      abbreviated = false
      order.each_with_index do |i, rank|
        item = @items[i]
        cost = if item.priority.extra?
                 break if abbreviated
                 item.width + (rank.zero? ? 0 : gap)
               elsif !forms[i].hidden?
                 item.width - item.short_width
               else
                 break
               end
        if used + cost > room
          break if item.priority.extra?
          if item.compact_action
            delta = item.key_delta
            if used + delta <= room
              forms[i] = Form::FullKey
              used += delta
            end
          end
          # A later label can still expand without displacing this pair.
          abbreviated = true
          next
        end
        used += cost
        forms[i] = Form::Full
      end
      used
    end
  end
end
