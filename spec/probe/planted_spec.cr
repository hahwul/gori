require "../spec_helper"
require "../support/probe_harness"
require "../support/probe_sim_origin"

private alias Planted = Gori::Probe::Planted
private alias Param = Gori::Probe::Active::Param

private class DeadBackend < Gori::Fuzz::Backend
  getter origin : Gori::Fuzz::Origin = Gori::Fuzz::Origin.new("https", "acme.test", 443)

  def send(bytes : Bytes) : Gori::Repeater::Result
    Gori::Repeater::Result.new(Bytes.empty, nil, nil, 0_i64, "connect refused")
  end
end

describe Gori::Probe::Planted do
  describe ".record" do
    it "stores a minted canary and skips every other param value, canary-shaped or not" do
      with_store do |store|
        params = [Param.new("query", "q", "gq0a1b2c3d", minted: true), Param.new("query", "id", "gq0a1b2c3e"),
                  Param.new("query", "n", "42", minted: true), Param.new("path", "/gori-x.json", "")]
        Planted.record(store, "reflected_param", params, "acme.test", 0_i64)
        row = Planted.lookup(store).call(["gq0a1b2c3d", "gq0a1b2c3e"]).first
        {row.rule_id, row.location, row.name, row.flow_id}.should eq({"reflected_param", "query", "q", nil})
        store.@db.scalar("SELECT COUNT(*) FROM probe_planted_tokens").should eq(1)
      end
    end
  end
end

# The stored set records deviation from default, so a default-OFF rule stays off by absence.
private def only_rule(id : String) : Set(String)
  Gori::Probe::Active::RULES.map(&.info.id)
    .reject { |i| i == id || Gori::Probe::DEFAULT_DISABLED_RULES.includes?(i) }.to_set
end

private def record_sink(store : Gori::Store, detail : Gori::Store::FlowDetail)
  ->(rule : String, params : Array(Param)) { Planted.record(store, rule, params, detail.row.host, detail.row.id); nil }
end

describe "Probe::Active.analyze planted markers" do
  it "hands the caller a sent plan's params, canaries included" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/search?q=hi")
      planted = [] of {String, Array(Param)}
      Gori::Probe::Active.analyze(detail, outbound: ungated_outbound, overrides: nil,
        backend: ProbeSimOrigin.new(->(_r : String) { {"200 OK", "", "ok"} }), disabled: only_rule("reflected_param"),
        on_plant: ->(rule : String, params : Array(Param)) { planted << {rule, params}; nil })
      planted.map(&.[0]).should eq(["reflected_param"])
      planted[0][1].map { |p| {p.location, p.name, Gori::Miner::Canary.shaped?(p.canary)} }.should eq([{"query", "q", true}])
    end
  end

  it "plants nothing for a probe that never left" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/search?q=hi")
      planted = 0
      Gori::Probe::Active.analyze(detail, outbound: ungated_outbound, overrides: nil,
        backend: DeadBackend.new, disabled: only_rule("reflected_param"),
        on_plant: ->(_rule : String, _params : Array(Param)) { planted += 1; nil })
      planted.should eq(0)
    end
  end

  # A Miner flow's query value is itself a canary. `error_based_sqli` carries that captured
  # value in `Param#canary` and sends it with a quote appended: gori did not plant it here.
  it "does not record a captured canary-shaped value a rule only carries" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/item?id=gq0a1b2c3d")
      origin = ProbeSimOrigin.new(->(_r : String) { {"200 OK", "", "ok"} })
      Gori::Probe::Active.analyze(detail, outbound: ungated_outbound, overrides: nil, backend: origin,
        disabled: only_rule("sqli_error_based"), on_plant: record_sink(store, detail))
      origin.wire.should_not be_empty
      store.@db.scalar("SELECT COUNT(*) FROM probe_planted_tokens").should eq(0)

      Gori::Probe::Active.analyze(detail, outbound: ungated_outbound, overrides: nil, backend: origin,
        disabled: only_rule("reflected_param"), on_plant: record_sink(store, detail))
      store.@db.query_all("SELECT rule_id, name FROM probe_planted_tokens", as: {String, String})
        .should eq([{"reflected_param", "id"}])
    end
  end

  # Derived from the rules rather than listed per rule: a rule that starts minting a canary
  # and forgets the flag fails here, and so does a flag on a value nothing could scan for.
  it "has every rule that mints a canary say so on the param" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/search?q=hi")
      opts = Gori::Probe::Active::Options.new(allow_unsafe: true)
      minting = {} of String => Bool
      Gori::Probe::Active::RULES.each do |rule|
        params = rule.plan(detail, opts).try(&.params) || next
        params.each { |p| p.minted.should eq(Gori::Miner::Canary.shaped?(p.canary)) }
        minting[rule.info.id] = true if params.any?(&.minted)
      end
      minting.keys.sort!.should eq(%w[backend_request_injection cmd_injection crlf_injection insecure_http_methods reflected_param ssti])
    end
  end
end
