module Gori::Tui
  # One-column fallbacks for chrome that classic console fonts can render as
  # missing glyphs. Keep ordinary text, including CJK, in Unicode. Captured
  # and edited text is exempt at the draw path (`Screen#verbatim`): a body
  # arrow is the same codepoint as a shortcut arrow, so the split is which
  # draw asked, not which octet it was. The ellipsis stays Unicode too — the
  # console already advances it by one column, and mapping it to `.` made a
  # truncated path look like `.ojects`.
  module ConsoleGlyphs
    ASCII = {
      "─" => "-", "━" => "-", "═" => "-", "│" => "|", "┃" => "|", "║" => "|",
      "┄" => "-", "┈" => "-", "╺" => "-", "┆" => "|", "╱" => "/", "╲" => "\\",
      "╭" => "+", "╮" => "+", "╰" => "+", "╯" => "+",
      "┌" => "+", "┐" => "+", "└" => "+", "┘" => "+",
      "├" => "+", "┤" => "+", "┬" => "+", "┴" => "+", "┼" => "+",
      "·" => ".", "•" => "*",
      # The selection bar and the follow chip. Absent from Consolas, so the
      # classic console draws an empty box. Both are one column, same as the
      # cells they replace. `▎` is also the 3/8 spark segment; that one bar
      # step becomes `|` on this console.
      "▎" => "|", "⌁" => "~",
      "←" => "<", "→" => ">", "↑" => "^", "↓" => "v",
      "⇧" => "+", "⌃" => "^", "⌥" => "@", "⌫" => "<",
      "⏎" => ">", "↵" => ">", "␣" => "_",
      "⣾" => "|", "⣽" => "/", "⣻" => "-", "⢿" => "\\",
      "⡿" => "|", "⣟" => "/", "⣯" => "-", "⣷" => "\\",
      "𝓰" => "g", "𝓸" => "o", "𝓻" => "r", "𝓲" => "i",
    }

    # Faces that leave a Hangul syllable in the left half of the two columns
    # the console already advances. Measured on conhost + Consolas: `안` moves
    # the cursor by 2, and ReadConsoleOutputW stores it in both cells. Reporting
    # width 1 from gori would disagree with termisu, which still treats the
    # syllable as width 2 and erases the lead when the next cell is written.
    # The blank half is the face, so the face is what changes — and only when
    # the operator has not already chosen one. Emoji is the opposite mismatch
    # (the console advances it by 1) and is left alone: fixing it here would
    # desync the same lead cell.
    NARROW_CONSOLE_FACES = Set{
      "consolas",
      "cascadia mono",
      "cascadia code",
      "lucida console",
      "courier new",
      "terminal",
    }

    # Tried in order until the console accepts one. Malgun Gothic is the Korean
    # UI face; the rest cover a machine that does not have it.
    FULLWIDTH_FACES = ["Malgun Gothic", "GulimChe", "DotumChe", "MS Gothic", "NSimSun"]

    def self.narrow_console_face?(name : String) : Bool
      NARROW_CONSOLE_FACES.includes?(name.strip.downcase)
    end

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
        # Layout is the Win32 one: 4+4+4+4+4+64 = 84, no padding. The face is
        # written through that offset, and a sizeof other than 84 skips the
        # switch rather than scribbling past the struct.
        struct COORD
          x : Int16
          y : Int16
        end

        struct CONSOLE_FONT_INFOEX
          cbSize : UInt32
          nFont : UInt32
          dwFontSize : COORD
          fontFamily : UInt32
          fontWeight : UInt32
          faceName : UInt16[32]
        end

        fun GetConsoleWindow : LibC::HANDLE
        # `maximumWindow` 0 is the font the window is using, not the largest it allows.
        fun GetCurrentConsoleFontEx(handle : LibC::HANDLE, maximumWindow : LibC::BOOL, info : CONSOLE_FONT_INFOEX*) : LibC::BOOL
        fun SetCurrentConsoleFontEx(handle : LibC::HANDLE, maximumWindow : LibC::BOOL, info : CONSOLE_FONT_INFOEX*) : LibC::BOOL
      end

      FONT_INFO_SIZE = 84
      FONT_WIDTH_OFF =  8
      FONT_FACE_OFF  = 20
      @@saved_font : Kernel32::CONSOLE_FONT_INFOEX? = nil
      @@restore_registered = false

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

    # Switch a classic console off a Latin face before `Termisu.new` reads the
    # window size, so the first frame is already measured in the new cell.
    # Windows Terminal is not a classic console and is left alone. Idempotent:
    # a second call does nothing while a face is still saved.
    def self.install_fullwidth_face : Nil
      {% if flag?(:win32) %}
        install_fullwidth_face_win32
      {% end %}
    rescue
      # The face is cosmetic. A console that rejects it still gets the TUI.
    end

    # Put the operator's face back. Safe to call twice, and from both `at_exit`
    # and the signal path: a delivered signal never reaches `ensure`, and a
    # console-close `TERM` may not reach `at_exit` either.
    def self.restore_fullwidth_face : Nil
      {% if flag?(:win32) %}
        restore_fullwidth_face_win32
      {% end %}
    rescue
      # Best effort. The shell face comes back when the console accepts it.
    end

    {% if flag?(:win32) %}
      private def self.install_fullwidth_face_win32 : Nil
        return unless classic_console?
        return if @@saved_font
        handle = console_output
        return unless handle
        begin
          current = read_console_font(handle)
          return unless current
          return unless narrow_console_face?(console_face_name(current))
          FULLWIDTH_FACES.each do |name|
            trial = console_font_with_face(current, name)
            next if Kernel32.SetCurrentConsoleFontEx(handle, 0, pointerof(trial)) == 0
            @@saved_font = current
            register_console_restore
            break
          end
        ensure
          LibC.CloseHandle(handle)
        end
      end

      private def self.restore_fullwidth_face_win32 : Nil
        # `pointerof` keeps the declared union, so copy the narrowed face first.
        return unless saved = @@saved_font
        font = saved
        handle = console_output
        return unless handle
        begin
          @@saved_font = nil if Kernel32.SetCurrentConsoleFontEx(handle, 0, pointerof(font)) != 0
        ensure
          LibC.CloseHandle(handle)
        end
      end

      private def self.register_console_restore : Nil
        return if @@restore_registered
        @@restore_registered = true
        at_exit { restore_fullwidth_face }
      end

      # CONOUT$ rather than stdout: a redirected stdout is not the visible buffer.
      private def self.console_output : LibC::HANDLE?
        handle = LibC.CreateFileW("CONOUT$".to_utf16, LibC::GENERIC_READ | LibC::GENERIC_WRITE,
          LibC::DEFAULT_SHARE_MODE, nil, LibC::OPEN_EXISTING, 0_u32, nil)
        return nil if handle == LibC::INVALID_HANDLE_VALUE
        handle
      end

      private def self.read_console_font(handle : LibC::HANDLE) : Kernel32::CONSOLE_FONT_INFOEX?
        return nil unless sizeof(Kernel32::CONSOLE_FONT_INFOEX) == FONT_INFO_SIZE
        info = Kernel32::CONSOLE_FONT_INFOEX.new
        info.cbSize = FONT_INFO_SIZE.to_u32
        return nil if Kernel32.GetCurrentConsoleFontEx(handle, 0, pointerof(info)) == 0
        info
      end

      # A nested struct field assignment writes a copy and drops it. The face
      # and the cell width are stored at the Win32 offsets of a local copy, so
      # the caller's saved face stays the one to restore.
      private def self.console_font_with_face(source : Kernel32::CONSOLE_FONT_INFOEX, name : String) : Kernel32::CONSOLE_FONT_INFOEX
        info = source
        units = name.to_utf16
        face = (pointerof(info).as(UInt8*) + FONT_FACE_OFF).as(UInt16*)
        i = 0
        while i < 31 && i < units.size && units[i] != 0
          face[i] = units[i]
          i += 1
        end
        while i < 32
          face[i] = 0_u16
          i += 1
        end
        (pointerof(info).as(UInt8*) + FONT_WIDTH_OFF).as(Int16*).value = 0_i16
        info
      end

      private def self.console_face_name(info : Kernel32::CONSOLE_FONT_INFOEX) : String
        n = 0
        while n < 32 && info.faceName[n] != 0
          n += 1
        end
        return "" if n == 0
        String.from_utf16(info.faceName.to_slice[0, n])
      end
    {% end %}
  end
end
