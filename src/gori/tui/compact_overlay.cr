require "./screen"
require "./theme"
require "./frame"
require "./fmt"
require "../store"

module Gori::Tui
  # The scope popup shown before a project is compacted from the ProjectPicker.
  # Adaptive checkboxes (one per removable data category, each annotated with the
  # bytes it would free) + a "keep newest flows" cycler + a Compress row. Pure
  # state + rendering, self-contained like ConfirmDialog/SettingsView: the picker
  # drives it (its own `:compress` mode) and reads `plan` on the Compress row.
  #
  # Response bodies + the raw HTTP/2 frame log default ON — the biggest, safest
  # wins that keep every flow's projection intact; the rest are opt-in. The keep
  # cycler is the only option that drops whole flow rows, so it defaults to "all".
  class CompactOverlay
    record Option, key : Symbol, label : String

    OPTIONS = [
      Option.new(:response_bodies, "Response bodies"),
      Option.new(:request_bodies, "Request bodies"),
      Option.new(:h2_frames, "HTTP/2 frame log"),
      Option.new(:ws_messages, "WebSocket messages"),
      Option.new(:fuzz_bodies, "Fuzzer responses"),
    ]

    # nil = keep every flow (no row deletion); the rest cap history to the newest N.
    KEEP_CHOICES = [nil] + Store::CompactPlan::KEEP_CHOICES

    getter project_name : String
    getter stats : Store::CompactStats

    def initialize(@project_name : String, @stats : Store::CompactStats)
      @checked = {
        :response_bodies => true,
        :request_bodies  => false,
        :h2_frames       => true,
        :ws_messages     => false,
        :fuzz_bodies     => false,
      } of Symbol => Bool
      @keep_idx = 0
      @selected = 0
    end

    private def row_count : Int32
      OPTIONS.size + 2 # options, keep-flows cycler, Compress row
    end

    private def keep_row : Int32
      OPTIONS.size
    end

    private def run_row : Int32
      OPTIONS.size + 1
    end

    def shortcut_hints(area : Rect) : HintRow
      row = HintRow.new
      if overlay_box(area)
        row.arrows("Select", :primary)
        row.arrows("Keep", :primary, horizontal: true) if @selected == keep_row
        action = on_run_row? ? "Review" : @selected == keep_row ? "Next" : "Toggle"
        row.add("Enter/Space", action, :essential, compact: "↵")
      end
      row.add("Esc", "Close", :exit)
      row
    end

    def on_run_row? : Bool
      @selected == run_row
    end

    def move(d : Int32) : Nil
      @selected = (@selected + d).clamp(0, row_count - 1)
    end

    def set_selected(idx : Int32) : Nil
      @selected = idx.clamp(0, row_count - 1)
    end

    # ‹/› cycles the keep-flows choice; a no-op elsewhere.
    def adjust(d : Int32) : Nil
      @keep_idx = (@keep_idx + d) % KEEP_CHOICES.size if @selected == keep_row
    end

    # Space/Enter flips a checkbox or advances the keep cycler. The Compress row is
    # handled by the picker (it opens the confirm), not here.
    def toggle : Nil
      if @selected < OPTIONS.size
        key = OPTIONS[@selected].key
        @checked[key] = !@checked[key]
      elsif @selected == keep_row
        adjust(1)
      end
    end

    def plan : Store::CompactPlan
      Store::CompactPlan.new(
        response_bodies: @checked[:response_bodies],
        request_bodies: @checked[:request_bodies],
        h2_frames: @checked[:h2_frames],
        ws_messages: @checked[:ws_messages],
        fuzz_bodies: @checked[:fuzz_bodies],
        keep_flows: KEEP_CHOICES[@keep_idx],
      )
    end

    private def bytes_for(key : Symbol) : Int64
      case key
      when :response_bodies then @stats.response_body_bytes
      when :request_bodies  then @stats.request_body_bytes
      when :h2_frames       then @stats.h2_bytes
      when :ws_messages     then @stats.ws_bytes
      when :fuzz_bodies     then @stats.fuzz_bytes
      else                       0_i64
      end
    end

    def overlay_box(area : Rect) : Rect?
      # The choices are one plan and have no scroll window. Show every row or the resize hint.
      height = row_count + 5
      area.card?(52, height, 34, height)
    end

    def render(screen : Screen, area : Rect) : Nil
      box = overlay_box(area)
      unless box
        Overlay.too_small(screen, area, "compress needs a larger window")
        return
      end
      Frame.card(screen, box, "COMPRESS PROJECT", border: Theme.border_focus)
      screen.text(box.x + 2, box.y + 1, @project_name, Theme.text_bright, Theme.panel, Attribute::Bold, width: box.w - 4)
      draw_size_change(screen, box, box.y + 2)
      first = box.y + 3
      row_count.times do |i|
        draw_row(screen, box, i, first + i)
      end
    end

    # `1.2GB → ~320MB` left, `−880MB (73%)` right, for the plan as it stands now. The right
    # half is dropped, not drawn over the left, when the two do not fit.
    private def draw_size_change(screen : Screen, box : Rect, py : Int32) : Nil
      x = box.x + 2
      before = @stats.db_bytes
      after = @stats.after_bytes(plan)
      saved = before - after
      if saved <= 0
        screen.text(x, py, "#{Fmt.size(before)} · nothing to reclaim", Theme.muted, Theme.panel, width: box.w - 4)
        return
      end
      x = screen.text(x, py, "#{Fmt.size(before)} → ", Theme.text, Theme.panel)
      x = screen.text(x, py, "~#{Fmt.size(after)}", Theme.green, Theme.panel, Attribute::Bold)
      pct = saved * 100 // before
      delta = "−#{Fmt.size(saved)} (#{pct > 0 ? "#{pct}%" : "<1%"})"
      dx = box.right - 2 - Screen.draw_width(delta)
      screen.text(dx, py, delta, Theme.muted, Theme.panel) if dx > x
    end

    private def draw_row(screen : Screen, box : Rect, i : Int32, py : Int32) : Nil
      sel = i == @selected
      bg = Frame.row_band(screen, box, py, sel)
      x = box.x + 3
      if i < OPTIONS.size
        opt = OPTIONS[i]
        on = @checked[opt.key]
        screen.text(x, py, on ? "[x]" : "[ ]", on ? Theme.green : Theme.muted, bg)
        screen.text(x + 4, py, opt.label, sel ? Theme.text_bright : Theme.text, bg, width: box.w - 16)
        bytes = bytes_for(opt.key)
        size = bytes > 0 ? Fmt.size(bytes) : "—"
        screen.text(box.right - size.size - 2, py, size, bytes > 0 ? Theme.muted : Theme.border, bg)
      elsif i == keep_row
        Frame.option_cycle(screen, x, py, box.right - 2, bg, "keep newest flows:",
          KEEP_CHOICES.map { |n| n.try { |v| Fmt.count(v.to_i64) } || "all" }, @keep_idx, sel)
      else
        screen.text(x, py, "[ Compress ]", Theme.accent, bg, Attribute::Bold)
        hint = "↵ run"
        screen.text(box.right - hint.size - 2, py, hint, Theme.muted, bg)
      end
    end

    def row_at(box : Rect, mx : Int32, my : Int32) : Int32?
      return nil unless box.inset(1, 1).contains?(mx, my)
      i = my - (box.y + 3)
      (0 <= i < row_count) ? i : nil
    end
  end
end
