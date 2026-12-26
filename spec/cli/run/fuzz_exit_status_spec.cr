require "../../spec_helper"

# `gori run fuzz`'s "every send errored" exit 1 — the rule a scripted `… || die` reads as
# "target down". A met `--stop-on` is the run reaching its goal: a `time:>=N` condition is met
# by a TIMED-OUT send, which the run's own matcher leaves an unmatched error row.
describe "Gori::CLI::Run.fuzz_every_send_errored?" do
  it "does not call a met stop condition a dead target" do
    # `--stop-on 'time:>=5000' --timeout 5 -c 1`: the first payload hangs, the condition is met.
    Gori::CLI::Run.fuzz_every_send_errored?(0, 1, 1_i64, condition_met: true).should be_false
  end

  it "still fails a run whose every send errored with nothing matched" do
    Gori::CLI::Run.fuzz_every_send_errored?(0, 3, 3_i64, condition_met: false).should be_true
  end

  it "passes a run with a match, a clean send, or no sends at all" do
    Gori::CLI::Run.fuzz_every_send_errored?(1, 2, 3_i64, condition_met: false).should be_false
    Gori::CLI::Run.fuzz_every_send_errored?(0, 2, 3_i64, condition_met: false).should be_false
    Gori::CLI::Run.fuzz_every_send_errored?(0, 0, 0_i64, condition_met: false).should be_false
    Gori::CLI::Run.fuzz_every_send_errored?(0, 1, nil, condition_met: false).should be_false
  end
end

describe "Gori::CLI::Run.fuzz_exit_code" do
  it "reports a dead target as a failure even under --fail-if-no-matches" do
    Gori::CLI::Run.fuzz_exit_code(0, 3, 3_i64, false, fail_if_no_matches: true).should eq(1)
  end

  it "keeps exit 3 for a run that answered and matched nothing" do
    Gori::CLI::Run.fuzz_exit_code(0, 1, 3_i64, false, fail_if_no_matches: true).should eq(3)
    Gori::CLI::Run.fuzz_exit_code(0, 0, 3_i64, false, fail_if_no_matches: false).should be_nil
    Gori::CLI::Run.fuzz_exit_code(0, 0, 3_i64, true, fail_if_no_matches: true).should be_nil
  end
end

private class SilentBackend < Gori::Fuzz::Backend
  def origin : Gori::Fuzz::Origin
    Gori::Fuzz::Origin.new("http", "h", 80)
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    raise "nothing is sent here"
  end
end

# `gori run fuzz save | head`: raising out of the event loop left the answers still on their way
# out of the saved run.
describe Gori::CLI::Run::FuzzReader do
  engine = -> {
    config = Gori::Fuzz::Config.new
    template = Gori::Fuzz::Template.parse("GET / HTTP/1.1\r\nHost: h\r\n\r\n")
    Gori::Fuzz::Engine.new(Gori::Fuzz::Generator.new(template, [] of Gori::Fuzz::PayloadSet, config),
      Gori::Fuzz::Matcher.new, SilentBackend.new, config)
  }

  it "stops the run and prints nothing more once its reader is gone" do
    run = engine.call
    reader = Gori::CLI::Run::FuzzReader.new(run)
    told = 0
    reader.tell { told += 1 }
    {reader.gone, run.stopped?}.should eq({nil, false})
    reader.tell { raise IO::Error.from_os_error("write", Errno::EPIPE) }
    reader.tell { told += 1 }
    told.should eq(1)
    reader.gone.should_not be_nil
    run.stopped?.should be_true
  end

  it "raises what is not a reader that left" do
    run = engine.call
    reader = Gori::CLI::Run::FuzzReader.new(run)
    expect_raises(IO::Error) { reader.tell { raise IO::Error.from_os_error("write", Errno::ENOSPC) } }
    {reader.gone, run.stopped?}.should eq({nil, true})
  end
end
