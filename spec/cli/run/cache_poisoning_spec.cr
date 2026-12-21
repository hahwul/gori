require "../../spec_helper"

# `gori run cache-poisoning`: the adapter's loop and output. The verdicts are pinned in
# spec/cache_poisoning_spec.cr.
private alias CP = Gori::CachePoisoning
private alias AZ = Gori::Authorize

module Gori::CLI::Run
  def self.cache_poisoning_text_for_spec(report : CachePoisoning::Report) : String
    cache_poisoning_report_text(report)
  end

  def self.cache_poisoning_json_for_spec(report : CachePoisoning::Report) : String
    JSON.build { |j| cache_poisoning_report_fields(j, report) }
  end

  def self.check_cache_poisoning_flows_for_spec(store : Store, engine : Authorize::Engine,
                                                outbound : Outbound, flow_ids : Array(Int64),
                                                inputs : Array(CachePoisoning::Input))
    check_cache_poisoning_flows(store, engine, outbound, flow_ids, inputs, false, :json)
  end
end

# Reflects `X-Forwarded-Host` and caches on the request-target alone, so the header is unkeyed.
private class CliPoisonBackend < Gori::Fuzz::Backend
  @@entries = {} of String => String

  def initialize(@origin : Gori::Fuzz::Origin)
  end

  def self.reset : Nil
    @@entries.clear
  end

  def origin : Gori::Fuzz::Origin
    @origin
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    lines = String.new(bytes).split("\r\n")
    target = lines.first.split[1]
    # `nokey.test` models a cache that leaves the query, and so the buster, out of its key.
    key = "#{@origin.host}#{@origin.host == "nokey.test" ? target.partition('?')[0] : target}"
    if body = @@entries[key]?
      return Gori::Repeater::Result.new("HTTP/1.1 200 OK\r\nX-Cache: HIT\r\n\r\n".to_slice, body.to_slice, nil, 1_000_i64)
    end
    xfh = lines.find(&.starts_with?("X-Forwarded-Host: ")).try(&.lchop("X-Forwarded-Host: "))
    body = xfh ? %(<script src="//#{xfh}/a.js"></script>) : "page"
    @@entries[key] = body
    Gori::Repeater::Result.new("HTTP/1.1 200 OK\r\nX-Cache: MISS\r\n\r\n".to_slice, body.to_slice, nil, 1_000_i64)
  end
end

private def cli_cp_flow(store : Gori::Store, host : String, head : String, method = "GET") : Int64
  id = store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: 1_i64, scheme: "https", host: host, port: 443,
    method: method, target: "/home", http_version: "HTTP/1.1",
    head: head.to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
  store.update_response(Gori::Store::CapturedResponse.new(flow_id: id, status: 200,
    head: "HTTP/1.1 200 OK\r\n\r\n".to_slice))
  id
end

private def xfh_input : CP::Input
  CP::Input.header("X-Forwarded-Host").as(CP::Input)
end

private def cli_cp_engine : AZ::Engine
  AZ::Engine.new(->(origin : Gori::Fuzz::Origin, _http2 : Bool, _sni : String?) {
    raise Gori::Error.new("backend unavailable") if origin.host == "boom.test"
    CliPoisonBackend.new(origin).as(Gori::Fuzz::Backend)
  })
end

private def poisoned_report : CP::Report
  CliPoisonBackend.reset
  row = Gori::Store::FlowRow.new(7_i64, 1_i64, "https", "GET", "acme.test", 443,
    "/home", 200, 100_i64, Gori::Store::FlowState::Complete)
  detail = Gori::Store::FlowDetail.new(row, "HTTP/1.1", "GET /home HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice,
    nil, nil, nil)
  CP.check(cli_cp_engine, detail, [xfh_input, CP::Input.param("utm").as(CP::Input)]).not_nil!
end

describe "gori run cache-poisoning — per-flow loop" do
  it "does not count a flow the preflight refused as checked" do
    CliPoisonBackend.reset
    with_store do |store|
      id = cli_cp_flow(store, "nokey.test", "GET /home HTTP/1.1\r\nHost: nokey.test\r\n\r\n")
      store.flush
      reports, checked, sent, _ = Gori::CLI::Run.check_cache_poisoning_flows_for_spec(
        store, cli_cp_engine, ungated_outbound, [id], [xfh_input])
      reports.first.buster_keyed.should be_false
      checked.should eq(0)
      sent.should eq(2)
    end
  end

  it "reports a flow that raises before any send, skips an unsafe method, and checks the rest" do
    CliPoisonBackend.reset
    with_store do |store|
      first = cli_cp_flow(store, "ok.test", "GET /home HTTP/1.1\r\nHost: ok.test\r\n\r\n")
      broken = cli_cp_flow(store, "boom.test", "GET /home HTTP/1.1\r\nHost: boom.test\r\n\r\n")
      post = cli_cp_flow(store, "ok.test", "POST /home HTTP/1.1\r\nHost: ok.test\r\n\r\n", "POST")
      last = cli_cp_flow(store, "two.test", "GET /home HTTP/1.1\r\nHost: two.test\r\n\r\n")
      store.flush

      reports, checked, sent, failed = Gori::CLI::Run.check_cache_poisoning_flows_for_spec(
        store, cli_cp_engine, ungated_outbound, [first, broken, post, last], [xfh_input])

      reports.map(&.flow_id).should eq([first, last])
      reports.map { |r| store.probe_planted(r.results.first.canary.not_nil!).try(&.flow_id) }.should eq([first, last])
      reports.map(&.results.first.verdict).should eq([CP::Verdict::Poisoned, CP::Verdict::Poisoned])
      checked.should eq(2)
      sent.should eq(10)
      failed.should eq(1) # the POST is a skip, not a failure
    end
  end
end

describe "gori run cache-poisoning — output" do
  it "renders the text report with each input's verdict and trials" do
    text = Gori::CLI::Run.cache_poisoning_text_for_spec(poisoned_report)
    text.should contain("GET https://acme.test/home")
    text.should contain("preflight: 200")
    text.should contain("[poisoned] header X-Forwarded-Host")
    text.should contain("probe: 200")
    text.should contain("cache: hit")
    text.should contain("[clean] param utm")
    text.should_not contain("buster not keyed")
  end

  it "renders the json report a script can read" do
    json = JSON.parse(Gori::CLI::Run.cache_poisoning_json_for_spec(poisoned_report))
    json["flow_id"].as_i.should eq(7)
    json["poisoned"].as_bool.should be_true
    json["buster_keyed"].as_bool.should be_true
    inputs = json["inputs"].as_a
    inputs[0]["kind"].as_s.should eq("header")
    inputs[0]["name"].as_s.should eq("X-Forwarded-Host")
    inputs[0]["value"].as_s.should eq("{canary}")
    inputs[0]["verdict"].as_s.should eq("poisoned")
    inputs[0]["canary"].as_s.should start_with("gori")
    inputs[0]["probe_cache"].as_s.should eq("hit")
    inputs[0]["control"]["status"].as_i.should eq(200)
    inputs[1]["verdict"].as_s.should eq("clean")
    inputs[1]["probe"]?.should be_nil
  end

  it "fails a run that checked no flows and uses Outbound's scope remedy" do
    source = File.read(File.join(__DIR__, "..", "..", "..", "src", "gori", "cli", "run", "cache_poisoning.cr"))
    source.should contain("report_outbound_skip?(id, detail.row, outbound)")
    source.should contain("exit_if_no_cache_deception_evidence(reports, sent, checked, failed, prefix)")
  end
end
