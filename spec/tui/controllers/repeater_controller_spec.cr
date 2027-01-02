require "../../support/tui_contract"
require "file_utils"
require "../../support/fake_context"
require "../../support/sse_origin"
require "../../support/tui_probes"
require "../../support/demo_descriptor"
require "base64"

include Gori::Tui

# RepeaterController — `^X` is the hex of the pane that has focus (#1295). The request pane
# hex-edits; the response pane toggles the hex dump, the same toggle Display…'s `Z x` runs
# there, so the one chord answers both panes and both routes refuse a transcript alike.

private def with_repeater_controller(seed : Proc(Gori::Store, Nil)? = nil, &)
  TuiContract.with_session("repeater") do |session|
    seed.try &.call(session.store) # rows the controller's constructor reads back, as a reopen does
    host = FakeHost.new(session)
    yield RepeaterController.new(host), host
  end
end

private HTTP_REQ = "GET / HTTP/1.1\r\nHost: h.test\r\n\r\n"
private WS_REQ   = "GET /ws HTTP/1.1\r\nHost: ws.test\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
                   "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"

describe "RepeaterController ^X (#1295)" do
  it "resolves ^X to the pane-aware hex verb in both panes" do
    reg = Gori::Verbs.registry
    km = Gori::Verb::Keymap.build(reg)
    ctx = FakeExecContext.new
    ctx.current_tab = :repeater
    {:request, :response}.each do |sec|
      ctx.focused_section = sec
      km.resolve(Gori::Verb::Chord.new("x", ctrl: true), Gori::Verb::Scope::Repeater, reg, ctx)
        .should eq("repeater.toggle-hex"), sec.to_s
    end
  end

  it "hex-edits the request in the request pane and dumps the response in the response pane" do
    with_repeater_controller do |ctl, _|
      ctl.repeater_from_request("https://h.test", HTTP_REQ, false, nil)
      v = ctl.current_view.not_nil!
      v.focus.should eq(:request)
      ctl.repeater_toggle_hex
      v.request_hex?.should be_true
      v.resp_hex?.should be_false
      ctl.repeater_toggle_hex # off again

      v.focus_pane(:response)
      ctl.repeater_toggle_hex
      v.resp_hex?.should be_true
      v.request_hex?.should be_false
      # …and `Z x` there is the same toggle.
      ctl.repeater_toggle_resp_hex
      v.resp_hex?.should be_false
    end
  end

  it "refuses the dump on a transcript from either route" do
    with_repeater_controller do |ctl, host|
      ctl.repeater_from_request("https://ws.test", WS_REQ, false, nil)
      v = ctl.current_view.not_nil!
      v.ws_mode?.should be_true
      v.focus_pane(:response)
      ctl.repeater_toggle_hex
      ctl.repeater_toggle_resp_hex
      v.resp_hex?.should be_false
      host.statuses.last(2).each(&.should(contain("no hex dump for a WebSocket transcript")))
    end
  end
end

# #1426: the auto-CL resync on the way out of hex is named in the toast, from `^X` and from
# `esc` alike — the resync redraws one digit, and a mismatch built in hex is corrected by it.
describe "RepeaterController leaving request hex (#1426)" do
  bodied = "POST /b HTTP/1.1\r\nHost: h.test\r\nContent-Length: 4\r\n\r\nABCD"
  grow = ->(v : RepeaterView) do
    8.times { v.hex_key(hex_ev(Termisu::Input::Key::Down)) } # ↓ clamps at the append slot
    v.hex_key(hex_ev('4'))
    v.hex_key(hex_ev('5'))
  end

  it "names the resynced Content-Length on ^X" do
    with_repeater_controller do |ctl, host|
      ctl.repeater_from_request("https://h.test", bodied, false, nil)
      v = ctl.current_view.not_nil!
      ctl.repeater_toggle_hex
      grow.call(v)
      ctl.repeater_toggle_hex
      host.statuses.last.should contain("hex edit: off — Content-Length 4 → 5")
    end
  end

  it "names it on esc, the exit that used to say nothing" do
    with_repeater_controller do |ctl, host|
      ctl.repeater_from_request("https://h.test", bodied, false, nil)
      v = ctl.current_view.not_nil!
      ctl.repeater_toggle_hex
      grow.call(v)
      n = host.statuses.size
      ctl.handle_body_key(Termisu::Event::Key.new(Termisu::Input::Key::Escape, Termisu::Input::Modifier::None))
      v.request_hex?.should be_false
      host.statuses.size.should eq(n + 1)
      host.statuses.last.should contain("Content-Length 4 → 5")
    end
  end

  it "keeps the plain toast for an exit that left the length alone" do
    with_repeater_controller do |ctl, host|
      ctl.repeater_from_request("https://h.test", bodied, false, nil)
      ctl.repeater_toggle_hex
      ctl.repeater_toggle_hex
      host.statuses.last.should eq("hex edit: off")
    end
  end
end

# #1421: a pane the last frame did not draw takes no keystrokes. On a body too short for even
# the TARGET card there is no pane to move focus to, so the controller swallows the keys.
describe "RepeaterController on a body too short for its panes (#1421)" do
  it "does not type into a request editor the frame did not draw" do
    with_repeater_controller do |ctl, _|
      ctl.repeater_from_request("https://h.test", HTTP_REQ, false, nil)
      v = ctl.current_view.not_nil!
      v.focus.should eq(:request)
      v.enter_request_insert!
      v.render(Screen.new(MemoryBackend.new(100, 1)), Rect.new(0, 0, 100, 1))
      before = v.request_text
      "ZZZ".each_char { |c| ctl.handle_body_key(Termisu::Event::Key.new(Termisu::Input::Key::UpperZ, char: c)) }
      v.request_text.should eq(before)
      ctl.accepts_bulk_paste?.should be_false # a paste replays key by key, into the gate
    end
  end

  it "leaves TARGET's INS behind when ↑ takes focus to the strip" do
    with_repeater_controller do |ctl, host|
      ctl.repeater_from_request("https://h.test", HTTP_REQ, false, nil)
      v = ctl.current_view.not_nil!
      v.focus_pane(:target)
      v.enter_target_insert!
      ctl.handle_body_key(Termisu::Event::Key.new(Termisu::Input::Key::Up))
      host.focus_requests.should_not be_empty
      v.target_insert?.should be_false
    end
  end

  it "still lets READ keys out of a pane the frame did not draw" do
    with_repeater_controller do |ctl, host|
      ctl.repeater_from_request("https://h.test", HTTP_REQ, false, nil)
      v = ctl.current_view.not_nil!
      v.focus_pane(:target)
      v.render(Screen.new(MemoryBackend.new(100, 1)), Rect.new(0, 0, 100, 1))
      ctl.handle_body_key(Termisu::Event::Key.new(Termisu::Input::Key::Up))
      host.focus_requests.should_not be_empty # ↑ left for the strip, not swallowed
    end
  end
end

# A response of numbered body lines, applied, focused and drawn once — the draw is what
# publishes the pane height every caret-following path reads.
private def jump_view(ctl : RepeaterController, body : String, rect : Rect) : RepeaterView
  ctl.repeater_from_request("https://h.test", HTTP_REQ, false, nil)
  v = ctl.current_view.not_nil!
  v.focus_pane(:response)
  hdr = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\n"
  v.apply(Gori::Repeater::Result.new(hdr.to_slice, body.to_slice, nil, 1000_i64))
  v.render(Screen.new(MemoryBackend.new(rect.w, rect.h)), rect)
  v
end

private def numbered_body(n : Int32) : String
  (1..n).map { |i| "L%03d" % i }.join("\n")
end

private def mod_key(key : Termisu::Input::Key, *, shift : Bool = false, alt : Bool = false) : Termisu::Event::Key
  mods = alt ? Termisu::Input::Modifier::Alt : Termisu::Input::Modifier::Ctrl
  mods |= Termisu::Input::Modifier::Shift if shift
  Termisu::Event::Key.new(key, mods, nil)
end

private def drawn(v : RepeaterView, rect : Rect) : MemoryBackend
  b = MemoryBackend.new(rect.w, rect.h)
  v.render(Screen.new(b), rect)
  b
end

# ⌃Home/⌃End and ⌃PgUp/⌃PgDn on the response's text used to defer with every other modified
# chord and reach `body_scroll`, which moved the viewport alone: ⌃End drew the last line at
# the TOP with blanks below, and the next ↓ — stepping from the caret still on line 1 —
# snapped back to line 2 (#1425). Driven through `handle_body_key`, the route the key takes.
describe "RepeaterController ⌃Home/⌃End on the response (#1425)" do
  it "takes the caret to the last line with that line on the pane's bottom row" do
    with_repeater_controller do |ctl, _|
      rect = Rect.new(0, 0, 80, 20)
      v = jump_view(ctl, numbered_body(60), rect)
      size, line_at = v.resp_line_source
      last = size - 1

      ctl.handle_body_key(mod_key(Termisu::Input::Key::End)).should be_true
      v.resp_cursor.cy.should eq(last)
      v.resp_cursor.cx.should eq(line_at.call(last).size) # the buffer's end, as in the request editor

      b = drawn(v, rect)
      y = (0...rect.h).find { |r| b.row(r).includes?("L060") }.not_nil!
      b.row(y + 1).should contain("╰") # the pane's bottom row, not the top with blanks below
      b.row(y - 1).should contain("L059")

      v.resp_move(1, 0) # the next arrow stays at the end instead of snapping to line 2
      v.resp_cursor.cy.should eq(last)
    end
  end

  it "takes the caret to the first line's start, and ⌥ is the same key" do
    with_repeater_controller do |ctl, _|
      rect = Rect.new(0, 0, 80, 20)
      v = jump_view(ctl, numbered_body(60), rect)
      v.resp_move(40, 0) # caret mid-body, the view scrolled after it
      drawn(v, rect).contains?("HTTP/1.1 200 OK").should be_false
      ctl.handle_body_key(mod_key(Termisu::Input::Key::Home, alt: true)).should be_true
      v.resp_cursor.cy.should eq(0)
      v.resp_cursor.cx.should eq(0)
      drawn(v, rect).contains?("HTTP/1.1 200 OK").should be_true # and the view came back up
    end
  end

  it "lands on the last visual row of a wrapped last line" do
    with_repeater_controller do |ctl, _|
      rect = Rect.new(0, 0, 80, 20)
      v = jump_view(ctl, "#{numbered_body(40)}\nHEAD#{"." * 200}TAIL", rect)
      ctl.handle_body_key(mod_key(Termisu::Input::Key::End)).should be_true
      b = drawn(v, rect)
      y = (0...rect.h).find { |r| b.row(r).includes?("TAIL") }.not_nil!
      b.row(y + 1).should contain("╰")
    end
  end

  # ⇧ extends, as ⇧Home/⇧End and ⇧PgDn do: the selection the operator built survives.
  it "extends the selection under ⇧" do
    with_repeater_controller do |ctl, _|
      rect = Rect.new(0, 0, 80, 20)
      v = jump_view(ctl, numbered_body(60), rect)
      v.resp_move(5, 0)
      v.resp_move(1, 0, selecting: true)
      ctl.handle_body_key(mod_key(Termisu::Input::Key::End, shift: true)).should be_true
      v.resp_cursor.selection?.should be_true
      v.resp_copy_text.should end_with("L060")
      ctl.handle_body_key(mod_key(Termisu::Input::Key::PageUp, shift: true)).should be_true
      v.resp_cursor.selection?.should be_true

      ctl.handle_body_key(mod_key(Termisu::Input::Key::Home)).should be_true
      v.resp_cursor.selection?.should be_false # unshifted, a jump drops it
    end
  end

  it "pages the caret by the pane's own page, as the bare key does" do
    with_repeater_controller do |ctl, _|
      rect = Rect.new(0, 0, 80, 20)
      v = jump_view(ctl, numbered_body(60), rect)
      ctl.handle_body_key(mod_key(Termisu::Input::Key::PageDown)).should be_true
      v.resp_cursor.cy.should eq(v.resp_page_rows)
    end
  end

  # The hex dump has no caret: the modified key is not claimed, and the shell's ±JUMP_ROWS
  # reaches `body_scroll`, which jumps the dump.
  it "leaves the hex dump to the shell's buffer jump" do
    with_repeater_controller do |ctl, _|
      rect = Rect.new(0, 0, 80, 20)
      v = jump_view(ctl, numbered_body(60), rect)
      v.toggle_resp_hex
      ctl.handle_body_key(mod_key(Termisu::Input::Key::End)).should be_false
      v.at_top?.should be_true
      ctl.body_scroll(Runner::JUMP_ROWS).should be_true
      v.at_top?.should be_false
    end
  end
end

describe "RepeaterController marked sub-tabs as one group" do
  # A capture with no token of its own goes out the same under a draft's rules.
  it "groups a captured tab that holds no token with a draft" do
    with_repeater_controller do |_, host|
      req = "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n".to_slice
      host.session.store.insert_repeater("http://127.0.0.1:1/", req, false, true, 1_i64, 0) # captured
      host.session.store.insert_repeater("http://127.0.0.1:1/", req, false, true, nil, 1)   # draft
      ctl = RepeaterController.new(host)
      ctl.toggle_subtab_mark(0)
      ctl.toggle_subtab_mark(1)

      ctl.repeater_send
      host.send_cards.last.rows.each(&.blocker.should(be_nil))
    end
  end

  # The plan takes ONE tab's provenance (`evidence:` + literal set), so a captured tab marked
  # beside a hand-written draft was sent under the other's rules — its capture `$BIND`-expanded,
  # or the draft's tokens sent literally. A mixed group is refused instead.
  it "refuses a group that mixes a captured tab holding a token with a draft" do
    with_repeater_controller do |_, host|
      req = "GET /?a=$BIND.X HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n".to_slice
      host.session.store.insert_repeater("http://127.0.0.1:1/", req, false, true, 1_i64, 0) # captured
      host.session.store.insert_repeater("http://127.0.0.1:1/", req, false, true, nil, 1)   # draft
      ctl = RepeaterController.new(host)                                                    # the constructor loads the rows just inserted
      ctl.toggle_subtab_mark(0)
      ctl.toggle_subtab_mark(1)

      ctl.repeater_send
      separately, *rest = host.send_cards.last.rows
      separately.blocker.should be_nil
      rest.each(&.blocker.should(eq("the sub-tabs differ in source (captured or typed)")))
    end
  end

  # Two captures carry different `$words` of their own (GraphQL variables); both are captured,
  # so they go together, sent under the union of their literal sets.
  it "groups two captured tabs whose own $tokens differ" do
    with_env_syntax(Gori::Env::Syntax::Bare) do
      with_repeater_controller do |_, host|
        a = %({"query":"mutation($id: ID!){a(id:$id)}"})
        b = %({"query":"mutation($cart: ID!){b(id:$cart)}"})
        [a, b].each_with_index do |body, i|
          req = "POST /graphql HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: #{body.bytesize}\r\n\r\n#{body}".to_slice
          host.session.store.insert_repeater("http://127.0.0.1:1/", req, false, true, 1_i64 + i, i)
        end
        ctl = RepeaterController.new(host)
        ctl.toggle_subtab_mark(0)
        ctl.toggle_subtab_mark(1)

        ctl.repeater_send
        host.send_cards.last.rows.each(&.blocker.should(be_nil))
      end
    end
  end

  # The timing prompt draws the request lines through regexes that raise on invalid UTF-8, and
  # they are cut from raw request bytes: a 0xff kept as-is (P7) made it raise on every frame.
  it "scrubs a request line that is not valid UTF-8 for the timing prompt" do
    with_repeater_controller do |_, host|
      2.times do |i|
        io = IO::Memory.new
        io << "GET /?q=" << i
        io.write_byte(0xff_u8)
        io << " HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
        host.session.store.insert_repeater("http://127.0.0.1/", io.to_slice, false, true, nil, i)
      end
      ctl = RepeaterController.new(host)
      ctl.toggle_subtab_mark(0)
      ctl.toggle_subtab_mark(1)
      host.send_mode = RepeaterSendCard::Mode::Timing
      ctl.repeater_send
      subject = host.timing_subjects.last
      subject.valid_encoding?.should be_true
      subject.should contain("GET /?q=0")
      subject.should contain("GET /?q=1")
    end
  end
end

# ^Y's second press saves and says "chain saved" — but only over a committed save: a refused
# one has already said "NOT saved", and painting success over it hid the lost write.
describe "RepeaterController#repeater_focus_chain_pane" do
  it "does not claim the chain saved when the store refused the write" do
    with_repeater_controller do |_, host|
      host.session.store.insert_repeater("https://a.test/", "§v§ HTTP/1.1\nHost: a.test\n\n".to_slice, false, true, nil, 0)
      ctl = RepeaterController.new(host)
      view = ctl.current_view.not_nil!
      view.focus_pane(:request)
      ctl.repeater_focus_chain_pane # in a marker → opens the pane
      view.chain_pane_active?.should be_true
      "md5".each_char { |c| view.handle_chain_pane_key(Termisu::Event::Key.new(Termisu::Input::Key::LowerA, char: c)) }
      host.session.store.@db.exec("CREATE TRIGGER block_rep_update BEFORE UPDATE ON repeaters " \
                                  "BEGIN SELECT RAISE(ABORT, 'blocked'); END")

      ctl.repeater_focus_chain_pane

      host.statuses.last.should contain("NOT saved")
    end
  end
end

# Esc on the converter list Tab opened closes the list; only the next esc discards the chain.
describe "RepeaterController esc in the CHAIN pane" do
  it "closes an open converter list before it discards the chain" do
    with_repeater_controller do |_, host|
      host.session.store.insert_repeater("https://a.test/", "§v§ HTTP/1.1\nHost: a.test\n\n".to_slice, false, true, nil, 0)
      ctl = RepeaterController.new(host)
      view = ctl.current_view.not_nil!
      view.focus_pane(:request)
      ctl.repeater_focus_chain_pane
      "md5".each_char { |c| view.handle_chain_pane_key(Termisu::Event::Key.new(Termisu::Input::Key::LowerA, char: c)) }
      tab = Termisu::Event::Key.new(Termisu::Input::Key::Tab)
      2.times { ctl.handle_editor_tab(tab) }
      esc = Termisu::Event::Key.new(Termisu::Input::Key::Escape)
      ctl.handle_body_key(esc)
      view.chain_pane_active?.should be_true
      view.@chain_pane.value.should eq("md5 > ")
      ctl.handle_body_key(esc)
      view.chain_pane_active?.should be_false
    end
  end
end

# #1631: a send to an event stream follows it live, and Stop keeps what arrived.
describe "RepeaterController on an event stream" do
  it "shows events while the stream is open and keeps them on Stop" do
    with_repeater_controller do |ctl, host|
      port = start_sse_origin(every: 20.milliseconds)
      ctl.repeater_from_request("http://127.0.0.1:#{port}", "GET /events HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", false, nil)
      v = ctl.current_view.not_nil!
      v.pretty = true
      host.active_tab = :repeater
      ctl.repeater_send
      v.inflight?.should be_true
      ctl.stoppable?.should be_true
      events = -> { resp_lines(v).count(&.starts_with?("▸ event")) }
      deadline = Time.instant + 10.seconds
      until events.call >= 3 || Time.instant > deadline
        sleep 20.milliseconds
        ctl.drain_results
      end
      events.call.should be >= 3
      v.inflight?.should be_true # still open: these came from the live sink
      host.statuses.should contain("event stream open · space → s stops it and keeps the events")

      ctl.repeater_stop
      until !v.inflight? || Time.instant > deadline
        sleep 20.milliseconds
      end
      ctl.drain_results.should be_true
      v.live.should be_nil
      events.call.should be >= 3
      host.statuses.last.should contain("(stopped)")
    end
  end

  # A Stop before any head arrived closes the socket, which the engine reports as a read
  # failure: it drew a red "repeater error … Closed stream" for the operator's own key (W#7).
  it "reports a stop before any response as stopped, not as a transport error" do
    with_repeater_controller do |ctl, host|
      silent = TCPServer.new("127.0.0.1", 0) # accepts, never answers
      held = [] of TCPSocket
      spawn do
        while c = silent.accept?
          held << c
        end
      end
      begin
        ctl.repeater_from_request("http://127.0.0.1:#{silent.local_address.port}", HTTP_REQ, false, nil)
        v = ctl.current_view.not_nil!
        host.active_tab = :repeater
        ctl.repeater_send
        sleep 100.milliseconds
        ctl.repeater_stop
        deadline = Time.instant + 10.seconds
        until !v.inflight? || Time.instant > deadline
          sleep 20.milliseconds
        end
        ctl.drain_results.should be_true
        v.result_stopped?.should be_true
        host.statuses.last.should start_with("stopped after")
        host.statuses.last.should_not contain("repeater error")
        resp_lines(v).first.should contain("stopped before any response")
      ensure
        silent.close
        held.each { |c| c.close rescue nil }
      end
    end
  end

  it "does not render the stream while another tab is on screen, and catches up on return" do
    with_repeater_controller do |ctl, host|
      port = start_sse_origin(every: 20.milliseconds)
      ctl.repeater_from_request("http://127.0.0.1:#{port}", "GET /events HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", false, nil)
      v = ctl.current_view.not_nil!
      v.pretty = true
      host.active_tab = :history
      ctl.repeater_send
      live = v.live.not_nil!
      deadline = Time.instant + 10.seconds
      until live.size > 0 || Time.instant > deadline
        sleep 20.milliseconds
        ctl.drain_results
      end
      live.size.should be > 0
      v.live_renders.should eq(0) # the stream grew, but History was on screen
      host.active_tab = :repeater
      ctl.drain_results.should be_true
      v.live_renders.should eq(1)
      ctl.repeater_stop
    end
  end

  it "stops the stream of a sub-tab it closes, and every stream on a project exit" do
    with_repeater_controller do |ctl, _|
      port = start_sse_origin(every: 20.milliseconds)
      req = "GET /events HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
      ctl.repeater_from_request("http://127.0.0.1:#{port}", req, false, nil)
      closing = ctl.current_view.not_nil!
      ctl.repeater_send
      live = closing.live.not_nil!
      ctl.request_close
      live.stopped?.should be_true

      ctl.repeater_from_request("http://127.0.0.1:#{port}", req, false, nil)
      left = ctl.current_view.not_nil!
      ctl.repeater_send
      other = left.live.not_nil!
      ctl.stop_all
      other.stopped?.should be_true
    end
  end

  it "offers Stop only while a send is in flight" do
    reg = Gori::Verbs.registry
    ctx = FakeExecContext.new
    ctx.current_tab = :repeater
    reg["repeater.stop"].available?(ctx).should be_false
    ctx.repeater_stoppable = true
    reg["repeater.stop"].available?(ctx).should be_true
  end

  it "has nothing to stop when no send is in flight" do
    with_repeater_controller do |ctl, host|
      ctl.repeater_from_request("https://h.test", HTTP_REQ, false, nil)
      ctl.repeater_stop
      host.statuses.last.should contain("nothing to stop")
    end
  end
end

# A duplicate's "<name> copy" chip and copied response lived only on screen: `insert_repeater`
# takes neither, so `repeater list`/MCP read `Untitled`/`unsent` and a restart lost both.
describe "RepeaterController duplicate persistence" do
  it "restores the copy's partial body or failure even without a successful response" do
    [false, true].each do |partial|
      head = partial ? "HTTP/1.1 200 OK\r\nContent-Length: 50\r\n\r\n".to_slice : Bytes.empty
      body = partial ? "hello".to_slice : nil
      seed = ->(store : Gori::Store) do
        id = store.insert_repeater("http://h.test/", HTTP_REQ.to_slice, false, true, nil, 0)
        store.update_repeater_response(id, head, body, "timed out", 30_i64, request_sha256: "abc", incomplete: partial)
        nil
      end
      with_repeater_controller(seed) do |ctl, host|
        ctl.repeater_duplicate
        id = ctl.db_id_at(ctl.current_idx).not_nil!
        reopened = RepeaterController.new(host)
        reopened.jump_subtab((0...reopened.subtab_count).find! { |idx| reopened.db_id_at(idx) == id })
        result = reopened.current_view.not_nil!.sent_result.not_nil!
        result.error.should eq("timed out")
        result.body.should eq(body)
        result.incomplete?.should eq(partial)
        host.session.store.get_repeater_full(id).not_nil!.response_request_sha256.should eq("abc")
      end
    end
  end

  it "does not pair a copied failure with an older successful response's request digest" do
    seed = ->(store : Gori::Store) do
      id = store.insert_repeater("http://h.test/", HTTP_REQ.to_slice, false, true, nil, 0)
      store.update_repeater_response(id, "HTTP/1.1 200 OK\r\n\r\n".to_slice, "ok".to_slice, nil, 30_i64, request_sha256: "old")
      nil
    end
    with_repeater_controller(seed) do |ctl, host|
      original = ctl.db_id_at(ctl.current_idx).not_nil!
      ctl.current_view.not_nil!.apply(Gori::Repeater::Result.new(Bytes.empty, nil, nil, 30_i64, "timed out"), remember: false)
      ctl.repeater_duplicate
      copy = host.session.store.get_repeater_full(ctl.db_id_at(ctl.current_idx).not_nil!).not_nil!
      copy.response_error.should eq("timed out")
      copy.response_request_sha256.should be_nil
      host.session.store.get_repeater_full(original).not_nil!.response_body.should eq("ok".to_slice)
    end
  end

  it "saves the clone's name and response on its own row" do
    seed = ->(store : Gori::Store) do
      id = store.insert_repeater("http://h.test/", HTTP_REQ.to_slice, false, true, nil, 0)
      store.set_repeater_name(id, "orders")
      store.update_repeater_response(id, "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n".to_slice, "ok".to_slice, nil, 1500_i64,
        request_sha256: "abc")
      nil
    end
    with_repeater_controller(seed) do |ctl, host|
      ctl.repeater_duplicate
      store = host.session.store
      clone = store.repeaters.max_by(&.id)
      clone.name.should eq("orders copy")
      full = store.get_repeater_full(clone.id).not_nil!
      String.new(full.response_head.not_nil!).should start_with("HTTP/1.1 200 OK")
      full.response_request_sha256.should eq("abc") # still paired with what the source sent
    end
  end
end

describe "RepeaterController#reconcile chip labels (#1807)" do
  it "picks up a name and tags another process wrote, on new and already-open tabs" do
    seed = ->(store : Gori::Store) do
      id = store.insert_repeater("http://h.test/", HTTP_REQ.to_slice, false, true, nil, 0)
      store.set_repeater_name(id, "NAME-A")
      store.set_repeater_tags(id, "TAG-A")
      nil
    end
    with_repeater_controller(seed) do |ctl, host|
      store = host.session.store
      first = store.repeaters_meta.first.id
      store.set_repeater_name(first, "RENAMED-B")
      store.set_repeater_tags(first, "TAG-B")
      later = store.insert_repeater("http://h.test/", HTTP_REQ.to_slice, false, true, nil, 1)
      store.set_repeater_name(later, "LATER")
      ctl.current_view.not_nil!.replace_request(HTTP_REQ) # dirty = locked; the label still lands
      ctl.reconcile

      ctl.current_view.not_nil!.label.should eq("RENAMED-B")
      ctl.current_view.not_nil!.tags.should eq(["TAG-B"])
      ctl.jump_subtab(1)
      ctl.current_view.not_nil!.label.should eq("LATER")
    end
  end
end

describe "RepeaterController#reconcile request side" do
  # An unchanged row is answered from a per-tab memo on every tick; a peer's edit, even one
  # that keeps the request's length, still lands on the next one.
  it "skips an unchanged row and still applies a peer's request edit" do
    seed = ->(store : Gori::Store) do
      store.insert_repeater("http://h.test/", "GET /aaa HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice, false, true, nil, 0)
      nil
    end
    with_repeater_controller(seed) do |ctl, host|
      store = host.session.store
      id = store.repeaters_meta.first.id
      3.times { ctl.reconcile }
      ctl.current_view.not_nil!.request_text.should contain("/aaa")
      store.update_repeater(id, "http://h.test/", "GET /bbb HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice, false, true)
      ctl.reconcile
      ctl.current_view.not_nil!.request_text.should contain("/bbb")
      store.update_repeater(id, "http://h2.test/", "GET /bbb HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice, false, true)
      ctl.reconcile
      ctl.current_view.not_nil!.target.should eq("http://h2.test/")
    end
  end
end

describe "RepeaterController#restore_send (#1808)" do
  it "saves the restored request and its response on the row" do
    seed = ->(store : Gori::Store) do
      store.insert_repeater("http://h.test/", HTTP_REQ.to_slice, false, true, nil, 0)
      nil
    end
    with_repeater_controller(seed) do |ctl, host|
      view = ctl.current_view.not_nil!
      {"/old", "/new"}.each_with_index do |path, i|
        view.replace_request("GET #{path} HTTP/1.1\r\nHost: h.test\r\n\r\n")
        view.sent_request = {view.target, view.request_text, false, true, nil, false}
        view.apply(Gori::Repeater::Result.new("HTTP/1.1 #{200 + i} X\r\n\r\n".to_slice, nil, nil, 1_i64))
      end
      ctl.restore_send(view, view.send_history[0])
      row = host.session.store.repeaters.first
      String.new(row.request).should start_with("GET /old ")
      String.new(row.response_head.not_nil!).should start_with("HTTP/1.1 200")
      view.dirty?.should be_false
    end
  end
end

describe "RepeaterController with no request open" do
  it "defers space to the menu and swallows every other key" do
    with_repeater_controller do |ctl|
      ctl.current_view.should be_nil
      ctl.handle_body_key(Termisu::Event::Key.new(Termisu::Input::Key::Space)).should be_false
      # A letter must not fall through to Global (`c` stops capture, `i` holds traffic).
      ctl.handle_body_key(Termisu::Event::Key.new(Termisu::Input::Key::LowerC, char: 'c')).should be_true
      ctl.handle_body_key(Termisu::Event::Key.new(Termisu::Input::Key::LowerI, char: 'i')).should be_true
    end
  end
end

# "auto-marked 2 positions" said what happened and not what a marker is for in the Repeater.
describe "RepeaterController auto-mark" do
  it "names the key that puts a chain on a marker" do
    with_repeater_controller do |ctl, host|
      ctl.repeater_from_request("https://h.test", "GET /?a=1&b=2 HTTP/1.1\r\nHost: h.test\r\n\r\n", false, nil)
      ctl.repeater_auto_mark
      host.statuses.last.should eq("auto-marked 2 positions · ^Q encodes one on send")
    end
  end

  it "names no key when nothing was marked" do
    with_repeater_controller do |ctl, host|
      ctl.repeater_from_request("https://h.test", HTTP_REQ, false, nil)
      ctl.repeater_auto_mark
      host.statuses.last.should_not contain("encodes")
    end
  end
end

# The send toast names who cut a response short (W#6): gori's own limits are not the origin's.
describe "RepeaterController.cut_note" do
  head = "HTTP/1.1 200 OK\r\nContent-Length: 99999999\r\n\r\n".to_slice
  result = ->(body : Bytes, bounded : String?, timed_out : Bool) do
    Gori::Repeater::Result.new(head, body, nil, 1_i64, nil, true, delivered: true, timed_out: timed_out, bounded: bounded)
  end

  it "keeps (stopped) for a stop someone chose" do
    RepeaterController.cut_note(result.call(Bytes.new(3), nil, false), true).should eq(" (stopped)")
    RepeaterController.cut_note(result.call(Bytes.new(3), "cancelled", false), false).should eq(" (stopped)")
  end

  it "names gori's own read budget and capture cap" do
    RepeaterController.cut_note(result.call(Bytes.new(3), "budget", false), false).should contain("gori's read budget")
    cap = Bytes.new(Gori::Proxy::Codec::Body::CAPTURE_READ_MAX)
    RepeaterController.cut_note(result.call(cap, nil, false), false).should contain("8 MiB capture cap")
  end

  it "fits the 80×24 status row with the send line around it" do
    ["budget", "events", "time"].each do |b|
      line = "✓ sent → 200 in 9.0s#{RepeaterController.cut_note(result.call(Bytes.new(3), b, false), false)}"
      Screen.display_width(line).should be <= 59
    end
    {false, true}.each do |t|
      line = "✓ sent → 200 in 9.0s#{RepeaterController.cut_note(result.call(Bytes.new(3), nil, t), false)}"
      Screen.display_width(line).should be <= 59
    end
  end

  it "is empty for a whole response" do
    whole = Gori::Repeater::Result.new(head, Bytes.new(3), nil, 1_i64, nil, false, delivered: true)
    RepeaterController.cut_note(whole, false).should eq("")
  end
end

# loop.md #5: Send flow to… → Repeater from the Intercept queue. The tab is session-only: a
# reopened row reads provenance off `flow_id`, and a held request has none, so persisting it would
# bring the evidence tab back as a draft (live `§`, every `$` resolved).
describe "RepeaterController#repeater_held" do
  it "opens a session-only evidence tab on the held text" do
    with_repeater_controller do |ctl, host|
      held = "GET /h HTTP/1.1\r\nHost: h.test\r\n\r\n"
      ctl.repeater_held("http://h.test", held + "edited", held, false, true)
      v = ctl.current_view.not_nil!
      v.request_text.should eq(held + "edited")
      v.evidence?.should be_true
      ctl.current_session_db_id.should be_nil
      host.session.store.repeaters.should be_empty
    end
  end
end

# ⌃Home/⌃End (⌥ on macOS) in READ on the REQUEST went to the LINE's edge: the READ arm called
# `edit_home`/`edit_end` whatever the modifier, while the same chord in INS jumped the buffer,
# and ⇧⌃End selected only to the line's end. Driven through `handle_body_key`, the key's route.
describe "RepeaterController ⌃Home/⌃End on the READ request" do
  it "jumps the buffer and extends the READ selection to its end, ⌥ alike" do
    {false, true}.each do |alt|
      with_repeater_controller do |ctl, _|
        ctl.repeater_from_request("https://h.test", HTTP_REQ, false, nil)
        v = ctl.current_view.not_nil!
        v.request_insert?.should be_false
        ctl.handle_body_key(Termisu::Event::Key.new(Termisu::Input::Key::Down)).should be_true
        2.times { ctl.handle_body_key(Termisu::Event::Key.new(Termisu::Input::Key::Right)) }
        ctl.handle_body_key(mod_key(Termisu::Input::Key::End, shift: true, alt: alt)).should be_true
        v.request_copy_text.should start_with("st: h.test\n") # past the line, to the buffer's end

        ctl.handle_body_key(mod_key(Termisu::Input::Key::Home, alt: alt)).should be_true
        v.pane_selection?.should be_false
        ctl.handle_body_key(Termisu::Event::Key.new(Termisu::Input::Key::End, Termisu::Input::Modifier::Shift))
        v.request_copy_text.should eq("GET / HTTP/1.1") # the caret sat on the buffer's first cell
      end
    end
  end
end

# `Chrome.fit_hints` keeps the first segment and drops the rest right to left before the
# `space cmds` tail, so an 80-column row keeps about two tokens. With `send` after SNI or
# diff/hex/pretty, TARGET and RESPONSE kept the toggles and lost the key the tab is for.
describe "RepeaterController footer on an 80-column row" do
  it "keeps ^R send on every pane of an HTTP tab" do
    with_repeater_controller do |ctl, _|
      ctl.repeater_from_request("https://h.test", HTTP_REQ, false, nil)
      v = ctl.current_view.not_nil!
      {:target => "TARGET · READ", :request => "REQUEST · READ", :response => "RESPONSE"}.each do |pane, focus|
        v.focus_pane(pane)
        row = Chrome.status_row(ctl.shortcut_hints, focus)
        row.should match(/(?:Ctrl\+R|\^R):Send/), "#{pane}: #{row}"
        row.should contain("Esc:Strip"), "#{pane}: #{row}"
      end
    end
  end

  it "keeps ^R send on a WebSocket transcript" do
    with_repeater_controller do |ctl, _|
      ctl.repeater_from_request("https://ws.test", WS_REQ, false, nil)
      v = ctl.current_view.not_nil!
      v.focus_pane(:response)
      Chrome.status_row(ctl.shortcut_hints, "RESPONSE").should match(/(?:Ctrl\+R|\^R):Send/)
    end
  end
end

# The gRPC FIELDS footer names two palette-only verbs by their routes, and a route already
# spells the verb's title (`^P → Edit gRPC message as JSON`): the word after it read twice.
describe "RepeaterController gRPC FIELDS footer" do
  it "names each palette route once" do
    dir = File.tempname("gori-protos-ctl")
    Dir.mkdir_p(dir)
    File.write(File.join(dir, "demo.desc"), Base64.decode(DEMO_DESC_B64))
    with_repeater_controller do |ctl, host|
      Gori::Protobuf::Schemas.apply(dir) # after Session.open, which applies the project's own
      head = "POST /demo.Users/GetUser HTTP/2\r\nHost: api.test\r\ncontent-type: application/grpc\r\n\r\n"
      msg = Bytes[0x0A, 0x03, 0x62, 0x6F, 0x62] # demo.GetUserRequest{name: "bob"}
      id = host.session.store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "https", host: "api.test", port: 443,
        method: "POST", target: "/demo.Users/GetUser", http_version: "HTTP/2",
        head: head.to_slice, body: Gori::Proxy::H2::Grpc.frame(false, msg),
        source: Gori::FlowSource::Kind::Proxy))
      ctl.repeater_flow(id)
      v = ctl.current_view.not_nil!
      v.focus_pane(:request)
      v.toggle_grpc_fields.should be_true
      hint = ctl.footer_text(menu: ctl.footer_menu)
      hint.should contain("Edit gRPC message as JSON  ")
      hint.should_not contain("JSON JSON")
      hint.should_not contain("field add field")
    end
  ensure
    Gori::Protobuf::Schemas.clear
    FileUtils.rm_rf(dir) if dir
  end
end

# An agent creates a session and sends it in one breath. The open TUI showed the tab as "not
# sent yet", which asked the operator to send the request a second time.
describe "RepeaterController with a peer's answers" do
  it "preserves incomplete previews when restoring a tab and adopting its first answer" do
    with_repeater_controller do |ctl, host|
      store = host.session.store
      head = "HTTP/1.1 200 OK\r\nContent-Length: 50\r\n\r\n".to_slice
      body = "hello".to_slice
      [false, true].each_with_index do |already_open, i|
        id = store.insert_repeater("https://h.test", HTTP_REQ.to_slice, false, true, nil, i)
        ctl.reconcile if already_open
        store.update_repeater_response(id, head, body, nil, 9_i64, request_sha256: nil, incomplete: true).should be_true
        ctl.reconcile
        ctl.jump_subtab((0...ctl.subtab_count).find! { |idx| ctl.db_id_at(idx) == id })
        ctl.current_view.not_nil!.response_wire.should eq({head, body, true})
      end
    end
  end

  it "shows the answer a peer stored, for a new tab and for one that was never sent" do
    with_repeater_controller do |ctl, host|
      store = host.session.store
      answer = ->(id : Int64, body : String) {
        store.update_repeater_response(id, "HTTP/1.1 200 OK\r\n\r\n".to_slice, body.to_slice, nil, 9_i64,
          request_sha256: nil).should be_true
      }
      sent = store.insert_repeater("https://h.test", HTTP_REQ.to_slice, false, true, nil, 0)
      answer.call(sent, "first")
      later = store.insert_repeater("https://h.test", HTTP_REQ.to_slice, false, true, nil, 1)
      ctl.reconcile
      views = [sent, later].map { |id| (0...ctl.subtab_count).find! { |i| ctl.db_id_at(i) == id } }
        .map { |i| ctl.jump_subtab(i); ctl.current_view.not_nil! }
      shown = ->(view : RepeaterView, text : String) {
        be = MemoryBackend.new(120, 20)
        view.render(Screen.new(be), Rect.new(0, 0, 120, 20))
        be.contains?(text)
      }
      shown.call(views[0], "first").should be_true
      views[1].answered?.should be_false

      answer.call(later, "second")
      answer.call(sent, "resent by the peer")
      ctl.reconcile
      shown.call(views[1], "second").should be_true
      shown.call(views[0], "first").should be_true # an answer on screen is never swapped
      shown.call(views[0], "resent by the peer").should be_false

      # The row was rewritten after its answer came, so the pair is not one exchange.
      stale = store.insert_repeater("https://h.test", HTTP_REQ.to_slice, false, true, nil, 2)
      ctl.reconcile
      store.update_repeater_response(stale, "HTTP/1.1 200 OK\r\n\r\n".to_slice, "for another request".to_slice, nil, 9_i64,
        request_sha256: "0" * 64).should be_true
      ctl.reconcile
      ctl.jump_subtab((0...ctl.subtab_count).find! { |i| ctl.db_id_at(i) == stale })
      ctl.current_view.not_nil!.answered?.should be_false
    end
  end

  # An agent rewrote the request of an answered tab and sent it. The tab took the new request and
  # kept the old answer, which reads as one exchange that never happened.
  it "takes the peer's answer with the request the peer rewrote and sent" do
    with_repeater_controller do |ctl, host|
      store = host.session.store
      alice = "GET /orders/101 HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice
      bob = "GET /orders/102 HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice
      id = store.insert_repeater("https://h.test", alice, false, true, nil, 0)
      send = ->(request : Bytes, body : String) {
        store.update_repeater(id, "https://h.test", request, false, true)
        store.update_repeater_response(id, "HTTP/1.1 200 OK\r\n\r\n".to_slice, body.to_slice, nil, body.size.to_i64,
          request_sha256: Gori::Evidence.request_digest(request)).should be_true
      }
      send.call(alice, "alice")
      ctl.reconcile
      view = ctl.current_view.not_nil!
      shown = ->(text : String) {
        be = MemoryBackend.new(120, 20)
        view.render(Screen.new(be), Rect.new(0, 0, 120, 20))
        be.contains?(text)
      }
      shown.call("alice").should be_true
      view.focus_pane(:response)

      # The edit alone leaves the answer, as an edit typed here does.
      store.update_repeater(id, "https://h.test", bob, false, true)
      ctl.reconcile
      view.request_text.should contain("/orders/102")
      shown.call("alice").should be_true

      send.call(bob, "bobby's order")
      ctl.reconcile
      shown.call("bobby's order").should be_true
      shown.call("alice").should be_false
      view.focus.should eq(:response)
      view.sent_request.should be_nil

      # Both in one poll, and a new target with the same request bytes.
      send.call(alice, "alice again")
      ctl.reconcile
      shown.call("alice again").should be_true
      store.update_repeater(id, "https://other.test", alice, false, true)
      ctl.reconcile
      shown.call("alice again").should be_true
      store.update_repeater_response(id, "HTTP/1.1 200 OK\r\n\r\n".to_slice, "the other host".to_slice, nil, 7_i64,
        request_sha256: Gori::Evidence.request_digest(alice)).should be_true
      ctl.reconcile
      shown.call("the other host").should be_true

      # A send from here makes the answer the operator's again.
      view.sent_request = {view.target, view.request_text, false, true, nil, false}
      view.apply(Gori::Repeater::Result.new("HTTP/1.1 200 OK\r\n\r\n".to_slice, "mine".to_slice, nil, 3_i64))
      store.update_repeater_response(id, "HTTP/1.1 200 OK\r\n\r\n".to_slice, "a resend".to_slice, nil, 8_i64,
        request_sha256: Gori::Evidence.request_digest(alice)).should be_true
      ctl.reconcile
      shown.call("mine").should be_true
    end
  end
end

# An edited SAML tab went with the project and nothing said so: no row holds it.
describe "RepeaterController#temporary_sessions" do
  it "counts an edited tab that no row holds, and none that is saved or untouched" do
    with_repeater_controller do |ctl, host|
      body = "SAMLResponse=#{URI.encode_www_form(Base64.strict_encode("<samlp:Response ID=\"a\"/>"))}"
      id = host.session.store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "https", host: "sp.test", port: 443, method: "POST", target: "/acs",
        http_version: "HTTP/1.1",
        head: "POST /acs HTTP/1.1\r\nHost: sp.test\r\nContent-Type: application/x-www-form-urlencoded\r\n" \
              "Content-Length: #{body.bytesize}\r\n\r\n".to_slice,
        body: body.to_slice, source: Gori::FlowSource::Kind::Proxy))
      host.session.store.flush
      ctl.repeater_flow(id)
      view = ctl.current_view.not_nil!
      view.decode_mode?.should be_true
      ctl.temporary_sessions.should be_empty
      ctl.repeater_duplicate # as untouched as its source
      ctl.temporary_sessions.should be_empty

      view.toggle_req_pane.should eq(:decoded)
      "<!--x-->".each_char { |c| view.edit_insert(c) }
      ctl.temporary_sessions.should eq(["SAML"])
      view.toggle_req_pane # the edit moves into the envelope, and is still only here
      ctl.temporary_sessions.should eq(["SAML"])

      ctl.repeater_new
      ctl.current_view.not_nil!.replace_request(HTTP_REQ)
      ctl.temporary_sessions.should eq(["SAML"]) # the plain tab has a row
    end
  end
end

# The tab held its own edits and saved them over a row an agent had rewritten in the meantime,
# and neither side heard of it.
describe "RepeaterController saving over a peer's edit" do
  theirs = "GET /theirs HTTP/1.1\r\nHost: h.test\r\n\r\n"
  mine = "GET /mine HTTP/1.1\r\nHost: h.test\r\n\r\n"
  requests = ->(store : Gori::Store) { store.repeaters_meta.map { |r| {r.id, String.new(r.request)} } }

  it "keeps both: the peer's on its row, this tab's on a new one right after it" do
    with_repeater_controller do |ctl, host|
      store = host.session.store
      ctl.repeater_from_request("https://h.test", HTTP_REQ, false, nil, name: "login")
      ctl.repeater_from_request("https://h.test", HTTP_REQ, false, nil)
      ctl.jump_subtab(0)
      first, second = store.repeaters_meta.map(&.id)
      tab_view = ctl.current_view.not_nil!
      tab_view.replace_request(mine)
      store.update_repeater(first, "https://h.test", theirs.to_slice, false, true).should be_true
      ctl.reconcile
      tab_view.request_text.should eq(mine) # an edited tab is not synced

      ctl.save_all.should be_true
      host.statuses.last.should eq(RepeaterController::KEPT_BOTH)
      tab_view.dirty?.should be_false
      new_id = ctl.current_session_db_id.not_nil!
      requests.call(store).should eq([{first, theirs}, {new_id, mine}, {second, HTTP_REQ}])
      store.get_repeater(new_id).not_nil!.name.should eq("login copy")

      ctl.reconcile
      ctl.count.should eq(3)
      ctl.current_view.not_nil!.should be(tab_view)
      ctl.view_at(0).not_nil!.request_text.should eq(theirs)

      # From here on the tab is an ordinary one.
      tab_view.replace_request("#{mine}again")
      ctl.save_all.should be_true
      store.repeaters_meta.size.should eq(3)
    end
  end

  it "writes in place when nobody touched the row, however often it saves" do
    with_repeater_controller(->(store : Gori::Store) {
      # A length that disagrees with its body is reflected on open, so pane and row differ.
      store.insert_repeater("https://h.test", "POST / HTTP/1.1\r\nHost: h.test\r\nContent-Length: 9\r\n\r\nab".to_slice, false, true, nil, 0, "")
      nil
    }) do |ctl, host|
      store = host.session.store
      id = ctl.current_session_db_id.not_nil!
      {"one", "two"}.each do |body|
        ctl.current_view.not_nil!.replace_request("#{mine}#{body}")
        # The label and the answer are written by others all the time, and are not the request.
        store.set_repeater_name(id, body).should be_true
        store.update_repeater_response(id, "HTTP/1.1 200 OK\r\n\r\n".to_slice, nil, nil, 1_i64, request_sha256: nil).should be_true
        ctl.save_all.should be_true
        requests.call(store).should eq([{id, "#{mine}#{body}"}])
      end
    end
  end

  it "takes a peer's identical edit as saved" do
    with_repeater_controller do |ctl, host|
      store = host.session.store
      ctl.repeater_from_request("https://h.test", HTTP_REQ, false, nil)
      id = ctl.current_session_db_id.not_nil!
      ctl.current_view.not_nil!.replace_request(mine)
      store.update_repeater(id, "https://h.test", mine.to_slice, false, true).should be_true
      ctl.save_all.should be_true
      requests.call(store).should eq([{id, mine}])
    end
  end

  it "keeps a peer's frames too, which are rows of their own" do
    text = ->(s : String) { [Gori::Store::WsOutMessage.text(s)] }
    with_repeater_controller(->(store : Gori::Store) {
      id = store.insert_repeater("https://ws.test", WS_REQ.to_slice, false, true, nil, 0)
      store.update_repeater_ws_messages(id, [Gori::Store::WsOutMessage.text("seed")])
      nil
    }) do |ctl, host|
      store = host.session.store
      id = ctl.current_session_db_id.not_nil!
      frames = ->(row : Int64) { store.ws_messages_for_repeater(row).map { |m| String.new(m.payload) } }
      v = ctl.current_view.not_nil!
      v.replace_request("#{WS_REQ}x")
      ctl.save_all.should be_true
      frames.call(id).should eq(["seed"]) # untouched by anyone else: saved in place

      store.update_repeater_ws_messages(id, text.call("theirs")).should be_true
      v.replace_request(WS_REQ)
      ctl.save_all.should be_true
      own = ctl.current_session_db_id.not_nil!
      own.should_not eq(id)
      frames.call(id).should eq(["theirs"])
      frames.call(own).should eq(["seed"])
    end
  end
end

# An edited tab is never synced away, so it can outlive its row. Every later save then updated a
# row that was not there and called the project busy.
describe "RepeaterController saving a tab no row holds" do
  mine = "GET /mine HTTP/1.1\r\nHost: h.test\r\n\r\n"

  it "writes an edit to a session a peer deleted as a session of its own" do
    with_repeater_controller do |ctl, host|
      store = host.session.store
      ctl.repeater_from_request("https://h.test", HTTP_REQ, false, nil, name: "login")
      ctl.repeater_from_request("https://h.test", HTTP_REQ, false, nil)
      ctl.jump_subtab(0)
      gone = ctl.current_session_db_id.not_nil!
      view = ctl.current_view.not_nil!
      view.replace_request(mine)
      store.delete_repeater(gone).should be_true
      ctl.reconcile

      ctl.save_all.should be_true
      host.statuses.last.should eq(RepeaterController::DELETED_ELSEWHERE)
      view.dirty?.should be_false
      row = store.repeaters_meta.last # where the strip put the tab once its row was gone
      row.id.should eq(ctl.current_session_db_id)
      String.new(row.request).should eq(mine)
      row.name.should eq("login")

      ctl.reconcile
      ctl.count.should eq(2)
      ctl.current_view.not_nil!.should be(view)
      ctl.save_all.should be_true
      store.repeaters_meta.size.should eq(2)
    end
  end

  it "makes the row an earlier INSERT could not" do
    with_repeater_controller do |ctl, host|
      store = host.session.store
      store.@db.exec("CREATE TRIGGER block_rep BEFORE INSERT ON repeaters BEGIN SELECT RAISE(ABORT, 'blocked'); END")
      ctl.repeater_from_request("https://h.test", mine, false, nil)
      ctl.current_session_db_id.should be_nil
      ctl.save_all.should be_false
      host.statuses.last.should eq(RepeaterController::SAVE_REFUSED)

      store.@db.exec("DROP TRIGGER block_rep")
      ctl.save_all.should be_true
      store.repeaters_meta.map { |r| {r.id, String.new(r.request)} }.should eq([{ctl.current_session_db_id, mine}])
    end
  end

  it "leaves a session-only tab unsaved" do
    with_repeater_controller do |ctl, host|
      ctl.repeater_held("https://h.test", mine, mine, false, true)
      ctl.save_all.should be_true
      host.session.store.repeaters_meta.should be_empty
    end
  end
end

describe "RepeaterController#reconcile WebSocket frames" do
  text = ->(s : String) { [Gori::Store::WsOutMessage.text(s)] }
  sends = ->(ctl : RepeaterController, i : Int32) { ctl.view_at(i).not_nil!.ws_out_messages.map { |m| String.new(m.payload) } }

  it "shows frames a peer wrote without touching the request, and leaves an edited tab alone" do
    with_repeater_controller(->(store : Gori::Store) {
      2.times do |i|
        id = store.insert_repeater("https://ws.test", WS_REQ.to_slice, false, true, nil, i)
        store.update_repeater_ws_messages(id, text.call("old"))
      end
      nil
    }) do |ctl, host|
      store = host.session.store
      ids = store.repeaters_meta.map(&.id)
      ctl.view_at(1).not_nil!.replace_request("#{WS_REQ}x")
      # Twice: the second replaces rows whose ids SQLite hands out again.
      {"new", "newer"}.each do |frame|
        ids.each { |id| store.update_repeater_ws_messages(id, text.call(frame)).should be_true }
        ctl.reconcile
        sends.call(ctl, 0).should eq([frame])
        sends.call(ctl, 1).should eq(["old"])
      end
      store.update_repeater_ws_messages(ids[0], [] of Gori::Store::WsOutMessage).should be_true
      ctl.reconcile
      sends.call(ctl, 0).should be_empty
    end
  end

  it "takes the frames of a session whose row it saw first" do
    with_repeater_controller do |ctl, host|
      id = host.session.store.insert_repeater("https://ws.test", WS_REQ.to_slice, false, true, nil, 0)
      ctl.reconcile
      host.session.store.update_repeater_ws_messages(id, text.call("hello")).should be_true
      ctl.reconcile
      sends.call(ctl, 0).should eq(["hello"])
    end
  end
end

# A send fiber clears `inflight` as it hands its answer over, so `^R` can land before the run
# loop has drained that answer.
describe "RepeaterController resending before the last answer is drained" do
  it "keeps the new send's stream stoppable" do
    port = start_sse_origin
    with_repeater_controller do |ctl, _|
      ctl.repeater_from_request("http://127.0.0.1:#{port}", "GET /e HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", false, nil)
      view = ctl.current_view.not_nil!
      ctl.repeater_send
      wait_until("the stream to open") { (view.live.try(&.size) || 0) > 0 }
      ctl.repeater_stop
      wait_until("the first send to end") { !view.inflight? }
      ctl.repeater_send
      ctl.drain_results
      ctl.stoppable?.should be_true
      ctl.repeater_stop
      wait_until("the second send to end") { !view.inflight? }
    end
  end

  it "pairs each answer in Past sends with the request it answered" do
    with_repeater_controller do |ctl, _|
      port = start_line_origin
      ctl.repeater_from_request("http://127.0.0.1:#{port}", "GET /a HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", false, nil)
      view = ctl.current_view.not_nil!
      ctl.repeater_send
      view.replace_request("GET /b HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
      wait_until("the first answer") { !view.inflight? }
      ctl.repeater_send
      wait_until("the second answer") { !view.inflight? }
      ctl.drain_results
      pairs = view.send_history.map { |e| {e.request.lines.first, String.new(e.result.body.not_nil!)} }
      pairs.size.should eq(2)
      pairs.each { |(request, body)| body.should eq(request) }
    end
  end
end

describe "RepeaterController refusing a send" do
  it "does not count a refused WebSocket tab as sent" do
    with_repeater_controller(->(store : Gori::Store) {
      2.times { |i| store.insert_repeater("http://127.0.0.1:9", WS_REQ.to_slice, false, true, nil, i) }
      nil
    }) do |ctl, host|
      host.session.scope.enable_sandbox
      2.times { |i| ctl.toggle_subtab_mark(i) }
      host.send_mode = RepeaterSendCard::Mode::Separately
      ctl.repeater_send
      host.statuses.last.should contain("0 of 2 sub-tabs")
      2.times { |i| ctl.view_at(i).not_nil!.sent_marked?.should be_false }
    end
  end

  it "leaves the tab and its row alone when the sandbox refuses a redirect" do
    with_repeater_controller do |ctl, host|
      port = start_line_origin("302 Found", "Location: http://blocked.test/next\r\n")
      host.session.scope.add("include", "host", "127.0.0.1").should be_true
      host.session.scope.enable_sandbox
      request = "GET /a HTTP/1.1\r\nHost: 127.0.0.1\r\nCookie: s=1\r\n\r\n"
      ctl.repeater_from_request("http://127.0.0.1:#{port}", request, false, nil)
      view = ctl.current_view.not_nil!
      ctl.repeater_send
      wait_until("the redirect") { !view.inflight? }
      ctl.repeater_follow_redirect # drains the answer itself

      host.statuses.last.should contain("blocked by sandbox")
      view.target.should eq("http://127.0.0.1:#{port}")
      view.request_text.should eq(request)
      ctl.redirect_followable?.should be_true
      String.new(host.session.store.repeaters_meta.first.request).should eq(request)
    end
  end

  it "does not send a marked sub-tab a peer deleted under its confirm" do
    with_repeater_controller do |ctl, host|
      seen = [] of String
      port = start_line_origin(seen: seen)
      2.times { |i| ctl.repeater_from_request("http://127.0.0.1:#{port}", "GET /#{i} HTTP/1.1\r\nHost: h\r\n\r\n", false, nil) }
      ctl.jump_subtab(0)
      ctl.toggle_subtab_mark(1)
      gone = ctl.db_id_at(1).not_nil!
      host.under_modal = -> { host.session.store.delete_repeater(gone); ctl.reconcile; nil }
      ctl.repeater_send
      host.statuses.last.should contain("nothing was sent")
      ctl.any_inflight?.should be_false
      seen.should be_empty
    end
  end
end

private def wait_until(what : String, & : -> Bool) : Nil
  deadline = Time.instant + 10.seconds
  until yield
    raise "timed out waiting for #{what}" if Time.instant > deadline
    sleep 2.milliseconds
  end
end

# Answers each request with its own request line, one connection at a time.
private def start_line_origin(status : String = "200 OK", headers : String = "", seen = [] of String) : Int32
  server = TCPServer.new("127.0.0.1", 0)
  spawn do
    while conn = server.accept?
      if head = Gori::Proxy::Codec::Http1.read_head(conn)
        line = String.new(head).lines.first
        seen << line
        conn << "HTTP/1.1 #{status}\r\n#{headers}Content-Length: #{line.bytesize}\r\nConnection: close\r\n\r\n#{line}"
      end
      conn.close
    end
  rescue
  end
  server.local_address.port
end
