require "../spec_helper"
require "socket"
require "openssl"
require "file_utils"

include Gori::Proxy
include Gori::Proxy::Tls

# A client names itself to the capture with the username of its proxy credential
# (`HTTPS_PROXY=http://<tag>:x@127.0.0.1:P`, `Gori::ClientTag`). These pin where the tag lands
# (every flow the client sends, through a CONNECT tunnel as well as absolute-form) and that the
# credential itself never leaves gori: not to the origin, not into the stored head.

private class TagRecordingSink < FlowSink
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
    @done.send(nil) rescue nil
  end

  def on_ws_message(flow_id : Int64, direction : String, opcode : Int32, payload : Bytes,
                    shape : Gori::Proxy::WS::Shape = Gori::Proxy::WS::Shape::DEFAULT) : Nil
  end
end

private def basic(userpass : String) : String
  "Basic #{Base64.strict_encode(userpass)}"
end

# A plaintext origin that hands back the whole head it received.
private def start_head_origin(heads : Channel(String)) : Int32
  server = TCPServer.new("127.0.0.1", 0)
  spawn do
    while conn = server.accept?
      begin
        head = Codec::Http1.read_head(conn)
        next unless head
        heads.send(String.new(head))
        conn << "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
        conn.flush
        conn.close
      rescue
      end
    end
  end
  server.local_address.port
end

private def start_tls_head_origin(heads : Channel(String)) : Int32
  cert, key = CertBuilder.build_root("origin.test")
  ctx = ContextFactory.server_context(cert, key, advertise_h2: false)
  server = TCPServer.new("127.0.0.1", 0)
  spawn do
    while raw = server.accept?
      begin
        ssl = OpenSSL::SSL::Socket::Server.new(raw, ctx, sync_close: true)
        head = Codec::Http1.read_head(ssl)
        next unless head # the ALPN probe sends nothing
        heads.send(String.new(head))
        ssl << "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
        ssl.flush
        ssl.close
      rescue
      end
    end
  end
  server.local_address.port
end

private def drain_h2(raw : TCPSocket, ctx : OpenSSL::SSL::Context::Server) : Nil
  ssl = OpenSSL::SSL::Socket::Server.new(raw, ctx, sync_close: true)
  ssl.sync = true
  Gori::Proxy::H2::Frame.read_preface(ssl)
  while Gori::Proxy::H2::Frame.read(ssl)
  end
rescue
end

private def start_h2_origin_for_tag : Int32
  cert, key = CertBuilder.build_root("origin.test")
  ctx = ContextFactory.server_context(cert, key, advertise_h2: true)
  origin = TCPServer.new("127.0.0.1", 0)
  spawn do
    while raw = origin.accept?
      spawn { drain_h2(raw, ctx) }
    end
  end
  origin.local_address.port
end

private def with_tag_proxy(&)
  dir = File.tempname("gori-client-tag-ca")
  Dir.mkdir_p(dir)
  done = Channel(Nil).new(8)
  sink = TagRecordingSink.new(done)
  proxy = Server.new("127.0.0.1", 0, sink, tls: Tunnel.new(CertAuthority.load_or_create(dir), verify_upstream: false))
  proxy.start
  begin
    yield proxy, sink, done, dir
  ensure
    proxy.stop
    FileUtils.rm_rf(dir)
  end
end

private def send_raw(port : Int32, request : String) : String
  client = TCPSocket.new("127.0.0.1", port)
  client.read_timeout = 5.seconds
  client << request
  client.flush
  out = client.gets_to_end rescue ""
  client.close
  out
end

private def receive_head(heads : Channel(String)) : String
  select
  when head = heads.receive then head
  when timeout(5.seconds) then fail "the origin never read a request"
  end
end

private def connect_tls(proxy_port : Int32, origin_port : Int32, ca_dir : String, credential : String?,
                        alpn : String? = nil) : OpenSSL::SSL::Socket::Client
  raw = TCPSocket.new("127.0.0.1", proxy_port)
  raw << "CONNECT localhost:#{origin_port} HTTP/1.1\r\nHost: localhost:#{origin_port}\r\n"
  raw << "Proxy-Authorization: #{credential}\r\n" if credential
  raw << "\r\n"
  raw.flush
  String.new(Codec::Http1.read_head(raw).not_nil!).should contain("200")
  ctx = OpenSSL::SSL::Context::Client.new
  ctx.alpn_protocol = alpn if alpn
  ca_cert = Cert.read_pem(File.join(ca_dir, "root.crt.pem"))
  LibCrypto.x509_store_add_cert(LibSSL.ssl_ctx_get_cert_store(ctx.to_unsafe), ca_cert.handle)
  tls = OpenSSL::SSL::Socket::Client.new(raw, context: ctx, sync_close: true, hostname: "localhost")
  tls.sync = true
  tls
end

describe "proxy client tags (Gori::ClientTag)" do
  it "tags an absolute-form request and strips its Basic credential before forwarding or recording" do
    heads = Channel(String).new(4)
    origin = start_head_origin(heads)
    with_tag_proxy do |proxy, sink, done, _dir|
      reply = send_raw(proxy.port, "GET http://127.0.0.1:#{origin}/x HTTP/1.1\r\nHost: 127.0.0.1:#{origin}\r\n" \
                                   "Proxy-Authorization: #{basic("agent-7:secret-pass")}\r\nConnection: close\r\n\r\n")
      forwarded = receive_head(heads)
      done.receive
      reply.should start_with("HTTP/1.1 200 OK")
      forwarded.downcase.should_not contain("proxy-authorization")
      forwarded.should_not contain(Base64.strict_encode("agent-7:secret-pass"))
      req = sink.requests.first
      req.client_tag.should eq("agent-7")
      String.new(req.head).downcase.should_not contain("proxy-authorization")
      String.new(req.head).should contain("Host: 127.0.0.1:#{origin}")
    end
  end

  it "strips a Basic credential that names no valid tag, and records the flow untagged" do
    heads = Channel(String).new(4)
    origin = start_head_origin(heads)
    with_tag_proxy do |proxy, sink, done, _dir|
      send_raw(proxy.port, "GET http://127.0.0.1:#{origin}/x HTTP/1.1\r\nHost: 127.0.0.1:#{origin}\r\n" \
                           "Proxy-Authorization: #{basic("not a tag:pw")}\r\nConnection: close\r\n\r\n")
      receive_head(heads).downcase.should_not contain("proxy-authorization")
      done.receive
      sink.requests.first.client_tag.should be_nil
    end
  end

  it "leaves a non-Basic Proxy-Authorization and an untagged client exactly as before" do
    heads = Channel(String).new(4)
    origin = start_head_origin(heads)
    with_tag_proxy do |proxy, sink, done, _dir|
      send_raw(proxy.port, "GET http://127.0.0.1:#{origin}/x HTTP/1.1\r\nHost: 127.0.0.1:#{origin}\r\n" \
                           "Proxy-Authorization: Bearer tok\r\nConnection: close\r\n\r\n")
      receive_head(heads).should contain("Proxy-Authorization: Bearer tok")
      done.receive
      send_raw(proxy.port, "GET http://127.0.0.1:#{origin}/y HTTP/1.1\r\nHost: 127.0.0.1:#{origin}\r\nConnection: close\r\n\r\n")
      receive_head(heads)
      done.receive
      sink.requests.map(&.client_tag).should eq([nil, nil])
      String.new(sink.requests.first.head).should contain("Proxy-Authorization: Bearer tok")
    end
  end

  it "tags every request inside a CONNECT tunnel with the tag its CONNECT named" do
    heads = Channel(String).new(4)
    origin = start_tls_head_origin(heads)
    with_tag_proxy do |proxy, sink, done, dir|
      tls = connect_tls(proxy.port, origin, dir, basic("scanner:x"))
      tls << "GET /in-tunnel HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
      tls.flush
      tls.gets_to_end.should contain("200 OK")
      tls.close rescue nil
      receive_head(heads).should start_with("GET /in-tunnel HTTP/1.1")
      done.receive
      sink.requests.first.client_tag.should eq("scanner")
      sink.requests.first.target.should eq("/in-tunnel")
    end
  end

  it "tags an HTTP/2 stream inside a tagged tunnel" do
    origin = start_h2_origin_for_tag
    with_tag_proxy do |proxy, sink, _done, dir|
      tls = connect_tls(proxy.port, origin, dir, basic("h2-agent:x"), alpn: "h2")
      tls.alpn_protocol.should eq("h2")
      block = Gori::Proxy::H2::HPACK::Encoder.new.encode([{":method", "GET"}, {":scheme", "https"},
                                                          {":authority", "localhost"}, {":path", "/h2"}])
      tls.write(Gori::Proxy::H2::Frame::PREFACE)
      tls.write(Gori::Proxy::H2::Frame::Header.new(0x4_u8, 0_u8, 0_u32, Bytes.new(0)).wire_bytes)
      tls.write(Gori::Proxy::H2::Frame::Header.new(Gori::Proxy::H2::Frame::Type::Headers.value,
        Gori::Proxy::H2::Frame::END_HEADERS | Gori::Proxy::H2::Frame::END_STREAM, 1_u32, block).wire_bytes)
      tls.flush
      50.times { break unless sink.requests.empty?; sleep 20.milliseconds }
      tls.close rescue nil
      sink.requests.size.should be > 0
      sink.requests.first.target.should eq("/h2")
      sink.requests.first.client_tag.should eq("h2-agent")
    end
  end

  it "leaves an untagged tunnel's flows untagged" do
    heads = Channel(String).new(4)
    origin = start_tls_head_origin(heads)
    with_tag_proxy do |proxy, sink, done, dir|
      tls = connect_tls(proxy.port, origin, dir, nil)
      tls << "GET /plain HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
      tls.flush
      tls.gets_to_end
      tls.close rescue nil
      receive_head(heads)
      done.receive
      sink.requests.first.client_tag.should be_nil
    end
  end
end

describe Gori::Proxy::TaggedSink do
  it "stamps its tag on requests without overwriting one already set, and passes the rest through" do
    done = Channel(Nil).new(2)
    inner = TagRecordingSink.new(done)
    sink = Gori::Proxy::TaggedSink.new(inner, "t1")
    req = Gori::FlowMapper.request(Codec::Http1.parse_request_head("GET / HTTP/1.1\r\nHost: a\r\n\r\n".to_slice),
      scheme: "http", host: "a", port: 80, created_at: 1_i64, source: Gori::FlowSource::Kind::Proxy)
    sink.on_request(req).should eq(1)
    sink.on_request_deferred(req).receive.should eq(2)
    already = req
    already.client_tag = "kept"
    sink.on_request(already)
    inner.requests.map(&.client_tag).should eq(["t1", "t1", "kept"])
    sink.on_response(Gori::FlowMapper.error_response(1_i64, "x"))
    inner.responses.size.should eq(1)
  end
end
