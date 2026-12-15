require "../support/sandbox_relay"
require "file_utils"

private alias H2Frame = Gori::Proxy::H2::Frame

# A listener on 127.0.0.1 that counts the TCP connections it is handed and what arrived on them.
private def counting_origin(accepted : Array(Bytes)) : Int32
  server = TCPServer.new("127.0.0.1", 0)
  spawn do
    while conn = server.accept?
      conn.read_timeout = 500.milliseconds
      buf = Bytes.new(64)
      n = conn.read(buf) rescue 0
      accepted << buf[0, n]
      conn.close rescue nil
    end
  end
  server.local_address.port
end

# The Sandbox's only include is pinned to another origin, so nothing on 127.0.0.1 can be in scope.
private def with_pinned_scope(&)
  path = File.tempname("gori-sandbox-relay-h2c", ".db")
  store = Gori::Store.open(path)
  scope = Gori::Scope.load(store)
  scope.add("include", "string", "http://in-scope.test/api/").should be_true
  scope.enable_sandbox
  begin
    yield Gori::Interceptor.new(scope), scope
  ensure
    store.close
    delete_db_files(path)
  end
end

private def h2c_hello(port : Int32) : Nil
  client = TCPSocket.new("127.0.0.1", port)
  client.read_timeout = 1.second
  client.write(H2Frame::PREFACE.to_slice)
  client.write(H2Frame::Header.new(H2Frame::Type::Settings.value, 0_u8, 0_u32, Bytes.empty).to_bytes)
  client.flush
  client.read(Bytes.new(64)) rescue nil
  client.close rescue nil
end

describe "Sandbox: a listener that dials before a request exists" do
  it "control: the Sandbox refuses a CONNECT to this origin and nothing is dialled" do
    accepted = [] of Bytes
    origin = counting_origin(accepted)
    with_pinned_scope do |interceptor, scope|
      scope.connect_verdict("127.0.0.1", origin).should eq(:blocked)
      proxy = Gori::Proxy::Server.new("127.0.0.1", 0, SandboxRelaySink.new, interceptor: interceptor)
      proxy.start
      client = TCPSocket.new("127.0.0.1", proxy.port)
      client << "CONNECT 127.0.0.1:#{origin} HTTP/1.1\r\nHost: 127.0.0.1:#{origin}\r\n\r\n"
      client.flush
      sandbox_relay_read_reply(client).should start_with("HTTP/1.1 403")
      client.close
      proxy.stop
    end
    sleep 100.milliseconds
    accepted.should be_empty
  end

  it "does not probe a reverse TLS origin the Sandbox blocks" do
    accepted = [] of Bytes
    origin = counting_origin(accepted)
    dir = File.tempname("gori-sandbox-relay-ca")
    Dir.mkdir_p(dir)
    with_pinned_scope do |interceptor|
      ca = Gori::Proxy::Tls::CertAuthority.load_or_create(dir)
      proxy = Gori::Proxy::Server.new("127.0.0.1", 0, SandboxRelaySink.new,
        tls: Gori::Proxy::Tls::Tunnel.new(ca, verify_upstream: false), interceptor: interceptor,
        origin: {"https", "127.0.0.1", origin})
      proxy.start
      raw = TCPSocket.new("127.0.0.1", proxy.port)
      raw.read_timeout = 2.seconds
      ctx = OpenSSL::SSL::Context::Client.insecure
      (OpenSSL::SSL::Socket::Client.new(raw, ctx, sync_close: true).close rescue nil)
      raw.close rescue nil
      sleep 300.milliseconds
      proxy.stop
    end
    FileUtils.rm_rf(dir)
    accepted.size.should eq(0)
  end

  it "does not dial an h2c origin the Sandbox blocks before any stream is judged" do
    accepted = [] of Bytes
    origin = counting_origin(accepted)
    with_pinned_scope do |interceptor|
      proxy = Gori::Proxy::Server.new("127.0.0.1", 0, SandboxRelaySink.new, interceptor: interceptor,
        origin: {"http", "127.0.0.1", origin})
      proxy.start
      h2c_hello(proxy.port)
      sleep 300.milliseconds
      proxy.stop
    end
    accepted.size.should eq(0)
  end
end
