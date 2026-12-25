require "./screen"
require "./theme"
require "./frame"
require "./overlay"
require "./viewport"
require "../miner"
require "../request_macro/spec"
require "../settings"

module Gori::Tui
  # Everything needed to start a mining session, captured from History/Repeater when the
  # user picks "Mine parameters". `applicable`/`default` come from Miner::Detect so the
  # config overlay only offers locations that make sense for THIS request.
  record MineSeed,
    target : String,
    request : Bytes,
    http2 : Bool,
    sni : String?,
    flow_id : Int64?,
    summary : String,
    applicable : Array(Miner::Location),
    default : Array(Miner::Location),
    # Names tested FIRST (`Miner::Config#seed_names`) — the parameter inventory's neighbour
    # names (#1231), from one inventory read run for the popup (`land_seed_names`). Not free
    # text, so the no-text-field rule below still holds.
    names : Array(String) = [] of String,
    # HTTP/3 (#825), the seed's protocol as `http2` is; never true beside it.
    http3 : Bool = false

  # The small config popup shown before a mine starts: adaptive location checkboxes,
  # concurrency + notification cyclers, and a Start row. No text field (so no IME
  # plumbing). Restores the last confirmed overlay choices from Settings when present.
  # On Start the injected commit closure reads build_config + seed and hands them to the
  # MinerController. Migrated onto the polymorphic Overlay seam (see overlay.cr).
  class MineConfigOverlay < Overlay
    CONC_CHOICES   = [5, 10, 20, 40]
    NOTIFY_CHOICES = Miner::NotifyMode.values

    # What each name is sent with beside a random value (`Miner::Config#values`), each choice with
    # those before it. Any other value is free text: `gori run mine --values` / MCP `values`.
    VALUE_CHOICES = [([] of String), Miner::SWITCH_VALUES, Miner::DEFAULT_VALUES, Miner::DEFAULT_VALUES + ["0", "false"]]
    VALUE_LABELS  = ["random", "+1, true", "+likely", "+0, false"]

    # Hard ceiling on REQUESTS the run may put on the target (retries and redirect hops
    # each charge it — `Fuzz::CappedBackend`, the same counter `--max-requests` and MCP's
    # `max_requests` are enforced against). nil = uncapped, which is what every TUI run
    # used to be: there was no way to cap one from the primary surface at all, while
    # `gori run` and MCP both had the knob. A cycler, not a text field, because this
    # overlay deliberately has none (no IME plumbing).
    MAX_REQ_CHOICES = [nil, 100, 250, 500, 1000, 2500, 5000, 10000] of Int32?

    # The request-time macro's cadence (#1350), in requests, as `RequestMacro::Cadence` reads it:
    # `request` is a fresh value before EVERY request. A cycler, not the text field the Fuzzer's
    # ADVANCED card uses — this overlay has none — so it offers the numbers worth choosing; any
    # other, and multi-step macros, are `gori run mine --macro-every` / MCP `macro_every`.
    MACRO_EVERY_CHOICES = ["request", "2", "5", "10", "25"]

    # Requests per second the run holds to (`Miner::Config#rps`, what `--rate` and MCP `rate`
    # set). nil = unpaced. The primary surface had no way to slow a mine down at all.
    RATE_CHOICES       = [nil, 1, 2, 5, 10, 20, 50] of Int32?
    MACRO_FAIL_CHOICES = Gori::RequestMacro::OnFailure.values

    getter seed : MineSeed
    # Additional flows this one config starts a session for — History's multi-select (#442).
    # The CHECKBOXES come from `seed` (the first target), because locations are per-request;
    # the Runner narrows the committed config to each extra seed's own `applicable` set so a
    # body location checked on a POST is simply not mined on a GET.
    getter extra_seeds : Array(MineSeed)

    # True while a History mine's inventory scan is still running: its names land after the
    # popup opens (`land_seed_names`), because the scan reads flows and must not freeze the
    # frame. Start does not wait for it; the Runner says so when it did not finish.
    getter? seeding = false
    @seed_failed = false
    # Set by `prefill`: this popup edits an existing session's config, so its last row applies
    # rather than starts (the next ^R runs it).
    getter? reconfiguring = false
    @prefilled : {Int32, Int32, Int32, {Int32, Int32, Int32}}? = nil
    @prefilled_rate : Int32? = nil
    @kept_rate : Float64? = nil
    # False until the values row is moved: the config then keeps what it has, and one that has
    # none leaves it to each request's method (`Miner::Config#values_for`).
    @values_moved = false
    @values_kept : Array(String)? = nil

    # `macro_sessions` are the project's saved Repeater sessions, `{id, label}` — the choices of
    # the macro step cycler (#1350). The overlay has no text field, so a macro is picked FROM the
    # project rather than typed: one session, by id, so a rename cannot re-point it. Empty for a
    # caller with no project (a spec), and the row then says so.
    def initialize(@seed : MineSeed, @extra_seeds : Array(MineSeed) = [] of MineSeed,
                   @macro_sessions : Array({Int64, String}) = [] of {Int64, String})
      @macro_idx = 0 # 0 = no macro; n = @macro_sessions[n - 1]
      @macro_every_idx = 0
      @macro_fail_idx = 0
      @checked = Hash(Miner::Location, Bool).new
      @seed.applicable.each { |l| @checked[l] = @seed.default.includes?(l) }
      @conc_idx = CONC_CHOICES.index(10) || 1
      @notify_idx = NOTIFY_CHOICES.index(Miner::NotifyMode::WhenFound) || 0
      @maxreq_idx = 0
      @rate_idx = 0
      @values_idx = VALUE_CHOICES.index(Miner::Config.new.values_for(@seed.request)) || 0
      @keep_alive = true
      @cachebuster = true
      @selected = 0
      @scroll = 0
      @drawn = true
      restore_saved_prefs
    end

    def begin_seeding : Nil
      @seeding = true
    end

    # Land the inventory scan: each seed's neighbour names, by flow id. nil = the scan failed,
    # and every seed keeps what it had.
    def land_seed_names(by_flow : Hash(Int64, Array(String))?) : Nil
      @seeding = false
      @seed_failed = by_flow.nil?
      return unless by_flow
      @seed = with_names(@seed, by_flow)
      @extra_seeds = @extra_seeds.map { |s| with_names(s, by_flow).as(MineSeed) }
    end

    private def with_names(s : MineSeed, by_flow : Hash(Int64, Array(String))) : MineSeed
      (id = s.flow_id) && (names = by_flow[id]?) ? s.copy_with(names: names) : s
    end

    # Remember the last confirmed overlay for the next History/Repeater mine.
    def save_prefs : Bool
      on, off = @seed.applicable.partition { |l| @checked[l]? }
      notify = NOTIFY_CHOICES[@notify_idx].token
      Settings.save_mine_prefs(on.map(&.label), CONC_CHOICES[@conc_idx], notify, @keep_alive, off: off.map(&.label))
    end

    private def restore_saved_prefs : Nil
      return unless Settings.mine_prefs_saved?
      # Only what a popup asked about. Mining a GET never offers `json`, and reading its absence
      # as "off" silently dropped the JSON body from the next PUT.
      @seed.applicable.each do |loc|
        @checked[loc] = true if Settings.mine_locations.includes?(loc.label)
        @checked[loc] = false if Settings.mine_locations_off.includes?(loc.label)
      end
      if idx = CONC_CHOICES.index(Settings.mine_concurrency)
        @conc_idx = idx
      end
      if mode = Miner::NotifyMode.parse?(Settings.mine_notify)
        @notify_idx = NOTIFY_CHOICES.index(mode) || @notify_idx
      end
      @keep_alive = Settings.mine_keep_alive?
    end

    # Reconfigure (Miner tab): show `c` — the session's current config — instead of the saved
    # prefs. A value the cyclers cannot show keeps the cycler's current choice, and `apply_to`
    # leaves that knob alone unless the operator moves it (`@prefilled`), so a cap or macro the
    # popup cannot draw is never quietly replaced.
    def prefill(c : Miner::Config) : Nil
      @reconfiguring = true
      @seed.applicable.each { |l| @checked[l] = c.locations.includes?(l) }
      @conc_idx = CONC_CHOICES.index(c.concurrency) || @conc_idx
      @notify_idx = NOTIFY_CHOICES.index(c.notify) || @notify_idx
      @maxreq_idx = MAX_REQ_CHOICES.index { |n| n.try(&.to_i64) == c.max_requests } || @maxreq_idx
      @keep_alive = c.keep_alive?
      @cachebuster = c.cachebuster?
      prefill_macro(c.request_macro)
      @rate_idx = RATE_CHOICES.index { |r| r.try(&.to_f) == c.rps } || @rate_idx
      @prefilled_rate = @rate_idx
      @values_kept = c.values
      c.values.try { |values| @values_idx = VALUE_CHOICES.index(values) || @values_idx }
      # A rate the cycler has no choice for (a CLI/MCP-authored session): shown as it is until
      # the row is moved, never as the "off" the cycler happens to rest on.
      @kept_rate = RATE_CHOICES[@rate_idx].try(&.to_f) == c.rps ? nil : c.rps
      @prefilled = cycler_state
    end

    private def cycler_state : {Int32, Int32, Int32, {Int32, Int32, Int32}}
      {@conc_idx, @notify_idx, @maxreq_idx, {@macro_idx, @macro_every_idx, @macro_fail_idx}}
    end

    # One step by session id, as `macro_spec` writes it. A step whose Repeater session is gone
    # reads as "off": that macro could not run anyway.
    private def prefill_macro(m : Gori::RequestMacro::Spec?) : Nil
      @macro_idx = 0
      return unless m && (step = m.steps.first?)
      @macro_idx = (@macro_sessions.index { |(id, _)| id.to_s == step } || -1) + 1
      @macro_every_idx = MACRO_EVERY_CHOICES.index(m.cadence.token) || 0
      @macro_fail_idx = MACRO_FAIL_CHOICES.index(m.on_failure) || 0
    end

    # Rows: one per applicable location, then max-requests + concurrency + values + notification
    # cyclers, then the keep-alive and cache-buster checkboxes, then the three macro cyclers
    # (#1350), then the rate cycler, then Start.
    private def row_count : Int32
      @seed.applicable.size + 11
    end

    private def maxreq_row : Int32
      @seed.applicable.size
    end

    private def conc_row : Int32
      @seed.applicable.size + 1
    end

    private def values_row : Int32
      @seed.applicable.size + 2
    end

    private def notify_row : Int32
      @seed.applicable.size + 3
    end

    # Reuse one connection across the run's probes — a checkbox rather than a cycler
    # because it is a plain on/off, matching the Discover overlay's own keep-alive row.
    private def keepalive_row : Int32
      @seed.applicable.size + 4
    end

    # Append a unique cache-busting query param to every probe — a checkbox like keep-alive, a
    # plain on/off. Default ON: a mine must not poison the shared cache the target's users hit.
    private def cachebuster_row : Int32
      @seed.applicable.size + 5
    end

    # The request-time macro's three rows (#1350): which saved Repeater session to replay before
    # each request, how often, and what a failure does. The second and third are inert while no
    # step is picked, and draw as such rather than as knobs that would do nothing.
    private def macro_row : Int32
      @seed.applicable.size + 6
    end

    private def macro_every_row : Int32
      @seed.applicable.size + 7
    end

    private def macro_fail_row : Int32
      @seed.applicable.size + 8
    end

    private def rate_row : Int32
      @seed.applicable.size + 9
    end

    private def start_row : Int32
      @seed.applicable.size + 10
    end

    # Is a macro step picked? The other two macro rows mean nothing without one.
    private def macro_on? : Bool
      @macro_idx > 0 && !@macro_sessions[@macro_idx - 1]?.nil?
    end

    def on_start_row? : Bool
      @selected == start_row
    end

    # --- Overlay contract (see overlay.cr) ---
    def key : OverlayKind
      OverlayKind::MineConfig
    end

    def title : String
      "MINE PARAMS"
    end

    def shortcut_hints : HintRow
      HintRow.options(reconfiguring? ? "Apply" : "Start", toggle: !on_start_row?)
    end

    # Own key handling (formerly Runner#handle_mine_config_key): ↑/↓ move, ←/→ adjust
    # cyclers, ␣/↵ toggle a checkbox or commit on the Start row, esc cancels.
    def handle_key(ev : Termisu::Event::Key) : Symbol
      key = ev.key
      return :cancel if key.escape?
      return :stay unless @drawn
      if key.up?
        move(-1)
      elsif key.down?
        move(1)
      elsif key.left?
        adjust(-1)
      elsif key.right?
        adjust(1)
      elsif key.enter?
        # ↵ starts from any row, as the hint says; it used to share ␣'s arm, so ↵ on a location
        # unchecked it instead of starting (#1373).
        return :commit
      elsif key.space?
        return :commit if on_start_row?
        toggle
      end
      :stay
    end

    # Click a row to select it; a click on Start commits; a click on any other row toggles
    # it (checkbox flip / cycler advance); a click outside the card cancels. Mirrors the
    # prior Runner#click_mine_config exactly.
    def handle_click(area : Rect, mx : Int32, my : Int32) : Symbol
      box = overlay_box(area)
      return :cancel if box.nil? || !box.contains?(mx, my)
      if idx = row_at(box, mx, my)
        set_selected(idx)
        return :commit if on_start_row?
        toggle
      end
      :stay
    end

    def move(d : Int32) : Nil
      @selected = (@selected + d).clamp(0, row_count - 1)
    end

    def set_selected(idx : Int32) : Nil
      @selected = idx.clamp(0, row_count - 1)
    end

    def adjust(d : Int32) : Nil
      case @selected
      when maxreq_row                                 then @maxreq_idx = (@maxreq_idx + d) % MAX_REQ_CHOICES.size
      when conc_row                                   then @conc_idx = (@conc_idx + d) % CONC_CHOICES.size
      when values_row                                 then adjust_values(d)
      when notify_row                                 then @notify_idx = (@notify_idx + d) % NOTIFY_CHOICES.size
      when keepalive_row                              then @keep_alive = !@keep_alive
      when cachebuster_row                            then @cachebuster = !@cachebuster
      when macro_row, macro_every_row, macro_fail_row then adjust_macro(d)
      when rate_row
        # The row has moved, so a rate the cycler cannot show is no longer pinned to
        # index 0. That index is "off", and coming back to it writes off.
        @kept_rate = nil
        @prefilled_rate = nil
        @rate_idx = (@rate_idx + d) % RATE_CHOICES.size
      end
    end

    private def adjust_values(d : Int32) : Nil
      # Out of a value set the row has no choice for, onto the first one there is.
      @values_idx = values_unlisted ? 0 : (@values_idx + d) % VALUE_CHOICES.size
      @values_moved = true
    end

    # What the row says while it rests on something that is not one of its choices: the session's
    # own values, or a marked set in which only some of the requests get any.
    private def values_unlisted : String?
      return nil if @values_moved
      if kept = @values_kept
        return VALUE_CHOICES.includes?(kept) ? nil : "#{kept.join(", ").sub(Miner::LikelyValues::TOKEN, "likely")} (session)"
      end
      writes = ([@seed] + @extra_seeds).map { |seed| !Miner.write_method(seed.request).nil? }.uniq!
      writes.size > 1 ? "+1, true, likely (not on requests that write)" : nil
    end

    private def adjust_macro(d : Int32) : Nil
      case @selected
      when macro_row
        @macro_idx = (@macro_idx + d) % (@macro_sessions.size + 1) unless @macro_sessions.empty?
      when macro_every_row then @macro_every_idx = (@macro_every_idx + d) % MACRO_EVERY_CHOICES.size if macro_on?
      when macro_fail_row  then @macro_fail_idx = (@macro_fail_idx + d) % MACRO_FAIL_CHOICES.size if macro_on?
      end
    end

    # Space on a location row flips its checkbox; cyclers advance on space.
    def toggle : Nil
      if @selected < @seed.applicable.size
        loc = @seed.applicable[@selected]
        @checked[loc] = !(@checked[loc]? || false)
      elsif @selected == keepalive_row
        @keep_alive = !@keep_alive
      elsif @selected == cachebuster_row
        @cachebuster = !@cachebuster
      elsif @selected != start_row
        adjust(1)
      end
    end

    def build_config : Miner::Config
      apply_to(Miner::Config.new)
    end

    # Write the popup's knobs onto `c` and return it. Reconfigure passes a copy of the
    # session's config, so what this popup has no row for (buckets, rounds, wordlist, hook…)
    # survives.
    def apply_to(c : Miner::Config) : Miner::Config
      c.locations = @seed.applicable.select { |l| @checked[l]? }
      was = @prefilled
      now = cycler_state
      c.concurrency = CONC_CHOICES[@conc_idx] unless was && was[0] == now[0]
      c.notify = NOTIFY_CHOICES[@notify_idx] unless was && was[1] == now[1]
      c.values = VALUE_CHOICES[@values_idx].dup if @values_moved
      c.max_requests = MAX_REQ_CHOICES[@maxreq_idx].try(&.to_i64) unless was && was[2] == now[2]
      c.keep_alive = @keep_alive
      c.cachebuster = @cachebuster
      c.seed_names = @seed.names
      c.request_macro = macro_spec unless was && was[3] == now[3]
      c.rps = RATE_CHOICES[@rate_idx].try(&.to_f) unless @prefilled_rate == @rate_idx
      # `user_wordlist` and `hook` (#846) are NOT set here, on purpose and for the same reason:
      # both are free-text (a filesystem path, an argv command line), and this overlay is
      # deliberately field-free — cyclers and checkboxes only, no text input and no IME
      # plumbing (see the class comment). They are the `gori run mine --wordlist/--hook` and MCP
      # `wordlist`/`hook` knobs, a known and accepted CLI/MCP-only parity gap for the two knobs
      # that cannot be a cycler; a mine started from the TUI leaves both at their defaults.
      c
    end

    # The macro the three rows describe, or nil when no step is picked (every mine that came
    # before). One step, by id: the session a rename cannot re-point. Multiple steps and the
    # `expect` list need the text the field-free overlay cannot take — `gori run mine --macro`.
    private def macro_spec : Gori::RequestMacro::Spec?
      return nil unless macro_on?
      id = @macro_sessions[@macro_idx - 1][0]
      cadence = Gori::RequestMacro::Cadence.parse?(MACRO_EVERY_CHOICES[@macro_every_idx]) || Gori::RequestMacro::Cadence.request
      Gori::RequestMacro::Spec.new([id.to_s], cadence, MACRO_FAIL_CHOICES[@macro_fail_idx])
    end

    def any_checked? : Bool
      @checked.values.includes?(true)
    end

    # How many flows Start will kick off a session for (1 unless batching, #442).
    def target_count : Int32
      1 + @extra_seeds.size
    end

    # The bold line under the title: the seeded request normally, or the flow count when this
    # popup is configuring a marked SET — N individual summaries wouldn't fit, and the count is
    # the thing worth confirming before N background sessions start.
    #
    # It spells out that concurrency is PER SESSION, because this popup is the only gate on the
    # batch (P4 — the human decides, so what they're deciding has to be legible): N sessions at
    # the cycler's value means N × that many requests in flight, and a reader who takes the "10"
    # below as a batch-wide ceiling would be off by a factor of N.
    private def header_summary : String
      return @seed.summary if @extra_seeds.empty?
      "#{target_count} flows · one session each · concurrency is per session"
    end

    # The line under the summary: where the names tested FIRST stand — the inventory scan
    # still running, failed, or what it seeded (per flow, for a batch). nil when nothing was
    # seeded and nothing is pending: a plain wordlist mine.
    def seed_status : String?
      return "seeding names from the parameter inventory…" if seeding?
      return "name seeding failed — the wordlist alone is tested" if @seed_failed
      seeds = [@seed] + @extra_seeds
      if @extra_seeds.empty?
        n = @seed.names.size
        return n.zero? ? nil : "+#{n} seeded name#{n == 1 ? "" : "s"}, tested first"
      end
      k = seeds.count { |s| !s.names.empty? }
      k.zero? ? nil : "seeded names tested first on #{k} of #{seeds.size} flows"
    end

    def overlay_box(area : Rect) : Rect?
      area.card?(62, row_count + 5, 30, 6) # h: title + summary + gap + rows + border
    end

    def render(screen : Screen, area : Rect) : Nil
      box = overlay_box(area)
      @drawn = !box.nil?
      unless box
        Overlay.too_small(screen, area, "config needs a larger window")
        return
      end
      Frame.card(screen, box, "MINE PARAMETERS", border: Theme.border_focus)
      screen.text(box.x + 2, box.y + 1, header_summary, Theme.text_bright, Theme.panel, Attribute::Bold, width: box.w - 4)
      if line = seed_status
        screen.text(box.x + 2, box.y + 2, line, Theme.muted, Theme.panel, width: box.w - 4)
      end
      first = box.y + 3
      visible = list_capacity(box)
      @scroll = Viewport.scroll_to_show(@selected, @scroll, visible, row_count)
      visible.times do |i|
        ri = @scroll + i
        break if ri >= row_count
        draw_row(screen, box, ri, first + i)
      end
      Frame.scroll_gauge(screen, Rect.new(box.x + 1, first, box.w - 2, visible), row_count, @scroll, true, Theme.panel) do |pos|
        set_selected(pos.row)
        @scroll = pos.top
      end
    end

    private def draw_row(screen : Screen, box : Rect, i : Int32, py : Int32) : Nil
      sel = i == @selected
      bg = Frame.row_band(screen, box, py, sel)
      x = box.x + 3
      if i < @seed.applicable.size
        loc = @seed.applicable[i]
        draw_check(screen, x, py, box.right - 2, bg, sel, @checked[loc]? || false, "#{loc.label} mining")
      elsif i == keepalive_row
        draw_check(screen, x, py, box.right - 2, bg, sel, @keep_alive, "reuse connections (keep-alive)")
      elsif i == cachebuster_row
        draw_check(screen, x, py, box.right - 2, bg, sel, @cachebuster, "cache-buster (avoid poisoning shared caches)")
      elsif i == start_row
        label = any_checked? ? (reconfiguring? ? "[ Apply to session ]" : "[ Start mining ]") : "[ select a location ]"
        screen.text(x, py, label, any_checked? ? Theme.accent : Theme.muted, bg, Attribute::Bold,
          width: {box.right - 2 - x, 1}.max)
      elsif inert_macro_row?(i)
        screen.text(x, py, inert_macro_text(i), Theme.muted, bg, width: box.right - 2 - x)
      else
        draw_cycler(screen, x, py, box.right - 2, bg, sel, i)
      end
    end

    # A macro row that would do nothing right now, and says so: no saved Repeater session to
    # pick from, or no step picked for the cadence / failure rows to modify.
    private def inert_macro_row?(i : Int32) : Bool
      (i == macro_row && @macro_sessions.empty?) ||
        ((i == macro_every_row || i == macro_fail_row) && !macro_on?)
    end

    private def inert_macro_text(i : Int32) : String
      if i == macro_row
        "macro step: no Repeater session in this project"
      elsif i == macro_every_row
        "macro cadence: — (pick a macro step)"
      else
        "macro on failure: — (pick a macro step)"
      end
    end

    # One ␣-toggled checkbox row — the location rows and the keep-alive row are the same
    # widget, so they draw through the same three lines rather than two copies of them.
    private def draw_check(screen : Screen, x : Int32, py : Int32, right : Int32, bg : Color,
                           sel : Bool, on : Bool, label : String) : Nil
      screen.text(x, py, on ? "[x]" : "[ ]", on ? Theme.green : Theme.muted, bg)
      screen.text(x + 4, py, label, sel ? Theme.text_bright : Theme.text, bg, width: {right - (x + 4), 1}.max)
    end

    # The three ←/→-cycled rows, split out of draw_row so adding a knob does not keep
    # growing one branch chain.
    #
    # Through `Frame.option_cycle` like every other cycler in gori: the choices are drawn as a
    # strip when the card is wide enough to hold one, and fall back to the lit value when it is
    # not. That fallback is why this row used to be hand-rolled — `MAX_REQ_CHOICES` is eight
    # numbers plus `uncapped` and does not always fit — but the helper decides that by
    # measuring rather than by which file it lives in.
    private def draw_cycler(screen : Screen, x : Int32, py : Int32, right : Int32, bg : Color,
                            sel : Bool, i : Int32) : Nil
      label, options, idx =
        if i == maxreq_row
          {"max requests:", MAX_REQ_CHOICES.map { |c| c.try(&.to_s) || "uncapped" }, @maxreq_idx}
        elsif i == conc_row
          {"concurrency:", CONC_CHOICES.map(&.to_s), @conc_idx}
        elsif i == macro_row
          {"macro step:", ["off"] + @macro_sessions.map(&.[1]), @macro_idx}
        elsif i == macro_every_row
          {"macro cadence:", MACRO_EVERY_CHOICES, @macro_every_idx}
        elsif i == macro_fail_row
          {"macro on failure:", MACRO_FAIL_CHOICES.map(&.token), @macro_fail_idx}
        elsif i == rate_row
          rate_cycler
        elsif i == values_row
          values_cycler
        else
          {"notification:", NOTIFY_CHOICES.map(&.label), @notify_idx}
        end
      Frame.option_cycle(screen, x, py, right, bg, label, options, idx, sel)
    end

    # `(auto)` until the row is moved: the run then leaves out a location where each name takes a
    # request of its own (`Miner::Engine#values_skipped`), and does not once the values were chosen.
    private def values_cycler : {String, Array(String), Int32}
      if rest = values_unlisted
        return {"values:", [rest], 0}
      end
      auto = !@values_moved && @values_kept.nil? && !VALUE_CHOICES[@values_idx].empty?
      labels = VALUE_LABELS.map_with_index { |label, i| auto && i == @values_idx ? "#{label} (auto)" : label }
      {"values:", labels, @values_idx}
    end

    private def rate_cycler : {String, Array(String), Int32}
      if (kept = @kept_rate) && @prefilled_rate == @rate_idx
        return {"rate limit:", ["#{kept.to_s.rchop(".0")}/s (session)"], 0}
      end
      {"rate limit:", RATE_CHOICES.map { |r| r ? "#{r}/s" : "off" }, @rate_idx}
    end

    private def list_capacity(box : Rect) : Int32
      box.h - 4
    end

    def row_at(box : Rect, mx : Int32, my : Int32) : Int32?
      return nil unless box.contains?(mx, my)
      first = box.y + 3
      return nil unless first <= my < first + list_capacity(box)
      i = @scroll + my - first
      (0 <= i < row_count) ? i : nil
    end
  end
end
