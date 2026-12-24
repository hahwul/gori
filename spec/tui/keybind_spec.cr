require "../support/settings"
require "../../src/gori/tui/keybind"

# Builds a Termisu key event. Positional order matches the struct constructor
# (key, modifiers, char) so tests can construct any raw event the parser might
# hand Keybind.from_event.
private def key_event(k : Termisu::Input::Key,
                      mods : Termisu::Input::Modifier = Termisu::Input::Modifier::None,
                      char : Char? = nil) : Termisu::Event::Key
  Termisu::Event::Key.new(k, mods, char)
end

# Runs the unit under test.
private def chord(k : Termisu::Input::Key,
                  mods : Termisu::Input::Modifier = Termisu::Input::Modifier::None,
                  char : Char? = nil) : Gori::Verb::Chord?
  Gori::Tui::Keybind.from_event(key_event(k, mods, char))
end

private alias Key = Termisu::Input::Key
private alias Mod = Termisu::Input::Modifier
private alias Chord = Gori::Verb::Chord

# Run `blk` with Settings.command_modifier pinned, restoring it afterwards (the suite
# shares one Settings singleton — see spec_helper's GORI_HOME).
private def with_modifier(mod : String, &)
  prev = Gori::Settings.command_modifier
  begin
    Gori::Settings.command_modifier = mod
    yield
  ensure
    Gori::Settings.command_modifier = prev
  end
end

describe Gori::Tui::Keybind do
  describe ".from_event named special keys" do
    it "maps Enter to \"enter\"" do
      chord(Key::Enter).should eq(Chord.new("enter"))
    end

    # The Runner's unbound-key hint and its page routing both lean on this: PgUp/PgDn/Home/End
    # never become a chord, so they reach `body_scroll` and never the "nothing bound" line.
    it "yields no chord for the page and edge keys" do
      chord(Key::PageUp).should be_nil
      chord(Key::PageDown).should be_nil
      chord(Key::Home).should be_nil
      chord(Key::End).should be_nil
    end

    it "maps Escape to \"escape\"" do
      chord(Key::Escape).should eq(Chord.new("escape"))
    end

    it "maps Tab to \"tab\"" do
      chord(Key::Tab).should eq(Chord.new("tab"))
    end

    it "maps Up to \"up\"" do
      chord(Key::Up).should eq(Chord.new("up"))
    end

    it "maps Down to \"down\"" do
      chord(Key::Down).should eq(Chord.new("down"))
    end

    it "maps Left to \"left\"" do
      chord(Key::Left).should eq(Chord.new("left"))
    end

    it "maps Right to \"right\"" do
      chord(Key::Right).should eq(Chord.new("right"))
    end

    it "maps Backspace to \"backspace\"" do
      chord(Key::Backspace).should eq(Chord.new("backspace"))
    end

    it "maps Space to \"space\" (not the literal space char)" do
      # Space is caught by the named-key ladder before the char branch, so the
      # chord key is the multi-char name, never " ".
      chord(Key::Space).should eq(Chord.new("space"))
    end

    it "gives a bare named key no modifiers" do
      c = chord(Key::Enter).not_nil!
      c.ctrl.should be_false
      c.alt.should be_false
      c.shift.should be_false
    end
  end

  describe ".from_event uppercase normalisation" do
    it "normalises a typed uppercase letter with NO shift modifier to shift+lowercase" do
      # Terminals deliver a shifted letter as the char itself with no shift bit;
      # the contract is to synthesise shift + lowercase so \"shift-f\" binds.
      chord(Key::UpperF).should eq(Chord.new("f", shift: true))
    end

    it "normalises every letter of the alphabet the same way" do
      ('A'..'Z').each do |ch|
        k = Key.from_char(ch)
        chord(k).should eq(Chord.new(ch.downcase.to_s, shift: true))
      end
    end

    it "keeps shift true when uppercase AND the shift modifier are both present" do
      chord(Key::UpperF, Mod::Shift).should eq(Chord.new("f", shift: true))
    end

    it "honours an explicitly attached uppercase @char over the key's own char" do
      # @char takes precedence over key.to_char; an uppercase override still
      # triggers the shift synthesis even though the key is a lowercase letter.
      chord(Key::LowerA, char: 'A').should eq(Chord.new("a", shift: true))
    end
  end

  describe ".from_event lowercase letters" do
    it "maps a plain lowercase letter to shift:false" do
      chord(Key::LowerF).should eq(Chord.new("f", shift: false))
    end

    it "carries the shift modifier through even when the char stays lowercase" do
      # Some terminals send lowercase char + a real shift bit; shift ||= false
      # leaves the already-true modifier intact.
      chord(Key::LowerA, Mod::Shift).should eq(Chord.new("a", shift: true))
    end

    it "maps the whole lowercase alphabet with no synthesised shift" do
      ('a'..'z').each do |ch|
        chord(Key.from_char(ch)).should eq(Chord.new(ch.to_s, shift: false))
      end
    end
  end

  describe ".from_event non-ASCII printable chars" do
    it "returns nil for a CJK char (Hangul)" do
      chord(Key::Unknown, char: '안').should be_nil
    end

    it "returns nil for a CJK char (Han)" do
      chord(Key::Unknown, char: '世').should be_nil
    end

    it "returns nil for an emoji" do
      chord(Key::Unknown, char: '🔥').should be_nil
    end

    it "returns nil for a combining mark" do
      chord(Key::Unknown, char: '́').should be_nil
    end

    it "returns nil for an accented Latin-1 char just past the ASCII boundary" do
      # 'ÿ' is U+00FF — first codepoint above the 0x7F ASCII ceiling.
      chord(Key::Unknown, char: 'ÿ').should be_nil
    end

    it "accepts the char exactly at the ASCII ceiling (0x7E '~')" do
      chord(Key::Unknown, char: '~').should eq(Chord.new("~", shift: false))
    end
  end

  describe ".from_event digits and punctuation" do
    it "passes a digit through unchanged" do
      chord(Key::Num1).should eq(Chord.new("1"))
    end

    it "maps every digit key to its own char" do
      ('0'..'9').each do |ch|
        chord(Key.from_char(ch)).should eq(Chord.new(ch.to_s, shift: false))
      end
    end

    it "passes an unshifted punctuation key through" do
      chord(Key::LeftBracket).should eq(Chord.new("["))
    end

    it "passes the literal minus key through (so \"ctrl--\" can round-trip)" do
      chord(Key::Minus).should eq(Chord.new("-"))
    end

    it "folds a shifted DIGIT back onto shift+digit, whichever way the terminal spells it" do
      # `⇧1`-`⇧9` jump to a sub-tab and `⇧0` finds one, and the two ways a keypress arrives do
      # not look alike: a kitty-protocol terminal sends `1` WITH shift, every other terminal
      # sends `!` with no modifier at all. Both must reach ONE chord, or the binding works on
      # half the terminals — the same normalisation a typed capital already gets.
      chord(Key::Exclaim).should eq(Chord.new("1", shift: true))
      chord(Key::Num1, Mod::Shift).should eq(Chord.new("1", shift: true))
    end

    it "folds the whole US shifted-digit row, `)` included" do
      Gori::Tui::Keybind::SHIFTED_DIGITS.each do |punct, digit|
        chord(Key.from_char(punct), char: punct).should eq(Chord.new(digit.to_s, shift: true))
      end
    end

    it "drops a reported shift from punctuation that only exists shifted (#1295)" do
      # kitty report-all-keys / xterm modifyOtherKeys can send `>` WITH the shift it took to
      # type; the bare `>` Send flow to… binds (and `?` Help) must still match.
      Gori::Tui::Keybind::SHIFTED_PUNCTUATION.each do |punct|
        want = Chord.new(punct.to_s)
        Gori::Tui::Keybind.from_event(Termisu::Event::Key.new(Key.from_char(punct), Mod::Shift, punct)).should eq(want)
        Gori::Tui::Keybind.from_event(Termisu::Event::Key.new(Key.from_char(punct), Mod::None, punct)).should eq(want)
      end
      # An unshifted mark keeps a reported shift: `⇧/` is not `/`.
      chord(Key::Slash, Mod::Shift, '/').should eq(Chord.new("/", shift: true))
    end

    it "leaves the shifted digit alone once a modifier owns it" do
      # ^1-9 is the sub-tab alias and a CLAIMED chord; folding `!` onto it would be a
      # different key entirely. Only the bare form is a shifted digit.
      chord(Key::Exclaim, Mod::Ctrl).should eq(Chord.new("1", ctrl: true, shift: true))
    end
  end

  describe ".from_event modifier propagation" do
    it "propagates ctrl into a named-key chord (ctrl+Enter)" do
      chord(Key::Enter, Mod::Ctrl).should eq(Chord.new("enter", ctrl: true))
    end

    it "propagates alt into a letter chord (alt+a)" do
      chord(Key::LowerA, Mod::Alt).should eq(Chord.new("a", alt: true))
    end

    it "propagates ctrl into a letter chord (ctrl+a)" do
      chord(Key::LowerA, Mod::Ctrl).should eq(Chord.new("a", ctrl: true))
    end

    it "propagates alt into a named-key chord (alt+Left)" do
      chord(Key::Left, Mod::Alt).should eq(Chord.new("left", alt: true))
    end

    it "combines ctrl+alt on a letter" do
      chord(Key::LowerA, Mod::Ctrl | Mod::Alt).should eq(Chord.new("a", ctrl: true, alt: true))
    end

    it "combines ctrl+shift on an uppercase letter (shift already true, ctrl added)" do
      chord(Key::UpperF, Mod::Ctrl).should eq(Chord.new("f", ctrl: true, shift: true))
    end

    it "carries all three modifiers on a named key" do
      chord(Key::Tab, Mod::Ctrl | Mod::Alt | Mod::Shift)
        .should eq(Chord.new("tab", ctrl: true, alt: true, shift: true))
    end

    it "ignores the meta modifier (Keybind reads only ctrl/alt/shift)" do
      # Meta has no field on Chord; a meta-only Enter is still a bare \"enter\".
      chord(Key::Enter, Mod::Meta).should eq(Chord.new("enter"))
    end
  end

  describe ".from_event shift on named keys" do
    it "carries shift on shift+Tab (Tab key + shift bit)" do
      chord(Key::Tab, Mod::Shift).should eq(Chord.new("tab", shift: true))
    end

    it "carries shift on shift+Enter" do
      chord(Key::Enter, Mod::Shift).should eq(Chord.new("enter", shift: true))
    end
  end

  describe ".from_event unrecognised keys" do
    it "returns nil for a function key (F1) — no name, no printable char" do
      chord(Key::F1).should be_nil
    end

    it "returns nil for a high function key (F24)" do
      chord(Key::F24).should be_nil
    end

    it "returns nil for BackTab (its own key, not Tab; no printable char)" do
      # Shift+Tab arrives as a distinct BackTab key on some terminals. It is not
      # Key::Tab, so key.tab? is false, and BackTab has no to_char — final else.
      chord(Key::BackTab).should be_nil
    end

    it "returns nil for Home / navigation keys with no char and no name" do
      chord(Key::Home).should be_nil
      chord(Key::PageUp).should be_nil
      chord(Key::Delete).should be_nil
    end

    it "returns nil for an Unknown key with no attached char" do
      chord(Key::Unknown).should be_nil
    end

    it "returns nil for CapsLock and other protocol-only keys" do
      chord(Key::CapsLock).should be_nil
      chord(Key::PrintScreen).should be_nil
    end
  end

  describe ".from_event completeness" do
    it "resolves every declared NAMED_KEY of a Chord to a non-nil chord with that name" do
      # The named-key ladder must emit exactly the names Chord advertises as legal.
      name_to_key = {
        "enter"     => Key::Enter,
        "escape"    => Key::Escape,
        "tab"       => Key::Tab,
        "up"        => Key::Up,
        "down"      => Key::Down,
        "left"      => Key::Left,
        "right"     => Key::Right,
        "backspace" => Key::Backspace,
        "space"     => Key::Space,
      }
      Chord::NAMED_KEYS.each do |name|
        k = name_to_key[name]? || fail("no key mapping for NAMED_KEY #{name}")
        chord(k).should eq(Chord.new(name))
      end
    end

    it "returns a value-equal Chord (record equality) rather than an identity" do
      chord(Key::LowerG).should eq(Chord.new("g", ctrl: false, alt: false, shift: false))
    end
  end

  # The ⌥ alias (settings:editor "Command modifier"). dealias folds the CLAIMED family's
  # alt form onto its ctrl form at the event boundary, which is what lets the ~51
  # hardcoded `ev.ctrl? && key.lower_p?` guards stay untouched.
  describe ".dealias" do
    it "routes Alt+comma to Preferences with the Windows profile and Ctrl modifier" do
      previous = Gori::Settings.keymap_os
      Gori::Settings.keymap_os = "windows"
      with_modifier("ctrl") do
        ev = Gori::Tui::Keybind.dealias(key_event(Key::Comma, Mod::Alt, ','))
        ev.ctrl?.should be_true
        ev.key.comma?.should be_true
        Gori::Hotkeys.claimed?(Chord.new(",", alt: true)).should be_true
        Gori::Hotkeys.retag("^, settings · ^P palette").should eq("⌥, settings · ^P palette")
      end
    ensure
      Gori::Settings.keymap_os = previous || "auto"
    end

    it "is the identity while the modifier is ctrl (the default)" do
      with_modifier("ctrl") do
        ev = Gori::Tui::Keybind.dealias(key_event(Key::LowerP, Mod::Alt, 'p'))
        ev.alt?.should be_true
        ev.ctrl?.should be_false
      end
    end

    it "folds ⌥ + a claimed letter onto its ctrl form" do
      with_modifier("alt") do
        ev = Gori::Tui::Keybind.dealias(key_event(Key::LowerP, Mod::Alt, 'p'))
        ev.ctrl?.should be_true
        ev.alt?.should be_false
        ev.key.lower_p?.should be_true # the guards test exactly this
      end
    end

    it "normalizes ⌥⇧ + letter (which arrives as UpperP) down to the lowercase ctrl form" do
      with_modifier("alt") do
        # "\eP" → Key.from_char('P'); Ctrl+Shift+P is byte-identical to ^P, so both must land
        # on the same event or every `key.lower_p?` guard misses.
        ev = Gori::Tui::Keybind.dealias(key_event(Key::UpperP, Mod::Alt | Mod::Shift, 'P'))
        ev.ctrl?.should be_true
        ev.shift?.should be_false
        ev.key.lower_p?.should be_true
      end
    end

    it "folds the claimed digits and ^, too" do
      with_modifier("alt") do
        dig = Gori::Tui::Keybind.dealias(key_event(Key::Num1, Mod::Alt, '1'))
        dig.ctrl?.should be_true
        (dig.char || dig.key.to_char).should eq('1') # the ^1-9 guards read this
        com = Gori::Tui::Keybind.dealias(key_event(Key::Comma, Mod::Alt, ','))
        com.ctrl?.should be_true
        com.key.comma?.should be_true
      end
    end

    it "leaves an unclaimed alt chord alone so it still reaches the keymap" do
      with_modifier("alt") do
        ev = Gori::Tui::Keybind.dealias(key_event(Key::LowerR, Mod::Alt, 'r'))
        ev.alt?.should be_true
        ev.ctrl?.should be_false
        Gori::Tui::Keybind.from_event(ev).should eq(Chord.new("r", alt: true))
      end
    end

    it "leaves a plain ctrl chord alone (the alias is additive, not a swap)" do
      with_modifier("alt") do
        ev = Gori::Tui::Keybind.dealias(key_event(Key::LowerP, Mod::Ctrl))
        ev.ctrl?.should be_true
        ev.alt?.should be_false
        ev.key.lower_p?.should be_true
      end
    end

    # Terminal.app and Ghostty send ESC b / ESC f for ⌥← / ⌥→ out of the box.
    it "reads ESC b and ESC f as ⌥← and ⌥→" do
      with_modifier("ctrl") do
        back = Gori::Tui::Keybind.dealias(key_event(Key::LowerB, Mod::Alt, 'b'))
        {back.key.left?, back.alt?, back.char}.should eq({true, true, nil})
        ahead = Gori::Tui::Keybind.dealias(key_event(Key::LowerF, Mod::Alt, 'f'))
        {ahead.key.right?, ahead.alt?, ahead.char}.should eq({true, true, nil})
        plain = Gori::Tui::Keybind.dealias(key_event(Key::LowerB, Mod::None, 'b'))
        plain.char.should eq('b')
      end
    end

    it "leaves them alone where ⌥B or ⌥F means something" do
      with_modifier("alt") do
        Gori::Tui::Keybind.dealias(key_event(Key::LowerF, Mod::Alt, 'f')).ctrl?.should be_true # ^F
      end
      with_modifier("ctrl") do
        saved = Gori::Settings.keymap_overrides
        Gori::Settings.keymap_overrides = {"history.query" => ["alt-b"]}
        begin
          Gori::Tui::Keybind.dealias(key_event(Key::LowerB, Mod::Alt, 'b')).key.lower_b?.should be_true
          Gori::Tui::Keybind.dealias(key_event(Key::LowerF, Mod::Alt, 'f')).key.right?.should be_true
        ensure
          Gori::Settings.keymap_overrides = saved
        end
      end
    end

    it "passes Resize/nil through #dealias_event untouched" do
      with_modifier("alt") do
        Gori::Tui::Keybind.dealias_event(nil).should be_nil
        resize = Termisu::Event::Resize.new(80, 24)
        Gori::Tui::Keybind.dealias_event(resize).should eq(resize)
      end
    end
  end
end
