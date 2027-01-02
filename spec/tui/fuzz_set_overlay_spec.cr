require "../spec_helper"
require "../support/memory_backend"
require "../support/overlay_harness"

include Gori::Tui

private def okey(k : Termisu::Input::Key, char : Char? = nil) : Termisu::Event::Key
  Termisu::Event::Key.new(k, char: char)
end

private def otype(ov : FuzzSetOverlay, s : String) : Nil
  s.each_char { |c| ov.handle_key(okey(Termisu::Input::Key::LowerA, c)) }
end

private def ctrl_d : Termisu::Event::Key
  Termisu::Event::Key.new(Termisu::Input::Key::LowerD, Termisu::Input::Modifier::Ctrl)
end

describe Gori::Tui::FuzzSetOverlay do
  it "List: multi-line values build a newline-joined spec (newline = a new value)" do
    ov = FuzzSetOverlay.for_list
    ov.handle_key(okey(Termisu::Input::Key::Down)) # Type row → the values editor
    otype(ov, "admin")
    ov.handle_key(okey(Termisu::Input::Key::Enter))
    otype(ov, "root")
    spec = ov.build_spec.not_nil!
    spec.kind.should eq(:list)
    spec.value.should eq("admin\nroot\n")
    Gori::Tui::SetSpec.list_values(spec.value).should eq(["admin", "root"])
    spec.display.should eq("admin,root")
  end

  it "List: the count in the title follows every edit" do
    ov = FuzzSetOverlay.for_list
    harness = OverlayHarness.new(ov)
    otype(ov, "admin")
    harness.rendered?(" 1 value ").should be_true
    ov.handle_key(okey(Termisu::Input::Key::Enter))
    otype(ov, "root")
    harness.rendered?(" 2 values ").should be_true
  end

  it "List: a comma inside a value is payload text, not a separator" do
    ov = FuzzSetOverlay.for_list
    otype(ov, %({"id":1,"role":"admin"}))
    ov.handle_key(okey(Termisu::Input::Key::Enter))
    otype(ov, "' OR 1=1,--")
    spec = ov.build_spec.not_nil!
    Gori::Tui::SetSpec.list_values(spec.value).should eq([%({"id":1,"role":"admin"}), "' OR 1=1,--"])
    # …and reopening the set shows the same two lines, not four.
    FuzzSetOverlay.editing(spec, 0).build_spec.not_nil!.value.should eq(spec.value)
  end

  it "List: typing on the Type row (before any nav) drops into the values editor" do
    # ^L opens focused on the Type selector; the first keystroke/paste must not be lost.
    ov = FuzzSetOverlay.for_list
    otype(ov, "admin")
    ov.handle_key(okey(Termisu::Input::Key::Enter))
    otype(ov, "root")
    ov.build_spec.not_nil!.value.should eq("admin\nroot\n")
  end

  it "Numbers: bounds above Int32::MAX survive build_spec (Int64 range)" do
    ov = FuzzSetOverlay.for_list
    ov.handle_key(okey(Termisu::Input::Key::Right))                 # List → Numbers
    ov.handle_key(okey(Termisu::Input::Key::Down))                  # Type row → From
    5.times { ov.handle_key(okey(Termisu::Input::Key::Backspace)) } # clear "1"
    otype(ov, "3000000000")
    ov.build_spec.not_nil!.value.should eq("3000000000-100:1")
  end

  it "seeds a LEGACY comma-joined List set (a session saved before the newline grammar)" do
    ov = FuzzSetOverlay.editing(Gori::Tui::SetSpec.new(:list, "a,b,c"), 0)
    ov.edit_index.should eq(0)
    Gori::Tui::SetSpec.list_values("a,b,c").should eq(["a", "b", "c"])
    ov.build_spec.not_nil!.value.should eq("a\nb\nc\n") # re-saved under the current grammar
  end

  it "esc returns :commit; a blank List yields nil so @sets stays unchanged" do
    ov = FuzzSetOverlay.for_list
    ov.handle_key(okey(Termisu::Input::Key::Escape)).should eq(:commit)
    ov.build_spec.should be_nil
  end

  it "Numbers: the from/to/step defaults build the range grammar" do
    ov = FuzzSetOverlay.for_list
    ov.handle_key(okey(Termisu::Input::Key::Right)) # Type: List → Numbers
    spec = ov.build_spec.not_nil!
    spec.kind.should eq(:numbers)
    spec.value.should eq("1-100:1")
  end

  it "Wordlist maps to the :file kind" do
    ov = FuzzSetOverlay.for_list
    2.times { ov.handle_key(okey(Termisu::Input::Key::Right)) } # → Wordlist
    ov.handle_key(okey(Termisu::Input::Key::Down))              # → the Path field
    otype(ov, "/tmp/words.txt")
    spec = ov.build_spec.not_nil!
    spec.kind.should eq(:file)
    spec.value.should eq("/tmp/words.txt")
  end

  it "Brute builds the charset:min-max grammar from its defaults" do
    ov = FuzzSetOverlay.for_list
    4.times { ov.handle_key(okey(Termisu::Input::Key::Right)) } # → Brute
    ov.build_spec.not_nil!.value.should eq("abc:1-3")
  end

  # Opening a set and pressing esc applies it, so what the card cannot show it must still keep.
  it "leaves a set it opened as it was: a charset with a space at its end, an unknown preset" do
    {SetSpec.new(:brute, " ab :1-2"), SetSpec.new(:preset, "from-a-newer-gori")}.each do |spec|
      again = FuzzSetOverlay.editing(spec, 0).build_spec.not_nil!
      {again.kind, again.value}.should eq({spec.kind, spec.value})
    end
    ov = FuzzSetOverlay.editing(SetSpec.new(:preset, "from-a-newer-gori"), 0)
    backend = MemoryBackend.new(120, 30)
    ov.render(Screen.new(backend), Rect.new(0, 0, 120, 30))
    backend.contains?("is not a preset this gori knows").should be_true
  end

  it "cycling the Type row wraps back to List" do
    ov = FuzzSetOverlay.for_list
    FuzzSetOverlay::PTYPES.size.times { ov.handle_key(okey(Termisu::Input::Key::Right)) } # one full cycle
    ov.handle_key(okey(Termisu::Input::Key::Down))                                        # values editor
    otype(ov, "x")
    ov.build_spec.not_nil!.kind.should eq(:list)
  end

  it "Preset: selecting the type yields a :preset set with a built-in name (←/→ cycles)" do
    ov = FuzzSetOverlay.for_list
    5.times { ov.handle_key(okey(Termisu::Input::Key::Right)) } # List → … → Preset
    spec = ov.build_spec.not_nil!
    spec.kind.should eq(:preset)
    Gori::Fuzz::Presets.names.should contain(spec.value) # a real preset name
    ov.handle_key(okey(Termisu::Input::Key::Down))       # Type row → the Preset selector
    ov.handle_key(okey(Termisu::Input::Key::Right))      # cycle to the next preset
    ov.build_spec.not_nil!.value.should_not eq(spec.value)
  end

  it "seeds a :preset set back onto its selector" do
    ov = FuzzSetOverlay.editing(Gori::Tui::SetSpec.new(:preset, "traversal"), 1)
    spec = ov.build_spec.not_nil!
    spec.kind.should eq(:preset)
    spec.value.should eq("traversal")
  end

  it "renders the preset selector with the available names" do
    ov = FuzzSetOverlay.editing(Gori::Tui::SetSpec.new(:preset, "sqli"), 0)
    backend = MemoryBackend.new(120, 30)
    ov.render(Screen.new(backend), Rect.new(0, 0, 120, 30))
    backend.contains?("Preset").should be_true
    backend.contains?("sqli").should be_true
    backend.contains?("payloads").should be_true # the count meta line
  end

  it "Numbers: the first character typed replaces an untouched default" do
    ov = FuzzSetOverlay.for_new(:numbers)
    down = Termisu::Input::Key::Down
    ov.handle_key(okey(down))
    otype(ov, "10")
    ov.handle_key(okey(down))
    otype(ov, "20")
    ov.build_spec.not_nil!.value.should eq("10-20:1") # was 110-10020
    # Back on a row that was typed in: what is there is kept.
    ov.handle_key(okey(Termisu::Input::Key::Up))
    otype(ov, "0")
    ov.build_spec.not_nil!.value.should eq("100-20:1")
  end

  it "Numbers: a caret key keeps the default, and a stored set is appended to" do
    ov = FuzzSetOverlay.for_new(:numbers)
    ov.handle_key(okey(Termisu::Input::Key::Down))
    ov.handle_key(okey(Termisu::Input::Key::Down))
    ov.handle_key(okey(Termisu::Input::Key::End))
    otype(ov, "0")
    ov.build_spec.not_nil!.value.should eq("1-1000:1")
    stored = FuzzSetOverlay.editing(Gori::Tui::SetSpec.new(:numbers, "5-50:5"), 0)
    stored.handle_key(okey(Termisu::Input::Key::Down))
    otype(stored, "0")
    stored.build_spec.not_nil!.value.should eq("50-50:5")
  end

  it "seeds a Numbers set back into its from/to/step fields" do
    ov = FuzzSetOverlay.editing(Gori::Tui::SetSpec.new(:numbers, "5-50:5"), 2)
    ov.build_spec.not_nil!.value.should eq("5-50:5")
  end

  it "renders the box with the type selector and applies esc semantics" do
    ov = FuzzSetOverlay.for_list
    backend = MemoryBackend.new(120, 30)
    ov.render(Screen.new(backend), Rect.new(0, 0, 120, 30))
    backend.contains?("PAYLOAD SET").should be_true
    backend.contains?("List").should be_true
  end

  it "^D on the wordlist Path field toggles the typed path in/out of favorites" do
    dir = File.tempname("gori-fuzz-set-overlay-favorite")
    Dir.mkdir_p(dir)
    prev = ENV["GORI_HOME"]?
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.fuzz_favorite_wordlists = [] of String

      ov = FuzzSetOverlay.for_list
      2.times { ov.handle_key(okey(Termisu::Input::Key::Right)) } # List → Wordlist
      ov.handle_key(okey(Termisu::Input::Key::Down))              # Type row → the Path field
      otype(ov, "/tmp/words.txt")

      Gori::Settings.favorite_wordlist?("/tmp/words.txt").should be_false
      ov.handle_key(ctrl_d).should eq(:stay) # doesn't apply/close the overlay
      Gori::Settings.favorite_wordlist?("/tmp/words.txt").should be_true
      # the star indicator renders alongside the Path field once favorited
      backend = MemoryBackend.new(120, 30)
      ov.render(Screen.new(backend), Rect.new(0, 0, 120, 30))
      backend.contains?("★").should be_true

      ov.handle_key(ctrl_d) # toggle back off
      Gori::Settings.favorite_wordlist?("/tmp/words.txt").should be_false

      # the path itself is untouched — ^D only manages favorites
      ov.build_spec.not_nil!.value.should eq("/tmp/words.txt")
    ensure
      prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
      Gori::Settings.fuzz_favorite_wordlists = [] of String
    end
  end

  # --- Overlay seam (see overlay.cr): the routing the Runner's generic dispatch replaced.
  # OverlayHarness replays Runner#dispatch_overlay_key / #dispatch_overlay_click.
  it "exposes the chrome the collapsed ladders used to hard-code" do
    OverlayHarness.new(FuzzSetOverlay.for_list).assert_chrome(OverlayKind::FuzzSet, "PAYLOAD SET")
  end

  it "esc applies the edited set through the injected closure" do
    ov = FuzzSetOverlay.for_list
    applied = [] of SetSpec?
    h = OverlayHarness.new(ov)
    h.on_commit do
      applied << ov.build_spec
      true
    end
    h.press(Termisu::Input::Key::Down) # Type row → the values editor
    h.type("a").should eq(:open)
    h.press(Termisu::Input::Key::Enter) # ↵ opens a new value line, it does NOT apply
    h.commits.should eq(0)
    h.type("b").should eq(:open)
    h.press(Termisu::Input::Key::Escape).should eq(:closed)
    applied.map(&.try(&.value)).should eq(["a\nb\n"])
  end

  it "↵ on the last FIELD row applies (Numbers: From/To/Step)" do
    ov = FuzzSetOverlay.for_list
    h = OverlayHarness.new(ov)
    h.press(Termisu::Input::Key::Right)            # Type: List → Numbers
    3.times { h.press(Termisu::Input::Key::Down) } # Type → From → To → Step (the last row)
    h.press(Termisu::Input::Key::Enter).should eq(:closed)
    h.commits.should eq(1)
    ov.build_spec.not_nil!.value.should eq("1-100:1")
  end

  it "a click outside the card APPLIES rather than dismissing" do
    # This modal has no cancel: apply_close_fuzz_set was the shell's click-away path too.
    away = OverlayHarness.new(FuzzSetOverlay.for_list)
    away.click(0, 0).should eq(:closed)
    away.commits.should eq(1)
  end

  it "a click on the Type row focuses it and stays open" do
    ov = FuzzSetOverlay.for_list
    h = OverlayHarness.new(ov)
    h.press(Termisu::Input::Key::Down) # move off the Type row into the values editor
    h.click_in_box(2, 1).should eq(:open)
    h.commits.should eq(0)
    # Proof the Type row really took focus back: → cycles the payload type there, whereas
    # in the values editor the same key only moves the caret.
    h.press(Termisu::Input::Key::Right)
    ov.build_spec.not_nil!.kind.should eq(:numbers)
  end

  it "the wheel moves the selected row (base handle_wheel delegates to move)" do
    h = OverlayHarness.new(FuzzSetOverlay.for_list)
    h.press(Termisu::Input::Key::Right) # Type: List → Numbers (rows: type/from/to/step)
    h.wheel(3)                          # → Step, the last row
    # ↵ applies only from the last row — on the Type row it would just advance.
    h.press(Termisu::Input::Key::Enter).should eq(:closed)
    h.commits.should eq(1)
  end

  it "APPLIES a click when the window is too small to draw the card" do
    # The overlay_box → nil path. OverlayHarness::DEFAULT_AREA is the whole screen, so this
    # path is unreachable through the default — pass an area that actually forces it. This
    # editor diverges from the base class on purpose: the pre-seam shell ran
    # `apply_close_fuzz_set(ov) if box.nil?`, so an unrenderable card must APPLY, and the
    # inherited :cancel would silently drop the payload set the user had already typed.
    tiny = Gori::Tui::Rect.new(0, 0, 29, 6)
    ov = FuzzSetOverlay.editing(Gori::Tui::SetSpec.new(:list, "a,b"), 0)
    ov.overlay_box(tiny).should be_nil
    ov.handle_click(tiny, 5, 3).should eq(:commit)
    h = OverlayHarness.new(ov, area: tiny)
    h.click(5, 3).should eq(:closed)
    h.commits.should eq(1)
    h.rendered?("payload set editor").should be_true
  end

  it "hit-tests rows against the rect the shell passes (layout.body)" do
    # Production hands an overlay `layout.body` — shorter than the screen and offset from it,
    # so this 20-row card renders clipped to 14 and sits lower. Only CLICKS can tell the two
    # areas apart: handle_key never sees `area`, so driving keys through a smaller rect would
    # be a byte-for-byte copy of the DEFAULT_AREA examples above. A 16-row body is what yields
    # the 14-row card now that every modal insets from its area by 2.
    body = Gori::Tui::Rect.new(2, 4, 76, 16)
    ov = FuzzSetOverlay.for_list
    h = OverlayHarness.new(ov, area: body)
    box = h.box.not_nil!
    box.h.should eq(14) # clipped from the 20 rows DEFAULT_AREA would allow

    h.press(Termisu::Input::Key::Down) # Type row → the values editor
    h.type("admin")
    # The Type row sits at box.y + 1 of the SMALLER box; clicking it must take focus back.
    h.click(box.x + 2, box.y + 1).should eq(:open)
    h.press(Termisu::Input::Key::Right) # → cycles the type, which only the Type row does
    ov.build_spec.not_nil!.kind.should eq(:numbers)

    h.press(Termisu::Input::Key::Escape).should eq(:closed)
    h.commits.should eq(1)
  end

  it "routes IME preedit into the focused editor" do
    ov = FuzzSetOverlay.for_list
    h = OverlayHarness.new(ov)
    h.press(Termisu::Input::Key::Down) # into the values editor
    h.type("x")                        # non-empty, so the editor renders instead of the placeholder
    h.preedit("한")
    h.rendered?("한").should be_true
    ov.build_spec.not_nil!.value.should eq("x\n") # composing text is not in the buffer yet
  end

  # `Overlay#handle_click` places the caret in whichever listed field the press landed in —
  # "a press inside a drawn field is a caret, not a no-op". This card overrides handle_click
  # to pick the row and used to stop there, so the caret stayed wherever the last keystroke
  # left it and the next character went somewhere the operator did not point.
  it "places the caret where a click lands in a field, not where typing left it" do
    ov = FuzzSetOverlay.editing(Gori::Tui::SetSpec.new(:brute, "abcdef:1:3"), 0)
    area = Rect.new(0, 0, 120, 30)
    ov.render(Screen.new(MemoryBackend.new(120, 30)), area)
    box = ov.overlay_box(area).not_nil!

    # Charset is the first field row of :brute, drawn at box.y + 3, value column at +2+LABEL_W.
    value_x = box.x + 2 + 9
    ov.handle_click(area, value_x + 3, box.y + 3).should eq(:stay)
    otype(ov, "X")

    ov.build_spec.not_nil!.value.should start_with("abcXdef")
  end

  # `@fields` holds all eight for every payload type while `render_fields` draws only the
  # current type's rows, so an off-screen field kept the geometry it was drawn at under a
  # PREVIOUS type and could win a hit-test against a click meant for a visible one.
  it "exposes only the payload type's own fields to the pointer" do
    ov = FuzzSetOverlay.editing(Gori::Tui::SetSpec.new(:brute, "abcdef:1:3"), 0)
    ov.text_fields.size.should eq(3) # charset, min, max — not all eight

    # NOTE: the SetSpec kind is `:file`; `:wordlist` is the overlay's ptype name for it.
    wl = FuzzSetOverlay.editing(Gori::Tui::SetSpec.new(:file, "/tmp/w.txt"), 0)
    wl.text_fields.size.should eq(1) # path

    # :preset has no TextField at all, so the card must not claim drag support for it.
    pre = FuzzSetOverlay.editing(Gori::Tui::SetSpec.new(:preset, "sqli"), 0)
    pre.text_fields.should be_empty
    pre.supports_drag?.should be_false
  end
end

# `^S` in the List editor keeps the values as a named list in the global wordlist catalog
# (#1353). What these pin: it saves exactly what the set would send (the List editor's own
# grammar), it never replaces a list without a second, deliberate ↵, and a refusal is shown —
# never raised, and never closes the overlay or loses the values.
private def ctrl_s : Termisu::Event::Key
  Termisu::Event::Key.new(Termisu::Input::Key::LowerS, Termisu::Input::Modifier::Ctrl)
end

private def list_overlay(*values : String) : FuzzSetOverlay
  ov = FuzzSetOverlay.for_list
  ov.handle_key(okey(Termisu::Input::Key::Down)) # Type row → the values editor
  values.each_with_index do |v, i|
    ov.handle_key(okey(Termisu::Input::Key::Enter)) if i > 0
    otype(ov, v)
  end
  ov
end

# A pasted wordlist goes in as ONE edit (the keystroke path snapshotted the whole list per
# pasted line), and it builds the buffer the keystroke path builds.
private def key_pasted(text : String) : FuzzSetOverlay
  ov = FuzzSetOverlay.for_list
  text.each_char do |c|
    ev = c == '\n' ? okey(Termisu::Input::Key::Enter) : (c == '\t' ? okey(Termisu::Input::Key::Tab) : okey(Termisu::Input::Key::LowerA, c))
    ov.handle_key(ev) if ov.takes_pasted?(ev)
  end
  ov
end

describe "FuzzSetOverlay bulk paste" do
  it "takes a paste whole from the Type row ^L opens on, and from the values editor" do
    ov = FuzzSetOverlay.for_list
    ov.accepts_bulk_paste?.should be_true
    ov.paste_text("w1\nw2\nw3").should be_true
    ov.build_spec.not_nil!.value.should eq(key_pasted("w1\nw2\nw3").build_spec.not_nil!.value)
    ov.accepts_bulk_paste?.should be_true # now in the values editor
    ov.paste_text("\nw4").should be_true
    Gori::Tui::SetSpec.list_values(ov.build_spec.not_nil!.value).should eq(["w1", "w2", "w3", "w4"])
  end

  it "drops a ↹ the way the keystroke path does" do
    ov = FuzzSetOverlay.for_list
    ov.paste_text("a\tb\nc")
    ov.build_spec.not_nil!.value.should eq(key_pasted("a\tb\nc").build_spec.not_nil!.value)
  end

  it "refuses a paste that opens with a line break on the Type row, as a keyed one is" do
    ov = FuzzSetOverlay.for_list
    ov.paste_text("\nw1").should be_true
    ov.build_spec.should be_nil
    render_text(ov).should contain(Gori::Tui::Runner::PASTE_MODAL_REFUSED[0, 30])
  end

  it "is only the List/Bytes editor, and not while the name prompt is up" do
    ov = FuzzSetOverlay.for_list
    ov.handle_key(okey(Termisu::Input::Key::Right)) # → Numbers
    ov.accepts_bulk_paste?.should be_false
    with_wordlist_home do
      ov = FuzzSetOverlay.for_list
      ov.paste_text("a")
      ov.handle_key(ctrl_s)
      ov.accepts_bulk_paste?.should be_false
    end
  end
end

private def render_text(ov : FuzzSetOverlay) : String
  backend = MemoryBackend.new(120, 30)
  ov.render(Screen.new(backend), Rect.new(0, 0, 120, 30))
  (0...30).map { |y| backend.row(y) }.join("\n")
end

private def clear_name(ov : FuzzSetOverlay) : Nil
  40.times { ov.handle_key(okey(Termisu::Input::Key::Backspace)) }
end

describe Gori::Tui::FuzzSetOverlay do
  describe "^S save list" do
    it "opens a name prompt prefilled with a timestamped name, and saves what the set would send" do
      with_wordlist_home do |dir|
        ov = list_overlay("  admin  ", "", "root")
        ov.handle_key(ctrl_s).should eq(:stay)
        render_text(ov).should contain("Save as")
        render_text(ov).should match(/payloads-\d{8}-\d{6}\.txt/)
        clear_name(ov)
        otype(ov, "creds.txt")
        ov.handle_key(okey(Termisu::Input::Key::Enter)).should eq(:stay)
        File.read(File.join(dir, "creds.txt")).should eq("admin\nroot\n") # trimmed, no blank line: the List grammar
        text = render_text(ov)
        text.should contain("saved 2 values as creds.txt")
        text.should_not contain("Save as")
        # the set itself is untouched and still applies
        ov.build_spec.not_nil!.value.should eq("admin\nroot\n")
        ov.handle_key(okey(Termisu::Input::Key::Escape)).should eq(:commit)
      end
    end

    it "refuses an empty list without opening a prompt" do
      with_wordlist_home do |dir|
        ov = FuzzSetOverlay.for_list
        ov.handle_key(okey(Termisu::Input::Key::Down))
        ov.handle_key(ctrl_s)
        text = render_text(ov)
        text.should contain("nothing to save")
        text.should_not contain("Save as")
        Dir.exists?(dir).should be_false
      end
    end

    it "esc cancels the prompt only — the overlay stays open and nothing is written" do
      with_wordlist_home do |dir|
        ov = list_overlay("a", "b")
        ov.handle_key(ctrl_s)
        ov.handle_key(okey(Termisu::Input::Key::Escape)).should eq(:stay)
        render_text(ov).should_not contain("Save as")
        Dir.exists?(dir).should be_false
        ov.handle_key(okey(Termisu::Input::Key::Escape)).should eq(:commit) # the NEXT esc applies as always
      end
    end

    it "asks for a second ↵ before replacing a list, and a new name is a new question" do
      with_wordlist_home do |dir|
        Gori::WordlistCatalog.save_values("creds.txt", ["old"])
        ov = list_overlay("new1", "new2")
        ov.handle_key(ctrl_s)
        clear_name(ov)
        otype(ov, "creds.txt")
        ov.handle_key(okey(Termisu::Input::Key::Enter))
        render_text(ov).should contain("already exists")
        File.read(File.join(dir, "creds.txt")).should eq("old\n")
        # editing the name withdraws the override: the next ↵ on ANOTHER existing name asks again
        Gori::WordlistCatalog.save_values("other.txt", ["keep"])
        ov.handle_key(okey(Termisu::Input::Key::Backspace))
        ov.handle_key(okey(Termisu::Input::Key::Backspace))
        ov.handle_key(okey(Termisu::Input::Key::Backspace))
        ov.handle_key(okey(Termisu::Input::Key::Backspace))
        otype(ov, ".txt") # → "creds.txt" again — same name, but the override was reset by the edit
        ov.handle_key(okey(Termisu::Input::Key::Enter))
        File.read(File.join(dir, "creds.txt")).should eq("old\n")
        # …and ↵ once more on the unchanged name is the deliberate replace
        ov.handle_key(okey(Termisu::Input::Key::Enter))
        File.read(File.join(dir, "creds.txt")).should eq("new1\nnew2\n")
        render_text(ov).should contain("saved 2 values as creds.txt")
        File.read(File.join(dir, "other.txt")).should eq("keep\n")
      end
    end

    it "shows a refusal and keeps the prompt open for a name that is a path" do
      with_wordlist_home do |dir|
        ov = list_overlay("a")
        ov.handle_key(ctrl_s)
        clear_name(ov)
        otype(ov, "../escape.txt")
        ov.handle_key(okey(Termisu::Input::Key::Enter)).should eq(:stay)
        text = render_text(ov)
        text.should contain("invalid wordlist name")
        text.should contain("Save as") # still open: fix the name
        Dir.exists?(dir).should be_false
        File.exists?(File.join(File.dirname(dir), "escape.txt")).should be_false
      end
    end

    it "does not take a pasted line break for the answer to the name prompt" do
      with_wordlist_home do
        ov = list_overlay("a")
        enter = okey(Termisu::Input::Key::Enter)
        ov.takes_pasted?(enter).should be_true # the List editor takes a pasted newline
        ov.handle_key(ctrl_s)
        ov.takes_pasted?(enter).should be_false
      end
    end

    it "is only in the List editor" do
      with_wordlist_home do
        ov = FuzzSetOverlay.for_list
        ov.handle_key(okey(Termisu::Input::Key::Right)) # → Numbers
        ov.handle_key(okey(Termisu::Input::Key::Down))
        ov.handle_key(ctrl_s)
        render_text(ov).should_not contain("Save as")
      end
    end
  end
end

# The Type row's eight labels (#B1): the last one, Bytes, used to be dropped for want of room,
# so selecting it highlighted nothing.
private def type_row(ov : FuzzSetOverlay, w : Int32, h : Int32) : {MemoryBackend, Int32, Rect}
  backend = MemoryBackend.new(w, h)
  area = Rect.new(0, 0, w, h)
  ov.render(Screen.new(backend), area)
  box = ov.overlay_box(area).not_nil!
  {backend, box.y + 1, box}
end

describe "FuzzSetOverlay Type row" do
  # 76x20 is the body an 80x24 terminal hands the card (a 72-column card).
  it "draws all eight types and lights the selected Bytes at 120x34 and 80x24" do
    ov = FuzzSetOverlay.for_list
    ov.handle_key(okey(Termisu::Input::Key::Left)) # List wraps back to Bytes
    [{116, 30}, {76, 20}].each do |(w, h)|
      backend, y, _ = type_row(ov, w, h)
      row = backend.row(y)
      %w[List Numbers Wordlist Null Brute Preset Project Bytes].each { |l| row.should contain(l) }
      backend.bg_at(row.index!("Bytes"), y).should eq(Theme.accent_bg)
    end
  end

  it "keeps the selected label on a card too narrow for all eight" do
    ov = FuzzSetOverlay.for_list
    ov.handle_key(okey(Termisu::Input::Key::Left)) # Bytes
    backend, y, _ = type_row(ov, 56, 20)
    row = backend.row(y)
    row.should contain("Bytes")
    backend.bg_at(row.index!("Bytes"), y).should eq(Theme.accent_bg)
  end
end

describe "FuzzSetOverlay numeric fields" do
  it "blocks esc on a bound that is not a number, focused and named, and applies once fixed" do
    ov = FuzzSetOverlay.for_list
    ov.handle_key(okey(Termisu::Input::Key::Right)) # Numbers
    ov.handle_key(okey(Termisu::Input::Key::Down))  # From
    ov.handle_key(okey(Termisu::Input::Key::Down))  # To
    5.times { ov.handle_key(okey(Termisu::Input::Key::Backspace)) }
    otype(ov, "ten")
    ov.handle_key(okey(Termisu::Input::Key::Up)) # leave the field: the block must bring focus back
    ov.handle_key(okey(Termisu::Input::Key::Escape)).should eq(:stay)
    render_text(ov).should contain("To must be a whole number")
    3.times { ov.handle_key(okey(Termisu::Input::Key::Backspace)) } # the cursor is back on To
    otype(ov, "10")
    ov.handle_key(okey(Termisu::Input::Key::Escape)).should eq(:commit)
    ov.build_spec.not_nil!.value.should eq("1-10:1")
  end

  it "blocks a click-away too, and leaves non-numeric types alone" do
    ov = FuzzSetOverlay.for_list
    4.times { ov.handle_key(okey(Termisu::Input::Key::Right)) } # Brute
    ov.handle_key(okey(Termisu::Input::Key::Down))
    ov.handle_key(okey(Termisu::Input::Key::Down)) # Min
    otype(ov, "x")
    ov.handle_click(Rect.new(0, 0, 120, 30), 0, 0).should eq(:stay)
    FuzzSetOverlay.for_list.handle_key(okey(Termisu::Input::Key::Escape)).should eq(:commit)
  end

  # Esc must always get out (the premise the runner yields ^C/^D to a modal on): a second esc
  # in a row on the flagged card closes it without applying, and says so first.
  it "closes without applying on a second esc in a row, and names the overflow" do
    ov = FuzzSetOverlay.for_list
    ov.handle_key(okey(Termisu::Input::Key::Right))            # Numbers
    2.times { ov.handle_key(okey(Termisu::Input::Key::Down)) } # To
    5.times { ov.handle_key(okey(Termisu::Input::Key::Backspace)) }
    otype(ov, "ten")
    ov.handle_key(okey(Termisu::Input::Key::Escape)).should eq(:stay)
    backend = MemoryBackend.new(76, 20) # an 80x24 terminal's body: a 72-column card
    ov.render(Screen.new(backend), Rect.new(0, 0, 76, 20))
    (0...20).map { |y| backend.row(y) }.join("\n").should contain("To must be a whole number · esc again closes without applying")
    ov.handle_key(okey(Termisu::Input::Key::Escape)).should eq(:cancel)

    big = FuzzSetOverlay.for_list
    big.handle_key(okey(Termisu::Input::Key::Right))
    2.times { big.handle_key(okey(Termisu::Input::Key::Down)) }
    5.times { big.handle_key(okey(Termisu::Input::Key::Backspace)) }
    otype(big, "99999999999999999999")
    big.handle_key(okey(Termisu::Input::Key::Escape)).should eq(:stay)
    render_text(big).should contain("To is out of range")
    big.handle_key(okey(Termisu::Input::Key::Left)) # any other key re-arms the block
    big.handle_key(okey(Termisu::Input::Key::Escape)).should eq(:stay)
    big.handle_click(Rect.new(0, 0, 120, 30), 60, 12) # …and so does a click on the card
    big.handle_key(okey(Termisu::Input::Key::Escape)).should eq(:stay)

    wide = FuzzSetOverlay.for_list # full-width digits match \d but are not a number
    wide.handle_key(okey(Termisu::Input::Key::Right))
    2.times { wide.handle_key(okey(Termisu::Input::Key::Down)) }
    5.times { wide.handle_key(okey(Termisu::Input::Key::Backspace)) }
    otype(wide, "１２")
    wide.handle_key(okey(Termisu::Input::Key::Escape)).should eq(:stay)
    render_text(wide).should contain("To must be a whole number")
  end

  it "closes a too-small card holding a bad number without applying, by esc or click" do
    [:esc, :click].each do |how|
      ov = FuzzSetOverlay.for_list
      ov.handle_key(okey(Termisu::Input::Key::Right))
      2.times { ov.handle_key(okey(Termisu::Input::Key::Down)) }
      otype(ov, "x")
      area = Rect.new(0, 0, 80, 8)
      ov.render(Screen.new(MemoryBackend.new(80, 8)), area)
      outcome = how == :esc ? ov.handle_key(okey(Termisu::Input::Key::Escape)) : ov.handle_click(area, 3, 3)
      outcome.should eq(:cancel)
    end
  end

  it "lets an emptied bound keep its default instead of trapping the card" do
    ov = FuzzSetOverlay.for_list
    ov.handle_key(okey(Termisu::Input::Key::Right))            # Numbers
    3.times { ov.handle_key(okey(Termisu::Input::Key::Down)) } # Step
    5.times { ov.handle_key(okey(Termisu::Input::Key::Backspace)) }
    ov.handle_key(okey(Termisu::Input::Key::Escape)).should eq(:commit)
  end
end

describe "FuzzSetOverlay.for_new" do
  it "opens on the given type and preset, and on sqli when none was used yet" do
    FuzzSetOverlay.for_new(:preset).build_spec.should eq(SetSpec.new(:preset, "sqli"))
    FuzzSetOverlay.for_new(:preset, "xss").build_spec.should eq(SetSpec.new(:preset, "xss"))
    FuzzSetOverlay.for_new(:numbers).build_spec.not_nil!.kind.should eq(:numbers)
    FuzzSetOverlay.for_new(:file).build_spec.should be_nil # Wordlist, with no path yet
  end
end
