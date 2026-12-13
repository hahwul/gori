require "../support/tui_probes"
require "../spec_helper"
require "../support/memory_backend"
require "../support/overlay_harness"

include Gori::Tui

private def skey(k : Termisu::Input::Key, char : Char? = nil) : Termisu::Event::Key
  Termisu::Event::Key.new(k, char: char)
end

private def stype(ov : RewriterRuleOverlay, s : String) : Nil
  s.each_char { |c| ov.handle_key(skey(Termisu::Input::Key::LowerA, c)) }
end

private def down(ov : RewriterRuleOverlay, n : Int32) : Nil
  n.times { ov.handle_key(skey(Termisu::Input::Key::Down)) }
end

describe Gori::Tui::RewriterRuleOverlay do
  it "defaults to a literal request-head replace" do
    ov = RewriterRuleOverlay.adding
    ov.editing?.should be_false
    ov.target.should eq(Gori::Store::RuleTarget::Request)
    ov.op.should eq(Gori::Store::RuleOp::Replace)
    ov.match_kind.should eq(Gori::Store::MatchKind::Literal)
    ov.part.should eq(Gori::Store::RulePart::Head)
    ov.header_op?.should be_false
  end

  it "cycles the op with ←/→ and reports a header op" do
    ov = RewriterRuleOverlay.adding
    down(ov, 3) # name → scope → target → op
    ov.handle_key(skey(Termisu::Input::Key::Right)).should eq(:stay)
    ov.op.should eq(Gori::Store::RuleOp::AddHeader)
    ov.header_op?.should be_true
  end

  # Part is cycled to body FIRST: once the op is a header op the part row is skipped (below),
  # so the only way a header rule can carry `part: body` is to have chosen the part before
  # the op — and the shape is still normalized on the way out.
  it "forces a header op onto the HEAD even if part was cycled to body" do
    ov = RewriterRuleOverlay.adding
    down(ov, 5)                                     # name → scope → target → op → match → part
    ov.handle_key(skey(Termisu::Input::Key::Right)) # part → body
    ov.part.should eq(Gori::Store::RulePart::Body)
    2.times { ov.handle_key(skey(Termisu::Input::Key::Up)) } # back to the op row
    ov.handle_key(skey(Termisu::Input::Key::Right))          # replace → add_header
    down(ov, 2)                                              # op → host → header(find), match/part skipped
    stype(ov, "X-Trace")
    rule = ov.candidate_rule
    rule.op.should eq(Gori::Store::RuleOp::AddHeader)
    rule.part.should eq(Gori::Store::RulePart::Head) # normalized, not body
    rule.pattern.should eq("X-Trace")
  end

  # `skip_row?` said its purpose was that the caret never parks on a field that does nothing,
  # and then skipped only the body-file row: for a header op the match and part rows were
  # drawn `n/a` and still landed on, so ←/→ there cycled a value the op never reads and each
  # notch re-ran the flow scan. `remove header` additionally has nothing to set, so its
  # value row is skipped too and ↵ on the header name — its last text row — saves.
  it "walks past the rows a header op ignores" do
    ov = RewriterRuleOverlay.adding
    down(ov, 3)                                     # op row
    ov.handle_key(skey(Termisu::Input::Key::Right)) # replace → add_header
    down(ov, 1)
    ov.@sel.should eq(RewriterRuleOverlay::ROW_HOST) # match and part skipped
    down(ov, 1)
    ov.@sel.should eq(RewriterRuleOverlay::ROW_FIND)
    down(ov, 1)
    ov.@sel.should eq(RewriterRuleOverlay::ROW_VALUE) # add header HAS a value
    ov.set_selected(RewriterRuleOverlay::ROW_MATCH)
    ov.@sel.should eq(RewriterRuleOverlay::ROW_VALUE) # a click on an n/a row is refused
    ov.handle_key(skey(Termisu::Input::Key::Up))
    ov.@sel.should eq(RewriterRuleOverlay::ROW_FIND)
    ov.handle_key(skey(Termisu::Input::Key::Up))
    ov.@sel.should eq(RewriterRuleOverlay::ROW_HOST)
    ov.handle_key(skey(Termisu::Input::Key::Up))
    ov.@sel.should eq(RewriterRuleOverlay::ROW_OP)
  end

  it "skips the value row for remove header, and ↵ on the header name saves" do
    ov = RewriterRuleOverlay.adding
    down(ov, 3)                                                 # op row
    3.times { ov.handle_key(skey(Termisu::Input::Key::Right)) } # → remove_header
    ov.op.should eq(Gori::Store::RuleOp::RemoveHeader)
    down(ov, 2) # host → header name
    ov.@sel.should eq(RewriterRuleOverlay::ROW_FIND)
    down(ov, 1)
    ov.@sel.should eq(RewriterRuleOverlay::ROW_SAVE) # value and body file skipped
    ov.handle_key(skey(Termisu::Input::Key::Up))
    stype(ov, "X-Powered-By")
    ov.handle_key(skey(Termisu::Input::Key::Enter)).should eq(:commit)
  end

  # #1599: the JSON ops edit a body, so choosing one moves a head part onto the body and the
  # part cycler never lands on the head; `find:` is the path and `value:` a JSON value, both
  # judged by the validator the CLI and MCP share.
  it "edits a json rule: body-only part, a path and a JSON value" do
    ov = RewriterRuleOverlay.adding
    down(ov, 3)                                                 # op row
    6.times { ov.handle_key(skey(Termisu::Input::Key::Right)) } # → json_set
    ov.op.should eq(Gori::Store::RuleOp::JsonSet)
    ov.part.should eq(Gori::Store::RulePart::Body) # a head part reads as the body
    ov.handle_key(skey(Termisu::Input::Key::Right))
    ov.handle_key(skey(Termisu::Input::Key::Right)) # → past json_remove, back to replace
    ov.part.should eq(Gori::Store::RulePart::Head)  # the head rule kept its part
    2.times { ov.handle_key(skey(Termisu::Input::Key::Left)) }
    down(ov, 1)
    ov.@sel.should eq(RewriterRuleOverlay::ROW_PART) # match skipped
    ov.handle_key(skey(Termisu::Input::Key::Right))
    ov.part.should eq(Gori::Store::RulePart::Ws)
    ov.handle_key(skey(Termisu::Input::Key::Right)) # ws → (head skipped) → body
    ov.part.should eq(Gori::Store::RulePart::Body)
    down(ov, 2) # host → path
    stype(ov, "$.user.role")
    ov.valid?.should be_false
    ov.invalid_reason.should contain("one JSON value")
    down(ov, 1)
    stype(ov, "admin")
    ov.valid?.should be_false
    ov.set_selected(RewriterRuleOverlay::ROW_VALUE)
    6.times { ov.handle_key(skey(Termisu::Input::Key::Backspace)) }
    stype(ov, %("admin"))
    ov.valid?.should be_true
    ov.candidate_rule.pattern.should eq("$.user.role")
    ov.candidate_rule.replacement.should eq(%("admin"))
  end

  it "skips the value row for json_remove and refuses a path it cannot read" do
    ov = RewriterRuleOverlay.editing(Gori::Store::MatchRule.new(3_i64, true, Gori::Store::RuleTarget::Response,
      Gori::Store::RulePart::Ws, "$.items[*]", "", Gori::Store::RuleOp::JsonRemove))
    ov.part.should eq(Gori::Store::RulePart::Ws)
    ov.valid?.should be_false
    ov.invalid_reason.should contain("*")
    ov.set_selected(RewriterRuleOverlay::ROW_FIND)
    2.times { ov.handle_key(skey(Termisu::Input::Key::Backspace)) }
    stype(ov, "0]")
    ov.pattern.should eq("$.items[0]")
    ov.valid?.should be_true
    down(ov, 1)
    ov.@sel.should eq(RewriterRuleOverlay::ROW_SAVE)
  end

  it "requires a pattern, and validates a regex replace" do
    ov = RewriterRuleOverlay.adding
    ov.valid?.should be_false                       # empty pattern
    down(ov, 4)                                     # name → scope → target → op → match
    ov.handle_key(skey(Termisu::Input::Key::Right)) # literal → regex
    ov.match_kind.should eq(Gori::Store::MatchKind::Regex)
    down(ov, 3)               # match → part → host → find
    stype(ov, "(")            # an unbalanced group
    ov.valid?.should be_false # bad regex
    ov.handle_key(skey(Termisu::Input::Key::LowerA, ')'))
    ov.valid?.should be_true # "()" compiles
  end

  # `replacement` has always kept its spaces ("a header value or a replacement may legitimately
  # contain them"); `pattern` stripped them, and for every op but the header three that field is
  # BYTES the rule matches against. `gori run rewriter add` and the MCP `create_rule` do not
  # strip, so opening such a rule here and saving any other field silently changed what it
  # matched.
  it "keeps a replace pattern's whitespace verbatim, and strips only a header NAME" do
    rule = Gori::Store::MatchRule.new(1_i64, true, Gori::Store::RuleTarget::Request,
      Gori::Store::RulePart::Body, " token ", "x")
    RewriterRuleOverlay.editing(rule).pattern.should eq(" token ")

    named = Gori::Store::MatchRule.new(2_i64, true, Gori::Store::RuleTarget::Request,
      Gori::Store::RulePart::Head, " X-Trace ", "on", Gori::Store::RuleOp::AddHeader)
    RewriterRuleOverlay.editing(named).pattern.should eq("X-Trace")
  end

  it "seeds edit mode from an existing rule" do
    rule = Gori::Store::MatchRule.new(7_i64, true, Gori::Store::RuleTarget::Response,
      Gori::Store::RulePart::Body, "old", "new",
      Gori::Store::RuleOp::Replace, Gori::Store::MatchKind::Regex, "my-rule", "*.example.com")
    ov = RewriterRuleOverlay.editing(rule)
    ov.editing?.should be_true
    ov.edit_id.should eq(7_i64)
    ov.target.should eq(Gori::Store::RuleTarget::Response)
    ov.part.should eq(Gori::Store::RulePart::Body)
    ov.match_kind.should eq(Gori::Store::MatchKind::Regex)
    ov.name.should eq("my-rule")
    ov.host.should eq("*.example.com")
    ov.pattern.should eq("old")
    ov.replacement.should eq("new")
  end

  it "commits from the value row and cancels on esc" do
    ov = RewriterRuleOverlay.adding
    down(ov, 7) # → find
    stype(ov, "a")
    down(ov, 1) # find → value
    ov.handle_key(skey(Termisu::Input::Key::Enter)).should eq(:commit)

    ov2 = RewriterRuleOverlay.adding
    ov2.handle_key(skey(Termisu::Input::Key::Escape)).should eq(:cancel)
  end

  # The scope row: where the rule LIVES, and the one field whose change is a re-home rather
  # than an edit (RewriterController#apply_rewriter_rule compares it against edit_scope).
  it "defaults a new rule to this project and cycles the scope row" do
    ov = RewriterRuleOverlay.adding
    ov.scope.project?.should be_true
    ov.edit_scope.should be_nil
    down(ov, 1) # name → scope
    ov.handle_key(skey(Termisu::Input::Key::Right)).should eq(:stay)
    ov.scope.global?.should be_true
    ov.candidate_rule.scope.global?.should be_true
  end

  it "seeds the scope from the edited rule and remembers what it was opened at" do
    rule = Gori::Store::MatchRule.new(3_i64, true, Gori::Store::RuleTarget::Request,
      Gori::Store::RulePart::Head, "A", "B", scope: Gori::Store::RuleScope::Global)
    ov = RewriterRuleOverlay.editing(rule)
    ov.scope.global?.should be_true
    ov.edit_scope.should eq(Gori::Store::RuleScope::Global)
    down(ov, 1)
    ov.handle_key(skey(Termisu::Input::Key::Right))
    ov.scope.project?.should be_true                        # what the operator now wants
    ov.edit_scope.should eq(Gori::Store::RuleScope::Global) # where it still lives
  end

  it "renders without crashing and maps a click to a row" do
    ov = RewriterRuleOverlay.adding
    screen = Screen.new(MemoryBackend.new(90, 30))
    area = Rect.new(0, 0, 90, 30)
    ov.render(screen, area)
    box = ov.overlay_box(area).not_nil!
    ov.row_at(box, box.x + 3, box.y + 2).should eq(0) # name row
  end

  # #1420: the form is ROW_COUNT rows + the preview band, 18 tall, and the shell's body on an
  # 80×24 terminal leaves `rule_form_box` 15 — the options and Save rows were never drawn, the
  # `▎` marker walked off the card, and ↵ on Save had nothing on screen to explain it.
  it "scrolls the rows so Save is drawn on an 80×24 terminal" do
    area = Layout.compute(80, 24, true).body
    ov = RewriterRuleOverlay.new(op: "short_circuit", pattern: "/x") # no stub yet: refused
    h = OverlayHarness.new(ov, area: area)
    box = ov.overlay_box(area).not_nil!
    box.h.should be < RewriterRuleOverlay::ROW_COUNT + 5 # the card really is clamped

    down(ov, RewriterRuleOverlay::ROW_COUNT)
    ov.on_save_row?.should be_true
    mb = h.render
    save_y = (box.y...box.bottom).find { |y| mb.row(y).includes?("write a stub response") }
    save_y.should_not be_nil
    save_y = save_y.not_nil!
    mb.row(save_y).includes?('▎').should be_true # the marker is on the row it names
    ov.row_at(box, box.x + 3, save_y).should eq(RewriterRuleOverlay::ROW_SAVE)

    # …and back at the top the name row is drawn again.
    RewriterRuleOverlay::ROW_COUNT.times { ov.handle_key(skey(Termisu::Input::Key::Up)) }
    mb = h.render
    mb.row(box.y + 2).includes?("name:").should be_true
    ov.row_at(box, box.x + 3, box.y + 2).should eq(RewriterRuleOverlay::ROW_NAME)
  end

  # The old `row_at` was `my - first` with no band check, so on a clamped card the preview
  # line and the bottom border read as rows — `options:` and Save. A click on chrome saved.
  it "does not commit from a click on the preview line or the border of a clamped card" do
    area = Layout.compute(80, 24, true).body
    ov = RewriterRuleOverlay.new(pattern: "a", replacement: "b") # valid: a commit would save
    h = OverlayHarness.new(ov, area: area)
    h.render
    box = ov.overlay_box(area).not_nil!
    ov.row_at(box, box.x + 3, box.bottom - 2).should be_nil # preview band
    ov.row_at(box, box.x + 3, box.bottom - 1).should be_nil # bottom border
    h.click(box.x + 3, box.bottom - 2).should eq(:open)
    h.click(box.x + 3, box.bottom - 1).should eq(:open)
    h.commits.should eq(0)
  end
end

# Post-migration surface. This form carries TWO injected couplings, not one: on_commit
# (RewriterController#apply_rewriter_rule) and on_preview (a scan of recent flows). The
# form owns only WHEN to ask for a preview — that gate used to be @rewriter_preview_sig
# on the Runner, and it is what keeps typing from rescanning traffic on every keystroke.
describe "Gori::Tui::RewriterRuleOverlay — Overlay seam" do
  it "exposes the chrome the collapsed Runner ladders used to hard-code" do
    OverlayHarness.new(RewriterRuleOverlay.adding).assert_chrome(OverlayKind::RewriterRule, "REWRITER RULE")
  end

  it "drives fields → ↵ on value → on_commit → close through the generic dispatch" do
    ov = RewriterRuleOverlay.adding
    h = OverlayHarness.new(ov)
    saved = [] of {String, String, String}
    h.on_commit do
      saved << {ov.name, ov.pattern, ov.replacement}
      true
    end

    h.type("strip-csp")
    7.times { h.press(Termisu::Input::Key::Down) } # name → … → find
    h.type("secret")
    h.press(Termisu::Input::Key::Down) # → value
    h.type("REDACTED")
    h.press(Termisu::Input::Key::Enter).should eq(:closed)

    saved.should eq([{"strip-csp", "secret", "REDACTED"}])
  end

  it "blocks an invalid form at commit_blocker on Space, and stays open when the controller rejects a valid one" do
    invalid = RewriterRuleOverlay.adding
    invalid.valid?.should be_false
    hi = OverlayHarness.new(invalid, commit: false)
    invalid.set_selected(RewriterRuleOverlay::ROW_SAVE)
    hi.press(Termisu::Input::Key::Space).should eq(:open)
    hi.commits.should eq(0)
    hi.status.should_not be_nil

    valid = RewriterRuleOverlay.new(pattern: "secret")
    valid.valid?.should be_true
    hv = OverlayHarness.new(valid, commit: false)
    valid.set_selected(RewriterRuleOverlay::ROW_SAVE)
    hv.press(Termisu::Input::Key::Space).should eq(:open)
    hv.commits.should eq(1) # apply_rewriter_rule DID run — it just returned false
  end

  it "esc cancels and a click-away dismisses — neither persists anything" do
    h = OverlayHarness.new(RewriterRuleOverlay.adding)
    h.press(Termisu::Input::Key::Escape).should eq(:closed)
    h.commits.should eq(0)

    away = OverlayHarness.new(RewriterRuleOverlay.adding)
    away.overlay.handle_click(away.area, 0, 0).should eq(:cancel) # raw: not a silent save
    away.click(0, 0).should eq(:closed)
    away.commits.should eq(0)
  end

  it "click selects a row, and a click on Save commits" do
    ov = RewriterRuleOverlay.new(pattern: "secret")
    h = OverlayHarness.new(ov)
    # Rows start at box.y + 2, so row i sits at y = i + 2.
    h.click_in_box(3, RewriterRuleOverlay::ROW_OP + 2).should eq(:open)
    h.click_in_box(3, RewriterRuleOverlay::ROW_SAVE + 2).should eq(:closed)
    h.commits.should eq(1)
  end

  it "asks the injected preview source ONCE per match-relevant change, never for pure nav" do
    ov = RewriterRuleOverlay.adding
    asked = [] of Gori::Store::MatchRule
    ov.on_preview = ->(candidate : Gori::Store::MatchRule) {
      asked << candidate
      "affects 2 of 7 recent flows"
    }
    h = OverlayHarness.new(ov)

    # An empty pattern must never scan (it would match everything); the slot says so.
    h.press(Termisu::Input::Key::Down)
    ov.preview.should eq("enter a pattern to preview")
    asked.should be_empty

    6.times { h.press(Termisu::Input::Key::Down) } # → find
    h.type("secret")
    asked.size.should eq(6) # one scan per character that changed the pattern
    asked.last.pattern.should eq("secret")
    ov.preview.should eq("affects 2 of 7 recent flows")

    # Moving the selection changes no match-relevant field → no rescan, so typing stays
    # responsive no matter how much traffic is in the project.
    before = asked.size
    3.times { h.press(Termisu::Input::Key::Up) }
    h.click_in_box(3, 4)
    h.wheel(3)
    asked.size.should eq(before)
  end

  it "labels the preview slot for a header op (\"header name\", not \"pattern\")" do
    ov = RewriterRuleOverlay.adding
    h = OverlayHarness.new(ov)
    3.times { h.press(Termisu::Input::Key::Down) } # → op
    h.press(Termisu::Input::Key::Right)            # replace → add_header
    ov.header_op?.should be_true
    ov.preview.should eq("enter a header name to preview")
  end

  it "routes IME preedit to the focused text row" do
    h = OverlayHarness.new(RewriterRuleOverlay.adding)
    h.preedit("preedithere")
    h.rendered?("preedithere").should be_true
  end
end

# #1237 — the short-circuit answer's source and options on the rule form.
describe "Gori::Tui::RewriterRuleOverlay — mock sources" do
  it "cycles the source, showing only the rows each one reads" do
    ov = RewriterRuleOverlay.new(op: "short_circuit", pattern: "/x", replacement: "200 OK")
    ov.respond.should eq(Gori::Store::RespondKind::Inline)
    ov.set_selected(RewriterRuleOverlay::ROW_BODY_FILE)
    ov.@sel.should_not eq(RewriterRuleOverlay::ROW_BODY_FILE) # inline has no body file

    ov.set_selected(RewriterRuleOverlay::ROW_RESPOND)
    ov.handle_key(skey(Termisu::Input::Key::Right)) # → body file
    ov.respond.should eq(Gori::Store::RespondKind::File)
    ov.handle_key(skey(Termisu::Input::Key::Right)) # → directory
    ov.respond.should eq(Gori::Store::RespondKind::Dir)
    ov.set_selected(RewriterRuleOverlay::ROW_BODY_FILE)
    ov.@sel.should eq(RewriterRuleOverlay::ROW_BODY_FILE)

    ov.set_selected(RewriterRuleOverlay::ROW_RESPOND)
    ov.handle_key(skey(Termisu::Input::Key::Right)) # → close
    ov.respond.should eq(Gori::Store::RespondKind::Fault)
    ov.fault_kind.should eq(Gori::Store::FaultKind::Close)
    ov.replacement.should eq("") # a fault answers nothing, whatever the buffer holds
    ov.set_selected(RewriterRuleOverlay::ROW_VALUE)
    ov.@sel.should_not eq(RewriterRuleOverlay::ROW_VALUE)
  end

  it "keeps the source rows off every other op" do
    ov = RewriterRuleOverlay.new(op: "replace", pattern: "a", replacement: "b")
    ov.set_selected(RewriterRuleOverlay::ROW_RESPOND)
    ov.@sel.should_not eq(RewriterRuleOverlay::ROW_RESPOND)
    ov.set_selected(RewriterRuleOverlay::ROW_OPTIONS)
    ov.@sel.should_not eq(RewriterRuleOverlay::ROW_OPTIONS)
    ov.respond_args.should eq("")
  end

  it "stores only the options the source reads, and validates through the shared validator" do
    ov = RewriterRuleOverlay.new(op: "short_circuit", pattern: "GET /static/", replacement: "",
      body_file: "/srv/js", respond: "dir")
    ov.options = Gori::Store::RespondArgs.new(strip_prefix: "/static/", fallthrough: true, delay_ms: 5)
    ov.respond_args.should eq(%({"strip_prefix":"/static/","fallthrough":true,"delay_ms":5}))
    ov.valid?.should be_true

    ov.options = Gori::Store::RespondArgs.new(strip_prefix: "static")
    ov.valid?.should be_false
    ov.invalid_reason.should contain("strip prefix")

    fault = RewriterRuleOverlay.new(op: "short_circuit", pattern: "/pay", respond: "fault",
      respond_args: %({"fault":"hang","hang_ms":900}))
    fault.fault_kind.should eq(Gori::Store::FaultKind::Hang)
    fault.respond_args.should eq(%({"fault":"hang","hang_ms":900}))
    fault.valid?.should be_true
    # Switching to a different fault drops the hang bound it no longer reads.
    fault.set_selected(RewriterRuleOverlay::ROW_RESPOND)
    fault.handle_key(skey(Termisu::Input::Key::Left)) # hang → reset
    fault.respond_args.should eq(%({"fault":"reset"}))
  end

  it "opens the options sub-editor from its row" do
    ov = RewriterRuleOverlay.new(op: "short_circuit", pattern: "/x", replacement: "200 OK")
    opened = 0
    ov.on_edit_options = -> { opened += 1; nil }
    ov.set_selected(RewriterRuleOverlay::ROW_OPTIONS)
    ov.handle_key(skey(Termisu::Input::Key::Enter)).should eq(:stay)
    opened.should eq(1)
  end

  it "carries an edited rule's source and options" do
    rule = Gori::Store::MatchRule.new(3_i64, true, Gori::Store::RuleTarget::Request,
      Gori::Store::RulePart::Head, "/pay", "", Gori::Store::RuleOp::ShortCircuit,
      respond: Gori::Store::RespondKind::Fault, respond_args: %({"fault":"reset","delay_ms":250}))
    ov = RewriterRuleOverlay.editing(rule)
    ov.fault_kind.should eq(Gori::Store::FaultKind::Reset)
    ov.options.delay_ms.should eq(250)
    ov.candidate_rule.respond.should eq(Gori::Store::RespondKind::Fault)
    ov.candidate_rule.respond_args.should eq(%({"fault":"reset","delay_ms":250}))
  end
end

# The hint's ↵ segment follows the row: rows before the last text row move on, the value row
# commits, and a short-circuit op's response / options rows open their sub-editor.
describe "Gori::Tui::RewriterRuleOverlay ↵ hint" do
  it "names what ↵ does on the selected row" do
    ov = RewriterRuleOverlay.new(op: "replace", pattern: "a", replacement: "b")
    ov.footer_text.should contain("Enter:Next") # opens on the name row
    ov.set_selected(RewriterRuleOverlay::ROW_VALUE)
    ov.footer_text.should contain("Enter:Save")
    ov.set_selected(RewriterRuleOverlay::ROW_SAVE)
    ov.footer_text.should contain("Enter:Save")

    stub = RewriterRuleOverlay.new(op: "short_circuit", pattern: "/x", replacement: "200 OK")
    stub.set_selected(RewriterRuleOverlay::ROW_VALUE)
    stub.footer_text.should contain("Enter:Open")
    stub.handle_key(skey(Termisu::Input::Key::Enter)).should eq(:stay)
  end
end

describe "Gori::Tui::RewriterRuleOverlay ↵ on a form that cannot save" do
  it "lands on the row the Save label is about" do
    {
      RewriterRuleOverlay.new(op: "replace", match: "regex", pattern: "(a")                               => RewriterRuleOverlay::ROW_FIND,
      RewriterRuleOverlay.new(op: "replace", pattern: "a", host: "a.test:8080")                           => RewriterRuleOverlay::ROW_HOST,
      RewriterRuleOverlay.new(op: "pipe", pattern: "a")                                                   => RewriterRuleOverlay::ROW_VALUE,
      RewriterRuleOverlay.new(op: "json_set", part: "body", pattern: "$.a", replacement: "x")             => RewriterRuleOverlay::ROW_VALUE,
      RewriterRuleOverlay.new(op: "short_circuit", pattern: "/x")                                         => RewriterRuleOverlay::ROW_VALUE,
      RewriterRuleOverlay.new(op: "short_circuit", pattern: "/x", replacement: "200 OK", respond: "file") => RewriterRuleOverlay::ROW_BODY_FILE,
    }.each do |ov, row|
      ov.set_selected(RewriterRuleOverlay::ROW_SAVE)
      ov.commit_blocker.should eq("not saved — #{ov.invalid_reason}")
      ov.@sel.should eq(row)
    end
  end
end

# A paste reaches a modal key by key, and this form's preview rescans recent flows: a scan per
# pasted character held a 5,000-character paste for ~9 s. The Runner hands a tick's keys (or a
# whole bracketed paste) over as one batch (`Overlay#batching?`), and the preview runs once
# when it ends.
describe "Gori::Tui::RewriterRuleOverlay preview over a batch of keys" do
  it "scans once, at the end, over the text the keys built" do
    ov = RewriterRuleOverlay.adding
    asked = [] of String
    ov.on_preview = ->(candidate : Gori::Store::MatchRule) {
      asked << candidate.pattern
      "affects 0 of 0 recent flows"
    }
    ov.set_selected(RewriterRuleOverlay::ROW_FIND)
    ov.batching = true
    stype(ov, "x" * 5000)
    asked.should be_empty
    ov.batch_ended
    ov.batching?.should be_false
    asked.should eq(["x" * 5000])
    stype(ov, "y") # typed after the batch: per key again
    asked.should eq(["x" * 5000, "x" * 5000 + "y"])
  end
end
