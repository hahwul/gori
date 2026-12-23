require "../spec_helper"

private alias Severity = Gori::Store::Severity

private SETTLED = Gori::Store.settled_evidence("https://a.test/")

private def lead(severity = Severity::High, proof : Int64? = nil, url = "https://a.test/x/y") : Gori::Probe::Detection
  d = Gori::Probe::Detection.new("request_smuggling_clte", "active", "a.test", url, "CL.TE lead", severity, "probe hung", nil)
  proof ? d.copy_with(proof_flow_id: proof) : d
end

private def only_issue(store : Gori::Store) : Gori::Store::ProbeIssue
  store.get_probe_issue(store.probe_issue_rows.first.id).not_nil!
end

# What a confirm check measured replaces the lead it started from, in both directions, and the
# same lead coming in again must not undo it.
describe "Store#settle_probe_issue" do
  it "sets severity, evidence and proof, and a repeated lead leaves them alone" do
    with_store do |store|
      store.upsert_probe_issues([lead])
      id = only_issue(store).id
      store.settle_probe_issue(id, Severity::Medium, "#{SETTLED}1 of 1", 7_i64).should be_true

      store.probe_proof_wanted?("request_smuggling_clte", "a.test", Severity::High, "https://a.test/z").should be_false
      store.upsert_probe_issues([lead(proof: 9_i64)])
      issue = only_issue(store)
      issue.severity.should eq(Severity::Medium)
      issue.evidence.should eq("confirm check on https://a.test: 1 of 1")
      issue.proof_flow_id.should eq(7_i64)
      issue.hit_count.should eq(2)
    end
  end

  it "keeps the proof it had when the pair could not be filed, and the status the operator gave" do
    with_store do |store|
      store.upsert_probe_issues([lead(proof: 9_i64)])
      id = only_issue(store).id
      store.update_probe_issue_status(id, Gori::Store::Status::FalsePositive)
      store.settle_probe_issue(id, Severity::Critical, "#{SETTLED}x", nil).should be_true
      issue = only_issue(store)
      issue.severity.should eq(Severity::Critical)
      issue.proof_flow_id.should eq(9_i64)
      issue.status.false_positive?.should be_true
    end
  end

  it "lets a lead from another port raise the finding, with its own evidence" do
    with_store do |store|
      store.upsert_probe_issues([lead])
      store.settle_probe_issue(only_issue(store).id, Severity::Info, "#{SETTLED}1 of 1", 7_i64)
      store.probe_proof_wanted?("request_smuggling_clte", "a.test", Severity::High, "https://a.test:8443/").should be_true
      store.upsert_probe_issues([lead(proof: 9_i64, url: "https://a.test:8443/")])
      issue = only_issue(store)
      issue.severity.should eq(Severity::High)
      issue.evidence.should eq("probe hung")
      issue.proof_flow_id.should eq(9_i64)
    end
  end

  it "says so when the finding is gone" do
    with_store { |store| store.settle_probe_issue(99_i64, Severity::Info, SETTLED, nil).should be_false }
  end

  it "still lets a more severe lead raise a finding nothing settled" do
    with_store do |store|
      store.upsert_probe_issues([lead(Severity::Medium)])
      store.upsert_probe_issues([lead(Severity::High)])
      only_issue(store).severity.should eq(Severity::High)
    end
  end
end
