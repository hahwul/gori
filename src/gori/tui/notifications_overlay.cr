require "./screen"
require "./empty_guidance"
require "./theme"
require "./fmt"
require "./frame"
require "./overlay"
require "./notifications"
require "../plural"

module Gori::Tui
  # The notification center: a centered overlay listing recent notifications (newest
  # first). Pure state (the anchored cursor) + render; the injected closures run a note's
  # `goto` and the palette hop. Reads the live store, so a note pushed by a drain while the
  # center is open appears at once.
  #
  # NOT the same surface as the Project tab's ACTIVITY pane (#864), and the distinction is the
  # whole layering: `[event log] --(promotion policy)--> [notification ring]`. This ring is the
  # SPARSE interrupt channel — a hundred entries, in memory, thrown away with the project, and
  # only what was worth breaking into the operator's attention for. Activity is the FULL
  # durable log (50k rows in the project db, every agent tool call and every quiet failure), a
  # query with a filter bar rather than a queue. Their cardinalities differ by orders of
  # magnitude, so they must not be merged: nothing is promoted out of the ring into the pane,
  # and the pane pushes nothing into the ring.
  #
  #   ▎ ✓ Miner: 3 params found on GET /api/x          3s
  #     ⚠ Repeater: upstream timeout                      5m
  #
  # Migrated onto the polymorphic Overlay seam (see overlay.cr). `c` clears the store
  # this overlay was handed, so it stays a plain key case; the two actions that belong
  # to the SHELL (jump to a note's result, hop to the palette) are injected closures.
  class NotificationsOverlay < Overlay
    private alias Entries = Notifications::NewestFirst | Array(Jobs::Job)

    # ^P leaves the center for the command palette. Injected because raising another
    # modal is the shell's job — and it must close this one FIRST, or the shell's own
    # close would land on top of the palette. See Runner#open_notifications.
    property on_palette : Proc(Nil)?

    # The id of the note the cursor is anchored to (see index_in). nil when the store is
    # empty, or when the cursor has never landed on a note.
    @anchor : Int32?

    enum Page
      All
      Alerts
      Jobs
    end

    # Row IDs are page-specific. The read cutoff always belongs to the ring,
    # even when a job card temporarily replaces the list.
    record Position, id : Int32, page : Page, read_through : Int32

    getter page : Page

    def initialize(@store : Notifications, @jobs : Jobs? = nil, @page = Page::All,
                   read_through : Int32? = nil)
      @read_through = read_through || @store.latest_id
      @selected = 0
      # Seeded at open — the Runner builds a fresh overlay per open_notifications, so this
      # IS the open — which covers the cursor the operator never moved. `latest` is the
      # newest note, i.e. row 0 of the newest-first list, and is O(1) where `all` reverses
      # the whole ring.
      @anchor = @page.all? ? @store.latest.try(&.id) : entries.first?.try(&.id)
    end

    def position(note : Notifications::Note) : Position
      Position.new(note.id, @page, @read_through)
    end

    def finish_reading : Nil
      @store.mark_read_through(@read_through)
      @store.release_alerts
    end

    # Put the cursor back on ONE note by id, rather than on the newest (#1090). The detail
    # card hands the operator back here when it closes, and "back" has to mean the row they
    # were reading: a fresh overlay anchors to `latest`, which is a different note whenever
    # anything drained while the card was up. A no-op when that note has aged out of the
    # ring: the cursor then stays wherever it already was, which is the same choice
    # `index_in` makes when an anchor stops resolving. Writing the id in regardless would be
    # worse than a no-op — @selected is a ROW NUMBER, and re-seeding it from a list the note
    # has left points it at whichever note has since taken that row.
    def anchor_to(id : Int32) : Nil
      i = case @page
          when .alerts? then @store.newest_alerts.index_of_id(id)
          when .jobs?   then job_entries.index { |job| job.id == id }
          else               all_index(id)
          end
      return unless i
      @anchor = id
      @selected = i
    end

    def reset : Nil
      @selected = 0
      @anchor = entries.first?.try(&.id)
    end

    def entry_count : Int32
      case @page
      when .alerts? then @store.alert_count
      when .jobs?   then @jobs.try(&.size) || 0
      else               @store.size
      end
    end

    def notes : Array(Notifications::Note)
      return @store.alerts if @page.alerts?
      list = entries
      list.is_a?(Array(Jobs::Job)) ? list.map { |job| as_note(job) } : @store.all
    end

    # Keep the live order and cursor IDs. A job needs a full notification
    # only when the caller requests a selection or a snapshot.
    private def job_entries : Array(Jobs::Job)
      @jobs.try(&.overview) || [] of Jobs::Job
    end

    private def entries : Entries
      case @page
      when .alerts? then @store.newest_alerts
      when .jobs?   then job_entries
      else               @store.newest_first
      end
    end

    # A snapshot for the existing wrapped detail reader, never pushed to the
    # unread ring, linked to an action, or persisted as a second event.
    private def as_note(job : Jobs::Job) : Notifications::Note
      detail = with_detail(job.label, job.note)
      Notifications::Note.new(job.id, job_level(job), job.status_line, source: "jobs",
        detail: detail, created_at: job.started_at)
    end

    private def job_level(job : Jobs::Job) : Symbol
      case job.state
      when :error   then :error
      when :done    then :success
      when :stopped then :warn
      else               :info
      end
    end

    private record Row, level : Symbol, message : String, created_at : Time::Instant,
      unread : Bool, agent : Bool, marker : String

    # Every job opens a card. Leave its potentially long detail for the
    # reader and pass only the visible fields to the painter.
    private def row_data(job : Jobs::Job) : Row
      Row.new(job_level(job), job.status_line, job.started_at, unread: false, agent: false, marker: "›")
    end

    private def row_data(note : Notifications::Note) : Row
      marker = note.question_open? ? "?" : (note.opens_card? ? "›" : "")
      Row.new(note.level, note.message, note.created_at, !note.read, note.agent?, marker)
    end

    private def with_detail(line : String, detail : String?) : String
      detail ? "#{line}\n#{detail}" : line
    end

    private def toggle_page(page : Page) : Nil
      @page = @page == page ? Page::All : page
      reset
    end

    # Where the cursor sits in `list`. The overlay holds no snapshot on purpose — `entries`
    # re-derives the live store on every call, so a drain's note appears at once — and
    # pushes PREPEND (Notifications#all is `@notes.reverse`). A bare Int32 cursor therefore
    # slides onto the neighbour the moment any background completion lands: a Probe issue,
    # an OAST callback, a fuzz/miner/discover Done. The operator arrows to a note, reads the
    # frame, presses ↵ — and run_goto jumps somewhere they never selected.
    #
    # OastController#drain_events guards the identical shape by capturing {session_id, uid}
    # before its inserts and re-anchoring @cb_sel after ("a bare `@cb_sel` would silently
    # slide onto a neighbor"). A Note's `id` is that stable key here: monotonic, and `clear`
    # does not reset the counter, so an id is never recycled onto a different note.
    #
    # @selected is a hint when the same id still occupies that row. It also gives
    # us a fallback to clamp when the anchor no longer resolves — the
    # note aged out of the ring, or the store was cleared under us. OAST's re-anchor is a
    # no-op in exactly that case and for the same reason: leaving the cursor near where it
    # was beats snapping to the top of a list the operator never touched.
    private def index_in(list : Entries) : Int32
      @page.all? ? all_selected : filtered_index(list)
    end

    private def filtered_index(list) : Int32
      return 0 if list.empty?
      if a = @anchor
        # Only newer alerts can precede a surviving alert. Jobs can
        # reorder in both directions as their status changes.
        if list.is_a?(Notifications::NewestFirst)
          i = list.index(@selected) { |entry| entry.id == a }
        else
          return @selected if list[@selected]?.try(&.id) == a
          i = list.index { |entry| entry.id == a }
        end
        return i if i
      end
      @selected.clamp(0, list.size - 1)
    end

    private def all_selected : Int32
      if id = @anchor
        if i = all_index(id)
          return i
        end
      end
      @selected.clamp(0, {@store.size - 1, 0}.max)
    end

    # Only the unfiltered ring has consecutive ids. Returning from
    # a card there needs just the newest id and the retention window.
    private def all_index(id : Int32) : Int32?
      return unless id.positive?
      index = @store.latest_id - id
      index if 0 <= index < @store.size
    end

    # --- Overlay contract (see overlay.cr) ---
    def key : OverlayKind
      OverlayKind::Notifications
    end

    def title : String
      case @page
      when .alerts? then "WARNINGS & ERRORS"
      when .jobs?   then "BACKGROUND JOBS"
      else               "NOTIFICATIONS"
      end
    end

    # Linked summaries use Enter for Activity. Show the separate shortcut when
    # Enter already opens a question, detail card or result.
    def shortcut_hints : HintRow
      row = HintRow.new
      if flash = @flash
        row.feedback(flash)
      end
      if note = selected_note
        row.arrows("Select", :primary)
        row.enter(note.opens_activity? ? "Activity" : "Open", :essential)
        row.add("a", "Activity", :primary) if note.event_id && !note.opens_activity?
        row.add("v/Space", "Detail", compact: "v") unless @page.jobs?
        row.add("y", "Copy", :secondary)
        row.add("c", "Clear", :secondary) if @page.all?
      end
      row.add("e", @page.alerts? ? "All" : "Alerts", :primary)
      row.add("j", @page.jobs? ? "All" : "Jobs", :primary) if @jobs
      row.add("Esc", "Close", :exit)
      row
    end

    # Copy and jump feedback shown in the card until the next key.
    setter flash : String? = nil

    # True when `v` / `Space` asked to open the full detail card regardless of `goto`.
    getter? inspect_requested : Bool = false
    getter? activity_requested : Bool = false

    # Formerly Runner#handle_notifications_key. ↵ commits (the open-site's closure jumps
    # to the selected note's result); `v`/Space opens the full wrapped detail card even on
    # `goto` notes whose message clipped inside the 60-col card; `c` empties the store in place.
    # Nothing here takes text, and a pasted `c` wiped every notification: no paste at all.
    def takes_pasted?(ev : Termisu::Event::Key) : Bool
      false
    end

    def handle_key(ev : Termisu::Event::Key) : Symbol
      k = ev.key
      @flash = nil
      @inspect_requested = false
      @activity_requested = false
      if ev.ctrl? && k.lower_p?
        @on_palette.try(&.call)
      elsif k.escape?
        return :cancel
      elsif nav_key(ev)
        # ↑/↓, PgUp/PgDn/Home/End
      elsif k.enter?
        return open_selected
      else
        return handle_action_key(ev)
      end
      :stay
    end

    private def handle_action_key(ev : Termisu::Event::Key) : Symbol
      return :stay if ev.ctrl? || ev.alt?
      c = ev.char
      if c == 'v' || ev.key.space?
        @inspect_requested = true
        return :commit
      elsif c == 'a'
        return open_selected(activity: true)
      elsif c == 'y'
        copy_selected
      elsif c == 'e'
        toggle_page(Page::Alerts)
      elsif c == 'j' && @jobs
        toggle_page(Page::Jobs)
      elsif c == 'c' && @page.all?
        # Guarded on `!ctrl? && !alt?` above so ^C (which reports 'c') never wipes the store.
        @store.clear
        reset
      end
      :stay
    end

    # Enter and a click share the default action. Only an explicit Activity
    # request can take precedence over a detail card, question or result.
    private def open_selected(*, activity : Bool = false) : Symbol
      return :stay unless note = selected_note
      return :stay if activity && !note.event_id
      @inspect_requested = false
      @activity_requested = activity || note.opens_activity?
      :commit
    end

    # A click on a row selects it and opens it (same as ↵); a click elsewhere inside the
    # card does nothing; a click outside dismisses. Mirrors Runner#click_notifications.
    def handle_click(area : Rect, mx : Int32, my : Int32) : Symbol
      box = overlay_box(area)
      return :cancel if box.nil? || !box.contains?(mx, my)
      # The gauge on the card's right hairline, before `row_at` — which has no `mx` bound.
      # Selects without committing: a scrollbar drag is navigation, not "open this one".
      if row = gauge_row_at(box, mx, my)
        set_selected(row)
        return :stay
      end
      if idx = row_at(box, mx, my)
        set_selected(idx)
        return open_selected
      end
      :stay
    end

    # Both movers re-anchor: the cursor lands on a note, and it is that note the overlay
    # holds onto until the operator moves again.
    def move(d : Int32) : Nil
      case @page
      when .alerts? then move_in(@store.newest_alerts, d)
      when .jobs?   then move_in(job_entries, d)
      else               select_row(@store.newest_first, all_selected + d)
      end
    end

    private def move_in(list, d : Int32) : Nil
      select_row(list, filtered_index(list) + d)
    end

    def set_selected(idx : Int32) : Nil
      case @page
      when .alerts? then select_row(@store.newest_alerts, idx)
      when .jobs?   then select_row(job_entries, idx)
      else               select_row(@store.newest_first, idx)
      end
    end

    private def select_row(list, idx : Int32) : Nil
      @selected = idx.clamp(0, {list.size - 1, 0}.max)
      @anchor = list[@selected]?.try(&.id)
    end

    # ↑/↓ and the four page keys (`Overlay#page_key`) as one arm of `handle_key`.
    private def nav_key(ev : Termisu::Event::Key) : Bool
      key = ev.key
      if key.up?
        move(-1)
      elsif key.down?
        move(1)
      else
        return page_key(ev)
      end
      true
    end

    private def copy_selected : Nil
      unless note = selected_note
        @flash = "nothing to copy"
        return
      end
      text = @page.jobs? ? with_detail(note.message, note.detail) : note.message
      written = Clipboard.copy(text)
      @flash = "copied #{written}b#{Clipboard.note(written, text)}"
    end

    def selected_note : Notifications::Note?
      return @store.newest_first[all_selected]? if @page.all?
      if @page.alerts?
        alerts = @store.newest_alerts
        return alerts[filtered_index(alerts)]?
      end
      if id = @anchor
        if job = @jobs.try(&.find(id))
          return as_note(job)
        end
        # A pruned job still falls back to the nearest remaining row.
      end
      list = @jobs.try(&.overview) || return
      list[filtered_index(list)]?.try { |remaining| as_note(remaining) }
    end

    private def empty_guidance : EmptyGuidance
      case @page
      when .alerts?
        EmptyGuidance.new("No warnings or errors", "Only alerts appear here.", "All notifications", Shortcut.new("e", "e"))
      when .jobs?
        EmptyGuidance.new("No recent jobs", "Background jobs appear here.", "All notifications", Shortcut.new("j", "j"))
      else
        EmptyGuidance.new("No notifications yet", "New messages appear here.", "Close", Shortcut.new("Esc", "esc"))
      end
    end

    # The read boundary occupies one display row, never a selectable note.
    # Rendering, pointer hits and the scroll gauge all use this same mapping.
    private struct Rows
      getter unread : Int32
      getter size : Int32

      def self.for_entries(list : Entries) : Rows
        unread = list.is_a?(Array(Jobs::Job)) ? 0 : list.leading_unread
        new(list.size, unread)
      end

      def initialize(count : Int32, @unread : Int32)
        @divider = 0 < @unread < count
        @size = count + (@divider ? 1 : 0)
      end

      def start(selected : Int32, capacity : Int32) : Int32
        line = selected + (@divider && selected >= @unread ? 1 : 0)
        {line - capacity + 1, 0}.max
      end

      def index(line : Int32) : Int32?
        return unless 0 <= line < @size
        return line unless @divider
        return if line == @unread
        line > @unread ? line - 1 : line
      end

      # A gauge jump to the separator lands on the first older note.
      def gauge_index(line : Int32) : Int32
        index(line) || @unread
      end

      def box(area : Rect) : Rect?
        area.card?(60, {@size, 6}.max + 3, 28, 6)
      end
    end

    # Jobs have no unread divider. Geometry does not need their order.
    private def layout_rows : Rows
      @page.jobs? ? Rows.new(entry_count, 0) : Rows.for_entries(entries)
    end

    def overlay_box(area : Rect) : Rect?
      layout_rows.box(area)
    end

    def render(screen : Screen, area : Rect) : Nil
      list = entries
      rows = Rows.for_entries(list)
      box = rows.box(area)
      unless box
        Overlay.too_small(screen, area, "notifications need a larger window")
        return
      end
      Frame.card(screen, box, title, border: Theme.border_focus)
      draw_count(screen, box, list.size, rows.unread)
      cap = list_capacity(box)
      @list_last_h = cap
      content = Rect.new(box.x + 1, box.y + 2, box.w - 2, cap)
      if list.empty?
        empty_guidance.render(screen, content, bg: Theme.panel)
        return
      end
      sel = index_in(list)
      start = rows.start(sel, cap)
      {cap, rows.size - start}.min.times do |row|
        y = content.y + row
        if i = rows.index(start + row)
          draw_row(screen, box, list[i], i == sel, y)
        else
          @list_last_h -= 1
          Frame.tee_divider(screen, box, y)
          screen.text(box.x + (box.w - 11) // 2, y, " Last read ", Theme.muted, Theme.panel)
        end
      end
      Frame.scroll_gauge(screen, content, rows.size, start, true, Theme.panel, native_click: true) do |pos|
        set_selected(rows.gauge_index(pos.anchored_row(cap - 1)))
      end
    end

    private def draw_count(screen : Screen, box : Rect, total : Int32, unread : Int32) : Nil
      count = Gori.plural(total, "item")
      if unread > 0
        label = "#{unread} new"
        Frame.border_meta(screen, box, title, "#{label} · #{count}", fg: Theme.focus_gold) ||
          Frame.border_meta(screen, box, title, label, fg: Theme.focus_gold)
      else
        Frame.border_meta(screen, box, title, count)
      end
    end

    private def draw_row(screen : Screen, box : Rect, entry : Notifications::Note | Jobs::Job, sel : Bool, py : Int32) : Nil
      row = row_data(entry)
      unread = row.unread
      marker = row.marker
      bg = Frame.row_band(screen, box, py, sel)
      g, gc = glyph(row.level)
      screen.cell(box.x + 3, py, g, gc, bg)
      screen.cell(box.x + 2, py, '●', Theme.focus_gold, bg) if unread
      bold = unread ? Attribute::Bold : Attribute::None
      fg = sel ? Theme.text_bright : Theme.text
      stamp = Fmt.ago(row.created_at)
      # Agent-originated notes (an MCP co-pilot acting in the loop) get a distinct "ai"
      # tag so the human can see at a glance which entries the AI produced. Other sources
      # already name themselves in the message ("Miner: …", "Probe: …"), so no tag.
      msg_x = box.x + 5
      if row.agent
        tag = "ai"
        screen.text(msg_x, py, tag, Theme.accent, bg, Attribute::Bold)
        msg_x += tag.size + 1
      end
      # A note that carries a long form gets a `›` in front of its age (#1090): ↵ on this row
      # opens a card rather than jumping to a result, and those are different enough that the
      # row has to say which one it is before the operator presses it. The message gives up
      # the two columns it takes, so the marker cannot land on top of the text.
      # An agent's question still waiting on the operator (#1324) wears `?` instead, in the
      # `ask:` chip's colour: ↵ there opens the answer card, not the long form.
      marker_fg = marker == "?" ? Theme.orange : Theme.muted
      tail = stamp.size + 1 + (marker.empty? ? 0 : 2)
      msg_w = {box.right - 1 - msg_x - tail, 1}.max
      screen.text(msg_x, py, row.message, fg, bg, bold, width: msg_w)
      screen.text(box.right - 1 - stamp.size - 2, py, marker, marker_fg, bg) unless marker.empty?
      screen.text(box.right - 1 - stamp.size, py, stamp, Theme.muted, bg)
    end

    # The row a click on the list's scroll gauge asks for. The gauge rides the card's right
    # hairline; the window is derived from the selection, so this answers with a selection.
    def gauge_row_at(box : Rect, mx : Int32, my : Int32) : Int32?
      rows = layout_rows
      line = Frame.scroll_gauge_row(Rect.new(box.x + 1, box.y + 2, box.w - 2, list_capacity(box)),
        rows.size, mx, my)
      rows.gauge_index(line) if line
    end

    # Row index under (mx,my) — inverts render's windowed layout so a click maps to the
    # same row that was drawn.

    def row_at(box : Rect, mx : Int32, my : Int32) : Int32?
      return nil unless box.contains?(mx, my)
      cap = list_capacity(box)
      row = my - (box.y + 2)
      return nil if row < 0 || row >= cap
      list = entries
      rows = Rows.for_entries(list)
      rows.index(rows.start(index_in(list), cap) + row)
    end

    private def list_capacity(box : Rect) : Int32
      {box.bottom - 1 - (box.y + 2), 0}.max
    end

    private def glyph(level : Symbol) : {Char, Color}
      case level
      when :success then {'✓', Theme.green}
      when :warn    then {'⚠', Theme.yellow}
      when :error   then {'✗', Theme.red}
      else               {'·', Theme.muted}
      end
    end

    # Compact relative age: "3s" / "5m" / "2h" / "1d".
  end
end
