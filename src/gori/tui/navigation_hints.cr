require "./hint_row"

module Gori::Tui
  # Structural keys shared by all tabs. The caller supplies the same focus
  # predicates used for dispatch, including the strip's filter and find stop.
  module NavigationHints
    # `body_digit` is the verb whose key enters the body past the sub-tab strip `Open` stops on.
    def self.tabs(registry : Verb::Registry, more : Bool, ascii : Bool = ConsoleGlyphs.ascii?, *,
                  body_digit : String? = nil) : HintRow
      row = HintRow.new(registry, ascii)
      if more
        row.enter("Go to tab", :essential)
        row.add(ascii ? "Left" : "←", "Back", :exit)
      else
        row.arrows("Tabs", :primary, horizontal: true)
        row.add("Tab/Enter", "Open", :essential, compact: "↵", ascii_compact: "Enter")
        row.binding(body_digit, "Enter body", :secondary, compact_action: "Body") if body_digit
        row.binding("capture.toggle", "Capture", :extra)
        row.binding("intercept.toggle", "Intercept", :extra)
      end
      row.binding("app.back-key", "Projects", :extra)
      row.binding("app.palette", "Palette", :essential)
      row.binding("help.hotkeys", "Help", :essential) unless more
      row.navigation!
    end

    def self.filter : HintRow
      row = HintRow.new
      row.tab("Complete")
      row.enter("Apply", :essential)
      row.add("Esc", "Clear", :exit)
      row
    end

    def self.empty_strip(editing : Bool) : HintRow
      row = HintRow.new
      if editing
        row.note("No matches", :primary)
        row.enter("Apply")
      else
        row.add("/", "Edit filter", :essential)
      end
      row.add("Esc", "Clear", :exit)
      row.navigation!
    end

    def self.find_stop : HintRow
      row = HintRow.new
      row.enter("List", :essential)
      row.add(ConsoleGlyphs.ascii? ? "Right" : "→", "Chips")
      row.add("Esc", "Tabs", :exit)
      row
    end

    def self.strip(registry : Verb::Registry, *, fixed : Bool, create : Bool, close : Bool,
                   find : Bool, mark : Bool, rename : Bool, marked : Int32, hidden : Int32 = 0, notes_menu : HintRow::Menu? = nil,
                   ascii : Bool = ConsoleGlyphs.ascii?, sidebar : Bool = false) : HintRow
      row = HintRow.new(registry, ascii, menu: notes_menu)
      row.arrows("Switch", :secondary, horizontal: !sidebar)
      if sidebar
        row.add(ascii ? "Right/Enter" : "→/↵", "Open")
        row.add(ascii ? "Left" : "←", "Tabs", :secondary)
      else
        row.enter("Open")
      end
      row.add(ascii ? "Shift+1-9" : "Shift+1–9", "Jump", :extra, compact: "⇧1–9")
      unless fixed
        row.add("f", "Find", :secondary) if find
        row.add("t", "Mark", :secondary) if mark
        row.add(Verb::Lexicon.letter(:rename).to_s, "Rename", :extra) if rename
        strip_commands(row, create, close, !notes_menu.nil?)
        row.add("Space", "Menu", :essential)
      end
      if marked > 0
        label = hidden > 0 ? "#{marked} marked · #{hidden} hidden" : "#{marked} marked"
        row.note(label, :context)
      end
      row.add("Esc", marked > 0 ? "Unmark" : "Tabs", :exit)
      row
    end

    private def self.strip_commands(row : HintRow, create : Bool, close : Bool, notes : Bool) : Nil
      if notes
        row.verb("notes.new", "New", :secondary) if create
        row.verb("notes.close", "Close", :secondary) if close
      else
        row.command("n", "New", :secondary) if create
        row.command("w", "Close", :secondary) if close
      end
    end

    def self.space_menu(menu : SpaceMenu, body : Rect?) : HintRow
      row = HintRow.new
      columns = body ? menu.visible_columns(body) : 0
      if columns > 0 && (entry = menu.selected_entry) && !entry.inert?
        row.note("Press a key")
        row.arrows("Select", :primary) if menu.entries.size > 1
        row.arrows("Column", horizontal: true) if columns > 1
        row.enter(entry.family? ? "Open" : "Run", :essential)
      end
      row.add("Esc", columns > 0 && menu.level ? "Back" : "Close", :exit)
      row
    end

    def self.palette(palette : PaletteState, body : Rect?) : HintRow
      row = HintRow.new
      if body && !palette.overlay_box(body).empty?
        row.note("Type to filter")
        row.arrows("Select", :primary) if palette.results.size > 1
        row.enter("Run", :essential) if palette.selected_verb
      end
      row.add("Esc", "Close", :exit)
      row
    end
  end
end
