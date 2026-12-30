# `gori mcp` — the Model Context Protocol server over stdio, plus the `--install`
# helper that writes the server entry into an agent's config. Reopens Gori::CLI; the
# argv dispatch that reaches these lives in cli.cr.
module Gori::CLI
  # What `--pin-project` withholds: every tool that rebinds the server or reads a project
  # other than the bound one (#1508). Folded into `--tools` as subtractions, so the banner,
  # the empty-catalogue refusal and `tools/list` all see it through the one filter.
  MCP_PIN_EXCLUDES = %w[list_projects switch_project create_project delete_project
    import_project export_project diff_projects]

  # The global --config and version scans skip separate values of these options.
  private MCP_VALUE_OPTIONS = %w[--db --project --workspace --tools --since --approval-fd]

  private def self.check_mcp_values(args : Array(String), on_arg_error : Proc(String, NoReturn)) : Nil
    # OptionParser consumes even a following --read-only as a required value.
    # Leave --project=--read-only and subtraction patterns like --tools -get_* intact.
    args.each_with_index do |flag, i|
      break if flag == "--"
      next unless MCP_VALUE_OPTIONS.includes?(flag) && (value = args[i + 1]?)
      if value.starts_with?("--") || value.in?("-h", "-v", "-V")
        on_arg_error.call("gori mcp: missing value for #{flag} (use #{flag}=VALUE for a literal flag)")
      end
    end
  end

  # `gori mcp` starts a Model Context Protocol server over stdio (JSON-RPC 2.0):
  # an AI client (Claude Desktop / Claude Code) spawns it and queries gori's
  # captured data + drives repeaters. STDOUT is the protocol channel, so EVERYTHING
  # else (logs, the resolved-db banner, errors) goes to STDERR.

  private def self.parse_mcp_options(args : Array(String), *,
                                     on_arg_error : Proc(String, NoReturn) = ->(message : String) { abort(message) })
    db_path = nil.as(String?)
    project = nil.as(String?)
    workspace = nil.as(String?)
    insecure_upstream = false
    read_only = false
    tools_spec = nil.as(String?)
    approval_fd = nil.as(String?)
    use_active_project = false
    no_project = false
    pin_project = false
    # A LIST, not a single slot: `gori mcp --install-claude-code --install-codex` is what
    # someone who runs two agents types, and the last-one-wins slot this used to be
    # configured Codex alone and said nothing about the client it skipped — the same
    # "accepted, then quietly discarded" failure MCP::Install.build_args documents for the
    # selector flags, spent on a whole client instead of one flag.
    install_targets = [] of String
    usage = false
    usage_since = nil.as(String?)
    usage_json = false

    parser = option_parser("gori mcp", on_error: on_arg_error) do |p|
      p.banner = "Usage: gori mcp [options]\n\n" \
                 "Start an MCP (Model Context Protocol) server over stdio. An AI client\n" \
                 "spawns this and talks JSON-RPC on stdin/stdout. With no --db/--project,\n" \
                 "a Git workspace is path-bound to its own project (--workspace binds any\n" \
                 "directory the same way). Outside a workspace the server starts unbound\n" \
                 "so the agent can list/create/switch projects.\n" \
                 "Pass --use-active-project to serve the active TUI/MRU project instead."
      p.on("--db=PATH", "Serve this SQLite db (overrides --project)") do |v|
        db_path = mcp_option_value("--db", v, db_path, on_arg_error)
      end
      p.on("--project=NAME", "Serve a named project's db") do |v|
        project = mcp_option_value("--project", v, project, on_arg_error)
      end
      p.on("--workspace=DIR", "Serve the project bound to DIR (Git or not), creating it on first use") do |v|
        workspace = mcp_option_value("--workspace", v, workspace, on_arg_error)
      end
      p.on("--use-active-project", "Ignore the current Git workspace and serve the active TUI/MRU project") { use_active_project = true }
      p.on("--no-project", "Start unbound even inside a Git workspace (agent picks via list/create/switch)") { no_project = true }
      p.on("--insecure-upstream", "Skip upstream TLS verification for every tool that sends to a target (send_request, fuzz, grpc_reflect, session refresh, …); OAST servers are always verified") { insecure_upstream = true }
      p.on("--read-only", "Disable action tools and open the selected project without a writer.\n" \
                          "While unbound, create_project can still create files or update project metadata.") { read_only = true }
      p.on("--approval-fd=FD", "Review pending approvals over a private inherited Unix socket pair (trusted host only)") do |v|
        approval_fd = mcp_option_value("--approval-fd", v, approval_fd, on_arg_error)
      end
      p.on("--tools=SPEC", mcp_tools_help) do |v|
        tools_spec = mcp_option_value("--tools", v.strip, tools_spec, on_arg_error)
      end
      p.on("--pin-project", "Keep the server on the project it starts with: withhold #{MCP_PIN_EXCLUDES.join(", ")}") { pin_project = true }
      p.on("--install-agy", "Install gori as an MCP server in Antigravity (~/.gemini/config/mcp_config.json)") { install_targets << "agy" }
      p.on("--install-codex", "Install gori as an MCP server in Codex (~/.codex/config.toml)") { install_targets << "codex" }
      p.on("--install-claude", "Install gori as an MCP server in Claude Desktop config") { install_targets << "claude" }
      p.on("--install-claude-code", "Install gori as an MCP server in Claude Code (~/.claude.json, or $CLAUDE_CONFIG_DIR)") { install_targets << "claude-code" }
      p.on("--install-grok", "Install gori as an MCP server in Grok (~/.grok/config.toml)") { install_targets << "grok" }
      p.on("--install-hermes", "Install gori as an MCP server in Hermes ($HERMES_HOME, default ~/.hermes/config.yaml)") { install_targets << "hermes" }
      p.on("--install-pi", "Install gori as an MCP server in Pi ($PI_CODING_AGENT_DIR, default ~/.pi/agent/mcp.json; requires an MCP adapter)") { install_targets << "pi" }
      p.on("--usage", "Print what the usage log recorded and exit, starting no server (the log is off by default: Settings › AI › MCP server, or mcp.usage_log in settings.json)") { usage = true }
      p.on("--since=AGE", "With --usage: how far back to read: 24h, 7d (default: #{MCP_USAGE_DEFAULT_SINCE}), or all") do |v|
        usage_since = mcp_option_value("--since", v, usage_since, on_arg_error)
      end
      p.on("--json", "With --usage: print the report as JSON") { usage_json = true }
    end
    check_mcp_values(args, on_arg_error)
    if error = extra_args_error("mcp", stray_args(parser, args), parser)
      on_arg_error.call(error)
    end

    server = {db_path: db_path, project: project, workspace: workspace, approval_fd: approval_fd,
              insecure_upstream: insecure_upstream, read_only: read_only, tools_spec: tools_spec,
              use_active_project: use_active_project, no_project: no_project, pin_project: pin_project}
    # A report, not a server: every serving and install flag beside it would be accepted and
    # then quietly discarded, which is the failure `install_targets` above was made a list for.
    if usage
      serving = server.values.any? { |flag| flag } || !install_targets.empty?
      abort "gori mcp: --usage prints a report and starts no server; it takes only --since and --json" if serving
      run_mcp_usage(usage_since.try(&.itself) || MCP_USAGE_DEFAULT_SINCE, usage_json)
      return
    elsif usage_since || usage_json
      abort "gori mcp: --since and --json apply to --usage"
    end

    server.merge(install_targets: install_targets)
  end

  private def self.run_mcp(args : Array(String), *,
                           on_arg_error : Proc(String, NoReturn) = ->(message : String) { abort(message) }) : Nil
    opts = parse_mcp_options(args, on_arg_error: on_arg_error) || return
    db_path = opts[:db_path]
    project = opts[:project]
    workspace = opts[:workspace]
    approval_fd = opts[:approval_fd]
    insecure_upstream = opts[:insecure_upstream]
    read_only = opts[:read_only]
    tools_spec = opts[:tools_spec]
    use_active_project = opts[:use_active_project]
    no_project = opts[:no_project]
    pin_project = opts[:pin_project]
    install_targets = opts[:install_targets]

    if conflict = mcp_workspace_conflict(workspace, db_path, project, use_active_project, no_project)
      abort conflict
    end
    if use_active_project && (db_path.try(&.presence) || project.try(&.presence))
      abort "gori mcp: --use-active-project cannot be combined with --db/--project"
    end
    if no_project && (db_path.try(&.presence) || project.try(&.presence) || use_active_project || pin_project)
      abort "gori mcp: --no-project cannot be combined with --db/--project/--use-active-project/--pin-project"
    end

    # Parsed BEFORE anything opens a store or writes a config: a misspelled pattern must
    # abort while the operator is still looking at the terminal. Left silent it produces a
    # server advertising a handful of tools, which an agent cannot tell from a gori that
    # simply does not have the feature.
    tool_filter = nil.as(MCP::ToolFilter?)
    # An install with no `--tools` writes the default profile, so that is the spec checked here:
    # the refusals below must judge the server the client will actually spawn.
    tools_spec ||= MCP::Install::DEFAULT_TOOLS unless install_targets.empty?
    # The pin rides on the spec as subtractions; a pin alone is a leading subtraction, which
    # starts from the whole catalogue (`ToolFilter.parse`).
    filter_spec = tools_spec
    filter_flags = nil.as(String?)
    if pin_project
      filter_flags = [filter_spec.try { |s| "--tools=#{s}" }, "--pin-project"].compact.join(' ')
      filter_spec = [filter_spec, MCP_PIN_EXCLUDES.join(',') { |t| "-#{t}" }].compact.join(',')
    end
    if spec = filter_spec
      # Resolved against the WHOLE catalogue, never against the read-only subset. The two
      # flags describe different things — `--tools` names tools, `--read-only` withholds
      # them — and folding the gate into the name table made every action tool read as a
      # MISSPELLING: `--read-only --tools='list_*,get_*,send_request'`, the example in this
      # command's own `--tools` help, aborted with `"send_request" matches no tool`, which
      # sent the operator hunting for a typo in a name they had spelled correctly. The gate
      # is applied after the spec resolves, exactly where it is applied everywhere else
      # (`Tools#list`).
      case parsed = MCP::ToolFilter.parse(spec, MCP::Tools::TOOL_NAMES,
        MCP::Tools::TOOL_DEPENDENCIES, filter_flags)
      in String          then abort parsed
      in MCP::ToolFilter then tool_filter = parsed
      end
    end
    # …and the "you would advertise nothing" refusal the filter makes on its own, for the
    # one way the gate can still empty the set: a spec that names only action tools on a
    # read-only server. Said with the reason, because the names in it are all real.
    advertised = MCP::Tools.served_names(tool_filter, !read_only)
    if tool_filter && advertised.empty?
      abort "gori mcp: --tools=#{tools_spec} selects only tools that --read-only disables, " \
            "so the server would advertise nothing. Name a read tool, or drop --read-only."
    end

    unless install_targets.empty?
      abort "gori mcp: --approval-fd cannot be installed" if approval_fd
      # Settings.path_override is `--config`, already stripped from argv by CLI.run before
      # dispatch — so run_mcp never sees the flag and can only read it back from here.
      if pin_project && !(db_path.try(&.presence) || project.try(&.presence) || workspace.try(&.presence) || use_active_project)
        STDERR.puts "gori mcp: note: --pin-project pins whatever the client's working directory binds; " \
                    "spawned outside a Git workspace the server will refuse to start. Pass --project, --db or --workspace to pin a fixed project."
      end
      ok = install_mcp_config(install_targets, db_path, project, read_only, insecure_upstream,
        use_active_project, no_project, Settings.path_override, tools_spec, pin_project, workspace)
      exit(ok ? 0 : 1)
    end

    approval_socket = approval_fd.try { |fd| mcp_approval_socket(fd) }

    # Logs to STDERR ONLY — STDOUT is reserved for the JSON-RPC stream.
    Log.setup(:info, StderrLog.new)
    # A client that pipes stderr and dies would otherwise exit 141 on the next log line, in the
    # middle of the shutdown `Server#run` is doing; `StderrLog` swallows the IO::Error instead.
    # The setter is Crystal 1.22+; 1.21 (shard.yml's floor, the Docker build) raises instead.
    {% if IO::FileDescriptor.has_method?(:exit_on_broken_pipe=) %} STDERR.exit_on_broken_pipe = false {% end %}
    Settings.load # send_request's repeater engines read the upstream-proxy setting from here
    # A fuzz or mine job grows the heap the way capture does; give it back once the agent is idle.
    IdleGc.start
    # Preferences › AI › MCP permissions, latched for this process like `mcp_channels`, and
    # never failing open: a settings file this start could not read in full denies every group
    # rather than serving them all (`mcp_enforced_denials`).
    denied, asked, denial_warning = Settings.mcp_enforced_denials
    Log.warn { "mcp: #{denial_warning}" } if denial_warning
    disabled_features, feature_warning = Settings.mcp_enforced_disabled_features
    Log.warn { "mcp: #{feature_warning}" } if feature_warning
    unless (ask_groups = Settings.mcp_permission_groups(asked)).empty?
      Log.info { "mcp: set to ask in Settings (AI › MCP permissions): #{ask_groups.join(", ", &.title)}" }
    end
    groups = Settings.mcp_permission_groups(denied)
    unless groups.empty?
      Log.info { "mcp: switched off in Settings (AI › MCP permissions): #{groups.join(", ", &.title)}" }
    end
    feature_groups = Settings.mcp_feature_groups(disabled_features)
    unless feature_groups.empty?
      Log.info { "mcp: turned off in Settings (AI › MCP features): #{feature_groups.join(", ", &.title)}" }
    end
    unless groups.empty? && feature_groups.empty?
      advertised = MCP::Tools.served_names(tool_filter, !read_only, denied, disabled_features)
      # The `--read-only` refusal above, for the Preferences switches: a spec whose every tool is
      # in a group/feature the operator turned off would start a server with an empty tools/list,
      # which an agent cannot tell from a gori without the feature. Refused here, AFTER the
      # install branch — an installed command outlives today's switches.
      if tool_filter && advertised.empty?
        reasons = [] of String
        reasons << "AI › MCP permissions: #{groups.join(", ", &.title)}" unless groups.empty?
        reasons << "AI › MCP features: #{feature_groups.join(", ", &.title)}" unless feature_groups.empty?
        abort "gori mcp: every tool --tools=#{tools_spec} selects is turned off in Settings " \
              "(#{reasons.join("; ")}), so the server would advertise nothing. " \
              "Enable a group/feature there, or widen --tools."
      end
    end

    # Off unless the operator switched it on, and said on stderr when it is: a file gori keeps
    # about its own use is not something to start writing without a line that says so.
    usage_log = mcp_usage_log
    if log = usage_log
      Log.info { "mcp: usage log on — each tool call's name, argument names, outcome and size (never a value) is appended to #{log.path}; read it with `gori mcp --usage`" }
    end

    selection, bind_error = if no_project
                              {MCP::ProjectResolver::Selection.new(nil, nil, nil, "unbound"), nil}
                            else
                              resolve_mcp_project(db_path, project, workspace, use_active_project: use_active_project)
                            end
    project_name = selection.project_name
    project_slug = selection.project_slug
    project_id = selection.project_id

    unless selection.bound?
      # Unbound with every binder withheld is a server no call can use or repair.
      abort "gori mcp: --pin-project needs a project, but this start is unbound#{": #{bind_error}" if bind_error}" if pin_project
      log_unbound_binders(advertised, tool_filter, read_only, denied)
      server = MCP::Server.new(nil, allow_actions: !read_only, verify_upstream: !insecure_upstream,
        project_name: nil, project_slug: nil, db_path: nil,
        selection_source: selection.source, workspace_root: nil, project_id: nil,
        bind_error: bind_error, tool_filter: tool_filter, denied_permissions: denied, asked_permissions: asked,
        disabled_features: disabled_features, usage_log: usage_log)
      serve_mcp(server, tool_filter, read_only, advertised, approval_socket)
      server.current_store.try(&.close) # bound later by create/switch_project
      server.signalled.try { |s| exit 128 + s.value }
      return
    end

    resolved = selection.db_path.not_nil!
    Log.info { "mcp: serving #{resolved}#{" (#{project_name})" if project_name}#{" [#{project_slug}]" if project_slug} source=#{selection.source} (actions=#{!read_only})" }
    if selection.auto_created
      Log.warn { "mcp: created an isolated project for workspace #{selection.workspace_root}; use --project/--db to override" }
    elsif selection.source.in?("active-tui", "mru", "default-db")
      Log.warn { "mcp: no source workspace or explicit selector — defaulting via #{selection.source} to #{resolved}" }
    end

    # Opening a non-SQLite / unreadable file raises deep in the driver. Aborting here
    # would kill the process BEFORE the handshake, and every MCP client reports that as
    # "the server failed to start" — the reason lands in a log the agent cannot read and
    # the human rarely opens. So degrade to the unbound mode this server already has:
    # the handshake succeeds, the reason rides on `instructions` and on every NO_PROJECT
    # tool error, and list_projects / switch_project — the very tools that fix it — stay
    # reachable. A dead server can only be repaired by hand; a degraded one repairs itself.
    # `Error` is rescued alongside the driver's types, not just them: `Store.open` names the
    # two cases it can diagnose itself — a file that is not a database, and a schema written
    # by a NEWER gori — as a `Gori::Error`. Both are exactly the "degrade to unbound"
    # situation below, and leaving them out would let the CLEARER of the two messages be the
    # one that kills the server before the handshake.
    store =
      begin
        # never prune the user's history; and under --read-only, never WRITE it either —
        # a store that only reads starts no writer fiber, so this process stops competing
        # for SQLite's single writer slot with the TUI capturing into the same db (#752).
        # Even with actions on, skip the idle indexing: an idle tick against a capturing TUI is the
        # #752 condition, and a `body:` query indexes a long backlog itself (`Store#index_for`).
        Store.open(resolved, events: nil, retention_flows: Store::RETENTION_UNLIMITED,
          read_only: read_only, background_index: false)
      rescue ex : DB::Error | SQLite3::Exception | Error
        reason = "cannot open database #{resolved}: #{ex.message.presence || "not a valid SQLite database (or unreadable)"}"
        abort "gori mcp: --pin-project needs a project, but #{reason}" if pin_project
        Log.error { "mcp: #{reason}; starting unbound" }
        # The DEGRADED start is unbound too, and is the one the operator is most likely to be
        # watching — so it gets the same binder check the deliberate `--no-project` start
        # gets. Without it, a filtered server whose database would not open told the agent
        # "the operator must restart" while the operator's own stderr said only that the file
        # was bad (#1136).
        log_unbound_binders(advertised, tool_filter, read_only, denied)
        server = MCP::Server.new(nil, allow_actions: !read_only, verify_upstream: !insecure_upstream,
          project_name: nil, project_slug: nil, db_path: nil,
          selection_source: "unbound", workspace_root: nil, project_id: nil,
          bind_error: reason, tool_filter: tool_filter, denied_permissions: denied, asked_permissions: asked,
          disabled_features: disabled_features, usage_log: usage_log)
        serve_mcp(server, tool_filter, read_only, advertised, approval_socket)
        server.current_store.try(&.close) # bound later by create/switch_project
        server.signalled.try { |s| exit 128 + s.value }
        return
      end
    Log.warn { "mcp: #{resolved} has no captured flows (empty database)" } if store.count.zero?
    begin
      server = MCP::Server.new(store, allow_actions: !read_only, verify_upstream: !insecure_upstream,
        project_name: project_name, project_slug: project_slug, db_path: resolved,
        selection_source: selection.source, workspace_root: selection.workspace_root,
        project_id: project_id, tool_filter: tool_filter, denied_permissions: denied, asked_permissions: asked,
        disabled_features: disabled_features, usage_log: usage_log)
      serve_mcp(server, tool_filter, read_only, advertised, approval_socket)
    ensure
      # A `switch_project` left another store live; it closes too (its budget lease goes back).
      server.try(&.current_store).try(&.close)
      store.close
    end
    server.try(&.signalled).try { |s| exit 128 + s.value }
  end

  # Why `--workspace` cannot run beside another selector, or nil when it can. Refused rather
  # than ranked: `--db` quietly beating `--project` is old behaviour, but a host that passes
  # `--workspace` is asking for the one project bound to a folder, and serving some other
  # project instead is the silent rebind the binding exists to prevent.
  def self.mcp_workspace_conflict(workspace : String?, db : String?, project : String?,
                                  use_active_project : Bool, no_project : Bool) : String?
    return nil unless workspace.try(&.presence)
    others = [] of String
    others << "--db" if db.try(&.presence)
    others << "--project" if project.try(&.presence)
    others << "--use-active-project" if use_active_project
    others << "--no-project" if no_project
    return nil if others.empty?
    "gori mcp: --workspace cannot be combined with #{others.join("/")}"
  end

  # The `--tools` help. No size in it: this text is compiled in, and every number ever
  # written here had drifted by the time #1137 measured it — the startup log weighs the
  # catalogue it is about to serve instead. The profile column is as wide as the longest
  # name, not a fixed `ljust`, which pads only when the value is SHORTER and would run a
  # longer profile's name straight into its summary.
  def self.mcp_tools_help : String
    width = MCP::ToolFilter::PROFILES.max_of(&.name.size) + 3
    String.build do |io|
      io << "Advertise only these tools: comma-separated names, globs or @profiles,\n"
      io << "'-' subtracts (e.g. '@recon', '@minimal,send_request', '-fuzz_*,-mine_*').\n"
      io << "Required companions are included automatically; conflicting explicit exclusions are refused.\n"
      io << "The client loads every advertised tool into the model's context; the\n"
      io << "startup log says how much. A server run by hand serves every tool; an\n"
      io << "--install-* entry defaults to #{MCP::Install::DEFAULT_TOOLS} (--tools=\"*\" installs every tool). Profiles:"
      MCP::ToolFilter::PROFILES.each do |pr|
        io << "\n  " << "@#{pr.name}".ljust(width) << pr.summary
      end
    end
  end

  # No listener or rendezvous file. The launcher owns the other endpoint
  # and must keep both ends away from agents and their child processes.
  private def self.mcp_approval_socket(value : String) : UNIXSocket
    {% if flag?(:unix) %}
      fd = value.to_i?
      abort "gori mcp: --approval-fd needs an inherited descriptor above 2" unless fd && fd > 2
      abort "gori mcp: --approval-fd needs a private Unix stream socket pair" unless mcp_approval_stream?(fd)
      socket = UNIXSocket.new(fd: fd)
      socket.close_on_exec = true
      socket
    {% else %}
      abort "gori mcp: --approval-fd requires Unix"
    {% end %}
  end

  {% if flag?(:unix) %}
    # Datagram sockets do not report EOF when the host disconnects. Check
    # both endpoints too, since an accepted connection can have an unnamed peer.
    private def self.mcp_approval_stream?(fd : Int32) : Bool
      # SO_TYPE is not bound by Crystal on Linux, Darwin or the BSDs.
      option = {% if flag?(:linux) %} 3 {% else %} 0x1008 {% end %}
      kind = 0
      len = LibC::SocklenT.new(sizeof(Int32))
      return false unless LibC.getsockopt(fd, LibC::SOL_SOCKET, option, pointerof(kind), pointerof(len)) == 0
      return false unless kind == LibC::SOCK_STREAM
      addr = uninitialized LibC::Sockaddr
      len = LibC::SocklenT.new(sizeof(LibC::Sockaddr))
      return false unless LibC.getsockname(fd, pointerof(addr), pointerof(len)) == 0 && addr.sa_family == LibC::AF_UNIX && len == 2
      len = LibC::SocklenT.new(sizeof(LibC::Sockaddr))
      LibC.getpeername(fd, pointerof(addr), pointerof(len)) == 0 && addr.sa_family == LibC::AF_UNIX && len == 2
    end
  {% end %}

  # A bound, unbound or degraded start spends the same context. Weigh the
  # server's own catalogue once, before it accepts requests on stdin.
  private def self.serve_mcp(server : MCP::Server, tool_filter : MCP::ToolFilter?,
                             read_only : Bool, advertised : Array(String), approval_socket : UNIXSocket?) : Nil
    Log.info { mcp_catalogue_banner(tool_filter, read_only, advertised, server.catalogue_bytes) }
    server.trap_shutdown_signals
    server.run(approval_socket)
  end

  def self.mcp_catalogue_banner(tool_filter : MCP::ToolFilter?, read_only : Bool,
                                advertised : Array(String), bytes : Int32) : String
    total = MCP::Tools::TOOL_NAMES.size
    weight = MCP::Tools.catalogue_weight(bytes)
    if f = tool_filter
      "mcp: #{f.flags} advertises #{advertised.size} of #{total} tools (#{weight}): #{advertised.sort.join(", ")}"
    else
      served = advertised.size == total ? "all #{advertised.size}" : "#{advertised.size} of #{total}"
      "mcp: advertising #{served} tools#{" (--read-only)" if read_only} (#{weight}); " \
      "narrow it with a --tools profile (#{MCP::ToolFilter.profile_names}) or a --tools=SPEC " \
      "of names and globs to spend less of the model's context on it"
    end
  end

  # Writes the MCP entry into every named client config. Returns false if ANY target
  # failed — reported per target, and never as an abort partway through, which would have
  # made "which clients did gori configure?" depend on the order the flags were typed in.
  # What the operator is told about an unbound start, named from what this process will
  # ACTUALLY advertise rather than from the three tools that exist. `--tools` can remove every
  # one of them, and a server left without a PICKER (`switch_project` / `create_project`)
  # cannot be repaired from the agent's side at all — `list_projects` lists and binds nothing,
  # so serving it alone buys the agent a listing and a refusal per entry. That is an operator
  # mistake, made at start-up, and stderr is the only surface the operator is looking at when
  # it is made — the agent never sees it (#1136).
  private def self.log_unbound_binders(advertised : Array(String), tool_filter : MCP::ToolFilter?,
                                       read_only : Bool, denied : Set(String)) : Nil
    tools_flags = tool_filter.try(&.flags)
    if MCP::Tools::PROJECT_PICKERS.none? { |n| advertised.includes?(n) }
      Log.warn do
        spec = tools_flags ? "#{tools_flags} advertises" : "this server advertises"
        fixes = [] of String
        if MCP::Tools.denied_permission(denied, "switch_project")
          fixes << "allow Manage projects in Settings (AI › MCP permissions)"
        end
        # Every cause that removed the binder, not the first one found: fixing one of two
        # leaves the server exactly as unbindable as it was.
        if fixes.empty? || (tool_filter && !tool_filter.allows?("switch_project"))
          fixes << "add switch_project to --tools"
        end
        fix = "or #{fixes.join(" and ")}"
        "mcp: unbound (no project) and #{spec} neither of " \
        "#{MCP::Tools::PROJECT_PICKERS.join(", ")} — no call can bind a project. " \
        "Restart with --project/--db, #{fix}"
      end
    else
      usable = MCP::Tools::PROJECT_BINDERS.select { |n| advertised.includes?(n) }
      Log.info { "mcp: unbound (no project); use #{usable.join(" / ")} (actions=#{!read_only})" }
    end
  end

  private def self.mcp_option_value(flag : String, value : String, previous : String?,
                                    on_error : Proc(String, NoReturn)) : String
    on_error.call("gori mcp: #{flag} may only be specified once") if previous
    on_error.call("gori mcp: #{flag} needs a non-empty value") if value.blank?
    # Check before --pin-project appends subtractions, which alone select almost everything.
    if flag == "--tools" && value.split(',').all?(&.blank?)
      on_error.call("gori mcp: --tools: no tool patterns given")
    end
    value
  end

  private def self.install_mcp_config(targets : Array(String), db_path : String?, project : String?,
                                      read_only : Bool, insecure_upstream : Bool,
                                      use_active_project : Bool, no_project : Bool,
                                      settings_path : String?, tools_spec : String? = nil,
                                      pin_project : Bool = false, workspace : String? = nil) : Bool
    exe = MCP::Install.executable_path
    outcomes = MCP::Install.install_all(targets, exe_path: exe, db_path: db_path, project: project, workspace: workspace,
      read_only: read_only, insecure_upstream: insecure_upstream,
      use_active_project: use_active_project, no_project: no_project,
      settings_path: settings_path, tools_spec: tools_spec, pin_project: pin_project)
    report_mcp_install(outcomes, exe, db_path, pin_project, STDOUT, STDERR)
  rescue ex
    # `executable_path` (gori invoked through a PATH entry that has since moved) and
    # `build_args` (a deleted working directory) both raise before any target is attempted.
    # Neither is a Gori::Error, so CLI.run's narrow rescue lets them out as a backtrace —
    # they were covered by this method's own rescue before it grew a loop, and a setup
    # failure affecting every target still belongs here rather than in an Outcome.
    abort "Failed to install MCP config: #{ex.message.presence || ex.class}"
  end

  # :nodoc:
  def self.report_mcp_install(outcomes : Array(MCP::Install::Outcome), exe : String, db_path : String?,
                              pin_project : Bool, output : IO, error : IO) : Bool
    outcomes.each do |outcome|
      if path = outcome.path
        output.puts "Successfully installed gori MCP server configuration to #{path}"
        if outcome.target == "pi"
          output.puts "Pi requires an MCP adapter (e.g. pi install npm:pi-mcp-adapter). Restart Pi to load the configuration."
        end
      else
        error.puts "Failed to install MCP config for #{outcome.target}: #{outcome.error}"
      end
    end
    # Once, and read back off an Outcome: the argv is identical for every target, and this
    # is the array the installs actually wrote rather than a second build of it.
    if first = outcomes.find(&.ok?)
      output.puts "Command: #{mcp_install_display_arg(exe)} #{first.args.map { |arg| mcp_install_display_arg(arg) }.join(" ")}"
      MCP::Install.tools_note(first.args).try { |note| output.puts note }
      install_db_note(db_path, pin_project).try { |note| error.puts note }
    end
    outcomes.all?(&.ok?)
  end

  # This is display-only; the installed configuration keeps its original argv array.
  def self.mcp_install_display_arg(arg : String) : String
    arg.matches?(/[\s*?\[\]]/) ? %("#{arg}") : arg
  end

  # Said at install when `--db` names a file that does not exist yet: a served `--db` is never
  # created (#1667). A pinned server refuses to start unbound.
  # A note, not a refusal — the file may well be created before the client first launches.
  def self.install_db_note(db_path : String?, pin_project : Bool = false) : String?
    return nil unless db_path && !db_path.empty?
    path = File.expand_path(db_path, home: true)
    return nil if File.exists?(path)
    effect = pin_project ? "--pin-project prevents the installed server from starting" : "the installed server starts unbound"
    "note: --db #{path} does not exist yet; #{effect} until it does " \
    "(open it once with `gori --db #{path}` to create it)"
  end

  # The selection, plus the reason it could not be made. A resolution failure is a
  # RUNTIME condition — a project renamed since the client config was written, a db moved
  # out from under `--db`, a HOME the process cannot write — not a usage error, and this
  # process is not run by a human who would see an abort: it is spawned by an agent
  # client that reports a non-starting server as one dead line. So NOTHING here aborts;
  # the caller starts unbound carrying the reason (see the store-open path above).
  # The rescue is deliberately blanket: `Paths.ensure_dirs` and the registry read can
  # raise `File::Error` too, and an unhandled backtrace is the same dead server with a
  # worse message.
  private def self.resolve_mcp_project(db : String?, project : String?, workspace : String?, *,
                                       use_active_project : Bool) : {MCP::ProjectResolver::Selection, String?}
    {MCP::ProjectResolver.resolve(db, project, workspace: workspace, use_active_project: use_active_project), nil}
  rescue ex
    reason = ex.message.presence || ex.class.name
    Log.error { "mcp: #{reason}; starting unbound" }
    {MCP::ProjectResolver::Selection.new(nil, nil, nil, "unresolved"), reason}
  end
end
