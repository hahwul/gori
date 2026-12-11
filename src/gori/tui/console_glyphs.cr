module Gori::Tui
  # One-column fallbacks for chrome that classic console fonts can render as
  # missing glyphs or two columns. Keep ordinary text, including CJK, in Unicode.
  module ConsoleGlyphs
    ASCII = {
      "─" => "-", "━" => "-", "═" => "-", "│" => "|", "┃" => "|", "║" => "|",
      "┄" => "-", "┈" => "-", "╺" => "-", "┆" => "|", "╱" => "/", "╲" => "\\",
      "╭" => "+", "╮" => "+", "╰" => "+", "╯" => "+",
      "┌" => "+", "┐" => "+", "└" => "+", "┘" => "+",
      "├" => "+", "┤" => "+", "┬" => "+", "┴" => "+", "┼" => "+",
      "·" => ".", "•" => "*", "…" => ".",
      "←" => "<", "→" => ">", "↑" => "^", "↓" => "v",
      "⇧" => "+", "⌃" => "^", "⌥" => "@", "⌫" => "<",
      "⏎" => ">", "↵" => ">", "␣" => "_",
      "⣾" => "|", "⣽" => "/", "⣻" => "-", "⢿" => "\\",
      "⡿" => "|", "⣟" => "/", "⣯" => "-", "⣷" => "\\",
      "𝓰" => "g", "𝓸" => "o", "𝓻" => "r", "𝓲" => "i",
    }

    def self.ascii?(override : String? = ENV["GORI_ASCII"]?) : Bool
      case override
      when "1" then true
      when "0" then false
      else          classic_console?
      end
    end

    # The Windows Terminal handoff can leave its pseudoconsole window marked visible.
    def self.classic_window?(class_name : String, *, visible : Bool) : Bool
      visible && class_name == "ConsoleWindowClass"
    end

    {% if flag?(:win32) %}
      @[Link("kernel32")]
      lib Kernel32
        fun GetConsoleWindow : LibC::HANDLE
      end

      @[Link("user32")]
      lib User32
        fun GetClassNameW(window : LibC::HANDLE, buffer : UInt16*, size : Int32) : Int32
        fun IsWindowVisible(window : LibC::HANDLE) : LibC::BOOL
      end
    {% end %}

    private def self.classic_console? : Bool
      {% if flag?(:win32) %}
        window = Kernel32.GetConsoleWindow
        return false if window.null?

        name = uninitialized UInt16[32]
        length = User32.GetClassNameW(window, name.to_unsafe, name.size)
        return false unless length > 0

        classic_window?(String.from_utf16(name.to_slice[0, length]),
          visible: User32.IsWindowVisible(window) != 0)
      {% else %}
        false
      {% end %}
    end
  end
end
