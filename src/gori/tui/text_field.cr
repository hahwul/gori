require "termisu"
require "./screen"
require "./line_edit"
require "./line_undo"
require "./theme"
require "./line_field_read"

module Gori::Tui
  # A minimal single-line text input: a String value plus a caret index, with the
  # usual editing primitives. Used by the Fuzzer's Set / Advanced config overlays,
  # where a form has many short fields (from/to/step, concurrency, regex, …) and a
  # full TextArea would be overkill. Rendering is the caller's job (the overlays
  # draw "label value" rows and place the block caret themselves).
  class TextField
    getter value : String
    @word_press = nil.as({Int32, Int32, Int32?}?)

    # A double-click only needs the previous hit until the next edit.
    # Keeping the clicked String here could outlive even the undo stack.
    def value=(value : String) : String
      @word_press = nil
      @snapped = nil
      @untouched = false
      @value = value
    end

    # Successive chars keep their exact insertion offset, even if they join the suffix.
    # Painting and discrete edit keys resolve that offset to the whole glyph's far edge.
    @snapped : {Int32, Int32}?

    def caret : Int32
      return Screen.cluster_end(@value, @caret) if @value.single_byte_optimizable?
      if cached = @snapped
        return cached[1] if cached[0] == @caret
      end
      edge = Screen.cluster_end(@value, @caret)
      @snapped = {@caret, edge}
      edge
    end

    getter preedit : String = ""

    # The caret and selection paint actual glyphs over the field's trailing ellipsis.
    @last_painted = nil.as(Range(Int32, Int32)?)
    @last_composing = false

    # Whether the value is still the one the field was built with.
    @untouched = true

    @history : LineUndo?

    private def history : LineUndo
      @history ||= LineUndo.new
    end

    def initialize(@value : String = "")
      @caret = @value.size
      # The anchor half of the selection, shared with the Repeater/Fuzzer target rows so
      # there is ONE single-line selection model rather than a second one written here.
      @sel = LineFieldRead.new
      # Where `render` last drew this field. A TextField is handed its x/y/width by the
      # overlay that owns it, and nothing else knows that geometry — so the field remembers
      # it and inverts its own clicks (`hit?`/`click_to_cursor`). The alternative was every
      # one of the thirteen overlays re-deriving a "label value" row rect for the pointer,
      # thirteen chances to land the caret a column off what was drawn.
      @last_x = 0
      @last_y = -1 # -1 = never rendered: `hit?` must answer false, and row 0 is real
      @last_w = 0
      # …and the first character that paint showed. An UNFOCUSED field is drawn from
      # character 0 (`screen.text`), a focused one windowed by `Screen#input_line` — so the
      # offset a click has to be rebased by is not a property of the value, it is a property
      # of the last paint. See `click_to_cursor`.
      @last_start = 0
    end

    # Replace the whole value and park the caret at its END.
    #
    # This CLAMPED the old caret (`{@caret, v.size}.min`) and that was wrong for every
    # caller: `set` replaces the value wholesale, so an offset into the *previous* string
    # means nothing in the new one. The visible bug was path completion — Tab-completing
    # `/tmp/imp/` to `/tmp/imp/sample.har` left the caret back at column 9, mid-path, so
    # the next keystroke typed into the middle of the name. Every caller (path completion
    # in the import / CA-import / fuzzer-wordlist overlays, and the fuzzer + sequence
    # overlays populating fields from a parsed spec) wants "value in, ready to keep
    # typing at the end" — same as `initialize`.
    # `caret:` is for the one caller that replaces a SPAN rather than the whole value — QL
    # token completion, which splices a suggestion into the middle of a condition and has to
    # leave the caret after what it inserted rather than at the end of the line.
    def set(v : String, caret : Int32? = nil) : Nil
      self.value = v
      @caret = Screen.cluster_start(v, (caret || v.size).clamp(0, v.size))
      @preedit = ""
      @sel.clear_selection # the old anchor indexes a string that no longer exists
      @history = nil
    end

    # The focus arrived on a field a form filled in itself: select that value, so the first
    # character typed replaces it (`1` over a prefilled `100` was `1001`). A value someone typed
    # or loaded is left alone, with the caret at its end.
    def select_untouched : Nil
      @caret = @sel.select_line(@value.size) if @untouched
    end

    def set_preedit(text : String) : Nil
      @preedit = text
    end

    def insert(ch : Char) : Nil
      before, before_caret = @value, @caret
      # Keep the splice position: cutting a selection may join the surrounding clusters.
      if span = @sel.selection_span(@caret)
        from, to = selection_bounds(span)
        at = span[0].clamp(0, @value.size)
        if at == from
          self.value = @value.sub(from...to, ch)
        else
          # An external value change can leave the old anchor inside a glyph.
          cut = LineEdit.cut(@value, from, to)
          at = {at, cut.size}.min
          self.value = cut.insert(at, ch)
        end
      else
        at = @caret.clamp(0, @value.size)
        self.value = @value.insert(at, ch)
      end
      @caret = at + 1
      history.note(before, before_caret, @value, @caret, typed: span ? nil : ch)
      @sel.clear_selection
      @preedit = ""
    end

    # The text as it was before the block is one undo step, a selection the block cut included.
    private def as_undo_step(&) : Nil
      before, before_caret = @value, @caret
      yield
      history.note(before, before_caret, @value, @caret) unless before.same?(@value)
    end

    # A selection outranks the single character either key would otherwise take.
    def backspace : Nil
      @caret = caret
      as_undo_step do
        next if delete_selection || @caret == 0
        c = @caret.clamp(0, @value.size)
        from = Screen.cluster_start(@value, c - 1)
        self.value = LineEdit.cut(@value, from, c)
        @caret = Screen.cluster_end(@value, from)
      end
    end

    def delete : Nil
      @caret = caret
      as_undo_step do
        c = @caret.clamp(0, @value.size)
        next if delete_selection || c >= @value.size
        to = Screen.cluster_end(@value, c + 1)
        self.value = LineEdit.cut(@value, c, to)
        @caret = Screen.cluster_end(@value, c)
      end
    end

    # --- selection ------------------------------------------------------------
    # A single-line field had NO selection of any kind: ⇧←/→ moved the caret like a bare
    # arrow, ⇧Home/⇧End did the same, and there was no pointer route in at all. Thirteen
    # overlays' worth of fields (import paths, scope patterns, rule regexes, OAST URLs)
    # where the only way to replace a value was to hold ⌫ down.
    def selection? : Bool
      !@sel.selection_span(@caret).nil?
    end

    def selection_text : String?
      @sel.selection_text(@value, @caret)
    end

    # Cut the selected run out and park the caret where it was. Returns whether anything
    # went — callers gate on it exactly as `TextArea#delete_selection`'s callers do.
    def delete_selection : Bool
      span = @sel.selection_span(@caret)
      return false unless span
      x0, x1 = selection_bounds(span)
      # `selection_span` never reports an empty span, so the two can only meet here when the
      # whole selection sat past the end of the current value — a fully stale anchor with
      # nothing left to cut. Drop it and report "took nothing" so the caller falls back to
      # its own single-character delete.
      if x0 == x1
        @sel.clear_selection
        return false
      end
      self.value = LineEdit.cut(@value, x0, x1)
      @caret = Screen.cluster_end(@value, x0)
      @sel.clear_selection
      @preedit = ""
      true
    end

    private def selection_bounds(span : {Int32, Int32}) : {Int32, Int32}
      # Clamp both ends: `selection_span` reports the raw anchor/caret pair without bounding
      # it to the CURRENT value, so any path that shrinks `@value` while an anchor is live
      # leaves `x1 > @value.size`, and `@value[x1..]` raises IndexError. `undo` was that
      # path; clamping here keeps the next one from reaching the render loop.
      x0, x1 = span
      x0 = Screen.cluster_start(@value, x0.clamp(0, @value.size))
      x1 = Screen.cluster_end(@value, x1.clamp(x0, @value.size))
      {x0, x1}
    end

    def move(d : Int32, selecting : Bool = false) : Nil
      @caret = caret
      move_to((@caret + d).clamp(0, @value.size), selecting)
    end

    # All motions resolve the anchor once, before choosing a destination.
    private def move_to(to : Int32, selecting : Bool) : Nil
      to = to > @caret ? Screen.cluster_end(@value, to) : Screen.cluster_start(@value, to)
      @caret = @sel.move_cx(@caret, to - @caret, @value.size, selecting: selecting)
    end

    def home(selecting : Bool = false) : Nil
      @caret = caret
      move_to(0, selecting)
    end

    def end_of_line(selecting : Bool = false) : Nil
      @caret = caret
      move_to(@value.size, selecting)
    end

    # ⌥←/⌥→ — the same word rule `TextArea#word_left`/`#word_right` walk, so a field and a
    # buffer break at the same places: `-` is inside a run and `.`/`/`/`?`/`=`/`&`/`:` are
    # not, which makes a URL step token by token instead of end to end.
    def word_left(selecting : Bool = false) : Nil
      @caret = caret
      move_to(LineEdit.word_left(@value, @caret), selecting)
    end

    def word_right(selecting : Bool = false) : Nil
      @caret = caret
      move_to(LineEdit.word_right(@value, @caret), selecting)
    end

    # ⌥⌫ — delete back to the previous word boundary as one step. Returns whether anything
    # went, like `backspace`'s guard.
    def delete_word_left : Bool
      @caret = caret
      return false if @caret == 0 && !selection?
      as_undo_step do
        next if delete_selection
        from = @caret
        move_to(LineEdit.word_left(@value, @caret), false)
        self.value = LineEdit.cut(@value, @caret, from)
        @caret = Screen.cluster_end(@value, @caret)
      end
      true
    end

    # ^U — delete from the caret back to the start of the line as one undo step.
    def delete_to_start : Bool
      @caret = caret
      return false if @caret == 0
      as_undo_step do
        @sel.clear_selection
        self.value = LineEdit.cut(@value, 0, @caret)
        @caret = 0
      end
      true
    end

    def blank? : Bool
      @value.blank?
    end

    # Apply one editing/caret key. Returns true when consumed — the shared single-line key
    # handler for the config overlays.
    #
    # This is `TextArea#handle_motion_key`'s single-line counterpart: ⇧ EXTENDS every caret
    # motion, and ⌥/⌃ steps by word. It is written here rather than delegated because a
    # single-line field has no rows — PageUp/PageDown and ⌃Home/⌃End have nothing to mean —
    # but the shift rule and the word rule are the same two, deliberately.
    #
    # ⌥ is the macOS spelling of the word modifier and ⌃ everywhere else; both are accepted,
    # matching `handle_motion_key`. ^Z and ^⇧Z are checked before the word branch so neither
    # is read as a modified letter.
    def handle_edit_key(ev : Termisu::Event::Key) : Bool
      key = ev.key
      shift = ev.shift?
      word = ev.ctrl? || ev.alt?
      shell = LineEdit.shell_action(ev)
      step = LineEdit.history_action(ev)
      case
      when shell == :home            then home(shift)
      when shell == :end             then end_of_line(shift)
      when shell == :delete_to_start then delete_to_start
      when shell == :delete_word     then delete_word_left
      when step == :undo             then undo
      when step == :redo             then redo
      when word_delete_key?(ev)      then delete_word_left
      when word && key.left?         then word_left(shift)
      when word && key.right?        then word_right(shift)
      when key.left?                 then move(-1, selecting: shift)
      when key.right?                then move(1, selecting: shift)
      when key.home?                 then home(shift)
      when key.end?                  then end_of_line(shift)
      when key.backspace?            then backspace
      when key.delete?               then delete
      else
        # ⇥/⇧⇥ are never text here: `Key::Tab.to_char` is '\t', so a name prompt that handed
        # every printable to this field typed a tab into a project name. Refused (false), so
        # the owning card gets to move focus with it — or leave it a no-op.
        return false if key.tab? || key.back_tab?
        return false unless ch = LineEdit.typed_char(ev)
        insert(ch)
      end
      true
    end

    # A modified ⌫ — `LineEdit.word_delete_key?`, which says why the `char` half matters.
    def word_delete_key?(ev : Termisu::Event::Key) : Bool
      LineEdit.word_delete_key?(ev)
    end

    # --- pointer --------------------------------------------------------------
    # A scrolled form resets every field before repainting the visible ones.
    def forget_geometry : Nil
      @last_w = 0
    end

    # Whether (mx, my) lands on this field as it was LAST DRAWN. The owning overlay knows
    # where it put the field; this is how it asks without re-deriving the row rect.
    def hit?(mx : Int32, my : Int32) : Bool
      my == @last_y && mx >= @last_x && mx < @last_x + @last_w
    end

    # Place the caret under the pointer, or extend to it when `selecting` (the DRAG half).
    # Inverts `render`'s own window + `Screen.draw_width` measure, so the caret cannot land
    # on a character other than the one the operator pointed at — the same pairing
    # `Screen.input_start` already had to hold with the block caret.
    #
    # The window is `render`'s ONLY when render actually applied one. The press that FOCUSES
    # a field lands on the frame drawn while it was unfocused, and that frame drew the value
    # from character 0 with no window at all — so rebasing by a freshly computed window there
    # moves the caret by the whole scroll offset. Measured on the SCOPE form: a 109-character pattern in
    # a 58-column field, clicked on its third visible column, put the caret at 54 instead of 2.
    # Every overlay reaches this the same way (click a field row that is not the selected one),
    # so the fix is here rather than in each form.
    def click_to_cursor(mx : Int32, my : Int32, selecting : Bool = false) : Bool
      @word_press = nil
      return false unless hit?(mx, my)
      # A press can clear preedit before dispatch. Wait for the committed text's
      # next paint before interpreting columns that still show composition.
      return true if @last_composing
      @caret = caret
      hit = Screen.input_pointer(@value, @last_start, mx - @last_x, @last_w, @last_painted)
      to = hit.caret
      @caret = @sel.move_cx(@caret, to.clamp(0, @value.size) - @caret, @value.size, selecting: selecting)
      @word_press = {mx, my, hit.character} unless selecting
      true
    end

    # Double-click: take the word under the pointer. False when the press missed the field or
    # landed on whitespace / past the value, leaving the caret where the click put it.
    def select_word_at(mx : Int32, my : Int32) : Bool
      return false if @last_composing || !hit?(mx, my)
      press = @word_press
      unless press && press[0] == mx && press[1] == my
        click_to_cursor(mx, my)
        press = @word_press
      end
      @word_press = nil
      return false unless character = press.try(&.[2])
      return false unless span = LineEdit.word_span(@value, character)
      # word_span already classifies whole graphemes.
      from, to = span
      @sel.clear_selection
      @caret = @sel.move_cx(from, to - from, @value.size, selecting: true)
      true
    end

    # Draw the value at (x, y) within `width`, painting the block caret + terminal
    # cursor when `focused`. `bg`/`fg` set the base colours (the caret always inverts).
    #
    # Focused rendering goes through `Screen#input_line`, which is what draws the IME
    # PREEDIT (underlined, at the caret) and syncs the hardware cursor the terminal
    # anchors its own IME UI to. Painting the value with a plain `text` call instead
    # meant every TextField-based overlay stored composing text and never showed it —
    # in the import popup a Hangul/CJK name stayed invisible until each syllable
    # committed. One primitive, so the import / CA-import / fuzzer overlays are all
    # fixed together.
    #
    # The view scrolls horizontally with the caret. Without it the field simply stopped
    # at `width` (64 columns in the import card) and the caret, the tail of the path and
    # the cursor sync all vanished past that — on a field whose whole purpose is holding
    # a long absolute path.
    def render(screen : Screen, x : Int32, y : Int32, width : Int32, focused : Bool,
               fg : Color, bg : Color) : Nil
      return forget_geometry if width <= 0
      # Remembered BEFORE the early return, so an unfocused field is still clickable — that
      # click is how the operator focuses it (see `hit?`).
      @last_x, @last_y, @last_w = x, y, width
      @last_painted = nil
      @last_composing = focused && !@preedit.empty?
      unless focused
        @last_start = 0
        screen.text(x, y, @value, fg, bg, width: width)
        return
      end
      # The band rides along inside `input_line` (see there): it has to land between the
      # value and the block caret, and only that method sits between them. It windows the
      # value, the caret and the band by the same offset, and says which.
      cx = caret
      sel = @sel.selection_span(@caret)
      unless @last_composing
        first, last = sel || {cx, cx}
        @last_painted = first..{last - 1, cx}.max
      end
      # Sticky (`Screen.input_window`): the window this field drew last frame holds while the
      # caret stays inside it, so a drag across a scrolled value selects what it swept.
      @last_start = screen.input_line(x, y, @value, cx, @preedit, fg, bg, width: width, sel: sel,
        prev_start: @last_start)
    end

    def undo : Nil
      restore(@history.try(&.undo(@value, @caret)))
    end

    def redo : Nil
      restore(@history.try(&.redo(@value, @caret)))
    end

    private def restore(step : {String, Int32}?) : Nil
      return unless step
      text, caret = step
      self.value = text
      @caret = caret
      # Same reason `set` does it: restoring an earlier (usually SHORTER) value leaves any
      # live ⇧arrow anchor pointing past the new end, and `selection_span` does not clamp.
      # The next edit key then ran `@value[x1..]` with `x1 > size`, which raises IndexError
      # (only `x1 == size` is legal) — out of the render loop and into the tick-error
      # breaker. `TextArea#undo` already drops its anchor for exactly this reason.
      @sel.clear_selection
      @preedit = ""
    end
  end
end
