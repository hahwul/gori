require "../support/tui_probes"
require "../spec_helper"
require "../support/memory_backend"
require "../support/overlay_harness"

include Gori::Tui

# The polymorphic Overlay seam (src/gori/tui/overlay.cr) is what let the Runner collapse
# a modal's ~13 scattered `case @overlay` ladder entries into one @active_overlay dispatch.
# The Runner itself can't be unit-tested without a terminal, so these specs lock the
# CONTRACT the Runner's generic dispatch relies on:
#   - handle_key / handle_click return the :stay | :commit | :cancel vocabulary
#   - commit runs the injected on_commit closure and honours its Bool (false keeps it open)
#   - title / hint / key supply the chrome the collapsed ladders used to hard-code
# If this contract holds, migrating the next overlay onto the seam is a local change.
#
# Everything below drives the modal through OverlayHarness (spec/support/overlay_harness.cr),
# which replays Runner#dispatch_overlay_key / #dispatch_overlay_click exactly. A migration
# batch should reach for the harness rather than re-deriving that dispatch by hand.

private def skey(k : Termisu::Input::Key, char : Char? = nil) : Termisu::Event::Key
  Termisu::Event::Key.new(k, char: char)
end

# The OverlayKind round-trip spec CANNOT catch a wrong spelling: to_sym and from_sym are
# generated from the same constants with the same `underscore`, so they agree under any
# rename. Only a literal list pins the wire names, and they are load-bearing twice over:
# controllers compare `@host.overlay` against these symbols, and every symbol handed to
# from_sym now RAISES if it is not a member (it used to be a silent no-op).
private EXPECTED_OVERLAY_SYMS = {
  :none, :detail, :palette, :issue_new, :confirm, :browser, :choice, :tab_goto,
  :comparer_pick, :repeater_subtab, :links, :link_pick, :preferences,
  :settings, :tabs, :hosts, :env, :user_agents, :hotkeys, :help, :notifications, :note_detail, :event_detail, :passthrough, :listeners, :agents, :probe_active,
  :discover_config, :discover_headers, :fuzz_set, :fuzz_advanced, :oast_provider,
  :oast_provider_pick, :oast_session,
  :probe_rule, :rewriter_rule, :colormarker_rule, :colormarker_color, :extract_rule, :rewriter_stub, :rewriter_respond, :authorize_identities, :authorize_identity, :authorize_object_ids, :ca_import, :import, :wordlist, :saml_attacks, :repeater_send, :encode_selection, :curl_paste, :export, :scope_rule, :sequence_config,
  :mine_config, :name_prompt, :tag_prompt, :columns, :column, :library_pick, :cvss_calculator, :copy_as, :send_to,
  :evidence, :retest, :retest_assert, :timing_report, :smuggling_report, :agent_question, :keyset_playground, :ws_inject,
}

# The migration ledger — THE one line a Phase 1 batch edits in this file. Each batch
# appends its own members, one per line, when its modals move onto the Overlay seam; two
# batches appending different lines merge cleanly, where a shared count could not. Both
# examples below read this, so the ledger lives in exactly one place.
private MIGRATED_KINDS = [
  # Authorize identities — the list card and the per-identity form it hands off to.
  # Born on the seam.
  OverlayKind::AuthorizeIdentities,
  OverlayKind::AuthorizeIdentity,
  # #2308 — the object id form, born on the seam.
  OverlayKind::AuthorizeObjectIds,
  OverlayKind::ScopeRule,
  OverlayKind::SequenceConfig,
  OverlayKind::MineConfig,
  # C2 — rule / provider / import forms
  OverlayKind::OastProvider,
  OverlayKind::ProbeRule,
  OverlayKind::RewriterRule,
  # Colormarker's rule form — born on the seam (it never had a legacy gate to delete from).
  OverlayKind::ColormarkerRule,
  # Colormarker's custom-colour form — likewise born on the seam.
  OverlayKind::ColormarkerColor,
  # #511 — the short-circuit stub sub-editor, born on the seam
  OverlayKind::RewriterStub,
  # #1237 — the short-circuit answer-options sub-editor, born on the seam
  OverlayKind::RewriterRespond,
  OverlayKind::CaImport,
  OverlayKind::Import,
  # The JWT KEY card's wordlist picker, born on the seam.
  OverlayKind::Wordlist,
  # The Repeater's SAML variant picker, born on the seam.
  OverlayKind::SamlAttacks,
  # How the Repeater's marked sub-tabs go out, born on the seam.
  OverlayKind::RepeaterSend,
  # The smuggling check's result card, born on the seam.
  OverlayKind::SmugglingReport,
  # The Encode selection picker, born on the seam.
  OverlayKind::EncodeSelection,
  # CurlPaste (#1244) — the curl paste box, born on the seam (Repeater → Paste cURL,
  # Import: cURL), so never in MODAL_OVERLAYS.
  OverlayKind::CurlPaste,
  # C1 — scan/fuzz config forms
  OverlayKind::Notifications,
  # NoteDetail (#1090) — one notification's long form, born on the seam (↵ on a ring row that
  # carries a detail), so likewise never in MODAL_OVERLAYS.
  OverlayKind::NoteDetail,
  OverlayKind::EventDetail,
  OverlayKind::ProbeActive,
  OverlayKind::DiscoverConfig,
  OverlayKind::DiscoverHeaders,
  OverlayKind::FuzzSet,
  OverlayKind::FuzzAdvanced,
  # C3 — small modals
  OverlayKind::IssueNew,
  OverlayKind::Confirm,
  OverlayKind::Browser,
  OverlayKind::Choice,
  # C4 — pickers
  OverlayKind::ComparerPick,
  OverlayKind::RepeaterSubtab,
  OverlayKind::Links,
  OverlayKind::LinkPick,
  # C5 — the Preferences family
  OverlayKind::Preferences,
  OverlayKind::Settings,
  OverlayKind::Tabs,
  OverlayKind::Hosts,
  OverlayKind::Env,
  OverlayKind::UserAgents,
  OverlayKind::Hotkeys,
  # Export — born on the seam (Notes → Export note, Issues → Export issues), so it was
  # never in MODAL_OVERLAYS to be deleted from.
  OverlayKind::Export,
  # Passthrough (#497) — born on the seam too (the `bypass:N` chip / app.passthrough), so
  # likewise never in MODAL_OVERLAYS.
  OverlayKind::Passthrough,
  # Listeners (#499) — born on the seam too (the `listeners:N` chip / app.listeners), so
  # likewise never in MODAL_OVERLAYS.
  OverlayKind::Listeners,
  # Agents (#815) — born on the seam (the `mcp:<client>` chip / app.agents), so likewise
  # never in MODAL_OVERLAYS.
  OverlayKind::Agents,
  # ExtractRule (#501) — born on the seam (the Rewriter tab's `extract` sub-tab), so
  # likewise never in MODAL_OVERLAYS.
  OverlayKind::ExtractRule,
  # The named-library pair — born on the seam (Decoder chains, Rewriter rule presets), so
  # likewise never in MODAL_OVERLAYS.
  OverlayKind::NamePrompt,
  OverlayKind::LibraryPick,
  # TagPrompt — the Project tab's Edit tags card, born on the seam.
  OverlayKind::TagPrompt,
  # CvssCalculator — the issue scorer (#575), born on the seam: reached from the issue form's
  # cvss row and from the Space menu's Set CVSS, so likewise never in MODAL_OVERLAYS.
  OverlayKind::CvssCalculator,
  # OastSession — the RESUME LISTENER picker, born on the seam (the OAST tab's `r`), so
  # likewise never in MODAL_OVERLAYS.
  OverlayKind::OastSession,
  # OastProviderPick — the GET PAYLOAD FROM / START LISTENING WITH card the OAST tab's `g`
  # and `^R` raise when the provider bar sits on All, born on the seam like its sibling.
  OverlayKind::OastProviderPick,
  # Help — the cheat-sheet / QL reference popup, born on the seam (the help.hotkeys and
  # help.query palette entries, plus `?` on an empty filter bar), so likewise never in
  # MODAL_OVERLAYS.
  OverlayKind::Help,
  # The History column pair (#819) — the list card and the per-column form it hands off to,
  # born on the seam, so likewise never in MODAL_OVERLAYS.
  OverlayKind::Columns,
  OverlayKind::Column,
  # Evidence (#1038) — the frozen-evidence viewer, born on the seam (↵ on a FROZEN row of
  # the Issues detail), so likewise never in MODAL_OVERLAYS.
  OverlayKind::Evidence,
  # Retest (#1036) — the per-Issue RETEST card, born on the seam (space → Retest… / ⇧R on
  # the Issues detail), so likewise never in MODAL_OVERLAYS.
  OverlayKind::Retest,
  # …and the one-field card its assertion is typed into, born on the seam too.
  OverlayKind::RetestAssert,
  # TabGoto — the `0` key's Go-to picker. It took the place of the tab bar's ⋯ dropdown
  # (`TabsMore`), which was the LAST unmigrated member of MODAL_OVERLAYS beside the palette;
  # the picker is an Overlay, so it rides the object seam like everything else here.
  OverlayKind::TabGoto,
  # TimingReport — the differential-timing verdict card (#1246), an Overlay from birth.
  OverlayKind::TimingReport,
  # AgentQuestion (#1324) — the ask_operator answer card, an Overlay from birth.
  OverlayKind::AgentQuestion,
  # KeysetPlayground — Preferences → Keys' practice pad, born on the seam.
  OverlayKind::KeysetPlayground,
  # WsInject (#1630) — History drill-in → Inject frame…, born on the seam.
  OverlayKind::WsInject,
]

# Never in MODAL_OVERLAYS by design, migrated or not. `None` is "no modal at all" and
# `Detail` is the History drill-in, which the Runner keeps in the tab body rather than a
# centered card (see Runner#modal_overlay?). `CopyAs`/`SendTo` (C4) DO draw a card, but the
# Runner holds those two in their own slots so they float OVER `@overlay` instead of
# replacing it — listing either would make `modal_overlay?` true while `@overlay` still
# says `:detail`, routing clicks into a modal that is not the one on screen.
private NON_MODAL_KINDS = [
  OverlayKind::None,
  OverlayKind::Detail,
  OverlayKind::CopyAs,
  OverlayKind::SendTo,
]

# A minimal Overlay to pin the base-class defaults the Runner leans on. Its `key` has to
# name a real OverlayKind (that is the type), and Palette is the safe pick: the command
# palette is explicitly OUT of the migration's scope, so no production Overlay will ever
# claim it and collide with this double.
private class StubOverlay < Overlay
  getter renders = 0

  def key : OverlayKind
    OverlayKind::Palette
  end

  def title : String
    "FAKE"
  end

  def shortcut_hints : HintRow
    HintRow.input("Choose", "Close")
  end

  def render(screen : Screen, area : Rect) : Nil
    @renders += 1
  end

  def handle_key(ev : Termisu::Event::Key) : Symbol
    :stay
  end
end

describe "OverlayKind — the state @overlay holds" do
  it "round-trips every member through the Host facade's Symbol bridge" do
    OverlayKind.values.each do |k|
      OverlayKind.from_sym(k.to_sym).should eq(k)
    end
  end

  it "spells every member exactly as the Host facade names it" do
    OverlayKind.values.map(&.to_sym).should eq(EXPECTED_OVERLAY_SYMS.to_a)
  end

  it "resolves every symbol a live call-site hands to from_sym" do
    # Reaching from_sym with a non-member is an ArgumentError out of handle_key, which the
    # event loop does not rescue. These are the literals runner.cr and history_controller.cr
    # actually pass: request_overlay(:detail/:none) and confirm(return_to:).
    {:none, :detail, :settings, :tabs, :discover_config}.each do |sym|
      OverlayKind.from_sym(sym).to_sym.should eq(sym)
    end
  end

  it "raises on an unknown symbol instead of silently landing on None" do
    expect_raises(ArgumentError, /unknown overlay kind/) { OverlayKind.from_sym(:probe_rules) }
  end

  it "leaves migrated modals out of the shell's input-capture list" do
    # A migration DELETES its member from Runner::MODAL_OVERLAYS — the migrated modal
    # answers modal_overlay? through active_overlay instead. Leaving a stale member behind
    # would make the gate true with no overlay object to route to.
    MIGRATED_KINDS.each do |k|
      Runner::MODAL_OVERLAYS.includes?(k).should be_false, "#{k} migrated but kept the legacy gate"
    end
  end

  it "still captures input for every UNMIGRATED modal" do
    # The other half of the gate, and the reason it is SET EQUALITY rather than a count.
    #
    # An accidental deletion from MODAL_OVERLAYS is invisible at runtime: the modal still
    # renders, but the shell stops treating it as capturing, so clicks fall through to the
    # tab body behind the card and the wheel scrolls that body. An accidental ADDITION is
    # equally invisible, and a count could never catch it — only complementarity can.
    #
    # Both sides are derived, so this needs no edit when an OverlayKind member is added:
    # the single per-batch edit is appending to MIGRATED_KINDS above. It used to be a
    # hard-coded total, which put five parallel batches on one line each wanting a
    # different integer — and resolving that conflict by keeping your own literal asserts
    # a total that is wrong for the combined state.
    unmigrated = OverlayKind.values - NON_MODAL_KINDS - MIGRATED_KINDS
    unmigrated.to_set.should eq(Runner::MODAL_OVERLAYS.to_set)
  end
end

describe "Overlay seam — base contract" do
  it "defaults: no box, click dismisses, wheel/preedit are no-ops, commit closes" do
    h = OverlayHarness.new(StubOverlay.new)

    h.box.should be_nil
    # The no-op hooks must not raise — the Runner calls them on whatever modal is up,
    # without asking whether the base class overrode them. Exercised BEFORE the click
    # below, because once the shell drops a modal it stops routing to it entirely.
    h.wheel(3)
    h.preedit("한")
    # No box → a click can't be inside → the shell dismisses (prior close-on-click-away).
    # Assert the RAW vocabulary, not just the harness's :closed: the harness maps both
    # :cancel and a truthy :commit to :closed, so `eq(:closed)` alone would still pass if
    # the default flipped to :commit — i.e. if clicking away silently APPLIED the modal.
    h.overlay.handle_click(h.area, 10, 10).should eq(:cancel)
    h.click(10, 10).should eq(:closed)
    h.commits.should eq(0) # dismissing must never run the commit closure
  end

  it "stops routing input once the shell has dropped the modal" do
    # The harness's own invariant, and the reason wheel/preedit are guarded too: after a
    # dismiss, Runner#active_overlay returns nil, so neither #wheel_overlay nor
    # #apply_preedit reaches the overlay. An example that kept driving one would be
    # asserting against something the user can no longer touch.
    h = OverlayHarness.new(StubOverlay.new)
    h.click(10, 10).should eq(:closed)
    expect_raises(Exception, /already closed/) { h.press(Termisu::Input::Key::Escape) }
    expect_raises(Exception, /already closed/) { h.wheel(3) }
    expect_raises(Exception, /already closed/) { h.preedit("x") }
  end

  it "keeps a closure the overlay already carried instead of swapping in its own" do
    # A migration spec mirrors its open-site (which sets on_commit) and THEN wraps the
    # overlay in the harness. If the harness replaced that closure with `-> { true }`, the
    # example would assert `commits == 1` and pass while never running the production
    # apply — the exact vacuous-green this harness exists to prevent.
    ov = StubOverlay.new
    applied = 0
    ov.on_commit = -> {
      applied += 1
      true
    }
    h = OverlayHarness.new(ov)
    h.overlay.commit.should be_true
    applied.should eq(1) # the REAL closure ran
    h.commits.should eq(1)
  end

  it "refuses to silently override a pre-set closure with a commit: result" do
    ov = StubOverlay.new
    ov.on_commit = -> { true }
    expect_raises(ArgumentError, /already carries an on_commit/) do
      OverlayHarness.new(ov, commit: false)
    end
  end

  it "commits with no on_commit supplied (the base-class nil branch) " do
    # The harness always injects a closure, so drive the bare overlay here: an open-site
    # that supplies no closure must still get a commit that closes rather than raising.
    StubOverlay.new.commit.should be_true
  end

  it "commit runs the injected closure and honours its Bool" do
    ov = StubOverlay.new
    calls = 0
    ov.on_commit = -> {
      calls += 1
      false # e.g. validation failed → keep the form up
    }
    ov.commit.should be_false
    calls.should eq(1)

    ov.on_commit = -> { true }
    ov.commit.should be_true
  end
end

describe "Overlay seam — ScopeRuleOverlay (first migrated modal)" do
  it "exposes the chrome the collapsed ladders used to hard-code" do
    OverlayHarness.new(ScopeRuleOverlay.adding).assert_chrome(OverlayKind::ScopeRule, "SCOPE RULE")
  end

  it "drives open → key → commit → apply(on_commit) → close through the generic dispatch" do
    committed = [] of {String, String, String}
    ov = ScopeRuleOverlay.new(kind: "include", match_type: "host")
    h = OverlayHarness.new(ov)
    h.on_commit do
      committed << {ov.kind, ov.match_type, ov.pattern}
      true
    end

    # ↓ ↓ to the pattern row, type a value, ↵ commits.
    h.press(Termisu::Input::Key::Down).should eq(:open)
    h.press(Termisu::Input::Key::Down).should eq(:open)
    h.type("acme.test").should eq(:open)
    h.press(Termisu::Input::Key::Enter).should eq(:closed)

    committed.should eq([{"include", "host", "acme.test"}])
    h.commits.should eq(1)
  end

  it "keeps the form open when on_commit reports failure" do
    # A pattern the form accepts, so ↵ reaches the closure (an empty one stops at the form,
    # `commit_blocker`); the store refusing it is what keeps the card up.
    ov = ScopeRuleOverlay.new(kind: "include", match_type: "host", pattern: "acme.test")
    h = OverlayHarness.new(ov, commit: false) # apply rejected it

    ov.set_selected(3) # Save row
    h.press(Termisu::Input::Key::Enter).should eq(:open)
    h.commits.should eq(1) # it DID run — it just refused to close
  end

  it "esc cancels without committing" do
    h = OverlayHarness.new(ScopeRuleOverlay.adding)
    h.press(Termisu::Input::Key::Escape).should eq(:closed)
    h.commits.should eq(0)
  end

  it "click on the Save row commits; a click outside the card dismisses" do
    h = OverlayHarness.new(ScopeRuleOverlay.new(kind: "include", match_type: "host", pattern: "acme.test"))

    # Save is row index 3 (kind/type/pattern/save); its screen row is box.y + 2 + 3.
    h.click_in_box(3, 5).should eq(:closed)
    h.commits.should eq(1)

    # A click well outside the centered card is a dismiss (no commit).
    away = OverlayHarness.new(ScopeRuleOverlay.adding)
    away.click(0, 0).should eq(:closed)
    away.commits.should eq(0)
  end

  it "wheel over the modal moves the selected field (delegates to move)" do
    ov = ScopeRuleOverlay.adding
    ov.on_save_row?.should be_false
    OverlayHarness.new(ov).wheel(3) # 3 notches down: kind → type → pattern → save
    ov.on_save_row?.should be_true
  end
end

# The HARD case the seam had to prove: a modal opened from TWO sites with different apply
# semantics (new-session vs reconfigure-current), which previously needed a shell-side
# @sequence_reconfigure flag. Under the seam that flag is gone — each open-site injects its
# own on_commit closure and the overlay only ever reports :commit. These specs lock that
# the closure injection carries the site-specific behaviour and the valid? gate.
private def seed(loc : Gori::Sequencer::TokenLoc? = Gori::Sequencer::TokenLoc.new(Gori::Sequencer::ExtractKind::Cookie, "session")) : SequenceSeed
  SequenceSeed.new(
    target: "https://acme.test/",
    request: "GET / HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice,
    http2: false,
    sni: nil,
    flow_id: nil,
    summary: "GET /",
    mode: Gori::Sequencer::Mode::LiveReplay,
    suggested_loc: loc,
    candidate_cookies: ["session"],
    candidate_headers: [] of String,
  )
end

describe "Overlay seam — SequenceConfigOverlay (hard case: 2 open-sites, no flag)" do
  it "exposes chrome + a self-contained handle_key (formerly Runner#handle_sequence_config_key)" do
    ov = SequenceConfigOverlay.new(seed)
    OverlayHarness.new(ov).assert_chrome(OverlayKind::SequenceConfig, "SEQUENCER")
    # esc cancels; ↓ moves; the Start row commits — all owned by the overlay now.
    ov.as(Overlay).handle_key(skey(Termisu::Input::Key::Escape)).should eq(:cancel)
  end

  it "routes the SAME :commit to different apply behaviour purely via the injected closure" do
    # Two independent open-sites, distinguished only by their closure — the exact thing the
    # deleted @sequence_reconfigure flag used to do.
    log = [] of String

    new_h = OverlayHarness.new(SequenceConfigOverlay.new(seed))
    new_h.on_commit { log << "start_session"; true }
    reconf_h = OverlayHarness.new(SequenceConfigOverlay.new(seed))
    reconf_h.on_commit { log << "reconfigure_current"; true }

    # Drive each to Start (row 6) and commit through the generic shell dispatch.
    [new_h, reconf_h].each do |h|
      5.times { h.press(Termisu::Input::Key::Down) } # selector → … → Start
      h.overlay.as(SequenceConfigOverlay).on_save_row?.should be_true
      h.press(Termisu::Input::Key::Enter).should eq(:closed)
    end

    log.should eq(["start_session", "reconfigure_current"])
  end

  it "keeps the form open when the token location is unset (valid? gate in commit)" do
    ov = SequenceConfigOverlay.new(seed(loc: nil)) # nothing pre-filled → invalid
    ov.valid?.should be_false
    h = OverlayHarness.new(ov)
    h.on_commit { ov.valid? } # real open-site gate: reject + keep open, mirroring Runner#commit_sequence
    ov.set_selected(6)        # Start row
    h.press(Termisu::Input::Key::Enter).should eq(:open)
  end

  it "click on Start commits; a click outside dismisses" do
    h = OverlayHarness.new(SequenceConfigOverlay.new(seed))
    # Start is row index 6; its screen row is box.y + 3 + 6.
    h.click_in_box(3, 9).should eq(:closed)
    h.commits.should eq(1)

    away = OverlayHarness.new(SequenceConfigOverlay.new(seed))
    away.click(0, 0).should eq(:closed)
    away.commits.should eq(0) # :closed alone would also match a commit — clicking away must not START the run
  end

  it "routes IME preedit to the selector field (the seam's per-modal-IME promise)" do
    ov = SequenceConfigOverlay.new(seed(loc: nil)) # blank selector, opens on that row
    ov.editing_selector?.should be_true
    h = OverlayHarness.new(ov)
    # ASCII preedit so the assertion isn't defeated by the width-2 continuation cell a CJK
    # glyph leaves between codepoints in MemoryBackend#row; routing is content-agnostic.
    h.preedit("preedithere")
    h.rendered?("preedithere").should be_true
  end
end

private def mseed(applicable = [Gori::Miner::Location::Query, Gori::Miner::Location::Json],
                  default = [Gori::Miner::Location::Query]) : MineSeed
  MineSeed.new(
    target: "https://acme.test/",
    request: "GET /?q=1 HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice,
    http2: false,
    sni: nil,
    flow_id: nil,
    summary: "GET /",
    applicable: applicable,
    default: default,
  )
end

describe "Overlay seam — MineConfigOverlay (laggard: keys were shell-owned; click toggles rows)" do
  it "exposes chrome + a self-contained handle_key (formerly Runner#handle_mine_config_key)" do
    ov = MineConfigOverlay.new(mseed)
    OverlayHarness.new(ov).assert_chrome(OverlayKind::MineConfig, "MINE PARAMS")
    ov.as(Overlay).handle_key(skey(Termisu::Input::Key::Escape)).should eq(:cancel)
  end

  it "commits from the Start row through the generic dispatch" do
    ov = MineConfigOverlay.new(mseed)
    h = OverlayHarness.new(ov)
    # rows: [Query, Json, max requests, concurrency, values, notify, keep-alive, cache-buster, macro
    # step, macro cadence, macro on failure, rate, Start] → 12 downs.
    12.times { h.press(Termisu::Input::Key::Down) }
    ov.on_start_row?.should be_true
    h.press(Termisu::Input::Key::Enter).should eq(:closed)
    h.commits.should eq(1)
  end

  it "keeps the form open when the commit closure rejects (no location selected)" do
    ov = MineConfigOverlay.new(mseed)
    h = OverlayHarness.new(ov, commit: false) # e.g. any_checked? was false
    ov.set_selected(12)                       # Start row
    h.press(Termisu::Input::Key::Enter).should eq(:open)
  end

  it "click on a location row TOGGLES its checkbox (behaviour preserved from click_mine_config)" do
    ov = MineConfigOverlay.new(mseed)
    h = OverlayHarness.new(ov)
    before = ov.build_config.locations.includes?(Gori::Miner::Location::Query)
    # Row 0 (Query) is at box.y + 3; a click there selects AND toggles it.
    h.click_in_box(3, 3).should eq(:open)
    ov.build_config.locations.includes?(Gori::Miner::Location::Query).should_not eq(before)
  end

  it "click on Start commits; a click outside dismisses" do
    h = OverlayHarness.new(MineConfigOverlay.new(mseed))
    # Start is row index 12; its screen row is box.y + 3 + 12.
    h.click_in_box(3, 15).should eq(:closed)
    h.commits.should eq(1)

    away = OverlayHarness.new(MineConfigOverlay.new(mseed))
    away.click(0, 0).should eq(:closed)
    away.commits.should eq(0) # ditto: a dismiss must not kick off the miner
  end
end

# ↵ on a row that commits a form which cannot save (#1878 left these footers saying `↵ save`
# and the key silently refused): the footer says `↵ fix`, and ↵ moves the focus to the first
# field that blocks the save and names it on the status line, never reaching the closure.
describe "FormOverlay — ↵ on a form that cannot save" do
  blank = {
    RewriterRuleOverlay.adding    => {RewriterRuleOverlay::ROW_FIND, "not saved — enter a pattern"},
    ColormarkerRuleOverlay.adding => {ColormarkerRuleOverlay::ROW_WHEN, nil},
    ExtractRuleOverlay.adding     => {ExtractRuleOverlay::ROW_NAME, "not saved — enter a binding name"},
    ColumnOverlay.adding          => {ColumnOverlay::ROW_LABEL, "not saved — enter a column label"},
    CustomColorOverlay.adding     => {CustomColorOverlay::ROW_NAME, nil},
    CustomRuleOverlay.adding      => {CustomRuleOverlay::ROW_TITLE, "not saved — complete title, description & pattern"},
    ScopeRuleOverlay.adding       => {2, "not saved — enter a valid pattern"},
    OastProviderOverlay.adding    => {OastProviderOverlay::ROW_NAME, "not saved — name + host required"},
  } of FormOverlay => {Int32, String?}

  blank.each do |ov, (row, said)|
    it "#{ov.class.name.split("::").last} goes to the blocking field instead of claiming a save" do
      ov.set_selected(ov.row_count - 1) # the Save row
      ov.footer_text.should contain("Enter:Fix")
      ov.footer_text.should_not contain("Enter:Save")
      h = OverlayHarness.new(ov)
      h.press(Termisu::Input::Key::Enter).should eq(:open)
      h.commits.should eq(0)
      ov.@sel.should eq(row)
      status = h.status.should_not be_nil
      status.should start_with("not saved — ")
      status.should eq(said) if said
    end
  end

  it "says ↵ save and commits once the field is filled" do
    ov = RewriterRuleOverlay.adding
    ov.set_selected(RewriterRuleOverlay::ROW_VALUE)
    ov.footer_text.should contain("Enter:Fix")
    h = OverlayHarness.new(ov)
    h.press(Termisu::Input::Key::Enter).should eq(:open)
    ov.@sel.should eq(RewriterRuleOverlay::ROW_FIND)
    h.type("secret")
    h.press(Termisu::Input::Key::Down) # → replace:
    ov.footer_text.should contain("Enter:Save")
    h.press(Termisu::Input::Key::Enter).should eq(:closed)
    h.commits.should eq(1)
  end

  it "blocks Space on Save and mouse Save clicks through commit_blocker too" do
    ov = ScopeRuleOverlay.adding
    ov.set_selected(3)
    h = OverlayHarness.new(ov, commit: false)
    h.press(Termisu::Input::Key::Space).should eq(:open)
    h.commits.should eq(0)
    h.status.not_nil!.should contain("not saved")

    h2 = OverlayHarness.new(ScopeRuleOverlay.adding, commit: false)
    h2.click_in_box(3, 3 + 2).should eq(:open)
    h2.commits.should eq(0)
    h2.status.not_nil!.should contain("not saved")
  end
end

# Exercise the production dispatch without opening /dev/tty. The callback returns false,
# so these commit/stay paths never reach terminal teardown or the rest of Runner's state.
class Gori::Tui::Runner
  def dispatch_modal_for_spec(backend : Backend, overlay : Overlay, event : Termisu::Event::Key) : Nil
    @backend = backend
    @paste_newline = PasteNewline.new
    dispatch_overlay_key(overlay, event)
  end

  def dispatch_prompt_picker_for_spec(backend : Backend, picker : PlainPickerOverlay, event : Termisu::Event::Key) : Bool
    @backend = backend
    case picker
    when CopyPicker then @copy_picker = picker
    when SendPicker then @send_picker = picker
    end
    handle_prompt_picker_key(picker, event)
    !prompt_picker.nil?
  end
end

describe "Runner modal dispatch in an unusable terminal" do
  it "waits for the first paint and the new disclosure after a resize in the same batch" do
    dialog = ConfirmDialog.new("DELETE NOTE", "Discard the saved note?\nCannot undo.", alt_label: "one")
    commits = 0
    dialog.on_commit = -> { commits += 1; false }
    runner = Runner.allocate
    full = MemoryBackend.new(80, 24)
    small = MemoryBackend.new(80, 10)
    yes = skey(Termisu::Input::Key::LowerY)
    runner.dispatch_modal_for_spec(full, dialog, yes)
    dialog.confirm_selected?.should be_false
    dialog.render(Screen.new(full), Layout.compute(80, 24).body)
    dialog.move
    {Termisu::Input::Key::LowerY, Termisu::Input::Key::LowerC, Termisu::Input::Key::Enter}.each do |key|
      runner.dispatch_modal_for_spec(small, dialog, skey(key))
    end
    commits.should eq(0)
    dialog.confirm_selected?.should be_true
    area = Layout.compute(80, 10).body
    dialog.render(Screen.new(small), area)
    runner.dispatch_modal_for_spec(small, dialog, yes)
    commits.should eq(0)
    runner.dispatch_modal_for_spec(small, dialog, skey(Termisu::Input::Key::Down))
    dialog.render(Screen.new(small), area)
    runner.dispatch_modal_for_spec(small, dialog, yes)
    commits.should eq(1)
  end

  it "refuses unseen and previously drawn confirmations until the window is usable" do
    {false, true}.each do |previously_drawn|
      {Termisu::Input::Key::LowerY, Termisu::Input::Key::Enter}.each do |key|
        dialog = ConfirmDialog.new("DELETE NOTE", "Discard the saved note?")
        render = MemoryBackend.new(80, 24)
        dialog.render(Screen.new(render), Layout.compute(80, 24).body) if previously_drawn
        dialog.move # select confirm for Enter
        commits = 0
        dialog.on_commit = -> { commits += 1; false }
        runner = Runner.allocate
        { {35, 6}, {39, 24}, {80, 7} }.each do |(w, h)|
          runner.dispatch_modal_for_spec(MemoryBackend.new(w, h), dialog, skey(key))
        end
        commits.should eq(0)
        dialog.render(Screen.new(render), Layout.compute(80, 24).body)
        runner.dispatch_modal_for_spec(render, dialog, skey(key))
        commits.should eq(1)
      end
    end
  end
end

describe "Runner prompt picker dispatch after a resize" do
  it "ignores Enter and mnemonics while hidden, accepts Esc, and commits after growing again" do
    copy = CopyPicker.new("COPY AS", [
      CopyMenu::Option.new("URL", 'u', "http://example.test"),
      CopyMenu::Option.new("Body", 'b', "sample"),
    ])
    send = SendPicker.new("Send selection to", "sample", SendMenu.destinations)
    {
      {copy, skey(Termisu::Input::Key::LowerB, 'b')},
      {send, skey(Termisu::Input::Key::LowerJ, 'j')},
    }.each do |(picker, mnemonic)|
      runner = Runner.allocate
      commits = 0
      picker.on_commit = -> { commits += 1; true }
      enter = skey(Termisu::Input::Key::Enter)
      escape = skey(Termisu::Input::Key::Escape)
      full = MemoryBackend.new(80, 24)
      picker.render(Screen.new(full), Layout.compute(80, 24).body)
      {MemoryBackend.new(80, 9), MemoryBackend.new(39, 24)}.each do |small|
        runner.dispatch_prompt_picker_for_spec(small, picker, enter).should be_true
        runner.dispatch_prompt_picker_for_spec(small, picker, mnemonic).should be_true
        commits.should eq(0)
        picker.selected.should eq(0)
        runner.dispatch_prompt_picker_for_spec(small, picker, escape).should be_false
      end
      runner.dispatch_prompt_picker_for_spec(full, picker, mnemonic).should be_false
      commits.should eq(1)
      picker.selected.should be > 0
    end
  end
end

describe "modal submission visibility" do
  it "ignores direct delete shortcuts while a host editor is hidden" do
    overrides = Gori::Settings.hostname_overrides
    Gori::Settings.hostname_overrides = [{"resize.test", "127.0.0.1"}]
    hosts = HostsOverlay.new
    saves = 0
    hosts.on_save = -> { saves += 1; true }
    runner = Runner.allocate
    full = MemoryBackend.new(80, 24)
    hosts.render(Screen.new(full), Layout.compute(80, 24).body)
    delete = skey(Termisu::Input::Key::LowerD, 'd')

    runner.dispatch_modal_for_spec(MemoryBackend.new(80, 9), hosts, delete)
    hosts.to_overrides.should eq([{"resize.test", "127.0.0.1"}])
    saves.should eq(0)

    runner.dispatch_modal_for_spec(full, hosts, delete)
    hosts.to_overrides.should be_empty
    saves.should eq(1)
  ensure
    Gori::Settings.hostname_overrides = overrides if overrides
  end

  it "refuses actions in the preferences fallback card until the form is drawn" do
    prefs = PreferencesOverlay.new(:reset_all)
    resets = [] of Symbol
    prefs.on_reset = ->(section : Symbol) { resets << section; nil }
    runner = Runner.allocate
    enter = skey(Termisu::Input::Key::Enter)

    runner.dispatch_modal_for_spec(MemoryBackend.new(80, 12), prefs, enter)
    resets.should be_empty

    runner.dispatch_modal_for_spec(MemoryBackend.new(80, 24), prefs, enter)
    resets.should eq([:reset_all])
  end

  it "returns the draft on Escape even below the shell's minimum size" do
    editor = DiscoverHeadersOverlay.new([{"X-Test", "sample"}])
    commits = 0
    editor.on_commit = -> { commits += 1; false }
    Runner.allocate.dispatch_modal_for_spec(MemoryBackend.new(39, 7), editor,
      skey(Termisu::Input::Key::Escape))
    commits.should eq(1)
  end

  it "keeps library shortcuts inert while the selected row is hidden after a resize" do
    picker = LibraryPicker.new("SAVED", [LibraryPicker::Row.new(0, "alpha", "spec")], "chain")
    actions = [] of {Symbol, Int32}
    picker.on_delete = ->(i : Int32) { actions << {:delete, i}; nil }
    picker.on_edit = ->(i : Int32) { actions << {:edit, i}; nil }
    picker.on_refresh = ->(i : Int32) { actions << {:refresh, i}; nil }
    keys = {Termisu::Input::Key::LowerX, Termisu::Input::Key::LowerE, Termisu::Input::Key::LowerR}
    runner = Runner.allocate
    full = MemoryBackend.new(80, 24)
    picker.render(Screen.new(full), Layout.compute(80, 24).body)

    # Update the live dimensions without drawing a new frame, as a resize and a key
    # can arrive in the same input batch.
    {MemoryBackend.new(80, 9), MemoryBackend.new(39, 24)}.each do |small|
      keys.each do |key|
        runner.dispatch_modal_for_spec(small, picker, Termisu::Event::Key.new(key, Termisu::Input::Modifier::Ctrl))
      end
    end
    actions.should be_empty

    keys.each do |key|
      runner.dispatch_modal_for_spec(full, picker, Termisu::Event::Key.new(key, Termisu::Input::Modifier::Ctrl))
    end
    actions.should eq([{:delete, 0}, {:edit, 0}, {:refresh, 0}])
  end

  it "refuses Enter and Space when the card cannot be drawn, while Esc can return a draft" do
    ov = DiscoverConfigOverlay.new(DiscoverSeed.new([{"/", "http://h.test/"}], "h.test"))
    small = Layout.compute(80, 12).body
    full = Layout.compute(80, 24).body
    [Termisu::Input::Key::Enter, Termisu::Input::Key::Space].each do |key|
      Runner.overlay_commit_visible?(ov, skey(key), small).should be_false
      Runner.overlay_commit_visible?(ov, skey(key), full).should be_true
    end
    Runner.overlay_commit_visible?(ov, skey(Termisu::Input::Key::Escape), small).should be_true
  end

  it "windows rule forms without losing their selected save row or clicking a border" do
    forms = [ScopeRuleOverlay.adding, CustomRuleOverlay.adding, ExtractRuleOverlay.adding,
             ColormarkerRuleOverlay.adding, OastProviderOverlay.adding] of FormOverlay
    area = Layout.compute(80, 18).body
    forms.each do |ov|
      ov.set_selected(ov.row_count - 1)
      mb = MemoryBackend.new(80, 18)
      ov.render(Screen.new(mb), area)
      box = ov.overlay_box(area).not_nil!
      selected_y = (box.y...box.bottom).find { |y| mb.row(y)[box.x + 1] == '▎' }.not_nil!
      ov.row_at(box, box.x + 3, selected_y).should eq(ov.row_count - 1)
      ov.row_at(box, box.x + 3, box.bottom - 1).should be_nil
    end
  end
end
