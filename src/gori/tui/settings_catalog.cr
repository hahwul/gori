module Gori::Tui
  # The ONE list of settings sections. Both surfaces read it, so they can't drift:
  #   - the Ctrl-P palette registers a `settings.*` verb per entry (verbs/core.cr)
  #   - the Settings tab builds its grouped sub-tabs from the same entries
  # Adding a section is a single row here — it then appears in both places.
  #
  # Before this existed the section symbol lived only inside each verb's handler
  # closure (unreadable as data), and "what sections exist" was duplicated across the
  # palette verbs, SettingsView::SECTIONS, and the Runner dispatch. This lifts the
  # identity into data so the tab can enumerate sections the same way the palette does.
  module SettingsCatalog
    # `kind` decides how the Settings tab presents the section:
    #   :form   → editable inline via the shared SettingsView field engine
    #   :opener → a single row whose ↵ opens the section's dedicated overlay
    #             (theme list, tabs/env/hotkeys editors) — reusing open_settings.
    #   :action → a single row whose ↵ asks the HOST to run one verb (the factory reset).
    #             Neither a form to edit nor an editor to open; the row shows `desc`, since
    #             the group subheader already carries `title`.
    # `sym` is the argument passed to open_settings (also the section's identity);
    # `id`/`desc` are the palette verb's id + description (kept verbatim); `title` is
    # the short label used for the sub-tab group members and section subheaders.
    # `in_tab` is false for a section reachable another way (Host overrides lives as an
    # opener FIELD inside Network) so it still gets a palette verb but no tab row.
    record Section,
      sym : Symbol,
      id : String,
      title : String,
      desc : String,
      group : Symbol,
      kind : Symbol,
      in_tab : Bool = true,
      # Whether ^R on this row has a factory default to restore. False for the two openers
      # that hold operator DATA rather than preferences — Env's values and the hostname map
      # have no "default" beyond empty, and silently emptying them from a row that only says
      # "↵ open" is not a reset anyone asked for. They are still cleared by the FULL factory
      # reset, which says so.
      resettable : Bool = true,
      # Extra words the palette's typed search finds this section by (`Definition#keywords`):
      # the names an operator types that the title does not say, "vim" for Keys above all.
      keywords : Array(String) = [] of String

    # The Settings tab's sub-tab strip, in display order. Each group gathers the
    # catalog sections tagged with its symbol (see `sections_in`).
    GROUPS = [
      {:general, "General"},
      {:appearance, "Appearance"},
      {:editor, "Editor & Keys"},
      {:network, "Network & Tabs"},
      {:ai, "AI"},
    ]

    # Every settings section. Order here is the palette registration order (grouped, so
    # the Ctrl-P listing reads grouped too) and the within-group order in the tab.
    SECTIONS = [
      # General
      Section.new(:general, "settings.general", "General",
        "System clipboard, confirm-before-quit, and the startup update check", :general, :form),
      Section.new(:notifications, "settings.notifications", "Notifications",
        "Terminal bell + toast on background results, and how many notifications are kept", :general, :form),
      Section.new(:statusline, "settings.statusline", "Statusline",
        "Run a command periodically and show its output as a bottom status line", :general, :form),
      # Last row of the first group: reachable without hunting, but not sitting between two
      # fields where a stray ↵ finds it.
      Section.new(:reset_all, "settings.reset", "Reset",
        "Restore every setting to its factory default", :general, :action),
      # Appearance
      Section.new(:theme, "settings.theme", "Theme",
        "Switch the TUI colour theme (built-ins + your own from ~/.gori/themes/*.json)", :appearance, :opener,
        keywords: ["dark mode", "light mode"]),
      # One section for what used to be Display + Layout; settings.json keeps both keys.
      Section.new(:display, "settings.display", "Display",
        "List order, time and previews, message-pane rendering, tab bar and window chrome", :appearance, :form,
        keywords: %w[layout preview gutter wrap sitemap tab title meter wallpaper background picker]),
      Section.new(:companion, "settings.companion", "Companion",
        "Miss Ring — the mascot in the body's bottom-right corner, her motion, and her notices", :appearance, :form),
      # Editor & Keys
      Section.new(:editor, "settings.editor", "Editor",
        "Set the external editor opened by ^E in editable fields", :editor, :form),
      # Distinct from Hotkeys below: Keys sets WHICH MODIFIER fronts gori's built-in
      # shortcut family (the chords a hardcoded guard claims before the keymap), while
      # Hotkeys rebinds individual actions. Neither belongs in Editor — that section is
      # text-editing prefs.
      Section.new(:keys, "settings.keys", "Keys",
        "Pick the modifier for gori's built-in shortcuts (^P ^N ^W ^1-9) and the editor keyset (helix-ish / vim-ish)", :editor, :form,
        keywords: %w[vim helix keyset keybindings modifier option]),
      # Mouse sits beside Keys, not in Editor: both configure INPUT, and the Mouse toggle spent
      # its life as a lone row under "Editor" — the one heading an operator looking for pointer
      # behaviour would not open. It brings the drag-release mode with it.
      Section.new(:mouse, "settings.mouse", "Mouse",
        "Click/scroll navigation, and whether releasing a drag also copies the selection", :editor, :form),
      Section.new(:env, "settings.env", "Env",
        "Global environment variables you can reference in requests", :editor, :opener, resettable: false,
        keywords: %w[environment variables]),
      # Operator DATA like Env's values (#1154): the list the USER_AGENT generators draw from.
      # Its default — the built-in list — is reached by emptying it, not by ^R.
      Section.new(:user_agents, "settings.user-agents", "User-Agents",
        "Your own list for $GEN.USER_AGENT — replaces the built-in browser list", :editor, :opener, resettable: false),
      Section.new(:hotkeys, "settings.hotkeys", "Hotkeys",
        "Rebind keyboard shortcuts (press a key) + pick an OS default profile", :editor, :opener,
        keywords: %w[keybindings keymap shortcuts rebind]),
      # Network & Tabs
      Section.new(:network, "settings.network", "Network",
        "Edit the proxy bind address + upstream proxy", :network, :form,
        keywords: %w[proxy port bind listen upstream socks]),
      Section.new(:tabs, "settings.tabs", "Tabs",
        "Customize the top tab bar — one ordered list, the top nine are the slots", :network, :opener),
      # Reachable via the Network section's "Host overrides" opener field, so it
      # keeps its palette verb but is not given its own tab row (in_tab: false). The
      # keywords keep the section's old name findable ("Hostnames").
      Section.new(:hosts, "settings.host-overrides", "Host overrides",
        "Edit global hostname overrides — a /etc/hosts mapping hosts to IPs the proxy dials", :network, :opener, in_tab: false, resettable: false,
        keywords: %w[hostnames hosts]),
      # AI: how gori talks to the coding agents attached over MCP (#1090). Its own group,
      # not a row under Network — an operator looking for "how do I message my agent" should
      # not have to open the proxy-address section to find it.
      #
      # "MCP server", not "Agent messaging": the section is the `mcp` object of settings.json,
      # one row per key, and since the usage log joined it the old name covered half of it.
      # The keywords keep that name, and both rows, findable from the palette.
      Section.new(:mcp, "settings.mcp", "MCP server",
        "How the gori mcp server behaves — the claude/channel push for \"Tell the agent…\" messages, and the opt-in usage log behind gori mcp --usage", :ai, :form,
        keywords: %w[agent messaging channel channels usage log]),
      # What an attached agent may DO: coarse switches over groups of `gori mcp` tools. All on
      # by default, which is what gori mcp served before they existed.
      Section.new(:mcp_permissions, "settings.mcp-permissions", "MCP permissions",
        "Which tool groups an agent attached over gori mcp may use — send traffic, intercept control, project edits, scope & sandbox, project management, local commands; reading the capture is always allowed", :ai, :form),
      # Which workbench tabs/feature toolsets `gori mcp` exposes at all (both reads and writes).
      # All on by default; unchecking a tab hides its tools from `tools/list`.
      Section.new(:mcp_features, "settings.mcp-features", "MCP features",
        "Choose which tabs and feature toolsets gori mcp exposes — uncheck a tab to hide its tools from tools/list", :ai, :form,
        keywords: %w[mcp tools tabs issues jwt cookie fuzzer miner oast probe rewriter]),
    ]

    # The tab rows for one group, in catalog order (skips in_tab: false sections).
    def self.sections_in(group : Symbol) : Array(Section)
      SECTIONS.select { |s| s.in_tab && s.group == group }
    end
  end
end
