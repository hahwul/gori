require "../spec_helper"

private alias F = Gori::Fuzz

private def response(body : String, us : Int64 = 300_i64, headers : String = "") : Gori::Repeater::Result
  head = "HTTP/1.1 200 OK\r\n#{headers}Content-Length: #{body.bytesize}\r\n\r\n".to_slice
  Gori::Repeater::Result.new(head, body.to_slice, Gori::Proxy::Codec::Http1.parse_response_head(head), us)
end

private def job : F::Job
  F::Job.new(0_i64, ["x"], 0, "GET /?q=x HTTP/1.1\r\n\r\n".to_slice)
end

# Calibrates `m` on `samples` exactly as `Engine#calibrate_baseline` does.
private def calibrate(m : F::Matcher, samples : Array(Gori::Repeater::Result)) : F::Matcher
  m.baseline = samples.map_with_index { |r, i| m.sample(r, 6 + 5 * i) }
  m
end

private def ac(& : F::Matcher ->) : F::Matcher
  m = F::Matcher.new(auto_calibrate: true)
  yield m
  m
end

# A calibration sample may veto a row only when the sample itself passes the run's match
# dimensions: calibration measures status, length, words and lines, so a row that differs from
# every sample on a dimension the operator asked about (time, a header, a body regex, a gRPC
# status) is that difference, not noise.
describe "Fuzz::Matcher calibration veto" do
  it "with no matcher set, calibrates out exactly what it did before" do
    m = calibrate(ac { }, [response("user: guest"), response("user: guest")])
    m.build(job, response("user: guest")).matched?.should be_false
    m.build(job, response("user: guest, admin")).matched?.should be_true
  end

  it "a fast sample cannot veto a slow --mt row with the baseline's body" do
    m = calibrate(ac(&.match_time=(">=1000")), [response("ok"), response("ok")])
    m.build(job, response("ok", 1_500_000_i64)).matched?.should be_true
    m.build(job, response("ok")).matched?.should be_false
  end

  it "a uniformly slow target still calibrates out" do
    m = calibrate(ac(&.match_time=(">=1000")), [response("ok", 1_400_000_i64), response("ok", 1_600_000_i64)])
    m.build(job, response("ok", 1_500_000_i64)).matched?.should be_false
  end

  # {dimension, configure, a sample WITHOUT the signal, a sample WITH it, the row (has the signal)}
  [
    {"--mr", ->(m : F::Matcher) { m.match_regex = /user: admin/ }, response("user: guest"), response("user: admin"), response("user: admin")},
    {"--mh", ->(m : F::Matcher) { m.match_header = "x-debug: 1" }, response("ok"), response("ok", headers: "X-Debug: 1\r\n"), response("ok", headers: "X-Debug: 1\r\n")},
    {"--mg", ->(m : F::Matcher) { m.match_grpc = "7" }, response("ok", headers: "grpc-status: 0\r\n"), response("ok", headers: "grpc-status: 7\r\n"), response("ok", headers: "grpc-status: 7\r\n")},
  ].each do |(dim, configure, quiet, loud, row)|
    it "#{dim}: a sample without the signal cannot veto the row that has it; samples with it still do" do
      calibrate(ac { |m| configure.call(m) }, [quiet, quiet]).build(job, row).matched?.should be_true
      calibrate(ac { |m| configure.call(m) }, [loud, loud]).build(job, row).matched?.should be_false
    end
  end
end

private class SleepyBackend < F::Backend
  def origin : F::Origin
    F::Origin.new("http", "h", 80)
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    response("ok", String.new(bytes).includes?("sleep") ? 1_500_000_i64 : 300_i64)
  end
end

describe "Fuzz::Engine --ac with --mt" do
  it "reports the time-based hit calibration would otherwise call noise" do
    cfg = F::Config.new(concurrency: 1, auto_calibrate: true)
    gen = F::Generator.new(F::Template.parse("GET /?q=§a§ HTTP/1.1\r\nHost: h\r\n\r\n"),
      [F::PayloadSet.new(F::InlineList.new(["a", "sleep(1)", "b"]))], cfg)
    m = F::Matcher.new(auto_calibrate: true)
    m.match_time = ">=1000"
    engine = F::Engine.new(gen, m, SleepyBackend.new, cfg)
    engine.calibrate_baseline
    hits = [] of String
    engine.run { |ev| hits << ev.result.payloads.first if ev.is_a?(F::ResultEvent) && ev.result.matched? }
    hits.should eq(["sleep(1)"])
  end
end

private FILLER = "<html><body><h1>Search</h1><p>" + "lorem ipsum " * 40 + "</p>"

# Answers with `page` over the decoded `q`, so a test is the target's echo in one line.
private class EchoBackend < F::Backend
  def initialize(@headers : String = "", &@page : String -> String)
  end

  def origin : F::Origin
    F::Origin.new("http", "h", 80)
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    target = String.new(bytes).split(' ')[1]
    response(@page.call(URI::Params.parse(URI.parse("http://h#{target}").query || "")["q"]? || ""), headers: @headers)
  end
end

private def echo_run(payloads : Array(String), headers : String = "", &page : String -> String) : {Array(String), F::Progress}
  cfg = F::Config.new(concurrency: 1, auto_calibrate: true)
  template = F::Template.parse("GET /s?q=§x§ HTTP/1.1\r\nHost: h\r\n\r\n")
  gen = F::Generator.new(template, [F::PayloadSet.new(F::InlineList.new(payloads))], cfg,
    auto_encode: F::AutoEncode.build(template, [] of F::Processor, true))
  engine = F::Engine.new(gen, F::Matcher.new(auto_calibrate: true), EchoBackend.new(headers, &page), cfg)
  engine.calibrate_baseline
  hits = [] of String
  done = nil.as(F::Progress?)
  engine.run do |ev|
    hits << ev.result.payloads.first if ev.is_a?(F::ResultEvent) && ev.result.matched?
    done = ev.progress if ev.is_a?(F::DoneEvent)
  end
  {hits, done.not_nil!}
end

private def echo_hits(payloads : Array(String), &page : String -> String) : Array(String)
  echo_run(payloads, &page)[0]
end

private SWEEP = ["admin", "1 OR 1=1", "' OR '1'='1' -- -", "<img src=x onerror=alert(1)>",
                 "union select null,null", "A" * 72]

# A page that echoes the payload: the payload's own words and bytes are not an anomaly, however
# many times the page echoes it and however it escapes it.
describe "Fuzz::Matcher --ac over an echoed payload" do
  it "calibrates out a multi-word payload echoed once, twice, HTML- or JSON-escaped, or percent-encoded" do
    echo_hits(SWEEP) { |q| "#{FILLER}<p>You searched for #{HTML.escape(q)}</p></body></html>" }.should be_empty
    echo_hits(SWEEP) { |q| "#{FILLER}<input value=\"#{HTML.escape(q)}\"><p>No results for #{HTML.escape(q)}</p></body></html>" }.should be_empty
    echo_hits(SWEEP) { |q| {query: q, results: [] of String}.to_json }.should be_empty
    echo_hits(SWEEP) { |q| "#{FILLER}<a href='/next?q=#{URI.encode_path_segment(q)}'>next</a></body></html>" }.should be_empty
  end

  it "still reports a row that differs by a word outside the echo" do
    echo_hits(SWEEP) do |q|
      extra = q.includes?("OR") ? " <b>warning</b>" : ""
      "#{FILLER}<p>You searched for #{HTML.escape(q)}</p>#{extra}</body></html>"
    end.should eq(["1 OR 1=1", "' OR '1'='1' -- -"])
  end
end

# The echo `--ac` masks is the finding when it is unescaped markup.
describe "Fuzz::Matcher --ac over a payload echoed raw" do
  raw = ["<img src=x onerror=alert(1)>"]

  it "keeps the row whose markup came back unescaped, and counts what it dropped and kept" do
    {"", "Content-Type: text/html\r\n", "Content-Type: image/svg+xml\r\n"}.each do |headers|
      hits, p = echo_run(SWEEP, headers) { |q| "#{FILLER}<p>You searched for #{q}</p></body></html>" }
      hits.should eq(raw)
      {p.calibrated_out, p.raw_echoes, p.matched}.should eq({5_i64, 1_i64, 1_i64})
    end
  end

  it "drops the same echo where no browser renders it, and an escaped one" do
    {"application/json", "text/plain"}.each do |type|
      hits, p = echo_run(SWEEP, "Content-Type: #{type}\r\n") { |q| "#{FILLER}#{q}" }
      hits.should be_empty
      {p.calibrated_out, p.raw_echoes}.should eq({6_i64, 0_i64})
    end
    echo_hits(SWEEP) { |q| "#{FILLER}<p>#{HTML.escape(q)}</p>" }.should be_empty
  end

  it "does not keep every row for a payload the page holds anyway" do
    echo_hits(["\"", "<b>", "<html>", "\">"]) { |q| "#{FILLER}<b>Results</b> <i class=\"x\">#{HTML.escape(q)}</i>" }.should be_empty
  end

  it "keeps its sample pages only while the run needs them" do
    m = calibrate(ac { }, [response("<p>a</p>"), response("<p>b</p>")])
    m.baseline.compact_map(&.body).size.should eq(2)
    m.release_samples
    m.baseline.compact_map(&.body).should be_empty
    m.build(job, response("<p>a</p>")).matched?.should be_false
  end

  it "counts only the rows --ac itself took away" do
    m = calibrate(ac(&.filter_status=("200")), [response("same"), response("same")])
    m.build(job, response("same")).matched?.should be_false
    m.calibrated_out.should eq(0)
  end

  it "has a sentence only when calibration did something" do
    F.calibration_note(0_i64, 0_i64).should be_nil
    F.calibration_note(1_i64, 0_i64).should eq("auto-calibration dropped 1 row that looked like the target's own noise")
    F.calibration_note(9_i64, 2_i64).not_nil!.should end_with("and kept 2 that echo their payloads unescaped")
  end
end
