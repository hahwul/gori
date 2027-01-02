require "../../support/unit"
require "../../../src/gori/probe/active/payload_rounds"

private alias Rounds = Gori::Probe::Active::PayloadRounds

# Asks until nothing is left, or for `most` requests. `refuses` says which {entry, payload} the server turns
# a whole request down for. What it took, and how many requests went out.
private def play(entries, most = 6, &refuses : Int32, Int32 -> Bool) : {Array({Int32, Int32}), Int32}
  rounds = Rounds.new(entries.map { |(payloads, typed)| Rounds::Entry.new(payloads, typed) })
  taken = [] of {Int32, Int32}
  most.times do |n|
    sent = rounds.next
    return {taken, n} if sent.empty?
    sent.map(&.[0]).uniq!.size.should eq(sent.size)
    refused = sent.any? { |i, payload| refuses.call(i, payload) }
    taken.concat(sent) unless refused
    rounds.answered(refused)
  end
  {taken, most}
end

describe Rounds do
  it "asks about all of them at once, and the last payload when the others are through" do
    play([{1, false}, {1, false}, {1, false}]) { false }.should eq({[{0, 0}, {1, 0}, {2, 0}], 1})
    taken, requests = play([{3, false}, {1, false}, {2, false}]) { false }
    requests.should eq(3)
    taken.should eq([{0, 0}, {2, 0}, {0, 1}, {0, 2}, {1, 0}, {2, 1}])
  end

  it "finds the one that is refused in halves" do
    (0...8).each do |strict|
      taken, requests = play([{1, false}] * 8) { |i, _| i == strict }
      taken.map(&.[0]).sort!.should eq((0...8).to_a - [strict])
      requests.should be <= 5
    end
  end

  it "goes on by itself with one that was refused, behind the others" do
    taken, requests = play([{2, false}, {2, false}]) { |i, payload| i == 0 && payload == 0 }
    taken.should eq([{1, 0}, {1, 1}, {0, 1}])
    requests.should eq(5) # both, the first, the second twice, the first
    play([{4, false}]) { |_, payload| payload < 3 }.should eq({[{0, 3}], 4})
  end

  it "starts numbers in a request of their own, and joins those that are taken" do
    taken, requests = play([{1, true}, {1, false}]) { |i, _| i == 0 }
    taken.should eq([{1, 0}])
    requests.should eq(2)
    play([{2, true}, {1, false}]) { false }.should eq({[{0, 0}, {0, 1}, {1, 0}], 2})
  end

  it "asks each payload of each once at most, and ends" do
    random = Random.new(5)
    500.times do
      entries = Array.new(random.rand(1..8)) { {random.rand(1..4), random.rand(2) == 0} }
      bad = Set.new(Array.new(random.rand(4)) { {random.rand(8), random.rand(4)} })
      taken, requests = play(entries, 200) { |i, payload| bad.includes?({i, payload}) }
      requests.should be < 200
      all = entries.each_with_index.flat_map { |(payloads, _), i| (0...payloads).map { |payload| {i, payload} } }.to_a
      # A number that was refused one payload takes none of the next ones.
      lost = all.select { |(i, payload)| entries[i][1] && (0...payload).any? { |before| bad.includes?({i, before}) } }
      taken.sort.should eq((all - bad.to_a - lost).sort)
    end
  end

  it "asks a number that was refused one payload for no other" do
    play([{4, true}]) { true }.should eq({[] of {Int32, Int32}, 1})
    play([{4, true}, {2, false}]) { |i, _| i == 0 }.should eq({[{1, 0}, {1, 1}], 3})
  end
end
