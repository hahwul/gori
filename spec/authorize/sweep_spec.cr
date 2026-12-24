require "../spec_helper"
require "../../src/gori/authorize/sweep"

private alias Sweep = Gori::Authorize::Sweep
private alias Lane = Gori::Authorize::Lane
private alias Target = Gori::Authorize::Target

private class Conn < Gori::Fuzz::Backend
  getter? closed = false

  def initialize(@origin : Gori::Fuzz::Origin)
  end

  def origin : Gori::Fuzz::Origin
    @origin
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    Gori::Repeater::Result.new("HTTP/1.1 200 OK\r\n\r\n".to_slice, "ok".to_slice, nil, 1_i64)
  end

  def close : Nil
    @closed = true
  end
end

private def engine(made = [] of Conn) : Gori::Authorize::Engine
  Gori::Authorize::Engine.new(->(o : Gori::Fuzz::Origin, _h : Bool, _s : String?) { Conn.new(o).tap { |c| made << c }.as(Gori::Fuzz::Backend) })
end

private def target(n : Int32) : Target
  Target.new(n.to_i64, "GET", "/#{n}", [] of Gori::Authorize::Trial)
end

private def origin(host = "a.test") : Gori::Fuzz::Origin
  Gori::Fuzz::Origin.new("https", host, 443)
end

private def detail(method : String) : Gori::Store::FlowDetail
  row = Gori::Store::FlowRow.new(1_i64, 0_i64, "https", method, "a.test", 443, "/", 200, 1_i64, Gori::Store::FlowState::Complete)
  Gori::Store::FlowDetail.new(row, "HTTP/1.1", "#{method} / HTTP/1.1\r\n\r\n".to_slice, nil, nil, nil)
end

describe Gori::Authorize::Sweep do
  it "sends an unsafe method by itself" do
    identities = [Gori::Authorize::Identity.as_captured]
    Sweep.alone?(detail("GET"), identities).should be_false
    Sweep.alone?(detail("post"), identities).should be_true
  end

  it "runs a few at once and answers in the order given" do
    now = most = 0
    work = ->(n : Int32, _lane : Lane) {
      most = {most, now += 1}.max
      sleep (n.even? ? 4 : 1).milliseconds
      now -= 1
      target(n).as(Target?)
    }
    got = [] of Int64?
    Sweep.run(engine, (1..20).to_a, -> { false }, ->(_n : Int32) { false }, work) { |_, a| got << a.as(Target).flow_id }
    got.should eq((1_i64..20_i64).to_a)
    most.should eq(Sweep::CONCURRENCY)
  end

  it "keeps the others within the window of a flow that hangs" do
    started = [] of Int32
    gate = Channel(Nil).new
    work = ->(n : Int32, _lane : Lane) {
      started << n
      gate.receive if n == 1
      target(n).as(Target?)
    }
    spawn { sleep 20.milliseconds; started.size.should be <= Sweep::WINDOW; gate.send(nil) }
    Sweep.run(engine, (1..30).to_a, -> { false }, ->(_n : Int32) { false }, work) { |_, _| }
    started.size.should eq(30)
  end

  it "runs a flow that is not safe to repeat by itself" do
    now = 0
    beside = {} of Int32 => Int32
    work = ->(n : Int32, _lane : Lane) {
      now += 1
      sleep 1.millisecond
      beside[n] = now
      now -= 1
      target(n).as(Target?)
    }
    Sweep.run(engine, (1..9).to_a, -> { false }, ->(n : Int32) { n == 5 }, work) { |_, _| }
    beside[5].should eq(1)
    beside.keys.index(5).should eq(4)
  end

  it "hands over what a flow raised, and goes on" do
    work = ->(n : Int32, _lane : Lane) { n == 2 ? raise("no") : target(n).as(Target?) }
    got = [] of String
    Sweep.run(engine, [1, 2, 3], -> { false }, ->(_n : Int32) { false }, work) do |_, a|
      got << (a.is_a?(Exception) ? a.message.to_s : "ok")
    end
    got.should eq(%w[ok no ok])
  end

  it "starts nothing after a stop, and closes every connection" do
    made = [] of Conn
    ran = 0
    work = ->(n : Int32, lane : Lane) {
      ran += 1
      lane.backend(origin, false, nil, "user")
      sleep 1.millisecond
      target(n).as(Target?)
    }
    Sweep.run(engine(made), (1..50).to_a, -> { ran >= 6 }, ->(_n : Int32) { false }, work) { |_, _| }
    ran.should be < 6 + Sweep::CONCURRENCY
    sleep 5.milliseconds
    made.size.should be <= Sweep::CONCURRENCY
    made.all?(&.closed?).should be_true
  end
end

describe Gori::Authorize::Lane do
  it "keeps one connection per identity and origin" do
    made = [] of Conn
    lane = engine(made).lane
    first = lane.backend(origin, false, nil, "user")
    lane.backend(origin, false, nil, "user").should be(first)
    lane.backend(origin, false, nil, "anonymous").should_not be(first)
    lane.backend(origin("b.test"), false, nil, "user").should_not be(first)
    lane.backend(origin, false, "front.test", "user").should_not be(first)
    lane.close
    made.size.should eq(4)
    made.all?(&.closed?).should be_true
  end

  it "closes the one used longest ago when it holds too many" do
    made = [] of Conn
    lane = engine(made).lane
    Lane::MAX_BACKENDS.times { |i| lane.backend(origin("h#{i}.test"), false, nil, "user") }
    lane.backend(origin("h0.test"), false, nil, "user")
    lane.backend(origin("new.test"), false, nil, "user")
    made.select(&.closed?).map(&.origin.host).should eq(["h1.test"])
  end

  it "keeps no connection that a request signs in, or that an unsafe method would ride" do
    Lane.reusable?("GET", "GET / HTTP/1.1\r\nCookie: a\r\nAuthorization: Bearer x\r\n\r\n".to_slice).should be_true
    Lane.reusable?("GET", "GET / HTTP/1.1\r\nauthorization:  NTLM TlRM\r\n\r\n".to_slice).should be_false
    Lane.reusable?("GET", "GET / HTTP/1.1\r\nAuthorization: Negotiate YII\r\n\r\n".to_slice).should be_false
    Lane.reusable?("POST", "POST / HTTP/1.1\r\n\r\n".to_slice).should be_false
    # Captured bytes need not be UTF-8.
    Lane.reusable?("GET", "GET / HTTP/1.1\r\nAuthorization: Tok \xE9 B\r\n\r\n".to_slice).should be_true
    Lane.reusable?("GET", "GET / HTTP/1.1\r\nAuthorization: NTLM \xE9\r\n\r\n".to_slice).should be_false
  end
end
