require "../spec_helper"
require "../support/fake_context"

# src/gori/verbs/history.cr — the History list + detail, the Repeater workbench, and
# (registered in the same file) the Fuzzer and Miner verbs. Each example pins the INTENT
# a verb dispatches on the recording ExecContext and the `available?` gate around it.
# A context sitting on `tab` with a flow selected — what most of these verbs gate on.
private def on(tab : Symbol, selected : Int64? = nil) : FakeExecContext
  ctx = FakeExecContext.new
  ctx.current_tab = tab
  ctx.selected = selected
  ctx
end

# Marks set (#442) but nothing under the cursor — the state only the PLURAL gate
# (selected_flow_ids) survives, which is what a filter change or a live-capture reload creates.
private def marked(*ids : Int64) : FakeExecContext
  ctx = FakeExecContext.new
  ctx.current_tab = :history
  ctx.marks = ids.to_a
  ctx
end

describe "Gori::Verbs.register_history" do
  r = Gori::Verb::Registry.new
  before_all { r = Gori::Verbs.registry }

  # #1630: offered only while the proxy still relays the open flow's h1 WebSocket (the Runner
  # asks `Proxy::WS::Live`); an h2 socket and a closed one are never in it.
  it "offers Inject frame only for a socket the proxy still holds open" do
    ctx = FakeExecContext.new
    r["detail.inject-frame"].available?(ctx).should be_false
    ctx.detail_ws_injectable = true
    r["detail.inject-frame"].available?(ctx).should be_true
    verb_intents(r, "detail.inject-frame", ctx).should eq([:detail_inject_frame])
  end

  describe "History list (Body)" do
    it "moves the selection with a signed delta" do
      ctx = FakeExecContext.new
      r["body.down"].call(ctx)
      ctx.args_for(:move_selection).should eq(["1"])
      ctx = FakeExecContext.new
      r["body.up"].call(ctx)
      ctx.args_for(:move_selection).should eq(["-1"])
    end

    # The two gates are NOT interchangeable: a list-wide action (filter/follow/clear)
    # only needs the tab, a flow action needs a selected row too. Widening the flow gate
    # to in_history would let 'y'/^R/'X' fire against nothing.
    it "gates flow actions on a selected flow and list actions on the tab alone" do
      empty = on(:history)
      picked = on(:history, 7_i64)
      elsewhere = on(:repeater, 7_i64)

      {"body.open"        => :open_detail,
       "history.copy"     => :copy_selection,
       "history.repeater" => :repeater_selected,
       "history.discover" => :history_discover,
       "history.compare"  => :comparer_add_selected,
       "history.delete"   => :history_delete,
       # #1237 — single-target: one captured response becomes one draft rule.
       "history.mock-response" => :mock_response_from_flow,
      }.each do |id, intent|
        r[id].available?(empty).should be_false
        r[id].available?(picked).should be_true
        r[id].available?(elsewhere).should be_false
        verb_intents(r, id).should eq([intent])
      end

      {"history.query"         => :history_query,
       "history.toggle-follow" => :toggle_follow,
       "history.back-to-live"  => :back_to_live,
       "history.clear"         => :history_clear,
      }.each do |id, intent|
        r[id].available?(empty).should be_true
        r[id].available?(elsewhere).should be_false
        verb_intents(r, id).should eq([intent])
      end
    end

    it "registers Back to live on ⇧B, with a space-menu row" do
      r["history.back-to-live"].chords.should eq([typed_chord("b", shift: true)])
      r["history.back-to-live"].menu_key.should eq('B')
    end

    # Multi-select (#442). The batch verbs read ctx.selected_flow_ids — "the marks if any,
    # else the cursor row" — so they stay available when the marks are the only thing left
    # to act on, which is exactly the state a filter change or a live-capture reload creates.
    describe "marks" do
      it "registers the mark gestures on keys that are free across Body" do
        r["history.mark-toggle"].chords.map(&.label).should eq(["t"])
        r["history.mark-toggle"].menu_key.should eq('t')
        # typed_chord("t", shift: true), never typed_chord("T") — Keybind.from_event normalises a
        # typed capital to shift+lowercase, so a "T" chord could never fire.
        r["history.mark-all"].chords.should eq([typed_chord("t", shift: true)])
        r["history.mark-all"].menu_key.should eq('T')
        r["history.mark-clear"].chords.should be_empty
        r["history.mark-clear"].menu_key.should eq('N')
        r["history.copy-as"].chords.should be_empty
        r["history.copy-as"].menu_key.should eq('Y') # pairs with copy's 'y', like Repeater/detail
      end

      it "extends the range on shift+arrows — hidden nav, but still tab-gated" do
        {"history.mark-extend-up" => "shift-up", "history.mark-extend-down" => "shift-down"}.each do |id, label|
          v = r[id]
          v.chords.map(&.label).should eq([label])
          v.hidden?.should be_true # a nav primitive, like body.up/body.down
          v.menu_key.should be_nil # …so it never shows in the space menu
          # hidden does NOT gate the tab, and Scope::Body is shared with Project/Comparer.
          v.available?(on(:history)).should be_true
          v.available?(on(:project, 7_i64)).should be_false
        end
        verb_intents(r, "history.mark-extend-down").should eq([:history_mark_extend])
        FakeExecContext.new.tap { |c| r["history.mark-extend-up"].call(c) }
          .args_for(:history_mark_extend).should eq(["-1"])
      end

      it "offers clear-marks only while something is marked" do
        r["history.mark-clear"].available?(on(:history, 7_i64)).should be_false
        r["history.mark-clear"].available?(marked(1_i64, 2_i64)).should be_true
        elsewhere = marked(1_i64)
        elsewhere.current_tab = :repeater # marks are History state; another tab must not offer it
        r["history.mark-clear"].available?(elsewhere).should be_false
        verb_intents(r, "history.mark-clear").should eq([:history_mark_clear])
      end

      # The whole point of the plural gate: every mark can scroll out from under the cursor
      # (a filter change, a trim, follow snapping to the tail) and the batch must still fire.
      it "keeps the batch verbs available on marks alone, with no cursor row" do
        set = marked(4_i64, 9_i64)
        %w[history.copy history.copy-as history.delete history.repeater history.fuzz
          history.mine history.probe-active history.discover history.compare
          scope.add-host issue.create link.history.attach].each do |id|
          r[id].available?(set).should be_true
          r[id].available?(on(:history)).should be_false # neither marks nor a cursor row
        end
      end

      # Single-target even with marks set — they must NOT quietly become batch-capable.
      it "leaves the genuinely single-target verbs on the cursor row" do
        r["body.open"].available?(marked(4_i64, 9_i64)).should be_false # no cursor ⇒ nothing to open
        r["body.open"].available?(on(:history, 7_i64)).should be_true
        r["history.sequence"].available?(marked(4_i64, 9_i64)).should be_false
        r["history.sequence"].available?(on(:history, 7_i64)).should be_true
      end
    end

    it "binds direct destructive shortcuts while preserving the danger menu keys" do
      # Bare `d` deletes from the list, and Space→d is the same delete now that Discover sits in
      # Send flow to… (#1274). ⇧X wipes the tab — the chord and the menu letter every clear-all
      # verb in the app now spells the same way (the family is asserted as a set in
      # spec/verbs/activity_spec.cr).
      #
      # `C` is not available for either half: this tab spends it on the column editor.
      r["history.delete"].chords.should eq([typed_chord("d")])
      r["history.delete"].menu_key.should eq('d')
      r["history.clear"].chords.should eq([shift_chord('X')])
      r["history.clear"].menu_key.should eq('X')
      r["probe.clear"].menu_key.should eq('X')
      r.menu_keys("history.columns").should eq(['Z', 'c']) # Display… (#1274)
      # The hide-static lens (#1239): menu-only, a Display… row — its first door is the `v` picker.
      r["history.toggle-static"].chords.should be_empty
      r.menu_keys("history.toggle-static").should eq(['Z', 's'])
      verb_intents(r, "history.toggle-static").should eq([:toggle_static_assets])
      r["history.toggle-static"].available?(on(:history)).should be_true
      r["history.toggle-static"].available?(on(:project)).should be_false # Body is shared
      r.menu_keys("repeater.compare").should eq(['>', 'c'])               # Send flow to… → Comparer
      r["detail.delete"].chords.should be_empty                           # the shortcut is list-only
      r["history.probe-active"].menu_key.should eq('A')
      verb_intents(r, "history.probe-active").should eq([:probe_active_selected])
    end
  end

  describe "History detail" do
    # These mirror the list's space menu so muscle memory carries into the drill-in — and
    # each one that navigates AWAY closes the detail FIRST, so the overlay doesn't float
    # over the destination tab. Order is the whole point of the assertion.
    it "closes the detail before jumping to another tab" do
      verb_intents(r, "detail.repeater").should eq([:close_detail, :repeater_selected])
      verb_intents(r, "detail.fuzz").should eq([:close_detail, :fuzz_selected])
    end

    # A verb that only raises a card stays on History, so the card opens OVER the flow and
    # esc lands back on it (`Overlay#over_detail?`); closing first dropped the operator on
    # the list instead.
    it "keeps the in-place actions from closing the detail" do
      verb_intents(r, "detail.issue").should eq([:issue_create])
      verb_intents(r, "detail.mine").should eq([:mine_selected])
      verb_intents(r, "detail.sequence").should eq([:sequence_selected])
      verb_intents(r, "detail.probe-active").should eq([:probe_active_selected])
      verb_intents(r, "detail.mock-response").should eq([:mock_response_from_flow])
      verb_intents(r, "detail.compare").should eq([:comparer_add_selected])
      verb_intents(r, "detail.copy").should eq([:detail_copy])
      r["detail.copy-flow"]?.should be_nil # Copy as… → Raw request (#1274)
      verb_intents(r, "detail.copy-as").should eq([:copy_as_open])
      verb_intents(r, "detail.add-host").should eq([:scope_add_host])
      verb_intents(r, "detail.delete").should eq([:history_delete])
    end

    it "walks the panes and the caret with signed deltas" do
      ctx = FakeExecContext.new
      r["detail.next-pane"].call(ctx)
      ctx.args_for(:move_detail_pane).should eq(["1"])
      ctx = FakeExecContext.new
      r["detail.prev-pane"].call(ctx)
      ctx.args_for(:move_detail_pane).should eq(["-1"])
      ctx = FakeExecContext.new
      r["detail.down"].call(ctx)
      ctx.args_for(:scroll_detail).should eq(["1"])
      ctx = FakeExecContext.new
      r["detail.up"].call(ctx)
      ctx.args_for(:scroll_detail).should eq(["-1"])
      verb_intents(r, "detail.toggle-pane").should eq([:toggle_detail_pane])
      verb_intents(r, "detail.close").should eq([:leave_detail])
    end

    it "leaves the view toggles visible so they front the detail's space menu" do
      # The palette is Global-only, so un-hiding them cannot leak them there.
      %w[detail.toggle-hex detail.toggle-ws detail.toggle-pretty detail.toggle-unicode].each do |id|
        r[id].hidden?.should be_false
        r[id].scope.should eq(Gori::Verb::Scope::HistoryDetail)
      end
      # Display… rows (#1274): hex is `Z x` here and in both Repeater panes.
      %w[detail.toggle-hex detail.toggle-ws detail.toggle-pretty detail.toggle-unicode]
        .map { |id| r.menu_keys(id) }.should eq([['Z', 'x'], ['Z', 'b'], ['Z', 'p'], ['Z', 'u']])
      verb_intents(r, "detail.toggle-hex").should eq([:toggle_detail_hex])
      verb_intents(r, "detail.toggle-ws").should eq([:toggle_reveal])
      verb_intents(r, "detail.toggle-pretty").should eq([:toggle_pretty])
      r["detail.toggle-unicode"].chords.should eq([Gori::Verb::Chord.new("u")])
      verb_intents(r, "detail.toggle-unicode").should eq([:toggle_unicode_escapes])
    end
  end

  describe "Repeater workbench" do
    it "gates every Repeater verb on the Repeater tab" do
      ctx = on(:history)
      %w[repeater.send repeater.new repeater.paste-curl repeater.minimize repeater.insert-marker
        repeater.auto-mark repeater.toggle-hex repeater.toggle-http2 repeater.toggle-http3
        repeater.toggle-diff].each do |id|
        r[id].available?(ctx).should be_false
        r[id].available?(on(:repeater)).should be_true
      end
    end

    it "routes send / new / minimize to their own intents" do
      verb_intents(r, "repeater.send").should eq([:repeater_send])
      verb_intents(r, "repeater.new").should eq([:repeater_new])
      verb_intents(r, "repeater.paste-curl").should eq([:repeater_paste_curl])
      r["repeater.paste-curl"].menu_key.should eq('U')
      verb_intents(r, "repeater.minimize").should eq([:repeater_minimize])
    end

    it "routes Copy through read_copy (the single smart copy), gated on a read pane" do
      verb = r["repeater.copy"]
      verb.available?(on(:repeater)).should be_false # not in read mode
      ctx = on(:repeater)
      ctx.repeater_read_mode = true
      verb.available?(ctx).should be_true
      verb_intents(r, "repeater.copy").should eq([:read_copy])
      r["repeater.copy-as"].menu_key.should eq('Y') # pairs with copy's 'y'
      verb_intents(r, "repeater.copy-as").should eq([:copy_as_open])
    end

    it "shows the sub-tab jump from the first session, and the filter only from the second" do
      one = on(:repeater)
      one.repeater_tab_count = 1
      two = on(:repeater)
      two.repeater_tab_count = 2
      %w[repeater.find-subtab repeater.filter-subtabs].each do |id|
        r[id].available?(two).should be_true
        r[id].section.should eq(:tab) # seeds has_section?(Repeater, :tab) for the tab-bar menu
      end
      # The strip's ⌕ affordance opens the SAME picker and is drawn from the first session,
      # so the menu entry has to exist there too — one action must not have two availability
      # rules. Filtering a single chip narrows nothing, so `/` still waits for a second.
      r["repeater.find-subtab"].available?(one).should be_true
      r["repeater.filter-subtabs"].available?(one).should be_false
      # Duplicate needs only ONE session — it clones what is open.
      r["repeater.duplicate-subtab"].available?(one).should be_true
      r["repeater.duplicate-subtab"].available?(on(:repeater)).should be_false # zero sessions
    end

    it "keeps New at level 1 in a pane view, beside Paste cURL" do
      # Both are strip verbs; unpinned, a pane view folds them into Sub-tabs… — which on an
      # empty tab put the one action that works under the rows that cannot.
      r.menu_keys("repeater.new").should eq(['n'])
      r.menu_keys("repeater.paste-curl").should eq(['U'])
      r["repeater.new"].available?(on(:repeater)).should be_true
    end

    it "keeps the marker actions on the :request section and the diff toggles on :response" do
      {"repeater.insert-marker" => :repeater_insert_marker,
       "repeater.mark-word"     => :repeater_mark_word,
       "repeater.auto-mark"     => :repeater_auto_mark,
       "repeater.clear-marks"   => :repeater_clear_marks,
       "repeater.attach-chain"  => :repeater_attach_chain,
       "repeater.toggle-hex"    => :repeater_toggle_hex,
       "repeater.toggle-http2"  => :repeater_toggle_http2,
       "repeater.toggle-http3"  => :repeater_toggle_http3,
      }.each do |id, intent|
        r[id].section.should eq(:request)
        verb_intents(r, id).should eq([intent])
      end

      {"repeater.toggle-diff"     => :repeater_toggle_resp_diff,
       "repeater.toggle-resp-hex" => :repeater_toggle_resp_hex,
       "repeater.toggle-pretty"   => :toggle_pretty,
       "repeater.toggle-unicode"  => :repeater_toggle_unicode_escapes,
      }.each do |id, intent|
        r[id].section.should eq(:response)
        verb_intents(r, id).should eq([intent])
      end
      r["repeater.toggle-unicode"].chords.should eq([Gori::Verb::Chord.new("u")])

      r["repeater.toggle-sni"].section.should eq(:target)
      verb_intents(r, "repeater.toggle-sni").should eq([:repeater_toggle_sni])
    end

    it "leaves bare `d` off the Repeater — diff is ⇧D on the chord, `Z d` in the menu" do
      # The one scope where `d` was not "delete the selected thing". The reflex now finds
      # nothing bound rather than a display toggle. The MENU letter followed the chord to the
      # capital: `d` is Duplicate on all nine sub-tab strips (#1055) and the SUB-TABS bucket
      # renders inside the :response view, so the plain letter was no longer this verb's to
      # keep — which leaves the row and the keyboard spelling it the same way.
      r["repeater.toggle-diff"].chords.should eq([shift_chord('D')])
      r.menu_keys("repeater.toggle-diff").should eq(['Z', 'd']) # Display… (#1274)
      bare_d = typed_chord("d")
      r.select { |v| v.scope == Gori::Verb::Scope::Repeater && v.chords.includes?(bare_d) }.should be_empty
    end

    it "gates Link… on the session having been persisted" do
      # link_repeater_id is nil until the session has a row — linking before that would
      # attach evidence to an id that does not exist.
      ctx = on(:repeater)
      r["link.repeater.attach"].available?(ctx).should be_false
      ctx.link_repeater = 4_i64
      r["link.repeater.attach"].available?(ctx).should be_true
      verb_intents(r, "link.repeater.attach").should eq([:link_attach])
    end

    it "leaves an empty Repeater tab the ways to open a request, and nothing that needs one" do
      ctx = on(:repeater)
      ctx.subtab_search_tab_count = 0
      repeater = r.select { |v| v.scope == Gori::Verb::Scope::Repeater && !v.hidden? && v.available?(ctx) }.map(&.id)
      repeater.should eq(["repeater.new", "repeater.paste-curl", "repeater.reopen"])
    end
  end

  describe "Fuzzer (register_fuzz)" do
    it "sends to the Fuzzer from History (selected flow) and from Repeater (template)" do
      r["history.fuzz"].available?(on(:history)).should be_false
      r["history.fuzz"].available?(on(:history, 3_i64)).should be_true
      verb_intents(r, "history.fuzz").should eq([:fuzz_selected])

      r["repeater.fuzz"].available?(on(:history, 3_i64)).should be_false
      r["repeater.fuzz"].available?(on(:repeater)).should be_true
      verb_intents(r, "repeater.fuzz").should eq([:fuzz_from_repeater])
    end

    it "gates the Fuzzer-scope actions on the Fuzzer tab" do
      ctx = on(:fuzzer)
      {"fuzz.run"         => :fuzz_run,
       "fuzz.stop"        => :fuzz_stop,
       "fuzz.run-history" => :fuzz_run_history,
       "fuzz.new"         => :fuzz_new,
       "fuzz.automark"    => :fuzz_automark,
       # ^K / ^T. Verbs since the Fuzzer's `chord_action` stopped claiming them — which is
       # what kept them off the space menu and out of the keymap while their four siblings
       # were here all along.
       "fuzz.mark-word"       => :fuzz_mark_word,
       "fuzz.insert-marker"   => :fuzz_insert_marker,
       "fuzz.attach-chain"    => :fuzz_attach_chain,
       "fuzz.list-paste"      => :fuzz_list_paste,
       "fuzz.pretty-template" => :fuzz_pretty_template,
       "fuzz.toggle-http2"    => :fuzz_toggle_http2,
       "fuzz.toggle-http3"    => :fuzz_toggle_http3,
       "fuzz.toggle-sni"      => :fuzz_toggle_sni,
       "fuzz.clear-marks"     => :fuzz_clear_marks,
      }.each do |id, intent|
        r[id].available?(ctx).should be_true
        r[id].available?(on(:repeater)).should be_false
        verb_intents(r, id).should eq([intent])
      end
    end

    it "leaves an empty Fuzzer tab New session, at level 1, Reopen closed tab, Run history, and nothing that needs a session (#1840)" do
      ctx = on(:fuzzer)
      ctx.subtab_search_tab_count = 0
      fuzzer = r.select { |v| v.scope == Gori::Verb::Scope::Fuzzer && !v.hidden? && v.available?(ctx) }.map(&.id)
      fuzzer.sort.should eq(["fuzz.new", "fuzz.reopen", "fuzz.run-history"]) # an agent's saved runs need none
      # Pinned, so a pane view draws it beside Run rather than inside Sub-tabs….
      r.menu_keys("fuzz.new").should eq(['n'])
    end

    it "gates permanent result saving on a completed result set" do
      ctx = on(:fuzzer)
      r["fuzz.save-results"].available?(ctx).should be_false
      ctx.fuzzer_results_saveable = true
      r["fuzz.save-results"].available?(ctx).should be_true
      r["fuzz.save-results"].chords.should eq([typed_chord("e", shift: true)])
      verb_intents(r, "fuzz.save-results").should eq([:fuzz_save_results])
    end

    it "gates 'Send to Repeater' on a selected result, not just the Fuzzer tab" do
      ctx = on(:fuzzer)
      r["fuzz.repeater"].available?(ctx).should be_false
      ctx.fuzzer_has_result = true
      r["fuzz.repeater"].available?(ctx).should be_true
      other_tab = on(:miner)
      other_tab.fuzzer_has_result = true
      r["fuzz.repeater"].available?(other_tab).should be_false
      verb_intents(r, "fuzz.repeater").should eq([:fuzz_repeater_selected])
    end

    it "shares one sub-tab search/filter counter across the workbench tabs" do
      ctx = on(:fuzzer)
      ctx.subtab_search_tab_count = 2
      r["fuzz.find-subtab"].available?(ctx).should be_true
      r["fuzz.filter-subtabs"].available?(ctx).should be_true
      verb_intents(r, "fuzz.find-subtab").should eq([:subtab_search_open])
      verb_intents(r, "fuzz.filter-subtabs").should eq([:subtab_filter_open])
    end

    it "gates the Fuzzer Copy on read mode, like the Repeater one" do
      ctx = on(:fuzzer)
      r["fuzzer.copy"].available?(ctx).should be_false
      ctx.fuzzer_read_mode = true
      r["fuzzer.copy"].available?(ctx).should be_true
      verb_intents(r, "fuzzer.copy").should eq([:read_copy])
    end

    it "gates Link… on the FUZZ session id, not the repeater one" do
      # link.fuzzer.* and link.repeater.* are near-identical registrations; each must read
      # its OWN id, or the Fuzzer entry is offered against a session that isn't there.
      ctx = on(:fuzzer)
      ctx.link_repeater = 4_i64 # a live repeater session must not unlock the Fuzzer verb
      r["link.fuzzer.attach"].available?(ctx).should be_false
      ctx.link_fuzz = 8_i64
      r["link.fuzzer.attach"].available?(ctx).should be_true
      ctx.current_tab = :repeater
      r["link.fuzzer.attach"].available?(ctx).should be_false # linkable fuzz, wrong tab
      verb_intents(r, "link.fuzzer.attach").should eq([:link_attach])
    end
  end

  describe "Miner (register_miner)" do
    it "sends to the Miner from History, the detail, and Repeater" do
      r["history.mine"].available?(on(:history)).should be_false
      r["history.mine"].available?(on(:history, 1_i64)).should be_true
      verb_intents(r, "history.mine").should eq([:mine_selected])
      verb_intents(r, "repeater.mine").should eq([:mine_from_repeater])
    end

    it "gates 'Send to Repeater' on a selected finding, not just the Miner tab" do
      ctx = on(:miner)
      r["mine.repeater"].available?(ctx).should be_false
      ctx.miner_has_issue = true
      r["mine.repeater"].available?(ctx).should be_true
      verb_intents(r, "mine.repeater").should eq([:mine_repeater_selected])
    end

    it "routes run / stop / duplicate on the Miner tab" do
      ctx = on(:miner)
      r["mine.run"].available?(ctx).should be_true
      r["mine.stop"].available?(ctx).should be_true
      verb_intents(r, "mine.run").should eq([:mine_run])
      verb_intents(r, "mine.stop").should eq([:mine_stop])
      verb_intents(r, "mine.duplicate-subtab").should eq([:miner_duplicate_subtab])
      r["mine.reconfigure"].available?(ctx).should be_true
      verb_intents(r, "mine.reconfigure").should eq([:mine_reconfigure])
    end

    it "runs the active Probe checks against the current Repeater request" do
      r["repeater.probe-active"].available?(on(:repeater)).should be_true
      verb_intents(r, "repeater.probe-active").should eq([:probe_active_from_repeater])
    end
  end
end

describe "Gori::Verbs.register_cache_checks" do
  r = Gori::Verb::Registry.new
  before_all { r = Gori::Verbs.registry }

  # The palette's typed search from `scope` with `ctx` on its tab (what ^P lists there).
  palette_ids = ->(scope : Gori::Verb::Scope, ctx : FakeExecContext, query : String) {
    palette = Gori::Tui::PaletteState.new(r)
    palette.capture(Gori::Tui::ActionContext.new(scope, :common, r.has_section?(scope, :subtab)), ctx)
    palette.reset(ctx)
    query.each_char { |c| palette.append(c, ctx) }
    palette.results.map(&.id)
  }

  it "checks the selected History flow for cache deception, from the palette only" do
    # The pin that keeps it from taking "dec" is in spec/tui/palette_spec.cr.
    r["history.cache-leak"].available?(on(:history)).should be_false
    r["history.cache-leak"].available?(on(:history, 1_i64)).should be_true
    r["history.cache-leak"].available?(on(:repeater, 1_i64)).should be_false
    verb_intents(r, "history.cache-leak", on(:history, 1_i64)).should eq([:history_cache_deception])
    r["history.cache-leak"].palette_only?.should be_true
    r["history.cache-leak"].chords.should be_empty
    {"cache", "cache leak", "web cache deception"}.each do |query|
      palette_ids.call(Gori::Verb::Scope::Body, on(:history, 1_i64), query).should contain("history.cache-leak")
    end
  end

  # Offered for any selected finding: the run path names why a cookie, body or flow-less finding
  # cannot be checked, which a hidden row could not.
  it "checks the selected Miner finding for cache poisoning" do
    ctx = on(:miner)
    r["mine.cache-poisoning"].available?(ctx).should be_false
    palette_ids.call(Gori::Verb::Scope::Miner, ctx, "cache pois").should_not contain("mine.cache-poisoning")
    ctx.miner_has_issue = true
    r["mine.cache-poisoning"].available?(ctx).should be_true
    verb_intents(r, "mine.cache-poisoning", ctx).should eq([:miner_cache_poisoning])
    r["mine.cache-poisoning"].palette_only?.should be_true
    r["mine.cache-poisoning"].chords.should be_empty
    palette_ids.call(Gori::Verb::Scope::Miner, ctx, "cache pois").should contain("mine.cache-poisoning")
  end

  it "lists neither check from another tab's palette" do
    ctx = on(:repeater, 1_i64)
    ctx.miner_has_issue = true
    found = palette_ids.call(Gori::Verb::Scope::Repeater, ctx, "cache")
    found.should_not contain("history.cache-leak")
    found.should_not contain("mine.cache-poisoning")
    palette_ids.call(Gori::Verb::Scope::Miner, ctx, "cache leak").should_not contain("history.cache-leak")
    palette_ids.call(Gori::Verb::Scope::Body, ctx, "cache pois").should_not contain("mine.cache-poisoning")
  end
end

# `space` on a project with no flows answered "what can I do here" with Mark all and Clear
# history, and with nothing that gets traffic in.
describe "History verbs on an empty project" do
  it "offers Open browser and stands the flow-less rows down" do
    r = Gori::Verbs.registry
    ctx = FakeExecContext.new
    ctx.current_tab = :history
    ctx.history_awaiting_traffic = true
    r["history.proxied-browser"].available?(ctx).should be_true
    r["history.mark-all"].available?(ctx).should be_false
    r["history.clear"].available?(ctx).should be_false
    ctx.history_awaiting_traffic = false
    r["history.proxied-browser"].available?(ctx).should be_false
    r["history.mark-all"].available?(ctx).should be_true
    r["history.clear"].available?(ctx).should be_true
  end
end
