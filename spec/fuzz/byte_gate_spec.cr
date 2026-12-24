require "../support/unit"
require "../../src/gori/fuzz/byte_gate"

private alias Gate = Gori::Fuzz::ByteGate

# What each of `sizes` did, in order, as the fibers that asked for them got in.
private def queue(gate : Gate, sizes : Array(Int64), entered : Array(Int64)) : Nil
  sizes.each do |size|
    spawn do
      gate.acquire(size)
      entered << size
    end
  end
  Fiber.yield
end

describe Gori::Fuzz::ByteGate do
  it "admits rows up to the budget and holds the next one until room is given back" do
    gate = Gate.new(100_i64)
    entered = [] of Int64
    queue(gate, [60_i64, 40_i64, 1_i64], entered)
    entered.should eq([60_i64, 40_i64])
    gate.held.should eq(100_i64)
    gate.release(60_i64)
    Fiber.yield
    entered.should eq([60_i64, 40_i64, 1_i64])
    gate.held.should eq(41_i64)
  end

  it "lets a row over the whole budget through alone" do
    gate = Gate.new(100_i64)
    entered = [] of Int64
    queue(gate, [500_i64, 1_i64], entered)
    entered.should eq([500_i64])
    gate.release(500_i64)
    Fiber.yield
    entered.should eq([500_i64, 1_i64])
  end

  it "keeps arrival order, so small rows never pass a waiting large one" do
    gate = Gate.new(100_i64)
    entered = [] of Int64
    queue(gate, [50_i64, 90_i64, 10_i64], entered)
    entered.should eq([50_i64])
    gate.release(50_i64)
    Fiber.yield
    entered.should eq([50_i64, 90_i64, 10_i64])
  end

  it "wakes every waiter on close and holds nobody afterwards" do
    gate = Gate.new(10_i64)
    entered = [] of Int64
    queue(gate, [10_i64, 10_i64, 10_i64], entered)
    entered.size.should eq(1)
    gate.close
    Fiber.yield
    entered.size.should eq(3)
    gate.acquire(1000_i64)
  end
end
