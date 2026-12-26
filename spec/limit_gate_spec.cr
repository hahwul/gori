require "./support/unit"
require "../src/gori/limit_gate"

private alias Gate = Gori::LimitGate

private def elapsed(& : ->) : Time::Span
  began = Time.instant
  yield
  Time.instant - began
end

# The policy itself; `Miner::LimitBackend`, the Fuzzer's engine and the macro lane have the specs
# of what each does with it.
describe Gori::LimitGate do
  it "holds every sender until the back-off is over, and longer while the target stays shut" do
    gate = Gate.new(10.milliseconds)
    elapsed { gate.enter.should be_true }.should be < 5.milliseconds
    gate.hold(nil, gate.window)
    elapsed { gate.enter.should be_true }.should be >= 9.milliseconds
    gate.hold(nil, gate.window)
    elapsed { gate.enter.should be_true }.should be >= 19.milliseconds
  end

  it "counts the requests of one window turned away together as one back-off" do
    gate = Gate.new(1.millisecond)
    window = gate.window
    20.times { gate.hold(nil, window) }
    gate.window.should eq(window + 1)
    gate.patient?(0).should be_true
  end

  it "stops waiting when the run is out of patience, unless it was told how long to" do
    gate = Gate.new(1.millisecond)
    waits = Gate.new(1.millisecond, locked_out: 20.milliseconds)
    [gate, waits].each do |g|
      Gate::PATIENCE.times { g.enter; g.hold(nil, g.window) }
      g.patient?(0).should be_false
      g.enter
      g.hold(30.seconds, g.window) if g.same?(gate)
    end
    elapsed { gate.enter.should be_true }.should be < 10.milliseconds
    waits.hold(nil, waits.window)
    elapsed { waits.enter }.should be >= 19.milliseconds
    # One answer and it is patient again.
    gate.answered
    gate.hold(nil, gate.window)
    gate.patient?(0).should be_true
    gate.patient?(Gate::REFUSALS).should be_false
  end

  # A quota of ten a minute was used up in the first second, and five back-offs were over in eight.
  it "is patient for at least as long as it was told to be" do
    gate = Gate.new(1.millisecond, patience: 50.milliseconds)
    began = Time.instant
    while gate.patient?(0)
      gate.enter
      gate.hold(nil, gate.window)
    end
    (Time.instant - began).should be >= 50.milliseconds
  end

  it "asks again after a moment when the target was answering at a learned rate" do
    gate = Gate.new(100.milliseconds)
    gate.took(999)
    gate.answered
    gate.hold(nil, gate.window)
    gate.served?.should be_true
    elapsed { gate.enter.should be_true }.should be < 50.milliseconds
    gate.hold(nil, gate.window)
    gate.served?.should be_false
    elapsed { gate.enter.should be_true }.should be >= 99.milliseconds
  end

  # A slot of the old rate, kept across a back-off, let two requests out side by side.
  it "gives a sender that was waiting for its slot a new one when the target closes" do
    gate = Gate.new(5.milliseconds)
    gate.enter
    gate.answered
    sleep 20.milliseconds
    gate.hold(nil, gate.window) # a gap of about 20 ms
    gate.enter
    left = Channel(Time::Instant).new(4)
    4.times { spawn { gate.enter; left.send(Time.instant) } }
    sleep 5.milliseconds
    gate.hold(nil, gate.window)
    times = Array.new(4) { left.receive }.sort!
    times.each_cons_pair { |a, b| (b - a).should be >= 10.milliseconds }
  end

  # A login that is let in says nothing about the requests behind it that never are.
  it "does not take a macro step's answer for the run's own" do
    gate = Gate.new(1.millisecond)
    Gate::PATIENCE.times { gate.took(2); gate.hold(nil, gate.window) }
    gate.patient?(0).should be_false
  end

  # A run is built before its operator confirms it. The minute the card was up for became the
  # rate the target was thought to take.
  it "measures the target's rate from the first send, not from when it was built" do
    gate = Gate.new(1.second)
    sleep 100.milliseconds
    gate.enter
    gate.answered
    gate.hold(nil, gate.window)
    elapsed { gate.enter; gate.enter }.should be < 50.milliseconds
  end

  refuse = ->(gate : Gate, turn : Gate::Turn) { gate.enter(turn).should be_true; gate.limited(nil, turn) }
  let_in = ->(gate : Gate) { turn = Gate::Turn.new; gate.enter(turn).should be_true; gate.answered(turn) }

  # A gateway that refuses a payload for what it says answers the others all along. Each of its
  # refusals halved the rate, and 50 such payloads in 1,000 all but stopped the run.
  it "does not slow the run down for a request refused while a new one is let in" do
    gate = Gate.new(1.millisecond)
    turn = Gate::Turn.new
    refuse.call(gate, turn) # the first refusal is the run's: it may well be the rate
    window = gate.window
    refuse.call(gate, turn)
    let_in.call(gate)
    refuse.call(gate, turn)
    gate.window.should eq(window)
    gate.patient?(turn).should be_true
    (Gate::REFUSALS - 1).times { refuse.call(gate, turn) }
    gate.patient?(turn).should be_false
    gate.window.should eq(window)
  end

  it "slows down when the next new request is refused as well" do
    gate = Gate.new(1.millisecond)
    turn = Gate::Turn.new
    refuse.call(gate, turn)
    window = gate.window
    gone = Gate::Turn.new
    gate.enter(gone)
    refuse.call(gate, turn)
    gate.limited(nil, gone) # it had left before, so it tells nothing
    gate.window.should eq(window)
    refuse.call(gate, Gate::Turn.new)
    gate.window.should eq(window + 1)
  end

  it "slows down when nobody else was heard of until the request is refused again" do
    gate = Gate.new(1.millisecond)
    turn = Gate::Turn.new
    3.times { refuse.call(gate, turn) }
    gate.window.should eq(2)
    refuse.call(gate, turn)
    gate.window.should eq(3)
  end

  by_content = ->(gate : Gate) {
    Gate::OWN_MATTERS.times do
      turn = Gate::Turn.new
      2.times { refuse.call(gate, turn) }
      let_in.call(gate)
    end
  }

  it "takes every refusal for the request's own once some were and none ended in an answer" do
    gate = Gate.new(1.millisecond)
    by_content.call(gate)
    window = gate.window
    other = Gate::Turn.new
    Gate::OWN_REFUSALS.times do
      refuse.call(gate, other)
      gate.patient?(other).should be_true
    end
    refuse.call(gate, other)
    gate.patient?(other).should be_false
    gate.window.should eq(window)

    # One refused and then answered: it was the rate after all.
    third = Gate::Turn.new
    refuse.call(gate, third)
    gate.answered(third)
    refuse.call(gate, Gate::Turn.new)
    gate.window.should eq(window + 1)
  end

  it "takes a target that refuses one new request after another for shut" do
    gate = Gate.new(1.millisecond)
    by_content.call(gate)
    window = gate.window
    (Gate::SHUT - 1).times { refuse.call(gate, Gate::Turn.new) }
    gate.window.should eq(window)
    refuse.call(gate, Gate::Turn.new)
    gate.window.should eq(window + 1)
  end

  # At one connection nobody else is let in while it waits, so the first one costs the patience
  # of the whole run. The ones after it need not.
  it "knows a request it gave up as locked out by the next one being let in" do
    gate = Gate.new(1.millisecond)
    turn = Gate::Turn.new
    refuse.call(gate, turn)
    while gate.patient?(turn)
      refuse.call(gate, turn)
    end
    let_in.call(gate)
    window = gate.window
    refuse.call(gate, Gate::Turn.new)
    gate.window.should eq(window)
  end

  give_up = ->(gate : Gate) {
    turn = Gate::Turn.new
    elapsed { loop { refuse.call(gate, turn); break unless gate.patient?(turn) } }
  }

  # At one connection, or at the end of the list, nobody else is asked.
  it "doubts a request sooner when it is the only one refused, and once only" do
    gate = Gate.new(1.millisecond, patience: 2.seconds)
    let_in.call(gate)
    give_up.call(gate).should be_close(0.5.seconds, 0.4.seconds)
    # The next one is refused too: the target is shut, and the run waits its whole patience.
    turn = Gate::Turn.new
    refuse.call(gate, turn)
    gate.patient?(turn).should be_true
    refuse.call(gate, turn)
    gate.patient?(turn).should be_true
  end

  it "keeps its whole patience once a refused request was answered" do
    gate = Gate.new(1.millisecond, patience: 1.second)
    turn = Gate::Turn.new
    refuse.call(gate, turn)
    gate.enter(turn)
    gate.answered(turn)
    give_up.call(gate).should be >= 1.second
  end

  # Three of them held every connection of a run against a target that limits the rate as well.
  it "doubts one that was found to be the matter before, on a target that limits the rate too" do
    gate = Gate.new(1.millisecond, patience: 2.seconds)
    limited = Gate::Turn.new
    refuse.call(gate, limited)
    gate.answered(limited)

    turn = Gate::Turn.new
    2.times { refuse.call(gate, turn) }
    turn.suspect?.should be_false
    let_in.call(gate)
    turn.suspect?.should be_true
    # Somebody else is refused as well, so nothing is known about this one any more.
    refuse.call(gate, Gate::Turn.new)
    elapsed do
      loop { refuse.call(gate, turn); break unless gate.patient?(turn) }
    end.should be_close(0.5.seconds, 0.4.seconds)
  end

  # `admin`, `admin1`, `admin2`: a stretch of a sorted list. Each one cost the patience again.
  it "learns how long a stretch of refused requests is" do
    gate = Gate.new(1.millisecond)
    stretch = -> {
      turns = Array.new(Gate::SHUT + 2) { Gate::Turn.new }
      loop do
        turns.each { |turn| refuse.call(gate, turn) }
        break unless gate.patient?(turns.last)
      end
      let_in.call(gate)
    }
    stretch.call
    window = gate.window
    stretch.call
    gate.window.should eq(window)
  end

  it "takes a rate slot for a sender it held, and for one that asks" do
    slots = 0
    gate = Gate.new(1.millisecond)
    gate.slot = -> { slots += 1; true }
    gate.enter
    slots.should eq(0)
    gate.enter(slot: true)
    slots.should eq(1)
    gate.hold(nil, gate.window)
    gate.enter
    slots.should eq(2)
  end

  it "lets nothing through once the run stopped, or when it never waits" do
    gate = Gate.new(30.seconds)
    gate.hold(nil, gate.window)
    gate.stopped = -> { true }
    elapsed { gate.enter.should be_false }.should be < 1.second

    off = Gate.new(30.seconds, waits: false)
    off.hold(30.seconds, off.window)
    elapsed { off.enter.should be_true }.should be < 1.second
    off.patient?(0).should be_false
  end
end
