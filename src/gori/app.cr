require "log"
require "./bind_address"
require "./config"
require "./paths"
require "./settings"
require "./project"
require "./project_registry"
require "./session"
require "./store"
require "./idle_gc"
require "./proxy/tls/cert_authority"
require "./cli/output"
require "./capture_completion"
require "./host_watch"
require "./verb"
require "./verbs/core"
require "./verbs/history"
require "./verbs/sitemap"
require "./verbs/issues"
require "./verbs/comparer"
require "./verbs/diff"
require "./verbs/params"
require "./verbs/decoder"
require "./verbs/jwt"
require "./verbs/cookie"
require "./verbs/rewriter"
require "./verbs/colormarker"
require "./verbs/authorize"
require "./verbs/notes"
require "./verbs/host_overrides"
require "./verbs/activity"
require "./verbs/env"
require "./tui"
require "./tui/runner"
require "./tui/project_picker"
require "./tui/setup_wizard"

module Gori
  # Top-level orchestrator. Owns the shared cert authority + verb registry and
  # process lifecycle. Each open project runs as a Session (its own store +
  # proxy). The TUI loops picker → session → shell; headless opens one default
  # session directly.
  class App
    getter config : Config
    getter ca : Proxy::Tls::CertAuthority
    getter registry : Verb::Registry

    # How often headless `gori run capture` re-reads Rewriter rules AND Scope from the
    # store, so `gori run rewriter add/rm/enable/disable` / `gori run project scope
    # add/rm` against the SAME running project take effect without a restart
    # (docs/content/guide/proxy.md promises "no restart" for Rewriter; Scope has the
    # same expectation — its Sandbox gate is enforced off this SAME live object). The TUI
    # gets Rewriter on demand via the `r` key (Rewriter::rewriter_reload) and Scope via its
    # own store data_version poll (Runner#apply_external_change); headless has neither a
    # keyboard nor that poll, so it re-reads both on a timer instead. A couple of seconds
    # keeps external edits feeling live without hammering the store — matching the OAST
    # poller's interval scale.
    RELOAD_POLL_INTERVAL = 2.seconds

    # What a headless open of a project over its retention cap says, once: `gori run capture`
    # here and the `gori run` commands that add enough flows to sweep (`CLI::Run.say_over_retention`).
    # One home, so the two cannot drift. `capture: false` is such a command (an import, a crawl,
    # `fuzz --record-history`), so it names neither a running capture nor a stop.
    def self.over_retention_line(count : Int64, cap : Int32, *, capture : Bool = true) : String
      "#{Gori.plural(count, "old flow")} will be deleted as #{capture ? "capture runs" : "flows are added"}: " \
      "retention keeps the newest #{cap}. To keep them, #{capture ? "stop and " : ""}raise retention.max_flows in settings.json."
    end

    # Signals headless `gori run capture` winds down on, rather than dying from. HUP is among
    # them because a capture is often run unattended — by a host app, under a supervisor, in a
    # session that closes — and dying by the default action left its `.capture.status` and its
    # `--ready-file` behind, naming a listener that was gone. It still exits 129 (`CLI::Run`),
    # so a script reading the status sees the same answer the default action gave.
    {% if flag?(:win32) %}
      # Windows has no HUP; a closed console window arrives as TERM (`win32_signal.cr`).
      CAPTURE_SIGNALS = [Signal::INT, Signal::TERM]
    {% else %}
      CAPTURE_SIGNALS = [Signal::INT, Signal::TERM, Signal::HUP]
    {% end %}

    # Why a headless capture stopped when neither a signal nor its own `--for` / `--max` did.
    # Each one maps to its own exit status (`CLI::Run.capture_exit_status`).
    enum CaptureStop
      OutputClosed # STDOUT's reader went away (a broken pipe, or no STDOUT at all)
      OutputFailed # STDOUT refused a write for another reason (a full disk)
      HostGone     # `--parent-pid` exited, or STDIN closed under `--exit-on-stdin-close`
    end

    # How a capture ended: its cause (nil for `--for` / `--max`), and whether the printer was
    # still stuck writing to a STDOUT nobody drains, in which case the exit must not flush it.
    alias StopCause = Signal | CaptureStop
    record CaptureEnd, cause : StopCause?, output_stuck : Bool

    # A capture that did not start: the whole STDERR text, and the error code of
    # `gori run capture --format json`. Raised so the command answers it like its other refusals.
    class CaptureRefused < Gori::Error
      getter code : String

      def initialize(message : String, @code : String, cause : Exception? = nil)
        super(message, cause)
      end
    end

    # Signals the interactive TUI must not be killed by outright: the same set. HUP matters most
    # here, because only this path leaves a terminal's line discipline altered: an SSH drop
    # delivers HUP to a gori whose tmux/screen session OUTLIVES it, so the pane is handed back in
    # raw mode with the alternate screen and SGR-1006 mouse reporting still on and only `reset`
    # recovers it.
    TUI_SIGNALS = CAPTURE_SIGNALS

    # Restores the terminal when a DELIVERED signal would otherwise kill the TUI outright.
    #
    # Why NOT run_capture's orderly `@shutdown` channel: that works there because capture's
    # MAIN fiber is already parked on `@shutdown.receive`, so the send wakes the very fiber
    # that owns the teardown. The TUI's main fiber is inside Runner's event loop, which App
    # holds no channel into, and a `Signal.trap` body runs on its OWN fiber — it cannot
    # unwind someone else's stack, so it can never reach `run_tui`'s `ensure term.close`.
    # An orderly handler here would therefore restore nothing AND not exit. So the handler
    # does the teardown itself and then dies FROM the signal under the default disposition,
    # which keeps the exit status the conventional 128+signo (143 TERM / 130 INT / 129 HUP)
    # that `pkill`, a wrapper script or a supervisor reads.
    #
    # Nothing else is torn down, deliberately. The store is SQLite in WAL mode (crash-safe —
    # the next open recovers) and the capture lock is a BSD flock the kernel frees when the
    # process dies (capture_lock.cr: "freed by the kernel on close / exit"), so neither needs
    # a store call from the signal fiber while the main fiber may be mid-write. A hang here
    # would be strictly worse than the bug: it turns "killed with a wrecked terminal" into
    # "not killed at all".
    #
    # `arm` and `die` are injected because both are process-global and unspeccable for real:
    # a trap installed by an example leaks into every later one, and the real `die` takes the
    # suite down with it. Production `arm` installs a ONE-SHOT trap — it resets the signal to
    # its default disposition BEFORE running the handler, so if `restore` ever hangs a second
    # `pkill` still kills us instead of finding gori unkillable short of SIGKILL.
    class SignalGuard
      REAL_ARM = ->(sig : Signal, handler : Proc(Nil)) do
        sig.trap do
          sig.reset
          handler.call
        end
      end

      # Never returns: a signal sent to self under the default disposition terminates the
      # process inside the `kill` syscall, before any further fiber can be scheduled.
      {% if flag?(:win32) %}
        # Windows cannot signal a process: exit with the status a signal death reads as.
        REAL_DIE = ->(sig : Signal) { exit 128 + sig.value }
      {% else %}
        REAL_DIE = ->(sig : Signal) { Process.signal(sig, Process.pid) }
      {% end %}

      def initialize(@restore : Proc(Nil),
                     @signals : Array(Signal) = TUI_SIGNALS,
                     @arm : Proc(Signal, Proc(Nil), Nil) = REAL_ARM,
                     @die : Proc(Signal, Nil) = REAL_DIE)
      end

      def install : Nil
        # One handler per signal, each closing over its OWN `sig`, so the process dies from
        # the signal it actually received and the exit status matches.
        @signals.each { |sig| @arm.call(sig, -> { fire(sig) }) }
      end

      private def fire(sig : Signal) : Nil
        begin
          @restore.call
        rescue
          # Best effort. The tty is already in the state this exists to prevent and there is
          # nowhere on a half-torn-down screen to report the failure — but exiting with the
          # right status still matters, so fall through to `die` rather than propagating
          # into the signal fiber.
        end
        @die.call(sig)
      end
    end

    def initialize(@config : Config)
      Paths.ensure_dirs
      @ca = Proxy::Tls::CertAuthority.load_or_create(@config.ca_dir)
      @registry = Verbs.registry
      @shutdown = Channel(Nil).new(1)
    end

    # Interactive TUI: pick a project, run its shell, return to the picker on
    # `q`, exit on quit. Logs go to a file (never STDOUT — that's the screen).
    #
    # `open_db_path`, when given (CLI `--db=PATH`), opens that database directly —
    # skipping the picker — before ever showing it; `q` from that session still
    # falls through to the normal picker below, so navigating elsewhere afterward
    # still works. `settings_warning` is anything Settings.load has to say about the
    # file it loaded: it was written to STDERR, which the alt screen is about to wipe.
    # `open_project` (`--project=NAME`) does the same for a project the registry already names.
    def run_tui(open_db_path : String? = nil, settings_warning : String? = nil, open_project : Project? = nil) : Nil
      Tui.bind_log_file                # gori.log, and OFF the screen — see Tui.bind_log_file
      Tui::Theme.load_custom           # register user themes from <GORI_HOME>/themes/*.json
      Tui::Theme.apply(Settings.theme) # honour the persisted theme from the first frame (picker included)
      projects = ProjectRegistry.new(Paths.projects_dir)
      # /dev/tty guard at the shared construction point: covers both this TUI and the
      # first-run wizard auto-launched below, so a no-tty run (CI/detached) gets a clean
      # message instead of a raw backtrace.
      term = Tui.open_terminal("run it directly, not under CI or a detached/background job, or use 'gori run capture' for non-interactive capture")
      # Termisu.new (just above) runs its OWN `Log.setup("*", ...)` unless told not to, aimed at
      # TERMISU_LOG_FILE (default /tmp/termisu.log, a shared, unbounded, non-project-scoped
      # file). `Tui.open_terminal` heads that off around the constructor, so ordinarily there is
      # nothing here to undo. This stays because the guard yields to an operator who exported
      # TERMISU_LOG_LEVEL themselves, and because Crystal's `Log.setup` always fully
      # reconfigures the root logger (clears prior bindings first): whichever call runs LAST
      # wins process-wide, and Termisu's would otherwise silently swallow every subsequent
      # `Log.*` call gori itself makes, including the "failed to open session" error this TUI
      # depends on landing in gori.log. Re-assert gori's binding now that Termisu has had its
      # say (same memoized io — no new fd, no duplicate lines).
      Tui.bind_log_file
      IdleGc.start # hand the heap a capture burst grew back to the OS once the process is idle

      begin
        # Armed FIRST, before anything else in this block: `open_terminal` above has ALREADY
        # switched the tty into raw mode and entered the alternate screen, so from here on the
        # terminal is only recoverable through `term.close` — and a DELIVERED signal never
        # reaches the `ensure` below, because the default disposition kills the process with
        # no stack unwind. Without this, `pkill gori` (or an SSH drop's SIGHUP) handed the
        # operator's pane back with ECHO/ICANON/ISIG/OPOST off, the alternate screen up and
        # mouse reporting on; only `reset` recovered it. See SignalGuard for why this restores
        # and re-raises instead of nudging a shutdown channel the way run_capture does.
        SignalGuard.new(-> { term.close; Tui::ConsoleGlyphs.restore_fullwidth_face; nil }).install
        # enable_* run INSIDE the begin so `ensure term.close` restores the tty if either
        # raises after open_terminal already switched it into raw mode (else the user's shell
        # is left in raw/no-echo).
        term.enable_enhanced_keyboard # Kitty 17u (disambig + report_text) for better IME/Unicode; avoids report_all_keys(31u) which can split Hangul jamo. Committed text via raw UTF-8 bytes (IME composed syllables) + CSI for specials; Preedit via 0-code CSI if terminal provides.
        if Settings.mouse
          term.enable_mouse     # SGR-1006 click + scroll-wheel nav; one enable covers both the picker and the runner (same term). Runner reconciles live on settings save; term.close disables on exit.
          Tui::MouseDrag.enable # mode 1002 on top: motion while a button is held, i.e. drag-to-select. Ours because termisu writes 1000+1006 only — see MouseDrag.
        end
        # DEC 2004. Unconditional and not a setting: without it a paste is indistinguishable
        # from typing, and on a terminal that maps the LF of a pasted CRLF to a second CR one
        # pasted line break arrives as CR CR — two Enters, a blank line after every pasted
        # line, and in the Repeater editor a head that ends right after the request line (no
        # Host → the origin answers 400). With it the terminal sends the clipboard bytes
        # verbatim between \e[200~ and \e[201~, which `Tui::PasteNewline` swallows. Terminals
        # that don't implement 2004 ignore the sequence and fall back to PasteNewline's pair
        # rule, so enabling it can only help. term.close disables it on exit.
        term.enable_bracketed_paste
        # First-run onboarding: no settings.json yet → walk the user through bind /
        # theme setup once. Inside `begin` so the `ensure term.close` restores
        # the terminal if it raises. The wizard persists settings.json (even on skip),
        # so it never auto-launches again.
        #
        # It stages `Settings.bind_host`/`bind_port` — the PERSISTED global, which a `-l`/`-p`
        # flag deliberately no longer touches (Settings.cli_bind_host). That separation is what
        # keeps the wizard from writing a one-run override into settings.json as the permanent
        # default, while this session still binds where the flag said.
        target = open_project || open_db_path.try { |path| project_for_db_path(path) }
        handoff = target ? Tui::Tutorial::Handoff::Direct : Tui::Tutorial::Handoff::Picker
        wizard_error = File.exists?(Settings.path) ? nil : Tui::SetupWizard.new(term, handoff, first_run: true).run
        # `notice` is the picker's one-line "here is why you are looking at this screen".
        # A failed open used to fall through to the picker in SILENCE, its reason reachable
        # only by knowing to read ~/.gori/gori.log, so an operator who typo'd `--db` saw
        # "no projects yet" and read it as "my capture is gone". Every `gori run` surface
        # already names this failure; the interactive one was the only one that did not.
        #
        # A corrupt settings.json starts on the row and a failed --db open then displaces
        # it, being the more immediate explanation of what is on screen. Neither is lost:
        # the settings warning also went to STDERR and names the `.corrupt` copy it kept.
        #
        # A failed wizard persist outranks both, and unlike the others it never touched STDERR —
        # the wizard hands it back precisely because its own screen was about to be wiped. It is
        # specifically the SKIP path's failure: a failed `finish` keeps the user on REVIEW to
        # retry, so what reaches here is "settings.json could not be materialised at all", whose
        # only other symptom is the wizard silently re-opening on every launch.
        notice = wizard_error.try { |e| "setup wizard: #{e}" } || settings_warning
        if target
          outcome, db_error = open_and_run(target, term, notice: notice)
          return if outcome == :quit
          notice = db_error || notice
        end
        resume_search = nil.as(Tui::ProjectSearchOverlay?)
        loop do
          picker = Tui::ProjectPicker.new(term, projects, notice: notice, resume_search: resume_search)
          project = picker.run
          break unless project # nil => quit gori
          # Reassigned every pass: a picker-chosen project that won't open reports it the
          # same way, and a successful open clears the previous failure's notice.
          # `focus_flow_id` is set when the pick came from a cross-project search hit (#1229).
          outcome, notice = open_or_report_guard(project, term, picker.focus_flow_id)
          break if outcome == :quit
          resume_search = picker.search_on_return
        end
      ensure
        term.close # restore the terminal even on error
        Tui::ConsoleGlyphs.restore_fullwidth_face
        # Disarm AFTER the close, not before: until `term.close` has actually run, the guard is
        # still the only thing standing between a delivered signal and a wrecked tty. Ordered
        # the other way there'd be a window where a signal mid-teardown left the terminal half
        # restored. What this closes is the window on the far side — the traps outliving the
        # terminal they capture, so a signal arriving during process teardown would re-close an
        # already-closed Termisu (harmless, the guard swallows it) and exit 143 instead of 0.
        TUI_SIGNALS.each(&.reset)
      end
    end

    # Wraps an explicit `--db` path as a one-off Project, bypassing the registry
    # entirely. Never ephemeral — Project#cleanup deletes ephemeral projects' dirs
    # on close, which must never happen to a file the user pointed us at directly.
    # Named after the containing directory for the conventional `gori.db` filename
    # (mirrors how registry projects are named after their dir), else after the
    # file's own basename.
    private def project_for_db_path(db_path : String) : Project
      base = File.basename(db_path)
      name = base == Project::DB_FILE ? File.basename(File.dirname(db_path)) : File.basename(db_path, File.extname(db_path))
      Project.new(name.presence || db_path, db_path)
    end

    # Non-interactive capture into `project`. Binds the proxy (fatal on failure, as
    # capture is the whole point here), streams each completed/errored flow (`:text` = the
    # legacy line, `:jsonl` = one object per line, `:json` = one array, closed when the stream
    # ends — see `capture_printer`), and runs until INT/TERM/HUP, an optional wall-clock
    # `every` duration, an optional completed-flow `max`, a STDOUT whose reader went away, or —
    # when asked — the host that started it going away (`parent`, `stdin_close_exits`).
    # The returned cause is nil when `--for` / `--max` ended the run on purpose.
    def run_capture(project : Project, format : Symbol, max : Int32?, every : Time::Span?,
                    ready_file : String? = nil, parent : HostWatch::Parent? = nil,
                    stdin_close_exits : Bool = false, dom_hooks : Bool = false) : CaptureEnd
      setup_logging
      App.quiet_broken_stdio
      session =
        begin
          Session.open(@config, @ca, @registry, project)
        rescue ex : DB::Error | SQLite3::Exception
          # Mirror the read-side commands: a --db that isn't a SQLite database (or is
          # unreadable) gets a clean error, not a raw DB::ConnectionRefused backtrace.
          raise CaptureRefused.new("gori run capture: cannot open database #{project.db_path}: " \
                                   "#{ex.message.presence || "not a valid SQLite database (or unreadable)"}", "NO_PROJECT", ex)
        rescue ex : Gori::Error
          # Not a database, or one a newer gori wrote.
          raise CaptureRefused.new("gori: #{ex.message}", "NO_PROJECT")
        end
      # The open-time token-grammar reconcile, on this surface's channel. `Log` rather than a bare
      # STDERR line so it lands in the same stream as the rest of a capture's diagnostics — and
      # never in the `:json` flow stream on STDOUT, which is somebody's input.
      session.env_syntax_migration.try(&.notices.each { |line| Log.info { line } })
      Settings.take_env_syntax_global_migration.try { |g| Log.info { g.line } }
      if (n = session.over_retention_on_open) > 0
        Log.warn { App.over_retention_line(n, Settings.retention_flows) }
      end
      if err = session.bind_error
        # The lock is the project's, so --port cannot help that one.
        fix, code = if session.capturing_lock_held?
                      {"check --listen, or free the port (another program may hold it) or pass --port.", "INTERNAL"}
                    elsif session.capture_lock_unavailable?
                      {"#{session.capture_lock_fix || "check write permission on the project dir"}.", "INTERNAL"}
                    else
                      {"close that instance first.", "PROJECT_BUSY"}
                    end
        session.close
        raise CaptureRefused.new("gori: not capturing — #{err}\n  #{fix}", code)
      end
      enable_dom_hooks(session) if dom_hooks
      # Before the ready file exists: a host that sends TERM the moment it appears must reach
      # the orderly stop, not the default action. A signal that lands this early is held in
      # `@shutdown` and `serve_capture` stops at once.
      install_signal_traps
      begin
        print_banner(session, max, every)
      rescue IO::Error
        # STDERR's reader is gone; the capture itself does not need it
      end
      serve_capture(session, format, max, every, ready_file, parent: parent,
        stdin: stdin_close_exits ? STDIN : nil)
    end

    # `--dom-hooks`: refused rather than ignored when no scope says whose pages to change.
    private def enable_dom_hooks(session : Session) : Nil
      return if session.dom.enable
      session.close
      raise CaptureRefused.new("gori: --dom-hooks needs a scope include rule, so gori knows whose pages to change\n" \
                               "  add one with `gori run project scope add`.", "INVALID_ARGUMENT")
    end

    # The capture once its listener is up: the ready file, the printer, the reload loop, the
    # host watches, then the orderly teardown on whichever stop comes first. Split from
    # `run_capture` so a spec can drive it with its own session and `output`: `run_capture` also
    # binds logging and installs process-wide signal traps.
    def serve_capture(session : Session, format : Symbol, max : Int32?, every : Time::Span?,
                      ready_file : String?, *, output : IO = STDOUT, parent : HostWatch::Parent? = nil,
                      stdin : IO? = nil,
                      parent_poll : Time::Span = HostWatch::POLL_INTERVAL,
                      notices : IO = STDERR, printer_drain : Time::Span = 2.seconds) : CaptureEnd
      @notices = notices
      ready = ready_file.try { |path| write_ready_file(path, session) }
      IdleGc.start # hand the heap a capture burst grew back to the OS once the process is idle
      printer_done = Channel(Nil).new(1)
      spawn { capture_printer(session, format, max, printer_done, output) }
      reload_stop = spawn_reload_loop(session)
      parent_stop = parent.try do |watched|
        HostWatch.watch_parent(watched, parent_poll) { stop_capture(CaptureStop::HostGone, "process #{watched.pid} (--parent-pid) exited") }
      end
      stdin.try { |io| HostWatch.watch_stdin(io) { stop_capture(CaptureStop::HostGone, "STDIN closed (--exit-on-stdin-close)") } }
      if span = every
        # Wall-clock terminator: nudge the same shutdown channel the signal traps use.
        spawn do
          sleep span
          stop_capture(nil)
        end
      end
      @shutdown.receive
      parent_stop.try(&.close)
      # Unbuffered: this rendezvous only completes once the reload fiber is parked back
      # at `select` (never mid-reload), so by the time it returns the fiber is guaranteed
      # to make no further store calls — safe to close the store right after.
      reload_stop.send(nil) rescue nil
      session.close
      ready.try { |path| File.delete?(path) rescue nil }
      # The printer owns the stream's last bytes (a `--format json` array's closing `]`), and
      # closing the session is what ends it: wait for it, so the process cannot exit with the
      # array still open. Bounded, so a printer stuck on a full pipe cannot hold the exit.
      stuck = false
      select
      when printer_done.receive
      when timeout(printer_drain)
        stuck = true
      end
      CaptureEnd.new(@stop_cause, stuck)
    end

    # Crystal 1.22+ exits 141 from INSIDE a write to a broken STDOUT or STDERR pipe, so a capture
    # whose host had died skipped its whole teardown on the next flow: the status and ready files
    # stayed behind. Off, the write raises IO::Error, which the printer turns into an orderly
    # stop. SIGPIPE itself cannot get there first: the runtime ignores it at startup. Crystal 1.21
    # (shard.yml's floor) has neither the exit nor the setter.
    def self.quiet_broken_stdio : Nil
      {% if IO::FileDescriptor.has_method?(:exit_on_broken_pipe=) %}
        STDOUT.exit_on_broken_pipe = false
        STDERR.exit_on_broken_pipe = false
      {% end %}
    end

    # The first stop wins: a TERM that arrives while `--max` is already winding the capture
    # down does not turn a finished run into an interrupted one. Never blocks — it runs inside
    # signal traps, and `@shutdown` holds one token. `why` is the one STDERR line a stop the
    # host did not ask for gets.
    @stop_cause : StopCause? = nil
    @stopping = false
    @notices : IO = STDERR

    private def stop_capture(cause : StopCause?, why : String? = nil) : Nil
      return if @stopping
      @stopping = true
      @stop_cause = cause
      select
      when @shutdown.send(nil)
      else
      end
      # After the send, so a STDERR nobody drains cannot hold the stop back.
      if why
        @notices.puts "gori run capture: #{why}; stopping" rescue nil
      end
    end

    # `open_and_run`, but answering a project that a compact or a delete is holding RIGHT NOW
    # without making the operator watch a frozen screen first.
    #
    # `Store.open` waits out `OpenLock::CONTENTION_BUDGET` (~2s) before refusing, which is the
    # right call for a one-shot CLI or an MCP tool: nobody is there to retry, so waiting beats
    # failing. Here the opposite holds. The picker is still the last frame on the terminal and
    # there is nothing rendering a spinner over it, so those two seconds are an Enter that did
    # nothing — indistinguishable from a hang, and ending in a message that says "try again in a
    # moment" to an operator whose finger is already on the key that would.
    #
    # A probe, not a substitute for the budget: this only skips the wait when a guard is
    # ALREADY held. A compact that starts in the gap between the probe and the open falls
    # through to `try_shared` and waits it out exactly as before, which is the rare race inside
    # an already-rare collision.
    private def open_or_report_guard(project : Project, term : Termisu,
                                     focus_flow_id : Int64? = nil) : {Symbol, String?}
      if OpenLock.guarded?(project.db_path)
        # `:back` with a reason is the picker's own "here is why you are looking at this
        # screen" channel — the same one a failed open uses, so this needs no new surface.
        return {:back, OpenLock.guarded_message(project.db_path)}
      end
      open_and_run(project, term, focus_flow_id)
    end

    # `{outcome, error}`. `outcome` is :quit (leave gori) or :back (return to the picker);
    # `error` is a one-line reason and is non-nil ONLY when the session never opened, so the
    # caller can tell "the user pressed q" apart from "this project never opened" — both of
    # which are :back, and only one of which is worth putting on screen.
    #
    # `focus_flow_id` opens the session on that flow's History detail (see
    # `Runner#focus_flow_on_start`).
    #
    # `notice` is the picker's line for a `--db` open, which skips the picker: said on entry
    # instead (toast + ring), or a corrupt settings.json ran the whole session on defaults with
    # nothing on screen to say so.
    private def open_and_run(project : Project, term : Termisu, focus_flow_id : Int64? = nil,
                             notice : String? = nil) : {Symbol, String?}
      # Pick up any bind address / verify-upstream toggle changed via Settings since startup
      # (the previous session kept its values; this one opens on the new ones). `startup_*`,
      # not the bare globals: a `-l`/`-p` flag lives in its own layer now, and dropping it here
      # would silently un-apply the override on the second project opened in a session.
      # Session.open then layers the project's own pin on top (effective_bind_*).
      @config.listen = Settings.startup_bind_host
      @config.port = Settings.startup_bind_port
      @config.insecure_upstream = !Settings.verify_upstream?
      session =
        begin
          # Interactive: auto-fall-back to a free port if the configured one is
          # taken (a 2nd gori instance), so capture just works on a new port.
          Session.open(@config, @ca, @registry, project, bind_fallback: true)
        rescue ex
          # A failed open must not crash the TUI with a backtrace into the alt-screen — log
          # it and fall back to the picker, WITH the reason (a silent fall-back reads as
          # "the project is empty"). Session.open already cleaned up any partially-opened
          # resources. Note this is not the port-taken path: the interactive open passes
          # bind_fallback and Session treats a failed bind as non-fatal (capture-off +
          # a toast), so what lands here is a store that could not be opened at all.
          Log.error(exception: ex) { "failed to open session for project '#{project.name}'" }
          return {:back, project.open_failure_reason(ex)}
        end
      begin
        runner = Tui::Runner.new(session, term)
        runner.focus_flow_on_start = focus_flow_id
        notice.try { |n| runner.status(n, :error) }
        # Verify on but no CA trust store resolvable (e.g. a static musl build on a host
        # without a standard CA bundle): every HTTPS flow would fail upstream verification
        # (#323). Surface it once at startup — the per-flow error (#332) explains each failure,
        # this explains WHY up front.
        if Settings.verify_upstream? && (warning = Proxy::Upstream.trust_store_warning)
          runner.notifications.push(:warn, warning)
        end
        # An outbound-TLS rule this OpenSSL cannot apply (a `groups`/`sigalgs` typo, a client
        # certificate that has since moved). Same shape and same reason as the line above: the
        # per-flow error explains each failure, this explains WHY up front — and this table is
        # hand-edited JSON, so there was no save for its validator to run at.
        Settings.outbound_tls_warnings.each { |w| runner.notifications.push(:warn, w) }
        Proxy::Tls::KeyLog.notice.try { |n| runner.notifications.push(:warn, n) }
        # Upstream ROUTING that is accepted but probably not what was meant: the legacy
        # `https://` spelling (which means a plaintext CONNECT proxy), an unreadable proxy CA,
        # proxy certificate verification switched off. None of them refuses a dial, so without
        # this they are invisible until traffic goes somewhere the operator did not intend.
        Settings.upstream_proxy_warnings.each { |w| runner.notifications.push(:warn, w) }
        {runner.run, nil}
      ensure
        session.close
      end
    end

    private def capture_printer(session : Session, format : Symbol, max : Int32?,
                                done : Channel(Nil), output : IO) : Nil
      printed = 0
      completion = CaptureCompletion.new
      # `json` is ONE array, as on every other command, and `jsonl` one object per line (#1386).
      # It used to be JSON-Lines for both. The array is opened at once, each flow is written as
      # it completes, and it is closed in the `ensure` below whichever way the stream ends —
      # `--max`, `--for`, a signal — so what a consumer collects is always one JSON document.
      array = format == :json
      if array
        output.print '['
        output.flush
      end
      loop do
        event = session.flow_events.receive
        next unless row = capture_event_row(session.store, event)
        next unless completion.count?(event, row)
        # An upgraded flow emits an :updated event for its handshake and another :updated event
        # for each captured message. Count it only on the one completion event after the tunnel
        # closes; ordinary flows still count on their response update.
        print_capture_row(output, session.store, row, format, first: printed.zero?)
        output.flush # stream each flow promptly even when piped (block-buffered)
        printed += 1
        if max && printed >= max
          stop_capture(nil) # hit --max: ask the main fiber to wind down
          break
        end
      end
    rescue Channel::ClosedError
      # events channel closed on shutdown — stop printing
    rescue DB::Error | SQLite3::Exception
      # Session#close closes the store BEFORE the events channel (writer-drain
      # order), so a buffered event can race in and query a now-closed DB. That's
      # a clean shutdown, not an error — stop quietly instead of crashing the fiber
      # (which would drop the final lines).
    rescue ex : IO::Error
      # STDOUT pipe closed (e.g. `gori run capture | head`, or a host that died): the consumer
      # is gone, so there's nothing left to stream — wind the session down the way a signal
      # does instead of letting the unhandled error take down the whole process.
      if App.output_gone?(ex)
        stop_capture(CaptureStop::OutputClosed, "STDOUT's reader went away")
      else
        stop_capture(CaptureStop::OutputFailed, "could not write to STDOUT: #{ex.os_error.try(&.message) || ex.message}")
      end
      array = false # nobody is left to read a closing bracket
    ensure
      close_capture_array(output) if array
      done.send(nil) # buffered and never closed, so this cannot block or raise
    end

    # A write error that means nobody is reading: a broken pipe, or a STDOUT that was never open
    # (no OS error, just a closed stream). A full disk is not that.
    def self.output_gone?(ex : IO::Error) : Bool
      ex.os_error.nil? || broken_pipe?(ex)
    end

    # The reader of a pipe went away. Windows has no EPIPE: a write to a pipe whose reader
    # closed fails with ERROR_NO_DATA ("The pipe is being closed"), or ERROR_BROKEN_PIPE.
    def self.broken_pipe?(ex : IO::Error) : Bool
      ex.os_error.in?(Errno::EPIPE, WinError::ERROR_BROKEN_PIPE, WinError::ERROR_NO_DATA)
    end

    # Nobody reads what this process writes any more: the pipe's reader left, or the terminal was
    # closed.
    def self.reader_gone?(ex : IO::Error) : Bool
      broken_pipe?(ex) || terminal_gone?(ex)
    end

    # A closed terminal answers every write with EIO, an empty one too. From a file that is a
    # failing disk, so the terminal is asked again; on macOS it still says that it is a TTY.
    def self.terminal_gone?(ex : IO::Error) : Bool
      {% if flag?(:win32) %}
        false
      {% else %}
        return false unless ex.os_error == Errno::EIO
        {STDOUT, STDERR}.any? do |io|
          !io.closed? && LibC.write(io.fd, Bytes.empty, 0) == -1 && Errno.value == Errno::EIO
        end
      {% end %}
    end

    # One completed flow on the capture stream: an array element (comma-led after the first),
    # a JSON line, or a text row.
    # A JSON row carries `ttfb_us` and an errored flow's `error`, which the list read leaves out.
    # The row an event names, unread when the event could never count (`may_count?`).
    private def capture_event_row(store : Store, event : Store::FlowEvent) : Store::FlowRow?
      store.flow_row(event.id) if CaptureCompletion.may_count?(event)
    end

    private def print_capture_row(output : IO, store : Store, row : Store::FlowRow, format : Symbol, *, first : Bool) : Nil
      case format
      when :json
        output.print ',' unless first
        output.print CLI::Output.flow_row_json(store.with_late_columns([row]).first)
      when :jsonl then output.puts CLI::Output.flow_row_json(store.with_late_columns([row]).first)
      else             output.puts CLI::Output.flow_row_text(row)
      end
    end

    private def close_capture_array(output : IO) : Nil
      output.puts ']'
      output.flush
    rescue IO::Error
      # the reader is gone; there is nobody to close the document for
    end

    # A peer's RULE edits, which the reload loop has already adopted into the objects this process
    # rewrites bytes with (#772). Both kinds are taken together so they land in one coalescing
    # window and leave as one line, and the feed is asked who wrote them ONCE for the pair.
    #
    # A line still being held when the loop is asked to stop is dropped. The window is a couple of
    # seconds, the fact it reports is about traffic this process is no longer passing, and the stop
    # channel is unbuffered — draining on that branch would put a store read between the operator's
    # ^C and the exit.
    private def announce_peer_rule_changes(session : Session, peer_notices : Gori::PeerNotices) : Nil
      now = Time.instant
      peer_notices.absorb(session.rules.take_peer_change, session.bindings.take_peer_change,
        now, session.store)
      if note = peer_notices.flush(now)
        log_peer_notice(note)
      end
    end

    # A peer-change line on the headless surface (#772). `run_capture` binds logging to STDERR, so
    # this lands in front of whoever started the capture; the level policy is the shared one, so a
    # peer raising the probe mode is loud here exactly as it is in the TUI's ring.
    private def log_peer_notice(note : Gori::PeerNotices::Notice) : Nil
      if note.level == :info
        Log.info { note.message }
      else
        Log.warn { note.message }
      end
    end

    # Periodically re-reads Rewriter rules AND Scope from the store for the lifetime of a
    # headless capture session. Rewriter mirrors the TUI's manual `r` key (Rules#reload /
    # rewriter_controller#rewriter_reload); Scope mirrors the TUI's own data_version poll
    # (Runner#apply_external_change → Scope#reload) — headless has neither a keypress nor
    # that poll, so both ride the SAME timer/fiber here instead. One fiber, one stop
    # channel, both reloads per tick — no need to duplicate the fiber-management
    # boilerplate per object. Returns an unbuffered stop channel: sending to it blocks
    # until the loop is parked back at `select` (i.e. not mid-reload), so the caller can
    # safely close the session right after — no fiber left querying a closed store handle.
    private def spawn_reload_loop(session : Session) : Channel(Nil)
      stop = Channel(Nil).new
      # Peer-change announcements (#772). Built OUTSIDE the loop because it carries state across
      # ticks (the coalescing window), and shared with the TUI so a headless operator reads the
      # same sentence the ring shows — the CA trust-store warning below is what happens when the
      # two surfaces each hand-write their own copy.
      peer_notices = Gori::PeerNotices.new
      spawn(name: "gori-capture-reload") do
        loop do
          select
          when stop.receive
            break
          when timeout(RELOAD_POLL_INTERVAL)
            # Each reload is guarded independently so a transient store hiccup on one
            # (or a bad regex/glob resurfacing as an exception) can't skip the other —
            # log and try both again next tick.
            begin
              # Global Match&Replace is a settings.json section this process loaded once.
              # `Rules#reload` folds whatever is in memory, so a peer's `gori run rewriter`
              # / MCP `create_rule{scope:global}` is invisible until that section is re-read.
              Settings.reload_rewriter_from_disk
              session.rules.reload
            rescue ex
              Log.error(exception: ex) { "rewriter rule reload failed" }
            end
            reload_scope(session)
            begin
              # The per-project /etc/hosts is read on the SAME dial path as the two above and
              # is edited by the same external surfaces (`gori run project host-override`,
              # MCP add/update/delete_host_override), so it goes stale the same way.
              session.host_overrides.reload
              Settings.reload_hostname_overrides_from_disk # the global half, from settings.json
            rescue ex
              Log.error(exception: ex) { "host override reload failed" }
            end
            begin
              # The extract rules, which decide what `$KEY` expands to at every send seam — the
              # other half of `rules` above, edited by the same `gori run rewriter` / MCP
              # `create_extract_rule` surfaces and read on the same proxy path.
              session.bindings.reload
            rescue ex
              Log.error(exception: ex) { "extract rule reload failed" }
            end
            begin
              # The session-slot registry: `Env.overlay_slot` applies the active slot's headers
              # at every seam and `Bindings` decides from this list which table `$SESSION`
              # resolves out of. Without it a peer's `gori run session add/remove` left this
              # capture sending as an identity that had been deleted.
              session.slots.reload
            rescue ex
              Log.error(exception: ex) { "session slot reload failed" }
            end
            begin
              # The per-project `$KEY` table. It lives in a process global that `Session.open`
              # fills ONCE, so a peer's `gori run project env set` was invisible for the whole
              # capture and every rewritten value expanded to whatever this process opened with.
              # Cheap on an unchanged table — `load_project` publishes only on a real delta.
              Env.load_project(session.store)
            rescue ex
              Log.error(exception: ex) { "project env reload failed" }
            end
            begin
              # Probe MODE, which is not config but AUTHORIZATION. `Session.open` starts the
              # analyzer whenever this process holds the capture lock, so a headless capture is
              # an actively-probing instance like any other: a peer setting the project to
              # `off`/`passive` to stop active probing was reported as done everywhere while
              # this one kept the mode it opened with and went on firing payloads. Adopts the
              # persisted value WITHOUT writing it back — see `Analyzer#apply_stored_mode`.
              #
              # And SAY so. A headless capture has no notification ring, but it does have the
              # operator's terminal: `run_capture` binds logging to STDERR, so a warn here lands
              # in front of whoever started it. Same policy object as the TUI, so the upgrade
              # into an actively-probing mode is loud in both and the downgrade is quiet in both.
              if moved = session.probe.apply_stored_mode
                log_peer_notice(peer_notices.probe_mode(moved[0], moved[1],
                  Gori::PeerNotices.agent_wrote?(session.store, Gori::PeerNotices::PROBE_TOOLS)))
              end
              # The rest of the analyzer's config, for the same reason; see
              # `Analyzer#apply_stored_config`.
              session.probe.apply_stored_config
            rescue ex
              Log.error(exception: ex) { "probe mode/config reload failed" }
            end
            begin
              announce_peer_rule_changes(session, peer_notices)
            rescue ex
              Log.error(exception: ex) { "peer change announcement failed" }
            end
            # `session.colormarker` is DELIBERATELY absent from this loop, and adding it to
            # "complete the set" would be a regression. Every reload above has a headless
            # consumer — rules rewrites bytes on the proxy path, scope gates the sandbox and
            # Probe, host_overrides steers the dial, bindings/slots/env decide what a `$KEY`
            # or `$SESSION` expands to at the send seams, and the probe mode authorizes the
            # active scanner this process runs — while colour rules are read only by
            # History's renderer, and `gori run capture` draws no rows. Polling them here
            # would cost a settings read, a table read and N FilterAst parses every tick for a
            # value nothing in this process reads. The TUI reloads them in
            # `Runner#apply_external_change`; the CLI and MCP are one-shot processes that call
            # `Colormarker.merged(store)` statically and never build the engine at all.
          end
        end
      end
      stop
    end

    private def print_banner(session : Session, max : Int32?, every : Time::Span?) : Nil
      proxy = session.proxy
      upstream = @config.insecure_upstream? ? "insecure-upstream" : "verify-upstream"
      # The bind is what we CALL the listener; `addr` is what the user can actually type
      # into a client. Under a wildcard bind those differ — telling someone to point their
      # proxy at "0.0.0.0:8070" hands them a string no client can connect to.
      addr = BindAddress.display(proxy.host, proxy.port)
      STDERR.puts "gori #{VERSION} listening on #{addr} (#{upstream})"
      STDERR.puts "  root CA: #{@ca.ca_cert_path}"
      STDERR.puts "  trust the CA above, then point your client's HTTP+HTTPS proxy at #{addr}"
      STDERR.puts "  db: #{session.project.db_path}"
      # Upstream verification is on but no CA trust store resolved (e.g. a static musl build
      # on a host without a standard CA bundle) — every HTTPS flow would fail to verify (#323).
      if !@config.insecure_upstream? && (warning = Proxy::Upstream.trust_store_warning)
        STDERR.puts "  ⚠ #{warning}"
      end
      # See the sibling emission in `open_and_run`: an outbound-TLS rule gori cannot apply
      # is otherwise invisible until every dial to that one destination fails.
      Settings.outbound_tls_warnings.each { |w| STDERR.puts "  ⚠ #{w}" }
      # See the sibling emission in `open_and_run`.
      Settings.upstream_proxy_warnings.each { |w| STDERR.puts "  ⚠ #{w}" }
      STDERR.puts "  DOM hooks on: pages in scope get gori's script" if session.dom.active?
      # A timed or counted run ends by itself, so "press Ctrl-C to stop" alone read as if it
      # would not (#1507). `--for` only takes whole s/m/h, which `span_label` prints exactly.
      stops = [every.try { |e| "after #{SessionSlot::RefreshBefore.span_label(e)}" },
               max.try { |n| "after #{Gori.plural(n, "flow")}" }].compact
      if stops.empty?
        STDERR.puts "  press Ctrl-C to stop"
      else
        STDERR.puts "  stops #{stops.join(" or ")}; press Ctrl-C to stop sooner"
      end
    end

    # Headless capture's orderly stop: the main fiber is parked on `@shutdown.receive`, so a
    # buffered send from the signal fiber wakes it and the normal teardown (reload fiber stop,
    # then session.close) runs on the real stack. The interactive TUI cannot use this shape —
    # see SignalGuard.
    private def install_signal_traps : Nil
      CAPTURE_SIGNALS.each { |sig| sig.trap { stop_capture(sig) } }
    end

    # `gori run capture --ready-file PATH`: once the listener is up, the same facts as the
    # project's `.capture.status` (`CaptureStatus`), plus this process's pid and the database,
    # written atomically at a path the HOST chose — so a program that started the capture waits
    # for one file instead of scraping the banner, and never has to know where gori keeps a
    # project. Removed on every orderly exit. Returns the path written, or nil when it could
    # not be (a warning, never a reason to stop capturing).
    # The reload loop's scope step, guarded on its own like the others there. Only once the reload
    # has installed a generation is it reported as applied: that is the moment `applied_generation`
    # promises the capture is enforcing it.
    private def reload_scope(session : Session) : Nil
      session.scope.reload
      if session.note_scope_applied && (path = @ready_path)
        write_ready_file(path, session)
      end
    rescue ex
      Log.error(exception: ex) { "scope rule reload failed" }
    end

    # The `--ready-file` path once written, so the reload loop can rewrite it.
    @ready_path : String? = nil

    private def write_ready_file(path : String, session : Session) : String?
      proxy = session.proxy
      App.write_ready_file(path, proxy.host, proxy.port, @ca.ca_cert_path, session.project.db_path,
        applied_generation: session.scope.generation)
      @ready_path = path
    rescue ex
      STDERR.puts "gori run capture: could not write --ready-file #{path}: #{ex.message}" rescue nil
      nil
    end

    # The `--ready-file` document, written atomically (a reader never sees half of it). Field
    # names are a contract (docs: Running From a Host App): add, never rename.
    #
    # `applied_generation` is the scope generation the capture is enforcing; it is rewritten (the
    # same atomic way) each time a reload installs a newer one.
    def self.write_ready_file(path : String, host : String, port : Int32, ca_cert_path : String,
                              db_path : String, pid : Int64 = Process.pid, applied_generation : Int64 = 0_i64) : Nil
      payload = JSON.build do |j|
        j.object do
          j.field "host", host
          j.field "port", port
          j.field "listening", true
          j.field "ca", File.expand_path(ca_cert_path)
          j.field "pid", pid
          j.field "db", File.expand_path(db_path)
          j.field "applied_generation", applied_generation
        end
      end
      DurableFile.write(path, payload, perm: File::Permissions.new(0o644), follow: false)
    end

    # The headless surfaces' one STDERR sink — terminal-safe and EPIPE-proof (`CLI::StderrLog`).
    private def setup_logging : Nil
      Log.setup(:info, CLI::StderrLog.new)
    end
  end
end
