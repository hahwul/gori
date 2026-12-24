require "../spec_helper"
require "../support/memory_backend"

include Gori::Tui

private REG = Gori::Decoder.default_registry

private def render_decoder(*, input : String, chain : String, pane : Symbol = :input,
                           popup : ChainComplete = ChainComplete.new,
                           run_hooks : Bool = true,
                           w : Int32 = 80, h : Int32 = 30) : MemoryBackend
  view = DecoderView.new
  ta = TextArea.new(input)
  result = Gori::Decoder.run(REG, input.to_slice, chain, run_hooks: run_hooks)
  backend = MemoryBackend.new(w, h)
  view.render(Screen.new(backend), Rect.new(0, 0, w, h),
    input: ta, chain: chain, chain_cx: chain.size, chain_pre: "",
    result: result, pane: pane, focused: true, popup: popup)
  backend
end

describe Gori::Tui::DecoderView do
  it "renders the pipeline notebook sections + per-step intermediates + output" do
    b = render_decoder(input: "hello", chain: "base64 > sha256")
    b.contains?("INPUT").should be_true
    b.contains?("hello").should be_true
    b.contains?("CHAIN").should be_true
    b.contains?("base64 > sha256").should be_true
    b.contains?("PIPELINE").should be_true
    b.contains?("base64").should be_true   # step 1 name
    b.contains?("aGVsbG8=").should be_true # step 1 intermediate output
    b.contains?("sha256").should be_true   # step 2 name
    b.contains?("OUTPUT").should be_true

    expected = String.new(Gori::Decoder.run(REG, "hello".to_slice, "base64 > sha256").output.not_nil!)
    b.contains?(expected[0, 24]).should be_true # the final sha256 hex
  end

  it "shows the identity hint and mirrors input when the chain is empty" do
    b = render_decoder(input: "plain text", chain: "")
    b.contains?("no chain").should be_true
    b.contains?("plain text").should be_true
  end

  it "paints the output mode on the OUTPUT card as a state, whatever the chord" do
    previous = Gori::Settings.keymap_overrides
    begin
      Gori::Settings.keymap_overrides = {"decoder.mode" => ["alt-x"]}
      view = DecoderView.new
      view.set_registry(Gori::Verbs.registry)
      input = TextArea.new("plain text")
      result = Gori::Decoder.run(REG, input.text.to_slice, "")
      backend = MemoryBackend.new(80, 30)
      view.render(Screen.new(backend), Rect.new(0, 0, 80, 30),
        input: input, chain: "", chain_cx: 0, chain_pre: "",
        result: result, pane: :output, focused: true, popup: ChainComplete.new)
      backend.contains?(" AUTO ").should be_true
      backend.contains?("⌥X").should be_false
    ensure
      Gori::Settings.keymap_overrides = previous
    end
  end

  it "renders a failed step in the pipeline without crashing" do
    b = render_decoder(input: "!!notbase64!!", chain: "base64-decode > sha256")
    b.contains?("✗").should be_true
    b.contains?("chain failed").should be_true # OUTPUT header marks the failure
  end

  # A chain whose `exec:` step was WITHHELD (`run_hooks: false` — a project open, a library
  # edit) has no output either, and the header used to call that a failure: `✗ chain failed`
  # over the operator's own command reads as "your command is broken" (#818).
  it "says HELD, not failed, when a hook was withheld" do
    b = render_decoder(input: "hello", chain: "exec:/bin/cat", run_hooks: false)
    b.contains?("chain held").should be_true
    b.contains?("chain failed").should be_false
  end

  it "draws the autocomplete dropdown when the chain pane has an open popup" do
    popup = ChainComplete.new
    popup.set(["base64-encode", "base64url-encode"], 0, 3)
    b = render_decoder(input: "x", chain: "bas", pane: :chain, popup: popup)
    b.contains?("base64-encode").should be_true
    b.contains?("base64url-encode").should be_true
  end

  it "keeps the dropdown inside the body when a match is as wide as the card" do
    # The dropdown starts two cells in (past the "› " prompt) but was clamped to the FIELD's
    # full width, so a match as long as the card — `quoted-printable-encode` on a narrow body,
    # or any saved chain the operator named at length — ran past the field and painted outside
    # the body rect altogether.
    body_w = 26
    popup = ChainComplete.new
    popup.set(["quoted-printable-encode"], 0, 0)
    view = DecoderView.new
    reg = Gori::Decoder.default_registry
    backend = MemoryBackend.new(body_w + 8, 20) # a screen wider than the body, to see a spill
    view.render(Screen.new(backend), Rect.new(0, 0, body_w, 20),
      input: TextArea.new("x"), chain: "", chain_cx: 0, chain_pre: "",
      result: Gori::Decoder.run(reg, "x".to_slice, ""), pane: :chain, focused: true, popup: popup)
    (0...20).each do |y|
      backend.row(y)[body_w..].strip.should be_empty, "row #{y} painted past the body"
    end
    backend.contains?("quoted-printable-enc").should be_true # ...and it is still readable
    # The CHAIN card stays closed: the dropdown is clamped to the FIELD, so the card's own
    # bottom-right corner is the one cell on that row it does not take.
    backend.row(7).should end_with("╯#{" " * 8}")
  end

  # The save/load mini-prompt this view used to draw over the OUTPUT region is gone: naming
  # and recalling a chain are centered modals now (NamePromptOverlay / LibraryPicker), so
  # the coverage moved to spec/tui/library_overlays_spec.cr.

  # Was "hscroll_output scrolls a long OUTPUT line sideways into view (shift+←/→)". The OUTPUT
  # pane soft-wraps now, like the Repeater's RESPONSE that draws the same line, so the whole
  # `hscroll_output` chain is retired and both ends of a long decoded line are on screen at
  # once. Still under test: that the tail of a line wider than the pane is reachable at all —
  # which is what the h-scroll pair existed to provide.
  it "wraps a long OUTPUT line instead of scrolling it sideways" do
    view = DecoderView.new
    long_line = "HEAD" + ("." * 150) + "TAIL"
    # `result` (the OUTPUT content) is independent of the `input:` TextArea (the INPUT
    # card's own display) — keep INPUT short/unrelated so its echo of the long line's head
    # can't be mistaken for the OUTPUT card's content.
    result = Gori::Decoder.run(REG, long_line.to_slice, "")
    rect = Rect.new(0, 0, 80, 30)
    render_args = {
      input: TextArea.new("unrelated"), chain: "", chain_cx: 0, chain_pre: "",
      result: result, pane: :output, focused: true, popup: ChainComplete.new,
    }

    backend = MemoryBackend.new(80, 30)
    view.render(Screen.new(backend), rect, **render_args)
    backend.contains?("HEAD").should be_true
    backend.contains?("TAIL").should be_true # on a continuation row, not off the right edge
    # …and on a LOWER row: this is a wrap, not a pane wide enough to hold the whole line.
    head_row = (0...30).find { |y| backend.row(y).includes?("HEAD") }.not_nil!
    tail_row = (0...30).find { |y| backend.row(y).includes?("TAIL") }.not_nil!
    tail_row.should be > head_row
  end

  # The OUTPUT text is split on '\n' into the pane's lines, and the control-char sanitizer used
  # to fold '\n' into '·' along with everything else — so every multi-line result (jwt-decode,
  # msgpack/cbor → JSON, a `typo` variant list, an inflated body) arrived as ONE line: the
  # gutter only ever numbered 1, ^G had nothing to reach, and ^F could only match line 0.
  it "keeps a multi-line OUTPUT on separate lines, and still marks other control bytes" do
    view = DecoderView.new
    jwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJhZG1pbiJ9.sig"
    result = Gori::Decoder.run(REG, jwt.to_slice, "jwt-decode")
    text = view.output_text(result)
    text.lines.size.should be > 1
    text.should contain("\n")
    view.output_search_lines("payload", result).should_not be_empty
    view.output_search_lines("payload", result).first.should be > 0 # a line the fold hid

    # The rest of the C0 set is still substituted — that is what the sanitizer is FOR: a
    # control byte reaches `screen.cell` as a blank, which reads as truncated output.
    ctrl = Gori::Decoder.run(REG, "610062".to_slice, "hex-decode")
    view.output_text(ctrl).should eq "a·b"
  end

  # `output_copy` (copy the whole pane) has always handed over the raw text; the SELECTION
  # copy read the drawn lines, so it substituted '·' for the very bytes an operator was
  # lifting out to paste somewhere else.
  it "copies the OUTPUT verbatim, not the '·'-substituted view it draws" do
    view = DecoderView.new
    result = Gori::Decoder.run(REG, "610062".to_slice, "hex-decode") # "a\0b"
    view.render(Screen.new(MemoryBackend.new(80, 30)), Rect.new(0, 0, 80, 30),
      input: TextArea.new("610062"), chain: "hex-decode", chain_cx: 10, chain_pre: "",
      result: result, pane: :output, focused: true, popup: ChainComplete.new)

    view.output_text(result).should eq "a·b"           # drawn with the marker
    view.output_copy(result).should eq "a\u0000b"      # whole-pane copy: the real byte
    view.output_copy_text(result).should eq "a\u0000b" # caret line / selection: the same
  end

  # `DecoderController#handle_output` pops focus up to the CHAIN field when `output_at_top?`,
  # so that predicate decides whether ↑ walks the pane or leaves it. Measured on the logical
  # line alone, a caret three rows into a wrapped line 0 answers true — and ↑ would abandon the
  # very rows it was asked to walk. `ReadPane#at_top?` measures the first VISUAL row; this pins
  # it through the wiring that actually ships, not just on a bare pane.
  it "is not 'at top' while the OUTPUT caret sits on a continuation row of line 0" do
    view = DecoderView.new
    long_line = "0123456789" * 20
    result = Gori::Decoder.run(REG, long_line.to_slice, "")
    rect = Rect.new(0, 0, 80, 30)
    render_args = {
      input: TextArea.new("unrelated"), chain: "", chain_cx: 0, chain_pre: "",
      result: result, pane: :output, focused: true, popup: ChainComplete.new,
    }
    view.render(Screen.new(MemoryBackend.new(80, 30)), rect, **render_args)

    view.output_at_top?.should be_true
    view.output_move(1, 0, result) # one VISUAL row down — still on line 0
    view.output_at_top?.should be_false
    view.output_move(-1, 0, result)
    view.output_at_top?.should be_true
  end

  it "lights only the focused section's card border gold (per-pane focus)" do
    # Each section is its own card now (not a divided single frame), so focusing
    # INPUT must gild only the INPUT card — the read-only PIPELINE/OUTPUT cards
    # stay hairline grey. The card's top-left corner '╭' carries the border colour.
    view = DecoderView.new
    backend = MemoryBackend.new(80, 30)
    rect = Rect.new(0, 0, 80, 30)
    result = Gori::Decoder.run(REG, "x".to_slice, "hex")
    view.render(Screen.new(backend), rect,
      input: TextArea.new("x"), chain: "hex", chain_cx: 3, chain_pre: "",
      result: result, pane: :input, focused: true, popup: ChainComplete.new)

    corners = (0...30).select { |y| backend.grid[y][0] == '╭' }
    corners.size.should eq 4 # one per card: INPUT, CHAIN, PIPELINE, OUTPUT

    backend.fg_at(0, corners[0]).should eq(Theme.focus_gold) # INPUT (focused) → gold
    backend.fg_at(0, corners[1]).should eq(Theme.border)     # CHAIN (unfocused) → grey
    backend.fg_at(0, corners[2]).should eq(Theme.border)     # PIPELINE (read-only) → grey
    backend.fg_at(0, corners[3]).should eq(Theme.border)     # OUTPUT (read-only) → grey
  end

  it "gilds the CHAIN card border when the chain pane holds focus" do
    view = DecoderView.new
    backend = MemoryBackend.new(80, 30)
    result = Gori::Decoder.run(REG, "x".to_slice, "hex")
    view.render(Screen.new(backend), Rect.new(0, 0, 80, 30),
      input: TextArea.new("x"), chain: "hex", chain_cx: 3, chain_pre: "",
      result: result, pane: :chain, focused: true, popup: ChainComplete.new)
    corners = (0...30).select { |y| backend.grid[y][0] == '╭' }
    backend.fg_at(0, corners[0]).should eq(Theme.border)     # INPUT (unfocused) → grey
    backend.fg_at(0, corners[1]).should eq(Theme.focus_gold) # CHAIN (focused) → gold
  end

  it "gilds the OUTPUT card border when the (read-only but navigable) output pane holds focus" do
    view = DecoderView.new
    backend = MemoryBackend.new(80, 30)
    result = Gori::Decoder.run(REG, "x".to_slice, "hex")
    view.render(Screen.new(backend), Rect.new(0, 0, 80, 30),
      input: TextArea.new("x"), chain: "hex", chain_cx: 3, chain_pre: "",
      result: result, pane: :output, focused: true, popup: ChainComplete.new)
    corners = (0...30).select { |y| backend.grid[y][0] == '╭' }
    backend.fg_at(0, corners[0]).should eq(Theme.border)     # INPUT → grey
    backend.fg_at(0, corners[1]).should eq(Theme.border)     # CHAIN → grey
    backend.fg_at(0, corners[2]).should eq(Theme.border)     # PIPELINE → grey
    backend.fg_at(0, corners[3]).should eq(Theme.focus_gold) # OUTPUT (focused) → gold
  end
end

describe Gori::Tui::ChainComplete do
  it "replaces the token under the caret with the chosen converter + separator" do
    c = ChainComplete.new
    c.set(["sha256"], 9, 12) # "base64 > sha" — token span [9,12)
    chain, cx = c.accept("base64 > sha", 12)
    chain.should eq("base64 > sha256 > ")
    cx.should eq(chain.size)
  end

  it "does not produce a doubled separator when the token abuts a separator" do
    c = ChainComplete.new
    c.set(["url-encode"], 0, 3)            # "b64>sha256" — but completing the first token "url"
    chain, _ = c.accept("url>sha256", 3)   # token [0,3) = "url", tail ">sha256"
    chain.should eq("url-encode > sha256") # NOT "url-encode > >sha256"
  end

  it "keeps the selected row on-screen when it scrolls past the 8-row fold" do
    c = ChainComplete.new
    names = (1..20).map { |i| "conv#{i.to_s.rjust(2, '0')}" }
    c.set(names, 0, 0)
    14.times { c.move(1) } # select index 14 (well past the 8 visible)
    c.selected.should eq 14
    backend = MemoryBackend.new(60, 20)
    inner = Rect.new(0, 0, 60, 20)
    c.render(Screen.new(backend), Rect.new(0, 0, 40, 1), inner)
    backend.contains?("conv15").should be_true # the selected (1-based) row is painted, not clipped
  end

  it "is closed until a non-empty match set is supplied" do
    c = ChainComplete.new
    c.open?.should be_false
    c.set([] of String, 0, 0)
    c.open?.should be_false
    c.set(["hex"], 0, 3)
    c.open?.should be_true
  end
end

describe "DecoderView OUTPUT control bytes" do
  # Decoding is precisely where raw control bytes surface — an unhex/base64 of a binary blob is
  # the whole point of the tab. The OUTPUT rows draw through `screen.text`, which gives every
  # A decoded tab is rendered as ⟨TAB⟩, and wrapping must count that badge's width to keep the
  # tail reachable in the OUTPUT pane.
  it "wraps a decoded line containing control bytes so its end is reachable" do
    line = "STARTTOK#{"\t" * 100}ENDTOK"
    Screen.display_width(line).should eq(514)
    Screen.draw_width(line).should eq(514)
    input = line.to_slice.hexstring
    result = Gori::Decoder.run(REG, input.to_slice, "unhex")
    String.new(result.output.not_nil!).should eq(line) # the decode really produced the tabs

    view = DecoderView.new
    ta = TextArea.new(input)
    rect = Rect.new(0, 0, 80, 30)
    render = ->(b : MemoryBackend) do
      view.render(Screen.new(b), rect, input: ta, chain: "unhex", chain_cx: 5, chain_pre: "",
        result: result, pane: :output, focused: true, popup: ChainComplete.new)
    end

    # Assert on the OUTPUT card ALONE: the PIPELINE card above it echoes the same decoded
    # bytes as the unhex step's intermediate and does NOT wrap, so a whole-grid match would
    # report that copy (cf. the wrap spec above, which keeps INPUT unrelated for the same
    # reason).
    top = 0
    at0 = MemoryBackend.new(80, 30)
    render.call(at0)
    top = (0...30).index { |y| at0.row(y).includes?("OUTPUT") }.not_nil!
    rows = (top...30).map { |y| at0.row(y) }
    card = rows.join("\n")
    card.should contain("STARTTOK")
    card.should contain("ENDTOK") # the tail wrapped onto a later row rather than being clipped
    # …and onto a DIFFERENT row: the named badges are included in the wrap measure.
    start_row = rows.index { |r| r.includes?("STARTTOK") }.not_nil!
    end_row = rows.index { |r| r.includes?("ENDTOK") }.not_nil!
    end_row.should be > start_row
  end
end

# ---- defects a review of the view found ----------------------------------------------

private def render_view(view : DecoderView, result : Gori::Decoder::ChainResult, *, pane : Symbol,
                        chain : String = "", chain_cx : Int32 = 0, w : Int32 = 80, h : Int32 = 30) : MemoryBackend
  backend = MemoryBackend.new(w, h)
  view.render(Screen.new(backend), Rect.new(0, 0, w, h),
    input: TextArea.new("x"), chain: chain, chain_cx: chain_cx, chain_pre: "",
    result: result, pane: pane, focused: true, popup: ChainComplete.new)
  backend
end

describe Gori::Tui::DecoderView do
  # HEX/B64 is ONE line where the text mode had many. The caret and any ⇧-selection were
  # carried over verbatim, so after `^X` no caret was drawn, `y` copied "" (or a hex fragment
  # at the old offsets) and ↑ needed two presses to reach CHAIN.
  it "resets the OUTPUT caret and selection when ^X changes the text it addresses" do
    view = DecoderView.new
    jwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJhZG1pbiJ9.sig"
    result = Gori::Decoder.run(REG, jwt.to_slice, "jwt-decode")
    render_view(view, result, pane: :output)
    3.times { view.output_move(1, 0, result) }
    view.output_move(1, 0, result, selecting: true)
    view.output_selection?.should be_true
    view.cycle_out_mode # → HEX
    render_view(view, result, pane: :output)
    view.output_selection?.should be_false
    view.output_at_top?.should be_true
    view.output_copy_text(result).should eq String.new(result.output.not_nil!).to_slice.hexstring
  end

  # A spec wider than the field was clipped at the card border with the caret off-screen,
  # so every further keystroke was blind. The field scrolls with the caret now.
  it "windows the CHAIN field around the caret so a long spec stays editable" do
    view = DecoderView.new
    chain = "base64-decode > url-decode > json-unescape > sha256 > hex-encode > upper > reverse > lower"
    chain.size.should be > 76
    result = Gori::Decoder.run(REG, "x".to_slice, chain)
    b = render_view(view, result, pane: :chain, chain: chain, chain_cx: chain.size)
    field = (0...30).map { |y| b.row(y) }.find!(&.starts_with?("│› ")) # the CHAIN row alone
    field.should contain("> lower")                                    # the tail, where the caret is, is on screen
    field.should_not contain("base64-decode")                          # scrolled off the left
    off, vw = view.chain_window(Rect.new(0, 0, 80, 3), chain, chain.size, "")
    vw.should eq 76
    (chain.size - off).should be < vw
    view.chain_window(Rect.new(0, 0, 80, 3), chain, 0, "")[0].should eq 0 # caret at the head: no window
  end

  # The step NAME was drawn with no width clamp: an `exec:` step's name is its whole argv,
  # which ran over the card's right border and left the trailing status a zero-width draw.
  it "clamps a PIPELINE row's step name inside the card" do
    view = DecoderView.new
    argv = "exec:/nonexistent/tool " + ("--flag=value " * 10)
    result = Gori::Decoder.run(REG, "x".to_slice, argv, run_hooks: false)
    b = render_view(view, result, pane: :input)
    y = (0...30).find { |row| b.row(row).includes?("1 exec:") }.not_nil!
    b.row(y)[79].should eq '│'
  end

  it "answers the same text for 'copy all' and the selection copy on a failed chain" do
    view = DecoderView.new
    result = Gori::Decoder.run(REG, "!!!".to_slice, "base64-decode")
    render_view(view, result, pane: :output)
    view.output_copy(result).should eq view.output_copy_text(result)
    view.output_copy(result).should contain("✗ base64-decode")
  end

  # A preview is one row; deriving it from the WHOLE intermediate (a base64 pass over
  # megabytes) on every frame stalled the UI fiber for anything that redrew.
  it "previews a large intermediate from a bounded prefix, once per recompute" do
    view = DecoderView.new
    big = Bytes.new(4 * 1024 * 1024) { |i| (i % 251).to_u8 }
    result = Gori::Decoder.run(REG, big, "hex-encode > base64-encode")
    render_view(view, result, pane: :input)
    t = Time.instant
    20.times { render_view(view, result, pane: :input) }
    (Time.instant - t).should be < 2.seconds # was ~0.5 s per frame for two 8-16 MiB steps
    b = render_view(view, result, pane: :input)
    b.contains?("1 hex-encode › " + big[0, 8].hexstring).should be_true
  end
end

describe "DecoderView previews of a trimmed result" do
  it "draws the same rows from the bytes a kept result holds" do
    keep = DecoderView::STEP_KEEP
    # A character on every side of the cut, and bytes that are not text at all.
    subjects = (0..4).map { |i| ("a" * (DecoderView::PREVIEW_BYTES - i) + "한글\u{1F600}" * 40).to_slice }
    subjects << Bytes.new(9000) { |i| (i % 251).to_u8 }
    subjects.each do |bytes|
      steps = {bytes, "end".to_slice}.map do |held|
        Gori::Decoder::StepResult.new("upper", REG["upper"], Gori::Decoder::StepState::Ok, held)
      end
      result = Gori::Decoder::ChainResult.new(Bytes.empty, steps.to_a)
      result.trim(0, keep).steps[0].output.not_nil!.size.should eq keep
      previews = {result, result.trim(0, keep)}.map do |r|
        view = DecoderView.new
        render_view(view, r, pane: :input)
        view.@step_previews.dup
      end
      previews[0].size.should eq 2
      previews[1].should eq previews[0]
    end
  end
end

describe "DecoderView output lifetime" do
  it "keeps search, line jumps and raw selections aligned at a checkpoint" do
    view = DecoderView.new
    result = Gori::Decoder.run(REG, ("\n" * 31 + "한\t글\r\n끝\n").to_slice, "")
    view.output_search_lines("·글", result).should eq([31])
    view.goto_output_line(32, result)
    view.output_copy_text(result).should eq("한\t글\r")
    view.output_move(0, 2, result, selecting: true)
    view.output_copy_text(result).should eq("한\t")
    view.goto_output_line(34, result)
    view.output_copy_text(result).should be_empty
  end

  it "releases the previous document from both the view and pane before redraw" do
    view = DecoderView.new
    result = Gori::Decoder.run(REG, "first\nlast".to_slice, "")
    view.goto_output_line(2, result)
    view.reset_output_scroll
    view.@output.should be_nil
    view.@out.empty?.should be_true
    view.output_copy_text(result).should eq("first")
    view.cycle_out_mode
    view.@out.empty?.should be_true
    view.output_copy_text(result).should eq("first\nlast".to_slice.hexstring)
  end
end

describe "DecoderView visible previews" do
  it "does no work for hidden rows or clipped previews and fills them on resize" do
    view = DecoderView.new
    result = Gori::Decoder.run(REG, "hello".to_slice, "upper > lower > upper")
    args = {input: TextArea.new("x"), chain: "", chain_cx: 0, chain_pre: "",
            result: result, pane: :output, focused: true, popup: ChainComplete.new}
    screen = Screen.new(MemoryBackend.new(80, 30))
    view.render(screen, Rect.new(0, 0, 10, 12), **args)
    view.@step_previews.should be_empty
    view.render(screen, Rect.new(0, 0, 80, 12), **args)
    view.@step_previews.should eq({0 => "HELLO"})
    view.render(screen, Rect.new(0, 0, 80, 30), **args)
    view.@step_previews.values.should eq(["HELLO", "hello", "HELLO"])
    view.invalidate_previews
    view.@step_previews.should be_empty
  end
end

describe "DecoderView clipping" do
  it "backs off only for a real split glyph and keeps Base64 groups intact" do
    head = "a" * (DecoderView::PREVIEW_BYTES - 1)
    binary = Bytes.new(DecoderView::PREVIEW_BYTES + 1, 0x80_u8)
    invalid = (head + "\x80\x80").to_slice
    steps = [binary, (head + "한").to_slice, invalid].map do |bytes|
      Gori::Decoder::StepResult.new("test", nil, Gori::Decoder::StepState::Ok, bytes)
    end
    result = Gori::Decoder::ChainResult.new(Bytes.empty, steps)
    view = DecoderView.new
    view.render(Screen.new(MemoryBackend.new(80, 30)), Rect.new(0, 0, 80, 30),
      input: TextArea.new(""), chain: "", chain_cx: 0, chain_pre: "",
      result: result, pane: :output, focused: true, popup: ChainComplete.new)
    view.@step_previews[0].should eq(Base64.strict_encode(binary[0, DecoderView::PREVIEW_BYTES]))
    view.@step_previews[1].should eq(head)
    view.@step_previews[2].should eq(Base64.strict_encode(invalid[0, DecoderView::PREVIEW_BYTES]))
  end

  it "contains the prompt, caret, step numbers and popup inside narrow cards" do
    popup = ChainComplete.new
    popup.set(["example"], 0, 0)
    result = Gori::Decoder.run(REG, "x".to_slice, "upper")
    (1..12).each do |width|
      [:chain, :output].each do |pane|
        backend = MemoryBackend.new(30, 16)
        rect = Rect.new(2, 1, width, 12)
        view = DecoderView.new
        view.render(Screen.new(backend), rect, input: TextArea.new("x"), chain: "upper",
          chain_cx: 5, chain_pre: "", result: result, pane: pane, focused: true, popup: popup)
        (1...rect.bottom).each do |y|
          backend.row(y)[rect.right..].strip.should be_empty, "width #{width}, row #{y}"
        end
        next if width < 2
        regions = view.layout(rect)
        {regions.chain, regions.pipeline}.each do |card|
          backend.grid[card.y + 1][card.right - 1].should eq('│')
        end
      end
    end
  end

  it "sizes the popup in cells and skips it when there is no row below the field" do
    popup = ChainComplete.new
    popup.set(["가나다라마바사아자차끝"], 0, 0)
    backend = MemoryBackend.new(40, 6)
    screen = Screen.new(backend)
    popup.render(screen, Rect.new(0, 1, 40, 1), Rect.new(0, 0, 40, 2))
    backend.row(2).strip.should be_empty
    popup.render(screen, Rect.new(0, 1, 40, 1), Rect.new(0, 0, 40, 6))
    backend.row(2).should contain("끝")
  end
end

describe Gori::Tui::ChainComplete do
  it "trims Unicode whitespace and extra separators without changing the suffix" do
    popup = ChainComplete.new
    popup.set(["upper"], 0, 2)
    popup.accept("up　 ,|>　한글", 2).should eq({"upper > 한글", 8})
  end

  it "remeasures the dropdown after a resize or new matches" do
    popup = ChainComplete.new
    backend = MemoryBackend.new(50, 5)
    screen = Screen.new(backend)
    inner = Rect.new(0, 0, 50, 5)
    popup.set(["short"], 0, 0)
    popup.render(screen, Rect.new(0, 0, 50, 1), inner)
    popup.set(["a" * 22 + "END"], 0, 0)
    popup.render(screen, Rect.new(0, 0, 50, 1), inner)
    backend.contains?("END").should be_true
    popup.render(screen, Rect.new(0, 1, 8, 1), inner)
    backend.row(2)[8..].strip.should be_empty
  end
end
