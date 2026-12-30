require "../spec_helper"
require "../support/probe_harness"

private alias Active = Gori::Probe::Active

# Reads files off a pretend disk: `docs` exists, and `..` climbs out of it.
private class FileBackend < Gori::Fuzz::Backend
  getter origin : Gori::Fuzz::Origin = Gori::Fuzz::Origin.new("https", "acme.test", 443)

  def send(bytes : Bytes) : Gori::Repeater::Result
    value = String.new(bytes).lines.first.split(' ')[1].partition("file=")[2]
    ok = {"docs/a.pdf", "docs/../docs/a.pdf"}.includes?(value)
    head = "HTTP/1.1 #{ok ? 200 : 404} X\r\nContent-Type: text/plain\r\n\r\n".to_slice
    Gori::Repeater::Result.new(head, (ok ? "the manual" : "no").to_slice,
      Gori::Proxy::Codec::Http1.parse_response_head(head), 1_i64)
  end
end

private def scan(store) : {Gori::Store::FlowDetail, Array(Gori::Probe::Detection)}
  detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\n",
    target: "/f?file=docs/a.pdf", content_type: "text/plain", body: "the manual")
  dets = Active.analyze(detail, outbound: ungated_outbound, overrides: nil, backend: FileBackend.new)
  {detail, dets.select(&.code.==("lfi_param_traversal"))}
end

private def persist(store, dets) : Nil
  kept = Gori::Probe::Scan::Kept.new
  dets.each { |d| kept.add(d) }
  persist = Gori::Probe::Scan::Persist.new
  persist.write(store, kept)
  persist.committed?.should be_true
end

describe Gori::Probe::Proof do
  it "files the request that proved the finding, beside the flow it was built from" do
    with_store do |store|
      detail, dets = scan(store)
      persist(store, dets)
      issue = store.probe_issues.first
      issue.sample_flow_id.should eq(detail.row.id)
      proof = store.get_flow(issue.proof_flow_id.not_nil!).not_nil!
      proof.row.target.should eq("/f?file=docs/../docs/a.pdf")
      proof.row.status.should eq(200)
      proof.row.source.should eq(Gori::FlowSource::Kind::Probe)
      proof.row.source_ref.should eq("lfi_param_traversal")
      String.new(proof.response_body.not_nil!).should eq("the manual")
    end
  end

  it "adds one flow per finding, not one per scan" do
    with_store do |store|
      persist(store, scan(store)[1])
      first = store.probe_issues.first.proof_flow_id
      persist(store, scan(store)[1])
      store.probe_issues.first.proof_flow_id.should eq(first)
      store.search(Gori::QL.parse("src:probe"), 10).size.should eq(1)
    end
  end

  it "writes no proof for a finding the operator deleted" do
    with_store do |store|
      _, dets = scan(store)
      persist(store, dets)
      store.delete_probe_issue(store.probe_issues.first.id)
      persist(store, dets)
      store.search(Gori::QL.parse("src:probe"), 10).size.should eq(1)
    end
  end

  # Its request holds gori's own payload: a probe built from it grows a proof per proof.
  it "is never scanned again" do
    with_store do |store|
      persist(store, scan(store)[1])
      proof = store.get_flow(store.probe_issues.first.proof_flow_id.not_nil!).not_nil!
      Active.fresh?(proof, Active::Options::DEFAULT, Set(String).new, Set(String).new).should be_false
      Active.analyze(proof, outbound: ungated_outbound, overrides: nil, backend: FileBackend.new).should be_empty
      Gori::Probe::Passive.analyze(proof).should be_empty
    end
  end

  it "becomes the promoted issue's own flow, with the captured one linked" do
    with_store do |store|
      detail, dets = scan(store)
      persist(store, dets)
      issue = store.probe_issues.first
      id = Gori::Probe::Triage.promote(store, issue).issue_id.not_nil!
      store.get_issue(id).not_nil!.flow_id.should eq(issue.proof_flow_id)
      store.list_links(Gori::Store::LinkOwnerKind::Issue, id).map(&.ref_id).sort!
        .should eq([detail.row.id, issue.proof_flow_id])
    end
  end

  it "does not stand for an affected URL that has a captured flow" do
    with_store do |store|
      captured = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/h").row.id
      head = "GET /h HTTP/1.1\r\nHost: acme.test\r\nOrigin: https://evil.test\r\n\r\n".to_slice
      store.insert_flow(Gori::Store::CapturedRequest.new(created_at: 2_i64, scheme: "https", host: "acme.test",
        port: 443, method: "GET", target: "/h", http_version: "HTTP/1.1", head: head,
        source: Gori::FlowSource::Kind::Probe))
      store.flow_id_for_url("https://acme.test/h", "acme.test", "GET").should eq(captured)
    end
  end

  # `leg` picks the exchange that is filed. Left at 0, these three filed a request that failed.
  it "files the leg that got through, not the first one" do
    with_store do |store|
      denied = probe_capture_flow(store, "HTTP/1.1 403 Forbidden\r\n\r\n", target: "/admin", status: 403)
      opts = Active::Options.new(allow_unsafe: true)
      reply = ->(status : Int32, body : String) {
        Gori::Repeater::Result.new("HTTP/1.1 #{status} X\r\n\r\n".to_slice, body.to_slice, nil, 1_i64)
      }
      {Active::ForbiddenMethodBypass.new, Active::PathNormalizationBypass.new}.each do |rule|
        plan = rule.plan(denied, opts).not_nil!
        results = ([plan.request] + plan.followups).map_with_index { |request, i| i == 1 || request == plan.followups[0] ? reply.call(200, "the admin page") : reply.call(403, "no") }
        dets = rule.detections_all(plan, results, denied)
        dets.map(&.leg).should eq([1])
        Active.with_proof(dets, plan, results, denied)[0].proof.not_nil!.request.should eq(plan.followups[0])
      end

      # Its first request is the control that was still refused.
      limited = probe_capture_flow(store, "HTTP/1.1 429 X\r\n\r\n", target: "/otp", status: 429)
      rate = Active::RateLimitBypass.new
      plan = rate.plan(limited, opts).not_nil!
      # Control, the first claimed IP, the second (unsent), control twice, the first twice again.
      results = [429, 200, 429, 429, 429, 200, 200].map { |status| reply.call(status, "") }
      rate.detections_all(plan, results, limited).map(&.leg).should eq([1])

      rule = Active::InsecureHttpMethods.new
      flow = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/")
      plan = rule.plan(flow).not_nil!
      echo = Gori::Repeater::Result.new("HTTP/1.1 200 OK\r\nContent-Type: message/http\r\n\r\n".to_slice, plan.followups[0], nil, 1_i64)
      dets = rule.detections_all(plan, [reply.call(200, ""), echo], flow)
      dets.map { |d| {d.code, d.leg} }.should eq([{"trace_enabled", 1}])
    end
  end

  it "keeps the Repeater link of a finding that has no captured flow" do
    with_store do |store|
      _, dets = scan(store)
      tab = store.insert_repeater(target: "https://acme.test", request: "GET / HTTP/1.1\r\n\r\n".to_slice,
        http2: false, auto_cl: true, flow_id: nil, position: store.next_repeater_position)
      persist(store, dets.map(&.copy_with(flow_id: nil, repeater_id: tab)))
      issue = store.probe_issues.first
      issue.sample_flow_id.should be_nil
      issue.proof_flow_id.should_not be_nil
      id = Gori::Probe::Triage.promote(store, issue).issue_id.not_nil!
      store.list_links(Gori::Store::LinkOwnerKind::Issue, id).any? { |l| l.ref_kind.repeater? && l.ref_id == tab }.should be_true
    end
  end
end
