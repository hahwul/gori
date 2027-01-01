require "../../spec_helper"
require "socket"

private class ForwardingSink < Gori::Proxy::FlowSink
  getter requests = [] of Gori::Store::CapturedRequest
  getter responses = Channel(Gori::Store::CapturedResponse).new(2)

  def on_request(req : Gori::Store::CapturedRequest) : Int64
    @requests << req
    @requests.size.to_i64
  end

  def on_response(resp : Gori::Store::CapturedResponse) : Nil
    @responses.send(resp)
  end

  def on_ws_message(flow_id : Int64, direction : String, opcode : Int32, payload : Bytes,
                    shape : Gori::Proxy::WS::Shape = Gori::Proxy::WS::Shape::DEFAULT) : Nil
  end
end

private def with_forwarding_pair(&)
  server = TCPServer.new("127.0.0.1", 0)
  server.read_timeout = 5.seconds
  sink = ForwardingSink.new
  proxy = Gori::Proxy::Server.new("127.0.0.1", 0, sink)
  proxy.start
  client = TCPSocket.new("127.0.0.1", proxy.port)
  client.read_timeout = 5.seconds
  client.sync = true
  yield server, client, sink, "127.0.0.1:#{server.local_address.port}"
ensure
  client.try(&.close)
  proxy.try(&.stop)
  server.try(&.close)
end

describe Gori::Proxy::ClientConn do
  it "keeps a pipelined upload, a bodyless GET and their captures distinct on one connection" do
    with_forwarding_pair do |server, client, sink, host|
      first = "POST http://#{host}/upload? HTTP/1.1\r\nHost: #{host}\r\nContent-Length: 3\r\n\r\n"
      second = "GET /next HTTP/1.1\r\nHost: #{host}\r\n\r\n"
      client << first + "abc" + second
      server.accept do |origin|
        origin.read_timeout = 5.seconds
        origin.sync = true
        sent = first.sub("http://#{host}", "") + "abc"
        origin.read_string(sent.bytesize).should eq(sent)
        reply = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"
        origin << reply
        client.read_string(reply.bytesize).should eq(reply)
        receive_within(sink.responses).body.should eq("ok".to_slice)

        origin.read_string(second.bytesize).should eq(second)
        wire = "3\r\nabc\r\n0\r\nX-End: done\r\n\r\n"
        chunked = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n" + wire
        origin << chunked
        client.read_string(chunked.bytesize).should eq(chunked)
        receive_within(sink.responses).body.should eq(wire.to_slice)
        sink.requests.first.head.should eq(first.to_slice)
        sink.requests.first.body.should eq("abc".to_slice)
        sink.requests.last.body.should be_nil
        sink.requests.last.body_size.should eq(0)
        sink.requests.last.body_truncated?.should be_false
      end
    end
  end

  it "delivers each head before a delayed fixed body in both directions" do
    with_forwarding_pair do |server, client, sink, host|
      head = "POST /upload HTTP/1.1\r\nHost: #{host}\r\nContent-Length: 4\r\n\r\n"
      client << head
      server.accept do |origin|
        origin.read_timeout = 5.seconds
        origin.sync = true
        origin.read_string(head.bytesize).should eq(head)
        client << "data"
        origin.read_string(4).should eq("data")
        reply = "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\n"
        origin << reply + "he"
        client.read_string(reply.bytesize + 2).should eq(reply + "he")
        origin << "llo"
        client.read_string(3).should eq("llo")
        receive_within(sink.responses).body.should eq("hello".to_slice)
      end
    end
  end
end
