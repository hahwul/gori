require "./palette"
require "./layout"
require "./tab_controller"
require "./confirm_dialog"
require "./history_view"
require "./fmt"
require "./viewport"
require "../url"

module Gori::Tui
  # A private screen owns BOTH input and the whole frame. An overlay on top
  # of ordinary content would leave prompts, toasts and the status bar live.
  class PrivacyMode
    private enum Panel
      History
      Palette
      Configure
    end

    private enum Question
      Restore
      Reveal
      Reset
      Disable
    end

    COMMANDS = %w[privacy.toggle privacy.configure privacy.reset]
    private NAMES    = Settings::PRIVACY_FIELDS
    # Expand this list only for summaries that never render arbitrary text.
    private AUTO_SHOW = Settings::DEFAULT_PRIVACY_FIELDS + %w[headers body notifications]
    private METHODS   = %w[GET POST PUT DELETE PATCH HEAD OPTIONS CONNECT TRACE]
    # TYPE uses History's short labels, but only for recognised media types.
    # A service can put arbitrary text in the subtype as well as the parameters.
    private MEDIA_TYPES = %w[
      application/json application/problem+json application/ld+json application/xml
      application/javascript application/x-javascript application/pdf application/zip
      application/octet-stream application/x-www-form-urlencoded application/grpc
      application/wasm multipart/form-data text/html text/plain text/xml text/css
      text/csv text/javascript text/event-stream image/png image/jpeg image/gif
      image/webp image/svg+xml image/avif image/x-icon font/woff font/woff2
      audio/mpeg video/mp4
    ].to_set

    getter? enabled = false
    getter? save_failed = false
    @panel = Panel::History
    @dialog : ConfirmDialog?
    @dialog_visible = false
    @visible = [] of String
    @draft = [] of String
    @question = Question::Disable
    @cursor = 0
    @field_scroll = 0
    @history_hints : HintRow = HintRow.new.tap do |row|
      row.add("↑↓", "Move")
      row.add("Ctrl+P", "Privacy commands", :essential, compact: "^P", compact_action: "Privacy")
    end
    @aliases = {} of String => String
    @status_labels = {} of Int32 => String
    @body_key : Tuple(Int64, Int64, Int64?)?
    @body_size : Int64?

    def initialize(registry : Verb::Registry, @history : Bool)
      rows = COMMANDS.map { |id| registry[id] }
      # Keep search, pane headings and undo independent of the normal palette.
      @palette = PaletteState.new(registry)
      @source = PaletteState::Sample.new([] of Verb::Definition, rows, rows)
    end

    def finished? : Bool
      !@enabled && @panel.history? && @dialog.nil?
    end

    def toggle : Nil
      @panel = Panel::History
      if @enabled
        @question = Question::Disable
        @dialog = ConfirmDialog.new("LEAVE PRIVACY MODE?", "Stop sharing first. The regular screen may show private data.", confirm_label: "reveal")
      else
        @enabled = true
        @draft = Settings.privacy_fields.dup
        @visible = AUTO_SHOW & @draft
        confirm_fields(Question::Restore) unless (@draft - @visible).empty?
      end
    end

    # Before sharing, edits apply to the saved checklist. During sharing,
    # previously declined fields must still count as additions.
    private def current_fields : Array(String)
      @enabled ? @visible : Settings.privacy_fields
    end

    def configure : Nil
      @draft = current_fields.dup
      @panel = Panel::Configure
      @cursor = @field_scroll = 0
    end

    def reset : Nil
      @panel = Panel::History
      @draft = Settings::DEFAULT_PRIVACY_FIELDS.dup
      confirm_fields(Question::Reset)
    end

    private def confirm_fields(question : Question) : Nil
      @question = question
      added = @draft - current_fields
      message = added.empty? ? "Restore the default visible fields?" : "Show #{added.map { |f| NAMES[f] }.join(", ")}? These fields may contain private data."
      heading = case question
                when .restore? then "SHOW SAVED FIELDS?"
                when .reset?   then "RESET PRIVACY FIELDS?"
                else                "SHOW MORE FIELDS?"
                end
      @dialog = ConfirmDialog.new(heading, message, confirm_label: question.reset? ? "reset" : "show")
    end

    private def save_fields(fields : Array(String)) : Nil
      saved = NAMES.keys.select { |key| fields.includes?(key) }
      @visible = saved.dup if @enabled
      Settings.privacy_fields = saved
      @save_failed = !Settings.save
    end

    private def apply_fields : Nil
      save_fields(@draft)
      @panel = Panel::History
    end

    private def answer(result : Symbol) : Nil
      return if result == :stay
      @dialog = nil
      unless result == :commit
        # Enter applied the reductions even when the same edit asked to
        # show more. Declining additions must never bring a hidden field back.
        if @question.reveal? && !(current_fields - @draft).empty?
          save_fields(current_fields & @draft)
        end
        return
      end
      case @question
      in .disable?         then @enabled = false
      in .restore?         then @visible = @draft.dup
      in .reset?, .reveal? then apply_fields
      end
    end

    # Only the three registered privacy commands can leave this input layer.
    def handle_key(ev : Termisu::Event::Key, area : Rect?, history : HistoryView) : Verb::Definition?
      key = ev.key
      if dialog = @dialog
        answer(dialog.handle_key(ev)) if dialog.accepts_key?(ev, @dialog_visible ? area : nil)
      elsif ev.ctrl? && key.lower_p?
        @panel = Panel::Palette
        @palette.reset(@source)
      elsif @panel.palette?
        return palette_key(ev)
      elsif @panel.configure?
        configure_key(ev)
      else
        history_key(ev, history)
      end
      nil
    end

    private def history_key(ev : Termisu::Event::Key, history : HistoryView) : Nil
      key = ev.key
      unless @history
        @history = true if LineEdit.typed_char(ev).try(&.downcase) == 'h'
        return
      end
      history.move_list(key.up? ? -1 : 1) if key.up? || key.down?
    end

    private def palette_key(ev : Termisu::Event::Key) : Verb::Definition?
      key = ev.key
      if key.escape?
        @panel = Panel::History
      elsif key.enter?
        return @palette.selected_verb
      elsif key.backspace?
        @palette.backspace(@source)
      elsif !@palette.edit(ev, @source) && (char = LineEdit.typed_char(ev))
        @palette.append(char, @source) if @palette.query.bytesize < 64 && (char.ascii_letter? || char == ' ' || char == ':')
      end
      nil
    end

    private def configure_key(ev : Termisu::Event::Key) : Nil
      key = ev.key
      if key.escape?
        @panel = Panel::History
      elsif key.up? || key.down?
        @cursor = (@cursor + (key.up? ? -1 : 1)).clamp(0, NAMES.size - 1)
      elsif key.space? && !ev.ctrl? && !ev.alt?
        name = NAMES.keys[@cursor]
        @draft << name unless @draft.delete(name)
      elsif key.enter?
        if (@draft - current_fields).empty?
          apply_fields
        else
          confirm_fields(Question::Reveal)
        end
      end
    end

    # The first and last rows belong to privacy, including during a prompt.
    def self.area(w : Int32, h : Int32) : Rect
      Rect.new(0, 1, w, {h - 2, 0}.max)
    end

    def render(screen : Screen, history : HistoryView, project : String, unread : Int32, store : Store?, failed : Bool = false, body_focused : Bool = false) : Nil
      @dialog_visible = false
      w, h = screen.width, screen.height
      screen.fill(Rect.new(0, 0, w, h), Theme.bg)
      return if {w, h}.min < 1
      if !failed && @history && @panel.history? && !@dialog && @enabled && Layout.usable?(w, h)
        draw_history(screen, Layout.compute(w, h), history, project, unread, store, body_focused)
        return
      end
      banner = @enabled ? " PRIVACY ON" : " PRIVACY SETTINGS"
      screen.fill(Rect.new(0, 0, w, 1), Theme.accent_bg)
      screen.text(0, 0, banner, Theme.accent, Theme.accent_bg, width: w)
      return unless Layout.usable?(w, h)
      area = PrivacyMode.area(w, h)
      if failed
        screen.text(1, 2, "View hidden. Press a key to retry.", Theme.muted, width: w - 2)
        return
      end
      draw_prompt(screen, area)
    end

    private def draw_prompt(screen : Screen, area : Rect) : Nil
      if dialog = @dialog
        dialog.render(screen, area)
        @dialog_visible = true
        hint = "Esc Cancel"
      elsif @panel.palette?
        @palette.render(screen, area)
        hint = "Enter Choose   Esc Back"
      elsif @panel.configure?
        draw_fields(screen, area)
        hint = "↑↓ Move  Space Toggle  Enter Apply  Esc Back"
      else
        screen.text(1, 2, "This view is hidden in Privacy Mode.", Theme.muted, width: area.w - 2)
        hint = "H Protected History   ^P Privacy commands"
      end
      hint = "Fields not saved   ^P Privacy commands" if @save_failed && @panel.history? && !@dialog
      screen.text(1, area.bottom, hint, Theme.muted, width: area.w - 2)
    end

    private def draw_fields(screen : Screen, area : Rect) : Nil
      w = {area.w, 52}.min
      h = {area.h, NAMES.size + 2}.min
      box = Rect.new((area.w - w) // 2, area.y + (area.h - h) // 2, w, h)
      title = "VISIBLE FIELDS"
      Frame.card(screen, box, title, border: Theme.border_focus)
      Frame.border_meta(screen, box, title, "#{@cursor + 1}/#{NAMES.size}")
      @field_scroll = Viewport.scroll_to_show(@cursor, @field_scroll, h - 2, NAMES.size)
      NAMES.each_with_index do |(key, label), i|
        next if i < @field_scroll
        break if i >= @field_scroll + h - 2
        y = box.y + 1 + i - @field_scroll
        bg = Frame.row_band(screen, box, y, i == @cursor, prefilled: true)
        check = @draft.includes?(key) ? "[x]" : "[ ]"
        screen.text(box.x + 3, y, "#{check} #{label}", Theme.text_bright, bg, width: w - 5)
      end
    end

    private def show?(name : String) : Bool
      @visible.includes?(name)
    end

    # Use the ordinary shell's layout, tab labels and frame. Never forward
    # project-specific chips, custom status output or live notices to Chrome.
    private def draw_history(screen : Screen, layout : Layout, history : HistoryView, project : String,
                             unread : Int32, store : Store?, focused : Bool) : Nil
      draw_topbar(screen, layout.topbar, project, unread)
      tabs, _, slots = Chrome.split_tabs(Settings.tab_prefs, force: :history)
      Chrome.render_menu(screen, layout.menu, active_tab: :history, divider: layout.rule,
        focused: !focused, tabs: tabs, numbered: Settings.tab_numbers?, slots: slots)
      BodyChrome.framed(screen, layout.body, focused) do |inner|
        unless inner.empty?
          draw_list_bar(screen, inner, history, store)
          history.render_masked_list(screen, inner, focused, self)
        end
      end
      Chrome.render_status(screen, layout.status, focus: "READ ONLY",
        hints: @save_failed ? "Fields not saved   ^P Privacy commands" : @history_hints)
    end

    private def draw_topbar(screen : Screen, rect : Rect, project : String, unread : Int32) : Nil
      x = Chrome.render_wordmark(screen, rect.x + 1, rect.y)
      x = screen.text(x, rect.y, " · ", Theme.muted)
      badge = "● PRIVACY ON"
      right = rect.right - 1 - Screen.draw_width(badge)
      screen.text(right, rect.y, badge, Theme.green, Theme.bg, Attribute::Bold)
      if show?("notifications")
        label = "#{unread} unread"
        right -= label.size + 3
        screen.text(right, rect.y, label, Theme.muted) if right > x
      end
      name = show?("project_name") ? single_line(project) : "••••••"
      screen.text(x, rect.y, name, Theme.muted, width: right - x - 1) if right > x + 1
    end

    private def draw_list_bar(screen : Screen, rect : Rect, history : HistoryView, store : Store?) : Nil
      follow = history.follow? ? "⌁follow" : "follow:off"
      right = rect.right - 1 - Screen.draw_width(follow)
      screen.text(right, rect.y, follow, history.follow? ? Theme.accent : Theme.muted)
      label = "History"
      if (show?("headers") || show?("body")) && (row = history.selected_row)
        label = summary(row, store)
      end
      screen.text(rect.x + 1, rect.y, label, Theme.muted, width: right - rect.x - 2)
    end

    # HistoryView hands us only the visible rectangle and built-in column
    # positions. Colours, like text, come strictly from the approved values.
    def draw_rows(screen : Screen, history : HistoryView, body : Rect, scroll : Int32, focused : Bool, cols) : Nil
      return if body.empty?
      rows = history.rows
      if rows.empty?
        screen.text(body.x + 1, body.y, "No rows", Theme.muted, width: body.w - 1)
        return
      end
      body.h.times do |i|
        break unless row = rows[scroll + i]?
        selected = history.selected == scroll + i
        y = body.y + i
        bg = selected ? (focused ? Theme.accent_bg : Theme.selection_dim) : Theme.bg
        if selected
          screen.fill(Rect.new(body.x, y, body.w, 1), bg)
          screen.cell(body.x, y, '▎', Theme.accent, bg)
        end
        draw_row(screen, y, row, history, cols, selected ? Theme.text_bright : Theme.text, bg)
      end
      Frame.scroll_gauge(screen, body, rows.size, scroll, focused)
    end

    # The mask is a fixed run of one-column cells. Re-fitting it as
    # arbitrary Unicode text in every hidden column dominates a redraw.
    private def draw_cell(screen : Screen, x : Int32, y : Int32, width : Int32, label : String?,
                          bg : Color, fg : Color = Theme.muted) : Nil
      if label
        screen.text(x, y, label, fg, bg, width: width)
      else
        screen.hline(x, y, {3, width}.min, '•', Theme.muted, bg)
      end
    end

    private def draw_row(screen : Screen, y : Int32, row : Store::FlowRow, history : HistoryView, cols,
                         fg : Color, bg : Color) : Nil
      muted = Theme.muted
      if show?("time")
        time = history.fmt_time_memo(row.created_at, cols[:short_time], cols[:now])
        screen.text(cols[:time], y, time, muted, bg, width: cols[:method] - cols[:time] - 1)
      else
        "••:••:••".each_char_with_index { |c, i| screen.cell(cols[:time] + i, y, c, muted, bg) }
      end
      method = row.method if show?("method") && METHODS.includes?(row.method)
      draw_cell(screen, cols[:method], y, 8, method, bg, method ? Theme.method_color(method) : muted)
      draw_label(screen, cols[:proto], y, bg, "protocol") { history.protocol_cell(row) }
      if cols[:host_w] > 0
        draw_cell(screen, cols[:host], y, cols[:host_w], host_cell(row.host), bg, fg)
      end
      if cols[:path_w] > 0
        draw_cell(screen, cols[:path], y, cols[:path_w], path_cell(row.target), bg, fg)
      end
      if x = cols[:status]
        code = row.status
        if show?("status") && code && (100..599).includes?(code)
          label = @status_labels[code] ||= code.to_s
          draw_cell(screen, x, y, 3, label, bg, Theme.status_color(code))
        else
          draw_cell(screen, x, y, 3, nil, bg)
        end
      end
      draw_metadata(screen, y, row, history, cols, bg)
    end

    private def draw_label(screen : Screen, x : Int32, y : Int32, bg : Color, field : String, & : -> {String, Color}) : Nil
      if show?(field)
        label, color = yield
        draw_cell(screen, x, y, 5, label, bg, color)
      else
        draw_cell(screen, x, y, 5, nil, bg)
      end
    end

    private def draw_metadata(screen : Screen, y : Int32, row : Store::FlowRow, history : HistoryView, cols,
                              bg : Color) : Nil
      if x = cols[:src]
        draw_label(screen, x, y, bg, "source") { history.source_cell(row) }
      end
      if x = cols[:type]
        label = history.fmt_mime_memo(media_type(row)) if show?("type")
        draw_cell(screen, x, y, 6, label, bg)
      end
      if x = cols[:size]
        size = history.fmt_size(row.response_size) if show?("response_size")
        draw_cell(screen, x, y, 6, size, bg)
      end
      if x = cols[:duration]
        duration = history.fmt_dur(row.duration_us) if show?("duration")
        draw_cell(screen, x, y, 6, duration, bg)
      end
    end

    private def host_cell(host : String) : String
      return "—" if host.empty? || host.bytesize > 255
      # An imported host can itself contain a URL, credentials or a query.
      # Permission to show a hostname never grants permission to show those.
      if show?("host")
        return "—" unless Gori::Url.plain_host?(host) && host.each_char.all? { |c| c.alphanumeric? || c.in?('.', '-', '_', ':', '[', ']') }
        return host
      end
      @aliases[host]? || begin
        # Keep assignments stable even if live rows roll out of History.
        return "—" if @aliases.size >= HistoryView::MAX_ROWS
        @aliases[host] = "host-#{(@aliases.size + 1).to_s.rjust(2, '0')}"
      end
    end

    # Only origin-form targets have a path we can separate without guessing.
    private def origin_target?(target : String) : Bool
      target.bytesize <= 8192 && target.starts_with?('/') && !target.starts_with?("//") &&
        !target.includes?('\\') && Proxy::Codec::Http1.request_token_safe?(target)
    end

    private def path_cell(target : String) : String?
      return nil unless show?("path") || show?("query_string")
      return "—" unless origin_target?(target)
      stop = target.byte_index('#') || target.bytesize
      split = {target.byte_index('?') || stop, stop}.min
      shown = show?("path") ? single_line(target, 0, split) : "—"
      shown += single_line(target, split, stop - split) if show?("query_string") && split < stop
      shown
    end

    private def single_line(value : String, start = 0, length = value.bytesize) : String
      value.byte_slice(start, {length, 512}.min).scrub.gsub { |c| c.control? ? ' ' : c }
    end

    private def media_type(row : Store::FlowRow) : String?
      value = row.content_type
      return nil if !value || value.empty?
      return value if value.bytesize <= 64 && MEDIA_TYPES.includes?(value)
      # Keep work bounded even on malformed imports and never recognise a
      # truncated prefix as a complete MIME type.
      size = value.byte_slice(0, 128).byte_index(';') || value.bytesize
      return "other" if size > 128
      name = value.byte_slice(0, size)
      return "other" unless name.ascii_only?
      type = name.strip.downcase
      MEDIA_TYPES.includes?(type) ? type : "other"
    end

    private def summary(row : Store::FlowRow, store : Store?) : String
      parts = [] of String
      parts << "Type: #{media_type(row) || "other"}" if show?("headers")
      if show?("body") && store
        key = {row.id, row.created_at, row.response_size}
        if @body_key != key
          @body_size = store.stored_response_body_size(row.id, row.created_at)
          @body_key = key
        end
        parts << "Stored body: #{Fmt.size(@body_size)}"
      end
      parts.join("   ")
    end
  end
end
