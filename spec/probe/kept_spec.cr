require "../spec_helper"

private alias Kept = Gori::Probe::Scan::Kept
private alias Severity = Gori::Store::Severity

private def detection(rng : Random, code : String) : Gori::Probe::Detection
  port = {443, 8443, 9000}.sample(rng)
  origin = "https://acme.test#{port == 443 ? "" : ":#{port}"}"
  Gori::Probe::Detection.new(code, "active", "acme.test", "#{origin}/p#{rng.rand(70)}",
    "title #{rng.rand(3)}", Severity.values.sample(rng), rng.rand(4) == 0 ? nil : "label #{rng.rand(20)}", rng.rand(1_i64..9_i64))
end

private def rows(store)
  store.probe_issues.map { |i| {i.code, i.host, i.title, i.severity, i.status, i.hit_count, i.affected, i.sample_flow_id, i.evidence} }
    .sort_by!(&.[0])
end

describe Kept do
  # Whatever the rows hold already: nothing, an earlier scan, a severity a confirm check settled.
  it "settles every row as the whole list does" do
    40.times do |seed|
      rng = Random.new(seed)
      before = Array.new(rng.rand(30)) { detection(rng, {"secret_in_body", "missing_csp", "smuggling"}.sample(rng)) }
      found = Array.new(300) { detection(rng, {"secret_in_body", "missing_csp", "smuggling"}.sample(rng)) }
      settled = Severity.values.sample(rng)
      with_store do |whole|
        with_store do |lighter|
          {whole, lighter}.each do |store|
            store.upsert_probe_issues(before)
            store.probe_issues.each do |i|
              next unless i.code == "smuggling"
              store.settle_probe_issue(i.id, settled, "#{Gori::Store.settled_evidence(i.affected.first)}nothing", nil)
            end
          end
          whole.upsert_probe_issues(found)
          kept = Kept.new
          found.each { |d| kept.add(d) }
          lighter.upsert_probe_issues(kept.detections, kept.repeats)
          rows(lighter).should eq(rows(whole))
          kept.seen.should eq(300)
          kept.detections.size.should be < 280
        end
      end
    end
  end

  it "holds one detection of a finding that a thousand flows repeat" do
    kept = Kept.new
    1000.times { kept.add(Gori::Probe::Detection.new("missing_csp", "headers", "a.test", "https://a.test/", "t", Severity::Low, nil, 1_i64)) }
    kept.detections.size.should eq(1)
    kept.repeats.should eq({ {"missing_csp", "a.test"} => 999 })
  end
end
