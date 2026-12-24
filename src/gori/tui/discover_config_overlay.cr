require "./screen"
require "./theme"
require "./frame"
require "./overlay"
require "./viewport"
require "./text_field"
require "../discover"
require "../settings"

module Gori::Tui
  # A discovery run's seed: one or more candidate start targets so the user can pick the
  # scope from the config popup. When launched on a PATH (a `/notes` flow or node) the choices
  # are `[{"/notes/", url}, {"/", url}]` — the path subtree first (the likely intent), then the
  # whole host. On a host root there is just the one `/` choice. `base_label` is the origin's authority (host[:port]).
  record DiscoverSeed,
    choices : Array({String, String}), # [{display path, full URL}]; index 0 is the default
    base_label : String do
    # No captured host to start from: the popup's first row is a URL the operator types
    # (`discover.new`, or `discover.run` with no run selected). The seed then goes through `Discover::Plan.build`
    # like a CLI or MCP target, bare hosts and `$ENV` tokens included.
    def self.typed : DiscoverSeed
      new([] of {String, String}, "type a URL to discover")
    end

    def typed? : Bool
      choices.empty?
    end

    # `paths` is one path from the Sitemap/single-flow entry points, or every marked flow's
    # path when the History list has a mark set on ONE host (#442) — so marking five endpoints
    # turns the popup's start-target list into a pick among exactly those five. The host root
    # is always offered last. Duplicates collapse; order follows the paths given.
    def self.build(origin : String, paths : Array(String)) : DiscoverSeed
      choices = [] of {String, String}
      paths.each do |path|
        next unless sub = start_dir(path)
        next if choices.any? { |(label, _)| label == sub }
        choices << {sub, seed_url(origin, sub)}
      end
      choices << {"/", seed_url(origin, "/")}
      new(choices, origin.partition("://")[2]) # the authority, port included when not default
    end

    # `Plan.build` expands a seed, which here is a captured URL and not the operator's text.
    private def self.seed_url(origin : String, path : String) : String
      Env.literal_url("#{origin}#{path}")
    end

    # The directory a path's subtree starts at, nil for the root. `/notes` reads as a
    # directory (`/notes/`), but a last segment with a file extension is a file:
    # `/app/index.html` starts at `/app/`, not at a `/app/index.html/` nothing serves. An
    # extension needs a letter and a name before it, so `/api/v1.2` and `/.well-known` stay
    # directories: reading them as files widened the crawl to their parent.
    def self.start_dir(path : String) : String?
      clean = path.partition('?')[0]
      return nil if clean.empty? || clean == "/"
      return clean if clean.ends_with?('/')
      slash = clean.rindex('/')
      seg = slash ? clean[slash + 1..] : clean
      file = slash && seg.index('.').try(&.> 0) && seg.rpartition('.')[2].matches?(/\A[a-z0-9]*[a-z][a-z0-9]*\z/i)
      dir = file && slash ? clean[..slash] : "#{clean}/"
      dir == "/" ? nil : dir
    end
  end

  # The config popup shown before a discovery run: a start-target chooser, spider/bruteforce
  # checkboxes, a max-depth cycler, a containment cycler, a concurrency cycler, and a Start row.
  # Its one text field is the typed-URL start row (`DiscoverSeed.typed`); every other knob is
  # a cycler, so there is no other IME plumbing. Mirrors MineConfigOverlay's shape, and like it
  # rides the polymorphic Overlay seam (see overlay.cr).
  class DiscoverConfigOverlay < Overlay
    DEPTHS       = [1, 2, 3, 4, 5, 6, 8]
    CONCS        = [10, 20, 40, 80]
    CONTAINMENTS = [Discover::Containment::ScopeAware, Discover::Containment::SameOrigin, Discover::Containment::HostAndSubdomains]
    COMMON_EXT   = %w[php asp aspx jsp html json txt bak zip]

    # Hard ceiling on REQUESTS the run may put on the target (retries and redirect hops
    # each charge it — `Fuzz::CappedBackend`, the same counter `--max-requests` and MCP's
    # `max_requests` are enforced against). nil = uncapped, which is what every TUI run
    # used to be: there was no way to cap one from the primary surface at all, while
    # `gori run` and MCP both had the knob. A cycler, not a text field, because this
    # overlay deliberately has none (no IME plumbing).
    MAX_REQ_CHOICES = [nil, 100, 250, 500, 1000, 2500, 5000, 10000] of Int32?

    ROW_TARGET  =  0
    ROW_SPIDER  =  1
    ROW_BRUTE   =  2
    ROW_DEPTH   =  3
    ROW_CONTAIN =  4
    ROW_MAXREQ  =  5
    ROW_CONC    =  6
    ROW_EXT     =  7
    ROW_KEEP    =  8
    ROW_ASSETS  =  9
    ROW_HEADERS = 10
    ROW_START   = 11
    ROWS        = 12

    getter seed : DiscoverSeed
    # Custom request headers ({name, value}) prefilled from a History flow and/or
    # edited in the headers overlay. NOT persisted to prefs — they can carry secrets.
    getter headers : Array({String, String}) = [] of {String, String}
    # The typed start URL; read only when the seed is `typed?`.
    getter url = TextField.new

    # ↵ on the headers row raises the CUSTOM HEADERS sub-editor. Injected because opening
    # a second modal (and landing back here on its close) is the shell's job — see
    # Runner#open_discover_headers.
    property on_edit_headers : Proc(Nil)?

    def initialize(@seed : DiscoverSeed)
      @target_idx = 0
      @spider = true
      @bruteforce = true
      @depth_idx = DEPTHS.index(4) || 3
      @contain_idx = 0
      @conc_idx = CONCS.index(20) || 1
      @maxreq_idx = 0
      @ext = false
      @keep_alive = true
      @assets = false
      @selected = 0
      @scroll = 0
      @drawn = true
      restore_saved_prefs
    end

    def set_headers(headers : Array({String, String})) : Nil
      @headers = headers
    end

    def on_headers_row? : Bool
      @selected == ROW_HEADERS
    end

    # The chosen start URL + its display path.
    def selected_target : String
      @seed.typed? ? @url.value.strip : @seed.choices[@target_idx][1]
    end

    def commit_blocker : String?
      "type a URL to discover, e.g. http://127.0.0.1:8080/" if @seed.typed? && @url.blank?
    end

    # Remember the last confirmed overlay for the next Sitemap/History discovery.
    def save_prefs : Bool
      Settings.save_discover_prefs(CONTAINMENTS[@contain_idx].label, DEPTHS[@depth_idx],
        CONCS[@conc_idx], @spider, @bruteforce, @ext, @keep_alive, @assets)
    end

    private def restore_saved_prefs : Nil
      return unless Settings.discover_prefs_saved?
      @spider = Settings.discover_spider?
      @bruteforce = Settings.discover_bruteforce?
      @ext = Settings.discover_extensions?
      @keep_alive = Settings.discover_keep_alive?
      @assets = Settings.discover_assets?
      DEPTHS.index(Settings.discover_max_depth).try { |i| @depth_idx = i }
      CONCS.index(Settings.discover_concurrency).try { |i| @conc_idx = i }
      if c = Discover::Containment.parse?(Settings.discover_containment)
        @contain_idx = CONTAINMENTS.index(c) || @contain_idx
      end
    end

    def on_start_row? : Bool
      @selected == ROW_START
    end

    # --- Overlay contract (see overlay.cr) ---
    def key : OverlayKind
      OverlayKind::DiscoverConfig
    end

    def title : String
      "DISCOVER"
    end

    def shortcut_hints : HintRow
      HintRow.options(on_headers_row? ? "Edit" : "Start", toggle: !on_headers_row? && !on_start_row?)
    end

    # Formerly Runner#handle_discover_config_key: ↑/↓ move, ←/→ adjust the cyclers. ↵ starts
    # from any row — the hint's promise; it used to flip whatever row had focus (#1373) — except
    # the headers row, where it opens the sub-editor. ␣ toggles the focused row (and on Start
    # starts, on the headers row edits).
    def handle_key(ev : Termisu::Event::Key) : Symbol
      k = ev.key
      return :cancel if k.escape?
      return :stay unless @drawn
      return :stay if edit_url(ev)
      if k.up?
        move(-1)
      elsif k.down?
        move(1)
      elsif k.left?
        adjust(-1)
      elsif k.right?
        adjust(1)
      elsif k.enter?
        return :commit unless on_headers_row?
        activate_row
      elsif k.space?
        return :commit if on_start_row?
        activate_row
      end
      :stay
    end

    # Click a row to select it, then act on it exactly as ␣ would; outside the card cancels.
    # Mirrors the prior Runner#click_discover_config.
    def handle_click(area : Rect, mx : Int32, my : Int32) : Symbol
      box = overlay_box(area)
      return :cancel if box.nil? || !box.contains?(mx, my)
      if idx = row_at(box, mx, my)
        set_selected(idx)
        return :commit if on_start_row?
        activate_row
      end
      :stay
    end

    # On the typed-URL row every key but ↑/↓/↵ edits the field, ␣ and ←/→ included.
    private def edit_url(ev : Termisu::Event::Key) : Bool
      k = ev.key
      return false unless @seed.typed? && @selected == ROW_TARGET && !k.up? && !k.down? && !k.enter?
      @url.handle_edit_key(ev)
      true
    end

    private def activate_row : Nil
      on_headers_row? ? @on_edit_headers.try(&.call) : toggle
    end

    def move(d : Int32) : Nil
      @selected = (@selected + d).clamp(0, ROWS - 1)
    end

    def set_selected(idx : Int32) : Nil
      @selected = idx.clamp(0, ROWS - 1)
    end

    def adjust(d : Int32) : Nil
      case @selected
      when ROW_TARGET  then @target_idx = (@target_idx + d) % @seed.choices.size unless @seed.typed?
      when ROW_DEPTH   then @depth_idx = (@depth_idx + d) % DEPTHS.size
      when ROW_CONTAIN then @contain_idx = (@contain_idx + d) % CONTAINMENTS.size
      when ROW_MAXREQ  then @maxreq_idx = (@maxreq_idx + d) % MAX_REQ_CHOICES.size
      when ROW_CONC    then @conc_idx = (@conc_idx + d) % CONCS.size
      end
    end

    def toggle : Nil
      case @selected
      when ROW_SPIDER                                               then @spider = !@spider
      when ROW_BRUTE                                                then @bruteforce = !@bruteforce
      when ROW_EXT                                                  then @ext = !@ext
      when ROW_KEEP                                                 then @keep_alive = !@keep_alive
      when ROW_ASSETS                                               then @assets = !@assets
      when ROW_TARGET, ROW_DEPTH, ROW_CONTAIN, ROW_CONC, ROW_MAXREQ then adjust(1)
      end
    end

    def valid? : Bool
      @spider || @bruteforce
    end

    def build_config : Discover::Config
      Discover::Config.new(
        spider: @spider, bruteforce: @bruteforce,
        max_depth: DEPTHS[@depth_idx], concurrency: CONCS[@conc_idx],
        max_requests: MAX_REQ_CHOICES[@maxreq_idx].try(&.to_i64),
        containment: CONTAINMENTS[@contain_idx],
        extensions: @ext ? COMMON_EXT.dup : [] of String,
        keep_alive: @keep_alive,
        crawl_assets: @assets,
        headers: @headers)
    end

    def overlay_box(area : Rect) : Rect?
      area.card?(56, ROWS + 5, 30, 6)
    end

    def render(screen : Screen, area : Rect) : Nil
      box = overlay_box(area)
      @drawn = !box.nil?
      unless box
        Overlay.too_small(screen, area, "config needs a larger window")
        return
      end
      Frame.card(screen, box, "DISCOVER", border: Theme.border_focus)
      screen.text(box.x + 2, box.y + 1, @seed.base_label, Theme.text_bright, Theme.panel, Attribute::Bold, width: box.w - 4)
      first = box.y + 3
      visible = list_capacity(box)
      @scroll = Viewport.scroll_to_show(@selected, @scroll, visible, ROWS)
      visible.times do |i|
        ri = @scroll + i
        break if ri >= ROWS
        draw_row(screen, box, ri, first + i)
      end
      Frame.scroll_gauge(screen, Rect.new(box.x + 1, first, box.w - 2, visible), ROWS, @scroll, true, Theme.panel) do |pos|
        set_selected(pos.row)
        @scroll = pos.top
      end
    end

    private def draw_row(screen : Screen, box : Rect, i : Int32, py : Int32) : Nil
      sel = i == @selected
      bg = Frame.row_band(screen, box, py, sel)
      x = box.x + 3
      case i
      when ROW_TARGET
        # The one row whose options come from the seed rather than a constant — and the one
        # that may not be cyclable at all (a single candidate). `focused: false` then drops
        # the ‹/› cue, which is honest: the keys do nothing here. The options are the display
        # PATHS: a choice is a `{path, url}` pair, and stringifying the pair drew the tuple
        # while comparing it to a path never matched, so the row stuck on the first (#1373).
        if @seed.typed?
          screen.text(x, py, "url:", Theme.muted, bg)
          @url.render(screen, x + 5, py, box.right - 2 - (x + 5), sel, Theme.text_bright, bg)
        else
          Frame.option_cycle(screen, x, py, box.right - 2, bg, "start at:",
            @seed.choices.map(&.[0]), @target_idx, sel && @seed.choices.size > 1)
        end
      when ROW_SPIDER  then check(screen, x, py, bg, sel, @spider, "spider (follow links)", box.right - 2)
      when ROW_BRUTE   then check(screen, x, py, bg, sel, @bruteforce, "bruteforce (probe paths)", box.right - 2)
      when ROW_EXT     then check(screen, x, py, bg, sel, @ext, "probe common extensions", box.right - 2)
      when ROW_KEEP    then check(screen, x, py, bg, sel, @keep_alive, "reuse connections (keep-alive)", box.right - 2)
      when ROW_ASSETS  then check(screen, x, py, bg, sel, @assets, "fetch images/fonts/media", box.right - 2)
      when ROW_DEPTH   then Frame.option_cycle(screen, x, py, box.right - 2, bg, "max depth:", DEPTHS.map(&.to_s), @depth_idx, sel)
      when ROW_CONTAIN then Frame.option_cycle(screen, x, py, box.right - 2, bg, "scope:", CONTAINMENTS.map(&.label), @contain_idx, sel)
      when ROW_CONC    then Frame.option_cycle(screen, x, py, box.right - 2, bg, "concurrency:", CONCS.map(&.to_s), @conc_idx, sel)
      when ROW_MAXREQ  then Frame.option_cycle(screen, x, py, box.right - 2, bg, "max requests:", MAX_REQ_CHOICES.map { |c| c.try(&.to_s) || "uncapped" }, @maxreq_idx, sel)
      when ROW_HEADERS then headers_row(screen, x, py, bg, sel)
      else                  start_row(screen, x, py, bg, box.right - 2)
      end
    end

    private def start_row(screen : Screen, x : Int32, py : Int32, bg : Color, right : Int32) : Nil
      label = valid? ? "[ Start discovery ]" : "[ enable spider or bruteforce ]"
      screen.text(x, py, label, valid? ? Theme.accent : Theme.muted, bg, Attribute::Bold, width: {right - x, 1}.max)
    end

    private def check(screen : Screen, x : Int32, py : Int32, bg : Color, sel : Bool, on : Bool, label : String,
                      right : Int32) : Nil
      screen.text(x, py, on ? "[x]" : "[ ]", on ? Theme.green : Theme.muted, bg)
      screen.text(x + 4, py, label, sel ? Theme.text_bright : Theme.text, bg, width: {right - (x + 4), 1}.max)
    end

    private def headers_row(screen : Screen, x : Int32, py : Int32, bg : Color, sel : Bool) : Nil
      label = "custom headers:"
      screen.text(x, py, label, Theme.muted, bg)
      val = @headers.empty? ? "none" : "#{@headers.size} set"
      vx = x + label.size + 1
      screen.text(vx, py, val, sel ? Theme.text_bright : Theme.text, bg)
      screen.text(vx + val.size + 2, py, "↵ edit", Theme.muted, bg)
    end

    private def list_capacity(box : Rect) : Int32
      box.h - 4
    end

    def row_at(box : Rect, mx : Int32, my : Int32) : Int32?
      return nil unless box.contains?(mx, my)
      first = box.y + 3
      return nil unless first <= my < first + list_capacity(box)
      i = @scroll + my - first
      (0 <= i < ROWS) ? i : nil
    end
  end
end
