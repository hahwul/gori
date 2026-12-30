require "../spec_helper"
require "../support/memory_backend"

include Gori::Tui

private def help_view_key(char : Char) : Termisu::Event::Key
  Termisu::Event::Key.new(Termisu::Input::Key.from_char(char), char: char)
end

# Each SECTIONS item beside the row `shortcut_rows` rendered for it. Paired by position, not by
# text: several descriptions repeat across sections (the Copy rows, the two rule lists).
private def help_item_rows(registry : Gori::Verb::Registry?) : Array({String, HelpView::Item, HelpView::Row})
  items = HelpView::SECTIONS.flat_map { |(title, its)| its.select(&.visible?(registry)).map { |i| {title, i} } }
  rows = HelpView.shortcut_rows(registry).select(&.kind.== :item)
  rows.size.should eq(items.size)
  items.zip(rows).map { |((title, item), row)| {title, item, row} }
end

describe Gori::Tui::HelpView do
  it "finds current Settings routes by their previous names" do
    rows = HelpView.shortcut_rows(Gori::Verbs.registry)
    {"preferences" => "Settings ·", "hotkeys" => "Settings: Key Bindings"}.each do |query, label|
      hits = HelpView.search_rows(rows, query, shortcuts: true)
      hits.any?(&.b.includes?(label)).should be_true
    end
  end

  it "finds a row by the words its action answers to in the palette" do
    rows = HelpView.shortcut_rows(Gori::Verbs.registry)
    HelpView.search_rows(rows, "csrf", shortcuts: true).any?(&.b.includes?("copy as…")).should be_true
    HelpView.search_rows(HelpView.shortcut_rows(nil), "csrf", shortcuts: true).should be_empty
  end

  it "keeps a long description beside its key and wraps wide text in terminal cells" do
    text = "전송 " * 12 + "완료"
    row = HelpView::Row.new(:item, "v", text, Shortcut.new("v", "v"), "v")
    lines, _ = HelpView::ShortcutLines.new.layout([row], 60, 0)
    lines.first.b.should start_with("전송")
    lines.first.kind.should eq(:item)
    lines.last.kind.should eq(:continuation)
    lines.map(&.b).join(" ").should eq(text)
    lines.each { |line| Screen.draw_width(line.b).should be <= 60 - HelpView::ShortcutLines.indent(60) - 1 }
    narrow, _ = HelpView::ShortcutLines.new.layout([row], 30, 0)
    narrow.first.b.should start_with("전송")
    narrow.map(&.b).join(" ").should eq(text)
    narrow[1].b.size.should be > narrow.first.b.size
  end

  it "renders the grouped shortcut sections" do
    view = HelpView.new
    height = HelpView.shortcut_rows(nil).size * 2
    backend = MemoryBackend.new(100, height)
    view.render(Screen.new(backend), Rect.new(0, 0, 100, height))

    backend.contains?("GLOBAL").should be_true
    backend.contains?("command palette").should be_true
    backend.contains?("MOUSE").should be_true
    backend.contains?("REPEATER").should be_true
    backend.contains?("rename").should be_true  # the new sub-tab rename shortcut is documented
    backend.contains?("DECODER").should be_true # the Decoder tab cheat-sheet
  end

  # NOT `item.key`. An Item carrying a `verb_id` has its key column REPLACED by
  # `Gori::Hotkeys.binding_label` in `build_rows`, so the literal in SECTIONS is only the fallback
  # for a registry-less render — asserting it passes just as happily when the verb is bound to
  # something else entirely, which makes it a spec about a string rather than about the sheet.
  # These read the resolved label, with "" as the fallback so a miss is empty rather than
  # accidentally equal to the literal it was meant to check.
  it "documents the direct History deletion shortcuts, resolved from the live keymap" do
    registry = Gori::Verbs.registry
    history = HelpView::SECTIONS.find { |(title, _)| title == "HISTORY" }.not_nil![1]
    history.find { |item| item.verb_id == "history.delete" }.should_not be_nil
    history.find { |item| item.verb_id == "history.clear" }.should_not be_nil

    Gori::Hotkeys.binding_label(registry, "history.delete", "").should eq("d")
    Gori::Hotkeys.binding_label(registry, "history.clear", "").should eq("⇧X")

    # The literal still gets ONE assertion, because it is still reachable code: `HelpView.new`
    # takes an optional registry and `shortcut_rows(nil)` renders `item.key` verbatim. It is
    # asserted here as "agrees with the resolved label", not on its own — a bare `eq("⇧X")` is
    # what let this spec pass while the chord moved.
    HelpView.shortcut_rows(nil).find(&.b.includes?("clear all History flows"))
      .not_nil!.a.should eq(Gori::Hotkeys.binding_label(registry, "history.clear", ""))
  end

  # A key column of `^P`, five times over, said nothing about which palette entry to pick.
  # Each chordless row spells `^P → <title>` across its two columns, with the title the
  # palette actually lists, so typing it finds the row.
  it "names the palette entry on every chordless ^P row" do
    registry = Gori::Verbs.registry
    help_item_rows(registry).each do |(title, item, row)|
      next unless title == "GLOBAL" && row.a == "^P →"
      id = item.verb_id.should_not be_nil
      row.b.should start_with("#{registry[id].title} — ")
    end
    help_item_rows(registry).count { |(title, _, row)| title == "GLOBAL" && row.a.starts_with?("^P") }.should eq(6)
    HelpView.shortcut_rows(registry).none?(&.b.includes?("hold-mode")).should be_true
  end

  it "names the pending and all actions in the order of their Authorize shortcuts" do
    registry = Gori::Verbs.registry
    ids = {"authorize.run", "authorize.run-all"}
    keys = ids.map { |id| Gori::Hotkeys.binding_label(registry, id, "") }.join(" · ")
    _, _, row = help_item_rows(registry).find! { |(section, _, r)| section == "AUTHORIZE" && r.a == keys }
    row.b.should eq(ids.map { |id| registry[id].title.downcase }.join(" · "))
  end

  it "names the clear-all chord in every tab that has one" do
    registry = Gori::Verbs.registry
    rows = help_item_rows(registry)
    {"HISTORY" => "history.clear", "ISSUES" => "issues.clear", "PROBE" => "probe.clear",
     "AUTHORIZE" => "authorize.clear", "ACTIVITY" => "activity.clear"}.each do |section, id|
      _, _, row = rows.find! { |(name, item, _)| name == section && item.verb_id == id }
      row.a.should eq("⇧X"), id
      row.b.should contain("clear"), id
    end
  end

  # Composite rows (`^R · ^X` run/stop) and the tab summaries name their chords as
  # `{verb.id}` tokens now. Two things keep that honest: every token must name a verb the
  # registry binds to SOMETHING (a typo would otherwise print as a literal `{sitemap.qeury}`),
  # and a rebind has to reach both columns — the key column of a composite row and the
  # description of a summary row — the way it already reached the single-verb-id rows.
  describe "{verb.id} tokens" do
    it "all name a registered verb that has a default chord, and none survive expansion" do
      registry = Gori::Verbs.registry
      seen = 0
      HelpView::SECTIONS.each do |(title, items)|
        items.each do |item|
          "#{item.key} #{item.desc}".scan(Gori::Hotkeys::VERB_TOKEN_RE).each do |m|
            id = m[1]
            seen += 1
            registry[id]?.should_not be_nil, "#{title}: {#{id}} is not a registered verb"
            Gori::Hotkeys.default_for(registry, id, "auto").should_not be_nil, "#{title}: {#{id}} has no default chord to print"
          end
        end
      end
      seen.should be > 20 # the rollout put tokens on the composite rows; a sweep that drops them all is a regression
      HelpView.shortcut_rows(registry).each do |row|
        "#{row.a} #{row.b}".should_not match(Gori::Hotkeys::VERB_TOKEN_RE)
      end
    end

    it "follow a rebind in the key column and in a summary row's description" do
      registry = Gori::Verbs.registry
      prev = Gori::Settings.keymap_overrides
      begin
        Gori::Settings.keymap_overrides = {"comparer.pick-a" => ["shift-a"], "sitemap.query" => ["shift-q"]}
        rows = HelpView.shortcut_rows(registry)
        rows.find(&.b.==("pick flow A · flow B")).not_nil!.a.should eq("⇧A · b")
        rows.find(&.a.==("Sitemap")).not_nil!.b.should start_with("↑/↓ · ⇧Q filter")
      ensure
        Gori::Settings.keymap_overrides = prev
      end
      # And back to the defaults once the override is gone — the sheet is rebuilt per call.
      HelpView.shortcut_rows(registry).find(&.b.==("pick flow A · flow B")).not_nil!.a.should eq("a · b")
    end

    it "keeps a visible key column and the entire title of long palette routes" do
      registry = Gori::Verbs.registry
      rows = HelpView.shortcut_rows(registry)
      rows.each do |row|
        next unless row.shortcut
        label = row.key_label.not_nil!
        Screen.draw_width(label).should be <= HelpView::KEY_W
      end
      title = registry["repeater.grpc-json-edit"].title
      route = rows.find!(&.b.starts_with?(title))
      route.key_label.should eq("Ctrl+P →")
    end

    # The key cell is KEY_W wide and cut with `…` past it; two menu routes in one cell came out
    # as `space → s · space →…`, naming neither key in full.
    it "fits every space-menu route's key cell in KEY_W" do
      HelpView.shortcut_rows(Gori::Verbs.registry).each do |row|
        next unless row.kind == :item && row.a.includes?("space →")
        {row.a, Screen.display_width(row.a) <= HelpView::KEY_W}.should eq({row.a, true})
      end
    end

    # `>` was free before #1295, so a user may have put a Global verb there, which then wins
    # the key on every tab (`Keymap.global_claims`). Help must not keep promising the bare
    # `>` for the Send card; `space >` is what still opens it.
    it "stops naming the bare > for Send flow to… once a Global rebind took it" do
      registry = Gori::Verbs.registry
      send_row = ->(rows : Array(HelpView::Row)) { rows.find(&.b.starts_with?("send flow to… card")).not_nil! }
      send_row.call(HelpView.shortcut_rows(registry)).a.should eq(">")
      prev = Gori::Settings.keymap_overrides
      begin
        Gori::Settings.keymap_overrides = {"nav.next-tab" => [">"]}
        send_row.call(HelpView.shortcut_rows(registry)).a.should eq("space → >")
      ensure
        Gori::Settings.keymap_overrides = prev
      end
    end

    it "moves the READ letter of every Copy pair and keeps the pinned ^Y" do
      registry = Gori::Verbs.registry
      ids = %w[repeater.copy fuzzer.copy jwt.copy cookie.copy]
      prev = Gori::Settings.keymap_overrides
      begin
        Gori::Settings.keymap_overrides = ids.to_h { |id| {id, ["shift-y"]} }
        rows = HelpView.shortcut_rows(registry)
        copy_rows = rows.select(&.b.starts_with?("copy selection/pane"))
        copy_rows.size.should eq(ids.size)
        copy_rows.map(&.a).uniq!.should eq(["⇧Y · ^Y"])
        copy_rows.each(&.b.should(contain("⇧Y in READ")))
        Gori::Settings.keymap_overrides = ids.to_h { |id| {id, [] of String} }
        pinned = HelpView.shortcut_rows(registry).select(&.b.starts_with?("copy selection/pane"))
        pinned.size.should eq(ids.size)
        pinned.each do |row|
          row.key_label.should eq("Ctrl+Y")
          row.b.should_not contain("`y`")
          row.b.should contain("READ")
        end
      ensure
        Gori::Settings.keymap_overrides = prev
      end
      HelpView.shortcut_rows(registry).select(&.b.starts_with?("copy selection/pane")).map(&.a).uniq!.should eq(["y · ^Y"])
    end

    it "does not advertise a displaced copy chord, even when both defaults are taken" do
      registry = Gori::Verbs.registry
      prev = Gori::Settings.keymap_overrides
      begin
        {false, true}.each do |both|
          overrides = {"jwt.cycle-alg" => ["ctrl-y"]}
          overrides["jwt.toggle-mode"] = ["y"] if both
          Gori::Settings.keymap_overrides = overrides
          pin = Gori::Verb::Chord.new("y", ctrl: true)
          Gori::Hotkeys.build_keymap(registry).lookup_in(pin, Gori::Verb::Scope::Jwt).should eq("jwt.cycle-alg")
          rows = HelpView.shortcut_rows(registry)
          row = HelpView.search_rows(rows, "copy selection/pane", shortcuts: true, preferred: "JWT")[1]
          row.shortcut.should eq(Shortcut.guide(registry, "jwt.copy"))
          row.b.should_not contain("^Y")
        end
      ensure
        Gori::Settings.keymap_overrides = prev
      end
    end
  end

  # #1274: a verb-id row whose verb has no chord printed its hand-written `space → X` without
  # any check, and three had drifted — Tag subtab said `a` (the menu said `t`), gRPC reframe
  # said `F` (it was `R`), and one row named `oast.promote`, a verb that never existed.
  describe "space-menu paths" do
    it "names only registered verbs" do
      registry = Gori::Verbs.registry
      ids = HelpView::SECTIONS.flat_map { |(_, items)| items.compact_map(&.verb_id) }
      ids.size.should be > 50 # the sheet still carries its verb-id rows
      ids.reject { |id| registry[id]? }.should be_empty
    end

    it "prints a menu-only verb's menu path from the registry, and the chord for the rest" do
      registry = Gori::Verbs.registry
      menu_only = 0
      help_item_rows(registry).each do |(title, item, row)|
        next unless id = item.verb_id
        want = if chord = Gori::Hotkeys.binding_for(registry, id)
                 Gori::Hotkeys.display_label(chord)
               else
                 menu_only += 1
                 Gori::Hotkeys.route(registry, id) || item.key
               end
        row.a.should eq(Gori::Hotkeys.retag(want)), "#{title}: #{id}"
      end
      menu_only.should be > 5
    end

    # The class, not the rows: every `space → X` (or `space → > f`, a family member one level
    # down) anywhere on the rendered sheet must be the menu path of a verb that row names — by
    # verb id or by a `{space:…}` token. A literal letter typed into SECTIONS names no verb, so
    # it fails here whether or not it is right.
    it "never prints a menu letter the row's own verbs do not carry" do
      registry = Gori::Verbs.registry
      seen = 0
      help_item_rows(registry).each do |(title, item, row)|
        named = [item.verb_id].compact
        "#{item.key} #{item.desc}".scan(Gori::Hotkeys::SPACE_TOKEN_RE) { |m| named << m[1] }
        paths = named.compact_map { |id| registry.menu_keys(id).try(&.join(' ')) }
        "#{row.a} #{row.b}".scan(/space → (\S(?: [^\s·](?=\s|$))?)/) do |m|
          seen += 1
          paths.should contain(m[1]), "#{title}: `#{row.a}` prints space → #{m[1]}"
        end
        "#{row.a} #{row.b}".should_not contain("{space:")
      end
      seen.should be > 15
    end

    it "reads as the space menu, never a raw token, without a registry" do
      HelpView.shortcut_rows(nil).each { |r| "#{r.a} #{r.b}".should_not contain("{space:") }
      HelpView.shortcut_rows(nil).find(&.b.==("tag the active sub-tab (or every marked one)"))
        .not_nil!.a.should eq(Gori::Hotkeys::MENU_PATH_FALLBACK)
    end
  end

  describe "the Query page" do
    it "renders the whole language, built from the parser's own tables" do
      view = HelpView.new
      backend = MemoryBackend.new(100, 120)
      view.render_query(Screen.new(backend), Rect.new(0, 0, 100, 120))

      backend.contains?("SYNTAX").should be_true
      backend.contains?("FIELDS").should be_true
      backend.contains?("WORTH KNOWING").should be_true

      # Every field QL offers, with its meaning — not a hand-kept subset. This is the page the
      # one-row hints delegate to, so it is the one place that must be complete.
      Gori::QL::FIELDS.each do |name|
        backend.contains?("#{name}:").should be_true, "Query page is missing `#{name}:`"
      end
      backend.contains?(Gori::QL::FIELD_HELP["resp.body"]).should be_true

      # ...the operators, which no field list can show...
      backend.contains?("-path:/static").should be_true
      backend.contains?("NOT (host:cdn OR host:img)").should be_true
      # ...the spellings QL accepts but does not offer...
      backend.contains?("res.body:").should be_true
      # ...and the ways a query can look clean without having looked.
      backend.contains?("binary bodies").should be_true
    end

    it "fits every syntax example in the left column without ellipsis" do
      # The column is widened past the cheat-sheet's KEY_W precisely so an example query is not
      # truncated — `NOT (host:cdn OR ho…` would teach the syntax wrong.
      Gori::QL::SYNTAX_HELP.each do |(example, _)|
        example.size.should be <= HelpView::QUERY_KEY_W, "example too wide: #{example}"
      end
      Gori::QL::CAVEATS.each { |(what, _)| what.size.should be <= HelpView::QUERY_KEY_W }
    end

    it "scrolls independently of the Shortcuts page" do
      # One shared offset would carry the cheat-sheet's position onto this page, where `at_top?`
      # then answers about the wrong page and ↑ pops focus to the strip mid-scroll.
      view = HelpView.new
      view.move(40)
      view.query_at_top?.should be_true
      view.at_top?.should be_false

      view.query_move(3)
      view.query_at_top?.should be_false
    end

    it "clamps to the last screenful rather than scrolling into blank space" do
      view = HelpView.new
      view.query_move(10_000)
      backend = MemoryBackend.new(100, 12)
      view.render_query(Screen.new(backend), Rect.new(0, 0, 100, 12))
      backend.contains?("WORTH KNOWING").should be_true # the last section is still on screen
      backend.contains?("SYNTAX").should be_false       # ...and the first has gone by
    end
  end

  describe "the explicit / search" do
    it "finds navigation keys before prose without changing the Query reference" do
      rows = HelpView.shortcut_rows(Gori::Verbs.registry)
      hits = HelpView.search_rows(rows, "End", shortcuts: true, preferred: "HISTORY")
      hits.first.a.should eq("HISTORY")
      hits[1].a.should eq("Home / End")
      hits[1].b.should contain("sort")
      hits.any?(&.b.includes?("send the flow")).should be_true
      {"PgUp" => {"PageUp", "page up"}, "PgDn" => {"PgDown", "Page Down", "pagedown"},
       "Ctrl+Home" => {"ctrl-home", "^Home"}, "Shift+End" => {"shift-end", "⇧End"},
       "Alt+End" => {"option-end", "⌥End"}}.each do |key, aliases|
        expected = HelpView.search_rows(rows, key, shortcuts: true)
        expected.size.should be > 1, key
        aliases.each { |name| HelpView.search_rows(rows, name, shortcuts: true).should eq(expected), name }
      end
      HelpView.search_rows(rows, "Page Down").should be_empty
      Gori::Verb::Chord.parse("ctrl-home").should be_nil
    end

    it "shows line editing in context and keeps direct tab keys first" do
      rows = HelpView.shortcut_rows(Gori::Verbs.registry)
      {"Ctrl+A", "Ctrl+E", "Ctrl+W", "Ctrl+U"}.each do |query|
        hits = HelpView.search_rows(rows, query, shortcuts: true, preferred: "HISTORY")
        hits[1].b.should contain("filter"), query
      end
      {"Ctrl+Left", "Alt+Right", "Option+Left", "Ctrl+Backspace", "Alt+Backspace"}.each do |query|
        HelpView.search_rows(rows, query, shortcuts: true)[1].b.should contain("word"), query
      end
    end

    it "keeps sub-tab close ahead of History filter editing, including with the Alt alias" do
      previous = Gori::Settings.command_modifier
      %w[ctrl alt].each do |modifier|
        Gori::Settings.command_modifier = modifier
        rows = HelpView.shortcut_rows(Gori::Verbs.registry)
        %w[NOTES REPEATER FUZZER MINER SEQUENCER DECODER JWT COOKIE COMPARER].each do |tab|
          hits = HelpView.search_rows(rows, "Ctrl+W", shortcuts: true, preferred: tab)
          hits.first.a.should eq(tab), "#{tab} with #{modifier}"
          hits[1].b.should contain("close")
          if modifier == "alt"
            HelpView.search_rows(rows, "Alt+W", shortcuts: true, preferred: tab)[1].should eq(hits[1])
          end
        end
        HelpView.search_rows(rows, "Ctrl+W", shortcuts: true, preferred: "HISTORY")[1].b.should contain("filter")
      end
    ensure
      Gori::Settings.command_modifier = previous if previous
    end

    it "shows only the live undo bindings after a modifier change or a displaced Vim key" do
      old = Gori::Settings.editor_keyset
      modifier = Gori::Settings.command_modifier
      overrides = Gori::Settings.keymap_overrides
      registry = Gori::Verbs.registry
      Gori::Settings.command_modifier = "alt"
      Gori::Settings.editor_keyset = "helix"
      rows = HelpView.shortcut_rows(registry)
      undo = HelpView.search_rows(rows, "Ctrl+Z", shortcuts: true)[1]
      undo.a.should eq("⌥Z")
      undo.b.should contain("READ and INS")
      HelpView.search_rows(rows, "Alt+Z", shortcuts: true)[1].should eq(undo)

      # A binding saved under Helix survives switching to Vim and wins over u.
      Gori::Settings.keymap_overrides = {"editor.top" => ["u"]}
      Gori::Settings.editor_keyset = "vim"
      Gori::Hotkeys.binding_for(registry, "editor.undo").should be_nil
      rows = HelpView.shortcut_rows(registry)
      HelpView.search_rows(rows, "u", shortcuts: true, preferred: "NOTES")[1].b.should contain("top of pane")
      undo = HelpView.search_rows(rows, "Ctrl+Z", shortcuts: true)[1]
      undo.a.should eq("⌥Z")
      undo.b.should eq("undo in INS")
    ensure
      Gori::Settings.editor_keyset = old if old
      Gori::Settings.command_modifier = modifier if modifier
      Gori::Settings.keymap_overrides = overrides if overrides
    end

    it "shows only active editor motions and distinguishes READ undo from INS" do
      old = Gori::Settings.editor_keyset
      overrides = Gori::Settings.keymap_overrides
      registry = Gori::Verbs.registry
      Gori::Settings.editor_keyset = "helix"
      view = HelpView.new(registry)
      view.rows.any?(&.b.includes?("top of pane")).should be_false
      HelpView.search_rows(view.rows, "^Z", shortcuts: true)[1].b.should contain("READ")
      Gori::Settings.editor_keyset = "vim"
      view.reload(registry)
      {"g", "Shift+G", "w", "b", "a", "Shift+A", "Shift+I"}.each do |key|
        hits = HelpView.search_rows(view.rows, key, shortcuts: true, preferred: "NOTES")
        hits.first.a.should eq("EDITORS"), key
        hits[1].key_label.should eq(key)
      end
      undo = HelpView.search_rows(view.rows, "u", shortcuts: true, preferred: "NOTES")[1]
      undo.key_label.should eq("u · Ctrl+Z")
      HelpView.search_rows(view.rows, "^Z", shortcuts: true)[1].should eq(undo)
      Gori::Settings.keymap_overrides = {"editor.top" => ["shift-q"]}
      view.reload(registry)
      HelpView.search_rows(view.rows, "Shift+Q", shortcuts: true, preferred: "NOTES")[1].b.should contain("top of pane")
      Gori::Settings.keymap_overrides = {"editor.top" => [] of String}
      view.reload(registry)
      view.rows.any?(&.b.includes?("top of pane")).should be_false
    ensure
      Gori::Settings.editor_keyset = old if old
      Gori::Settings.keymap_overrides = overrides if overrides
    end

    it "puts each tab's single key ahead of incidental letters, including the slash key" do
      rows = HelpView.shortcut_rows(Gori::Verbs.registry)
      Chrome::TABS.each do |tab, label|
        next if tab == :help
        title = label.upcase
        start = HelpPopupOverlay.landing_scroll(rows, tab)
        rows[(start + 1)..].each do |row|
          break if row.kind == :head
          next unless row.key_label.try(&.matches?(/\A[a-z\/]\z/))
          hits = HelpView.search_rows(rows, row.a, shortcuts: true, preferred: title)
          hits.first.a.should eq(title)
          hits[1].should eq(row), "#{title} #{row.a}"
        end
      end
    end

    it "finds the same Help shortcuts by printed, stored and compact modifier names" do
      rows = HelpView.shortcut_rows(Gori::Verbs.registry)
      {"Shift+B" => {"shift-b", "⇧B"}, "Ctrl+R" => {"ctrl-r", "^R"},
       "Ctrl+Y" => {"ctrl-y", "^y"}}.each do |label, aliases|
        expected = HelpView.search_rows(rows, label, shortcuts: true)
        expected.size.should be > 1
        aliases.each do |name|
          HelpView.search_rows(rows, name, shortcuts: true).should eq(expected), name
        end
      end
      HelpView.search_rows(rows, "Shift+B", shortcuts: true)[1].b.should contain("back to live")
      %w[REPEATER FUZZER JWT COOKIE].each do |tab|
        hits = HelpView.search_rows(rows, "ctrl-y", shortcuts: true, preferred: tab)
        hits.first.a.should eq(tab)
        hits[1].b.should contain("copy selection/pane")
      end
    end

    it "ranks compact arrow pairs as keys and keeps their shared Shift modifier" do
      rows = HelpView.shortcut_rows(Gori::Verbs.registry)
      {"↑", "down", "↓"}.each do |query|
        hits = HelpView.search_rows(rows, query, shortcuts: true, preferred: "HISTORY")
        hits.first.a.should eq("HISTORY")
        hits[1].a.should eq("↑/↓ · ↵")
      end
      {"Shift+Right", "⇧←"}.each do |query|
        hits = HelpView.search_rows(rows, query, shortcuts: true, preferred: "REPEATER")
        hits.first.a.should eq("REPEATER")
        hits[1].a.should eq("⇧←/→")
      end
      HelpView.search_rows(rows, "right", shortcuts: true, preferred: "REPEATER")[1].a.should eq("←/→")
    end

    it "keeps both Repeater Ctrl+X actions in sheet order and preserves Query text search" do
      rows = HelpView.shortcut_rows(Gori::Verbs.registry)
      hits = HelpView.search_rows(rows, "ctrl-x", shortcuts: true, preferred: "REPEATER")
      hits.first.a.should eq("REPEATER")
      hits[1].b.should contain("hex-edit")
      hits[2].b.should contain("response")
      query = [HelpView::Row.new(:head, "FIELDS", ""), HelpView::Row.new(:item, "ctrl-x", "text")]
      HelpView.search_rows(query, "Ctrl+X").should be_empty
      HelpView.search_rows(query, "ctrl-x").should eq(query)
    end

    it "removes an entire grapheme when backspacing in the search" do
      view = HelpView.new
      view.handle_search_key(help_view_key('/'), :shortcuts)
      "e\u0301".each_char { |char| view.handle_search_key(help_view_key(char), :shortcuts) }
      view.handle_search_key(Termisu::Event::Key.new(Termisu::Input::Key::Backspace), :shortcuts)
      view.search_query.should be_empty
    end

    it "finds a whole section by name without changing the Query reference" do
      view = HelpView.new(Gori::Verbs.registry)
      view.handle_search_key(help_view_key('/'), :shortcuts)
      "NoTeS".each_char { |char| view.handle_search_key(help_view_key(char)) }
      b = MemoryBackend.new(80, 12)
      view.render(Screen.new(b), Rect.new(0, 0, 80, 12))
      b.row(1).should contain("NOTES")
      b.contains?("edit note").should be_true
      b.contains?("copy selection or whole note").should be_true
      rows = [HelpView::Row.new(:head, "FIELDS", ""), HelpView::Row.new(:item, "status", "code")]
      HelpView.search_rows(rows, "fields").should be_empty
    end

    it "activates from the real Slash key and filters the Shortcuts pane with its heading" do
      view = HelpView.new
      view.handle_search_key(help_view_key('/'), :shortcuts).should be_true
      "toggle capture".each_char { |char| view.handle_search_key(help_view_key(char), :shortcuts) }

      view.searching?.should be_true
      view.search_query.should eq("toggle capture")
      backend = MemoryBackend.new(100, 20)
      view.render(Screen.new(backend), Rect.new(0, 0, 100, 20))
      backend.contains?("GLOBAL").should be_true
      backend.contains?("toggle capture").should be_true
      backend.contains?("command palette").should be_false
    end

    it "searches the Query pane, reports no matches, and ignores direct typing before /" do
      view = HelpView.new
      view.handle_search_key(help_view_key('x'), :query).should be_false
      view.search_query.should be_empty

      view.handle_search_key(help_view_key('/'), :query).should be_true
      "binary bodies".each_char { |char| view.handle_search_key(help_view_key(char), :query) }
      matched = MemoryBackend.new(100, 12)
      view.render_query(Screen.new(matched), Rect.new(0, 0, 100, 12))
      matched.contains?("WORTH KNOWING").should be_true
      matched.contains?("binary bodies").should be_true

      " zzzz".each_char { |char| view.handle_search_key(help_view_key(char), :query) }
      empty = MemoryBackend.new(100, 12)
      view.render_query(Screen.new(empty), Rect.new(0, 0, 100, 12))
      empty.contains?("No matching help entries").should be_true
      empty.contains?("Clear search").should be_true
      strip = MemoryBackend.new(58, 12)
      view.render_query(Screen.new(strip), Rect.new(0, 0, 58, 12), focused: false)
      strip.contains?("Enter   Focus Help").should be_true
      strip.contains?("Clear search").should be_false
    end

    it "restores the pre-search scroll on escape" do
      view = HelpView.new
      view.move(3)
      view.handle_search_key(help_view_key('/'), :shortcuts)
      view.handle_search_key(help_view_key('x'), :shortcuts)
      view.at_top?.should be_true

      escape = Termisu::Event::Key.new(Termisu::Input::Key::Escape)
      view.handle_search_key(escape, :shortcuts).should be_true
      view.searching?.should be_false
      view.search_query.should be_empty
      view.at_top?.should be_false
    end

    it "keeps reload's reset at the top when it cancels an active search" do
      view = HelpView.new
      view.move(3)
      view.handle_search_key(help_view_key('/'), :shortcuts)
      view.reload(Gori::Verbs.registry)

      view.searching?.should be_false
      view.search_query.should be_empty
      view.at_top?.should be_true
    end
  end

  it "gives every workbench tab a section" do
    # Miner, JWT and OAST had none, while Sequencer — also default-hidden — had a full one,
    # so "it's a hidden tab" was never the rule. Three tabs whose whole keyboard surface was
    # missing from the one screen that exists to answer "what can I press here".
    #
    # Title-matched rather than rendered, so a section that scrolls off a short terminal still
    # counts: this is about the CONTENT existing, not about it fitting.
    titles = HelpView::SECTIONS.map { |(t, _)| t }
    %w(REPEATER FUZZER MINER SEQUENCER JWT OAST DECODER COMPARER REWRITER COLORMARKER).each do |tab|
      titles.should contain(tab)
    end
  end

  # `[` / `]` are the global next/prev TAB; the Rewriter's sub-tabs ride the focus ring.
  it "names the key that really switches the Rewriter's sub-tabs" do
    rewriter = HelpView::SECTIONS.find! { |(t, _)| t == "REWRITER" }[1]
    row = rewriter.find!(&.desc.includes?("switch sub-tab"))
    row.key.should eq("↹ / ⇧↹")
  end

  # A colour rule speaks full History QL (`Colormarker`'s STORE tier answers header:/size:/dur:).
  it "does not tell the operator a colour rule refuses header:/size:/dur:" do
    marker = HelpView::SECTIONS.find! { |(t, _)| t == "COLORMARKER" }[1]
    row = marker.find! { |i| i.key == "when:" }
    row.desc.should_not contain("no header")
  end

  it "scrolls — the first section leaves and the last arrives" do
    view = HelpView.new
    short = Rect.new(0, 0, 90, 8)
    view.render(Screen.new(MemoryBackend.new(90, 8)), short)
    view.at_top?.should be_true

    view.move(10_000) # past the end → clamped to the last screenful on render
    after = MemoryBackend.new(90, 8)
    view.render(Screen.new(after), short)
    after.contains?("GLOBAL").should be_false  # scrolled off the top
    after.contains?("OVERLAYS").should be_true # last section now on screen
    view.at_top?.should be_false
  end

  it "renders the About page with brand art, version, author, and GitHub URL" do
    view = HelpView.new
    backend = MemoryBackend.new(80, 40)
    view.render_about(Screen.new(backend), Rect.new(0, 0, 80, 40))

    backend.contains?("gori").should be_true
    backend.contains?("v#{Gori::VERSION}").should be_true
    backend.contains?("hahwul").should be_true
    backend.contains?("Hwan Lee").should be_true
    backend.contains?(Gori::REPOSITORY_URL).should be_true
    # Same ink as the project-picker brand mark. Asserted against Brand::ART itself
    # so restyling the mark can't quietly stop it being drawn: the bottom arc is one
    # unbroken run of glyphs, so it lands in the grid as a single contiguous string.
    # Through `ink`, because ART stores ring membership rather than glyphs — the
    # far ring's marker is painted as a solid block in a dimmer gold, and the
    # backend records glyphs.
    bottom = Brand::ART.last.lstrip.chars.map { |ch| Brand.ink(ch, Theme.focus_gold)[0] }.join
    backend.contains?(bottom).should be_true
  end
end

describe "HelpView chip legend (#1842)" do
  rows = HelpView.shortcut_rows(Gori::Verbs.registry).select(&.kind.== :item)
  row = ->(key : String) { rows.find!(&.a.== key) }

  it "names the header's standing chips and the three states of the capture dot" do
    row.call("header").b.should contain("scope:")
    row.call("header").b.should contain("probe:")
    dot = row.call("● address").b
    %w[green yellow red].each { |state| dot.should contain(state) }
  end

  it "names History's view chip by the key the chip itself shows" do
    view = rows.find!(&.b.includes?(":name chip"))
    view.b.should contain("#{view.a}:name chip")
  end

  it "names the Fuzzer's marker count, Mode formula and DIST chip" do
    row.call("§N").b.should contain("markers")
    row.call("Mode formula").b.should contain("P×N")
    rows.find!(&.b.includes?("DIST chip")).a.should eq("v")
  end

  it "names the Probe band's chips and Discover's suppression counters" do
    row.call("Probe band").b.should contain("CLOSED")
    row.call("fp-cut · dedup").b.should contain("soft-404")
    row.call("tmpl · clust").b.should contain("Discover")
    row.call("drift").b.should contain("stale")
    row.call("Params: R").b.should contain("reflected")
  end

  # Two marks with no legend anywhere: the colon a filter bar leads an applied filter with,
  # and the Intercept editor's CL chip (the Repeater row names AUTO-LEN, a different word).
  it "names the applied-filter colon and the Intercept editor's CL chip" do
    row.call(": query").b.should contain("filter in force")
    cl = HelpView.shortcut_rows(Gori::Verbs.registry).find!(&.b.starts_with?("Editing · CL"))
    cl.key_label.should eq("Ctrl+L")
    cl.b.should contain("Content-Length")
  end

  it "keeps every legend row inside the page at 100 columns" do
    ["header", "● address", "● address · view", ": query", "§N", "Mode formula", "Probe band", "fp-cut · dedup", "tmpl · clust", "drift"].each do |key|
      Screen.display_width(row.call(key).b).should be <= 100 - 2 - 4 - HelpView::KEY_W - HelpView::KEY_GAP
    end
  end
end

# Nothing else in the app says what the caret stands for, and every footer uses it.
describe "Help's notation legend" do
  it "opens GLOBAL with how keys are written, on a placeholder that is no real chord" do
    rows = HelpView.shortcut_rows(Gori::Verbs.registry)
    legend = rows[1]
    legend.a.should eq("^key · ⇧key · ⌥key")
    legend.b.should contain("Ctrl+key")
  end
end

describe "Help search over the actions" do
  registry = Gori::Verbs.registry
  view = HelpView.new(registry)
  found = ->(query : String, preferred : String?) do
    rows = HelpView.search_rows(view.rows, query, shortcuts: true, preferred: preferred, actions: view.actions)
    at = rows.index { |r| r.kind == :head && r.a == HelpView::ACTIONS_HEAD }
    at ? rows[(at + 1)..] : [] of HelpView::Row
  end

  it "finds an action by its other names" do
    found.call("macro", nil).map(&.b).should contain("Session slot")
    found.call("url encode", nil).map(&.b).should contain("Encode selection… (Repeater)")
  end

  it "says how a palette-only action is reached" do
    row = found.call("encode selection", nil).find(&.b.includes?("(Fuzzer)")) || fail "not found"
    row.a.should end_with("→")
    row.a.should_not contain("Encode") # the title is in the other column
  end

  it "leads with the actions of the tab the popup was opened from" do
    found.call("mark", "FUZZER").first.b.should end_with("(Fuzzer)")
    found.call("mark", "REPEATER").first.b.should end_with("(Repeater)")
  end

  it "does not repeat an action one of the sheet's own hits already names" do
    rows = HelpView.search_rows(view.rows, "auto-mark", shortcuts: true, actions: view.actions)
    rows.any?(&.b.includes?("auto-mark params")).should be_true
    rows.any?(&.b.==("Auto-mark params (Repeater)")).should be_false
  end

  it "stays out of a search for a key, a tab name or one letter" do
    found.call("ctrl-r", nil).should be_empty
    found.call("repeater", nil).should be_empty
    found.call("g", nil).should be_empty
  end

  it "never lists a row with no way to reach it, and never lists one twice" do
    view.actions.any?(&.a.empty?).should be_false
    view.actions.uniq { |r| {r.a, r.b} }.size.should eq(view.actions.size)
  end
end

describe HelpView::Lookup do
  it "indexes single keys, shifted arrow pairs, grouped labels and aliases" do
    row = HelpView::Lookup.new(Shortcut.new("Ctrl+K / Ctrl+J", "⇧←/→ · /"), "move", ["alias"])
    ["⇧←", "⇧→", "ctrl+k", "ctrl+j", "/", "alias"].each do |key|
      row.exact?(key, key).should be_true
    end
    row.exact?("→", "→").should be_false
  end
end

describe "Help action ordering" do
  it "keeps order within each tab group and skips actions already shown" do
    actions = ["History", "Notes", "History", "Notes"].map_with_index do |tab, i|
      keys = Shortcut.new("f", "f")
      lookup = HelpView::Lookup.new(keys, "view result", ids: ["id#{i}"], place: tab)
      HelpView::Row.new(:item, "f", "row#{i}", lookup: lookup)
    end
    rows = [HelpView::Row.new(:head, "GLOBAL", ""), actions[1]]
    result = HelpView.search_rows(rows, "view result", shortcuts: true, preferred: "NOTES", actions: actions)
    result.select { |row| row.kind == :item }.map(&.b).should eq(["row1", "row3", "row0", "row2"])
  end
end

describe HelpView do
  it "preserves literal matches across the column boundary and Unicode case changes" do
    group = HelpView::Row.new(:head, "Help", "")
    plain = HelpView::Row.new(:item, "Next", "PAGE title")
    wide = HelpView::Row.new(:item, "İ", "메모 K")
    other = HelpView::Row.new(:head, "Other", "")
    entries = [group, plain, wide, other, HelpView::Row.new(:item, "End", "Stop")]
    ["NExt", "Title", "XT pa", "next PAGE"].each do |term|
      HelpView.search_rows(entries, term).should eq([group, plain])
    end
    ["i\u0307", "메모", "k"].each do |term|
      HelpView.search_rows(entries, term).should eq([group, wide])
    end
    HelpView.search_rows(entries, "tpa").should be_empty
  end

  it "keeps exact fitting words beside keys and moves an unbroken long word below them" do
    key = Shortcut.new("K", "k")
    exact = HelpView::Row.new(:item, "k", "one two three x next word", key, "k")
    long = exact.copy_with(b: "abcdefghijklmnop next")
    lines, _ = HelpView::ShortcutLines.new.layout([exact, long], 30, 0)
    lines.map(&.b).should eq(["one two three x", "next word", "", "abcdefghijklmnop next"])
    lines.map(&.kind).should eq([:item, :continuation, :item, :continuation])
  end

  it "retains section order and excludes already listed actions with matching ids" do
    keys = Shortcut.new("F1", "F1")
    build = ->(title : String, id : String, place : String?) {
      lookup = HelpView::Lookup.new(keys, title, ids: [id], place: place)
      HelpView::Row.new(:item, "F1", title, keys, "F1", lookup)
    }
    item = build.call("Open page", "a", nil)
    entry = build.call("Open notes", "b", "Notes")
    rows = [HelpView::Row.new(:head, "HELP", ""), item, HelpView::Row.new(:head, "NOTES", ""), entry]
    local = build.call("Open draft", "c", "Notes")
    shared = build.call("Open folder", "d", nil)
    actions = [local, item, shared, entry]
    all = HelpView.search_rows(rows, "open", shortcuts: true, actions: actions)
    all.map(&.a).should eq(["HELP", "F1", "NOTES", "F1", "ACTIONS", "F1", "F1"])
    all.last(2).should eq([shared, local])
    current = HelpView.search_rows(rows, "open", shortcuts: true, preferred: "NOTES", actions: actions)
    current.first(2).should eq([rows[2], entry])
    current.last(2).should eq([local, shared])
    actions.should eq([local, item, shared, entry])
  end
end

describe HelpView do
  it "keeps the matching Unicode column when the other column is ASCII" do
    head = HelpView::Row.new(:head, "GUIDE", "")
    lhs = HelpView::Row.new(:item, "한글 메모", "Next")
    rhs = HelpView::Row.new(:item, "Back", "메모")
    both = HelpView::Row.new(:item, "메모", "메모")
    latin = HelpView::Row.new(:item, "menu", "Next")
    rows = [head, lhs, latin, rhs, both]
    HelpView.search_rows(rows, "메모").should eq([head, lhs, rhs, both])
    HelpView.search_rows(rows, "nEXt").should eq([head, lhs, latin])
    HelpView.search_rows(rows, "편집").should be_empty
  end

  it "matches Unicode case expansions and phrases with the literal column separator" do
    left = HelpView::Row.new(:item, "İ", "Plain")
    right = HelpView::Row.new(:item, "Key", "Kelvin")
    joined = HelpView::Row.new(:item, "한글 ", " Help")
    rows = [left, right, joined]
    HelpView.search_rows(rows, "i\u0307").should eq([left])
    HelpView.search_rows(rows, "kelvin").should eq([right])
    HelpView.search_rows(rows, "이 름").should be_empty
    HelpView.search_rows(rows, "글   hel").should eq([joined])
    HelpView.search_rows(rows, "글 hel").should be_empty
    HelpView.search_rows(rows, "Y k").should eq([right])
  end

  it "assembles broad reference hits in original order without carrying empty headings" do
    rows = [] of HelpView::Row
    expected = [] of HelpView::Row
    64.times do |i|
      rows << HelpView::Row.new(:head, "Empty", "")
      rows << HelpView::Row.new(:gap, "", "")
      group = HelpView::Row.new(:head, "Group #{i}", "")
      matches = [HelpView::Row.new(:item, "Title", "Part #{i}"), HelpView::Row.new(:item, "X", "title")]
      rows << group
      rows.concat(matches)
      expected << group
      expected.concat(matches)
    end
    result = HelpView.search_rows(rows, "title")
    result.should eq(expected)
    result.clear
    HelpView.search_rows(rows, "title").should eq(expected)
    HelpView.search_rows(rows, "").same?(rows).should be_true
  end

  it "keeps single key checks exact and still handles aliases, navigation pairs and shortcuts" do
    label = Shortcut.new("Enter", "Enter")
    simple = HelpView::Lookup.new(label, "Accept")
    simple.exact?("n", "n").should be_false
    simple.exact?("enter", "enter").should be_true
    simple.exact?("x", "y", "enter").should be_true
    HelpView::Lookup.new(label, "Accept", ["return"]).exact?("return", "return").should be_true
    pair = HelpView::Lookup.new(Shortcut.new("⇧←/→", "⇧←/→"), "Select")
    pair.exact?("⇧→", "⇧→").should be_true
    pair.exact?("→", "→").should be_false
    menu = HelpView::Lookup.new(Shortcut.new("a · b", "a · b"), "Menu")
    menu.exact?("b", "b").should be_true
    menu.exact?("·", "·").should be_false
  end

  it "matches every word in a Unicode action title and its keywords" do
    key = Shortcut.new("A", "A")
    lookup = HelpView::Lookup.new(key, "문서 열기", keywords: ["메모", "Open"])
    action = HelpView::Row.new(:item, "A", "문서 열기", key, "A", lookup)
    rows = [] of HelpView::Row
    ["메모 열기", "oPeN\t문서", "서  메모", "  열기  "].each do |term|
      results = HelpView.search_rows(rows, term, shortcuts: true, actions: [action])
      results.last?.should eq(action)
    end
    HelpView.search_rows(rows, "열기 닫기", shortcuts: true, actions: [action]).should be_empty
  end

  it "reuses action titles across tabs without reusing a tab's result order" do
    key = Shortcut.new("X", "X")
    rows = [] of HelpView::Row
    actions = ["Editor", nil, "Notes", "Notes", "İ", nil].map_with_index do |place, i|
      lookup = HelpView::Lookup.new(key, "Open document", ids: ["entry#{i}"], place: place)
      HelpView::Row.new(:item, "X", i.to_s, key, "X", lookup)
    end
    original = actions.dup
    {"NOTES" => %w[2 3 0 1 4 5], "EDITOR" => %w[0 1 2 3 4 5], nil => %w[1 5 0 2 3 4], "İ" => %w[4 0 1 2 3 5]}.each do |pref, expected|
      hits = HelpView.search_rows(rows, "open", shortcuts: true, preferred: pref, actions: actions)
      hits.first.a.should eq(HelpView::ACTIONS_HEAD)
      hits[1..].map(&.b).should eq(expected)
      actions.should eq(original)
    end
  end

  it "keeps a short ASCII continuation intact and preserves explicit newlines" do
    key = Shortcut.new("K", "k")
    row = HelpView::Row.new(:item, "k", "one two three x next word", key, "k")
    split = row.copy_with(b: "one two three x next\nword")
    lines, _ = HelpView::ShortcutLines.new.layout([row, split], 30, 0)
    lines.map(&.b).should eq(["one two three x", "next word", "one two three x", "next", "word"])
  end
end

describe HelpView::ShortcutLines do
  it "keeps first layout anchors after an empty page and a later resize" do
    layout = HelpView::ShortcutLines.new
    layout.layout([] of HelpView::Row, 72, 0)[0].should be_empty
    key = Shortcut.new("Enter", "Enter")
    rows = Array.new(50) { |i| HelpView::Row.new(:item, "Enter", "Choose one of the listed items in this row #{i}", key, "Enter") }
    lines, _ = layout.layout(rows, 31, 0)
    lines.size.should be > rows.size
    first = layout.landing(23)
    wider, top = layout.layout(rows, 120, first)
    top.should eq(23)
    wider[top].b.should eq(rows[23].b)
  end
end
