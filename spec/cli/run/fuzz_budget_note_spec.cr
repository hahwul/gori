require "../../spec_helper"

module Gori::CLI::Run
  def self.__warn_fuzz_budget(p : Fuzz::Progress, max_requests : Int64?) : Nil
    warn_fuzz_budget(p, max_requests)
  end
end

private CAP_ERROR = Gori::Fuzz::CappedBackend::CAP_ERROR

private def budget_note(sent : Int64, total : Int64?, requests : Int64, cap : Int64?, reason : String? = nil,
                        blocked : Int64 = 0_i64) : String
  {% if flag?(:win32) %}
    pending!("STDERR is a handle on Windows, not an fd to dup")
  {% else %}
    path = File.tempname("gori-stderr", ".out")
    STDERR.flush
    saved = LibC.dup(STDERR.fd)
    File.open(path, "w") { |f| STDERR.reopen(f) }
    begin
      Gori::CLI::Run.__warn_fuzz_budget(Gori::Fuzz::Progress.new(sent, total, 0_i64, 0_i64,
        blocked: blocked, blocked_reason: reason, requests: requests), cap)
    ensure
      STDERR.flush
      STDERR.reopen(IO::FileDescriptor.new(saved))
    end
    File.read(path).tap { File.delete?(path) }
  {% end %}
end

describe "gori run fuzz — the budget note" do
  it "names the cap a run used up, and what it left untried" do
    budget_note(5_i64, 20_i64, 5_i64, 5_i64).should eq("budget exhausted · stopped at --max-requests 5 with 15 of 20 payloads untried\n")
    budget_note(5_i64, nil, 5_i64, 5_i64).should contain("the payload count is unknown")
  end

  # A group goes out whole or not at all: a race of warmed members under `--max-requests 9` ended
  # on 8 with 16 payloads untried, and said nothing.
  it "speaks when what was left of the cap could not pay for one more group" do
    budget_note(4_i64, 20_i64, 8_i64, 9_i64, CAP_ERROR)
      .should eq("budget exhausted · the 1 left of --max-requests 9 cannot pay for one more group with 16 of 20 payloads untried\n")
    budget_note(4_i64, nil, 8_i64, 9_i64, CAP_ERROR).should contain("cannot pay for one more group; the payload count is unknown")
  end

  it "is silent on a run that finished, and on one without a cap" do
    budget_note(20_i64, 20_i64, 20_i64, 20_i64).should be_empty
    budget_note(3_i64, 20_i64, 3_i64, 9_i64).should be_empty # stopped by hand
    budget_note(3_i64, 20_i64, 3_i64, nil).should be_empty
  end

  it "keeps its own words for a run of refused payloads" do
    n = Gori::Fuzz::REFUSED_FLOOR
    budget_note(n, n + 40, 0_i64, 5_i64, "refused", blocked: n)
      .should eq("stopped after #{n} refused payloads with 40 of #{n + 40} payloads untried\n")
  end
end
