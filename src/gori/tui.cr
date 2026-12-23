require "termisu"
require "./tui/cell_style"

module Gori
  # The terminal UI, built directly on termisu's cell buffer. termisu provides
  # only cells (no widgets/layout), so we supply a tiny immediate-mode drawing
  # layer (Screen) and redraw from state each frame. Rendering goes through a
  # Backend so views can be unit-tested without a real TTY.
  module Tui
    # Construct the terminal, turning the "no controlling terminal" failure into a clean
    # message instead of a raw backtrace. Termisu opens /dev/tty directly (independent of
    # STDIN/STDOUT redirection), and raises when there is none — CI, or a detached /
    # background job. `hint` tails the message with how to run interactively. Every
    # interactive entrypoint (the TUI and `gori wizard`) goes through here so the guard
    # lives at the one shared construction point.
    def self.open_terminal(hint : String) : Termisu
      bind_log_file
      # Before Termisu measures the window. A Latin classic-console face draws
      # Hangul in half of its cell; the previous face comes back on the way out
      # (next to `term.close` — a delivered signal never reaches `ensure`).
      ConsoleGlyphs.install_fullwidth_face
      begin
        with_termisu_logging_silenced { Termisu.new }
      rescue ex
        ConsoleGlyphs.restore_fullwidth_face
        raise ex
      end
    rescue IO::Error
      abort "gori: requires an interactive terminal (no /dev/tty) — #{hint}"
    rescue ex : Termisu::Error
      # The OTHER two ways `Termisu.new` refuses, both added with the #1125 lock bump and
      # neither an `IO::Error`: `TerminalInUseError` (a live Termisu already holds the
      # process's controlling terminal, via the global `TerminalOwnership` lease) and
      # `InputOwnershipError`. gori builds one Termisu per process today, so this is the
      # latent half — but the whole point of this seam is that a refused construction reads
      # as a sentence rather than a backtrace, and the tty is already raw with the alternate
      # screen up by the time either could fire. Reported with the reason rather than folded
      # into the no-tty message, which would name the wrong cause.
      abort "gori: cannot take the terminal — #{ex.message}"
    end

    # The one fd every entrypoint's records go to, and the binding that keeps them OFF the
    # screen. Called here, before the terminal exists, because the terminal's own constructor
    # already logs.
    #
    # Crystal's default `::Log` backend is `Log::IOBackend.new`, whose io is **STDOUT** — which
    # under a TUI is the screen being drawn. termisu emits three INFO records inside
    # `Termisu.new` alone, and it used to hide that by seizing the root binding for its own file
    # (see `with_termisu_logging_silenced`). Taking that away without putting gori's binding in
    # its place painted those records into the first frame: measured, `gori tutorial` opened
    # with "Initializing Termisu v0.6.1" written across its own tour chrome. `App#run_tui` had
    # always bound first and was fine; `gori wizard` and `gori tutorial` reach a terminal
    # without ever calling it, which is why the binding belongs at the SHARED construction
    # point rather than in one caller.
    #
    # The io is memoized and the binding re-applied on every call: three entrypoints share one
    # fd, and a caller that re-asserts after something else has had its say (App#run_tui does)
    # costs nothing.
    # The status sentence for a builder's refused `$ENV` tokens (a `PlanError#detail`), in one place
    # for every tab that sends (#1666). `$ENV.TOTP_SECRET` takes `Env.totp_secret_refusal`'s, which
    # still names any other unresolved token (#1707).
    def self.unresolved_env_status(detail : String?) : String
      Env.totp_secret_refusal(detail) { |rest| unresolved_env_line(rest) } || unresolved_env_line(detail)
    end

    private def self.unresolved_env_line(detail : String?) : String
      "unresolved env #{detail} — add it in the Project tab's ENV pane"
    end

    def self.bind_log_file : Nil
      io = (@@log_io ||= File.open(File.join(Gori::Paths.home_dir, "gori.log"), "a"))
      # The headless sink's format: a log line quotes peer bytes, and the file gets `cat`ed.
      ::Log.setup(:info, ::Log::IOBackend.new(io, formatter: CLI::TerminalSafeLogFormat))
    rescue
      # No writable log file (a read-only or missing home). Silence is the only other safe
      # answer: the default backend writes to STDOUT, and a diagnostic that lands on the
      # alternate screen is worse than one nobody keeps (#411).
      ::Log.setup(:none)
    end

    @@log_io : File? = nil

    # Keep the terminal library out of `/tmp`, for the length of its constructor and no longer.
    #
    # `Termisu.new` unconditionally runs `Termisu::Logging.setup`, and with nothing in the
    # environment that opens `/tmp/termisu.log` in append mode and rebinds the process-wide root
    # logger to it at DEBUG. Three things follow from that, none of them gori's intent:
    #
    #   - a path in a world-writable directory is opened BY NAME on every launch, and
    #     `File.open(path, "a")` follows a symlink. On a shared box anyone can pre-create
    #     `/tmp/termisu.log` pointing at a file this user can write and collect gori's records
    #     there. gori keeps its own tree at 0700/0600 to avoid exactly this shape.
    #   - the file is world-readable and never rotated, and every launch appends the terminal
    #     setup trace to it — measured, ~10 lines per run — so it doubles as an unowned record
    #     that this user runs gori, growing without bound.
    #   - `::Log.setup("*", …)` CLEARS prior bindings, so it would drop what `bind_log_file`
    #     just installed.
    #
    # `TERMISU_LOG_LEVEL=none` is termisu's own switch for all three: it marks logging
    # configured and returns BEFORE opening the file or touching `::Log`.
    #
    # SET AND RESTORED around the call rather than left in place. `ENV[]=` is `setenv(3)` for
    # the whole process, and Crystal hands the parent environment to every child by default —
    # so leaving it set exports gori's preference to the statusline's `sh -c`, to `$EDITOR`,
    # and to the external process hooks (#818). A user debugging a termisu app from inside gori
    # would have had its logging silenced with nothing to point at. An operator who set the
    # variable themselves keeps their setting untouched: termisu's records then land in
    # gori.log, since `bind_log_file` above ran first and termisu's `Log.setup` re-points the
    # root at its own file only when it actually configures one.
    private def self.with_termisu_logging_silenced(&)
      key = "TERMISU_LOG_LEVEL"
      return yield if ENV.has_key?(key)
      ENV[key] = "none"
      begin
        yield
      ensure
        ENV.delete(key)
      end
    end
  end
end

require "./tui/geometry"
require "./tui/theme"
require "./tui/screen"
require "./tui/tick_breaker"
require "./tui/frame"
require "./tui/brand"
require "./tui/highlight"
require "./tui/ansi"
require "./tui/tty_out"
require "./tui/mouse_drag"
require "./tui/resource"
require "./tui/layout"
require "./tui/chrome"
