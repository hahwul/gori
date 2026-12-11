require "../spec_helper"
require "uri"

private alias F = Gori::Fuzz

# Answers by the decoded query, so a test reads the target's rule in one line.
private class QueryBackend < F::Backend
  def initialize(&@route : URI::Params -> Int32)
  end

  def origin : F::Origin
    F::Origin.new("http", "h", 80)
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    target = String.new(bytes).split(' ')[1]
    status = @route.call(URI::Params.parse(URI.parse("http://h#{target}").query || ""))
    body = status == 200 ? "welcome" : "rejected"
    head = "HTTP/1.1 #{status} X\r\nContent-Length: #{body.bytesize}\r\n\r\n".to_slice
    Gori::Repeater::Result.new(head, body.to_slice, Gori::Proxy::Codec::Http1.parse_response_head(head), 1_i64)
  end
end

# The rows `--ac` keeps when the sweep runs `payloads` through `processors`.
private def ac_hits(tpl : String, payloads : Array(String), processors : Array(F::Processor),
                    backend : F::Backend, mode = F::Mode::Sniper) : Array(String)
  cfg = F::Config.new(mode: mode, concurrency: 1, auto_calibrate: true)
  template = F::Template.parse(tpl)
  gen = F::Generator.new(template, [F::PayloadSet.new(F::InlineList.new(payloads), processors)], cfg,
    auto_encode: F::AutoEncode.build(template, processors, true))
  engine = F::Engine.new(gen, F::Matcher.new(auto_calibrate: true), backend, cfg)
  engine.calibrate_baseline
  hits = [] of String
  engine.run { |ev| hits << ev.result.payloads.join(",") if ev.is_a?(F::ResultEvent) && ev.result.matched? }
  hits
end

# A calibration sample reaches the target the way a payload does, so a target that only
# answers well-formed values answers the samples the way it answers the sweep.
describe "Fuzz::Generator#calibration_requests" do
  it "runs the nonce through --hash" do
    md5 = QueryBackend.new { |q| q["id"]?.try(&.matches?(/\A[0-9a-f]{32}\z/)) ? 404 : 400 }
    ac_hits("GET /o?id=§x§ HTTP/1.1\r\nHost: h\r\n\r\n", ["1", "2", "3"],
      [F::Hasher.new(:md5)] of F::Processor, md5).should be_empty
  end

  it "runs the nonce through --prefix and the default URL-encoding" do
    prefixed = QueryBackend.new { |q| q["q"]?.try(&.starts_with?("id: ")) ? 404 : 400 }
    ac_hits("GET /o?q=§x§ HTTP/1.1\r\nHost: h\r\n\r\n", ["1", "2", "3"],
      [F::Prefix.new("id: ")] of F::Processor, prefixed).should be_empty
  end

  it "runs the nonce through --encode" do
    hex = QueryBackend.new { |q| q["q"]?.try(&.matches?(/\A(?:[0-9a-f]{2})+\z/)) ? 404 : 400 }
    ac_hits("GET /o?q=§x§ HTTP/1.1\r\nHost: h\r\n\r\n", ["1", "2", "3"],
      [F::Encode.new(:hex)] of F::Processor, hex).should be_empty
  end
end

# A sample takes the shape the sweep sends: sniper fills one position and keeps the template's
# values in the rest, battering-ram puts one value everywhere.
describe "Fuzz::Generator#calibration_requests mode shape" do
  it "sniper: a position the server validates keeps its template value" do
    token = QueryBackend.new { |q| q["t"]? == "good" ? 200 : 403 }
    ac_hits("GET /s?q=§x§&t=§good§ HTTP/1.1\r\nHost: h\r\n\r\n", ["a", "b", "c"],
      [] of F::Processor, token).should be_empty
  end

  it "battering-ram: one nonce in every position" do
    confirm = QueryBackend.new { |q| q["a"]? == q["b"]? ? 200 : 400 }
    ac_hits("GET /s?a=§x§&b=§x§ HTTP/1.1\r\nHost: h\r\n\r\n", ["a", "b", "c"],
      [] of F::Processor, confirm, F::Mode::BatteringRam).should be_empty
  end
end

private def marked(n : Int32) : String
  "GET /s?#{(0...n).map { |i| "p#{i}=§v#{i}§" }.join('&')} HTTP/1.1\r\nHost: h\r\n\r\n"
end

private def generator(tpl : String, mode : F::Mode) : F::Generator
  F::Generator.new(F::Template.parse(tpl), [F::PayloadSet.new(F::InlineList.new(["a"]))],
    F::Config.new(mode: mode, auto_calibrate: true))
end

describe "Fuzz::Generator#calibration_size" do
  it "is one set for the run, or one per sniper position (fewer each past four)" do
    generator(marked(2), F::Mode::ClusterBomb).calibration_size.should eq(6)
    generator(marked(2), F::Mode::BatteringRam).calibration_size.should eq(6)
    generator(marked(1), F::Mode::Sniper).calibration_size.should eq(6)
    generator(marked(4), F::Mode::Sniper).calibration_size.should eq(24)
    generator(marked(5), F::Mode::Sniper).calibration_size.should eq(15)
  end

  it "sniper samples take turns: one position nonced, the rest at the template's value" do
    samples = generator(marked(2), F::Mode::Sniper).calibration_requests(4)
    samples.map(&.[0].position).should eq([0, 1, 0, 1])
    String.new(samples[0][0].bytes).should contain("&p1=v1 ")
    String.new(samples[1][0].bytes).should contain("?p0=v0&")
  end
end

describe "Fuzz::Engine sniper calibration" do
  it "sends every position's samples, trimmed to what --max-requests leaves" do
    sent = 0
    backend = QueryBackend.new { sent += 1; 200 }
    cfg = F::Config.new(mode: F::Mode::Sniper, concurrency: 1, auto_calibrate: true, max_requests: 9_i64)
    gen = F::Generator.new(F::Template.parse(marked(2)), [F::PayloadSet.new(F::InlineList.new(["a"]))], cfg)
    m = F::Matcher.new(auto_calibrate: true)
    F::Engine.new(gen, m, backend, cfg).calibrate_baseline
    sent.should eq(8) # 12 wanted, one send held back for the sweep
    m.baseline.map(&.position).tally.should eq({0 => 4, 1 => 4})
  end

  it "keeps a real 403 on one position although another position's samples were 403s" do
    # p1 is a token: any value but its own answers 403. A 403 on p0 is the anomaly.
    backend = QueryBackend.new { |q| q["p1"]? != "v1" || q["p0"]? == "deny" ? 403 : 200 }
    ac_hits(marked(2), ["a", "deny"], [] of F::Processor, backend).should eq(["deny,v1"])
  end
end
