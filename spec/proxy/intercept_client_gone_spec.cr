require "../spec_helper"
require "socket"

# An HTTP/1.1 hold whose client disconnects stays in the queue, marked: the operator may be
# part-way through an edit, and a forwarded request still reaches the origin.

private class GoneSink < Gori::Proxy::FlowSink
  def on_request(req : Gori::Store::CapturedRequest) : Int64
    1_i64
  end

  def on_response(resp : Gori::Store::CapturedResponse) : Nil
  end

  def on_ws_message(flow_id : Int64, direction : String, opcode : Int32, payload : Bytes,
                    shape : Gori::Proxy::WS::Shape = Gori::Proxy::WS::Shape::DEFAULT) : Nil
  end
end

private def eventually(what : String, within : Time::Span = 5.seconds, & : -> Bool) : Nil
  deadline = Time.instant + within
  until yield
    raise "timed out waiting for #{what}" if Time.instant > deadline
    sleep 20.milliseconds
  end
end

# A proxy holding `direction`, and an origin that answers every request and reports its first line.
private def with_holding_proxy(direction : Gori::Interceptor::Direction, &)
  with_store do |store|
    ic = Gori::Interceptor.new(Gori::Scope.load(store))
    ic.toggle
    ic.set_direction(direction)
    origin = TCPServer.new("127.0.0.1", 0)
    seen = Channel(String).new(4)
    spawn do
      while conn = origin.accept?
        conn.read_timeout = 5.seconds
        seen.send(String.new(Gori::Proxy::Codec::Http1.read_head(conn).not_nil!).lines.first)
        conn << "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
        conn.close
      end
    rescue
    end
    proxy = Gori::Proxy::Server.new("127.0.0.1", 0, GoneSink.new, interceptor: ic)
    proxy.start
    clients = [] of TCPSocket
    begin
      ask = ->(path : String) {
        client = TCPSocket.new("127.0.0.1", proxy.port)
        clients << client
        client << "GET #{path} HTTP/1.1\r\nHost: 127.0.0.1:#{origin.local_address.port}\r\n\r\n"
        client.flush
        client
      }
      yield ic, ask, seen
    ensure
      clients.each { |client| client.close rescue nil }
      ic.pending.each { |item| ic.drop(item.id) }
      proxy.stop
      origin.close rescue nil
    end
  end
end

describe "an HTTP/1.1 hold whose client leaves" do
  it "is marked and kept, and a forward still reaches the origin" do
    with_holding_proxy(Gori::Interceptor::Direction::RequestOnly) do |ic, ask, seen|
      leaver = ask.call("/leaves")
      ask.call("/stays")
      eventually("both holds") { ic.pending_count == 2 }
      leaves = ic.pending.find!(&.target.ends_with?("/leaves"))
      stays = ic.pending.find!(&.target.ends_with?("/stays"))

      leaver.close
      eventually("the mark") { leaves.client_gone? }
      stays.client_gone?.should be_false
      ic.pending_count.should eq(2)

      ic.forward(leaves.id).should be_true
      receive_within(seen, what: "the forwarded request").should eq("GET /leaves HTTP/1.1")
    end
  end

  it "is marked when the response is what gori holds" do
    with_holding_proxy(Gori::Interceptor::Direction::ResponseOnly) do |ic, ask, _seen|
      client = ask.call("/r")
      eventually("the held response") { ic.pending_count == 1 }
      item = ic.pending.first
      item.kind.response?.should be_true
      client.close
      eventually("the mark") { item.client_gone? }
      ic.pending.should eq([item])
    end
  end
end
