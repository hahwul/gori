require "../../spec_helper"
require "../../support/fake_host"
require "../../support/fake_context"

include Gori::Tui

# Follow redirect (`repeater.follow-redirect`, DESIGN.md §7 2026-11-29): one hop per press, put
# into the tab as one undoable edit and sent like ^R. The hop itself is `Repeater::Redirect`'s
# (spec/repeater/redirect_spec.cr); this is the tab's half.

private REDIRECT_CA = File.tempname("gori-redirect-ca")
Spec.after_suite { FileUtils.rm_rf(REDIRECT_CA) }

private def with_redirect_controller(&)
  root = File.tempname("gori-redirect-ctl")
  Dir.mkdir_p(root)
  project = Gori::ProjectRegistry.new(root).temp("redirect")
  session = Gori::Session.open(Gori::Config.new(listen: "127.0.0.1", port: 0),
    Gori::Proxy::Tls::CertAuthority.load_or_create(REDIRECT_CA), Gori::Verbs.registry, project)
  begin
    host = FakeHost.new(session)
    yield RepeaterController.new(host), host
  ensure
    session.close
    FileUtils.rm_rf(root) if Dir.exists?(root)
  end
end

# A one-shot-per-connection origin that records what each connection carried.
private class TabOrigin
  getter port : Int32
  getter seen = [] of String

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
        # One ^Z brings the request it replaced back.
        v.edit_undo
        v.request_text.should eq(request)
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
