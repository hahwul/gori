require "../../spec_helper"
require "socket"

# What the HTTP/1 Sandbox gate judges beyond the URL gori dials: the `Host` header an origin
# behind a shared front end routes on (`ClientConn#host_header_blocked?`), and the pinned
# origin a `scheme://host/…` include names (`Scope::Rule#gate_admits?`), end to end through the
# forward proxy against a real origin.

private class SandboxConnSink < Gori::Proxy::FlowSink
  getter requests = [] of Gori::Store::CapturedRequest

  def initialize
    @next_id = 0_i64
  end

  def on_request(req : Gori::Store::CapturedRequest) : Int64
    @requests << req
    @next_id += 1
  end

  def on_response(resp : Gori::Store::CapturedResponse) : Nil
  end

  def on_ws_message(flow_id : Int64, direction : String, opcode : Int32, payload : Bytes,
                    shape : Gori::Proxy::WS::Shape = Gori::Proxy::WS::Shape::DEFAULT) : Nil
  end
end

# A plaintext origin that records every head it reads and answers 200.
private def start_recording_origin(heads : Array(String)) : Int32
  server = TCPServer.new("127.0.0.1", 0)
  spawn do
    while conn = server.accept?
      begin
        if head = Gori::Proxy::Codec::Http1.read_head(conn)
          heads << String.new(head)
          conn << "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
          conn.flush
        end
        conn.close
      rescue
      end
    end
  end
  server.local_address.port
end

private def with_sandbox_proxy(rules : Array({String, String, String}), sandbox : Bool = true, &)
  path = File.tempname("gori-conn-sandbox", ".db")
  store = Gori::Store.open(path)
  scope = Gori::Scope.load(store)
  rules.each { |(k, t, p)| scope.add(k, t, p).should be_true }
  scope.enable_sandbox if sandbox
  interceptor = Gori::Interceptor.new(scope)
  proxy = Gori::Proxy::Server.new("127.0.0.1", 0, SandboxConnSink.new, interceptor: interceptor)
  proxy.start
  begin
    yield proxy, interceptor
  ensure
    interceptor.release_all
    proxy.stop
    store.close
    delete_db_files(path)
  end
end

private def exchange(port : Int32, request : String) : String
  client = TCPSocket.new("127.0.0.1", port)
  client.read_timeout = 5.seconds
  client << request
  client.flush
  reply = client.gets_to_end rescue ""
  client.close
  reply
end

describe "HTTP/1 Sandbox: the Host header" do
  it "refuses a request whose Host names an out-of-scope site, absolute-form or origin-form" do
    heads = [] of String
    origin = start_recording_origin(heads)
    with_sandbox_proxy([{"include", "host", "127.0.0.1"}]) do |proxy|
      exchange(proxy.port, "GET http://127.0.0.1:#{origin}/x HTTP/1.1\r\nHost: evil.test\r\nConnection: close\r\n\r\n")
        .should start_with("HTTP/1.1 403")
      exchange(proxy.port, "GET /x HTTP/1.1\r\nHost: 127.0.0.1:#{origin}\r\nHost: evil.test\r\nConnection: close\r\n\r\n")
        .should start_with("HTTP/1.1 403")
      heads.should be_empty
      # The Host naming the dialled origin, with or without its port, is the ordinary case.
      exchange(proxy.port, "GET http://127.0.0.1:#{origin}/x HTTP/1.1\r\nHost: 127.0.0.1:#{origin}\r\nConnection: close\r\n\r\n")
        .should start_with("HTTP/1.1 200")
      exchange(proxy.port, "GET http://127.0.0.1:#{origin}/y HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n")
        .should start_with("HTTP/1.1 200")
      heads.size.should eq(2)
    end
  end

  it "forwards the Host as sent when the sandbox is off" do
    heads = [] of String
    origin = start_recording_origin(heads)
    with_sandbox_proxy([{"include", "host", "127.0.0.1"}], sandbox: false) do |proxy|
      exchange(proxy.port, "GET http://127.0.0.1:#{origin}/x HTTP/1.1\r\nHost: evil.test\r\nConnection: close\r\n\r\n")
        .should start_with("HTTP/1.1 200")
      heads.first.should contain("Host: evil.test")
    end
  end
end

describe "HTTP/1 Sandbox: naming a Host-header refusal" do
  it "names the Host header that was out of scope, not the in-scope URL it rode on" do
    heads = [] of String
    origin = start_recording_origin(heads)
    with_sandbox_proxy([{"include", "host", "127.0.0.1"}]) do |proxy|
      reply = exchange(proxy.port, "GET http://127.0.0.1:#{origin}/x HTTP/1.1\r\nHost: other.test\r\nConnection: close\r\n\r\n")
      reply.should start_with("HTTP/1.1 403")
      reply.should contain("gori sandbox: the Host header other.test (on a request to http://127.0.0.1:#{origin}/x) is outside")
      heads.should be_empty
    end
  end

  it "keeps the echo printable" do
    body = Gori::Proxy::ClientConn.sandbox_block_body("http://a.test/", host_header: "evil\e[31m.test")
    body.should_not contain('\e')
    body.should contain("the Host header evil[31m.test")
  end
end

describe "HTTP/1 Sandbox: an origin string include" do
  it "does not admit another host whose query carries the include's text" do
    heads = [] of String
    origin = start_recording_origin(heads)
    with_sandbox_proxy([{"include", "string", "http://in-scope.test/api/"}]) do |proxy|
      exchange(proxy.port, "GET http://127.0.0.1:#{origin}/admin?u=http://in-scope.test/api/ HTTP/1.1\r\n" \
                           "Host: 127.0.0.1:#{origin}\r\nConnection: close\r\n\r\n").should start_with("HTTP/1.1 403")
      exchange(proxy.port, "GET /admin?u=http://in-scope.test/api/ HTTP/1.1\r\n" \
                           "Host: 127.0.0.1:#{origin}\r\nConnection: close\r\n\r\n").should start_with("HTTP/1.1 403")
      heads.should be_empty
    end
  end

  it "refuses a path that escapes an exclude through an encoded slash" do
    heads = [] of String
    origin = start_recording_origin(heads)
    with_sandbox_proxy([{"include", "host", "127.0.0.1"}, {"exclude", "string", "/admin"}]) do |proxy|
      exchange(proxy.port, "GET http://127.0.0.1:#{origin}/x/..%2Fadmin HTTP/1.1\r\n" \
                           "Host: 127.0.0.1:#{origin}\r\nConnection: close\r\n\r\n").should start_with("HTTP/1.1 403")
      heads.should be_empty
    end
  end
end

# Holds every request and forwards it with `from` replaced by `to`, as an intercept edit does.
private def edit_held_requests(interceptor : Gori::Interceptor, from : String, to : String) : Nil
  interceptor.toggle
  spawn do
    400.times do
      interceptor.pending.each do |item|
        interceptor.forward(item.id, String.new(item.raw).sub(from, to).to_slice) if item.kind.request?
      end
      sleep 5.milliseconds
    end
  end
end

# An edit is forwarded to the socket the held request chose, so the Sandbox has to judge what the
# edit made of it: the judgement before the hold was about other bytes.
describe "HTTP/1 Sandbox: an intercept edit" do
  rules = [{"include", "host", "127.0.0.1"}, {"exclude", "string", "/admin"}]

  { {"/hello", "/admin/users"}, {"Host: 127.0.0.1:", "Host: 127.0.0.2:"} }.each do |(from, to)|
    it "refuses a held in-scope request edited to #{to}" do
      heads = [] of String
      origin = start_recording_origin(heads)
      with_sandbox_proxy(rules) do |proxy, interceptor|
        edit_held_requests(interceptor, from, to)
        reply = exchange(proxy.port, "GET /hello HTTP/1.1\r\nHost: 127.0.0.1:#{origin}\r\nConnection: close\r\n\r\n")
        reply.should start_with("HTTP/1.1 403")
        reply.should contain("X-Gori-Sandbox: blocked")
      end
      heads.should be_empty
    end
  end

  it "forwards an edit that stays in scope" do
    heads = [] of String
    origin = start_recording_origin(heads)
    with_sandbox_proxy(rules) do |proxy, interceptor|
      edit_held_requests(interceptor, "/hello", "/edited")
      exchange(proxy.port, "GET /hello HTTP/1.1\r\nHost: 127.0.0.1:#{origin}\r\nConnection: close\r\n\r\n")
        .should start_with("HTTP/1.1 200")
    end
    heads.size.should eq(1)
    heads.first.should start_with("GET /edited ")
  end
end
