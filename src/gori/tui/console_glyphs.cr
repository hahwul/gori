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

    {% if flag?(:win32) %}
      @[Link("kernel32")]
      lib Kernel32
        fun GetConsoleWindow : LibC::HANDLE
      end

      @[Link("user32")]
      lib User32
        fun IsWindowVisible(window : LibC::HANDLE) : LibC::BOOL
      end
    {% end %}

    private def self.classic_console? : Bool
      {% if flag?(:win32) %}
        window = Kernel32.GetConsoleWindow
        # ConPTY may return a message-only window, which is never visible.
        !window.null? && User32.IsWindowVisible(window) != 0
      {% else %}
        false
      {% end %}
    end
  end
end
