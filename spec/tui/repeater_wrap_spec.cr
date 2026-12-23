require "../spec_helper"
require "../support/memory_backend"

include Gori::Tui

# The response body rect the view derives internally, re-derived here so a click spec can
# aim at a real cell. Mirrors `resp_click_to_cursor` / `render`: the TARGET card band, then
# the right half of what is left, then the card's 1-cell inset.
private def resp_body_rect(rect : Gori::Tui::Rect) : Gori::Tui::Rect
  target_h = {rect.h, 3}.min # target_card_h with no SNI override
  content = Gori::Tui::Rect.new(rect.x, rect.y + target_h, rect.w, {rect.h - target_h, 0}.max)
  half = {(content.w - 1) // 2, 1}.max
  Gori::Tui::Rect.new(content.x + half + 1, content.y, {content.w - half - 1, 1}.max, content.h).inset(1, 1)
end

private def loaded_view(body : String, ct : String = "text/plain") : Gori::Tui::RepeaterView
  view = Gori::Tui::RepeaterView.new
  view.load_blank
  view.focus_pane(:response)
  hdr = "HTTP/1.1 200 OK\r\nContent-Type: #{ct}\r\n\r\n"
  view.apply(Gori::Repeater::Result.new(hdr.to_slice, body.to_slice, nil, 1000_i64))
  view
end

describe "Gori::Tui::RepeaterView soft wrap" do
  [:request, :target].each do |pane|
    it "seeks the last wrapped response row from #{pane} focus without extending a selection" do
      rect = Rect.new(0, 0, 80, 14)
      body = resp_body_rect(rect)
      view = loaded_view(("x" * 160 + "\n") * 24 + "LAST ROW")
      backend = MemoryBackend.new(rect.w, rect.h)
      screen = Screen.new(backend)
      screen.scrollbars = bars = Scrollbars.new
      view.resp_move(1, 0, selecting: true)
      view.resp_cursor.selection?.should be_true
      view.focus_pane(pane)
      view.render(screen, rect)
      if pane == :request
        bars.press(body.right, body.bottom - 1) { fail "unexpected list click" }.should be_true
      else
        bars.press(body.right, body.y) { fail "unexpected list click" }.should be_true
        view.focus.should eq(pane)
        bars.drag(body.bottom - 1).should be_true
      end
      bars.clear
      view.render(screen, rect)
      backend.row(body.bottom - 1).should contain("LAST ROW")
      view.focus.should eq(:response)
      view.resp_cursor.selection?.should be_false
    end
  end

  # The Burp-style contract, on the RESPONSE side: a body line too wide for the pane spills
  # onto continuation rows, and the row number is printed once, on the first of them.
  it "wraps a long response line and numbers only its first visual row" do
    Gori::Settings.show_gutter = true
    view = loaded_view("HEAD#{"." * 80}TAIL")
    rect = Rect.new(0, 0, 80, 20)
    b = MemoryBackend.new(80, 20)
    view.render(Screen.new(b), rect)
    body = resp_body_rect(rect)
    # Find the row holding HEAD; the row under it is a continuation with a blank gutter.
    head_row = (0...20).find { |y| b.row(y).includes?("HEAD") }.not_nil!
    gw = Gutter.width(4)                                # status line + header + blank + body
    b.row(head_row)[body.x, gw].should_not eq(" " * gw) # numbered
    b.row(head_row + 1)[body.x, gw].should eq(" " * gw) # continuation: no number
    b.contains?("TAIL").should be_true                  # the tail is on screen, not clipped away
  ensure
    Gori::Settings.show_gutter = true
  end

  # The inverse of that render. Before wrap, screen row N of the response WAS logical line
  # scroll+N, so a click on a continuation row selected a line that isn't even drawn there.
  it "round-trips a click on a continuation row of the response body" do
    view = loaded_view("0123456789" * 12) # 120 chars, one body line
    rect = Rect.new(0, 0, 80, 20)
    b = MemoryBackend.new(80, 20)
    view.render(Screen.new(b), rect)
    body = resp_body_rect(rect)
    gw = Gori::Settings.show_gutter ? Gutter.width(4) : 0
    cw = body.w - gw
    # The body line is the 4th row of the message (status, header, blank, body), so its
    # first visual row is at body.y + 3; the one under it is its continuation.
    view.resp_click_to_cursor(rect, body.x + gw + 2, body.y + 4)
    view.resp_cursor.cy.should eq(3)      # still the BODY line …
    view.resp_cursor.cx.should eq(cw + 2) # … one wrapped row in, plus two columns
  end

  # ↓ steps one VISUAL row. It used to step a logical LINE, which on a wrapped line jumped
  # the caret over every continuation row the pane was showing — from the first row of a
  # 400-char body line straight to SENTINEL, skipping the eleven rows in between. Those rows
  # are drawn; nothing but this arrow could reach them.
  it "moves the response caret down one visual row at a time, then onto the next line" do
    view = loaded_view("#{"z" * 400}\nSENTINEL")
    rect = Rect.new(0, 0, 80, 14)
    b = MemoryBackend.new(80, 14)
    view.render(Screen.new(b), rect)
    body = resp_body_rect(rect)
    gw = Gori::Settings.show_gutter ? Gutter.width(5) : 0 # status, header, blank, body ×2
    cw = body.w - gw
    view.resp_move(1, 0) # header
    view.resp_move(1, 0) # blank
    view.resp_move(1, 0) # the 400-char body line, first visual row
    view.resp_cursor.cy.should eq(3)
    view.resp_cursor.cx.should eq(0)
    view.resp_move(1, 0)
    view.resp_cursor.cy.should eq(3)  # still the same LINE …
    view.resp_cursor.cx.should eq(cw) # … one wrapped row into it, at the same column
    # Every remaining continuation row is its own press; only the last one leaves the line.
    rows = (400 + cw - 1) // cw
    (rows - 2).times { view.resp_move(1, 0) }
    view.resp_cursor.cy.should eq(3)
    view.resp_cursor.cx.should eq((rows - 1) * cw)
    view.resp_move(1, 0)
    view.resp_cursor.cy.should eq(4) # SENTINEL, many wrapped rows below the fold
    # …and the pane scrolled along with it (ensure_visible counts visual rows too).
    b2 = MemoryBackend.new(80, 14)
    view.render(Screen.new(b2), rect)
    b2.contains?("SENTINEL").should be_true
  end

  # Diff mode prefixes every row with a 2-column "+ "/"- ", so the DECORATED line is two
  # columns longer than the text and can need one more row than the bare text would. The
  # caret must be walked in those decorated coordinates — the grid the pane was laid out and
  # drawn on — and handed back in the bare ones the cursor holds.
  #
  # A body of exactly 2×cw is the case that tells the two apart: bare it is 2 rows, decorated
  # it is 3, and that third row IS drawn. Wrapping the bare text would leave the line one
  # press early and make the row unreachable — the same class of bug as skipping wrapped rows
  # entirely, just one row wide.
  it "steps the response caret by visual rows in diff mode, across the +/- decoration" do
    rect = Rect.new(0, 0, 80, 14)
    body = resp_body_rect(rect)
    gw = Gori::Settings.show_gutter ? Gutter.width(7) : 0
    cw = body.w - gw
    payload = "#{"z" * (cw * 2)}\nTAIL"
    view = loaded_view(payload)
    hdr = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\n"
    # A second send gives diff a baseline (the first response) to compare against.
    view.apply(Gori::Repeater::Result.new(hdr.to_slice, payload.to_slice, nil, 1000_i64))
    view.toggle_resp_mode # response → diff
    view.render(Screen.new(MemoryBackend.new(80, 14)), rect)
    # The diff's own line list (`Repeater::MessageLines`): status, header, the one blank
    # separator, then the two body lines.
    body_li = 3
    body_li.times { view.resp_move(1, 0) }
    view.resp_cursor.cy.should eq(body_li)
    view.resp_cursor.cx.should eq(0)
    view.resp_move(1, 0)
    view.resp_cursor.cy.should eq(body_li) # the SAME diff line, one row down …
    view.resp_cursor.cx.should eq(cw)      # … directly under the column it held
    view.resp_move(1, 0)
    # The third row: the two chars the decoration pushed past the second break. Bare-text
    # wrapping has no such row and would already have moved on to TAIL.
    view.resp_cursor.cy.should eq(body_li)
    view.resp_cursor.cx.should eq(cw * 2)
    view.resp_move(1, 0)
    view.resp_cursor.cy.should eq(body_li + 1) # only now onto TAIL
  end

  # The two grids disagree about the last DIFF_PREFIX_COLS columns of a diff row: text index
  # cw-2 is the start of the decorated line's second row, but would still be on the first row
  # of a bare-text wrap. A click resolves it the decorated way (that is the row it was drawn
  # on), so an arrow that measured the bare text would think the caret was one row higher
  # than it is — and ↑ from there leaves the line entirely instead of moving within it.
  it "agrees with the click about which diff row the caret is on" do
    rect = Rect.new(0, 0, 80, 14)
    body = resp_body_rect(rect)
    gw = Gori::Settings.show_gutter ? Gutter.width(7) : 0
    cw = body.w - gw
    payload = "#{"z" * (cw * 2)}\nTAIL"
    view = loaded_view(payload)
    hdr = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\n"
    view.apply(Gori::Repeater::Result.new(hdr.to_slice, payload.to_slice, nil, 1000_i64))
    view.toggle_resp_mode
    view.render(Screen.new(MemoryBackend.new(80, 14)), rect)
    body_li = 3
    # Column 0 of that line's SECOND drawn row — the three short lines above it take one row
    # each, so it is the fifth row of the pane.
    view.resp_click_to_cursor(rect, body.x + gw, body.y + body_li + 1)
    view.resp_cursor.cy.should eq(body_li)
    view.resp_cursor.cx.should eq(cw - 2) # the decoration ate two columns of this row
    view.resp_move(-1, 0)
    view.resp_cursor.cy.should eq(body_li) # back to the line's FIRST row, still the same line
    view.resp_cursor.cx.should eq(0)
  end

  # ↑ is the exact inverse: a run of ↓ then the same number of ↑ lands back where it began.
  it "moves the response caret back up through the wrapped rows it came down" do
    view = loaded_view("#{"z" * 400}\nSENTINEL")
    rect = Rect.new(0, 0, 80, 14)
    view.render(Screen.new(MemoryBackend.new(80, 14)), rect)
    6.times { view.resp_move(1, 0) }
    view.resp_cursor.cy.should eq(3) # inside the wrapped line, not past it
    6.times { view.resp_move(-1, 0) }
    view.resp_cursor.cy.should eq(0)
    view.resp_cursor.cx.should eq(0)
  end

  # The wheel steps DRAWN rows. With a line-indexed offset one notch jumped the whole
  # wrapped line, so most of the response was unreachable by scrolling.
  it "scrolls the response by one visual row per notch" do
    view = loaded_view("#{"a" * 300}\n#{"b" * 300}")
    rect = Rect.new(0, 0, 80, 14)
    b = MemoryBackend.new(80, 14)
    view.render(Screen.new(b), rect)
    body = resp_body_rect(rect)
    resp = ->(back : MemoryBackend, y : Int32) { back.row(y)[body.x, body.w] }
    top = resp.call(b, body.y)
    view.resp_scroll_view(1)
    b2 = MemoryBackend.new(80, 14)
    view.render(Screen.new(b2), rect)
    # One notch advanced by exactly one drawn row: what was the SECOND row is now the first.
    resp.call(b2, body.y).should eq(resp.call(b, body.y + 1))
    resp.call(b2, body.y).should_not eq(top)
  end

  # The diff pane prefixes every row with a 2-column "+ "/"- " decoration, so its wrap runs
  # on a line two columns wider than the one the caret and search address. Getting that
  # conversion wrong puts render and hit-testing on two different grids — which only shows
  # up once a line is wide enough to wrap.
  it "wraps the diff pane on the DECORATED line and still hit-tests the bare text" do
    view = Gori::Tui::RepeaterView.new
    view.load_blank
    view.focus_pane(:response)
    hdr = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\n"
    view.apply(Gori::Repeater::Result.new(hdr.to_slice, "first".to_slice, nil, 1000_i64))
    view.apply(Gori::Repeater::Result.new(hdr.to_slice, ("Q" * 150).to_slice, nil, 1000_i64))
    view.toggle_resp_mode # → diff
    rect = Rect.new(0, 0, 80, 20)
    b = MemoryBackend.new(80, 20)
    view.render(Screen.new(b), rect)
    body = resp_body_rect(rect)
    gw = Gori::Settings.show_gutter ? Gutter.width(resp_lines(view).size) : 0
    row = (0...20).find { |y| b.row(y).includes?("+ QQ") }.not_nil!
    # A click 4 columns into the row BELOW the "+ " one: that row carries no decoration, so
    # its first char is at (row 0's content width - 2) into the bare text.
    view.resp_click_to_cursor(rect, body.x + gw + 4, row + 1)
    cw = body.w - gw
    view.resp_cursor.cx.should eq(cw - 2 + 4)
  end
  # Requirement: a selection that covers a wrap boundary highlights to the END of the
  # visual row, then continues on the next one. Clipping the span per row is the whole of
  # it, and it is exactly the arithmetic that looks right until you count cells.
  it "tints a selection across a wrap break to the end of the row and onto the next" do
    view = loaded_view("0123456789" * 12)
    rect = Rect.new(0, 0, 80, 20)
    b = MemoryBackend.new(80, 20)
    view.render(Screen.new(b), rect)
    body = resp_body_rect(rect)
    gw = Gori::Settings.show_gutter ? Gutter.width(4) : 0
    cw = body.w - gw
    3.times { view.resp_move(1, 0) } # status, header, blank → the body line
    view.resp_cursor.cy.should eq(3)
    view.resp_move(0, cw + 5, selecting: true) # anchor at col 0, caret 5 columns past the break
    b2 = MemoryBackend.new(80, 20)
    view.render(Screen.new(b2), rect)
    r0 = body.y + 3 # the body line's first visual row
    b2.bg_grid[r0][body.x + gw].should eq(Theme.accent_bg)
    b2.bg_grid[r0][body.x + gw + cw - 1].should eq(Theme.accent_bg) # …tinted to the row's end
    b2.bg_grid[r0 + 1][body.x + gw].should eq(Theme.accent_bg)      # …and resumed below
    b2.bg_grid[r0 + 1][body.x + gw + 4].should eq(Theme.accent_bg)
    # gw+5 is the caret cell itself (also accent_bg); the tint must stop right after it.
    b2.bg_grid[r0 + 1][body.x + gw + 6].should_not eq(Theme.accent_bg)
  end

  # The gutter is sized from a per-mode line count, and those counts are NOT all the same:
end

# A response whose STATUS LINE is long enough to wrap — the shape that makes line 0 span
# several visual rows without any help from the operator. A hostile (or merely verbose)
# origin picks the reason phrase, so this is ordinary captured traffic, not a synthetic case.
private def wrapped_head_view : Gori::Tui::RepeaterView
  view = Gori::Tui::RepeaterView.new
  view.load_blank
  view.focus_pane(:response)
  hdr = "HTTP/1.1 200 OK #{"Y" * 300}\r\nContent-Type: text/plain\r\n\r\n"
  view.apply(Gori::Repeater::Result.new(hdr.to_slice, ("body line\n" * 40).to_slice, nil, 1000_i64))
  view
end

describe "Gori::Tui::RepeaterView response read motion" do
  # THE REGRESSION for `at_top?`. The caret one visual row into a wrapped line 0 still has a
  # row above it inside the pane, and the controller turns `at_top?` into "↑ leaves for the
  # tab bar" — so answering true there made every continuation row of line 0 unreachable by
  # ↑. `TextArea#at_top?` (the request pane beside it), `HistoryView#detail_at_top?` and
  # `ReadPane#at_top?` all test the sub-row; this pane was the last one that did not.
  it "is not at_top? while the caret sits on a continuation row of a wrapped line 0" do
    view = wrapped_head_view
    rect = Rect.new(0, 0, 80, 20)
    view.render(Screen.new(MemoryBackend.new(80, 20)), rect)
    view.at_top?.should be_true # caret on line 0, first visual row

    view.resp_move(1, 0) # one VISUAL row down — still inside line 0
    view.resp_cursor.cy.should eq(0)
    view.at_top?.should be_false

    view.resp_move(-1, 0) # and back up to the first row, which IS the top
    view.at_top?.should be_true
  end

  # Home/End are the LOGICAL line's edges, not the visual row's — the rule `ReadPane#
  # motion_key` states and `HistoryView#detail_line_edge` follows, so End on a wrapped line
  # lands on its LAST row rather than at the first wrap break.
  it "puts End at the logical end of a wrapped line and Home back at its start" do
    view = wrapped_head_view
    rect = Rect.new(0, 0, 80, 20)
    view.render(Screen.new(MemoryBackend.new(80, 20)), rect)
    len = resp_lines(view)[0].size
    len.should be > 300 # the status line really does wrap at this width

    view.resp_line_edge(1).should be_true
    view.resp_cursor.cy.should eq(0)
    view.resp_cursor.cx.should eq(len) # the LINE's end, not the first row's

    view.resp_line_edge(-1).should be_true
    view.resp_cursor.cx.should eq(0)
  end

  # ⇧Home/⇧End extend rather than just move — the footer advertises "⇧arrows select", and
  # before this the two keys reached no arm at all and selected nothing.
  it "extends the selection when Home/End are given shift" do
    view = wrapped_head_view
    rect = Rect.new(0, 0, 80, 20)
    view.render(Screen.new(MemoryBackend.new(80, 20)), rect)
    view.resp_cursor.selection?.should be_false

    view.resp_line_edge(1, selecting: true).should be_true
    view.resp_cursor.selection?.should be_true
    view.resp_copy_text.should eq(resp_lines(view)[0])
  end

  # The page step is measured from THIS pane's drawn height, not the shell's body height:
  # the response column carries its own header and borders, so paging by the body's height
  # would step past the end of what the operator is looking at. Same `-2` overlap as
  # `ReadPane#motion_key` and `HistoryView#detail_page_rows`.
  it "pages by its own drawn height, with a couple of rows of overlap" do
    view = wrapped_head_view
    rect = Rect.new(0, 0, 80, 20)
    view.render(Screen.new(MemoryBackend.new(80, 20)), rect)
    body_h = resp_body_rect(rect).h
    view.resp_page_rows.should eq({body_h - 2, 1}.max)
    view.resp_page_rows.should be < body_h # an overlap, not a clean jump
  end

  # A hex dump has no lines to have edges, so `resp_line_edge` DECLINES — that false is what
  # lets the controller fall through to the shell's ±JUMP_ROWS and reach
  # `RepeaterController#body_scroll`, which jumps the dump to top/bottom instead. Answering
  # true here would swallow the key and leave hex Home/End dead.
  it "declines Home/End on a hex dump so the buffer jump can claim them" do
    view = wrapped_head_view
    rect = Rect.new(0, 0, 80, 20)
    view.render(Screen.new(MemoryBackend.new(80, 20)), rect)
    view.toggle_resp_hex
    view.resp_line_edge(1).should be_false
    view.resp_line_edge(-1).should be_false
  end
end

describe "Gori::Tui::RepeaterView request insert focus" do
  it "keeps ↑ at the first line inside INS mode" do
    view = Gori::Tui::RepeaterView.new
    view.load_blank
    view.focus_pane(:request)
    view.enter_request_insert!
    view.at_top?.should be_false
  end
end

# The diff pane's decorated line ("+ "/"- "/"  " + text) is memoised on the last line asked
# for, since every drawn row of a wrapped line asks for it. The memo is keyed by the line's
# own String and kind, so it must never hand one line's decoration to another: each line of a
# mixed diff keeps its own prefix, a repeat frame is cell-identical, and a new send redraws.
describe "Gori::Tui::RepeaterView diff pane decoration memo" do
  it "draws every line with its own prefix, frame after frame, and follows a new send" do
    view = Gori::Tui::RepeaterView.new
    view.load_blank
    view.focus_pane(:response)
    hdr = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\n"
    long = "W" * 150
    view.apply(Gori::Repeater::Result.new(hdr.to_slice, "alpha\nkeep\n".to_slice, nil, 1000_i64))
    view.apply(Gori::Repeater::Result.new(hdr.to_slice, "beta\nkeep\n#{long}".to_slice, nil, 1000_i64))
    view.toggle_resp_mode # → diff
    rect = Rect.new(0, 0, 80, 20)
    frames = Array.new(3) do
      fb = MemoryBackend.new(80, 20)
      view.render(Screen.new(fb), rect)
      fb
    end
    b = frames[0]
    b.contains?("- alpha").should be_true
    b.contains?("+ beta").should be_true
    b.contains?("  keep").should be_true
    b.contains?("+ WWW").should be_true
    (0...20).count { |y| b.row(y).includes?("WWWW") }.should be > 1 # the long line wraps
    frames.each { |f| (0...20).map { |y| f.row(y) }.should eq((0...20).map { |y| b.row(y) }) }

    view.apply(Gori::Repeater::Result.new(hdr.to_slice, "gamma\nkeep\n".to_slice, nil, 1000_i64))
    b2 = MemoryBackend.new(80, 20)
    view.render(Screen.new(b2), rect)
    b2.contains?("+ gamma").should be_true
    b2.contains?("- WWW").should be_true # now on the baseline side, as a deletion
  end

  # ^F over the response: one hit per OCCURRENCE, and the jump puts the visual row holding
  # the match on screen — not the first rows of the one logical line a minified body is.
  it "finds every occurrence in a wrapped response line and scrolls to the match's row" do
    line = "İ#{"a" * 599}NEEDLE#{"b" * 30}NEEDLE"
    view = loaded_view(line)
    rect = Rect.new(0, 0, 80, 14)
    view.render(Screen.new(MemoryBackend.new(80, 14)), rect)
    hits = view.response_search_hits("needle")
    hits.should eq([{3, 600}, {3, 636}])
    view.goto_response_line(hits[0][0] + 1, hits[0][1])
    view.response_search_hl = "NEEDLE"
    b = MemoryBackend.new(80, 14)
    view.render(Screen.new(b), rect)
    row = (0...14).find { |y| b.row(y).includes?("NEEDLE") }.not_nil!
    b.bg_at(b.row(row).index!("NEEDLE"), row).should eq(Theme.yellow)
    view.resp_cursor.cx.should eq(600)
  end

  # Wrap off: the jump seats the match mid-pane, and a line past the ceiling is not panned.
  it "seats a wrap-off ^F match whole in view, and skips the pan on a line over the ceiling" do
    Gori::Settings.wrap_lines = false
    rect = Rect.new(0, 0, 80, 14)
    view = loaded_view("#{"a" * 1500}NEEDLE#{"b" * 500}")
    view.render(Screen.new(MemoryBackend.new(80, 14)), rect)
    view.goto_response_line(4, 1500)
    view.render(Screen.new(MemoryBackend.new(80, 14)), rect)
    xs, cw = view.@resp_xscroll, view.@resp_last_cw
    (xs <= 1500 && 1500 + "NEEDLE".size <= xs + cw).should be_true

    cx = Wrap::FIND_PAN_MAX_CHARS
    big = loaded_view("#{"a" * cx}NEEDLE")
    big.render(Screen.new(MemoryBackend.new(80, 14)), rect)
    big.goto_response_line(4, cx)
    big.render(Screen.new(MemoryBackend.new(80, 14)), rect)
    big.@resp_xscroll.should eq(0)
    big.resp_cursor.cy.should eq(3)
  ensure
    Gori::Settings.wrap_lines = true
  end
end

# A pane whose text goes on below its last row says so on its bottom border, and stops saying it
# at the end.
describe "Gori::Tui::RepeaterView rows below the pane" do
  mark = Frame::MORE_BELOW

  draw = ->(view : Gori::Tui::RepeaterView, w : Int32, h : Int32) do
    b = MemoryBackend.new(w, h)
    view.render(Screen.new(b), Rect.new(0, 0, w, h))
    b
  end

  [true, false].each do |wrap|
    it "marks a long response until its end is on screen (wrap #{wrap ? "on" : "off"})" do
      Gori::Settings.wrap_lines = wrap
      rect = Rect.new(0, 0, 80, 14)
      body = resp_body_rect(rect)
      view = loaded_view("line\n" * 60)
      border = draw.call(view, 80, 14).row(body.bottom)
      border[body.right - mark.size, mark.size].should eq(mark)
      view.resp_move(100, 0)
      draw.call(view, 80, 14).row(body.bottom).should_not contain("▾")
    ensure
      Gori::Settings.wrap_lines = true
    end
  end

  it "marks one folded line whose rest is below, and nothing for a body that fits" do
    body = resp_body_rect(Rect.new(0, 0, 80, 14))
    draw.call(loaded_view("x" * 2000), 80, 14).row(body.bottom).should contain("▾")
    draw.call(loaded_view("short"), 80, 14).row(body.bottom).should_not contain("▾")
  end

  it "marks the request pane too" do
    view = Gori::Tui::RepeaterView.new
    view.load_blank
    view.focus_pane(:request)
    body = resp_body_rect(Rect.new(0, 0, 80, 14))
    draw.call(view, 80, 14).row(body.bottom).should_not contain("▾")
    view.@editor.set_text("POST / HTTP/1.1\nHost: h\n\n#{"row\n" * 40}")
    draw.call(view, 80, 14).row(body.bottom).index("▾").not_nil!.should be < body.x
  end
end
