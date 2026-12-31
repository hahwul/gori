require "./screen"
require "./action_context"
require "../hotkeys"

module Gori::Tui
  # One effective key or menu route, with two display spellings. Storage and
  # dispatch still use Verb::Chord. Never split a chord to fit a column.
  record Shortcut, full : String, compact : String do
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

    def self.chord(key : Verb::Chord, ascii : Bool = ConsoleGlyphs.ascii?,
                   os : Verb::OsProfile::Os = Verb::OsProfile.active) : Shortcut
      if key.key.bytesize == 1 && !key.ctrl && !key.alt && !key.shift
        return new(key.key, key.key)
      end
      full = key_name(key, os)
      return new(full, full) if ascii
      new(full, compact_name(key))
    end

    private def self.compact_name(key : Verb::Chord) : String
      short = Hotkeys.display_label(key)
      key.ctrl && key.alt ? "⌥#{short}" : short
    end

    # The binding editor usually has room for the full label. Only format
    # the fallback when a narrow cell actually needs it.
    def self.fit_chord(key : Verb::Chord, room : Int32, os : Verb::OsProfile::Os) : String?
      if key.key.bytesize == 1 && !key.ctrl && !key.alt && !key.shift
        return key.key if room == Int32::MAX || Screen.draw_width(key.key) <= room
        return
      end
      full = key_name(key, os)
      return full if room == Int32::MAX || Screen.draw_width(full) <= room
      return if ConsoleGlyphs.ascii?
      compact = compact_name(key)
      compact if Screen.draw_width(compact) <= room
    end

    # Search accepts display, compact and settings spellings. Only translate
    # modifier prefixes. A literal +, - or / can itself be the key.
    def self.search_chord(query : String) : Verb::Chord?
      return unless query.valid_encoding?
      rest = query.downcase
      ctrl = alt = shift = false
      # Keep the last character literal, including +, - and ^.
      offset = 0
      while rest.bytesize - offset > 1
        pair = SEARCH_MODIFIERS.find do |p, _|
          p.bytesize <= rest.bytesize - offset && rest.to_slice[offset, p.bytesize] == p.to_slice
        end
        break unless pair
        prefix, modifier = pair
        case modifier
        when :ctrl
          return if ctrl
          ctrl = true
        when :alt
          return if alt
          alt = true
        when :shift
          return if shift
          shift = true
        end
        offset += prefix.bytesize
      end
      search_key(rest, offset, ctrl, alt, shift)
    end

    private def self.search_key(rest, offset, ctrl, alt, shift) : Verb::Chord?
      if rest.bytesize - offset == 1 && 0x20 <= rest.byte_at(offset) <= 0x7e
        return Verb::Chord.new(Screen::ASCII_CELL[rest.byte_at(offset)], ctrl, alt, shift)
      end
      rest = rest.byte_slice(offset) if offset > 0
      Verb::Chord.from_key(SEARCH_KEYS[rest]? || rest, ctrl, alt, shift)
    end

    private SEARCH_MODIFIERS = [
      {"ctrl+", :ctrl}, {"ctrl-", :ctrl}, {"^", :ctrl},
      {"alt+", :alt}, {"alt-", :alt}, {"option+", :alt}, {"option-", :alt}, {"⌥", :alt},
      {"shift+", :shift}, {"shift-", :shift}, {"⇧", :shift},
    ]

    private SEARCH_KEYS = {
      "↹" => "tab", "⇥" => "tab", "↵" => "enter", "esc" => "escape", "⌫" => "backspace",
      "↑" => "up", "↓" => "down", "←" => "left", "→" => "right",
    }

    private def self.named_key(key : String) : String?
      case key
      when "escape"    then "Esc"
      when "enter"     then "Enter"
      when "tab"       then "Tab"
      when "space"     then "Space"
      when "backspace" then "Backspace"
      when "up"        then "Up"
      when "down"      then "Down"
      when "left"      then "Left"
      when "right"     then "Right"
      end
    end

    private def self.key_name(key : Verb::Chord, os : Verb::OsProfile::Os) : String
      modified = key.ctrl || key.alt || key.shift
      unless modified
        if name = named_key(key.key)
          return name
        end
      end
      String.build(key.key.bytesize + "Ctrl+Option+Shift+".bytesize) do |io|
        io << "Ctrl+" if key.ctrl
        io << Hotkeys.alt_key_name(os) << '+' if key.alt
        io << "Shift+" if key.shift
        if key.key.size > 1
          if key.key == "escape"
            io << "Esc"
          else
            key.key.capitalize(io)
          end
        elsif modified
          key.key.upcase(io)
        else
          io << key.key
        end
      end
    end

    def self.menu(registry : Verb::Registry, id : String, *, strip_focus : Bool = false,
                  ascii : Bool = ConsoleGlyphs.ascii?) : Shortcut?
      return unless route = Hotkeys.menu_path(registry, id, strip_focus: strip_focus, steps: true)
      full = ascii ? route.gsub("→", "->") : route
      new(full, ascii ? full : Hotkeys.menu_chip(registry, id, strip_focus: strip_focus))
    end

    # A guide can describe another tab's commands. When a live menu is
    # supplied, its availability and focus also constrain the fallback.
    def self.guide(registry : Verb::Registry, id : String, menu : Menu? = nil,
                   ascii : Bool = ConsoleGlyphs.ascii?) : Shortcut?
      if key = Hotkeys.binding_for(registry, id)
        return chord(key, ascii)
      end
      return unless verb = registry[id]?
      return if verb.hidden?
      if verb.scope.global? || verb.palette_only?
        return palette_route(registry, verb, menu, ascii)
      end
      return if menu && !menu.includes?(registry, id)
      self.menu(registry, id, strip_focus: menu.try(&.strip_focus?) || false, ascii: ascii)
    end

    private def self.palette_route(registry, verb, menu, ascii) : Shortcut?
      return if menu && !verb.scope.global? && !menu.entry(registry, verb.id)
      return unless palette = Hotkeys.binding_for(registry, "app.palette")
      chord(palette, ascii).followed_by(verb.title, ascii)
    end

    # In a two-cell rail or a text-only practice pad, Space and the
    # palette are not alternatives. Don't paint half a key in the rail.
    def self.direct(registry : Verb::Registry, id : String, room : Int32 = Int32::MAX) : String?
      key = Hotkeys.binding_for(registry, id)
      fit_chord(key, room, Verb::OsProfile.active) if key
    end

    # A filter border names the direct key only. The footer has room for
    # a menu route. Keep the field name when the whole chord won't fit.
    def self.filter_prompt(registry : Verb::Registry?, id : String, room : Int32, label : String = "filter") : String
      available = room - label.bytesize - 1
      return label if available < 1
      key = registry ? direct(registry, id, available) : "/"
      key ? "#{key} #{label}" : label
    end

    def self.label(registry : Verb::Registry, id : String) : String?
      guide(registry, id).try(&.full)
    end

    # A view without a registry can still render its standalone example.
    # Once connected to a session, a missing key is never a default.
    def self.badge(registry : Verb::Registry?, id : String, example : String) : String
      return example unless registry
      guide(registry, id).try(&.compact) || "(unbound)"
    end

    def followed_by(next_step : String, ascii : Bool) : Shortcut
      separator = ascii ? " -> " : " → "
      new_full = "#{full}#{separator}#{next_step}"
      Shortcut.new(new_full, ascii ? new_full : "#{compact}→#{next_step}")
    end

    # Reference pages name keys in other panes too. Unlike Hotkeys.expand,
    # never substitute a default after a binding has been explicitly cleared.
    def self.reference(registry : Verb::Registry, id : String) : String
      if key = Hotkeys.binding_for(registry, id)
        return key.key if key.key.bytesize == 1 && !key.ctrl && !key.alt && !key.shift
        return compact_name(key)
      end
      Hotkeys.route(registry, id) || "(unbound)"
    end

    def self.expand(registry : Verb::Registry, template : String, *, compact : Bool = true) : String
      return template unless template.byte_index('{') && template.valid_encoding?
      Hotkeys.expand_menu_paths(registry, template).gsub(Hotkeys::VERB_TOKEN_RE) do |token|
        id = $1
        next token unless registry[id]?
        compact ? reference(registry, id) : label(registry, id) || "(unbound)"
      end
    end

    # Only for application-authored shortcut legends. Never feed a user's
    # input, a toast, a search result or a saved binding through this parser.
    def self.legend(text : String) : String
      # Every token below starts with ^ or a glyph whose UTF-8
      # encoding starts with 0xe2. Let the regexp decide possible matches.
      return text unless text.byte_index('^') || text.byte_index(0xe2)
      text.gsub(/([⌥⇧^]+)([A-Z0-9,]|↹|↵)(?![a-z])|[↵↹⇥⌫]/) do |token|
        # Standalone keys need no builder. Reserve space for
        # Ctrl+Option+Shift+Enter without resizing on the last key.
        next "Enter" if token == "↵"
        next "Tab" if token == "↹" || token == "⇥"
        next "Backspace" if token == "⌫"
        String.build(24) do |io|
          token.each_char do |ch|
            case ch
            when '⌥' then io << Hotkeys.alt_key_name(Verb::OsProfile.active) << '+'
            when '⇧' then io << "Shift+"
            when '^' then io << "Ctrl+"
            when '↵' then io << "Enter"
            when '↹' then io << "Tab"
            else          io << ch
            end
          end
        end
      end
    end

    def fit(room : Int32) : String?
      return full if room == Int32::MAX || Screen.draw_width(full) <= room
      return if compact == full
      compact if Screen.draw_width(compact) <= room
    end
  end
end
