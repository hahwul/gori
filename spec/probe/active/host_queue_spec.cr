require "../../spec_helper"

private alias HostQueue = Gori::Probe::Active::HostQueue

private def queue(limit = 16, capacity = Int32::MAX, per_host = Int32::MAX) : HostQueue(String)
  HostQueue(String).new(capacity, per_host) { limit }
end

# What a worker that asks now would get, without leaving it waiting.
private def next_of(q : HostQueue(String)) : String?
  q.take(Time::Span.zero).try(&.[1])
end

describe HostQueue do
  it "hands out the oldest work of a host nobody is on" do
    q = queue
    %w[a1 a2 b1 a3 c1].each { |work| q.push(work[0].to_s, work) }
    next_of(q).should eq("a1")
    next_of(q).should eq("b1")
    next_of(q).should eq("c1")
    next_of(q).should be_nil # a2 and a3 wait for a1
    q.release("c")
    next_of(q).should be_nil
    q.release("a")
    next_of(q).should eq("a2")
  end

  it "asks how many hosts it may work on at every turn" do
    limit = 1
    q = HostQueue(String).new { limit }
    %w[a b c].each { |host| q.push(host, host) }
    next_of(q).should eq("a")
    next_of(q).should be_nil
    limit = 2
    next_of(q).should eq("b")
    limit = 1
    q.release("a")
    next_of(q).should be_nil
  end

  it "keeps room for the other hosts when one has filled its share" do
    q = queue(capacity: 3, per_host: 2)
    q.push("a", "a1").should be_true
    q.push("a", "a2").should be_true
    q.push("a", "a3").should be_false
    q.full?("a").should be_true
    q.full?("b").should be_false
    q.push("b", "b1").should be_true
    q.push("c", "c1").should be_false
    q.size.should eq(3)
  end

  it "wakes a worker for each host that has something to do" do
    q = queue
    got = Channel(String).new(8)
    3.times do
      spawn do
        while taken = q.take
          got.send(taken[1])
        end
      end
    end
    Fiber.yield
    %w[a1 b1 a2].each { |work| q.push(work[0].to_s, work) }
    [got.receive, got.receive].sort!.should eq(%w[a1 b1])
    Fiber.yield
    q.size.should eq(1)
    q.release("a")
    got.receive.should eq("a2")
    q.close
  end

  it "gives an idle worker back after its time, and the next work still finds one" do
    q = queue
    q.take(1.millisecond).should be_nil
    got = Channel(String?).new(1)
    spawn { got.send(q.take.try(&.[1])) }
    Fiber.yield
    q.push("a", "a1")
    got.receive.should eq("a1")
  end

  it "drains once the last work is given back, and a close drops what waits" do
    q = queue
    q.push("a", "a1")
    q.push("a", "a2")
    q.take
    drained = false
    spawn { q.drain; drained = true }
    Fiber.yield
    q.close
    q.size.should eq(0)
    Fiber.yield
    drained.should be_false # a1 is still being worked on
    q.release("a")
    Fiber.yield
    drained.should be_true
    q.push("a", "a3").should be_false
    q.take.should be_nil
  end

  it "takes the ports of a machine, and the names an override sends to it, for one host" do
    HostQueue.host("Acme.test.", nil).should eq(HostQueue.host("acme.test", nil))
    HostQueue.host("acme.test", nil).should_not eq(HostQueue.host("www.acme.test", nil))
    was = Gori::Settings.hostname_overrides
    begin
      Gori::Settings.hostname_overrides = [{"a.lab", "10.0.0.5"}, {"b.lab", "10.0.0.5:8443"}, {"c.lab", "10.0.0.6"}]
      a, b, c = %w[a.lab b.lab c.lab].map { |name| HostQueue.host(name, nil) }
      a.should eq(b)
      a.should eq(HostQueue.host("10.0.0.5", nil))
      a.should_not eq(c)
    ensure
      Gori::Settings.hostname_overrides = was
    end
  end
end
