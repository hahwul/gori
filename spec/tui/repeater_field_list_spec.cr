require "../spec_helper"
require "../support/fake_host"
require "../support/memory_backend"
require "file_utils"
require "socket"

include Gori::Tui

# The Repeater's FIELD LIST tab: the exact HTTP/2 / HTTP/3 field list, edited as the JSON
# `gori run repeater h2 --fields` reads. Two properties carry it: what is on screen is what the
# origin decodes, and no reader of a tab's HTTP/1.1 text is handed the document or a projection
# of it.

private alias Frame2 = Gori::Proxy::H2::Frame
private alias HPACK2 = Gori::Proxy::H2::HPACK

private FL_CA_ROOT = File.tempname("gori-fl-ca")
Spec.after_suite { FileUtils.rm_rf(FL_CA_ROOT) }

private def with_fl_session(&)
  root = File.tempname("gori-fl")
  Dir.mkdir_p(root)
  project = Gori::ProjectRegistry.new(root).temp("fl")
  session = Gori::Session.open(Gori::Config.new(listen: "127.0.0.1", port: 0),
    Gori::Proxy::Tls::CertAuthority.load_or_create(FL_CA_ROOT), Gori::Verbs.registry, project)
  begin
    yield session, FakeHost.new(session, :repeater)
  ensure
    session.close
    FileUtils.rm_rf(root) if Dir.exists?(root)
  end
end

# A loopback cleartext-h2 origin: records each request's decoded fields and body.
private class FieldOrigin
  getter seen = Channel({Array({String, String}), String}).new(8)
  getter port : Int32

  def initialize
    @server = TCPServer.new("127.0.0.1", 0)
    @port = @server.local_address.port
    spawn do
      while conn = @server.accept?
        spawn { serve(conn) }
      end
    end
  end

  def close : Nil
    @server.close rescue nil
  end

  private def serve(conn : TCPSocket) : Nil
    conn.read_timeout = 5.seconds
    Frame2.read_preface(conn)
    conn.write(Frame2::Header.new(Frame2::Type::Settings.value, 0_u8, 0_u32, Bytes.empty).to_bytes)
    conn.flush
    fields = [] of {String, String}
    body = IO::Memory.new
    while f = Frame2.read(conn)
      case f.frame_type
      when Frame2::Type::Headers then HPACK2::Decoder.new.decode(f.payload).each { |(n, v)| fields << {n, v} }
      when Frame2::Type::Data    then body.write(f.payload)
      else                            next
      end
      break if f.end_stream?
    end
    @seen.send({fields, String.new(body.to_slice)})
    head = HPACK2::Encoder.new.encode([{":status", "200"}])
    conn.write(Frame2::Header.new(Frame2::Type::Headers.value, Frame2::END_HEADERS | Frame2::END_STREAM, 1_u32, head).to_bytes)
    conn.flush
    sleep 0.1.seconds
  rescue
  ensure
    conn.close rescue nil
  end
end

private REQUEST = "POST /app?q=1 HTTP/1.1\r\nHost: api.test\r\nX-Test: a\r\nContent-Length: 5\r\n\r\nhello"

private def field_tab(host : FakeHost, target : String = "http://127.0.0.1:9", request : String = REQUEST) : RepeaterController
  c = RepeaterController.new(host)
  c.repeater_from_request(target, request, false, nil)
  c.repeater_open_field_list
  c
end

private def settle(c : RepeaterController) : Nil
  deadline = Time.instant + 10.seconds
  until c.drain_results
    raise "no send result within 10 s" if Time.instant > deadline
    sleep 5.milliseconds
  end
end

private HOSTILE_DOC = <<-'JSON'
  {"fields": [[":method", "GET"], [":method", "POST"], [":path", "/ HTTP/1.1\r\nHost: x\r\n\r\nGET /admin"],
    [":scheme", "ftp"], [":authority", "other.test"], ["foo", "bar\r\nTransfer-Encoding: chunked"],
    ["x\r\ntransfer-encoding", "chunked"], ["X-Nul", " a\u0000b $ENV.TOKEN §x§"], ["content-length", "99"]],
   "body": "hi"}
  JSON

private HOSTILE_FIELDS = [
  {":method", "GET"}, {":method", "POST"}, {":path", "/ HTTP/1.1\r\nHost: x\r\n\r\nGET /admin"},
  {":scheme", "ftp"}, {":authority", "other.test"}, {"foo", "bar\r\nTransfer-Encoding: chunked"},
  {"x\r\ntransfer-encoding", "chunked"}, {"X-Nul", " a\u0000b $ENV.TOKEN §x§"}, {"content-length", "99"},
]

describe "Repeater field list" do
  it "opens the request in its own tab as the fields an HTTP/2 send of it carries" do
    with_fl_session do |_, host|
      c = field_tab(host)
      c.count.should eq(2)
      view = c.current_view.not_nil!
      view.field_list_mode?.should be_true
      view.http2?.should be_true
      list = view.field_list.as(Gori::Repeater::FieldList)
      list.fields.should eq([{":method", "POST"}, {":path", "/app?q=1"}, {":scheme", "http"},
                             {":authority", "api.test"}, {"x-test", "a"}, {"content-length", "5"}])
      String.new(list.body.not_nil!).should eq("hello")
      c.view_at(0).not_nil!.request_text.should eq(REQUEST) # the source tab is untouched
      view.label.should eq("POST /app?q=1")
      host.statuses.last.should contain("not saved with the project")
    end
  end

  it "sends the document's fields as written: CR, LF, NUL, tokens and markers included" do
    origin = FieldOrigin.new
    begin
      with_fl_session do |session, host|
        c = field_tab(host, "http://127.0.0.1:#{origin.port}")
        view = c.current_view.not_nil!
        view.replace_edit_buffer(HOSTILE_DOC)
        c.repeater_send
        got, body = receive_within(origin.seen)
        got.should eq(HOSTILE_FIELDS)
        body.should eq("hi")
        settle(c)
        host.statuses.last.should contain("sent → 200")
        host.statuses.last.should contain("as HTTP/1.1 text")
        session.store.count.should eq(1)
      end
    ensure
      origin.close
    end
  end

  # The send seam consumes `$$`, and a field list never reaches it. A `$BIND` that would resolve
  # there stays a token here: the operator replaces it.
  it "opens an escaped token as the bytes a send of the tab would carry" do
    {Gori::Env::Syntax::Namespaced => "$$BIND.X", Gori::Env::Syntax::Bare => "$$IFS"}.each do |syntax, escaped|
      with_env_syntax(syntax) do
        with_fl_session do |_, host|
          c = field_tab(host, request: "POST /?a=#{escaped} HTTP/1.1\r\nHost: a\r\nX: $BIND.Y\r\nContent-Length: 99\r\n\r\n#{escaped}")
          list = c.current_view.not_nil!.field_list.as(Gori::Repeater::FieldList)
          plain = escaped.lchop('$')
          list.path.should eq("/?a=#{plain}")
          list.fields.should contain({"x", "$BIND.Y"})
          list.fields.should contain({"content-length", plain.bytesize.to_s})
          String.new(list.body.not_nil!).should eq(plain)
        end
      end
    end
  end

  it "sends nothing while the document is not a field list, and says why" do
    origin = FieldOrigin.new
    begin
      with_fl_session do |_, host|
        c = field_tab(host, "http://127.0.0.1:#{origin.port}")
        view = c.current_view.not_nil!
        view.replace_edit_buffer(%({"fields":[["a","b"]],"bdy":"x"}))
        c.repeater_send
        host.statuses.last.should contain("unknown key \"bdy\"")
        host.statuses.last.should contain("nothing was sent")
        view.inflight?.should be_false
        select
        when origin.seen.receive then fail "a request reached the origin"
        when timeout(100.milliseconds)
        end
      end
    ensure
      origin.close
    end
  end

  # A row holds HTTP/1.1 request text; the document stored there would be read back as one.
  it "writes no repeater row: not on open, edit, send, leave or duplicate" do
    origin = FieldOrigin.new
    begin
      with_fl_session do |session, host|
        c = field_tab(host, "http://127.0.0.1:#{origin.port}")
        view = c.current_view.not_nil!
        view.replace_edit_buffer(HOSTILE_DOC)
        c.repeater_send
        receive_within(origin.seen)
        settle(c)
        c.commit.should be_true
        c.save_all.should be_true
        c.repeater_duplicate
        c.reconcile
        c.count.should eq(3) # a rowless tab outlives a reconcile
        rows = session.store.repeaters
        rows.size.should eq(1)
        String.new(rows.first.request).should eq(REQUEST)

        copy = c.current_view.not_nil!
        copy.same?(view).should be_false
        copy.field_list_mode?.should be_true
        copy.field_list.as(Gori::Repeater::FieldList).fields.should eq(HOSTILE_FIELDS)
      end
    ensure
      origin.close
    end
  end

  it "refuses every reader of a tab's HTTP/1.1 text" do
    with_fl_session do |_, host|
      c = field_tab(host)
      view = c.current_view.not_nil!
      view.focus_pane(:request)
      why = view.field_list_refusal.not_nil!
      expect_raises(Gori::Fuzz::ChainError, why) { view.request_bytes }
      view.minimize_refusal.should eq(why)
      view.pretty_print_request.should eq(why)
      view.transform_request(change_method: true).should contain(why)
      view.insert_graphql_introspection(false).should contain(why)
      view.redirect_hop.should eq(why)
      view.redirect_followable?.should be_false
      view.group_sendable?.should be_false
      view.markers_active?.should be_false
      before = view.request_text
      c.repeater_auto_mark
      c.repeater_mark_word
      c.repeater_insert_marker
      c.repeater_toggle_hex
      c.repeater_toggle_auto_content_length
      c.repeater_send_group
      host.statuses.last.should contain(why)
      view.request_hex?.should be_false
      view.auto_content_length?.should be_false
      view.request_text.should eq(before)
      c.repeater_open_field_list
      host.statuses.last.should contain("one already")
      c.count.should eq(2)
    end
  end

  it "counts field lists, and no saved tab, as lost on exit" do
    with_fl_session do |_, host|
      c = field_tab(host)
      c.count.should eq(2)
      c.temporary_session_count.should eq(1)
      c.repeater_duplicate
      c.temporary_session_count.should eq(2)
    end
  end

  it "refuses a race that marks a field list instead of racing its HTTP/1.1 form" do
    with_fl_session do |_, host|
      c = field_tab(host)
      c.toggle_subtab_mark(0)
      c.toggle_subtab_mark(1)
      c.repeater_send_race
      host.statuses.last.should contain("no HTTP/1.1 request text")
    end
  end

  it "moves between HTTP/2 and HTTP/3 only, leaving the document alone" do
    with_fl_session do |_, host|
      c = field_tab(host, "https://127.0.0.1:9")
      view = c.current_view.not_nil!
      doc = view.request_text
      next unless Gori::Proxy::Quic::AVAILABLE
      c.repeater_toggle_http2
      {view.http2?, view.http3?}.should eq({false, true})
      c.repeater_toggle_http3
      {view.http2?, view.http3?}.should eq({true, false})
      view.request_text.should eq(doc)
    end
  end

  it "takes `§`, `$` and a paste as literal text" do
    with_fl_session do |_, host|
      c = field_tab(host)
      view = c.current_view.not_nil!
      view.replace_edit_buffer(%([["a", "b"]]))
      view.focus_pane(:request)
      view.enter_request_insert!
      view.edit_paste("§x¦y§").should be_true
      view.edit_insert('§')
      view.request_text.should eq(%(§x¦y§§[["a", "b"]]))
    end
  end

  it "restores a past send as the document that was sent" do
    origin = FieldOrigin.new
    begin
      with_fl_session do |_, host|
        c = field_tab(host, "http://127.0.0.1:#{origin.port}")
        view = c.current_view.not_nil!
        view.replace_edit_buffer(HOSTILE_DOC)
        c.repeater_send
        receive_within(origin.seen)
        settle(c)
        view.replace_edit_buffer("[]")
        entry = view.send_history.first
        view.field_list_summary(entry.request).not_nil!.should start_with("GET / HTTP/1.1\\r\\n")
        c.restore_send(view, entry)
        view.field_list.as(Gori::Repeater::FieldList).fields.should eq(HOSTILE_FIELDS)
      end
    ensure
      origin.close
    end
  end

  # An ordinary tab's snapshot keeps `$ENV.X` as the token. This document holds its value, and the
  # snapshot is written to the project database.
  it "keeps resolved $ENV values out of the UI state it publishes" do
    saved = Gori::Settings.env_vars
    Gori::Settings.env_vars = [{"SECRET", "hunter2-value"}]
    begin
      with_env_syntax(Gori::Env::Syntax::Namespaced) do
        with_fl_session do |_, host|
          c = field_tab(host, request: "GET /k/$ENV.SECRET/§$ENV.SECRET¦base64-encode§ HTTP/1.1\r\nHost: a\r\nX-Key: $ENV.SECRET\r\n\r\n")
          encoded = Base64.strict_encode("hunter2-value")
          c.current_view.not_nil!.request_text.should contain(encoded)
          c.toggle_subtab_mark(1)
          c.current_view.not_nil!.request_text.should contain("hunter2-value") # what `^R` sends
          snap = JSON.build { |j| c.write_mcp_context(j) }
          marks = JSON.build { |j| c.write_mcp_selection(j) }
          marks.should contain("field list")
          {snap, marks}.each do |published|
            published.should_not contain("hunter2")
            published.should_not contain(encoded)
          end
          active = JSON.parse(snap)["active"]
          active["field_list_mode"].as_bool.should be_true
          active["request"]?.should be_nil
          active["summary"].as_s.should eq("field list")
        end
      end
    ensure
      Gori::Settings.env_vars = saved
    end
  end

  it "refuses the tabs whose request is not one HTTP message" do
    view = RepeaterView.new
    view.load_blank
    view.focus_pane(:request)
    view.toggle_request_hex
    view.field_list_seed.should eq("hex mode active — leave it first")

    group = RepeaterView.new
    group.restore("http://a.test", "GET /1 HTTP/1.1\r\nHost: a\r\n\r\n\n%%%\nGET /2 HTTP/1.1\r\nHost: a\r\n\r\n", false, false)
    group.field_list_seed.as(String).should contain("%%%")

    ws = RepeaterView.new
    ws.restore("http://a.test", "GET / HTTP/1.1\r\nHost: a\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
                                "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n", false, false)
    ws.field_list_seed.as(String).should contain("WebSocket")
  end

  it "draws SEND and the mode chip where a click finds them" do
    with_fl_session do |_, host|
      view = field_tab(host).current_view.not_nil!
      rect = Rect.new(0, 0, 120, 24)
      b = MemoryBackend.new(rect.w, rect.h)
      view.render(Screen.new(b), rect)
      y = (0...rect.h).find! { |r| b.row(r).includes?("FIELD LIST") }
      row = b.row(y)
      row.should_not contain("AUTO-LEN")
      view.chrome_hit(rect, row.index(" SEND ").not_nil! + 1, y).should eq(:send)
      view.chrome_hit(rect, row.index(" READ ").not_nil! + 1, y).should eq(:mode)
    end
  end
end
