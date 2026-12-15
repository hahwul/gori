require "../../support/sandbox_relay"

# `Server#serve_transparent`'s cleartext branch with the kernel's answer injected, as
# `spec/proxy/transparent_dial_pin_spec.cr` does: one ClientConn, `origin_dst` = where the client
# was going. The Sandbox admits the NAME `in-scope.test` and nothing else; every socket here is
# 127.0.0.1, and the name is never resolved because the pin outranks it.
private def transparent_exchange(origin_dst : {String, Int32}, request : String,
                                 bypass : Array(String) = [] of String,
                                 sink : SandboxRelaySink = SandboxRelaySink.new) : String
  path = File.tempname("gori-sandbox-relay-transparent", ".db")
  store = Gori::Store.open(path)
  scope = Gori::Scope.load(store)
  scope.sync([{"include", "host", "in-scope.test"}], sandbox: true, bypass: bypass).not_nil!
  interceptor = Gori::Interceptor.new(scope)
  interceptor.sandbox_blocks?("http", "127.0.0.1", "/", origin_dst[1]).should be_true
  listener = TCPServer.new("127.0.0.1", 0)
  spawn do
    if accepted = listener.accept?
      Gori::Proxy::ClientConn.new(accepted, "http", sink, interceptor: interceptor,
        default_port: origin_dst[1], origin_dst: origin_dst,
        h2_offer: Gori::Proxy::H2Offer::Cleartext, client_tls: false).run
    end
  end
  client = TCPSocket.new("127.0.0.1", listener.local_address.port)
  client.read_timeout = 3.seconds
  client << request
  client.flush
  reply = sandbox_relay_read_reply(client)
  client.close rescue nil
  listener.close rescue nil
  sleep 100.milliseconds
  store.close
  delete_db_files(path)
  reply
end

private def listening(accepted : Array(String)) : Int32
  server = TCPServer.new("127.0.0.1", 0)
  spawn do
    while conn = server.accept?
      conn.read_timeout = 300.milliseconds
      head = Gori::Proxy::Codec::Http1.read_head(conn) rescue nil
      accepted << (head ? String.new(head).lines.first : "")
      (conn << "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok") rescue nil
      conn.close rescue nil
    end
  end
  server.local_address.port
end

describe "Sandbox: a transparent connection" do
  it "control: holds a request to the kernel's port whatever port its Host names" do
    at_dst = [] of String
    elsewhere = [] of String
    dst = listening(at_dst)
    other = listening(elsewhere)
    transparent_exchange({"127.0.0.1", dst}, "GET /x HTTP/1.1\r\nHost: in-scope.test:#{other}\r\n\r\n")
    elsewhere.should be_empty
    at_dst.size.should eq(1)
  end

  it "does not let a CONNECT move the dial to another port of the pinned address" do
    at_dst = [] of String
    elsewhere = [] of String
    dst = listening(at_dst)
    other = listening(elsewhere)
    reply = transparent_exchange({"127.0.0.1", dst},
      "CONNECT in-scope.test:#{other} HTTP/1.1\r\nHost: in-scope.test:#{other}\r\n\r\n")
    sleep 400.milliseconds
    elsewhere.size.should eq(0)
    reply.should_not start_with("HTTP/1.1 200")
  end

  # A bypass entry names `llm.test`; the tunnel it opens here goes to the kernel's address, and
  # leaves no flow.
  it "does not relay a bypass CONNECT to the pinned address instead of the bypass host" do
    elsewhere = [] of String
    dst = listening([] of String)
    other = listening(elsewhere)
    sink = SandboxRelaySink.new
    reply = transparent_exchange({"127.0.0.1", dst},
      "CONNECT llm.test:#{other} HTTP/1.1\r\nHost: llm.test:#{other}\r\n\r\n",
      bypass: ["llm.test:#{other}"], sink: sink)
    sleep 400.milliseconds
    # Refused as a CONNECT on a pinned connection, and recorded: a bypass tunnel leaves no flow.
    sink.requests.size.should eq(1)
    elsewhere.size.should eq(0)
    reply.should_not start_with("HTTP/1.1 200")
  end
end
