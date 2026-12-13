require "../spec_helper"
require "../support/memory_backend"
require "../support/tui_probes"

include Gori::Tui

# The TUI half of the session-slot surfaces (PR #10): the `session:NAME` top-bar chip, the
# picker behind it, and the identities card's write path.
#
# There is no Runner in any spec in this repo (`Runner.new` appears nowhere under spec/) — it
# owns a terminal — so the picker's open-site and the controller's write are pinned by reading
# the source, the way spec/tui/subtab_find_key_spec.cr does. Comments are stripped first: a
# comment explaining a rule contains the tokens the rule looks for, and a whole-file
# `includes?` would pass on the strength of its own prose.
private def slot_code(*parts : String) : Array(String)
  File.read(File.join(__DIR__, "..", "..", "src", "gori", *parts)).lines.reject(&.lstrip.starts_with?('#'))
end

describe "the session slot chip" do
  it "is absent while nothing is active — as-captured is the default" do
    rect = Rect.new(0, 0, 110, 1)
    off = MemoryBackend.new(110, 1)
    Chrome.render_top_bar(Screen.new(off), rect, project: "acme", scope: "scope:2",
      listen: "127.0.0.1:8080")
    off.row(0).should_not contain("session:")
  end

  it "names the active slot in WORDS, so the signal survives a hue-collapsing palette" do
    rect = Rect.new(0, 0, 110, 1)
    on = MemoryBackend.new(110, 1)
    Chrome.render_top_bar(Screen.new(on), rect, project: "acme", scope: "scope:2",
      listen: "127.0.0.1:8080", session: "session:admin")
    on.row(0).should contain("session:admin")
  end

  it "is clickable, and resolves to its own tag" do
    rect = Rect.new(0, 0, 120, 1)
    args = {scope: "scope:2", listen: "127.0.0.1:8080", session: "session:admin"}
    r = Chrome.top_bar_chip_rect(rect, :session, **args).not_nil!
    Chrome.top_bar_chip_at(rect, r.x, 0, **args).should eq(:session)
    Chrome.top_bar_chip_at(rect, r.right - 1, 0, **args).should eq(:session)
  end

  it "opens the picker on a click, and not some other chip's action" do
    mouse = slot_code("tui", "runner", "mouse.cr")
    arm = mouse.index(&.includes?("when :session"))
    arm.should_not be_nil, "the session chip lost its click handler"
    mouse[arm.not_nil!].should contain("open_session_slots")
  end
end

describe "the session slot picker" do
  it "is reachable from the palette as a Global verb" do
    verb = Gori::Verbs.registry["session.slot"]?
    verb.should_not be_nil
    verb.not_nil!.scope.should eq(Gori::Verb::Scope::Global)
    verb.not_nil!.hidden?.should be_false
  end

  it "always offers `as captured`, so deactivating is reachable in an empty project" do
    # Row 0 is the way BACK to sending under the request's own session. Without it the only
    # exit from an overlay would be restarting gori.
    rows = slot_code("tui", "runner", "session_slots.cr")
    build = rows.index(&.includes?("def session_slot_rows"))
    build.should_not be_nil
    rows[build.not_nil!, 6].join('\n').should contain("as captured")
  end

  it "activates by NAME, never by row position" do
    # The list can be edited from the Authorize card, `gori run session` or MCP between the
    # card opening and ↵; activating "whatever is third now" would send the wrong credential.
    body = slot_code("tui", "runner", "session_slots.cr").join('\n')
    body.should contain("list[i - 1]?.try(&.name)")
  end

  it "renders the overlay SUMMARY, which is header names only" do
    # `SessionSlot#summary` is the names-only projection the identities card already uses. A
    # picker that printed values would paint a credential on screen.
    slot = Gori::SessionSlot.new("admin", [{"Cookie", "session=SUPERSECRET"}])
    slot.summary.should eq("sets Cookie")
    slot.summary.should_not contain("SUPERSECRET")
    slot_code("tui", "runner", "session_slots.cr").join('\n').should contain("slot.summary")
  end
end

describe "the identities card's write path" do
  it "goes through the live slot registry, not the settings row underneath it" do
    # The card used to `set_setting(Store::AUTHORIZE_IDENTITIES_KEY, …)` directly, which left
    # the registry `Bindings` and `Env.overlay_slot` hold with the pre-edit list: the Authorize
    # tab and a Repeater send then disagreed about what "admin" was until the project reopened.
    body = slot_code("tui", "controllers", "authorize_controller.cr").join('\n')
    replace = body[/def replace_identities.*?\n    end/m]
    replace.should contain("session.slots.save")
    replace.should_not contain("set_setting")
    # And it READS the same registry, so a slot added from the CLI/MCP/picker shows up here.
    load = body[/def identities .*?\n    end/m]
    load.should contain("session.slots.slots")
  end
end

describe "the data_version tick" do
  it "reloads the slot list, so a peer's `session add/remove` is not invisible all session" do
    # `Runner#apply_external_change` is the only place this process notices another gori's
    # writes. Scope, the host overrides and the env table are all reloaded there because the
    # send path reads the ONE live object; the slot registry is read by the same path
    # (`Env.overlay_slot` at every seam, and `Bindings` for which table `$SESSION` resolves
    # out of), so leaving it out left the session sending as an identity a peer had deleted.
    # Asserted inside the method body rather than anywhere in the file: `Runner.new` appears
    # nowhere under spec/ (see the header above), and the reload is only worth anything on the
    # tick.
    body = slot_code("tui", "runner.cr").join('\n')
    tick = body[/def apply_external_change.*?\n    end/m]
    tick.should_not be_nil
    tick.should contain("host_overrides.reload")
    tick.should contain("slots.reload")
  end

  it "reloads every object the SEND path reads, not just the ones with a visible pane" do
    # The same argument as the slot registry above, applied to the rest of the set. Each of
    # these is read on the proxy hot path or at a send seam by ONE live object this process
    # opened with, and each had no refresh here at all:
    #
    #   rules     — rewrites the bytes of every request/response that passes through
    #   bindings  — decides what a `$KEY` expands to at every seam (the extract-rule half)
    #   probe     — not a view: the in-memory mode is what AUTHORIZES an active probe, so a
    #               peer switching the project to off/passive to stop it left this session
    #               firing payloads for the rest of its life
    #
    # Pinned by source for the reason in the file header (`Runner.new` appears nowhere under
    # spec/), and inside the method body so that landing the call in `on_enter_tab` — which is
    # where rules/bindings already were, and why the gap survived — does not satisfy it.
    body = slot_code("tui", "runner.cr").join('\n')
    tick = body[/def apply_external_change.*?\n    end/m].not_nil!
    tick.should contain("reload_rewriter_from_disk")
    tick.should contain("reload_colormarker_from_disk")
    tick.should contain("rules.reload")
    tick.should contain("bindings.reload")
    tick.should contain("probe.apply_stored_mode")
  end
end

describe "the Repeater's send line" do
  it "names the active slot, because the overlay is invisible in the editor" do
    # A slot's headers are applied at `Repeater::Sender`, AFTER the pane's bytes — so the
    # editor shows one request and the wire carries another. The status line is where the two
    # are reconciled.
    body = slot_code("tui", "controllers", "repeater_controller.cr").join('\n')
    line = body[/@host\.status\("sending.*?\n/]
    line.should contain("sending_as")
    body[/def sending_as.*?\n    end/m].should contain("Gori::Env.active_slot_name")
  end
end

private def ctrl_r : Termisu::Event::Key
  Termisu::Event::Key.new(Termisu::Input::Key::LowerR, Termisu::Input::Modifier::Ctrl)
end

# Refreshing a slot from the TUI (#1233): ^R in the picker, the Repeater verb that appends a
# step, the chip's two states, and the tick that turns a finished refresh into a toast.
describe "session slot refresh in the TUI" do
  it "runs the picker's refresh on ^R and keeps the card up, naming the chord in the hint" do
    lp = LibraryPicker.new("SESSION SLOT", [LibraryPicker::Row.new(0, "as captured", ""),
                                            LibraryPicker::Row.new(1, "admin", "")], "session slot", "activate")
    lp.footer_text.should_not contain("Ctrl+R")
    hit = [] of Int32
    lp.on_refresh = ->(i : Int32) { hit << i; nil }
    lp.footer_text.should contain("Ctrl+R:Refresh")
    lp.handle_key(ctrl_r).should eq(:stay)
    hit.should eq([0])
  end

  it "refreshes on its own fiber, so the chip keeps painting while the steps are on the wire" do
    body = slot_code("tui", "runner", "session_slots.cr").join('\n')
    refresh = body[/def refresh_session_slot.*?\n  end/m]
    refresh.should contain("spawn(name: \"gori-session-refresh\")")
    refresh.index("spawn").not_nil!.should be < refresh.index("runner.refresh(name)").not_nil!
  end

  it "marks the chip ⟳ while refreshing and ! after a failure" do
    body = slot_code("tui", "runner", "session_slots.cr").join('\n')
    chip = body[/def session_slot_chip.*?\n  end/m]
    chip.should contain(%("session:\#{name} ⟳"))
    chip.should contain(%("session:\#{name} !"))
    rect = Rect.new(0, 0, 120, 1)
    on = MemoryBackend.new(120, 1)
    Chrome.render_top_bar(Screen.new(on), rect, project: "acme", scope: "scope:2",
      listen: "127.0.0.1:8080", session: "session:admin ⟳")
    on.row(0).should contain("session:admin ⟳")
  end

  it "drains finished refreshes on the tick, and repaints when the runner moves" do
    tick = slot_code("tui", "runner.cr").join('\n')
    tick.should contain("dirty = true if drain_session_refreshes")
    tick.should contain("@session.refresher.rev")
  end

  it "offers the Repeater's 'use as refresh' verb from the palette, on the sub-tab strip's section" do
    # A once-a-session configuration action, so the palette lists it, not the space menu
    # (#1282); the empty-state line names that route.
    verb = Gori::Verbs.registry["repeater.use-as-refresh"]
    verb.scope.should eq(Gori::Verb::Scope::Repeater)
    verb.palette_only?.should be_true
    verb.section.should eq(:subtab)
    Gori::Hotkeys.route(Gori::Verbs.registry, verb.id).should eq("^P → #{verb.title}")
  end

  it "carries the persisted refresh steps through the identities card's whole-list save" do
    # The card caches its list; a step appended from a Repeater sub-tab since would otherwise
    # be erased by the next edit to ANY identity.
    body = slot_code("tui", "controllers", "authorize_controller.cr").join('\n')
    save = body[/def replace_identities.*?\n    end/m]
    save.should contain("carry_refresh_steps(")
    body[/def apply_identity.*?\n    end/m].should contain("copy_with(refresh: list[i].refresh)")
  end

  it "saves the tab before it records the step, so the slot runs the request on screen" do
    body = slot_code("tui", "runner", "session_slots.cr").join('\n')
    use = body[/def repeater_use_as_refresh.*?\n  end/m]
    use.index("save_current_repeater").not_nil!.should be < use.index("current_session_db_id").not_nil!
    # A save the store refused leaves the tab dirty: the picker must not open on the stale row.
    use.index("current_session_dirty?").not_nil!.should be < use.index("LibraryPicker.new").not_nil!
  end
end
