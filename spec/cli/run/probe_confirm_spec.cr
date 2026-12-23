require "../../spec_helper"
require "../../support/smuggling_lab"

private alias SC = Gori::SmugglingConfirm

# Private CLI glue, reached by reopening the module. The engine and its verdicts are pinned in
# spec/smuggling_confirm_spec.cr; here it is what `gori run probe confirm` prints.
module Gori::CLI::Run
  def self.probe_confirm_text_for_spec(report : SmugglingConfirm::Report, flows : Array(Int64)?) : String
    probe_confirm_text(12_i64, report, flows)
  end

  def self.probe_confirm_refusal_for_spec(target : SmugglingConfirm::Target) : String
    probe_confirm_refusal(target)
  end
end

private def target : SC::Target
  SC::Target.new(SC::Technique::ClTe, "https", "a.test", 443, {false, false})
end

private def answer(status : Int32) : Gori::Repeater::Result
  Gori::Repeater::Result.new("HTTP/1.1 #{status} X\r\nContent-Length: 0\r\n\r\n".to_slice, nil, nil, 1_i64)
end

private def confirmed : SC::Report
  report = SC::Report.new(target)
  report.verdict = SC::Verdict::Confirmed
  report.sent = 24
  9.times { report.other.normal.add(answer(200)) }
  2.times { report.other.after.add(answer(404)) }
  4.times { report.other.after.add(answer(200)) }
  report.other.attacks = report.other.hits = 2
  report
end

describe "gori run probe confirm" do
  it "says what it would send, and the risk, when --yes is missing" do
    text = Gori::CLI::Run.probe_confirm_refusal_for_spec(target)
    text.should contain("not sent. This checks CL.TE on https://a.test/")
    text.should contain("Sends up to 48 requests")
    text.should contain("another user may get a wrong page")
    text.should contain("Pass --yes")
  end

  it "prints the comparison with the hit marked, then what it saved" do
    Gori::CLI::Run.probe_confirm_text_for_spec(confirmed, [3_i64, 4_i64]).should eq(<<-TXT)
      CL.TE · CONFIRMED · https://a.test/
      The smuggled request answered a request on another connection, so other users can be hit.

                           NORMAL       AFTER ATTACK
      another connection   200 ×9       404 ×2 · 200 ×4  ≠
      same connection      not needed

      24 requests sent. Finding #12 is now critical, proved by flows #3 and #4.
      TXT
  end

  it "claims no change to the finding when nothing was saved" do
    Gori::CLI::Run.probe_confirm_text_for_spec(confirmed, nil).should end_with("24 requests sent.")
  end

  it "keeps control bytes in a target's own words off the terminal" do
    report = SC::Report.new(target)
    report.note = "no steady answer: \e[31mred"
    Gori::CLI::Run.probe_confirm_text_for_spec(report, nil).should_not contain('\e')
  end
end
