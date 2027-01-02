require "option_parser"
require "levenshtein"
require "log"
require "./config"
require "./paths"
require "./settings"
require "./app"
require "./cli/run"
require "./store"
require "./project_registry"
require "./mcp"
require "./proxy/tls/cert_authority"

require "./cli/ca"
require "./cli/doctor"
require "./cli/mcp"
require "./cli/mcp_usage"
require "./cli/settings"

module Gori
  # Subcommand-based CLI entrypoint.
  #
  # - `gori` or `gori tui [flags]`  → interactive TUI (`gori run capture` for capture-only)
  # - `gori settings [--edit]`      → print (and lazily init) / edit settings.json
  # - `gori ca`                     → print root CA path (or PEM); `ca regenerate` rotates it
  # - `gori run <sub>`              → non-interactive CLI (see Gori::CLI::Run)
  # - `gori mcp`                    → MCP (Model Context Protocol) server over stdio
  # - `gori wizard`                 → interactive first-run setup wizard (bind/theme/companion)
  # - `gori tutorial`               → guided TUI tour (navigation, menu, palette, edit, traffic)
  # - `gori doctor [--report]`      → local environment summary or Markdown bug report draft
  # - `gori update`                 → channel-aware self-update (binary / brew / snap / AUR)
  module CLI
    # A trailing version flag can be global even after a surface name.
    # Reuse the dispatcher's value and separator rules. Leave --config
    # to the ordinary parser so a missing path still fails first.
    def self.standalone_info(argv : Array(String)) : Symbol?
      if argv.size == 1
        arg = argv.first
        return :version if VERSION_FLAGS.includes?(arg)
        return :help if HELP_FLAGS.includes?(arg) || arg == "help"
        return :doctor if arg == "doctor"
        return
      end
      return :doctor if argv.size == 2 && argv.first == "doctor" && argv.last == "--report"
      return unless VERSION_FLAGS.includes?(argv.last?)
      return if config_flag_present?(argv)
      sub, subargs = split_subcommand(argv)
      :version if global_version_flag?(sub, subargs)
    end

    private def self.config_flag_present?(argv : Array(String)) : Bool
      argv.any? { |arg| arg == "--config" || arg.starts_with?("--config=") }
    end

    # Decide only when to enter the normal dispatcher. Ambiguous forms,
    # overrides and other verbs wait for full application initialization.
    # Hoisting matters: "views --db X rm" is a write.
    def self.local_listing?(argv : Array(String)) : Bool
      return false unless argv.first? == "run"
      return true if argv.size == 1
      case argv[1]
      when "help", "-h", "--help"
        argv.size == 2
      when "history", "ls", "notes", "views"
        return false if config_flag_present?(argv)
        verb = Run.hoist_target_flags(argv[1..])[1]?
        verb.nil? || verb == "list" || verb.starts_with?('-')
      else
        false
      end
    end

    # Only complete help requests and the settings section listing can use
    # this path. A help flag inside another command may be an option value.
    def self.local_reference?(argv : Array(String)) : Bool
      case argv.size
      when 2
        command, tail = argv
        return tail.in?("run", "tui", "mcp", "settings") if command == "help"
        direct_reference?(command, tail)
      when 3, 4
        topic_reference?(argv) || configured_reference?(argv)
      else
        false
      end
    end

    private def self.direct_reference?(command : String, tail : String) : Bool
      return true if command == "settings" && tail == "sections"
      command.in?("run", "tui", "mcp", "settings") && HELP_FLAGS.includes?(tail)
    end

    private def self.topic_reference?(argv : Array(String)) : Bool
      case {argv[0], argv[1]}
      when {"settings", "sections"}
        argv.size == 3 && HELP_FLAGS.includes?(argv[2])
      when {"help", "settings"}
        argv.size == 3 && argv[2] == "sections"
      when {"run", "help"}, {"help", "run"}
        return argv[2].in?("history", "notes", "views") if argv.size == 3
        argv[2].in?("notes", "views") && argv[3] == "list"
      else
        false
      end
    end

    # Only one complete --config option and two other words. The
    # normal parser still owns the path override and all diagnostics.
    private def self.configured_reference?(argv : Array(String)) : Bool
      if argv.size == 3
        i = argv.index { |arg| arg.starts_with?("--config=") && arg != "--config=" }
        return false unless i
      else
        i = argv.index("--config")
        return false unless i && (path = argv[i + 1]?) && !path.empty? && !path.starts_with?('-')
      end
      # The option starts before, between or after the two words.
      command = i == 0 ? argv[-2] : argv[0]
      tail = i == 2 ? argv[1] : argv[-1]
      direct_reference?(command, tail)
    end

    def self.print_standalone_info(argv : Array(String)) : Bool
      case standalone_info(argv)
      when :version then print_version
      when :help    then print_main_help
      when :doctor  then run_doctor(argv[1..])
      else               return false
      end
      true
    rescue ex : IO::Error
      handle_io_error(ex)
    end

    private def self.print_version : Nil
      puts "gori #{VERSION}"
    end

    def self.run(argv : Array(String) = ARGV) : Nil
      with_command(argv) { |subcmd, subargs| dispatch_surface(subcmd, subargs) }
    end

    # Keep the full dispatcher out of the early call graph. Reaching every
    # surface before its constants are initialized costs pages even on MCP.
    def self.try_local_listing(argv : Array(String)) : Bool
      return false unless local_listing?(argv)
      OpenFiles.raise_limit
      with_command(argv) { |_, args| Run.dispatch_listing(args) }
      true
    end

    # Only a leading --usage is unambiguously a report. Keep option
    # values, overrides and the separator on the normal route.
    def self.local_usage?(argv : Array(String)) : Bool
      argv[0]? == "mcp" && argv[1]? == "--usage" && !config_flag_present?(argv)
    end

    def self.try_local_usage(argv : Array(String)) : Bool
      return false unless local_usage?(argv)
      OpenFiles.raise_limit
      with_command(argv) do |_, args|
        # The shared parser runs the report or rejects conflicting options.
        # No server or installer is reachable from this entry point.
        parse_mcp_options(args)
      end
      true
    end

    # Keep app startup, the editor and the MCP server out of the early
    # call graph. Use the same parsers, including their help callbacks.
    def self.try_local_reference(argv : Array(String)) : Bool
      return false unless local_reference?(argv)
      OpenFiles.raise_limit
      argv = argv[1..] << "--help" if argv.first == "help"
      with_command(argv) do |command, args|
        case command
        when "mcp" then parse_mcp_options(args)
        when "tui" then parse_tui_options(args)
        when "run" then Run.dispatch_listing(args)
        when "settings"
          args.first? == "sections" ? run_settings_sections(args[1..]) : settings_edit_requested?(args)
        end
      end
      true
    end

    private def self.with_command(argv : Array(String), & : String, Array(String) ->) : Nil
      # `--config PATH` is consumed HERE, before subcommand detection, rather than being added
      # to each subcommand's OptionParser. It must apply to every surface (tui, run, mcp,
      # settings) and take effect before anything reads Settings, so one central strip is both
      # simpler and impossible to forget on a new subcommand — and every parser below would
      # otherwise reject it through invalid_option.
      argv = extract_config_flag(argv)

      # Split once: the version rule, the top-level help, and the dispatch all key off it.
      sub, subargs = split_subcommand(argv)

      # Global version (alone, or against a top-level subcommand) — see global_version_flag?.
      if global_version_flag?(sub, subargs)
        print_version
        return
      end

      # Top-level help when no explicit subcommand is given
      if global_help_flag?(sub, subargs)
        print_main_help
        return
      end

      subcmd = sub || "tui" # bare `gori` (or leading flags only) starts the TUI

      # Set here and not where `Redact` is defined: only a real run owns a home that keeps the key,
      # and core code writes no file by itself.
      Redact.mint = -> { Settings.arm_header_tags }

      case subcmd
      when "run"
        # Which surface is acting, for anything that records WHO (the #864 feed). Set at the
        # dispatch and not inside each subcommand: `gori run` has dozens of leaves, and a leaf
        # that forgot would file its writes under whatever ran last.
        FlowSource.surface = FlowSource::Surface::Cli
        announce_key_log
      when "mcp"
        FlowSource.surface = FlowSource::Surface::Mcp
        announce_key_log
      end
      yield subcmd, subargs
    rescue ex : IO::Error
      handle_io_error(ex)
    rescue ex : Error
      # Gori::Error is the project's EXPECTED-error type (see gori.cr) — something the
      # operator can act on, raised with a message written for them. One reaching the top
      # of the process printed a Crystal backtrace instead, which says the same thing in
      # the least usable form there is: `gori --ca-dir notes.txt`, or a GORI_HOME that is a
      # file, both landed that way. Deliberately narrow — an IO error, a nil, anything gori
      # did not anticipate still backtraces, because those are bugs and want a trace.
      abort "gori: #{ex.message.presence || ex.class}"
    end

    private def self.dispatch_surface(subcmd : String, subargs : Array(String)) : Nil
      case subcmd
      when "tui"
        run_tui(subargs)
      when "settings"
        run_settings(subargs)
      when "ca"
        run_ca(subargs)
      when "run"
        Run.dispatch(subargs)
      when "wizard"
        run_wizard(subargs)
      when "tutorial"
        run_tutorial(subargs)
      when "mcp"
        run_mcp(subargs)
      when "doctor"
        run_doctor(subargs)
      when "update"
        run_update(subargs)
      when "help"
        # `gori help run fuzz` is `gori run fuzz --help`.
        subargs.empty? ? print_main_help : run(subargs + ["--help"])
      else
        STDERR.puts unknown_command_message(subcmd)
        exit 1
      end
    end

    private def self.handle_io_error(ex : IO::Error) : NoReturn
      # `gori … | head` (or any reader that closes early) breaks the STDOUT pipe; a
      # well-behaved Unix filter exits quietly on EPIPE rather than dumping a backtrace. Here,
      # once, for every surface — it lived only in `gori run`, so `gori settings | true`,
      # `gori ca --pem | true` and `gori --help | true` backtraced. Anything else re-raises.
      exit 0 if App.broken_pipe?(ex)
      exit 129 if App.terminal_gone?(ex) # as its HUP would have
      # A disk that refused the write (`gori run fuzz > rows.jsonl` filling it) is the
      # operator's to fix, not a bug: one line and a failure status, not a backtrace.
      abort "gori: could not write output: #{ex.os_error.try(&.message) || ex.message}" if disk_refused?(ex)
      raise ex
    end

    COMMANDS = %w[tui settings ca run wizard tutorial mcp doctor update]

    # The refusal for a word that is no command. `gori history` is a `gori run` subcommand with
    # the `run` left out, which the whole help on stdout never said.
    def self.unknown_command_message(word : String) : String
      near = if Run::SUBCOMMAND_NAMES.includes?(word)
               "run #{word}"
             else
               Run.nearest_name(word, COMMANDS) ||
                 (Run.nearest_name(word, Run::SUBCOMMAND_NAMES) || Run.cli_spelling(word)).try { |path| "run #{path}" }
             end
      hint = near ? " — did you mean 'gori #{near}'?" : ""
      "gori: unknown command '#{Output.term_safe(word)}'#{hint}\nRun 'gori --help' for the list."
    end

    private VERSION_FLAGS     = {"-v", "-V", "--version"}
    private HELP_FLAGS        = {"-h", "--help"}
    private TUI_VALUE_OPTIONS = %w[-l --listen -p --port --db --project --ca-dir]

    # A write the filesystem refused for want of space (Windows reports its own codes).
    # Public for the spec: `abort` is not spec-able.
    def self.disk_refused?(ex : IO::Error) : Bool
      ex.os_error.in?(Errno::ENOSPC, Errno::EFBIG, WinError::ERROR_DISK_FULL, WinError::ERROR_HANDLE_DISK_FULL)
    end

    # The TLS key log (#1593) is read from the environment before any SSL context exists, for the
    # surfaces that dial. stderr only: stdout is `gori mcp`'s JSON-RPC stream.
    private def self.announce_key_log : Nil
      Proxy::Tls::KeyLog.configure.try { |notice| STDERR.puts "gori: ⚠ #{notice}" }
    end

    # The top-level subcommand and the arguments belonging to it. A leading flag — or an empty
    # argv — means none was named, so every token belongs to the default surface (the TUI).
    # Split once, because three rules key off it: the version flag, the top-level `-h`, and the
    # dispatch itself.
    private def self.split_subcommand(argv : Array(String)) : {String?, Array(String)}
      return {nil, argv} if argv.empty? || argv[0].starts_with?("-")
      {argv[0], argv[1..]}
    end

    # A version flag belongs to the TOP LEVEL — `gori -v`, `gori --version`, `gori run -v`,
    # `gori mcp --read-only --version` — which is what print_main_help and
    # docs/reference/cli.md both promise ("Flags like --version and --help work at the top
    # level too").
    #
    # It must NOT be claimed once a NESTED subcommand has been named, because there the same
    # token is that command's own option, or worse its option VALUE. A blanket `argv.any?`
    # claimed all of them, so `gori run rewriter add --find X -v boom` (rewriter's own
    # documented `-vVALUE`) and `gori run decoder base64-encode --input -v` printed the version
    # and returned 0 WITHOUT doing the work — a silent no-op carrying a SUCCESS status, the
    # worst failure mode there is for a surface scripts consume (`… || die` never fires).
    #
    # So scan only the LEADING FLAG RUN of the subcommand's own args and stop dead at the first
    # bare word: that word is a nested verb, and everything after it belongs to whoever owns it.
    # Keying on `subargs[0]` alone was too narrow and regressed the promise above — a version
    # flag sitting after a top-level subcommand's own flag (`gori mcp --read-only --version`,
    # `gori ca --pem -v`) reached that subcommand's parser and aborted with "unknown option",
    # while `--help` in the very same position still worked because every parser owns `-h`.
    private def self.global_version_flag?(sub : String?, subargs : Array(String)) : Bool
      leading_flag?(sub, subargs, VERSION_FLAGS)
    end

    private def self.global_help_flag?(sub : String?, subargs : Array(String)) : Bool
      sub.nil? && leading_flag?(sub, subargs, HELP_FLAGS)
    end

    # A required option owns its next token, even when it looks like a global flag.
    # A standalone `--` ends the scan.
    private def self.leading_flag?(sub : String?, subargs : Array(String), flags : Tuple) : Bool
      i = 0
      while arg = subargs[i]?
        return true if flags.includes?(arg)
        return false if arg == "--" || !arg.starts_with?('-')
        i += top_level_option_value_follows?(sub, arg) ? 2 : 1
      end
      false
    end

    private def self.top_level_option_value_follows?(sub : String?, arg : String) : Bool
      case sub
      when "run"      then Run::TARGET_FLAGS.includes?(arg)
      when "mcp"      then MCP_VALUE_OPTIONS.includes?(arg)
      when "tui", nil then TUI_VALUE_OPTIONS.includes?(arg)
      else                 false
      end
    end

    # Pull `--config PATH` / `--config=PATH` out of argv, point Settings at it, and return the
    # remaining args. Aborts on a missing value rather than silently ignoring the flag — a
    # config that quietly did not apply is the worst outcome for a reproducible run.
    private def self.extract_config_flag(argv : Array(String)) : Array(String)
      # No possible override: skip classifying every option and its value.
      return argv.dup unless config_flag_present?(argv)
      rest = [] of String
      i = 0
      while i < argv.size
        arg = argv[i]
        # Everything past `--` belongs to someone else (`gori run shell -- CMD …`): a child's own
        # `--config FILE` must reach it untouched, not be eaten as gori's settings path.
        if arg == "--"
          rest.concat(argv[i..])
          break
        elsif arg == "--config"
          value = argv[i + 1]?
          # A following flag is not a path — treat `--config --edit` as the missing value it is,
          # rather than writing settings to a file literally named "--edit".
          abort "gori: --config needs a path" if value.nil? || value.starts_with?("-")
          Settings.path_override = value
          i += 2
          next
        elsif arg.starts_with?("--config=")
          value = arg["--config=".size..]
          abort "gori: --config needs a path" if value.empty?
          Settings.path_override = value
          i += 1
          next
        end
        rest << arg
        if config_value_follows?(arg, rest) && (value = argv[i + 1]?)
          rest << value
          i += 1
        end
        i += 1
      end
      rest
    end

    # A required option owns its next token, even if it looks like --config or --.
    private def self.config_value_follows?(arg : String, rest : Array(String)) : Bool
      first = rest.first
      sub = first.starts_with?('-') ? nil : first
      sub == "run" ? Run.option_value_follows?(arg, rest, command_index: 1) : top_level_option_value_follows?(sub, arg)
    end

    private def self.print_main_help : Nil
      puts "gori – interactive HTTP/HTTPS MITM proxy with TUI"
      puts ""
      puts "Usage: gori [command] [options]"
      puts ""
      puts "Commands:"
      puts "  tui       Start the interactive TUI (default when no command)"
      puts "  settings  Show the settings.json path (or --edit to open it)"
      puts "  ca        Print the root CA path, or regenerate it (see gori ca --help)"
      puts "  run       Non-interactive CLI: capture, history, show, repeater, issues, project"
      puts "  wizard    Interactive setup wizard (bind, theme, companion) — also runs on first launch"
      puts "  tutorial  Guided TUI tour with try-it steps (nav, menu, palette, edit, proxy, intercept)"
      puts "  mcp       Start an MCP server over stdio (AI/tool integration)"
      puts "  doctor    Print a local environment summary or a bug report draft (--report)"
      puts "  update    Update gori (channel-aware: binary download or package manager)"
      puts ""
      puts "See 'gori <command> --help' for more."
      puts "Flags like --version and --help work at the top level too, and so does"
      puts "--config PATH (a settings file for this run only)."
    end

    private def self.parse_tui_options(args : Array(String))
      FlowSource.surface = FlowSource::Surface::Tui
      Proxy::Tls::KeyLog.configure # announced by the TUI once it is up
      Settings.load                # persisted bind/upstream are the defaults; CLI flags override below
      listen = Settings.bind_host
      port = Settings.bind_port
      db_path = Paths.default_db
      db_explicit = false
      project_name = nil.as(String?)
      ca_dir = Paths.default_ca_dir
      insecure = false

      # Tracked separately from `listen`/`port` (which are pre-seeded from Settings and so can't
      # say whether a flag was actually GIVEN), because only an actual flag goes into the
      # process-only override layer below. See Settings.cli_bind_host.
      listen_flag = nil.as(String?)
      port_flag = nil.as(Int32?)

      parser = OptionParser.new do |p|
        p.banner = "Usage: gori tui [options]"
        p.on("-lHOST", "--listen=HOST", "Listen address (default #{Settings.bind_host})") { |v| listen = v; listen_flag = v }
        p.on("-pPORT", "--port=PORT", "Listen port (default #{Settings.bind_port})") do |v|
          parsed = v.to_i?
          abort "gori: invalid --port '#{v}' (expected 0-65535)" unless parsed && 0 <= parsed <= 65535
          port = parsed
          port_flag = parsed
        end
        p.on("--db=PATH", "SQLite database path (opens it directly, skipping the project picker)") do |v|
          db_path = tui_path_option("--db", v)
          db_explicit = true
        end
        p.on("--project=NAME", "Open this project (name or dir slug), skipping the project picker") { |v| project_name = v }
        p.on("--ca-dir=PATH", "Directory for the root CA") { |v| ca_dir = tui_path_option("--ca-dir", v) }
        p.on("--insecure-upstream", "Do not verify upstream TLS certificates") { insecure = true }
        p.on("-h", "--help", "Show this help") { puts p; exit 0 }
        p.on("-v", "--version", "Show version") { puts "gori #{VERSION}"; exit 0 }
        p.on("-V", "Show version") { puts "gori #{VERSION}"; exit 0 }
        p.invalid_option { |flag| abort CLI.unknown_option_message("gori tui", flag, p) }
        p.missing_option { |flag| abort "missing value for #{flag}" }
      end
      if error = tui_argument_error(parser, args)
        abort error
      end
      abort "gori tui: pass --project or --db, not both" if project_name && db_explicit
      {listen: listen, port: port, db_path: db_path, db_explicit: db_explicit,
       ca_dir: ca_dir, project_name: project_name, insecure: insecure,
       listen_flag: listen_flag, port_flag: port_flag}
    end

    private def self.run_tui(args : Array(String)) : Nil
      options = parse_tui_options(args)
      named = options[:project_name].try { |name| tui_project(name) }

      Paths.ensure_dirs
      # Publish the bind override into its OWN runtime layer, NOT into Settings.bind_host /
      # bind_port. Those are the persisted global, so assigning them here handed every later
      # `Settings.save` in the session a one-run flag to write to disk — see
      # Settings.cli_bind_host for the whole story. `effective_bind_*` (what the proxy binds,
      # and what every surface displays) picks the override up from there.
      Settings.cli_bind_host = options[:listen_flag]
      Settings.cli_bind_port = options[:port_flag]
      # --insecure-upstream stays a write into the PERSISTED property, deliberately unlike the
      # bind above: it carries no one-run promise to break (nothing documents it as temporary),
      # and the settings:network editor is expected to show verification as actually off so
      # toggling it back re-syncs the live proxy. Giving it an override layer too would be a
      # behaviour change, not a bug fix.
      Settings.verify_upstream = false if options[:insecure]
      config = Config.new(options[:listen], options[:port], options[:db_path], options[:ca_dir], !Settings.verify_upstream?)
      # Settings.load already put any corrupt-file warning on STDERR, which the alt screen
      # is about to wipe — hand it to the TUI so it reaches the operator on the picker.
      App.new(config).run_tui(open_db_path: options[:db_explicit] ? options[:db_path] : nil, open_project: named,
        settings_warning: Settings.load_warning)
    end

    # The project `gori tui --project` names, by `gori run --project`'s own lookup.
    private def self.tui_project(name : String) : Project
      ProjectRegistry.new(Paths.projects_dir).find(name) ||
        abort("gori tui: no project matching '#{Output.term_safe(name)}' — `gori run project list` shows them")
    rescue ex : ProjectRegistry::Ambiguous
      abort "gori tui: #{ex.message}"
    end

    private def self.tui_path_option(option : String, value : String) : String
      raise Error.new("#{option} needs a path") if value.empty?
      if value == "~" || value.starts_with?("~/") || (Path[value].windows? && value.starts_with?("~\\"))
        return File.expand_path(value, home: true)
      end
      value
    end

    private def self.tui_argument_error(parser : OptionParser, args : Array(String)) : String?
      rest = stray_args(parser, args)
      return nil if rest.empty?
      "gori tui: unexpected argument(s): #{rest.map(&.inspect).join(", ")}\n" \
      "Use --db PATH to open a database, or run 'gori tui --help' for options."
    end

    # `gori settings` prints the path to the persisted settings file (settings.json
    # — the same file the TUI's settings:* + ^E editor write); `--edit` opens it in
    # $EDITOR. Lazily created with current defaults on first invocation. ("config"
    # the word is reserved for the runtime Config struct — flags/effective config.)
    private SETTINGS_USAGE = "Usage: gori settings [--edit]\n" \
                             "       gori settings sections\n" \
                             "       gori settings export [--sections a,b] [-o FILE]\n" \
                             "       gori settings import FILE [--sections a,b] [--dry-run [--diff]]\n" \
                             "       gori settings env-syntax [bare|namespaced]\n" \
                             "       gori settings user-agents [--set FILE|- | --reset]\n" \
                             "       gori settings tls-fingerprint [HOST] [--json]"

    private SETTINGS_VERBS = {"export", "import", "sections", "env-syntax", "user-agents", "tls-fingerprint"}

    # A leading BARE WORD that is not one of the three verbs is a typo, not a flag. Letting it
    # fall through to `run_settings`'s own parser dropped it — OptionParser ignores leftover
    # positionals with no `unknown_args` handler — so `gori settings expor -o profile.json`
    # printed the settings path and exited 0: no export, no file, and `… || die` never fires.
    # That is the silent-no-op-carrying-SUCCESS failure this very file refuses for version flags
    # (see global_version_flag?), and `run_ca` below already rejects the identical shape.
    private def self.unknown_settings_verb?(args : Array(String)) : Bool
      return false unless first = args[0]?
      !first.starts_with?('-') && !SETTINGS_VERBS.includes?(first)
    end

    # Everything OptionParser did not claim: the unrecognised words BEFORE a `--` separator, AND
    # the run after it, which OptionParser strips and hands over as a SECOND list.
    #
    # Discarding that second list is a hole this file already closed once — `refuse_leftovers`
    # below carries the same fix for `gori wizard` / `gori tutorial`, and says why. `gori
    # settings` never got it, so a `--` switched every guard here back off, silently, at exit 0:
    # `gori settings -- --edit` printed the path with the flag dropped, `gori settings sections
    # -- foo` ignored the word, and `gori settings export -- team.json` dumped the profile to
    # stdout and created no file — verbatim the failure `reject_stray_args!` exists to stop,
    # reached by adding two characters. `import` needs the same join for the opposite reason:
    # there `--` means "the rest are FILENAMES", and dropping them made
    # `gori settings import -- ./--odd.json` unrunnable while
    # `gori settings import a.json -- b.json` imported one file, discarded the other, and
    # reported success — defeating the very `rest.size > 1` guard written to catch two files.
    #
    # Parses, and RETURNS the leftovers rather than acting on them, because the two callers act
    # on them oppositely (one refuses, one reads them as filenames) — and because the suite can
    # then drive this exact wiring, which is the only way an example can fail if the `after`
    # half is dropped again. Same split, for the same reason, as `parse_sections_value` under
    # `split_sections`: the guard itself ends in `abort`, and `abort` calls `exit`.
    private def self.stray_args(parser : OptionParser, args : Array(String)) : Array(String)
      rest = [] of String
      parser.unknown_args { |before, after| rest = before + after }
      parser.parse(args)
      rest
    end

    # Parse, then refuse any leftover positional. OptionParser silently DROPS unclaimed bare
    # words when no `unknown_args` handler is installed, and every `gori settings` verb but
    # `import` takes none — so `gori settings --edit export` opened the editor and dropped
    # `export`, `gori settings sections --help` printed the section list and never saw `--help`,
    # and `gori settings export team-profile.json` (a forgotten `-o`) dumped the profile to
    # stdout, created no file, and exited 0. `import` parses on its own because it does take a
    # positional; its own `rest.size > 1` guard is the same rule.
    private def self.reject_stray_args!(cmd : String, parser : OptionParser, args : Array(String)) : Nil
      rest = stray_args(parser, args)
      return if rest.empty?
      label = cmd.empty? ? "gori settings" : "gori settings #{cmd}"
      abort "#{label}: unexpected argument(s): #{rest.join(", ")}\n#{parser}"
    end

    # Refuse to read or write a profile against settings gori could not load. Every section is
    # at its factory default at that point, so an EXPORT writes those defaults out under the
    # operator's name — into a file that outlives the stderr warning and gets committed or
    # shared — and an IMPORT persists them back over the real file (the 3-way merge has no base;
    # see Settings.load_degraded?). Both directions turn a recoverable local problem into a
    # permanent one, so neither is worth guessing at.
    private def self.abort_on_degraded_settings!(cmd : String) : Nil
      return unless Settings.load_degraded?
      abort "gori settings #{cmd}: #{Settings.path} could not be loaded (see the warning above, " \
            "if any), so every section is at its factory default right now — this would #{cmd} " \
            "those defaults, not your settings.\nFix or remove that file, then re-run."
    end

    # The `gori <cmd>` twin of `Run.parse_args`'s tail: build the parser, let the command
    # register its flags, then add `-h` (so `--help` lists it last) and the two refusals whose
    # OptionParser defaults RAISE past `CLI.run` as a backtrace. Returned unparsed, because the
    # callers parse it their own way (`stray_args`) and several print it as their usage.
    # `missing_prefix` leads the missing-value refusal: `gori run` names the command there
    # (`Run.option_parser`), `gori <cmd>` never has. `on_error` lets run add the JSON
    # refusal while preserving the same diagnostic on stderr.
    def self.option_parser(prefix : String, missing_prefix : String = "", *,
                           on_error : Proc(String, NoReturn) = ->(message : String) { abort(message) },
                           & : OptionParser ->) : OptionParser
      OptionParser.new do |p|
        yield p
        p.on("-h", "--help", "Show this help") { puts p; exit 0 }
        p.invalid_option { |flag| on_error.call(CLI.unknown_option_message(prefix, flag, p)) }
        p.missing_option { |flag| on_error.call("#{missing_prefix}missing value for #{flag}") }
      end
    end

    # Let `name` answer for `flag`, which `p` already has: same value, same handler, and a note on
    # `flag`'s own help row instead of a row of its own. A flag the command registered itself
    # under `name` is left as it is.
    def self.alias_flag(p : OptionParser, name : String, flag : String) : Nil
      return if p.@handlers.has_key?(name)
      return unless handler = p.@handlers[flag]?
      p.@handlers[name] = handler
      rows = p.@flags
      row = rows.index(&.matches?(/\A\s*(?:-\S+,\s+)?#{Regex.escape(flag)}(?![\w-])/)) || return
      rows[row] = "#{rows[row]} (alias: #{name})"
    end

    # Refuse any leftover with `message`'s text (nil accepts them). Installed as the
    # `unknown_args` handler, which runs BEFORE `invalid_option` (both fire for an undeclared
    # flag), so the message also sees a stray FLAG first. Reads both halves: `after` is the run
    # following a `--` separator, which OptionParser strips and hands over separately, and
    # discarding it left `gori wizard -- --port 9000` launching with the flag silently dropped.
    private def self.refuse_leftovers(p : OptionParser, &message : Array(String) -> String?) : Nil
      p.unknown_args { |before, after| (msg = message.call(before + after)) && abort(msg) }
    end

    # `gori wizard`, `gori tutorial` and `gori update` take no arguments at all. A stray flag
    # and a stray word are named apart so `gori wizard --port 9000` reads as the misplaced
    # `gori tui` flag it actually is.
    private def self.extra_args_error(cmd : String, rest : Array(String), parser : OptionParser) : String?
      return nil if (first = rest.first?).nil?
      return unknown_option_message("gori #{cmd}", first, parser) if first.starts_with?('-')
      "gori #{cmd} takes no arguments (got #{first.inspect})\nRun 'gori #{cmd} --help' for its options."
    end

    # Every `invalid_option` handler's message (#1389): the flag, the nearest one this parser
    # knows when there is one, and where the rest are. It used to be the flag followed by the
    # command's whole usage — dozens of lines to hunt a one-letter typo in, and the same wall on
    # every command. `note` is an extra hint a command owes this refusal (`run shell`'s `--`).
    #
    # The names come from the parser's own handler table (`@handlers`), so the suggestion can
    # only ever be a flag that command really takes. `spec/cli/unknown_option_spec.cr` holds
    # every handler to this helper.
    def self.unknown_option_message(prefix : String, flag : String, parser : OptionParser,
                                    note : String? = nil) : String
      msg = "#{prefix}: unknown option: #{Output.term_safe(flag)}"
      msg += " #{note}" if note
      if hint = option_hint(flag, parser)
        msg += " — #{hint}"
      end
      "#{msg}\nRun '#{prefix} --help' for its options."
    end

    # What the operator most likely meant by `flag`, or nil. In order: a long flag typed with one
    # dash (`-mc`, ffuf's spelling of `--mc`), the start of a longer one (`--request` for
    # `--request-file`), a QL field typed as a flag on a command that filters by QL
    # (`--status 200`), and only then the nearest spelling, which read `--host` as `--sort`.
    private def self.option_hint(flag : String, parser : OptionParser) : String?
      name, _, value = flag.partition('=')
      names = parser.@handlers.keys
      return "did you mean -#{name}?" if name.size > 2 && names.includes?("-#{name}")
      if name.starts_with?("--") && name.size > 4
        longer = names.select(&.starts_with?(name))
        if 1 <= longer.size <= 3
          return "did you mean #{[longer[..-2].join(", "), longer.last].reject(&.empty?).join(" or ")}?"
        end
      end
      field = name.lchop("--")
      if QL::FIELDS.includes?(field) && parser.@flags.any?(&.includes?("--query=QL"))
        return "filter with -q '#{field}:#{Output.term_safe(value.presence || "…")}'"
      end
      nearest_flag(flag, names).try { |near| "did you mean #{near}?" }
    end

    # The registered flag nearest to `flag` (its `=value` dropped), long flags only: a short one
    # is a single letter, where every other letter is "one edit away".
    def self.nearest_flag(flag : String, names : Array(String)) : String?
      name = flag.partition('=')[0]
      return nil unless name.starts_with?("--") && name.size > 2
      longs = names.select(&.starts_with?("--"))
      Levenshtein.find(name, longs, name.size < 6 ? 1 : 2)
    end

    # Run `body` against a terminal `Tui.open_terminal` has just switched into raw mode + the
    # alternate screen, and restore it on every way out — including a DELIVERED SIGNAL, which
    # never reaches an `ensure` at all (the default disposition kills the process with no
    # stack unwind). `gori wizard` and `gori tutorial` were the only two surfaces that opened
    # a terminal without this: an SSH drop's SIGHUP, or `pkill gori`, handed the operator's
    # pane back in raw mode with the alternate screen up and mouse reporting on, recoverable
    # only with `reset`. App#run_tui has armed the same guard for the TUI all along — see
    # App::SignalGuard for why it restores and re-raises rather than nudging a channel.
    private def self.with_tui_terminal(term : Termisu, &)
      App::SignalGuard.new(-> { term.close; Tui::ConsoleGlyphs.restore_fullwidth_face; nil }).install
      begin
        yield
      ensure
        term.close # restore the terminal even on error
        Tui::ConsoleGlyphs.restore_fullwidth_face
        # Disarmed AFTER the close, in that order for the reason App#run_tui gives: until the
        # terminal is actually restored the guard is the only thing between a delivered
        # signal and a wrecked tty, and afterwards it would only re-close a closed Termisu.
        App::TUI_SIGNALS.each(&.reset)
      end
    end

    # `gori wizard` launches the interactive, step-by-step setup wizard (bind
    # address → theme → Miss Ring → review). It also runs automatically on first launch
    # (App#run_tui, when settings.json doesn't exist yet); this command re-runs it
    # anytime. Config-only — it edits settings.json + the live theme, so it sets up
    # its own terminal directly instead of going through App (which eagerly loads
    # the CA).
    private def self.run_wizard(args : Array(String)) : Nil
      # A real OptionParser, not a hand-rolled scan for -h: this used to IGNORE everything it
      # didn't recognise, so `gori wizard --port 9000` — which the help text below all but
      # invites, and which belongs to `gori tui` — was a silent no-op. Every other subcommand
      # aborts on an unknown flag; this one now does too.
      parser = option_parser("gori wizard") do |p|
        p.banner = "Usage: gori wizard\n" \
                   "  Interactive setup wizard: global proxy bind (default for projects), TUI theme, Miss Ring.\n" \
                   "  Runs automatically on first launch; use this to re-run it anytime.\n" \
                   "  Bind is the shared default — pin a different address per project in the Project tab;\n" \
                   "  `gori tui --listen/--port` override settings for one run only (not written to disk)."
        refuse_leftovers(p) { |rest| extra_args_error("wizard", rest, p) }
      end
      parser.parse(args)

      Paths.ensure_dirs
      Settings.load
      Tui::Theme.load_custom           # register user themes before the theme step
      Tui::Theme.apply(Settings.theme) # honour the persisted theme from the first frame
      # The wizard drives /dev/tty directly (not STDIN/STDOUT, which may be redirected
      # while a real terminal is still present), so the guard lives at the shared
      # Tui.open_terminal construction point (same as App#run_tui).
      term = Tui.open_terminal("run the wizard directly, not under CI or a detached/background job")
      # The wizard hands a failed persist back rather than printing onto a screen that is
      # about to be wiped — report it here, on the restored terminal, and fail the command.
      # Silently exiting 0 having written nothing was the worst version of this.
      err = with_tui_terminal(term) do
        # INSIDE the guarded block, mirroring App#run_tui: a signal delivered while these run
        # would otherwise leave the tty raw with the alternate screen up, and an enable_* that
        # raises needs the `ensure term.close` to cover it.
        term.enable_enhanced_keyboard       # Kitty disambiguation for IME/Unicode
        term.enable_mouse if Settings.mouse # SGR-1006 click + scroll-wheel nav
        term.enable_bracketed_paste         # as App#run_tui: without it a paste is typing (Tui::PasteGate)
        begin
          Tui::MouseDrag.enable if Settings.mouse
          Tui::SetupWizard.new(term).run
        ensure
          Tui::MouseDrag.disable
        end
      end
      if err
        STDERR.puts "gori: setup wizard: #{err}"
        exit 1
      end
    end

    # `gori tutorial` launches the guided TUI tour — tab/pane navigation, the
    # command palette (^P), the action menu (space), and edit mode (READ/INS) —
    # on a harmless mock of the UI. It is also offered at the end of `gori wizard`
    # / first launch; this command repeaters it anytime. Like the wizard it drives
    # /dev/tty directly, so it sets up its own terminal instead of going through App.
    private def self.run_tutorial(args : Array(String)) : Nil
      parser = option_parser("gori tutorial") do |p| # same reasoning as run_wizard's: no silent no-ops
        p.banner = "Usage: gori tutorial\n" \
                   "  Interactive tour of gori's TUI on a mock UI: tab/pane navigation,\n" \
                   "  the command palette (^P), the action menu (space), edit mode\n" \
                   "  (READ/INS), the proxy and CA, capture and intercept. Each lesson asks\n" \
                   "  you to try the key; a practice step covers the moves, then help,\n" \
                   "  quitting and a first-session checklist.\n" \
                   "  Also offered at the end of `gori wizard`; safe to re-run anytime."
        refuse_leftovers(p) { |rest| extra_args_error("tutorial", rest, p) }
      end
      parser.parse(args)

      Paths.ensure_dirs
      Settings.load
      Tui::Theme.load_custom           # honour user themes so the mock matches the real UI
      Tui::Theme.apply(Settings.theme) # render the tour in the persisted theme
      term = Tui.open_terminal("run the tutorial directly, not under CI or a detached/background job")
      finished = with_tui_terminal(term) do
        term.enable_enhanced_keyboard # Kitty disambiguation (mirrors the wizard)
        term.enable_mouse             # always on for the tour: Prev/Next buttons + mock clicks
        term.enable_bracketed_paste   # as App#run_tui: without it a paste is typing (Tui::PasteGate)
        tour = Tui::Tutorial.new(term)
        tour.run
        tour.finished?
      end
      # Finish drops back to the shell, and a silent prompt reads like a crash (#1382). Only on
      # Finish: esc/^C is someone leaving, not someone asking what comes next.
      puts "next: run `gori` to open a project" if finished
    end

    UPDATE_AVAILABLE_EXIT = 10

    private def self.run_update(args : Array(String)) : Nil
      exec_pkg = false
      check = false
      parser = OptionParser.new do |p|
        p.banner = "Usage: gori update [--exec | --check]"
        p.on("--exec", "For Homebrew/Snap: run the upgrade command (default: print only)") { exec_pkg = true }
        p.on("--check", "Only compare with the latest release: exit 0 up to date, 10 update available, 1 check failed") { check = true }
        p.on("-h", "--help", "Show this help") do
          puts p
          puts ""
          puts "Updates gori based on how it was installed:"
          puts "  • standalone binary  — download the latest GitHub release asset"
          puts "  • Homebrew           — print (or --exec) brew upgrade gori"
          puts "  • Snap               — print (or --exec) snap refresh gori"
          puts "  • Chocolatey         — print choco upgrade gori -y (run it with gori closed)"
          puts "  • pacman/AUR         — print yay/paru/pacman guidance"
          puts "  • deb (dpkg)         — print apt upgrade guidance"
          puts "  • rpm                — print dnf/yum/zypper guidance"
          puts "  • Nix (store path)   — print nix profile upgrade / flake-update guidance"
          puts ""
          puts "System paths under /usr/bin and /bin are classified by package ownership"
          puts "(pacman -Qo / dpkg-query -S / rpm -qf) and /etc/os-release."
          exit 0
        end
        p.invalid_option { |flag| abort CLI.unknown_option_message("gori update", flag, p) }
        # `gori update` takes no positional arguments, and `--exec` is its only
        # flag — so a `--` separator has nothing legitimate to protect. Without
        # this, `gori update -- --exec` parsed clean and silently dropped the
        # flag, and `gori update whatever` ran a full self-update on a typo. Same
        # failure, same guard, as `gori wizard` / `gori tutorial`.
        refuse_leftovers(p) { |rest| extra_args_error("update", rest, p) }
      end
      parser.parse(args)
      abort "gori update: --check only reports; it cannot be combined with --exec" if check && exec_pkg
      begin
        # Before either path: the release fetch dials through the configured upstream proxy and
        # host overrides, which only a load puts in place.
        Settings.load
        # 10, not diff(1)'s 1: every gori failure — a typo'd flag, an offline check — already
        # exits 1, and `gori update --check || notify` must not read one as an update.
        exit(Update.check ? UPDATE_AVAILABLE_EXIT : 0) if check
        Update.run(exec_package_commands: exec_pkg)
      rescue ex : Error
        abort "gori update: #{ex.message}"
      end
    end
  end
end
