# ^G go-to-line and ^F find/replace over the focused multi-line view — reopens
# Gori::Tui::Runner (see tui/runner.cr for the event loop, Host facade, overlays, and
# rendering). Both are bottom prompts, not overlays: `goto_target` / `replace_target?`
# name which view the shell is driving, and the prompts themselves render from runner.cr.
class Gori::Tui::Runner < Gori::Verb::ExecContext
  @search_replace_problem : {String, String}? = nil
  # The last ^F query, which the next ^F opens with. Selected, so typing replaces it.
  @search_last : String? = nil
  @search_selected = false

  # Which focused multi-line view ^G/^F jumps, or nil if the context has none. The
  # detail drill-in is shell state (@overlay); the rest is each controller's call.
  private def goto_target : Symbol?
    return :detail if @overlay.detail?
    return nil unless @overlay.none? && @focus == :body
    @tabs[@active_tab]?.try(&.goto_symbol)
  end

  # One keystroke over a bottom prompt's `{text, caret}`: the answer, or nil when `ev` is not
  # an edit — so a prompt's own arms (esc, ↵, ↑/↓ stepping) run first and this takes the rest.
  # `LineEdit` carries the motions the `/` bars gained (⌃/⌥←→ by word, Home/End, Delete,
  # ⌥⌫); ←/→ and ⌫ are the bare forms, and a printable lands AT the caret. The ^F, rename
  # and tag prompts all typed append-only before this — strictly less than the bars beside
  # them, on the most-typed prompt in the app.
  private def prompt_edit(ev : Termisu::Event::Key, text : String, cx : Int32, history : LineUndo) : {String, Int32}?
    cx = cx.clamp(0, text.size)
    if act = LineEdit.field_action(ev)
      LineEdit.apply(act, text, cx, history)
    elsif c = LineEdit.typed_char(ev)
      LineEdit.insert(c, text, cx, history)
    end
  end

  # ^Z in the prompts: the rename and tag prompts share one (only one is ever open), and the
  # find and replace rows keep their own.
  @prompt_undo = LineUndo.new
  @search_undo = LineUndo.new
  @search_replace_undo = LineUndo.new

  # The ^G "go to line" prompt: digits only; Enter jumps the captured target, Esc
  # cancels. A modal mini-input (mirrors handle_palette_key) drawn over the status.
  private def handle_goto_key(ev : Termisu::Event::Key) : Nil
    return if refuse_prompt_paste?(ev)
    key = ev.key
    c = ev.char || key.to_char
    if key.escape?
      close_goto
    elsif key.enter?
      n = @goto_buffer.to_i?
      close_goto
      apply_goto(n) if n && n > 0
    elsif key.backspace?
      @goto_buffer = @goto_buffer[0, {@goto_buffer.size - 1, 0}.max]
    elsif c && c.ascii_number? && @goto_buffer.size < 7
      @goto_buffer += c
    end
  end

  private def apply_goto(n : Int32) : Nil
    jump_line(@goto_target, n)
  end

  # Jump a target view to 1-based line `n`, at char index `cx` (cursor for editors, scroll
  # for the read-only panes, onto the visual row holding `cx`). Shared by ^G go-to-line
  # (cx 0) and ^F search (the match's column).
  private def jump_line(target : Symbol, n : Int32, cx : Int32 = 0) : Nil
    case target
    when :repeater_request  then repeater_controller.current_view.try(&.goto_request_line(n, cx))
    when :repeater_response then repeater_controller.current_view.try(&.goto_response_line(n, cx))
    when :notes             then notes_controller.view.goto_line(n, cx)
    when :project           then project_controller.view.goto_line(n, cx)
    when :detail            then history_controller.view.goto_detail_line(n, cx)
    when :intercept         then intercept_controller.view.edit_goto_line(n, cx)
    when :decoder_input     then decoder_controller.input_area.goto_line(n, cx)
    when :decoder_output    then decoder_controller.goto_output_line(n, cx)
    when :fuzz_template     then fuzzer_controller.current_view.try(&.goto_template_line(n, cx))
    when :fuzz_detail       then fuzzer_controller.current_view.try(&.goto_detail_line(n, cx))
    when :authorize_detail  then authorize_controller.view.detail.read.goto_line(n - 1, cx)
    end
  end

  # ^F hits as `{line, char index}`, one per OCCURRENCE: the count says how many matches
  # there are, not how many lines hold one, and stepping visits each — a term repeated
  # forty times inside one minified body line is forty stops, each scrolled into view.
  private def search_hits_for(target : Symbol, query : String) : Array({Int32, Int32})
    none = [] of {Int32, Int32}
    case target
    when :repeater_request  then repeater_controller.current_view.try(&.request_search_hits(query)) || none
    when :repeater_response then repeater_controller.current_view.try(&.response_search_hits(query)) || none
    when :notes             then notes_controller.view.search_hits(query)
    when :project           then project_controller.view.search_hits(query)
    when :detail
      history_controller.view.detail_search_hits(query).tap { @search_detail_rev = history_controller.view.detail_revision }
    when :intercept        then intercept_controller.view.edit_search_hits(query)
    when :decoder_input    then decoder_controller.input_area.search_hits(query)
    when :decoder_output   then decoder_controller.output_search_hits(query)
    when :fuzz_template    then fuzzer_controller.current_view.try(&.template_search_hits(query)) || none
    when :fuzz_detail      then fuzzer_controller.current_view.try(&.detail_search_hits(query)) || none
    when :authorize_detail then authorize_controller.view.detail.read.search_hits(query)
    else                        none
    end
  end

  # Push the active ^F query to the target view so it highlights matches (cleared
  # with "" on close). Routes like jump_line; repeater covers both panes.
  private def set_search_hl(q : String) : Nil
    case @search_target
    when :repeater_request  then repeater_controller.current_view.try(&.request_search_hl=(q))
    when :repeater_response then repeater_controller.current_view.try(&.response_search_hl=(q))
    when :notes             then notes_controller.view.search_hl = q
    when :project           then project_controller.view.search_hl = q
    when :detail            then history_controller.view.search_hl = q
    when :intercept         then intercept_controller.view.search_hl = q
    when :decoder_input     then decoder_controller.input_area.search_hl = q
    when :decoder_output    then decoder_controller.output_search_hl = q
    when :fuzz_template     then fuzzer_controller.current_view.try(&.template_search_hl=(q))
    when :fuzz_detail       then fuzzer_controller.current_view.try(&.detail_search_hl=(q))
    when :authorize_detail  then authorize_controller.view.detail.search_hl = q
    end
  end

  # ^F incremental search: text input (IME via @search_preedit); ↑/↓ step through
  # matching lines (wraps); esc closes. Recomputes + jumps on each edit.
  # Tab flips to find&replace, where typing feeds the replacement row and ↵ swaps
  # every match (behind a confirm) instead of stepping. ↑/↓ step in both modes.
  private def handle_search_key(ev : Termisu::Event::Key) : Nil
    return if refuse_prompt_paste?(ev)
    @search_replace_problem = nil
    key = ev.key
    if key.escape?
      close_search
    elsif key.tab? || key.back_tab?
      toggle_search_replace
    elsif key.enter?
      @search_replace ? request_replace_confirm : search_step(1)
    elsif key.down?
      search_step(1)
    elsif key.up?
      search_step(-1)
    else
      handle_search_edit(ev)
    end
  end

  private def handle_search_edit(ev : Termisu::Event::Key) : Nil
    if @search_replace
      if edited = prompt_edit(ev, @search_replace_buffer, @search_replace_cx, @search_replace_undo)
        @search_replace_buffer, @search_replace_cx = edited
        @search_preedit = ""
      end
    elsif edited = query_edit(ev)
      changed = edited[0] != @search_buffer || (@search_selected && LineEdit.typed_char(ev))
      @search_selected = false
      @search_buffer, @search_cx = edited
      @search_preedit = ""
      search_refresh if changed # a caret motion keeps the hits (and the match the operator is on)
    end
  end

  # A character or a deletion takes the whole selected query; a motion only drops the selection.
  private def query_edit(ev : Termisu::Event::Key) : {String, Int32}?
    act = LineEdit.field_action(ev) if @search_selected
    replaces = act ? LineEdit.mutating?(act) && !act.in?(:undo, :redo) : @search_selected && LineEdit.typed_char(ev)
    return prompt_edit(ev, @search_buffer, @search_cx, @search_undo) unless replaces
    prompt_edit(ev, "", 0, LineUndo.new).try do |text, cx|
      @search_undo.note(@search_buffer, @search_cx, text, cx) # one step: ^Z brings the query back
      {text, cx}
    end
  end

  # The IME's text over a selected query replaces it, as a typed character does.
  private def search_compose(text : String) : Nil
    if @search_selected && !@search_replace && !text.empty?
      @search_selected = false
      @search_undo.note(@search_buffer, @search_cx, "", 0)
      @search_buffer, @search_cx = "", 0
      search_refresh
    end
    @search_preedit = text
  end

  # Tab: find ⇄ find&replace. Only the TextArea-backed targets can be written to; on a
  # read-only pane this is a no-op, and the prompt never offered it (see the hint in
  # render_search_prompt) — a toast can't explain the refusal because the prompt is
  # drawn OVER the status row that toasts render on.
  private def toggle_search_replace : Nil
    return unless @search_replace || replace_target?
    @search_replace = !@search_replace
    @search_input_hit = nil
    @search_preedit = "" # the composing text belongs to the row we just left
  end

  # Targets whose backing view is an editable TextArea. The read-only panes
  # (:repeater_response, :detail, :decoder_output, :fuzz_detail, :authorize_detail) have no mutation path at all.
  private def replace_target? : Bool
    case @search_target
    when :repeater_request, :notes, :project, :intercept then true
    when :decoder_input, :fuzz_template                  then true
    else                                                      false
    end
  end

  # Occurrence count (not line count — a line with three hits counts three), so the
  # confirm can quote exactly how much is about to change.
  private def search_match_count : Int32
    case @search_target
    when :repeater_request then repeater_controller.current_view.try(&.request_match_count(@search_buffer)) || 0
    when :notes            then notes_controller.view.match_count(@search_buffer)
    when :project          then project_controller.view.match_count(@search_buffer)
    when :intercept        then intercept_controller.view.edit_match_count(@search_buffer)
    when :decoder_input    then decoder_controller.input_area.match_count(@search_buffer)
    when :fuzz_template    then fuzzer_controller.current_view.try(&.template_match_count(@search_buffer)) || 0
    else                        0
    end
  end

  # A prompt can outlive the document it opened on. Check both before
  # quoting a count and after confirmation, even if the new text also matches.
  @search_document : (Int64 | UInt64)?

  private def search_document_id : (Int64 | UInt64)?
    case @search_target
    when :notes            then notes_controller.view.current_note_id
    when :repeater_request then repeater_controller.current_view.try(&.object_id)
    when :fuzz_template    then fuzzer_controller.current_view.try(&.object_id)
    when :decoder_input    then decoder_controller.input_area.object_id
    when :intercept        then intercept_controller.view.editor_target_id
    end
  end

  private def same_search_document? : Bool
    return true if @search_document == search_document_id
    close_search
    @toast = "document changed — replace cancelled"
    false
  end

  # ↵ in replace mode: gate the bulk edit behind the standard confirm (the same
  # pattern as the REMOVE MARKER guard). An empty replacement is a legitimate
  # "delete every match", so it's worded that way rather than rejected.
  private def request_replace_confirm : Nil
    return unless replace_target? && same_search_document?
    # With an empty query or zero hits the find row already describes the result.
    return if @search_buffer.empty?
    n = search_match_count
    # The replace prompt covers the status row, so put the refusal beside its input.
    if n < 0
      @search_replace_problem = n == TextArea::QUERY_TOO_LONG ? {"find too long", "shorten the query"} : {"invalid UTF-8", "find-only still works"}
      return
    end
    return if n == 0
    q, r = @search_buffer, @search_replace_buffer
    plural = n == 1 ? "" : "s"
    msg = if r.empty?
            "Delete #{n} occurrence#{plural} of “#{q}”?"
          else
            "Replace #{n} occurrence#{plural} of “#{q}” with “#{r}”?"
          end
    undo = editor_read_mode? ? Shortcut.direct(@session.registry, "editor.undo") : "Ctrl+Z"
    undo_note = undo ? "One undo step — #{undo} puts it back." : "One undo step."
    confirm("REPLACE ALL", "#{msg}\n#{undo_note}",
      confirm_label: r.empty? ? "delete" : "replace", danger: true) do
      run_replace(q, r)
    end
  end

  private def run_replace(query : String, replacement : String) : Nil
    return unless same_search_document?
    n = case @search_target
        when :repeater_request then repeater_controller.current_view.try(&.request_replace_matches(query, replacement)) || 0
        when :notes            then notes_controller.view.replace_matches(query, replacement)
        when :project          then project_controller.view.replace_matches(query, replacement)
        when :intercept        then intercept_controller.view.edit_replace_matches(query, replacement)
        when :decoder_input    then decoder_controller.input_replace_matches(query, replacement)
        when :fuzz_template    then fuzzer_controller.current_view.try(&.template_replace_matches(query, replacement)) || 0
        else                        0
        end
    # The replace is done, so drop the prompt: it would otherwise sit there advertising
    # a now-stale query as "no matches", AND it covers the status row the toast needs.
    # ^F reopens in one keystroke.
    close_search
    @toast = "replaced #{Gori.plural(n, "occurrence")}"
  end

  private def search_refresh : Nil
    @search_hits = search_hits_for(@search_target, @search_buffer)
    # An emptied query leaves the pane where it is. What it may still list is the reflected
    # values (`response_search_hits`), and those are stepped to, not jumped to.
    @search_idx = @search_buffer.empty? ? -1 : 0
    set_search_hl(@search_buffer) # highlight matches in the target view
    jump_to_match unless @search_buffer.empty?
  end

  private def search_step(dir : Int32) : Nil
    return if @search_hits.empty?    # O(1) step over the cached hits (re-find only on edit / content change)
    @search_idx = if @search_idx < 0 # a reopened query: no match is current yet
                    dir > 0 ? 0 : @search_hits.size - 1
                  else
                    (@search_idx + dir) % @search_hits.size
                  end
    jump_to_match
  end

  # Re-find without re-jumping — called when the searched view's content changes
  # under an open prompt (a repeater result lands / a peer fills the detail), so the
  # cached hits + count stay correct without re-scanning on every ↑/↓ step.
  private def search_recompute : Nil
    return unless @search_open
    @search_hits = search_hits_for(@search_target, @search_buffer)
    @search_idx = @search_idx.clamp(-1, {@search_hits.size - 1, 0}.max)
  end

  private def jump_to_match : Nil
    return if @search_hits.empty?
    li, cx = @search_hits[@search_idx]
    jump_line(@search_target, li + 1, cx) # hits are 0-based; jump is 1-based
  end

  private def refuse_hex_search(verb_id : String) : Nil
    reg = @session.registry
    route = Shortcut.label(reg, verb_id)
    status(route ? "Switch to text to search (#{route})" : "Switch to text to search")
  end

  private def open_search(target : Symbol) : Nil
    if target == :detail && history_controller.view.hex_view?
      return refuse_hex_search("detail.toggle-hex")
    elsif target == :repeater_response && repeater_controller.current_view.try(&.resp_hex_active?)
      return refuse_hex_search("repeater.toggle-hex")
    end
    @search_target = target
    @search_document = search_document_id
    reset_search_prompt
    @search_open = true
    unless last = @search_last
      @search_hits = search_hits_for(target, "") # the reflected values, where they are marked
      @search_idx = -1
      return
    end
    @search_buffer, @search_cx, @search_selected = last, last.size, true
    @search_hits = search_hits_for(target, last)
    @search_idx = -1 # highlight only: the pane, or an editor's caret, moves on the first step
    set_search_hl(last)
  end

  private def close_search : Nil
    set_search_hl("") # clear the match highlight on the target view
    @search_last = @search_buffer unless @search_buffer.empty?
    @search_open = false
    reset_search_prompt
  end

  # A dense search can have millions of hits. Replace the array on close
  # so its backing storage can be collected even if search never reopens.
  private def reset_search_prompt : Nil
    @search_input_hit = nil
    @search_undo.clear
    @search_replace_undo.clear
    @search_buffer = ""
    @search_cx = 0
    @search_selected = false
    @search_preedit = ""
    @search_hits = [] of {Int32, Int32}
    @search_idx = 0
    @search_replace = false
    @search_replace_problem = nil
    @search_replace_buffer = ""
    @search_replace_cx = 0
  end

  private def render_search_prompt(screen : Screen, rect : Rect) : Nil
    if @search_replace
      top = Rect.new(rect.x, rect.y - 1, rect.w, 1)
      draw_find_row(screen, top, "find    › ", find_hints, @search_buffer, nil)
      draw_find_row(screen, rect, "replace › ", replace_hints, @search_replace_buffer, @search_replace_cx)
    else
      draw_find_row(screen, rect, "find › ", find_hints, @search_buffer, @search_cx)
    end
  end

  private def draw_find_row(screen : Screen, row : Rect, label : String, hints : HintRow, value : String, caret : Int32?) : Nil
    input, fitted = Runner.prompt_row_layout(row, label, hints)
    screen.fill(row, Theme.panel)
    screen.text(row.x, row.y, label, caret ? Theme.accent : Theme.muted, Theme.panel, width: row.w)
    if caret
      start = screen.input_line(input.x, input.y, value, caret, @search_preedit, Theme.text_bright, Theme.panel, width: input.w,
        sel: @search_selected && !@search_replace ? {0, value.size} : nil)
      # A click clears preedit before dispatch. Use the last paint to decide whether its
      # columns can map to committed text.
      @search_input_hit = @search_preedit.empty? ? {input, start} : nil
      draw_reflect_placeholder(screen, input) if value.empty? && @search_preedit.empty?
    else
      screen.text(input.x, input.y, value, Theme.text, Theme.panel, width: input.w)
    end
    hints.draw(screen, input.right + 1, row.y, fitted)
  end

  # What ↑/↓ step through while nothing is typed, a column past the caret.
  private def draw_reflect_placeholder(screen : Screen, input : Rect) : Nil
    return if @search_replace || @search_hits.empty?
    screen.text(input.x + 1, input.y, "reflected values", Theme.muted, Theme.panel, width: {input.w - 1, 0}.max)
  end

  private def find_hints : HintRow
    row = HintRow.new
    unless @search_buffer.empty? && @search_hits.empty?
      empty = @search_hits.empty?
      count = @search_idx < 0 ? "#{@search_hits.size} found" : "#{@search_idx + 1}/#{@search_hits.size}"
      row.note(empty ? "no matches" : count, :essential, warning: empty)
    end
    if @search_replace
      row.tab("Edit find")
      row.arrows("Step")
    else
      row.tab("Replace", :secondary) if replace_target?
      unless @search_hits.empty?
        row.add(ConsoleGlyphs.ascii? ? "Up/Down/Enter" : "↑↓/Enter", "Step", compact: "↑↓/↵")
      end
      row.add("Esc", "Done", :essential)
    end
    row
  end

  private def replace_hints : HintRow
    row = HintRow.new
    if problem = @search_replace_problem
      row.note(problem[0], :essential, warning: true)
      row.note(problem[1], :secondary)
    else
      row.enter("Replace all", :essential)
    end
    row.add("Esc", "Done", :primary)
    row
  end

  private def click_search_prompt(status_row : Rect, mx : Int32, my : Int32) : Nil
    first = @search_replace ? status_row.y - 1 : status_row.y
    unless status_row.x <= mx < status_row.right && first <= my <= status_row.y
      return close_search
    end
    return unless hit = @search_input_hit
    input, start = hit
    return unless input.contains?(mx, my)
    if @search_replace
      @search_replace_cx = Screen.input_click(@search_replace_buffer, start, mx - input.x)
    else
      @search_selected = false
      @search_cx = Screen.input_click(@search_buffer, start, mx - input.x)
    end
  end
end
