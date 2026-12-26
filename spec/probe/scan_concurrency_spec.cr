require "../spec_helper"
require "../support/probe_harness"
require "socket"

# Several hosts are probed at once, one request at a time each. Loopback has two names that are two
# hosts to gori, `127.0.0.1` and `localhost`, so two is what these examples can overlap for real.

private HTML = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n"

# Answers after `delay` and keeps, per Host name, how many requests it held at the same time.
private class PacedOrigin
  getter lines = Hash(String, Array(String)).new { |h, k| h[k] = [] of String }
  getter peak = Hash(String, Int32).new(0)
  getter peak_total = 0
  @open = Hash(String, Int32).new(0)

  # On both loopback addresses: `localhost` is `::1` first, and Windows takes two seconds to
  # report a closed port, for every flow.
  def initialize(@delay : Time::Span)
    @servers = [TCPServer.new("127.0.0.1", 0)]
    begin
      @servers << TCPServer.new("::1", port)
    rescue Socket::Error # no IPv6 here
    end
    @servers.each { |server| listen(server) }
  end

  def port : Int32
    @servers.first.local_address.port
  end

  def close : Nil
    @servers.each { |server| server.close rescue nil }
  end

  private def listen(server : TCPServer) : Nil
    spawn do
      while conn = server.accept?
        serve(conn)
      end
    rescue
    end
  end

  private def serve(conn : TCPSocket) : Nil
    spawn do
      while line = conn.gets("\r\n", chomp: true)
        host = ""
        while (header = conn.gets("\r\n", chomp: true)) && !header.empty?
          name, _, value = header.partition(':')
          host = value.strip.rpartition(':')[0] if name.downcase == "host" && host.empty?
        end
        answer(conn, host, line)
      end
    rescue
    ensure
      conn.close rescue nil
    end
  end

  private def answer(conn : TCPSocket, host : String, line : String) : Nil
    @lines[host] << line
    @open[host] += 1
    @peak[host] = {@peak[host], @open[host]}.max
    @peak_total = {@peak_total, @open.values.sum}.max
    sleep @delay
    @open[host] -= 1
    body = line.includes?("/gone") ? "gone" : "ok"
    conn << "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: #{body.bytesize}\r\n\r\n" << body
    conn.flush
  end
end

private def with_origin(delay = 2.milliseconds, &)
  origin = PacedOrigin.new(delay)
  with_store { |store| yield origin, store }
ensure
  origin.try &.close
end

private def seed(store, port : Int32, host : String, target : String, body = "x",
                 type = "text/html") : Int64
  id = store.insert_flow(Gori::Store::CapturedRequest.new(created_at: 1_i64, scheme: "http", host: host,
    port: port, method: "GET", target: target, http_version: "HTTP/1.1",
    head: "GET #{target} HTTP/1.1\r\nHost: #{host}:#{port}\r\n\r\n".to_slice, source: Gori::FlowSource::Kind::Proxy))
  store.update_response(Gori::Store::CapturedResponse.new(flow_id: id, status: 200, head: HTML.sub("text/html", type).to_slice,
    body: body.to_slice, content_type: type, duration_us: 1_i64))
  id
end

private def scan(store, ids, hosts : Int32, **options)
  Gori::Probe::Scan.scan_flows(store, ids, **options, active: true, verify_upstream: false,
    allow_unscoped: true, concurrency: hosts)
end

private def paths(lines : Array(String)) : Array(String)
  lines.compact_map { |line| line.match(/ (\/(?:p|gone)\d)/).try(&.[1]) }.chunks(&.itself).map(&.[0])
end

# Takes a page that says "gone" for one that never came.
private class GoneBreaker < Gori::Probe::Active::Breaker
  def silent?(result : Gori::Repeater::Result, wait : Time::Span = @timeout) : Bool
    result.body.try { |body| String.new(body) } == "gone"
  end
end

describe "Probe::Scan over several hosts" do
  it "probes them at the same time, and each with one request at a time, in capture order" do
    with_origin do |origin, store|
      ids = (1..3).flat_map { |i| %w[127.0.0.1 localhost].map { |host| seed(store, origin.port, host, "/p#{i}?q=mug") } }
      scan(store, ids, 4)
      origin.peak_total.should eq(2)
      origin.peak.values.should eq([1, 1])
      origin.lines.each_value { |lines| paths(lines).should eq(%w[/p1 /p2 /p3]) }
    end
  end

  it "sends each host what a scan of one host at a time sends, and reports the same" do
    runs = [] of {Hash(String, Int32), Array(String)}
    [1, 4].each do |hosts|
      with_origin do |origin, store|
        ids = (1..3).flat_map { |i| %w[127.0.0.1 localhost].map { |host| seed(store, origin.port, host, "/p#{i}?q=mug", "mug") } }
        groups, _ = Gori::Probe::Scan.scan_all(store, ids, active: true, verify_upstream: false,
          allow_unscoped: true, concurrency: hosts)
        origin.peak_total.should eq(hosts == 1 ? 1 : 2)
        runs << {origin.lines.transform_values(&.size),
                 groups.map { |g| {g.code, g.host, g.hit_count, g.sample_flow_id, g.evidence}.inspect }}
      end
    end
    runs[0][0].keys.sort!.should eq(%w[127.0.0.1 localhost])
    runs[0][1].should_not be_empty
    runs[1].should eq(runs[0])
  end

  # The cap is a promise about which flows are covered; the faster host must not eat it.
  it "charges the active cap in capture order" do
    with_origin do |origin, store|
      ids = [{"127.0.0.1", 1}, {"127.0.0.1", 2}, {"localhost", 3}, {"localhost", 4}].map do |host, i|
        seed(store, origin.port, host, "/p#{i}?q=a")
      end
      budget = Gori::Probe::Scan::Budget.new(3)
      done = [] of Int32
      scan(store, ids, 4, active_budget: budget, progress: ->(i : Int32, _n : Int32) { done << i; nil })
      budget.exhausted?.should be_true
      paths(origin.lines["127.0.0.1"]).should eq(%w[/p1 /p2])
      paths(origin.lines["localhost"]).should eq(%w[/p3])
      done.should eq([0, 1, 2, 3]) # every flow counts once, probed or not
    end
  end

  # A host that is given up hands its units to the others, and asks for them again at the end.
  # Which flows that covers must not hang on how fast the others are.
  it "covers the same flows under a cap when a host stops answering" do
    # Three units go to the silent host before it is left alone, if the cap lets it get that far.
    { {4, 2}, {8, 5}, {12, 8} }.each do |cap, covered|
      runs = [] of {Array(String), Array(String), Bool, String}
      [1, 4].each do |hosts|
        with_origin(hosts.milliseconds) do |origin, store|
          ids = (1..8).flat_map do |i|
            [seed(store, origin.port, "127.0.0.1", "/gone#{i}?q=a"), seed(store, origin.port, "localhost", "/p#{i}?q=a")]
          end
          coverage = Gori::Probe::Active::Coverage.new
          budget = Gori::Probe::Scan::Budget.new(cap)
          done = 0
          scan(store, ids, hosts, active_budget: budget, coverage: coverage,
            breaker: GoneBreaker.new(Gori::Probe::Analyzer::ACTIVE_TIMEOUT), progress: ->(_i : Int32, _n : Int32) { done += 1; nil })
          done.should eq(ids.size)
          runs << {paths(origin.lines["localhost"]), paths(origin.lines["127.0.0.1"]), budget.exhausted?,
                   JSON.build { |j| coverage.to_json(j) }.gsub(":#{origin.port}", "")}
        end
      end
      runs[1].should eq(runs[0])
      runs[0][0].should eq((1..covered).map { |i| "/p#{i}" })
    end
  end

  # Both flows ask for the same things, so the second is passed over while the first one waits.
  it "probes a later capture of an endpoint when the queued one was deleted" do
    with_origin do |origin, store|
      ids = %w[/p1?q=a /p2?q=a /p2?q=a].map { |target| seed(store, origin.port, "localhost", target) }
      done = 0
      progress = ->(_i : Int32, _n : Int32) do
        store.delete_flow(ids[1]) if done.zero? # the repeat is the first to be done with
        done += 1
        nil
      end
      scan(store, ids, 4, progress: progress)
      paths(origin.lines["localhost"]).should eq(%w[/p1 /p2])
      done.should eq(3)
    end
  end

  it "asks for the source map of the next script when the first one carries its own" do
    with_origin do |origin, store|
      ids = {"/js/101.js" => "data:application/json;base64,eyJ2ZXJzaW9uIjozfQ==", "/js/202.js" => "202.js.map", "/js/303.js" => "303.js.map"}.map do |path, map|
        seed(store, origin.port, "localhost", path, "run()\n//# sourceMappingURL=#{map}", "text/javascript")
      end
      rules = Gori::Probe::Active::RULES.map(&.info.id)
      off = (rules - Gori::Probe::DEFAULT_DISABLED_RULES.to_a - ["sourcemap_active"]).to_set
      scan(store, ids, 4, rules: Gori::Probe::Scan::RuleConfig.new(off, [] of Gori::Probe::CustomRule))
      origin.lines["localhost"].should eq(["GET /js/202.js.map HTTP/1.1"])
    end
  end

  it "lets the workers finish and raises when the store fails under one of them" do
    with_origin do |origin, store|
      ids = %w[127.0.0.1 localhost].map { |host| seed(store, origin.port, host, "/p1?q=mug") }
      broken = false
      expect_raises(SQLite3::Exception) do
        # `stop` is polled by the workers too, once the reader is done with both flows.
        scan(store, ids, 4, stop: -> {
          if !broken && Fiber.current.name == "probe-scan-worker"
            broken = true
            store.@db.exec("ALTER TABLE flows RENAME TO flows_away")
          end
          false
        })
      end
      store.@db.exec("ALTER TABLE flows_away RENAME TO flows")
      broken.should be_true
    end
  end

  it "stops with what is on the wire" do
    with_origin do |origin, store|
      ids = (1..9).flat_map { |i| %w[127.0.0.1 localhost].map { |host| seed(store, origin.port, host, "/p#{i}?q=mug") } }
      done = 0
      scan(store, ids, 4, stop: -> { origin.lines.values.sum(&.size) > 0 }, progress: ->(_i : Int32, _n : Int32) { done += 1; nil })
      origin.lines.each_value { |lines| paths(lines).should eq(%w[/p1]) }
      done.should be < ids.size
    end
  end

  it "probes them at the same time in the live scanner too, as many as the setting says" do
    was = Gori::Settings.probe_concurrency
    { {4, 2}, {1, 1} }.each do |hosts, overlap|
      Gori::Settings.probe_concurrency = hosts
      with_origin do |origin, store|
        (1..2).each { |i| %w[127.0.0.1 localhost].each { |host| seed(store, origin.port, host, "/p#{i}?q=mug") } }
        scope = Gori::Scope.load(store)
        %w[127.0.0.1 localhost].each { |host| scope.add("include", "host", host) }
        live = Gori::Probe::Analyzer.new(store, scope, Channel(Gori::Store::FlowEvent).new(1), Gori::Probe::Mode::Active, false)
        live.start # an active mode starts with the recent flows
        deadline = Time.instant + 10.seconds
        until live.@active_queued_keys.empty? && origin.lines.size == 2 || Time.instant > deadline
          sleep 5.milliseconds
        end
        live.stop
        origin.peak_total.should eq(overlap)
        origin.peak.values.should eq([1, 1])
        origin.lines.each_value { |lines| paths(lines).sort.should eq(%w[/p1 /p2]) }
      end
    end
  ensure
    was.try { |hosts| Gori::Settings.probe_concurrency = hosts }
  end

  # A group leaves part of a request behind a front end that other hosts may share.
  it "sends nothing else while a pipeline group is out" do
    with_origin(20.milliseconds) do |origin, store|
      wire = Gori::Probe::Active::Wire.new
      one, other = %w[127.0.0.1 localhost].map do |host|
        detail = store.get_flow(seed(store, origin.port, host, "/p1")).not_nil!
        Gori::Probe::Active.sender(detail, ungated_outbound, false, 2.seconds, nil, wire)
      end
      done = Channel(Nil).new(2)
      spawn { one.send_pipeline(["GET /p1 HTTP/1.1\r\nHost: 127.0.0.1:1\r\n\r\n".to_slice] * 2); done.send(nil) }
      Fiber.yield
      spawn { other.send("GET /p2 HTTP/1.1\r\nHost: localhost:1\r\n\r\n".to_slice); done.send(nil) }
      2.times { done.receive }
      origin.lines.values.sum(&.size).should eq(3)
      origin.peak_total.should eq(1)
    ensure
      one.try &.close
      other.try &.close
    end
  end
end
