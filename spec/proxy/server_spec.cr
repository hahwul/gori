require "../spec_helper"
require "socket"
require "log/spec" # `Log.capture` — the once-per-connection latch in #745 is a LOG-rate claim

# Records captured flows in memory so the proxy can be tested without a DB.
private class RecordingSink < Gori::Proxy::FlowSink
  getter requests = [] of Gori::Store::CapturedRequest
  getter responses = [] of Gori::Store::CapturedResponse

  def initialize(@done : Channel(Nil))
    @next_id = 0_i64
  end

  def on_request(req : Gori::Store::CapturedRequest) : Int64
    @requests << req
    @next_id += 1
  end

  def on_response(resp : Gori::Store::CapturedResponse) : Nil
    @responses << resp
    @done.send(nil)
  end

  def on_ws_message(flow_id : Int64, direction : String, opcode : Int32, payload : Bytes,
                    shape : Gori::Proxy::WS::Shape = Gori::Proxy::WS::Shape::DEFAULT) : Nil
  end
end

private class StopAfterResponse < RecordingSink
  property stop : Proc(Nil)?

  def on_response(resp : Gori::Store::CapturedResponse) : Nil
    super
    @stop.try(&.call) if responses.size == 1
  end
end

# A fixed Match&Replace rewriter for exercising the ClientConn head-rewrite hook
# without a Store/Rules engine.
private class StubRewriter < Gori::Proxy::HeadRewriter
  def rewrite_request(head : Bytes, host : String) : Bytes
    String.new(head).gsub("/hello", "/hi").to_slice
  end

  def rewrite_response(head : Bytes, host : String) : Bytes
    String.new(head).gsub("200 OK", "200 YO").to_slice
  end
end

# A Match&Replace rewriter that rewrites request AND response BODIES (the entity
# form), for exercising the buffer + re-frame path. Both replacements CHANGE the
# body length so the test can prove Content-Length is re-synced. Heads pass through.
private class BodyRewriter < Gori::Proxy::HeadRewriter
  def rewrite_request(head : Bytes, host : String) : Bytes
    head
  end

  def rewrite_response(head : Bytes, host : String) : Bytes
    head
  end

  def rewrites_request_body_for_host?(host : String) : Bool
    true
  end

  def rewrites_response_body_for_host?(host : String) : Bool
    true
  end

  def rewrite_request_body(entity : Bytes, host : String) : Bytes
    String.new(entity).gsub("ping", "PONG!").to_slice
  end

  def rewrite_response_body(entity : Bytes, host : String) : Bytes
    String.new(entity).gsub("SECRET", "[HIDDEN]").to_slice
  end
end

# A response-body rewriter that replaces the WHOLE entity unconditionally — the stand-in for a
# rule whose pattern hits a compressed stream by byte-coincidence (a short or binary-ish needle
# against a DEFLATE stream needs no more than that). Because it can never "find nothing", any
# rewrite at all is visible, so a test can tell "the gate refused" from "the rule didn't match".
private class AlwaysBodyRewriter < Gori::Proxy::HeadRewriter
  def rewrite_request(head : Bytes, host : String) : Bytes
    head
  end

  def rewrite_response(head : Bytes, host : String) : Bytes
    head
  end

  def rewrites_response_body_for_host?(host : String) : Bool
    true
  end

  def rewrite_response_body(entity : Bytes, host : String) : Bytes
    "CLOBBERED".to_slice
  end
end

# A Match&Replace rewriter that SHRINKS the request head's Content-Length (a footgun rule,
# or a deliberate one) without touching the body. The body streams untouched (P6), so unless
# the head is re-synced the wire head declares fewer bytes than gori forwards — the leftover
# tail then smuggles as a second request at the origin (#403).
private class RequestCLShrinkRewriter < Gori::Proxy::HeadRewriter
  def rewrite_request(head : Bytes, host : String) : Bytes
    String.new(head).gsub(/Content-Length: \d+/, "Content-Length: 4").to_slice
  end

  def rewrite_response(head : Bytes, host : String) : Bytes
    head
  end
end

# The response-side counterpart: shrink the response head's Content-Length. Without a re-sync
# the client is handed a head declaring fewer bytes than the body that follows (response split).
private class ResponseCLShrinkRewriter < Gori::Proxy::HeadRewriter
  def rewrite_request(head : Bytes, host : String) : Bytes
    head
  end

  def rewrite_response(head : Bytes, host : String) : Bytes
    String.new(head).gsub(/Content-Length: \d+/, "Content-Length: 2").to_slice
  end
end

# Reads from a socket until `marker` appears (or the read times out / EOFs),
# returning everything read so far. Used to frame one response off a keep-alive
# connection without consuming the next one.
private def read_until(io : IO, marker : String) : String
  buf = IO::Memory.new
  chunk = Bytes.new(4096)
  loop do
    n = io.read(chunk)
    break if n == 0
    buf.write(chunk[0, n])
    break if buf.to_s.includes?(marker)
  end
  buf.to_s
rescue
  buf.to_s
end

# A minimal origin server. For each connection: reads the request head, records
# the request-line it saw, and replies with `body` (Connection: close).
private def start_origin(body : String, seen : Channel(String)) : Int32
  origin = TCPServer.new("127.0.0.1", 0)
  port = origin.local_address.port
  spawn do
    while conn = origin.accept?
      head = Gori::Proxy::Codec::Http1.read_head(conn)
      request_line = head ? String.new(head).lines.first : ""
      seen.send(request_line)
      conn << "HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n" << body
      conn.flush
      conn.close
    end
  end
  port
end

# A PERSISTENT origin: same as start_origin, but it answers `Content-Length` with no
# `Connection` field at all and keeps the socket open. Needed wherever the assertion is about
# gori's OWN keep-alive decision — `start_origin`'s `Connection: close` propagates into
# `keep_alive?` and would close the client leg whatever the request said.
private def start_keepalive_origin(body : String, seen : Channel(String)) : Int32
  origin = TCPServer.new("127.0.0.1", 0)
  port = origin.local_address.port
  spawn do
    # `spawn_with`, never `spawn do … conn … end`: the block would close over the LOOP
    # VARIABLE, which the next `accept?` reassigns before the fiber runs (see spec_helper).
    # This helper is the KEEP-ALIVE origin, so a second leg to it is the normal case and the
    # trap is live — both fibers would then serve the second socket while the first is never
    # read, and the client on it blocks until the GC finalises the orphan.
    while accepted = origin.accept?
      spawn_with(accepted) do |conn|
        while head = Gori::Proxy::Codec::Http1.read_head(conn)
          seen.send(String.new(head).lines.first)
          conn << "HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\n\r\n" << body
          conn.flush
        end
      rescue
      ensure
        conn.close rescue nil
      end
    end
  end
  port
end

# An origin that reads the request BODY (per its framing) and reports it on `seen_body`,
# then replies with `resp_body`. `chunked` frames the reply as Transfer-Encoding: chunked
# (one chunk) so the response-body M&R path exercises de-chunk → re-frame.
private def start_body_origin(resp_body : String, seen_body : Channel(String), chunked : Bool = false,
                              content_type : String? = nil) : Int32
  origin = TCPServer.new("127.0.0.1", 0)
  port = origin.local_address.port
  spawn do
    while conn = origin.accept?
      head = Gori::Proxy::Codec::Http1.read_head(conn)
      if head
        req = Gori::Proxy::Codec::Http1.parse_request_head(head)
        framing, len = Gori::Proxy::Codec::Body.request_framing(req)
        body = Gori::Proxy::Codec::Body.read(conn, framing, len)
        seen_body.send(body ? String.new(body) : "")
      else
        seen_body.send("")
      end
      if chunked
        conn << "HTTP/1.1 200 OK\r\n"
        conn << "Content-Type: #{content_type}\r\n" if content_type
        conn << "Transfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
        conn << resp_body.bytesize.to_s(16) << "\r\n" << resp_body << "\r\n0\r\n\r\n"
      else
        conn << "HTTP/1.1 200 OK\r\n"
        conn << "Content-Type: #{content_type}\r\n" if content_type
        conn << "Content-Length: #{resp_body.bytesize}\r\nConnection: close\r\n\r\n" << resp_body
      end
      conn.flush
      conn.close
    end
  end
  port
end

# An origin whose body is compressed by a TRANSFER coding and carries NO Content-Encoding:
# `Transfer-Encoding: gzip, chunked` is legal (RFC 9112 §6.1) and frames as chunked, so the
# response IS buffered for Match&Replace — the shape #740 is about. Returns the port and the
# exact wire body (chunk framing around the gzip stream) the client must receive back.
private def start_te_gzip_origin(plain : String, seen : Channel(String)) : {Int32, Bytes}
  gz = IO::Memory.new
  Compress::Gzip::Writer.open(gz) { |w| w.print(plain) }
  compressed = gz.to_slice
  wire = IO::Memory.new
  wire << compressed.size.to_s(16) << "\r\n"
  wire.write(compressed)
  wire << "\r\n0\r\n\r\n"
  origin = TCPServer.new("127.0.0.1", 0)
  port = origin.local_address.port
  wire_body = wire.to_slice
  spawn do
    while conn = origin.accept?
      Gori::Proxy::Codec::Http1.read_head(conn)
      seen.send("hit")
      conn << "HTTP/1.1 200 OK\r\nTransfer-Encoding: gzip, chunked\r\nConnection: close\r\n\r\n"
      conn.write(wire_body)
      conn.flush
      conn.close
    end
  end
  {port, wire_body}
end

# A KEEP-ALIVE origin whose every response is `Content-Encoding: gzip` under a Content-Length
# — the ordinary compressed response, and (unlike `start_te_gzip_origin`'s `Connection: close`)
# one that lets several exchanges ride a single client connection, which is what the
# once-per-connection log latch is keyed on. Returns the port and the exact compressed entity.
private def start_gzip_origin(plain : String) : {Int32, Bytes}
  gz = IO::Memory.new
  Compress::Gzip::Writer.open(gz) { |w| w.print(plain) }
  compressed = gz.to_slice
  origin = TCPServer.new("127.0.0.1", 0)
  port = origin.local_address.port
  spawn do
    while conn = origin.accept?
      # The CALL form, not `spawn do ... end`: a block would capture the loop variable and the
      # next `accept?` would reassign it under the running fiber (the hazard `TeardownLatch`
      # documents in client_conn.cr).
      spawn serve_gzip_keepalive(conn, compressed)
    end
  end
  {port, compressed}
end

# One keep-alive connection of `start_gzip_origin`: answer every head that arrives until the
# peer stops sending.
private def serve_gzip_keepalive(conn : TCPSocket, compressed : Bytes) : Nil
  while Gori::Proxy::Codec::Http1.read_head(conn)
    conn << "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Encoding: gzip\r\n"
    conn << "Content-Length: " << compressed.size << "\r\n\r\n"
    conn.write(compressed)
    conn.flush
  end
rescue
  # client/proxy gone mid-read — nothing left to answer
ensure
  conn.close rescue nil
end

# The rewriter shape #745's notice needs: a live RESPONSE body rule that also CLAIMS THE HOST.
# `Rules` derives both answers from one rule table, but the abstract seam has them as separate
# questions with `rewrites_body_for_host?` defaulting to FALSE — so a stub must say both, and
# `host_match: false` is a real rule table whose glob points somewhere else.
private class HostScopedBodyRewriter < Gori::Proxy::HeadRewriter
  def initialize(@host_match : Bool = true)
  end

  def rewrite_request(head : Bytes, host : String) : Bytes
    head
  end

  def rewrite_response(head : Bytes, host : String) : Bytes
    head
  end

  def rewrites_request_body_for_host?(host : String) : Bool
    @host_match
  end

  def rewrites_response_body_for_host?(host : String) : Bool
    @host_match
  end

  def rewrites_body_for_host?(host : String) : Bool
    @host_match
  end

  def rewrite_response_body(entity : Bytes, host : String) : Bytes
    String.new(entity).gsub("SECRET", "[HIDDEN]").to_slice
  end
end

# Read a whole response as BYTES. `gets_to_end` decodes to a String, which mangles a
# compressed body — and the point of the test below is that those bytes arrive untouched.
private def read_all_bytes(io : IO) : Bytes
  buf = IO::Memory.new
  begin
    IO.copy(io, buf)
  rescue
    # a reset/timeout still yields what arrived, exactly like read_until above
  end
  buf.to_slice
end

# True when the proxy hung up on `io` (EOF or reset); false when it answered or kept the leg
# open past the read timeout.
private def hung_up?(io : IO) : Bool
  io.gets.nil?
rescue IO::TimeoutError
  false
rescue IO::Error
  true
end

describe Gori::Proxy::Server do
  it "proxies an origin-form request and captures the flow byte-exact (P7)" do
    seen = Channel(String).new(1)
    done = Channel(Nil).new(1)
    origin_port = start_origin("Hello!", seen)

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink)
    proxy.start

    client = TCPSocket.new("127.0.0.1", proxy.port)
    client << "GET /hello HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n"
    client.flush
    response = client.gets_to_end
    client.close

    done.receive # response captured
    proxy.stop

    response.should contain("200 OK")
    response.should contain("Hello!")
    seen.receive.should eq("GET /hello HTTP/1.1") # origin saw origin-form

    sink.requests.size.should eq(1)
    req = sink.requests.first
    req.method.should eq("GET")
    req.target.should eq("/hello")
    req.host.should eq("127.0.0.1")
    req.port.should eq(origin_port)
    req.scheme.should eq("http")

    sink.responses.size.should eq(1)
    resp = sink.responses.first
    resp.status.should eq(200)
    resp.state.should eq(Gori::Store::FlowState::Complete)
    String.new(resp.head).should contain("200 OK")
    String.new(resp.body.not_nil!).should eq("Hello!")
  end

  it "captures a malformed request-line without corrupting target/version (R1-4)" do
    seen = Channel(String).new(1)
    done = Channel(Nil).new(1)
    origin_port = start_origin("ok", seen)

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink)
    proxy.start

    client = TCPSocket.new("127.0.0.1", proxy.port)
    # Unencoded space in the target => 5-token request-line (malformed).
    client << "GET /search?q=raw proxy test HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n"
    client.flush
    client.gets_to_end
    client.close

    done.receive
    proxy.stop

    # Forwarded byte-exact (P7): host came from the Host header, not the mis-sliced target.
    seen.receive.should eq("GET /search?q=raw proxy test HTTP/1.1")

    sink.requests.size.should eq(1)
    req = sink.requests.first
    req.method.should eq("GET")
    req.target.should eq("GET /search?q=raw proxy test HTTP/1.1") # verbatim, not truncated
    req.http_version.should eq("")                                # not the garbage 'proxy' token
  end

  it "records a non-HTTP connection as a visible error flow naming tls_passthrough, without hanging (#729)" do
    done = Channel(Nil).new(1)
    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink)
    proxy.start

    client = TCPSocket.new("127.0.0.1", proxy.port)
    client.write(Bytes[0x10, 0x0c, 0x00, 0x04, 0x4d, 0x51, 0x54, 0x54, 0x04]) # MQTT CONNECT preface
    client.flush
    client.gets_to_end # no HTTP response is written; the connection closes
    client.close

    done.receive # the non-HTTP flow was recorded rather than a 30s silent hang
    proxy.stop

    sink.requests.size.should eq(1)
    sink.responses.size.should eq(1)
    resp = sink.responses.first
    resp.state.should eq(Gori::Store::FlowState::Error)
    msg = resp.error.not_nil!
    msg.should contain("not an HTTP request")
    # ONE byte, named as one. The detector stops ON the first non-token octet — that is the
    # point of #729 — so the nine bytes the client wrote are not what gori read, and the `MQTT`
    # at offset 4 never arrives here. The message used to say `bytes 10` for exactly this
    # single octet: a plural over a one-item hex list, where `10` also reads as decimal ten.
    msg.should contain("the byte 0x10")
    # Narrow on purpose: a bare `should_not contain("bytes ")` also pinned the REMEDY sentence,
    # so rewording that unrelated half would fail this example for the wrong reason.
    msg.should_not contain("bytes 0x10")
    msg.should contain("tls_passthrough") # the remedy the operator would never find
  end

  it "records a raw TLS ClientHello sent to the cleartext port as a non-HTTP flow (#729)" do
    done = Channel(Nil).new(1)
    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink)
    proxy.start

    client = TCPSocket.new("127.0.0.1", proxy.port)
    client.write(Bytes[0x16, 0x03, 0x01, 0x02, 0x00, 0x01]) # TLS handshake record
    client.flush
    client.gets_to_end
    client.close

    done.receive
    proxy.stop

    resp = sink.responses.first
    resp.state.should eq(Gori::Store::FlowState::Error)
    resp.error.not_nil!.should contain("not an HTTP request")
    resp.error.not_nil!.should contain("the byte 0x16") # the ClientHello's type byte, alone
  end

  # The counterpart to the detector's narrowness (P7): a deliberately malformed request line —
  # version fuzzing, a parser differential — must still be FORWARDED, never refused as non-HTTP.
  it "still forwards a request whose version token is malformed, instead of calling it non-HTTP (#729)" do
    seen = Channel(String).new(1)
    done = Channel(Nil).new(1)
    origin_port = start_origin("ok", seen)
    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink)
    proxy.start

    client = TCPSocket.new("127.0.0.1", proxy.port)
    client << "GET /fuzzed HTTP/1.10\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n"
    client.flush
    client.gets_to_end
    client.close

    done.receive
    proxy.stop

    seen.receive.should eq("GET /fuzzed HTTP/1.10") # reached the origin byte-exact
    sink.responses.first.state.should eq(Gori::Store::FlowState::Complete)
  end

  it "still serves a normal HTTP request whose head arrives one byte at a time (non-HTTP guard is first-line only)" do
    seen = Channel(String).new(1)
    done = Channel(Nil).new(1)
    origin_port = start_origin("Drip!", seen)
    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink)
    proxy.start

    client = TCPSocket.new("127.0.0.1", proxy.port)
    "GET /drip HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n".each_byte do |b|
      client.write_byte(b)
      client.flush
    end
    client.gets_to_end
    client.close

    done.receive
    proxy.stop

    sink.requests.size.should eq(1)
    sink.requests.first.target.should eq("/drip") # classified HTTP, forwarded normally
    sink.responses.first.state.should eq(Gori::Store::FlowState::Complete)
  end

  it "start(fallback: true) binds a different port when the requested one is taken" do
    blocker = TCPServer.new("127.0.0.1", 0)
    taken = blocker.local_address.port
    sink = RecordingSink.new(Channel(Nil).new(1))

    proxy = Gori::Proxy::Server.new("127.0.0.1", taken, sink)
    proxy.start(fallback: true)
    proxy.listening?.should be_true
    proxy.port.should_not eq(taken) # fell back to a free port
    proxy.stop
    blocker.close
  end

  {% if flag?(:win32) %}
    it "accepts IPv4 and IPv6 connections on a Windows IPv6 wildcard before and after rebinding" do
      sink = RecordingSink.new(Channel(Nil).new(1))
      proxy = Gori::Proxy::Server.new("::", 0, sink)
      begin
        proxy.start
        tcp_port_accepts?("127.0.0.1", proxy.port).should be_true
        tcp_port_accepts?("::1", proxy.port).should be_true

        proxy.rebind("0:0:0:0:0:0:0:0", 0)
        tcp_port_accepts?("127.0.0.1", proxy.port).should be_true
        tcp_port_accepts?("::1", proxy.port).should be_true
      ensure
        proxy.stop
      end
    end
  {% end %}

  it "recognizes an OS-assigned port without treating a later zero as the fixed port" do
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, RecordingSink.new(Channel(Nil).new(1)))
    proxy.start
    proxy.matches_bind?("127.0.0.1", 0).should be_true
    proxy.matches_bind?("0.0.0.0", 0).should be_false
    port = proxy.port
    proxy.matches_bind?("127.0.0.1", port).should be_false
    proxy.rebind("127.0.0.1", port)
    proxy.matches_bind?("127.0.0.1", 0).should be_false
    proxy.rebind("0.0.0.0", port)
    proxy.matches_bind?("0.0.0.0", 0).should be_false
    proxy.matches_bind?("0.0.0.0", port).should be_true
    proxy.stop
    proxy.rebind("127.0.0.1", 0)
    proxy.start
    proxy.matches_bind?("127.0.0.1", 0).should be_true
  ensure
    proxy.try(&.stop)
  end

  it "changes between loopback and wildcard on the same port" do
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, RecordingSink.new(Channel(Nil).new(1)))
    proxy.start
    port = proxy.port
    proxy.rebind("0.0.0.0", port)
    proxy.host.should eq("0.0.0.0")
    proxy.port.should eq(port)
    tcp_port_accepts?("127.0.0.1", port).should be_true
    proxy.rebind("127.0.0.1", port)
    proxy.host.should eq("127.0.0.1")
    tcp_port_accepts?("127.0.0.1", port).should be_true
  ensure
    proxy.try(&.stop)
  end

  it "keeps an accepted keep-alive connection working across a same-port IP change" do
    seen = Channel(String).new(2)
    done = Channel(Nil).new(2)
    origin_port = start_keepalive_origin("still connected", seen)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, RecordingSink.new(done))
    proxy.start
    client = TCPSocket.new("127.0.0.1", proxy.port)
    client.read_timeout = 5.seconds
    2.times do |i|
      proxy.rebind("0.0.0.0", proxy.port) if i == 1
      client << "GET /#{i} HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n"
      client.flush
      head = String.build do |io|
        while line = client.gets("\r\n", chomp: false)
          io << line
          break if line == "\r\n"
        end
      end
      head.should contain("200 OK")
      String.new(Bytes.new(15).tap { |bytes| client.read_fully(bytes) }).should eq("still connected")
      done.receive
      seen.receive
    end
  ensure
    client.try(&.close)
    proxy.try(&.stop)
  end

  it "keeps the old listener when another process prevents a same-port wildcard bind" do
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, RecordingSink.new(Channel(Nil).new(1)))
    proxy.start
    port = proxy.port
    occupied = TCPServer.new("127.0.0.2", port)
    expect_raises(Socket::BindError) { proxy.rebind("0.0.0.0", port) }
    proxy.host.should eq("127.0.0.1")
    proxy.port.should eq(port)
    proxy.listening?.should be_true
    tcp_port_accepts?("127.0.0.1", port).should be_true
  ensure
    occupied.try(&.close)
    proxy.try(&.stop)
  end

  it "leaves an identical fixed bind alone" do
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, RecordingSink.new(Channel(Nil).new(1)))
    proxy.start
    proxy.rebind(proxy.host, proxy.port)
    proxy.listening?.should be_true
    tcp_port_accepts?(proxy.host, proxy.port).should be_true
  ensure
    proxy.try(&.stop)
  end

  it "rebind moves the listener to a new port, keeping the proxy functional" do
    seen = Channel(String).new(2)
    done = Channel(Nil).new(2)
    origin_port = start_origin("Rebound!", seen)

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink)
    proxy.start
    old_port = proxy.port

    c1 = TCPSocket.new("127.0.0.1", old_port)
    c1 << "GET /a HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n"
    c1.flush
    c1.gets_to_end
    c1.close
    done.receive
    seen.receive

    proxy.rebind("127.0.0.1", 0)
    new_port = proxy.port

    c2 = TCPSocket.new("127.0.0.1", new_port) # new listener serves
    c2 << "GET /b HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n"
    c2.flush
    response = c2.gets_to_end
    c2.close
    done.receive
    seen.receive
    proxy.stop

    response.should contain("Rebound!")
    # old port is no longer listening (skip the rare OS ephemeral-port reuse case)
    tcp_port_accepts?("127.0.0.1", old_port).should be_false if new_port != old_port
  end

  it "stop ends connections it already accepted, keep-alive and CONNECT tunnel alike" do
    # Capture-off and a project switch both come here. Stopping only the accept socket left a
    # browser's open connections proxied and recorded by the stopped session.
    seen = Channel(String).new(4)
    done = Channel(Nil).new(4)
    origin_port = start_keepalive_origin("ok", seen)
    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink)
    proxy.start

    keep = TCPSocket.new("127.0.0.1", proxy.port)
    keep.read_timeout = 5.seconds
    keep << "GET /one HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n"
    keep.flush
    read_until(keep, "ok").should contain("200 OK")
    done.receive

    tunnel = TCPSocket.new("127.0.0.1", proxy.port)
    tunnel.read_timeout = 5.seconds
    tunnel << "CONNECT 127.0.0.1:#{origin_port} HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n"
    tunnel.flush
    read_until(tunnel, "\r\n\r\n").should contain("200")

    proxy.stop

    # Both legs see the proxy hang up instead of carrying another request.
    keep << "GET /two HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n" rescue nil
    keep.flush rescue nil
    hung_up?(keep).should be_true
    hung_up?(tunnel).should be_true
    sink.requests.map(&.target).should eq(["/one"])
    seen.receive.should eq("GET /one HTTP/1.1")
    keep.close
    tunnel.close
  end

  it "relays a CONNECT reply produced after the client shuts down writes" do
    listener = TCPServer.new("127.0.0.1", 0)
    upstream_port = listener.local_address.port
    received = Channel(String).new(1)
    spawn do
      origin = listener.accept
      origin.read_timeout = 5.seconds
      received.send(origin.gets_to_end)
      origin << "tunnel reply"
      origin.flush
      origin.close_write
    rescue IO::Error
    ensure
      origin.try(&.close)
    end

    sink = RecordingSink.new(Channel(Nil).new(1))
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink)
    proxy.start
    client = TCPSocket.new("127.0.0.1", proxy.port)
    client.read_timeout = 5.seconds
    client << "CONNECT 127.0.0.1:#{upstream_port} HTTP/1.1\r\nHost: 127.0.0.1:#{upstream_port}\r\n\r\n"
    client.flush
    read_until(client, "\r\n\r\n").should contain("200 Connection Established")
    client << "tunnel request"
    client.flush
    client.close_write
    receive_within(received, 5, "the tunneled request followed by FIN").should eq("tunnel request")
    client.gets_to_end.should eq("tunnel reply")
  ensure
    client.try(&.close)
    proxy.try(&.stop)
    listener.try(&.close)
  end

  it "abandons a held request on a reused connection when the listener stops" do
    with_store do |store|
      interceptor = Gori::Interceptor.new(Gori::Scope.load(store))
      origin = TCPServer.new("127.0.0.1", 0)
      origin_port = origin.local_address.port
      ended = Channel(Bool).new(1)
      spawn do
        conn = origin.accept
        conn.read_timeout = 5.seconds
        Gori::Proxy::Codec::Http1.read_head(conn)
        conn << "HTTP/1.1 204 No Content\r\n\r\n"
        conn.flush
        ended.send(conn.read_byte.nil?)
      rescue IO::Error
        ended.send(false)
      ensure
        conn.try(&.close)
      end

      done = Channel(Nil).new(2)
      sink = RecordingSink.new(done)
      proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink, interceptor: interceptor)
      proxy.start
      client = TCPSocket.new("127.0.0.1", proxy.port)
      client.read_timeout = 5.seconds
      client << "GET /first HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n"
      client.flush
      Gori::Proxy::Codec::Http1.read_head(client).should eq("HTTP/1.1 204 No Content\r\n\r\n".to_slice)
      receive_within(done, 3, "the first response to be captured")

      interceptor.toggle
      client << "POST /held HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\nContent-Length: 4\r\n\r\nbody"
      client.flush
      deadline = Time.instant + 3.seconds
      while interceptor.pending.empty? && Time.instant < deadline
        sleep 10.milliseconds
      end
      item = interceptor.pending.first

      proxy.stop
      receive_within(done, 3, "the held request to be aborted")
      receive_within(ended, 3, "the parked upstream to close without another request").should be_true
      interceptor.pending.should be_empty
      interceptor.forward(item.id).should be_false
      sink.requests.last.body.should eq("body".to_slice)
      sink.responses.last.state.should eq(Gori::Store::FlowState::Aborted)
      sink.responses.last.error.should eq("capture stopped while holding the request at intercept")
    ensure
      interceptor.try { |ic| ic.pending.each { |pending| ic.drop(pending.id) } }
      client.try(&.close)
      proxy.try(&.stop)
      origin.try(&.close)
    end
  end

  it "leaves a pipelined request unsent if the listener stops after the first response" do
    origin = TCPServer.new("127.0.0.1", 0)
    origin_port = origin.local_address.port
    next_head = Channel(Bytes?).new(1)
    spawn do
      conn = origin.accept
      conn.read_timeout = 5.seconds
      Gori::Proxy::Codec::Http1.read_head(conn)
      conn << "HTTP/1.1 204 No Content\r\n\r\n"
      conn.flush
      next_head.send(Gori::Proxy::Codec::Http1.read_head(conn))
    ensure
      conn.try(&.close)
    end

    sink = StopAfterResponse.new(Channel(Nil).new(2))
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink)
    sink.stop = -> { proxy.stop }
    proxy.start
    client = TCPSocket.new("127.0.0.1", proxy.port)
    client.read_timeout = 5.seconds
    client << "GET /first HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n" \
              "GET /buffered HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n"
    client.flush
    Gori::Proxy::Codec::Http1.read_head(client).should eq("HTTP/1.1 204 No Content\r\n\r\n".to_slice)
    receive_within(next_head, 3, "the upstream to close").should be_nil
    sink.requests.map(&.target).should eq(["/first"])
  ensure
    client.try(&.close)
    proxy.try(&.stop)
    origin.try(&.close)
  end

  it "finishes a pending exchange when the listener stops while the origin is silent" do
    listener = TCPServer.new("127.0.0.1", 0)
    origin_port = listener.local_address.port
    seen = Channel(Nil).new(1)
    ended = Channel(Bool).new(1)
    spawn do
      origin = listener.accept
      origin.read_timeout = 5.seconds
      Gori::Proxy::Codec::Http1.read_head(origin)
      seen.send(nil)
      ended.send(origin.read_byte.nil?)
    rescue IO::Error
      ended.send(false)
    ensure
      origin.try(&.close)
    end

    done = Channel(Nil).new(1)
    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink)
    proxy.start
    client = TCPSocket.new("127.0.0.1", proxy.port)
    client << "GET /waiting HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n"
    client.flush
    receive_within(seen, 3, "the origin to receive the request")

    proxy.stop
    receive_within(done, 3, "the pending exchange to finish")
    receive_within(ended, 3, "the silent upstream to close").should be_true
    sink.responses.first.state.should eq(Gori::Store::FlowState::Error)
    sink.responses.first.error.should eq("proxy stopped before response")
  ensure
    client.try(&.close)
    proxy.try(&.stop)
    listener.try(&.close)
  end

  {false, true}.each do |already_draining|
    it "reaps an idle CONNECT tunnel when stopped #{already_draining ? "during" : "before"} the half-close drain" do
      listener = TCPServer.new("127.0.0.1", 0)
      upstream_port = listener.local_address.port
      proxy = Gori::Proxy::Server.new("127.0.0.1", 0, RecordingSink.new(Channel(Nil).new(1)), max_connections: 1)
      proxy.start
      client = TCPSocket.new("127.0.0.1", proxy.port)
      client.read_timeout = 5.seconds
      client << "CONNECT 127.0.0.1:#{upstream_port} HTTP/1.1\r\nHost: 127.0.0.1:#{upstream_port}\r\n\r\n"
      client.flush
      origin = listener.accept
      origin.read_timeout = 5.seconds
      read_until(client, "\r\n\r\n").should contain("200 Connection Established")

      if already_draining
        client.close_write
        origin.gets_to_end.should be_empty
      end
      proxy.stop

      deadline = Time.instant + 3.seconds
      while proxy.active_clients? && Time.instant < deadline
        sleep 10.milliseconds
      end
      proxy.active_clients?.should be_false
    ensure
      client.try(&.close)
      origin.try(&.close)
      proxy.try(&.stop)
      listener.try(&.close)
    end
  end

  it "stop(drop_clients: false) leaves accepted connections running (listener reconcile)" do
    seen = Channel(String).new(4)
    done = Channel(Nil).new(4)
    origin_port = start_keepalive_origin("ok", seen)
    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink)
    proxy.start

    keep = TCPSocket.new("127.0.0.1", proxy.port)
    keep.read_timeout = 5.seconds
    keep << "GET /one HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n"
    keep.flush
    read_until(keep, "ok")
    done.receive

    proxy.stop(drop_clients: false)
    keep << "GET /two HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n"
    keep.flush
    read_until(keep, "ok").should contain("200 OK")
    done.receive
    sink.requests.map(&.target).should eq(["/one", "/two"])
    keep.close
  end

  it "releases its connection slot after each connection (bounded concurrency)" do
    # cap of 1: each sequential request must release its slot or the next would
    # block forever. Three back-to-back requests all completing proves release.
    seen = Channel(String).new(4)
    done = Channel(Nil).new(4)
    origin_port = start_origin("ok", seen)

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink, max_connections: 1)
    proxy.start

    3.times do
      client = TCPSocket.new("127.0.0.1", proxy.port)
      client << "GET /hello HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n"
      client.flush
      client.gets_to_end.should contain("ok")
      client.close
      done.receive # this flow's response was captured before we move on
    end
    proxy.stop
    sink.responses.size.should eq(3)
  end

  it "drops connections waiting for a slot when capture stops" do
    seen = Channel(String).new(4)
    done = Channel(Nil).new(4)
    origin_port = start_keepalive_origin("ok", seen)
    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink, max_connections: 1)
    proxy.start

    keep = TCPSocket.new("127.0.0.1", proxy.port)
    keep.read_timeout = 5.seconds
    keep << "GET /active HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n"
    keep.flush
    read_until(keep, "ok").should contain("200 OK")
    receive_within(done, 5, "the active flow to finish")

    queued = TCPSocket.new("127.0.0.1", proxy.port)
    queued.read_timeout = 5.seconds
    queued << "GET /queued HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n"
    queued.flush
    # Let the accept fiber see the queued connection while the active one still owns the slot.
    sleep 20.milliseconds

    proxy.stop

    hung_up?(keep).should be_true
    hung_up?(queued).should be_true
    sink.requests.map(&.target).should eq(["/active"])
  ensure
    proxy.try(&.stop)
    keep.try(&.close)
    queued.try(&.close)
  end

  it "drops connections waiting on the old listener when rebinding at capacity" do
    seen = Channel(String).new(4)
    done = Channel(Nil).new(4)
    origin_port = start_keepalive_origin("ok", seen)
    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink, max_connections: 1)
    proxy.start

    keep = TCPSocket.new("127.0.0.1", proxy.port)
    keep.read_timeout = 5.seconds
    keep << "GET /active HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n"
    keep.flush
    read_until(keep, "ok").should contain("200 OK")
    receive_within(done, 5, "the active flow to finish")

    queued = TCPSocket.new("127.0.0.1", proxy.port)
    queued.read_timeout = 1.second
    sleep 20.milliseconds
    proxy.rebind("127.0.0.1", 0)

    hung_up?(queued).should be_true
    keep << "GET /continued HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n"
    keep.flush
    read_until(keep, "ok").should contain("200 OK")
    receive_within(done, 5, "the existing connection to finish another flow")
    keep.close

    fresh = TCPSocket.new("127.0.0.1", proxy.port)
    fresh.read_timeout = 5.seconds
    fresh << "GET /new HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n"
    fresh.flush
    read_until(fresh, "ok").should contain("200 OK")
    receive_within(done, 5, "the new listener to finish a flow")
    sink.requests.map(&.target).should eq(["/active", "/continued", "/new"])
  ensure
    proxy.try(&.stop)
    keep.try(&.close)
    queued.try(&.close)
    fresh.try(&.close)
  end

  it "rewrites an absolute-form (forward-proxy) target to origin-form upstream" do
    seen = Channel(String).new(1)
    done = Channel(Nil).new(1)
    origin_port = start_origin("ok", seen)

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink)
    proxy.start

    client = TCPSocket.new("127.0.0.1", proxy.port)
    client << "GET http://127.0.0.1:#{origin_port}/abs?x=1 HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n"
    client.flush
    client.gets_to_end
    client.close

    done.receive
    proxy.stop

    seen.receive.should eq("GET /abs?x=1 HTTP/1.1") # rewritten to origin-form
    # but the captured request preserves the original absolute-form target (P7)
    sink.requests.first.target.should eq("http://127.0.0.1:#{origin_port}/abs?x=1")
  end

  # RFC 3986 §3.1: a scheme is case-insensitive, and gori captures the request line verbatim,
  # so `GET HTTP://host/p` really does reach the forward-proxy branch. Reading it with a
  # case-SENSITIVE prefix pair sent it down the ORIGIN-FORM path instead: the dial then came
  # from the `Host` header while the absolute-form line stayed on the wire — so gori forwarded
  # a proxy-only request line to an origin, and `Url.request_url` (case-INSENSITIVE) handed
  # scope, Sandbox and History the OTHER authority. RFC 9112 §3.2.2 makes the absolute form
  # authoritative for a proxy; `Host` is to be ignored when it disagrees.
  it "routes an absolute-form target whose scheme is not lowercase by the URI, not Host" do
    # ONE channel for both origins, so whichever gori actually dialled reports its own request
    # line and the assertion can never deadlock on the origin that was skipped.
    seen = Channel(String).new(1)
    done = Channel(Nil).new(1)
    origin_port = start_origin("ok", seen)
    decoy_port = start_origin("decoy", seen)

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink)
    proxy.start

    client = TCPSocket.new("127.0.0.1", proxy.port)
    client << "GET HTTP://127.0.0.1:#{origin_port}/abs?x=1 HTTP/1.1\r\nHost: 127.0.0.1:#{decoy_port}\r\n\r\n"
    client.flush
    body = client.gets_to_end
    client.close

    done.receive
    proxy.stop

    seen.receive.should eq("GET /abs?x=1 HTTP/1.1") # the URI's origin, origin-form
    body.should contain("ok")                       # …and not the Host header's origin
    body.should_not contain("decoy")
    req = sink.requests.first
    req.host.should eq("127.0.0.1")
    req.port.should eq(origin_port)
    req.target.should eq("HTTP://127.0.0.1:#{origin_port}/abs?x=1") # client's bytes, verbatim
  end

  # RFC 9110 §5.3: repeated field lines of a list-valued field are the comma-joined field. So
  # `Connection: close` + `Connection: keep-alive` carries `close`, whichever line came first —
  # and `HeaderList#get?` returns only the LAST line, so the token could hide in an earlier one.
  # The client leg is where that is observable: gori kept the socket open for a request that
  # had asked it to close, and only the idle timeout ended it.
  it "honours Connection: close when it arrives on an earlier repeated field line" do
    seen = Channel(String).new(2)
    done = Channel(Nil).new(2)
    origin_port = start_keepalive_origin("ok", seen)

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink)
    proxy.start

    client = TCPSocket.new("127.0.0.1", proxy.port)
    client.read_timeout = 5.seconds # gori holding the leg open must FAIL, not hang the suite
    client << "GET /a HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n" \
              "Connection: close\r\nConnection: keep-alive\r\n\r\n"
    client.flush
    # `gets_to_end` returns only on EOF, so it completes exactly when gori closed the leg.
    body = client.gets_to_end
    client.close

    done.receive
    proxy.stop

    seen.receive.should eq("GET /a HTTP/1.1")
    body.should contain("ok")
  end

  it "captures an SSE (text/event-stream) response streamed to close" do
    seen = Channel(String).new(1)
    done = Channel(Nil).new(1)
    origin = TCPServer.new("127.0.0.1", 0)
    origin_port = origin.local_address.port
    spawn do
      while conn = origin.accept?
        Gori::Proxy::Codec::Http1.read_head(conn)
        seen.send("ok")
        conn << "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n"
        conn << "data: one\n\ndata: two\n\n"
        conn.close
      end
    end

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink)
    proxy.start

    client = TCPSocket.new("127.0.0.1", proxy.port)
    client << "GET /stream HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n"
    client.flush
    body = client.gets_to_end
    client.close

    seen.receive
    done.receive
    proxy.stop

    body.should contain("data: one")
    resp = sink.responses.first
    resp.content_type.should eq("text/event-stream")
    String.new(resp.body.not_nil!).should contain("data: two") # streamed body captured
  end

  # The streaming decision is `Sse.sse?` — an exact media-type test — and not a substring or
  # prefix scan of the whole field value. A `Content-Type` that merely carries the token in a
  # parameter is an ordinary Length-framed response to `Proto`, `proto:sse`, and History's EVENTS
  # pane; the proxy used to be the one reader that disagreed, and it is the reader with side
  # effects — such a response took the streaming path, which skips the intercept response hold,
  # no-ops a Match&Replace body rule, and closes the client connection instead of keeping it
  # alive. Keep-alive is the half a client can see, so that is what this asserts.
  it "does not read a Content-Type that merely CONTAINS text/event-stream as a stream" do
    done = Channel(Nil).new(2)
    origin = TCPServer.new("127.0.0.1", 0)
    origin_port = origin.local_address.port
    spawn do
      while accepted = origin.accept?
        spawn_with(accepted) do |conn|
          n = 0
          while head = Gori::Proxy::Codec::Http1.read_head(conn)
            n += 1
            body = "RESP-#{n}"
            conn << "HTTP/1.1 200 OK\r\n" \
                    "Content-Type: application/json; profile=\"urn:x:text/event-stream\"\r\n" \
                    "Content-Length: #{body.bytesize}\r\nConnection: keep-alive\r\n\r\n" << body
            conn.flush
          end
          conn.close
        rescue
        end
      end
    end

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink)
    proxy.start

    client = TCPSocket.new("127.0.0.1", proxy.port)
    client.read_timeout = 3.seconds
    client << "GET http://127.0.0.1:#{origin_port}/one HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\nConnection: keep-alive\r\n\r\n"
    client.flush
    read_until(client, "RESP-1").should contain("RESP-1")
    client << "GET http://127.0.0.1:#{origin_port}/two HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\nConnection: keep-alive\r\n\r\n"
    client.flush
    # The connection stayed open, so the second request is answered (was: gori closed it after
    # the first, and this read returned "").
    read_until(client, "RESP-2").should contain("RESP-2")
    client.close

    done.receive
    done.receive
    proxy.stop
  end

  it "forwards interim 1xx responses then reads the final status, with no reuse desync" do
    # Origin: for each keep-alive request, send a 100 Continue THEN the real 200.
    done = Channel(Nil).new(2)
    origin = TCPServer.new("127.0.0.1", 0)
    origin_port = origin.local_address.port
    spawn do
      while accepted = origin.accept?
        spawn_with(accepted) do |conn|
          n = 0
          while head = Gori::Proxy::Codec::Http1.read_head(conn)
            n += 1
            body = "RESP-#{n}"
            conn << "HTTP/1.1 100 Continue\r\n\r\n"
            conn << "HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\nConnection: keep-alive\r\n\r\n" << body
            conn.flush
          end
          conn.close
        rescue
        end
      end
    end

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink)
    proxy.start

    # One client connection, two sequential keep-alive requests through the proxy.
    client = TCPSocket.new("127.0.0.1", proxy.port)
    client.read_timeout = 3.seconds
    client << "GET http://127.0.0.1:#{origin_port}/one HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\nConnection: keep-alive\r\n\r\n"
    client.flush
    r1 = read_until(client, "RESP-1")
    client << "GET http://127.0.0.1:#{origin_port}/two HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\nConnection: keep-alive\r\n\r\n"
    client.flush
    r2 = read_until(client, "RESP-2")
    client.close

    done.receive
    done.receive
    proxy.stop

    # Client sees the interim 100 AND each request's own final 200 body — no desync.
    r1.should contain("100 Continue")
    r1.should contain("RESP-1")
    r2.should contain("RESP-2")
    r2.should_not contain("RESP-1")

    # Both flows are recorded as the FINAL 200 (not the interim 100).
    sink.responses.size.should eq(2)
    sink.responses.each(&.status.should eq(200))
    sink.responses.map { |r| String.new(r.body.not_nil!) }.sort.should eq(["RESP-1", "RESP-2"])
  end

  # The relay above was always right; the RECORD kept only the final head, so no surface could
  # tell a 103 had been sent. The interims now ride the response DTO, octet for octet, while
  # the client still receives exactly what the origin wrote.
  it "records each interim 1xx head with the flow, byte-exact, and forwards them unchanged" do
    done = Channel(Nil).new(1)
    hint = "HTTP/1.1 103 Early Hints\r\nLink: </style.css>; rel=preload\r\n\r\n"
    hint2 = "HTTP/1.1 103 Early Hints\r\nLink: </app.js>; rel=preload\r\n\r\n"
    final = "HTTP/1.1 200 OK\r\nContent-Length: 4\r\nConnection: close\r\n\r\nDONE"
    origin = TCPServer.new("127.0.0.1", 0)
    origin_port = origin.local_address.port
    spawn do
      if conn = origin.accept?
        if Gori::Proxy::Codec::Http1.read_head(conn)
          conn << hint << hint2 << final
          conn.flush
        end
        conn.close
      end
    rescue
    end

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink)
    proxy.start
    client = TCPSocket.new("127.0.0.1", proxy.port)
    client.read_timeout = 3.seconds
    client << "GET http://127.0.0.1:#{origin_port}/page HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n"
    client.flush
    got = read_until(client, "DONE")
    client.close
    done.receive
    proxy.stop

    got.should eq(hint + hint2 + final) # forwarding untouched (P7)
    resp = sink.responses.first
    resp.status.should eq(200)
    String.new(resp.head).should start_with("HTTP/1.1 200 OK") # the final head stays ONE response
    interims = resp.interims.not_nil!
    interims.heads.map(&.status).should eq([103, 103])
    interims.heads.map { |h| String.new(h.head) }.should eq([hint, hint2])
    interims.omitted.should eq(0)
  end

  # RFC 9110 §15.2: a 1.0 client is never sent a 1xx. The record still keeps what the origin
  # said, but must not claim the client received it.
  it "records an interim a 1.0 client was not sent as not relayed" do
    done = Channel(Nil).new(1)
    hint = "HTTP/1.1 103 Early Hints\r\nLink: </style.css>; rel=preload\r\n\r\n"
    final = "HTTP/1.1 200 OK\r\nContent-Length: 4\r\nConnection: close\r\n\r\nDONE"
    origin = TCPServer.new("127.0.0.1", 0)
    origin_port = origin.local_address.port
    spawn do
      if conn = origin.accept?
        if Gori::Proxy::Codec::Http1.read_head(conn)
          conn << hint << final
          conn.flush
        end
        conn.close
      end
    rescue
    end

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink)
    proxy.start
    client = TCPSocket.new("127.0.0.1", proxy.port)
    client.read_timeout = 3.seconds
    client << "GET http://127.0.0.1:#{origin_port}/page HTTP/1.0\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n"
    client.flush
    got = read_until(client, "DONE")
    client.close
    done.receive
    proxy.stop

    got.should eq(final) # no 1xx for a 1.0 client (unchanged)
    interims = sink.responses.first.interims.not_nil!
    interims.heads.map { |h| {String.new(h.head), h.relayed?} }.should eq([{hint, false}])
    interims.relayed_wire.should be_empty
  end

  # A 101 is the upgrade itself, not an interim (`interim_response?`): a 103 before it is kept
  # as the interim and the 101 stays the flow's response, with the tunnel behind it untouched.
  it "keeps a 103 before a 101 upgrade as the interim, and the 101 as the response" do
    done = Channel(Nil).new(1)
    hint = "HTTP/1.1 103 Early Hints\r\nLink: </style.css>; rel=preload\r\n\r\n"
    upgrade = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: tcp\r\nConnection: Upgrade\r\n\r\n"
    origin = TCPServer.new("127.0.0.1", 0)
    origin_port = origin.local_address.port
    spawn do
      if conn = origin.accept?
        if Gori::Proxy::Codec::Http1.read_head(conn)
          conn << hint << upgrade << "TUNNEL-DATA"
          conn.flush
        end
        conn.close
      end
    rescue
    end

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink)
    proxy.start
    client = TCPSocket.new("127.0.0.1", proxy.port)
    client.read_timeout = 3.seconds
    client << "GET http://127.0.0.1:#{origin_port}/attach HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n" \
              "Upgrade: tcp\r\nConnection: Upgrade\r\n\r\n"
    client.flush
    got = read_until(client, "TUNNEL-DATA")
    client.close
    done.receive
    proxy.stop

    got.should eq(hint + upgrade + "TUNNEL-DATA")
    resp = sink.responses.first
    resp.status.should eq(101)
    String.new(resp.head).should eq(upgrade)
    resp.interims.not_nil!.heads.map(&.status).should eq([103])
  end

  # The Expect settlement's client-gone exit records the flow without a response of its own;
  # the 1xx the origin had already answered with belong on it all the same, the last one
  # marked as never having reached the client.
  it "keeps the interims when the client vanishes during the Expect settlement" do
    done = Channel(Nil).new(1)
    origin = TCPServer.new("127.0.0.1", 0)
    origin_port = origin.local_address.port
    spawn do
      if conn = origin.accept?
        if Gori::Proxy::Codec::Http1.read_head(conn)
          # The client is already gone: the first write lands in the kernel and draws the RST,
          # the later ones fail — that failure is the client-gone exit.
          5.times do
            conn << "HTTP/1.1 103 Early Hints\r\n\r\n"
            conn.flush
            sleep 100.milliseconds
          end
        end
        conn.close
      end
    rescue
    end

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink)
    proxy.start
    client = TCPSocket.new("127.0.0.1", proxy.port)
    client << "POST http://127.0.0.1:#{origin_port}/up HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n" \
              "Content-Length: 9\r\nExpect: 100-continue\r\n\r\n"
    client.flush
    sleep 50.milliseconds
    client.close
    receive_within(done)
    proxy.stop

    resp = sink.responses.first
    resp.error.should eq("connection closed while answering Expect: 100-continue")
    interims = resp.interims.not_nil!
    interims.heads.all?(&.status.==(103)).should be_true
    interims.heads.last.relayed?.should be_false
  end

  # #728. The spec above proves the interim is relayed when the origin VOLUNTEERS one on a
  # bodyless GET — which never made the proxy wait for anything. The three below drive the
  # case that deadlocked: the CLIENT sends `Expect: 100-continue` with a Content-Length and
  # then WAITS, as RFC 9110 §10.1.1 tells it to, without writing a single body byte.
  it "relays the origin's 100 Continue to a client withholding its Expect body (#728)" do
    done = Channel(Nil).new(1)
    seen_body = Channel(String).new(1)
    origin = TCPServer.new("127.0.0.1", 0)
    origin_port = origin.local_address.port
    spawn do
      if conn = origin.accept?
        head = Gori::Proxy::Codec::Http1.read_head(conn)
        if head
          # The marker proves the client got the ORIGIN's bytes verbatim (P6/P7) and not
          # gori's own fallback 100 — see the "origin ignores it" spec below.
          conn << "HTTP/1.1 100 Continue\r\nX-Origin-Interim: yes\r\n\r\n"
          conn.flush
          req = Gori::Proxy::Codec::Http1.parse_request_head(head)
          framing, len = Gori::Proxy::Codec::Body.request_framing(req)
          body = Gori::Proxy::Codec::Body.read(conn, framing, len)
          seen_body.send(body ? String.new(body) : "")
          conn << "HTTP/1.1 200 OK\r\nContent-Length: 6\r\nConnection: close\r\n\r\nSTORED"
          conn.flush
        end
        conn.close
      end
    rescue
    end

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink)
    proxy.start

    payload = "upload-me"
    client = TCPSocket.new("127.0.0.1", proxy.port)
    client.read_timeout = 5.seconds
    client << "POST http://127.0.0.1:#{origin_port}/up HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n" \
              "Content-Length: #{payload.bytesize}\r\nExpect: 100-continue\r\n\r\n"
    client.flush
    # NOT sending the body — the whole point. Before the fix this read timed out.
    interim = read_until(client, "\r\n\r\n")
    interim.should contain("100 Continue")
    interim.should contain("X-Origin-Interim: yes") # the origin's own bytes, relayed

    # Only now does a conformant client write the body.
    client << payload
    client.flush
    rest = read_until(client, "STORED")
    client.close

    done.receive
    proxy.stop

    seen_body.receive.should eq(payload)
    rest.should contain("200 OK")
    sink.responses.first.status.should eq(200)
    String.new(sink.requests.first.body.not_nil!).should eq(payload)
    # The origin's 100 is on the record too, as it arrived.
    sink.responses.first.interims.not_nil!.heads.map { |h| String.new(h.head) }
      .should eq(["HTTP/1.1 100 Continue\r\nX-Origin-Interim: yes\r\n\r\n"])
  end

  it "relays a 103 Early Hints and keeps waiting for the real 100 Continue (#728)" do
    # RFC 9110 §10.1.1 / §15.2: a 103 (or a 102) is forwarded like any other 1xx, but only the
    # `100 Continue` — or a final status — releases a body the client is withholding. Concluding
    # the settlement on the 103 put gori back into exactly the #728 three-way stall one 1xx
    # later: blocked reading a client that is still waiting for its 100, with the origin's real
    # answer sitting unread on the upstream socket.
    done = Channel(Nil).new(1)
    seen_body = Channel(String).new(1)
    origin = TCPServer.new("127.0.0.1", 0)
    origin_port = origin.local_address.port
    spawn do
      if conn = origin.accept?
        head = Gori::Proxy::Codec::Http1.read_head(conn)
        if head
          conn << "HTTP/1.1 103 Early Hints\r\nLink: </style.css>; rel=preload\r\n\r\n"
          conn.flush
          sleep 100.milliseconds # a real early-hints origin answers the expectation later
          conn << "HTTP/1.1 100 Continue\r\nX-Origin-Interim: yes\r\n\r\n"
          conn.flush
          req = Gori::Proxy::Codec::Http1.parse_request_head(head)
          framing, len = Gori::Proxy::Codec::Body.request_framing(req)
          body = Gori::Proxy::Codec::Body.read(conn, framing, len)
          seen_body.send(body ? String.new(body) : "")
          conn << "HTTP/1.1 200 OK\r\nContent-Length: 6\r\nConnection: close\r\n\r\nSTORED"
          conn.flush
        end
        conn.close
      end
    rescue
    end

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink)
    proxy.start

    payload = "upload-me"
    client = TCPSocket.new("127.0.0.1", proxy.port)
    client.read_timeout = 5.seconds
    client << "POST http://127.0.0.1:#{origin_port}/up HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n" \
              "Content-Length: #{payload.bytesize}\r\nExpect: 100-continue\r\n\r\n"
    client.flush
    # Read past the 103 to the marker header on the 100 — before the fix this read timed out
    # with only the 103 in hand.
    interim = read_until(client, "X-Origin-Interim")
    interim.should contain("103 Early Hints")       # the hint was relayed, verbatim
    interim.should contain("Link: </style.css>")    #   with its own headers (P6/P7)
    interim.should contain("HTTP/1.1 100 Continue") # and the settlement still arrived
    interim.index("103").not_nil!.should be < interim.index("100 Continue").not_nil!

    client << payload
    client.flush
    rest = read_until(client, "STORED")
    client.close

    done.receive
    proxy.stop

    seen_body.receive.should eq(payload) # the withheld body did flow, after the 100
    rest.should contain("200 OK")
    sink.responses.first.status.should eq(200)
    # Both interims the settlement relayed are on the record, in wire order and byte-exact,
    # and the client got them unchanged ahead of the final response.
    hint = "HTTP/1.1 103 Early Hints\r\nLink: </style.css>; rel=preload\r\n\r\n"
    cont = "HTTP/1.1 100 Continue\r\nX-Origin-Interim: yes\r\n\r\n"
    (interim + rest).should eq(hint + cont + "HTTP/1.1 200 OK\r\nContent-Length: 6\r\nConnection: close\r\n\r\nSTORED")
    interims = sink.responses.first.interims.not_nil!
    interims.heads.map(&.status).should eq([103, 100])
    interims.heads.map { |h| String.new(h.head) }.should eq([hint, cont])
  end

  it "bounds the whole expectation, not each 1xx, against a 103 drip (#728)" do
    # The reason the loop above carries ONE deadline instead of re-arming EXPECT_CONTINUE_WAIT
    # per read: an origin that emits a 103 just inside the interval never technically times out,
    # so a per-read budget is no budget at all. This origin never sends a 100 — only the shared
    # deadline ends the wait, at which point gori issues the interim itself.
    done = Channel(Nil).new(1)
    seen_body = Channel(String).new(1)
    origin = TCPServer.new("127.0.0.1", 0)
    origin_port = origin.local_address.port
    spawn do
      if conn = origin.accept?
        head = Gori::Proxy::Codec::Http1.read_head(conn)
        if head
          answered = Atomic(Int32).new(0)
          spawn do
            req = Gori::Proxy::Codec::Http1.parse_request_head(head)
            framing, len = Gori::Proxy::Codec::Body.request_framing(req)
            body = Gori::Proxy::Codec::Body.read(conn, framing, len)
            seen_body.send(body ? String.new(body) : "")
            answered.set(1)
          rescue
          end
          24.times do # bounded so a regression fails the client instead of hanging the suite
            break if answered.get == 1
            conn << "HTTP/1.1 103 Early Hints\r\n\r\n"
            conn.flush
            sleep 400.milliseconds
          end
          conn << "HTTP/1.1 200 OK\r\nContent-Length: 4\r\nConnection: close\r\n\r\nDONE"
          conn.flush
        end
        conn.close
      end
    rescue
    end

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink)
    proxy.start

    payload = "upload-me"
    client = TCPSocket.new("127.0.0.1", proxy.port)
    client.read_timeout = 5.seconds
    client << "POST http://127.0.0.1:#{origin_port}/up HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n" \
              "Content-Length: #{payload.bytesize}\r\nExpect: 100-continue\r\n\r\n"
    client.flush
    interim = read_until(client, "100 Continue")
    interim.should contain("103 Early Hints") # hints relayed while the budget lasted
    interim.should contain("100 Continue")    # then gori's own, once it ran out

    client << payload
    client.flush
    rest = read_until(client, "DONE")
    client.close

    done.receive
    proxy.stop

    seen_body.receive.should eq(payload)
    rest.should contain("200 OK")
  end

  it "sends no body and invents no 100 when the origin dies before answering (#728)" do
    # `read_head_within` tells EOF/reset apart from the timeout, which is the whole difference
    # between "the origin is ignoring the expectation and still reading" and "nobody is there".
    # Answering the second with gori's own 100 asked the client for a body that could only be
    # written into a dead socket, and put a 1xx in front of a request that can only fail.
    done = Channel(Nil).new(1)
    origin = TCPServer.new("127.0.0.1", 0)
    origin_port = origin.local_address.port
    spawn do
      if conn = origin.accept?
        Gori::Proxy::Codec::Http1.read_head(conn) # drain the head, then FIN — a clean EOF
        conn.close
      end
    rescue
    end

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink)
    proxy.start

    client = TCPSocket.new("127.0.0.1", proxy.port)
    client.read_timeout = 3.seconds
    client << "POST http://127.0.0.1:#{origin_port}/up HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n" \
              "Content-Length: 9\r\nExpect: 100-continue\r\n\r\n"
    client.flush
    # The client withholds its body, as RFC 9110 §10.1.1 tells it to. Read whatever gori sends:
    # 0 is the close we want, and a raise would be the socket held open in silence.
    buf = Bytes.new(256)
    got = begin
      n = client.read(buf)
      String.new(buf[0, n])
    rescue
      "TIMED OUT"
    end
    client.close

    done.receive
    proxy.stop

    got.should eq("")                                                   # closed, nothing invented
    sink.responses.first.state.should eq(Gori::Store::FlowState::Error) # "no response from upstream"
    sink.requests.first.body.not_nil!.size.should eq(0)                 # no body pumped at a dead socket
  end

  it "never waits on an Expect from an HTTP/1.0 client (#728)" do
    # RFC 9110 §10.1.1: a 100-continue expectation on an HTTP/1.0 request MUST be ignored — that
    # client is not withholding anything and could not parse an answer. `expect_continue?` says
    # so for BOTH paths, so this request never enters the settlement. Spelled only at the
    # buffering site, the streaming path paid a full EXPECT_CONTINUE_WAIT here against an origin
    # that says nothing until it has the body, for an expectation nobody was waiting on.
    done = Channel(Nil).new(1)
    seen_body = Channel(String).new(1)
    origin_port = start_body_origin("done", seen_body) # says nothing until the body arrives

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink)
    proxy.start

    payload = "upload-me"
    client = TCPSocket.new("127.0.0.1", proxy.port)
    client.read_timeout = 5.seconds
    # The 1.0 client sends head AND body together, exactly as one that never expected an answer
    # does — there is no interim to wait for, so nothing gates the body.
    started = Time.instant
    client << "POST http://127.0.0.1:#{origin_port}/up HTTP/1.0\r\nHost: 127.0.0.1:#{origin_port}\r\n" \
              "Content-Length: #{payload.bytesize}\r\nExpect: 100-continue\r\n\r\n#{payload}"
    client.flush
    got = read_until(client, "done")
    elapsed = Time.instant - started
    client.close

    done.receive
    proxy.stop

    seen_body.receive.should eq(payload)
    got.should_not contain("100 Continue") # a 1.0 client is never sent a 1xx
    got.should contain("200 OK")
    # The load-bearing assertion — the missing gate cost latency, not correctness, so nothing
    # else here can see it. Half the budget is generous against a loaded machine (the exchange
    # is local and takes milliseconds) and still well under the full wait a wrongly-entered
    # settlement burns against this deliberately silent origin.
    elapsed.should be < (Gori::Proxy::ClientConn::EXPECT_CONTINUE_WAIT / 2)
  end

  it "relays a FINAL answer given instead of 100 Continue and sends no body (#728)" do
    # RFC 9110 §10.1.1: the origin may refuse the expectation (417) or answer outright without
    # reading the body at all. Pumping a body at a server that has stopped reading is how a
    # request ends up framed into the next response, so gori must relay and stop.
    done = Channel(Nil).new(1)
    extra = Channel(Int32).new(1)
    origin = TCPServer.new("127.0.0.1", 0)
    origin_port = origin.local_address.port
    spawn do
      if conn = origin.accept?
        if Gori::Proxy::Codec::Http1.read_head(conn)
          conn << "HTTP/1.1 417 Expectation Failed\r\nContent-Length: 6\r\nConnection: close\r\n\r\nNOPE!!"
          conn.flush
          # Whatever (if anything) gori pushes at us after the refusal. 0 is a real EOF
          # (gori closed the upstream); -1 would be the socket held open in silence, which
          # is a different thing and must not read as success.
          conn.read_timeout = 1.second
          extra.send(begin
            conn.read(Bytes.new(64))
          rescue
            -1
          end)
        end
        conn.close
      end
    rescue
    end

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink)
    proxy.start

    client = TCPSocket.new("127.0.0.1", proxy.port)
    client.read_timeout = 5.seconds
    client << "POST http://127.0.0.1:#{origin_port}/up HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n" \
              "Content-Length: 9\r\nExpect: 100-continue\r\n\r\n"
    client.flush
    got = read_until(client, "NOPE!!")
    client.close

    done.receive
    proxy.stop

    got.should contain("417 Expectation Failed")
    got.should_not contain("100 Continue") # no interim was invented on the origin's behalf
    extra.receive.should eq(0)             # EOF, not one body byte pumped after the refusal
    sink.responses.first.status.should eq(417)
    sink.requests.first.body.not_nil!.size.should eq(0)
  end

  it "never parks the upstream after answering the expectation with a final status (#728)" do
    # The reuse-able refusal shape: HTTP/1.1, `Content-Length: 0`, and NO `Connection: close`,
    # for which `origin_keep_alive?` answers true. gori wrote a head declaring a body and then
    # sent none, so the origin may still be reading for it — parking that socket would let the
    # next request be consumed as the missing body. The decision has to come from what gori
    # sent, not from what the origin's headers claim.
    done = Channel(Nil).new(1)
    upstream_after = Channel(String).new(1)
    conns = Atomic(Int32).new(0)
    origin = TCPServer.new("127.0.0.1", 0)
    origin_port = origin.local_address.port
    spawn do
      while conn = origin.accept?
        conns.add(1)
        if Gori::Proxy::Codec::Http1.read_head(conn)
          conn << "HTTP/1.1 417 Expectation Failed\r\nContent-Length: 0\r\n\r\n"
          conn.flush
          # "closed" = gori released the upstream (what we want). Anything else names itself:
          # a timeout is the socket held open in silence, i.e. parked for reuse, and a byte
          # count is gori pushing at an origin still reading for a body.
          #
          # A SENTENCE and not a number, because the two ways this can go wrong used to share
          # one value. A bare `rescue` folded `IO::TimeoutError` into the same -1, so a failure
          # said `Expected: 0 got: -1` and could not tell "gori parked the socket" — the defect
          # this example exists for — from "the read timed out", which is a fact about the
          # machine. Whichever it is, the next failure now says so and how long it waited.
          conn.read_timeout = 2.seconds
          t = Time.instant
          upstream_after.send(begin
            n = conn.read(Bytes.new(64))
            n == 0 ? "closed" : "pushed #{n} bytes"
          rescue ex
            "#{ex.class} after #{(Time.instant - t).total_milliseconds.round.to_i}ms"
          end)
        end
        conn.close
      end
    rescue
    end

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink)
    proxy.start

    client = TCPSocket.new("127.0.0.1", proxy.port)
    client.read_timeout = 5.seconds
    client << "POST http://127.0.0.1:#{origin_port}/up HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n" \
              "Content-Length: 9\r\nExpect: 100-continue\r\n\r\n"
    client.flush
    got = read_until(client, "\r\n\r\n")

    # The CLIENT leg must be closed too: the 9 body bytes are still owed on this socket, so
    # anything arriving on it next is ambiguous. A follow-up request must hit EOF, not be
    # answered — this is the half that keeps the upstream release above from ever mattering.
    client << "GET http://127.0.0.1:#{origin_port}/next HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n"
    client.flush
    t0 = Time.instant
    client_after = begin
      n = client.read(Bytes.new(64))
      n == 0 ? "closed" : "answered #{n} bytes"
    rescue ex
      # A socket shut with the follow-up request unread is reset, not closed: always on
      # Windows, and on POSIX too whenever the GET lands before gori closes (a loaded machine).
      reset = ex.is_a?(IO::Error) && !ex.is_a?(IO::TimeoutError)
      reset ? "closed" : "#{ex.class} after #{(Time.instant - t0).total_milliseconds.round.to_i}ms"
    end
    client.close

    done.receive
    proxy.stop

    got.should contain("417 Expectation Failed")
    upstream_after.receive.should eq("closed") # upstream released, not parked for reuse
    client_after.should eq("closed")           # client connection closed, second request unanswered
    conns.get.should eq(1)                     # and no second origin connection was ever dialed
    sink.responses.size.should eq(1)
    sink.responses.first.status.should eq(417)
  end

  it "answers 100 Continue itself when the origin ignores the expectation (#728)" do
    # An origin that simply waits for the body is conformant and common. Nobody would move,
    # so after a bounded wait gori issues the interim and unblocks the client.
    done = Channel(Nil).new(1)
    seen_body = Channel(String).new(1)
    origin_port = start_body_origin("done", seen_body)

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink)
    proxy.start

    payload = "upload-me"
    client = TCPSocket.new("127.0.0.1", proxy.port)
    client.read_timeout = 5.seconds
    client << "POST http://127.0.0.1:#{origin_port}/up HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n" \
              "Content-Length: #{payload.bytesize}\r\nExpect: 100-continue\r\n\r\n"
    client.flush
    interim = read_until(client, "\r\n\r\n")
    interim.should contain("100 Continue")
    interim.should_not contain("X-Origin-Interim") # this one came from gori, not an origin

    client << payload
    client.flush
    rest = read_until(client, "done")
    client.close

    done.receive
    proxy.stop

    seen_body.receive.should eq(payload)
    rest.should contain("200 OK")
    sink.responses.first.interims.should be_nil # gori's own 100 is not something the origin sent
  end

  it "answers 100 Continue itself on the buffering request-body rewrite path (#728)" do
    # The hold / body-rewrite / short-circuit paths must have the COMPLETE body before anything
    # can go upstream, so there is no origin to ask — gori answers the expectation itself or
    # deadlocks on a body the client is deliberately withholding.
    done = Channel(Nil).new(1)
    seen_body = Channel(String).new(1)
    origin_port = start_body_origin("ok", seen_body)

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink, rewriter: BodyRewriter.new)
    proxy.start

    payload = "ping-data" # "ping" → "PONG!" re-frames Content-Length 9 → 10
    client = TCPSocket.new("127.0.0.1", proxy.port)
    client.read_timeout = 5.seconds
    client << "POST http://127.0.0.1:#{origin_port}/up HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n" \
              "Content-Length: #{payload.bytesize}\r\nExpect: 100-continue\r\n\r\n"
    client.flush
    read_until(client, "\r\n\r\n").should contain("100 Continue")

    client << payload
    client.flush
    rest = read_until(client, "ok")
    client.close

    done.receive
    proxy.stop

    seen_body.receive.should eq("PONG!-data") # the rewrite still happened
    rest.should contain("200 OK")
  end

  it "refuses a malformed interim 1xx that declares a body (no response smuggling)" do
    done = Channel(Nil).new(1)
    origin = TCPServer.new("127.0.0.1", 0)
    origin_port = origin.local_address.port
    # A 103 whose Content-Length body is a COMPLETE fake 200, then the real 200.
    fake = "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nEVL"
    spawn do
      if conn = origin.accept?
        Gori::Proxy::Codec::Http1.read_head(conn)
        conn << "HTTP/1.1 103 Early Hints\r\nContent-Length: #{fake.bytesize}\r\n\r\n#{fake}"
        conn << "HTTP/1.1 200 OK\r\nContent-Length: 4\r\nConnection: close\r\n\r\nREAL"
        conn.flush
        conn.close
      end
    rescue
    end

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink)
    proxy.start

    client = TCPSocket.new("127.0.0.1", proxy.port)
    client.read_timeout = 3.seconds
    client << "GET http://127.0.0.1:#{origin_port}/a HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\nConnection: keep-alive\r\n\r\n"
    client.flush
    got = begin
      client.gets_to_end
    rescue
      ""
    end
    client.close

    done.receive
    proxy.stop

    got.should_not contain("EVL")                                       # fake body never served
    sink.responses.first.state.should eq(Gori::Store::FlowState::Error) # recorded as an error
    # …and the refused interim head is kept, so the operator can read the framing that made
    # it a smuggling vector instead of only gori's sentence about it.
    String.new(sink.responses.first.head).should eq("HTTP/1.1 103 Early Hints\r\nContent-Length: #{fake.bytesize}\r\n\r\n")
  end

  it "caps a flood of interim 1xx responses instead of spinning forever" do
    done = Channel(Nil).new(1)
    origin = TCPServer.new("127.0.0.1", 0)
    origin_port = origin.local_address.port
    spawn do
      if conn = origin.accept?
        Gori::Proxy::Codec::Http1.read_head(conn)
        200.times { conn << "HTTP/1.1 103 Early Hints\r\n\r\n"; conn.flush } # > MAX_INTERIM
        conn.close
      end
    rescue
    end

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink)
    proxy.start
    client = TCPSocket.new("127.0.0.1", proxy.port)
    client.read_timeout = 5.seconds
    client << "GET http://127.0.0.1:#{origin_port}/ HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\nConnection: keep-alive\r\n\r\n"
    client.flush
    (client.gets_to_end rescue nil)
    client.close

    done.receive
    proxy.stop
    sink.responses.first.state.should eq(Gori::Store::FlowState::Error) # gave up, recorded an error
  end

  it "does not forward interim 1xx to an HTTP/1.0 client, but still delivers the final response" do
    done = Channel(Nil).new(1)
    origin = TCPServer.new("127.0.0.1", 0)
    origin_port = origin.local_address.port
    spawn do
      if conn = origin.accept?
        Gori::Proxy::Codec::Http1.read_head(conn)
        conn << "HTTP/1.1 100 Continue\r\n\r\n"
        conn << "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nhi"
        conn.flush
        conn.close
      end
    rescue
    end

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink)
    proxy.start
    client = TCPSocket.new("127.0.0.1", proxy.port)
    client.read_timeout = 3.seconds
    client << "GET http://127.0.0.1:#{origin_port}/ HTTP/1.0\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n"
    client.flush
    resp = (client.gets_to_end rescue "")
    client.close

    done.receive
    proxy.stop
    resp.should_not contain("100 Continue") # 1.0 client never sees the interim
    resp.should contain("hi")               # but does get the final 200
  end

  it "records an error flow when the upstream is unreachable" do
    done = Channel(Nil).new(1)
    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink)
    proxy.start

    client = TCPSocket.new("127.0.0.1", proxy.port)
    # port 1 is almost certainly closed -> connect failure
    client << "GET / HTTP/1.1\r\nHost: 127.0.0.1:1\r\n\r\n"
    client.flush
    client.gets_to_end
    client.close

    done.receive
    proxy.stop

    sink.responses.first.state.should eq(Gori::Store::FlowState::Error)
    sink.responses.first.error.should_not be_nil
  end

  it "names a host override's address in the recorded upstream error (#1695)" do
    closed = TCPServer.new("127.0.0.1", 0)
    dead = closed.local_address.port
    closed.close
    Gori::Settings.hostname_overrides = [{"dead.test", "127.0.0.1:#{dead}"}]
    begin
      done = Channel(Nil).new(1)
      sink = RecordingSink.new(done)
      proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink)
      proxy.start
      client = TCPSocket.new("127.0.0.1", proxy.port)
      client << "GET http://dead.test/ok HTTP/1.1\r\nHost: dead.test\r\n\r\n"
      client.flush
      client.gets_to_end
      client.close
      done.receive
      proxy.stop

      sink.responses.first.error.should eq("upstream connect failed: 127.0.0.1:#{dead} (host override for dead.test)")
    ensure
      Gori::Settings.hostname_overrides = [] of {String, String}
    end
  end

  it "records a truncated upstream CONNECT reply without starting a tunnel (#1211)" do
    upstream = TCPServer.new("127.0.0.1", 0)
    upstream_port = upstream.local_address.port
    tunnel_data = Channel(Bytes?).new(1)
    spawn do
      conn = upstream.accept
      Gori::Proxy::Codec::Http1.read_head(conn)
      conn << "HTTP/1.1 200 Connection Established\r\nX-Test: truncated\r\n"
      conn.flush
      conn.close_write
      data = Bytes.new(64)
      count = conn.read(data)
      tunnel_data.send(count > 0 ? data[0, count].dup : nil)
      conn.close rescue nil
    rescue
      tunnel_data.send(nil)
    end

    previous_proxy = Gori::Settings.upstream_proxy
    previous_passthrough = Gori::Settings.tls_passthrough
    Gori::Settings.upstream_proxy = "127.0.0.1:#{upstream_port}"
    Gori::Settings.tls_passthrough = ["example.test"]
    done = Channel(Nil).new(1)
    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink)
    proxy.start
    client = TCPSocket.new("127.0.0.1", proxy.port)
    client.read_timeout = 5.seconds
    begin
      request = IO::Memory.new
      request << "CONNECT example.test:443 HTTP/1.1\r\nHost: example.test:443\r\n\r\n"
      request.write(Bytes[0x16_u8, 0x03_u8, 0x01_u8, 0x00_u8])
      client.write(request.to_slice)
      client.flush

      response = Gori::Proxy::Codec::Http1.parse_response_head(
        Gori::Proxy::Codec::Http1.read_head(client).not_nil!)
      response.status.should eq(502)
      done.receive
      tunnel_data.receive.should be_nil
      sink.responses.first.state.should eq(Gori::Store::FlowState::Error)
      sink.responses.first.error.not_nil!.should contain("incomplete CONNECT reply")
      sink.responses.first.error.not_nil!.should contain("200 Connection Established")
    ensure
      client.close rescue nil
      proxy.stop
      upstream.close rescue nil
      Gori::Settings.upstream_proxy = previous_proxy
      Gori::Settings.tls_passthrough = previous_passthrough
    end
  end

  it "rejects a CONNECT authority with a nonnumeric port and records the reason" do
    done = Channel(Nil).new(1)
    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink)
    proxy.start
    client = TCPSocket.new("127.0.0.1", proxy.port)
    client.read_timeout = 5.seconds
    begin
      client.write("CONNECT example.test:notaport HTTP/1.1\r\nHost: example.test:notaport\r\n\r\n".to_slice)
      client.flush
      response_head = Gori::Proxy::Codec::Http1.read_head(client).not_nil!
      response = Gori::Proxy::Codec::Http1.parse_response_head(response_head)
      body = Bytes.new(response.headers.get?("Content-Length").not_nil!.to_i)
      client.read_fully(body)
      done.receive

      response.status.should eq(400)
      String.new(body).should contain("CONNECT port must be a decimal number")
      sink.requests.first.port.should eq(0)
      sink.responses.first.state.should eq(Gori::Store::FlowState::Error)
      sink.responses.first.error.not_nil!.should contain("CONNECT port must be a decimal number")
    ensure
      client.close rescue nil
      proxy.stop
    end
  end
  it "records an error when the client truncates the request body" do
    seen = Channel(String).new(1)
    done = Channel(Nil).new(1)
    origin_port = start_origin("", seen)

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink)
    proxy.start

    client = TCPSocket.new("127.0.0.1", proxy.port)
    client << "POST /post HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\nContent-Length: 100\r\n\r\n"
    client << "short"
    client.flush
    client.close

    done.receive
    proxy.stop

    sink.requests.size.should eq(1)
    sink.responses.size.should eq(1)
    resp = sink.responses.first
    resp.state.should eq(Gori::Store::FlowState::Error)
    resp.error.not_nil!.should contain("truncated")
  end

  it "refuses to proxy a request that targets its own listener (no self-loop)" do
    done = Channel(Nil).new(1)
    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink)
    proxy.start

    client = TCPSocket.new("127.0.0.1", proxy.port)
    # Host points at the proxy's OWN address — a naive forward would dial itself,
    # accept that as a new client, and loop forever.
    client << "GET / HTTP/1.1\r\nHost: 127.0.0.1:#{proxy.port}\r\n\r\n"
    client.flush
    client.gets_to_end
    client.close

    done.receive
    proxy.stop

    sink.responses.size.should eq(1)
    resp = sink.responses.first
    resp.state.should eq(Gori::Store::FlowState::Error)
    resp.error.not_nil!.downcase.should contain("self")
  end

  it "records a visible error flow for a CL+TE request instead of dropping it" do
    seen = Channel(String).new(1)
    done = Channel(Nil).new(1)
    origin_port = start_origin("never", seen)

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink)
    proxy.start

    client = TCPSocket.new("127.0.0.1", proxy.port)
    # Both Content-Length and Transfer-Encoding: the classic CL.TE smuggling shape.
    # gori can't frame the body to forward it, but the attempt must stay visible.
    client << "POST /smuggle HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n"
    client << "Content-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n"
    client.flush
    client.gets_to_end
    client.close

    done.receive
    proxy.stop

    sink.requests.size.should eq(1) # the attempt is captured (was: zero flows)
    sink.responses.size.should eq(1)
    resp = sink.responses.first
    resp.state.should eq(Gori::Store::FlowState::Error)
    resp.error.not_nil!.should contain("framing")
  end

  it "rejects a request with whitespace before a header colon (obfuscated-TE smuggling)" do
    seen = Channel(String).new(1)
    done = Channel(Nil).new(1)
    origin_port = start_origin("never", seen)

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink)
    proxy.start

    client = TCPSocket.new("127.0.0.1", proxy.port)
    # `Transfer-Encoding : chunked` (space before the colon) hides the TE from the
    # exact-match framing lookup; a lenient backend would still chunk-frame it → smuggling.
    # gori must reject the attempt (record + close), not forward it framed by Content-Length.
    client << "POST /obf HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n"
    client << "Content-Length: 5\r\nTransfer-Encoding : chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n"
    client.flush
    client.gets_to_end
    client.close

    done.receive
    proxy.stop

    sink.requests.size.should eq(1)
    sink.responses.size.should eq(1)
    resp = sink.responses.first
    resp.state.should eq(Gori::Store::FlowState::Error)
    resp.error.not_nil!.should contain("obfuscated")
  end

  it "records a visible error flow for a CL+TE response instead of leaving it Pending" do
    done = Channel(Nil).new(1)
    # Raw origin that replies with BOTH Content-Length and Transfer-Encoding.
    origin = TCPServer.new("127.0.0.1", 0)
    origin_port = origin.local_address.port
    spawn do
      while conn = origin.accept?
        Gori::Proxy::Codec::Http1.read_head(conn)
        conn << "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n"
        conn.flush
        conn.close
      end
    end

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink)
    proxy.start

    client = TCPSocket.new("127.0.0.1", proxy.port)
    client << "GET /resp-smuggle HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n"
    client.flush
    client.gets_to_end
    client.close

    done.receive
    proxy.stop
    origin.close

    sink.responses.size.should eq(1) # a resolved flow (was: permanent Pending)
    resp = sink.responses.first
    resp.state.should eq(Gori::Store::FlowState::Error)
    resp.error.not_nil!.should contain("framing")
    # The refused head IS the evidence: a CL+TE response is the response-desync primitive
    # gori exists to show an operator, and the refusal used to record the sentence and drop
    # the octets, leaving `gori run show --format raw` with nothing to print.
    String.new(resp.head).should eq("HTTP/1.1 200 OK\r\nContent-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\n")
  end

  # An origin whose body runs PAST its own Content-Length leaves that tail in gori's upstream
  # buffer, and the next request on the reused connection reads `<tail>HTTP/1.1 200 OK` as its
  # status line. `split(' ')` finds the "200" there, so History showed two ordinary 200 rows
  # and nothing said the second one was a desynchronised stream. The bytes stay byte-exact
  # (P7) and still go to the client (response framing is lenient on purpose); what was missing
  # was gori saying that the columns are derived from a line that is not a status line.
  it "says so when a reused upstream hands it a start-line that is not a status line" do
    done = Channel(Nil).new(2)
    origin = TCPServer.new("127.0.0.1", 0)
    origin_port = origin.local_address.port
    spawn do
      if conn = origin.accept?
        Gori::Proxy::Codec::Http1.read_head(conn)
        # Content-Length: 3, body: 34 bytes. The 31 extra are the desync.
        conn << "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 3\r\n\r\n"
        conn << "this-body-is-way-longer-than-three"
        conn.flush
        Gori::Proxy::Codec::Http1.read_head(conn)
        conn << "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 2\r\n\r\nok"
        conn.flush
        conn.close
      end
    rescue
    end

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink)
    proxy.start

    client = TCPSocket.new("127.0.0.1", proxy.port)
    client.read_timeout = 3.seconds
    client << "GET http://127.0.0.1:#{origin_port}/a HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n"
    client << "GET http://127.0.0.1:#{origin_port}/b HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n"
    client.flush
    begin
      client.gets_to_end
    rescue
    end
    client.close

    done.receive
    done.receive
    proxy.stop
    origin.close

    sink.responses.size.should eq(2)
    first, second = sink.responses[0], sink.responses[1]
    first.advisory.should be_nil # a real status line says nothing
    String.new(first.head).should contain("Content-Length: 3")
    # The second head is the previous body's tail glued to the next status line …
    String.new(second.head).should start_with("s-body-is-way-longer-than-three")
    second.status.should eq(200) # … which still parses as 200 …
    second.advisory.not_nil!.should contain("not an HTTP status line")
    second.advisory.not_nil!.should contain("over-ran its Content-Length")
  end

  it "flags a response the upstream cut short as Aborted, not a clean 200" do
    done = Channel(Nil).new(1)
    # Raw origin that promises 100 body bytes but sends 5 and closes.
    origin = TCPServer.new("127.0.0.1", 0)
    origin_port = origin.local_address.port
    spawn do
      while conn = origin.accept?
        Gori::Proxy::Codec::Http1.read_head(conn)
        conn << "HTTP/1.1 200 OK\r\nContent-Length: 100\r\nConnection: close\r\n\r\nshort"
        conn.flush
        conn.close
      end
    end

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink)
    proxy.start

    client = TCPSocket.new("127.0.0.1", proxy.port)
    client << "GET /truncated HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n"
    client.flush
    client.gets_to_end
    client.close

    done.receive
    proxy.stop
    origin.close

    sink.responses.size.should eq(1)
    resp = sink.responses.first
    resp.status.should eq(200)                            # the real status is kept
    resp.state.should eq(Gori::Store::FlowState::Aborted) # but flagged, not Complete
    resp.error.not_nil!.should contain("upstream closed before")
  end

  it "forwards and records a buffered response when the origin times out mid-body" do
    previous_timeout = Gori::Settings.project_io_timeout_secs
    Gori::Settings.project_io_timeout_secs = 1
    origin = TCPServer.new("127.0.0.1", 0)
    origin_port = origin.local_address.port
    release = Channel(Nil).new
    wire = "HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\na SECRET"
    spawn do
      if conn = origin.accept?
        conn.read_timeout = 5.seconds
        Gori::Proxy::Codec::Http1.read_head(conn)
        conn << wire
        conn.flush
        release.receive?
      end
    rescue IO::Error
    ensure
      conn.try(&.close)
    end

    done = Channel(Nil).new(1)
    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink, rewriter: BodyRewriter.new)
    proxy.start
    client = TCPSocket.new("127.0.0.1", proxy.port)
    client.read_timeout = 5.seconds
    client << "GET /slow HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n"
    client.flush

    client.gets_to_end.should eq(wire)
    receive_within(done, 5, "the timed-out response to be recorded")
    response = sink.responses.first
    response.status.should eq(200)
    response.body.should eq("a SECRET".to_slice)
    response.state.should eq(Gori::Store::FlowState::Aborted)
    response.error.should eq("upstream timed out before response body complete")
  ensure
    Gori::Settings.project_io_timeout_secs = previous_timeout
    release.try(&.close)
    client.try(&.close)
    proxy.try(&.stop)
    origin.try(&.close)
  end

  it "forwards a cut-short response as received when a body rule would match it" do
    done = Channel(Nil).new(1)
    origin = TCPServer.new("127.0.0.1", 0)
    origin_port = origin.local_address.port
    spawn do
      while conn = origin.accept?
        Gori::Proxy::Codec::Http1.read_head(conn)
        conn << "HTTP/1.1 200 OK\r\nContent-Length: 100\r\nConnection: close\r\n\r\na SECRET"
        conn.flush
        conn.close
      end
    end

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink, rewriter: BodyRewriter.new)
    proxy.start

    client = TCPSocket.new("127.0.0.1", proxy.port)
    client << "GET /truncated HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n"
    client.flush
    response = client.gets_to_end
    client.close

    done.receive
    proxy.stop
    origin.close

    # A re-frame to the rewritten length would read as a complete response; the client
    # must see the origin's own Content-Length and the short body it really sent.
    response.should contain("Content-Length: 100")
    response.should end_with("a SECRET")
    sink.responses.first.state.should eq(Gori::Store::FlowState::Aborted)
  end

  it "applies Match&Replace to request/response heads and captures the sent bytes" do
    seen = Channel(String).new(1)
    done = Channel(Nil).new(1)
    origin_port = start_origin("Hello!", seen)

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink, rewriter: StubRewriter.new)
    proxy.start

    client = TCPSocket.new("127.0.0.1", proxy.port)
    client << "GET /hello HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n"
    client.flush
    response = client.gets_to_end
    client.close

    done.receive
    proxy.stop

    seen.receive.should eq("GET /hi HTTP/1.1") # upstream saw the rewritten request line
    response.should contain("200 YO")          # client got the rewritten status line
    response.should contain("Hello!")          # body streamed untouched (P6)

    sink.requests.first.target.should eq("/hi")                    # capture = sent (modified) bytes
    String.new(sink.responses.first.head).should contain("200 YO") # capture = sent (modified) bytes
  end

  it "re-syncs a request head whose M&R rule changed Content-Length, so the body can't smuggle (#403)" do
    seen_body = Channel(String).new(1)
    done = Channel(Nil).new(1)
    origin_port = start_body_origin("ok", seen_body)

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink, rewriter: RequestCLShrinkRewriter.new)
    proxy.start

    client = TCPSocket.new("127.0.0.1", proxy.port)
    # The body's tail is a complete request line: if the shrunk Content-Length (4) reached
    # the wire, the origin would read only "AAAA" and parse the rest as a SECOND request.
    body = "AAAAGET /smuggled HTTP/1.1\r\nHost: x\r\n\r\n"
    client << "POST /legit HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\nContent-Length: #{body.bytesize}\r\n\r\n" << body
    client.flush
    client.gets_to_end
    client.close

    done.receive
    proxy.stop

    # The origin framed the body by the head gori SENT — with the re-sync it declares the real
    # length, so the whole body is one request (no smuggled tail). Without the fix this is "AAAA".
    seen_body.receive.should eq(body)
    # And the sent/captured head declares the real length, not the rewritten 4.
    String.new(sink.requests.first.head).should contain("Content-Length: #{body.bytesize}")
    String.new(sink.requests.first.head).should_not contain("Content-Length: 4")
  end

  it "re-syncs a response head whose M&R rule changed Content-Length, so it can't split (#403)" do
    seen = Channel(String).new(1)
    done = Channel(Nil).new(1)
    origin_port = start_origin("Hello!", seen) # 6-byte body, Content-Length: 6

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink, rewriter: ResponseCLShrinkRewriter.new)
    proxy.start

    client = TCPSocket.new("127.0.0.1", proxy.port)
    client << "GET /hello HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n"
    client.flush
    response = client.gets_to_end
    client.close

    done.receive
    proxy.stop

    seen.receive # drain
    # The head sent to the client declares the real body length (6), not the rewritten 2 —
    # otherwise the 4 trailing bytes desync whatever reads the client's connection next.
    response.should contain("Content-Length: 6")
    response.should_not contain("Content-Length: 2")
    response.should contain("Hello!")
    String.new(sink.responses.first.head).should contain("Content-Length: 6")
  end

  it "rewrites request/response BODIES and re-frames Content-Length" do
    seen_body = Channel(String).new(1)
    done = Channel(Nil).new(1)
    origin_port = start_body_origin("the SECRET value", seen_body)

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink, rewriter: BodyRewriter.new)
    proxy.start

    client = TCPSocket.new("127.0.0.1", proxy.port)
    body = "ping-data" # 9 bytes; "ping" → "PONG!" makes it 10
    client << "POST /submit HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\nContent-Length: #{body.bytesize}\r\n\r\n" << body
    client.flush
    response = client.gets_to_end
    client.close

    done.receive
    proxy.stop

    # The origin read EXACTLY the rewritten body — proof the forwarded Content-Length
    # was re-synced to the new length (10), else it would frame 9 bytes and stall/misread.
    seen_body.receive.should eq("PONG!-data")

    # The client got the rewritten response body with a re-synced Content-Length (18).
    response.should contain("the [HIDDEN] value")
    response.should contain("Content-Length: 18")
    response.should_not contain("SECRET")

    # Capture reflects the sent (rewritten) bytes on both sides.
    req = sink.requests.first
    String.new(req.body.not_nil!).should eq("PONG!-data")
    String.new(req.head).should contain("Content-Length: 10")
    resp = sink.responses.first
    resp.status.should eq(200)
    resp.state.should eq(Gori::Store::FlowState::Complete)
    String.new(resp.body.not_nil!).should eq("the [HIDDEN] value")
    String.new(resp.head).should contain("Content-Length: 18")
  end

  it "de-chunks, rewrites, and re-frames a chunked response body to Content-Length" do
    seen_body = Channel(String).new(1)
    done = Channel(Nil).new(1)
    origin_port = start_body_origin("a SECRET here", seen_body, chunked: true)

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink, rewriter: BodyRewriter.new)
    proxy.start

    client = TCPSocket.new("127.0.0.1", proxy.port)
    client << "GET /page HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n"
    client.flush
    response = client.gets_to_end
    client.close

    done.receive
    proxy.stop
    seen_body.receive # drain

    # The chunked body was de-chunked, rewritten, and re-framed as Content-Length (15) —
    # the client sees no chunk framing and no Transfer-Encoding.
    response.should contain("a [HIDDEN] here")
    response.should contain("Content-Length: 15")
    response.should_not contain("Transfer-Encoding")
    response.should_not contain("SECRET")
    String.new(sink.responses.first.body.not_nil!).should eq("a [HIDDEN] here")
  end

  it "rewrites a text/event-stream prefix media type as an ordinary response body" do
    seen_body = Channel(String).new(1)
    done = Channel(Nil).new(1)
    origin_port = start_body_origin("the SECRET value", seen_body, content_type: "text/event-streaming")

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink, rewriter: BodyRewriter.new)
    proxy.start
    client = TCPSocket.new("127.0.0.1", proxy.port)
    client << "GET /events HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\nConnection: close\r\n\r\n"
    client.flush
    response = client.gets_to_end
    client.close
    done.receive
    proxy.stop

    response.should contain("Content-Type: text/event-streaming")
    response.should contain("the [HIDDEN] value")
    response.should_not contain("SECRET")
  end

  # #740: the Match&Replace body gate read Content-Encoding ONLY, so a body compressed by a
  # TRANSFER coding (`Transfer-Encoding: gzip, chunked` — no Content-Encoding anywhere) went
  # straight to the rule engine as a raw DEFLATE stream. Either the rule silently never fired,
  # or it matched by byte-coincidence and `reframe_to_length` then DROPPED the Transfer-Encoding,
  # handing the client compressed bytes advertised as an identity Content-Length body.
  it "refuses a body rewrite on a TRANSFER-compressed response and forwards it byte-exact (#740)" do
    seen = Channel(String).new(1)
    done = Channel(Nil).new(1)
    origin_port, wire_body = start_te_gzip_origin("the SECRET value", seen)

    sink = RecordingSink.new(done)
    # This rewriter rewrites unconditionally, so reaching it at all is visible: without the
    # gate the client gets "CLOBBERED" under a Content-Length head.
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink, rewriter: AlwaysBodyRewriter.new)
    proxy.start

    client = TCPSocket.new("127.0.0.1", proxy.port)
    client << "GET /gz HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n"
    client.flush
    raw = read_all_bytes(client)
    client.close

    done.receive
    proxy.stop
    seen.receive # drain

    # The client got the compressed wire body byte-exact (P7), still chunk-framed, and the head
    # still declares the transfer codings it was compressed with.
    raw.size.should be >= wire_body.size
    raw[raw.size - wire_body.size, wire_body.size].should eq(wire_body)

    resp = sink.responses.first
    head = String.new(resp.head)
    head.should contain("Transfer-Encoding: gzip, chunked")
    head.should_not contain("Content-Length") # not re-framed → the rewrite was refused
    resp.body.not_nil!.should eq(wire_body)   # capture keeps the wire form, unrewritten
  end

  # --- #745: the refusal above used to be MUTE ------------------------------------------
  #
  # The gate is right and it is going to stay; what it owed the operator was a sentence. These
  # four cover the two rates and the two ways it must stay quiet.

  it "annotates the flow when a live body rule is refused on a compressed response (#745)" do
    done = Channel(Nil).new(1)
    origin_port, compressed = start_gzip_origin("the SECRET value")

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink, rewriter: HostScopedBodyRewriter.new)
    proxy.start

    client = TCPSocket.new("127.0.0.1", proxy.port)
    client << "GET /gz HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n"
    client.flush
    receive_within(done, what: "the captured response")
    client.close
    proxy.stop

    resp = sink.responses.first
    # The refusal itself is unchanged: no re-framing, the compressed bytes captured as they
    # arrived. What is new is that the flow now SAYS so.
    resp.body.not_nil!.should eq(compressed)
    advisory = resp.advisory.should_not be_nil
    advisory.should contain("Match&Replace was NOT applied to this response body")
    advisory.should contain("gzip") # the coding that was declared (#745 point 3)
    advisory.should contain("byte-exact")
  end

  it "says nothing when the same rule runs — an UNcompressed response (#745 control)" do
    seen = Channel(String).new(1)
    done = Channel(Nil).new(1)
    origin_port = start_origin("the SECRET value", seen)

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink, rewriter: HostScopedBodyRewriter.new)
    proxy.start

    client = TCPSocket.new("127.0.0.1", proxy.port)
    client << "GET /plain HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n"
    client.flush
    receive_within(done, what: "the captured response")
    client.close
    proxy.stop
    receive_within(seen, what: "the origin hit")

    resp = sink.responses.first
    String.new(resp.body.not_nil!).should eq("the [HIDDEN] value") # the rule DID fire
    resp.advisory.should be_nil                                    # so there is nothing to say
  end

  # #745 point 4: an advisory on a host the operator's rule does not target is noise — and a
  # false statement, since nothing failed to fire there. Same compressed response, same live
  # rule, one answer different.
  it "says nothing when no body rule matches this host (#745)" do
    done = Channel(Nil).new(1)
    origin_port, _ = start_gzip_origin("the SECRET value")

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink,
      rewriter: HostScopedBodyRewriter.new(host_match: false))
    proxy.start

    client = TCPSocket.new("127.0.0.1", proxy.port)
    client << "GET /gz HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n"
    client.flush
    receive_within(done, what: "the captured response")
    client.close
    proxy.stop

    sink.responses.first.advisory.should be_nil
  end

  it "streams an unrelated request body while a host-scoped body rule is live" do
    seen_head = Channel(String).new(1)
    seen_body = Channel(String).new(1)
    done = Channel(Nil).new(1)
    origin = TCPServer.new("127.0.0.1", 0)
    origin_port = origin.local_address.port
    spawn do
      conn = origin.accept
      head = Gori::Proxy::Codec::Http1.read_head(conn)
      seen_head.send(head ? String.new(head) : "")
      body = Bytes.new(5)
      conn.read_fully(body)
      seen_body.send(String.new(body))
      conn << "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
      conn.flush
      conn.close
    end

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink,
      rewriter: HostScopedBodyRewriter.new(host_match: false))
    proxy.start
    client = TCPSocket.new("127.0.0.1", proxy.port)
    client << "POST /upload HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\nContent-Length: 5\r\n\r\nA"
    client.flush

    saw_head_before_body = false
    select
    when head = seen_head.receive
      head.should contain("POST /upload")
      saw_head_before_body = true
    when timeout(1.second)
    end

    client << "BCDE"
    client.flush
    client.gets_to_end
    client.close
    receive_within(done, what: "the captured response")
    proxy.stop
    origin.close

    saw_head_before_body.should be_true
    receive_within(seen_body, what: "the complete streamed request body").should eq("ABCDE")
  end

  it "streams an unrelated response body while a host-scoped body rule is live" do
    response_head = Channel(String).new(1)
    release_body = Channel(Nil).new(1)
    origin = TCPServer.new("127.0.0.1", 0)
    origin_port = origin.local_address.port
    spawn do
      conn = origin.accept
      Gori::Proxy::Codec::Http1.read_head(conn)
      conn << "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\nA"
      conn.flush
      release_body.receive
      conn << "BCDE"
      conn.flush
      conn.close
    end

    sink = RecordingSink.new(Channel(Nil).new(1))
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink,
      rewriter: HostScopedBodyRewriter.new(host_match: false))
    proxy.start
    client = TCPSocket.new("127.0.0.1", proxy.port)
    client << "GET /download HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\nConnection: close\r\n\r\n"
    client.flush
    spawn do
      head = Gori::Proxy::Codec::Http1.read_head(client)
      response_head.send(head ? String.new(head) : "")
    end

    saw_head_before_body = false
    select
    when head = response_head.receive
      head.should contain("200 OK")
      saw_head_before_body = true
    when timeout(1.second)
    end
    release_body.send(nil)
    client.gets_to_end
    client.close
    proxy.stop
    origin.close

    saw_head_before_body.should be_true
  end

  # The two rates, in one example (#745 point 1). EVERY affected flow is annotated — "did my
  # rule run on THIS response?" is a per-flow question — while `gori.log` gets ONE line per
  # {direction, host, coding} on the connection, because a page load takes this branch dozens
  # of times and dozens of identical lines are worth nothing.
  it "annotates every affected flow but logs the refusal once per connection (#745)" do
    done = Channel(Nil).new(1)
    origin_port, _ = start_gzip_origin("the SECRET value")

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink, rewriter: HostScopedBodyRewriter.new)
    proxy.start

    logs = Log.capture(level: Log::Severity::Warn) do
      # ONE client socket, so both requests are served by ONE ClientConn — which is what the
      # latch is keyed on. Driven off the sink rather than off the client's reads: the
      # responses are a few dozen bytes and sit in the socket buffer, so nothing here depends
      # on winning a race with a close (the Linux/macOS trap `receive_within` documents).
      client = TCPSocket.new("127.0.0.1", proxy.port)
      client << "GET /one HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n"
      client.flush
      receive_within(done, what: "the first captured response")
      client << "GET /two HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n"
      client.flush
      receive_within(done, what: "the second captured response")
      client.close
    end
    proxy.stop

    sink.responses.size.should eq(2)
    sink.responses.each(&.advisory.should_not be_nil) # per FLOW, every time
    logs.check(:warn, /a BODY rule matching .* was not applied/)
    logs.empty # …and only once, for the whole connection
  end

  it "leaves a response body over MAX_REWRITE_BODY byte-exact (rule no-ops, no unbounded buffer)" do
    seen_body = Channel(String).new(1)
    done = Channel(Nil).new(1)
    # A Content-Length body one byte past the rewrite cap. "SECRET" sits at the FRONT so the
    # rule WOULD match — proving the rule was SKIPPED (not that it just found nothing to change).
    cap = Gori::Proxy::ClientConn::MAX_REWRITE_BODY
    big = "SECRET" + ("x" * (cap + 1 - 6))
    origin_port = start_body_origin(big, seen_body)

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink, rewriter: BodyRewriter.new)
    proxy.start

    client = TCPSocket.new("127.0.0.1", proxy.port)
    client << "GET /big HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n"
    client.flush
    response = client.gets_to_end
    client.close

    done.receive
    proxy.stop
    seen_body.receive # drain (GET carries no body)

    # Over the cap the response-body rule is skipped: the body reaches the client byte-exact,
    # with the ORIGINAL Content-Length (no re-frame) and "SECRET" NOT rewritten to "[HIDDEN]".
    response.should contain("Content-Length: #{big.bytesize}")
    response.should_not contain("[HIDDEN]")
    response.bytesize.should be >= big.bytesize # whole body forwarded, not truncated
  end

  # A chunked body declares no size, so the ceiling is met mid-read — here mid-CHUNK, the case
  # where the decoder state matters: the buffer spills to the client and the stream carries on.
  it "forwards a chunked response body over MAX_REWRITE_BODY byte-exact, unrewritten" do
    seen_body = Channel(String).new(1)
    done = Channel(Nil).new(1)
    cap = Gori::Proxy::ClientConn::MAX_REWRITE_BODY
    big = "SECRET" + ("x" * (cap + 1 - 6))
    origin_port = start_body_origin(big, seen_body, chunked: true)

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink, rewriter: BodyRewriter.new)
    proxy.start

    client = TCPSocket.new("127.0.0.1", proxy.port)
    client << "GET /big HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n"
    client.flush
    response = read_all_bytes(client)
    client.close

    done.receive
    proxy.stop
    seen_body.receive # drain

    wire = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n" \
           "#{big.bytesize.to_s(16)}\r\n#{big}\r\n0\r\n\r\n"
    (response == wire.to_slice).should be_true # exactly what the origin sent, chunk framing and all
    resp = sink.responses.first
    resp.state.should eq(Gori::Store::FlowState::Complete)
    resp.body_size.should eq(wire.bytesize - wire.index!("\r\n\r\n") - 4)
    resp.body_truncated?.should be_true # the capture cap still applies
    resp.advisory.not_nil!.should contain("NOT applied")
  end

  # The read that crosses the ceiling is already off the origin when the spill writes the
  # buffered prefix to the client. A client that has gone fails that write. History still
  # counts the crossing read: the prefix alone is at most the ceiling, so a recorded size
  # at or under it means those bytes were dropped.
  it "keeps the read that crosses the rewrite ceiling when the client has gone" do
    seen_body = Channel(String).new(1)
    done = Channel(Nil).new(1)
    cap = Gori::Proxy::ClientConn::MAX_REWRITE_BODY
    big = "x" * (cap + 64)
    origin_port = start_body_origin(big, seen_body, chunked: true)

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink, rewriter: BodyRewriter.new)
    proxy.start

    client = TCPSocket.new("127.0.0.1", proxy.port)
    client << "GET /big HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\nConnection: close\r\n\r\n"
    client.flush
    client.close

    receive_within(done, what: "the aborted spilled response")
    proxy.stop
    seen_body.receive

    resp = sink.responses.first
    resp.state.should eq(Gori::Store::FlowState::Aborted)
    resp.body_size.not_nil!.should be > cap
    resp.body_truncated?.should be_true
    resp.advisory.not_nil!.should contain("NOT applied")
  end

  it "leaves a request body over MAX_REWRITE_BODY byte-exact (rule no-ops, no unbounded buffer)" do
    seen_body = Channel(String).new(1)
    done = Channel(Nil).new(1)
    origin_port = start_body_origin("ok", seen_body)

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink, rewriter: BodyRewriter.new)
    proxy.start

    cap = Gori::Proxy::ClientConn::MAX_REWRITE_BODY
    body = "ping" + ("x" * (cap + 1 - 4)) # one byte past the cap; "ping" → "PONG!" would match
    client = TCPSocket.new("127.0.0.1", proxy.port)
    client << "POST /submit HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\nContent-Length: #{body.bytesize}\r\n\r\n"
    client << body
    client.flush
    client.gets_to_end
    client.close

    done.receive
    proxy.stop

    # The origin received the body byte-exact (full length, "ping" NOT rewritten to "PONG!") —
    # the rule was skipped rather than buffering the whole oversized upload to rewrite it.
    got = seen_body.receive
    got.bytesize.should eq(body.bytesize)
    got.starts_with?("ping").should be_true
    got.should_not contain("PONG!")
  end

  it "holds a request via the interceptor and forwards an edited version" do
    seen = Channel(String).new(1)
    done = Channel(Nil).new(1)
    origin_port = start_origin("ok", seen)

    store_path = File.tempname("gori-icp", ".db")
    store = Gori::Store.open(store_path)
    interceptor = Gori::Interceptor.new(Gori::Scope.load(store))
    interceptor.toggle # enable

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink, interceptor: interceptor)
    proxy.start

    # decide held messages from another fiber. With intercept on, BOTH the
    # request AND the response are held — edit the request (/hello → /held),
    # forward the response unchanged. Loop (don't break) so both get released.
    spawn do
      loop do
        interceptor.pending.each do |it|
          if it.kind.request?
            interceptor.forward(it.id, String.new(it.raw).sub("/hello", "/held").to_slice)
          else
            interceptor.forward(it.id)
          end
        end
        sleep 0.01.seconds
      end
    end

    client = TCPSocket.new("127.0.0.1", proxy.port)
    client << "GET /hello HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n"
    client.flush
    client.gets_to_end
    client.close

    done.receive
    proxy.stop
    store.close
    File.delete?(store_path)
    File.delete?("#{store_path}-wal")
    File.delete?("#{store_path}-shm")

    seen.receive.should eq("GET /held HTTP/1.1") # upstream saw the edited request
    sink.requests.first.target.should eq("/held")
    # …and History keeps what the CLIENT sent, byte for byte (#1378).
    sink.requests.first.intercept_original.should eq(
      "GET /hello HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n".to_slice)
  end

  it "keeps no original when a held request is forwarded unchanged" do
    seen = Channel(String).new(1)
    done = Channel(Nil).new(1)
    origin_port = start_origin("ok", seen)

    store_path = File.tempname("gori-icu", ".db")
    store = Gori::Store.open(store_path)
    interceptor = Gori::Interceptor.new(Gori::Scope.load(store))
    interceptor.toggle

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink, interceptor: interceptor)
    proxy.start

    spawn do
      loop do
        interceptor.pending.each { |it| interceptor.forward(it.id) }
        sleep 0.01.seconds
      end
    end

    client = TCPSocket.new("127.0.0.1", proxy.port)
    client << "GET /same HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n"
    client.flush
    client.gets_to_end
    client.close

    done.receive
    proxy.stop
    store.close
    File.delete?(store_path)
    File.delete?("#{store_path}-wal")
    File.delete?("#{store_path}-shm")

    seen.receive.should eq("GET /same HTTP/1.1")
    sink.requests.first.intercept_original.should be_nil
  end

  it "caps the kept original of an edited held request at capture_max, like every capture" do
    prev = Gori::Settings.capture_max_mib
    Gori::Settings.capture_max_mib = 1
    seen = Channel(String).new(1)
    done = Channel(Nil).new(1)
    origin_port = start_origin("ok", seen)

    store_path = File.tempname("gori-icc", ".db")
    store = Gori::Store.open(store_path)
    interceptor = Gori::Interceptor.new(Gori::Scope.load(store))
    interceptor.toggle

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink, interceptor: interceptor)
    proxy.start

    edited = "GET /held HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n".to_slice
    spawn do
      loop do
        interceptor.pending.each do |it|
          it.kind.request? ? interceptor.forward(it.id, edited) : interceptor.forward(it.id)
        end
        sleep 0.01.seconds
      end
    end

    head = "POST /big HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\nContent-Length: #{Gori::Settings.capture_max + 4096}\r\n\r\n"
    client = TCPSocket.new("127.0.0.1", proxy.port)
    client << head
    client.write(Bytes.new(Gori::Settings.capture_max + 4096, 'a'.ord.to_u8))
    client.flush
    client.gets_to_end
    client.close

    done.receive
    proxy.stop
    store.close
    File.delete?(store_path)
    File.delete?("#{store_path}-wal")
    File.delete?("#{store_path}-shm")

    seen.receive.should eq("GET /held HTTP/1.1")
    original = sink.requests.first.intercept_original.should_not be_nil
    original.size.should eq(head.bytesize + Gori::Settings.capture_max)
  ensure
    Gori::Settings.capture_max_mib = prev if prev
  end

  it "forwards held bytes byte-exact, preserving a deliberately mismatched Content-Length (P7)" do
    # The proxy must NOT rewrite the bytes the human chose to send — Content-Length
    # sync is the editor's job (InterceptView#pending_edit). A forwarded smuggling
    # probe (CL: 3 but a 7-byte body) reaches the origin verbatim.
    done = Channel(Nil).new(1)
    got = Channel(String).new(1)
    origin = TCPServer.new("127.0.0.1", 0)
    origin_port = origin.local_address.port
    spawn do
      if conn = origin.accept?
        head = Gori::Proxy::Codec::Http1.read_head(conn).not_nil!
        m = String.new(head).match(/Content-Length:\s*(\d+)/i)
        clen = m ? m[1].to_i : 0
        body = Bytes.new(clen)
        conn.read_fully(body) if clen > 0
        got.send("#{clen}:#{String.new(body)}")
        conn << "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
        conn.flush
        conn.close
      end
    rescue
    end

    store_path = File.tempname("gori-icp7", ".db")
    store = Gori::Store.open(store_path)
    interceptor = Gori::Interceptor.new(Gori::Scope.load(store))
    interceptor.toggle

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink, interceptor: interceptor)
    proxy.start

    spawn do
      loop do
        interceptor.pending.each do |it|
          if it.kind.request?
            interceptor.forward(it.id, "POST /e HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\nContent-Length: 3\r\n\r\nSMUGGLE".to_slice)
          else
            interceptor.forward(it.id)
          end
        end
        sleep 0.01.seconds
      end
    end

    client = TCPSocket.new("127.0.0.1", proxy.port)
    client << "POST /e HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\nContent-Length: 2\r\n\r\nab"
    client.flush
    client.gets_to_end
    client.close

    done.receive
    proxy.stop
    store.close
    File.delete?(store_path)
    File.delete?("#{store_path}-wal")
    File.delete?("#{store_path}-shm")

    # Origin saw CL: 3 and read exactly 3 bytes — the proxy did not "fix" the CL to 7.
    got.receive.should eq("3:SMU")
  end

  it "rejects a garbage h2 client preface instead of queueing it in Intercept forever" do
    # RFC 7540 §3.4's client preface start-line ("PRI * HTTP/2.0") happens to be a
    # well-formed-SHAPE HTTP/1.1 request-line. When ALPN doesn't negotiate h2 (the
    # deliberate Tunnel#intercept downgrade while catch mode is on), the h2/gRPC client's
    # preface bytes land on this HTTP/1.1 path and — without the fix — would sail into the
    # Intercept hold queue as a confusing fake "PRI *" request with no way out. It must
    # instead be rejected cleanly: recorded as an error flow, connection closed, never held.
    done = Channel(Nil).new(1)
    store_path = File.tempname("gori-icp-h2", ".db")
    store = Gori::Store.open(store_path)
    interceptor = Gori::Interceptor.new(Gori::Scope.load(store))
    interceptor.toggle # enable catch mode

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink, interceptor: interceptor)
    proxy.start

    client = TCPSocket.new("127.0.0.1", proxy.port)
    client << "PRI * HTTP/2.0\r\n\r\n"
    client.flush

    done.receive # record_error's on_response fires — the connection was rejected, not held
    # The proxy must not have written an HTTP/1.1 response back (a real h2/gRPC client can't
    # parse one) — it just closes. Confirms the client sees a clean EOF, not a hang.
    client.gets_to_end.should eq("")
    client.close

    interceptor.pending.should be_empty # never reached the hold queue
    proxy.stop
    store.close
    File.delete?(store_path)
    File.delete?("#{store_path}-wal")
    File.delete?("#{store_path}-shm")

    sink.requests.last.method.should eq("PRI")
    sink.responses.last.state.error?.should be_true
    sink.responses.last.error.try(&.includes?("h2/gRPC")).should be_true
  end

  it "sandbox blocks an out-of-scope request before it reaches upstream (403 + recorded abort)" do
    done = Channel(Nil).new(1)
    store_path = File.tempname("gori-sbx", ".db")
    store = Gori::Store.open(store_path)
    scope = Gori::Scope.load(store)
    scope.add("include", "host", "acme.test") # only acme.test is allowed
    scope.enable_sandbox
    interceptor = Gori::Interceptor.new(scope)

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink, interceptor: interceptor)
    proxy.start

    # No origin is started: an out-of-scope request must be refused before any dial.
    client = TCPSocket.new("127.0.0.1", proxy.port)
    client << "GET /secret HTTP/1.1\r\nHost: evil.test\r\n\r\n"
    client.flush
    resp = client.gets_to_end
    client.close

    done.receive
    proxy.stop
    store.close
    File.delete?(store_path)
    File.delete?("#{store_path}-wal")
    File.delete?("#{store_path}-shm")

    resp.should contain("403 Forbidden")
    resp.should contain("X-Gori-Sandbox: blocked")
    # …with a line a client can read, naming what was refused, so it stops retrying.
    resp.should contain("Content-Type: text/plain; charset=utf-8")
    resp.should end_with(Gori::Proxy::ClientConn.sandbox_block_body("http://evil.test/secret"))
    resp.should contain("gori sandbox: http://evil.test/secret is outside this project's scope")
    # The blocked attempt is still recorded (visible in History) as an Aborted flow.
    sink.requests.first.host.should eq("evil.test")
    sink.responses.first.state.should eq(Gori::Store::FlowState::Aborted)
    sink.responses.first.error.should eq("blocked by sandbox (out of scope)")
  end

  it "sandbox refuses a CONNECT to a host outside the scope with a readable 403" do
    store_path = File.tempname("gori-sbx-connect", ".db")
    store = Gori::Store.open(store_path)
    scope = Gori::Scope.load(store)
    scope.add("include", "host", "acme.test")
    scope.enable_sandbox
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, RecordingSink.new(Channel(Nil).new(4)),
      interceptor: Gori::Interceptor.new(scope))
    proxy.start
    client = TCPSocket.new("127.0.0.1", proxy.port)
    client << "CONNECT evil.test:443 HTTP/1.1\r\nHost: evil.test:443\r\n\r\n"
    client.flush
    resp = client.gets_to_end
    client.close
    proxy.stop
    store.close
    delete_db_files(store_path)

    resp.should start_with("HTTP/1.1 403 Forbidden")
    resp.should contain("X-Gori-Sandbox: blocked")
    resp.should contain("gori sandbox: evil.test:443 is outside this project's scope")
  end

  it "keeps a sandbox refusal's echo printable and bounded" do
    body = Gori::Proxy::ClientConn.sandbox_block_body("http://a.test/\e[31m\r\nX: y" + "z" * 2000)
    body.should_not contain('\e')
    body.count('\n').should eq(1)
    body.should contain("…")
    body.size.should be < 700
  end

  it "sandbox blocks a request whose doubled-space request line hid the excluded path" do
    # The scope gate used to read `parse_request_head`'s strict `split(' ')` target, which for
    # `GET  /admin HTTP/1.1` is the EMPTY string — so the gate evaluated `http://127.0.0.1:p`,
    # missed `exclude string:/admin`, and forwarded. An origin that collapses the whitespace
    # reads `/admin` all the same, so this was a Sandbox bypass, not a cosmetic parse gap.
    # `Codec::Http1.gate_target` closes it; the bytes still reach the origin byte-exact (P7).
    seen = Channel(String).new(2)
    done = Channel(Nil).new(2)
    origin_port = start_origin("ok", seen)

    store_path = File.tempname("gori-sbx-ws", ".db")
    store = Gori::Store.open(store_path)
    scope = Gori::Scope.load(store)
    scope.add("include", "host", "127.0.0.1")
    scope.add("exclude", "string", "/admin")
    scope.enable_sandbox
    interceptor = Gori::Interceptor.new(scope)

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink, interceptor: interceptor)
    proxy.start

    # Control: the well-formed request line is blocked by the exclude rule.
    plain = TCPSocket.new("127.0.0.1", proxy.port)
    plain << "GET /admin HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n"
    plain.flush
    plain_resp = plain.gets_to_end
    plain.close
    done.receive

    # The bypass shape: same path, one extra space.
    doubled = TCPSocket.new("127.0.0.1", proxy.port)
    doubled << "GET  /admin HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n"
    doubled.flush
    doubled_resp = doubled.gets_to_end
    doubled.close
    done.receive

    # And the tab shape, which handed the gate the VERSION as the target.
    tabbed = TCPSocket.new("127.0.0.1", proxy.port)
    tabbed << "GET\t/admin HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n"
    tabbed.flush
    tabbed_resp = tabbed.gets_to_end
    tabbed.close
    done.receive

    proxy.stop
    store.close
    File.delete?(store_path)
    File.delete?("#{store_path}-wal")
    File.delete?("#{store_path}-shm")

    plain_resp.should contain("403 Forbidden")
    doubled_resp.should contain("403 Forbidden")
    tabbed_resp.should contain("403 Forbidden")
    # Nothing was dialled: every attempt is an Aborted flow, and the origin's 200 never arrives
    # (a forwarded request would have made these responses Ok with a body instead).
    sink.responses.size.should eq(3)
    sink.responses.each do |r|
      r.state.should eq(Gori::Store::FlowState::Aborted)
      r.error.should eq("blocked by sandbox (out of scope)")
    end
  end

  # The strict parse cannot frame these request lines as absolute-form, so the dial follows
  # `Host` (an out-of-scope origin) while the tolerant gate parse recovers `http://ok.test/x`;
  # judged verbatim, `include string ok.test` admitted the request to the `Host` origin.
  it "sandbox judges a recovered absolute target under the host the dial follows" do
    contacted = Channel(String).new(4)
    origin = TCPServer.new("127.0.0.1", 0)
    origin_port = origin.local_address.port
    spawn do
      while conn = origin.accept?
        begin
          head = Gori::Proxy::Codec::Http1.read_head(conn)
          contacted.send(head ? String.new(head) : "") rescue nil
          conn << "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
          conn.flush
        rescue
        ensure
          conn.close rescue nil
        end
      end
    rescue
    end

    store_path = File.tempname("gori-sbx-recovered", ".db")
    store = Gori::Store.open(store_path)
    scope = Gori::Scope.load(store)
    scope.add("include", "string", "ok.test")
    scope.enable_sandbox
    done = Channel(Nil).new(4)
    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink, interceptor: Gori::Interceptor.new(scope))
    proxy.start
    answers = [] of String
    begin
      [" \r\nGET http://ok.test/x HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n",
       " GET http://ok.test/x HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n",
       "GET  http://ok.test/x HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n"].each do |req|
        client = TCPSocket.new("127.0.0.1", proxy.port)
        client.read_timeout = 3.seconds
        client << req
        client.flush
        answers << (client.gets_to_end rescue "")
        client.close
      end
    ensure
      proxy.stop
      origin.close rescue nil
      store.close
      File.delete?(store_path)
      File.delete?("#{store_path}-wal")
      File.delete?("#{store_path}-shm")
    end

    answers.each(&.should(contain("403 Forbidden")))
    hit = select
    when contacted.receive then true
    when timeout(300.milliseconds) then false
    end
    hit.should be_false
  end

  it "still forwards a doubled-space request line byte-exact when the scope allows it" do
    # The gate got stricter; the WIRE did not. gori is a proxy for malformed bytes (P7), so the
    # origin must receive the operator's octets unchanged — doubled space included.
    seen = Channel(String).new(1)
    done = Channel(Nil).new(1)
    origin_port = start_origin("ok", seen)

    store_path = File.tempname("gori-sbx-wsok", ".db")
    store = Gori::Store.open(store_path)
    scope = Gori::Scope.load(store)
    scope.add("include", "host", "127.0.0.1")
    scope.enable_sandbox
    interceptor = Gori::Interceptor.new(scope)

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink, interceptor: interceptor)
    proxy.start

    client = TCPSocket.new("127.0.0.1", proxy.port)
    client << "GET  /hello HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n"
    client.flush
    body = client.gets_to_end
    client.close

    done.receive
    proxy.stop
    store.close
    File.delete?(store_path)
    File.delete?("#{store_path}-wal")
    File.delete?("#{store_path}-shm")

    seen.receive.should eq("GET  /hello HTTP/1.1") # both spaces survived the proxy
    body.should contain("200 OK")
  end

  it "answers 400 (not a silent empty close) when it refuses a request's framing" do
    # gori is right to refuse CL+TE on the live MITM path (DESIGN P7) — but it used to do it
    # by closing with ZERO bytes, which on the wire is indistinguishable from the ORIGIN
    # hanging up. An operator probing a smuggling shape THROUGH gori then cannot tell whose
    # refusal they measured, and scores gori's own defense as a target finding. The distinct
    # answer is the point, mirroring the sandbox 403 one gate above.
    done = Channel(Nil).new(1)
    store_path = File.tempname("gori-framing", ".db")
    store = Gori::Store.open(store_path)
    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink)
    proxy.start

    # No origin is started: the refusal must happen before any dial.
    client = TCPSocket.new("127.0.0.1", proxy.port)
    client << "POST /smug HTTP/1.1\r\nHost: nope.test\r\n" \
              "Content-Length: 6\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n"
    client.flush
    resp = client.gets_to_end
    client.close

    done.receive
    proxy.stop
    store.close
    File.delete?(store_path)
    File.delete?("#{store_path}-wal")
    File.delete?("#{store_path}-shm")

    resp.should contain("400 Bad Request")
    resp.should contain("X-Gori-Error: request-framing")
    # The reason reaches the client, so it matches what History recorded.
    resp.should contain("Transfer-Encoding and Content-Length both present")
    sink.responses.first.error.try(&.includes?("request framing rejected")).should be_true
  end

  it "sandbox passes an in-scope request through to upstream" do
    seen = Channel(String).new(1)
    done = Channel(Nil).new(1)
    origin_port = start_origin("ok", seen)

    store_path = File.tempname("gori-sbx2", ".db")
    store = Gori::Store.open(store_path)
    scope = Gori::Scope.load(store)
    scope.add("include", "host", "127.0.0.1") # the origin host — allowed
    scope.enable_sandbox
    interceptor = Gori::Interceptor.new(scope)

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink, interceptor: interceptor)
    proxy.start

    client = TCPSocket.new("127.0.0.1", proxy.port)
    client << "GET /hello HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n"
    client.flush
    body = client.gets_to_end
    client.close

    done.receive
    proxy.stop
    store.close
    File.delete?(store_path)
    File.delete?("#{store_path}-wal")
    File.delete?("#{store_path}-shm")

    seen.receive.should eq("GET /hello HTTP/1.1") # the origin received it
    body.should contain("200 OK")
  end

  it "evaluates the response intercept condition against the REWRITTEN request line" do
    # Regression: a Match&Replace rule rewrites /hello → /hi. With a response-only
    # catch + condition `path:/hi`, the response gate must match the REWRITTEN path
    # (what was sent + captured + scope-gated), not the original /hello — else the
    # request's response would slip through unheld.
    seen = Channel(String).new(1)
    done = Channel(Nil).new(1)
    origin_port = start_origin("ok", seen)

    store_path = File.tempname("gori-icrw", ".db")
    store = Gori::Store.open(store_path)
    interceptor = Gori::Interceptor.new(Gori::Scope.load(store))
    interceptor.toggle
    interceptor.set_direction(Gori::Interceptor::Direction::ResponseOnly) # stream the request, hold only the response
    interceptor.set_filter("path:/hi")

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink, rewriter: StubRewriter.new, interceptor: interceptor)
    proxy.start

    held_kinds = [] of Gori::Interceptor::Kind
    spawn do
      loop do
        interceptor.pending.each do |it|
          held_kinds << it.kind
          interceptor.forward(it.id)
        end
        sleep 0.01.seconds
      end
    end

    client = TCPSocket.new("127.0.0.1", proxy.port)
    client << "GET /hello HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n"
    client.flush
    client.gets_to_end
    client.close

    done.receive
    proxy.stop
    store.close
    File.delete?(store_path)
    File.delete?("#{store_path}-wal")
    File.delete?("#{store_path}-shm")

    seen.receive.should eq("GET /hi HTTP/1.1")                      # upstream saw the rewritten line
    held_kinds.should contain(Gori::Interceptor::Kind::Response)    # response held: matched /hi (not /hello)
    held_kinds.should_not contain(Gori::Interceptor::Kind::Request) # ResponseOnly → request streamed
  end

  it "drops a held request with a 502 and records it Aborted" do
    done = Channel(Nil).new(1)

    store_path = File.tempname("gori-icd", ".db")
    store = Gori::Store.open(store_path)
    interceptor = Gori::Interceptor.new(Gori::Scope.load(store))
    interceptor.toggle

    sink = RecordingSink.new(done)
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink, interceptor: interceptor)
    proxy.start

    spawn do
      loop do
        if it = interceptor.pending.first?
          interceptor.drop(it.id)
          break
        end
        sleep 0.01.seconds
      end
    end

    client = TCPSocket.new("127.0.0.1", proxy.port)
    client << "GET /secret HTTP/1.1\r\nHost: 127.0.0.1:9\r\n\r\n"
    client.flush
    response = client.gets_to_end
    client.close

    done.receive
    proxy.stop
    store.close
    File.delete?(store_path)
    File.delete?("#{store_path}-wal")
    File.delete?("#{store_path}-shm")

    response.should contain("502")
    response.should contain("X-Gori-Intercept: dropped")
    sink.responses.first.state.should eq(Gori::Store::FlowState::Aborted)
    # The operator's own outcome, which the surfaces tell apart from an upstream error (#1378).
    Gori::Interceptor.dropped?(sink.responses.first.error).should be_true
  end

  it "closes an active blind CONNECT upstream when capture stops" do
    origin = TCPServer.new("127.0.0.1", 0)
    origin_port = origin.local_address.port
    upstream_closed = Channel(Bool).new(1)
    spawn do
      conn = origin.accept
      conn.read_timeout = 5.seconds
      upstream_closed.send(conn.read_byte.nil?)
    rescue IO::Error
      upstream_closed.send(true)
    ensure
      conn.try(&.close)
    end

    sink = RecordingSink.new(Channel(Nil).new(1))
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink)
    proxy.start

    client = TCPSocket.new("127.0.0.1", proxy.port)
    client.read_timeout = 5.seconds
    client << "CONNECT 127.0.0.1:#{origin_port} HTTP/1.1\r\nHost: 127.0.0.1:#{origin_port}\r\n\r\n"
    client.flush
    Gori::Proxy::Codec::Http1.read_head(client).should eq("HTTP/1.1 200 Connection Established\r\n\r\n".to_slice)

    proxy.stop
    receive_within(upstream_closed, 3, "blind CONNECT upstream to close on capture stop").should be_true
    hung_up?(client).should be_true
  ensure
    client.try(&.close)
    proxy.try(&.stop)
    origin.try(&.close)
  end
end
