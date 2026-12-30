require "./screen"
require "./theme"
require "./frame"
require "./overlay"
require "./viewport"
require "./custom_wallpaper"
require "../settings"

module Gori::Tui
  # The interactive form editor for gori's persisted config (Gori::Settings).
  # Reusable by both the Runner (a :settings overlay) and the ProjectPicker (a
  # settings mode); dedicated list/swatch editors handle themes, tabs, hostnames,
  # env and hotkeys.
  #
  # Apply semantics: the upstream proxy takes effect immediately (Upstream.dial
  # reads it live). The bind address is persisted here; in-project the Runner
  # rebinds the running proxy to it immediately, and the picker (no live proxy)
  # has it take effect on the next project open. The theme is applied by the Runner
  # on save (Theme.apply + a full repaint).
  class SettingsView
    # `bool` fields are on/off toggles (value kept as "on"/"off"); a field with
    # `choices` cycles among those values (←/→/space); an `opener` field is an action row
    # whose ↵ opens the named sub-overlay (e.g. :hosts) and whose value column is
    # display-only; the rest are free-text lines.
    # `readonly` is a DISPLAY row: it shows a live summary of something configured elsewhere and
    # swallows every edit. It exists so a table that lives only in settings.json is still
    # discoverable from the UI, without pretending to be editable here.
    #
    # `choices` are the STORED codes, in cycle order, and `@values` holds one of them verbatim.
    # `choice_labels` is what the row draws for a code (absent = the code itself) and is read
    # in exactly one place, `render_field_value`. Nothing parses a label back: the four
    # `*_from_label` helpers this replaced turned a displayed string into a setting, so the
    # day a label was reworded (or translated) the save silently fell back to the default.
    #
    # `header` is a non-selectable subheader row (`─ lists ─`) that groups the fields below it.
    # It holds a "" placeholder in `@values` so every row stays positional, and focus (↑/↓,
    # click, reload) always steps over it.
    record Field, label : String, hint : String, bool : Bool = false, choices : Array(String)? = nil,
      opener : Symbol? = nil, readonly : Bool = false, choice_labels : Hash(String, String)? = nil,
      header : Bool = false, checkbox : Bool = false, summary : String? = nil

    # The stored codes, in cycle order. `http+tls` sits next to `http` because it IS the same
    # proxy protocol with a TLS hop in front of it, and an operator cycling past HTTP is exactly
    # the one who needs to see that the encrypted form exists (the legacy `https://` spelling
    # they may already have written means the plaintext one — see Settings::UPSTREAM_TLS_KIND).
    PROXY_PROTOCOL_CHOICES = ["none", "http", Settings::UPSTREAM_TLS_KIND, "socks5", "socks5h"]
    PROXY_PROTOCOL_LABELS  = {"none" => "None", "http" => "HTTP",
                              Settings::UPSTREAM_TLS_KIND => "HTTP+TLS",
                              "socks5" => "SOCKS5", "socks5h" => "SOCKS5H"}
    # NETWORK row indices. Named rather than written as literals at each call site: `commit`
    # reads eight of them positionally, and every field inserted above one used to mean
    # renumbering a run of `@values[n]` by hand — which is how a toggle lands on the wrong row.
    NETWORK_BIND_HOST        =  0
    NETWORK_BIND_PORT        =  1
    NETWORK_PROXY_PROTOCOL   =  2
    NETWORK_PROXY_HOST       =  3
    NETWORK_PROXY_PORT       =  4
    NETWORK_PROXY_TLS_CA     =  5
    NETWORK_PROXY_TLS_VERIFY =  6
    NETWORK_VERIFY_UPSTREAM  =  7
    NETWORK_SERVE_LANDING    =  8
    NETWORK_CONNECT_TIMEOUT  =  9
    NETWORK_IO_TIMEOUT       = 10
    NETWORK_CAPTURE_MAX      = 11
    NETWORK_HTTP2            = 12
    NETWORK_STRIP_ALT_SVC    = 13
    NETWORK_STRIP_H2_CONNECT = 14
    NETWORK_STRIP_DICTIONARY = 15
    NETWORK_TLS_PASSTHROUGH  = 16
    NETWORK_PROBE_HOSTS      = 17

    # Steps, not every number up to the cap: settings.json takes the ones between.
    PROBE_HOSTS_CHOICES = ["1", "2", "4", "8", "16"]

    NETWORK_FIELDS = [
      Field.new("Bind IP", "global default listen address — projects may pin their own"),
      Field.new("Bind Port", "global default port (0-65535) — project overrides win when set"),
      Field.new("Upstream proxy", "None = direct · SOCKS5 resolves names locally · SOCKS5H resolves at the proxy — ←/→ cycles",
        choices: PROXY_PROTOCOL_CHOICES, choice_labels: PROXY_PROTOCOL_LABELS),
      Field.new("Proxy host", "upstream proxy hostname or IP — disabled when Upstream proxy is None"),
      Field.new("Proxy port", "upstream proxy port (1-65535) — disabled when Upstream proxy is None"),
      Field.new("Proxy TLS CA",
        "PEM bundle trusted for the PROXY's own certificate, in addition to the system store — for an `HTTP+TLS` proxy (and http+tls upstream rules); blank = system trust only. This is the hop to the proxy, not the origin"),
      Field.new("Verify proxy TLS",
        "check the upstream proxy's certificate on an `HTTP+TLS` hop — separate from `Verify upstream TLS` below, which is about the ORIGIN, and untouched by --insecure-upstream; off means the hop carrying every CONNECT authority and proxy credential is unauthenticated; ←/→/space toggles",
        bool: true),
      Field.new("Verify upstream TLS", "check the upstream server's certificate — off accepts any cert (MITM/testing); ←/→/space toggles", bool: true),
      Field.new("Info page and CA download", "serve a gori welcome + CA-download page to browsers that hit the listen address, or http://gori.proxy/ when already proxied — ←/→/space toggles", bool: true),
      Field.new("Connect timeout (s)", "how long an upstream TCP/proxy connect may take before giving up — seconds (min 1)"),
      Field.new("Idle timeout (s)", "initial read/write timeout on the upstream socket — seconds (min 1)"),
      Field.new("Capture body limit (MiB)", "max body bytes captured + stored per flow — MiB (min 1); applies to NEW flows only"),
      Field.new("HTTP/2", "auto follows the origin's ALPN; off forces HTTP/1.1 on every tunnelled connection (for reproducing a finding on h1) — ←/→ cycles",
        choices: Settings::HTTP2_MODES),
      Field.new("Strip HTTP/3 Alt-Svc", "remove Alt-Svc alternatives advertising h3 from the response the client gets, so a browser cannot switch to QUIC/UDP where gori sees nothing — Alt-Svc: clear and non-h3 alternatives are left alone; ←/→/space toggles", bool: true),
      Field.new("Strip HTTP/2 ext. CONNECT", "remove SETTINGS_ENABLE_CONNECT_PROTOCOL from the origin's HTTP/2 SETTINGS, so a browser opens WebSockets with an HTTP/1.1 Upgrade, where per-message intercept and Match&Replace run — applies to connections opened after it is on; ←/→/space toggles", bool: true),
      Field.new("Strip dictionary offer", "remove Available-Dictionary / Dictionary-ID from requests, so the origin cannot answer with a dcb/dcz body (RFC 9842) gori cannot decode — costs HPACK passthrough for request heads on HTTP/2; ←/→/space toggles", bool: true),
      Field.new("TLS passthrough", "comma-separated hosts to relay WITHOUT decrypting (for certificate-pinned apps) — acme.test covers subdomains, *.acme.test globs; nothing is captured for them"),
      Field.new("Probe hosts at once", "how many hosts an active Probe scan works on at the same time — each still gets one request at a time, but hosts behind one CDN or WAF add up there; ←/→ cycles",
        choices: PROBE_HOSTS_CHOICES),
      Field.new("Upstream rules",
        "per-host routing / proxy auth — edit with `gori settings --edit` (upstream_rules)",
        readonly: true),
      Field.new("Environment proxy",
        "HTTPS_PROXY / HTTP_PROXY / ALL_PROXY as this process sees them — the route while Upstream proxy is None and no project pin or rule claims the host (a `*` rule shadows them entirely); localhost stays direct, NO_PROXY exceptions apply; set a proxy above or unset the variable to change it",
        readonly: true),
      Field.new("Outbound TLS",
        "per-host client certificates, protocol range and TLS fingerprint (groups/sigalgs/ALPN, or a chrome/firefox/safari/curl preset) — edit with `gori settings --edit` (outbound_tls); check what actually goes on the wire with `gori settings tls-fingerprint`",
        readonly: true),
      Field.new("Host overrides", "↵ edits global host overrides · project entries take precedence", opener: :hosts),
    ]
    # Command modifier: the stored values ARE the choices (Settings.command_modifier); the
    # labels are what the row shows for each.
    COMMAND_MODIFIER_CHOICES = ["ctrl", "alt"]
    COMMAND_MODIFIER_LABELS  = {"ctrl" => "Ctrl", "alt" => "#{Gori::Hotkeys.alt_key_name} (⌥)"}

    EDITOR_FIELDS = [
      Field.new("External editor", "e.g. vim · code --wait — blank = $VISUAL/$EDITOR/vi"),
      Field.new("Markdown highlight", "syntax-colour markdown in Notes/Project — ←/→/space toggles", bool: true),
      Field.new("Pretty-print bodies", "reflow JSON/XML/form/… in History detail + Repeater response — display only; ←/→/space toggles", bool: true),
    ]
    # MOUSE is its own section rather than two rows in EDITOR (where the on/off toggle used to
    # sit alone): pointer behaviour is not text editing, and a "Mouse" heading is where an
    # operator whose drag did not do what they expected actually looks. The persisted key is
    # unchanged (top-level `mouse`), so no settings.json needs migrating.
    MOUSE_DRAG_LABELS = {
      "select" => "select only",
      "copy"   => "select + copy",
    }
    MOUSE_FIELDS = [
      Field.new("Mouse", "click + scroll-wheel navigation, and drag-to-select — off restores native text selection; ←/→/space toggles", bool: true),
      Field.new("Drag release",
        "what letting go of a drag does: select only leaves the band highlighted for the copy key · select + copy also puts it on the clipboard there and then (a plain click with nothing selected still copies nothing) — ←/→ cycles",
        choices: Settings::MOUSE_DRAG_MODES, choice_labels: MOUSE_DRAG_LABELS),
    ]
    # KEYS is its own section rather than a row in EDITOR: it configures key INPUT, not text
    # editing. It sits between Editor and Hotkeys in the same group, so "which modifier" and
    # "which binding" read as the pair they are.
    KEYS_FIELDS = [
      Field.new("Command modifier", "which modifier fronts gori's built-in shortcuts (^P ^N ^W ^G ^F ^B ^E ^, ^1-9) — #{Gori::Hotkeys.alt_key_name} ADDS ⌥ as an alias, Ctrl keeps working; for terminals/multiplexers that swallow the Ctrl form (tmux's ^B, Ctrl+digit). macOS Terminal/iTerm must be set to send Option as Meta. ←/→ cycles",
        choices: COMMAND_MODIFIER_CHOICES, choice_labels: COMMAND_MODIFIER_LABELS),
      Field.new("Editor keyset",
        "how the READ-mode keys of a text pane are spelled: helix-ish selects the line with x, then d deletes or y copies it · vim-ish uses dd / yy, ⇧V line select, u undo, / find, a / ⇧A / ⇧I insert, w / b words, g / ⇧G top-bottom. A mapping, not an emulation — counts, motions after an operator and :commands are not offered. Your own rebindings win over the keyset. ←/→ cycles",
        choices: Gori::Hotkeys::KEYSETS, choice_labels: Gori::Hotkeys::KEYSET_LABELS),
      Field.new("Keyset playground", "↵ to try both keysets on a practice pad, with every READ-mode key of each listed — pick yours on the row above",
        opener: :keyset_playground),
    ]
    # The playground row's value column: an opener shows a summary, and this one has no state.
    KEYSET_PLAYGROUND_SUMMARY = "try helix-ish / vim-ish ›"
    # The THEME section is special: a single field whose value is the selected theme
    # name, but rendered as a vertical, scrollable list (built-ins + user themes) rather
    # than the inline ←/→ cycle the other `choices` fields use. `choices` is kept only so
    # `choice_field?` swallows typing; the live list comes from Theme.available.
    THEME_FIELDS = [
      Field.new("Theme", "TUI colour theme — ↑/↓ select, ↵ applies", choices: Theme.available),
    ]
    # Statusline: an opt-in bottom row that runs a command and shows its output.
    STATUSLINE_FIELDS = [
      Field.new("Statusline",
        "run a command and show its output at the very bottom — ←/→/space toggles",
        bool: true),
      Field.new("Command",
        "shell command (/bin/sh -c) — a JSON context (project, proxy, scope, intercept, jobs…) arrives on stdin"),
      Field.new("Interval (s)",
        "how often to re-run the command — seconds (min 1)"),
      Field.new("Timeout (s)",
        "how long one run may take before it is killed — seconds (min 1); may exceed the interval"),
    ]
    # Display: one section in three subheaded blocks (lists · message panes · window). It is
    # the TUI's merge of two settings.json sections, `layout` and `display`, which persist
    # unchanged — `save` writes each field to the same Settings key it always had.
    DISPLAY_DEPTH_CHOICES = ["-1", "0", "1", "2", "3"] # Settings.sitemap_expand_depth, -1 = all
    DISPLAY_DEPTH_LABELS  = {"-1" => "all"}
    DISPLAY_ORDER_CHOICES = ["newest", "oldest"]
    DISPLAY_ORDER_LABELS  = {"newest" => "newest first", "oldest" => "oldest first"}
    DISPLAY_PANE_CHOICES  = ["request", "response"]
    DISPLAY_TIME_CHOICES  = ["absolute", "relative"]
    # Kept short: all three render inline on one row inside the settings box. "project" is
    # stored (Settings.terminal_title) and shown as "project + tab" since the title carries both.
    DISPLAY_TITLE_CHOICES = ["project", "tab", "off"]
    DISPLAY_TITLE_LABELS  = {"project" => "project + tab"}
    # DISPLAY row indices (headers included), read positionally by `save`.
    DISPLAY_LIST_ORDER      =  1
    DISPLAY_LIST_TIME       =  2
    DISPLAY_HISTORY_PREVIEW =  3
    DISPLAY_PROBE_PREVIEW   =  4
    DISPLAY_ISSUES_PREVIEW  =  5
    DISPLAY_SITEMAP_DEPTH   =  6
    DISPLAY_DETAIL_PANE     =  8
    DISPLAY_GUTTER          =  9
    DISPLAY_WRAP            = 10
    DISPLAY_PREVIEW_KIB     = 11
    DISPLAY_TAB_NUMBERS     = 13
    DISPLAY_TAB_SLOTS       = 14
    DISPLAY_RESOURCE_METER  = 15
    DISPLAY_TERMINAL_TITLE  = 16
    DISPLAY_WALLPAPER       = 17
    DISPLAY_FIELDS          = [
      Field.new("lists", "", header: true),
      Field.new("History list order",
        "newest first (default, live tail at top) or oldest first — ←/→ cycles",
        choices: DISPLAY_ORDER_CHOICES, choice_labels: DISPLAY_ORDER_LABELS),
      Field.new("History list time",
        "list time column: absolute (MM-DD HH:MM:SS) or relative (3s/5m/2h) — ←/→ cycles",
        choices: DISPLAY_TIME_CHOICES),
      Field.new("History Req/Res preview",
        "list page: bottom pane shows selected flow request + response — ←/→/space toggles",
        bool: true),
      Field.new("Probe finding preview",
        "list page: bottom pane shows selected finding summary — ←/→/space toggles",
        bool: true),
      Field.new("Issues preview",
        "list page: bottom pane shows selected issue summary — ←/→/space toggles",
        bool: true),
      Field.new("Sitemap expand depth",
        "how deep the tree opens after reload — ←/→ cycles (all = fully expanded)",
        choices: DISPLAY_DEPTH_CHOICES, choice_labels: DISPLAY_DEPTH_LABELS),
      Field.new("message panes", "", header: true),
      Field.new("Default detail pane",
        "which pane a freshly-opened History flow shows first — ←/→ cycles",
        choices: DISPLAY_PANE_CHOICES),
      Field.new("Line numbers",
        "show the line-number gutter on the message body views — ←/→/space toggles",
        bool: true),
      Field.new("Wrap long lines",
        "a line too wide for a message pane spills onto continuation rows (the gutter numbers the first) — off scrolls it sideways instead, following the caret — ←/→/space toggles",
        bool: true),
      Field.new("Preview body limit (KiB)",
        "how many body bytes the History list preview reads/shows — KiB (min 1)"),
      Field.new("window", "", header: true),
      Field.new("Tab numbers",
        "paint 1:…9: on the tab bar, the keys the 1-9 jump answers to — ←/→/space toggles (on by default)",
        bool: true),
      Field.new("Tab bar slots",
        "cap the bar at nine numbered slots (off: unbounded, scrolls with ‹ ›) — 0 reaches every tab either way",
        bool: true),
      Field.new("Resource meter",
        "show gori's own CPU/memory at the far right of the bottom bar — ←/→/space toggles",
        bool: true),
      Field.new("Terminal title",
        "what gori writes into the terminal window title — off leaves it to your shell/tmux — ←/→ cycles",
        choices: DISPLAY_TITLE_CHOICES, choice_labels: DISPLAY_TITLE_LABELS),
      Field.new("Picker wallpaper",
        "Space to preview · ←/→ cycles built-ins and custom ASCII .txt files",
        choices: Settings::PICKER_WALLPAPERS),
    ]
    # Companion: Miss Ring, the mascot in the body's bottom-right corner.
    COMPANION_MOTION_CHOICES    = ["lively", "calm", "still"]
    COMPANION_PLACEMENT_CHOICES = ["body", "bar"]
    COMPANION_REPLIES_CHOICES   = ["hold", "timed"]
    COMPANION_FIELDS            = [
      Field.new("Companion (Miss Ring)",
        "show the mascot in the body's bottom-right corner while it is empty — she repaints about once a second while you're at the keyboard — ←/→/space toggles",
        bool: true),
      Field.new("Placement",
        "body = an 8x3 sprite in the tab body's bottom-right corner, moving to the status row wherever the tab draws there; bar = always a one-row chip in the status row beside CPU/MEM, without the speech bubble — ←/→ cycles",
        choices: COMPANION_PLACEMENT_CHOICES),
      Field.new("Motion",
        "lively = blinks, winks, a glint sweep and one of seven idle gestures every 25s or so; calm halves the blink rate and drops the rest (SSH/battery); still drops the blink too, so she never repaints on her own (recordings, screen readers, shared panes) — reactions still play in all three — ←/→ cycles",
        choices: COMPANION_MOTION_CHOICES),
      Field.new("Notices",
        "announce new background results in a speech bubble, and react to them — independent of the bottom-bar toast — ←/→/space toggles",
        bool: true),
      Field.new("Agent replies",
        "hold = an agent's reply stays in her bubble (the status row, in bar) until your next key or click, and later notices do not replace it; timed = it leaves after a few seconds like any other notice — ←/→ cycles",
        choices: COMPANION_REPLIES_CHOICES),
    ]
    # Notifications: bell/toast toggles + ring-buffer retention.
    NOTIFICATIONS_FIELDS = [
      Field.new("Bell on result",
        "ring the terminal bell on a background result/alert (miner/fuzzer/probe/discover) — ←/→/space toggles",
        bool: true),
      Field.new("Toast on result",
        "also flash a bottom-bar toast for fuzzer/probe/discover results — ←/→/space toggles",
        bool: true),
      Field.new("Retention (count)",
        "how many notifications the ring buffer keeps — count (min 1)"),
    ]
    # General: clipboard + quit-confirm + update-check toggles.
    GENERAL_FIELDS = [
      Field.new("System clipboard",
        "copy to the system clipboard — local Windows uses the Windows clipboard, other sessions use OSC 52 — ←/→/space toggles",
        bool: true),
      Field.new("Confirm before quit",
        "require a confirm modal to quit (instead of double-press ^D) — ←/→/space toggles",
        bool: true),
      Field.new("Update check",
        "on startup, check GitHub for a newer release and show a one-line notice on the project picker — off = no outbound check; ←/→/space toggles",
        bool: true),
      Field.new("History retention (flows)",
        "how many newest flows a project keeps before the oldest are dropped — 0 = unlimited; applies on the next project open"),
      Field.new("Record Repeater sends",
        "write every Repeater send into History as a flow (SRC column: RPTR) so it can be filtered, compared and exported — TUI only; gori run and MCP take their own per-call argument; ←/→/space toggles",
        bool: true),
    ]
    # MCP server: the `mcp` object of settings.json, one row per key — how `gori mcp` talks
    # back to an attached agent ("Tell the agent…"), and whether it records its own use.
    MCP_FIELDS = [
      Field.new("Channel delivery",
        "push \"Tell the agent…\" messages as a claude/channel event when no confirmed route answers — research preview, needs Claude Code launched with --dangerously-load-development-channels server:gori; the inbox socket, codex queue, operator_messages poll and tool-result carry run either way, and a confirmed route is always tried first; applies to agents started after the change — ←/→/space toggles",
        bool: true),
      # `Settings.mcp_usage_log?`. The hint says what is NOT written before it says how to
      # read the file: that is the question a row that starts a record has to answer first.
      Field.new("Usage log",
        "record each gori mcp tool call's name, argument names, outcome, size and duration in ~/.gori/mcp-usage.jsonl — never an argument's value, a reply, a host or a project name; nothing is sent anywhere; read it with gori mcp --usage; applies to agents started after the change — ←/→/space toggles",
        bool: true),
    ]
    # MCP permissions: one row per `Settings::MCP_PERMISSIONS` group, in its order, so a group
    # added there is a row here without a second list to keep in step.
    # `exec` is the one that withholds no tool, only the arguments that would run a command.
    MCP_PERMISSION_FIELDS = Settings::MCP_PERMISSIONS.map do |perm|
      off = perm.key == "exec" ? "off refuses the call that would run one (the tools stay listed)" : "off leaves those tools out of gori mcp's tools/list and refuses them"
      Field.new(perm.title,
        "let an attached agent use #{perm.summary} — #{off}; ask puts each call on the ask: card for you to approve; " \
        "reading the capture is always allowed; applies to agents started after the change — ←/→/space cycles",
        choices: Settings::MCP_PERMISSION_STATES)
    end
    # MCP features: one inline checkbox row per `Settings::MCP_FEATURES` tab, in tab-bar order.
    # Unchecking a feature hides both its reads and writes from `tools/list`; Core stays on.
    MCP_FEATURE_FIELDS = Settings::MCP_FEATURES.map do |feat|
      Field.new(feat.title,
        "expose #{feat.title} tools (#{feat.summary}) over gori mcp — off hides them from tools/list and refuses them; " \
        "Core capture, project, scope and operator tools stay on; --tools (e.g. @recon) narrows further; " \
        "applies to agents started after saving — ←/→/space toggles",
        bool: true, checkbox: true, summary: feat.summary)
    end
    SECTIONS = {
      :network         => NETWORK_FIELDS,
      :editor          => EDITOR_FIELDS,
      :mouse           => MOUSE_FIELDS,
      :keys            => KEYS_FIELDS,
      :theme           => THEME_FIELDS,
      :statusline      => STATUSLINE_FIELDS,
      :display         => DISPLAY_FIELDS,
      :companion       => COMPANION_FIELDS,
      :notifications   => NOTIFICATIONS_FIELDS,
      :general         => GENERAL_FIELDS,
      :mcp             => MCP_FIELDS,
      :mcp_permissions => MCP_PERMISSION_FIELDS,
      :mcp_features    => MCP_FEATURE_FIELDS,
    }

    # Max theme rows shown at once before the list scrolls (the box also shrinks to the
    # terminal height — see overlay_box).
    THEME_LIST_MAX = 10

    getter? saved : Bool = false
    getter invalid_field : Int32?
    getter section : Symbol = :network
    # Where the proxy is listening right now, nil while nothing is (capture off, view-only,
    # the project picker). A Proc, not a snapshot: saving NETWORK re-binds the listener while
    # this form is still on screen. Feeds the Bind rows' `Settings.bind_run_note`.
    property live_bind : Proc({String, Int32}?)? = nil

    def initialize(section : Symbol = :network)
      @values = ["", "", ""]
      @baseline = [] of String # last persisted/loaded values — @values != @baseline means unsaved
      @network_upstream_raw = ""
      @focused = 0
      @cursor = 0
      @preedit = ""
      @status = nil.as(String?)
      @theme_scroll = 0 # top row of the THEME list viewport (see render_theme_list)
      reload(section)
    end

    private def fields
      SECTIONS[@section]
    end

    # Whether row `i` of `section` is a subheader (the Preferences modal skips it as a target).
    def self.header?(section : Symbol, i : Int32) : Bool
      SECTIONS[section]?.try(&.[i]?).try(&.header) || false
    end

    # The nearest non-header row to `i`, searching `step`-wards first, then back.
    private def selectable(i : Int32, step : Int32) : Int32
      i = i.clamp(0, fields.size - 1)
      {step, -step}.each do |dir|
        j = i
        while 0 <= j < fields.size && fields[j].header
          j += dir
        end
        return j if 0 <= j < fields.size
      end
      i
    end

    # Pull current values from the live Settings for `section` (called when the
    # editor opens). Defaults to :network so the no-arg picker call keeps working.
    def reload(section : Symbol = :network) : Nil
      @section = section
      @wallpaper_choices = nil
      Theme.load_custom if section == :theme # pick up theme files dropped since startup
      @values = case section
                when :editor          then editor_values
                when :mouse           then mouse_values
                when :keys            then keys_values
                when :theme           then [Theme.canonical(Settings.theme)]
                when :statusline      then statusline_values
                when :display         then display_values
                when :companion       then companion_values
                when :notifications   then [Settings.notify_bell? ? "on" : "off", Settings.notify_toast? ? "on" : "off", Settings.notify_retention.to_s]
                when :general         then general_values
                when :mcp             then mcp_values
                when :mcp_permissions then mcp_permission_values
                when :mcp_features    then mcp_feature_values
                else                       network_values
                end
      @focused = selectable(0, 1)
      @cursor = @values[@focused].size
      @preedit = ""
      @status = nil
      @saved = false
      @invalid_field = nil
      @baseline = @values.dup
      @theme_scroll = 0 # render scrolls to the selected theme on the first frame
    end

    # True when the working copy differs from what was last loaded/persisted. The
    # Preferences modal stacks several sections but ↵ saves only the focused one, so it
    # needs this to flag an edited-but-unsaved section instead of dropping it on esc.
    def dirty? : Bool
      @values != @baseline
    end

    # Revert the working copy of the CURRENT section to its factory defaults (the values a
    # fresh install ships with — Settings::DEFAULT_*). Like every other edit here it touches
    # the working copy only: it applies on save (↵) and is discarded on esc. The caller
    # live-previews the restored default theme in the :theme section.
    def reset_to_defaults : Nil
      @values = case @section
                when :editor then [
                  Settings::DEFAULT_EDITOR,
                  Settings::DEFAULT_EDITOR_MARKDOWN ? "on" : "off",
                  Settings::DEFAULT_PRETTY_BODIES ? "on" : "off",
                ]
                when :mouse then [
                  Settings::DEFAULT_MOUSE ? "on" : "off",
                  Settings::DEFAULT_MOUSE_DRAG,
                ]
                when :keys  then [Settings::DEFAULT_COMMAND_MODIFIER, Settings::DEFAULT_EDITOR_KEYSET, KEYSET_PLAYGROUND_SUMMARY]
                when :theme then [Theme.canonical(Settings::DEFAULT_THEME)]
                when :statusline then [
                  Settings::DEFAULT_STATUSLINE_ENABLED ? "on" : "off",
                  Settings::DEFAULT_STATUSLINE_COMMAND,
                  Settings::DEFAULT_STATUSLINE_INTERVAL.to_s,
                  Settings::DEFAULT_STATUSLINE_TIMEOUT.to_s,
                ]
                when :display then display_row([
                  Settings::DEFAULT_HISTORY_LIST_ORDER,
                  Settings::DEFAULT_HISTORY_TIME_FORMAT,
                  Settings::DEFAULT_HISTORY_PREVIEW ? "on" : "off",
                  Settings::DEFAULT_PROBE_PREVIEW ? "on" : "off",
                  Settings::DEFAULT_ISSUES_PREVIEW ? "on" : "off",
                  Settings::DEFAULT_SITEMAP_EXPAND_DEPTH.to_s,
                  Settings::DEFAULT_DETAIL_PANE,
                  Settings::DEFAULT_SHOW_GUTTER ? "on" : "off",
                  Settings::DEFAULT_WRAP_LINES ? "on" : "off",
                  Settings::DEFAULT_PREVIEW_BODY_KIB.to_s,
                  Settings::DEFAULT_TAB_NUMBERS ? "on" : "off",
                  Settings::DEFAULT_TAB_SLOTS ? "on" : "off",
                  Settings::DEFAULT_RESOURCE_METER ? "on" : "off",
                  Settings::DEFAULT_TERMINAL_TITLE,
                  Settings::DEFAULT_PICKER_WALLPAPER,
                ])
                when :companion then [
                  Settings::DEFAULT_COMPANION ? "on" : "off",
                  Settings::DEFAULT_COMPANION_PLACEMENT,
                  Settings::DEFAULT_COMPANION_MOTION,
                  Settings::DEFAULT_COMPANION_NOTICES ? "on" : "off",
                  Settings::DEFAULT_COMPANION_REPLIES,
                ]
                when :notifications then [
                  Settings::DEFAULT_NOTIFY_BELL ? "on" : "off",
                  Settings::DEFAULT_NOTIFY_TOAST ? "on" : "off",
                  Settings::DEFAULT_NOTIFY_RETENTION.to_s,
                ]
                when :general then [
                  Settings::DEFAULT_CLIPBOARD_OSC52 ? "on" : "off",
                  Settings::DEFAULT_CONFIRM_QUIT ? "on" : "off",
                  Settings::DEFAULT_UPDATE_CHECK_ENABLED ? "on" : "off",
                  Settings::DEFAULT_RETENTION_FLOWS.to_s,
                  Settings::DEFAULT_REPEATER_RECORD_HISTORY ? "on" : "off",
                ]
                when :mcp then [
                  Settings::DEFAULT_MCP_CHANNELS ? "on" : "off",
                  Settings::DEFAULT_MCP_USAGE_LOG ? "on" : "off",
                ]
                when :mcp_permissions
                  Settings::MCP_PERMISSIONS.map { |perm| Settings::DEFAULT_MCP_ASKED_PERMISSIONS.includes?(perm.key) ? "ask" : "on" }
                when :mcp_features then Settings::MCP_FEATURES.map { "on" } # every feature exposed
                else                    [Settings::DEFAULT_BIND_HOST, Settings::DEFAULT_BIND_PORT.to_s,
                      "none", "", "",
                      Settings::DEFAULT_UPSTREAM_PROXY_CA,
                      Settings::DEFAULT_UPSTREAM_PROXY_INSECURE ? "off" : "on",
                      Settings::DEFAULT_VERIFY_UPSTREAM ? "on" : "off",
                      Settings::DEFAULT_SERVE_LANDING ? "on" : "off",
                      Settings::DEFAULT_CONNECT_TIMEOUT_SECS.to_s,
                      Settings::DEFAULT_IO_TIMEOUT_SECS.to_s,
                      Settings::DEFAULT_CAPTURE_MAX_MIB.to_s,
                      Settings::DEFAULT_HTTP2,
                      Settings::DEFAULT_STRIP_ALT_SVC ? "on" : "off",
                      Settings::DEFAULT_STRIP_EXTENDED_CONNECT ? "on" : "off",
                      Settings::DEFAULT_STRIP_AVAILABLE_DICTIONARY ? "on" : "off",
                      passthrough_label(Settings::DEFAULT_TLS_PASSTHROUGH),
                      Settings::DEFAULT_PROBE_CONCURRENCY.to_s,
                      rule_count_label(Settings.upstream_rules.size, "rule"),
                      environment_proxy_summary,
                      outbound_tls_summary,
                      hostnames_summary]
                end
      @focused = selectable(0, 1)
      @cursor = @values[@focused].size
      @preedit = ""
      @status = nil
    end

    # The NETWORK row values, read from the live Settings. One helper for both the load
    # (`reload`) and the post-save rebuild (`commit`) so the two can't drift out of step with
    # NETWORK_FIELDS — the values are positional, so an inserted field would otherwise have to
    # be mirrored in three separate literals.
    private def network_values : Array(String)
      @network_upstream_raw = Settings.upstream_proxy
      proxy = upstream_proxy_field_values(@network_upstream_raw)
      [
        Settings.bind_host,
        Settings.bind_port.to_s,
        proxy[0],
        proxy[1],
        proxy[2],
        Settings.upstream_proxy_ca,
        # The ROW is "Verify proxy TLS"; the SETTING is `upstream_proxy_insecure`. Stored as the
        # opt-OUT so an absent key means verify (a settings.json that predates this cannot mean
        # "do not check the proxy"), displayed as the positive so the row reads like its sibling.
        Settings.upstream_proxy_insecure? ? "off" : "on",
        Settings.verify_upstream? ? "on" : "off",
        Settings.serve_landing? ? "on" : "off",
        Settings.connect_timeout_secs.to_s,
        Settings.io_timeout_secs.to_s,
        Settings.capture_max_mib.to_s,
        Settings.http2,
        Settings.strip_alt_svc? ? "on" : "off",
        Settings.strip_extended_connect? ? "on" : "off",
        Settings.strip_available_dictionary? ? "on" : "off",
        passthrough_label(Settings.tls_passthrough),
        Settings.probe_concurrency.to_s,
        rule_count_label(Settings.upstream_rules.size, "rule"),
        environment_proxy_summary,
        outbound_tls_summary,
        hostnames_summary,
      ]
    end

    private def upstream_proxy_field_values(raw : String) : {String, String, String}
      if bad = Settings.upstream_proxy_unparsed
        return {"Invalid · #{bad.to_json}", "", ""}
      end
      if fields = Settings.upstream_proxy_fields(raw)
        {PROXY_PROTOCOL_CHOICES.includes?(fields[0]) ? fields[0] : "none", fields[1], fields[2]}
      else
        {"Invalid · #{raw}", "", ""}
      end
    end

    # The EDITOR row values, read from the live Settings — same reason as #network_values:
    # the values are positional, so a literal per call site drifts from EDITOR_FIELDS the
    # moment a row is inserted or removed.
    private def editor_values : Array(String)
      [
        Settings.editor,
        Settings.editor_markdown ? "on" : "off",
        Settings.pretty_bodies_default ? "on" : "off",
      ]
    end

    # The MOUSE row values. `normalize_mouse_drag` on the way OUT as well as in, so a
    # hand-edited settings.json holding an unknown mode shows the default rather than a row
    # whose ←/→ cycle cannot find its own current value in `choices`.
    private def mouse_values : Array(String)
      [
        Settings.mouse ? "on" : "off",
        Settings.normalize_mouse_drag(Settings.mouse_drag),
      ]
    end

    # The KEYS row values. Both are clamped on the way OUT as well as in (the `mouse_values`
    # defence): a hand-edited settings.json holding an unknown keyset would otherwise show a
    # row whose ←/→ cycle cannot find its own current value in `choices`.
    private def keys_values : Array(String)
      [Settings.command_modifier, Settings.normalize_editor_keyset(Settings.editor_keyset), KEYSET_PLAYGROUND_SUMMARY]
    end

    # The GENERAL row values, read from the live Settings — one helper for the load and the
    # post-save rebuild, so the positional values can't drift from GENERAL_FIELDS.
    private def general_values : Array(String)
      [
        Settings.clipboard_osc52? ? "on" : "off",
        Settings.confirm_quit? ? "on" : "off",
        Settings.update_check_enabled? ? "on" : "off",
        Settings.retention_max_flows.to_s,
        Settings.repeater_record_history? ? "on" : "off",
      ]
    end

    # The passthrough list as one editable line, and back. Comma-separated rather than a
    # dedicated list overlay: these are a handful of host patterns, and a text field keeps the
    # whole Network section inline (the overlay is reserved for the hostname map, which has two
    # columns per entry). ", " on the way out reads better; parsing accepts commas or spaces.
    # "none — see settings.json" / "2 rules". A display row for a table gori does not yet edit
    # in the TUI: the count is what tells you it is there at all.
    private def rule_count_label(n : Int32, one : String, many : String = "") : String
      return "none — configured in settings.json" if n == 0
      "#{n} #{n == 1 ? one : (many.presence || "#{one}s")}"
    end

    # The outbound-TLS row's value. A bare count hides the one fact an operator most wants back
    # from this row: whether any destination is being dialed with a BROWSER FINGERPRINT rather
    # than gori's own (#822). Names the presets in play, deduped and in table order.
    private def outbound_tls_summary : String
      base = rule_count_label(Settings.outbound_tls.size, "entry", "entries")
      presets = Settings.outbound_tls.map(&.preset).reject(&.empty?).uniq!
      presets.empty? ? base : "#{base} · #{presets.join(", ")}"
    end

    # The environment-proxy row's value. The Upstream proxy row above it reads "None" for a
    # blank scalar, which is also what an install routing everything through `$HTTPS_PROXY`
    # shows — so this row is where that fact lives (#1114). "none" when nothing is exported;
    # `Settings.environment_upstream_status` (the variables, the proxies, and how far they
    # reach once rules narrow them) when the environment is a route in effect; and named as
    # SHADOWED when the variables are exported but nothing can reach them — a project pin, a
    # scalar, or a catch-all rule. Never the credentials (`Settings::EnvironmentUpstream#label`).
    private def environment_proxy_summary : String
      summary = Settings.environment_upstream_summary
      return "none" if summary.empty?
      # Status FIRST, and short: the modal is narrow and the tail is what gets truncated. The
      # help line under the row says what "shadowed" means.
      Settings.environment_upstream_in_effect? ? Settings.environment_upstream_status : "shadowed · #{summary}"
    end

    private def passthrough_label(patterns : Array(String)) : String
      patterns.join(", ")
    end

    private def passthrough_from_label(value : String) : Array(String)
      value.split(/[,\s]+/).compact_map(&.strip.presence)
    end

    private def statusline_values : Array(String)
      [
        Settings.statusline_enabled? ? "on" : "off",
        Settings.statusline_command,
        Settings.statusline_interval.to_s,
        Settings.statusline_timeout.to_s,
      ]
    end

    private def display_values : Array(String)
      display_row([
        Settings.history_list_order,
        Settings.history_time_format,
        Settings.history_preview ? "on" : "off",
        Settings.probe_preview ? "on" : "off",
        Settings.issues_preview ? "on" : "off",
        Settings.sitemap_expand_depth.to_s,
        Settings.default_detail_pane,
        Settings.show_gutter ? "on" : "off",
        Settings.wrap_lines? ? "on" : "off",
        Settings.preview_body_kib.to_s,
        Settings.tab_numbers? ? "on" : "off",
        Settings.tab_slots? ? "on" : "off",
        Settings.resource_meter? ? "on" : "off",
        Settings.terminal_title,
        Settings.picker_wallpaper,
      ])
    end

    # The DISPLAY values in field order → the positional row, with a "" under each header.
    private def display_row(values : Array(String)) : Array(String)
      it = values.each
      DISPLAY_FIELDS.map { |f| f.header ? "" : it.next.as(String) }
    end

    # Positional, like every other *_values reader: a literal at each call site would drift
    # from COMPANION_FIELDS the moment a row is inserted.
    private def companion_values : Array(String)
      [
        Settings.companion? ? "on" : "off",
        Settings.companion_placement,
        Settings.companion_motion,
        Settings.companion_notices? ? "on" : "off",
        Settings.companion_replies,
      ]
    end

    # Positional, like every other *_values reader: a literal at each call site would drift
    # from MCP_FIELDS the moment a row is inserted.
    private def mcp_values : Array(String)
      [
        Settings.mcp_channels? ? "on" : "off",
        Settings.mcp_usage_log? ? "on" : "off",
      ]
    end

    # Positional over `Settings::MCP_PERMISSIONS`, the list MCP_PERMISSION_FIELDS is built from.
    private def mcp_permission_values : Array(String)
      Settings::MCP_PERMISSIONS.map { |perm| Settings.mcp_permission_state(perm.key) }
    end

    # Positional over `Settings::MCP_FEATURES`, the list MCP_FEATURE_FIELDS is built from.
    private def mcp_feature_values : Array(String)
      Settings::MCP_FEATURES.map { |feat| Settings.mcp_feature_enabled?(feat.key) ? "on" : "off" }
    end

    # ↑/↓: move between fields — except in the THEME section, whose single field IS a
    # vertical list, so up/down move the theme selection (render keeps it on screen).
    def move_field(delta : Int32) : Nil
      if @section == :theme
        cycle(delta)
        return
      end
      @focused = selectable(@focused + delta, delta < 0 ? -1 : 1)
      @cursor = @values[@focused].size
      @preedit = ""
    end

    def set_preedit(text : String) : Nil
      @preedit = text
    end

    def insert(ch : Char) : Nil
      return if readonly_field? # a display row — nothing to type into
      return if opener_field?   # an action row — typing does nothing (↵ opens its overlay)
      return if disabled_field?
      if bool_field? # a toggle field swallows typing; space flips it
        toggle if ch == ' '
        return
      end
      if choice_field? # a choice field swallows typing; space cycles to the next option
        cycle(1) if ch == ' '
        return
      end
      @values[@focused], @cursor = LineEdit.insert(ch, @values[@focused], @cursor, field_undo)
      @preedit = ""
      @status = nil
    end

    def backspace : Nil
      edit(:backspace)
    end

    # ⌫, Del, ^Z and ^⇧Z, or nil for a key that edits nothing.
    def self.edit_action(ev : Termisu::Event::Key) : Symbol?
      return :backspace if ev.key.backspace?
      return :delete if ev.key.delete?
      LineEdit.history_action(ev)
    end

    # One of those in a text field; the other rows are flipped back with the key that flipped them.
    def edit(action : Symbol) : Nil
      edit_text(action) if text_field?
    end

    # A save can shorten the value under the caret (`editor` is stripped); `LineEdit` clamps.
    private def edit_text(action : Symbol) : Nil
      text, @cursor = LineEdit.apply(action, @values[@focused], @cursor, field_undo)
      return if text == @values[@focused]
      @values[@focused] = text
      @status = nil
    end

    # One history per field, so ^Z never steps back into the row above.
    @field_undo = {} of {Symbol, Int32} => LineUndo

    private def field_undo : LineUndo
      @field_undo[{@section, @focused}] ||= LineUndo.new
    end

    # Forward-delete (the Del key): remove the character UNDER the caret, leaving the
    # caret where it is — the natural complement to backspace after ←/→ caret moves.
    # No-op on toggle/choice/action rows or with the caret already at end-of-line.
    # `readonly_field?` belongs here for the same reason it does in `insert`/`backspace`:
    # a display row must swallow EVERY edit. Without it a ← (which falls through to
    # move_cursor on a non-bool/non-choice row) pulls the caret off end-of-line, where there
    # is a character to delete — so Del would chew up the live summary and flip
    # `dirty?`, painting a spurious "● unsaved" for an edit the operator never made.
    def delete : Nil
      edit(:delete)
    end

    # ←/→: a toggle field flips, a choice field cycles, a text field moves the caret.
    def toggle_or_move(delta : Int32) : Nil
      if bool_field?
        toggle
      elsif choice_field?
        cycle(delta)
      else
        move_cursor(delta)
      end
    end

    def move_cursor(delta : Int32) : Nil
      return if disabled_field?
      @cursor = (@cursor + delta).clamp(0, @values[@focused].size)
    end

    def field_shortcuts(row : HintRow) : Nil
      if text_field?
        row.note("Type to edit")
        row.arrows("Caret", horizontal: true)
      elsif bool_field? || choice_field?
        row.add("Space", "Preview", :essential) if wallpaper_field?
        row.arrows(bool_field? ? "Toggle" : "Options", :primary, horizontal: true)
      end
      row.enter(focused_opener ? "Open" : "Save", :essential)
    end

    # Whether the focused row is a text field a pasted character is typed into. On a toggle, a
    # choice, an opener, a read-only or a disabled row a printable key is a command (space flips
    # a toggle, a letter cycles a choice), so a clipboard pasted there would change settings.
    def text_field? : Bool
      !(bool_field? || choice_field? || opener_field? || readonly_field? || disabled_field?)
    end

    @wallpaper_choices : Array(String)?

    def wallpaper_field? : Bool
      @section == :display && @focused == DISPLAY_WALLPAPER
    end

    def field_hint(index : Int32, width : Int32) : String
      field = fields[index]
      return field.hint unless @section == :display && index == DISPLAY_WALLPAPER
      hint = "#{field.hint} in #{CustomWallpaper.folder_label}"
      width < 60 ? "#{CustomWallpaper.label(wallpaper_value)} · #{hint}" : hint
    end

    def refresh_wallpapers : Array(String)
      @wallpaper_choices = CustomWallpaper.choices
    end

    def wallpaper_value : String
      @values[DISPLAY_WALLPAPER]
    end

    def wallpaper_value=(value : String) : Nil
      @values[DISPLAY_WALLPAPER] = value
      @status = nil
    end

    private def bool_field? : Bool
      fields[@focused].bool
    end

    private def choice_field? : Bool
      !fields[@focused].choices.nil?
    end

    private def opener_field? : Bool
      !fields[@focused].opener.nil?
    end

    private def readonly_field? : Bool
      fields[@focused].readonly
    end

    private def disabled_field?(index : Int32 = @focused) : Bool
      return false unless @section == :network
      return false unless index == NETWORK_PROXY_HOST || index == NETWORK_PROXY_PORT
      protocol = @values[NETWORK_PROXY_PROTOCOL]
      protocol == "none" || protocol.starts_with?("Invalid ·")
    end

    # The sub-overlay the focused action row opens (↵), or nil for an ordinary field. The
    # Runner consults this on ↵ to open the editor (e.g. :hosts) instead of saving.
    def focused_opener : Symbol?
      fields[@focused].opener
    end

    # The display value for the "Host overrides" action row — a live count + an ↵ cue.
    private def hostnames_summary : String
      n = Settings.hostname_overrides.size
      n == 0 ? "none — ↵ to add" : "#{n} entr#{n == 1 ? "y" : "ies"} — ↵ to edit"
    end

    private def toggle : Nil
      @values[@focused] = @values[@focused] == "on" ? "off" : "on"
      @status = nil
    end

    # Advance the focused choice field by `delta` (wraps; Crystal's % is modulo, so
    # -1 wraps to the last option for ←). The THEME section reads the live theme list
    # (Theme.available — includes user themes loaded after this view was built) rather
    # than the field's captured `choices`.
    private def cycle(delta : Int32) : Nil
      if @section == :theme
        names = Theme.available
        return if names.empty?
        i = names.index(@values[0]) || 0
        @values[0] = names[(i + delta) % names.size]
        @status = nil
        return
      end
      choices = wallpaper_field? ? (@wallpaper_choices || refresh_wallpapers) : fields[@focused].choices
      return unless choices
      previous = @values[@focused]
      i = choices.index(previous) || (wallpaper_field? && delta > 0 ? -1 : 0)
      @values[@focused] = choices[(i + delta) % choices.size]
      update_proxy_default_port(previous, @values[@focused]) if @section == :network && @focused == NETWORK_PROXY_PROTOCOL
      @status = nil
    end

    # Change 8080↔1080 only while the port still looks automatic. A custom port is operator
    # intent and survives protocol cycling; None clears the automatic value and disables it.
    private def update_proxy_default_port(previous : String, current : String) : Nil
      port = @values[NETWORK_PROXY_PORT].strip
      previous_default = proxy_default_port(previous)
      return unless port.empty? || port == previous_default
      @values[NETWORK_PROXY_PORT] = proxy_default_port(current)
    end

    # One home for "what port does this kind default to" — `Settings.upstream_default_port`,
    # which the rule table, the URI grammar and the save-time validator all read. A local copy
    # is how the editor comes to pre-fill a port the dialer does not agree with.
    private def proxy_default_port(kind : String) : String
      return "" unless Settings::UPSTREAM_PROTOCOLS.includes?(kind) && kind != "none"
      Settings.upstream_default_port(kind).to_s
    end

    # Both the project picker and the in-app overlay own their save/cancel
    # paths. Share the preview keys so the standalone card matches its hint.
    def handle_theme_key(ev : Termisu::Event::Key) : Bool
      return false unless @section == :theme
      key = ev.key
      if key.up? || key.left?
        cycle(-1)
      elsif key.down? || key.right?
        cycle(1)
      elsif ev.modifiers == Termisu::Input::Modifier::None
        case ev.char || key.to_char
        when ' ' then cycle(1)
        when 'r'
          # A nonzero offset samples every other entry, including custom themes.
          cycle(rand(1...Theme.available.size))
        else
          return false
        end
      else
        return false
      end
      true
    end

    # The currently-selected theme name (for live preview as the user cycles) — only
    # meaningful in the :theme section.
    def theme_value : String?
      @section == :theme ? @values[0] : nil
    end

    # Compare the working copy with the last load or successful save. Keep
    # raw commands and proxy credentials out of the cross-section summary.
    def pending_change(index : Int32) : {String, String}?
      field = fields[index]
      return if field.header || field.readonly || field.opener
      before, after = @baseline[index], @values[index]
      return if before == after
      {review_value(field, index, before), review_value(field, index, after)}
    end

    private def review_value(field : Field, index : Int32, value : String) : String
      return "(empty)" if value.empty?
      if (@section == :statusline && index == 1) || (@section == :editor && index == 0)
        return "(command)"
      end
      if @section == :network
        return "(invalid)" if index == NETWORK_PROXY_PROTOCOL && !PROXY_PROTOCOL_CHOICES.includes?(value)
        return "(hidden)" if index == NETWORK_PROXY_HOST && value.includes?('@')
      end
      field.choice_labels.try(&.[value]?) || value
    end

    def save : String
      SettingsView.save_all([self]).first
    end

    # Single-section and batch saves share the same validators and setters.
    # Validate every form before running any setter, then write the file once.
    # A failed write leaves applied edits live and available for retry.
    def self.save_all(forms : Array(SettingsView)) : {String, SettingsView?}
      return {"No pending changes", nil} if forms.empty?
      changes = [] of Proc(Nil)
      forms.each do |form|
        change = form.prepare_save
        return {change, form} if change.is_a?(String)
        changes << change
      end
      changes.each(&.call)
      ok = Settings.save
      forms.each(&.finish_save(ok))
      message = ok ? "settings saved" : "settings applied — could not save to #{Settings.path}"
      {message, nil}
    end

    protected def prepare_save : String | Proc(Nil)
      @saved = false
      @invalid_field = nil
      @applied = false
      case @section
      when :theme           then prepare_theme_save
      when :editor          then prepare_editor_save
      when :mouse           then prepare_mouse_save
      when :keys            then prepare_keys_save
      when :statusline      then prepare_statusline_save
      when :display         then prepare_display_save
      when :companion       then prepare_companion_save
      when :notifications   then prepare_notifications_save
      when :general         then prepare_general_save
      when :mcp             then prepare_mcp_save
      when :mcp_permissions then prepare_mcp_permissions_save
      when :mcp_features    then prepare_mcp_features_save
      else                       prepare_network_save
      end
    end

    private def prepare_theme_save : Proc(Nil)
      -> {
        Settings.theme = @values[0] # always one of THEME_FIELDS' choices (set only via cycle)
        nil
      }
    end

    private def prepare_editor_save : Proc(Nil)
      -> {
        Settings.editor = @values[0].strip # blank is valid → clears to $VISUAL/$EDITOR/vi
        Settings.editor_markdown = @values[1] == "on"
        Settings.pretty_bodies_default = @values[2] == "on"
        @values = editor_values
        nil
      }
    end

    private def prepare_mouse_save : Proc(Nil)
      -> {
        Settings.mouse = @values[0] == "on"
        Settings.mouse_drag = Settings.normalize_mouse_drag(@values[1])
        @values = mouse_values
        nil
      }
    end

    private def prepare_keys_save : Proc(Nil)
      -> {
        Settings.command_modifier = Settings.normalize_command_modifier(@values[0])
        Settings.editor_keyset = Settings.normalize_editor_keyset(@values[1])
        @values = keys_values
        nil
      }
    end

    private def prepare_statusline_save : String | Proc(Nil)
      iv = @values[2].strip.to_i?
      unless iv && iv >= 1
        @invalid_field = 2
        @status = "invalid interval"
        return "settings: invalid statusline interval #{@values[2].inspect} (seconds, min 1)"
      end
      to = @values[3].strip.to_i?
      unless to && to >= 1
        @invalid_field = 3
        @status = "invalid timeout"
        return "settings: invalid statusline timeout #{@values[3].inspect} (seconds, min 1)"
      end
      -> {
        Settings.statusline_enabled = @values[0] == "on"
        Settings.statusline_command = @values[1] # blank is valid (the row is simply not reserved)
        Settings.statusline_interval = iv
        Settings.statusline_timeout = to
        @values = statusline_values
        nil
      }
    end

    private def prepare_display_save : String | Proc(Nil)
      # A portable profile may reference a drawing that isn't installed here.
      # Only a newly chosen file has to pass validation for this save.
      if wallpaper_value != @baseline[DISPLAY_WALLPAPER] && !Settings::PICKER_WALLPAPERS.includes?(wallpaper_value)
        if (problem = CustomWallpaper.load(wallpaper_value)).is_a?(String)
          @invalid_field = DISPLAY_WALLPAPER
          @status = problem
          return "Picker wallpaper · #{problem}"
        end
      end
      kib = @values[DISPLAY_PREVIEW_KIB].strip.to_i?
      unless kib && kib >= 1
        @invalid_field = DISPLAY_PREVIEW_KIB
        @status = "invalid preview limit"
        return "settings: invalid preview body limit #{@values[DISPLAY_PREVIEW_KIB].inspect} (KiB, min 1)"
      end
      kib = kib.clamp(1, Settings::MAX_PREVIEW_BODY_KIB) # keep kib*1024 within Int32
      -> {
        Settings.history_list_order = Settings.normalize_history_list_order(@values[DISPLAY_LIST_ORDER])
        Settings.history_time_format = @values[DISPLAY_LIST_TIME] == "relative" ? "relative" : "absolute"
        Settings.history_preview = @values[DISPLAY_HISTORY_PREVIEW] == "on"
        Settings.probe_preview = @values[DISPLAY_PROBE_PREVIEW] == "on"
        Settings.issues_preview = @values[DISPLAY_ISSUES_PREVIEW] == "on"
        Settings.sitemap_expand_depth = Settings.normalize_sitemap_depth(@values[DISPLAY_SITEMAP_DEPTH].to_i? || Settings::DEFAULT_SITEMAP_EXPAND_DEPTH)
        Settings.default_detail_pane = @values[DISPLAY_DETAIL_PANE] == "response" ? "response" : "request"
        Settings.show_gutter = @values[DISPLAY_GUTTER] == "on"
        Settings.wrap_lines = @values[DISPLAY_WRAP] == "on"
        Settings.preview_body_kib = kib
        Settings.tab_numbers = @values[DISPLAY_TAB_NUMBERS] == "on"
        Settings.tab_slots = @values[DISPLAY_TAB_SLOTS] == "on"
        Settings.resource_meter = @values[DISPLAY_RESOURCE_METER] == "on"
        Settings.terminal_title = Settings.normalize_terminal_title(@values[DISPLAY_TERMINAL_TITLE])
        Settings.picker_wallpaper = @values[DISPLAY_WALLPAPER]
        @values = display_values
        nil
      }
    end

    private def prepare_companion_save : Proc(Nil)
      -> {
        Settings.companion = @values[0] == "on"
        Settings.companion_placement = Settings.normalize_companion_placement(@values[1])
        Settings.companion_motion = Settings.normalize_companion_motion(@values[2])
        Settings.companion_notices = @values[3] == "on"
        Settings.companion_replies = Settings.normalize_companion_replies(@values[4])
        @values = companion_values
        nil
      }
    end

    private def prepare_notifications_save : String | Proc(Nil)
      ret = @values[2].strip.to_i?
      unless ret && ret >= 1
        @invalid_field = 2
        @status = "invalid retention"
        return "settings: invalid notification retention #{@values[2].inspect} (count, min 1)"
      end
      -> {
        Settings.notify_bell = @values[0] == "on"
        Settings.notify_toast = @values[1] == "on"
        Settings.notify_retention = ret
        @values = [Settings.notify_bell? ? "on" : "off", Settings.notify_toast? ? "on" : "off", ret.to_s]
        nil
      }
    end

    private def prepare_general_save : String | Proc(Nil)
      if err = Settings.retention_error(@values[3])
        @invalid_field = 3
        @status = "invalid retention"
        return err
      end
      -> {
        Settings.clipboard_osc52 = @values[0] == "on"
        Settings.confirm_quit = @values[1] == "on"
        Settings.update_check_enabled = @values[2] == "on"
        Settings.retention_max_flows = @values[3].strip.to_i
        Settings.repeater_record_history = @values[4] == "on"
        @values = general_values
        nil
      }
    end

    private def prepare_mcp_save : Proc(Nil)
      -> {
        Settings.mcp_channels = @values[0] == "on"
        Settings.mcp_usage_log = @values[1] == "on"
        @values = mcp_values
        nil
      }
    end

    private def prepare_mcp_permissions_save : Proc(Nil)
      # Per group, never a rebuilt set: a key this gori does not draw (a newer gori's group)
      # stays denied rather than being dropped by a save from here.
      -> {
        Settings::MCP_PERMISSIONS.each_with_index do |perm, i|
          Settings.set_mcp_permission_state(perm.key, @values[i])
        end
        @values = mcp_permission_values
        nil
      }
    end

    private def prepare_mcp_features_save : Proc(Nil)
      # Per feature, never a rebuilt set: an unknown disabled key from a newer gori survives.
      -> {
        Settings::MCP_FEATURES.each_with_index do |feat, i|
          Settings.set_mcp_feature_enabled(feat.key, @values[i] == "on")
        end
        @values = mcp_feature_values
        nil
      }
    end

    private def prepare_network_save : String | Proc(Nil)
      if err = Settings.bind_host_error(@values[NETWORK_BIND_HOST])
        @invalid_field = NETWORK_BIND_HOST
        @status = "invalid bind IP"
        return err
      end
      port = @values[NETWORK_BIND_PORT].strip.to_i?
      unless port && 0 <= port <= 65535
        @invalid_field = NETWORK_BIND_PORT
        @status = "invalid port"
        return "settings: invalid bind port #{@values[NETWORK_BIND_PORT].inspect}"
      end
      proxy_fields_unchanged = @values[NETWORK_PROXY_PROTOCOL, 3] == @baseline[NETWORK_PROXY_PROTOCOL, 3]
      if proxy_fields_unchanged
        # A non-string declaration reads as a blank `upstream_proxy`; saving that blank would
        # retire the refusal, so it is refused until repaired, like an invalid string.
        if Settings.upstream_proxy_unparsed
          @invalid_field = NETWORK_PROXY_PROTOCOL
          @status = "invalid upstream proxy"
          return "settings: network.upstream_proxy must be a string"
        end
        up = @network_upstream_raw
      else
        up, proxy_error = Settings.build_upstream_proxy(
          @values[NETWORK_PROXY_PROTOCOL],
          @values[NETWORK_PROXY_HOST], @values[NETWORK_PROXY_PORT])
        if proxy_error
          @invalid_field = NETWORK_PROXY_PROTOCOL
          @status = "invalid upstream proxy"
          return proxy_error
        end
      end
      if err = Settings.upstream_proxy_error(up)
        @invalid_field = NETWORK_PROXY_PROTOCOL
        @status = "invalid upstream proxy"
        return err
      end
      proxy_ca = @values[NETWORK_PROXY_TLS_CA].strip
      if err = Settings.upstream_proxy_ca_error(proxy_ca)
        @invalid_field = NETWORK_PROXY_TLS_CA
        @status = "invalid proxy TLS CA"
        return err
      end
      prepare_network_limits(port, up, proxy_ca)
    end

    private def prepare_network_limits(port, up, proxy_ca) : String | Proc(Nil)
      ct = @values[NETWORK_CONNECT_TIMEOUT].strip.to_i?
      unless ct && ct >= 1
        @invalid_field = NETWORK_CONNECT_TIMEOUT
        @status = "invalid connect timeout"
        return "settings: invalid connect timeout #{@values[NETWORK_CONNECT_TIMEOUT].inspect} (seconds, min 1)"
      end
      it = @values[NETWORK_IO_TIMEOUT].strip.to_i?
      unless it && it >= 1
        @invalid_field = NETWORK_IO_TIMEOUT
        @status = "invalid idle timeout"
        return "settings: invalid idle timeout #{@values[NETWORK_IO_TIMEOUT].inspect} (seconds, min 1)"
      end
      cap = @values[NETWORK_CAPTURE_MAX].strip.to_i?
      unless cap && cap >= 1
        @invalid_field = NETWORK_CAPTURE_MAX
        @status = "invalid capture limit"
        return "settings: invalid capture limit #{@values[NETWORK_CAPTURE_MAX].inspect} (MiB, min 1)"
      end
      cap = cap.clamp(1, Settings::MAX_CAPTURE_MAX_MIB) # keep cap*1024*1024 within Int32 (never break the proxy)
      passthrough = passthrough_from_label(@values[NETWORK_TLS_PASSTHROUGH])
      if err = Settings.tls_passthrough_error(passthrough)
        @invalid_field = NETWORK_TLS_PASSTHROUGH
        @status = "invalid TLS passthrough host"
        return err
      end
      -> {
        # An explicit bind edit HERE supersedes a `-l`/`-p` launch override. That override is
        # process-only and invisible on this screen, and the rebind Runner#apply_settings performs
        # compares `effective_bind_*` — where the override wins — so leaving it in place made this
        # edit report "settings saved" while the proxy stayed on the flag's address, with no
        # in-session way to clear it. Only on an actual CHANGE: a save that left the bind alone
        # (an upstream-proxy or timeout edit) must not silently drop the override and yank the
        # proxy off the port the operator launched it on.
        if @values[NETWORK_BIND_HOST].strip != Settings.bind_host || port != Settings.bind_port
          Settings.cli_bind_host = nil
          Settings.cli_bind_port = nil
        end
        Settings.bind_host = @values[NETWORK_BIND_HOST].strip
        Settings.bind_port = port
        Settings.upstream_proxy = up
        Settings.upstream_proxy_ca = proxy_ca
        Settings.upstream_proxy_insecure = @values[NETWORK_PROXY_TLS_VERIFY] != "on"
        Settings.verify_upstream = @values[NETWORK_VERIFY_UPSTREAM] == "on"
        Settings.serve_landing = @values[NETWORK_SERVE_LANDING] == "on"
        Settings.connect_timeout_secs = ct
        Settings.io_timeout_secs = it
        Settings.capture_max_mib = cap
        Settings.http2 = @values[NETWORK_HTTP2]
        Settings.strip_alt_svc = @values[NETWORK_STRIP_ALT_SVC] == "on"
        Settings.strip_extended_connect = @values[NETWORK_STRIP_H2_CONNECT] == "on"
        Settings.strip_available_dictionary = @values[NETWORK_STRIP_DICTIONARY] == "on"
        Settings.tls_passthrough = passthrough
        Settings.probe_concurrency = @values[NETWORK_PROBE_HOSTS].to_i
        @values = network_values
        nil
      }
    end

    # Whether the last `save` ran its setters — the change is live in this session whether or
    # not it then reached disk, so the host still has to apply it.
    getter? applied = false

    protected def finish_save(ok : Bool) : Nil
      @applied = true
      @saved = ok
      @baseline = @values.dup if ok
      @status = ok ? "saved" : "save failed"
    end

    # The centred settings box for `area` — the exact Rect render draws into (so
    # hit-tests can be mapped against the same geometry render uses). The interior
    # holds `content_rows` rows (fields, or the THEME list viewport) plus 6 rows of
    # chrome (borders + a pad + the footer note block).
    def overlay_box(area : Rect) : Rect
      w = {area.w - 4, 64}.min
      h = content_rows(area) + 6
      # Empty when render would decline to draw (same guard as render below): a click
      # then falls through to !contains? and closes instead of focusing a field on an
      # undrawn card.
      return Rect.new(area.x, area.y, 0, 0) if w < 30 || area.h < h
      area.center(w, h)
    end

    # Interior content rows for `area`: one per field, or — in the THEME section — the
    # theme-list viewport (the list size, capped to THEME_LIST_MAX and to what the
    # terminal can fit, so a long list scrolls instead of demanding the whole screen).
    private def content_rows(area : Rect) : Int32
      return fields.size unless @section == :theme
      fit = {area.h - 6, 1}.max
      {Theme.available.size, THEME_LIST_MAX, fit}.min
    end

    # The row-index under (mx,my) within `box`, mirroring render's row loop. For fields
    # it's the field index; for the THEME list it's the absolute theme index (offset by
    # the scroll). nil outside the content rows or the box.
    def field_at(box : Rect, mx : Int32, my : Int32) : Int32?
      return nil unless box.contains?(mx, my)
      row = my - (box.y + 2)
      if @section == :theme
        vp = {box.h - 6, 1}.max
        return nil if row < 0 || row >= vp
        i = @theme_scroll + row
        return i < Theme.available.size ? i : nil
      end
      (0 <= row < fields.size) && !fields[row].header ? row : nil
    end

    # Act on a clicked row: focus a field, or — in the THEME section — select that
    # theme (the caller live-previews it). Index is clamped to the valid range.
    def set_field(idx : Int32) : Nil
      if @section == :theme
        names = Theme.available
        @values[0] = names[idx.clamp(0, names.size - 1)] unless names.empty?
        return
      end
      @focused = selectable(idx, 1)
      refresh_wallpapers if wallpaper_field?
      @cursor = @values[@focused].size
      @preedit = ""
    end

    def render(screen : Screen, area : Rect, *, standalone : Bool = true) : Nil
      box = overlay_box(area)
      return if box.w < 30 || area.h < box.h
      Frame.card(screen, box, "SETTINGS · #{@section.to_s.upcase}", border: Theme.border_focus)
      if @section == :theme
        render_theme_list(screen, box)
      else
        render_fields(screen, box)
      end
      render_footer(screen, box, standalone)
    end

    private def render_fields(screen : Screen, box : Rect) : Nil
      # The overlay's centered card: draw the fields into the interior (1-col inset, 2 rows
      # below the title). The Settings tab calls render_fields_into against its own content
      # rect — SAME field drawing, so overlay and tab can never diverge visually.
      render_fields_into(screen, Rect.new(box.x + 1, box.y + 2, box.w - 2, fields.size), @focused)
    end

    # Draw this section's fields into `rect`, one row per field starting at rect.y, and
    # highlight `focused_idx` (-1 = focus is elsewhere, e.g. another stacked section in the
    # Settings tab: no row is lit and no input caret is drawn). `viewport` bounds the
    # visible rows (top + bottom clip) — the Settings tab passes its scrolled content rect
    # so a block that starts above/below the pane is clipped; the overlay lets it default to
    # `rect` (block == viewport, no extra clipping). Shared by the overlay and the tab.
    def render_fields_into(screen : Screen, rect : Rect, focused_idx : Int32, viewport : Rect = rect) : Nil
      flds = fields
      label_w = flds.reject(&.header).max_of { |f| Screen.draw_width(f.label) }
      flds.each_with_index do |field, i|
        ry = rect.y + i
        next if ry < viewport.y
        break if ry >= viewport.bottom
        if field.header
          screen.fill(Rect.new(rect.x, ry, rect.w, 1), Theme.panel)
          screen.text(rect.x + 2, ry, "─ #{field.label} ─", Theme.muted, Theme.panel, width: {rect.w - 2, 1}.max)
          next
        end
        focused = i == focused_idx
        bg = focused ? Theme.accent_bg : Theme.panel
        screen.fill(Rect.new(rect.x, ry, rect.w, 1), bg)
        screen.cell(rect.x, ry, focused ? '▎' : ' ', Theme.accent, bg)
        screen.text(rect.x + 2, ry, field.label, focused ? Theme.text_bright : Theme.text, bg)
        vx = rect.x + 2 + label_w + 3
        wallpaper = @section == :display && i == DISPLAY_WALLPAPER
        # Reclaim the gap after the label on narrow screens for the name and position.
        vx = rect.x + 2 + Screen.draw_width(field.label) + 3 if wallpaper && rect.right - vx < 12
        screen.text(vx - 2, ry, "›", focused ? Theme.accent : Theme.muted, bg)
        vw = {rect.right - vx, 1}.max
        if wallpaper
          draw_wallpaper_value(screen, vx, ry, vw, focused, bg)
          next
        end
        render_field_value(screen, field, @values[i], vx, ry, vw, focused, bg,
          disabled: disabled_field?(i))
        draw_bind_run_note(screen, i, vx, ry, rect.right, focused, bg)
      end
    end

    private def draw_wallpaper_value(screen, x, y, width, focused, bg) : Nil
      status = ""
      color = focused ? Theme.text_bright : Theme.text
      if choices = @wallpaper_choices
        if index = choices.index(wallpaper_value)
          status = "#{index + 1}/#{choices.size}"
        else
          status = "(missing)"
          color = Theme.yellow
        end
      end
      room = status.empty? ? width : width - status.size - 2
      label = CustomWallpaper.label(wallpaper_value, room)
      label += "  " unless label.empty? || status.empty?
      screen.text(x, y, Screen.fit(label + status, width), color, bg)
    end

    # These rows edit the GLOBAL default, so a `-p` flag or a project pin leaves the proxy on
    # another port than the one shown. Drawn after the typed text (past the caret cell while
    # editing) and only where it fits whole, so it never covers the value.
    private def draw_bind_run_note(screen : Screen, i : Int32, vx : Int32, ry : Int32,
                                   right : Int32, focused : Bool, bg : Color) : Nil
      # A cleared field shows its placeholder where the note would go.
      return if @values[i].empty?
      return unless @section == :network && i <= NETWORK_BIND_PORT && (live = @live_bind.try(&.call))
      return unless note = Settings.bind_run_note(i == NETWORK_BIND_PORT, @values[i], live)
      nx = vx + Screen.display_width(@values[i] + (focused ? @preedit : "")) + (focused ? 2 : 1)
      screen.text(nx, ry, note, Theme.muted, bg) if nx + note.size < right
    end

    # The value column of one field: a choice cycle, a bool toggle, the editable line
    # (focused), the hint (empty + unfocused), or the plain value.
    private def render_field_value(screen : Screen, field : Field, value : String,
                                   vx : Int32, ry : Int32, vw : Int32, focused : Bool, bg : Color,
                                   *, disabled : Bool = false) : Nil
      if disabled
        screen.text(vx, ry, "—", Theme.muted, bg, width: vw)
      elsif field.opener # an action row: show its summary (display-only), accent to signal ↵ opens it
        screen.text(vx, ry, value, focused ? Theme.text_bright : Theme.accent, bg, width: vw)
      elsif choices = field.choices
        unless choices.includes?(value)
          screen.text(vx, ry, value, Theme.yellow, bg, width: vw)
          return
        end
        # List the options left-to-right; the active one is emphasised (◉ + bright).
        cx = vx
        left = vw
        choices.each do |opt|
          break if left <= 0
          on = opt == value
          seg = "#{on ? '◉' : '◯'} #{field.choice_labels.try(&.[opt]?) || opt}"
          screen.text(cx, ry, seg, on ? Theme.text_bright : Theme.muted, bg, width: left)
          adv = Screen.draw_width(seg) + 2
          cx += adv
          left -= adv
        end
      elsif field.bool
        on = value == "on"
        glyph = if field.checkbox
                  on ? "[✓] on" : "[ ] off"
                else
                  on ? "◉ on" : "◯ off"
                end
        col = focused ? Theme.text_bright : (on ? Theme.green : Theme.muted)
        screen.text(vx, ry, glyph, col, bg, width: vw)
        if note = field.summary
          nx = vx + Screen.draw_width("[ ] off") + 2
          nw = vx + vw - nx
          screen.text(nx, ry, note, Theme.muted, bg, width: nw) if nw > 0
        end
      elsif focused
        screen.input_line(vx, ry, value, @cursor, @preedit, Theme.text_bright, bg, width: vw)
      elsif value.empty?
        screen.text(vx, ry, Hotkeys.retag(field.hint), Theme.muted, bg, width: vw)
      else
        screen.text(vx, ry, value, Theme.text, bg, width: vw)
      end
    end

    # The THEME section: a vertical, scrollable list of theme names (built-ins + user
    # themes), each with a swatch previewing its own palette. The selected row is
    # kept on screen by following it within the viewport.
    property on_theme_scroll : Proc(Nil)?

    private def render_theme_list(screen : Screen, box : Rect) : Nil
      names = Theme.available
      return if names.empty?
      sel = names.index(@values[0]) || 0
      vp = {box.h - 6, 1}.max # interior list rows (box.h == vp + 6 — see overlay_box)
      # Scroll-follow over `names`, the list the row loop below walks. Twin of the Setup
      # wizard's theme list — see there for why the clamp-then-follow order this replaced
      # lands on the same offset.
      @theme_scroll = Viewport.scroll_to_show(sel, @theme_scroll, vp, names.size)

      list_top = box.y + 2
      vp.times do |row|
        i = @theme_scroll + row
        break if i >= names.size
        Frame.theme_row(screen, box.x + 1, list_top + row, box.w - 2, names[i], i == sel)
      end
      # The shared gauge on the card's own hairline, replacing the ▲/▼/↕ glyphs this list used
      # to paint into its last interior column — an affordance that existed nowhere else in
      # gori, said only "there is more" rather than how much, and cost a column the swatch
      # now gets back.
      Frame.scroll_gauge(screen, Rect.new(box.x + 1, list_top, box.w - 2, vp),
        names.size, @theme_scroll, true, Theme.panel) do |pos|
        @theme_scroll = pos.top
        set_field(pos.row)
        @on_theme_scroll.try(&.call)
      end
    end

    # The two-row footer block: the note (save status / focused field's hint) on its OWN
    # row, the keybind hint right-aligned on the row below. They MUST NOT share a row —
    # a field hint is routinely wider than the gap left by the right-aligned keybinds, so
    # drawing both on one row painted the hint under the keybind text and the two read as
    # one garbled string ("which pane a fresh↑/↓ field · ↵ save · …"). overlay_box already
    # budgets 3 footer rows (blank + note + keybinds — see content_rows + 6), so the note
    # row costs no extra height and gets the full interior width.
    private def render_footer(screen : Screen, box : Rect, standalone : Bool) : Nil
      note_y = box.bottom - 3
      hint_y = box.bottom - 2
      iw = {box.right - (box.x + 3) - 1, 0}.max # interior width so long hints can't bleed past the box border
      if status = @status
        color = status.starts_with?("invalid") || status.starts_with?("save failed") ? Theme.yellow : Theme.green
        screen.text(box.x + 3, note_y, "• #{status}", color, Theme.panel, width: iw)
      elsif @section == :theme
        names = Theme.available
        note = "theme #{(names.index(@values[0]) || 0) + 1}/#{names.size}"
        link = " · https://gori.hahwul.com/themes/"
        note += link if note.size + link.size <= iw
        screen.text(box.x + 3, note_y, note, Theme.muted, Theme.panel, width: iw)
      else
        screen.text(box.x + 3, note_y, Hotkeys.retag(fields[@focused].hint), Theme.muted, Theme.panel, width: iw)
      end
      return unless standalone # The shell renders the shortcuts for SettingsOverlay.
      hint = @section == :theme ? "↑/↓ select · r random · ↵ apply · esc close" : "↑/↓ field · ↵ save · ^R reset · esc close"
      hx = {box.right - hint.size - 2, box.x + 1}.max # never start left of the box interior
      screen.text(hx, hint_y, hint, Theme.muted, Theme.panel, width: {box.right - hx - 1, 0}.max)
    end
  end

  # The dedicated per-section settings CARD on the Overlay seam (@overlay is :settings).
  # SettingsView itself stays a plain form engine because three surfaces share it — this
  # card, the Preferences modal's inline sections (render_fields_into) and the project
  # picker's theme card — and only one of them is a Runner modal. So the modal is this
  # thin Overlay around it rather than the engine itself.
  #
  # In-app only the THEME section reaches the card: open_settings routes every other
  # section into the Preferences modal. It still drives any section, so the opener-row and
  # save paths below are the engine's, not theme-specific.
  #
  # Runner coupling is injected at the open-site: a saved section is live-applied by the
  # shell (apply_settings_saved), ^R raises the reset confirm, ↑/↓/←/→ live-preview the
  # theme being cycled, an opener row hands off to its own editor, and ^P leaves for the
  # command palette.
  class SettingsOverlay < Overlay
    property on_palette : Proc(Nil)?
    property on_preview : Proc(Nil)?
    property on_reset : Proc(Nil)?
    property on_save : Proc(Symbol, String, Nil)?
    property on_open_editor : Proc(Symbol, Nil)?

    getter view : SettingsView

    def initialize(section : Symbol = :theme)
      @view = SettingsView.new
      @view.on_theme_scroll = -> { preview }
      @view.reload(section)
    end

    def section : Symbol
      @view.section
    end

    # The theme being previewed (nil outside :theme) — the shell's live-preview closure
    # reads it rather than the overlay applying a theme itself.
    def theme_value : String?
      @view.theme_value
    end

    # Run by the ^R confirm's action, which the shell owns (the confirm outlives one key).
    def reset_to_defaults : Nil
      @view.reset_to_defaults
    end

    # --- Overlay contract (see overlay.cr) ---
    def key : OverlayKind
      OverlayKind::Settings
    end

    def title : String
      "SETTINGS"
    end

    def shortcut_hints : HintRow
      return HintRow.discard if @discard_armed && (section == :theme || !@view.focused_opener)
      row = HintRow.new
      if section == :theme
        row.arrows("Select", :primary)
        row.add("r", "Random")
        row.enter("Apply", :essential)
      else
        row.arrows("Field", :primary)
        @view.field_shortcuts(row)
      end
      row.add("Ctrl+R", "Reset", compact: "^R")
      row.add("Esc", @discard_armed ? "Discard" : "Close", :exit)
      row
    end

    def render(screen : Screen, area : Rect) : Nil
      @view.render(screen, area, standalone: false)
    end

    # SettingsView returns an EMPTY rect where render declines to draw, so a click there
    # falls through to !contains? and closes instead of focusing a field on an undrawn card.
    def overlay_box(area : Rect) : Rect?
      @view.overlay_box(area)
    end

    def set_preedit(text : String) : Nil
      @view.set_preedit(text)
    end

    # ↑/↓ and the wheel share this — in :theme the section's single field IS the list, so
    # this scrolls the theme selection and previews it.
    def move(step : Int32) : Nil
      @discard_armed = false
      @view.move_field(step)
      preview
    end

    @discard_armed = false

    # ↑/↓ pick a field, type to edit, ↵ save (persist + apply), esc close, ^P palette.
    def handle_key(ev : Termisu::Event::Key) : Symbol
      key = ev.key
      if key.escape?
        return discard_or_cancel
      end
      @discard_armed = false
      if ev.ctrl? && key.lower_p?
        on_palette.try(&.call)
      elsif ev.ctrl? && key.lower_r?
        # ^R (not a bare letter — those are typed into the focused field) reverts the
        # section to its factory defaults, gated behind a confirm like the tab-bar reset.
        on_reset.try(&.call)
      elsif key.enter?
        activate
      elsif section == :theme
        preview if @view.handle_theme_key(ev)
      else
        handle_field_key(ev)
      end
      :stay
    end

    private def discard_or_cancel : Symbol
      armed = @discard_armed
      @discard_armed = false
      return :cancel if armed || !@view.dirty?
      @discard_armed = true
      :stay
    end

    def handle_double_click(area : Rect, mx : Int32, my : Int32) : Symbol
      box = @view.overlay_box(area)
      return :stay if @discard_armed && !box.contains?(mx, my)
      super
    end

    def takes_pasted?(ev : Termisu::Event::Key) : Bool
      section != :theme && super && !ev.key.escape?
    end

    # ↑/↓ move between fields and ←/→ flip a toggle, cycle a choice or move
    # the caret. ⌫/Del and any printable edit the focused field.
    private def handle_field_key(ev : Termisu::Event::Key) : Nil
      key = ev.key
      c = ev.char || key.to_char
      if key.up?
        move(-1)
      elsif key.down?
        move(1)
      elsif key.left?
        @view.toggle_or_move(-1)
        preview
      elsif key.right?
        @view.toggle_or_move(1)
        preview
      elsif act = SettingsView.edit_action(ev)
        @view.edit(act)
      elsif c && !c.control? && !ev.ctrl? && !ev.alt? # termisu reads Tab as '\t'
        @view.insert(c)
        @view.set_preedit("")
        preview
      end
    end

    # A click outside dismisses; a row click focuses that field, opens an action row's
    # sub-editor (mouse parity with ↵), or live-previews a clicked theme.
    def handle_click(area : Rect, mx : Int32, my : Int32) : Symbol
      box = @view.overlay_box(area)
      return discard_or_cancel unless box.contains?(mx, my)
      @discard_armed = false
      if idx = @view.field_at(box, mx, my)
        @view.set_field(idx)
        if opener = @view.focused_opener
          on_open_editor.try(&.call(opener))
        else
          preview # clicking a theme row live-previews it (no-op outside :theme)
        end
      end
      :stay
    end

    # ↵: an action row (e.g. "Host overrides") opens its sub-editor instead of saving
    # the section — the sub-editor persists on its own. Any other row saves, and the shell
    # live-applies the section through apply_settings_saved so the Preferences modal and
    # this card can't drift.
    private def activate : Nil
      if opener = @view.focused_opener
        on_open_editor.try(&.call(opener))
        return
      end
      msg = @view.save
      on_save.try(&.call(@view.section, msg))
    end

    private def preview : Nil
      on_preview.try(&.call)
    end
  end
end
