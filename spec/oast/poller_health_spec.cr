require "../spec_helper"

private alias O = Gori::Oast

# A provider whose poll answers or raises on demand — the two states an out-of-band listener
# must never conflate, and the two `Poller#answering?` exists to keep apart.
private class ScriptedProvider < O::Provider
  property? fail_next : Bool = false

  def initialize
    super(O::ProviderKind::CustomHttp, "https://oast.test")
  end

  def register(http : O::Http) : O::Session
    O::Session.new(1_i64, kind, host, "corr", "")
  end

  def generate_payload(session : O::Session) : String
    "https://oast.test?oid=abc"
  end

  def poll(http : O::Http, session : O::Session) : Array(O::Interaction)
    raise Gori::Error.new("custom-http poll: HTTP 401 unauthorized") if fail_next?
    [] of O::Interaction
  end
end

private class NoHttp < O::Http
  def request(method : String, url : String,
              headers : Hash(String, String) = {} of String => String,
              body : String? = nil) : O::Http::Response
    O::Http::Response.new(204, "")
  end
end

private def session : O::Session
  O::Session.new(1_i64, O::ProviderKind::CustomHttp, "https://oast.test", "corr", "")
end

# One poll cycle: `run` polls immediately, then parks on the interval.
private def tick(poller : O::Poller) : Nil
  4.times { Fiber.yield }
end

# Answers each poll with the next batch it was given.
private class BatchProvider < O::Provider
  def initialize(@batches : Array(Array(O::Interaction)))
    super(O::ProviderKind::Interactsh, "https://oast.test")
  end

  def register(http : O::Http) : O::Session
    O::Session.new(1_i64, kind, host, "corr", "")
  end

  def generate_payload(session : O::Session) : String
    "corr.oast.test"
  end

  def poll(http : O::Http, session : O::Session) : Array(O::Interaction)
    @batches.shift? || [] of O::Interaction
  end
end

private def hits(range) : Array(O::Interaction)
  range.map { |n| O::Interaction.new("uid-#{n}", "dns", nil, nil, "x", "raw", nil, Time.utc) }.to_a
end

private def uids(events : Channel(O::Event), count : Int32) : Array(String)
  Array.new(count) do
    select
    when ev = events.receive
      ev.as(O::CallbackEvent).interaction.unique_id
    when timeout(2.seconds)
      fail "the poller sent fewer than #{count} callbacks"
    end
  end
end

describe Gori::Oast::Poller do
  it "starts answering — the register round trip just succeeded" do
    events = Channel(O::Event).new(8)
    O::Poller.new(ScriptedProvider.new, session, NoHttp.new, 1.hour, events).answering?.should be_true
  end

  it "stops answering once a poll is refused, and says so on the event stream" do
    events = Channel(O::Event).new(8)
    prov = ScriptedProvider.new
    prov.fail_next = true
    poller = O::Poller.new(prov, session, NoHttp.new, 1.hour, events)
    poller.start
    tick(poller)
    poller.answering?.should be_false
    ev = events.receive
    ev.should be_a(O::OastErrorEvent)
    poller.stop
  end

  # An EMPTY batch is an answer. The whole point of the flag is that "nothing came back" and
  # "the server refused us" are different facts.
  it "answers again once the provider recovers" do
    events = Channel(O::Event).new(8)
    prov = ScriptedProvider.new
    prov.fail_next = true
    poller = O::Poller.new(prov, session, NoHttp.new, 1.millisecond, events)
    poller.start
    tick(poller)
    poller.answering?.should be_false
    events.receive # drain the error
    prov.fail_next = false
    20.times do
      break if poller.answering?
      sleep 1.millisecond
    end
    poller.answering?.should be_true
    poller.stop
  end

  # interactsh hands a hit over once: what a stop dropped from the batch in hand was gone.
  it "hands on everything a poll brought, even once it is stopped" do
    events = Channel(O::Event).new(1)
    poller = O::Poller.new(BatchProvider.new([hits(1..5)]),
      session, NoHttp.new, 1.hour, events)
    poller.start
    tick(poller) # parked on the full channel
    poller.busy?.should be_true
    poller.stop
    uids(events, 5).should eq((1..5).map { |n| "uid-#{n}" })
    tick(poller)
    poller.busy?.should be_false
  end

  it "ends when the channel is closed under a batch, instead of waiting for good" do
    events = Channel(O::Event).new(1)
    poller = O::Poller.new(BatchProvider.new([hits(1..5)]),
      session, NoHttp.new, 1.hour, events)
    poller.start
    tick(poller)
    poller.stop
    events.close
    tick(poller)
    poller.busy?.should be_false
  end

  it "does not announce what the session has on file, nor a provider's log twice" do
    events = Channel(O::Event).new(8)
    seen = O::SeenWindow(String).new
    seen.add?("uid-1")
    poller = O::Poller.new(BatchProvider.new([hits(1..3), hits(1..4)]),
      session, NoHttp.new, 1.millisecond, events, seen)
    poller.start
    uids(events, 3).should eq(%w[uid-2 uid-3 uid-4])
    poller.stop
  end
end
