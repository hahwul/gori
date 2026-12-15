require "../../support/sandbox_relay"

# Holds one request at intercept, runs the block while it is held, then forwards it UNEDITED.
private def hold_then_forward(proxy_port : Int32, origin : Int32, interceptor : Gori::Interceptor, &) : String
  interceptor.toggle
  client = TCPSocket.new("127.0.0.1", proxy_port)
  client.read_timeout = 5.seconds
  client << "GET /hello HTTP/1.1\r\nHost: 127.0.0.1:#{origin}\r\nConnection: close\r\n\r\n"
  client.flush
  400.times do
    break unless interceptor.pending.empty?
    sleep 5.milliseconds
  end
  item = interceptor.pending.first
  yield
  interceptor.forward(item.id).should be_true
  reply = client.gets_to_end rescue ""
  client.close
  reply
end

describe "Sandbox: a held request forwarded unedited" do
  rules = [{"include", "host", "127.0.0.1"}]

  it "control: goes out when the scope did not change" do
    heads = [] of String
    origin = sandbox_relay_origin(heads)
    sandbox_relay_proxy(rules) do |proxy, interceptor|
      hold_then_forward(proxy.port, origin, interceptor) { }.should start_with("HTTP/1.1 200")
    end
    heads.size.should eq(1)
  end

  it "control: the Sandbox refuses the same request once the exclude exists" do
    heads = [] of String
    origin = sandbox_relay_origin(heads)
    sandbox_relay_proxy(rules + [{"exclude", "string", "/hello"}]) do |proxy|
      client = TCPSocket.new("127.0.0.1", proxy.port)
      client << "GET /hello HTTP/1.1\r\nHost: 127.0.0.1:#{origin}\r\nConnection: close\r\n\r\n"
      (client.gets_to_end rescue "").should start_with("HTTP/1.1 403")
    end
    heads.should be_empty
  end

  it "is refused when an exclude for it was added while it was held" do
    heads = [] of String
    origin = sandbox_relay_origin(heads)
    sandbox_relay_proxy(rules) do |proxy, interceptor, scope|
      reply = hold_then_forward(proxy.port, origin, interceptor) do
        scope.add("exclude", "string", "/hello").should be_true
        interceptor.sandbox_blocks?("http", "127.0.0.1", "/hello", origin).should be_true
      end
      reply.should start_with("HTTP/1.1 403")
    end
    heads.should be_empty
  end

  it "is refused when the Sandbox was turned on while it was held" do
    heads = [] of String
    origin = sandbox_relay_origin(heads)
    sandbox_relay_proxy([{"include", "host", "in-scope.test"}], sandbox: false) do |proxy, interceptor, scope|
      scope.disable
      reply = hold_then_forward(proxy.port, origin, interceptor) do
        scope.enable_sandbox
        interceptor.sandbox_blocks?("http", "127.0.0.1", "/hello", origin).should be_true
      end
      reply.should start_with("HTTP/1.1 403")
    end
    heads.should be_empty
  end
end
