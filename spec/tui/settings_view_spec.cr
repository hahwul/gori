require "../support/settings"
require "../../src/gori/tui/settings_view"
require "../support/memory_backend"
require "file_utils"

include Gori::Tui

# Replace the focused TEXT field's contents with `s`: clear it to empty (backspace runs
# from the caret, which sits at end after a move_field/set_field), then type each char.
private def set_text(v : SettingsView, s : String) : Nil
  60.times { v.backspace }
  s.each_char { |c| v.insert(c) }
end

# SettingsView.reset_to_defaults reverts the working copy of the ACTIVE section to the
# factory Settings::DEFAULT_* values. Like every other edit in the editor it touches the
# working copy only — it lands in the live Settings on save (↵), not on the keypress.
describe SettingsView do
  it "reverts the THEME section to the default theme" do
    prev = Gori::Settings.theme
    begin
      Gori::Settings.theme = "goriday" # a non-default built-in
      v = SettingsView.new
      v.reload(:theme)
      v.theme_value.should eq(Theme.canonical("goriday")) # working copy mirrors live config
      v.reset_to_defaults
      v.theme_value.should eq(Theme.canonical(Gori::Settings::DEFAULT_THEME))
    ensure
      Gori::Settings.theme = prev
    end
  end

  it "reverts the NETWORK section to the default bind/upstream on save" do
    dir = File.tempname("gori-settings-reset")
    Dir.mkdir_p(dir)
    prev_home = ENV["GORI_HOME"]?
    prev = {Gori::Settings.bind_host, Gori::Settings.bind_port, Gori::Settings.upstream_proxy}
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.bind_host = "0.0.0.0"
      Gori::Settings.bind_port = 9999
      Gori::Settings.upstream_proxy = "proxy.local:3128"
      v = SettingsView.new
      v.reload(:network)
      v.reset_to_defaults
      v.save # applies the (reset) working copy back to the live Settings + persists
      Gori::Settings.bind_host.should eq(Gori::Settings::DEFAULT_BIND_HOST)
      Gori::Settings.bind_port.should eq(Gori::Settings::DEFAULT_BIND_PORT)
      Gori::Settings.upstream_proxy.should eq(Gori::Settings::DEFAULT_UPSTREAM_PROXY)
    ensure
      prev_home ? (ENV["GORI_HOME"] = prev_home) : ENV.delete("GORI_HOME")
      Gori::Settings.bind_host, Gori::Settings.bind_port, Gori::Settings.upstream_proxy = prev
      FileUtils.rm_rf(dir)
    end
  end

  it "edits split proxy fields with smart defaults and preserves custom ports" do
    dir = File.tempname("gori-settings-proxy-fields")
    Dir.mkdir_p(dir)
    prev_home = ENV["GORI_HOME"]?
    prev = Gori::Settings.upstream_proxy
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.upstream_proxy = "http://proxy.local:8080"
      v = SettingsView.new
      v.reload(:network)
      2.times { v.move_field(1) } # Upstream proxy: HTTP
      v.toggle_or_move(1)         # HTTP+TLS, automatic 8080 → 443
      v.save
      # The cycle reaches the TLS-to-proxy kind from HTTP, which is where an operator looking
      # for it will land — and the port follows the KIND (443, not the plaintext 8080).
      Gori::Settings.upstream_proxy.should eq("http+tls://proxy.local:443")

      v.reload(:network)
      2.times { v.move_field(1) }
      v.toggle_or_move(1) # SOCKS5, automatic 443 → 1080
      v.save
      Gori::Settings.upstream_proxy.should eq("socks5://proxy.local:1080")

      v.reload(:network)
      4.times { v.move_field(1) } # Proxy port
      set_text(v, "9051")
      2.times { v.move_field(-1) } # Upstream proxy
      v.toggle_or_move(1)          # SOCKS5H; custom port survives
      v.save
      Gori::Settings.upstream_proxy.should eq("socks5h://proxy.local:9051")

      v.reload(:network)
      2.times { v.move_field(1) }
      v.toggle_or_move(1) # SOCKS5H → None
      v.save
      Gori::Settings.upstream_proxy.should eq("")
    ensure
      prev_home ? (ENV["GORI_HOME"] = prev_home) : ENV.delete("GORI_HOME")
      Gori::Settings.upstream_proxy = prev
      FileUtils.rm_rf(dir)
    end
  end

  it "shows and preserves an invalid raw proxy declaration until it is repaired" do
    prev = Gori::Settings.upstream_proxy
    begin
      Gori::Settings.upstream_proxy = "socks4://bad.test:1080"
      v = SettingsView.new
      v.reload(:network)
      b = MemoryBackend.new(120, 30)
      v.render(Screen.new(b), Rect.new(0, 0, 120, 30))
      b.contains?("Invalid · socks4://bad.test:1080").should be_true

      v.move_field(1) # edit only Bind Port
      set_text(v, "9090")
      v.save.should contain("unsupported upstream proxy scheme")
      Gori::Settings.upstream_proxy.should eq("socks4://bad.test:1080")
    ensure
      Gori::Settings.upstream_proxy = prev
    end
  end

  it "shows a non-string proxy declaration and refuses to save it away" do
    dir = File.tempname("gori-settings-proxy-nonstring")
    Dir.mkdir_p(dir)
    prev_home = ENV["GORI_HOME"]?
    begin
      ENV["GORI_HOME"] = dir
      File.write(Gori::Settings.path, %({"network":{"upstream_proxy":8080}}))
      Gori::Settings.load
      v = SettingsView.new
      v.reload(:network)
      b = MemoryBackend.new(120, 30)
      v.render(Screen.new(b), Rect.new(0, 0, 120, 30))
      b.contains?("Invalid · 8080").should be_true

      v.move_field(1) # edit only Bind Port
      set_text(v, "9090")
      v.save.should contain("must be a string")
      Gori::Settings.upstream_route("origin.test").invalid?.should be_true
    ensure
      prev_home ? (ENV["GORI_HOME"] = prev_home) : ENV.delete("GORI_HOME")
      Gori::Settings.upstream_proxy = ""
      FileUtils.rm_rf(dir)
    end
  end

  it "toggles Verify upstream TLS off, then resets it to the default on save" do
    dir = File.tempname("gori-settings-verify")
    Dir.mkdir_p(dir)
    prev_home = ENV["GORI_HOME"]?
    prev = Gori::Settings.verify_upstream?
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.verify_upstream = true
      v = SettingsView.new
      v.reload(:network)
      # Located by LABEL, not a walk count: this row has already moved once (the proxy-leg TLS
      # rows were inserted above it) and a number here re-breaks on the next insert.
      SettingsView::NETWORK_FIELDS.index! { |f| f.label == "Verify upstream TLS" }
        .times { v.move_field(1) }
      v.toggle_or_move(-1) # flip the bool off
      v.save               # persists the working copy back to the live Settings
      Gori::Settings.verify_upstream?.should be_false

      v.reset_to_defaults
      v.save
      Gori::Settings.verify_upstream?.should eq(Gori::Settings::DEFAULT_VERIFY_UPSTREAM)
    ensure
      prev_home ? (ENV["GORI_HOME"] = prev_home) : ENV.delete("GORI_HOME")
      Gori::Settings.verify_upstream = prev
      FileUtils.rm_rf(dir)
    end
  end

  it "toggles Info page on direct access off, then resets it on save; opener still intact" do
    dir = File.tempname("gori-settings-landing")
    Dir.mkdir_p(dir)
    prev_home = ENV["GORI_HOME"]?
    prev = Gori::Settings.serve_landing?
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.serve_landing = true
      v = SettingsView.new
      v.reload(:network)
      SettingsView::NETWORK_FIELDS.index! { |f| f.label.starts_with?("Info page") }
        .times { v.move_field(1) }
      v.toggle_or_move(-1) # flip the Info-page bool off
      v.save
      Gori::Settings.serve_landing?.should be_false

      v.reset_to_defaults
      v.save
      Gori::Settings.serve_landing?.should eq(Gori::Settings::DEFAULT_SERVE_LANDING)

      # The Host-overrides opener must still be the focusable action row after the
      # inserted field (index shift didn't misalign fields/values). Walked by field COUNT,
      # not a pinned index: it is the LAST network row, and hard-coding the number just
      # breaks this on the next inserted field without telling us anything new.
      v.reload(:network)
      (SettingsView::NETWORK_FIELDS.size - 1).times { v.move_field(1) }
      v.focused_opener.should eq(:hosts)
    ensure
      prev_home ? (ENV["GORI_HOME"] = prev_home) : ENV.delete("GORI_HOME")
      Gori::Settings.serve_landing = prev
      FileUtils.rm_rf(dir)
    end
  end

  # Stripping h3 Alt-Svc is OFF by default and global-only, so this row is the only place an
  # operator turns it on — and it sits between two rows that are NOT bools (the HTTP/2 cycle
  # above it, the passthrough text field below), so a misaligned insert would land the toggle
  # on one of those instead of failing loudly. Located by LABEL, like the passthrough and
  # rule-table examples below: a walk count re-breaks on the next inserted field.
  it "toggles Strip HTTP/3 Alt-Svc on, then resets it to the default on save" do
    dir = File.tempname("gori-settings-altsvc")
    Dir.mkdir_p(dir)
    prev_home = ENV["GORI_HOME"]?
    prev = Gori::Settings.strip_alt_svc?
    row = SettingsView::NETWORK_FIELDS.index! { |f| f.label == "Strip HTTP/3 Alt-Svc" }
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.strip_alt_svc = false
      v = SettingsView.new
      v.reload(:network)
      row.times { v.move_field(1) }
      v.toggle_or_move(-1) # flip the bool on
      v.save               # persists the working copy back to the live Settings
      Gori::Settings.strip_alt_svc?.should be_true

      v.reset_to_defaults
      v.save
      Gori::Settings.strip_alt_svc?.should eq(Gori::Settings::DEFAULT_STRIP_ALT_SVC)
    ensure
      prev_home ? (ENV["GORI_HOME"] = prev_home) : ENV.delete("GORI_HOME")
      Gori::Settings.strip_alt_svc = prev
      FileUtils.rm_rf(dir)
    end
  end

  # The same shape for its neighbour (#1896), which sits between the Alt-Svc bool and the
  # passthrough text field: a misaligned index would flip one or mangle the other.
  it "toggles Strip HTTP/2 ext. CONNECT on, then resets it to the default on save" do
    dir = File.tempname("gori-settings-extconnect")
    Dir.mkdir_p(dir)
    prev_home = ENV["GORI_HOME"]?
    prev = Gori::Settings.strip_extended_connect?
    prev_alt = Gori::Settings.strip_alt_svc?
    row = SettingsView::NETWORK_FIELDS.index! { |f| f.label == "Strip HTTP/2 ext. CONNECT" }
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.strip_extended_connect = false
      Gori::Settings.strip_alt_svc = false
      v = SettingsView.new
      v.reload(:network)
      row.times { v.move_field(1) }
      v.toggle_or_move(-1)
      v.save
      Gori::Settings.strip_extended_connect?.should be_true
      Gori::Settings.strip_alt_svc?.should be_false

      v.reset_to_defaults
      v.save
      Gori::Settings.strip_extended_connect?.should eq(Gori::Settings::DEFAULT_STRIP_EXTENDED_CONNECT)
    ensure
      prev_home ? (ENV["GORI_HOME"] = prev_home) : ENV.delete("GORI_HOME")
      Gori::Settings.strip_extended_connect = prev
      Gori::Settings.strip_alt_svc = prev_alt
      FileUtils.rm_rf(dir)
    end
  end

  it "steps through the hosts Probe works on at once, keeps a number of the operator's own, and resets it" do
    dir = File.tempname("gori-settings-probehosts")
    Dir.mkdir_p(dir)
    prev_home = ENV["GORI_HOME"]?
    prev = Gori::Settings.probe_concurrency
    row = SettingsView::NETWORK_FIELDS.index! { |f| f.label == "Probe hosts at once" }
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.probe_concurrency = 4
      v = SettingsView.new
      v.reload(:network)
      row.times { v.move_field(1) }
      v.toggle_or_move(1)
      v.save
      Gori::Settings.probe_concurrency.should eq(8)

      Gori::Settings.probe_concurrency = 6 # from settings.json: not one of the steps
      v.reload(:network)
      v.save
      Gori::Settings.probe_concurrency.should eq(6)

      v.reset_to_defaults
      v.save
      Gori::Settings.probe_concurrency.should eq(Gori::Settings::DEFAULT_PROBE_CONCURRENCY)
    ensure
      prev_home ? (ENV["GORI_HOME"] = prev_home) : ENV.delete("GORI_HOME")
      Gori::Settings.probe_concurrency = prev
      FileUtils.rm_rf(dir)
    end
  end

  # The same for the row after it (#1898), which shifted the passthrough field down by one.
  it "toggles Strip dictionary offer on, then resets it to the default on save" do
    dir = File.tempname("gori-settings-dictionary")
    Dir.mkdir_p(dir)
    prev_home = ENV["GORI_HOME"]?
    prev = Gori::Settings.strip_available_dictionary?
    prev_ext = Gori::Settings.strip_extended_connect?
    prev_pass = Gori::Settings.tls_passthrough
    row = SettingsView::NETWORK_FIELDS.index! { |f| f.label == "Strip dictionary offer" }
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.strip_available_dictionary = false
      Gori::Settings.strip_extended_connect = false
      Gori::Settings.tls_passthrough = ["pinned.test"]
      v = SettingsView.new
      v.reload(:network)
      row.times { v.move_field(1) }
      v.toggle_or_move(-1)
      v.save
      Gori::Settings.strip_available_dictionary?.should be_true
      Gori::Settings.strip_extended_connect?.should be_false
      Gori::Settings.tls_passthrough.should eq(["pinned.test"])

      v.reset_to_defaults
      v.save
      Gori::Settings.strip_available_dictionary?.should eq(Gori::Settings::DEFAULT_STRIP_AVAILABLE_DICTIONARY)
    ensure
      prev_home ? (ENV["GORI_HOME"] = prev_home) : ENV.delete("GORI_HOME")
      Gori::Settings.strip_available_dictionary = prev
      Gori::Settings.strip_extended_connect = prev_ext
      Gori::Settings.tls_passthrough = prev_pass
      FileUtils.rm_rf(dir)
    end
  end

  # A save can shorten the value under the caret (`editor` is stripped); the next ⌫ must
  # clamp first rather than slice `v[0, -1]` and raise.
  it "survives a backspace after a save shortened the focused value" do
    dir = File.tempname("gori-settings-bs")
    Dir.mkdir_p(dir)
    prev_home = ENV["GORI_HOME"]?
    prev = Gori::Settings.editor
    begin
      ENV["GORI_HOME"] = dir
      v = SettingsView.new
      v.reload(:editor)
      set_text(v, "   ")
      v.save
      v.backspace
      v.insert('x')
      v.save
      Gori::Settings.editor.should eq("x")
    ensure
      prev_home ? (ENV["GORI_HOME"] = prev_home) : ENV.delete("GORI_HOME")
      Gori::Settings.editor = prev
      FileUtils.rm_rf(dir)
    end
  end

  it "reverts the EDITOR section toggles to their defaults on save" do
    dir = File.tempname("gori-settings-reset-ed")
    Dir.mkdir_p(dir)
    prev_home = ENV["GORI_HOME"]?
    prev = {Gori::Settings.editor, Gori::Settings.editor_markdown, Gori::Settings.mouse, Gori::Settings.pretty_bodies_default, Gori::Settings.command_modifier}
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.editor = "code --wait"
      Gori::Settings.editor_markdown = false
      Gori::Settings.mouse = false
      Gori::Settings.pretty_bodies_default = false
      Gori::Settings.command_modifier = "alt"
      v = SettingsView.new
      v.reload(:editor)
      v.reset_to_defaults
      v.save
      Gori::Settings.editor.should eq(Gori::Settings::DEFAULT_EDITOR)
      Gori::Settings.editor_markdown.should eq(Gori::Settings::DEFAULT_EDITOR_MARKDOWN)
      Gori::Settings.pretty_bodies_default.should eq(Gori::Settings::DEFAULT_PRETTY_BODIES)
      # The modifier lives in the KEYS section and the pointer toggle in MOUSE — resetting
      # EDITOR must not touch either. `mouse` is the sharper of the two: it was an EDITOR row
      # until the MOUSE section took it, so a reset arm left behind would still clear it here.
      Gori::Settings.command_modifier.should eq("alt")
      Gori::Settings.mouse.should be_false
    ensure
      prev_home ? (ENV["GORI_HOME"] = prev_home) : ENV.delete("GORI_HOME")
      Gori::Settings.editor, Gori::Settings.editor_markdown, Gori::Settings.mouse, Gori::Settings.pretty_bodies_default, Gori::Settings.command_modifier = prev
      FileUtils.rm_rf(dir)
    end
  end

  # The MOUSE section: the pointer toggle plus the drag-release mode. Both halves are walked
  # through the real view (reload → edit → save → reload) rather than poked at Settings, since
  # the row INDEXES are what the save arm addresses and a silent shift is the failure mode.
  it "saves and resets the MOUSE section (pointer toggle + drag release)" do
    dir = File.tempname("gori-settings-mouse-view")
    Dir.mkdir_p(dir)
    prev_home = ENV["GORI_HOME"]?
    prev = {Gori::Settings.mouse, Gori::Settings.mouse_drag, Gori::Settings.editor}
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.mouse = true
      Gori::Settings.mouse_drag = "select"
      Gori::Settings.editor = "code --wait"
      v = SettingsView.new
      v.reload(:mouse)

      v.section.should eq(:mouse)
      # Row 0 is the bool, row 1 the choice — the order the save arm reads them in.
      v.toggle_or_move(1) # Mouse on → off
      v.move_field(1)
      v.toggle_or_move(1) # select only → select + copy
      v.save
      Gori::Settings.mouse.should be_false
      Gori::Settings.mouse_drag.should eq("copy")
      Gori::Settings.mouse_drag_copy?.should be_true

      v.reset_to_defaults
      v.save
      Gori::Settings.mouse.should eq(Gori::Settings::DEFAULT_MOUSE)
      Gori::Settings.mouse_drag.should eq(Gori::Settings::DEFAULT_MOUSE_DRAG)
      Gori::Settings.mouse_drag_copy?.should be_false
      # The external editor lives in EDITOR — the section that used to hold the Mouse row.
      Gori::Settings.editor.should eq("code --wait")
    ensure
      prev_home ? (ENV["GORI_HOME"] = prev_home) : ENV.delete("GORI_HOME")
      Gori::Settings.mouse, Gori::Settings.mouse_drag, Gori::Settings.editor = prev
      FileUtils.rm_rf(dir)
    end
  end

  # Walks the KEYS section the way the modal does, proving the ←/→ cycle reaches
  # Settings.command_modifier and that reset lands on the documented default.
  it "saves and resets the KEYS section (command modifier)" do
    dir = File.tempname("gori-settings-cmdmod-view")
    Dir.mkdir_p(dir)
    prev_home = ENV["GORI_HOME"]?
    prev = {Gori::Settings.editor, Gori::Settings.command_modifier}
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.editor = "vim"
      Gori::Settings.command_modifier = "ctrl"
      v = SettingsView.new
      v.reload(:keys)
      v.section.should eq(:keys)
      v.toggle_or_move(1) # Ctrl → Option (⌥)
      v.save
      Gori::Settings.command_modifier.should eq("alt")
      Gori::Settings.editor.should eq("vim") # a sibling section is untouched

      v.toggle_or_move(-1) # cycles back — the choice list wraps both ways
      v.save
      Gori::Settings.command_modifier.should eq("ctrl")

      Gori::Settings.command_modifier = "alt"
      v.reload(:keys)
      v.reset_to_defaults
      v.save
      Gori::Settings.command_modifier.should eq(Gori::Settings::DEFAULT_COMMAND_MODIFIER)
    ensure
      prev_home ? (ENV["GORI_HOME"] = prev_home) : ENV.delete("GORI_HOME")
      Gori::Settings.editor, Gori::Settings.command_modifier = prev
      FileUtils.rm_rf(dir)
    end
  end

  it "saves and resets the extended NETWORK section (dial timeouts + capture limit)" do
    dir = File.tempname("gori-settings-net-view")
    Dir.mkdir_p(dir)
    prev_home = ENV["GORI_HOME"]?
    prev = {
      Gori::Settings.bind_host, Gori::Settings.bind_port, Gori::Settings.upstream_proxy,
      Gori::Settings.connect_timeout_secs, Gori::Settings.io_timeout_secs, Gori::Settings.capture_max_mib,
    }
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.connect_timeout_secs = 30
      Gori::Settings.io_timeout_secs = 30
      Gori::Settings.capture_max_mib = 2
      v = SettingsView.new
      v.reload(:network)
      # Bind IP → … → Connect timeout. By label: three text rows in a row, and the first of
      # them has moved twice as fields were inserted above it.
      SettingsView::NETWORK_FIELDS.index! { |f| f.label == "Connect timeout (s)" }
        .times { v.move_field(1) }
      set_text(v, "5")
      v.move_field(1) # → Idle timeout (text)
      set_text(v, "7")
      v.move_field(1) # → Capture body limit (text)
      set_text(v, "9")
      v.save
      Gori::Settings.connect_timeout_secs.should eq(5)
      Gori::Settings.io_timeout_secs.should eq(7)
      Gori::Settings.capture_max_mib.should eq(9)

      # The Host-overrides opener is still the focusable action row after the inserted
      # fields — walked by field count (see the note in the Info-page example).
      v.reload(:network)
      (SettingsView::NETWORK_FIELDS.size - 1).times { v.move_field(1) }
      v.focused_opener.should eq(:hosts)

      v.reset_to_defaults
      v.save
      Gori::Settings.connect_timeout_secs.should eq(Gori::Settings::DEFAULT_CONNECT_TIMEOUT_SECS)
      Gori::Settings.io_timeout_secs.should eq(Gori::Settings::DEFAULT_IO_TIMEOUT_SECS)
      Gori::Settings.capture_max_mib.should eq(Gori::Settings::DEFAULT_CAPTURE_MAX_MIB)
    ensure
      prev_home ? (ENV["GORI_HOME"] = prev_home) : ENV.delete("GORI_HOME")
      Gori::Settings.bind_host, Gori::Settings.bind_port, Gori::Settings.upstream_proxy, Gori::Settings.connect_timeout_secs, Gori::Settings.io_timeout_secs, Gori::Settings.capture_max_mib = prev
      FileUtils.rm_rf(dir)
    end
  end

  # The TLS-passthrough row is a comma-separated list rendered into one text field, so the
  # round trip (Array → line → edit → Array) is the part that can silently mangle the setting.
  it "saves the TLS passthrough list from its comma-separated field, and refuses a bad entry" do
    dir = File.tempname("gori-settings-passthrough-view")
    Dir.mkdir_p(dir)
    prev_home = ENV["GORI_HOME"]?
    prev = Gori::Settings.tls_passthrough
    passthrough_row = SettingsView::NETWORK_FIELDS.index! { |f| f.label == "TLS passthrough" }
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.tls_passthrough = [] of String
      v = SettingsView.new
      v.reload(:network)
      passthrough_row.times { v.move_field(1) }
      set_text(v, "updates.acme.test, *.push.acme.test")
      v.save
      Gori::Settings.tls_passthrough.should eq(["updates.acme.test", "*.push.acme.test"])
      Gori::Settings.tls_passthrough?("api.updates.acme.test").should be_true

      # Re-open and save again without touching the row. This is the Array → line → Array
      # round trip: if the row rendered the list wrongly, the untouched re-save would corrupt it.
      v.reload(:network)
      v.save
      Gori::Settings.tls_passthrough.should eq(["updates.acme.test", "*.push.acme.test"])

      # A host-only pattern can't carry a port; rejecting it at save keeps the live value intact
      # rather than storing something that would match nothing.
      passthrough_row.times { v.move_field(1) }
      set_text(v, "acme.test:443")
      v.save.should contain("without a :port")
      Gori::Settings.tls_passthrough.should eq(["updates.acme.test", "*.push.acme.test"])

      v.reload(:network)
      v.reset_to_defaults
      v.save
      Gori::Settings.tls_passthrough.should eq(Gori::Settings::DEFAULT_TLS_PASSTHROUGH)
    ensure
      prev_home ? (ENV["GORI_HOME"] = prev_home) : ENV.delete("GORI_HOME")
      Gori::Settings.tls_passthrough = prev
      FileUtils.rm_rf(dir)
    end
  end

  # A display row exists so a table that lives only in settings.json is still discoverable from
  # the UI. It must show the live count AND refuse every edit — a row that looked editable but
  # silently discarded typing would be worse than no row.
  it "shows a live count for the rule tables and refuses to be edited" do
    dir = File.tempname("gori-settings-rulerows")
    Dir.mkdir_p(dir)
    prev_home = ENV["GORI_HOME"]?
    prev = Gori::Settings.upstream_rules
    row = SettingsView::NETWORK_FIELDS.index! { |f| f.label == "Upstream rules" }
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.upstream_rules = [] of Gori::Settings::UpstreamRule
      v = SettingsView.new
      v.reload(:network)
      row.times { v.move_field(1) }

      # Typing and backspace are both swallowed: the row is not a text field.
      v.insert('x')
      v.backspace
      v.save.should_not contain("invalid")
      Gori::Settings.upstream_rules.should be_empty # nothing was parsed out of the row

      Gori::Settings.upstream_rules = [Gori::Settings::UpstreamRule.new("*", "http", "p.test:1")]
      v.reload(:network)
      SettingsView::NETWORK_FIELDS[row].readonly.should be_true

      # Forward-delete is the third edit verb, and the one that used to be missing the guard.
      # ← on a non-bool/non-choice row falls through to move_cursor, which pulls the caret off
      # end-of-line and so defeats delete's only other brake (`cursor >= size`) — Del then ate a
      # character out of the live "1 rule" summary and flipped `dirty?`, which paints a spurious
      # "● unsaved" on the Network subheader and blocks the first esc for an edit nobody made.
      row.times { v.move_field(1) }
      v.toggle_or_move(-1)
      v.delete
      v.dirty?.should be_false
    ensure
      prev_home ? (ENV["GORI_HOME"] = prev_home) : ENV.delete("GORI_HOME")
      Gori::Settings.upstream_rules = prev
      FileUtils.rm_rf(dir)
    end
  end

  # Display is the TUI's merge of the settings.json `layout` and `display` sections: 15 fields
  # under three subheaders, which focus never lands on, persisted to the same two keys as before.
  it "saves and resets the merged DISPLAY section (15 fields, 3 headers, both settings.json keys)" do
    dir = File.tempname("gori-settings-display-view")
    Dir.mkdir_p(dir)
    prev_home = ENV["GORI_HOME"]?
    prev = {
      Gori::Settings.history_list_order, Gori::Settings.history_time_format,
      Gori::Settings.history_preview, Gori::Settings.probe_preview, Gori::Settings.issues_preview,
      Gori::Settings.sitemap_expand_depth, Gori::Settings.default_detail_pane,
      Gori::Settings.show_gutter, Gori::Settings.wrap_lines?, Gori::Settings.preview_body_kib,
      Gori::Settings.tab_numbers?, Gori::Settings.tab_slots?,
      Gori::Settings.resource_meter?, Gori::Settings.terminal_title, Gori::Settings.picker_wallpaper,
    }
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.history_list_order = "newest"
      Gori::Settings.history_time_format = "absolute"
      Gori::Settings.history_preview = false
      Gori::Settings.probe_preview = false
      Gori::Settings.issues_preview = false
      Gori::Settings.sitemap_expand_depth = -1
      Gori::Settings.default_detail_pane = "request"
      Gori::Settings.show_gutter = true
      Gori::Settings.wrap_lines = true
      Gori::Settings.preview_body_kib = 64
      Gori::Settings.tab_numbers = false
      Gori::Settings.tab_slots = false
      Gori::Settings.resource_meter = true
      Gori::Settings.terminal_title = "project"
      Gori::Settings.picker_wallpaper = "stars"

      fields = SettingsView::SECTIONS[:display]
      fields.count(&.header).should eq(3)
      fields.count { |f| !f.header }.should eq(15)
      fields.select(&.header).map(&.label).should eq(["lists", "message panes", "window"])
      SettingsView::SECTIONS.has_key?(:layout).should be_false

      v = SettingsView.new
      v.reload(:display)
      v.section.should eq(:display)
      backend = MemoryBackend.new(120, 40)
      v.render(Screen.new(backend), Rect.new(0, 0, 120, 40))
      backend.contains?("─ lists ─").should be_true
      backend.contains?("─ message panes ─").should be_true
      backend.contains?("─ window ─").should be_true
      backend.contains?("Probe finding preview").should be_true

      # Focus starts on the first field (not the `lists` header), and every move_field below
      # steps over a header: 14 moves visit exactly the 15 fields.
      v.toggle_or_move(1) # history list order: newest → oldest (choice)
      v.move_field(1)
      v.toggle_or_move(1) # history list time: absolute → relative (choice)
      v.move_field(1)
      v.toggle_or_move(1) # history preview on
      v.move_field(1)
      v.toggle_or_move(1) # probe preview on
      v.move_field(1)
      v.toggle_or_move(1) # issues preview on
      v.move_field(1)
      v.toggle_or_move(1) # sitemap depth: all → 0
      v.move_field(1)     # skips `message panes`
      v.toggle_or_move(1) # detail pane: request → response
      v.move_field(1)
      v.toggle_or_move(1) # line numbers off
      v.move_field(1)
      v.toggle_or_move(1) # wrap off
      v.move_field(1)
      set_text(v, "128")  # preview body limit (text)
      v.move_field(1)     # skips `window`
      v.toggle_or_move(1) # tab numbers on
      v.move_field(1)
      v.toggle_or_move(1) # tab bar slots on
      v.move_field(1)
      v.toggle_or_move(1) # resource meter off
      v.move_field(1)
      v.toggle_or_move(1) # terminal title: project + tab → tab
      v.move_field(1)
      v.toggle_or_move(1) # wallpaper: stars → gold
      v.move_field(-4)
      v.move_field(-1) # back up over `window` onto the preview limit
      set_text(v, "0")
      v.save.should contain("invalid preview body limit \"0\"")
      set_text(v, "128")
      v.save.should eq("settings saved")

      Gori::Settings.history_list_order.should eq("oldest")
      Gori::Settings.history_time_format.should eq("relative")
      Gori::Settings.history_preview.should be_true
      Gori::Settings.probe_preview.should be_true
      Gori::Settings.issues_preview.should be_true
      Gori::Settings.sitemap_expand_depth.should eq(0)
      Gori::Settings.default_detail_pane.should eq("response")
      Gori::Settings.show_gutter.should be_false
      Gori::Settings.wrap_lines?.should be_false
      Gori::Settings.preview_body_kib.should eq(128)
      Gori::Settings.tab_numbers?.should be_true
      Gori::Settings.tab_slots?.should be_true
      Gori::Settings.resource_meter?.should be_false
      Gori::Settings.terminal_title.should eq("tab")
      raw = JSON.parse(File.read(Gori::Settings.path))
      raw["layout"]["history_list_order"].as_s.should eq("oldest")
      raw["display"]["terminal_title"].as_s.should eq("tab")
      raw["display"]["picker_wallpaper"].as_s.should eq("gold")

      v.reset_to_defaults
      v.save
      Gori::Settings.history_list_order.should eq(Gori::Settings::DEFAULT_HISTORY_LIST_ORDER)
      Gori::Settings.history_time_format.should eq(Gori::Settings::DEFAULT_HISTORY_TIME_FORMAT)
      Gori::Settings.history_preview.should eq(Gori::Settings::DEFAULT_HISTORY_PREVIEW)
      Gori::Settings.probe_preview.should eq(Gori::Settings::DEFAULT_PROBE_PREVIEW)
      Gori::Settings.issues_preview.should eq(Gori::Settings::DEFAULT_ISSUES_PREVIEW)
      Gori::Settings.sitemap_expand_depth.should eq(Gori::Settings::DEFAULT_SITEMAP_EXPAND_DEPTH)
      Gori::Settings.default_detail_pane.should eq(Gori::Settings::DEFAULT_DETAIL_PANE)
      Gori::Settings.show_gutter.should eq(Gori::Settings::DEFAULT_SHOW_GUTTER)
      Gori::Settings.wrap_lines?.should eq(Gori::Settings::DEFAULT_WRAP_LINES)
      Gori::Settings.preview_body_kib.should eq(Gori::Settings::DEFAULT_PREVIEW_BODY_KIB)
      Gori::Settings.tab_numbers?.should eq(Gori::Settings::DEFAULT_TAB_NUMBERS)
      Gori::Settings.tab_slots?.should eq(Gori::Settings::DEFAULT_TAB_SLOTS)
      Gori::Settings.resource_meter?.should eq(Gori::Settings::DEFAULT_RESOURCE_METER)
      Gori::Settings.terminal_title.should eq(Gori::Settings::DEFAULT_TERMINAL_TITLE)
      Gori::Settings.picker_wallpaper.should eq("stars")
    ensure
      prev_home ? (ENV["GORI_HOME"] = prev_home) : ENV.delete("GORI_HOME")
      Gori::Settings.history_list_order, Gori::Settings.history_time_format, Gori::Settings.history_preview, Gori::Settings.probe_preview, Gori::Settings.issues_preview, Gori::Settings.sitemap_expand_depth, Gori::Settings.default_detail_pane, Gori::Settings.show_gutter, Gori::Settings.wrap_lines, Gori::Settings.preview_body_kib, Gori::Settings.tab_numbers, Gori::Settings.tab_slots, Gori::Settings.resource_meter, Gori::Settings.terminal_title, Gori::Settings.picker_wallpaper = prev
      FileUtils.rm_rf(dir)
    end
  end

  it "saves and resets the NOTIFICATIONS section (bell, toast, retention)" do
    dir = File.tempname("gori-settings-notif-view")
    Dir.mkdir_p(dir)
    prev_home = ENV["GORI_HOME"]?
    prev = {Gori::Settings.notify_bell?, Gori::Settings.notify_toast?, Gori::Settings.notify_retention}
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.notify_bell = false
      Gori::Settings.notify_toast = true
      Gori::Settings.notify_retention = 100
      v = SettingsView.new
      v.reload(:notifications)
      v.section.should eq(:notifications)
      v.toggle_or_move(1) # bell: off → on (bool)
      v.move_field(1)
      v.toggle_or_move(1) # toast: on → off (bool)
      v.move_field(1)
      set_text(v, "25") # retention (text)
      v.save
      Gori::Settings.notify_bell?.should be_true
      Gori::Settings.notify_toast?.should be_false
      Gori::Settings.notify_retention.should eq(25)

      v.reset_to_defaults
      v.save
      Gori::Settings.notify_bell?.should eq(Gori::Settings::DEFAULT_NOTIFY_BELL)
      Gori::Settings.notify_toast?.should eq(Gori::Settings::DEFAULT_NOTIFY_TOAST)
      Gori::Settings.notify_retention.should eq(Gori::Settings::DEFAULT_NOTIFY_RETENTION)
    ensure
      prev_home ? (ENV["GORI_HOME"] = prev_home) : ENV.delete("GORI_HOME")
      Gori::Settings.notify_bell, Gori::Settings.notify_toast, Gori::Settings.notify_retention = prev
      FileUtils.rm_rf(dir)
    end
  end

  it "rejects an invalid notification retention on save (Settings unchanged, error string)" do
    dir = File.tempname("gori-settings-notif-bad")
    Dir.mkdir_p(dir)
    prev_home = ENV["GORI_HOME"]?
    prev = Gori::Settings.notify_retention
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.notify_retention = 42
      v = SettingsView.new
      v.reload(:notifications)
      v.move_field(1)  # Bell → Toast
      v.move_field(1)  # → Retention (index 2, text)
      set_text(v, "0") # zero is below the min-1 floor
      msg = v.save
      msg.should start_with("settings:")            # a rejection message for the caller to toast
      Gori::Settings.notify_retention.should eq(42) # rejected value is not applied
    ensure
      prev_home ? (ENV["GORI_HOME"] = prev_home) : ENV.delete("GORI_HOME")
      Gori::Settings.notify_retention = prev
      FileUtils.rm_rf(dir)
    end
  end

  it "saves and resets the GENERAL section (clipboard, confirm quit, update check)" do
    dir = File.tempname("gori-settings-general-view")
    Dir.mkdir_p(dir)
    prev_home = ENV["GORI_HOME"]?
    prev = {Gori::Settings.clipboard_osc52?, Gori::Settings.confirm_quit?, Gori::Settings.update_check_enabled?}
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.clipboard_osc52 = true
      Gori::Settings.confirm_quit = false
      Gori::Settings.update_check_enabled = true
      v = SettingsView.new
      v.reload(:general)
      v.section.should eq(:general)
      v.toggle_or_move(1) # clipboard: on → off (bool)
      v.move_field(1)
      v.toggle_or_move(1) # confirm quit: off → on (bool)
      v.move_field(1)
      v.toggle_or_move(1) # update check: on → off (bool)
      v.save
      Gori::Settings.clipboard_osc52?.should be_false
      Gori::Settings.confirm_quit?.should be_true
      Gori::Settings.update_check_enabled?.should be_false

      v.reset_to_defaults
      v.save
      Gori::Settings.clipboard_osc52?.should eq(Gori::Settings::DEFAULT_CLIPBOARD_OSC52)
      Gori::Settings.confirm_quit?.should eq(Gori::Settings::DEFAULT_CONFIRM_QUIT)
      Gori::Settings.update_check_enabled?.should eq(Gori::Settings::DEFAULT_UPDATE_CHECK_ENABLED)
    ensure
      prev_home ? (ENV["GORI_HOME"] = prev_home) : ENV.delete("GORI_HOME")
      Gori::Settings.clipboard_osc52, Gori::Settings.confirm_quit = prev[0], prev[1]
      Gori::Settings.update_check_enabled = prev[2]
      FileUtils.rm_rf(dir)
    end
  end

  # The Upstream proxy row reads "None" for a blank scalar whether the install is direct or
  # sending everything through `$HTTPS_PROXY` — this row is where the difference shows (#1114).
  it "shows the environment proxy in effect on its own NETWORK row, never its credentials" do
    prev = {ENV["HTTPS_PROXY"]?, Gori::Settings.upstream_proxy, Gori::Settings.project_upstream_proxy}
    begin
      Gori::Settings.upstream_proxy = ""
      Gori::Settings.project_upstream_proxy = nil
      ENV["HTTPS_PROXY"] = "http://alice:s3cret@corp.example:3128"
      backend = MemoryBackend.new(140, 30)
      v = SettingsView.new
      v.reload(:network)
      v.render(Screen.new(backend), Rect.new(0, 0, 140, 30))
      backend.contains?("HTTPS_PROXY → http proxy corp.e").should be_true # the modal truncates
      backend.contains?("s3cret").should be_false
      backend.contains?("alice").should be_false

      Gori::Settings.upstream_proxy = "http://gori-proxy.test:8080"
      backend = MemoryBackend.new(140, 30)
      v.reload(:network)
      v.render(Screen.new(backend), Rect.new(0, 0, 140, 30))
      backend.contains?("shadowed · HTTPS_PROXY").should be_true

      ENV.delete("HTTPS_PROXY")
      backend = MemoryBackend.new(140, 30)
      v.reload(:network)
      v.render(Screen.new(backend), Rect.new(0, 0, 140, 30))
      backend.contains?("Environment proxy").should be_true
    ensure
      prev[0] ? (ENV["HTTPS_PROXY"] = prev[0].not_nil!) : ENV.delete("HTTPS_PROXY")
      Gori::Settings.upstream_proxy = prev[1]
      Gori::Settings.project_upstream_proxy = prev[2]
    end
  end

  it "renders the Update check toggle in the GENERAL section" do
    backend = MemoryBackend.new(100, 30)
    v = SettingsView.new
    v.reload(:general)
    v.render(Screen.new(backend), Rect.new(0, 0, 100, 30))
    backend.contains?("Update check").should be_true
  end

  it "round-trips the COMPANION section" do
    dir = File.tempname("gori-settings-companion")
    Dir.mkdir_p(dir)
    prev_home = ENV["GORI_HOME"]?
    prev = {Gori::Settings.companion?, Gori::Settings.companion_placement,
            Gori::Settings.companion_motion, Gori::Settings.companion_notices?,
            Gori::Settings.companion_replies}
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.companion_replies = "hold"
      Gori::Settings.companion = false
      Gori::Settings.companion_placement = "body"
      Gori::Settings.companion_motion = "lively"
      Gori::Settings.companion_notices = true
      v = SettingsView.new
      v.reload(:companion)
      v.toggle_or_move(1) # Companion: off → on (bool)
      v.move_field(1)
      v.toggle_or_move(1) # Placement: body → bar (choice)
      v.move_field(1)
      v.toggle_or_move(1) # Motion: lively → calm (choice)
      v.move_field(1)
      v.toggle_or_move(1) # Notices: on → off (bool)
      v.move_field(1)
      v.toggle_or_move(1) # Agent replies: hold → timed (choice)
      v.save
      Gori::Settings.companion?.should be_true
      Gori::Settings.companion_placement.should eq("bar")
      Gori::Settings.companion_in_bar?.should be_true
      Gori::Settings.companion_motion.should eq("calm")
      Gori::Settings.companion_lively?.should be_false
      Gori::Settings.companion_notices?.should be_false
      Gori::Settings.companion_replies.should eq("timed")
      Gori::Settings.companion_holds_replies?.should be_false

      v.reset_to_defaults
      v.save
      Gori::Settings.companion?.should eq(Gori::Settings::DEFAULT_COMPANION)
      Gori::Settings.companion_placement.should eq(Gori::Settings::DEFAULT_COMPANION_PLACEMENT)
      Gori::Settings.companion_motion.should eq(Gori::Settings::DEFAULT_COMPANION_MOTION)
      Gori::Settings.companion_notices?.should eq(Gori::Settings::DEFAULT_COMPANION_NOTICES)
      Gori::Settings.companion_replies.should eq(Gori::Settings::DEFAULT_COMPANION_REPLIES)
    ensure
      prev_home ? (ENV["GORI_HOME"] = prev_home) : ENV.delete("GORI_HOME")
      Gori::Settings.companion, Gori::Settings.companion_placement = prev[0], prev[1]
      Gori::Settings.companion_motion, Gori::Settings.companion_notices = prev[2], prev[3]
      Gori::Settings.companion_replies = prev[4]
      FileUtils.rm_rf(dir)
    end
  end

  it "renders the Companion toggle in the COMPANION section" do
    backend = MemoryBackend.new(100, 30)
    v = SettingsView.new
    v.reload(:companion)
    v.render(Screen.new(backend), Rect.new(0, 0, 100, 30))
    backend.contains?("Miss Ring").should be_true
    backend.contains?("Motion").should be_true
  end

  # @values is POSITIONAL: a section's Field array, its *_values reader, its
  # reset_to_defaults literal and its save branch all index the same Array(String) and
  # nothing type-checks that they agree. A mismatch is silent — either a wrong field is
  # written, or reset_to_defaults raises IndexError inside the live modal. Round-tripping
  # every section is the cheapest guard that catches the second, and the section-specific
  # tests above catch the first.
  #
  # The render calls are the length check: render_fields_into walks the Field array and
  # indexes @values by the SAME index, so a reader (or a reset literal) that fell a row
  # behind its section's fields raises here instead of in the live modal.
  it "round-trips every form section without an index error" do
    dir = File.tempname("gori-settings-drift")
    Dir.mkdir_p(dir)
    prev_home = ENV["GORI_HOME"]?
    begin
      ENV["GORI_HOME"] = dir
      SettingsView::SECTIONS.each_key do |section|
        screen = Screen.new(MemoryBackend.new(120, 40))
        box = Rect.new(0, 0, 120, 40)
        v = SettingsView.new
        v.reload(section)
        v.render(screen, box) # the *_values reader must cover every field
        v.reset_to_defaults
        v.render(screen, box) # …and so must the reset_to_defaults literal
        v.move_field(1)
        v.move_field(-1)
        v.save
      end
    ensure
      prev_home ? (ENV["GORI_HOME"] = prev_home) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
    end
  end

  # A choice field's `@values` entry is the STORED code and the row draws `choice_labels[code]`.
  # The four `*_from_label` helpers this replaced parsed the DISPLAYED string back into the
  # setting, so rewording (or translating) a label silently saved the default instead.
  it "draws a choice's label while saving its stored code" do
    dir = File.tempname("gori-settings-choice-labels")
    Dir.mkdir_p(dir)
    prev_home = ENV["GORI_HOME"]?
    prev = {Gori::Settings.command_modifier, Gori::Settings.history_list_order,
            Gori::Settings.sitemap_expand_depth, Gori::Settings.terminal_title}
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.command_modifier = "alt"
      Gori::Settings.history_list_order = "oldest"
      Gori::Settings.sitemap_expand_depth = -1
      Gori::Settings.terminal_title = "project"
      box = Rect.new(0, 0, 120, 40)

      v = SettingsView.new
      v.reload(:keys)
      backend = MemoryBackend.new(120, 40)
      v.render(Screen.new(backend), box)
      backend.contains?("◉ #{Gori::Hotkeys.alt_key_name} (⌥)").should be_true # the label…
      backend.contains?("◉ alt").should be_false                              # …never the code
      v.save.should eq("settings saved")
      Gori::Settings.command_modifier.should eq("alt") # a round-trip through the label lost this once

      v.reload(:display)
      backend = MemoryBackend.new(120, 40)
      v.render(Screen.new(backend), box)
      backend.contains?("◉ oldest first").should be_true
      backend.contains?("◉ all").should be_true # depth -1 shows as "all"
      backend.contains?("◉ project + tab").should be_true
      v.save.should eq("settings saved")
      Gori::Settings.history_list_order.should eq("oldest")
      Gori::Settings.sitemap_expand_depth.should eq(-1)
      Gori::Settings.terminal_title.should eq("project")
    ensure
      Gori::Settings.command_modifier, Gori::Settings.history_list_order, Gori::Settings.sitemap_expand_depth, Gori::Settings.terminal_title = prev
      prev_home ? (ENV["GORI_HOME"] = prev_home) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
    end
  end

  # The form is positional, so the two rows start on OPPOSITE values: a reader, a save arm
  # or a reset arm that swapped them, or skipped one, moves a value these lines name.
  it "switches the MCP usage log on beside Channel delivery, and resets both" do
    dir = File.tempname("gori-settings-mcp-server")
    Dir.mkdir_p(dir)
    prev_home = ENV["GORI_HOME"]?
    prev = {Gori::Settings.mcp_channels?, Gori::Settings.mcp_usage_log?}
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.mcp_channels = true
      Gori::Settings.mcp_usage_log = false
      v = SettingsView.new
      v.reload(:mcp)
      backend = MemoryBackend.new(140, 30)
      v.render(Screen.new(backend), Rect.new(0, 0, 140, 30))
      backend.contains?("Channel delivery › ◉ on").should be_true
      backend.contains?("Usage log        › ◯ off").should be_true

      v.move_field(1)
      v.toggle_or_move(1) # Usage log: off → on
      v.save.should eq("settings saved")
      Gori::Settings.mcp_usage_log?.should be_true
      Gori::Settings.mcp_channels?.should be_true
      JSON.parse(File.read(Gori::Settings.path))["mcp"].should eq(
        JSON.parse(%({"channels":true,"usage_log":true})))

      v.reset_to_defaults
      v.save.should eq("settings saved")
      Gori::Settings.mcp_usage_log?.should be_false
      Gori::Settings.mcp_channels?.should be_false
      JSON.parse(File.read(Gori::Settings.path))["mcp"]?.should be_nil
    ensure
      Gori::Settings.mcp_channels, Gori::Settings.mcp_usage_log = prev
      prev_home ? (ENV["GORI_HOME"] = prev_home) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
    end
  end

  # One row per Settings::MCP_PERMISSIONS group, all on at the factory default and cycling
  # on → ask → off (#1585); a save sets exactly the groups cycled and leaves a key this gori
  # does not draw where it was.
  it "edits the MCP permission groups and resets them to their defaults" do
    dir = File.tempname("gori-settings-mcp-perms")
    Dir.mkdir_p(dir)
    prev_home = ENV["GORI_HOME"]?
    prev = Gori::Settings.mcp_denied_permissions
    prev_asked = Gori::Settings.mcp_asked_permissions
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.mcp_denied_permissions = Set{"future"}
      v = SettingsView.new
      v.reload(:mcp_permissions)
      backend = MemoryBackend.new(140, 30)
      v.render(Screen.new(backend), Rect.new(0, 0, 140, 30))
      Gori::Settings::MCP_PERMISSIONS.each { |perm| backend.contains?(perm.title).should be_true }

      v.toggle_or_move(1) # Send traffic: on → ask
      v.move_field(1)
      v.toggle_or_move(1) # Intercept control: on → ask → off
      v.toggle_or_move(1)
      v.save
      Gori::Settings.mcp_permission_state("send").should eq("ask")
      Gori::Settings.mcp_permission_state("intercept").should eq("off")
      Gori::Settings.mcp_permission_state("write").should eq("on")
      Gori::Settings.mcp_permission_state("future").should eq("off")

      v.reset_to_defaults
      v.save
      # The factory default, which asks for scope: a reset must not be the way to switch it on.
      Gori::Settings::MCP_PERMISSIONS.map { |perm| Gori::Settings.mcp_permission_state(perm.key) }
        .should eq(%w[on on on ask on on])
    ensure
      Gori::Settings.mcp_denied_permissions = prev
      Gori::Settings.mcp_asked_permissions = prev_asked
      prev_home ? (ENV["GORI_HOME"] = prev_home) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
    end
  end

  it "edits MCP features as inline checkboxes, preserves unknown keys and resets to all on" do
    dir = File.tempname("gori-settings-mcp-features")
    Dir.mkdir_p(dir)
    prev_home = ENV["GORI_HOME"]?
    prev = Gori::Settings.mcp_disabled_features
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.mcp_disabled_features = Set{"future"}
      v = SettingsView.new
      v.reload(:mcp_features)
      backend = MemoryBackend.new(140, 30)
      v.render(Screen.new(backend), Rect.new(0, 0, 140, 30))
      Gori::Settings::MCP_FEATURES.each { |feat| backend.contains?(feat.title).should be_true }
      backend.contains?("[✓] on").should be_true

      jwt_idx = Gori::Settings::MCP_FEATURES.index!(&.key.==("jwt"))
      issues_idx = Gori::Settings::MCP_FEATURES.index!(&.key.==("issues"))
      v.set_field(jwt_idx)
      v.insert(' ') # space toggles checkbox off
      v.set_field(issues_idx)
      v.toggle_or_move(1) # arrow toggles checkbox off
      v.render(Screen.new(backend), Rect.new(0, 0, 140, 30))
      backend.contains?("[ ] off").should be_true

      v.save
      Gori::Settings.mcp_feature_enabled?("jwt").should be_false
      Gori::Settings.mcp_feature_enabled?("issues").should be_false
      Gori::Settings.mcp_feature_enabled?("target").should be_true
      Gori::Settings.mcp_feature_enabled?("future").should be_false

      v.reset_to_defaults
      v.save
      Gori::Settings::MCP_FEATURES.all? { |feat| Gori::Settings.mcp_feature_enabled?(feat.key) }.should be_true
      Gori::Settings.mcp_feature_enabled?("future").should be_false
    ensure
      Gori::Settings.mcp_disabled_features = prev
      prev_home ? (ENV["GORI_HOME"] = prev_home) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
    end
  end

  # Preferences › Network edits the GLOBAL bind, so a `-p` run or a project pin listens
  # elsewhere; the row says so under the Project pane's rule (`Settings.bind_run_note`).
  it "keeps the CLI port when only the global bind IP changes, and vice versa" do
    with_wordlist_home do
      prev = {Gori::Settings.bind_host, Gori::Settings.bind_port,
              Gori::Settings.cli_bind_host, Gori::Settings.cli_bind_port}
      begin
        Gori::Settings.bind_host = "127.0.0.1"
        Gori::Settings.bind_port = 8070
        Gori::Settings.cli_bind_host = "127.0.0.2"
        Gori::Settings.cli_bind_port = 18981
        v = SettingsView.new
        v.reload(:network)
        v.set_field(SettingsView::NETWORK_BIND_HOST)
        set_text(v, "0.0.0.0")
        v.save
        Gori::Settings.cli_bind_host.should be_nil
        Gori::Settings.effective_bind_port.should eq(18981)

        Gori::Settings.cli_bind_host = "127.0.0.2"
        v.reload(:network)
        v.set_field(SettingsView::NETWORK_BIND_PORT)
        set_text(v, "19000")
        v.save
        Gori::Settings.cli_bind_port.should be_nil
        Gori::Settings.effective_bind_host.should eq("127.0.0.2")
      ensure
        Gori::Settings.bind_host, Gori::Settings.bind_port, Gori::Settings.cli_bind_host, Gori::Settings.cli_bind_port = prev
      end
    end
  end

  it "notes the port this run listens on beside the global Bind rows" do
    prev = {Gori::Settings.bind_host, Gori::Settings.bind_port}
    begin
      Gori::Settings.bind_host = "127.0.0.1"
      Gori::Settings.bind_port = 8070
      row = ->(live : {String, Int32}?, label : String) do
        v = SettingsView.new
        v.reload(:network)
        v.live_bind = -> { live }
        b = MemoryBackend.new(120, 40)
        v.render_fields_into(Screen.new(b), Rect.new(0, 0, 120, 30), -1) # no row focused (a focused one leaves the caret cell)
        (0...30).map { |y| b.row(y) }.find!(&.includes?(label))
      end
      Gori::Settings.cli_bind_port = 18981
      row.call({"127.0.0.1", 18981}, "Bind Port").should contain("8070 · this run: 18981 (-p)")
      row.call({"127.0.0.1", 18981}, "Bind IP").should_not contain("this run")
      row.call(nil, "Bind Port").should_not contain("this run") # nothing is listening
      # A project pin is what the proxy is on: say the port, name no flag.
      Gori::Settings.project_bind_port = 9100
      r = row.call({"127.0.0.1", 9100}, "Bind Port")
      r.should contain("8070 · this run: 9100")
      r.should_not contain("(-p)")
      row.call({"127.0.0.1", 8070}, "Bind Port").should_not contain("this run")
    ensure
      Gori::Settings.cli_bind_port = nil
      Gori::Settings.project_bind_port = nil
      Gori::Settings.bind_host, Gori::Settings.bind_port = prev
    end
  end
end

# termisu reads Tab as the printable '\t'; a settings text field must not take it as text.
describe "SettingsOverlay Tab" do
  it "does not type a tab into the focused text field" do
    ov = SettingsOverlay.new(:editor)
    before = ov.@view.@values.dup
    ov.handle_key(Termisu::Event::Key.new(Termisu::Input::Key::Tab))
    ov.@view.@values.should eq(before)
  end
end

describe "SettingsOverlay theme selection" do
  it "does not treat pasted text or modified letters as theme shortcuts" do
    overlay = SettingsOverlay.new(:theme)
    r = Termisu::Event::Key.new(Termisu::Input::Key::LowerR)
    overlay.takes_pasted?(r).should be_false
    overlay.takes_pasted?(Termisu::Event::Key.new(Termisu::Input::Key::Space)).should be_false
    SettingsOverlay.new(:editor).takes_pasted?(r).should be_true

    before = overlay.theme_value
    overlay.handle_key(Termisu::Event::Key.new(Termisu::Input::Key::LowerR, Termisu::Input::Modifier::Meta))
    overlay.theme_value.should eq(before)
  end

  it "previews a different theme on r without saving or taking over Ctrl-R" do
    overlay = SettingsOverlay.new(:theme)
    saved = Gori::Settings.theme
    previews = [] of String?
    overlay.on_preview = -> { previews << overlay.theme_value; nil }
    reset = false
    overlay.on_reset = -> { reset = true; nil }

    before = overlay.theme_value
    overlay.handle_key(Termisu::Event::Key.new(Termisu::Input::Key::LowerR))
    overlay.theme_value.should_not eq(before)
    Theme.available.should contain(overlay.theme_value)
    previews.should eq([overlay.theme_value])
    Gori::Settings.theme.should eq(saved)
    reset.should be_false

    overlay.handle_key(Termisu::Event::Key.new(Termisu::Input::Key::LowerR, Termisu::Input::Modifier::Ctrl))
    reset.should be_true
    previews.size.should eq(1)
  end
end

describe SettingsView do
  it "initializes each section with the same clean values as an explicit reload" do
    SettingsView::SECTIONS.each_key do |sym|
      reloaded = SettingsView.new
      reloaded.reload(sym)
      direct = SettingsView.new(sym)
      direct.section.should eq(sym)
      direct.@focused.should eq(reloaded.@focused)
      direct.@values.should eq(reloaded.@values)
      direct.dirty?.should be_false
    end
  end
end
