require "../spec_helper"

describe Gori::Miner::Config do
  # `Engine#confirm` loops `effective_confirm_rounds` times per finding and `Baseline#calibrate`
  # sends `effective_stability_rounds` copies, so these are what a foreign row's value runs as.
  it "bounds the rounds knobs the engine reads" do
    config = Gori::Miner::Config.new
    config.effective_stability_rounds.should eq(4)
    config.effective_confirm_rounds.should eq(2)
    config.stability_rounds = Int32::MAX
    config.confirm_rounds = Int32::MAX
    config.effective_stability_rounds.should eq(32)
    config.effective_confirm_rounds.should eq(16)
    config.stability_rounds = Int32::MIN
    config.confirm_rounds = Int32::MIN
    config.effective_stability_rounds.should eq(1)
    config.effective_confirm_rounds.should eq(0)
  end
end

describe Gori::Miner::Canary do
  it "makes up a name of the same shape, and never one that short names come out as" do
    100.times do
      Gori::Miner::Canary.like("pageSize2").should match(/\A[a-z]{4}[A-Z][a-z]{3}[0-9]\z/)
      Gori::Miner::Canary.like("x-api_key").should match(/\Ax-[a-z]{3}_[a-z]{3}\z/)
      Gori::Miner::Canary.like("filter[name]").should match(/\A[a-z]{6}\[[a-z]{4}\]\z/)
      Gori::Miner::Canary.like("s").should match(/\A[a-z]{4}\z/)
      Gori::Miner::Canary.like("a-").size.should be >= 5
    end
  end

  it "takes the digits out of a made-up name" do
    Gori::Miner::Canary.lettered("zz0193af").should eq("zzghpjaf")
  end
end
