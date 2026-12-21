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

# The stored set records deviation from default, so a default-OFF rule stays off by absence.
private def only_reflected_param : Set(String)
  Gori::Probe::Active::RULES.map(&.info.id)
    .reject { |id| id == "reflected_param" || Gori::Probe::DEFAULT_DISABLED_RULES.includes?(id) }.to_set
end

describe Gori::Probe::Planted do
  describe ".record" do
    it "stores the canaries and skips a param value that is not a marker" do
      with_store do |store|
        params = [Param.new("query", "q", "gq0a1b2c3d"), Param.new("query", "id", "42"),
                  Param.new("path", "/gori-x.json", "")]
        Planted.record(store, "reflected_param", params, "acme.test", 0_i64)
        row = Planted.lookup(store).call("gq0a1b2c3d").not_nil!
        {row.rule_id, row.location, row.name, row.flow_id}.should eq({"reflected_param", "query", "q", nil})
        store.@db.scalar("SELECT COUNT(*) FROM probe_planted_tokens").should eq(1)
      end
    end
  end
end

describe "Probe::Active.analyze planted markers" do
  it "hands the caller a sent plan's params, canaries included" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/search?q=hi")
      planted = [] of {String, Array(Param)}
      Gori::Probe::Active.analyze(detail, outbound: ungated_outbound, overrides: nil,
        backend: ProbeSimOrigin.new(->(_r : String) { {"200 OK", "", "ok"} }), disabled: only_reflected_param,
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
        backend: DeadBackend.new, disabled: only_reflected_param,
        on_plant: ->(_rule : String, _params : Array(Param)) { planted += 1; nil })
      planted.should eq(0)
    end
  end
end
