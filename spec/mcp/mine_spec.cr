require "../spec_helper"
require "socket"

# An origin that holds every request `hold` before answering, so a mine is still sampling its
# baseline when its status is read.
private def holding_origin(hold : Time::Span) : Int32
  origin = TCPServer.new("127.0.0.1", 0)
  spawn do
    while accepted = origin.accept?
      spawn_with(accepted) do |conn|
        Gori::Proxy::Codec::Http1.read_head(conn)
        sleep hold
        conn << "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
        conn.flush
      rescue
      ensure
        conn.close rescue nil
      end
    end
  end
  origin.local_address.port
end

# An origin that answers its first `ok` requests and rate-limits every one after.
private def limiting_origin(ok : Int32) : Int32
  origin = TCPServer.new("127.0.0.1", 0)
  seen = 0
  spawn do
    while accepted = origin.accept?
      spawn_with(accepted) do |conn|
        Gori::Proxy::Codec::Http1.read_head(conn)
        seen += 1
        if seen > ok
          conn << "HTTP/1.1 429 Too Many\r\nRetry-After: 0\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        else
          conn << "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
        end
        conn.flush
      rescue
      ensure
        conn.close rescue nil
      end
    end
  end
  origin.local_address.port
end

describe "MCP mine_status" do
  # The job defaulted to `baseline_stable: true`, so a run that had sampled nothing yet (or
  # never would) claimed a stable baseline, which reads as "findings here are trustworthy".
  it "reports baseline_stable null until a baseline was sampled" do
    with_store do |store|
      port = holding_origin(3.seconds)
      tools = tools_for(store)
      started = tools.call("mine_start", JSON.parse({
        template: "GET /t HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\n\r\n",
        url: "http://127.0.0.1:#{port}", concurrency: 1, allow_unscoped: true,
      }.to_json))
      fail started.text if started.is_error
      job_id = JSON.parse(started.text)["job_id"].as_s
      st = JSON.parse(tools.call("mine_status", JSON.parse({job_id: job_id}.to_json)).text)
      st["status"].as_s.should eq("running")
      st["baseline_stable"].raw.should be_nil
      tools.call("stop_job", JSON.parse({job_id: job_id}.to_json))
      # A run still going claims nothing, so it carries no `note` either.
      st["note"]?.should be_nil
    end
  end

  # Every value the miner sends is a random canary, so a `debug=1` switch reads as absent —
  # and an agent given `found:0` concluded there were no hidden parameters.
  it "notes what a finished run that found nothing cannot see" do
    with_store do |store|
      port = holding_origin(0.seconds)
      tools = tools_for(store)
      started = tools.call("mine_start", JSON.parse({
        template: "GET /t HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\n\r\n",
        url: "http://127.0.0.1:#{port}", allow_unscoped: true,
      }.to_json))
      fail started.text if started.is_error
      job_id = JSON.parse(started.text)["job_id"].as_s
      st = JSON.parse(tools.call("mine_status", JSON.parse({job_id: job_id, wait_ms: 20_000}.to_json)).text)
      st["status"].as_s.should eq("done")
      st["found"].as_i.should eq(0)
      st["note"].as_s.should start_with(Gori::Miner.nothing_found_note(["1", "true", "@likely"]))
      st["note"].as_s.should contain(%(values: ["0","false"]))
      res = JSON.parse(tools.call("mine_results", JSON.parse({job_id: job_id}.to_json)).text)
      res["note"].should eq(st["note"])
    end
  end

  it "takes values as a list or a comma list, and [] or none for no extra pass" do
    with_store do |store|
      port = holding_origin(0.seconds)
      tools = tools_for(store)
      start = ->(values : JSON::Any?) do
        args = {
          "template" => JSON::Any.new("GET /t HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\n\r\n"),
          "url" => JSON::Any.new("http://127.0.0.1:#{port}"), "allow_unscoped" => JSON::Any.new(true),
        }
        args["values"] = values if values
        started = tools.call("mine_start", JSON::Any.new(args))
        started.is_error ? started.text : JSON.parse(started.text).tap do |reply|
          tools.call("mine_stop", JSON.parse({job_id: reply["job_id"]}.to_json))
        end
      end
      values = ->(given : String?) do
        start.call(given.try { |text| JSON.parse(text) }).as(JSON::Any)["values"]?.try(&.as_a.map(&.as_s))
      end
      values.call(nil).should eq(["1", "true", "@likely"])
      values.call(%(["@likely","admin"])).should eq(["@likely", "admin"])
      values.call(%([1, true])).should eq(["1", "true"])
      values.call(%("on, off")).should eq(["on", "off"])
      values.call(%([])).should be_nil
      values.call(%("none")).should be_nil
      start.call(JSON.parse(%({"a":1}))).as(String).should contain("values")
    end
  end

  # A limiter that trips after the baseline and the first bucket: the rest of the wordlist lost
  # its probes. That is neither a finding nor "nothing found".
  it "counts names a rate limit left untested, and drops the nothing-found note" do
    with_store do |store|
      port = limiting_origin(6) # 4 stability rounds + 1 control + 1 bucket
      tools = tools_for(store)
      started = tools.call("mine_start", JSON.parse({
        template: "GET /t HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\n\r\n",
        url: "http://127.0.0.1:#{port}", concurrency: 1, retries: 0, allow_unscoped: true,
      }.to_json))
      fail started.text if started.is_error
      job_id = JSON.parse(started.text)["job_id"].as_s
      # The run waits the limit out for about 19 seconds before it gives up.
      st = JSON.parse(tools.call("mine_status", JSON.parse({job_id: job_id, wait_ms: 30_000}.to_json)).text)
      st["status"].as_s.should eq("done")
      st["found"].as_i.should eq(0)
      st["names_untested"].as_i.should be > 0
      st["incomplete_reason"].as_s.should eq("probes_failed")
      st["note"]?.should be_nil
    end
  end
end
