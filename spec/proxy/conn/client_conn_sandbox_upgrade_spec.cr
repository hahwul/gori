require "../../support/sandbox_relay"

# Two requests on ONE client connection: `/ok`, then `/admin`. The Sandbox admits the host and
# excludes `/admin`. `upgrade` puts `Upgrade: h2c` on the first, which the origin answers 101.
private def two_requests(proxy_port : Int32, origin : Int32, upgrade : Bool) : {String, String}
  client = TCPSocket.new("127.0.0.1", proxy_port)
  client.read_timeout = 3.seconds
  client << "GET /ok HTTP/1.1\r\nHost: 127.0.0.1:#{origin}\r\n"
  client << "Upgrade: h2c\r\nConnection: Upgrade\r\n" if upgrade
  client << "\r\n"
  client.flush
  first = sandbox_relay_read_reply(client)
  client << "GET /admin HTTP/1.1\r\nHost: 127.0.0.1:#{origin}\r\n\r\n"
  client.flush
  second = sandbox_relay_read_reply(client)
  client.close
  {first, second}
end

describe "Sandbox: a non-WebSocket 101 upgrade" do
  rules = [{"include", "host", "127.0.0.1"}, {"exclude", "string", "/admin"}]

  it "control: refuses the excluded request on a kept-alive connection" do
    heads = [] of String
    origin = sandbox_relay_origin(heads)
    sandbox_relay_proxy(rules) do |proxy|
      first, second = two_requests(proxy.port, origin, upgrade: false)
      first.should start_with("HTTP/1.1 200")
      second.should start_with("HTTP/1.1 403")
      second.should contain("X-Gori-Sandbox: blocked")
    end
    heads.size.should eq(1)
    heads.none?(&.starts_with?("GET /admin")).should be_true
  end

  it "control: the Sandbox refuses a blind relay to this host" do
    sandbox_relay_proxy(rules) do |_, interceptor|
      interceptor.blind_relay_allowed?("127.0.0.1", 80).should be_false
    end
  end

  it "does not relay an excluded request through the upgraded connection" do
    heads = [] of String
    origin = sandbox_relay_origin(heads)
    sandbox_relay_proxy(rules) do |proxy|
      first, _ = two_requests(proxy.port, origin, upgrade: true)
      first.should start_with("HTTP/1.1 101")
    end
    heads.none?(&.starts_with?("GET /admin")).should be_true
  end

  # The tunnel is what closes the origin socket, so a refusal has to: left open, the origin
  # keeps the upgraded session and the descriptor waits for the collector.
  it "closes the origin connection it refuses to tunnel" do
    closed = Channel(Bool).new(1)
    server = TCPServer.new("127.0.0.1", 0)
    spawn do
      if conn = server.accept?
        conn.read_timeout = 3.seconds
        Gori::Proxy::Codec::Http1.read_head(conn)
        conn << "HTTP/1.1 101 Switching Protocols\r\nUpgrade: tcp\r\nConnection: Upgrade\r\n\r\n"
        conn.flush
        eof = (conn.read_byte.nil? rescue false)
        closed.send(eof)
        conn.close rescue nil
      end
    end
    sandbox_relay_proxy(rules) do |proxy|
      client = TCPSocket.new("127.0.0.1", proxy.port)
      client.read_timeout = 3.seconds
      client << "GET /ok HTTP/1.1\r\nHost: 127.0.0.1:#{server.local_address.port}\r\nUpgrade: tcp\r\nConnection: Upgrade\r\n\r\n"
      client.flush
      sandbox_relay_read_reply(client).should start_with("HTTP/1.1 101")
      select
      when eof = closed.receive then eof.should be_true
      when timeout(2.seconds) then fail "the origin connection was left open"
      end
      client.close
    end
    server.close
  end
end
