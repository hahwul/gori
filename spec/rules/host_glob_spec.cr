require "../spec_helper"

describe Gori::Rules::HostGlob do
  # `Rules.host_matches?`'s own examples (spec/rules_spec.cr) pin the dialect. This pins the
  # wildcard walk against the anchored regex it stands for.
  it "answers as the anchored regex does, for any runs and any host" do
    rng = Random.new(501)
    alphabet = ["a", "b", ".", "-", "é", "\n"]
    20_000.times do
      glob = Array.new(rng.rand(1..5)) { ["a", "b", ".", "*", "*"].sample(rng) }.join
      next unless glob.includes?('*')
      host = Array.new(rng.rand(0..8)) { alphabet.sample(rng) }.join
      want = Regex.escape(Gori::HostPattern.normalize(glob)).gsub("\\*", ".*")
      expected = Regex.new("\\A#{want}\\z").matches?(Gori::HostPattern.normalize(host))
      Gori::Rules.host_matches?(glob, host).should eq(expected), "#{glob.inspect} vs #{host.inspect}"
    end
  end

  it "never matches a host that does not decode" do
    host = String.new(Bytes[0xff, 0x2e, 0x61])
    Gori::Rules::HostGlob.new("*.a").matches?(host).should be_false
  end

  it "stays bounded and right past its cache size" do
    (Gori::Rules::HostGlob::CACHE_MAX + 5).times { |i| Gori::Rules::HostGlob.of("h#{i}.test") }
    Gori::Rules::HostGlob.of("h0.test").matches?("api.h0.test").should be_true
    Gori::Rules::HostGlob.of("h1.test").matches?("h0.test").should be_false
  end
end
