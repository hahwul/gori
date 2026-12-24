require "./screen"
require "./line_edit"
require "./theme"
require "./issue_presentation"
require "./frame"
require "./overlay"
require "../evidence"
require "../store"

module Gori::Tui
  # The NEW / EDIT ISSUE modal: one title line plus a severity cycler. A dumb form —
  # the store write rides in as the `on_commit` closure the open-site injects
  # (Runner#open_issue_form → create_issue_from_form), so the same card serves the
  # standalone create, the create-and-link from a workbench picker, and the re-title of
  # an already-open issue.
  #
  # `link_ref` is the workbench item the create should also link to. It is captured HERE
  # rather than read off the shell at commit time so that dropping the form drops the
  # pending link with it: a cancelled create-and-link can no longer leave a stale ref
  # behind for a later standalone create to silently attach.
  #
  # The `cvss` row is a LAUNCHER, not a third text field: it shows what the issue will carry
  # and `↵` opens the calculator (CvssCalculatorOverlay), which is where a vector is both
  # typed and built. It began as a text field with a `^C` chord next to it, and both halves
  # of that were wrong. `^C` is the quit chord everywhere else in gori — the modal seam is
  # the ONE place it is free, so binding it here taught the reflex "^C leaves" a silent
  # exception. And a form whose ↵ means "create" cannot also mean "open the thing", so the
  # typing row and the builder were two editable copies of one value a row apart. One value,
  # one place to edit it, and `↵` keeps meaning "go on" rather than a chord you have to know.
  class IssueForm < Overlay
    include IssuePresentation
    include DiscardGuard

    # Card geometry + the two labels the draw lays down, in one place because `render` and the
    # click hit-tests below both measure off them. A second copy of `"severity ‹ "` next to the
    # inverse is this repo's standing hazard: the moment the two drift, the click lands on a
    # cell the card never drew there.
    TITLE_PREFIX    = "title › "
    CVSS_PREFIX     = "cvss (opt) › "
    CVSS_EMPTY      = "none"
    CVSS_HINT       = "(↵ calc)"
    SEV_PREFIX      = "severity ‹ "
    SEV_SUFFIX      = " ›  (←/→ to change)"
    SEV_SUFFIX_BLUR = " ›  (⇥ to focus)"
    TITLE_ROW       = 1
    CVSS_ROW        = 2
    SEV_ROW         = 4
    CARD_H          = 7

    # 72 is the width every rule form in gori settled on (Overlay::RULE_FORM_W, and the
    # argument for it is written there). This card was 66 for no recorded reason, and the six
    # columns are exactly what a full `CVSS:3.1/AV:N/AC:L/PR:N/UI:N/S:U/C:H/I:H/A:H` needs to
    # sit on its row without an ellipsis.
    CARD_W = Overlay::RULE_FORM_W

    # Row cursor. Three rows: Title, CVSS, and Severity.
    ROW_TITLE = 0
    ROW_CVSS  = 1
    ROW_SEV   = 2
    ROW_COUNT = 3

    getter issue_title : String
    getter cvss : String
    getter host : String?
    getter flow_id : Int64?
    getter severity : Store::Severity
    getter edit_id : Int64?
    getter link_ref : {Store::LinkRefKind, Int64}?
    getter sel : Int32
    getter preedit : String
    getter extra_flow_ids : Array(Int64)
    getter notes : String
    # "+ New issue…" from the LINK & FREEZE picker (#1038): the copies taken at the pick,
    # written once the issue exists. Carried on the form for the reason `link_ref` is —
    # dropping the form drops them with it — and taken BEFORE the form rather than after,
    # so the byte-cost confirm has already been answered by the time ↵ files the issue.
    getter snapshots : Array(Evidence::Snapshot)

    # Where the shell lands after a SUCCESSFUL create. False (the default) is History's
    # ⇧F: you file the issue and the shell takes you to it. True is a create raised in the
    # middle of a list the operator is still reading — the retest Diff, which exists to be
    # swept row by row — where being moved to Issues after every ↵ ends the sweep.
    #
    # `link_ref` was doubling as this predicate and it is not the same question: a diff row
    # whose capture lives in the OTHER project's database has nothing to link and still must
    # not move the operator off the tab. It still decides its OWN path first (it raises the
    # open-vs-stay confirm, which is also a stay), so this flag is read only when no ref was
    # attached — a future open-site that wants both gets the confirm, not the jump.
    getter? stay_on_create : Bool

    # Whether the severity showing was DERIVED from the cvss rather than picked. Only the
    # label reads it — an operator who cycles severity by hand after scoring one has made a
    # deliberate override, and the row says which of the two it is looking at.
    getter? severity_from_cvss : Bool = false
    property on_open_calc : Proc(Nil)?

    # Writes the flows this issue is about and returns their ids, the primary one first; empty
    # when the write did not commit. For a source whose results are not History rows
    # (Authorize, a Fuzzer result), which records them only once the issue is really filed.
    property on_evidence : Proc(Array(Int64))?
    getter? evidence_recorded : Bool = false

    # Run `on_evidence` once and attach what it wrote: a retry after a failed issue insert must
    # not write the same flows again. False when they could not be written.
    def record_evidence : Bool
      return true unless record = @on_evidence
      ids = record.call
      return false if ids.empty?
      @on_evidence = nil
      @evidence_recorded = true
      @flow_id = ids.first
      @extra_flow_ids.concat(ids[1..])
      true
    end

    def initialize(@issue_title : String = "", @host : String? = nil, @flow_id : Int64? = nil,
                   @severity : Store::Severity = Store::Severity::Medium,
                   @edit_id : Int64? = nil, @heading : String = "NEW ISSUE",
                   @link_ref : {Store::LinkRefKind, Int64}? = nil,
                   @extra_flow_ids : Array(Int64) = [] of Int64,
                   @notes : String = "",
                   @cvss : String = "",
                   @stay_on_create : Bool = false,
                   @snapshots : Array(Evidence::Snapshot) = [] of Evidence::Snapshot)
      @cx = @issue_title.size
      @preedit = ""
      @title_start = 0 # first title char the last frame drew (`Screen#input_line`), for clicks
      @sel = ROW_TITLE
      # An EDIT opens on the stored pair. The severity the store holds wins — an operator who
      # overrode it once must not have that overridden back by the mere act of re-opening the
      # form — so this only decides which of the two labels the severity row wears.
      @severity_from_cvss = !@cvss.empty? && Gori::Cvss.severity_for(@cvss) == @severity
      @opened_state = form_state
      @seed_title = @issue_title
      @seed_cvss = @cvss.strip
      @seed_severity = @severity
    end

    # What an EDIT ISSUE save writes: only the fields this form changed from the values it
    # was seeded with, as `Store#update_issue` arguments. `title` is the caller's normalized
    # (stripped, masked) spelling, written only when the operator edited the raw one.
    #
    # The form is seeded once, at open, and stays up while a peer (`gori run issues update`,
    # MCP `update_issue`, a second TUI) may move the same row. Writing all three back used to
    # replace a peer's new severity and vector with the values this card was opened on, under
    # an "issue updated" toast. An untouched field now leaves the stored one alone, so a
    # re-title keeps a peer's re-score. The same rule the notes pane follows (#1980): a field
    # nobody edited here has nothing to persist.
    #
    # A severity DERIVED from a vector scored here travels with that vector even when it equals
    # the seed: the pair is one assessment (Set CVSS writes both for the same reason), and
    # leaving the severity out would pin a new 7.5 High vector to whatever Low a peer set.
    def edit_fields(title : String) : NamedTuple(title: String?, severity: Store::Severity?, cvss: String?, clear_cvss: Bool)
      cvss = @cvss.strip
      cvss_moved = cvss != @seed_cvss
      {
        title:      @issue_title != @seed_title ? title : nil,
        severity:   @severity != @seed_severity || (cvss_moved && @severity_from_cvss) ? @severity : nil,
        cvss:       cvss_moved ? cvss.presence : nil,
        clear_cvss: cvss_moved && cvss.empty?,
      }
    end

    # Whether an EDIT ISSUE save has anything to write.
    def edited? : Bool
      @issue_title != @seed_title || @severity != @seed_severity || @cvss.strip != @seed_cvss
    end

    private def form_state : String
      "#{@issue_title}|#{@cvss}|#{@severity}"
    end

    # --- Overlay contract (see overlay.cr) ---
    def key : OverlayKind
      OverlayKind::IssueNew
    end

    def title : String
      "ISSUE"
    end

    def shortcut_hints : HintRow
      row = HintRow.new
      case @sel
      when ROW_CVSS
        row.enter("Calculator", :essential)
        row.add("Backspace", "Clear", :secondary, compact: "⌫")
        row.tab("Severity")
      else
        row.arrows(@sel == ROW_SEV ? "Severity" : "Cursor", :primary, horizontal: true)
        row.tab(@sel == ROW_SEV ? "Title" : "CVSS")
        row.enter(@edit_id ? "Save" : "Create", :essential)
      end
      row.escape("Cancel")
      row
    end

    # What the calculator applies (and what ⌫ clears, with ""). Deriving severity here rather
    # than on every keystroke is the whole reason the row stopped being a text field: a
    # half-typed vector scores as nothing, so the old per-character derive only ever fired on
    # the last character anyway — and it could never LOWER a severity back once a cleared
    # field stopped parsing. Clearing now clears the derivation with it.
    def set_cvss_value(val : String) : Nil
      @cvss = val.strip
      if s = Gori::Cvss.severity_for(@cvss)
        @severity = s
        @severity_from_cvss = true
      else
        @severity_from_cvss = false
      end
    end

    def handle_key(ev : Termisu::Event::Key) : Symbol
      key = ev.key
      if outcome = discard_key(ev)
        return outcome
      end
      case
      when key.enter?             then return enter
      when key.tab?, key.down?    then move_row(1)
      when key.back_tab?, key.up? then move_row(-1)
      when (act = LineEdit.action(ev)) && @sel != ROW_CVSS # ⌃/⌥←→, Home/End, Delete, ⌥⌫ on the title
        focus_title
        @issue_title, @cx = LineEdit.apply(act, @issue_title, @cx, @title_undo)
      when key.left?  then step(-1)
      when key.right? then step(1)
      when key.backspace?
        if @sel == ROW_CVSS
          set_cvss_value("")
        else
          focus_title
          backspace_title
        end
      else
        # A printable on the cvss row is deliberately inert: the row holds no caret, and
        # jumping focus to the title (what the severity row does) would throw a vector
        # someone started typing into the title of their issue. The row's own `(↵ calc)`
        # label and this form's `hint` both name the key that does work here.
        if (c = LineEdit.typed_char(ev)) && @sel != ROW_CVSS
          focus_title
          insert_title(c)
          set_preedit("")
        end
      end
      :stay
    end

    # ↵ still means "go on" — on the cvss row the next step is the calculator, not the create.
    # That row is the only launcher on the card, so this is the only place the form's ↵
    # resolves to anything but commit.
    private def enter : Symbol
      return :commit unless @sel == ROW_CVSS
      @on_open_calc.try(&.call)
      :stay
    end

    def handle_click(area : Rect, mx : Int32, my : Int32) : Symbol
      box = overlay_box(area)
      return discard_or_ask if box.nil? || !box.contains?(mx, my) # over edits, asks as esc does
      @discard_armed = false
      return :stay if mx == box.x || mx == box.right - 1
      if my == box.y + TITLE_ROW
        focus_title
        # Rebased by the window the last frame drew (0 when the row was not focused).
        @cx = Screen.input_click(@issue_title, @title_start, mx - title_base(box))
        @preedit = ""
      elsif my == box.y + CVSS_ROW
        # The whole row is the button — there is nothing else on it to hit, and a hit box
        # narrower than what was drawn is this file's standing hazard (see the note above
        # the constants).
        focus_cvss
        @on_open_calc.try(&.call)
      elsif my == box.y + SEV_ROW && (lo = sev_back_x(box)) && mx >= lo && mx <= sev_forward_end(box)
        @preedit = ""
        @sel = ROW_SEV
        severity_cycle(mx == lo ? -1 : 1)
      end
      :stay
    end

    def handle_wheel(step : Int32) : Nil
    end

    def step(delta : Int32) : Nil
      case @sel
      when ROW_TITLE then move_title(delta)
      when ROW_CVSS  then nil # no caret on a launcher row
      else                severity_cycle(delta)
      end
    end

    def move_row(delta : Int32) : Nil
      @sel = (@sel + delta) % ROW_COUNT
      @preedit = "" unless @sel == ROW_TITLE
    end

    def severity_cycle(delta : Int32) : Nil
      value = (@severity.value + delta).clamp(0, 4)
      return if value == @severity.value
      @severity = Store::Severity.new(value)
      @severity_from_cvss = false
    end

    def move(d : Int32) : Nil
      move_title(d)
    end

    @title_undo = LineUndo.new

    def insert_title(ch : Char) : Nil
      @issue_title, @cx = LineEdit.insert(ch, @issue_title, @cx, @title_undo)
      @preedit = ""
    end

    def backspace_title : Nil
      return if @cx == 0
      @issue_title, @cx = LineEdit.apply(:backspace, @issue_title, @cx, @title_undo)
    end

    def move_title(d : Int32) : Nil
      @cx = LineEdit.move(@issue_title, @cx, d)
    end

    def set_preedit(text : String) : Nil
      return if @sel == ROW_CVSS # nothing to compose into on a launcher row
      focus_title unless text.empty?
      @preedit = text
    end

    def focus_title : Nil
      @sel = ROW_TITLE
    end

    def focus_cvss : Nil
      @preedit = ""
      @sel = ROW_CVSS
    end

    def overlay_box(area : Rect) : Rect?
      w = {area.w - 4, CARD_W}.min
      return nil if w < 12 || area.h < CARD_H
      area.center(w, CARD_H)
    end

    def render(screen : Screen, area : Rect) : Nil
      box = overlay_box(area)
      return render_too_small(screen, area, "the issue form needs a larger window") unless box
      on_title = @sel == ROW_TITLE
      on_cvss = @sel == ROW_CVSS
      on_sev = @sel == ROW_SEV

      Frame.card(screen, box, @heading, border: Theme.border_focus)
      indicator_y = case @sel
                    when ROW_TITLE then TITLE_ROW
                    when ROW_CVSS  then CVSS_ROW
                    else                SEV_ROW
                    end
      screen.cell(box.x + 1, box.y + indicator_y, '▎', Theme.accent, Theme.panel)

      # Title row
      screen.text(box.x + 2, box.y + TITLE_ROW, title_prefix(box), on_title ? Theme.accent : Theme.muted, Theme.panel)
      tw = box.right - 2 - title_base(box)
      if on_title
        @title_start = screen.input_line(title_base(box), box.y + TITLE_ROW, @issue_title, @cx, @preedit,
          Theme.text_bright, Theme.panel, width: tw)
      else
        @title_start = 0
        screen.text(title_base(box), box.y + TITLE_ROW, @issue_title, Theme.text, Theme.panel, width: {tw, 0}.max)
      end

      render_cvss(screen, box, on_cvss)
      render_severity(screen, box, on_sev)
    end

    private def render_cvss(screen : Screen, box : Rect, focused : Bool) : Nil
      cy = box.y + CVSS_ROW
      right = box.right - 1
      color = focused ? Theme.accent : Theme.muted
      prefix = box.w >= 20 ? CVSS_PREFIX : "cvss "
      vx = screen.text(box.x + 2, cy, prefix, color, Theme.panel)
      # Reserve four cells for a score or "none" before offering the hint.
      hint_x = right - Screen.draw_width(CVSS_HINT) - 1
      if hint_x >= vx + 5
        screen.text(hint_x, cy, CVSS_HINT, color, Theme.panel)
        right = hint_x - 1
      end
      value = @cvss.empty? ? CVSS_EMPTY : @cvss
      screen.text(vx, cy, value, @cvss.empty? ? Theme.muted : severity_color(@severity), Theme.panel, width: right - vx)
    end

    private def render_severity(screen : Screen, box : Rect, on_sev : Bool) : Nil
      prefix, label = severity_parts(box)
      sx = screen.text(box.x + 2, box.y + SEV_ROW, prefix, on_sev ? Theme.accent : Theme.muted, Theme.panel)
      sx = screen.text(sx, box.y + SEV_ROW, label, severity_color(@severity), Theme.panel, Attribute::Bold)
      # The severity row is where the qualitative reading lives, so the SCORE that produced it
      # is named here rather than crowding the vector off its own row one line up.
      suffix = if on_sev
                 SEV_SUFFIX
               elsif severity_from_cvss? && (score = Gori::Cvss.score_for(@cvss))
                 " ›  (cvss #{sprintf("%.1f", score)})"
               else
                 SEV_SUFFIX_BLUR
               end
      # Never let a clipped hint turn the forward button into an ellipsis.
      room = box.right - 1 - sx
      screen.text(sx, box.y + SEV_ROW, room < 3 ? " ›" : suffix, Theme.muted, Theme.panel, width: room)
    end

    private def title_prefix(box : Rect) : String
      box.w < 16 ? "› " : TITLE_PREFIX
    end

    private def title_base(box : Rect) : Int32
      box.x + 2 + Screen.draw_width(title_prefix(box))
    end

    # Reserve both arrows even on the smallest card. Use a stable breakpoint
    # so changing severity never moves the back button under the pointer.
    private def severity_parts(box : Rect) : {String, String}
      box.w < 24 ? {"‹ ", severity_badge(@severity)} : {SEV_PREFIX, @severity.label.upcase}
    end

    private def sev_back_x(box : Rect) : Int32
      prefix, _ = severity_parts(box)
      box.x + Screen.draw_width(prefix) # prefix always ends in "‹ "
    end

    private def sev_forward_end(box : Rect) : Int32
      prefix, label = severity_parts(box)
      box.x + 2 + Screen.draw_width(prefix) + Screen.draw_width(label) + 1
    end
  end
end
