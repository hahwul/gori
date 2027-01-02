require "../spec_helper"

{% skip_file if flag?(:without_http3) %}

require "../support/h3_proxy_rig"

private alias Proxy = Gori::Proxy
private alias H3 = Gori::Proxy::H3
private alias Quic = Gori::Proxy::Quic
private alias Field = Gori::Proxy::H3::Qpack::Field
private alias Rig = H3ProxyRig::Rig
private alias Nat = H3ProxyRig::Nat
private alias Answer = H3ProxyRig::Answer

private REQ  = Gori::Store::RuleTarget::Request
private RESP = Gori::Store::RuleTarget::Response
private HEAD = Gori::Store::RulePart::Head
private BODY = Gori::Store::RulePart::Body
private STUB = Gori::Store::RuleOp::ShortCircuit
private SNI  = H3ProxyRig::SNI
private WAIT = H3ProxyRig::WAIT

describe Gori::Proxy::H3Server do
  it "relays a request to the HTTP/3 origin and records it as an HTTP/3 flow" do
    H3ProxyRig.with_rig do |rig, origin|
      origin.on { |req, stream| H3Origin.respond(stream, 200, {"content-type" => "text/plain", "x-origin" => "yes"}, "hello #{req.path}") }
      conn = rig.dial
      H3::Settings.value(conn.await_settings(WAIT).not_nil!, H3::Settings::ENABLE_CONNECT_PROTOCOL).should be_nil
      answer = H3ProxyRig.exchange(conn, H3ProxyRig.get("/shop?item=1") + [Field.new("user-agent", "spec/1"), Field.new("x-probe", "A b\tC")])
      answer.status.should eq("200")
      answer["x-origin"].should eq("yes")
      answer.body.should eq("hello /shop?item=1")

      # The origin got the client's fields, names and values untouched, in order.
      seen = origin.requests.first
      seen.fields.should eq([{":method", "GET"}, {":scheme", "https"}, {":authority", SNI},
                             {":path", "/shop?item=1"}, {"user-agent", "spec/1"}, {"x-probe", "A b\tC"}])

      rig.sink.await
      flow = rig.sink.requests.first
      flow.http_version.should eq("HTTP/3")
      flow.scheme.should eq("https")
      flow.host.should eq(SNI)
      flow.port.should eq(origin.port)
      flow.method.should eq("GET")
      flow.target.should eq("/shop?item=1")
      flow.alpn.should eq("h3")
      H3ProxyRig.head_text(flow.head).should start_with("GET /shop?item=1 HTTP/3\r\n")
      H3ProxyRig.head_text(flow.head).should contain("x-probe: A b\tC\r\n")

      response = rig.sink.responses.first
      response.status.should eq(200)
      response.state.should eq(Gori::Store::FlowState::Complete)
      H3ProxyRig.head_text(response.head).should start_with("HTTP/3 200")
      String.new(response.body.not_nil!).should eq("hello /shop?item=1")
      response.content_type.should eq("text/plain")
      conn.close
    end
  end

  it "presents a leaf for the name the client asked for, signed by gori's CA" do
    H3ProxyRig.with_rig do |rig, _origin|
      conn = rig.dial
      conn.quic.alpn.should eq("h3")
      H3ProxyRig.exchange(conn, H3ProxyRig.get("/")).status.should eq("200")
      conn.close
      # A client that does not trust gori's CA is not let in by anything else.
      context = OpenSSL::SSL::Context::Client.new
      context.alpn_protocol = "h3"
      expect_raises(Quic::Error) do
        Quic::Client.connect(Socket::IPAddress.new("127.0.0.1", rig.server.port), context,
          sni: SNI, verify_host: SNI, timeout: WAIT)
      end
    end
  end

  it "refuses the QUIC handshake for a host the sandbox excludes outright" do
    H3ProxyRig.with_project do |rules, ic, scope, _store|
      scope.add("include", "host", "other.test")
      scope.enable_sandbox
      H3ProxyRig.with_rig(rules: rules, interceptor: ic) do |rig, origin|
        expect_raises(Quic::Error) { rig.dial }
        origin.connections.should eq(0)
      end
    end
  end

  it "refuses the QUIC handshake for a host only a path rule might admit, contacting nobody" do
    H3ProxyRig.with_project do |rules, ic, scope, _store|
      scope.add("include", "string", "/api/")
      scope.enable_sandbox
      H3ProxyRig.with_rig(rules: rules, interceptor: ic) do |rig, origin|
        expect_raises(Quic::Error) { rig.dial }
        origin.connections.should eq(0)
      end
    end
  end

  it "refuses a handshake with no server name on a transparent listener" do
    H3ProxyRig.with_rig do |rig, origin|
      context = OpenSSL::SSL::Context::Client.insecure
      context.alpn_protocol = "h3"
      expect_raises(Quic::Error) do
        Quic::Client.connect(Socket::IPAddress.new("127.0.0.1", rig.server.port), context,
          sni: nil, verify_host: nil, timeout: WAIT)
      end
      origin.connections.should eq(0)
    end
  end

  it "refuses QUIC for a TLS-passthrough host, leaving it to the TCP path" do
    previous = Gori::Settings.tls_passthrough
    Gori::Settings.tls_passthrough = [SNI]
    begin
      H3ProxyRig.with_rig do |rig, origin|
        expect_raises(Quic::Error) { rig.dial }
        origin.connections.should eq(0)
      end
    ensure
      Gori::Settings.tls_passthrough = previous
    end
  end

  it "falls back by closing the connection when the origin has no HTTP/3, then refuses the next handshake" do
    H3Origin.open(SNI) do |origin|
      # A UDP port nobody answers on: bind one and close it.
      dead = UDPSocket.new
      dead.bind("127.0.0.1", 0)
      dead_port = dead.local_address.port
      dead.close
      previous = Gori::Settings.connect_timeout_secs
      Gori::Settings.connect_timeout_secs = 1
      rig = Rig.new(origin, target_port: dead_port)
      begin
        conn = rig.dial
        expect_raises(IO::Error) { H3ProxyRig.exchange(conn, H3ProxyRig.get("/")) }
        conn.quic.dead?.should be_true
        rig.sink.requests.should be_empty
        # The origin is remembered: the next attempt is refused inside the handshake, which is
        # what sends a client to TCP without a second wait.
        expect_raises(Quic::Error) { rig.dial }
      ensure
        Gori::Settings.connect_timeout_secs = previous
        rig.close
      end
    end
  end

  it "does not dial its own QUIC listener when the name resolves back to it" do
    H3Origin.open(SNI) do |origin|
      rig = Rig.new(origin)
      # A second listener whose target port is the FIRST one's: the dial it makes for
      # `localhost` lands on gori itself.
      looped = Rig.new(origin, target_port: rig.server.port)
      begin
        conn = looped.dial
        expect_raises(IO::Error) { H3ProxyRig.exchange(conn, H3ProxyRig.get("/")) }
        origin.connections.should eq(0)
        rig.sink.requests.should be_empty
      ensure
        looped.close
        rig.close
      end
    end
  end

  it "follows a client whose address changes mid-connection" do
    H3ProxyRig.with_rig do |rig, origin|
      origin.on { |req, stream| H3Origin.respond(stream, 200, body: "#{req.path}:#{req.body.size}") }
      nat = Nat.new(Socket::IPAddress.new("127.0.0.1", rig.server.port))
      begin
        conn = rig.dial(port: nat.port)
        H3ProxyRig.exchange(conn, H3ProxyRig.get("/before")).body.should eq("/before:0")
        nat.rebind
        # More than a few datagrams each way, so the new path is validated and then used for
        # real traffic, not only probed.
        body = "m" * 150_000
        H3ProxyRig.exchange(conn, H3ProxyRig.get("/after", method: "POST"), body).body.should eq("/after:150000")
        H3ProxyRig.exchange(conn, H3ProxyRig.get("/again")).body.should eq("/again:0")
        nat.source_ports.uniq.size.should eq(2)
        origin.connections.should eq(1)
        rig.sink.await(3)
        rig.sink.requests.map(&.target).should eq(["/before", "/after", "/again"])
        conn.close
      ensure
        nat.close
      end
    end
  end

  it "restores TCP and HTTP/3 when the new UDP port is occupied" do
    H3ProxyRig.with_rig do |rig, _origin|
      old_port = rig.server.port
      reservation = TCPServer.new("127.0.0.1", 0)
      port = reservation.local_address.port
      occupied = UDPSocket.new
      occupied.bind("127.0.0.1", port)
      reservation.close
      expect_raises(Gori::Error, /could not be bound for HTTP\/3/) do
        rig.server.rebind("127.0.0.1", port)
      end
      rig.server.host.should eq("127.0.0.1")
      rig.server.port.should eq(old_port)
      rig.server.listening?.should be_true
      rig.server.http3_listening?.should be_true
      conn = rig.dial
      H3ProxyRig.exchange(conn, H3ProxyRig.get("/after-failed-rebind")).status.should eq("200")
      conn.close
    ensure
      reservation.try(&.close)
      occupied.try(&.close)
    end
  end

  it "rebinds TCP and HTTP/3 between loopback and wildcard on the same port" do
    H3ProxyRig.with_rig do |rig, _origin|
      port = rig.server.port
      ["0.0.0.0", "127.0.0.1"].each do |host|
        rig.server.rebind(host, port)
        rig.server.port.should eq(port)
        rig.server.http3_listening?.should be_true
        conn = rig.dial
        H3ProxyRig.exchange(conn, H3ProxyRig.get("/after-rebind")).status.should eq("200")
        conn.close
      end
    end
  end

  it "stops with its TCP listener and frees the UDP port" do
    H3ProxyRig.with_rig do |rig, _origin|
      port = rig.server.port
      rig.server.http3?.should be_true
      rig.server.http3_listening?.should be_true
      conn = rig.dial
      rig.server.stop
      rig.server.http3_listening?.should be_false
      deadline = Time.instant + WAIT
      until conn.dead?
        fail "the client's connection outlived the listener" if Time.instant > deadline
        sleep 20.milliseconds
      end
      socket = UDPSocket.new
      socket.bind("127.0.0.1", port)
      socket.close
    end
  end

  it "binds no UDP socket unless the listener asks for HTTP/3" do
    H3ProxyRig.with_rig do |_rig, origin|
      dir = File.tempname("gori-h3-ca")
      Dir.mkdir_p(dir)
      tunnel = Proxy::Tls::Tunnel.new(Proxy::Tls::CertAuthority.load_or_create(dir), verify_upstream: false)
      plain = Proxy::Server.new("127.0.0.1", 0, H3ProxyRig::Sink.new, tls: tunnel, transparent: true, target_port: origin.port)
      plain.start
      begin
        plain.http3_listening?.should be_false
        socket = UDPSocket.new
        socket.bind("127.0.0.1", plain.port)
        socket.close
      ensure
        plain.stop
        FileUtils.rm_rf(dir)
      end
    end
  end

  it "relays to the configured origin whatever name the client used" do
    H3Origin.open(SNI) do |origin|
      origin.on { |req, stream| H3Origin.respond(stream, 200, body: "reverse #{req[":authority"]}") }
      dir = File.tempname("gori-h3-ca")
      Dir.mkdir_p(dir)
      ca = Proxy::Tls::CertAuthority.load_or_create(dir)
      sink = H3ProxyRig::Sink.new
      tunnel = Proxy::Tls::Tunnel.new(ca, verify_upstream: false)
      server = Proxy::Server.new("127.0.0.1", 0, sink, tls: tunnel, origin: {"https", SNI, origin.port}, http3: true)
      server.start
      begin
        context = OpenSSL::SSL::Context::Client.new
        context.alpn_protocol = "h3"
        LibCrypto.x509_store_add_cert(LibSSL.ssl_ctx_get_cert_store(context), ca.cert.handle)
        # The leaf is for the CONFIGURED origin, as the TCP reverse listener's is.
        quic = Quic::Client.connect(Socket::IPAddress.new("127.0.0.1", server.port), context,
          sni: "front.example", verify_host: SNI, timeout: WAIT)
        conn = H3::Conn.new(quic, server: false)
        conn.start
        H3ProxyRig.exchange(conn, H3ProxyRig.get("/r", authority: SNI)).body.should eq("reverse #{SNI}")
        sink.await
        sink.requests.first.host.should eq(SNI)
        sink.requests.first.port.should eq(origin.port)
        conn.close
      ensure
        server.stop
        FileUtils.rm_rf(dir)
      end
    end
  end
end
