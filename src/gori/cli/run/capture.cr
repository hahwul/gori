# `gori run capture` — start the proxy and stream captured flows to STDOUT.
module Gori
  module CLI
    module Run
      @[Subcommand("capture", help: [
        {"capture", "Start the proxy and stream captured flows to STDOUT"},
      ])]
      private def self.cmd_capture(args : Array(String)) : Nil
        Settings.load # persisted bind is the default; flags override
        listen = Settings.bind_host
        port = Settings.bind_port
        # Only an actual flag reaches the runtime override layer below — `listen`/`port` are
        # pre-seeded from Settings and so can't say whether one was given.
        listen_flag = nil.as(String?)
        port_flag = nil.as(Int32?)
        db_path : String? = nil
        project_name : String? = nil
        insecure = false
        format = :text
        every : Time::Span? = nil
        max : Int32? = nil
        ca_dir = Paths.default_ca_dir
        ready_file : String? = nil
        parent_pid : Int64? = nil
        stdin_close_exits = false
        dom_hooks = false

        parse_no_positionals(args, "gori run capture",
          "pass the project as --project NAME and the bind address as --listen/--port") do |p|
          p.banner = "Usage: gori run capture [options]\n\nRun the proxy and stream captured flows to STDOUT until Ctrl-C (or --for / --max)."
          p.on("-lHOST", "--listen=HOST", "Listen address (default #{listen})") do |v|
            # An empty `-l "$UNSET"` was taken as given: it bound whatever the resolver picks
            # for the default (often ::1 only) while the banner said "all interfaces".
            abort "gori run capture: --listen needs an address (e.g. 127.0.0.1)" if v.strip.empty?
            if err = Settings.bind_host_error(v)
              abort "gori run capture: --listen: #{err.lchop("settings: ")}"
            end
            listen = listen_flag = v.strip
          end
          p.on("-pPORT", "--port=PORT", "Listen port (default #{port})") { |v| port = port_flag = parse_port(v) }
          p.on("--project=NAME", "Capture into project NAME (created if missing). Default: $#{DEFAULT_PROJECT_ENV}, else the project pinned by `gori run project switch`, else 'default'") { |v| project_name = once(project_name, v, "--project") }
          p.on("--db=PATH", "Capture into an explicit SQLite db file") { |v| db_path = once(db_path, v, "--db") }
          p.on("-k", "--insecure-upstream", "Do not verify upstream TLS certificates") { insecure = true }
          p.on("--ca-dir=DIR", "Directory for the root CA (default #{Paths.default_ca_dir}), as `gori --ca-dir` and `gori ca` take it") { |v| ca_dir = v }
          format_flag(p, [:text, :json, :jsonl], "Output: text (default) | jsonl (one object per flow, streamed) | json (one array, closed when the capture stops)") { |f| format = f }
          p.on("--dom-hooks", "Add gori's script to the pages in scope and record what they write to dangerous sinks (read them with `gori run dom`) and the pages they show without a request (`gori run sitemap --routes`). Needs a scope include rule; the response recorded in History stays the origin's") { dom_hooks = true }
          p.on("--for=DURATION", "Stop after DURATION (e.g. 30s, 5m, 1h)") { |v| every = parse_duration(v) }
          p.on("--max=N", "Stop after N completed flows") { |v| max = parse_count(v, "--max") }
          p.on("--ready-file=PATH", "Once listening, write {host, port, listening, ca, pid, db, applied_generation} as JSON to PATH (atomically, again when a scope reload applies a new generation); removed on exit") do |v|
            abort "gori run capture: --ready-file needs a path" if v.strip.empty?
            ready_file = File.expand_path(v, home: true)
          end
          p.on("--parent-pid=PID", "Stop as on SIGTERM once process PID exits (checked every second; exit status #{HOST_GONE_EXIT})") { |v| parent_pid = parse_parent_pid(v) }
          p.on("--exit-on-stdin-close", "Stop as on SIGTERM when STDIN reaches end of file, as it does when the program holding its other end exits (exit status #{HOST_GONE_EXIT})") { stdin_close_exits = true }
        end
        parent = parent_pid.try { |pid| open_capture_parent(pid) }

        Paths.ensure_dirs
        # The process-only override layer, not the persisted global: Session.open reads
        # `effective_bind_*`, and any `Settings.save` this run makes must not promote a `-l`/`-p`
        # into settings.json. See Settings.cli_bind_host.
        Settings.cli_bind_host = listen_flag
        Settings.cli_bind_port = port_flag
        project = resolve_capture_project(project_name, db_path)
        config = Config.new(listen, port, project.db_path, ca_dir,
          insecure_upstream: insecure)
        if (path = ready_file) && !Dir.exists?(File.dirname(path))
          abort "gori run capture: --ready-file directory does not exist: #{File.dirname(path)}"
        end
        ended = App.new(config).run_capture(project, format: format, max: max, every: every, ready_file: ready_file,
          parent: parent, stdin_close_exits: stdin_close_exits, dom_hooks: dom_hooks)
        exit_capture(ended)
      rescue ex : App::CaptureRefused
        refuse_capture(ex)
      ensure
        parent.try(&.close)
      end

      private def self.refuse_capture(ex : App::CaptureRefused) : NoReturn
        line = ex.message.to_s
        case cause = ex.cause
        when DB::Error, SQLite3::Exception
          refuse line, (open_failure_json(cause, refusal_reason(line), false) if json_stdout?)
        end
        kind = case ex.code
               when "PROJECT_BUSY" then "busy"
               when "NO_PROJECT"   then "open_failed"
               when "INTERNAL"     then "failed"
               else                     "invalid_argument"
               end
        abort line, kind, ex.code, retryable: kind == "busy"
      end

      private def self.parse_parent_pid(value : String) : Int64
        pid = value.strip.to_i64?
        return pid if pid && pid > 0
        abort "gori run capture: --parent-pid needs a process id (a positive integer), got #{CLI::Output.term_safe(value).inspect}"
      end

      # Before anything is opened: a typo, or a host that is already gone, must not leave a
      # capture running for the first second, and "not running" says which pid was meant.
      private def self.open_capture_parent(pid : Int64) : HostWatch::Parent
        parent = HostWatch::Parent.new(pid)
        abort "gori run capture: --parent-pid #{pid} is not running" if parent.gone?
        parent
      rescue ex : RuntimeError
        failed_abort("gori run capture: cannot watch --parent-pid #{pid}: #{ex.message}")
      end

      # Returns only for a run its own `--for` / `--max` ended, which exits 0 as before.
      private def self.exit_capture(ended : App::CaptureEnd) : Nil
        status = ended.cause.try { |cause| capture_exit_status(cause) } || 0
        # A printer still parked on a full pipe holds STDOUT's buffer, and `exit` flushes it: with
        # a reader that keeps the pipe open and never reads, the process would outlive its own
        # teardown (listener closed, files removed) until that reader went away. Skip the flush,
        # and the `at_exit` handlers with it: at worst a log line still queued is lost, where the
        # flush would hang a host that waits for the exit after its SIGTERM.
        Process.exit(status) if ended.output_stuck
        exit(status) unless status.zero?
      end

      # `--parent-pid` exited or STDIN closed under `--exit-on-stdin-close`: the host that started
      # the capture is gone. Not a 128+N status, because no signal was involved, and not 1, which
      # says something failed.
      HOST_GONE_EXIT = 4

      # STDOUT's reader went away: the status a SIGPIPE death gives, which is what a broken pipe
      # meant before the capture stopped in order, so a host reads the same answer.
      OUTPUT_CLOSED_EXIT = 141

      # The exit status of a capture that did not end by its own `--for` / `--max`: 129 for HUP, as
      # dying by it gave, and 130 for INT/TERM, as documented (Windows has no HUP); 141 when its
      # reader went away, 1 when STDOUT refused a write otherwise, 4 when its host went away.
      def self.capture_exit_status(cause : Signal | App::CaptureStop) : Int32
        case cause
        in Signal
          {% if flag?(:win32) %}
            130
          {% else %}
            cause == Signal::HUP ? 129 : 130
          {% end %}
        in App::CaptureStop
          case cause
          in .output_closed? then OUTPUT_CLOSED_EXIT
          in .output_failed? then 1
          in .host_gone?     then HOST_GONE_EXIT
          end
        end
      end
    end
  end
end
