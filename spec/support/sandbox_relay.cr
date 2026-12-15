require "../spec_helper"
require "socket"

# A loopback proxy with the Sandbox on, a sink that keeps what was recorded, and an origin that
# records every head it reads: shared by the Sandbox specs under spec/proxy/.
class SandboxRelaySink < Gori::Proxy::FlowSink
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

# A plaintext origin on 127.0.0.1 that records every head it reads on a connection. A head
# carrying `Upgrade:` is answered 101 and the connection keeps being read as heads, which is
# what an origin that switched to a protocol with its own request targets (h2c) does.
def sandbox_relay_origin(heads : Array(String)) : Int32
  server = TCPServer.new("127.0.0.1", 0)
  spawn do
    while conn = server.accept?
      spawn sandbox_relay_serve(conn, heads)
    end
  end
  server.local_address.port
end

def sandbox_relay_serve(conn : TCPSocket, heads : Array(String)) : Nil
  conn.read_timeout = 3.seconds
  while head = Gori::Proxy::Codec::Http1.read_head(conn)
    text = String.new(head)
    heads << text
    if text.downcase.includes?("\r\nupgrade:")
      conn << "HTTP/1.1 101 Switching Protocols\r\nUpgrade: h2c\r\nConnection: Upgrade\r\n\r\n"
    else
      conn << "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"
    end
    conn.flush
  end
rescue
ensure
  conn.close rescue nil
end

def sandbox_relay_proxy(rules : Array({String, String, String}), sandbox : Bool = true, &)
  path = File.tempname("gori-sandbox-relay", ".db")
  store = Gori::Store.open(path)
  scope = Gori::Scope.load(store)
  rules.each { |(k, t, p)| scope.add(k, t, p).should be_true }
  scope.enable_sandbox if sandbox
  interceptor = Gori::Interceptor.new(scope)
  proxy = Gori::Proxy::Server.new("127.0.0.1", 0, SandboxRelaySink.new, interceptor: interceptor)
  proxy.start
  begin
    yield proxy, interceptor, scope
  ensure
    interceptor.release_all
    proxy.stop
    store.close
    delete_db_files(path)
  end
end

# One response head (and a Content-Length body) off a kept-alive client socket.
def sandbox_relay_read_reply(client : TCPSocket) : String
  head = Gori::Proxy::Codec::Http1.read_head(client)
  return "" unless head
  text = String.new(head)
  if m = text.match(/content-length:\s*(\d+)/i)
    body = Bytes.new(m[1].to_i)
    client.read_fully(body)
    text += String.new(body)
  end
  text
rescue
  ""
end
