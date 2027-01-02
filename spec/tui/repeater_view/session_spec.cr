require "../../spec_helper"

include Gori::Tui

private def send(view : RepeaterView, request : String, status : Int32) : Nil
  view.replace_request(request)
  view.sent_request = {view.target, view.request_text, false, true, nil, false}
  view.apply(Gori::Repeater::Result.new("HTTP/1.1 #{status} X\r\n\r\n".to_slice, "b#{status}".to_slice, nil, 1_i64))
end

# #1808: a tab keeps its past sends, and the PAST SENDS picker puts one back.
describe "Gori::Tui::RepeaterView send history" do
  it "restores an earlier send's request and response, and a resend appends" do
    view = RepeaterView.new
    view.load_blank
    send(view, "GET /one?t=$ENV.TOKEN HTTP/1.1\r\nHost: example.com\r\n\r\n", 200)
    send(view, "GET /two HTTP/1.1\r\nHost: example.com\r\n\r\n", 403)
    view.clear_dirty

    view.restore_send(view.send_history[0]).should be_nil
    view.request_text.should start_with("GET /one?t=$ENV.TOKEN ") # the editor's text, unexpanded
    view.status_token.should eq("200")
    view.dirty?.should be_true # the restored request is what the tab saves

    send(view, view.request_text, 500)
    view.send_history.map(&.result.head).map { |h| String.new(h)[9, 3] }.should eq(%w[200 403 500])
  end

  it "says what each send changed from the one before it" do
    view = RepeaterView.new
    view.load_blank
    base = "GET /me HTTP/1.1\r\nHost: example.com\r\nCookie: s=a\r\n\r\n"
    send(view, base, 200)
    send(view, base.sub("s=a", "s=b"), 200)
    send(view, base.sub("s=a", "s=b"), 200)
    send(view, "PUT /x HTTP/1.0\r\nHost: example.com\r\n\r\nq", 200)
    sends = view.send_history
    sends[1].changed_since(sends[0]).should eq(" · Cookie changed")
    sends[2].changed_since(sends[1]).should eq(" · same request")
    sends[3].changed_since(sends[2]).should eq(" · method, path, version +2 changed")
    sends[2].copy_with(wire: "a".to_slice).changed_since(sends[1].copy_with(wire: "b".to_slice)).should eq(" · same text, sent bytes changed")
    sends[2].copy_with(wire: "a".to_slice).changed_since(sends[1]).should eq(" · same text")
    long = sends[1].copy_with(request: base.sub("Cookie", "#{"x" * 90}\r\nCookie"))
    long.changed_since(sends[0]).size.should be < 40
    sends[1].copy_with(target: "https://b.test", http2: true).changed_since(sends[1]).should eq(" · target, protocol changed")
  end

  it "keeps the newest #{RepeaterView::SEND_HISTORY_CAP} sends" do
    view = RepeaterView.new
    view.load_blank
    (RepeaterView::SEND_HISTORY_CAP + 2).times { |i| send(view, "GET /#{i} HTTP/1.1\r\n\r\n", 200) }
    view.send_history.size.should eq(RepeaterView::SEND_HISTORY_CAP)
    view.send_history.first.request.should start_with("GET /2 ")
  end

  it "keeps no more than SEND_HISTORY_BYTES of sends, and always the last one" do
    view = RepeaterView.new
    view.load_blank
    body = Bytes.new(RepeaterView::SEND_HISTORY_BYTES // 4)
    big = Gori::Repeater::Result.new("HTTP/1.1 200 OK\r\n\r\n".to_slice, body, nil, 1_i64)
    6.times do |i|
      view.sent_request = {"https://a.test", "GET /#{i} HTTP/1.1\r\n\r\n", false, true, nil, false}
      view.apply(big)
    end
    view.send_history.map(&.request.split[1]).should eq(%w[/3 /4 /5])
    huge = Gori::Repeater::Result.new(big.head, Bytes.new(RepeaterView::SEND_HISTORY_BYTES + 1), nil, 1_i64)
    view.apply(huge)
    view.send_history.size.should eq(1)
  end

  it "asks for a quick look only while a young send is out" do
    view = RepeaterView.new
    view.load_blank
    view.answer_due?.should be_false
    view.inflight = true
    view.answer_due?.should be_true
    view.inflight_since = Time.instant - RepeaterView::ANSWER_DUE
    view.answer_due?.should be_false
  end

  it "refuses while a send is in flight, and records no refused send" do
    view = RepeaterView.new
    view.load_blank
    send(view, "GET / HTTP/1.1\r\n\r\n", 200)
    view.apply(Gori::Repeater::Result.new(Bytes.empty, nil, nil, 0_i64, "blocked by scope"), remember: false)
    view.send_history.size.should eq(1)
    view.inflight = true
    view.restore_send(view.send_history[0]).should eq("a send is in flight")
  end

  it "leaves the restore one ^Z away" do
    view = RepeaterView.new
    view.load_blank
    send(view, "GET /sent HTTP/1.1\r\n\r\n", 200)
    view.replace_request("GET /unsent-edit HTTP/1.1\r\n\r\n")
    view.restore_send(view.send_history[0])
    view.focus_pane(:request)
    view.edit_undo
    view.request_text.should start_with("GET /unsent-edit ")
  end

  it "keeps a captured tab's baselines, so a typed $ENV still expands after the restore" do
    view = RepeaterView.new
    view.restore("http://h.test/", "GET / HTTP/1.1\r\nHost: h.test\r\n\r\n", false, false, evidence: true)
    before = view.evidence_send_literals
    send(view, "GET /?t=$ENV.TOKEN HTTP/1.1\r\nHost: h.test\r\n\r\n", 200)
    view.restore_send(view.send_history[0]).should be_nil
    view.evidence_send_literals.should eq(before)
  end

  it "records nothing on a WebSocket tab sent as plain HTTP" do
    ws = "GET /ws HTTP/1.1\r\nHost: h.test\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
         "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
    view = RepeaterView.new
    view.restore("http://h.test/", ws, false, false, ws_messages: [Gori::Store::WsOutMessage.text("hi")], ws_http_only: true)
    view.sent_request = {view.target, view.request_text, false, false, nil, false}
    view.apply(Gori::Repeater::Result.new("HTTP/1.1 200 X\r\n\r\n".to_slice, nil, nil, 1_i64))
    view.send_history.should be_empty
  end

  it "restores whether a send was the operator's Stop, and a duplicate keeps it" do
    view = RepeaterView.new
    view.load_blank
    view.replace_request("GET /a HTTP/1.1\r\n\r\n")
    view.sent_request = {view.target, view.request_text, false, true, nil, false}
    view.apply(Gori::Repeater::Result.new(Bytes.empty, nil, nil, 1_i64, "connection refused"))
    live = Gori::Repeater::LiveBody.new
    view.live_begin(live)
    live.stop
    view.apply(Gori::Repeater::Result.new(Bytes.empty, nil, nil, 1_i64, "read failed"))
    view.result_stopped?.should be_true

    view.restore_send(view.send_history[0]).should be_nil
    view.result_stopped?.should be_false # the red error, not "stopped before any response"
    view.restore_send(view.send_history[1]).should be_nil
    view.result_stopped?.should be_true
    copy = RepeaterView.new
    copy.duplicate_from(view)
    copy.result_stopped?.should be_true
  end
end

# A captured tab's `§` are data until the operator marks something (`markers_live?`), and which of
# the two they were is part of the send a restore puts back.
describe "Gori::Tui::RepeaterView restoring a send of a captured tab" do
  captured = ->(target : String) do
    view = RepeaterView.new
    view.restore("http://h.test", "GET #{target} HTTP/1.1\r\nHost: h.test\r\n\r\n", false, true, evidence: true)
    view.focus_pane(:request)
    view
  end
  sent_line = ->(view : RepeaterView) { String.new(view.request_bytes).lines.first }
  answer = ->(view : RepeaterView, wire : Bool) do
    view.sent_request = {view.target, view.request_text, false, true, nil, false}
    view.sent_wire = view.request_bytes if wire
    view.apply(Gori::Repeater::Result.new("HTTP/1.1 200 OK\r\n\r\n".to_slice, nil, nil, 1_i64))
  end

  it "keeps the operator's markers live, through undo and redo too" do
    view = captured.call("/a?q=val")
    view.goto_request_line(1, 9)
    view.mark_word.should contain("marked")
    answer.call(view, true)
    view.edit_undo
    answer.call(view, true)

    view.restore_send(view.send_history[0]).should be_nil
    view.request_text.should start_with("GET /a?q=§val§ ")
    sent_line.call(view).should eq("GET /a?q=val HTTP/1.1")
    view.edit_undo
    view.request_text.should start_with("GET /a?q=val ")
    view.literal_markers?.should be_false
    view.edit_undo(redo: true)
    sent_line.call(view).should eq("GET /a?q=val HTTP/1.1")
    view.edit_undo
    sent_line.call(view).should eq("GET /a?q=val HTTP/1.1")
  end

  it "keeps the capture's own § as data, through undo and redo too" do
    view = captured.call("/law§x¦base64-encode§/other")
    answer.call(view, true)
    view.goto_request_line(1, 30)
    view.mark_word.should contain("marked")
    marked = view.request_text
    rendered = sent_line.call(view)
    rendered.should eq("GET /laweA==/other HTTP/1.1") # both are markers now
    answer.call(view, true)

    literal = "GET /law§x¦base64-encode§/other HTTP/1.1"
    view.restore_send(view.send_history[0]).should be_nil
    view.literal_markers?.should be_true
    sent_line.call(view).should eq(literal)
    view.edit_undo
    view.request_text.should eq(marked)
    sent_line.call(view).should eq(rendered)
    view.edit_undo(redo: true)
    sent_line.call(view).should eq(literal)
    view.edit_undo
    view.edit_undo # the mark itself
    sent_line.call(view).should eq(literal)
    view.edit_undo(redo: true)
    sent_line.call(view).should eq(rendered)
  end

  it "brings the markers back after Clear markers" do
    view = captured.call("/a?q=val")
    view.goto_request_line(1, 9)
    view.mark_word
    answer.call(view, true)
    view.clear_marks.should contain("cleared")
    view.restore_send(view.send_history[0]).should be_nil
    sent_line.call(view).should eq("GET /a?q=val HTTP/1.1")
    view.edit_undo
    view.request_text.should start_with("GET /a?q=val ")
    view.edit_undo(redo: true)
    sent_line.call(view).should eq("GET /a?q=val HTTP/1.1")
  end

  it "takes the markers as they were when the send left, not when its answer came" do
    view = captured.call("/law§5/other")
    view.sent_request = {view.target, view.request_text, false, true, nil, false}
    view.goto_request_line(1, 12)
    view.mark_word.should contain("marked")
    view.apply(Gori::Repeater::Result.new("HTTP/1.1 200 OK\r\n\r\n".to_slice, nil, nil, 1_i64))
    view.restore_send(view.send_history[0]).should be_nil
    view.literal_markers?.should be_true
    sent_line.call(view).should eq("GET /law§5/other HTTP/1.1")
  end

  it "changes nothing on a draft, whose § are always markers" do
    view = RepeaterView.new
    view.load_blank
    send(view, "GET /a?q=§val§ HTTP/1.1\r\nHost: h.test\r\n\r\n", 200)
    send(view, "GET /b HTTP/1.1\r\nHost: h.test\r\n\r\n", 200)
    view.restore_send(view.send_history[0]).should be_nil
    sent_line.call(view).should eq("GET /a?q=val HTTP/1.1")
    view.focus_pane(:request)
    view.edit_undo
    view.edit_undo(redo: true)
    sent_line.call(view).should eq("GET /a?q=val HTTP/1.1")
  end
end

# loop.md #5: a request still held at Intercept, sent here before it is forwarded. The held bytes
# are a client's, so the tab is evidence; its literal baseline is what the client sent, so a
# `$NAME` the operator typed into the hold first is still theirs (#1416 carried across).
describe "Gori::Tui::RepeaterView#load_held" do
  it "is evidence whose literal baseline is the held bytes, not the edited text" do
    with_env_syntax(Gori::Env::Syntax::Namespaced) do
      held = "GET /a?c=$ENV.CAPTURED HTTP/1.1\r\nHost: h.test\r\n\r\n"
      edited = "GET /a?c=$ENV.CAPTURED&t=$ENV.TYPED HTTP/1.1\r\nHost: h.test\r\n\r\n"
      view = RepeaterView.new
      view.load_held("http://h.test", edited, held, false, true)
      view.evidence?.should be_true
      view.request_text.should eq(edited) # verbatim, $ references unresolved
      view.evidence_send_literals.should contain("ENV.CAPTURED")
      view.evidence_send_literals.should_not contain("ENV.TYPED")
      view.focus.should eq(:request)
      view.target.should eq("http://h.test")
    end
  end

  it "keeps a client's § inert and carries the hold's auto Content-Length choice" do
    req = "POST /p HTTP/1.1\r\nHost: h.test\r\nContent-Length: 99\r\n\r\na=§x§"
    view = RepeaterView.new
    view.load_held("http://h.test", req, req, false, false)
    view.markers_active?.should be_false # evidence: a § the client sent is data
    view.auto_content_length?.should be_false
    view.request_text.should eq(req) # the deliberately wrong CL was not resynced
  end
end
