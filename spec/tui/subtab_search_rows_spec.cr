require "../spec_helper"
require "../support/fake_host"
require "../support/memory_backend"
require "file_utils"
require "base64"

include Gori::Tui

# What the ⌕ affordance opens has to be worth opening. `TabController#subtab_search_rows`
# builds the picker's rows, and two things about it are load-bearing:
#
#   * The DETAIL column is the same projection the `/` filter bar matches on
#     (`filter_subjects`). Before that, only Repeater filled it — on the other seven tabs a
#     session could be found by its chip label alone, which is exactly what an operator does
#     not remember once twenty of them have piled up. One description of a session, not two
#     that can disagree.
#   * The LABEL has its leading `N:` stripped, because `SubtabPicker#draw_row` already paints
#     the index in a column of its own. Together they read `3   3:login`.
#
# Driven through real controllers rather than a stub subclass: the chip-label format that the
# `N:` rule depends on lives in each controller, so a spec that invented its own labels would
# pass while the real ones regressed.

private SEARCH_ROWS_CA = File.tempname("gori-search-rows-ca")
Spec.after_suite { FileUtils.rm_rf(SEARCH_ROWS_CA) }

# A real Session with one seeded Repeater tab, plus the Decoder controller over the same
# session (it opens with a default conversion of its own).
private def with_session(&)
  root = File.tempname("gori-search-rows")
  session = nil
  begin
    Dir.mkdir_p(root)
    project = Gori::ProjectRegistry.new(root).temp("searchrows")
    session = Gori::Session.open(Gori::Config.new(listen: "127.0.0.1", port: 0),
      Gori::Proxy::Tls::CertAuthority.load_or_create(SEARCH_ROWS_CA), Gori::Verbs.registry, project)
    session.store.insert_repeater("https://shop.example.com/cart",
      "POST /cart/checkout HTTP/1.1\r\nHost: shop.example.com\r\nX-Api-Token: tok-sekret-9\r\n\r\n".to_slice, false, true, nil, 0)
    yield FakeHost.new(session, :jwt)
  ensure
    session.try(&.close)
    FileUtils.rm_rf(root) if Dir.exists?(root)
  end
end

describe "TabController#subtab_search_rows" do
  it "strips the chip's N: index, which the picker draws in its own column" do
    with_session do |host|
      # Decoder takes the BASE implementation — the one that used to hand the picker a label
      # already carrying the number.
      rows = DecoderController.new(host).subtab_search_rows
      rows.should_not be_empty
      labels = DecoderController.new(host).subtab_labels
      labels.first.should match(/\A\d+:/) # the chip really is numbered ...
      rows.each(&.label.should_not(match(/\A\d+:/)))
    end
  end

  it "fills the detail column from the same projection the / filter matches on" do
    with_session do |host|
      row = RepeaterController.new(host).subtab_search_rows.first
      # Findable by host and by request line, not just by whatever the chip is named.
      row.detail.should contain("shop.example.com")
      row.detail.should contain("/cart/checkout")
      row.label.should_not contain("shop.example.com") # the label stays the session's name
    end
  end

  it "caps the detail so a long note body cannot become the haystack" do
    with_session do |host|
      RepeaterController.new(host).subtab_search_rows.each do |row|
        row.detail.size.should be <= Gori::Tui::TabController::SEARCH_DETAIL_MAX
      end
    end
  end

  it "carries the request content in the searchable extra, capped and off the drawn columns" do
    with_session do |host|
      row = RepeaterController.new(host).subtab_search_rows.first
      # A header lives only in the wire text — summary/target never show it, so before the
      # extra the one session sending this token was unfindable by it.
      row.extra.should contain("X-Api-Token: tok-sekret-9")
      row.detail.should_not contain("tok-sekret-9")
      row.extra.size.should be <= Gori::Tui::TabController::SEARCH_EXTRA_MAX

      # An empty session contributes no searchable text (a fresh Decoder conversion).
      DecoderController.new(host).subtab_search_rows.each(&.extra.strip.should(be_empty))
    end
  end

  it "fills the fuzzer's extra from its template" do
    with_session do |host|
      fc = FuzzerController.new(host)
      fc.fuzz_new
      # load_blank seeds "GET / HTTP/1.1\r\nHost: example.com..." — findable by a header
      # the summary (request line only) never shows.
      fc.subtab_search_rows.first.extra.should contain("Host: example.com")
    end
  end

  it "searches the WHOLE note body, past the 200-column detail cap" do
    with_session do |host|
      nc = NotesController.new(host)
      body = "title line\n" + ("filler word " * 40) + "BURIEDWORD tail"
      body.size.should be > Gori::Tui::TabController::SEARCH_DETAIL_MAX # the word is past detail's reach
      nc.view.replace_current(body)
      row = nc.subtab_search_rows.first
      row.detail.should_not contain("BURIEDWORD") # the drawn column stops at 200
      row.extra.should contain("BURIEDWORD")      # the picker still finds it
    end
  end

  it "searches the decoder's input and its decoded output" do
    with_session do |host|
      dc = DecoderController.new(host)
      dc.decoder_from_text("aGVsbG8td29ybGQ") # base64 of "hello-world", no chain yet
      row = dc.subtab_search_rows.last
      row.extra.should contain("aGVsbG8td29ybGQ") # the pasted input
    end
  end

  it "keeps the decoder's OUTPUT searchable however long the input is, within one budget" do
    with_session do |host|
      cap = Gori::Tui::TabController::SEARCH_EXTRA_MAX
      # The decoded half is why this override exists — the memorable word is as often what
      # came OUT as what was pasted. Capping the JOINED string let a long input eat the whole
      # budget: a 4 KB base64 blob's decoded claims were unreachable by the picker that goes
      # past the 200-column filter precisely to reach them.
      long = DecoderController.new(host)
      long.decoder_from_text(Base64.strict_encode("A" * (cap * 2)))
      long.load_chain("b64", "base64-decode")
      row = long.subtab_search_rows.last
      row.extra.size.should be <= cap
      row.extra.should contain("QUFB") # the pasted input is still findable ...
      row.extra.should contain("AAAA") # ... and so is the decode behind it

      # And a SHORT input must not cost the decode its room: a fixed half each would have cut
      # this one at 1 KB with nearly 2 KB going spare, which is the same mistake pointing the
      # other way. `typo` turns 100 characters into 30 KB of variants, so the budget is the
      # only thing deciding how much of the decode is searchable.
      short = DecoderController.new(host)
      short.decoder_from_text("a" * 100)
      short.load_chain("t", "typo")
      extra = short.subtab_search_rows.last.extra
      extra.size.should eq cap # ... the whole budget, not 100 + 1 + half
    end
  end

  it "searches the JWT's decoded header and payload, not its opaque token" do
    with_session do |host|
      jc = JwtController.new(host)
      header = Base64.urlsafe_encode(%({"alg":"HS256","typ":"JWT"}), padding: false)
      payload = Base64.urlsafe_encode(%({"role":"admin","iss":"gori-test"}), padding: false)
      jc.session_from_text("#{header}.#{payload}.sig")
      extra = jc.subtab_search_rows.last.extra
      extra.should contain("admin")     # a claim the operator remembers ...
      extra.should contain("gori-test") # ... found in the DECODED payload
    end
  end

  # ^N lands on the new chip, so a filter that would hide it is dropped — as the Decoder does.
  it "drops a JWT strip filter that would hide the session ^N just opened" do
    with_session do |host|
      jc = JwtController.new(host)
      jc.apply_rename(jc.view_at(0).not_nil!, "alpha")
      jc.start_subtab_filter
      "alpha".each_char { |c| jc.handle_subtab_filter_key(Termisu::Event::Key.new(Termisu::Input::Key::LowerA, char: c)) }
      jc.new_session
      jc.subtab_hidden.should be_nil
      jc.subtab_index.should eq 1
    end
  end

  it "takes modified Backspace before bare Backspace in the sub-tab filter" do
    with_session do |host|
      rc = RepeaterController.new(host)
      rc.start_subtab_filter
      "xyzzy".each_char { |c| rc.handle_subtab_filter_key(Termisu::Event::Key.new(Termisu::Input::Key.from_char(c), char: c)) }
      rc.subtab_no_match?.should be_true
      rc.handle_subtab_filter_key(Termisu::Event::Key.new(Termisu::Input::Key::Backspace, Termisu::Input::Modifier::Alt))
      rc.subtab_hidden.should be_nil
    end
  end

  it "drops a Repeater strip filter that would hide the tab ^N just opened" do
    with_session do |host|
      rc = RepeaterController.new(host)
      rc.start_subtab_filter
      "shop".each_char { |c| rc.handle_subtab_filter_key(Termisu::Event::Key.new(Termisu::Input::Key::LowerA, char: c)) }
      rc.repeater_new # a blank example.com tab: the filter hides it
      rc.subtab_index.should eq 1
      (rc.subtab_hidden.try(&.includes?(1)) || false).should be_false
    end
  end
end

describe "TabController#subtab_search_pick" do
  # FIND SUB-TAB used to commit the index its row held at OPEN. The reconcile keeps running
  # under the modal, so a peer's `delete_repeater` before the pick sent ↵ (and the next ^R)
  # to the session that slid into that index.
  it "re-finds the picked session after a peer closes the one before it" do
    with_session do |host|
      store = host.session.store
      store.insert_repeater("https://b.example.com/", "GET /b HTTP/1.1\r\nHost: b.example.com\r\n\r\n".to_slice,
        false, true, nil, 1)
      rc = RepeaterController.new(host)
      rc.subtab_count.should eq 2
      pick = rc.subtab_search_pick(rc.subtab_search_rows)
      first = rc.db_id_at(0).not_nil!
      second = rc.db_id_at(1).not_nil!

      store.delete_repeater(first)
      rc.reconcile
      rc.subtab_count.should eq 1
      (now = pick.call(1)).should eq 0
      rc.db_id_at(now.not_nil!).should eq second
    end
  end

  it "answers nil for a session closed behind the picker" do
    with_session do |host|
      rc = RepeaterController.new(host)
      pick = rc.subtab_search_pick(rc.subtab_search_rows)
      host.session.store.delete_repeater(rc.db_id_at(0).not_nil!)
      rc.reconcile
      pick.call(0).should be_nil
    end
  end
end

# The workbench tabs spent four rows above their cards: an outer frame, the chips, a hairline,
# a standing `/ filter` row and its own rule. The idle filter now rides the strip's hairline
# and a tab made of cards draws no frame around them.
describe "workbench body chrome" do
  it "puts the idle filter on the strip's hairline and the cards right under it" do
    with_session do |host|
      rc = RepeaterController.new(host)
      rc.repeater_new
      rc.subtab_count.should eq 2
      rect = Rect.new(0, 0, 100, 30)
      idle = MemoryBackend.new(100, 30)
      rc.render_body(Screen.new(idle), rect, :body)
      idle.row(0).should contain("1:") # no outer frame: the chips are the body's first row
      idle.row(1).should start_with("── / filter · f find ─")
      idle.row(1).should end_with("─ 2 ──")
      idle.row(2).should start_with("╭─ TARGET")
      rc.body_shell?.should be_false
      BodyChrome.frame_inner(rect, shell: rc.body_shell?).should eq(rect)

      # `/` opens the bar where it always was, and the hairline goes back to a plain rule.
      rc.start_subtab_filter
      editing = MemoryBackend.new(100, 30)
      rc.render_body(Screen.new(editing), rect, :body)
      editing.row(1).should_not contain("/ filter")
      editing.row(2).should start_with("filter ›")
      editing.row(2).should end_with("2/2")
    end
  end

  # A held query used to bring the row and its rule back for as long as it was applied.
  it "keeps an applied filter on the hairline, with shown/all at the far end" do
    with_session do |host|
      rc = RepeaterController.new(host)
      rc.repeater_new
      rc.start_subtab_filter
      "example".each_char { |c| rc.handle_subtab_filter_key(Termisu::Event::Key.new(Termisu::Input::Key::LowerA, char: c)) }
      rc.handle_subtab_filter_key(Termisu::Event::Key.new(Termisu::Input::Key::Enter))
      rc.subtab_filter_editing?.should be_false
      b = MemoryBackend.new(100, 30)
      rc.render_body(Screen.new(b), Rect.new(0, 0, 100, 30), :body)
      b.row(1).should start_with("── : example · f find ─")
      b.row(1).should match(/─ \d\/2 ──$/)
      b.row(2).should start_with("╭─ TARGET") # no row of its own
    end
  end

  # `⌕` is drawn from the first sub-tab and `f` works from the first; `/` narrows nothing
  # until there are two (the gate every `*.filter-subtabs` verb carries). The hairline names
  # exactly the keys that do something, on every strip alike.
  it "names the finder alone on a one-sub-tab strip, and the filter from the second" do
    with_session do |host|
      rc = RepeaterController.new(host)
      rc.subtab_count.should eq 1
      one = MemoryBackend.new(100, 30)
      rc.render_body(Screen.new(one), Rect.new(0, 0, 100, 30), :body)
      one.row(1).should start_with("── f find ─")
      one.row(1).should_not contain("/ filter")
      one.row(1).should end_with("─ 1 ──")
      rc.subtab_filter_shown?.should be_false

      jc = JwtController.new(host)
      jc.subtab_count.should eq 1
      jwt = MemoryBackend.new(100, 30)
      jc.render_body(Screen.new(jwt), Rect.new(0, 0, 100, 30), :body)
      jwt.row(1).should start_with("── f find ─")
      jc.new_session
      two = MemoryBackend.new(100, 30)
      jc.render_body(Screen.new(two), Rect.new(0, 0, 100, 30), :body)
      two.row(1).should start_with("── / filter · f find ─")
    end
  end

  it "keeps the frame on an empty Fuzzer, where there are no cards to take the focus gold" do
    with_session do |host|
      fc = FuzzerController.new(host)
      fc.subtab_count.should eq 0
      fc.body_shell?.should be_true
      b = MemoryBackend.new(100, 30)
      fc.render_body(Screen.new(b), Rect.new(0, 0, 100, 30), :body)
      b.row(0).should start_with("╭")
    end
  end

  # `shell:` defaults to true, so a frameless tab that forgets it compiles and hit-tests one
  # cell off. Every body-geometry call in a file that answers `body_shell?`, and the Runner's
  # strip geometry, has to pass it.
  it "passes shell: at every body-geometry call of a tab that can drop its frame" do
    root = File.join(__DIR__, "..", "..", "src", "gori", "tui")
    # `Dir.children`, not `Dir.glob`: a glob pattern built with `File.join` carries
    # backslashes on Windows and matches nothing there.
    dir = File.join(root, "controllers")
    files = Dir.children(dir).select(&.ends_with?(".cr")).map { |f| File.join(dir, f) }
    files.select! { |f| File.read(f).includes?("def body_shell?") }
    files.size.should be >= 7
    files << File.join(root, "runner.cr") << File.join(root, "runner", "mouse.cr")
    misses = [] of String
    files.each do |file|
      src = File.read(file)
      src.scan(/BodyChrome\.(?:framed_body|framed|frame_inner|content_rect|strip_rect)\(/) do |m|
        depth = 1
        i = m.end
        while depth > 0 && i < src.size
          depth += 1 if src[i] == '('
          depth -= 1 if src[i] == ')'
          i += 1
        end
        call = src[m.begin...i]
        misses << "#{File.basename(file)}: #{call.lines.first}" unless call.includes?("shell:")
      end
    end
    misses.should be_empty
  end
end
