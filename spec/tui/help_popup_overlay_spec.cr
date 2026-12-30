require "../support/tui_probes"
require "../spec_helper"
require "../support/memory_backend"
require "../support/overlay_harness"

include Gori::Tui

# Help's two reference pages as a popup over the current pane. The examples that matter are
# the ones that pin it to HelpView rather than to itself: the whole reason this overlay is
# 200 lines and not 400 is that it renders HelpView's rows with HelpView's painter, and the
# moment it stops doing that the two surfaces start disagreeing about what a key does.
private def registry
  Gori::Verbs.registry
end

private def shortcuts(tab : Symbol = :history) : HelpPopupOverlay
  HelpPopupOverlay.shortcuts(HelpView.new(registry), tab)
end

private def ev(char : Char, ctrl = false, alt = false) : Termisu::Event::Key
  mods = Termisu::Input::Modifier::None
  mods |= Termisu::Input::Modifier::Ctrl if ctrl
  mods |= Termisu::Input::Modifier::Alt if alt
  Termisu::Event::Key.new(Termisu::Input::Key::LowerA, char: char, modifiers: mods)
end

private def begin_search(h : OverlayHarness) : Nil
  h.press(Termisu::Input::Key::Slash, '/')
end

# The FIELDS section of a query page, as {name => help}. Lets an example assert the vocabulary
# a surface teaches without depending on row order or on the sections around it.
private def field_rows(rows : Array(Gori::Tui::HelpView::Row)) : Hash(String, String)
  out = {} of String => String
  in_fields = false
  rows.each do |r|
    if r.kind == :head
      in_fields = r.a.starts_with?("FIELDS")
      next
    end
    out[r.a.rchop(':')] = r.b if in_fields && r.kind == :item
  end
  out
end

describe Gori::Tui::HelpPopupOverlay do
  it "finds the active tab's action before matches in other tabs or descriptions" do
    {
      {:history, "End", "last"}, {:history, "Page Down", "page"},
      {:history, "[", "previous tab"}, {:history, "]", "next tab"},
      {:sitemap, "o", "open flow"}, {:sitemap, "n", "add note"},
      {:sitemap, "Shift+G", "fold quer"}, {:sitemap, "Shift+Y", "copy all"},
      {:issues, "n", "new issue"}, {:issues, "Shift+E", "export issues"},
      {:sitemap, "Shift+E", "OpenAPI"}, {:evidence, "Shift+E", "export evidence"},
      {:fuzzer, "Shift+E", "save results"}, {:sequencer, "Shift+E", "export report"},
    }.each do |tab, query, action|
      ov = shortcuts(tab)
      h = OverlayHarness.new(ov, area: Layout.compute(80, 24).body)
      begin_search(h)
      h.type(query)
      ov.rows[1].b.should contain(action), "#{tab} #{query}"
      h.render.contains?(action).should be_true
    end
  end

  it "renders the SAME rows the Help tab does, for both pages" do
    # Not "renders something plausible": the row LISTS are compared, so a future edit that
    # gives the popup its own copy of either page fails here rather than in six months when
    # a rebind shows up on one surface and not the other.
    shortcuts.rows.should eq(HelpView.shortcut_rows(registry))
    HelpPopupOverlay.query_reference.rows.should eq(HelpView.query_rows)
  end

  it "resolves the key column through the live keymap, not the raw SECTIONS literal" do
    # `history.repeater`'s row is written as `^R` in SECTIONS and carries a verb id, so a
    # popup that read SECTIONS directly would still print `^R` and look correct. What proves
    # the popup went through `binding_label` is a row whose literal and effective label
    # DIFFER — `app.palette` is chorded `ctrl-p`, which renders as `^P`.
    rows = shortcuts.rows
    palette = rows.find { |r| r.kind == :item && r.b.includes?("command palette") }
    palette.should_not be_nil
    palette.not_nil!.a.should eq(Gori::Hotkeys.binding_label(registry, "app.palette", "^P"))
  end

  it "supplies the shell chrome every migrated modal owes" do
    OverlayHarness.new(shortcuts).assert_chrome(OverlayKind::Help, "SHORTCUTS")
    OverlayHarness.new(HelpPopupOverlay.query_reference).assert_chrome(OverlayKind::Help, "QUERY LANGUAGE")
  end

  describe "the per-surface field vocabulary" do
    # The GRAMMAR is one — every bar parses through FilterAst — but the FIELD LIST is not, and
    # a reference that lists fields the bar under it rejects, or defines them the other way
    # round, is worse than no reference. `InterceptFilter::FIELD_HELP`'s own comment says it
    # was merged-not-copied over QL's to stop exactly this drift.

    it "teaches the Intercept condition's own fields, not QL's" do
      rows = HelpView.query_rows(Gori::InterceptFilter::FIELDS, Gori::InterceptFilter::FIELD_HELP_PROC)
      fields = field_rows(rows)

      # The four QL entries a hold gate deliberately redefines.
      fields["status"].should eq("code/class — and scopes to RESPONSES only")
      fields["proto"].should eq("http, or ws to opt WebSocket messages IN")
      fields["header"].should eq("header lines in hand (this leg only)")
      fields["body"].should eq("payload in hand — WS messages, extract rules")

      # And none of the nine QL fields a gate can never answer.
      %w[size reqsize respsize dur stub req.header resp.header req.body resp.body].each do |f|
        fields.has_key?(f).should be_false, "the intercept reference offers `#{f}:`, which the gate rejects"
      end
    end

    it "drops aliases whose target the surface does not have" do
      # `res.header:` is not "also accepted" where `resp.header:` does not exist.
      rows = HelpView.query_rows(Gori::InterceptFilter::FIELDS, Gori::InterceptFilter::FIELD_HELP_PROC)
      rows.any? { |r| r.a.starts_with?("res.header") }.should be_false
      # QL keeps them.
      HelpView.query_rows.any? { |r| r.a.starts_with?("res.header") }.should be_true
    end

    # The menu path comes from the registry: this line once said `T` for a Tag path that is `m`.
    it "teaches Sitemap's own tag:, which never reaches the parser" do
      registry = Gori::Verbs.registry
      rows = HelpView.query_rows(["tag"] + Gori::QL::FIELDS, SitemapView.ql_help(registry))
      field_rows(rows)["tag"].should eq("path memo on this node — set with #{Gori::Hotkeys.menu_path(registry, "sitemap.tag")}")
      field_rows(HelpView.query_rows(["tag"], SitemapView.ql_help(nil)))["tag"]
        .should eq("path memo on this node — set with #{Gori::Hotkeys::MENU_PATH_FALLBACK}")
    end

    it "still teaches the shared grammar on every surface" do
      [HelpView.query_rows,
       HelpView.query_rows(Gori::InterceptFilter::FIELDS, Gori::InterceptFilter::FIELD_HELP_PROC),
       HelpView.query_rows(["tag"] + Gori::QL::FIELDS, SitemapView.ql_help(nil))].each do |rows|
        heads = rows.select(&.kind.== :head).map(&.a)
        heads.should contain("SYNTAX")
        heads.should contain("WORTH KNOWING")
      end
    end

    it "leaves the Help tab's own Query page on plain QL" do
      HelpView.query_rows.should eq(HelpView.query_rows(Gori::QL::FIELDS))
    end
  end

  describe "the context-aware landing" do
    it "shows Back to live and its key on the first History screen and in search" do
      {40, 80, 120}.each do |width|
        h = OverlayHarness.new(shortcuts(:history), area: Layout.compute(width, 24).body)
        landing = h.render
        landing.contains?("Shift+B").should be_true, "Back to live at #{width}"
        landing.contains?("back to live").should be_true
        begin_search(h)
        h.type("back to live")
        hit = h.render
        hit.contains?("HISTORY").should be_true
        hit.contains?("Shift+B").should be_true
      end
    end

    it "opens on the section for the tab you came from" do
      h = OverlayHarness.new(shortcuts(:repeater))
      rendered = h.render
      # VISIBLE, not `scroll == head_index`: the offset is clamped against the card height at
      # render, so a section near the tail settles above its own head. Being on screen is the
      # property the operator actually has.
      rendered.contains?("REPEATER").should be_true
      rendered.contains?("send the request").should be_true
    end

    it "keeps Condition visible at the Intercept landing, with the live binding or menu path" do
      old = Gori::Settings.keymap_overrides
      old_os = Gori::Settings.keymap_os
      old_keyset = Gori::Settings.editor_keyset
      %w[linux darwin windows].each do |profile|
        Gori::Settings.keymap_os = profile
        Gori::Verb::Keyset::NAMES.each do |keyset|
          Gori::Settings.editor_keyset = keyset
          {["/"], ["z"], [] of String}.each do |keys|
            Gori::Settings.keymap_overrides = {"intercept.filter" => keys}
            route = keys.first? || Gori::Hotkeys.menu_path(registry, "intercept.filter", steps: true).not_nil!
            popup = shortcuts(:intercept)
            {80, 40, 120}.each do |width|
              b = MemoryBackend.new(width, 24)
              popup.render(Screen.new(b), Layout.compute(width, 24).body)
              line = (0...24).map { |i| b.row(i) }.find!(&.includes?("Condition"))
              line.should contain(route)
              line.should_not contain("…")
            end
          end
        end
      end
    ensure
      Gori::Settings.keymap_overrides = old if old
      Gori::Settings.keymap_os = old_os if old_os
      Gori::Settings.editor_keyset = old_keyset if old_keyset
    end

    it "lands on each tab's own heading with its first shortcut visible, even at 40 columns" do
      view = HelpView.new(registry)
      Chrome::TABS.each do |(tab, label)|
        next if tab == :help
        title = label.upcase
        idx = HelpPopupOverlay.landing_scroll(view.rows, tab)
        view.rows[idx].a.should eq(title)
        view.rows[idx + 1].kind.should eq(:item)
        popup = HelpPopupOverlay.shortcuts(view, tab)
        {40, 80, 120}.each do |width|
          area = Layout.compute(width, 24).body
          backend = OverlayHarness.new(popup, area: area).render
          backend.contains?(title).should be_true, "#{tab} at #{width}"
          backend.contains?(view.rows[idx + 1].key_label.not_nil!).should be_true, "#{tab} at #{width}"
        end
      end
    end

    it "opens Sitemap on Target and falls back to GLOBAL from Help or an unknown tab" do
      rows = HelpView.shortcut_rows(registry)
      rows[HelpPopupOverlay.landing_scroll(rows, :sitemap)].a.should eq("TARGET")
      [:help, :unknown].each { |tab| HelpPopupOverlay.landing_scroll(rows, tab).should eq(0) }
    end
  end

  describe "the explicit / search" do
    it "shows the current binding first, then the same key elsewhere before incidental letters" do
      ov = shortcuts(:history)
      h = OverlayHarness.new(ov)
      begin_search(h)
      h.type("d")
      ov.rows.first.a.should eq("HISTORY")
      items = ov.rows.select { |r| r.kind == :item }
      items.first.b.should contain("delete selected")
      items[1].a.should eq("d")
      items.any? { |r| r.a != "d" && r.b.includes?("d") }.should be_true
    end

    it "puts the current tab first without hiding other tabs, then honors a named section" do
      ov = shortcuts(:issues)
      h = OverlayHarness.new(ov)
      begin_search(h)
      h.type("copy")
      ov.rows.first.a.should eq("ISSUES")
      ov.rows.any? { |r| r.kind == :head && r.a == "NOTES" }.should be_true
      h.press(Termisu::Input::Key::Escape)
      begin_search(h)
      h.type("notes")
      ov.rows.first.a.should eq("NOTES")
      ov.rows[1].b.should eq("edit note")
      ov.rows.any?(&.b.includes?("issue notes")).should be_true
    end

    it "narrows to matching rows and keeps each survivor's section head" do
      ov = shortcuts
      before = ov.rows.size
      h = OverlayHarness.new(ov)
      begin_search(h)
      h.type("hex")
      ov.rows.size.should be < before
      ov.rows.none? { |r| r.kind == :gap }.should be_true
      items = ov.rows.select { |r| r.kind == :item }
      items.should_not be_empty
      items.all? { |r| "#{r.a} #{r.b}".downcase.includes?("hex") }.should be_true
      # A hit has to say WHERE it applies — `y` means different things in HISTORY and JWT.
      ov.rows.first.kind.should eq(:head)
    end

    it "erases a whole emoji from the shortcut search" do
      ov = shortcuts
      h = OverlayHarness.new(ov)
      begin_search(h)
      h.type("hex👩‍💻")
      ov.query.should eq("hex👩‍💻")
      h.press(Termisu::Input::Key::Backspace)
      ov.query.should eq("hex")
    end

    it "restores the full list on backspace" do
      ov = shortcuts
      all = ov.rows.size
      h = OverlayHarness.new(ov)
      begin_search(h)
      h.type("hex")
      3.times { h.press(Termisu::Input::Key::Backspace) }
      ov.rows.size.should eq(all)
    end

    it "reports the narrowed count on the card, against the same denominator at rest" do
      total = HelpView.shortcut_rows(registry).count { |r| r.kind == :item }
      # Unfiltered must count ITEMS too. Counting `@all.size` there put section heads and blank
      # spacers in the numerator, so the border jumped from "189 rows" to "N of 156" on the
      # first keystroke — two denominators for one list, which reads as rows disappearing.
      OverlayHarness.new(shortcuts).rendered?("#{total} rows").should be_true

      ov = shortcuts
      h = OverlayHarness.new(ov)
      begin_search(h)
      h.type("hex")
      sheet = ov.rows.take_while { |r| r.a != HelpView::ACTIONS_HEAD }
      matched = sheet.count { |r| r.kind == :item }
      matched.should be > 0
      OverlayHarness.new(ov).rendered?("#{matched} of #{total}").should be_true
    end

    it "lists the actions a query names after the sheet's own rows, counted apart" do
      ov = shortcuts(:repeater)
      h = OverlayHarness.new(ov)
      begin_search(h)
      ov.rows.any? { |r| r.a == HelpView::ACTIONS_HEAD }.should be_false # at rest: unchanged
      h.type("sourcemap")
      at = ov.rows.index { |r| r.a == HelpView::ACTIONS_HEAD } || fail "no ACTIONS"
      ov.rows[at + 1].b.should eq("Unpack source map (History)")
      ov.rows[at + 1].key_label.should eq("Ctrl+P →")
      OverlayHarness.new(ov).rendered?(" of #{HelpView.shortcut_rows(registry).count { |r| r.kind == :item }} · 1 action").should be_true
    end

    it "keeps the QL reference to its own rows" do
      ov = HelpPopupOverlay.query_reference
      h = OverlayHarness.new(ov)
      begin_search(h)
      h.type("race")
      ov.rows.any? { |r| r.a == HelpView::ACTIONS_HEAD }.should be_false
    end

    it "owns the caret only while search is active, including IME preedit" do
      # `Screen#desired_cursor` is last-writer-wins per frame and the tab body draws first, so
      # browse must CLEAR an editor caret underneath; `/` then places it on this card.
      area = OverlayHarness::DEFAULT_AREA
      ov = shortcuts
      screen = Screen.new(MemoryBackend.new(area.w, area.h))
      screen.cursor(0, 0) # stand in for the filter bar drawn underneath this frame
      ov.render(screen, area)
      screen.desired_cursor.should be_nil

      h = OverlayHarness.new(ov)
      begin_search(h)
      h.preedit("한")
      screen = Screen.new(MemoryBackend.new(area.w, area.h))
      screen.cursor(0, 0)
      ov.render(screen, area)
      box = ov.overlay_box(area).not_nil!
      screen.desired_cursor.should eq({box.x + 2 + "search › ".size + Screen.draw_width("한"), box.y + 1})
    end

    it "says so when nothing matches, instead of drawing an empty card" do
      ov = shortcuts
      h = OverlayHarness.new(ov)
      begin_search(h)
      h.type("zzzznotathing")
      ov.rows.should be_empty
      h.rendered?("No matching help entries").should be_true
      h.rendered?("Esc   Clear search").should be_true
      h.press(Termisu::Input::Key::Escape).should eq(:open)
      ov.rows.should_not be_empty
    end
  end

  it "drops the pane's caret when the card cannot be drawn at all" do
    # The QL card opens with `?` straight off a filter bar, so the pane underneath is very
    # often an editor with a live caret. `render_filter` clears it on the drawn path, but the
    # too-small path returns before ever reaching it — and the shell hands the hardware cursor
    # to whatever `desired_cursor` last held, so the caret blinks through the degraded line.
    screen = Screen.new(MemoryBackend.new(40, 6))
    screen.cursor(3, 1)
    shortcuts.render(screen, Rect.new(0, 0, 40, 6))
    screen.desired_cursor.should be_nil
  end

  describe "key routing" do
    it "advertises only available routes and follows the command modifier" do
      old = Gori::Settings.command_modifier
      ov = shortcuts(:notes)
      ov.footer_text.should_not contain("Palette")
      ov.on_palette = -> { nil }
      Gori::Settings.command_modifier = "ctrl"
      ov.footer_text.should contain("Ctrl+P:Palette")
      status = Chrome.status_row(ov.shortcut_hints, ov.title, 40)
      status.should match(/(Ctrl\+P|\^P):Palette/)
      status.should contain("Esc:Close")
      Gori::Settings.command_modifier = "alt"
      ov.footer_text.should contain("#{Gori::Hotkeys.alt_key_name(Gori::Verb::OsProfile.active)}+P:Palette")
    ensure
      Gori::Settings.command_modifier = old if old
    end

    it "hops to the palette on ^P" do
      ov = shortcuts
      hopped = 0
      ov.on_palette = -> { hopped += 1; nil }
      OverlayHarness.new(ov).press(Termisu::Input::Key::LowerP, 'p', ctrl: true).should eq(:open)
      hopped.should eq(1)
      ov.query.should be_empty
    end

    # Bare `?` opens this card, so `?` again is the way on to the Help tab — but only while
    # browsing: in search it is a character like any other.
    it "leaves for the Help tab on `?`, and types it while searching" do
      ov = shortcuts
      full = 0
      ov.on_full = -> { full += 1; nil }
      h = OverlayHarness.new(ov)
      ov.footer_text.should contain("?:Help tab")
      h.press(Termisu::Input::Key::Slash, '?')
      full.should eq(1)
      begin_search(h)
      h.press(Termisu::Input::Key::Slash, '?')
      full.should eq(1)
      ov.query.should eq("?")
    end

    # A paste is typed key by key. Over a read-only card a pasted `?` would close it and
    # switch tabs, and a pasted `/` would open the search: only the search box takes one.
    it "takes a paste only into the search box" do
      ov = shortcuts
      h = OverlayHarness.new(ov)
      ov.takes_pasted?(ev('?')).should be_false
      begin_search(h)
      ov.takes_pasted?(ev('?')).should be_true
    end

    it "offers no Help-tab key on a card that has nowhere to go" do
      ov = HelpPopupOverlay.query_reference
      ov.footer_text.should_not contain("Help tab")
      OverlayHarness.new(ov).press(Termisu::Input::Key::Slash, '?').should eq(:open)
    end

    it "drops every OTHER ctrl chord instead of typing its letter into search" do
      # This is what `!ev.ctrl? && !ev.alt?` on the printable arm buys, and it is NOT what the
      # ^P example above proves: ^P is claimed by an earlier arm, so that one passes with or
      # without the guard. The real hazard is the rest of the alphabet — `Event::Key#char`
      # falls back to `key.to_char`, so ^K arrives carrying 'k' and an unguarded arm silently
      # types it. ^K/^X/^R are muscle memory in six scopes; every one of them would land here
      # as filter text.
      ov = shortcuts
      h = OverlayHarness.new(ov)
      begin_search(h)
      h.press(Termisu::Input::Key::LowerK, 'k', ctrl: true)
      h.press(Termisu::Input::Key::LowerX, 'x', ctrl: true)
      h.press(Termisu::Input::Key::LowerR, 'r', alt: true)
      ov.query.should be_empty
      ov.rows.size.should eq(HelpView.shortcut_rows(registry).size)
    end

    it "ignores direct typing in browse, then types it after /" do
      ov = shortcuts
      h = OverlayHarness.new(ov)
      h.press(Termisu::Input::Key::LowerA, '/', ctrl: true)
      h.press(Termisu::Input::Key::LowerA, '/', alt: true)
      ov.searching?.should be_false
      ov.query.should be_empty
      h.press(Termisu::Input::Key::LowerP, 'p')
      ov.query.should be_empty
      begin_search(h)
      h.press(Termisu::Input::Key::LowerP, 'p')
      ov.query.should eq("p")
    end

    it "treats j/k/g/G as text while search is active" do
      ov = shortcuts
      h = OverlayHarness.new(ov)
      begin_search(h)
      h.type("gjkG")
      ov.query.should eq("gjkG")
    end

    it "reopens on the new tab without carrying over search or a previous keymap" do
      old = Gori::Settings.keymap_overrides
      view = HelpView.new(registry)
      narrow = Layout.compute(40, 24).body
      first = OverlayHarness.new(HelpPopupOverlay.shortcuts(view, :history), area: narrow)
      first.rendered?("HISTORY").should be_true
      begin_search(first)
      first.type("hex")
      first.render
      popup = HelpPopupOverlay.shortcuts(view, :intercept)
      popup.searching?.should be_false
      OverlayHarness.new(popup, area: narrow).rendered?("Condition").should be_true
      reopened = HelpPopupOverlay.shortcuts(view, :repeater)
      OverlayHarness.new(reopened).rendered?("send the request").should be_true

      Gori::Settings.keymap_overrides = {"intercept.filter" => ["ctrl-y"]}
      view.reload(registry)
      updated = HelpPopupOverlay.shortcuts(view, :intercept)
      screen = OverlayHarness.new(updated, area: narrow).render
      (narrow.y...narrow.bottom).map { |i| screen.row(i) }.find!(&.includes?("Condition")).should contain("Ctrl+Y")
    ensure
      Gori::Settings.keymap_overrides = old if old
    end

    it "restores the same section when a search spans a resize" do
      popup = shortcuts(:intercept)
      wide = OverlayHarness.new(popup)
      wide.rendered?("Condition").should be_true
      begin_search(wide)
      wide.type("hex")
      narrow = OverlayHarness.new(popup, area: Layout.compute(40, 24).body)
      narrow.rendered?("Condition").should be_false
      narrow.press(Termisu::Input::Key::Escape)
      narrow.rendered?("Condition").should be_true
    end

    it "cancels search to its original scroll before a later esc closes" do
      ov = shortcuts(:help)
      h = OverlayHarness.new(ov)
      h.wheel(3)
      ov.scroll.should eq(3)
      begin_search(h)
      h.type("hex")
      h.press(Termisu::Input::Key::Escape).should eq(:open)
      ov.searching?.should be_false
      ov.query.should be_empty
      ov.scroll.should eq(3)
      h.press(Termisu::Input::Key::Escape).should eq(:closed)
    end

    it "stays open on enter in browse and search" do
      OverlayHarness.new(shortcuts).press(Termisu::Input::Key::Escape).should eq(:closed)
      # Read-only: there is nothing to commit, and a :commit here would let a stray Enter
      # close a card the operator is still reading.
      h = OverlayHarness.new(shortcuts)
      h.press(Termisu::Input::Key::Enter).should eq(:open)
      begin_search(h)
      h.press(Termisu::Input::Key::Enter).should eq(:open)
      h.overlay.as(HelpPopupOverlay).searching?.should be_true
      h.commits.should eq(0)
    end

    it "scrolls with the arrows, the page keys and the wheel" do
      ov = shortcuts(:help) # starts at the top
      h = OverlayHarness.new(ov)
      ov.scroll.should eq(0)
      h.press(Termisu::Input::Key::Down)
      ov.scroll.should eq(1)
      # Drawn first, because the shell always draws before the next key arrives and the page
      # size is only knowable on that path (see page_step). Without this the step falls back to
      # the pre-first-frame seed, which is what the raw numbers below would otherwise pin.
      h.render
      h.press(Termisu::Input::Key::PageDown)
      # ⇞/⇟ must move a real page, not a hardcoded guess — the hint says "page". The card in
      # DEFAULT_AREA (80x24) is 22 rows tall, leaving 18 list rows under the filter bar and
      # divider, so a page is 17 (one row of overlap) on top of the 1 from ↓.
      ov.scroll.should eq(18)
      h.press(Termisu::Input::Key::Home)
      ov.scroll.should eq(0)
      h.wheel(3)
      ov.scroll.should eq(3)
    end
  end

  it "does not leave a sliver of the pane underneath around a card at its widest" do
    # At 80 columns the card stops two short of the body on each side. The pane's own frame,
    # scrollbar and cursor bar showed through that margin as a second box around this one.
    area = Rect.new(0, 0, 80, 24)
    mb = MemoryBackend.new(80, 24)
    screen = Screen.new(mb)
    24.times { |y| screen.text(0, y, "#" * 80, Theme.text, Theme.bg) }
    shortcuts.render(screen, area)
    (0...24).each { |y| mb.row(y).should_not contain("#"), "row #{y} still shows the pane underneath" }
  end

  it "keeps the pane in view beside a card that has room to spare" do
    area = Rect.new(0, 0, 200, 24)
    mb = MemoryBackend.new(200, 24)
    screen = Screen.new(mb)
    24.times { |y| screen.text(0, y, "#" * 200, Theme.text, Theme.bg) }
    shortcuts.render(screen, area)
    mb.row(12).should start_with("#")
  end

  it "degrades to a one-line notice rather than a broken card on a short terminal" do
    # Height-constrained, which is the case an operator actually hits (a wide, short pane).
    # The line names its own escape because it is the only thing on screen — the one
    # placement `overlay_hint_placement_spec` exempts from the hint-lives-in-`hint` rule.
    short = Rect.new(0, 0, 60, 6)
    ov = shortcuts
    ov.overlay_box(short).should be_nil
    OverlayHarness.new(ov, area: short).rendered?("esc to close").should be_true
  end

  it "refuses the card rather than truncating rows when the pane is too narrow" do
    narrow = Rect.new(0, 0, 30, 24)
    shortcuts.overlay_box(narrow).should be_nil
  end

  it "is wide enough for the longest row on both pages" do
    # The point of the popup is reading the sentence that explains a key, so a card that cuts
    # the longest one has failed at its only job. `draw_row` hands a description `w - 27`
    # columns on the Shortcuts page — 2 pad + KEY_W + KEY_GAP left, 1 + two borders right.
    #
    # This fails when someone adds a description longer than the card, which is the moment to
    # decide between a shorter sentence and a wider card — not six months later when an
    # operator finds the row that trails off into `…`.
    shortcut_desc = HelpView.shortcut_rows(registry).select(&.kind.== :item).max_of(&.b.size)
    shortcut_desc.should be <= HelpPopupOverlay::MAX_W - 2 - 2 - HelpView::KEY_W - HelpView::KEY_GAP - 1

    query_desc = HelpView.query_rows.select(&.kind.== :item).max_of(&.b.size)
    query_desc.should be <= HelpPopupOverlay::MAX_W - 2 - 2 - HelpView::QUERY_KEY_W - HelpView::KEY_GAP - 1
  end
end

# The `?`-opens-the-QL-reference key, which lives on the three filter bars rather than on the
# overlay. Driven as a predicate because a controller needs a Host, and a Host needs the Runner,
# which needs a live tty — the same reason OverlayHarness exists for the modal tier.
describe "the QL reference key on a filter bar" do
  it "fires on `?` when the bar is empty" do
    TabController.ql_help_key?(ev('?'), "").should be_true
  end

  it "types a literal `?` once anything has been typed" do
    # EMPTY buffer only, not "after whitespace": `?id=` is a plausible free-text search on a
    # proxy, and a trigger state the operator cannot see is worse than one that only fires
    # from a visibly empty bar.
    TabController.ql_help_key?(ev('?'), "host:acme").should be_false
    TabController.ql_help_key?(ev('?'), "host:acme ").should be_false
  end

  it "ignores every other key, and `?` carried by a modifier" do
    TabController.ql_help_key?(ev('a'), "").should be_false
    TabController.ql_help_key?(ev('/'), "").should be_false
    TabController.ql_help_key?(ev('?', ctrl: true), "").should be_false
    TabController.ql_help_key?(ev('?', alt: true), "").should be_false
  end

  it "is wired into every bar, above each printable arm" do
    # History, Sitemap, Issues and Probe share `TabController#handle_ql_bar_key`; Intercept keeps
    # its own. The failure mode is a partial fix: one bar answers `?` and another silently types
    # it. Source-scanned because there is no way to reach a controller without the Runner.
    tui = File.join(__DIR__, "..", "..", "src", "gori", "tui")
    %w[history_controller sitemap_controller issues_controller probe_controller].each do |name|
      File.read(File.join(tui, "controllers", "#{name}.cr")).includes?("handle_ql_bar_key").should be_true,
        "#{name}.cr no longer routes its `/` bar through TabController#handle_ql_bar_key"
    end
    %w[tab_controller controllers/intercept_controller].each do |name|
      src = File.read(File.join(tui, "#{name}.cr"))
      src.includes?("TabController.ql_help_key?").should be_true,
        "#{name}.cr never consults ql_help_key? — its filter bar still types the `?`"
      # Above the `else` that inserts the char, or the guard never runs.
      help_at = src.index("TabController.ql_help_key?").not_nil!
      insert_at = src.index("query_insert(c)").not_nil!
      help_at.should be < insert_at, "#{name}.cr checks ql_help_key? below its printable arm"
    end
  end

  it "is advertised on the cold hint of a bar that has it, and only there" do
    QuerySuggest.cold_hint(help_key: true).includes?("? reference").should be_true
    # The Colormarker rule form shares this generator for its `when:` band, where `?` is just
    # a character — advertising the key there would be a lie.
    QuerySuggest.cold_hint.includes?("? reference").should be_false
  end

  it "does not push `-term excludes` off a narrow bar to make room for itself" do
    # `fits?`/the shrink loop protect `-term excludes` BY INDEX, so anything inserted ahead of
    # it moves it right on every surface at once — and none of the three bars passes `width`,
    # so the loop cannot claw it back. Leading with the chip cost 16 columns and newly cut the
    # token off on terminals 84-99 wide. The new chip goes BEHIND it instead.
    plain = QuerySuggest.cold_hint
    with_key = QuerySuggest.cold_hint(help_key: true)
    with_key.index("-term excludes").should eq(plain.index("-term excludes"))
    with_key.index("? reference").not_nil!.should be > with_key.index("-term excludes").not_nil!
  end
end

describe "Help scrollbar" do
  it "scrolls only the popup while it covers a registered body" do
    popup = shortcuts
    popup.move(-popup.scroll) # shortcuts opens at the active tab's section
    area = Rect.new(0, 0, 100, 21)
    box = popup.overlay_box(area).not_nil!
    bars = Scrollbars.new
    screen = Screen.new(MemoryBackend.new(100, 21))
    screen.scrollbars = bars
    Frame.scroll_gauge(screen, area.inset(1, 1), 100, 0, false) { fail "body scrolled" }
    bars.clear
    popup.render(screen, area)
    bars.press(99, 4) { fail "body clicked" }.should be_false
    bars.press(box.right - 2, box.y + 3) { fail "popup track" }.should be_true
    bars.drag(box.bottom)
    popup.scroll.should be > 0
    bars.cancel
    bars.clear
    popup.render(screen, area)
    bars.press(box.right - 1, box.y + 3) { fail "popup track" }.should be_true
    popup.scroll.should eq(0)
  end
end

private class CountedGuideForSpec < Gori::Tui::HelpView
  getter reads = 0

  def actions : Array(Gori::Tui::HelpView::Row)
    @reads += 1
    super
  end
end

describe HelpPopupOverlay do
  it "waits for a text search before loading the action list" do
    guide = CountedGuideForSpec.new
    overlay = HelpPopupOverlay.shortcuts(guide, :notes)
    overlay.handle_key(ev('/'))
    overlay.handle_key(ev('n'))
    guide.reads.should eq(0)
    overlay.handle_key(ev('o'))
    guide.reads.should eq(1)
    overlay.backspace
    guide.reads.should eq(1)
    HelpView.search_rows(guide.rows, "NOTES", shortcuts: true, help: guide)
    HelpView.search_rows(guide.rows, "Page Down", shortcuts: true, help: guide)
    guide.reads.should eq(1)
  end

  it "counts matching items separately from headings, gaps and actions" do
    entries = [
      HelpView::Row.new(:head, "HELP", ""),
      HelpView::Row.new(:item, "a", "Open"),
      HelpView::Row.new(:gap, "", ""),
      HelpView::Row.new(:item, "b", "Open document"),
      HelpView::Row.new(:head, HelpView::ACTIONS_HEAD, ""),
      HelpView::Row.new(:item, "c", "Open folder"),
    ]
    overlay = HelpPopupOverlay.query_reference("HELP", entries)
    harness = OverlayHarness.new(overlay, area: Rect.new(0, 0, 90, 18))
    harness.render.contains?("3 rows").should be_true
    begin_search(harness)
    harness.type("open")
    harness.render.contains?("2 of 3 · 1 action").should be_true
    harness.type(" xyz")
    harness.render.contains?("0 of 3").should be_true
  end

  it "clears only the covered pane margins and preserves context outside a capped card" do
    overlay = HelpPopupOverlay.query_reference("HELP", [HelpView::Row.new(:item, "k", "Edit")])
    output = MemoryBackend.new(160, 22)
    screen = Screen.new(output)
    [80, 130, 131, 144].each do |width|
      area = Rect.new(3, 1, width, 18)
      screen.fill(Rect.new(0, 0, 160, 22), Theme.accent_bg)
      overlay.render(screen, area)
      expected = width <= 130 ? Theme.bg : Theme.accent_bg
      output.bg_at(area.x, area.y).should eq(expected)
      output.bg_at(area.x + 1, area.y + 4).should eq(expected)
      output.bg_at(area.right - 1, area.y + 3).should eq(expected)
      output.bg_at(area.x + 4, area.bottom - 1).should eq(expected)
      output.bg_at(area.x - 1, area.y).should eq(Theme.accent_bg)
      output.bg_at(area.right, area.bottom - 1).should eq(Theme.accent_bg)
    end
  end
end

describe HelpPopupOverlay do
  it "restores the full shortcut count after a filtered popup and cancellation" do
    popup = shortcuts(:notes)
    total = popup.rows.count { |row| row.kind == :item }
    backend = MemoryBackend.new(126, 28)
    screen = Screen.new(backend)
    rect = Rect.new(0, 0, 126, 28)
    popup.render(screen, rect)
    backend.row(1).should contain("#{total} rows")
    popup.handle_key(ev('/'))
    popup.handle_key(ev('e'))
    popup.render(screen, rect)
    backend.row(1).should contain(" of #{total}")
    popup.handle_key(Termisu::Event::Key.new(Termisu::Input::Key::Escape))
    popup.render(screen, rect)
    backend.row(1).should contain("#{total} rows")
  end

  it "recounts a supplied reference table if its caller edits it" do
    rows = [HelpView::Row.new(:item, "a", "A")]
    popup = HelpPopupOverlay.query_reference("Guide", rows)
    backend = MemoryBackend.new(80, 18)
    screen = Screen.new(backend)
    rect = Rect.new(0, 0, 80, 18)
    popup.render(screen, rect)
    backend.row(1).should contain("1 rows")
    rows << HelpView::Row.new(:item, "b", "B")
    popup.render(screen, rect)
    backend.row(1).should contain("2 rows")
  end
end
