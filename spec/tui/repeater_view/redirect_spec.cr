require "../../support/tui_contract"
require "../../support/fake_context"

include Gori::Tui

# Follow redirect (`repeater.follow-redirect`, DESIGN.md §7 2026-11-29): one hop per press, put
# into the tab as one undoable edit and sent like ^R. The hop itself is `Repeater::Redirect`'s
# (spec/repeater/redirect_spec.cr); this is the tab's half.

private def with_redirect_controller(&)
  TuiContract.with_session("redirect") do |session|
    host = FakeHost.new(session)
    yield RepeaterController.new(host), host
  end
end

# A one-shot-per-connection origin that records what each connection carried.
private class TabOrigin
  getter port : Int32
  getter seen = [] of String
  # Settable after construction, for an answer that names this origin's own port.
  property responses : Array(String)

  def initialize(@responses : Array(String))
    @server = TCPServer.new("127.0.0.1", 0)
    @port = @server.local_address.port
    spawn { serve }
  end

  private def serve : Nil
    i = 0
    while conn = @server.accept?
      buf = Bytes.new(16384)
      n = 0
      begin
        conn.read_timeout = 500.milliseconds
        n = conn.read(buf)
      rescue IO::Error
      end
      @seen << String.new(buf[0, n])
      begin
        conn << (@responses[i]? || @responses.last)
        conn.flush
      rescue IO::Error
      end
      i += 1
      conn.close rescue nil
    end
  rescue IO::Error
  end

  def close : Nil
    @server.close rescue nil
  end
end

private def result_of(head : String) : Gori::Repeater::Result
  bytes = head.to_slice
  Gori::Repeater::Result.new(bytes, Bytes.empty, Gori::Proxy::Codec::Http1.parse_response_head(bytes), 1_i64, nil)
end

private def settle(ctl : RepeaterController, view : RepeaterView) : Nil
  deadline = Time.instant + 10.seconds
  until !view.inflight? || Time.instant > deadline
    sleep 10.milliseconds
  end
  ctl.drain_results
end

describe "Repeater follow redirect" do
  it "is offered only while the response in the pane is a redirect carrying a Location" do
    reg = Gori::Verbs.registry
    ctx = FakeExecContext.new
    ctx.current_tab = :repeater
    reg["repeater.follow-redirect"].available?(ctx).should be_false
    ctx.repeater_redirect_followable = true
    reg["repeater.follow-redirect"].available?(ctx).should be_true

    with_redirect_controller do |ctl, _|
      ctl.repeater_from_request("http://a.test", "GET / HTTP/1.1\r\nHost: a.test\r\n\r\n", false, nil)
      v = ctl.current_view.not_nil!
      ctl.redirect_followable?.should be_false
      v.apply(result_of("HTTP/1.1 200 OK\r\nLocation: /x\r\n\r\n"))
      ctl.redirect_followable?.should be_false
      v.apply(result_of("HTTP/1.1 302 Found\r\nContent-Length: 0\r\n\r\n"))
      ctl.redirect_followable?.should be_false
      v.apply(result_of("HTTP/1.1 302 Found\r\nLocation: /x\r\n\r\n"))
      ctl.redirect_followable?.should be_true
    end
  end

  # The focus is in the REQUEST pane when a 3xx lands. A row tagged `section: :response` was in
  # neither that pane's space menu nor its palette search, which is where the operator is.
  it "is a tab-wide row, not a response-pane one" do
    verb = Gori::Verbs.registry["repeater.follow-redirect"]
    verb.section.should eq(:common)
    verb.chords.should be_empty
  end

  it "takes one hop as one undoable edit, sends it like ^R and says what it did not carry" do
    with_redirect_controller do |ctl, host|
      b = TabOrigin.new(["HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"])
      a = TabOrigin.new(["HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:#{b.port}/next\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"])
      begin
        request = "GET /start HTTP/1.1\r\nHost: 127.0.0.1:#{a.port}\r\nCookie: sid=1\r\nX-Keep: y\r\n\r\n"
        ctl.repeater_from_request("http://127.0.0.1:#{a.port}", request, false, nil)
        v = ctl.current_view.not_nil!
        ctl.repeater_send
        settle(ctl, v)
        v.send_history.size.should eq(1)
        ctl.redirect_followable?.should be_true

        ctl.repeater_follow_redirect
        host.statuses.last.should eq("following 302 → http://127.0.0.1:#{b.port}/next · Cookie not carried…")
        v.target.should eq("http://127.0.0.1:#{b.port}")
        v.request_text.should eq("GET /next HTTP/1.1\r\nHost: 127.0.0.1:#{b.port}\r\nX-Keep: y\r\n\r\n")
        settle(ctl, v)
        b.seen.should eq(["GET /next HTTP/1.1\r\nHost: 127.0.0.1:#{b.port}\r\nX-Keep: y\r\n\r\n"])
        # The hop is a send like any other: Past sends… has both, and the note rode the answer.
        v.send_history.size.should eq(2)
        v.send_history.last.target.should eq("http://127.0.0.1:#{b.port}")
        host.statuses.last.should contain("sent → 200")
        host.statuses.last.should contain("Cookie not carried")
        # One ^Z brings back the request it replaced AND where it went: the editor's undo knows
        # only the text, and the old request (Cookie and all) under the hop's TARGET would be
        # one ^R from going to the other origin.
        hop = v.request_text
        v.edit_undo
        v.request_text.should eq(request)
        v.target.should eq("http://127.0.0.1:#{a.port}")
        # …and redo goes there again, both together; then back once more.
        2.times do
          v.edit_undo(redo: true).should be_true
          {v.request_text, v.target}.should eq({hop, "http://127.0.0.1:#{b.port}"})
          v.edit_undo.should be_true
          {v.request_text, v.target}.should eq({request, "http://127.0.0.1:#{a.port}"})
        end
      ensure
        a.close
        b.close
      end
    end
  end

  it "refuses a Location it will not follow and changes nothing" do
    with_redirect_controller do |ctl, host|
      request = "GET / HTTP/1.1\r\nHost: a.test\r\n\r\n"
      ctl.repeater_from_request("http://a.test", request, false, nil)
      v = ctl.current_view.not_nil!
      v.apply(result_of("HTTP/1.1 302 Found\r\nLocation: /a b\r\n\r\n"))
      ctl.redirect_followable?.should be_true
      ctl.repeater_follow_redirect
      host.statuses.last.should start_with("follow redirect: ")
      host.statuses.last.should contain("whitespace or control")
      v.target.should eq("http://a.test")
      v.request_text.should eq(request)
      v.inflight?.should be_false

      v.apply(result_of("HTTP/1.1 302 Found\r\nLocation: /next?k=$SECRET\r\n\r\n"))
      ctl.repeater_follow_redirect
      host.statuses.last.should contain("expand")
      v.request_text.should eq(request)
    end
  end
end

private def found_at(location : String) : String
  "HTTP/1.1 302 Found\r\nLocation: #{location}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
end

private TAB_OK = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"

describe "Repeater follow redirect, a chain across presses" do
  # Review finding 1: the slot stays off for the rest of a chain that left the site.
  it "keeps the session slot off on a later hop inside the foreign origin" do
    with_redirect_controller do |ctl, host|
      slots = host.session.slots
      slots.save([Gori::SessionSlot.new("admin", set_headers: [{"Authorization", "Bearer ADMIN-TOKEN"}])])
      slots.activate("admin")
      b = TabOrigin.new([found_at("/again"), TAB_OK])
      a = TabOrigin.new([found_at("http://127.0.0.1:#{b.port}/one")])
      begin
        ctl.repeater_from_request("http://127.0.0.1:#{a.port}", "GET / HTTP/1.1\r\nHost: 127.0.0.1:#{a.port}\r\n\r\n", false, nil)
        v = ctl.current_view.not_nil!
        ctl.repeater_send
        settle(ctl, v)
        a.seen[0].should contain("ADMIN-TOKEN")
        ctl.repeater_follow_redirect
        settle(ctl, v)
        ctl.repeater_follow_redirect
        host.statuses.last.should contain("slot admin not carried")
        settle(ctl, v)
        b.seen.size.should eq(2)
        b.seen.each(&.should_not(contain("ADMIN-TOKEN")))
        # A plain ^R is an ordinary send: the slot the operator activated applies.
        ctl.repeater_send
        settle(ctl, v)
        b.seen.last.should contain("ADMIN-TOKEN")
      ensure
        a.close
        b.close
        slots.activate(nil)
      end
    end
  end

  # Review finding 5: a hop is refused when the tab no longer matches the send it follows.
  it "refuses when the target or the transport changed since the response" do
    with_redirect_controller do |ctl, host|
      a = TabOrigin.new([found_at("/next")])
      begin
        request = "GET / HTTP/1.1\r\nHost: 127.0.0.1:#{a.port}\r\n\r\n"
        ctl.repeater_from_request("http://127.0.0.1:#{a.port}", request, false, nil)
        v = ctl.current_view.not_nil!
        ctl.repeater_send
        settle(ctl, v)
        v.target_insert('/')
        ctl.repeater_follow_redirect
        host.statuses.last.should contain("target changed since this response")
        v.request_text.should eq(request)
        v.target_backspace
        v.toggle_http2
        toggled = v.request_text # the toggle rewrites the version token itself
        ctl.repeater_follow_redirect
        host.statuses.last.should contain("transport")
        v.request_text.should eq(toggled)
        a.seen.size.should eq(1)
      ensure
        a.close
      end
    end
  end

  # A Past sends… restore is one undoable edit that moves TARGET too, and it must not drop the
  # records of the hops before it: undoing past the restore and then past the hop used to leave
  # the first request, Cookie and all, under the other origin's TARGET.
  it "takes TARGET back when the undo steps over a Past sends restore and then the hop" do
    with_redirect_controller do |ctl, _|
      b = TabOrigin.new([TAB_OK])
      a = TabOrigin.new([found_at("http://127.0.0.1:#{b.port}/next")])
      begin
        request = "GET /start HTTP/1.1\r\nHost: 127.0.0.1:#{a.port}\r\nCookie: sid=1\r\n\r\n"
        ctl.repeater_from_request("http://127.0.0.1:#{a.port}", request, false, nil)
        v = ctl.current_view.not_nil!
        ctl.repeater_send
        settle(ctl, v)
        ctl.repeater_follow_redirect
        settle(ctl, v)
        v.target.should eq("http://127.0.0.1:#{b.port}")
        hop_text = v.request_text

        # Restore the FIRST send (origin A), then undo it: back on the hop, under B.
        v.restore_send(v.send_history.first).should be_nil
        v.target.should eq("http://127.0.0.1:#{a.port}")
        v.edit_undo
        v.request_text.should eq(hop_text)
        v.target.should eq("http://127.0.0.1:#{b.port}")

        # Restore the hop's own send (same TARGET), undo it, then undo the hop itself.
        v.restore_send(v.send_history.last).should be_nil
        v.edit_undo
        v.edit_undo
        v.request_text.should eq(request)
        v.target.should eq("http://127.0.0.1:#{a.port}")
      ensure
        a.close
        b.close
      end
    end
  end

  # The undo's own text decides: the Content-Length reflection that follows an undo rewrites the
  # header when a `$ENV` value in the body changed since, and compared after it the restored
  # request no longer matched its record — TARGET stayed on the other origin.
  it "takes TARGET back even when the restored request's Content-Length is then re-reflected" do
    with_redirect_controller do |ctl, _|
      with_env_syntax(Gori::Env::Syntax::Namespaced) do
        saved_env = Gori::Settings.project_env_vars
        b = TabOrigin.new([TAB_OK])
        a = TabOrigin.new([found_at("http://127.0.0.1:#{b.port}/next")])
        begin
          Gori::Settings.project_env_vars = [{"TOK", "abc"}]
          request = "POST /start HTTP/1.1\r\nHost: 127.0.0.1:#{a.port}\r\nCookie: sid=1\r\n" \
                    "Content-Type: application/x-www-form-urlencoded\r\nContent-Length: 5\r\n\r\nx=$ENV.TOK"
          ctl.repeater_from_request("http://127.0.0.1:#{a.port}", request, false, nil)
          v = ctl.current_view.not_nil!
          ctl.repeater_send
          settle(ctl, v)
          ctl.repeater_follow_redirect
          settle(ctl, v)
          v.target.should eq("http://127.0.0.1:#{b.port}")

          Gori::Settings.project_env_vars = [{"TOK", "abcdefgh"}]
          v.edit_undo
          v.request_text.should contain("Cookie: sid=1")
          v.target.should eq("http://127.0.0.1:#{a.port}")
        ensure
          Gori::Settings.project_env_vars = saved_env
          a.close
          b.close
        end
      end
    end
  end

  # Review finding 6: a templated Host is judged by the value it sends, and kept as typed.
  it "judges a Host: $ENV.X line by its value and leaves it alone on a same-origin hop" do
    with_redirect_controller do |ctl, _|
      with_env_syntax(Gori::Env::Syntax::Namespaced) do
        saved_env = Gori::Settings.project_env_vars
        a = TabOrigin.new([TAB_OK])
        begin
          a.responses = [found_at("http://app.test:#{a.port}/next"), TAB_OK]
          Gori::Settings.project_env_vars = [{"API", "app.test:#{a.port}"}]
          request = "GET /start HTTP/1.1\r\nHost: $ENV.API\r\nCookie: sid=1\r\n\r\n"
          ctl.repeater_from_request("http://127.0.0.1:#{a.port}", request, false, nil)
          v = ctl.current_view.not_nil!
          ctl.repeater_send
          settle(ctl, v)
          a.seen[0].should contain("Host: app.test:#{a.port}\r\n")
          ctl.repeater_follow_redirect
          v.target.should eq("http://127.0.0.1:#{a.port}")
          v.request_text.should eq("GET /next HTTP/1.1\r\nHost: $ENV.API\r\nCookie: sid=1\r\n\r\n")
          settle(ctl, v)
          a.seen[1].should eq("GET /next HTTP/1.1\r\nHost: app.test:#{a.port}\r\nCookie: sid=1\r\n\r\n")
        ensure
          Gori::Settings.project_env_vars = saved_env
          a.close
        end
      end
    end
  end
end

# The hop is built from the request as it was SENT, so a `§` in it is what it was in that send.
describe "RepeaterView#apply_redirect_hop on a captured tab" do
  it "reads the hop's § as the send did, and undoing the hop takes the reading back" do
    view = RepeaterView.new
    view.restore("http://h.test", "GET /a HTTP/1.1\r\nHost: h.test\r\nX-Law: §5 val\r\n\r\n", false, true, evidence: true)
    view.focus_pane(:request)
    view.sent_request = {view.target, view.request_text, false, true, nil, false}
    head = "HTTP/1.1 302 Found\r\nLocation: /b\r\nContent-Length: 0\r\n\r\n".to_slice
    view.apply(Gori::Repeater::Result.new(head, nil, Gori::Proxy::Codec::Http1.parse_response_head(head), 1_i64))
    view.goto_request_line(3, 11)
    view.mark_word.should contain("marked")
    view.literal_markers?.should be_false

    hop = view.redirect_hop.as(Gori::Repeater::Redirect::Hop)
    view.apply_redirect_hop(hop, nil)
    view.literal_markers?.should be_true
    String.new(view.request_bytes).should contain("GET /b HTTP/1.1\r\nHost: h.test\r\nX-Law: §5 val\r\n")
    view.edit_undo
    view.request_text.should contain("§val§")
    view.literal_markers?.should be_false
  end
end
