require "../support/tui_contract"
require "../support/tui_probes"

include Gori::Tui

# Open one typing pane for each tab that owns an editor. These preparations
# only populate local view state. The footer is rendered through the controller.
private def focus_copy_editor(ctl : TabController, session : Gori::Session) : Nil
  case ctl
  when InterceptController
    session.interceptor.toggle
    session.interceptor.enqueue_request("GET / HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice,
      method: "GET", target: "/", host: "h.test", port: 80, scheme: "http").should_not be_nil
    ctl.on_enter
    ctl.handle_body_key(TuiContract.key(Termisu::Input::Key::Enter))
  when RepeaterController
    ctl.repeater_new
    ctl.current_view.not_nil!.focus_pane(:request)
  when FuzzerController
    ctl.fuzz_new
    ctl.current_view.not_nil!.focus_pane(:template)
  when IssuesController
    session.store.insert_issue("Copy", Gori::Store::Severity::Low, nil, nil)
    ctl.view.reload(session.store)
    ctl.view.open_detail(session.store).should be_true
    ctl.view.focus_notes!
  when NotesController
    ctl.notes_new
  when ProjectController
    ctl.view.focus_pane(:desc)
  when RewriterController
    ctl.handle_body_key(TuiContract.key(Termisu::Input::Key::Down))
    return # The preview input always owns text.
  else
    ctl.focus_first
  end
  ctl.editor_enter_insert.should be_true, ctl.class.to_s
end

# `^Y` is Copy in every text box (see `spec/verbs/core_spec.cr` for the keymap half). The
# footers were the half that never got told: five INS strips named it, five did not, and the
# operator's only route to the key was reading the commit that added it.
#
# Both rules here are about a footer that describes a mode it is not in.
#
#   A. A strip that says "⇧arrows select" and names no copy key. The Fuzzer template editor
#      was the pure case: it told you a band could be built and then named nothing that
#      copies one, while the bare `y` the READ strip advertises is — in that mode — a literal
#      character that REPLACES the band you just built. One keystroke, no toast, selection
#      gone. That is the bug report `^Y` exists to answer, and the footer is where it lands.
#
#   B. A strip that starts with `type ` and still offers `space cmds`. JWT's HEADER, PAYLOAD
#      and SECRET are always-typing panes (`JwtController#edit_lens_editor` / `#edit_secret` insert
#      the character; `#handle_body_key` only defers ctrl/alt chords), so that space typed a
#      space. It cost the one token with room to say which key copies — on the three panes
#      where `^Y` is not the convenient copy but the ONLY one.
#
# Retain the prose guards for inline guides. Exercise the live editor rows below.
describe "editor key-hint strips" do
  # Every double-quoted literal on `line`, with `#{…}` chord interpolations blanked (a hint
  # resolves rebindable chords through `Hotkeys.binding_label`, and the token we are looking
  # for is the prose beside it) and escaped quotes removed first, so ProjectController's
  # `"type \"IP host\" · ↵ save · esc cancel"` reads as one literal rather than three.
  literals = ->(line : String) do
    code = line.gsub("\\\"", "")
    code.scan(/"([^"]*)"/).map(&.[1].gsub(/\#\{[^}]*\}/, ""))
  end

  # A key hint, as opposed to any other string on the line: the strips are ` · `-separated
  # and every one of them has at least two segments.
  hint = ->(text : String) { text.includes?(" · ") }

  hint_sources = [] of String
  before_all do
    hint_sources = glob_files(__DIR__, "..", "..", "src", "gori", "tui", "**", "*.cr").sort
    hint_sources.should_not be_empty
  end

  it "name a copy key whenever they advertise a selection" do
    offenders = [] of String
    hint_sources.each do |path|
      File.read(path).lines.each_with_index do |line, i|
        next if line.lstrip.starts_with?('#') # a comment quoting a strip is not a strip
        literals.call(line).each do |text|
          next unless hint.call(text) && text.includes?("⇧arrows select")
          next if text.matches?(/\bcop(y|ies)\b/) # Help's rows say "copies", the strips say "copy"
          offenders << "#{File.basename(path)}:#{i + 1} — #{text}"
        end
      end
    end
    offenders.should be_empty
  end

  it "do not offer the space menu from a mode where space types a space" do
    offenders = [] of String
    hint_sources.each do |path|
      File.read(path).lines.each_with_index do |line, i|
        next if line.lstrip.starts_with?('#')
        literals.call(line).each do |text|
          next unless hint.call(text) && text.starts_with?("type ")
          next unless text.includes?("space cmds")
          offenders << "#{File.basename(path)}:#{i + 1} — #{text}"
        end
      end
    end
    offenders.should be_empty
  end

  it "hides printable rebindings while typing and restores them on return to READ" do
    previous = Gori::Settings.keymap_overrides
    TuiContract.with_session("editor-rebound-hints") do |session|
      host = TuiContract::Host.new(session)
      {RepeaterController.new(host), FuzzerController.new(host)}.each do |ctl|
        id, action = ctl.tab == :repeater ? {"repeater.send", "Send"} : {"fuzz.run", "Run"}
        focus_copy_editor(ctl, session)
        Gori::Settings.keymap_overrides = {id => ["ctrl-r"]}
        ctl.footer_text.should contain("Ctrl+R:#{action}")
        Gori::Settings.keymap_overrides = {id => ["b"]}
        ctl.footer_text.should_not contain(":#{action}")
        ctl.editor_exit_insert.should be_true
        ctl.footer_text.should contain("b:#{action}")
      end
    end
  ensure
    Gori::Settings.keymap_overrides = previous if previous
  end

  it "shows the copy key and hides the space menu while typing in each registered editor" do
    TuiContract.with_session("copy-footers") do |session|
      # Discover the editors from the same live registry as the keymap.
      copy = Gori::Verb::Chord.new("y", ctrl: true)
      expected = session.registry.select { |verb| verb.id.ends_with?(".copy") && verb.chords.includes?(copy) }
        .map(&.id).to_set
      expected.should_not be_empty
      TuiContract.each_controller(session) do |ctl, _|
        id = ctl.tab == :issues ? "issue.copy" : "#{ctl.tab}.copy"
        next unless expected.includes?(id) || ctl.tab == :project
        focus_copy_editor(ctl, session)
        ctl.body_takes_text?.should be_true, id
        line = ctl.footer_text
        line.should contain("Ctrl+Y:Copy"), "#{id} — #{line}"
        line.should_not contain("Space:Menu"), id
        expected.delete(id)
      end
      expected.should be_empty
    end
  end
end
