require "../support/settings"
require "../support/verb_registry"
require "../../src/gori/tui/setup_wizard"

private alias SW = Gori::Tui::SetupWizard

# The wizard's minimum terminal height used to be checked PER STEP, against each step's own
# `content_rows`. The steps don't agree — BIND needs 14 terminal rows, COMPANION 13, REVIEW 15 — so a
# 14-row terminal rendered BIND, THEME and COMPANION and then replaced REVIEW with "terminal too
# small". REVIEW is the only step that can commit, and input runs regardless of the render
# guard, so ↵ still saved from a screen that said it couldn't draw. `MIN_H` is now derived from
# the tallest step; these examples pin that derivation from BOTH sides, so a step that grows a
# row can't quietly push the real floor past the advertised one again.
describe Gori::Tui::SetupWizard do
  # #1379: `-l`/`-p` bind this run only; the fields edit the saved default, so the step says so.
  it "notes the address a -l/-p flag binds this run to, and nothing without one" do
    SW.run_bind_note(nil, nil).should be_nil
    SW.run_bind_note(nil, 18911).should eq("this run: :18911 (-p) · these set the default")
    SW.run_bind_note("0.0.0.0", 18911).should eq("this run: 0.0.0.0:18911 (-l -p) · these set the default")
    SW.run_bind_note("::1", 18911).should eq("this run: [::1]:18911 (-l -p) · these set the default")
    SW.run_bind_note("0.0.0.0", nil).should eq("this run: 0.0.0.0 (-l) · these set the default")
  end

  # Ctrl+digit carries no control character, so tmux and many terminals never deliver it:
  # the recap must not promise a ^1-9 jump that may not land.
  it "promises no Ctrl+digit jump in the Shortcuts recap" do
    SW.modifier_recap("ctrl").should_not contain("1-9")
    SW.modifier_recap("alt").should contain("⌥1-9")
  end

  it "asks for Option-as-Meta only on a Mac" do
    SW.modifier_recap("alt", Gori::Verb::OsProfile::Os::Darwin).should contain("Option-as-Meta")
    SW.modifier_recap("alt", Gori::Verb::OsProfile::Os::Windows).should_not contain("Option")
    SW.modifier_recap("alt", Gori::Verb::OsProfile::Os::Linux).should_not contain("Option")
  end

  it "names what each Ctrl chord does in the Shortcuts recap" do
    SW.modifier_recap("ctrl").should eq("^P = Ctrl+P palette · ^N new · ^W close  (←/→ for Alt)")
    # The gloss must not cost the row its fit: the value column of the 80-column card.
    value_w = SW.card_w(80, 84) - 3 - 3 - ("Proxy default".size + 2)
    {"ctrl", "alt"}.each { |m| Gori::Tui::Screen.draw_width(SW.modifier_recap(m)).should be <= value_w }
  end

  it "keeps local and other-device guidance readable at the minimum width" do
    inner = SW.card_w(SW::MIN_W, 64) - 6
    hints = SW.bind_guidance(inner)
    hints[0].should contain("127.0.0.1")
    hints[1].should contain("0.0.0.0")
    hints.each { |hint| Gori::Tui::Screen.draw_width(hint).should be <= inner }
  end

  it "gives every fixed-layout step a card that fits at MIN_H" do
    {SW::BIND_ROWS, SW::COMPANION_ROWS, SW::REVIEW_ROWS}.each do |rows|
      # `rows + 3` = top border + pad row + content + bottom border, which is exactly the
      # invariant render_* rely on: they draw at fixed offsets down to `box.y + 2 + rows - 1`.
      SW.card_h(SW::MIN_H, rows).should be >= rows + 3
    end
  end

  it "sets MIN_H no higher than the tallest step actually needs" do
    # One row below the floor the tallest step must NOT fit — otherwise MIN_H is padded and the
    # wizard turns away terminals it could have served.
    tallest = {SW::BIND_ROWS, SW::COMPANION_ROWS, SW::REVIEW_ROWS}.max
    SW.card_h(SW::MIN_H - 1, tallest).should be < tallest + 3
  end

  it "advertises the width that Layout.usable? actually rejects at" do
    # `fits?` takes its width test entirely from Layout.usable?; MIN_W exists only to be the
    # number in the on-screen "min 40x15" message. So the pair that matters is: the advertised
    # width is accepted, and one column under it is not. The second assertion is the load-bearing
    # one — it fails if Layout's floor moves and the message is left promising a size that no
    # longer works.
    Gori::Tui::Layout.usable?(SW::MIN_W, SW::MIN_H).should be_true
    Gori::Tui::Layout.usable?(SW::MIN_W - 1, SW::MIN_H).should be_false
  end

  # The click targets are the SAME offsets the renderers draw at (one constant each), so the
  # only thing left to pin is that every one of them lies inside the step's own interior —
  # `box.y + 2 .. box.y + 1 + rows` — otherwise the card's bottom border, or the row past it,
  # would take a click for the row it never drew.
  it "keeps every clickable row inside its step's interior" do
    {
      {SW::BIND_FIELD_ROW + 1, SW::BIND_ROWS},
      {SW::COMPANION_MOTION_ROW, SW::COMPANION_ROWS},
      {SW::REVIEW_OFFER_ROW + 1, SW::REVIEW_ROWS},
    }.each do |(last_row, rows)|
      last_row.should be >= 2
      last_row.should be <= rows + 1
    end
  end

  it "holds the floor at 15 rows" do
    SW::MIN_H.should eq(15)
  end

  # The wizard no longer asks for a keyset; REVIEW names the saved one and where to change it.
  # On an 80-column card that row must fit the value column (`recap`'s width) unclipped.
  it "fits the Editor keyset recap on an 80-column card" do
    route = Gori::Verbs.registry["settings.keys"].title
    route.should eq("Settings: Key Behavior")
    value_w = SW.card_w(80, 84) - 3 - 3 - ("Proxy default".size + 2) # right margin, ix, label column
    Gori::Hotkeys::KEYSETS.each do |name|
      label, value = SW.keys_recap(name, route, value_w)
      label.should eq("Editor keyset")
      value.should contain(route)
      Gori::Tui::Screen.draw_width(value).should be <= value_w
      narrow = SW.card_w(SW::MIN_W, 84) - 6 - ("Proxy default".size + 2)
      short_label, short_value = SW.keys_recap(name, route, narrow)
      short_label.should eq("Key Behavior")
      short_value.should contain(name)
      Gori::Tui::Screen.draw_width(short_value).should be <= narrow
    end
  end

  # A first run opens on THEME, and the first screen a new user ever saw said "step 2 of 4".
  describe ".progress_label" do
    it "counts from the step the wizard opened on" do
      SW.progress_label(SW::Step::Appearance, SW::Step::Appearance).should eq("step 1 of 3")
      SW.progress_label(SW::Step::Review, SW::Step::Appearance).should eq("step 3 of 3")
    end

    it "counts NETWORK once it is where the wizard opened, or was gone back to" do
      SW.progress_label(SW::Step::Bind, SW::Step::Bind).should eq("step 1 of 4")
      SW.progress_label(SW::Step::Appearance, SW::Step::Bind).should eq("step 2 of 4")
    end
  end

  describe ".first_step" do
    it "always opens `gori wizard` on NETWORK" do
      SW.first_step(false, "127.0.0.1", "0").should eq(SW::Step::Bind)
    end

    it "opens a first run on THEME while the default address is usable" do
      SW.first_step(true, "127.0.0.1", "0").should eq(SW::Step::Appearance)
      SW.first_step(true, "", "0").should eq(SW::Step::Appearance) # blank = loopback
    end

    it "asks a first run about an address that is invalid or already taken" do
      SW.first_step(true, "not an ip", "0").should eq(SW::Step::Bind)
      SW.first_step(true, "127.0.0.1", "99999").should eq(SW::Step::Bind)
      SW.first_step(true, "127.0.0.1", "").should eq(SW::Step::Bind)
      listener = begin
        TCPServer.new("127.0.0.1", 0)
      rescue Socket::Error
        pending!("cannot bind a loopback listener in this environment")
      end
      begin
        SW.first_step(true, "127.0.0.1", listener.local_address.port.to_s).should eq(SW::Step::Bind)
      ensure
        listener.close
      end
    end
  end

  # Only "address in use" is a warning; a host this machine cannot bind, or a sandbox that
  # forbids binding altogether, must read as free — the app reports those itself at launch.
  describe ".port_in_use?" do
    it "never flags port 0" do
      SW.port_in_use?("127.0.0.1", 0).should be_false
    end

    it "reads an unbindable host as free" do
      SW.port_in_use?("192.0.2.1", 8070).should be_false # TEST-NET-1, never local
    end

    it "flags a port something already listens on, and only that" do
      listener = begin
        TCPServer.new("127.0.0.1", 0)
      rescue Socket::Error
        pending!("cannot bind a loopback listener in this environment")
      end
      begin
        port = listener.local_address.port
        SW.port_in_use?("127.0.0.1", port).should be_true
        listener.close
        SW.port_in_use?("127.0.0.1", port).should be_false
      ensure
        listener.close rescue nil
      end
    end
  end

  # The COMPANION step holds Miss Ring's column band back out of its own text column, so a card too
  # narrow to seat her beside the copy doesn't shrink that copy, it shreds it: at MIN_W the
  # text column was 19 columns and all three lines — including the one sentence saying what
  # the step is asking — came out as a stub plus an ellipsis. She is now dropped instead, the
  # same trade `theme_list_w` makes with the theme preview panel. Pinned from both sides so
  # the threshold can't drift back over the advertised minimum.
  describe ".companion_preview_x" do
    # COMPANION is a non-BIND step, so it gets the wide card.
    private_box = ->(w : Int32) {
      cw = SW.card_w(w, 84)
      Gori::Tui::Rect.new({(w - cw) // 2, 0}.max, 0, cw, SW.card_h(SW::MIN_H, SW::COMPANION_ROWS))
    }

    it "drops her at the advertised minimum width" do
      SW.companion_preview_x(private_box.call(SW::MIN_W)).should be_nil
    end

    it "seats her on a card that can hold the step's opening line beside her" do
      # 69 columns is the first width whose card leaves COMPANION_TEXT_MIN for the text, and 68 the
      # last that doesn't — the pair is what stops the constant from being quietly padded.
      # COMPANION_TEXT_MIN is the width of that opening line ("A mascot in the corner, yours
      # unless you say no.", 48 columns) and is coupled to it BY HAND, so a reword of the
      # sentence is a reason to revisit the constant and therefore these two numbers.
      SW.companion_preview_x(private_box.call(69)).should_not be_nil
      SW.companion_preview_x(private_box.call(68)).should be_nil
      SW.companion_preview_x(private_box.call(80)).should_not be_nil
    end

    it "leaves her sprite inside the card's interior" do
      # She occupies `px .. px + COMPANION_PREVIEW_W - 1` (plate, sprite, plate); the interior's last
      # column is `right - 2`. draw_companion_preview writes those cells unclipped, so an off-by-one
      # here would paint over the card's right border rather than truncate.
      box = private_box.call(80)
      px = SW.companion_preview_x(box).not_nil!
      (px + SW::COMPANION_PREVIEW_W - 1).should be <= box.right - 2
      px.should be > box.x
    end
  end
end
