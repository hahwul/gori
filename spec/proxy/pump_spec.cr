require "../spec_helper"

private alias Counts = NamedTuple(a_to_b: Int64, b_to_a: Int64)

describe Gori::Proxy::Pump do
  {true, false}.each do |client_first|
    it "delivers a reply after the #{client_first ? "client" : "origin"} half-closes the tunnel" do
      client, client_side = stream_pair
      origin, origin_side = stream_pair
      client.read_timeout = origin.read_timeout = 5.seconds
      done = Channel(Counts).new(1)
      spawn do
        done.send(Gori::Proxy::Pump.blind_tunnel(Gori::Proxy::PrefixIO.new(Bytes.empty, client_side), origin_side))
      end

      sender, receiver = client_first ? {client, origin} : {origin, client}
      sender << "request"
      sender.flush
      sender.close_write
      receiver.gets_to_end.should eq("request")
      receiver << "reply"
      receiver.flush
      receiver.close_write
      sender.gets_to_end.should eq("reply")

      counts = receive_within(done, 5, "both copies to end")
      counts.should eq(client_first ? {a_to_b: 7_i64, b_to_a: 5_i64} : {a_to_b: 5_i64, b_to_a: 7_i64})
    ensure
      client.try(&.close)
      origin.try(&.close)
    end
  end

  it "reaps both copies when a peer stays idle after receiving a FIN" do
    client, client_side = stream_pair
    origin, origin_side = stream_pair
    origin.read_timeout = 5.seconds
    done = Channel(Counts).new(1)
    spawn do
      done.send(Gori::Proxy::Pump.blind_tunnel(client_side, origin_side, half_close_idle: 100.milliseconds))
    end

    client.close_write
    origin.gets_to_end.should be_empty
    receive_within(done, 5, "the idle half-close to be reaped").should eq({a_to_b: 0_i64, b_to_a: 0_i64})
  ensure
    client.try(&.close)
    origin.try(&.close)
  end

  it "keeps draining beyond the idle window while the peer sends data" do
    client, client_side = stream_pair
    origin, origin_side = stream_pair
    client.read_timeout = origin.read_timeout = 5.seconds
    done = Channel(Counts).new(1)
    spawn do
      done.send(Gori::Proxy::Pump.blind_tunnel(client_side, origin_side, half_close_idle: 1.second))
    end

    client.close_write
    origin.gets_to_end.should be_empty
    3.times do
      sleep 400.milliseconds
      origin << "x"
      origin.flush
      client.read_byte.should eq('x'.ord.to_u8)
    end
    origin.close_write
    receive_within(done, 5, "the final byte counts").should eq({a_to_b: 0_i64, b_to_a: 3_i64})
  ensure
    client.try(&.close)
    origin.try(&.close)
  end

  it "stops a non-raw tunnel when the client socket stop signal closes" do
    client, client_side = stream_pair
    b_r, b_w = IO.pipe
    c_r, c_w = IO.pipe
    other = IO::Stapled.new(b_r, c_w, sync_close: true)
    done = Channel(Counts).new(1)
    spawn do
      done.send(Gori::Proxy::Pump.blind_tunnel(Gori::Proxy::PrefixIO.new(Bytes.empty, client_side), other))
    end

    # Wait until both relay fibers are parked, then fire only the stop signal.
    Fiber.yield
    client_side.gori_proxy_stop_signal.close

    receive_within(done, 3, "the non-raw blind tunnel to stop on signal").should eq({a_to_b: 0_i64, b_to_a: 0_i64})
  ensure
    client.try(&.close)
    client_side.try(&.close)
    b_w.try(&.close)
    c_r.try(&.close)
  end
end
