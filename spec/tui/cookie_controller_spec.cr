require "../spec_helper"
require "../support/tui_probes"
require "../support/fake_host"
require "../support/memory_backend"
require "file_utils"

include Gori::Tui

module Gori::Tui
  class CookieController
    def session_for_spec : CookieSession
      cur
    end

    def cracking_for_spec? : Bool
      !@cracking.nil?
    end

    # The sub-tab gone under the crack, without the close confirm.
    def drop_session_for_spec : Nil
      @sessions[@idx] = make_session("", nil)
    end
  end
end

# The Cookie tab is the JWT tab's sibling for framework signed session cookies. These exercise
# the controller end to end — decode, live verify, crack over the SECRET field, the FORGE lens,
# and the session lifecycle — driving it through key events and reading the result back off a
# rendered screen, the way jwt_lens_chip_spec does.
private W = 100
private H =  40

# A golden Flask cookie minted by the real library under this secret (the same vector
# cookie_spec.cr verifies against). {"user_id":42,"admin":true,"name":"alice"}
private SECRET = "s3cr3t-key"
private FLASK  = "eyJ1c2VyX2lkIjo0MiwiYWRtaW4iOnRydWUsIm5hbWUiOiJhbGljZSJ9.am71Yg.gd2MWkbBsGdhg4rScrYWBdGoj-Q"

private COOKIE_CA = File.tempname("gori-cookie-ca")
Spec.after_suite { FileUtils.rm_rf(COOKIE_CA) }

private def with_cookie_controller(&)
  root = File.tempname("gori-cookie")
  session = nil
  begin
    Dir.mkdir_p(root)
    project = Gori::ProjectRegistry.new(root).temp("cookie")
    session = Gori::Session.open(Gori::Config.new(listen: "127.0.0.1", port: 0),
      Gori::Proxy::Tls::CertAuthority.load_or_create(COOKIE_CA), Gori::Verbs.registry, project)
    host = FakeHost.new(session, :cookie)
    yield CookieController.new(host), host
  ensure
    session.try(&.close)
    FileUtils.rm_rf(root) if Dir.exists?(root)
  end
end

private def key(k : Termisu::Input::Key, mods : Termisu::Input::Modifier = :none,
                char : Char? = nil) : Termisu::Event::Key
  Termisu::Event::Key.new(k, mods, char)
end

# Type a literal string into whatever pane currently has focus, one printable key at a time.
# The controller reads `ev.char` first (a non-special key value is only a fallback), so the
# LowerA carrier here is inert — every printable char is delivered through `char:`.
# The crack runs on its own fiber and lands on the next drain, as it does in the live loop.
private def crack_and_wait(ctl : CookieController) : Nil
  ctl.crack
  200.times do
    break if ctl.drain_events
    sleep 5.milliseconds
  end
end

private def type(ctl : CookieController, text : String) : Nil
  text.each_char { |c| ctl.handle_body_key(key(Termisu::Input::Key::LowerA, char: c)) }
end

private def press(ctl : CookieController, k : Termisu::Input::Key) : Nil
  ctl.handle_body_key(key(k))
end

# A sub-tab on `cookie` with an empty SECRET focused.
private def open_secret(ctl : CookieController, cookie : String = FLASK) : Nil
  ctl.session_from_text(cookie)
  ctl.session_for_spec.pane = :secret
end

private def land(ctl : CookieController) : Nil
  400.times do
    ctl.drain_events
    break unless ctl.cracking_for_spec?
    sleep 5.milliseconds
  end
  ctl.cracking_for_spec?.should be_false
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

private def with_words(text : String, &)
  with_cookie_controller do |ctl, host|
    path = File.tempname("gori-cookie-words", ".txt")
    File.write(path, text)
    begin
      yield ctl, host, path
    ensure
      File.delete?(path)
    end
  end
end

private def render(ctl : CookieController) : MemoryBackend
  b = MemoryBackend.new(W, H)
  ctl.render_body(Screen.new(b), Rect.new(0, 0, W, H), :body)
  b
end

private def screen_has?(b : MemoryBackend, text : String) : Bool
  (0...H).any? { |y| b.row(y).includes?(text) }
end

describe "Gori::Tui::CookieController" do
  describe "decode" do
    it "parses a cookie seeded via session_from_text and labels the chip by format" do
      with_cookie_controller do |ctl|
        ctl.session_from_text(FLASK)
        # The strip chip is derived from the detected format.
        ctl.subtab_labels.last.should contain("flask")
        # The DECODED pane shows the parsed parts.
        b = render(ctl)
        screen_has?(b, "format: flask").should be_true
      end
    end
  end

  # SALT and the algorithm sign; they do not decode. Typing a salt used to decode the whole
  # cookie again per key and send DECODED back to its top.
  it "keeps DECODED and its scroll through a salt edit" do
    with_cookie_controller do |ctl|
      claims = "{#{(0...80).join(',') { |i| %("k#{i}":#{i}) }}}"
      ctl.session_from_text(Gori::Cookie::Flask.forge(claims, SECRET, 1_700_000_000_i64))
      s = ctl.session_for_spec
      render(ctl)
      s.view.scroll_decoded(20)
      before = s.decoded
      s.pane = :opts
      type(ctl, "x")
      s.decoded.should be(before)
      s.view.decoded_at_top?.should be_false
    end
  end

  describe "verify" do
    it "reports the live verdict for the SECRET candidate against the cookie" do
      with_cookie_controller do |ctl|
        ctl.session_from_text(FLASK)
        ctl.focus_last # DECODE panes end on :secret
        type(ctl, SECRET)
        screen_has?(render(ctl), "VERIFIED").should be_true
      end
    end

    it "reports a bad key when the candidate does not sign the cookie" do
      with_cookie_controller do |ctl|
        ctl.session_from_text(FLASK)
        ctl.focus_last
        type(ctl, "wrong-key")
        screen_has?(render(ctl), "NO MATCH").should be_true
      end
    end
  end

  describe "crack" do
    it "finds the planted secret in a comma-separated candidate list and fills the field" do
      with_cookie_controller do |ctl|
        ctl.session_from_text(FLASK)
        ctl.focus_last # :secret
        type(ctl, "foo,#{SECRET},bar")
        crack_and_wait(ctl)
        b = render(ctl)
        screen_has?(b, "VERIFIED").should be_true
        screen_has?(b, SECRET).should be_true
      end
    end

    it "leaves a not-found status when no candidate verifies" do
      with_cookie_controller do |ctl, host|
        ctl.session_from_text(FLASK)
        ctl.focus_last
        type(ctl, "nope1,nope2")
        crack_and_wait(ctl)
        (host.statuses.last? || "").should eq("secret not found")
      end
    end

    # The crack used to run inline on the render fiber: a rockyou-sized wordlist froze the TUI
    # for tens of seconds with no way out. It runs on a fiber now, and a second press stops it.
    it "cracks off the render fiber and stops on a second press" do
      with_cookie_controller do |ctl, host|
        list = File.tempname("gori-cookie-words")
        File.write(list, (1..200_000).map { |i| "nope#{i}" }.join('\n'))
        begin
          ctl.session_from_text(FLASK)
          ctl.focus_last
          type(ctl, list)
          ctl.crack
          screen_has?(render(ctl), "FINDING 0").should be_true
          ctl.crack
          (host.statuses.last? || "").should contain("crack stopped")
          20.times { Fiber.yield; ctl.drain_events }
          screen_has?(render(ctl), "FINDING").should be_false
          (host.statuses.last? || "").should contain("crack stopped")
        ensure
          File.delete(list) if File.exists?(list)
        end
      end
    end

    # A crack started from a cookie, a salt or a wordlist that is gone would land its answer over
    # whatever SECRET holds by then, and until then it kept the CPU.
    it "stops when what it was started from changes, or its sub-tab closes" do
      with_cookie_controller do |ctl, host|
        path = File.tempname("gori-wl", ".txt")
        File.write(path, (0...200_000).join('\n') { |i| "nope#{i}" } + "\n#{SECRET}\n")
        begin
          edits = {
            "SALT"      => -> { ctl.session_for_spec.pane = :opts; type(ctl, "x") },
            "SECRET"    => -> { ctl.session_for_spec.pane = :secret; type(ctl, "x") },
            "INPUT"     => -> { ctl.session_for_spec.pane = :input; ctl.editor_enter_insert; type(ctl, "x") },
            "format"    => -> { 2.times { ctl.cycle_format } }, # auto → flask → rack
            "algorithm" => -> { ctl.cycle_algorithm },
          }
          django = Gori::Cookie::Django.forge(%({"a":1}), "not listed", 1_i64)
          edits.each do |name, edit|
            ctl.session_from_text(name == "algorithm" ? django : FLASK)
            ctl.session_for_spec.secret = path
            ctl.crack
            ctl.cracking_for_spec?.should be_true
            edit.call
            ctl.cracking_for_spec?.should(be_false, name)
            host.statuses.last.should contain("crack stopped")
          end
          ctl.session_from_text(FLASK)
          ctl.session_for_spec.secret = path
          ctl.crack
          # None of these changes what is being cracked: an undo of nothing, the format it was
          # detected as, and an algorithm Flask does not sign with.
          ctl.session_for_spec.pane = :input
          ctl.editor_undo
          ctl.cycle_format
          ctl.cycle_algorithm
          ctl.cracking_for_spec?.should be_true
          ctl.drop_session_for_spec
          ctl.drain_events.should be_false
          ctl.cracking_for_spec?.should be_false
        ensure
          File.delete?(path)
        end
      end
    end

    # `c` reaches crack from the FORGE OUTPUT pane too (both are read panes); cracking there
    # would silently crack the hidden DECODE input and swap out the OUTPUT's signing secret.
    it "refuses to crack from the FORGE lens" do
      with_cookie_controller do |ctl, host|
        ctl.session_from_text(FLASK)
        ctl.toggle_mode # → FORGE
        ctl.crack
        (host.statuses.last? || "").should contain("DECODE lens")
      end
    end

    # The verdict must not outlive a failing verify: change the salt after a crack and the Flask
    # signature no longer verifies.
    it "drops the verdict when a later salt change stops the key verifying" do
      with_cookie_controller do |ctl|
        ctl.session_from_text(FLASK)
        ctl.focus_last # :secret
        type(ctl, "x,#{SECRET}")
        crack_and_wait(ctl)
        screen_has?(render(ctl), "VERIFIED").should be_true
        ctl.focus_first     # :input
        ctl.pane_advance(1) # :decoded
        ctl.pane_advance(1) # :opts (salt field)
        type(ctl, "wrong-salt")
        b = render(ctl)
        screen_has?(b, "VERIFIED").should be_false
        screen_has?(b, "NO MATCH").should be_true
      end
    end
  end

  describe "finding the secret" do
    it "asks for a wordlist, fills SECRET, and keeps the secret out of the toast" do
      with_words("#{(1..9000).join('\n')}\n#{SECRET}\nlater\n") do |ctl, host, list|
        host.wordlist = list
        open_secret(ctl)
        screen_has?(render(ctl), "type the secret, or Enter to try a wordlist").should be_true
        press(ctl, Termisu::Input::Key::Enter)
        b = render(ctl)
        screen_has?(b, "FINDING").should be_true
        screen_has?(b, "Esc stops").should be_true
        land(ctl)
        ctl.session_for_spec.secret.should eq(SECRET)
        screen_has?(render(ctl), "VERIFIED").should be_true
        host.statuses.join.should_not contain(SECRET)
        Gori::Settings.fuzz_recent_wordlists.should contain(list)
      end
    end

    it "opens from a read pane too, and names the key that stops it there" do
      with_words((1..200_000).join('\n')) do |ctl, host, list|
        host.wordlist = list
        open_secret(ctl)
        ctl.session_for_spec.pane = :decoded
        ctl.footer_text(200).should contain("Crack")
        ctl.crack
        host.wordlist_opens.should eq(1)
        screen_has?(render(ctl), "c stops").should be_true
        ctl.footer_text(200).should contain("Stop")
        ctl.session_for_spec.pane = :opts # `c` is a letter of the salt here
        screen_has?(render(ctl), "stops").should be_false
        ctl.stop_all
      end
    end

    it "counts the candidates on the card while it runs" do
      with_words((1..200_000).join('\n')) do |ctl, host, list|
        host.wordlist = list
        open_secret(ctl)
        press(ctl, Termisu::Input::Key::Enter)
        drew = false
        200.times do
          break if drew = ctl.drain_events
          sleep 5.milliseconds
        end
        drew.should be_true
        if ctl.cracking_for_spec? # a fast machine may be through the list by the first tick
          b = render(ctl)
          (0...H).any? { |y| b.row(y).matches?(/FINDING [1-9]/) }.should be_true
        end
        ctl.stop_all
      end
    end

    it "says how many it tried, and under which condition" do
      with_words("a\nb\n") do |ctl, host, list|
        host.wordlist = list
        rack = Gori::Cookie::Rack.forge(Base64.strict_encode("x"), "not listed")
        {FLASK => "none of 2 candidates signed it under this salt", rack => "none of 2 candidates signed it"}.each do |cookie, note|
          open_secret(ctl, cookie)
          press(ctl, Termisu::Input::Key::Enter)
          land(ctl)
          ctl.session_for_spec.key_note.should eq(note)
          b = render(ctl)
          screen_has?(b, "NO MATCH").should be_true
          screen_has?(b, note).should be_true
          type(ctl, "x")
          ctl.session_for_spec.key_note.should be_nil
        end
      end
    end

    it "reports a list that cannot be read" do
      with_words("") do |ctl, host, list|
        host.wordlist = "#{list}.absent"
        open_secret(ctl)
        press(ctl, Termisu::Input::Key::Enter)
        land(ctl)
        ctl.session_for_spec.key_state.unusable?.should be_true
        ctl.session_for_spec.key_note.to_s.should contain(".absent")
      end
    end

    it "leaves a verified secret verified when a list lacks it" do
      with_words("a\nb\n") do |ctl, host, list|
        host.wordlist = list
        open_secret(ctl)
        type(ctl, SECRET)
        press(ctl, Termisu::Input::Key::Enter)
        land(ctl)
        host.statuses.last.should eq("secret not found")
        ctl.session_for_spec.key_state.verified?.should be_true
      end
    end

    it "tells an empty secret from an empty field" do
      with_words("a\n\nb\n") do |ctl, host, list|
        host.wordlist = list
        open_secret(ctl, Gori::Cookie::Flask.forge(%({"a":1}), "", 1_i64))
        ctl.session_for_spec.key_state.none?.should be_true
        press(ctl, Termisu::Input::Key::Enter)
        land(ctl)
        b = render(ctl)
        screen_has?(b, "VERIFIED").should be_true
        screen_has?(b, "the secret is empty").should be_true
      end
    end

    # `~/list.txt` and a saved list's name were each tried as the secret itself, so a list that
    # held the key answered "no candidate verified".
    it "reads a home path and a saved name in SECRET as the wordlist they name" do
      with_words("a\n#{SECRET}\n") do |ctl, host, list|
        saved = File.join(Gori::Paths.wordlists_dir, "cookie-spec-keys")
        begin
          Dir.mkdir_p(File.dirname(saved))
          File.copy(list, saved)
          {"~/#{File.basename(list)}", "cookie-spec-keys"}.each do |spec|
            open_secret(ctl)
            type(ctl, spec)
            with_home(File.dirname(list)) { press(ctl, Termisu::Input::Key::Enter) }
            land(ctl)
            ctl.session_for_spec.secret.should eq(SECRET)
          end
          host.wordlist_opens.should eq(0)
        ensure
          File.delete?(saved)
        end
      end
    end

    it "stops on Esc before it leaves the card" do
      with_words((1..200_000).join('\n')) do |ctl, host, list|
        host.wordlist = list
        open_secret(ctl)
        press(ctl, Termisu::Input::Key::Enter)
        ctl.footer_text(200).should match(/Esc:Stop$/)
        press(ctl, Termisu::Input::Key::Escape)
        ctl.cracking_for_spec?.should be_false
        host.focus_requests.should_not contain(:subtabs)
        press(ctl, Termisu::Input::Key::Escape)
        host.focus_requests.should contain(:subtabs)
      end
    end

    it "does not bring an earlier list's miss back when it is stopped" do
      with_words("a\nb\n") do |ctl, host, list|
        host.wordlist = list
        open_secret(ctl)
        press(ctl, Termisu::Input::Key::Enter)
        land(ctl)
        screen_has?(render(ctl), "none of 2 candidates").should be_true
        press(ctl, Termisu::Input::Key::Enter)
        press(ctl, Termisu::Input::Key::Escape)
        screen_has?(render(ctl), "none of 2 candidates").should be_false
      end
    end

    # A crack in one sub-tab must not make `c` in another read as "stop".
    it "starts for the sub-tab on screen while another one's crack runs" do
      with_words((1..200_000).join('\n')) do |ctl, host, list|
        host.wordlist = list
        open_secret(ctl)
        ctl.crack
        open_secret(ctl)
        screen_has?(render(ctl), "FINDING").should be_false
        ctl.crack
        host.wordlist_opens.should eq(2)
        screen_has?(render(ctl), "FINDING").should be_true
        ctl.stop_all
      end
    end

    it "asks for no wordlist when INPUT holds no cookie, or in FORGE" do
      with_words("a\n") do |ctl, host, list|
        host.wordlist = list
        ctl.session_for_spec.pane = :secret
        press(ctl, Termisu::Input::Key::Enter)
        host.statuses.last.should contain("INPUT is empty")
        open_secret(ctl, "plain text")
        press(ctl, Termisu::Input::Key::Enter)
        host.statuses.last.should contain("not a Flask, Rack or Django cookie")
        open_secret(ctl)
        ctl.toggle_mode
        ctl.session_for_spec.pane = :secret
        screen_has?(render(ctl), "type the secret to sign with").should be_true
        ctl.footer_text(200).should_not contain("Wordlist")
        press(ctl, Termisu::Input::Key::Enter)
        host.wordlist_opens.should eq(0)
      end
    end

    # Key by key the paste's line break would be ↵, and open the picker.
    it "takes a pasted secret whole, without its line break" do
      with_words("a\n") do |ctl, host, _|
        open_secret(ctl)
        ctl.accepts_bulk_paste?.should be_true
        ctl.paste_text("#{SECRET}\n")
        ctl.session_for_spec.key_state.verified?.should be_true
        host.wordlist_opens.should eq(0)
      end
    end
  end

  describe "forge lens" do
    it "paints the format on the OPTIONS card as a state, whatever the chord" do
      previous = Gori::Settings.keymap_overrides
      begin
        Gori::Settings.keymap_overrides = {"cookie.cycle-format" => ["alt-a"]}
        with_cookie_controller do |ctl|
          ctl.session_from_text(FLASK)
          screen_has?(render(ctl), " auto ").should be_true
          screen_has?(render(ctl), "⌥A").should be_false
        end
      ensure
        Gori::Settings.keymap_overrides = previous
      end
    end

    it "shows a concrete format in FORGE but keeps auto for a later DECODE paste" do
      with_cookie_controller do |ctl|
        ctl.session_from_text(FLASK)
        screen_has?(render(ctl), " auto ").should be_true
        ctl.toggle_mode
        ctl.command_section.should eq(:payload) # FORGE panes start on :payload
        # The OPTIONS badge resolves to a concrete format (FORGE can't mint under `auto`)…
        screen_has?(render(ctl), " flask ").should be_true
        ctl.toggle_mode
        # …but the pinned format is untouched, so a later paste of another framework's cookie
        # still auto-detects instead of being decoded under a format FORGE silently pinned.
        screen_has?(render(ctl), " auto ").should be_true
      end
    end

    # The FORGE payload is an always-typing `TextArea` whose band `pane_copy_text` takes,
    # and the predicate a drag's release consults answered false for it — so Drag release =
    # `select + copy` did nothing there, silently. Same defect and same fix as the JWT tab's
    # HEADER / PAYLOAD (jwt_copy_selection_spec).
    it "reports the FORGE payload's band, which is what its copy reads" do
      with_cookie_controller do |ctl|
        ctl.session_from_text(FLASK)
        ctl.toggle_mode # → FORGE, pane :payload
        s = ctl.@sessions[ctl.@idx]
        s.pane.should eq(:payload)
        type(ctl, %({"admin":true}))
        ctl.selection_active?.should be_false
        3.times { ctl.handle_body_key(key(Termisu::Input::Key::Left, :shift)) }
        band = s.payload.selection_text
        band.should_not be_nil
        ctl.selection_active?.should be_true
        ctl.pane_copy_text.should eq(band)
      end
    end

    it "re-signs an edited payload into a cookie that verifies under the same secret" do
      with_cookie_controller do |ctl|
        ctl.session_from_text(FLASK)
        ctl.toggle_mode # → FORGE, format flask, pane :payload
        type(ctl, %({"admin":true}))
        ctl.focus_last       # FORGE panes end on :output; step back to :secret
        ctl.pane_advance(-1) # :output → :secret
        type(ctl, SECRET)
        # Read the forged cookie straight from the controller's copy path and verify it: an
        # edited payload re-signed under a known secret must produce a cookie the engine accepts.
        forged = forge_output(ctl)
        forged.should_not be_empty
        Gori::Cookie.verify(forged, SECRET, "flask").should be_true
      end
    end
  end

  describe "format cycling" do
    it "steps auto → flask → rack → django in the DECODE lens" do
      with_cookie_controller do |ctl|
        ctl.session_from_text(FLASK)
        screen_has?(render(ctl), " auto ").should be_true
        ctl.cycle_format
        screen_has?(render(ctl), " flask ").should be_true
        ctl.cycle_format
        screen_has?(render(ctl), " rack ").should be_true
        ctl.cycle_format
        screen_has?(render(ctl), " django ").should be_true
      end
    end
  end

  # A Django `sessionid` cookie — the tab's headline "crack the key, forge an admin session"
  # target — signs under SESSION_SALT, not the generic `django.core.signing` default. A blank
  # salt field silently uses the wrong salt, so the correct secret reads as ✗ bad key. The salt
  # badge flips the field to the session-backend salt in one action, and threads consistently
  # through verify AND forge.
  describe "Django salt preset" do
    it "flips a session cookie from bad key to verified with one salt toggle" do
      sess = Gori::Cookie::Django.forge(%({"_auth_user_id":"1"}), SECRET, 1785656674_i64,
        salt: Gori::Cookie::Django::SESSION_SALT)
      with_cookie_controller do |ctl|
        ctl.session_from_text(sess)
        # The salt badge is visible even while the format pin stays `auto` (resolved = django).
        screen_has?(render(ctl), "salt signing").should be_true
        ctl.focus_last # :secret
        type(ctl, SECRET)
        screen_has?(render(ctl), "NO MATCH").should be_true # blank/default salt = wrong salt
        ctl.cycle_salt_preset                               # → session salt
        b = render(ctl)
        screen_has?(b, "salt session").should be_true
        screen_has?(b, "VERIFIED").should be_true # the correct secret now verifies
      end
    end

    it "threads the session salt through the forged cookie" do
      with_cookie_controller do |ctl|
        ctl.session_from_text(Gori::Cookie::Django.forge(%({"x":1}), SECRET, 1_i64,
          salt: Gori::Cookie::Django::SESSION_SALT))
        ctl.cycle_format; ctl.cycle_format; ctl.cycle_format # pin django
        ctl.cycle_salt_preset                                # session salt
        ctl.toggle_mode                                      # → FORGE
        type(ctl, %({"_auth_user_id":"1","admin":true}))
        ctl.focus_first; ctl.pane_advance(1); ctl.pane_advance(1) # :secret
        type(ctl, SECRET)
        ctl.focus_last # :output
        cookie = ctl.pane_copy_text
        Gori::Cookie.verify(cookie, SECRET, "django",
          salt: Gori::Cookie::Django::SESSION_SALT).should be_true
        Gori::Cookie.verify(cookie, SECRET, "django").should be_false # not the generic salt
      end
    end

    it "is a no-op for non-Django formats" do
      with_cookie_controller do |ctl, host|
        ctl.session_from_text(FLASK)
        ctl.cycle_salt_preset
        (host.statuses.last? || "").should contain("Django-only")
      end
    end
  end

  # The other half of the Django trap: older apps sign with SHA-1, but the tab defaults to
  # SHA-256, so the correct secret would read as ✗ bad key. Unlike the salt (undetectable), the
  # algorithm is unambiguous from the signature length — 20 raw bytes (sha1) vs 32 (sha256) — so
  # the tab infers it until the operator pins one by cycling.
  describe "Django algorithm auto-detection" do
    it "verifies a SHA-1 session cookie with no manual algorithm toggle" do
      sess = Gori::Cookie::Django.forge(%({"_auth_user_id":"1"}), SECRET, 1785656674_i64,
        salt: Gori::Cookie::Django::SESSION_SALT, algorithm: "sha1")
      with_cookie_controller do |ctl|
        ctl.session_from_text(sess)
        ctl.cycle_salt_preset # session salt (the salt half still needs its toggle)
        ctl.focus_last        # :secret
        type(ctl, SECRET)
        b = render(ctl)
        screen_has?(b, "algo sha1").should be_true # inferred from the 27-char signature
        screen_has?(b, "VERIFIED").should be_true  # the correct secret verifies, no algo toggle
      end
    end

    it "lets an explicit algorithm cycle pin the choice over detection" do
      sess = Gori::Cookie::Django.forge(%({"_auth_user_id":"1"}), SECRET, 1785656674_i64,
        salt: Gori::Cookie::Django::SESSION_SALT, algorithm: "sha1")
      with_cookie_controller do |ctl|
        ctl.session_from_text(sess)
        ctl.cycle_salt_preset
        ctl.focus_last # :secret
        type(ctl, SECRET)
        ctl.cycle_algorithm # from the detected sha1 → pin sha256
        b = render(ctl)
        screen_has?(b, "algo sha256").should be_true
        screen_has?(b, "NO MATCH").should be_true # the pinned algo now mismatches the sha1 cookie
      end
    end

    it "forges under the algorithm detected from the loaded cookie" do
      sess = Gori::Cookie::Django.forge(%({"a":1}), SECRET, 1_i64,
        salt: Gori::Cookie::Django::SESSION_SALT, algorithm: "sha1")
      with_cookie_controller do |ctl|
        ctl.session_from_text(sess)
        ctl.cycle_salt_preset                                     # session salt
        ctl.load_decoded                                          # → FORGE, pins format django, INPUT retained for detection
        ctl.focus_first; ctl.pane_advance(1); ctl.pane_advance(1) # :secret
        type(ctl, SECRET)
        cookie = forge_output(ctl)
        Gori::Cookie.verify(cookie, SECRET, "django",
          salt: Gori::Cookie::Django::SESSION_SALT, algorithm: "sha1").should be_true
        Gori::Cookie.verify(cookie, SECRET, "django",
          salt: Gori::Cookie::Django::SESSION_SALT, algorithm: "sha256").should be_false
      end
    end
  end

  describe "loading a payload with a number past Int64 (#1200)" do
    it "seeds FORGE with the payload's digits, and re-forges them intact" do
      sess = Gori::Cookie::Flask.forge(%({"uid":18446744073709551615,"role":"user"}), SECRET, 1785656674_i64)
      with_cookie_controller do |ctl|
        ctl.session_from_text(sess)
        ctl.load_decoded
        ctl.focus_first; ctl.pane_advance(1); ctl.pane_advance(1) # :secret
        type(ctl, SECRET)
        cookie = forge_output(ctl)
        Gori::Cookie.verify(cookie, SECRET, "flask").should be_true
        Gori::Cookie.decode_json(cookie, "flask").should contain(%("uid":18446744073709551615))
      end
    end
  end

  # An 80-column status row leaves the hint about 57 cells beside the companion chip. These
  # strips named `space cmds` mid-line or not at all, so `Chrome.fit_hints` cut `esc sub-tabs`.
  describe "footer on an 80-column row" do
    it "keeps a command menu and the way out on every pane of both lenses" do
      with_cookie_controller do |ctl|
        ctl.session_from_text(FLASK)
        4.times do |round|
          3.times { ctl.cycle_format } if round == 2 # pin django: its OPTIONS strip is the longest
          ctl.focus_first
          loop do
            hint = ctl.footer_text(57)
            hint.should match(/(Space:Menu|(?:Ctrl\+P|\^P):Palette) +Esc:Strip$/), hint
            break unless ctl.pane_advance(1)
          end
          ctl.toggle_mode
        end
      end
    end
  end

  describe "session lifecycle" do
    it "opens and closes sub-tab sessions, keeping at least one" do
      with_cookie_controller do |ctl|
        ctl.subtab_labels.size.should eq(1)
        ctl.new_session
        ctl.subtab_labels.size.should eq(2)
        ctl.close_session
        ctl.subtab_labels.size.should eq(1)
        ctl.close_session # never drops below one
        ctl.subtab_labels.size.should eq(1)
      end
    end
  end
end

# Read the forged OUTPUT cookie out of the controller without touching the clipboard: move focus
# to the OUTPUT pane and ask the unified copy for that pane's text.
private def forge_output(ctl : CookieController) : String
  ctl.focus_last # FORGE → :output
  ctl.pane_copy_text
end
