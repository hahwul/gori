require "../spec_helper"
require "../support/probe_harness"
require "../support/probe_sim_origin"

private alias Planted = Gori::Probe::Planted
private alias Param = Gori::Probe::Active::Param

private def tokens(text : String) : Array(String)
  found = [] of String
  bytes = text.to_slice
  Planted.each_token(bytes) { |at, len| found << String.new(bytes[at, len]) }
  found
end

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
  describe ".each_token" do
    it "finds both ledger shapes in one pass, wherever they sit" do
      tokens(%(gq0a1b2c3d<p>x gori0123456789abcdef"'<> ggq00000000gq11111111))
        .should eq(%w[gq0a1b2c3d gori0123456789abcdef gq00000000 gq11111111])
    end

    it "refuses a near miss" do
      near = %w[gq0a1b2c3 gq0A1B2C3D gqzzzzzzzz gori0123456789abcde goriXXXX56789abcdef g q g]
      tokens(near.join(" ")).should be_empty
    end
  end

  it "recognises exactly what the two minters mint" do
    Planted.shaped?(Gori::Miner::Canary.fresh).should be_true
    Planted.shaped?(Planted.fresh).should be_true
    Planted.fresh.should match(/\Agori[0-9a-f]{16}\z/)
    Planted.shaped?("gq0a1b2c3d\"'<>").should be_false
    Planted.shaped?("").should be_false
  end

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
      planted[0][1].map { |p| {p.location, p.name, Planted.shaped?(p.canary)} }.should eq([{"query", "q", true}])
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
