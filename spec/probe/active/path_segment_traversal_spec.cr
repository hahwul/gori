require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/probe_sim_origin"

private JSON_TYPE = "Content-Type: application/json\r\n"
private ORDER     = {"200 OK", JSON_TYPE, %({"order":17,"total":30,"items":["lamp"]})}
private MISSING   = {"404 Not Found", JSON_TYPE, %({"error":"not found"})}

private def flow(store, target : String, status : Int32) : Gori::Store::FlowDetail
  probe_capture_flow(store, "HTTP/1.1 #{status} OK\r\n#{JSON_TYPE}\r\n", target: target, status: status,
    content_type: "application/json", body: ORDER[2])
end

private def run(target = "/api/orders/17", status = 200, opts = Gori::Probe::Active::Options::DEFAULT, &server : String -> {String, String, String}) : {Array(Gori::Probe::Detection), Array(String)}
  hits = [] of Gori::Probe::Detection
  origin = ProbeSimOrigin.new(->(req : String) { server.call(req.lines.first.split(' ')[1]) })
  with_store { |store| hits = probe_run_only("path_segment_traversal", flow(store, target, status), origin, opts) }
  {hits, origin.wire.map(&.lines.first.gsub(/gq[0-9a-f]{8}/, "X"))}
end

# What the route hands its handler, nil where another one answers.
private def id(target : String) : String?
  target.partition('?')[0].lchop?("/api/orders/").try { |rest| rest.includes?('/') ? nil : URI.decode(rest) }
end

# The internal service: `path` with its `..` resolved.
private def inner(path : String) : {String, String, String}
  Path.posix(path).normalize.to_s == "/internal/orders/17" ? ORDER : MISSING
end

describe Gori::Probe::Active::PathSegmentTraversal do
  it "flags an id that is pasted into a path of its own" do
    hits, sent = run { |target| id(target).try { |value| inner("/internal/orders/#{value}") } || MISSING }
    hits.map { |hit| {hit.code, hit.severity, hit.evidence, hit.leg} }
      .should eq([{"path_segment_traversal", Gori::Store::Severity::Medium, "path segment `17`: x%2F..%2F in front gets the same page", 1}])
    sent.map(&.split(' ')[1].sub(/__gori_cache_bust=[0-9a-f]+/, "bust")).should eq(["/api/orders/17", "/api/orders/X%2F..%2F17", "/api/orders/X%2Faa%2F17", "/api/X%2F..%2Forders/17",
                                                                                    "/api/orders/X%2F..%2F..%2F..%2F..%2Fapi%2Forders%2F17"] + ["/api/orders/X%2F..%2F17", "/api/orders/X%2Faa%2F17"] * 2 + ["/api/orders/17?bust"])
  end

  it "flags one that is decoded twice" do
    hits, sent = run { |target| id(target).try { |value| value.includes?('/') ? MISSING : inner("/internal/orders/#{URI.decode(value)}") } || MISSING }
    hits.map(&.evidence).should eq(["path segment `17`: x%252F..%252F in front gets the same page"])
    sent.size.should eq(11)
  end

  it "leaves a server that takes the id for what it is, after three requests" do
    hits, sent = run { |target| id(target) == "17" ? ORDER : MISSING }
    hits.should be_empty
    sent.size.should eq(3)
  end

  it "flags a route that hands on all that follows its name, to a folder of the same name too" do
    run { |target| target.lchop?("/api/orders/").try { |rest| inner("/internal/orders/#{URI.decode(rest)}") } || MISSING }[0].size.should eq(1)
    run("/files/2024/17") do |target|
      rest = target.partition('?')[0].lchop?("/files/") || next MISSING
      Path.posix("/srv/files/#{URI.decode(rest)}").normalize.to_s == "/srv/files/2024/17" ? ORDER : MISSING
    end[0].size.should eq(1)
  end

  it "leaves a server that resolves every path, behind a front end that routes by its start too" do
    resolves = ->(target : String) { Path.posix(URI.decode(target)).normalize.to_s == "/api/orders/17" ? ORDER : MISSING }
    run(&resolves)[0].should be_empty
    strict = ->(target : String) do
      depth = 0
      deep = URI.decode(target).split('/', remove_empty: true).all? { |segment| (depth += segment == ".." ? -1 : 1) >= 0 }
      deep ? resolves.call(target) : {"400 Bad Request", "Content-Type: text/html\r\n", "<h1>400 Bad Request</h1>"}
    end
    run { |target| target.starts_with?("/api/orders/") ? strict.call(target) : MISSING }[0].should be_empty
    {"/api/", "/api/orders/"}.each do |prefix|
      run { |target| target.starts_with?(prefix) ? resolves.call(target) : {"404 Not Found", "Content-Type: text/html\r\n", "<h1>No such site</h1>"} }[0].should be_empty
    end
  end

  it "flags one behind a front end or a service that refuses a path above the root" do
    above = ->(path : String) do
      depth = 0
      URI.decode(path).split('/', remove_empty: true).any? { |segment| (depth += segment == ".." ? -1 : 1) < 0 }
    end
    handler = ->(target : String) { id(target).try { |value| inner("/internal/orders/#{value}") } || MISSING }
    {"400 Bad Request", "502 Bad Gateway"}.each do |status|
      refusal = {status, "Content-Type: text/html\r\n", "<h1>#{status}</h1>"}
      hits, sent = run { |target| above.call(target) ? refusal : handler.call(target) }
      hits.size.should eq(1)
      sent.size.should eq(11)
      sent[5].should start_with("GET /api/orders/X%2F..%2F..%2F..%2Fapi%2Forders%2F17 ")
      run { |target| id(target).try { |value| above.call("/internal/orders/#{value}") } ? refusal : handler.call(target) }[0].size.should eq(1)
      # One that resolves the whole path is at the root then, and serves the page.
      run do |target|
        next MISSING unless target.starts_with?("/api/orders/")
        above.call(target) ? refusal : (Path.posix(URI.decode(target)).normalize.to_s == "/api/orders/17" ? ORDER : MISSING)
      end[0].should be_empty
    end
  end

  # Whatever the service refuses is a 502 in front of it, an id that it does not know as well.
  it "flags one behind an application that answers any failure of its service with a 5xx" do
    {"502 Bad Gateway", "503 Service Unavailable", "504 Gateway Timeout"}.each do |status|
      failed = {status, JSON_TYPE, %({"error":"upstream"})}
      served = ->(path : String) { path == "/internal/orders/17" ? ORDER : failed }
      hits, sent = run { |target| id(target).try { |value| served.call(Path.posix("/internal/orders/#{value}").normalize.to_s) } || MISSING }
      hits.size.should eq(1), status
      sent.size.should be <= 13
      run { |target| id(target).try { |value| served.call("/internal/orders/#{value}") } || MISSING }[0].should be_empty, status
    end
  end

  it "finds the id in the middle of a path the page prints decoded, or alone" do
    {"17", "1234"}.each do |order|
      {->(target : String) { URI.decode(target) }, ->(target : String) { target }, ->(target : String) { URI.decode(target.split('/')[3]) }}.each do |printed|
        hits, _ = run("/api/orders/#{order}/items") do |target|
          value = target.partition('?')[0].lchop?("/api/orders/").try(&.rchop?("/items")) || next MISSING
          next MISSING if value.includes?('/')
          found = Path.posix("/internal/orders/#{URI.decode(value)}/items").normalize.to_s == "/internal/orders/#{order}/items"
          found ? {ORDER[0], JSON_TYPE, {self: printed.call(target.partition('?')[0]), total: 30}.to_json} : MISSING
        end
        hits.size.should eq(1)
      end
      # What prints the value and looks nothing up serves the first control as well.
      run("/api/orders/#{order}") { |target| {ORDER[0], JSON_TYPE, {id: URI.decode(target.split('/').last)}.to_json} }[0].should be_empty
    end
  end

  it "leaves a handler that reads the end of the value, and a route that takes anything" do
    run { |target| id(target).try(&.rpartition('/')[2]) == "17" ? ORDER : MISSING }[0].should be_empty
    run { |target| id(target).try(&.[/\d+\z/]?) == "17" ? ORDER : MISSING }[0].should be_empty
    run { |_| ORDER }[0].should be_empty
  end

  it "leaves a page that comes and goes" do
    answers = 0
    run { |_| (answers += 1).even? ? ORDER : MISSING }[0].should be_empty
  end

  it "keeps the query, and compares pages without the paths they print" do
    {"17", "1234", "550e8400-e29b-41d4-a716-446655440000"}.each do |order|
      hits, sent = run("/api/orders/#{order}?fields=all") do |target|
        found = id(target).try { |value| Path.posix("/internal/orders/#{value}").normalize.to_s == "/internal/orders/#{order}" }
        found ? {ORDER[0], JSON_TYPE, %({"self":"#{target}","order":17})} : MISSING
      end
      hits.size.should eq(1)
      sent.all?(&.includes?("?fields=all")).should be_true
    end
  end

  it "asks about the id where an aggressive scan has a name behind it" do
    aggressive = Gori::Probe::Active::Options.new(aggressive: true)
    _, sent = run("/api/orders/17/items", opts: aggressive) { |_| MISSING }
    sent.should eq(["GET /api/orders/17/items HTTP/1.1"])
    _, sent = run("/api/orders/17/items", opts: aggressive) { |target| target.ends_with?("/orders/17/items") ? ORDER : MISSING }
    sent[1].should eq("GET /api/orders/X%2F..%2F17/items HTTP/1.1")
  end

  it "asks nothing without a name in front of the id" do
    echo = ->(_target : String) { ORDER }
    run("/17", &echo)[1].should be_empty
    run("/2024/17", &echo)[1].should be_empty
    run("/api/orders", &echo)[1].should be_empty
    run("/api/orders/17", 404, &echo)[1].should be_empty
  end
end
