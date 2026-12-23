require "../verb"
require "../hotkeys"

module Gori::Tui
  # Translates a termisu key event into a Verb::Chord so the keymap (which is
  # terminal-agnostic) can resolve it. This is the one place TUI key encoding
  # meets the verb layer.
  module Keybind
    # Fold an ⌥-aliased event for the CLAIMED family back onto its Ctrl form, so the ~51
    # hardcoded `ev.ctrl? && key.lower_p?`-style guards spread across the Runner, the
    # overlays and the controllers keep working. Hotkeys decides which chords
    # have aliases in the current profile and command modifier.
    #
    # Applied per event loop — Runner#handle_key, ProjectPicker, Tutorial — AFTER each
    # loop's ^C/^D quit arm and (in the Runner) after the hotkey-capture branch, so quit
    # stays Ctrl-only and the Hotkeys editor still records ⌥-chords verbatim.
    #
    # Two normalizations matter:
    #   • ⌥⇧P arrives as Key::UpperP (the parser reads "\eP" → from_char('P')), while
    #     Ctrl+Shift+P is byte-identical to ^P. Downcasing the key and clearing Shift makes
    #     both paths land on the same event a `key.lower_p?` guard expects.
    #   • `char: nil` matches what the Ctrl+letter parser branch produces; Event::Key#char
    #     falls back to key.to_char, so the digit guards (`ev.char || key.to_char`) are
    #     unaffected either way.
    #
    # A ⌃⌥-carrying event is left alone: it already satisfies `ev.ctrl?`, so rewriting it
    # would change nothing except the shift/alt flags.
    def self.dealias(ev : Termisu::Event::Key) : Termisu::Event::Key
      return ev unless ev.alt? && !ev.ctrl?
      c = ev.char || ev.key.to_char
      if step = word_arrow(c)
        return Termisu::Event::Key.new(step, ev.modifiers, nil)
      end
      return ev unless c && Hotkeys.alt_alias?(c.downcase.to_s)
      mods = (ev.modifiers & ~Termisu::Input::Modifier::Alt & ~Termisu::Input::Modifier::Shift) |
             Termisu::Input::Modifier::Ctrl
      Termisu::Event::Key.new(Termisu::Input::Key.from_char(c.downcase), mods, nil)
    end

    # `ESC b` / `ESC f`, readline's word keys, are what Terminal.app and Ghostty send for ⌥← / ⌥→
    # out of the box; read here as the arrows they stand for, so every editor and field steps
    # by a word. Not under "Command modifier = ⌥", where those two are ⌥B and ⌥F, and not for
    # a chord the operator bound to one of them.
    private def self.word_arrow(c : Char?) : Termisu::Input::Key?
      arrow = case c
              when 'b' then Termisu::Input::Key::Left
              when 'f' then Termisu::Input::Key::Right
              end
      return nil if arrow.nil? || Hotkeys.alt_alias?(c.to_s)
      chord = Verb::Chord.new(c.to_s, alt: true)
      Hotkeys.chord_overrides.any? { |(_, chords)| chords.includes?(chord) } ? nil : arrow
    end

    # #dealias lifted to the `case ev = poll_event` shape used by the standalone loops
    # (ProjectPicker, Tutorial) — Resize/Mouse/nil pass through untouched.
    def self.dealias_event(ev : Termisu::Event::Any?) : Termisu::Event::Any?
      ev.is_a?(Termisu::Event::Key) ? dealias(ev) : ev
    end

    # The bare `i` every editor pane reads as "enter INSERT" — compared against in the Runner
    # before the keymap, for the read-only panes that sit beside an editor.
    INSERT_CHORD = Verb::Chord.new("i")

    # The bare `/` the sub-tab strip reads as "filter these" — a raw key there
    # (`Runner#handle_subtabs_key`), so the tab bar compares against it the same way.
    FILTER_CHORD = Verb::Chord.new("/")

    # A US-layout shifted digit, folded back onto shift+digit. `⇧1`-`⇧9` jump to a sub-tab
    # and `⇧0` opens the sub-tab find picker, and the two ways a terminal can deliver that
    # keypress do not look alike: a terminal speaking the kitty keyboard protocol reports
    # `1` WITH the shift flag, while every other terminal sends the punctuation character
    # `!` with NO modifier at all. Normalised here for exactly the reason a typed capital is
    # (see `from_event` below) — so the keymap holds ONE chord, `Chord.new("1", shift: true)`,
    # which is also what Help and the hotkey editor display as `⇧1`.
    #
    # The cost is that `!@#$%^&*()` can no longer be bound as BARE chords. Nothing binds them
    # (`Chord.new("!")` and its nine siblings appear nowhere in src/), and the shifted-digit
    # row is worth more than ten punctuation marks nobody reached for. Typing them is
    # untouched: every editor, filter bar and prompt reads `ev.char` upstream of the keymap,
    # so a `#` in a note is still a `#`.
    SHIFTED_DIGITS = {
      '!' => '1', '@' => '2', '#' => '3', '$' => '4', '%' => '5',
      '^' => '6', '&' => '7', '*' => '8', '(' => '9', ')' => '0',
    }

    # The rest of the US shifted punctuation row: characters that only exist WITH shift. A
    # terminal that reports modifiers for text keys (kitty's report-all-keys, xterm's
    # modifyOtherKeys) can deliver `>` together with the shift flag it took to type it, and
    # `Chord(">", shift)` then matches nothing — Send flow to…'s `>`, Help's `?` and the
    # Issues status `{`/`}` are all bound bare. The character already says shift was held, so
    # the flag is dropped. No shipped chord spells shift with one of these.
    SHIFTED_PUNCTUATION = Set{'~', '_', '+', '{', '}', '|', ':', '"', '<', '>', '?'}

    def self.from_event(ev : Termisu::Event::Key) : Verb::Chord?
      key = ev.key
      shift = ev.shift?
      name =
        if key.enter?
          "enter"
        elsif key.escape?
          "escape"
        elsif key.tab?
          "tab"
        elsif key.up?
          "up"
        elsif key.down?
          "down"
        elsif key.left?
          "left"
        elsif key.right?
          "right"
        elsif key.backspace?
          "backspace"
        elsif key.space?
          "space"
        elsif c = (ev.char || key.to_char)
          # Only ASCII for chord names (Unicode text input is handled by editors directly).
          unless c.ascii?
            return nil
          end
          # Terminals deliver a typed uppercase letter as the char itself with no
          # shift modifier; normalise to shift + lowercase so "shift-f" binds. A shifted
          # DIGIT arrives the same way — as `!`…`)` — and folds onto shift+digit for the
          # same reason (see SHIFTED_DIGITS).
          if d = SHIFTED_DIGITS[c]?
            shift = true
            d.to_s
          elsif SHIFTED_PUNCTUATION.includes?(c)
            shift = false
            c.to_s
          else
            shift ||= c.ascii_uppercase?
            c.downcase.to_s
          end
        else
          return nil
        end

      Verb::Chord.new(name, ctrl: ev.ctrl?, alt: ev.alt?, shift: shift)
    end
  end
end
