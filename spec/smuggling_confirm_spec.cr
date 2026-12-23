require "./spec_helper"
require "./support/smuggling_lab"
require "../src/gori/smuggling_confirm"

private alias SC = Gori::SmugglingConfirm
private alias T = SC::Technique

private def with_lab(front : Symbol?, back : Symbol, pool : Symbol = :shared, **opts, & : SmugglingLab ->)
  lab = SmugglingLab.new(front, back, pool, **opts)
  begin
    yield lab
  ensure
    lab.close
  end
end

# `/` answers 404 to the calls `at` picks, counted from 1, and 200 to the rest.
private def unsteady(&at : Int32 -> Bool) : Proc(String, {Int32, String})
  n = 0
  ->(_target : String) do
    n += 1
    at.call(n) ? {404, "gone"} : {200, "home"}
  end
end

private ECHOING = ->(target : String) { {404, "no page at #{target}"} }

private def confirm(lab : SmugglingLab, technique : T, path : String = "/", stop : Proc(Bool)? = nil,
                    outbound = ungated_outbound) : SC::Report?
  h2 = technique.h2_cl? || technique.h2_te?
  target = SC::Target.new(technique, "http", "127.0.0.1", lab.port, {h2, false}, path)
  fresh, held = SC.senders(target, outbound, true, nil, 400.milliseconds)
  begin
    SC.check(target, fresh, held, stop)
  ensure
    fresh.close
    held.close
  end
end

# Every technique with the pair of readings that makes it work.
private CASES = [
  {T::ClTe, :cl, :te}, {T::TeCl, :te, :cl}, {T::TeTe, :cl, :lenient_te},
  {T::Cl0, :cl, :none}, {T::H2Cl, :h2, :cl}, {T::H2Te, :h2, :te},
]

describe Gori::SmugglingConfirm do
  CASES.each do |(technique, front, back)|
    describe technique.label do
      it "is confirmed when clients share the back-end connections" do
        with_lab(front, back) do |lab|
          report = confirm(lab, technique).not_nil!
          report.verdict.should eq(SC::Verdict::Confirmed)
          report.home_status.should eq(200)
          report.marker_status.should eq(404)
          report.other.hits.should eq(SC::NEEDED)
          report.other.normal.total.should eq(21) # the harmless rounds before and after
          report.same.attacks.should eq(0)
          report.sent.should be <= SC::MAX_REQUESTS
          String.new(report.follow_up.not_nil!.request).should start_with("GET /?gori-cb=")
          report.follow_up.not_nil!.result.response.not_nil!.status.should eq(404)
        end
      end

      it "stays on the sender's connection when each client has a back-end connection of its own" do
        with_lab(front, back, :locked) do |lab|
          report = confirm(lab, technique).not_nil!
          report.verdict.should eq(SC::Verdict::ConnectionOnly)
          report.other.hits.should eq(0)
          report.other.attacks.should eq(SC::ATTACK_ROUNDS)
          report.same.hits.should eq(SC::NEEDED)
          report.sent.should be <= SC::MAX_REQUESTS
        end
      end

      it "is not reproduced when both read the request alike" do
        with_lab(front == :h2 ? :h2_strict : front, front == :h2 ? :te : front) do |lab|
          report = confirm(lab, technique).not_nil!
          report.verdict.should eq(SC::Verdict::NotReproduced)
          report.verdict.severity.should be_nil
          # The two asked for in the open, to learn what a missing path answers.
          lab.answered.count(&.includes?(SC::CANARY_MARK)).should eq(2)
        end
      end
    end
  end

  it "calls it pipelining when one server reads the hidden request itself" do
    { {T::ClTe, :te}, {T::TeCl, :cl}, {T::TeTe, :lenient_te} }.each do |(technique, back)|
      with_lab(nil, back) do |lab|
        report = confirm(lab, technique).not_nil!
        report.verdict.should eq(SC::Verdict::Pipelining)
        report.verdict.severity.should eq(Gori::Store::Severity::Info)
      end
    end
  end

  # Both answers come without the body, so a wait for it tells the two apart no more.
  it "does not call two servers pipelining because the back end answers early or gives up" do
    { {T::ClTe, :cl, :te}, {T::TeCl, :te, :cl}, {T::TeTe, :cl, :lenient_te} }.each do |(technique, front, back)|
      with_lab(front, back, :locked, early: true) do |lab|
        {technique, confirm(lab, technique).not_nil!.verdict}.should eq({technique, SC::Verdict::ConnectionOnly})
      end
      with_lab(front, back, :locked, gives_up: 100.milliseconds) do |lab|
        {technique, confirm(lab, technique).not_nil!.verdict}.should_not eq({technique, SC::Verdict::Pipelining})
      end
    end
  end

  it "still calls it pipelining when the one server answers early" do
    with_lab(nil, :te, early: true) do |lab|
      confirm(lab, T::ClTe).not_nil!.verdict.should eq(SC::Verdict::Pipelining)
    end
  end

  it "says when the target refuses the attack" do
    with_lab(:cl, :te, refuse_both: true) do |lab|
      report = confirm(lab, T::ClTe).not_nil!
      report.verdict.should eq(SC::Verdict::NotReproduced)
      report.note.should eq("The target refused every attack with 400.")
    end
  end

  it "attacks nothing when a hit would not show" do
    page = ->(_target : String) { {200, "app"} }
    with_lab(:cl, :te, missing: page) do |lab|
      report = confirm(lab, T::ClTe).not_nil!
      report.verdict.should eq(SC::Verdict::Inconclusive)
      report.note.not_nil!.should contain("both answer 200")
      report.sent.should eq(4)
      lab.answered.none?(&.starts_with?("POST")).should be_true
    end
  end

  it "stops at the first answer that names the hidden path" do
    with_lab(:cl, :te, missing: ECHOING) do |lab|
      report = confirm(lab, T::ClTe).not_nil!
      report.verdict.should eq(SC::Verdict::Confirmed)
      report.other.attacks.should eq(1)
      report.other.normal.to_s.should eq("200 ×9")
    end
    with_lab(:cl, :te, :locked, missing: ECHOING) do |lab|
      report = confirm(lab, T::ClTe).not_nil!
      report.verdict.should eq(SC::Verdict::ConnectionOnly)
      report.same.attacks.should eq(1)
    end
  end

  it "takes a 404 that names no path for the site's own when its missing page names it" do
    with_lab(:cl, :cl, home: unsteady { |n| n > 14 && n % 4 == 0 }, missing: ECHOING) do |lab|
      report = confirm(lab, T::ClTe).not_nil!
      report.other.after.counts["404"]?.should_not be_nil
      report.verdict.should eq(SC::Verdict::NotReproduced)
    end
  end

  it "confirms by the hidden path in the answer when every path answers the same status" do
    login = ->(target : String) { {302, "to /login?next=#{target}"} }
    with_lab(:cl, :te, home: login, missing: login) do |lab|
      report = confirm(lab, T::ClTe).not_nil!
      report.verdict.should eq(SC::Verdict::Confirmed)
      report.home_status.should eq(report.marker_status)
    end
  end

  it "decides nothing when a normal request already gets the marker" do
    with_lab(:cl, :te, home: unsteady { |n| n > 4 }) do |lab|
      report = confirm(lab, T::ClTe).not_nil!
      report.verdict.should eq(SC::Verdict::Inconclusive)
      report.other.attacks.should eq(0)
    end
  end

  it "does not read a site that turned to 404 halfway as a hit" do
    # 2 to learn, 3 rounds of a twin and 3 follow-ups; everything after that is the attack's.
    with_lab(:cl, :cl, home: unsteady { |n| n > 14 }) do |lab|
      report = confirm(lab, T::ClTe).not_nil!
      report.verdict.should eq(SC::Verdict::Inconclusive)
      report.note.should eq("The site stopped answering 200 to normal requests.")
    end
  end

  it "does not confirm on a site that answers 404 now and then on its own" do
    # Every fourth answer from the first attack on: one in each attack round, and in the recheck.
    with_lab(:cl, :cl, home: unsteady { |n| n > 14 && n % 4 == 0 }) do |lab|
      report = confirm(lab, T::ClTe).not_nil!
      report.other.hits.should eq(SC::NEEDED)
      report.verdict.should eq(SC::Verdict::Inconclusive)
      report.note.not_nil!.should contain("with nothing hidden before it")
    end
    # One stray answer in four rounds.
    with_lab(:cl, :cl, home: unsteady { |n| n == 17 }) do |lab|
      report = confirm(lab, T::ClTe).not_nil!
      report.verdict.should eq(SC::Verdict::Inconclusive)
      report.note.not_nil!.should contain("once in 4 attacks")
    end
  end

  it "says so, and counts no more than went out, when gori refuses a send" do
    with_lab(:cl, :te) do |lab|
      with_store do |store|
        store.set_setting(Gori::Settings::PROJECT_OUTBOUND_MAX_REQUESTS_KEY, "17")
        outbound = Gori::Outbound.interactive(Gori::Scope.load(store))
        report = confirm(lab, T::ClTe, outbound: outbound).not_nil!
        report.verdict.should eq(SC::Verdict::Inconclusive)
        report.blocked_reason.should eq(Gori::Outbound::BUDGET_SPENT_ERROR)
        report.note.not_nil!.should contain(Gori::Outbound::BUDGET_SPENT_ERROR)
        report.sent.should eq(17)
        lab.answered.size.should be <= 17
      end
    end
  end

  it "returns nothing once it is stopped, and sends nothing more" do
    with_lab(:cl, :te) do |lab|
      polls = 0
      confirm(lab, T::ClTe, stop: -> { (polls += 1) > 5 }).should be_nil
      lab.answered.size.should eq(5)
    end
  end

  it "reports a target that does not answer" do
    lab = SmugglingLab.new(:cl, :te)
    lab.close
    report = confirm(lab, T::ClTe).not_nil!
    report.verdict.should eq(SC::Verdict::Inconclusive)
    report.note.not_nil!.should start_with("The target gave no steady answer")
  end

  it "reads the technique off the finding's code, and leaves out the Expect leads" do
    T.values.map { |t| T.for_code?("request_smuggling_#{t.label.downcase.delete('.')}") }.should eq(T.values)
    T.for_code?("request_smuggling_expect").should be_nil
    T.for_code?("reflected_param").should be_nil
  end
end
