require "./screen"
require "./theme"
require "./frame"
require "./picker_overlay"
require "./chrome"

module Gori::Tui
  # The `0` key's Go-to picker: a type-to-filter list over the WHOLE tab catalog — the nine
  # numbered slots AND everything settings:tabs keeps off the bar — where ↵ jumps.
  #
  # Every row reads the same. An off-bar row used to wear a `·`, a muted label and the literal
  # word "hidden", which is the vocabulary of the tab-HIDING feature the nine slots replaced:
  # it said "this tab is off" about a tab that opens on the next keypress. The only thing being
  # off the bar actually costs a tab is a digit, so the digit is the only thing the card says
  # about it, and the dim is spent on the COLUMN (a summary is a step below its label) rather
  # than on the ROW.
  #
  # It replaces the ⋯ dropdown (`MoreMenu`), and not for tidiness. The bar is nine slots and
  # the catalog is twenty-one tabs, so the "more" list is no longer a short overflow of one or
  # two: it is a DOZEN, which is a list you type at rather than one you walk. The dropdown had
  # no filter, no way to reach a tab that WAS on the bar, and its own key table; this is the
  # sub-tab picker's structure one level up (FilterPickerOverlay — in-memory substring filter,
  # IME preedit, ↑/↓, ↵), so the two levels of "find me a tab" now answer to the same keys.
  #
  # A dumb form object on the Overlay seam, like its sibling: the jump itself is the injected
  # `on_commit` (Runner#open_tab_goto), which force-shows a hidden tab exactly as the palette's
  # "Go to …" does.
  class TabGotoPicker < FilterPickerOverlay
    # A tab past digit nine on an uncapped bar is pinned. A temporarily
    # visible active tab also has no digit, but can still be pinned.
    record Row, sym : Symbol, label : String, slot : Int32?, summary : String = "",
      unnumbered_pin : Bool = false do
      def pinned? : Bool
        !slot.nil? || unnumbered_pin
      end
    end

    property on_pin : Proc(Row, String)?
    @feedback : String?

    # The label column, in display cells: the longest catalog name ("Colormarker") so every
    # summary starts on the same column instead of ragging off the names.
    LABEL_W = 11

    # Card width with room for a summary beside the label, and the floor a summary needs to be
    # worth drawing. Under the floor the summary folds away entirely and the label takes the
    # whole row back: a line cut to a dozen columns is a fragment, not a phrase, and the label
    # is the half you navigate by.
    WIDE_W        = 58
    MIN_SUMMARY_W = 18

    @indexed : Array({Row, String, String})

    # The unfiltered list belongs to the caller. Keep search results in
    # separate buffers so refresh_rows can replace the source at any time.
    @matches = [] of Row
    @described = [] of Row
    @aliased = [] of Row

    def initialize(@rows : Array(Row), *, @recent = false)
      # Precompute each row's haystack ONCE (not per keystroke), as SubtabPicker does. The
      # slot digit rides beside it so "3" finds slot 3 — the bar spells the number, so the
      # picker has to answer to it. The SUMMARY is in the haystack too: the card shows it, so
      # it has to be typeable — `hash` finds Decoder, `token` finds JWT and Sequencer.
      @indexed = index_rows(@rows)
      @filtered = @rows
    end

    private def index_rows(rows : Array(Row))
      rows.map do |row|
        # A whitespace-delimited term cannot span the space separating the
        # name from the summary. Fold each part once, including Unicode.
        {row, "#{row.label} #{row.sym}".downcase, row.summary.downcase}
      end
    end

    def refresh_rows(rows : Array(Row)) : Nil
      sym = selected_sym
      @rows = rows
      @indexed = index_rows(rows)
      refilter
      return unless sym
      if index = @filtered.index { |r| r.sym == sym }
        set_selected(index)
      elsif row = rows.find { |r| r.sym == sym }
        # Unpinning slot 3 while filtering by "3" must not send the next
        # Enter to its replacement. Keep the edited row until the next edit.
        @filtered.unshift(row)
      end
    end

    # The catalog symbol of the highlighted row (nil when nothing matches).
    def selected_sym : Symbol?
      @filtered[@selected]?.try(&.sym)
    end

    def entry_count : Int32
      @filtered.size
    end

    # --- Overlay contract (see overlay.cr) ---
    def key : OverlayKind
      OverlayKind::TabGoto
    end

    def title : String
      @recent ? "RECENT TABS" : "GO TO TAB"
    end

    def shortcut_hints : HintRow
      hints = picker_hints("Open", filter: true)
      if @on_pin && (row = @filtered[@selected]?)
        hints.add("Ctrl+S", row.pinned? ? "Unpin" : "Pin", :essential, compact: "^S")
      end
      @feedback.try { |message| hints.feedback(message) }
      hints
    end

    private def pin_key?(ev : Termisu::Event::Key) : Bool
      ev.ctrl? && !ev.alt? && !ev.shift? && ev.key.lower_s?
    end

    def takes_pasted?(ev : Termisu::Event::Key) : Bool
      !pin_key?(ev) && super
    end

    def handle_key(ev : Termisu::Event::Key) : Symbol
      @feedback = nil
      return super unless pin_key?(ev)
      if row = @filtered[@selected]?
        @feedback = @on_pin.try(&.call(row))
      end
      :stay
    end

    # Did another tool's name for this tab find it (`Chrome::TAB_KEYWORDS`)? The whole query
    # has to START such a name, as in the palette, so `mat` still opens the Rewriter its line
    # names rather than a Fuzzer reached through the middle of "automate". Target answers for
    # Discover's names too: Discover is its sub-tab and has no row here.
    def self.alias?(sym : Symbol, query : String) : Bool
      return false if query.size < 2
      return true if Chrome::TAB_KEYWORDS[sym]?.try(&.any?(&.starts_with?(query)))
      sym == :target && Chrome::TAB_KEYWORDS[:discover].any?(&.starts_with?(query))
    end

    # The bar spells a shortcut as one ASCII digit followed by a colon.
    # A numeric term can still match ordinary text in any other row.
    private def slot_number(term : String) : Int32?
      return unless term.bytesize == 1 || (term.bytesize == 2 && term.byte_at(1) == ':'.ord)
      digit = term.byte_at(0).to_i - '0'.ord
      digit if 0 <= digit <= 9
    end

    # Every whitespace-separated term must appear (case-insensitive); a single digit also
    # matches the row whose SLOT it is, so `0` then `3` is the long way round to `3` rather
    # than a query that finds nothing. Resets the cursor to the top.
    #
    # A row whose NAME matches sorts ahead of one that matched only on its summary, because a
    # summary can carry another tab's name: Project's line is "targets, scope and project
    # settings", and Project is row 1, so typing `target` used to select PROJECT and ↵ went
    # there — the one query a reader is most likely to type for Target. Ranking is the fix
    # rather than rewording the line, since the collision is structural: twenty-one summaries
    # about one tool will keep naming each other's tabs. Last come the rows that show NO
    # matching text at all, found only by `alias?`.
    protected def refilter : Nil
      lowered = query.downcase
      terms = [] of {String, Int32?}
      lowered.split { |term| terms << {term, slot_number(term)} }
      @matches.clear
      @described.clear
      @aliased.clear
      if terms.empty?
        @filtered = @rows
      else
        q = lowered.strip
        @indexed.each do |(row, name, summary)|
          by_name = true
          matched = terms.all? do |(term, slot)|
            next true if slot && slot == row.slot
            next true if contains_term?(name, term)
            by_name = false
            contains_term?(summary, term)
          end
          if matched
            (by_name ? @matches : @described) << row
          elsif TabGotoPicker.alias?(row.sym, q)
            @aliased << row
          end
        end
        @filtered = @matches.concat(@described).concat(@aliased)
      end
      @selected = 0
      @scroll = 0
    end

    # A centred card, wide enough for `1: History  every request the proxy captured` and
    # shrinking to the area on a narrow terminal (where `summary_w` folds the summary away).
    # nil when there isn't room to draw.
    def overlay_box(area : Rect) : Rect?
      w = {area.w - 4, WIDE_W}.min
      # Keep the usual height for the catalog when it fits and scroll through one row at a time
      # in a short terminal.
      h = {filter_card_height(area), {@rows.size + 5, 8}.max}.min
      return nil if w < 24 || h < MIN_CARD_H
      area.center(w, h)
    end

    def render(screen : Screen, area : Rect) : Nil
      box, list_top, list_h = render_card(screen, area, title) || return

      if @filtered.empty?
        list = Rect.new(box.x + 1, list_top, box.w - 2, list_h)
        guide = @rows.empty? ? empty_picker("No recent tabs", "Visited tabs appear here.") : empty_picker("No matching tabs", "Try a name or number.")
        guide.render(screen, list, bg: Theme.panel)
        return
      end

      each_visible_row(list_top, list_h, @filtered.size) do |ry, ri|
        draw_row(screen, box, ry, @filtered[ri], ri == @selected)
      end
    end

    # Cells left for the summary column in this card, or 0 when the card is too narrow to
    # carry one. One column short of the border, so the longest line has a gutter rather than
    # sitting against the frame. Pure, so the spec can ask the same question the render does.
    def summary_w(box : Rect) : Int32
      w = box.right - 2 - (box.x + 6 + LABEL_W + 1)
      w >= MIN_SUMMARY_W ? w : 0
    end

    private def draw_row(screen : Screen, box : Rect, ry : Int32, row : Row, active : Bool) : Nil
      bg = Frame.row_band(screen, box, ry, active, prefilled: true)
      fg = active ? Theme.text_bright : Theme.text

      num_x = box.x + 3
      label_x = num_x + 3
      # A slotted row wears the digit that reaches it; an off-bar row leaves the column blank.
      # No placeholder glyph: `0` opens this card whatever the row is, so "no digit" is the
      # whole of what there is to say, and a marker would be saying more than that.
      if slot = row.slot
        screen.text(num_x, ry, Chrome.slot_prefix(slot), Theme.accent, bg, width: 2)
      end

      sw = summary_w(box)
      label_w = sw > 0 ? LABEL_W : {box.right - 1 - label_x, 1}.max
      screen.text(label_x, ry, row.label, fg, bg, Attribute::Bold, width: label_w)
      return if sw <= 0 || row.summary.empty?
      # The one dim in the card, and it is per-COLUMN: the summary is a step under its own
      # label on every row, slotted or not, so no row can read as the lesser one. On the
      # selection band `Theme.muted` loses the fill, so the selected row's summary settles to
      # `Theme.text` instead — a step under its `text_bright` label, the same relation.
      screen.text(label_x + label_w + 1, ry, row.summary,
        active ? Theme.text : Theme.muted, bg, width: sw)
    end
  end
end
