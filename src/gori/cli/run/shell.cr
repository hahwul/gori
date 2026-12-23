# `gori run shell` — a terminal whose tools go through a live gori and trust its CA (#1238).
#
# The terminal counterpart of the TUI's Open browser: nothing global changes, the proxy and
# trust variables live in one shell (or one command). The environment itself is built by
# `ShellEnv`; this file only finds the gori to point it at and hands the result to a shell.
module Gori
  module CLI
    module Run
      @[Subcommand("shell", help: [
        {"shell", "Open $SHELL (or run -- CMD) proxied through a live gori and trusting its CA"},
        {"shell --print", "Print the export lines instead: eval \"$(gori run shell --print)\""},
        {"shell --print --format json", "The same environment as JSON, for a program that starts the client itself"},
      ])]
      private def self.cmd_shell(args : Array(String)) : Nil
        project_name : String? = nil
        db_path : String? = nil
        proxy : String? = nil
        ca_dir : String? = nil
        print = false
        syntax_name : String? = nil
        keep_no_proxy = false
        client_tag : String? = nil
        format = :text
        before = [] of String
        command = [] of String

        parser = OptionParser.new do |p|
          p.banner = "Usage: gori run shell [options] [-- CMD [ARGS...]]\n\n" \
                     "Start $SHELL (or run CMD and exit with its status) with the proxy variables pointed at\n" \
                     "a live gori and a CA bundle that trusts gori's root, so curl, git, Python, Go, Node and\n" \
                     "friends are captured without touching OS settings. The address comes from the gori\n" \
                     "capturing the project; nothing is live → it refuses, unless --proxy names one.\n\n" \
                     "  gori run shell                          # interactive, `exit` to leave\n" \
                     "  gori run shell -- curl https://target/  # one command\n" \
                     "  eval \"$(gori run shell --print)\"        # the shell you are already in\n"
          p.on("--project=NAME", "Point at the gori capturing project NAME (#{DEFAULT_PROJECT_HELP})") { |v| project_name = once(project_name, v, "--project") }
          p.on("--db=PATH", "Point at the gori capturing this SQLite db file") { |v| db_path = once(db_path, v, "--db") }
          p.on("--proxy=HOST:PORT", "Use this proxy address instead of looking up a live capture") { |v| proxy = v }
          p.on("--ca-dir=DIR", "CA directory (default: the capturing gori's, else ~/.gori/ca)") { |v| ca_dir = v }
          p.on("--print", "Print export lines for eval instead of starting a shell") { print = true }
          p.on("--shell=SYNTAX", "Syntax for --print: sh (default off Windows; bash, zsh) | fish | powershell (default on Windows; pwsh)") { |v| syntax_name = v }
          p.on("--keep-no-proxy", "Keep the inherited NO_PROXY instead of unsetting it") { keep_no_proxy = true }
          p.on("--client=TAG", "Name this client in its proxy login, so its flows carry client:TAG (1-64 of A-Z a-z 0-9 . _ -)") { |v| client_tag = v }
          format_flag(p, [:text, :json], "With --print: text (export lines, default) | json (the same facts for a program)") { |f| format = f }
          p.on("-h", "--help", "Show this help") { puts p; exit 0 }
          p.invalid_option { |f| usage_abort CLI.unknown_option_message("gori run shell", f, p, "(put the command after --: gori run shell -- CMD)") }
          p.missing_option { |f| usage_abort "gori run shell: missing value for #{f}" }
          p.unknown_args do |b, a|
            before = b
            command = a
          end
        end
        parser.parse(args)
        if msg = shell_usage_error(before, command, print, syntax_name, proxy, project_name, db_path) ||
                 shell_host_flags_error(print, format, syntax_name, client_tag)
          abort msg
        end
        syntax = syntax_name.try { |n| ShellEnv::Syntax.parse?(n) } || ShellEnv::Syntax.default

        project = proxy ? nil : resolve_read_project(project_name, db_path)
        target = capture_target(project, proxy, ca_dir)
        abort target if target.is_a?(String)
        strict_verify_note(target.ca_cert_path).try { |note| target.warnings << note }

        result =
          begin
            ShellEnv.build(target.authority, target.ca_cert_path, keep_no_proxy: keep_no_proxy, client_tag: client_tag)
          rescue ex : ShellEnv::Error
            failed_abort("gori run shell: #{ex.message}")
          end

        if print && format == :json
          STDOUT.puts CLI::Output.json_safe(shell_print_json(result, target, client_tag))
          return
        end
        if print
          (target.warnings + result.notes).each { |w| STDERR.puts "gori run shell: #{CLI::Output.term_line(w)}" }
          STDOUT.print ShellEnv.render(result, syntax, header: shell_print_header(result, target))
          return
        end
        exec_shell(command, result, target)
      end

      # Where the shell (or `gori run browser`) points, resolved: the dialable proxy host and
      # port, the root CA the capturing gori signs with, what to call it, and anything the
      # operator should hear.
      record CaptureTarget, host : String, port : Int32, ca_cert_path : String, label : String,
        warnings : Array(String) do
        def authority : String
          BindAddress.authority(host, port)
        end
      end

      # The flag combinations that cannot mean anything, as one sentence (nil when fine) — split
      # from the abort so a spec can pin it, like `two_targets_error`.
      def self.shell_usage_error(before : Array(String), command : Array(String), print : Bool,
                                 syntax_name : String?, proxy : String?, project_name : String?,
                                 db_path : String?) : String?
        prefix = "gori run shell"
        unless before.empty?
          return "#{prefix}: unexpected argument#{before.size == 1 ? "" : "s"} #{before.join(" ").inspect} " \
                 "— put the command after --: gori run shell -- #{before.join(" ")}"
        end
        return "#{prefix}: --print prints the environment; it does not run a command" if print && !command.empty?
        if name = syntax_name
          return "#{prefix}: --shell only applies to --print" unless print
          return "#{prefix}: unknown --shell #{name.inspect} (expected sh, fish or powershell)" unless ShellEnv::Syntax.parse?(name)
        end
        target_flags_error(prefix, proxy, project_name, db_path)
      end

      # `--proxy` against `--project`/`--db`, for every command that resolves a `CaptureTarget`.
      def self.target_flags_error(prefix : String, proxy : String?, project_name : String?,
                                  db_path : String?) : String?
        if proxy && (project_name.try(&.presence) || db_path.try(&.presence))
          return "#{prefix}: pass --proxy HOST:PORT or --project/--db, not both " \
                 "(--proxy names the address directly, so the project would be ignored)"
        end
        two_targets_error(project_name, db_path, prefix)
      end

      # The gori to point at: `--proxy` as given, else the one capturing `project`. A String
      # is the refusal, worded for `gori run <command>` so the commands sharing this refuse
      # alike. `CaptureStatus` is read only while the capture lock is held — the lock is
      # what makes the marker authoritative (capture_status.cr), and the LIVE port can differ from
      # the configured one when gori fell back to another. Another user's lock or marker is not
      # followed, and the refusal says so (`CaptureStatus.foreign_file`); `uid` is for specs.
      def self.capture_target(project : Project?, proxy : String?, ca_dir : String?, command : String = "shell",
                              uid : String? = CaptureStatus.uid) : CaptureTarget | String
        prefix = "gori run #{command}"
        default_ca = File.join(ca_dir || Paths.default_ca_dir, Proxy::Tls::CertAuthority::CA_CERT_FILE)
        return proxy_target(prefix, proxy, default_ca, ca_dir) if proxy
        return "#{prefix}: no project to point at — pass --project NAME, --db PATH or --proxy HOST:PORT" unless project

        if foreign = CaptureStatus.foreign_file(project.capture_lock_path, project.capture_status_path, uid)
          return "#{prefix}: #{foreign} belongs to another user, so gori does not take a proxy address " \
                 "or a CA from it — pass --proxy HOST:PORT (and --ca-dir DIR) to use that gori"
        end
        held = begin
          CaptureLock.held_at?(project.capture_lock_path)
        rescue ex
          return "#{prefix}: cannot check whether #{project.name} is being captured: #{ex.message}"
        end
        return not_live(prefix, project) unless held
        # The lock is taken before the marker is first written, so a gori still starting holds
        # one without the other; the refusal below says to retry.
        status = CaptureStatus.read_at(project.capture_status_path, uid)
        unless status
          return "#{prefix}: a gori holds #{project.name}'s capture lock but has not published its " \
                 "address (it may still be starting, or be an older gori) — retry, or pass --proxy HOST:PORT"
        end
        warnings = [] of String
        unless status.listening
          warnings << "capture is paused in #{project.name}, so the proxy refuses connections until it " \
                      "resumes (press c in gori)"
        end
        ca = ca_dir ? default_ca : (status.ca_cert_path || default_ca)
        return ca_refusal(prefix, ca, ca_dir) unless File.file?(ca)
        CaptureTarget.new(BindAddress.dial_host(status.host), status.port, ca,
          "#{project.name} on #{BindAddress.display(status.host, status.port, terse: true)}", warnings)
      end

      # `--proxy` as given: no capture is looked up, so the CA is `--ca-dir`'s or the default.
      private def self.proxy_target(prefix : String, raw : String, ca : String, ca_dir : String?) : CaptureTarget | String
        address = proxy_address(raw)
        return "#{prefix}: --proxy expects HOST:PORT (e.g. 127.0.0.1:8070), got #{raw.inspect}" unless address
        return ca_refusal(prefix, ca, ca_dir) unless File.file?(ca)
        host, port = address
        CaptureTarget.new(host, port, ca, BindAddress.authority(host, port), [] of String)
      end

      # `--proxy`'s value as a dialable host and port, or nil. `http://` is tolerated because that
      # is how the address is usually copied out of a proxy variable; a path, a query or
      # credentials are not an address.
      def self.proxy_address(value : String) : {String, Int32}?
        raw = value.strip
        raw = raw[7..] if raw.downcase.starts_with?("http://")
        raw = raw.rchop('/')
        return nil if raw.empty? || raw.includes?('/') || raw.includes?('@') || raw.includes?('?') || raw.includes?('#')
        uri = URI.parse("http://#{raw}")
        host = uri.host.presence
        port = uri.port
        return nil unless host && port && port.in?(1..65_535)
        {BindAddress.dial_host(host), port}
      rescue URI::Error | ArgumentError | OverflowError
        nil
      end

      private def self.ca_refusal(prefix : String, path : String, ca_dir : String?) : String
        "#{prefix}: no gori CA certificate at #{path} — " +
          (ca_dir ? "check --ca-dir" : "start gori once to create it, or pass --ca-dir DIR")
      end

      # Nothing captures `project`. Names the projects that ARE live, since the usual cause is a
      # gori open on a different project than the one the default picked.
      private def self.not_live(prefix : String, project : Project) : String
        live = [] of String
        begin
          ProjectRegistry.new(Paths.projects_dir).list.each do |p|
            next if p.db_path == project.db_path
            live << p.name if (CaptureLock.held_at?(p.capture_lock_path) rescue false)
            break if live.size >= 3
          end
        rescue
          # a registry that cannot be listed just loses the hint
        end
        hint = live.empty? ? "" : " (capturing now: #{live.join(", ")} — pass --project NAME)"
        "#{prefix}: no gori is capturing #{project.name} — start gori (or gori run capture) " \
        "first, or pass --proxy HOST:PORT#{hint}"
      end

      # A root minted before #1168, or imported without these extensions, fails Python 3.13+'s
      # strict verify, which this shell otherwise covers: said the way `gori ca` says it (#1706).
      def self.strict_verify_note(ca_path : String) : String?
        gaps = Proxy::Tls::CertAuthority.strict_verify_gaps(Proxy::Tls::Cert.read_pem(ca_path))
        return nil if gaps.empty?
        "#{Proxy::Tls::CertAuthority.strict_verify_warning(gaps)}. Run `gori ca regenerate` to " \
        "mint a root that has them, then re-trust it"
      rescue
        nil # a diagnostic that cannot run is not a reason to refuse the shell
      end

      # `--format` and `--client` against the rest of the command line: JSON is a `--print` form
      # (the interactive shell prints nothing), and has no shell syntax to pick.
      def self.shell_host_flags_error(print : Bool, format : Symbol, syntax_name : String?,
                                      client_tag : String?) : String?
        prefix = "gori run shell"
        if format == :json
          return "#{prefix}: --format json applies to --print" unless print
          return "#{prefix}: --shell does not apply to --format json" if syntax_name
        end
        if (tag = client_tag) && !ClientTag.valid?(tag)
          return "#{prefix}: --client #{tag.inspect} is not a client tag (1-64 of A-Z a-z 0-9 . _ -, starting with a letter or digit)"
        end
        nil
      end

      # `--print --format json`: the same facts as the export lines, for a host that builds a
      # child process's environment itself. `set` is in apply order; `unset` names what to
      # remove. Field names are a contract (docs: Running From a Host App) — add, never rename.
      #
      # The `GORI_SHELL_ORIG_*` records the export lines carry are left out. They exist so an
      # interactive gori shell can put the terminal's own variables back, and they hold those
      # variables verbatim — an inherited `HTTPS_PROXY=http://user:password@corp:3128` among them —
      # which a host applying `set` to every agent child would hand each child.
      def self.shell_print_json(result : ShellEnv::Result, target : CaptureTarget, client_tag : String?) : String
        JSON.build do |j|
          j.object do
            j.field "proxy", result.proxy_url
            j.field "proxy_address", target.authority
            j.field "client_tag", client_tag
            j.field "ca_cert", File.expand_path(target.ca_cert_path)
            j.field "ca_bundle", result.bundle_path
            j.field("set") { j.object { result.vars.each { |(k, v)| j.field k, v if v && !k.starts_with?(ShellEnv::ORIG_PREFIX) } } }
            j.field("unset") { j.array { result.vars.each { |(k, v)| j.string k unless v } } }
            j.field("notes") { j.array { (target.warnings + result.notes).each { |n| j.string n } } }
            j.field("not_covered") { j.array { ShellEnv::CAVEATS.each { |c| j.string c } } }
            j.field "capture", target.label
          end
        end
      end

      # `--print`'s comment header: what was set, how to apply it, and what it cannot reach.
      def self.shell_print_header(result : ShellEnv::Result, target : CaptureTarget) : Array(String)
        lines = [
          "gori shell environment — #{ShellEnv.sanitize_comment(target.label)}",
          "proxy #{ShellEnv.sanitize_comment(result.proxy_url)} · CA bundle #{ShellEnv.sanitize_comment(result.bundle_path)}",
          %(apply: eval "$(gori run shell --print)"  ·  fish: gori run shell --print --shell fish | source),
          "not covered:",
        ]
        ShellEnv::CAVEATS.each { |c| lines << "  #{c}" }
        lines
      end

      # Replace this process with the shell (or the command), so its exit status, its signals
      # and its job control are simply its own — nothing of gori is left running to relay them.
      private def self.exec_shell(command : Array(String), result : ShellEnv::Result, target : CaptureTarget) : NoReturn
        (target.warnings + result.notes).each { |w| STDERR.puts "gori run shell: #{CLI::Output.term_line(w)}" }
        program, argv =
          if command.empty?
            STDERR.puts "gori shell · #{CLI::Output.term_line(target.label)} · proxy #{result.proxy_url}"
            STDERR.puts "  CA bundle #{result.bundle_path} · $#{ShellEnv::MARKER_VAR} is set · `exit` to leave"
            {login_shell, [] of String}
          else
            {command[0], command[1..]}
          end
        # Crystal's runtime ignores SIGPIPE for itself, and an ignored signal survives exec:
        # without this the shell and everything it starts inherit it, and `yes | head` prints
        # "Broken pipe" instead of ending quietly. Nothing of ours writes after the exec.
        {% if flag?(:win32) %}
          # Windows' exec starts the child and ends this process at once, which hands the console
          # back to the parent shell while the child still reads it. Wait for it instead — and
          # live through the ^C meant for the child, which the console delivers to every process
          # on it. A handler, not `Process.ignore_interrupts!`: that state the child inherits.
          Signal::INT.ignore
          status = WindowsBatch.run(program, argv, env: result.to_env)
          exit status.exit_code? || 1
        {% else %}
          Signal::PIPE.reset
          Process.exec(program, argv, env: result.to_env)
        {% end %}
      rescue File::NotFoundError
        STDERR.puts "gori run shell: #{program}: command not found"
        exit 127
      rescue ex : File::Error | IO::Error
        STDERR.puts "gori run shell: cannot run #{program}: #{ex.message}"
        exit 126
      end

      # `$SHELL` when it names something runnable, else /bin/sh — or on Windows, which sets no
      # SHELL (Git Bash's is a POSIX path), `%COMSPEC%`.
      def self.login_shell(env = ENV) : String
        path = env["SHELL"]?.try(&.strip).presence
        return path if path && File.file?(path) && File::Info.executable?(path)
        {% if flag?(:win32) %}
          ShellEnv.comspec(env)
        {% else %}
          "/bin/sh"
        {% end %}
      end
    end
  end
end
