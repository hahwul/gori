require "../../spec_helper"
require "../../support/h3_origin"

# `--http3` on `gori run` (#825): the flag beside every `--http2`, one protocol choice per send,
# the seed rule (explicit beats the seed, in every direction), saved sessions that keep the
# choice, the race label, and the refusal of an HTTP/3 plan that cannot run.

module Gori::CLI::Run
  def self.http3_spec_repeater_plan_error(ex : Repeater::PlanError) : String
    repeater_plan_error("gori run repeater", ex)
  end

  def self.http3_spec_fuzz_plan_error(ex : Fuzz::PlanError) : String
    fuzz_plan_error(ex)
  end

  def self.http3_spec_mine_plan_error(ex : Miner::PlanError) : String
    mine_plan_error(ex)
  end

  def self.http3_spec_sequence_plan_error(ex : Sequencer::PlanError) : String
    sequence_plan_error(ex)
  end

  def self.http3_spec_discover_plan_error(ex : Discover::PlanError) : String
    discover_plan_error(ex)
  end
end

private H3_REFUSAL = "HTTP/3 needs https: QUIC is always encrypted, so http:// has no HTTP/3 form " \
                     "(send this request as HTTP/1.1 or HTTP/2)"

# Plan validation asks the build first (`H3Engine.plan_refusal`). A `-Dwithout_http3` binary
# never reaches the https sentence: the libraries are not linked, and that is what it says.
private H3_PLAN_REFUSAL = {% if flag?(:without_http3) %}
                            Gori::Proxy::Quic.unavailable_reason
                          {% else %}
                            H3_REFUSAL
                          {% end %}

# A throwaway project database, and `gori run <args> --db PATH` against it with STDOUT read back.
private def with_h3_db(&)
  path = File.tempname("gori-h3", ".db")
  Gori::Store.open(path).close
  begin
    yield path
  ensure
    delete_db_files(path)
  end
end

private def run_cli(args : Array(String)) : String
  stdout_captured { Gori::CLI::Run.dispatch(args) }
end

private def created_json(args : Array(String), db : String) : JSON::Any
  JSON.parse(run_cli(["repeater", "create"] + args + ["--db", db, "--format", "json"]))
end

private def insert_flow(db : String, version : String) : Int64
  store = Gori::Store.open(db)
  begin
    store.insert_flow(Gori::Store::CapturedRequest.new(
      created_at: 1_i64, scheme: "https", host: "acme.test", port: 443,
      method: "GET", target: "/v1", http_version: version,
      head: "GET /v1 HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice, source: Gori::FlowSource::Kind::Proxy))
  ensure
    store.close
  end
end

# A cleartext listener that counts every connection it is offered: the proof an HTTP/3 refusal
# sent nothing, not even an HTTP/1.1 fallback.
private def with_counting_listener(&)
  server = TCPServer.new("127.0.0.1", 0)
  accepted = Atomic(Int32).new(0)
  spawn do
    while client = server.accept?
      accepted.add(1)
      client.close
    end
  end
  begin
    yield server.local_address.port
    sleep 50.milliseconds
    accepted.get.should eq(0)
  ensure
    server.close
  end
end

private H3_REQUEST = "GET /h3 HTTP/1.1\r\nHost: localhost\r\n\r\n"

describe "gori run --http3 — the protocol choice" do
  it "makes a named protocol override the seed in every direction, and the seed decide otherwise" do
    t = ->(forced : Symbol?, h2 : Bool, h3 : Bool) { Gori::CLI::Run.transport(forced, h2, h3) }
    # No flag: the seed. A seed that somehow holds both reads as HTTP/3, never both.
    t.call(nil, false, false).should eq({false, false})
    t.call(nil, true, false).should eq({true, false})
    t.call(nil, false, true).should eq({false, true})
    t.call(nil, true, true).should eq({false, true})
    # A named protocol wins over every seed.
    [{false, false}, {true, false}, {false, true}].each do |(h2, h3)|
      t.call(:h1, h2, h3).should eq({false, false})
      t.call(:h2, h2, h3).should eq({true, false})
      t.call(:h3, h2, h3).should eq({false, true})
    end
  end

  it "labels a session H3 where it would say H2 or H1" do
    Gori::CLI::Run.protocol_label(false, false).should eq("H1")
    Gori::CLI::Run.protocol_label(true, false).should eq("H2")
    Gori::CLI::Run.protocol_label(false, true).should eq("H3")
    Gori::CLI::Run.protocol_label(true, true).should eq("H3")
  end

  # The refusal itself ends in `abort`, so it is pinned where it is decided: every `--http3` is
  # in the same `agree` group as the `--http2` beside it, and every command with `--http2` has one.
  it "puts --http3 in the same agree group as --http2 on every command that has one" do
    seen = 0
    Dir.glob("src/gori/cli/run/*.cr").each do |file|
      lines = File.read_lines(file)
      h2 = lines.select(&.includes?("p.on(\"--http2\""))
      h3 = lines.select(&.includes?("p.on(\"--http3\""))
      seen += h3.size
      h3.size.should eq(h2.size), "#{file}: #{h2.size} --http2 flag(s) but #{h3.size} --http3"
      h2.zip(h3).each do |(two, three)|
        group2 = two[/agree\((\S+), :h2, ([^)]+)\)/]?
        group2.should_not be_nil, "#{file}: --http2 is not an agree(…, :h2, …) choice: #{two.strip}"
        three.should contain(group2.not_nil!.sub(":h2", ":h3"))
      end
    end
    # send, fuzz, mine, sequence, discover, and repeater create/update/race/timing/<flow-id>.
    seen.should eq(10)
  end

  it "joins --http1 to the group wherever a command has it" do
    Dir.glob("src/gori/cli/run/*.cr").each do |file|
      File.read_lines(file).select { |l| l.includes?("p.on(\"--http1\"") || l.includes?("p.on(\"--no-http2\"") }.each do |line|
        line.should contain(":h1, PROTOCOL_FLAGS)")
      end
    end
    Gori::CLI::Run::PROTOCOL_FLAGS.should eq("--http1/--http2/--http3")
  end

  it "refuses a race or timing group that mixes protocols, naming --http3" do
    Gori::CLI::Run.group_protocol_mix([{false, false}, {false, true}])
      .should eq("the sessions mix HTTP/1.1 and HTTP/3 — pass --http1, --http2 or --http3 to force one")
    Gori::CLI::Run.group_protocol_mix([{false, true}, {true, false}, {false, false}])
      .should eq("the sessions mix HTTP/1.1, HTTP/2 and HTTP/3 — pass --http1, --http2 or --http3 to force one")
  end
end

describe "gori run repeater create/update/show/list --http3" do
  it "stores the choice and prints it back: JSON http3 beside an HTTP/2-only http2, [H3] in the listing" do
    with_h3_db do |db|
      created = created_json(["--http3", "--target", "https://acme.test", "--request-raw", H3_REQUEST], db)
      created["http3"].as_bool.should be_true
      created["http2"].as_bool.should be_false
      id = created["id"].as_i64

      shown = JSON.parse(run_cli(["repeater", "show", id.to_s, "--db", db, "--format", "json"]))
      shown["http3"].as_bool.should be_true
      shown["http2"].as_bool.should be_false
      run_cli(["repeater", "list", "--db", db]).should contain("[H3]")

      # `update` keeps it when no protocol is named, and a named one replaces it.
      run_cli(["repeater", "update", id.to_s, "--db", db, "--name", "renamed"])
      store = Gori::Store.open(db)
      store.get_repeater(id).not_nil!.http3?.should be_true
      store.close
      updated = JSON.parse(run_cli(["repeater", "update", id.to_s, "--db", db, "--http2", "--format", "json"]))
      updated["http2"].as_bool.should be_true
      updated["http3"].as_bool.should be_false
      updated = JSON.parse(run_cli(["repeater", "update", id.to_s, "--db", db, "--http3", "--format", "json"]))
      updated["http3"].as_bool.should be_true
      updated = JSON.parse(run_cli(["repeater", "update", id.to_s, "--db", db, "--http1", "--format", "json"]))
      updated["http2"].as_bool.should be_false
      updated["http3"].as_bool.should be_false
    end
  end

  it "seeds from an HTTP/3 capture, and a named protocol overrides it either way" do
    with_h3_db do |db|
      h3_flow = insert_flow(db, "HTTP/3")
      h2_flow = insert_flow(db, "HTTP/2")
      created_json(["--flow", h3_flow.to_s], db)["http3"].as_bool.should be_true
      via_h2 = created_json(["--flow", h3_flow.to_s, "--http2"], db)
      {via_h2["http2"].as_bool, via_h2["http3"].as_bool}.should eq({true, false})
      via_h1 = created_json(["--flow", h3_flow.to_s, "--http1"], db)
      {via_h1["http2"].as_bool, via_h1["http3"].as_bool}.should eq({false, false})
      up = created_json(["--flow", h2_flow.to_s, "--http3"], db)
      {up["http2"].as_bool, up["http3"].as_bool}.should eq({false, true})
    end
  end

  it "takes the protocol from curl's --http3 unless a flag names one" do
    with_h3_db do |db|
      curl = File.tempname("gori-h3-curl", ".sh")
      begin
        File.write(curl, "curl --http3 https://acme.test/v1")
        created_json(["--curl", curl], db)["http3"].as_bool.should be_true
        created_json(["--curl", curl, "--http1"], db)["http3"].as_bool.should be_false
      ensure
        File.delete?(curl)
      end
    end
  end
end

describe "gori run repeater race/timing transport label" do
  it "names an HTTP/3 race single-packet h3" do
    {% if flag?(:without_http3) %}
      expect_raises(Gori::Repeater::PlanError, Gori::Proxy::Quic.unavailable_reason) do
        Gori::Repeater::Plan.build(Gori::Repeater::PlanOptions.new(["GET / HTTP/1.1\r\nHost: h\r\n\r\n".to_slice],
          default_target: "https://127.0.0.1:1", http3: true), ungated_outbound)
      end
    {% else %}
      h3 = Gori::Repeater::Plan.build(Gori::Repeater::PlanOptions.new(["GET / HTTP/1.1\r\nHost: h\r\n\r\n".to_slice],
        default_target: "https://127.0.0.1:1", http3: true), ungated_outbound)
      Gori::CLI::Run.race_transport(h3).should eq("single-packet h3")
      JSON.parse(Gori::CLI::Run.race_json([1_i64], ["#1"], [] of Gori::Repeater::Result, h3))["transport"]
        .as_s.should eq("single-packet h3")
    {% end %}
    h2 = Gori::Repeater::Plan.build(Gori::Repeater::PlanOptions.new(["GET / HTTP/1.1\r\nHost: h\r\n\r\n".to_slice],
      default_target: "https://127.0.0.1:1", http2: true), ungated_outbound)
    h1 = Gori::Repeater::Plan.build(Gori::Repeater::PlanOptions.new(["GET / HTTP/1.1\r\nHost: h\r\n\r\n".to_slice],
      default_target: "https://127.0.0.1:1"), ungated_outbound)
    Gori::CLI::Run.race_transport(h2).should eq("single-packet h2")
    Gori::CLI::Run.race_transport(h1).should eq("last-byte-sync h1")
  end
end

# `Plan.build` refuses an HTTP/3 plan against `http://` before anything dials, and each command's
# wording prints that sentence — never "use http:// or https://", never "invalid --target".
describe "gori run --http3 against an http:// target" do
  it "repeater/send: prints the refusal and sends nothing" do
    with_counting_listener do |port|
      ex = expect_raises(Gori::Repeater::PlanError) do
        Gori::Repeater::Plan.build(Gori::Repeater::PlanOptions.new([H3_REQUEST.to_slice],
          default_target: "http://127.0.0.1:#{port}", http3: true), ungated_outbound)
      end
      ex.http3_refusal.should eq(H3_PLAN_REFUSAL)
      Gori::CLI::Run.http3_spec_repeater_plan_error(ex).should eq("gori run repeater: #{H3_PLAN_REFUSAL}")
    end
  end

  it "fuzz: prints the refusal and sends nothing" do
    with_counting_listener do |port|
      ex = expect_raises(Gori::Fuzz::PlanError) do
        Gori::Fuzz::Plan.build(Gori::Fuzz::PlanOptions.new("GET /?q=§x§ HTTP/1.1\r\nHost: h\r\n\r\n",
          default_target: "http://127.0.0.1:#{port}", http3: true), ungated_outbound)
      end
      Gori::CLI::Run.http3_spec_fuzz_plan_error(ex).should eq(H3_PLAN_REFUSAL)
    end
  end

  it "mine: prints the refusal and sends nothing" do
    with_counting_listener do |port|
      ex = expect_raises(Gori::Miner::PlanError) do
        Gori::Miner::Plan.build(Gori::Miner::PlanOptions.new("GET /?a=1 HTTP/1.1\r\nHost: h\r\n\r\n",
          default_target: "http://127.0.0.1:#{port}", http3: true), ungated_outbound)
      end
      Gori::CLI::Run.http3_spec_mine_plan_error(ex).should eq(H3_PLAN_REFUSAL)
    end
  end

  it "sequence: prints the refusal and sends nothing" do
    with_counting_listener do |port|
      ex = expect_raises(Gori::Sequencer::PlanError) do
        Gori::Sequencer::Plan.build(Gori::Sequencer::PlanOptions.new("GET / HTTP/1.1\r\nHost: h\r\n\r\n".to_slice,
          default_target: "http://127.0.0.1:#{port}", http3: true), ungated_outbound)
      end
      Gori::CLI::Run.http3_spec_sequence_plan_error(ex).should eq(H3_PLAN_REFUSAL)
    end
  end

  it "discover: prints the refusal, not 'invalid --target', and sends nothing" do
    with_counting_listener do |port|
      ex = expect_raises(Gori::Discover::PlanError) do
        Gori::Discover::Plan.build(Gori::Discover::PlanOptions.new("http://127.0.0.1:#{port}/", http3: true),
          ungated_outbound)
      end
      Gori::CLI::Run.http3_spec_discover_plan_error(ex).should eq(H3_PLAN_REFUSAL)
    end
  end
end

{% unless flag?(:without_http3) %}
  # The real thing: a session created with `--http3`, sent and raced through `gori run` against a
  # loopback HTTP/3 origin, and a one-shot `gori run send --http3` saved as a session.
  describe "gori run over a real HTTP/3 origin" do
    it "sends a saved --http3 session over QUIC" do
      H3Origin.open do |origin|
        origin.on { |request, stream| H3Origin.respond(stream, 200, {"x-path" => request.path}, "over h3") }
        with_h3_db do |db|
          id = created_json(["--http3", "--target", "https://127.0.0.1:#{origin.port}", "--sni", "localhost",
                             "--request-raw", H3_REQUEST], db)["id"].as_i64
          out = JSON.parse(run_cli(["repeater", "send", id.to_s, "--db", db, "-k", "--format", "json"]))
          out["status"].as_i.should eq(200)
          out["http_version"].as_s.should eq("HTTP/3")
          origin.requests.size.should eq(1)
          origin.requests.first.path.should eq("/h3")
        end
      end
    end

    it "races two --http3 sessions as a single-packet h3 race on one QUIC connection" do
      H3Origin.open do |origin|
        origin.on { |request, stream| H3Origin.respond(stream, 200, body: request.path) }
        with_h3_db do |db|
          ids = %w[/a /b].map do |path|
            created_json(["--http3", "--target", "https://127.0.0.1:#{origin.port}", "--sni", "localhost",
                          "--request-raw", "GET #{path} HTTP/1.1\r\nHost: localhost\r\n\r\n"], db)["id"].as_i64
          end
          out = JSON.parse(run_cli(["repeater", "race", ids[0].to_s, ids[1].to_s, "--db", db, "-k", "--format", "json"]))
          out["transport"].as_s.should eq("single-packet h3")
          out["responded"].as_i.should eq(2)
          origin.requests.map(&.path).sort!.should eq(["/a", "/b"])
          origin.connections.should eq(1)
        end
      end
    end

    it "sweeps a fuzz run over HTTP/3 and records the run as H3" do
      H3Origin.open do |origin|
        origin.on { |request, stream| H3Origin.respond(stream, 200, body: request.path) }
        with_h3_db do |db|
          req = File.tempname("gori-h3-fuzz", ".http")
          begin
            File.write(req, "GET /?q=§x§ HTTP/1.1\r\nHost: localhost\r\n\r\n")
            stdout_silenced do
              Gori::CLI::Run.dispatch(["fuzz", "save", "--request", req, "--target", "https://127.0.0.1:#{origin.port}",
                                       "--http3", "--sni", "localhost", "-k", "--payloads", "a,b", "--db", db])
            end
          ensure
            File.delete?(req)
          end
          origin.requests.map(&.path).sort!.should eq(["/?q=a", "/?q=b"])
          runs = JSON.parse(run_cli(["fuzz", "list", "--db", db, "--format", "json"])).as_a
          runs.size.should eq(1)
          runs.first["http3"].as_bool.should be_true
          runs.first["http2"].as_bool.should be_false
          run_cli(["fuzz", "list", "--db", db]).should contain("[H3]")
        end
      end
    end

    it "sends a one-shot `send --http3` and saves it as an HTTP/3 session" do
      H3Origin.open do |origin|
        origin.on { |_request, stream| H3Origin.respond(stream, 204) }
        with_h3_db do |db|
          out = JSON.parse(run_cli(["send", "https://127.0.0.1:#{origin.port}/one", "--http3", "--sni", "localhost",
                                    "-k", "--save-as-repeater", "--db", db, "--format", "json"]))
          out["status"].as_i.should eq(204)
          origin.requests.size.should eq(1)
          store = Gori::Store.open(db)
          begin
            rec = store.repeaters.last
            rec.http3?.should be_true
            rec.http2?.should be_false
          ensure
            store.close
          end
        end
      end
    end
  end
{% end %}
