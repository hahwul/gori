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
