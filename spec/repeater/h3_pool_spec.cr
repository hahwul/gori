require "../spec_helper"
require "../support/h3_origin"

{% skip_file if flag?(:without_http3) %}

private def pool_for(origin : H3Origin, max_idle : Int32 = 4) : Gori::Repeater::H3Pool
  Gori::Repeater::H3Pool.new("127.0.0.1", origin.port, false, "localhost", 5.seconds, nil, max_idle)
end

private def get(path : String) : Bytes
  "GET #{path} HTTP/1.1\r\nHost: pool.example\r\n\r\n".to_slice
end

private def post(path : String, body : String) : Bytes
  "POST #{path} HTTP/1.1\r\nHost: pool.example\r\nContent-Length: #{body.bytesize}\r\n\r\n#{body}".to_slice
end

# Let the client's QUIC stack read what the origin just put on the wire (a GOAWAY, a
# CONNECTION_CLOSE): both are a datagram away, and the pool's staleness check is local.
private def settle : Nil
  sleep 150.milliseconds
end

describe Gori::Repeater::H3Pool do
  it "serves a run of requests over one QUIC connection" do
    H3Origin.open do |origin|
      origin.on { |request, stream| H3Origin.respond(stream, 200, body: request.path) }
      pool = pool_for(origin)
      begin
        5.times do |i|
          result = pool.send(get("/n/#{i}"))
          result.error.should be_nil
          String.new(result.body.not_nil!).should eq("/n/#{i}")
        end
        origin.connections.should eq(1)
        origin.requests.map(&.connection).uniq!.size.should eq(1)
        pool.dialed.should eq(1)
        pool.reused.should eq(4)
        pool.stale_checkouts.should eq(0)
      ensure
        pool.close_all
      end
    end
  end

  # A fresh and a reused connection of the pool, then the Fuzzer's unpooled send.
  it "keeps field names as written when the sweep sender asks for it" do
    H3Origin.open do |origin|
      origin.on { |_, stream| H3Origin.respond(stream, 200) }
      {true, false}.each do |keep_alive|
        sender = Gori::Fuzz::Sender.new(Gori::Fuzz::Origin.new("https", "127.0.0.1", origin.port),
          ungated_outbound, http2: false, verify: false, sni: "localhost", timeout: 5.seconds,
          keep_alive: keep_alive, http3: true, preserve_field_case: true)
        begin
          2.times { sender.send("GET / HTTP/1.1\r\nHost: p.example\r\nX-Probe: 1\r\n\r\n".to_slice).error.should be_nil }
        ensure
          sender.close
        end
      end
      origin.connections.should eq(3)
      origin.requests.map(&.fields.last).should eq([{"X-Probe", "1"}] * 4)
    end
  end

  it "reuses the connection for a POST too: streams are independent" do
    H3Origin.open do |origin|
      origin.on { |request, stream| H3Origin.respond(stream, 200, body: String.new(request.body)) }
      pool = pool_for(origin)
      begin
        String.new(pool.send(post("/a", "one")).body.not_nil!).should eq("one")
        String.new(pool.send(post("/a", "two")).body.not_nil!).should eq("two")
        origin.connections.should eq(1)
        pool.reused.should eq(1)
      ensure
        pool.close_all
      end
    end
  end

  it "retires a parked connection the origin sent GOAWAY on and dials a new one" do
    H3Origin.open do |origin|
      origin.on { |_, stream| H3Origin.respond(stream, 200, body: "ok") }
      pool = pool_for(origin)
      begin
        pool.send(get("/1")).error.should be_nil
        origin.goaway
        settle
        result = pool.send(get("/2"))
        result.error.should be_nil
        String.new(result.body.not_nil!).should eq("ok")
        origin.connections.should eq(2)
        pool.dialed.should eq(2)
        pool.stale_checkouts.should eq(1)
        pool.reused.should eq(0)
      ensure
        pool.close_all
      end
    end
  end

  it "notices a parked connection the origin closed, without sending on it" do
    H3Origin.open do |origin|
      origin.on { |_, stream| H3Origin.respond(stream, 200, body: "ok") }
      pool = pool_for(origin)
      begin
        pool.send(post("/1", "a")).error.should be_nil
        origin.drop_connections
        settle
        # A POST: were the dead connection used, the pool would have to report an unsafe
        # stale send. It is known dead before the request is written, so nothing is at risk.
        result = pool.send(post("/2", "b"))
        result.error.should be_nil
        pool.unsafe_stale.should eq(0)
        pool.pooling?.should be_true
        pool.stale_checkouts.should eq(1)
        origin.requests.size.should eq(2)
      ensure
        pool.close_all
      end
    end
  end

  it "does not park a connection whose response was cut short" do
    H3Origin.open do |origin|
      origin.on do |request, stream|
        if request.path == "/1"
          stream.write_headers([Gori::Proxy::H3::Qpack::Field.new(":status", "200"),
                                Gori::Proxy::H3::Qpack::Field.new("content-length", "10")])
          stream.write_data("part".to_slice)
          # Let the HEADERS and DATA reach the client before the reset: RESET_STREAM discards
          # what the stream had not yet delivered.
          stream.stream.drain(2.seconds)
          stream.stream.reset(Gori::Proxy::H3::Code::INTERNAL_ERROR)
        else
          H3Origin.respond(stream, 200, body: "whole")
        end
      end
      pool = pool_for(origin)
      begin
        first = pool.send(get("/1"))
        first.incomplete?.should be_true
        second = pool.send(get("/2"))
        second.error.should be_nil
        String.new(second.body.not_nil!).should eq("whole")
        pool.dialed.should eq(2)
        pool.reused.should eq(0)
      ensure
        pool.close_all
      end
    end
  end

  it "keeps no more idle connections than max_idle and closes the rest" do
    H3Origin.open do |origin|
      origin.on { |_, stream| H3Origin.respond(stream, 200, body: "ok") }
      pool = pool_for(origin, max_idle: 0)
      begin
        3.times { pool.send(get("/x")).error.should be_nil }
        pool.dialed.should eq(3)
        pool.reused.should eq(0)
        origin.connections.should eq(3)
      ensure
        pool.close_all
      end
    end
  end

  it "reports a dead origin as a connect error, once per request" do
    port = UDPSocket.new.tap(&.bind("127.0.0.1", 0)).local_address.port
    pool = Gori::Repeater::H3Pool.new("127.0.0.1", port, false, "localhost", 400.milliseconds, nil, 4)
    result = pool.send(get("/"))
    result.response.should be_nil
    result.error.not_nil!.should contain("h3 not available")
    pool.dialed.should eq(0)
  ensure
    pool.try(&.close_all)
  end
end
