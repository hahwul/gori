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

  it "makes up a near one that sorts beside it and is of no family that it is of" do
    {
      "pageSize"        => /\Apa[a-z]{2}[A-Z][a-z]{3}\z/,
      "access"          => /\Aacce[qrtu][jkqvxz]\z/,
      "az"              => /\Aa[a-z]{4}\z/,
      "aab"             => /\Aa[bcde][jkqvxz]\z/,
      "azs"             => /\Aa[xyvt][jkqvxz]\z/,
      "dir"             => /\Ad[a-z]{2}\z/,
      "isAdmin"         => /\AisAdm[a-z]{2}\z/,
      "X-Forwarded-For" => /\AX-Forward[a-z]{2}-[A-Z][a-z]{2}\z/,
      "x-env"           => /\Ax-e[a-z]{2}\z/,
      "user_id"         => /\Auser_i[a-z]{4}\z/,
      "sha256"          => /\As[a-z]{2}\d{3}\z/,
      "URL"             => /\AU[A-Z]{2}\z/,
      "prénom"          => /\Aprén[a-z]{2}\z/,
      "année"           => /\Aan[a-z]é[a-z]\z/,
      "q"               => /\Aq[a-z]{4}\z/,
      "1"               => /\A[a-z]{3}\d\z/,
      "이름"              => /\A[a-z]{4}이름\z/,
      # `filter` is a parameter by itself.
      "filter[name]" => /\A[a-z]{6}\[[a-z]{4}\]\z/,
    }.each do |name, shape|
      50.times { Gori::Miner::Canary.near(name).should match(shape) }
    end
    %w[이름 prénom année größe été x-é].each { |name| Gori::Miner::Canary.near(name).valid_encoding?.should be_true }
    100.times { Gori::Miner::Canary.near("index").should_not eq("index") }
  end

  it "takes the digits out of a made-up name" do
    Gori::Miner::Canary.lettered("kd0193af").should eq("kdghpjaf")
  end
end
