require "../spec_helper"
require "socket"

# Regression coverage for two proxy fixes surfaced by concurrent-load benchmarking:
#   1. Server#accept_loop captured the `client` loop variable in a `spawn do…end`
#      block. Under a burst of simultaneous connections the next `accept?` reassigned
#      it before the fiber ran, so fibers raced one socket and the rest were reset.
#   2. ClientConn now reuses ONE upstream connection across a client's keep-alive
#      requests (was: fresh TCP/TLS dial per request), with a transparent redial+
#      resend when a reused idle connection is found stale.

private class CountingSink < Gori::Proxy::FlowSink
  def initialize
    @requests = Atomic(Int32).new(0)
    @responses = Atomic(Int32).new(0)
  end

  def on_request(req : Gori::Store::CapturedRequest) : Int64
    (@requests.add(1) + 1).to_i64
  end

  def on_response(resp : Gori::Store::CapturedResponse) : Nil
    @responses.add(1)
  end

  def on_ws_message(flow_id : Int64, direction : String, opcode : Int32, payload : Bytes,
                    shape : Gori::Proxy::WS::Shape = Gori::Proxy::WS::Shape::DEFAULT) : Nil
  end

  def request_count : Int32
    @requests.get
  end

  def response_count : Int32
    @responses.get
  end
end

# Reference-type counter — shared across fibers (an Atomic struct would be
# COPIED when returned in the tuple, breaking the count).
private class ConnCounter
  def initialize
    @n = Atomic(Int32).new(0)
  end

  def inc : Nil
    @n.add(1)
  end

  def get : Int32
    @n.get
  end
end

# Keep-alive origin: one fiber per connection loops serving requests until the
# peer closes. Counts how many connections it accepted (the reuse signal).
private def start_keepalive_origin(body : String) : {Int32, ConnCounter}
  origin = TCPServer.new("127.0.0.1", 0)
  port = origin.local_address.port
  conns = ConnCounter.new
  spawn do
    while conn = origin.accept?
      conns.inc
      spawn ka_serve(conn, body) # call form copies `conn` (no loop-var capture)
    end
  end
  {port, conns}
end

private def ka_serve(conn : TCPSocket, body : String) : Nil
  loop do
    head = Gori::Proxy::Codec::Http1.read_head(conn)
    break if head.nil?
    conn << "HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\n\r\n" << body
    conn.flush
  end
rescue
ensure
  conn.close rescue nil
end

# Idle-closing origin: serves ONE keep-alive response per connection then closes,
# simulating a server whose keep-alive idle timeout fired between requests.
private def start_idle_closing_origin(body : String, closed : Channel(Nil)? = nil) : {TCPServer, ConnCounter}
  origin = TCPServer.new("127.0.0.1", 0)
  conns = ConnCounter.new
  spawn do
    while conn = origin.accept?
      conns.inc
      spawn ka_once_then_close(conn, body, closed)
    end
  end
  {origin, conns}
end

private def ka_once_then_close(conn : TCPSocket, body : String, closed : Channel(Nil)?) : Nil
  head = Gori::Proxy::Codec::Http1.read_head(conn)
  return if head.nil?
  # keep-alive headers (no Connection: close) but the socket is dropped right
  # after — the proxy will park this upstream for reuse, then find it stale.
  conn << "HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\n\r\n" << body
  conn.flush
ensure
  conn.close rescue nil
  closed.try(&.send(nil))
end

# HTTP/1.0 origin: replies "HTTP/1.0 200" with NO Connection header (HTTP/1.0
# default = the server closes), but keeps its socket open and would serve more.
# A correct proxy must NOT assume persistence and must redial per request.
private def start_http10_origin(body : String) : {Int32, ConnCounter}
  origin = TCPServer.new("127.0.0.1", 0)
  port = origin.local_address.port
  conns = ConnCounter.new
  spawn do
    while conn = origin.accept?
      conns.inc
      spawn http10_serve(conn, body)
    end
  end
  {port, conns}
end

private def http10_serve(conn : TCPSocket, body : String) : Nil
  loop do
    head = Gori::Proxy::Codec::Http1.read_head(conn)
    break if head.nil?
    conn << "HTTP/1.0 200 OK\r\nContent-Length: #{body.bytesize}\r\n\r\n" << body
    conn.flush
  end
rescue
ensure
  conn.close rescue nil
end

# Reads one HTTP/1.1 response (status+headers, then Content-Length body).
private def read_one_response(sock : IO) : String
  cl = 0
  String.build do |io|
    while (line = sock.gets("\r\n", chomp: false))
      io << line
      break if line == "\r\n"
      low = line.downcase
      cl = line.split(':', 2)[1].strip.to_i? || 0 if low.starts_with?("content-length:")
    end
    if cl > 0
      buf = Bytes.new(cl)
      sock.read_fully(buf)
      io.write(buf)
    end
  end
end

describe "Gori::Proxy concurrency & upstream reuse" do
  it "serves a burst of simultaneous connections without resetting any (accept-loop capture regression)" do
    port, _ = start_keepalive_origin("burst-ok")
    sink = CountingSink.new
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink)
    proxy.start

    n = 24
    results = Channel(String?).new(n)
    n.times do
      spawn do
        body = begin
          c = TCPSocket.new("127.0.0.1", proxy.port)
          c.sync = true
          c << "GET /b HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\n\r\n"
          c.flush
          r = read_one_response(c)
          c.close
          r
        rescue ex
          nil
        end
        results.send(body)
      end
    end

    ok = 0
    n.times do
      r = results.receive
      ok += 1 if r && r.includes?("burst-ok")
    end
    proxy.stop

    # Every concurrent client must get its correct response (was ~1/N before the fix).
    ok.should eq(n)
  end

  it "reuses a single upstream connection across a client's keep-alive requests" do
    port, conns = start_keepalive_origin("reuse-ok")
    sink = CountingSink.new
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink)
    proxy.start

    client = TCPSocket.new("127.0.0.1", proxy.port)
    client.sync = true
    requests = 6
    requests.times do
      client << "GET /r HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\n\r\n"
      client.flush
      read_one_response(client).should contain("reuse-ok")
    end
    client.close

    # Wait for all responses to be captured, then assert the origin saw exactly
    # ONE connection (the upstream was reused, not redialed per request).
    Fiber.yield
    sleep 0.05.seconds
    proxy.stop

    conns.get.should eq(1)
    sink.response_count.should eq(requests)
  end

  it "transparently redials when a reused upstream went stale (idle keep-alive closed)" do
    origin, conns = start_idle_closing_origin("retry-ok")
    port = origin.local_address.port
    sink = CountingSink.new
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink)
    proxy.start

    client = TCPSocket.new("127.0.0.1", proxy.port)
    client.sync = true

    # Request 1: served on connection 1, which the origin then closes.
    client << "GET /one HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\n\r\n"
    client.flush
    read_one_response(client).should contain("retry-ok")

    # Request 2: the parked upstream is now stale → proxy must redial + resend
    # and still deliver a correct response on the same client connection.
    client << "GET /two HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\n\r\n"
    client.flush
    read_one_response(client).should contain("retry-ok")
    client.close

    sleep 0.05.seconds
    proxy.stop

    conns.get.should eq(2) # one per request — the stale reuse forced a fresh dial
    sink.response_count.should eq(2)
  ensure
    origin.try(&.close)
  end

  it "dials a fresh upstream before sending a POST when the parked origin has closed" do
    closed = Channel(Nil).new(2)
    origin, conns = start_idle_closing_origin("post-ok", closed)
    port = origin.local_address.port
    sink = CountingSink.new
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink)
    proxy.start

    client = TCPSocket.new("127.0.0.1", proxy.port)
    client.sync = true
    client.read_timeout = 5.seconds

    client << "GET /first HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\n\r\n"
    client.flush
    read_one_response(client).should contain("post-ok")
    receive_within(closed, 5, "the idle origin to close")

    client << "POST /second HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\nContent-Length: 0\r\n\r\n"
    client.flush
    read_one_response(client).should contain("post-ok")
    conns.get.should eq(2)
  ensure
    client.try(&.close)
    proxy.try(&.stop)
    origin.try(&.close)
  end

  it "does not resend a POST after it reached a reused origin that then closed" do
    origin = TCPServer.new("127.0.0.1", 0)
    port = origin.local_address.port
    received = Channel(Bytes?).new(1)
    spawn do
      conn = origin.accept
      Gori::Proxy::Codec::Http1.read_head(conn)
      conn << "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nfirst"
      conn.flush
      received.send(Gori::Proxy::Codec::Http1.read_head(conn))
      conn.close
      # A fresh dial can succeed, so an accidental replay has a distinct result.
      if replay = origin.accept?
        Gori::Proxy::Codec::Http1.read_head(replay)
        replay << "HTTP/1.1 200 OK\r\nContent-Length: 8\r\n\r\nreplayed"
        replay.flush
      end
    rescue IO::Error
    ensure
      conn.try(&.close)
      replay.try(&.close)
    end

    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, CountingSink.new)
    proxy.start
    client = TCPSocket.new("127.0.0.1", proxy.port)
    client.read_timeout = 5.seconds
    client << "GET /first HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\n\r\n"
    client.flush
    read_one_response(client).should contain("first")

    client << "POST /second HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\n\r\n"
    client.flush
    read_one_response(client).should be_empty
    String.new(receive_within(received, 5, "the origin to receive the POST").not_nil!).should start_with("POST /second ")
  ensure
    client.try(&.close)
    proxy.try(&.stop)
    origin.try(&.close)
  end

  it "does not reuse an HTTP/1.0 origin connection (origin-side keep-alive)" do
    port, conns = start_http10_origin("v10-ok")
    sink = CountingSink.new
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink)
    proxy.start

    client = TCPSocket.new("127.0.0.1", proxy.port)
    client.sync = true
    3.times do
      client << "GET /v10 HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\n\r\n"
      client.flush
      read_one_response(client).should contain("v10-ok")
    end
    client.close

    sleep 0.05.seconds
    proxy.stop

    # The origin spoke HTTP/1.0 without keep-alive, so each request must redial
    # (no parking of a connection the origin won't persist).
    conns.get.should eq(3)
    sink.response_count.should eq(3)
  end
end
