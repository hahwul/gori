require "../filter_ast"
require "./screen"
require "./line_undo"

module Gori::Tui
  # The caret edits a one-line bar takes beyond a character at a time — word motion, the
  # line's ends, forward delete, delete-word — as pure functions over `{text, caret}`.
  #
  # `TextField` has all of these for the fields the overlays own. The six `/` bars (History,
  # Sitemap, Issues, Probe, Intercept, the sub-tab strip filter) and the issue form's title
  # keep their own `@query`/`@qcx` pair instead, because each renders through
  # `Screen#input_line` with its own highlighting and popup, and each answered ⌃←/⌥← with a
  # one-character step and Home/End/Delete with nothing. This is the one keymap they share;
  # the word rule is `TextField`'s, so a hand moving between a bar and a card feels no seam.
  module LineEdit
    # The edit `ev` asks for, or nil when it is not one of these. Checked BEFORE a bar's
    # plain ←/→ arm, since the modified arrows are a different request from the bare ones.
    #
    # ^A/^E/^U/^W are the shell's line keys (#1379). A bar that is editing takes every key ahead
    # of the keymap (Runner#handle_key), so they shadow nothing there: the tab chords on the
    # same letters (Repeater/Fuzzer ^A auto-mark, ^U pretty, ^W close, ^E $EDITOR) answer
    # once the bar is left, as they always did.
    def self.action(ev : Termisu::Event::Key) : Symbol?
      if shell = shell_action(ev)
        return shell
      end
      if step = history_action(ev)
        return step
      end
      key = ev.key
      mod = ev.ctrl? || ev.alt? # ⌥ is the macOS spelling of the word modifier, ⌃ everywhere else
      case
      when word_delete_key?(ev) then :delete_word
      when mod && key.left?     then :word_left
      when mod && key.right?    then :word_right
      when key.home?            then :home
      when key.end?             then :end
      when key.delete?          then :delete
      end
    end

    # ^Z undo, ^⇧Z redo. A terminal that cannot tell the two apart sends ^Z for both.
    def self.history_action(ev : Termisu::Event::Key) : Symbol?
      return nil unless ev.ctrl? && !ev.alt? && (ev.key.lower_z? || ev.key.upper_z?)
      ev.shift? || ev.key.upper_z? ? :redo : :undo
    end

    # ^A line start, ^E line end, ^U delete to line start, ^W delete the word before the caret.
    # Ctrl only: ⌥A/⌥E are not these keys anywhere.
    def self.shell_action(ev : Termisu::Event::Key) : Symbol?
      return nil unless ev.ctrl? && !ev.alt?
      key = ev.key
      case
      when key.lower_a? then :home
      when key.lower_e? then :end
      when key.lower_u? then :delete_to_start
      when key.lower_w? then :delete_word
      end
    end

    # For prompts that also own the bare arrows and Backspace. Resolve modified keys
    # first, including terminals that report Alt+Backspace as Backspace with a modifier.
    def self.field_action(ev : Termisu::Event::Key) : Symbol?
      if act = action(ev)
        return act
      end
      case
      when ev.key.left?      then :left
      when ev.key.right?     then :right
      when ev.key.backspace? then :backspace
      end
    end

    def self.mutating?(action : Symbol) : Bool
      action.in?(:delete, :backspace, :delete_word, :delete_to_start, :undo, :redo)
    end

    # Keep character indices for slicing. A keystroke crosses an entire displayed glyph.
    def self.move(text : String, caret : Int32, delta : Int32) : Int32
      to = (Screen.cluster_end(text, caret) + delta).clamp(0, text.size)
      delta > 0 ? Screen.cluster_end(text, to) : Screen.cluster_start(text, to)
    end

    # delete_at carries the character count into the result. Only use
    # that shortcut when the cut cannot join two partial UTF-8 sequences.
    def self.cut(text : String, from : Int32, to : Int32) : String
      if text.bytesize == text.size && (to == text.size || text.byte_at(to) < 0x80)
        text.delete_at(from...to)
      elsif from.zero?
        text.byte_slice(Screen.byte_offset(text, to))
      elsif to == text.size
        text.byte_slice(0, Screen.byte_offset(text, from))
      else
        first = Screen.byte_offset(text, from)
        last = Screen.byte_offset(text, to)
        # A cut can repair malformed UTF-8. Leave the new character
        # count to String rather than subtracting the deleted length.
        String.build(text.bytesize - (last - first)) do |io|
          io.write(text.to_slice[0, first])
          io.write(text.to_slice[last..])
        end
      end
    end

    # Removing the gap can join the two neighbours into a single glyph.
    private def self.erase(text : String, from : Int32, to : Int32) : {String, Int32}
      return {text, from} if from == to
      edited = cut(text, from, to)
      {edited, Screen.cluster_end(edited, from)}
    end

    # `action` on an input that keeps its history: a deletion becomes a step, and `:undo` and
    # `:redo` walk the steps.
    def self.apply(action : Symbol, text : String, caret : Int32, history : LineUndo) : {String, Int32}
      case action
      when :undo then history.undo(text, caret) || {text, caret}
      when :redo then history.redo(text, caret) || {text, caret}
      else
        now, now_caret = apply(action, text, caret)
        history.note(text, caret, now, now_caret)
        {now, now_caret}
      end
    end

    # `ch` typed at the caret.
    def self.insert(ch : Char, text : String, caret : Int32, history : LineUndo) : {String, Int32}
      caret = caret.clamp(0, text.size)
      now = text.insert(caret, ch)
      history.note(text, caret, now, caret + 1, typed: ch)
      {now, caret + 1}
    end

    def self.apply(action : Symbol, text : String, caret : Int32) : {String, Int32}
      # move already snaps the starting point, including mid-glyph carets.
      return {text, move(text, caret, -1)} if action == :left
      return {text, move(text, caret, 1)} if action == :right
      return {text, 0} if action == :home
      return {text, text.size} if action == :end
      caret = Screen.cluster_end(text, caret)
      case action
      when :word_left  then {text, Screen.cluster_start(text, word_left(text, caret))}
      when :word_right then {text, Screen.cluster_end(text, word_right(text, caret))}
      when :delete     then erase(text, caret, Screen.cluster_end(text, caret + 1))
      when :backspace  then erase(text, Screen.cluster_start(text, caret - 1), caret)
      when :delete_word
        erase(text, Screen.cluster_start(text, word_left(text, caret)), caret)
      when :delete_to_start
        {cut(text, 0, caret), 0}
      else
        {text, caret}
      end
    end

    # A modified ⌫ — the one test `TextField` and `TextArea` answer through too. The `char`
    # half is load-bearing: a terminal sends ⌥⌫ as ESC + 0x7F, and termisu's Alt-prefix branch
    # maps the payload through `Key.from_char`, which has no name for DEL — so it arrives as
    # `Key::Unknown` + Alt carrying that char, not as Backspace.
    def self.word_delete_key?(ev : Termisu::Event::Key) : Bool
      return false unless ev.ctrl? || ev.alt?
      return true if ev.key.backspace?
      c = ev.char
      !!c && (c == '\u{7F}' || c == '\b')
    end

    # The character a keystroke TYPES into a single-line field, or nil: never on a ⌃/⌥ chord
    # and never a control char. The last half is not `!ev.ctrl?`'s job: ^\ ^] ^^ ^_ (and ^/ on
    # xterm, 0x1F) arrive from termisu as `Key::Unknown` carrying the raw C0 byte with NO ctrl
    # flag, and Tab reads as '\t'. Char#control? would also drop the ZWJ inside an emoji.
    def self.typed_char(ev : Termisu::Event::Key) : Char?
      c = ev.char
      c if c && !ev.ctrl? && !ev.alt? && c.ord >= 0x20 && c.ord != 0x7F # C0 and DEL only: a C1 char like NEL is text
    end

    # The word rule `TextField` and `TextArea` use: a run of word characters, or a run of
    # punctuation, with whitespace skipped first.
    # In a one-byte-per-character string, high bytes are malformed
    # UTF-8. Like the reader, classify each as a replacement character.
    private BYTE_KIND = Slice(UInt8).new(256) do |i|
      ch = i < 128 ? i.chr : '�'
      ch.whitespace? ? 0_u8 : (word_char?(ch) ? 1_u8 : 2_u8)
    end

    private def self.byte_run_start(text, i, kind) : Int32
      while i > 0 && BYTE_KIND[text.byte_at(i - 1)] == kind
        i -= 1
      end
      i
    end

    def self.word_left(text : String, caret : Int32) : Int32
      i = caret.clamp(0, text.size)
      if text.single_byte_optimizable?
        i = byte_run_start(text, i, 0)
        return i.zero? ? 0 : byte_run_start(text, i, BYTE_KIND[text.byte_at(i - 1)])
      end
      reader = reader_at(text, i)
      while ch = reader.previous_char?
        i -= 1
        return run_start(reader, i, word_char?(ch)) unless ch.whitespace?
      end
      i
    end

    private def self.byte_run_end(text, i, kind) : Int32
      while i < text.bytesize && BYTE_KIND[text.byte_at(i)] == kind
        i += 1
      end
      i
    end

    def self.word_right(text : String, caret : Int32) : Int32
      i = caret.clamp(0, text.size)
      if text.single_byte_optimizable?
        return i if i == text.bytesize
        stop = byte_run_end(text, i, BYTE_KIND[text.byte_at(i)])
        return byte_run_end(text, stop, 0)
      end
      run_end(reader_at(text, i), i)
    end

    # Locate the caret once. Re-indexing text[i] at every step decodes a
    # mixed-width prefix over and over. Keep the returned indices in chars.
    private def self.reader_at(text : String, i : Int32) : Char::Reader
      Char::Reader.new(text, Screen.byte_offset(text, i))
    end

    private def self.run_start(reader : Char::Reader, i : Int32, word : Bool) : Int32
      while ch = reader.previous_char?
        break if ch.whitespace? || word_char?(ch) != word
        i -= 1
      end
      i
    end

    private def self.run_end(reader : Char::Reader, i : Int32) : Int32
      return i unless reader.has_next?
      word = word_char?(reader.current_char)
      while ch = reader.current_char?
        break if ch.whitespace? || word_char?(ch) != word
        i += 1
        reader.next_char
      end
      while reader.has_next? && reader.current_char.whitespace?
        i += 1
        reader.next_char
      end
      i
    end

    # Double-click selects the run of letters or punctuation under the
    # pointer. The returned bounds are source character offsets. On ASCII
    # we can scan directly from the hit without walking the whole prefix.
    def self.word_span(line : String, cx : Int32) : {Int32, Int32}?
      c = cx.clamp(0, line.size)
      return nil if c >= line.size
      return cluster_word_span(line, c) unless line.single_byte_optimizable?
      kind = BYTE_KIND[line.byte_at(c)]
      return nil if kind.zero?
      {byte_run_start(line, c, kind), byte_run_end(line, c, kind)}
    end

    # The display walker counts characters without allocating a string for
    # each compound glyph. A malformed cluster can have a different source
    # length, so keep the original String::Grapheme walk for that case.
    private def self.each_word_cluster(line, source_lengths, &) : Nil
      if source_lengths
        line.each_grapheme { |glyph| yield glyph.size }
      else
        previous = 0
        Screen.each_cluster_boundary(line, 0, 0) do |stop|
          yield stop - previous
          previous = stop
        end
      end
    end

    # Classify the entire glyph by its leading character. A combining
    # accent belongs to its base even next to a punctuation run. Snapping
    # the ends of a codepoint run afterwards could take the base with it.
    private def self.cluster_word_span(line : String, cx : Int32, *, source_lengths = false) : {Int32, Int32}?
      start = pos = 0
      previous = nil # nil for whitespace, true for word, false for punctuation
      # Keep a reader in step for the leading character without allocating
      # a new string for every single-codepoint glyph in a long prefix.
      reader = Char::Reader.new(line)
      each_word_cluster(line, source_lengths) do |count|
        ch = reader.current_char
        kind = ch.whitespace? ? nil : word_char?(ch)
        if kind != previous
          return previous.nil? ? nil : {start, pos} if pos > cx
          start = pos
          previous = kind
        end
        count.times do
          # Check only characters we visit. A short first word must not
          # trigger a validity scan of a long off-screen suffix.
          if !source_lengths && reader.error
            return cluster_word_span(line, cx, source_lengths: true)
          end
          reader.next_char
        end
        pos += count
      end
      {start, pos} unless previous.nil?
    end

    private def self.word_char?(c : Char) : Bool
      c.alphanumeric? || c == '_' || c == '-'
    end
  end

  # The `/` bar a view holds as `@query : String` + `@qcx : Int32` + `@querying : Bool` +
  # `@preedit : String`: entering and leaving it, typing into it, and the `LineEdit` actions,
  # for all six bars (History, Sitemap, Issues, Probe, Intercept, Evidence).
  #
  # The bars differ in what an edit SETTLES, and only there. Each says so through the hooks
  # below rather than by redefining a method here: Crystal has no `override`, so a view's own
  # `def stop_query` would shadow this one in silence.
  module QueryBarEdit
    # Hook: the text changed (a typed or deleted character, a completion, Esc's clear). Issues,
    # Probe and Evidence re-filter here; the bars that reload on a debounce only re-sync the
    # dropdown, and their controller schedules the reload.
    abstract def query_edited : Nil

    # Hook: only the caret moved. A bar with a dropdown re-derives it for the token now under
    # the caret.
    abstract def query_caret_moved : Nil

    # Hook: the bar was left, by Enter or Esc.
    def query_left : Nil
    end

    # Hook: what a `LineEdit` action settles. An action that changes no text (Home, End, ⌥←,
    # ⌥→) takes the caret-move path, so it does not re-run a filter predicate.
    def query_line_edited(action : Symbol) : Nil
      LineEdit.mutating?(action) ? query_edited : query_caret_moved
    end

    # Hook: the span `query_complete` splices over. The QL cursor's, which peels the grammar's
    # punctuation (`-ho` completes to `-host:`).
    private def query_token_span : {Int32, Int32}
      cur = FilterAst.token_at(@query, @qcx)
      {cur.start, cur.stop}
    end

    # The last filter this bar held, for `↑` on an empty one. Esc drops a filter in one press,
    # and typing it again was the only way back.
    @last_query : String = ""

    @query_undo = LineUndo.new

    def start_query : Nil
      keep_last_query
      @querying = true
      @qcx = @query.size
      @query_undo.clear
    end

    # Whether `↑` has a filter to bring back.
    def recall_query? : Bool
      @query.empty? && !@last_query.empty?
    end

    def recall_query : Bool
      return false unless recall_query?
      put_query(@last_query, @last_query.size)
      query_edited
      true
    end

    # A whole new text for the bar, as one undo step.
    private def put_query(text : String, caret : Int32) : Nil
      @query_undo.note(@query, @qcx, text, caret)
      @query, @qcx = text, caret
    end

    private def keep_last_query : Nil
      @last_query = @query unless @query.blank?
    end

    def stop_query : Nil # Enter: keep the filter, leave edit mode
      keep_last_query
      @querying = false
      @preedit = ""
      query_left
    end

    def cancel_query : Nil # Esc: clear the filter, leave edit mode
      keep_last_query
      @querying = false
      @query = ""
      @qcx = 0
      @preedit = ""
      query_left
      query_edited
    end

    def query_insert(ch : Char) : Nil
      @query, @qcx = LineEdit.insert(ch, @query, @qcx, @query_undo)
      query_edited
    end

    def query_backspace : Nil
      return if @qcx == 0
      @query, @qcx = LineEdit.apply(:backspace, @query, @qcx, @query_undo)
      query_edited
    end

    def query_move(d : Int32) : Nil
      @qcx = LineEdit.move(@query, @qcx, d)
      query_caret_moved
    end

    def query_edit(action : Symbol) : Nil
      @query, @qcx = LineEdit.apply(action, @query, @qcx, @query_undo)
      query_line_edited(action)
    end

    # Complete the token under the caret to the SELECTED candidate (dropdown open) or the first
    # (closed). False when there is nothing to complete, so the caller leaves the query alone.
    #
    # `close` is what ↵ passes and ↹ does not, and it is load-bearing rather than cosmetic. With
    # the dropdown open, re-deriving candidates after the splice can hand back a list containing
    # the token that was just completed (`method:GET` narrows the value pool to exactly
    # `["method:GET"]`), so the popup never shuts, ↵ re-splices the identical string forever, and
    # `stop_query` becomes unreachable. ↹ keeps it open on purpose, because chaining field →
    # value is the whole point of Tab. Open, `query_edited` re-derives the now-stale candidate
    # set (a field completion opens a value list); closed, its re-sync is a no-op.
    def query_complete(close : Bool = false) : Bool
      pick = @popup.choice(query_suggestions)
      return false unless pick
      s, e = query_token_span
      put_query(@query.sub(s...e, pick), s + pick.size)
      popup_close if close
      query_edited
      true
    end

    # The completion row under the bar: what ↹ would take, what it MEANS (`help`, the backend's
    # own — QL's would describe Issues' and Probe's triage-state `status:` as an HTTP code), and
    # what else is on offer. With nothing to complete, a cold-start token (empty, or the caret
    # just past a space) shows the standing `hint` so the grammar is discoverable from the
    # moment `/` opens; a non-empty token that matches nothing stays quiet — the operator is
    # free-texting a word. Sitemap (hint slot read off the whole token) and Intercept
    # (refused-field notes) draw their own.
    private def render_query_suggestions(screen : Screen, rect : Rect, y : Int32, hint : String,
                                         help : Proc(String, String?) = QuerySuggest::QL_HELP) : Nil
      w = {rect.w - 2, 0}.max
      sugg = query_suggestions
      unless sugg.empty?
        QuerySuggest.render(screen, rect.x + 1, y, w, sugg, help)
        return
      end
      return unless QuerySuggest.hint_slot?(FilterAst.token_at(@query, @qcx).core)
      screen.text(rect.x + 1, y, hint, Theme.muted, width: w)
    end

    # The `↓` dropdown, hung from `top` (the list's first row — not the row under the bar: the
    # column header and its divider sit between the two, and a card straddling them reads as a
    # rendering fault rather than a menu) and bounded by the list, the only region it may
    # occlude.
    #
    # Anchored at the START of the query text (`prefix` is the bar's label), not at the token's
    # offset within it. `Screen#input_line` scrolls its window horizontally once the query
    # outgrows the bar, so `base + token.start` stops being the token's screen column on exactly
    # the long queries where precision would matter — the card would drift right of what it
    # completes and then clamp. A fixed anchor is always adjacent to the bar and never lies.
    private def render_query_popup(screen : Screen, rect : Rect, top : Int32, prefix : String,
                                   help : Proc(String, String?) = QuerySuggest::QL_HELP) : Nil
      return unless @querying && @popup.open?
      bounds = Rect.new(rect.x + 1, top, {rect.w - 2, 0}.max, {rect.bottom - top, 0}.max)
      @popup.render(screen, rect.x + 1 + prefix.size, top - 1, bounds, help)
    end
  end

  # The opt-in completion dropdown (`↓`) four bars share as-is: Issues, Probe, Sitemap and
  # Intercept. History's is async-aware (`@popup_requested`) and keeps its own. See
  # `SuggestPopup` for why the dropdown is opt-in.
  module QueryBarPopup
    include QueryBarEdit

    def popup_open? : Bool
      @popup.open?
    end

    # `↓`: open the dropdown, or move down inside it. Nil rather than Bool: the key is claimed
    # either way, and an earlier Bool "so the key falls through" was a contract no controller
    # honoured, which is worse than not offering one.
    def popup_down : Nil
      return @popup.move(1) if @popup.open?
      @popup.set(query_suggestions)
      @popup.open!
    end

    def popup_up : Nil
      @popup.move(-1)
    end

    def popup_close : Nil
      @popup.close
    end

    private def sync_popup : Nil
      @popup.set(query_suggestions) if @popup.open?
    end

    def query_caret_moved : Nil
      sync_popup
    end

    def query_left : Nil
      popup_close
    end
  end
end
