require "json"
require "../ansi"
require "../jobs"
require "../../bind_address"
require "../../settings"

module Gori::Tui
  # Runs the user's statusline command and turns its stdout into a safe display
  # string. The genuinely new bit here is capturing stdout WITH a timeout — Crystal's
  # `Process.run` has none — so a hung script can never wedge the statusline (or, since
  # this runs on a worker fiber, the UI). Errors map to a short marker, never an
  # exception. Modeled on browser.cr's detached-reap + external_editor.cr's error mapping.
  module Statusline
    # Cap on stdout bytes read from the script. We only render the first line, so we
    # stop at the first newline anyway; this bound also protects against a runaway
    # command (`yes`, `cat /dev/zero`) ballooning memory before the timeout fires.
    MAX_CAPTURE = 64 * 1024

    # How long the empty-output path may wait for the child's exit status before giving
    # up on it. Only reached once stdout has already hit EOF, so in practice the status
    # is there already; the bound just means the pathological child (stdout closed, still
    # alive) costs one short pause rather than wedging the worker.
    STATUS_GRACE = 200.milliseconds

    # How long a child gets to act on the SIGTERM before it is killed outright.
    TERM_GRACE = 300.milliseconds

    # What one run produced: the row's raw text, and whether gori wrote that text rather
    # than the script. The two have to stay told apart all the way to the render seam —
    # a marker painted in the script's own colour reads as a line the script chose to
    # print, which is the one thing it cannot be. `failed` is the whole reason this is a
    # record and not a String: nothing downstream can recover it by inspecting the text
    # (a script is free to print "⋯ (exit 3)" itself).
    record Outcome, line : String, failed : Bool do
      # The script spoke for itself.
      def self.said(line : String) : Outcome
        new(line, false)
      end

      # gori is speaking because the script could not.
      def self.marker(line : String) : Outcome
        new(line, true)
      end
    end

    {% if flag?(:win32) %}
      private class WindowsCommand
        private JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE = 0x2000_u32

        getter input : IO::FileDescriptor
        getter output : IO::FileDescriptor

        private def initialize(@process : Process, @input : IO::FileDescriptor, @output : IO::FileDescriptor, @job : LibC::HANDLE)
        end

        def self.start(command : String) : self
          job = create_job
          child_input, input = IO.pipe(read_blocking: true)
          output, child_output = IO.pipe(write_blocking: true)
          process = File.open(File::NULL, "w") do |error|
            start_process(command, child_input, child_output, error, job)
          end
          new(process, input, output, job)
        rescue ex
          LibC.CloseHandle(job) if job
          input.try(&.close) rescue nil
          output.try(&.close) rescue nil
          raise ex
        ensure
          child_input.try(&.close) rescue nil
          child_output.try(&.close) rescue nil
        end

        def wait : Process::Status
          @process.wait
        end

        def close_job : Nil
          LibC.CloseHandle(@job)
        end

        private def self.create_job : LibC::HANDLE
          job = LibC.CreateJobObjectW(nil, nil)
          raise RuntimeError.from_winerror("CreateJobObjectW") if job.null?

          limits = LibC::JOBOBJECT_EXTENDED_LIMIT_INFORMATION.new
          limits.basicLimitInformation = LibC::JOBOBJECT_BASIC_LIMIT_INFORMATION.new(
            limitFlags: JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE)
          if LibC.SetInformationJobObject(job, LibC::JOBOBJECTINFOCLASS::ExtendedLimitInformation,
               pointerof(limits), sizeof(LibC::JOBOBJECT_EXTENDED_LIMIT_INFORMATION)) == 0
            error = RuntimeError.from_winerror("SetInformationJobObject")
            LibC.CloseHandle(job)
            raise error
          end
          job
        end

        private def self.start_process(command, input, output, error, job) : Process
          # Crystal's Win32 spawn creates a suspended process. Attach the job before
          # its constructor resumes the first thread so no child can escape cleanup.
          info = Crystal::System::Process.spawn(command, true, nil, false, input, output, error, nil) do |os_error, executable|
            raise File::Error.from_os_error("Error executing process", os_error, file: executable)
          end
          if LibC.AssignProcessToJobObject(job, info.hProcess) == 0
            raise RuntimeError.from_winerror("AssignProcessToJobObject")
          end
          Process.new(Crystal::System::Process.new(info))
        rescue ex
          if info
            LibC.TerminateProcess(info.hProcess, 1)
            LibC.CloseHandle(info.hThread)
            LibC.CloseHandle(info.hProcess)
          end
          raise ex
        end
      end
    {% end %}

    # Run `command` via `/bin/sh -c` (cmd.exe on Windows), feeding `stdin_json` on stdin, and return the
    # FIRST line of its stdout (styling still embedded). On timeout, failure or spawn
    # error, return a short marker instead of raising.
    #
    # Every path converges on one teardown: close stdout (so a reader fiber blocked in
    # `read` unblocks — critical when the command backgrounds a descendant that keeps the
    # pipe open), kill the child unless it has already been reaped, and reap it on a
    # detached fiber. This fiber never blocks on a bare `process.wait`, so a child still
    # writing more output can never wedge us.
    def self.run(command : String, stdin_json : String, timeout_span : Time::Span) : Outcome
      reaped = false
      status_ch = nil.as(Channel(Process::Status)?)
      process = spawn_shell(command)
      begin
        process.input.print(stdin_json)
        process.input.flush
      rescue IO::Error
        # child may have exited / closed stdin before reading — ignore
      end
      process.input.close rescue nil

      done = Channel(String).new(1)
      output = process.output
      spawn(name: "gori-statusline-read") do
        done.send(read_first_line(output))
      rescue
        done.send("")
      end

      timed_out = false
      # Whether the row about to be returned is GORI's text rather than the script's. Set
      # on the two paths that write one — the timeout here, and the exit status below.
      failed = false
      result =
        select
        when line = done.receive
          line
        when timeout(timeout_span)
          timed_out = true
          failed = true
          "⋯ (timed out)"
        end

      line = first_line(result)
      # Empty stdout, and the script ran to completion: ask the exit status what happened.
      # `sh` itself always spawns successfully, so a typo'd command exits 127 having
      # printed nothing — byte-identical on screen to a script that deliberately prints
      # nothing. stderr is discarded (draining a second pipe would need its own reader
      # fiber and its own cap), which leaves the status as the only evidence to show.
      #
      # The wait is spawned HERE, not up front, and that ordering is load-bearing:
      # `Process#wait`'s own `ensure` closes `process.output`, so a wait racing the reader
      # could swallow output that had no trailing newline. By this point the reader is
      # finished with `output`. `reaped` then tells the teardown that this child's one and
      # only `wait` has already been consumed — the pid it might otherwise signal is
      # `signal_live`'s problem, not this ordering's.
      if !timed_out && line.empty?
        ch = Channel(Process::Status).new(1)
        status_ch = ch
        spawn(name: "gori-statusline-reap") { ch.send(process.wait) rescue nil }
        select
        when st = ch.receive
          reaped = true
          unless st.success?
            line = exit_marker(st)
            failed = true
          end
        when timeout(STATUS_GRACE)
          # status not in yet — the fiber above is still in `wait` and will reap it
        end
      end

      failed ? Outcome.marker(line) : Outcome.said(line)
    rescue File::Error | RuntimeError | IO::Error
      Outcome.marker("⋯ (statusline failed)")
    ensure
      if process
        process.input.close rescue nil
        process.output.close rescue nil # unblock the reader fiber if still in read()
        {% if flag?(:win32) %}
          # The shell can already have exited while its children are still running.
          process.close_job
          spawn(name: "gori-statusline-wait") { process.wait rescue nil } unless status_ch
        {% else %}
          reap_detached(process, status_ch) unless reaped
        {% end %}
      end
    end

    # The command under a full shell, stderr discarded (browser.cr pattern). Windows hands
    # cmd.exe the line as ONE string (`/s /c "…"`, whose outer quotes cmd strips): argv quoting
    # would escape a `"` as `\"`, which cmd does not read.
    private def self.spawn_shell(command : String)
      {% if flag?(:win32) %}
        WindowsCommand.start(%(#{ShellEnv.comspec} /d /s /c "#{command}"))
      {% else %}
        Process.new("/bin/sh", ["-c", command],
          input: Process::Redirect::Pipe, output: Process::Redirect::Pipe, error: Process::Redirect::Close)
      {% end %}
    end

    # Tear down a child we are done with: SIGTERM, a grace, then SIGKILL — and exactly one
    # `wait` for the pid whichever way it goes. Detached, so the worker fiber is free for the
    # next run while a stubborn child rides out the grace.
    #
    # SIGTERM FIRST, not the bare SIGKILL this used to send, and the reason is that gori
    # cannot clean up after the script — only the script can. A `/bin/sh -c` child that
    # forked anything of its own (`curl … &`, a pipeline, any command sh did not exec into)
    # leaves those descendants running when sh dies: they are not in a group gori may signal
    # (Crystal's `Process` has no `setpgid`, so the child shares GORI'S OWN process group, and
    # signalling that group would kill gori), and there is no portable way to enumerate them.
    # A trappable signal is the entire cleanup path such a script has, and SIGKILL denied it.
    #
    # It reaches the scripts it can reach, which turn out to be the right ones. POSIX defers a
    # trap until the shell is between commands, so a trap around a FOREGROUND command never
    # runs — but that script backgrounded nothing to clean up. `cmd & wait` IS interruptible,
    # and is exactly the shape that leaves a descendant behind. The escalation below is what
    # keeps the courtesy from becoming a second way to hang.
    private def self.reap_detached(process : Process, status_ch : Channel(Process::Status)?) : Nil
      spawn(name: "gori-statusline-reap") do
        signal_live(process, graceful: true)
        ch = status_ch
        if ch.nil?
          # Nobody is waiting on this pid yet — exactly one `wait` per process, ever, so
          # spawn the only one it will get.
          fresh = Channel(Process::Status).new(1)
          ch = fresh
          spawn(name: "gori-statusline-wait") { fresh.send(process.wait) rescue nil }
        end
        select
        when ch.receive
          # exited on its own, or took the TERM
        when timeout(TERM_GRACE)
          signal_live(process, graceful: false) # ignored the TERM → SIGKILL
        end
      end
    end

    # `terminate`, but only at a pid we still own. Crystal reaps every child in its SIGCHLD
    # handler — `Process#wait` only reads the status back off a channel the handler closed —
    # so a dead child's pid is free for the OS to hand to someone else the moment it exits,
    # and `Process#terminate` signals `@pid` with no guard of its own. `terminated?` reads
    # that same handler's bookkeeping (the closed channel), not a probe of the pid, which is
    # what makes it safe to ask. Load-bearing for the SIGKILL above in particular: it fires a
    # whole TERM_GRACE after the TERM, and an unguarded signal that late is a signal to
    # whatever now holds the number.
    private def self.signal_live(process : Process, *, graceful : Bool) : Nil
      process.terminate(graceful: graceful) unless process.terminated?
    rescue
      # already gone, or never ours to signal
    end

    # The row shown for a run that produced nothing and failed. Short by necessity — it
    # shares one terminal row with whatever the script would have printed.
    private def self.exit_marker(status : Process::Status) : String
      if code = status.exit_code?
        "⋯ (exit #{code})"
      else
        "⋯ (killed)"
      end
    end

    # Read stdout up to the first newline, bounded by MAX_CAPTURE. Stops early on the
    # newline so a multi-line / streaming command isn't drained in full, and never
    # accumulates more than the cap.
    private def self.read_first_line(io : IO) : String
      mem = IO::Memory.new
      buf = Bytes.new(4096)
      while (n = io.read(buf)) > 0
        chunk = buf[0, n]
        room = MAX_CAPTURE - mem.bytesize
        if idx = chunk.index(0x0a_u8) # newline → first line complete
          mem.write(chunk[0, Math.min(idx, room)])
          break
        end
        break if room <= 0
        mem.write(room >= n ? chunk : chunk[0, room])
      end
      String.new(mem.to_slice).scrub
    end

    # First line of `s`, without a trailing CR (the statusline is one row). `s` is
    # already at most one line via read_first_line; this also trims the timeout marker.
    private def self.first_line(s : String) : String
      nl = s.index('\n')
      line = nl ? s[0, nl] : s
      line.rchop('\r')
    end
  end

  # Drives the optional bottom statusline. NOT a TabController (no tab) — a plain
  # Runner-owned helper like Jobs/Notifications. The main loop calls `tick(now)` every
  # frame; a single worker fiber does the blocking process I/O and pushes the result
  # back through a latest-wins channel. Everything that touches Session/Store/Settings
  # happens on the main fiber (in `tick`); the worker only touches Process + channels.
  #
  # INVARIANT (mirrors Jobs): @segments / @failed / @running / @last_run are mutated ONLY on
  # the main fiber, from `tick`. The worker never touches them.
  class StatuslineController
    getter segments : Array(Ansi::Segment)
    # Whether the row currently shows gori's own marker instead of the script's output.
    # Read by the render seam, which paints the two differently — see Chrome.render_statusline.
    getter? failed : Bool = false
    @last_spec : {String, Time::Span, Time::Span}

    # `jobs` is the Runner's own job book, read (on the main fiber, at launch time only)
    # for the context's `jobs` object. Handed in rather than reached for: it is Runner
    # state, not Session state, and the same object the status bar's activity chip counts,
    # so the row and the chip can never disagree about what is running.
    def initialize(@session : Gori::Session, @jobs : Jobs)
      @work_ch = Channel({String, String, Time::Span}).new(1) # {command, ctx_json, timeout}
      @result_ch = Channel(Statusline::Outcome).new(1)        # latest-wins finished run
      @segments = [] of Ansi::Segment
      @rendered = nil.as(String?) # raw line the row currently shows (nil = nothing painted)
      @running = false            # a run is in flight (guards against overlapping launches)
      @started = false            # the worker fiber has been spawned (lazy — only once active)
      @was_active = false         # last-seen Settings.statusline_active? (for the off edge)
      @discard = false            # drop the in-flight result: it belongs to a superseded run
      @last_run = nil.as(Time::Instant?)
      @last_spec = current_spec # the {command, interval, timeout} the last launch used
      # Last unexpected-raise signature the worker logged, so a persistent failure at a 1s
      # interval writes one backtrace rather than one per second. Worker-fiber only.
      @last_error = nil.as(String?)
    end

    # Called every main-loop tick. Drains a finished result and (re-)launches the
    # command when its interval has elapsed. Returns true if the row changed (→ dirty).
    # Self-gated on Settings.statusline_active? so it's a cheap no-op while off.
    def tick(now : Time::Instant) : Bool
      active = Settings.statusline_active?
      # 1. Drain a finished script result (non-blocking). While off we still drain
      #    (to clear @running for an in-flight run) but do NOT paint it — so a result
      #    produced after the user disabled can't flash on the next re-enable.
      changed = drain_result(apply: active)

      # 2. On→off edge: drop the row immediately. We leave @running as-is — an
      #    in-flight run clears it via drain above when it finishes; resetting it here
      #    would let a re-enable launch a second overlapping run.
      if @was_active && !active
        changed = true unless @segments.empty?
        @segments = [] of Ansi::Segment
        @rendered = nil # so a re-enable repaints even if the output is unchanged
        @failed = false # a cleared row is nobody's failure
        @last_run = nil
        @discard = true if @running
      end
      @was_active = active
      return changed unless active

      # 3. A settings edit takes effect NOW, not at the end of the current interval. The
      #    row used to keep showing the PREVIOUS command's output for up to a full
      #    interval after the operator saved a new one, with nothing on screen saying so.
      #    An in-flight run belongs to the superseded command, so it is dropped rather
      #    than painted for one interval under the new one.
      spec = current_spec
      if spec != @last_spec
        @last_spec = spec
        @last_run = nil
        @discard = true if @running
      end

      # 4. (Re-)launch when idle and the interval has elapsed.
      return changed if @running
      cmd, interval, timeout_span = spec
      last = @last_run
      return changed unless last.nil? || now - last >= interval

      ensure_started
      ctx = build_context_json
      # The run is capped by its OWN timeout, not by the interval: runs cannot pile up
      # regardless (the @running guard launches one at a time), so a script slower than
      # the refresh rate now renders late instead of never. Advance @last_run / mark
      # running ONLY on a successful send, so a full channel just retries next tick.
      select
      when @work_ch.send({cmd, ctx, timeout_span})
        @last_run = now
        @running = true
      else
        # worker busy — try again next tick (do not advance @last_run)
      end
      changed
    end

    # The live {command, interval, timeout} triple a launch is configured from. Compared
    # against the last launch's to notice a settings edit.
    private def current_spec : {String, Time::Span, Time::Span}
      {Settings.statusline_command.strip,
       {Settings.statusline_interval, 1}.max.seconds,
       {Settings.statusline_timeout, 1}.max.seconds}
    end

    # Apply a finished script result if one is waiting (non-blocking). Always clears
    # @running so the next run can launch; paints @segments only when `apply` (active).
    # Returns true if the row changed. Runs on the main fiber — the only @segments writer.
    private def drain_result(apply : Bool) : Bool
      select
      when outcome = @result_ch.receive
        @running = false
        if @discard # superseded command / turned off mid-run — this output is stale
          @discard = false
          return false
        end
        return false unless apply
        line = outcome.line
        # Byte-identical to what the row already shows ⇒ NOT dirty. The render loop only
        # repaints when something reports dirty, so returning true unconditionally bought
        # a whole frame that painted not one different cell, once per interval, forever —
        # the exact thing ResourceMeter's idle-zero-CPU invariant exists to prevent.
        #
        # `failed` is part of that identity, not a free rider: the same seven characters
        # mean different things depending on who wrote them, and they are drawn in
        # different colours. A script that prints "⋯ (exit 3)" and then starts failing for
        # real would otherwise keep the row in the script's colour forever.
        return false if @rendered == line && @failed == outcome.failed
        @rendered = line
        @failed = outcome.failed
        @segments = Ansi.parse(line)
        true
      else
        false
      end
    end

    # Wind down the worker fiber: closing the work channel makes its `receive?` return
    # nil so the loop exits. Safe to call when the fiber was never started.
    def stop : Nil
      @work_ch.close
    rescue Channel::ClosedError
    end

    private def ensure_started : Nil
      return if @started
      @started = true
      spawn(name: "gori-statusline") do
        worker_loop
      rescue ex
        # The outermost net. `worker_loop` already answers for the two failures it expects — one
        # run raising, and the channel closing on `stop` — so a raise reaching HERE means the
        # worker is gone. Logging alone would leave the row dead for the session with no way
        # back: `@running` is only cleared by a result that will never arrive, so `tick` stops
        # queueing entirely, and `@started` is only ever set, so nothing respawns. Clear both and
        # the next tick starts a fresh worker.
        ::Log.error(exception: ex) { "statusline worker fiber died" }
        @started = false
        @running = false
      end
    end

    private def worker_loop : Nil
      loop do
        msg = @work_ch.receive?
        break if msg.nil? # channel closed (stop) → exit
        cmd, ctx, to = msg
        outcome = begin
          Statusline.run(cmd, ctx, to)
        rescue ex
          # `Statusline.run` converts every failure it names into a marker of its own, so a raise
          # reaching here is one it does not name. Letting it out ends the WORKER and the row
          # dies with it; one bad run must cost one bad row instead.
          #
          # Its own text, not `Statusline.run`'s "(statusline failed)": those two are different
          # answers — one is a failure the code accounted for, the other is not — and printing
          # the same seven characters for both leaves the difference visible only in a log.
          #
          # Logged ONCE per distinct failure. The interval floors at one second and the
          # motivating cases are persistent (no `sh`, a fork that cannot succeed), so an
          # unconditional `Log.error(exception:)` writes a full backtrace every second into an
          # append-only gori.log that nothing rotates.
          signature = "#{ex.class}: #{ex.message}"
          if signature != @last_error
            @last_error = signature
            ::Log.error(exception: ex) { "statusline command raised" }
          end
          Statusline::Outcome.marker("⋯ (statusline error)")
        end
        select
        when @result_ch.send(outcome) # latest-wins
        else
          # main fiber hasn't drained the previous result yet — drop (never happens
          # while runs are serialized, but keeps the worker from ever blocking).
        end
      end
    rescue Channel::ClosedError
    end

    # The JSON context handed to the script on stdin. Built on the MAIN fiber (reads
    # Session/Store), then passed to the worker as an opaque string.
    private def build_context_json : String
      # The project's proxy, which in a view-only window is another instance's: a script
      # that prints where to point a client must not name a port nothing listens on.
      endpoint = @session.capture_endpoint
      host = endpoint.host
      port = endpoint.port
      JSON.build do |j|
        j.object do
          j.field "version", 1
          j.field "project", @session.project.name
          j.field "capturing", endpoint.listening
          j.field "flows", @session.store.count
          j.field "proxy" do
            j.object do
              j.field "host", host
              j.field "port", port
              # `authority`, NOT `display`: this is a machine contract a user's script
              # parses, so it keeps the RAW bind semantics (no wildcard→loopback collapse,
              # which would hide a fact the script may want) and only gains the IPv6
              # bracketing an authority string requires — bare interpolation rendered a
              # `::1` bind as the unparseable "::1:8070".
              j.field "addr", BindAddress.authority(host, port)
            end
          end
          # The CATCH-ALL upstream — what a destination matching no rule gets. It cannot be
          # "the upstream" any more: since upstream rules exist, routing is per-destination
          # and there is no single address to report. A script that only read this field
          # would say "direct" for a session sending everything through a SOCKS5 jump host,
          # so the rule count goes out beside it as the signal that per-host routing is live.
          # Additive on purpose — `upstream` keeps its exact v1 meaning for existing scripts.
          j.field "upstream", Settings.effective_upstream_proxy
          j.field "upstream_rules", Settings.upstream_rules.size
          # The ENVIRONMENT arm, the same way: `upstream` is "" both for a direct install and
          # for one sending everything through `$HTTPS_PROXY`, and a script reading only that
          # field would call the second one direct. Credential-free by construction
          # (`Settings.environment_upstream_status`), "" when the environment is not a route
          # in effect — so a non-empty value always means live routing, never a variable that
          # a pin, a scalar or a catch-all rule shadows — and, once a rule table narrows it,
          # carrying the same "for destinations no upstream rule claims" qualifier the banner
          # and the settings row show. Additive; `upstream` keeps v1.
          j.field "upstream_env", Settings.environment_upstream_status
          # Everything below is the session's MODES — what gori is set to do to the next
          # request, as opposed to what it has already captured. The context shipped with
          # `project`/`flows`/`proxy` alone, which made the row strictly poorer than the
          # top bar two rows above it: an operator could not write the one statusline that
          # answers "is intercept still on?" or "is the sandbox blocking me?" — the exact
          # questions a chip is up there for. Each field is read from the SAME source its
          # chip renders from, so the row and the chip cannot disagree.
          #
          # Additive, and `version` stays 1: every field above keeps its exact meaning, so
          # a script written against the original context reads identically.
          scope = @session.scope
          j.field "scope" do
            j.object do
              j.field "active", scope.active?
              j.field "rules", scope.size
              # The hard block gate. It gets its own field rather than riding `active`
              # because the two are independent: the sandbox is what makes an out-of-scope
              # destination fail instead of merely go unrecorded.
              j.field "sandbox", scope.sandbox?
            end
          end
          ic = @session.interceptor
          j.field "intercept" do
            j.object do
              j.field "enabled", ic.enabled?
              # Real clients are blocked on these. A queue that grows while the operator is
              # on another tab is the single most useful number this row can carry.
              j.field "queued", ic.pending_count
              # `both` / `requestonly` / `responseonly` — the enum's own downcased name,
              # byte-identical to the `direction` the intercept bridge already publishes
              # to agents. One spelling for the machine contract, even where a prettier
              # one exists.
              j.field "direction", ic.direction.to_s.downcase
            end
          end
          j.field "probe", @session.probe.mode.label
          # Degraded to 0 rather than raised, the stance `Store#count` above already takes and
          # for the same reason: this is a POLL reader on the render fiber, so a transient
          # SQLITE_BUSY under a checkpoint would spend the tick-error budget on a row that
          # corrects itself one interval later.
          j.field "issues", (@session.store.count_issues rescue 0)
          # The same book the status bar's activity chip counts, so "fuzzing 2" on the row
          # and the spinner beside it are one fact. `label` is nil when nothing runs.
          j.field "jobs" do
            j.object do
              j.field "running", @jobs.active.size
              j.field "label", @jobs.activity_label
            end
          end
        end
      end
    end
  end
end
