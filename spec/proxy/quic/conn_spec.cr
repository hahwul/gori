require "../../spec_helper"

{% skip_file if flag?(:without_http3) %}

require "../../../src/gori/proxy/quic/listener"
require "../../../src/gori/proxy/quic/client"
require "../../../src/gori/proxy/quic/tls"

private alias Quic = Gori::Proxy::Quic
private alias Tls = Gori::Proxy::Tls

# A loopback QUIC endpoint pair: a real `Quic::Listener` with a throwaway CA, and a way to
# dial it. Nothing below the streams is faked — every example here has done a TLS 1.3
# handshake inside QUIC and moved its bytes through ngtcp2's loss recovery and flow control.
private class Loopback
  getter port : Int32
  getter ca : Tls::Cert
  getter accepted = [] of Quic::Conn
  # The SNI each handshake named, in order.
  getter names = [] of String?
  property? refuse : Bool = false

  @listener : Quic::Listener

  def initialize(host : String = "localhost", limits : Quic::Limits = Quic::Limits.new(max_bidi: 100_u64),
                 &handler : Quic::Conn ->)
    @ca, ca_key = Tls::CertBuilder.build_root("gori spec quic CA")
    leaf, leaf_key = Tls::CertBuilder.build_leaf(host, @ca, ca_key)
    ca = @ca
    socket = UDPSocket.new
    socket.bind("127.0.0.1", 0)
    @port = socket.local_address.port
    names = @names
    select_certificate = ->(name : String?, ssl : LibSSL::SSL) : Bool {
      names << name
      !@refuse && Quic::Tls.install_leaf(ssl, leaf, leaf_key, ca)
    }
    accepted = @accepted
    @listener = Quic::Listener.new(socket, Quic::Tls.server_context, limits: limits,
      select_certificate: select_certificate) do |conn|
      accepted << conn
      handler.call(conn)
    end
    listener = @listener
    spawn { listener.run }
  end

  def self.open(host : String = "localhost", limits : Quic::Limits = Quic::Limits.new(max_bidi: 100_u64),
                handler : Quic::Conn -> = ->(_conn : Quic::Conn) { }, &)
    loopback = new(host, limits, &handler)
    begin
      yield loopback
    ensure
      loopback.close
    end
  end

  def size : Int32
    @listener.size
  end

  def close : Nil
    @listener.close
  end

  def dial(*, verify : Bool = false, sni : String? = "localhost", alpn : String = "h3",
           timeout : Time::Span = 5.seconds, limits : Quic::Limits = Quic::Limits.new) : Quic::Conn
    context = client_context(verify, alpn, verify ? @ca : nil)
    Quic::Client.connect(Socket::IPAddress.new("127.0.0.1", @port), context, sni: sni,
      verify_host: verify ? sni : nil, timeout: timeout, alpn: alpn, limits: limits)
  end
end

# A dialing TLS context of the spec's own: the proxy's are cached per process, and trusting
# a throwaway CA in one of those would leak into every later example.
private def client_context(verify : Bool, alpn : String = "h3", ca : Tls::Cert? = nil) : OpenSSL::SSL::Context::Client
  context = verify ? OpenSSL::SSL::Context::Client.new : OpenSSL::SSL::Context::Client.insecure
  context.alpn_protocol = alpn
  ca.try { |root| LibCrypto.x509_store_add_cert(LibSSL.ssl_ctx_get_cert_store(context), root.handle) }
  context
end

# Echo every bidirectional stream back to its opener, FIN included.
private def echo(conn : Quic::Conn) : Nil
  conn.await_handshake(5.seconds)
  while stream = conn.accept_stream
    spawn_echo(stream)
  end
rescue IO::Error
end

private def spawn_echo(stream : Quic::Stream) : Nil
  spawn do
    while (chunk = stream.read_chunk) && !chunk.empty?
      stream.write(chunk)
    end
    stream.close_write
  rescue IO::Error
  end
end

private def read_all(stream : Quic::Stream) : Bytes
  io = IO::Memory.new
  while (chunk = stream.read_chunk) && !chunk.empty?
    io.write(chunk)
  end
  io.to_slice
end

# A client whose every send parks its fiber, as a UDP socket with a full buffer does.
private class ParkingClient < Quic::Client
  def send_datagram(bytes : Bytes, to : ::Socket::IPAddress) : Nil
    sleep 100.microseconds
    super
  end
end

private ECHO = ->(conn : Quic::Conn) { echo(conn) }

describe Gori::Proxy::Quic::Conn do
  it "completes a handshake and reports the negotiated ALPN and the SNI the client named" do
    Loopback.open do |loopback|
      conn = loopback.dial(sni: "localhost")
      begin
        conn.handshake_done?.should be_true
        conn.alpn.should eq("h3")
        conn.dead?.should be_false
        conn.server?.should be_false
        loopback.names.should eq(["localhost"])
        loopback.accepted.first.server?.should be_true
        loopback.accepted.first.server_name.should eq("localhost")
      ensure
        conn.close
      end
    end
  end

  it "carries a stream both ways and ends it with FIN" do
    Loopback.open(handler: ECHO) do |loopback|
      conn = loopback.dial
      begin
        stream = conn.open_bidi
        stream.bidi?.should be_true
        stream.local?.should be_true
        stream.write("hello quic".to_slice)
        stream.close_write
        String.new(read_all(stream)).should eq("hello quic")
        stream.eof?.should be_true
      ensure
        conn.close
      end
    end
  end

  # 6 MiB is several times both the stream window (1 MiB) and the connection window (8 MiB
  # in, shared), so this only finishes if MAX_STREAM_DATA and MAX_DATA are being extended
  # as the reader consumes.
  it "moves a payload far larger than its flow-control windows, intact" do
    Loopback.open(handler: ECHO) do |loopback|
      conn = loopback.dial
      begin
        payload = Random.new(825).random_bytes(6 * 1024 * 1024)
        stream = conn.open_bidi
        stream.read_timeout = 20.seconds
        stream.write_timeout = 20.seconds
        spawn do
          stream.write(payload)
          stream.close_write
        rescue IO::Error
        end
        back = read_all(stream)
        back.size.should eq(payload.size)
        (back == payload).should be_true
      ensure
        conn.close
      end
    end
  end

  # The reader feeds ngtcp2 while a send is parked. A flush that then went on with the time it
  # started at had ngtcp2 abort the whole process: its clock must never run backwards.
  it "survives datagrams arriving while a send is parked" do
    Loopback.open(handler: ECHO) do |loopback|
      conn = ParkingClient.connect(Socket::IPAddress.new("127.0.0.1", loopback.port), client_context(false),
        sni: "localhost", verify_host: nil, timeout: 10.seconds)
      begin
        payload = Random.new(7).random_bytes(256 * 1024)
        stream = conn.open_bidi
        stream.read_timeout = 20.seconds
        stream.write_timeout = 20.seconds
        spawn do
          stream.write(payload)
          stream.close_write
        rescue IO::Error
        end
        (read_all(stream) == payload).should be_true
      ensure
        conn.close
      end
    end
  end

  it "runs many streams at once without mixing their bytes" do
    Loopback.open(handler: ECHO) do |loopback|
      conn = loopback.dial
      begin
        results = Channel({Int32, String}).new(40)
        40.times do |i|
          spawn do
            stream = conn.open_bidi
            stream.read_timeout = 10.seconds
            stream.write(("stream-#{i}-" * 200).to_slice)
            stream.close_write
            results.send({i, String.new(read_all(stream))})
          rescue ex
            results.send({i, "error: #{ex.message}"})
          end
        end
        40.times do
          i, body = results.receive
          body.should eq("stream-#{i}-" * 200)
        end
      ensure
        conn.close
      end
    end
  end

  it "holds the opener to the peer's stream limit until a stream is finished" do
    Loopback.open(limits: Quic::Limits.new(max_bidi: 2_u64), handler: ECHO) do |loopback|
      conn = loopback.dial
      begin
        conn.bidi_streams_left.should eq(2_u64)
        first = conn.open_bidi
        conn.open_bidi
        conn.bidi_streams_left.should eq(0_u64)
        expect_raises(Quic::Error, /stream/i) { conn.open_bidi(200.milliseconds) }
        # Finishing one, in both directions, returns its credit.
        first.close_write
        read_all(first)
        third = conn.open_bidi(3.seconds)
        third.write("ok".to_slice)
        third.close_write
        String.new(read_all(third)).should eq("ok")
      ensure
        conn.close
      end
    end
  end

  describe "stream resets" do
    it "surfaces the peer's RESET_STREAM code to the reader" do
      handler = ->(conn : Quic::Conn) do
        conn.await_handshake(5.seconds)
        if stream = conn.accept_stream
          stream.read_chunk
          stream.reset(0x010c_u64)
        end
        nil
      end
      Loopback.open(handler: handler) do |loopback|
        conn = loopback.dial
        begin
          stream = conn.open_bidi
          stream.read_timeout = 5.seconds
          stream.write("x".to_slice)
          error = expect_raises(Quic::Error, "H3_REQUEST_CANCELLED") { read_all(stream) }
          error.kind.should eq(Quic::Error::Kind::Stream)
          error.code.should eq(0x010c_u64)
          error.application?.should be_true
          stream.reset_code.should eq(0x010c_u64)
          # One stream's reset is not the connection's.
          conn.dead?.should be_false
        ensure
          conn.close
        end
      end
    end

    # The credit is returned from inside ngtcp2's own callback, where the connection may not be
    # written to: it goes out with the flush that follows.
    it "gives back the window of streams the peer reset before they were read" do
      handler = ->(conn : Quic::Conn) do
        conn.await_handshake(5.seconds)
        6.times do
          stream = conn.open_uni
          stream.write(Bytes.new(24_000, 0x41_u8))
          sleep 20.milliseconds
          stream.reset(0x010c_u64)
        end
        last = conn.open_uni
        last.write("done".to_slice)
        last.close_write
        nil
      end
      Loopback.open(handler: handler) do |loopback|
        conn = loopback.dial(limits: Quic::Limits.new(stream_window: 32_768_u64, conn_window: 49_152_u64))
        begin
          unread = Array.new(6) { conn.accept_stream(5.seconds).not_nil! }
          last = conn.accept_stream(5.seconds).not_nil!
          last.read_timeout = 5.seconds
          String.new(read_all(last)).should eq("done")
          unread.each(&.buffered.should(eq(0)))
          conn.dead?.should be_false
        ensure
          conn.close
        end
      end
    end

    it "surfaces the peer's STOP_SENDING code to the writer" do
      handler = ->(conn : Quic::Conn) do
        conn.await_handshake(5.seconds)
        conn.accept_stream.try(&.stop(0x010b_u64))
        nil
      end
      Loopback.open(handler: handler) do |loopback|
        conn = loopback.dial
        begin
          stream = conn.open_bidi
          stream.write_timeout = 5.seconds
          stream.write("first".to_slice)
          error = expect_raises(Quic::Error) do
            200.times do
              stream.write(Bytes.new(16_384))
              sleep 5.milliseconds
            end
          end
          error.kind.should eq(Quic::Error::Kind::Stream)
          error.application?.should be_true
          error.message.not_nil!.should contain("the peer stopped reading the stream")
          # The code itself needs ngtcp2 1.24's `recv_stop_sending`; an older library only
          # shows the refusal.
          if Quic.reports_stop_sending?
            error.message.not_nil!.should contain("H3_REQUEST_REJECTED")
            error.code.should eq(0x010b_u64)
            stream.stop_code.should eq(0x010b_u64)
          end
          conn.dead?.should be_false
        ensure
          conn.close
        end
      end
    end
  end

  describe "connection close" do
    it "tells the peer's blocked reader why, with the application code" do
      handler = ->(conn : Quic::Conn) do
        conn.await_handshake(5.seconds)
        conn.accept_stream
        conn.close(0x0101_u64, "spec says no")
        nil
      end
      Loopback.open(handler: handler) do |loopback|
        conn = loopback.dial
        stream = conn.open_bidi
        stream.read_timeout = 5.seconds
        stream.write("x".to_slice)
        error = expect_raises(Quic::Error) { read_all(stream) }
        error.kind.should eq(Quic::Error::Kind::Closed)
        error.code.should eq(0x0101_u64)
        error.application?.should be_true
        error.message.not_nil!.should contain("H3_GENERAL_PROTOCOL_ERROR")
        conn.dead?.should be_true
        conn.error.should_not be_nil
        expect_raises(Quic::Error) { conn.open_bidi(200.milliseconds) }
      end
    end

    it "badges the control bytes in the peer's reason" do
      handler = ->(conn : Quic::Conn) do
        conn.await_handshake(5.seconds)
        conn.accept_stream
        conn.close(0x0101_u64, "refused\e]0;QUICPWN\a\u{9b}31m")
        nil
      end
      Loopback.open(handler: handler) do |loopback|
        conn = loopback.dial
        stream = conn.open_bidi
        stream.read_timeout = 5.seconds
        stream.write("x".to_slice)
        message = expect_raises(Quic::Error) { read_all(stream) }.message.not_nil!
        message.should contain("(refused⟨ESC⟩]0;QUICPWN⟨BEL⟩")
        message.each_char.any?(&.control?).should be_false
      end
    end

    it "frees the listener's slot once a connection is gone" do
      Loopback.open(handler: ECHO) do |loopback|
        conn = loopback.dial
        loopback.size.should eq(1)
        conn.close
        deadline = Time.instant + 3.seconds
        until loopback.size == 0 || Time.instant > deadline
          sleep 20.milliseconds
        end
        loopback.size.should eq(0)
      end
    end

    it "ends an idle connection at its idle timeout" do
      limits = Quic::Limits.new(max_bidi: 100_u64, idle_timeout: 400.milliseconds)
      Loopback.open(limits: limits) do |loopback|
        conn = loopback.dial(limits: Quic::Limits.new(idle_timeout: 400.milliseconds))
        conn.dead?.should be_false
        deadline = Time.instant + 3.seconds
        until conn.dead? || Time.instant > deadline
          sleep 50.milliseconds
        end
        conn.dead?.should be_true
        conn.error.not_nil!.kind.should eq(Quic::Error::Kind::Timeout)
      end
    end

    it "closes every live connection when the listener closes" do
      Loopback.open(handler: ECHO) do |loopback|
        conn = loopback.dial
        stream = conn.open_bidi
        stream.read_timeout = 5.seconds
        loopback.close
        expect_raises(Quic::Error) { read_all(stream) }
        conn.dead?.should be_true
      end
    end
  end

  describe "handshake failures" do
    it "times out against a port nothing answers on" do
      socket = UDPSocket.new
      socket.bind("127.0.0.1", 0)
      port = socket.local_address.port
      begin
        started = Time.instant
        error = expect_raises(Quic::Error) do
          Quic::Client.connect(Socket::IPAddress.new("127.0.0.1", port),
            client_context(false), sni: "localhost", verify_host: nil,
            timeout: 400.milliseconds)
        end
        error.kind.should eq(Quic::Error::Kind::Timeout)
        (Time.instant - started).should be < 3.seconds
      ensure
        socket.close
      end
    end

    it "verifies the certificate against the name it was asked to, and says so when it fails" do
      Loopback.open(host: "localhost") do |loopback|
        conn = loopback.dial(verify: true, sni: "localhost")
        conn.handshake_done?.should be_true
        conn.close

        error = expect_raises(Quic::Error) { loopback.dial(verify: true, sni: "other.example") }
        error.kind.should eq(Quic::Error::Kind::TlsVerify)
      end
    end

    it "refuses a certificate from a CA the client does not trust" do
      Loopback.open do |loopback|
        context = client_context(true)
        error = expect_raises(Quic::Error) do
          Quic::Client.connect(Socket::IPAddress.new("127.0.0.1", loopback.port), context,
            sni: "localhost", verify_host: "localhost", timeout: 3.seconds)
        end
        error.kind.should eq(Quic::Error::Kind::TlsVerify)
      end
    end

    it "fails the handshake when the listener declines the name" do
      Loopback.open do |loopback|
        loopback.refuse = true
        error = expect_raises(Quic::Error) { loopback.dial(timeout: 3.seconds) }
        error.kind.in?(Quic::Error::Kind::Tls, Quic::Error::Kind::Closed, Quic::Error::Kind::Protocol).should be_true
        loopback.names.should eq(["localhost"])
      end
    end

    it "fails the handshake on an ALPN the listener does not speak" do
      Loopback.open do |loopback|
        error = expect_raises(Quic::Error) { loopback.dial(alpn: "hq-interop", timeout: 3.seconds) }
        error.kind.in?(Quic::Error::Kind::Tls, Quic::Error::Kind::Closed, Quic::Error::Kind::Protocol).should be_true
      end
    end
  end

  # A client that speaks a QUIC version gori does not gets a Version Negotiation packet back
  # (RFC 9000 §6) rather than silence: an Initial-shaped long header with a made-up version.
  it "answers an unknown QUIC version with Version Negotiation" do
    Loopback.open do |loopback|
      client = UDPSocket.new
      client.connect("127.0.0.1", loopback.port)
      begin
        packet = IO::Memory.new
        packet.write_byte(0xc0_u8)
        packet.write_bytes(0x0a0a0a0a_u32, IO::ByteFormat::BigEndian)
        packet.write_byte(8_u8)
        packet.write(Bytes.new(8, 0x11_u8))
        packet.write_byte(8_u8)
        packet.write(Bytes.new(8, 0x22_u8))
        packet.write(Bytes.new(1200 - packet.pos))
        client.send(packet.to_slice)
        client.read_timeout = 3.seconds
        buf = Bytes.new(1500)
        n, _ = client.receive(buf)
        answer = buf[0, n]
        (answer[0] & 0x80).should eq(0x80)
        IO::ByteFormat::BigEndian.decode(UInt32, answer[1, 4]).should eq(0_u32)
        # The ids come back swapped: ours as the destination.
        answer[5].should eq(8)
        answer[6, 8].should eq(Bytes.new(8, 0x22_u8))
        versions = answer[6 + 8 + 1 + 8..]
        versions.size.should be >= 4
        IO::ByteFormat::BigEndian.decode(UInt32, versions[0, 4]).should eq(1_u32)
      ensure
        client.close
      end
    end
  end

  it "drops datagrams that are not QUIC without disturbing live connections" do
    Loopback.open(handler: ECHO) do |loopback|
      conn = loopback.dial
      begin
        noise = UDPSocket.new
        noise.connect("127.0.0.1", loopback.port)
        noise.send(Bytes.empty)
        noise.send("GET / HTTP/1.1\r\n\r\n".to_slice)
        noise.send(Random::Secure.random_bytes(1200))
        noise.close
        stream = conn.open_bidi
        stream.read_timeout = 5.seconds
        stream.write("still here".to_slice)
        stream.close_write
        String.new(read_all(stream)).should eq("still here")
      ensure
        conn.close
      end
    end
  end

  describe "corked writes" do
    it "sends nothing for the block's writes until the block ends, then all of it together" do
      arrivals = Channel(Time::Instant).new(8)
      handler = ->(conn : Quic::Conn) do
        conn.await_handshake(5.seconds)
        while stream = conn.accept_stream
          spawn_arrival(stream, arrivals)
        end
        nil
      end
      Loopback.open(handler: handler) do |loopback|
        conn = loopback.dial
        begin
          streams = Array.new(4) { conn.open_bidi }
          # Let the handshake's tail (HANDSHAKE_DONE, the first ACKs) settle, so nothing but
          # the block's own writes is left to send.
          sleep 100.milliseconds
          conn.corked do
            # No yield in here: that, not the cork, is what keeps a peer's ACK from flushing
            # a half-queued burst (see `Conn#corked`).
            streams.each(&.write("go".to_slice))
            select
            when arrivals.receive
              fail "a corked write reached the peer before the block ended"
            else
            end
          end
          times = Array.new(4) { arrivals.receive }
          (times.max - times.min).should be < 50.milliseconds
        ensure
          conn.close
        end
      end
    end

    it "does not deadlock a write larger than the send buffer" do
      Loopback.open(handler: ECHO) do |loopback|
        conn = loopback.dial
        begin
          payload = Bytes.new(2 * 1024 * 1024, 0x5a_u8)
          stream = conn.open_bidi
          stream.read_timeout = 15.seconds
          stream.write_timeout = 15.seconds
          spawn do
            conn.corked do
              stream.write(payload)
              stream.close_write
            end
          rescue IO::Error
          end
          read_all(stream).size.should eq(payload.size)
        ensure
          conn.close
        end
      end
    end
  end
end

private def spawn_arrival(stream : Quic::Stream, arrivals : Channel(Time::Instant)) : Nil
  spawn do
    stream.read_timeout = 5.seconds
    chunk = stream.read_chunk
    arrivals.send(Time.instant) unless chunk.empty?
  rescue IO::Error
  end
end
