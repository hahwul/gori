require "../spec_helper"
require "../support/memory_backend"
require "../support/fake_host"
require "../support/jose_keys"
require "file_utils"

include Gori::Tui

module Gori::Tui
  class JwtController
    def session_for_spec : JwtSession
      cur
    end
  end
end

private alias Key = Termisu::Input::Key

private CARD_CA = File.tempname("gori-jwt-card-ca")

private def with_jwt_tab(&)
  root = File.tempname("gori-jwt-card")
  Dir.mkdir_p(root)
  project = Gori::ProjectRegistry.new(root).temp("jwtcard")
  session = Gori::Session.open(Gori::Config.new(listen: "127.0.0.1", port: 0),
    Gori::Proxy::Tls::CertAuthority.load_or_create(CARD_CA), Gori::Verbs.registry, project)
  begin
    host = FakeHost.new(session, :jwt)
    yield JwtController.new(host), host, root
  ensure
    session.close
    FileUtils.rm_rf(root) if Dir.exists?(root)
  end
end

private def press(ctl : JwtController, key : Key, char : Char? = nil) : Nil
  ctl.handle_body_key(Termisu::Event::Key.new(key, char: char))
end

private def ctrl(ctl : JwtController, key : Key, more : Termisu::Input::Modifier = :none) : Nil
  ctl.handle_body_key(Termisu::Event::Key.new(key, Termisu::Input::Modifier::Ctrl | more)).should be_true
end

private def type(ctl : JwtController, text : String) : Nil
  text.each_char { |c| press(ctl, Key.from_char(c), c) }
end

# A session on `token` with KEY focused, drawn once so the view knows its layout.
private def open_key(ctl : JwtController, token : String) : JwtSession
  ctl.session_from_text(token)
  screen(ctl)
  s = ctl.session_for_spec
  s.pane = :key
  s
end

private def screen(ctl : JwtController, w : Int32 = 100, h : Int32 = 30) : MemoryBackend
  b = MemoryBackend.new(w, h)
  ctl.render_body(Screen.new(b), Rect.new(0, 0, w, h), :body)
  b
end

private def finish_search(ctl : JwtController) : Nil
  200.times do
    break if ctl.drain_events && !ctl.session_for_spec.key_state.none?
    Fiber.yield
  end
end

private def hs(secret : String, claims : String = %({"sub":"alice"})) : String
  Gori::Jwt.encode(%({"typ":"JWT"}), claims, "HS256", secret)
end

private def write(root : String, name : String, text : String) : String
  File.join(root, name).tap { |path| File.write(path, text) }
end

# What `Path.home` reads: USERPROFILE on Windows, HOME elsewhere.
private HOME_ENV = {{ flag?(:win32) ? "USERPROFILE" : "HOME" }}

private def with_home(dir : String, &)
  old = ENV[HOME_ENV]?
  ENV[HOME_ENV] = dir
  yield
ensure
  ENV[HOME_ENV] = old
end

describe "JWT tab: the KEY card" do
  it "says whether the typed secret signed the token" do
    with_jwt_tab do |ctl|
      s = open_key(ctl, hs("s3cret one"))
      s.key_state.none?.should be_true
      type(ctl, "s3cret on")
      s.key_state.no_match?.should be_true
      screen(ctl).contains?("NO MATCH").should be_true
      screen(ctl, h: 80).contains?("(not verified)").should be_true
      type(ctl, "e") # the space above was typed too, not taken as the menu key
      s.key_state.verified?.should be_true
      b = screen(ctl, h: 80)
      b.contains?("VERIFIED").should be_true
      b.contains?("(verified with the key below)").should be_true
      b.contains?("(not verified)").should be_false
      s.input.set_text(hs("another"))
      press(ctl, Key::Backspace)
      s.key_state.no_match?.should be_true
    end
  end

  it "checks an RS256 token with a public key file, and leads ATTACKS with what it unlocks" do
    with_jwt_tab do |ctl, _, root|
      pub = write(root, "rsa.pub", JoseKeys::RSA_PUB)
      token = Gori::Jwt.encode("{}", %({"sub":"alice"}), "RS256", JoseKeys::RSA)
      s = open_key(ctl, token)
      plain = s.attacks.map(&.name)
      s.view.attacks_move(5, s.attacks.size)
      type(ctl, pub[0..-2])
      s.key_state.unusable?.should be_true # a half-typed path is not a wrong key
      s.attacks.map(&.name).should eq(plain)
      type(ctl, pub[-1].to_s)
      s.key_state.verified?.should be_true
      s.key_note.should eq("RSA 2048 public key")
      s.attacks.first.category.should eq("alg-confusion")
      s.attacks.map(&.name).last(plain.size).should eq(plain)
      s.view.attacks_selected.should eq(0)

      # The key is read when KEY changes, not on every keystroke in INPUT.
      File.delete(pub)
      s.pane = :input
      s.input_mode = InputMode::Insert
      s.input.end_of_line
      type(ctl, "A")
      s.key_pem.should_not be_nil
      s.key_state.verified?.should be_false
    end
  end

  it "generates the ATTACKS again only when the token or its public key changed" do
    with_jwt_tab do |ctl, _, root|
      s = open_key(ctl, hs("k3y"))
      before = s.attacks
      type(ctl, "k3y")
      s.key_state.verified?.should be_true
      s.attacks.should be(before)

      s = open_key(ctl, Gori::Jwt.encode("{}", "{}", "RS256", JoseKeys::RSA))
      before = s.attacks
      type(ctl, write(root, "pub.pem", Gori::Jwt::Asym.public_spki_pem(JoseKeys::RSA)))
      s.attacks.should_not be(before)
      s.attacks.first.category.should eq("alg-confusion")
      press(ctl, Key::Backspace) # the path names no key now
      s.attacks.first.category.should_not eq("alg-confusion")
    end
  end

  it "reads the chip's alg off the token INPUT holds, whatever header it was pasted with" do
    with_jwt_tab do |ctl|
      ctl.session_from_text("Authorization: Bearer #{hs("k")}")
      ctl.subtab_labels.last.should contain("jwt HS256")
      s = ctl.session_for_spec
      s.input.set_text(Gori::Jwt.encode("{}", "{}", "HS512", "k"))
      ctl.subtab_labels.last.should contain("jwt HS512")
      s.input.set_text("  ")
      ctl.subtab_labels.last.should contain("empty")
    end
  end

  it "takes a pasted PEM whole, and a pasted secret without its line break" do
    with_jwt_tab do |ctl, host|
      s = open_key(ctl, Gori::Jwt.encode("{}", "{}", "RS256", JoseKeys::RSA))
      ctl.accepts_bulk_paste?.should be_true
      ctl.paste_text(JoseKeys::RSA_PUB).should be_true
      s.key_state.verified?.should be_true
      screen(ctl).contains?("-----END PUBLIC KEY-----").should be_true

      s = open_key(ctl, hs("pasted"))
      ctl.paste_text("pasted\n").should be_true
      s.key_state.verified?.should be_true
      host.wordlist_opens.should eq(0)
    end
  end

  it "says why a token has nothing to check, and never calls that a wrong key" do
    with_jwt_tab do |ctl, host|
      jwe = "#{Base64.urlsafe_encode(%({"alg":"RSA-OAEP","enc":"A256GCM"}), padding: false)}.a.b.c.d"
      none = "#{Base64.urlsafe_encode(%({"alg":"none"}), padding: false)}.e30."
      { {jwe, "JWE"}, {none, "UNSIGNED"} }.each do |token, why|
        s = open_key(ctl, token)
        screen(ctl).contains?(why).should be_true
        type(ctl, "k")
        s.key_state.unusable?.should be_true
        press(ctl, Key::Enter)
      end
      host.wordlist_opens.should eq(0)
    end
  end

  it "reads any key file without raising, and does not call the wrong kind a wrong key" do
    rs = Gori::Jwt.encode("{}", "{}", "RS256", JoseKeys::RSA)
    es = Gori::Jwt.encode("{}", "{}", "ES256", JoseKeys::EC256)
    ed = Gori::Jwt.encode("{}", "{}", "EdDSA", JoseKeys::ED25519)
    with_jwt_tab do |ctl|
      { {rs, JoseKeys::RSA, true}, {rs, JoseKeys::RSA_CERT, nil}, {rs, JoseKeys::EC256_PUB, false},
       {es, JoseKeys::EC256_PUB, true}, {es, JoseKeys::RSA_PUB, false}, {es, JoseKeys::EC384_PUB, false},
       {ed, JoseKeys::ED25519_PUB, true}, {ed, JoseKeys::RSA_PUB, false},
       {rs, JoseKeys::RSA_PUB[0, 120], false} }.each do |token, pem, fits|
        s = open_key(ctl, token)
        ctl.paste_text(pem)
        screen(ctl)
        case fits
        when true  then s.key_state.verified?.should be_true
        when false then s.key_state.unusable?.should be_true
        else            s.key_state.unusable?.should be_false # whichever key the certificate holds
        end
      end
    end
  end

  it "does not let a held j or k type into it" do
    with_jwt_tab do |ctl|
      s = open_key(ctl, hs("x"))
      s.pane = :decoded
      ctl.shortcut_hints.plain.should contain("Key")
      60.times { type(ctl, "j") }
      s.pane.should eq(:attacks)
      60.times { type(ctl, "k") }
      s.pane.should_not eq(:key)
      s.key_text.should eq("")
      s.pane = :attacks
      press(ctl, Key::Up)
      s.pane.should eq(:key)
    end
  end

  it "gives its rows back on a short window, and takes no focus there" do
    with_jwt_tab do |ctl|
      s = open_key(ctl, hs("x"))
      screen(ctl, h: 13).contains?(" KEY ").should be_false
      s.pane.should eq(:attacks)
      type(ctl, "k")
      s.pane = :decoded
      ctl.shortcut_hints.plain.should_not contain("Key")
      ctl.pane_advance(1).should be_true
      s.pane.should eq(:attacks)
    end
  end

  # OUTPUT was signed with an empty key right after a wordlist hit, and said nothing.
  it "fills an empty SECRET with the verified secret when ENCODE opens" do
    with_jwt_tab do |ctl, host|
      s = open_key(ctl, hs("k3y"))
      type(ctl, "k3")
      ctl.load_decoded
      s.secret.should eq("") # NO MATCH: not the key
      s.key_warning.to_s.should contain("empty key")
      screen(ctl).contains?("SECRET is empty").should be_true

      ctl.toggle_mode
      s.pane = :key
      type(ctl, "y")
      ctl.load_decoded
      s.secret.should eq("k3y")
      s.key_warning.should be_nil
      Gori::Jwt.verify(s.output, "k3y").verified.should be_true
      host.statuses.last.should contain("SECRET filled from KEY")
      host.statuses.join.should_not contain("k3y")

      # Emptied on purpose: the same key does not come back.
      s.secret = ""
      2.times { ctl.toggle_mode }
      s.secret.should eq("")

      # A new token's key replaces the one carried before it, and never one the operator typed.
      s.secret = "k3y"
      {"next" => "next", "last" => "typed"}.each do |key, secret|
        ctl.toggle_mode
        s.input.set_text(hs(key))
        s.set_key("")
        s.pane = :key
        type(ctl, key)
        s.secret = "typed" if secret == "typed"
        ctl.toggle_mode
        s.secret.should eq(secret)
      end
    end
  end

  # INPUT's next token was signed with the last one's key, and nothing said so.
  it "drops a carried key that did not sign the new token, whose own is empty or not found" do
    {"other", ""}.each do |secret|
      with_jwt_tab do |ctl, host, root|
        s = open_key(ctl, hs("k3y"))
        type(ctl, "k3y")
        ctl.load_decoded
        s.secret.should eq("k3y")
        ctl.toggle_mode
        s.set_key("")
        s.input.set_text("")
        s.pane = :input
        s.input_mode = InputMode::Insert
        ctl.paste_text(hs(secret, %({"sub":"bob"})))
        s.key_state.none?.should be_true
        s.pane = :key
        host.wordlist = write(root, "words.txt", "a\n\nb\n") # its empty line is the second one's key
        press(ctl, Key::Enter)
        finish_search(ctl)
        s.key_state.verified?.should eq(secret.empty?)
        ctl.load_decoded
        s.secret.should eq("")
        s.key_warning.to_s.should contain("empty key")
        host.statuses.last.should contain("old SECRET cleared")
      end
    end
  end

  it "keeps the carried key while INPUT holds its token, whatever KEY says by then" do
    with_jwt_tab do |ctl|
      s = open_key(ctl, hs("k3y"))
      type(ctl, "k3y")
      ctl.load_decoded
      ctl.toggle_mode
      s.pane = :key
      press(ctl, Key::Backspace)
      s.key_state.verified?.should be_false
      ctl.toggle_mode
      s.secret.should eq("k3y")
    end
  end

  it "fills SECRET again after an algorithm change emptied it" do
    with_jwt_tab do |ctl|
      s = open_key(ctl, hs("k3y"))
      type(ctl, "k3y")
      ctl.load_decoded
      3.times { ctl.cycle_alg }
      s.alg.should eq("RS256")
      s.secret.should eq("")
      ctl.load_decoded
      s.alg.should eq("HS256")
      s.secret.should eq("k3y")
    end
  end

  it "copies what it carried into a duplicate, so an emptied SECRET stays empty there too" do
    with_jwt_tab do |ctl|
      s = open_key(ctl, hs("k3y"))
      type(ctl, "k3y")
      ctl.load_decoded
      s.secret = ""
      ctl.duplicate_session
      dup = ctl.session_for_spec
      dup.same?(s).should be_false
      dup.mode = :decode
      ctl.toggle_mode
      dup.secret.should eq("")
    end
  end

  it "leaves SECRET alone for an algorithm that takes no HMAC secret" do
    with_jwt_tab do |ctl|
      s = open_key(ctl, hs("k3y"))
      type(ctl, "k3y")
      s.alg = "RS256"
      ctl.toggle_mode
      s.secret.should eq("")
      s.key_warning.should be_nil
    end
  end

  it "keeps the ENCODE secret apart, and carries the key through duplicate, clear and copy" do
    with_jwt_tab do |ctl, host|
      s = open_key(ctl, hs("k3y"))
      type(ctl, "k3y")
      s.secret.should eq("")
      ctl.pane_copy_text.should eq("k3y")
      ctl.subtab_search_extras.join.should_not contain("k3y")
      ctl.duplicate_session
      ctl.session_for_spec.same?(s).should be_false
      ctl.session_for_spec.key_state.verified?.should be_true

      ctl.new_session
      screen(ctl)
      ctl.session_for_spec.pane = :key
      type(ctl, "only a key")
      ctl.clear_all
      host.confirms.size.should eq(1)
    end
  end
end

describe "JWT tab: finding the secret" do
  it "tries a wordlist, fills KEY, and keeps the secret out of the toast" do
    with_jwt_tab do |ctl, host, root|
      host.wordlist = write(root, "list.txt", (1..9000).join('\n') + "\nhunter2\nlater\n")
      s = open_key(ctl, hs("hunter2"))
      press(ctl, Key::Enter)
      screen(ctl).contains?("FINDING").should be_true
      finish_search(ctl)
      s.key_text.should eq("hunter2")
      s.key_state.verified?.should be_true
      host.statuses.join.should_not contain("hunter2")
    end
  end

  it "tells an empty secret from an empty field" do
    with_jwt_tab do |ctl, host, root|
      host.wordlist = write(root, "list.txt", "a\n\nb\n")
      s = open_key(ctl, hs(""))
      s.key_state.none?.should be_true
      press(ctl, Key::Enter)
      finish_search(ctl)
      s.key_state.verified?.should be_true
      screen(ctl).contains?("the secret is empty").should be_true
      type(ctl, "x")
      s.key_state.no_match?.should be_true
    end
  end

  it "says when no candidate fits, and when the list cannot be read" do
    with_jwt_tab do |ctl, host, root|
      host.wordlist = write(root, "list.txt", "a\nb\n")
      s = open_key(ctl, hs("zzz"))
      press(ctl, Key::Enter)
      finish_search(ctl)
      s.key_note.should eq("none of 2 candidates signed it")
      press(ctl, Key::Enter)
      press(ctl, Key::Escape)
      s.key_note.should be_nil # stopped: the earlier list's miss does not come back
      host.wordlist = File.join(root, "absent.txt")
      s.key_state = KeyState::None
      press(ctl, Key::Enter)
      finish_search(ctl)
      s.key_state.unusable?.should be_true
      s.key_note.to_s.should contain("absent.txt")
    end
  end

  it "leaves a verified key verified when a list lacks it or cannot be read" do
    with_jwt_tab do |ctl, host, root|
      s = open_key(ctl, hs("right"))
      type(ctl, "right")
      {write(root, "list.txt", "a\nb\n"), File.join(root, "absent.txt")}.each do |list|
        host.wordlist = list
        before = host.statuses.size
        press(ctl, Key::Enter)
        200.times { ctl.drain_events; Fiber.yield }
        host.statuses.size.should eq(before + 1)
        s.key_state.verified?.should be_true
        screen(ctl).contains?("VERIFIED").should be_true
      end
    end
  end

  it "takes a secret that is not UTF-8" do
    with_jwt_tab do |ctl, host, root|
      secret = String.new(Bytes[0x63, 0x61, 0x66, 0xE9])
      host.wordlist = write(root, "list.txt", "x\n#{secret}\n")
      s = open_key(ctl, hs(secret))
      press(ctl, Key::Enter)
      finish_search(ctl)
      s.key_state.verified?.should be_true
      s.key_text.to_slice.should eq(secret.to_slice)
      screen(ctl)
      press(ctl, Key::Left)
      screen(ctl)
      press(ctl, Key::Right)
      press(ctl, Key::Backspace)
      screen(ctl)
      s.key_state.no_match?.should be_true
    end
  end

  it "undoes and redoes typing, ^U and a paste, checking the token again each time" do
    with_jwt_tab do |ctl, _host, _root|
      s = open_key(ctl, hs("hunter2"))
      type(ctl, "hunter2")
      s.key_state.verified?.should be_true
      ctrl(ctl, Key::LowerU)
      s.key_text.should eq("")
      s.key_state.verified?.should be_false
      ctrl(ctl, Key::LowerZ)
      s.key_text.should eq("hunter2")
      s.key_state.verified?.should be_true

      ctl.paste_text("-pasted\n").should be_true
      s.key_text.should eq("hunter2-pasted")
      ctrl(ctl, Key::LowerZ) # a paste is one step
      s.key_text.should eq("hunter2")
      ctrl(ctl, Key::LowerZ, Termisu::Input::Modifier::Shift)
      s.key_text.should eq("hunter2-pasted")
    end
  end

  it "keeps the bytes of a key that is not UTF-8 through an edit and its undo" do
    with_jwt_tab do |ctl, host, root|
      secret = String.new(Bytes[0x63, 0xE9, 0x66])
      host.wordlist = write(root, "list.txt", "#{secret}\n")
      s = open_key(ctl, hs(secret))
      press(ctl, Key::Enter)
      finish_search(ctl)
      type(ctl, "x")
      s.key_text.to_slice.should eq(Bytes[0x63, 0xE9, 0x66, 0x78])
      press(ctl, Key::Backspace)
      s.key_text.to_slice.should eq(secret.to_slice)
      s.key_state.verified?.should be_true
      ctrl(ctl, Key::LowerU)
      ctrl(ctl, Key::LowerZ)
      s.key_text.to_slice.should eq(secret.to_slice)
    end
  end

  it "stops on Esc, on an edit, and at project exit" do
    with_jwt_tab do |ctl, host, root|
      host.wordlist = write(root, "list.txt", (1..200_000).join('\n') + "\nhunter2\n")
      s = open_key(ctl, hs("hunter2"))
      press(ctl, Key::Enter)
      Fiber.yield
      press(ctl, Key::Escape)
      host.focus_requests.should_not contain(:subtabs)
      ctl.drain_events.should be_false
      screen(ctl).contains?("FINDING").should be_false

      # The answer to a search the operator typed over must not replace what they typed.
      press(ctl, Key::Enter)
      type(ctl, "m")
      300.times { Fiber.yield; ctl.drain_events }
      s.key_text.should eq("m")

      press(ctl, Key::Enter)
      ctl.stop_all
      ctl.drain_events.should be_false
    end
  end

  it "asks for no wordlist when the token is not HMAC" do
    with_jwt_tab do |ctl, host|
      open_key(ctl, "")
      press(ctl, Key::Enter)
      host.statuses.last.should contain("INPUT is empty")
      host.wordlist_opens.should eq(0)
    end
  end
end

describe WordlistOverlay do
  it "lists saved wordlists at once and keeps the card up for one that is not there" do
    ov = WordlistOverlay.new("FIND THE SECRET", "blurb")
    "/no/such/list".each_char { |c| ov.handle_key(Termisu::Event::Key.new(Key.from_char(c), char: c)) }
    ov.handle_key(Termisu::Event::Key.new(Key::Enter)).should eq(:stay)
    b = MemoryBackend.new(100, 30)
    ov.render(Screen.new(b), Rect.new(0, 0, 100, 30))
    b.contains?("no such wordlist").should be_true

    path = File.tempname("gori-wl", ".txt")
    File.write(path, "a\n")
    begin
      ov = WordlistOverlay.new("FIND THE SECRET", "blurb")
      path.each_char { |c| ov.handle_key(Termisu::Event::Key.new(Key.from_char(c), char: c)) }
      ov.handle_key(Termisu::Event::Key.new(Key::Enter)).should eq(:commit)
      ov.path.should eq(path)
    ensure
      File.delete(path)
    end
  end

  # The list completes `~/`, and what it completed to was then "no such wordlist".
  it "reads ~/ as the home folder" do
    dir = File.tempname("gori-wl-home")
    Dir.mkdir_p(dir)
    File.write(File.join(dir, "keys.txt"), "a\n")
    begin
      with_home(dir) do
        ov = WordlistOverlay.new("FIND THE SECRET", "blurb")
        "~/ke".each_char { |c| ov.handle_key(Termisu::Event::Key.new(Key.from_char(c), char: c)) }
        ov.handle_key(Termisu::Event::Key.new(Key::Enter)).should eq(:commit)
        File.same?(ov.path, File.join(dir, "keys.txt")).should be_true
      end
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end
