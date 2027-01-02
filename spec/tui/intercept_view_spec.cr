require "../spec_helper"
require "../support/memory_backend"
require "../support/tui_probes"

include Gori::Tui

private def tmp_interceptor(&)
  with_store do |store|
    ic = Gori::Interceptor.new(Gori::Scope.load(store))
    ic.toggle # enable
    yield ic
  end
end

private def hold_req(ic, host, target, raw)
  spawn { ic.hold_request(raw.to_slice, method: "GET", target: target, host: host, port: 80, scheme: "http") }
  Fiber.yield
end

# Three holds so a mark range can both grow and shrink; queue order is the hold order.
private def three_holds(ic)
  %w[/one /two /three].each do |p|
    hold_req(ic, "acme.test", p, "GET #{p} HTTP/1.1\r\nHost: acme.test\r\n\r\n")
  end
  InterceptView.new.tap(&.reload(ic))
end

# A held WebSocket message (#500 step 2). `enqueue_ws` rather than a blocking hold: the WS
# gate never blocks its pump, so nothing here waits on a decision either.
private def hold_ws(ic, payload : String | Bytes, to_server = true, binary = false)
  bytes = payload.is_a?(String) ? payload.to_slice : payload
  ic.enqueue_ws(bytes, to_server: to_server, method: "GET", target: "/ws", host: "echo.test",
    port: 80, scheme: "http", flow_id: 5_i64, binary: binary).not_nil!
end

describe Gori::Tui::InterceptView do
  # The client that hung up takes its waiting age with it: `gone` stands in the age's place, on
  # a queue too narrow for the age as well, and the open message says so on its border.
  it "marks a hold whose client has left, in the queue and on the open message" do
    tmp_interceptor do |ic|
      hold_req(ic, "acme.test", "/api/v1/users/41", "GET /api/v1/users/41 HTTP/1.1\r\nHost: acme.test\r\n\r\n")
      hold_req(ic, "acme.test", "/api/v1/users/42", "GET /api/v1/users/42 HTTP/1.1\r\nHost: acme.test\r\n\r\n")
      view = InterceptView.new
      view.reload(ic)
      draw = ->(w : Int32) {
        backend = MemoryBackend.new(w, 12)
        view.render(Screen.new(backend), Rect.new(0, 0, w, 12))
        backend
      }
      draw.call(80).contains?("gone").should be_false

      ic.client_gone(ic.pending.first.id)
      view.reload(ic)
      {80, 160}.each do |w|
        backend = draw.call(w)
        rows = (0...12).map { |y| backend.row(y) }
        rows.find!(&.includes?("users/41")).should contain("gone")
        rows.find!(&.includes?("users/42")).should_not contain("gone")
        backend.contains?("CLIENT GONE").should be_true
      end
      view.move(1)
      draw.call(160).contains?("CLIENT GONE").should be_false
    end
  end

  # An HTTP/3 hold can be both: held by its head alone, and cancelled by its client.
  it "shows CLIENT GONE beside the edit caveat of the same hold" do
    tmp_interceptor do |ic|
      item = ic.enqueue_request("POST /up HTTP/1.1\r\nHost: a\r\n\r\n".to_slice, method: "POST",
        target: "/up", host: "a", port: 443, scheme: "https", head_only: true, http3: true).not_nil!
      ic.client_gone(item.id)
      view = InterceptView.new
      view.reload(ic)
      backend = MemoryBackend.new(110, 10)
      view.render(Screen.new(backend), Rect.new(0, 0, 110, 10))
      border = (0...10).map { |y| backend.row(y) }.find!(&.includes?("REQUEST (held)"))
      border.should match(/CLIENT GONE\s+HEAD-ONLY\s+EDIT/)
    end
  end

  it "renders the held queue with a REQ badge and host+target" do
    tmp_interceptor do |ic|
      hold_req(ic, "acme.test", "/login", "GET /login HTTP/1.1\r\nHost: acme.test\r\n\r\n")
      view = InterceptView.new
      view.reload(ic)
      backend = MemoryBackend.new(100, 12)
      view.render(Screen.new(backend), Rect.new(0, 0, 100, 12))
      # The count left the TITLE for the border's right edge (`Frame.border_meta`), so it is
      # no longer contiguous with the word — a count baked into a title makes the title's
      # width a moving target for anything else riding that border.
      queue_row = (0...backend.size[1]).find { |y| backend.row(y).includes?("QUEUE") }.not_nil!
      backend.row(queue_row).should contain("1") # the count, right-aligned on the same border
      backend.contains?("REQ").should be_true
      backend.contains?("acme.test/login").should be_true
    end
  end

  it "puts a held response status before the path even in a narrow queue" do
    tmp_interceptor do |ic|
      spawn do
        ic.hold_response("HTTP/1.1 404 File not found\r\n\r\n".to_slice,
          flow_id: nil, method: "GET", target: "404 File not found",
          host: "acme.test", port: 80, scheme: "http", request_target: "/missing-long-path")
      end
      Fiber.yield
      view = InterceptView.new
      view.reload(ic)
      backend = MemoryBackend.new(80, 12)
      view.render(Screen.new(backend), Rect.new(0, 0, 80, 12))
      row = (0...12).map { |y| backend.row(y) }.find { |line| line.includes?("RES ") && !line.includes?("RESPONSE") }.not_nil!
      row.should contain("RES 404 GET")
      row.should_not contain("->")
    end
  end

  # `scope:` is a field QL has and this gate refuses (#754): a hold gate evaluates a live
  # message, and a project's scope rules are not part of one. The refusal compiles to a
  # never-match, which un-negated holds nothing and NEGATED holds everything — so the bar has to
  # say so while the condition is still being typed, which is the only place it can be fixed.
  it "says so when the catch condition names a field the gate cannot answer" do
    tmp_interceptor do |ic|
      view = InterceptView.new
      view.reload(ic)
      view.start_query
      "scope:in".each_char { |c| view.query_insert(c) }
      backend = MemoryBackend.new(100, 12)
      view.render(Screen.new(backend), Rect.new(0, 0, 100, 12))
      backend.contains?("`scope:` is not available here").should be_true

      # An ordinary condition gets the standing hint back — the note is not a permanent row.
      view.cancel_query
      view.start_query
      backend2 = MemoryBackend.new(100, 12)
      view.render(Screen.new(backend2), Rect.new(0, 0, 100, 12))
      backend2.contains?("`scope:` is not available here").should be_false
    end
  end

  # A name QL does not have EITHER is a typo, and on a hold gate it is the worst of the three:
  # an unknown field free-texts the whole token, so the condition holds nothing and the only
  # symptom is a queue that never fills.
  it "says so when the catch condition misspells a field" do
    tmp_interceptor do |ic|
      view = InterceptView.new
      view.reload(ic)
      view.start_query
      "hostt:api".each_char { |c| view.query_insert(c) }
      backend = MemoryBackend.new(100, 12)
      view.render(Screen.new(backend), Rect.new(0, 0, 100, 12))
      backend.contains?("unknown field `hostt:`").should be_true
      backend.contains?("did you mean `host:`").should be_true
    end
  end

  # The bar and the row under it judge one token with one vocabulary — QL's, which is what
  # `InterceptFilter::FIELD_SHAPED` paints from. Narrowed to the gate's own nine names, the two
  # disagreed: `sizee:8080` was painted muted and then passed over in silence.
  it "diagnoses the same token the bar paints, out of the same vocabulary" do
    tmp_interceptor do |ic|
      view = InterceptView.new
      view.reload(ic)
      view.start_query
      "sizee:8080".each_char { |c| view.query_insert(c) }
      backend = MemoryBackend.new(100, 12)
      view.render(Screen.new(backend), Rect.new(0, 0, 100, 12))
      x, y = 0, 0
      (0...12).each do |row|
        at = backend.row(row).index("sizee:8080")
        x, y = at, row if at
      end
      backend.fg_at(x, y).should eq(Theme.muted) # SpanKind::UnknownField
      backend.contains?("did you mean `size:`").should be_true
    end
  end

  # ...and a field QL HAS that this gate refuses keeps its own sentence: it is not a typo, and
  # calling it one would say it is searched as text when it compiles to a never-match.
  it "does not file a refused field as a misspelling" do
    tmp_interceptor do |ic|
      view = InterceptView.new
      view.reload(ic)
      view.start_query
      "scope:in".each_char { |c| view.query_insert(c) }
      backend = MemoryBackend.new(100, 12)
      view.render(Screen.new(backend), Rect.new(0, 0, 100, 12))
      backend.contains?("`scope:` is not available here").should be_true
      backend.contains?("unknown field").should be_false
    end
  end

  it "syntax-highlights the held request bytes in the detail pane" do
    tmp_interceptor do |ic|
      hold_req(ic, "acme.test", "/login", "GET /login HTTP/1.1\r\nHost: acme.test\r\n\r\n")
      view = InterceptView.new
      view.reload(ic)
      backend = MemoryBackend.new(100, 12)
      view.render(Screen.new(backend), Rect.new(0, 0, 100, 12))
      # detail pane (right) shows the raw request with the verb coloured
      ry = (0...12).find { |y| backend.row(y).includes?("GET /login HTTP") }.not_nil!
      gx = backend.row(ry).index("GET /login HTTP").not_nil!
      backend.fg_at(gx, ry).should eq(Theme.method_color("GET"))
    end
  end

  it "shows the empty state when nothing is held" do
    tmp_interceptor do |ic|
      view = InterceptView.new
      view.reload(ic)
      backend = MemoryBackend.new(80, 14)
      view.render(Screen.new(backend), Rect.new(0, 0, 80, 14),
        listen: {"127.0.0.1", 8070}, capturing: true)
      backend.contains?("no held messages").should be_true
      backend.contains?("INTERCEPT").should be_true
      backend.contains?("CATCH").should be_true
    end
  end

  # Was "hscroll_detail scrolls a long held-request header sideways into view (shift+←/→)". The
  # read-only preview soft-wraps now, like the editor behind it and like the Repeater / History
  # panes that show the same bytes, so the whole `hscroll_detail` chain is retired. Still under
  # test: that a header wider than the pane is fully readable — the h-scroll pair's whole job,
  # and here it matters under a clock (a message you cannot read is one you forward blind).
  it "wraps a long held-request header instead of scrolling it sideways" do
    tmp_interceptor do |ic|
      long_header = "X-Long: HEAD" + ("." * 80) + "TAIL"
      hold_req(ic, "acme.test", "/login", "GET /login HTTP/1.1\r\nHost: acme.test\r\n#{long_header}\r\n\r\n")
      view = InterceptView.new
      view.reload(ic)

      rect = Rect.new(0, 0, 100, 12)
      backend = MemoryBackend.new(100, 12)
      view.render(Screen.new(backend), rect)
      backend.contains?("HEAD").should be_true
      backend.contains?("TAIL").should be_true # on a continuation row, not off the right edge
      head_row = (0...12).find { |y| backend.row(y).includes?("HEAD") }.not_nil!
      tail_row = (0...12).find { |y| backend.row(y).includes?("TAIL") }.not_nil!
      tail_row.should be > head_row
    end
  end

  it "vscroll_detail scrolls a held body taller than the pane into view (PgUp/PgDn)" do
    tmp_interceptor do |ic|
      filler = (1..20).map { |i| "X-#{i}: v#{i}" }.join("\r\n")
      raw = "GET /login HTTP/1.1\r\nHost: acme.test\r\nX-Top: TOPMARK\r\n#{filler}\r\nX-Bot: BOTMARK\r\n\r\n"
      hold_req(ic, "acme.test", "/login", raw)
      view = InterceptView.new
      view.reload(ic)

      rect = Rect.new(0, 0, 100, 8) # short pane: the ~25-line held head overflows it
      backend = MemoryBackend.new(100, 8)
      view.render(Screen.new(backend), rect)
      backend.contains?("TOPMARK").should be_true
      backend.contains?("BOTMARK").should be_false # below the fold

      30.times { view.vscroll_detail(1) } # scroll well past the end (render clamps)
      backend2 = MemoryBackend.new(100, 8)
      view.render(Screen.new(backend2), rect)
      backend2.contains?("BOTMARK").should be_true
      backend2.contains?("TOPMARK").should be_false # scrolled off the top
    end
  end

  # The editor's four pointer entries (press, drag, double-click, wheel) must all invert against
  # the rect `render` was handed. `InterceptController` passed the RAW body rect for drag and
  # double-click while the press insetted it, so the two disagreed by a row and a column and a
  # double-click never found a word to take. Pinned here at the view layer, where the rect is
  # explicit: hit-test with exactly the rect the render used, and the word under the pointer is
  # the word the gesture takes.
  it "editor_select_word takes the word drawn under the pointer" do
    tmp_interceptor do |ic|
      raw = "GET /dt HTTP/1.1\r\nHost: acme.test\r\nX-Alpha: WORDONE\r\nX-Gamma: WORDTHREE\r\n\r\n"
      hold_req(ic, "acme.test", "/dt", raw)
      view = InterceptView.new
      view.reload(ic)
      view.toggle_edit
      rect = Rect.new(0, 0, 110, 16)
      b = MemoryBackend.new(110, 16)
      view.render(Screen.new(b), rect)

      y = (0...16).find { |r| b.row(r).includes?("WORDTHREE") }.not_nil!
      x = b.row(y).index("WORDTHREE").not_nil! + 4 # mid-word

      view.editor_select_word(rect, x, y).should be_true
      view.edit_backspace # a selection outranks the char under the caret — see TextArea#backspace
      view.editor_text.should contain("X-Gamma: ")
      view.editor_text.should_not contain("WORDTHREE")
      view.editor_text.should contain("WORDONE") # the neighbouring row is untouched
    end
  end

  # `pane_at` is the hit-test the wheel now routes on as well as the click, so pin it against
  # the columns the RENDER actually put each pane's text in rather than against `split_panes`'
  # arithmetic — the two drifting apart is what would send a notch to the wrong pane.
  it "pane_at answers with the pane the renderer drew at that column" do
    tmp_interceptor do |ic|
      hold_req(ic, "acme.test", "/login", "GET /login HTTP/1.1\r\nHost: acme.test\r\nX-Mark: DETAILONLY\r\n\r\n")
      view = InterceptView.new
      view.reload(ic)
      rect = Rect.new(0, 0, 100, 16)
      b = MemoryBackend.new(100, 16)
      view.render(Screen.new(b), rect)

      # Find a row+column the queue text occupies, and one the held bytes occupy.
      list_y = (0...16).find { |y| b.row(y).includes?("/login") }.not_nil!
      detail_y = (0...16).find { |y| b.row(y).includes?("DETAILONLY") }.not_nil!
      list_x = b.row(list_y).index("/login").not_nil!
      detail_x = b.row(detail_y).index("DETAILONLY").not_nil!

      view.pane_at(rect, list_x, list_y).should eq(:list)
      view.pane_at(rect, detail_x, detail_y).should eq(:detail)
      view.pane_at(rect, list_x, rect.y).should be_nil # the filter-bar row owns its own zones
    end
  end

  # The wheel used to reach nothing but `move` from anywhere in this tab, so over the DETAIL
  # pane it walked the QUEUE — the pane drawing a scroll gauge was the one pane a notch could
  # not move — and inside the editor it did nothing at all, because `move` bails while
  # `@editing`. `scroll_detail_pane` is the one entry point for both faces of that pane.
  describe "#scroll_detail_pane" do
    it "scrolls the read-only preview while previewing" do
      tmp_interceptor do |ic|
        filler = (1..20).map { |i| "X-#{i}: v#{i}" }.join("\r\n")
        raw = "GET /login HTTP/1.1\r\nHost: acme.test\r\nX-Top: TOPMARK\r\n#{filler}\r\nX-Bot: BOTMARK\r\n\r\n"
        hold_req(ic, "acme.test", "/login", raw)
        view = InterceptView.new
        view.reload(ic)
        rect = Rect.new(0, 0, 100, 8)
        view.render(Screen.new(MemoryBackend.new(100, 8)), rect)

        30.times { view.scroll_detail_pane(1) }
        b = MemoryBackend.new(100, 8)
        view.render(Screen.new(b), rect)
        b.contains?("BOTMARK").should be_true
        b.contains?("TOPMARK").should be_false
      end
    end

    # INS scrolls like READ: `e` opens the editor, it does not withdraw the right to read the
    # buffer. Mirrors the Repeater request pane, whose identical `unless insert?` guard went.
    it "scrolls the held-message EDITOR while editing" do
      tmp_interceptor do |ic|
        filler = (1..20).map { |i| "X-#{i}: v#{i}" }.join("\r\n")
        raw = "GET /login HTTP/1.1\r\nHost: acme.test\r\nX-Top: TOPMARK\r\n#{filler}\r\nX-Bot: BOTMARK\r\n\r\n"
        hold_req(ic, "acme.test", "/login", raw)
        view = InterceptView.new
        view.reload(ic)
        view.toggle_edit
        view.editing?.should be_true
        rect = Rect.new(0, 0, 100, 8)
        view.render(Screen.new(MemoryBackend.new(100, 8)), rect) # the editor learns its height here

        30.times { view.scroll_detail_pane(1) }
        b = MemoryBackend.new(100, 8)
        view.render(Screen.new(b), rect)
        b.contains?("BOTMARK").should be_true
        b.contains?("TOPMARK").should be_false
        # The queue selection is untouched — the notch scrolled a pane, it did not load
        # another held message.
        view.selected_index.should eq(0)
      end
    end
  end

  # The read-only preview had a scroll gauge and no caret: readable, and not selectable or
  # copyable by any route. It is a `ReadPane` sourced LAZILY from the item's `Highlight::Windowed`
  # (a held body runs to megabytes), with `Highlight.plain` bridging the styled window to the text
  # the caret and a copy address. Its caret comes from the POINTER — the tab has no focus tier for
  # this pane, so a click places a read caret instead of opening the editor.
  describe "read-only preview selection" do
    it "places a caret at a click, takes a word, and copies it" do
      tmp_interceptor do |ic|
        raw = "GET /login HTTP/1.1\r\nHost: acme.test\r\nX-Mark: PREVIEWWORD\r\n\r\n"
        hold_req(ic, "acme.test", "/login", raw)
        view = InterceptView.new
        view.reload(ic)
        view.editing?.should be_false
        rect = Rect.new(0, 0, 110, 16)
        b = MemoryBackend.new(110, 16)
        view.render(Screen.new(b), rect)

        y = (0...16).find { |r| b.row(r).includes?("PREVIEWWORD") }.not_nil!
        x = b.row(y).index("PREVIEWWORD").not_nil!
        view.preview_click(rect, x + 2, y)
        view.preview_copy_text.should contain("PREVIEWWORD") # the caret's whole line

        view.preview_select_word(rect, x + 2, y).should be_true
        view.preview_selection?.should be_true
        view.preview_copy_text.should eq("PREVIEWWORD")
      end
    end

    it "grows the selection on a drag and copies the whole message with nothing selected" do
      tmp_interceptor do |ic|
        raw = "GET /d HTTP/1.1\r\nHost: acme.test\r\nX-One: AAA\r\nX-Two: BBB\r\n\r\n"
        hold_req(ic, "acme.test", "/d", raw)
        view = InterceptView.new
        view.reload(ic)
        rect = Rect.new(0, 0, 110, 16)
        b = MemoryBackend.new(110, 16)
        view.render(Screen.new(b), rect)

        y1 = (0...16).find { |r| b.row(r).includes?("X-One") }.not_nil!
        x1 = b.row(y1).index("X-One").not_nil!
        view.preview_click(rect, x1, y1)
        view.preview_click(rect, x1 + 10, y1 + 1, selecting: true)
        text = view.preview_copy_text
        text.should contain("AAA")
        text.should contain("X-Two")

        view.preview_clear_selection
        view.preview_selection?.should be_false
        all = view.preview_copy_all
        all.should contain("GET /d HTTP/1.1")
        all.should contain("BBB")
      end
    end

    it "copies bytes that are not UTF-8 as the held message has them" do
      tmp_interceptor do |ic|
        raw = String.new("POST /l HTTP/1.1\r\nX: ".to_slice + Bytes[0xFF, 0x0D, 0x0A, 0x0D, 0x0A, 0x63, 0xE9, 0x0A, 0x64])
        hold_req(ic, "acme.test", "/l", raw)
        view = InterceptView.new
        view.reload(ic)
        view.render(Screen.new(MemoryBackend.new(110, 16)), Rect.new(0, 0, 110, 16))
        view.preview_copy_all.to_slice.should eq(raw.gsub("\r\n", "\n").to_slice)
      end
    end

    # The read caret and the editor's are different carets over the same bytes: while the editor
    # is open the preview is not drawn, so its GESTURES must stand down rather than address a
    # pane nobody is looking at.
    #
    # COPY is the exception, and deliberately so. It used to stand down with them, which left the
    # held-bytes editor as a pane where a ⇧arrow selection could be built, destroyed by the next
    # printable (`TextArea#insert` cuts it), and never copied. Copy now routes to whichever
    # selection model is live — the editor's while editing, the read pane's otherwise.
    it "stands its read gestures down while the editor is open, but not copy" do
      tmp_interceptor do |ic|
        hold_req(ic, "acme.test", "/e", "GET /e HTTP/1.1\r\nHost: acme.test\r\n\r\n")
        view = InterceptView.new
        view.reload(ic)
        rect = Rect.new(0, 0, 110, 16)
        view.render(Screen.new(MemoryBackend.new(110, 16)), rect)
        view.toggle_edit
        view.editing?.should be_true

        view.preview_select_word(rect, 60, 8).should be_false
        view.preview_selection?.should be_false # the EDITOR has no selection yet either
        # No selection → the whole held message, the same fallback `y` has in every read pane.
        view.preview_copy_all.should contain("GET /e HTTP/1.1")
        view.preview_copy_text.should contain("GET /e HTTP/1.1")
      end
    end

    it "copies the EDITOR's selection while the editor is open" do
      tmp_interceptor do |ic|
        hold_req(ic, "acme.test", "/e", "GET /e HTTP/1.1\r\nHost: acme.test\r\n\r\n")
        view = InterceptView.new
        view.reload(ic)
        view.render(Screen.new(MemoryBackend.new(110, 16)), Rect.new(0, 0, 110, 16))
        view.toggle_edit
        view.edit_move(0, 0) # place the caret at the buffer start
        3.times { view.edit_move(0, 1, selecting: true) }

        view.preview_selection?.should be_true
        view.preview_copy_text.should eq("GET")
      end
    end

    # The focus ring opens the editor in READ: the caret and the band are the read state's, and
    # an INS ⇧arrow selection is still there to copy after `esc`.
    it "selects and copies in READ, and keeps an INS selection across esc" do
      tmp_interceptor do |ic|
        hold_req(ic, "acme.test", "/e", "GET /e HTTP/1.1\r\nHost: acme.test\r\n\r\n")
        view = InterceptView.new
        view.reload(ic)
        view.render(Screen.new(MemoryBackend.new(110, 16)), Rect.new(0, 0, 110, 16))
        view.pane_advance(1)
        view.text_read?.should be_true
        3.times { view.read_move(0, 1, selecting: true) }
        view.preview_selection?.should be_true
        view.preview_copy_text.should eq("GET")

        view.enter_insert! # INS resumes from the READ caret, column 3
        view.edit_move(1, 0)
        4.times { view.edit_move(0, 1, selecting: true) }
        view.exit_insert!
        view.text_read?.should be_true
        view.preview_copy_text.should eq("t: a")
        view.held_edit_id.should be_nil # navigation and selection never dirty the hold
      end
    end
  end

  it "edits a held request and forwards the edited bytes" do
    tmp_interceptor do |ic|
      hold_req(ic, "acme.test", "/", "GET / HTTP/1.1\r\nHost: acme.test\r\n\r\n")
      view = InterceptView.new
      view.reload(ic)
      view.toggle_edit
      view.editing?.should be_true
      it = view.selected_item.not_nil!

      # unchanged edit round-trips byte-exact
      String.new(view.forward_bytes(it)).should eq("GET / HTTP/1.1\r\nHost: acme.test\r\n\r\n")

      ic.forward(it.id, view.forward_bytes(it))
      view.reload(ic)
      view.empty?.should be_true
    end
  end

  it "labels a held item with the EDITED method, not the stale hold-time one" do
    tmp_interceptor do |ic|
      hold_req(ic, "acme.test", "/finalcheck", "GET /finalcheck HTTP/1.1\r\nHost: acme.test\r\n\r\n")
      view = InterceptView.new
      view.reload(ic)
      view.toggle_edit
      it = view.selected_item.not_nil!
      # change the method GET → PUT (cursor starts at 0,0)
      3.times { view.edit_move(0, 1) } # move past "GET"
      3.times { view.edit_backspace }  # delete "GET"
      "PUT".each_char { |c| view.edit_insert(c) }

      method, target = view.effective_method_target(it)
      method.should eq("PUT") # edited value (was the stale "GET")
      target.should eq("/finalcheck")
      String.new(view.forward_bytes(it)).should start_with("PUT /finalcheck") # what's actually sent
    end
  end

  it "forwards a viewed-but-unedited held body byte-exact (no LF→CRLF rewrite)" do
    tmp_interceptor do |ic|
      raw = "POST /e HTTP/1.1\r\nHost: h\r\nContent-Length: 11\r\n\r\nline1\nline2" # bare LF in body
      hold_req(ic, "h", "/e", raw)
      view = InterceptView.new
      view.reload(ic)
      it = view.selected_item.not_nil!

      view.toggle_edit # OPEN the editor (view only — no keystroke)
      view.editing?.should be_true
      # Opening to inspect then forwarding must be byte-exact: the bare LF stays a
      # bare LF (the TextArea round-trip would otherwise rewrite it to CRLF).
      String.new(view.forward_bytes(it)).should eq(raw)

      # An actual edit DOES send the edited bytes — and only those: the bare LF in the body
      # is still a bare LF (see the head-edit spec below).
      view.edit_insert('X')
      String.new(view.forward_bytes(it)).should_not eq(raw)
      String.new(view.forward_bytes(it)).should end_with("\r\n\r\nline1\nline2")
    end
  end

  # F3: editing a HEADER of a held message rewrote its BODY — every CR deleted, Content-Length
  # silently resynced down to the shortened body — because the editor could only hold LF. That
  # is the "I only changed one header" case, the most common intercept edit there is, and it
  # shipped different bytes to a live target in BOTH directions while the operator believed
  # nothing but the header had moved.
  it "leaves the body byte-identical when only a header is edited (request direction)" do
    tmp_interceptor do |ic|
      body = "line1\r\nline2\r\n\r\ntail-after-blank\r\n" # 34 bytes, CR-carrying
      raw = "POST /icept HTTP/1.1\r\nHost: h\r\nAccept: */*\r\nContent-Length: 34\r\n\r\n#{body}"
      hold_req(ic, "h", "/icept", raw)
      view = InterceptView.new
      view.reload(ic)
      it = view.selected_item.not_nil!
      view.toggle_edit
      view.edit_move(2, 0)  # to the Accept: line
      view.edit_end         # end of it
      view.edit_insert('X') # one character, in the HEAD

      out = String.new(view.forward_bytes(it))
      out.should eq("POST /icept HTTP/1.1\r\nHost: h\r\nAccept: */*X\r\nContent-Length: 34\r\n\r\n#{body}")
    end
  end

  it "leaves the body byte-identical when only a header is edited (response direction)" do
    tmp_interceptor do |ic|
      body = "R1\r\nR2\r\nEND" # 11 bytes, CR-carrying
      raw = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 11\r\n\r\n#{body}"
      spawn do
        ic.hold_response(raw.to_slice, flow_id: nil, method: "GET", target: "200 OK",
          host: "h", port: 80, scheme: "http")
      end
      Fiber.yield
      view = InterceptView.new
      view.reload(ic)
      it = view.selected_item.not_nil!
      view.toggle_edit
      view.edit_move(1, 0) # to the Content-Type line
      view.edit_end
      "; charset=utf-8".each_char { |c| view.edit_insert(c) }

      out = String.new(view.forward_bytes(it))
      out.should eq("HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\n" \
                    "Content-Length: 11\r\n\r\n#{body}")
    end
  end

  it "recomputes Content-Length when an edited held body is forwarded (adds one to a GET)" do
    tmp_interceptor do |ic|
      hold_req(ic, "h", "/", "GET / HTTP/1.1\r\nHost: h\r\n\r\n") # no body, no Content-Length
      view = InterceptView.new
      view.reload(ic)
      it = view.selected_item.not_nil!
      view.toggle_edit
      view.edit_move(99, 0) # down to the (empty) body line
      "BODY".each_char { |c| view.edit_insert(c) }

      out = String.new(view.forward_bytes(it))
      out.should contain("Content-Length: 4") # synthesized so the added body is framed
      out.should end_with("\r\n\r\nBODY")
    end
  end
end

describe "Intercept marks (multi-select)" do
  it "marks the cursor row with `t` and steps down, so a run of `t` marks consecutive holds" do
    tmp_interceptor do |ic|
      view = three_holds(ic)
      view.mark_count.should eq(0)
      ids = [] of Int64
      2.times { ids << view.selected_id.not_nil!; view.toggle_mark }
      view.mark_count.should eq(2)
      view.marked_ids.should eq(ids)   # queue order, not toggle order
      view.selected_index.should eq(2) # stepped past both, ready for a third
    end
  end

  # The step clamps at the last row, so `t` there is a plain toggle: press it twice and the
  # mark you just placed comes back off. That is deliberate — it is the ONLY way `t` can
  # un-mark the bottom hold, and the gutter bar shows the state the whole time.
  it "re-toggles the bottom hold once the cursor has nowhere left to step" do
    tmp_interceptor do |ic|
      view = three_holds(ic)
      3.times { view.toggle_mark } # marks all three, cursor clamped on the last
      view.mark_count.should eq(3)
      view.selected_index.should eq(2)
      view.toggle_mark # a fourth press is now over an already-marked row
      view.mark_count.should eq(2)
    end
  end

  it "un-marks on a second `t` over the same hold" do
    tmp_interceptor do |ic|
      view = three_holds(ic)
      id = view.selected_id.not_nil!
      view.toggle_mark     # marks row 0, cursor → row 1
      view.select_index(0) # back onto it
      view.marked?(id).should be_true
      view.toggle_mark
      view.marked?(id).should be_false
      view.mark_count.should eq(0)
    end
  end

  it "⇧T marks the whole queue and target_ids falls back to the cursor row when clear" do
    tmp_interceptor do |ic|
      view = three_holds(ic)
      # No marks: every batch verb acts on the cursor row alone.
      view.target_ids.should eq([view.selected_id.not_nil!])
      view.mark_all
      view.mark_count.should eq(3)
      view.target_ids.should eq(view.marked_ids)
      view.clear_marks
      view.mark_count.should eq(0)
      view.target_ids.size.should eq(1)
    end
  end

  # The editor is this tab's drill-in: while it is open the target is the message it holds,
  # whatever is marked, and closing it hands the marks back as the target.
  it "targets the open editor's message ahead of the marks" do
    tmp_interceptor do |ic|
      view = three_holds(ic)
      view.select_index(2)
      view.toggle_mark # /three marked
      view.select_index(1)
      edited = view.selected_id.not_nil!
      view.toggle_edit
      view.editor_target_id.should eq(edited)
      view.target_ids.should eq([edited])
      view.stop_edit
      view.editor_target_id.should be_nil
      view.target_ids.should eq(view.marked_ids)
    end
  end

  it "extends a contiguous range from the anchor, and gives rows back as it shrinks" do
    tmp_interceptor do |ic|
      view = three_holds(ic)
      view.extend_marks(1) # anchor seeds at row 0, cursor → row 1
      view.mark_count.should eq(2)
      view.extend_marks(1) # → row 2
      view.mark_count.should eq(3)
      view.extend_marks(-1) # back to row 1: the third row is handed back
      view.mark_count.should eq(2)
      view.selected_index.should eq(1)
    end
  end

  it "keeps a deliberate `t` mark that a shrinking range sweeps back off" do
    tmp_interceptor do |ic|
      view = three_holds(ic)
      view.select_index(2)
      tagged = view.selected_id.not_nil!
      view.toggle_mark # a deliberate tag on the LAST row (cursor clamps there)
      view.select_index(0)
      view.extend_marks(1)
      view.extend_marks(1) # range now covers all three, incl. the tagged row
      view.mark_count.should eq(3)
      view.extend_marks(-1)
      view.extend_marks(-1)               # range collapses back to row 0 only
      view.marked?(tagged).should be_true # the tag was never the gesture's to drop
      view.mark_count.should eq(2)
    end
  end

  it "end_mark_gesture hands back only what the ⇧arrow gesture added" do
    tmp_interceptor do |ic|
      view = three_holds(ic)
      view.select_index(2)
      view.toggle_mark # deliberate tag
      view.select_index(0)
      view.extend_marks(1) # gesture marks rows 0+1
      view.mark_count.should eq(3)
      view.end_mark_gesture.should eq(2) # …only those two go back
      view.mark_count.should eq(1)
      view.end_mark_gesture.should eq(0) # nothing left to hand back → the caller stays quiet
    end
  end

  it "prunes a mark when its hold leaves the queue (forwarded here or by a peer)" do
    tmp_interceptor do |ic|
      view = three_holds(ic)
      view.mark_all
      gone = view.marked_ids.first
      ic.forward(gone) # e.g. an MCP peer's intercept_forward
      view.reload(ic)
      view.mark_count.should eq(2)
      view.marked?(gone).should be_false
      view.item_by_id(gone).should be_nil
    end
  end

  it "renders a marked row with the fuller gutter bar and a live count chip" do
    tmp_interceptor do |ic|
      view = three_holds(ic)
      view.select_index(1)
      view.toggle_mark # mark the MIDDLE hold, so it isn't also the cursor row
      view.select_index(0)

      backend = MemoryBackend.new(100, 12)
      view.render(Screen.new(backend), Rect.new(0, 0, 100, 12))
      backend.row(0).includes?("1 marked").should be_true # chip on the filter bar
      # Queue rows start under the filter bar + the card's top border.
      backend.row(2).includes?('▎').should be_true # cursor row: the thin bar
      backend.row(3).includes?('▌').should be_true # marked row: the full bar
      backend.row(4).includes?('▌').should be_false
    end
  end
end

describe "Intercept filter bar" do
  it "shows the current Condition chord or just the field name after unbinding" do
    old = Gori::Settings.keymap_overrides
    view = InterceptView.new
    view.menu_registry = Gori::Verbs.registry
    {40, 80, 120}.each do |w|
      rect = Rect.new(0, 0, w, 12)
      Gori::Settings.keymap_overrides = {"intercept.filter" => ["z"]}
      b = MemoryBackend.new(w, 12)
      view.render(Screen.new(b), rect)
      b.row(0).should contain("z condition")
      Gori::Settings.keymap_overrides = {"intercept.filter" => [] of String}
      b = MemoryBackend.new(w, 12)
      view.render(Screen.new(b), rect)
      b.row(0).should contain("condition")
      b.row(0).should_not contain("/ condition")
      b.row(0).should_not contain("z condition")
    end
  ensure
    Gori::Settings.keymap_overrides = old if old
  end

  it "shows the catch-direction chip and the condition hint" do
    tmp_interceptor do |ic|
      view = InterceptView.new
      view.reload(ic)
      backend = MemoryBackend.new(100, 8)
      view.render(Screen.new(backend), Rect.new(0, 0, 100, 8))
      backend.row(0).includes?("DIR REQ").should be_true # default direction chip (c cycles it)
      backend.row(0).includes?("CATCH").should be_true   # master catch toggle badge
      backend.contains?("/ condition").should be_true    # field hint
    end
  end

  it "spells the catch state on the focused chip, not only by colour" do
    tmp_interceptor do |ic|
      view = InterceptView.new
      view.reload(ic)
      on = MemoryBackend.new(100, 8)
      view.render(Screen.new(on), Rect.new(0, 0, 100, 8), focused: true)
      on.row(0).should contain("CATCH ON")
      ic.toggle
      view.reload(ic)
      off = MemoryBackend.new(100, 8)
      view.render(Screen.new(off), Rect.new(0, 0, 100, 8), focused: true)
      off.row(0).should contain("CATCH OFF")
    end
  end

  it "reflects the interceptor's catch direction after a cycle" do
    tmp_interceptor do |ic|
      ic.cycle_direction # RequestOnly → ResponseOnly
      view = InterceptView.new
      view.reload(ic)
      backend = MemoryBackend.new(100, 8)
      view.render(Screen.new(backend), Rect.new(0, 0, 100, 8))
      backend.row(0).includes?("DIR RES").should be_true
    end
  end

  it "spells the catch chips as state, never as a key, focused or not" do
    previous = Gori::Settings.keymap_overrides
    begin
      Gori::Settings.keymap_overrides = {"intercept.direction" => ["shift-c"],
                                         "intercept.toggle"    => ["shift-i"]}
      tmp_interceptor do |ic|
        view = InterceptView.new # the default direction, REQ
        view.menu_registry = Gori::Verbs.registry
        view.reload(ic)

        focused = MemoryBackend.new(100, 8)
        view.render(Screen.new(focused), Rect.new(0, 0, 100, 8), focused: true)
        focused.row(0).should contain("DIR REQ")
        focused.row(0).should contain("CATCH ON")
        focused.row(0).should_not contain("⇧C")
        focused.row(0).should_not contain("⇧I")

        unfocused = MemoryBackend.new(100, 8)
        view.render(Screen.new(unfocused), Rect.new(0, 0, 100, 8), focused: false)
        unfocused.row(0).should contain("DIR REQ")
        unfocused.row(0).should contain("CATCH ON")
        unfocused.row(0).should_not contain("⇧C")
        unfocused.row(0).should_not contain("⇧I")
      end
    ensure
      Gori::Settings.keymap_overrides = previous
    end
  end

  # The bar reads `@enabled`/`@direction` back from the Interceptor every reload; the condition
  # was a write-only local buffer. An MCP `intercept_set_filter` / `gori run intercept filter`
  # reaches the SAME Interceptor through the #123 drain, so the gate narrowed while this bar
  # painted its idle hint — and the next keystroke here pushed the empty buffer back over it.
  it "mirrors a condition set by another surface" do
    tmp_interceptor do |ic|
      view = InterceptView.new
      view.reload(ic)
      ic.set_filter("host:api.example.com") # as the MCP/CLI drain does
      view.reload(ic)
      view.query.should eq("host:api.example.com")

      backend = MemoryBackend.new(100, 8)
      view.render(Screen.new(backend), Rect.new(0, 0, 100, 8))
      backend.row(0).includes?("host:api.example.com").should be_true

      # And it keeps tracking: a peer clearing the condition clears the bar.
      ic.set_filter("")
      view.reload(ic)
      view.query.should eq("")
    end
  end

  # While `/` is open the local buffer is the source — every keystroke pushes it down — so the
  # mirror must not fight the caret. It resumes once the bar closes, even though the revision
  # it skipped will not come round again.
  it "does not mirror over the bar while the condition is being typed" do
    tmp_interceptor do |ic|
      view = InterceptView.new
      view.reload(ic)
      view.start_query
      "host:acme".each_char { |c| view.query_insert(c) }
      ic.set_filter(view.query) # what the controller does on every keystroke
      view.reload(ic)
      view.query.should eq("host:acme") # not clobbered mid-word

      view.stop_query
      ic.set_filter("method:POST") # a peer, after the bar closed, with no further revision
      view.reload(ic)
      view.query.should eq("method:POST")
    end
  end

  it "drops the host: pool's store when the bar is reopened without one" do
    with_store do |store|
      store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "https", host: "acme.test", port: 443,
        method: "GET", target: "/", http_version: "HTTP/1.1",
        head: "GET / HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice,
        body: Bytes.empty, source: Gori::FlowSource::Kind::Proxy))
      view = InterceptView.new
      view.start_query(store)
      "host:ac".each_char { |c| view.query_insert(c) }
      view.query_suggestions.should eq(["host:acme.test"])

      view.cancel_query
      view.start_query
      "host:ac".each_char { |c| view.query_insert(c) }
      view.query_suggestions.should be_empty
    end
  end

  it "edits the condition query inline" do
    tmp_interceptor do |ic|
      view = InterceptView.new
      view.reload(ic)
      view.start_query
      view.querying?.should be_true
      "host:acme".each_char { |c| view.query_insert(c) }
      view.query.should eq("host:acme")
      view.query_backspace
      view.query.should eq("host:acm")

      backend = MemoryBackend.new(100, 8)
      view.render(Screen.new(backend), Rect.new(0, 0, 100, 8))
      backend.contains?("catch ›").should be_true # editing prompt
      backend.contains?("host:acm").should be_true

      view.cancel_query
      view.querying?.should be_false
      view.query.should eq("")
    end
  end

  it "Tab-completes the condition and shows a suggestion row while editing" do
    tmp_interceptor do |ic|
      view = InterceptView.new
      view.reload(ic)
      view.start_query

      # Cold start: nothing typed, so the row carries the standing field hint.
      backend = MemoryBackend.new(100, 8)
      view.render(Screen.new(backend), Rect.new(0, 0, 100, 8))
      backend.row(1).includes?("fields:").should be_true

      "me".each_char { |c| view.query_insert(c) }
      view.query_suggestions.should eq(["method:"])
      view.query_complete.should be_true
      view.query.should eq("method:")

      "P".each_char { |c| view.query_insert(c) }
      backend = MemoryBackend.new(100, 8)
      view.render(Screen.new(backend), Rect.new(0, 0, 100, 8))
      backend.row(0).includes?("method:P").should be_true    # the input line
      backend.row(1).includes?("method:POST").should be_true # the ↹ row below it
      view.query_complete.should be_true
      view.query.should eq("method:POST")
    end
  end

  it "pushes the queue down by the suggestion row only while the condition is being edited" do
    # The suggestion row grows the bar, so render() and every hit-test must agree on
    # the offset — a stale FILTER_BAR_H would leave clicks selecting the wrong row.
    tmp_interceptor do |ic|
      hold_req(ic, "acme.test", "/login", "GET /login HTTP/1.1\r\nHost: acme.test\r\n\r\n")
      view = InterceptView.new
      view.reload(ic)

      backend = MemoryBackend.new(100, 12)
      view.render(Screen.new(backend), Rect.new(0, 0, 100, 12))
      idle_row = (0...12).find { |y| backend.row(y).includes?("QUEUE") }

      view.start_query
      backend = MemoryBackend.new(100, 12)
      view.render(Screen.new(backend), Rect.new(0, 0, 100, 12))
      query_row = (0...12).find { |y| backend.row(y).includes?("QUEUE") }

      idle_row.should_not be_nil
      query_row.should eq(idle_row.not_nil! + 1)
      # And the click hit-test follows the same offset (row 0 of the queue card).
      view.list_row_at(Rect.new(0, 0, 100, 12), 3, query_row.not_nil! + 1).should eq(0)
    end
  end

  it "highlights the condition's operators, fields and grouping while editing" do
    tmp_interceptor do |ic|
      view = InterceptView.new
      view.reload(ic)
      view.start_query
      q = "(host:a OR host:b) -method:GET"
      q.each_char { |c| view.query_insert(c) }

      backend = MemoryBackend.new(100, 8)
      view.render(Screen.new(backend), Rect.new(0, 0, 100, 8))
      row = backend.row(0)
      base = row.index(q).not_nil!
      at = ->(needle : String) { backend.fg_at(base + q.index(needle).not_nil!, 0) }

      at.call("(").should eq(Theme.syn_keyword)       # grouping
      at.call("OR").should eq(Theme.syn_keyword)      # operator
      at.call("-method").should eq(Theme.syn_keyword) # `-` is NOT, so it matches
      at.call("host:").should eq(Theme.syn_header)    # field prefix
      at.call("GET").should eq(Theme.text_bright)     # the value being matched
    end
  end

  it "colours by how the query PARSES, not by how it looks" do
    # A lowercase `or` and a paren inside a value are not operators, so they must not be
    # painted as any. This is the property that makes the colour trustworthy.
    tmp_interceptor do |ic|
      view = InterceptView.new
      view.reload(ic)
      view.start_query
      q = "path:/a(b) or x"
      q.each_char { |c| view.query_insert(c) }

      backend = MemoryBackend.new(100, 8)
      view.render(Screen.new(backend), Rect.new(0, 0, 100, 8))
      base = backend.row(0).index(q).not_nil!
      backend.fg_at(base + q.index("(b)").not_nil!, 0).should eq(Theme.text_bright) # part of the value
      backend.fg_at(base + q.index("or").not_nil!, 0).should eq(Theme.text_bright)  # free text, not OR
      backend.fg_at(base + q.index("path:").not_nil!, 0).should eq(Theme.syn_header)
    end
  end

  it "keeps the queue rendered below the filter bar" do
    tmp_interceptor do |ic|
      hold_req(ic, "acme.test", "/login", "GET /login HTTP/1.1\r\nHost: acme.test\r\n\r\n")
      view = InterceptView.new
      view.reload(ic)
      backend = MemoryBackend.new(100, 12)
      view.render(Screen.new(backend), Rect.new(0, 0, 100, 12))
      backend.row(0).includes?("DIR REQ").should be_true # bar on the top row
      backend.contains?("QUEUE").should be_true          # queue card still drawn below
      backend.contains?("acme.test/login").should be_true
    end
  end

  it "re-anchors selection by item id when an earlier queue entry is dropped" do
    # Index-only clamp would keep @selected=1 after dropping index 0, landing a
    # different hold. Id re-anchor keeps the same item under the cursor.
    tmp_interceptor do |ic|
      hold_req(ic, "a.test", "/first", "GET /first HTTP/1.1\r\nHost: a.test\r\n\r\n")
      hold_req(ic, "b.test", "/second", "GET /second HTTP/1.1\r\nHost: b.test\r\n\r\n")
      hold_req(ic, "c.test", "/third", "GET /third HTTP/1.1\r\nHost: c.test\r\n\r\n")
      view = InterceptView.new
      view.reload(ic)
      view.move(1) # select second
      keep_id = view.selected_id.not_nil!
      view.selected_item.not_nil!.target.should eq("/second")

      first_id = ic.pending.first.id
      ic.drop(first_id)
      view.reload(ic)

      view.selected_id.should eq(keep_id)
      view.selected_item.not_nil!.target.should eq("/second")
    end
  end
end

describe "Intercept verbs (P1)" do
  it "binds `i` to intercept.toggle and scopes forward/drop to Intercept" do
    reg = Gori::Verbs.registry
    keymap = Gori::Verb::Keymap.build(reg)
    keymap.lookup(typed_chord("i"), Gori::Verb::Scope::Body).should eq("intercept.toggle")
    reg["intercept.forward"].scope.should eq(Gori::Verb::Scope::Intercept)
    reg["intercept.drop"].scope.should eq(Gori::Verb::Scope::Intercept)
    reg["intercept.forward-all"].scope.should eq(Gori::Verb::Scope::Intercept)
  end

  it "maps `3` to the positional jump verb (Nth visible tab — Intercept by default)" do
    reg = Gori::Verbs.registry
    keymap = Gori::Verb::Keymap.build(reg)
    # Number keys are positional now (digit N → Nth visible tab), handled by nav.pos*; the
    # Runner resolves N to the actual tab. With the default layout the 3rd visible is Intercept.
    keymap.lookup(typed_chord("3"), Gori::Verb::Scope::Body).should eq("nav.pos3")
  end

  # R4. `Item#refuse_edit` is asked by the CLI/MCP drain (`Runner#apply_intercept_command`)
  # and was NOT asked here, so a human editing an h2 message whose head has no HTTP/1.1 text
  # form got `forwarded …` in the status bar while the settle side discarded the edit and the
  # ORIGINAL message went on the wire. Verified live: the TUI said forwarded, the origin
  # logged the untouched request.
  it "reports why a pending edit would be refused, so the forward can refuse instead" do
    tmp_interceptor do |ic|
      item = ic.enqueue_request("GET /unf HTTP/2\r\nHost: h\r\nx-evil: a\\r\\nx: 1\r\n\r\n".to_slice,
        method: "GET", target: "/unf", host: "h", port: 443, scheme: "https",
        edit_refusal: "the value of \"x-evil\" carries a CR or LF", head_only: true).not_nil!
      view = InterceptView.new
      view.reload(ic)
      # Clean editor: nothing is being edited, so nothing can be refused — merely LOOKING at
      # a held message must never make it unforwardable.
      view.refused_edit.should be_nil

      view.toggle_edit
      view.replace_editor("GET /EDITED HTTP/2\r\nHost: h\r\n\r\n")
      refusal = view.refused_edit.not_nil!
      refusal[0].id.should eq(item.id)
      refusal[1].should contain("x-evil")
    end
  end

  it "refuses to forward an h2 edit with a line that is not a header, and keeps it held" do
    tmp_interceptor do |ic|
      item = ic.enqueue_request("GET /a HTTP/2\r\nHost: h\r\n\r\n".to_slice, method: "GET",
        target: "/a", host: "h", port: 443, scheme: "https", http2: true).not_nil!
      view = InterceptView.new
      view.reload(ic)
      view.toggle_edit
      view.replace_editor("GET /b HTTP/2\r\nHost: h\r\nx-typo 1\r\n\r\n")
      view.refused_edit.not_nil![1].should contain("x-typo 1")
      ic.get(item.id).should_not be_nil

      view.replace_editor("GET /b HTTP/2\r\nHost: h\r\nx-typo: 1\r\n\r\n")
      view.refused_edit.should be_nil
    end
  end

  # `$EDITOR` holds the screen, not the proxy: a hold forwarded meanwhile (reap, MCP, toggle
  # off) used to take the edit anyway and toast "applied external edit" over a buffer the
  # next reload dropped.
  it "refuses an external edit whose hold was released while the editor was open" do
    tmp_interceptor do |ic|
      item = ic.enqueue_request("GET /a HTTP/1.1\r\nHost: h\r\n\r\n".to_slice,
        method: "GET", target: "/a", host: "h", port: 80, scheme: "http").not_nil!
      view = InterceptView.new
      view.reload(ic)
      view.toggle_edit
      view.apply_external_edit("GET /b HTTP/1.1\r\nHost: h\r\n\r\n", ic).should be_nil
      view.editor_text.should contain("/b")

      ic.forward(item.id) # released while $EDITOR had the screen
      view.apply_external_edit("GET /c HTTP/1.1\r\nHost: h\r\n\r\n", ic).not_nil!.should contain("released")
      view.held_edit_id.should be_nil
    end
  end

  # The complement: the same head-only hold with NO refusal recorded. A head edit applies;
  # only an edit that adds a BODY has nowhere to go on h2.
  it "refuses an edit that adds a body to a head-only hold, and allows a head-only edit" do
    tmp_interceptor do |ic|
      ic.enqueue_request("GET /h HTTP/2\r\nHost: h\r\n\r\n".to_slice, method: "GET",
        target: "/h", host: "h", port: 443, scheme: "https", head_only: true).not_nil!
      view = InterceptView.new
      view.reload(ic)
      view.toggle_edit
      view.replace_editor("GET /EDITED HTTP/2\r\nHost: h\r\n\r\n")
      view.refused_edit.should be_nil

      view.replace_editor("GET /EDITED HTTP/2\r\nHost: h\r\n\r\nOPERATORBODY")
      view.refused_edit.not_nil![1].should contain("HEAD only")
    end
  end

  # And the h1 complement: head+body held, forwarded byte-exact, nothing ever refused.
  it "never refuses an edit on an h1 hold" do
    tmp_interceptor do |ic|
      hold_req(ic, "acme.test", "/p", "POST /p HTTP/1.1\r\nHost: acme.test\r\n\r\nab")
      view = InterceptView.new
      view.reload(ic)
      view.toggle_edit
      view.replace_editor("POST /p HTTP/1.1\r\nHost: acme.test\r\n\r\nZZZZ")
      view.refused_edit.should be_nil
    end
  end

  describe "a held WebSocket message (#500 step 2)" do
    it "renders a WS badge, the socket, and the payload's first line" do
      tmp_interceptor do |ic|
        hold_ws(ic, %({"op":"subscribe"}))
        view = InterceptView.new
        view.reload(ic)
        backend = MemoryBackend.new(120, 12)
        view.render(Screen.new(backend), Rect.new(0, 0, 120, 12))
        backend.contains?("WS↑").should be_true
        backend.contains?("echo.test/ws").should be_true
        backend.contains?(%({"op":"subscribe"})).should be_true
        # NOT "RES": every Kind branch is an exhaustive `case ... in` now, which is the whole
        # reason the two members could be added — as `kind.request?` ternaries a WS message
        # compiled clean and painted itself as a response.
        backend.contains?("RES").should be_false
        backend.contains?("RESPONSE (held)").should be_false
      end
    end

    it "cuts a long first line to its first characters, before and after an edit" do
      tmp_interceptor do |ic|
        {"é" * 500 => "é" * 120 + "…", "é" * 120 + "\r\nrest" => "é" * 120, "é" * 121 => "é" * 120 + "…"}.each do |payload, label|
          item = hold_ws(ic, payload)
          view = InterceptView.new
          view.reload(ic)
          row = -> do
            backend = MemoryBackend.new(600, 8)
            view.render(Screen.new(backend), Rect.new(0, 0, 600, 8))
            (0...8).map { |y| backend.row(y)[0, 200] }.find(&.includes?("WS↑")).not_nil!
          end
          row.call.should match(/ws  #{label}(?!é)/)
          view.toggle_edit
          view.edit_insert('x')
          row.call.should contain("ws  x#{label[0, 119]}")
          ic.drop(item.id)
        end
      end
    end

    it "labels the server → client direction and its own badge" do
      tmp_interceptor do |ic|
        hold_ws(ic, "pushed", to_server: false)
        view = InterceptView.new
        view.reload(ic)
        backend = MemoryBackend.new(120, 12)
        view.render(Screen.new(backend), Rect.new(0, 0, 120, 12))
        backend.contains?("WS↓").should be_true
        backend.contains?("server→client").should be_true
      end
    end

    it "shows a binary message as its size and opens the HEX editor, not the TextArea" do
      tmp_interceptor do |ic|
        hold_ws(ic, Bytes[0x00, 0xFF, 0x10, 0x82], binary: true)
        view = InterceptView.new
        view.reload(ic)
        view.toggle_edit
        # The TextArea round trip (`String.new(raw)` → char ops → `.to_slice`) is lossy on
        # non-UTF-8, which is why this used to open nothing at all and the pane said READ-ONLY.
        view.editing?.should be_true
        view.hex_editing?.should be_true
        view.text_editing?.should be_false
        backend = MemoryBackend.new(120, 12)
        view.render(Screen.new(backend), Rect.new(0, 0, 120, 12))
        backend.contains?("<binary, 4 bytes>").should be_true
        backend.contains?("READ-ONLY").should be_false
        backend.contains?("HEX").should be_true
        backend.contains?("00 ff 10 82").should be_true # the hex dump, not a wall of U+FFFD
      end
    end

    it "forwards the EDITED bytes of a binary message, and the pristine ones after a peek" do
      tmp_interceptor do |ic|
        it0 = hold_ws(ic, Bytes[0x00, 0xFF, 0x10, 0x82], binary: true)
        view = InterceptView.new
        view.reload(ic)
        view.toggle_edit
        # A pure peek is byte-exact (P7): opening the editor must not mutate a held message.
        view.forward_bytes(it0).should eq(Bytes[0x00, 0xFF, 0x10, 0x82])
        view.hex_key(hex_ev('d'))                         # high nibble of byte 0
        view.hex_key(hex_ev('e'))                         # low nibble of byte 0 — the cursor now sits on byte 1
        view.hex_key(hex_ev(Termisu::Input::Key::Delete)) # drop the byte under the cursor (0xFF)
        view.forward_bytes(it0).should eq(Bytes[0xDE, 0x10, 0x82])
        view.pending_edit.not_nil![0].should eq(it0.id)
        # No Content-Length line spliced in, and no CRLF normalisation: a WS payload has no
        # head for either, and a binary one has no line structure at all.
        String.new(view.forward_bytes(it0)).should_not contain("Content-Length")
      end
    end

    it "is no edit once ⌃Z has put a binary message's bytes back" do
      tmp_interceptor do |ic|
        hold_ws(ic, Bytes[0x00, 0xFF, 0x10, 0x82], binary: true)
        view = InterceptView.new
        view.reload(ic)
        view.toggle_edit
        view.hex_key(hex_ev(Termisu::Input::Key::Delete))
        view.held_edit_id.should_not be_nil
        view.hex_key(Termisu::Event::Key.new(Termisu::Input::Key::LowerZ, Termisu::Input::Modifier::Ctrl))
        view.held_edit_id.should be_nil
        view.pending_edit.should be_nil
      end
    end

    it "keeps the hex buffer across an Esc back to the queue, and drops it for another item" do
      tmp_interceptor do |ic|
        bin = hold_ws(ic, Bytes[0x01, 0x02], binary: true)
        txt = hold_ws(ic, %({"a":1}))
        view = InterceptView.new
        view.reload(ic)
        view.toggle_edit
        view.hex_key(hex_ev('f'))
        view.stop_edit
        view.toggle_edit                                     # back onto the SAME row — the in-progress edit survives
        view.forward_bytes(bin).should eq(Bytes[0xF1, 0x02]) # the high nibble of byte 0
        view.stop_edit
        view.move(1) # onto the text hold
        view.toggle_edit
        view.take_edit_notice.not_nil!.should contain("not forwarded yet") # the hex edit is not forwarded: the first open asks
        view.toggle_edit
        view.hex_editing?.should be_false
        view.text_editing?.should be_true
        view.forward_bytes(txt).should eq(%({"a":1}).to_slice) # unedited: byte-exact
      end
    end

    it "does NOT splice a Content-Length line into an edited payload" do
      # The trap the design named first: `pending_edit` runs
      # `Fuzz::ContentLength.sync(add_when_missing: true)` on any dirty edit. A WS payload has
      # no head, so `add_when_missing` would append a header LINE into the message body.
      tmp_interceptor do |ic|
        hold_ws(ic, %({"amount":1}))
        view = InterceptView.new
        view.reload(ic)
        view.toggle_edit
        view.replace_editor(%({"amount":9999}))
        edit = view.pending_edit.not_nil!
        String.new(edit[1]).should eq(%({"amount":9999}))
        String.new(edit[1]).should_not contain("Content-Length")
      end
    end

    it "does NOT rewrite bare LF to CRLF in an edited payload" do
      # `Env.expand_wire` normalizes the HEAD's line endings, and a WS payload is all body —
      # so a pretty-printed JSON message would silently change length and content.
      tmp_interceptor do |ic|
        hold_ws(ic, "{\n  \"a\": 1\n}")
        view = InterceptView.new
        view.reload(ic)
        view.toggle_edit
        view.replace_editor("{\n  \"a\": 2\n}")
        edit = view.pending_edit.not_nil!
        String.new(edit[1]).should eq("{\n  \"a\": 2\n}")
        edit[1].should_not contain('\r'.ord.to_u8)
      end
    end

    it "leaves a $ in an edited payload alone — in a body it is a byte, not a reference" do
      tmp_interceptor do |ic|
        hold_ws(ic, %({"sig":"x"}))
        view = InterceptView.new
        view.reload(ic)
        view.toggle_edit
        view.replace_editor(%({"sig":"$NOT_A_VAR"}))
        String.new(view.pending_edit.not_nil![1]).should eq(%({"sig":"$NOT_A_VAR"}))
      end
    end

    it "does not re-read its queue label from the edited payload's first line" do
      # `effective_method_target` parses the editor's first line as an HTTP start line. On a
      # WS message that would rewrite the row's own label from the first three
      # space-separated tokens of a JSON blob.
      tmp_interceptor do |ic|
        it_ws = hold_ws(ic, "hello world again")
        view = InterceptView.new
        view.reload(ic)
        view.toggle_edit
        view.replace_editor("DELETE /wiped HTTP/1.1")
        view.effective_method_target(it_ws).should eq({"GET", "/ws"})
      end
    end
  end
end

# The other two surfaces say this before an edit is written — `gori run intercept get` prints
# the reason above the head, MCP's `intercept_get` emits `edit_refusal`/`head_only_note` — and
# the guide claims this one does too. It did not: the card opened a plain `e:EDIT` badge and
# the operator learned at `f` that the edit could never be applied.
describe "Intercept edit caveats" do
  it "badges a hold gori will apply no edit to, before the editor opens" do
    tmp_interceptor do |ic|
      it0 = ic.enqueue_request("GET / HTTP/1.1\r\nHost: a\r\n\r\n".to_slice, method: "GET",
        target: "/", host: "a", port: 80, scheme: "http",
        edit_refusal: "a CR/LF in a header value has no faithful HTTP/1.1 text form").not_nil!
      view = InterceptView.new
      view.reload(ic)
      backend = MemoryBackend.new(110, 10)
      view.render(Screen.new(backend), Rect.new(0, 0, 110, 10))
      backend.contains?("NO-EDIT").should be_true # on the card border, editor still closed

      caveat = view.selected_edit_caveat.not_nil!
      caveat.badge.should eq("NO-EDIT")
      caveat.note.should contain("edits cannot be applied")
      caveat.note.should contain(it0.edit_refusal.not_nil!)
    end
  end

  # A caveat, NOT a refusal: a head edit applies and only a body has nowhere to go, so the
  # badge must not read as "this message cannot be edited".
  it "badges a head-only h2 hold separately" do
    tmp_interceptor do |ic|
      ic.enqueue_request("POST /up HTTP/1.1\r\nHost: a\r\n\r\n".to_slice, method: "POST",
        target: "/up", host: "a", port: 80, scheme: "http", head_only: true).not_nil!
      view = InterceptView.new
      view.reload(ic)
      backend = MemoryBackend.new(110, 10)
      view.render(Screen.new(backend), Rect.new(0, 0, 110, 10))
      backend.contains?("HEAD-ONLY").should be_true
      backend.contains?("NO-EDIT").should be_false

      view.selected_edit_caveat.not_nil!.note.should contain("ADDS A BODY")
    end
  end

  it "says nothing for an ordinary editable hold" do
    tmp_interceptor do |ic|
      ic.enqueue_request("GET / HTTP/1.1\r\nHost: a\r\n\r\n".to_slice, method: "GET",
        target: "/", host: "a", port: 80, scheme: "http").not_nil!
      view = InterceptView.new
      view.reload(ic)
      view.selected_edit_caveat.should be_nil
      backend = MemoryBackend.new(110, 10)
      view.render(Screen.new(backend), Rect.new(0, 0, 110, 10))
      backend.contains?("NO-EDIT").should be_false
      backend.contains?("HEAD-ONLY").should be_false
      backend.contains?(" EDIT ").should be_true
    end
  end
end

# The class header has claimed a "waiting age" column since the tab was written and the row
# never drew one, while MCP's `intercept_item_row` emits `age_seconds` and the #123 reaper
# releases on a deadline. A hold is a real client blocked; how long it has waited is the
# queue's second fact after what it is.
describe "Intercept queue waiting age" do
  it "right-aligns the age on a queue row" do
    tmp_interceptor do |ic|
      hold_req(ic, "acme.test", "/login", "GET /login HTTP/1.1\r\nHost: acme.test\r\n\r\n")
      view = InterceptView.new
      view.reload(ic)
      backend = MemoryBackend.new(100, 8)
      view.render(Screen.new(backend), Rect.new(0, 0, 100, 8))
      row = (0...8).find { |y| backend.row(y).includes?("acme.test/login") }.not_nil!
      backend.row(row).should match(/\d+s/)
    end
  end

  # The message's identity outranks its clock: the age rides the row's SLACK, so a pane too
  # narrow to carry both keeps the target whole and simply shows no clock. A fixed column
  # would have cost every label four cells on a pane that is already `body.w // 3`.
  it "drops the age before it eats the label on a narrow pane" do
    tmp_interceptor do |ic|
      hold_req(ic, "acme.test", "/login", "GET /login HTTP/1.1\r\nHost: acme.test\r\n\r\n")
      view = InterceptView.new
      view.reload(ic)
      backend = MemoryBackend.new(56, 8) # left pane is w//3 → ~16 cells of interior
      view.render(Screen.new(backend), Rect.new(0, 0, 56, 8))
      row = (0...8).find { |y| backend.row(y).includes?("GET /login") }.not_nil!
      backend.row(row).should_not match(/\d+s/) # no clock, and the label kept its cells
    end
  end
end

# At 80 columns the queue label has 18 cells, which the method and host filled: every request to
# one host drew the same row.
describe "Intercept queue labels on a narrow pane" do
  it "gives the host's cells to the path, so two requests to one host read apart" do
    tmp_interceptor do |ic|
      %w[/api/v1/users/41 /api/v1/users/42 /cart].each do |path|
        hold_req(ic, "shop.acme.test", path, "GET #{path} HTTP/1.1\r\nHost: shop.acme.test\r\n\r\n")
      end
      view = InterceptView.new
      view.reload(ic)
      backend = MemoryBackend.new(80, 10)
      view.render(Screen.new(backend), Rect.new(0, 0, 80, 10))
      queue = (0...10).map { |y| backend.row(y)[0, 26] }.join('\n')
      queue.should contain("GET …i/v1/users/41")
      queue.should contain("GET …i/v1/users/42")
      queue.should contain("GET shop.acm…/cart")
    end
  end

  it "keeps the whole label where it fits" do
    tmp_interceptor do |ic|
      hold_req(ic, "shop.acme.test", "/api/v1/users/41", "GET /api/v1/users/41 HTTP/1.1\r\nHost: shop.acme.test\r\n\r\n")
      view = InterceptView.new
      view.reload(ic)
      backend = MemoryBackend.new(200, 10)
      view.render(Screen.new(backend), Rect.new(0, 0, 200, 10))
      (0...10).join('\n') { |y| backend.row(y) }.should contain("GET shop.acme.test/api/v1/users/41")
    end
  end

  it "cuts a target's query first, then its front" do
    InterceptView.cut_path("/search?q=abcdef", 20).should eq("/search?q=abcdef")
    InterceptView.cut_path("/search?q=abcdef", 10).should eq("/search?q…")
    InterceptView.cut_path("/api/v1/users/42?x=1", 9).should eq("…users/42")
    InterceptView.cut_path("/검색/결과", 6).should eq("…/결과")
    InterceptView.cut_path("/abc", 0).should eq("")
  end
end

# `HeldRow#edited` has existed since the #123 bridge and nothing ever set it, so
# `intercept_list` answered `edited: false` for every item that has ever been held — while the
# fact it names (a human is part-way through rewriting this hold) is real, knowable, and
# exactly what an agent needs before forwarding one out from under them.
describe "Intercept operator-edit flag" do
  it "names the loaded hold only once it has actually been edited" do
    tmp_interceptor do |ic|
      three_holds(ic)
      view = InterceptView.new
      view.reload(ic)
      id = view.selected_id.not_nil!

      view.toggle_edit
      view.held_edit_id.should be_nil # opened to READ: a peek is not an edit
      view.edit_insert('X')
      view.held_edit_id.should eq(id)

      # It survives Esc back to the queue, because the unsaved bytes do — the buffer is
      # restored when the same row is re-entered, and a forward still carries them.
      view.stop_edit
      view.held_edit_id.should eq(id)
    end
  end

  # Opening a second hold replaced the one buffer, so the first hold's edit vanished with no
  # word. The first open is refused; a second open of the same row discards that edit.
  it "refuses once before another hold's open discards an unforwarded edit" do
    tmp_interceptor do |ic|
      three_holds(ic)
      view = InterceptView.new
      view.reload(ic)
      first = view.selected_id.not_nil!
      view.toggle_edit
      view.edit_insert('X')
      view.stop_edit

      view.move(1)
      view.toggle_edit
      view.take_edit_notice.not_nil!.should contain("not forwarded yet")
      view.editing?.should be_false
      view.held_edit_id.should eq(first)

      # Moving away disarms it: a later visit asks again rather than discarding unseen.
      view.move(1)
      view.move(-1)
      view.toggle_edit
      view.take_edit_notice.not_nil!.should contain("not forwarded yet")

      view.toggle_edit
      view.take_edit_notice.not_nil!.should start_with("discarded the unforwarded edit on ")
      view.editing?.should be_true
      view.held_edit_id.should be_nil
    end
  end

  # Tab walks the focus ring; it is not "open this one again". A refused Tab used to report a
  # move, so the next Tab opened the row a second time and discarded the other hold's edit.
  it "never discards another hold's edit from the Tab focus ring" do
    tmp_interceptor do |ic|
      three_holds(ic)
      view = InterceptView.new
      view.reload(ic)
      first = view.selected_id.not_nil!
      view.toggle_edit
      view.edit_insert('X')
      view.stop_edit
      view.move(1)

      view.pane_advance(1).should be_false # refused: off the end, to the tab bar
      view.take_edit_notice.not_nil!.should contain("not forwarded yet")
      2.times { view.focus_last; view.focus_first; view.pane_advance(1) }
      view.editing?.should be_false
      view.held_edit_id.should eq(first)

      # …and leaves an explicit open's two-step as it was.
      view.toggle_edit
      view.held_edit_id.should eq(first)
      view.toggle_edit
      view.held_edit_id.should be_nil
    end
  end

  # A double-click selects its row before it opens, and selecting cleared the arm — so the
  # second double-click on the same row was refused again, forever.
  it "lets a second double-click on the same row discard the other edit" do
    tmp_interceptor do |ic|
      three_holds(ic)
      view = InterceptView.new
      view.reload(ic)
      view.toggle_edit
      view.edit_insert('X')
      view.stop_edit
      2.times do
        view.select_index(1)
        view.toggle_edit
      end
      view.take_edit_notice.not_nil!.should start_with("discarded the unforwarded edit on ")
      view.editing?.should be_true
    end
  end

  # `@loaded_id`/`@editor_dirty` used to survive behind a CLOSED editor, so a buffer for a
  # message that no longer exists outlived every release and this flag would have named it.
  it "forgets the edit once the hold leaves the queue" do
    tmp_interceptor do |ic|
      three_holds(ic)
      view = InterceptView.new
      view.reload(ic)
      id = view.selected_id.not_nil!
      view.toggle_edit
      view.edit_insert('X')
      view.stop_edit # closed, but the buffer (and the flag) stay
      view.held_edit_id.should eq(id)

      ic.forward(id) # an MCP peer, or the reaper, settles it
      view.reload(ic)
      view.held_edit_id.should be_nil
      view.editor_text.should eq("") # a held body can be megabytes
    end
  end
end

# Review follow-ups on the batch above.
describe "Intercept review follow-ups" do
  # The clock keys on the SAME test the label does: a marked row paints its host+target bright,
  # and keying the age on `selected` alone left it muted beside a bright label.
  it "paints a marked row's age as brightly as its label" do
    tmp_interceptor do |ic|
      view = three_holds(ic)
      view.toggle_mark # marks row 0, cursor steps to row 1
      backend = MemoryBackend.new(110, 10)
      view.render(Screen.new(backend), Rect.new(0, 0, 110, 10))
      row = (0...10).find { |y| backend.row(y).includes?("acme.test/one") }.not_nil!
      line = backend.row(row)
      age_x = line.index(/\d+s/).not_nil!
      label_x = line.index("GET acme.test/one").not_nil!
      backend.fg_at(age_x, row).should eq(backend.fg_at(label_x, row))
    end
  end

  # Everything this tab draws comes from a local Interceptor only the lock holder's proxy ever
  # reaches. In a second window the bar painted a catch state nothing gates through.
  it "says view-only rather than painting another window's gate" do
    tmp_interceptor do |ic|
      view = InterceptView.new
      view.reload(ic)
      backend = MemoryBackend.new(110, 10)
      view.render(Screen.new(backend), Rect.new(0, 0, 110, 10), holding: false)
      backend.row(0).should contain("view-only")

      # …and the holder's own bar is unchanged.
      held = MemoryBackend.new(110, 10)
      view.render(Screen.new(held), Rect.new(0, 0, 110, 10))
      held.row(0).should_not contain("view-only")
      held.contains?("/ condition").should be_true
    end
  end

  # No window holds a lock FILE that could not be created (W#9) — there is no other window.
  it "does not blame another window when the capture lock could not be created" do
    tmp_interceptor do |ic|
      view = InterceptView.new
      view.reload(ic)
      backend = MemoryBackend.new(110, 10)
      view.render(Screen.new(backend), Rect.new(0, 0, 110, 10), holding: false, lock_unavailable: true)
      backend.row(0).should contain("could not create this project's capture lock")
      backend.row(0).should_not contain("another window")
    end
  end

  # Tab into the detail pane opens the editor exactly as ↵/e do, so it owes the same sentence
  # — the caveat exists to be read BEFORE the operator types.
  it "exposes the caveat however the editor is entered" do
    tmp_interceptor do |ic|
      ic.enqueue_request("GET / HTTP/1.1\r\nHost: a\r\n\r\n".to_slice, method: "GET",
        target: "/", host: "a", port: 80, scheme: "http",
        edit_refusal: "a CR/LF in a header value has no faithful HTTP/1.1 text form").not_nil!
      view = InterceptView.new
      view.reload(ic)
      view.pane_advance(1) # the focus ring's door into the editor
      view.editing?.should be_true
      view.selected_edit_caveat.not_nil!.note.should contain("edits cannot be applied")
    end
  end
end

describe "Gori::Interceptor.age_label" do
  # ONE definition, shared by the TUI queue column and `gori run intercept list`.
  it "reads in seconds, then minutes, then hours, and never negative" do
    Gori::Interceptor.age_label(0).should eq("0s")
    Gori::Interceptor.age_label(59).should eq("59s")
    Gori::Interceptor.age_label(60).should eq("1m00s")
    Gori::Interceptor.age_label(3599).should eq("59m59s")
    Gori::Interceptor.age_label(3600).should eq("1h00m")
    Gori::Interceptor.age_label(7380).should eq("2h03m")
    Gori::Interceptor.age_label(-5).should eq("0s")
  end
end

describe "Gori::Interceptor#drain_notices" do
  # The fast path used to hand back a shared constant array; a caller that appended to it
  # would leave every later drain reporting notices nobody recorded.
  it "never hands out a shared empty array" do
    tmp_interceptor do |ic|
      first = ic.drain_notices
      first.should be_empty
      first << "mutated by a caller"
      ic.drain_notices.should be_empty
    end
  end

  it "caps what a proxy fiber can queue when nobody is draining" do
    tmp_interceptor do |ic|
      (Gori::Interceptor::NOTICE_CAP + 5).times { |i| ic.note_unheld("n#{i}") }
      ic.drain_notices.size.should eq(Gori::Interceptor::NOTICE_CAP)
      ic.drain_notices.should be_empty
    end
  end
end

# Turning catch off said an open editor's changes were NOT applied even when nothing was edited.
describe "Intercept toggle-off toast" do
  it "warns about dropped editor changes only when there was an edit" do
    r = Gori::Interceptor::ToggleResult.new(false, 2)
    InterceptController.toggle_status(r, false).should eq("intercept off — auto-forwarded 2 held messages")
    InterceptController.toggle_status(r, true).should contain("NOT applied")
  end
end

describe "Intercept preview source lifetime" do
  it "reuses wrapped text across frames and gestures until edited bytes replace it" do
    previous_wrap = Gori::Settings.wrap_lines?
    Gori::Settings.wrap_lines = true
    tmp_interceptor do |ic|
      hold_req(ic, "acme.test", "/one", "GET /one HTTP/1.1\r\nHost: acme.test\r\n\r\n#{"payload 한글 " * 200}")
      view = InterceptView.new
      view.reload(ic)
      backend = MemoryBackend.new(100, 12)
      screen = Screen.new(backend)
      rect = Rect.new(0, 0, 100, 12)
      view.render(screen, rect)
      pane = view.@preview
      source = pane.@line_at
      layouts = pane.@wrap_cache.dup
      layouts.should_not be_empty

      view.render(screen, rect)
      view.preview_copy_all.should contain("payload")
      pane.@line_at.should eq(source)
      layouts.values.any? { |layout| !layout.@starts.nil? }.should be_true
      layouts.each do |line, layout|
        if starts = layout.@starts
          pane.@wrap_cache[line].@starts.should be(starts)
        end
      end

      y = (0...12).find { |row| backend.row(row).includes?("payload") }.not_nil!
      x = backend.row(y).index("payload").not_nil! + 1
      view.preview_click(rect, x, y)
      view.render(screen, rect)
      view.preview_select_word(rect, x, y).should be_true
      view.preview_copy_text.should eq("payload")

      view.toggle_edit
      view.replace_editor("PUT /edited HTTP/1.1\nHost: acme.test\n\nreplacement")
      view.toggle_edit
      view.preview_copy_all.should contain("replacement")
      view.preview_copy_all.should_not contain("payload")
      pane.@line_at.should_not eq(source)
    end
  ensure
    Gori::Settings.wrap_lines = previous_wrap unless previous_wrap.nil?
  end

  it "refreshes on selection and theme changes and releases a removed hold" do
    old_theme = Theme.active_name
    tmp_interceptor do |ic|
      view = three_holds(ic)
      screen = Screen.new(MemoryBackend.new(100, 12))
      rect = Rect.new(0, 0, 100, 12)
      view.render(screen, rect)
      view.preview_copy_all.should contain("GET /one")
      source = view.@preview.@line_at
      Theme.apply(old_theme == "goriday" ? "goridark" : "goriday")
      view.render(screen, rect)
      view.@preview.@line_at.should_not eq(source)
      view.preview_copy_all.should contain("GET /one")

      view.move(1)
      view.preview_copy_all.should contain("GET /two")
      view.render(screen, Rect.new(0, 0, 80, 12))
      view.preview_copy_all.should contain("GET /two")
      ic.forward_all
      view.reload(ic)
      view.@preview.@size.should eq(0)
      view.preview_copy_all.should eq("")
    end
  ensure
    Theme.apply(old_theme) if old_theme
  end
end
