module Gori::CLI
  private def self.run_doctor(args : Array(String)) : Nil
    report = false
    parser = option_parser("gori doctor") do |p|
      p.banner = "Usage: gori doctor [--report]\n" \
                 "  Print a local environment summary without opening settings or a project."
      p.on("--report", "Print a Markdown bug report draft to review and share manually") { report = true }
      refuse_leftovers(p) do |rest|
        "gori doctor: unexpected argument. Run 'gori doctor --help' for its options." unless rest.empty?
      end
    end
    parser.parse(args)
    Doctor.write(STDOUT, report: report)
  end

  # Runs before application startup. Environment values may contain paths, host
  # names or terminal escapes. Only fixed labels selected here reach the report.
  module Doctor
    private PROGRAMS = {
      "apple_terminal" => "Apple Terminal",
      "iterm.app"      => "iTerm2",
      "wezterm"        => "WezTerm",
      "vscode"         => "VS Code",
      "warpterminal"   => "Warp",
      "ghostty"        => "Ghostty",
      "kitty"          => "kitty",
      "alacritty"      => "Alacritty",
      "tmux"           => "tmux",
    }

    def self.write(io : IO, *, report : Bool, env = ENV, size : {Int32, Int32}? = terminal_size) : Nil
      program = env["TERM_PROGRAM"]?.to_s.downcase(:ascii)
      io.puts "## Environment\n\n```text" if report
      io.puts "gori: #{version(Gori::VERSION)}"
      io.puts "SQLite: #{version(String.new(LibSQLite3.libversion))}"
      io.puts "OS: #{Update.current_os}"
      io.puts "Architecture: #{Update.current_arch}"
      io.puts "Terminal: #{terminal(env, program)}"
      io.puts "Terminal size: #{size ? "#{size[0]}x#{size[1]}" : "unknown"}"
      io.puts "Session: #{session(env, program)}"
      return unless report
      io.puts "```\n\n## Steps to reproduce\n\n## Expected behavior\n\n## Actual behavior\n"
    end

    private def self.version(value : String) : String
      value.ascii_only? && value.matches?(/\A[0-9]{1,5}(?:\.[0-9]{1,5}){2,3}\z/) ? value : "unknown"
    end

    private def self.terminal(env, program : String) : String
      if label = PROGRAMS[program]?
        return label
      end
      return "Windows Terminal" if env["WT_SESSION"]?.presence
      return "kitty" if env["KITTY_WINDOW_ID"]?.presence
      return "Konsole" if env["KONSOLE_VERSION"]?.presence
      term_family(env["TERM"]?)
    end

    private def self.term_family(term : String?) : String
      case term
      when "xterm-kitty"                            then "kitty"
      when "xterm-ghostty"                          then "Ghostty"
      when "alacritty", "alacritty-direct"          then "Alacritty"
      when "foot", "foot-direct"                    then "foot"
      when "xterm", "xterm-color", "xterm-256color" then "xterm-compatible"
      when "screen", "screen-256color"              then "screen"
      when "tmux", "tmux-256color"                  then "tmux"
      when "linux"                                  then "Linux console"
      else                                               "unknown"
      end
    end

    private def self.session(env, program : String) : String
      labels = [] of String
      labels << "WSL" if env["WSL_DISTRO_NAME"]?.presence || env["WSL_INTEROP"]?.presence
      if display = display_server(env)
        labels << display
      end
      labels << "SSH" if %w[SSH_CONNECTION SSH_CLIENT SSH_TTY].any? { |key| env[key]?.presence }
      labels << "tmux" if env["TMUX"]?.presence || program == "tmux" || env["TERM"]?.in?("tmux", "tmux-256color")
      labels.empty? ? "unknown" : labels.join(", ")
    end

    private def self.display_server(env) : String?
      case env["XDG_SESSION_TYPE"]?
      when "wayland" then "Wayland"
      when "x11"     then "X11"
      else
        # Wayland sessions often also set DISPLAY for XWayland.
        return "Wayland" if env["WAYLAND_DISPLAY"]?.presence
        "X11" if env["DISPLAY"]?.presence
      end
    end

    # A redirected report may still have a terminal on stderr or stdin. Use
    # Termisu's native bindings without opening a device or changing its mode.
    private def self.terminal_size : {Int32, Int32}?
      {STDOUT, STDERR, STDIN}.each do |io|
        next unless io.tty?
        next unless size = window_size(io)
        return size if size[0] > 0 && size[1] > 0
      end
      nil
    end

    private def self.window_size(io : IO::FileDescriptor) : {Int32, Int32}?
      {% if flag?(:win32) %}
        return nil if Termisu::System::Console::C.GetConsoleScreenBufferInfo(LibC::HANDLE.new(io.fd), out info) == 0
        {info.window.right.to_i - info.window.left.to_i + 1,
         info.window.bottom.to_i - info.window.top.to_i + 1}
      {% else %}
        size = uninitialized LibC::Winsize
        return nil if LibC.ioctl(io.fd, LibC::TIOCGWINSZ, pointerof(size)) == -1
        {size.ws_col.to_i, size.ws_row.to_i}
      {% end %}
    end
  end
end
