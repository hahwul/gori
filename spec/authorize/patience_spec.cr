require "../spec_helper"
require "../../src/gori/authorize/patience"

private alias Patience = Gori::Authorize::Patience
private alias Result = Gori::Repeater::Result

private def answer(status : Int32, header = "X-A: 1") : Result
  head = "HTTP/1.1 #{status} X\r\n#{header}\r\nContent-Length: 0\r\n\r\n".to_slice
  Result.new(head, nil, Gori::Proxy::Codec::Http1.parse_response_head(head), 1_000_i64)
end

# A body that never ends.
private def stream : Result
  head = "HTTP/1.1 200 X\r\nContent-Type: text/event-stream\r\n\r\n".to_slice
  Result.new(head, "data: 1\n\n".to_slice, Gori::Proxy::Codec::Http1.parse_response_head(head), 15_000_000_i64, "timed out", true, delivered: true)
end

private def silence(us : Int64 = 15_000_000_i64) : Result
  Result.new(Bytes.empty, nil, nil, us, "timed out")
end

private NOW = "Retry-After: 0"

# Pauses that a spec can wait for.
private class Quick < Patience
  getter waits = [] of Time::Span

  private def back_off(wait : Time::Span) : Nil
    @waits << wait
  end
end

private def quick : Quick
  Quick.new(15.seconds)
end

private def ask(patience : Patience, answers : Array(Result), repeatable = true, about = [] of String) : {Int32?, Int32}
  again = 0
  result = patience.send(repeatable, -> { again += 1; nil }, about) { answers.size > 1 ? answers.shift : answers.first }
  {result.try(&.response).try(&.status), again}
end

describe Gori::Authorize::Patience do
  it "sends a request again once the wait it was given is over" do
    patience = quick
    ask(patience, [answer(429, "Retry-After: 7"), answer(200)]).should eq({200, 1})
    ask(patience, [answer(503, "Retry-After: 3600"), answer(200)]).should eq({200, 1})
    ask(patience, [answer(429), answer(200)]).should eq({200, 1})
    patience.waits.should eq([7.seconds, 30.seconds, 1.second])
    ask(patience, [answer(503)]).should eq({503, 0})
  end

  it "never sends an unsafe request twice" do
    ask(quick, [answer(429, NOW), answer(200)], repeatable: false).should eq({429, 0})
  end

  it "gives up on a request, and on waiting where it does not help" do
    patience = quick
    ask(patience, [answer(429)]).should eq({429, 2})
    ask(patience, [answer(429)]).should eq({429, 0})
    ask(patience, [answer(429)]).should eq({429, 0})
    patience.waits.should eq([1.second, 2.seconds, 4.seconds])
    # An answer opens it again.
    ask(patience, [answer(200)]).should eq({200, 0})
    ask(patience, [answer(429), answer(200)]).should eq({200, 1})
  end

  it "gives up on one identity that is turned away while the others are answered" do
    patience = quick
    10.times do |i|
      ask(patience, [answer(200)], about: ["admin", "/#{i}"]).should eq({200, 0})
      ask(patience, [answer(429)], about: ["anonymous", "/#{i}"])
    end
    patience.waits.size.should eq(Patience::KEPT_OUT)
    # Another page and another identity are still worth a wait, and an answer opens it again.
    ask(patience, [answer(429), answer(200)], about: ["admin", "/x"]).should eq({200, 1})
    ask(patience, [answer(200)], about: ["anonymous", "/y"])
    ask(patience, [answer(429), answer(200)], about: ["anonymous", "/y"]).should eq({200, 1})
  end

  it "takes a wait it cannot read for none" do
    patience = quick
    {"Sun, 31 Feb 2099 08:49:37 GMT", "Sun, 01 Feb 2099 25:61:61 GMT", "Sun, 01 Feb 2099 08:49:37 +9999", "-3", "soon"}.each do |date|
      ask(patience, [answer(429, "Retry-After: #{date}"), answer(200)]).should eq({200, 1})
    end
    patience.waits.should eq([1.second] * 5)
  end

  it "counts what several workers are told at once as one refusal" do
    patience = quick
    ready, gate = Channel(Nil).new, Channel(Nil).new
    done = Channel({Int32?, Int32}).new
    4.times do
      spawn do
        answers = [answer(429), answer(200)]
        again = 0
        result = patience.send(true, -> { again += 1; nil }) { (ready.send(nil); gate.receive) if answers.size == 2; answers.shift }
        done.send({result.try(&.response).try(&.status), again})
      end
    end
    4.times { ready.receive }
    4.times { gate.send(nil) }
    Array.new(4) { done.receive }.should eq([{200, 1}] * 4)
    patience.waits.should eq([1.second])
  end

  it "ends a wait when the run is stopped" do
    patience = Patience.new(15.seconds)
    stopped = false
    patience.stop = -> { stopped }
    sent = 0
    patience.send(true, -> { stopped = true; nil }) { sent += 1; answer(429, "Retry-After: 20") }.should be_nil
    sent.should eq(1)
  end

  it "takes an origin for down after several pages in a row without an answer" do
    patience = quick
    3.times { |i| patience.heard("/#{i}", silence) }
    2.times { patience.heard("/poll", silence) }
    patience.silent?.should be_false
    patience.heard("/c", silence)
    patience.silent?.should be_true
    patience.heard("/d", answer(200))
    patience.silent?.should be_false
    # A refused connection costs nothing, so it may be tried each time.
    9.times { |i| patience.heard("/#{i}", silence(900_i64)) }
    patience.silent?.should be_false
  end

  it "does not blame an origin that answers other pages for a few slow ones" do
    patience = quick
    patience.heard("/fast", answer(200))
    9.times { |i| patience.heard("/#{i}", silence) }
    patience.silent?.should be_false
    # A stream that stays open has answered.
    patience = Quick.new(15.seconds)
    9.times { |i| patience.heard("/#{i}", stream) }
    patience.silent?.should be_false
  end
end

private alias AZ = Gori::Authorize

private class Site < Gori::Fuzz::Backend
  getter sent = 0

  def initialize(&@answer : Int32 -> Result)
  end

  def origin : Gori::Fuzz::Origin
    Gori::Fuzz::Origin.new("https", "acme.test", 443)
  end

  def send(bytes : Bytes) : Result
    @sent += 1
    @answer.call(@sent)
  end
end

private def flow(target : String, method = "GET") : Gori::Store::FlowDetail
  row = Gori::Store::FlowRow.new(1_i64, 0_i64, "https", method, "acme.test", 443, target, 200, 100_i64,
    Gori::Store::FlowState::Complete)
  Gori::Store::FlowDetail.new(row, "HTTP/1.1", "#{method} #{target} HTTP/1.1\r\nHost: acme.test\r\nCookie: s=1\r\n\r\n".to_slice,
    nil, "HTTP/1.1 200 X\r\n\r\n".to_slice, nil)
end

private def engine(site : Site) : AZ::Engine
  AZ::Engine.new(->(_o : Gori::Fuzz::Origin, _h : Bool, _s : String?) { site.as(Gori::Fuzz::Backend) }, pause: 1.millisecond)
end

private WHO = [AZ::Identity.as_captured, AZ::Identity.new("anonymous", remove_headers: ["Cookie"])]

describe Gori::Authorize::Engine do
  it "judges the answer that comes after a rate limit, and counts what was sent" do
    site = Site.new { |n| n == 2 ? answer(429) : answer(200) }
    target = engine(site).run(flow("/a"), WHO).not_nil!
    target.trials.map(&.summary.status).should eq([200, 200])
    {site.sent, target.sent_count}.should eq({3, 3})
    # Every time: it is what the identity gets.
    site = Site.new { |n| n == 1 ? answer(200) : answer(429) }
    target = engine(site).run(flow("/a"), WHO).not_nil!
    target.trials[1].verdict.should eq(AZ::Verdict::Review)
    {site.sent, target.sent_count}.should eq({4, 4})
    site = Site.new { answer(429) }
    engine(site).run(flow("/a", "POST"), WHO).not_nil!.sent_count.should eq(2)
  end

  it "does not go on asking a host that is down" do
    site = Site.new { silence }
    run = engine(site)
    targets = Array.new(6) { |i| run.run(flow("/#{i}"), WHO).not_nil! }
    site.sent.should eq(5)
    targets.map(&.sent_count).should eq([1, 1, 1, 1, 1, 0])
    targets.all?(&.unanswered?).should be_true
    targets[5].trials.map(&.summary.error).should eq([Patience::SILENT] * 2)
    targets[5].trials.map(&.verdict).should eq([AZ::Verdict::Baseline, AZ::Verdict::Error])
    targets[5].baseline_denied?.should be_false
  end

  it "does not report a session value of an identity that was never sent" do
    Gori::Env.take_unbound_overlay
    who = [AZ::Identity.as_captured, AZ::Identity.new("low", set_headers: [{"Cookie", "s=$BIND.SESSION"}])]
    engine(Site.new { silence }).run(flow("/a"), who).not_nil!.sent_count.should eq(1)
    Gori::Env.take_unbound_overlay.should be_empty
  end
end
