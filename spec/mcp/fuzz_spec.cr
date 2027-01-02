require "../spec_helper"
require "../support/mcp_harness"
require "socket"
require "base64"
require "compress/gzip"

# The MCP fuzz tools run the engine in a background fiber, so they're driven here
# through a Tools instance directly (with sleeps that yield to the job fiber)
# against a local origin — the IO::Memory server harness never yields between
# scripted lines, so a polled async job can't progress there.

private def start_origin : Int32
  origin = TCPServer.new("127.0.0.1", 0)
  port = origin.local_address.port
  spawn do
    while conn = origin.accept?
      Gori::Proxy::Codec::Http1.read_head(conn)
      body = "ok"
      conn << "HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n" << body
      conn.flush
      conn.close
    end
  end
  port
end

# Raw {text, is_error} — error tools return a plain message, not JSON.
private def call_raw(tools, name, args : String) : {String, Bool}
  r = tools.call(name, JSON.parse(args))
  {r.text, r.is_error}
end

# Run one fuzz_start to completion and return the recorded request head of its first row —
# the wire bytes, which is the only place an encoding decision can be checked honestly.
private def fuzz_request_head(tools, args : String) : String
  job_id = call_json(tools, "fuzz_start", args)["job_id"].as_s
  done = false
  30.times do
    sleep 0.02.seconds
    break done = true unless call_json(tools, "fuzz_status", %({"job_id":#{job_id.to_json}}))["status"].as_s == "running"
  end
  fail "fuzz job #{job_id} did not finish" unless done
  fid = call_json(tools, "fuzz_results", %({"job_id":#{job_id.to_json}}))["results"][0]["flow_id"].as_i64
  call_json(tools, "get_flow", %({"id":#{fid}}))["request_head"].as_s
end

# Parsed JSON for a successful call (fails loudly if the tool errored).
private def call_json(tools, name, args : String) : JSON::Any
  text, err = call_raw(tools, name, args)
  fail "tool #{name} errored: #{text}" if err
  JSON.parse(text)
end

private def wait_fuzz_done(tools, job_id : String) : JSON::Any
  100.times do
    sleep 0.02.seconds
    status = call_json(tools, "fuzz_status", {job_id: job_id}.to_json)
    return status unless status["status"].as_s == "running"
  end
  fail "fuzz job #{job_id} did not finish"
end

private def mcp_fuzz_gzip(text : String) : Bytes
  io = IO::Memory.new
  Compress::Gzip::Writer.open(io) { |writer| writer.print(text) }
  io.to_slice
end

private def mcp_saved_body(head : String, body : Bytes, cap : Int32,
                           include_sensitive : Bool = false) : JSON::Any
  JSON.parse(JSON.build do |json|
    json.object do
      Gori::MCP::Serialize.emit_body(json, "body", "target", head.to_slice, body, false, cap,
        include_sensitive: include_sensitive)
    end
  end)["body"]
end

describe "MCP fuzz tools" do
  it "starts a job, polls to completion, returns matched results" do
    port = start_origin
    with_store do |store|
      tools = tools_for(store)
      args = {
        "template"       => "GET /?q=§x§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
        "url"            => "http://127.0.0.1:#{port}",
        "payloads"       => %([{"list":["a","b","c"]}]),
        "allow_unscoped" => true,
      }.to_json

      start = call_json(tools, "fuzz_start", args)
      job_id = start["job_id"].as_s
      start["total"].as_i.should eq(3)
      start["save_results"]?.should be_nil

      done = false
      30.times do
        sleep 0.02.seconds
        status = call_json(tools, "fuzz_status", %({"job_id":#{job_id.to_json}}))
        next if status["status"].as_s == "running"
        status["status"].as_s.should eq("done")
        status["sent"].as_i.should eq(3)
        status["matched"].as_i.should eq(3)
        done = true
        break
      end
      done.should be_true

      results = call_json(tools, "fuzz_results", %({"job_id":#{job_id.to_json}}))
      results["results"].as_a.size.should eq(3)
      results["results"][0]["status"].as_i.should eq(200)
      results["job_complete"].as_bool.should be_true
    end
  end

  it "stops on stop_on and reports condition_met with a stop_reason" do
    port = start_origin
    with_store do |store|
      tools = tools_for(store)
      start = call_json(tools, "fuzz_start", {
        "template"       => "GET /?q=§x§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
        "url"            => "http://127.0.0.1:#{port}",
        "payloads"       => %([{"list":["a","b","c","d","e"]}]),
        "match"          => %({"status":"200"}),
        "stop_on"        => %({"after_matches":1}),
        "allow_unscoped" => true,
      }.to_json)
      status = wait_fuzz_done(tools, start["job_id"].as_s)
      status["status"].as_s.should eq("condition_met")
      status["stop_reason"]?.should_not be_nil
      status["incomplete_reason"].as_s.should eq("condition_met")
      status["matched"].as_i.should be >= 1
    end
  end

  it "rejects invalid stop_on configurations" do
    with_store do |store|
      tools = tools_for(store)
      base = {
        "template"       => "GET /?q=§x§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
        "url"            => "http://127.0.0.1:80",
        "payloads"       => %([{"list":["a"]}]),
        "allow_unscoped" => true,
      }

      # Empty stop_on names no condition
      res, err = call_raw(tools, "fuzz_start", base.merge({"stop_on" => %({})}).to_json)
      err.should be_true
      res.should contain("names no condition")

      # Unknown key in stop_on
      res, err = call_raw(tools, "fuzz_start", base.merge({"stop_on" => %({"body":"err"})}).to_json)
      err.should be_true
      res.should contain("unknown stop_on key")

      # Unknown key in stop_on.match
      res, err = call_raw(tools, "fuzz_start", base.merge({"stop_on" => %({"match":{"body":"err"}})}).to_json)
      err.should be_true
      res.should contain("unknown stop_on.match key")

      # Empty match in stop_on
      res, err = call_raw(tools, "fuzz_start", base.merge({"stop_on" => %({"match":{}})}).to_json)
      err.should be_true
      res.should contain("'stop_on.match' names no condition")

      # Blank regex in stop_on
      res, err = call_raw(tools, "fuzz_start", base.merge({"stop_on" => %({"match":{"regex":""}})}).to_json)
      err.should be_true
      res.should contain("cannot be empty")

      # Unknown key in the run's own match is refused too, not silently dropped
      res, err = call_raw(tools, "fuzz_start", base.merge({"match" => %({"body":"err"})}).to_json)
      err.should be_true
      res.should contain("unknown match key")

      # after_matches <= 0
      res, err = call_raw(tools, "fuzz_start", base.merge({"stop_on" => %({"after_matches":0})}).to_json)
      err.should be_true
      res.should contain("expected a positive integer")

      res, err = call_raw(tools, "fuzz_start", base.merge({"stop_on" => %({"after_matches":-5})}).to_json)
      err.should be_true
      res.should contain("expected a positive integer")
    end
  end

  it "rejects keep: interesting without save_results" do
    with_store do |store|
      tools = tools_for(store)
      args = {
        "template"       => "GET /?q=§x§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
        "url"            => "http://127.0.0.1:80",
        "payloads"       => %([{"list":["a"]}]),
        "keep"           => "interesting",
        "allow_unscoped" => true,
      }.to_json
      res, err = call_raw(tools, "fuzz_start", args)
      err.should be_true
      res.should contain("'keep' applies to the save_results archive")
    end
  end

  it "stores and flags the unmatched row that triggered stop_on in fuzz_results" do
    port = start_origin
    with_store do |store|
      tools = tools_for(store)
      start = call_json(tools, "fuzz_start", {
        "template"       => "GET /?q=§x§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
        "url"            => "http://127.0.0.1:#{port}",
        "payloads"       => %([{"list":["a","b","c"]}]),
        "match"          => %({"status":"500"}),
        "stop_on"        => %({"match":{"status":"200"}}),
        "allow_unscoped" => true,
      }.to_json)
      job_id = start["job_id"].as_s
      status = wait_fuzz_done(tools, job_id)
      status["status"].as_s.should eq("condition_met")
      status["stop_reason"]?.should_not be_nil

      results = call_json(tools, "fuzz_results", {job_id: job_id}.to_json)
      rows = results["results"].as_a
      rows.size.should be >= 1
      row = rows.first
      row["matched"].as_bool.should be_false
      row["stop_hit"].as_bool.should be_true
    end
  end

  it "keep: interesting stores no archive rows for a run that matched nothing, but keeps whole-run counts" do
    port = start_origin
    with_store do |store|
      tools = tools_for(store)
      start = call_json(tools, "fuzz_start", {
        "template"       => "GET /?q=§x§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
        "url"            => "http://127.0.0.1:#{port}",
        "payloads"       => %([{"list":["a","b","c"]}]),
        "match"          => %({"status":"500"}), # the origin answers 200, so nothing matches
        "save_results"   => true,
        "keep"           => "interesting",
        "allow_unscoped" => true,
      }.to_json)
      job_id = start["job_id"].as_s
      status = wait_fuzz_done(tools, job_id)
      status["status"].as_s.should eq("done")
      status["sent"].as_i.should eq(3) # every request was still sent…
      run_id = status["run_id"].as_i64
      run = call_json(tools, "get_fuzz_run", {run_id: run_id}.to_json)["run"]
      run["keep"].as_s.should eq("interesting")
      run["filtered"].as_bool.should be_true
      run["sent"].as_i.should eq(3)           # …the run's own count stays whole-run…
      run["stored_results"].as_i.should eq(0) # …while the archive kept none of the 3 uninteresting rows
    end
  end

  it "names the stop row live and on the saved run, for both stop_on shapes (#1270)" do
    port = start_origin
    with_store do |store|
      tools = tools_for(store)
      base = {
        "template"       => "GET /?q=§x§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
        "url"            => "http://127.0.0.1:#{port}",
        "payloads"       => %([{"list":["a","b","c","d","e"]}]),
        "concurrency"    => 1,
        "save_results"   => true,
        "allow_unscoped" => true,
      }

      # after_matches: the 2nd match trips it — a plain matched row that carries no stop_hit.
      start = call_json(tools, "fuzz_start", base.merge({
        "match" => %({"status":"200"}), "stop_on" => %({"after_matches":2}),
      }).to_json)
      status = wait_fuzz_done(tools, start["job_id"].as_s)
      status["status"].as_s.should eq("condition_met")
      status["stop_index"].as_i64.should eq(1_i64)
      run_id = status["run_id"].as_i64

      # A reader with no live job — the reopen — still names it, in the listing and the run.
      reader = Gori::MCP::Tools.new(store, allow_actions: false, verify_upstream: false)
      listed = call_json(reader, "list_fuzz_runs", %({"limit":10}))
      listed["runs"].as_a.find! { |r| r["id"].as_i64 == run_id }["stop_index"].as_i64.should eq(1_i64)
      page = call_json(reader, "get_fuzz_run", {run_id: run_id}.to_json)
      page["run"]["stop_index"].as_i64.should eq(1_i64)
      row = call_json(reader, "get_fuzz_run", {run_id: run_id, result_index: 1}.to_json)
      row["result"]["matched"].as_bool.should be_true
      row["run"]["stop_index"].as_i64.should eq(1_i64)

      # The separate condition under keep: interesting: the stop row is UNMATCHED, kept only
      # because it is the stop row, and it is the one the saved run points at.
      start = call_json(tools, "fuzz_start", base.merge({
        "match" => %({"status":"500"}), "stop_on" => %({"match":{"status":"200"}}),
        "keep" => "interesting",
      }).to_json)
      status = wait_fuzz_done(tools, start["job_id"].as_s)
      status["status"].as_s.should eq("condition_met")
      status["stop_index"].as_i64.should eq(0_i64)
      page = call_json(reader, "get_fuzz_run", {run_id: status["run_id"].as_i64}.to_json)
      page["run"]["stop_index"].as_i64.should eq(0_i64)
      page["results"].as_a.map(&.["index"].as_i64).should eq([0_i64])

      # A run that did not end on its condition has none: absent live, null saved.
      start = call_json(tools, "fuzz_start", base.merge({"match" => %({"status":"200"})}).to_json)
      status = wait_fuzz_done(tools, start["job_id"].as_s)
      status["status"].as_s.should eq("done")
      status["stop_index"]?.should be_nil
      page = call_json(reader, "get_fuzz_run", {run_id: status["run_id"].as_i64}.to_json)
      page["run"]["stop_index"].raw.should be_nil
    end
  end

  it "permanently saves every row independently of the bounded selective live cache" do
    port = start_origin
    with_store do |store|
      tools = tools_for(store)
      start = call_json(tools, "fuzz_start", {
        "template"       => "GET /?q=§x§ HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer secret\r\n\r\n",
        "url"            => "http://127.0.0.1:#{port}",
        "payloads"       => [{"list" => ["a", "b"]}],
        "match"          => {"status" => "500"}, # both clean 200 rows are absent from the live cache
        "save_results"   => true,
        "allow_unscoped" => true,
      }.to_json)
      job_id = start["job_id"].as_s
      run_id = start["run_id"].as_i64
      start["save_results"].as_bool.should be_true
      start["save_status"].as_s.should eq("running")

      status = wait_fuzz_done(tools, job_id)
      status["status"].as_s.should eq("done")
      status["save_status"].as_s.should eq("done")
      status["saved_results"].as_i.should eq(2)
      call_json(tools, "fuzz_results", {job_id: job_id}.to_json)["results"].as_a.should be_empty

      # A fresh Tools instance has no live job, but the permanent run remains project data.
      reader = Gori::MCP::Tools.new(store, allow_actions: false, verify_upstream: false)
      listed = call_json(reader, "list_fuzz_runs", %({"limit":10}))
      listed["runs"][0]["id"].as_i64.should eq(run_id)
      listed["runs"][0]["stored_results"].as_i.should eq(2)
      _, delete_disabled = call_raw(reader, "delete_fuzz_run", {run_id: run_id}.to_json)
      delete_disabled.should be_true

      page = call_json(reader, "get_fuzz_run", {run_id: run_id}.to_json)
      page["results"].as_a.size.should eq(2)
      page["results"][0]["matched"].as_bool.should be_false
      page["run"]["surface"].as_s.should eq("mcp")
      page["run"]["source_ref"].as_s.should eq(job_id)
      page["run"]["match_rules"].as_bool.should be_true

      redacted = call_json(reader, "get_fuzz_run", {
        run_id: run_id, result_index: 0, include_content: true,
      }.to_json)
      redacted["result"]["request"]["head"].as_s.should contain("Authorization: [REDACTED]")
      redacted["result"]["request"]["raw_redacted"].as_bool.should be_true
      redacted["result"]["response_body"]["text"].as_s.should eq("ok")

      exact = call_json(reader, "get_fuzz_run", {
        run_id: run_id, result_index: 0, include_content: true,
        include_sensitive: true, max_body_bytes: 4096,
      }.to_json)
      raw = Base64.decode_string(exact["result"]["request"]["raw_base64"].as_s)
      raw.should contain("Authorization: Bearer secret")
      Base64.decode_string(exact["result"]["response_body_raw_base64"].as_s).should eq("ok")
    end
  end

  it "pages saved metrics without BLOBs and caps content pages at 25 full rows" do
    with_store do |store|
      run_id = store.insert_fuzz_run(nil, "http://saved.test", "sniper", 30_i64,
        surface: "mcp")
      rows = (0...30).map do |i|
        Gori::Store::FuzzResultWrite.new(i.to_i64, %(["p#{i}"]), 0, 200, 2_i64,
          1, 1, 1_i64, nil, true, false, nil,
          "GET /#{i} HTTP/1.1\r\nHost: saved.test\r\n\r\n".to_slice,
          "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n".to_slice, "ok".to_slice)
      end
      store.insert_fuzz_results(run_id, rows).should be_true
      store.finish_fuzz_run(run_id, 30_i64, 30_i64, 0_i64, "done").should be_true

      # The exact projection contract the default MCP page consumes.
      summaries = store.fuzz_result_summaries(run_id, 30)
      summaries.size.should eq(30)
      summaries.all? { |row| row.request.nil? && row.response_head.nil? &&
        row.response_body.nil? && row.wire.nil? }.should be_true

      tools = Gori::MCP::Tools.new(store, allow_actions: false, verify_upstream: false)
      metrics = call_json(tools, "get_fuzz_run", {run_id: run_id, limit: 30}.to_json)
      metrics["results"].as_a.size.should eq(30)
      metrics["results"][0]["request"]?.should be_nil
      metrics["run"]["snapshot_version"].as_i.should eq(1)
      metrics["run"]["legacy"].as_bool.should be_false
      legacy = Gori::Store::FuzzRunRecord.new(99_i64, nil, 1_i64, nil,
        "http://legacy.test", "sniper", nil, 0_i64, 0_i64, 0_i64, "done")
      legacy_json = JSON.parse(JSON.build do |json|
        Gori::MCP::Serialize.saved_fuzz_run(json, legacy, 0_i64)
      end)
      legacy_json["snapshot_version"].as_i.should eq(0)
      legacy_json["legacy"].as_bool.should be_true

      content = call_json(tools, "get_fuzz_run",
        {run_id: run_id, limit: 1000, include_content: true}.to_json)
      content["results"].as_a.size.should eq(25)
      content["returned"].as_i.should eq(25)
      content["has_more"].as_bool.should be_true
      content["results"][0]["request"]["head"].as_s.should contain("GET /0")
    end
  end

  it "bounds indexed content at SQLite and preserves empty BLOBs" do
    with_store do |store|
      run_id = store.insert_fuzz_run(nil, "http://bounded.test", "sniper", 2_i64,
        surface: "mcp")
      request = "GET / HTTP/1.1\r\nX-Large: #{"r" * 200_000}\r\n\r\nbody"
      response_head = "HTTP/1.1 200 OK\r\nX-Large: #{"h" * 200_000}\r\n\r\n"
      row = Gori::Store::FuzzResultWrite.new(0_i64, %(["p"]), 0, 200, 0_i64,
        0, 0, 1_i64, nil, true, false, nil, request.to_slice,
        response_head.to_slice, Bytes.empty, wire: request.to_slice)
      large_body = Bytes.new(Gori::MCP::Serialize::SAVED_SOURCE_BYTES * 2, 0x62_u8)
      large = Gori::Store::FuzzResultWrite.new(1_i64, %(["large"]), 0, 200,
        large_body.size.to_i64, 1, 1, 1_i64, nil, false, false, nil,
        "GET /large HTTP/1.1\r\n\r\n".to_slice, response_head.to_slice, large_body)
      store.insert_fuzz_results(run_id, [row, large]).should be_true
      store.finish_fuzz_run(run_id, 2_i64, 1_i64, 0_i64, "done").should be_true

      summary = store.get_fuzz_result_summary(run_id, 0_i64).not_nil!
      summary.request.should be_nil
      summary.response_head.should be_nil
      summary.response_body.should be_nil
      summary.wire.should be_nil

      preview = store.get_fuzz_result_preview(run_id, 0_i64, 65, 33, 65, 65).not_nil!
      preview.row.request.not_nil!.size.should eq(65)
      preview.request_size.should eq(request.bytesize.to_i64)
      preview.request_truncated?.should be_true
      preview.response_head_size.should eq(response_head.bytesize.to_i64)
      preview.response_body_size.should eq(0_i64)
      preview.row.response_body.not_nil!.should be_empty
      large_preview = store.get_fuzz_result_preview(run_id, 1_i64, 65, 33, 65, 65).not_nil!
      large_preview.row.response_body.not_nil!.size.should eq(65)
      large_preview.response_body_size.should eq(large_body.size.to_i64)
      large_preview.response_body_truncated?.should be_true

      tools = Gori::MCP::Tools.new(store, allow_actions: false, verify_upstream: false)
      metrics = call_json(tools, "get_fuzz_run", {
        run_id: run_id, result_index: 0,
      }.to_json)["result"]
      metrics["request"]?.should be_nil

      content = call_json(tools, "get_fuzz_run", {
        run_id: run_id, result_index: 0, include_content: true,
        max_head_bytes: 32, max_body_bytes: 16,
      }.to_json)["result"]
      content["request"]["head_truncated"].as_bool.should be_true
      content["request"]["size"].as_i64.should eq(request.bytesize.to_i64)
      content["response_head_truncated"].as_bool.should be_true
      content["response_head_size"].as_i64.should eq(response_head.bytesize.to_i64)
      empty = content["response_body"]
      empty["source_size"].as_i.should eq(0)
      empty["text"].as_s.should eq("")
      empty["truncated"].as_bool.should be_false
    end
  end

  # `max_head_bytes` is the caller's, so a tag of what it kept would be a tag of a prefix they chose.
  it "gives no tag to a credential max_head_bytes cut" do
    with_store do |store|
      Gori::Redact.salt = "spec-salt"
      run_id = store.insert_fuzz_run(nil, "http://cut.test", "sniper", 1_i64)
      request = "GET / HTTP/1.1\r\nAuthorization: Bearer secret-token\r\n\r\n"
      head = "HTTP/1.1 200 OK\r\nSet-Cookie: sid=secret-token\r\n\r\n"
      row = Gori::Store::FuzzResultWrite.new(0_i64, %(["p"]), 0, 200, 0_i64,
        0, 0, 1_i64, nil, true, false, nil, request.to_slice,
        head.to_slice, Bytes.empty, wire: request.to_slice)
      store.insert_fuzz_results(run_id, [row]).should be_true
      store.finish_fuzz_run(run_id, 1_i64, 1_i64, 0_i64, "done").should be_true
      tools = Gori::MCP::Tools.new(store, allow_actions: false, verify_upstream: false)
      read = ->(cap : Int32) do
        got = call_json(tools, "get_fuzz_run", {run_id: run_id, result_index: 0, include_content: true, max_head_bytes: cap}.to_json)["result"]
        {got["request"]["head"].as_s, got["wire"]["head"].as_s, got["response_head"].as_s}
      end
      cut = read.call(42)
      cut[0].should eq("GET / HTTP/1.1\r\nAuthorization: [REDACTED]")
      cut[1].should eq(cut[0])
      cut[2].should eq("HTTP/1.1 200 OK\r\nSet-Cookie: [REDACTED]")
      whole = read.call(4096)
      whole[0].should contain("Authorization: #{Gori::Redact.mask("Bearer secret-token")}\r\n")
      whole[2].should contain("Set-Cookie: sid=#{Gori::Redact.mask("secret-token")}\r\n")
    end
  end

  it "redacts a sensitive first line in malformed saved heads" do
    with_store do |store|
      run_id = store.insert_fuzz_run(nil, "http://malformed.test", "sniper", 1_i64)
      request = "Authorization: first-secret\r\n folded-request-secret\r\n\r\nbody"
      wire = "Cookie: wire-secret\n folded-wire-secret\n\nbody"
      response_head = "Set-Cookie: response-secret\r folded-response-secret\r\r"
      row = Gori::Store::FuzzResultWrite.new(0_i64, %(["p"]), 0, 200, 0_i64,
        0, 0, 1_i64, nil, true, false, nil, request.to_slice,
        response_head.to_slice, Bytes.empty, wire: wire.to_slice)
      store.insert_fuzz_results(run_id, [row]).should be_true
      store.finish_fuzz_run(run_id, 1_i64, 1_i64, 0_i64, "done").should be_true

      tools = Gori::MCP::Tools.new(store, allow_actions: false, verify_upstream: false)
      result = call_json(tools, "get_fuzz_run", {
        run_id: run_id, result_index: 0, include_content: true,
      }.to_json)["result"]
      result["request"]["head"].as_s.should eq("Authorization: [REDACTED]\r\n [REDACTED]\r\n\r\n")
      result["wire"]["head"].as_s.should eq("Cookie: [REDACTED]\n [REDACTED]\n\n")
      result["response_head"].as_s.should eq("Set-Cookie: [REDACTED]\r [REDACTED]\r\r")
    end
  end

  it "redacts CR-only and obs-fold credentials in every saved head plus trailers" do
    with_store do |store|
      run_id = store.insert_fuzz_run(nil, "http://saved.test", "sniper", 1_i64)
      request = "GET / HTTP/1.1\rHost: saved.test\rAuthorization:\r Bearer request-secret\r\rbody"
      wire = "GET / HTTP/1.1\nHost: saved.test\nCookie:\n sid=wire-secret\n\nbody"
      response_head = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nSet-Cookie:\r\n sid=head-secret\r\n\r\n"
      response_body = "2\r\nok\r\n0\r\nAuthorization: trailer-secret\r\n\r\n"
      row = Gori::Store::FuzzResultWrite.new(0_i64, %(["p"]), 0, 200, 2_i64,
        1, 1, 1_i64, nil, true, false, nil, request.to_slice, response_head.to_slice,
        response_body.to_slice, wire: wire.to_slice)
      store.insert_fuzz_results(run_id, [row]).should be_true
      store.finish_fuzz_run(run_id, 1_i64, 1_i64, 0_i64, "done").should be_true

      tools = Gori::MCP::Tools.new(store, allow_actions: false, verify_upstream: false)
      redacted = call_json(tools, "get_fuzz_run",
        {run_id: run_id, result_index: 0, include_content: true}.to_json)["result"]
      redacted["request"]["head"].as_s.should_not contain("request-secret")
      redacted["request"]["head"].as_s.should contain("Authorization: [REDACTED]\r [REDACTED]\r")
      redacted["request"]["raw_base64"]?.should be_nil
      redacted["wire"]["head"].as_s.should_not contain("wire-secret")
      redacted["wire"]["raw_base64"]?.should be_nil
      redacted["response_head"].as_s.should_not contain("head-secret")
      trailers = redacted["response_body"]["trailers"].as_a
      trailers[0]["value"].as_s.should eq("[REDACTED]")
      trailers[0]["value_base64"]?.should be_nil

      exact = call_json(tools, "get_fuzz_run", {run_id: run_id, result_index: 0,
                                                include_content: true, include_sensitive: true}.to_json)["result"]
      exact["request"]["head"].as_s.should contain("request-secret")
      exact["wire"]["head"].as_s.should contain("wire-secret")
      exact["response_head"].as_s.should contain("head-secret")
      exact["response_body"]["trailers"][0]["value"].as_s.should eq("trailer-secret")
      exact["request"]["raw_base64"]?.should_not be_nil
    end
  end

  it "bounds compressed and chunked saved previews before String/base64 work" do
    gzip = mcp_saved_body("HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\n\r\n",
      mcp_fuzz_gzip("A" * 200_000), 32)
    gzip["text"].as_s.bytesize.should eq(32)
    gzip["truncated"].as_bool.should be_true
    gzip["decode_truncated"].as_bool.should be_true

    chunk = "#{200_000.to_s(16)}\r\n#{"B" * 200_000}\r\n0\r\n" \
            "Cookie: should-not-be-scanned-after-cap\r\n\r\n"
    chunked = mcp_saved_body("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n",
      chunk.to_slice, 32)
    chunked["text"].as_s.should eq("B" * 32)
    chunked["decode_truncated"].as_bool.should be_true
    chunked["trailers"]?.should be_nil
  end

  it "deletes a terminal permanent run and cascades its results" do
    port = start_origin
    with_store do |store|
      tools = tools_for(store)
      start = call_json(tools, "fuzz_start", {
        "template" => "GET /§x§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
        "url" => "http://127.0.0.1:#{port}", "payloads" => [{"list" => ["a"]}],
        "save_results" => true, "allow_unscoped" => true,
      }.to_json)
      wait_fuzz_done(tools, start["job_id"].as_s)
      run_id = start["run_id"].as_i64
      store.get_fuzz_run(run_id).not_nil!.match_rules.should be_false # nothing judged it

      deleted = call_json(tools, "delete_fuzz_run", {run_id: run_id}.to_json)
      deleted["deleted_results"].as_i.should eq(1)
      store.get_fuzz_run(run_id).should be_nil
      store.fuzz_result_count(run_id).should eq(0)
      _, missing = call_raw(tools, "get_fuzz_run", {run_id: run_id}.to_json)
      missing.should be_true

      stale = store.insert_fuzz_run(nil, "http://stale", "sniper", 1_i64, status: "saving")
      forced = call_json(tools, "delete_fuzz_run", {run_id: stale, force_stale: true}.to_json)
      forced["deleted"].as_bool.should be_true
    end
  end

  it "refuses to delete a permanent run while its live job can still append" do
    port = start_origin
    with_store do |store|
      tools = tools_for(store)
      start = call_json(tools, "fuzz_start", {
        "template" => "GET /§x§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
        "url" => "http://127.0.0.1:#{port}", "payloads" => [{"numbers" => "1-100"}],
        "rate" => 1, "save_results" => true, "allow_unscoped" => true,
      }.to_json)
      run_id = start["run_id"].as_i64
      text, refused = call_raw(tools, "delete_fuzz_run", {run_id: run_id}.to_json)
      refused.should be_true
      text.should contain("still being written")
      _, force_refused = call_raw(tools, "delete_fuzz_run",
        {run_id: run_id, force_stale: true}.to_json)
      force_refused.should be_true # force never overrides this server's known-live writer
      call_json(tools, "fuzz_stop", {job_id: start["job_id"].as_s}.to_json)
      wait_fuzz_done(tools, start["job_id"].as_s)["save_status"].as_s.should eq("stopped")
    end
  end

  it "runs a race_count job with no payloads at all" do
    port = start_origin
    with_store do |store|
      tools = tools_for(store)
      args = {
        "template"       => "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
        "url"            => "http://127.0.0.1:#{port}",
        "race_count"     => 6,
        "match"          => {"status" => "200"},
        "save_results"   => true,
        "allow_unscoped" => true,
      }.to_json

      start = call_json(tools, "fuzz_start", args)
      job_id = start["job_id"].as_s
      start["total"].as_i.should eq(6)

      done = false
      30.times do
        sleep 0.02.seconds
        status = call_json(tools, "fuzz_status", %({"job_id":#{job_id.to_json}}))
        next if status["status"].as_s == "running"
        status["status"].as_s.should eq("done")
        status["sent"].as_i.should eq(6)
        status["matched"].as_i.should eq(6)
        done = true
        break
      end
      done.should be_true
      store.get_fuzz_run(start["run_id"].as_i64).not_nil!.mode.should eq("race ×6")
    end
  end

  it "sends payloads race_count at a time and numbers each row's group, live and saved" do
    port = start_origin
    with_store do |store|
      tools = tools_for(store)
      start = call_json(tools, "fuzz_start", {
        "template"       => "GET /?q=§x§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
        "url"            => "http://127.0.0.1:#{port}",
        "payloads"       => [{"list" => ["a", "b", "c", "d", "e"]}],
        "race_count"     => 2,
        "save_results"   => true,
        "allow_unscoped" => true,
      }.to_json)
      start["total"].as_i.should eq(5)
      wait_fuzz_done(tools, start["job_id"].as_s)["sent"].as_i.should eq(5)

      groups = ->(rows : JSON::Any) { rows.as_a.sort_by(&.["index"].as_i).map(&.["group"].as_i) }
      live = call_json(tools, "fuzz_results", {job_id: start["job_id"].as_s}.to_json)
      groups.call(live["results"]).should eq([1, 1, 2, 2, 3])
      saved = call_json(tools, "get_fuzz_run", {run_id: start["run_id"].as_i64}.to_json)
      saved["run"]["mode"].as_s.should eq("sniper · 2 at once")
      groups.call(saved["results"]).should eq([1, 1, 2, 2, 3])
    end
  end

  it "accepts payloads as a JSON array (not only a JSON string)" do
    port = start_origin
    with_store do |store|
      tools = tools_for(store)
      args = {
        "template"       => "GET /?q=§x§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
        "url"            => "http://127.0.0.1:#{port}",
        "payloads"       => [{"list" => ["only"]}],
        "allow_unscoped" => true,
      }.to_json
      start = call_json(tools, "fuzz_start", args)
      start["total"].as_i.should eq(1)
    end
  end

  it "names the refused scheme of a non-http(s) url" do
    with_store do |store|
      args = {
        "template"       => "GET /?q=§x§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
        "url"            => "ftp://127.0.0.1:1",
        "payloads"       => [{"list" => ["a"]}],
        "allow_unscoped" => true,
      }.to_json
      text, bad = call_raw(tools_for(store), "fuzz_start", args)
      bad.should be_true
      text.should contain(%(unsupported target scheme "ftp"))
    end
  end

  it "refuses a payload set that names two sources instead of dropping one" do
    with_store do |store|
      args = {
        "template"       => "GET /?q=§x§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
        "url"            => "http://127.0.0.1:1",
        "payloads"       => [{"list" => ["a"], "wordlist" => "names"}],
        "allow_unscoped" => true,
      }.to_json
      text, bad = call_raw(tools_for(store), "fuzz_start", args)
      bad.should be_true
      text.should contain("names list and wordlist")
    end
  end

  it "refuses a wrong-shaped payload set or processor with the example, never accepting it" do
    with_store do |store|
      base = {
        "template"       => "GET /?q=§x§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
        "url"            => "http://127.0.0.1:1",
        "allow_unscoped" => true,
      }
      text, bad = call_raw(tools_for(store), "fuzz_start", base.merge({"payloads" => ["1001", "1002", "1003"]}).to_json)
      bad.should be_true
      text.should contain(%(e.g. [{"list":["a","b"]}]))
      text.should contain(%(did you mean one list set, [{"list":["1001","1002",…]}]?))

      text, bad = call_raw(tools_for(store), "fuzz_start", base.merge({"payloads" => [1, {"list" => ["a"]}]}).to_json)
      bad.should be_true
      text.should contain(%(e.g. [{"list":["a","b"]}]))
      text.should_not contain("did you mean")

      text, bad = call_raw(tools_for(store), "fuzz_start",
        base.merge({"payloads" => [{"list" => ["a"]}], "processors" => ["prefix"]}).to_json)
      bad.should be_true
      text.should contain(%(each processor must be a JSON object, e.g. [{"type":"prefix","text":"x"}]))
    end
  end

  # A misspelt or misplaced key was dropped and the run went ahead without it.
  it "refuses a key nothing reads in a payload set or a processor, naming the ones it takes" do
    with_store do |store|
      tools = tools_for(store)
      base = {
        "template"       => "GET /?q=§x§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
        "url"            => "http://127.0.0.1:1",
        "allow_unscoped" => true,
      }
      list = %([{"list":["a"]}])
      [
        [%([{"list":["a"],"encode":"url"}]), "[]", %(unknown list payload set key "encode" (expected list))],
        [%([{"list":["a"],"file":"/x"}]), "[]", %(unknown list payload set key "file")],
        [%([{"preset":"sqli","files":"/x"}]), "[]", %((expected preset, file))],
        [%([{"payload_from":"host:a param-names","max_value":5}]), "[]", %(unknown payload_from payload set key "max_value")],
        [%([{"numbers":{"from":1,"to":9,"steps":2}}]), "[]", %(unknown numbers key "steps" (expected from, to, step))],
        [%([{"brute":{"charset":"ab","min":1,"length":3}}]), "[]", %(unknown brute key "length")],
        [list, %([{"type":"encode","kind":"url","times":2}]), %(unknown encode processor key "times" (expected type, kind))],
        [list, %([{"type":"prefix","value":"x"}]), %(unknown prefix processor key "value" (expected type, text))],
      ].each do |(payloads, processors, message)|
        text, bad = call_raw(tools, "fuzz_start",
          base.merge({"payloads" => payloads, "processors" => processors}).to_json)
        bad.should be_true
        text.should contain(message)
      end
    end
  end

  it "accepts structured object payload sets for numbers and brute" do
    port = start_origin
    with_store do |store|
      tools = tools_for(store)
      base = {
        "template"       => "GET /?q=§x§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
        "url"            => "http://127.0.0.1:#{port}",
        "allow_unscoped" => true,
      }
      # numbers {from,to,step} == the "1-100:2" string form (50 candidates).
      nums = call_json(tools, "fuzz_start",
        base.merge({"payloads" => [{"numbers" => {"from" => 1, "to" => 100, "step" => 2}}]}).to_json)
      nums["total"].as_i.should eq(50)
      # brute {charset,min,max} == the "ab:1-2" string form (2 + 4 = 6 candidates).
      brute = call_json(tools, "fuzz_start",
        base.merge({"payloads" => [{"brute" => {"charset" => "ab", "min" => 1, "max" => 2}}]}).to_json)
      brute["total"].as_i.should eq(6)
      # A malformed object fails cleanly (is_error), not a generic "tool error".
      _, bad = call_raw(tools, "fuzz_start",
        base.merge({"payloads" => %([{"numbers":{"to":100}}])}).to_json)
      bad.should be_true
    end
  end

  # "try every string" is exactly what an agent emits, and both halves of it used to be
  # unbounded: a one-symbol charset made counting the set O(max²) of yield-free arithmetic
  # (the whole process froze — before the scope gate, before the budget guard, with the
  # server's ping/cancel reader fiber starved), and a huge `min` made BruteIterator allocate
  # an odometer of that many slots (8.6 GB at Int32::MAX). Lengths are clamped here, at the
  # strict surface: FUZZ_MAX_REQUESTS caps how MANY payloads go out, never how long one is.
  it "clamps brute-force lengths so a huge one can neither freeze nor OOM the server" do
    port = start_origin
    with_store do |store|
      tools = tools_for(store)
      base = {
        "template"       => "GET /?q=§x§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
        "url"            => "http://127.0.0.1:#{port}",
        "allow_unscoped" => true,
        "max_requests"   => 1, # the clamped set is still 4096 candidates — don't send them
      }
      # The string form, the shape an agent reaches for first. Without the clamp this call
      # does not RETURN: counting "a" × 1e8 takes weeks.
      s = call_json(tools, "fuzz_start", base.merge({"payloads" => [{"brute" => "a:1-100000000"}]}).to_json)
      s["total"].as_i.should eq(4096)
      # The object form's `min` is what BruteIterator allocates up front.
      o = call_json(tools, "fuzz_start",
        base.merge({"payloads" => [{"brute" => {"charset" => "ab", "min" => 2147483647}}]}).to_json)
      o["job_id"].as_s.should_not be_empty

      # Both jobs stop themselves at the 1-request cap; drain them so the store closes clean.
      # ASSERTED, not best-effort: falling through on timeout would let `with_store` close the
      # DB under a live job fiber, whose next write then hits a closed SQLite handle — an
      # intermittent failure landing in some unrelated example. The ceiling is generous
      # (12 s) because a loaded runner still has to walk the clamped 4096-candidate set.
      [s["job_id"].as_s, o["job_id"].as_s].each do |id|
        settled = false
        600.times do
          if call_json(tools, "fuzz_status", %({"job_id":#{id.to_json}}))["status"].as_s != "running"
            settled = true
            break
          end
          sleep 0.02.seconds
        end
        settled.should be_true
      end
    end
  end

  # A built-in preset (issue #566) is selectable as a payload SOURCE, composes with a
  # second set, and merges an optional user file — the same model the CLI/TUI use.
  it "accepts a built-in preset as a payload set, and merges a user file" do
    port = start_origin
    with_store do |store|
      tools = tools_for(store)
      base = {
        "template"       => "GET /?q=§x§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
        "url"            => "http://127.0.0.1:#{port}",
        "allow_unscoped" => true,
      }
      sqli = Gori::Fuzz::Presets.load("sqli").size
      # A bare preset set resolves to the whole built-in list.
      one = call_json(tools, "fuzz_start", base.merge({"payloads" => [{"preset" => "sqli"}]}).to_json)
      one["total"].as_i.should eq(sqli)
      # A "file" sibling merges into the built-in (built-in first, de-duped).
      path = File.tempname("gori-mcp-preset")
      File.write(path, "EXTRA-1\nEXTRA-2\n")
      begin
        merged = call_json(tools, "fuzz_start",
          base.merge({"payloads" => [{"preset" => "sqli", "file" => path}]}).to_json)
        merged["total"].as_i.should eq(sqli + 2)
      ensure
        File.delete(path) rescue nil
      end
      # An unknown preset name is a clean arg error listing the alternatives.
      text, bad = call_raw(tools, "fuzz_start", base.merge({"payloads" => [{"preset" => "nope"}]}).to_json)
      bad.should be_true
      text.should contain("unknown preset")
    end
  end

  # `list` entries are JSON strings, so a payload reached the wire as its UTF-8 ENCODING:
  # `é` went out as `\xc3\xa9` and a byte-level set (0x00-0xFF, overlong/invalid UTF-8) could
  # not be expressed at all — the only escape hatch was a `wordlist` FILE on the server disk.
  it "list_base64 splices a payload's exact octets, which `list` cannot" do
    port = start_origin
    with_store do |store|
      tools = tools_for(store)
      payload = Bytes[0xc3, 0x28, 0x80] # invalid UTF-8: an overlong-looking pair plus a bare 0x80
      start = call_json(tools, "fuzz_start",
        {"template"       => "GET /?q=§x§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
         "url"            => "http://127.0.0.1:#{port}",
         "payloads"       => %([{"list_base64":[#{Base64.strict_encode(payload).to_json}]}]),
         "record_history" => "all",
         # `no_encode` because what is under test is the SET — that these three octets
         # survive base64 → payload → splice unchanged. A query position is percent-encoded
         # by default (`Fuzz::AutoEncode`), a LATER and separate stage: it would put
         # `%C3%28%80` on the wire, which is the same three octets and would prove nothing
         # about the decoding. A caller who wants the raw octets in a query string passes
         # this flag for the same reason.
         "no_encode"      => true,
         "allow_unscoped" => true}.to_json)
      job_id = start["job_id"].as_s

      done = false
      30.times do
        sleep 0.02.seconds
        status = call_json(tools, "fuzz_status", %({"job_id":#{job_id.to_json}}))
        next if status["status"].as_s == "running"
        done = true
        break
      end
      done.should be_true

      results = call_json(tools, "fuzz_results", %({"job_id":#{job_id.to_json}}))
      fid = results["results"][0]["flow_id"].as_i64
      head = store.get_flow(fid).not_nil!.request_head
      # The RECORDED wire bytes, not the JSON echo: exactly the three octets, no re-encoding.
      String.new(head).should_not contain("GET /?q=\u{FFFD}")
      idx = head.index(0x71_u8).not_nil! # the 'q' of ?q=
      head[(idx + 2), 3].should eq(payload)
    end
  end

  it "refuses invalid base64 in list_base64 instead of fuzzing with different bytes" do
    with_store do |store|
      tools = tools_for(store)
      text, err = call_raw(tools, "fuzz_start",
        {"template"       => "GET /?q=§x§ HTTP/1.1\r\n\r\n",
         "url"            => "http://127.0.0.1:1",
         "payloads"       => %([{"list_base64":["!!! not base64 !!!"]}]),
         "allow_unscoped" => true}.to_json)
      err.should be_true
      text.should contain("list_base64")
    end
  end

  # Splicing is byte-exact by design (Burp/ffuf-style: what you type between §…§ is
  # what's sent) — but unlike the CLI's `gori run fuzz --encode=url`, fuzz_start had NO
  # way at all to opt in to encoding, so a payload with a space/quote (most SQLi/XSS)
  # silently corrupted the request line instead of reaching the app. `processors`
  # closes that gap; this pins it down at the wire level via the recorded flow's
  # actual request_head, the same way the bug was originally found.
  it "processors:[encode:url] percent-encodes a payload before it's spliced in" do
    port = start_origin
    with_store do |store|
      tools = tools_for(store)
      start = call_json(tools, "fuzz_start",
        {"template"       => "GET /?q=§x§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
         "url"            => "http://127.0.0.1:#{port}",
         "payloads"       => %([{"list":["a b"]}]),
         "processors"     => %([{"type":"encode","kind":"url"}]),
         "record_history" => "all",
         "allow_unscoped" => true}.to_json)
      job_id = start["job_id"].as_s

      done = false
      30.times do
        sleep 0.02.seconds
        status = call_json(tools, "fuzz_status", %({"job_id":#{job_id.to_json}}))
        next if status["status"].as_s == "running"
        done = true
        break
      end
      done.should be_true

      results = call_json(tools, "fuzz_results", %({"job_id":#{job_id.to_json}}))
      fid = results["results"][0]["flow_id"].as_i64
      flow = call_json(tools, "get_flow", %({"id":#{fid}}))
      # Encoded: a well-formed request line the origin actually receives as one field.
      flow["request_head"].as_s.should contain("GET /?q=a%20b HTTP/1.1")
      flow["request_head"].as_s.should_not contain("GET /?q=a b HTTP/1.1")
    end
  end

  # `auto:true` finds the position; it used to leave the encoding to the caller, so an
  # agent sending an XSS payload produced a corrupt request line rather than a test. The
  # default now encodes for the query/form positions, and `no_encode:true` is the way back
  # to raw. Pinned at the wire off the recorded flow, like the `processors` case above.
  it "URL-encodes a query payload by default, and sends it raw under no_encode" do
    port = start_origin
    with_store do |store|
      tools = tools_for(store)
      base = {"template"       => "GET /?q=§x§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
              "url"            => "http://127.0.0.1:#{port}",
              "payloads"       => %([{"list":["<script>"]}]),
              "record_history" => "all",
              "allow_unscoped" => true}

      encoded = fuzz_request_head(tools, base.to_json)
      encoded.should contain("GET /?q=%3Cscript%3E HTTP/1.1")

      raw = fuzz_request_head(tools, base.merge({"no_encode" => true}).to_json)
      raw.should contain("GET /?q=<script> HTTP/1.1")
    end
  end

  it "rejects an unknown or malformed processor spec cleanly" do
    with_store do |store|
      tools = tools_for(store)
      base = {"template" => "GET /?q=§x§ HTTP/1.1\r\n\r\n", "url" => "http://127.0.0.1:1",
              "payloads" => %([{"list":["a"]}]), "allow_unscoped" => true}

      _, unknown_type = call_raw(tools, "fuzz_start", base.merge({"processors" => %([{"type":"gzip"}])}).to_json)
      unknown_type.should be_true

      _, bad_kind = call_raw(tools, "fuzz_start", base.merge({"processors" => %([{"type":"encode","kind":"rot13"}])}).to_json)
      bad_kind.should be_true
    end
  end

  it "rejects a processor's text/pattern given as JSON null or a non-string value" do
    with_store do |store|
      tools = tools_for(store)
      base = {"template" => "GET /?q=§x§ HTTP/1.1\r\n\r\n", "url" => "http://127.0.0.1:1",
              "payloads" => %([{"list":["a"]}]), "allow_unscoped" => true}

      # A JSON `null` must NOT silently become an empty-string prefix — `jstr`'s
      # `v.to_s` fallback turns `nil` into `""`, which is truthy in Crystal and used to
      # slip straight past a `jstr(...) || raise` guard.
      _, null_text = call_raw(tools, "fuzz_start",
        base.merge({"processors" => %([{"type":"prefix","text":null}])}).to_json)
      null_text.should be_true

      # A JSON array for `pattern` must NOT stringify into something that can itself
      # compile as a regex (e.g. `["id","="]`.to_s is a non-empty, technically-valid
      # regex source) and silently pass the emptiness guard.
      _, array_pattern = call_raw(tools, "fuzz_start",
        base.merge({"processors" => %([{"type":"regex_replace","pattern":["id","="]}])}).to_json)
      array_pattern.should be_true
    end
  end

  it "matches a processor's type case-insensitively, same as kind/algo" do
    port = start_origin
    with_store do |store|
      tools = tools_for(store)
      start = call_json(tools, "fuzz_start",
        {"template"       => "GET /?q=§x§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
         "url"            => "http://127.0.0.1:#{port}",
         "payloads"       => %([{"list":["a b"]}]),
         "processors"     => %([{"type":"ENCODE","kind":"URL"}]),
         "record_history" => "all",
         "allow_unscoped" => true}.to_json)
      job_id = start["job_id"].as_s

      done = false
      30.times do
        sleep 0.02.seconds
        status = call_json(tools, "fuzz_status", %({"job_id":#{job_id.to_json}}))
        next if status["status"].as_s == "running"
        done = true
        break
      end
      done.should be_true

      results = call_json(tools, "fuzz_results", %({"job_id":#{job_id.to_json}}))
      fid = results["results"][0]["flow_id"].as_i64
      flow = call_json(tools, "get_flow", %({"id":#{fid}}))
      flow["request_head"].as_s.should contain("GET /?q=a%20b HTTP/1.1")
    end
  end

  it "rejects bad args, and gates the tool under --read-only" do
    with_store do |store|
      tools = tools_for(store)
      _, no_payloads = call_raw(tools, "fuzz_start",
        {"template" => "GET /?q=§x§ HTTP/1.1\r\n\r\n", "url" => "http://127.0.0.1:1"}.to_json)
      no_payloads.should be_true

      _, no_positions = call_raw(tools, "fuzz_start",
        {"template" => "GET / HTTP/1.1\r\n\r\n", "url" => "http://127.0.0.1:1", "payloads" => %([{"list":["a"]}])}.to_json)
      no_positions.should be_true

      ro = Gori::MCP::Tools.new(store, allow_actions: false, verify_upstream: false)
      _, gated = call_raw(ro, "fuzz_start", %({"template":"x"}))
      gated.should be_true
    end
  end

  it "rejects a request count over the hard cap" do
    with_store do |store|
      tools = tools_for(store)
      _, capped = call_raw(tools, "fuzz_start",
        {"template" => "GET /?q=§x§ HTTP/1.1\r\n\r\n", "url" => "http://127.0.0.1:1",
         "payloads" => %([{"numbers":"1-200000"}]), "allow_unscoped" => true}.to_json)
      capped.should be_true
    end
  end

  it "blocks fuzz_start when the origin host is out of the configured scope" do
    with_store do |store|
      store.add_scope_rule("include", "host", "example.com")
      tools = tools_for(store)
      text, err = call_raw(tools, "fuzz_start",
        {"template" => "GET /?q=§x§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", "url" => "http://127.0.0.1:1",
         "payloads" => %([{"list":["a"]}])}.to_json)
      err.should be_true
      text.should contain("outside the project's configured scope")
    end
  end

  it "runs fuzz_start when the origin host is in the configured scope" do
    port = start_origin
    with_store do |store|
      store.add_scope_rule("include", "host", "127.0.0.1")
      tools = tools_for(store)
      start = call_json(tools, "fuzz_start",
        {"template" => "GET /?q=§x§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", "url" => "http://127.0.0.1:#{port}",
         "payloads" => %([{"list":["a"]}])}.to_json)
      start["scope_decision"].as_s.should eq("in_scope")
    end
  end

  it "lists jobs, gets one by id, and stop_job(wait:true) converges to terminal" do
    port = start_origin
    with_store do |store|
      tools = tools_for(store)
      start = call_json(tools, "fuzz_start",
        {"template" => "GET /?q=§x§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
         "url" => "http://127.0.0.1:#{port}",
         "payloads" => %([{"numbers":"1-500"}]),
         "rate" => 50, "allow_unscoped" => true}.to_json)
      job_id = start["job_id"].as_s

      jobs = call_json(tools, "list_jobs", "{}")["jobs"].as_a
      jobs.any? { |jj| jj["job_id"].as_s == job_id && jj["kind"].as_s == "fuzz" }.should be_true
      call_json(tools, "get_job", %({"job_id":#{job_id.to_json}}))["job_id"].as_s.should eq(job_id)

      stopped = call_json(tools, "stop_job", %({"job_id":#{job_id.to_json},"wait":true,"wait_timeout_ms":5000}))
      stopped["stopped"].as_bool.should be_true
      stopped["status"].as_s.should_not eq("running")
      stopped["stop_requested_at"].as_i64.should be > 0
    end
  end

  it "always reaches a terminal state (never stuck :running) against a dead origin" do
    # Bind then release a port so every connect is refused deterministically — the
    # run_fuzz_job fiber must still land the job terminal (finalize_job guarantee),
    # never leaving a poller to spin on :running forever.
    probe = TCPServer.new("127.0.0.1", 0)
    port = probe.local_address.port
    probe.close
    with_store do |store|
      tools = tools_for(store)
      start = call_json(tools, "fuzz_start",
        {"template"       => "GET /?q=§x§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
         "url"            => "http://127.0.0.1:#{port}",
         "payloads"       => %([{"list":["a","b"]}]),
         "retries"        => 0,
         "allow_unscoped" => true}.to_json)
      job_id = start["job_id"].as_s

      terminal = nil.as(JSON::Any?)
      100.times do
        sleep 0.02.seconds
        st = call_json(tools, "fuzz_status", %({"job_id":#{job_id.to_json}}))
        next if st["status"].as_s == "running"
        terminal = st
        break
      end
      terminal.should_not be_nil
      t = terminal.not_nil!
      t["job_complete"].as_bool.should be_true
      # finalize_job always stamps an end time on a terminal job (emitted in audit).
      t["audit"]["ended_at"].raw.should_not be_nil
    end
  end

  # Round 7 / H2 F4. `record_history` is a string enum here but a BOOLEAN on `send_request`,
  # the sibling tool a caller learns the argument name from — and `true` used to fall through
  # to `:none`, i.e. the audit trail the caller explicitly asked for was silently not kept,
  # with a cheerful `"record_history":"none"` in the echo. Booleans are now the obvious
  # aliases; anything else is refused BY NAME rather than degraded (the contract
  # `optional_bool_arg` already states: a lenient coercion is fine, a SILENT one is not).
  it "accepts record_history true/false as all/none and refuses any other value by name" do
    port = start_origin
    with_store do |store|
      tools = tools_for(store)
      base = {"template"       => "GET /?q=§x§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
              "url"            => "http://127.0.0.1:#{port}",
              "payloads"       => %([{"list":["a"]}]),
              "allow_unscoped" => true}

      start = call_json(tools, "fuzz_start", base.merge({"record_history" => true}).to_json)
      start["record_history"].as_s.should eq("all")
      start = call_json(tools, "fuzz_start", base.merge({"record_history" => false}).to_json)
      start["record_history"].as_s.should eq("none")

      # The pre-existing valid values keep working, case-insensitively.
      {"none", "matched", "all", "ALL"}.each do |v|
        s = call_json(tools, "fuzz_start", base.merge({"record_history" => v}).to_json)
        s["record_history"].as_s.should eq(v.downcase)
      end

      # And the values that used to mean a silent "none" are now named refusals.
      [%("yes"), "1"].each do |raw|
        text, err = call_raw(tools, "fuzz_start",
          %({"template":"GET /?q=§x§ HTTP/1.1\\r\\nHost: 127.0.0.1\\r\\n\\r\\n",) +
          %("url":"http://127.0.0.1:#{port}","payloads":[{"list":["a"]}],) +
          %("allow_unscoped":true,"record_history":#{raw}}))
        err.should be_true
        text.should contain("invalid 'record_history'")
        text.should contain("none | matched | all")
      end
    end
  end

  it "records matched results to History with a redacted flow_id when record_history:matched" do
    port = start_origin
    with_store do |store|
      tools = tools_for(store)
      start = call_json(tools, "fuzz_start",
        {"template"       => "GET /?q=§x§ HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer sekret\r\n\r\n",
         "url"            => "http://127.0.0.1:#{port}",
         "payloads"       => %([{"list":["a","b"]}]),
         "match"          => {"status" => "200"},
         "record_history" => "matched",
         "allow_unscoped" => true}.to_json)
      start["record_history"].as_s.should eq("matched")
      job_id = start["job_id"].as_s

      done = false
      60.times do
        sleep 0.02.seconds
        status = call_json(tools, "fuzz_status", %({"job_id":#{job_id.to_json}}))
        next if status["status"].as_s == "running"
        status["recorded_flows"].as_i.should be > 0
        status["audit"]["target"].as_s.should contain("127.0.0.1")
        done = true
        break
      end
      done.should be_true

      results = call_json(tools, "fuzz_results", %({"job_id":#{job_id.to_json}}))
      fid = results["results"][0]["flow_id"].as_i64
      fid.should be > 0
      # The recorded flow is a real History flow; get_flow redacts its auth header.
      flow = call_json(tools, "get_flow", %({"id":#{fid}}))
      flow["request_head"].as_s.should contain("Authorization: [REDACTED]")
      flow["request_head"].as_s.should_not contain("sekret")
    end
  end

  # Job ids restart at fz_1 in every `gori mcp` process, so another server's `fz_1` flow at
  # the same History id carried this job's ref and was reported as this job's result.
  it "does not credit a flow another server recorded under the same job id" do
    port = start_origin
    with_store do |store|
      tools = tools_for(store)
      start = call_json(tools, "fuzz_start",
        {"template"       => "GET /?q=§x§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
         "url"            => "http://127.0.0.1:#{port}",
         "payloads"       => %([{"list":["a"]}]),
         "record_history" => "all",
         "allow_unscoped" => true}.to_json)
      job_id = start["job_id"].as_s
      wait_fuzz_done(tools, job_id)
      own = call_json(tools, "fuzz_results", {job_id: job_id}.to_json)["results"][0]["flow_id"].as_i64
      own_ref = store.flow_row(own).not_nil!.source_ref.not_nil!
      own_ref.should start_with("#{job_id}@")

      store.clear_flows.should be_true
      reissue_rowids(store)
      # What the other process writes: the same job id and sequence, its own nonce.
      foreign = own_ref.sub(/@[0-9a-f]+:/, "@000000:")
      store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: Time.utc.to_unix_ms * 1000_i64, scheme: "http", host: "b.test", port: 80,
        method: "GET", target: "/from-B", http_version: "HTTP/1.1",
        head: "GET /from-B HTTP/1.1\r\nHost: b.test\r\n\r\n".to_slice,
        source: Gori::FlowSource::Kind::Fuzzer, source_surface: Gori::FlowSource::Surface::Mcp,
        source_ref: foreign)).should eq(own)
      call_json(tools, "fuzz_results", {job_id: job_id}.to_json)["results"][0]["flow_id"]?.should be_nil
    end
  end

  it "omits a recorded result's flow_id after History reuses it" do
    port = start_origin
    with_store do |store|
      tools = tools_for(store)
      start = call_json(tools, "fuzz_start",
        {"template"       => "GET /?q=§x§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
         "url"            => "http://127.0.0.1:#{port}",
         "payloads"       => %([{"list":["a"]}]),
         "record_history" => "all",
         "allow_unscoped" => true}.to_json)
      job_id = start["job_id"].as_s
      wait_fuzz_done(tools, job_id)
      original_id = call_json(tools, "fuzz_results", {job_id: job_id}.to_json)["results"][0]["flow_id"].as_i64
      original_ref = store.flow_row(original_id).not_nil!.source_ref.not_nil!
      next_ref = "#{job_id}:#{original_ref.split(':').last.to_i + 1}"

      store.clear_flows.should be_true
      reissue_rowids(store)
      reused_id = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: Time.utc.to_unix_ms * 1000_i64, scheme: "http", host: "ref.test", port: 80,
        method: "GET", target: "/same-job-result", http_version: "HTTP/1.1",
        head: "GET /same-job-result HTTP/1.1\r\nHost: ref.test\r\n\r\n".to_slice,
        source: Gori::FlowSource::Kind::Fuzzer, source_surface: Gori::FlowSource::Surface::Mcp,
        source_ref: next_ref))
      reused_id.should eq(original_id)
      store.flow_row(reused_id).not_nil!.source_ref.should eq(next_ref)

      result = call_json(tools, "fuzz_results", {job_id: job_id}.to_json)["results"][0]
      result["flow_id"]?.should be_nil

      store.clear_flows.should be_true
      reissue_rowids(store)
      reused_id = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: Time.utc.to_unix_ms * 1000_i64, scheme: "http", host: "ref.test", port: 80,
        method: "GET", target: "/unrelated", http_version: "HTTP/1.1",
        head: "GET /unrelated HTTP/1.1\r\nHost: ref.test\r\n\r\n".to_slice,
        source: Gori::FlowSource::Kind::Import, source_ref: "unrelated.har"))
      reused_id.should eq(original_id)

      result = call_json(tools, "fuzz_results", {job_id: job_id}.to_json)["results"][0]
      result["flow_id"]?.should be_nil
    end
  end

  it "ends budget_exhausted (not done) when max_requests halts before all candidates" do
    port = start_origin
    with_store do |store|
      tools = tools_for(store)
      start = call_json(tools, "fuzz_start",
        {"template" => "GET /?q=§x§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
         "url" => "http://127.0.0.1:#{port}",
         "payloads" => %([{"list":["a","b","c","d","e"]}]),
         "max_requests" => 2, "allow_unscoped" => true}.to_json)
      start["total"].as_i.should eq(5)
      start["budget_warning"].as_s.should contain("below the 5 candidate total")
      job_id = start["job_id"].as_s

      done = false
      60.times do
        sleep 0.02.seconds
        status = call_json(tools, "fuzz_status", %({"job_id":#{job_id.to_json}}))
        next if status["status"].as_s == "running"
        status["status"].as_s.should eq("budget_exhausted")
        status["incomplete_reason"].as_s.should eq("budget_exhausted")
        status["sent"].as_i.should be < 5
        status["candidates_remaining"].as_i.should be > 0
        # The unit the verdict was decided on, so `budget_exhausted` under `sent < cap` is
        # arithmetic an agent can do rather than a riddle: requests ≥ the cap, always.
        status["requests"].as_i.should eq(2)
        done = true
        break
      end
      done.should be_true
    end
  end

  # The size gate judges what the run can send: a caller cap at or below the ceiling bounds a
  # draw from a larger set, so it is not refused for candidates it will never send (#1209).
  it "lets max_requests satisfy the size gate for a candidate set past the ceiling" do
    port = start_origin
    with_store do |store|
      tools = tools_for(store)
      base = {"template" => "GET /?q=§x§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
              "url" => "http://127.0.0.1:#{port}", "payloads" => %([{"numbers":"1-200000"}]),
              "allow_unscoped" => true}
      text, err = call_raw(tools, "fuzz_start", base.to_json)
      err.should be_true
      text.should contain("too many requests (200000 > 100000)")
      text.should contain("max_requests")
      text, err = call_raw(tools, "fuzz_start", base.merge({"max_requests" => 150_000}).to_json)
      err.should be_true
      text.should contain("(150000 > 100000)")

      start = call_json(tools, "fuzz_start", base.merge({"max_requests" => 2}).to_json)
      start["budget_warning"].as_s.should contain("below the 200000 candidate total")
      status = wait_fuzz_done(tools, start["job_id"].as_s)
      status["status"].as_s.should eq("budget_exhausted")
      status["requests"].as_i.should eq(2)
    end
  end

  it "refuses a match/filter term that can never fire, before any send" do
    with_store do |store|
      tools = tools_for(store)
      base = {"template" => "GET /?q=§x§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
              "url" => "http://127.0.0.1:9", "payloads" => %([{"list":["a"]}]), "allow_unscoped" => true}
      text, err = call_raw(tools, "fuzz_start", base.merge({"match" => {"size" => "1O00"}}).to_json)
      err.should be_true
      text.should contain("1O00")
      text, err = call_raw(tools, "fuzz_start", base.merge({"filter" => {"status" => "2OO"}}).to_json)
      err.should be_true
      text.should contain("2OO")
      # …and the lenient-but-valid forms still pass the parse (the origin is dead, so the
      # refusal — if any — would come from the send, not the spec).
      start = call_json(tools, "fuzz_start", base.merge({"match" => {"status" => "2xx,>=500,301-302", "size" => ">100,1-5"}}).to_json)
      start["job_id"].as_s.should start_with("fz_")
    end
  end

  it "reads a JSON null container argument as absent, and refuses race_warmup without race_count" do
    with_store do |store|
      tools = tools_for(store)
      base = {"template" => "GET /?q=§x§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
              "url" => "http://127.0.0.1:9", "payloads" => %([{"list":["a"]}]), "allow_unscoped" => true}
      start = call_json(tools, "fuzz_start",
        base.merge({"messages" => nil, "match" => nil, "filter" => nil, "marks" => nil, "processors" => nil}).to_json)
      start["job_id"].as_s.should start_with("fz_")
      # Empty filler names nothing either: an HTTP template is not refused as a WS exchange.
      [%(""), %([])].each do |empty|
        start = call_json(tools, "fuzz_start", base.merge({"messages" => JSON.parse(empty)}).to_json)
        start["job_id"].as_s.should start_with("fz_")
      end
      text, err = call_raw(tools, "fuzz_start", base.merge({"race_warmup" => "GET / HTTP/1.1\r\n\r\n"}).to_json)
      err.should be_true
      text.should contain("race_count")
    end
  end

  it "takes 'messages' as the plain or newline-separated string its schema advertises" do
    with_store do |store|
      tools = tools_for(store)
      ws = "GET /ws?q=§x§ HTTP/1.1\r\nHost: t\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
           "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
      base = {"template" => ws, "url" => "http://127.0.0.1:9", "payloads" => %([{"list":["a"]}]), "allow_unscoped" => true}
      {"hello" => 1, "a\nb" => 2, %(["x","y","z"]) => 3}.each do |messages, frames|
        start = call_json(tools, "fuzz_start", base.merge({"messages" => messages}).to_json)
        start["ws_frames_out"].as_i.should eq(frames)
      end
    end
  end

  it "treats sni:\"\" and timeout_ms:0 as absent rather than as an empty name and a 1 ms deadline" do
    port = start_origin
    with_store do |store|
      tools = tools_for(store)
      start = call_json(tools, "fuzz_start",
        {"template" => "GET /?q=§x§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
         "url" => "http://127.0.0.1:#{port}", "payloads" => %([{"list":["a","b"]}]),
         "sni" => "", "timeout_ms" => 0, "save_results" => true, "allow_unscoped" => true}.to_json)
      status = wait_fuzz_done(tools, start["job_id"].as_s)
      status["status"].as_s.should eq("done")
      status["errors"].as_i.should eq(0) # a 1 ms deadline would have timed both out
      store.get_fuzz_run(start["run_id"].as_i64).not_nil!.sni.should be_nil
    end
  end

  it "records no tls_preset on a plaintext run's saved row, matching what fuzz_start reports" do
    port = start_origin
    with_store do |store|
      tools = tools_for(store)
      start = call_json(tools, "fuzz_start",
        {"template" => "GET /?q=§x§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
         "url" => "http://127.0.0.1:#{port}", "payloads" => %([{"list":["a"]}]),
         "tls_preset" => "chrome", "save_results" => true, "allow_unscoped" => true}.to_json)
      start["tls_preset"]?.try(&.raw).should be_nil
      wait_fuzz_done(tools, start["job_id"].as_s)
      store.get_fuzz_run(start["run_id"].as_i64).not_nil!.tls_preset.should be_nil
    end
  end

  it "persists budget_exhausted when an unknown-total run reaches its wire cap" do
    port = start_origin
    with_store do |store|
      tools = tools_for(store)
      start = call_json(tools, "fuzz_start", {
        "template" => "GET /?q=§x§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
        "url"      => "http://127.0.0.1:#{port}",
        # This combinatorial count overflows Int64, so the engine honestly reports total:null.
        "payloads"       => [{"brute" => {"charset" => "ab", "min" => 1, "max" => 100}}],
        "max_requests"   => 1,
        "save_results"   => true,
        "allow_unscoped" => true,
      }.to_json)
      start["total"].raw.should be_nil
      status = wait_fuzz_done(tools, start["job_id"].as_s)
      status["status"].as_s.should eq("budget_exhausted")
      status["save_status"].as_s.should eq("budget_exhausted")
      store.get_fuzz_run(start["run_id"].as_i64).not_nil!.status
        .should eq("budget_exhausted")
    end
  end
end

# An origin that is SLOW for one payload and fast for the other, with a byte-identical
# response either way — the shape of a time-based blind injection, and the one an agent could
# not name until `match:{time}` existed: status, size, words and body are the same on both
# rows, so every other dimension `fuzz_conditions` parses is blind to it.
private def start_slow_origin : Int32
  origin = TCPServer.new("127.0.0.1", 0)
  port = origin.local_address.port
  spawn do
    while conn = origin.accept?
      head = String.new(Gori::Proxy::Codec::Http1.read_head(conn) || Bytes.empty)
      sleep 0.3.seconds if head.includes?("q=slow")
      conn << "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
      conn.flush
      conn.close
    end
  end
  port
end

describe "MCP fuzz_start match:{time}" do
  it "matches on the ROUND TRIP in milliseconds — the dimension a time-based blind payload " \
     "is the only evidence for, and the one an identical-response origin leaves untouched" do
    port = start_slow_origin
    with_store do |store|
      tools = tools_for(store)
      start = call_json(tools, "fuzz_start", {
        "template"       => "GET /?q=§x§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
        "url"            => "http://127.0.0.1:#{port}",
        "payloads"       => %([{"list":["fast","slow"]}]),
        "match"          => {"time" => ">=200"},
        "concurrency"    => 1,
        "allow_unscoped" => true,
      }.to_json)
      status = await_fuzz_done(tools, start["job_id"].as_s)
      status["sent"].as_i.should eq(2)
      status["matched"].as_i.should eq(1) # the slow one, and only it
    end
  end
end

# An origin that answers ONE payload with a matching body and the other with a
# `Content-Length` longer than the bytes it writes before closing. The short read is a
# premature EOF, which `Codec::Body` reports as an incomplete body — so that row is STORED
# (`store_fuzz_result` keeps retried / resent / incomplete rows) while the MATCHER rejects
# it. That mix is the whole point: it is the state in which `fuzz_results` used to hand back
# a page with no bit separating a match from a non-match.
private def start_mixed_origin : Int32
  origin = TCPServer.new("127.0.0.1", 0)
  port = origin.local_address.port
  spawn do
    while conn = origin.accept?
      head = String.new(Gori::Proxy::Codec::Http1.read_head(conn) || Bytes.empty)
      if head.includes?("q=b")
        conn << "HTTP/1.1 200 OK\r\nContent-Length: 50\r\nConnection: close\r\n\r\nshort"
      else
        conn << "HTTP/1.1 200 OK\r\nContent-Length: 7\r\nConnection: close\r\n\r\nMATCHME"
      end
      conn.flush
      conn.close
    end
  end
  port
end

private def await_fuzz_done(tools, job_id : String) : JSON::Any
  60.times do
    sleep 0.02.seconds
    status = call_json(tools, "fuzz_status", %({"job_id":#{job_id.to_json}}))
    return status unless status["status"].as_s == "running"
  end
  fail "fuzz job #{job_id} never reached a terminal status"
end

describe "MCP fuzz_results — the stored page is not matched-only, and says so" do
  it "carries a per-row `matched` bit, and matched_only actually filters" do
    port = start_mixed_origin
    with_store do |store|
      tools = tools_for(store)
      start = call_json(tools, "fuzz_start", {
        "template"       => "GET /?q=§x§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
        "url"            => "http://127.0.0.1:#{port}",
        "payloads"       => %([{"list":["a","b"]}]),
        "match"          => {"regex" => "MATCHME"},
        "allow_unscoped" => true,
      }.to_json)
      job_id = start["job_id"].as_s
      status = await_fuzz_done(tools, job_id)
      status["matched"].as_i.should eq(1)
      # The non-matching row was kept for its truncated response, so the stored set is
      # LARGER than the match count — the condition the "stored matched-only" claim denied.
      status["stored_results"].as_i.should eq(2)

      all = call_json(tools, "fuzz_results", %({"job_id":#{job_id.to_json}}))
      all["total_available"].as_i.should eq(2)
      all["matched_only"].as_bool.should be_false
      rows = all["results"].as_a
      rows.count { |r| r["matched"].as_bool }.should eq(1)
      rows.count { |r| !r["matched"].as_bool }.should eq(1)
      rejected = rows.find { |r| !r["matched"].as_bool }.not_nil!
      rejected["incomplete"].as_bool.should be_true

      only = call_json(tools, "fuzz_results", %({"job_id":#{job_id.to_json},"matched_only":true}))
      only["matched_only"].as_bool.should be_true
      only["total_available"].as_i.should eq(1)
      only["total_stored"].as_i.should eq(2)
      only["returned"].as_i.should eq(1)
      only["has_more"].as_bool.should be_false
      only["page_complete"].as_bool.should be_true
      only["results"].as_a.map { |r| r["matched"].as_bool }.should eq([true])
    end
  end

  it "pages the FILTERED set, not the stored one" do
    port = start_mixed_origin
    with_store do |store|
      tools = tools_for(store)
      start = call_json(tools, "fuzz_start", {
        "template"       => "GET /?q=§x§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
        "url"            => "http://127.0.0.1:#{port}",
        "payloads"       => %([{"list":["a","b","a2","b2"]}]),
        "match"          => {"regex" => "MATCHME"},
        "allow_unscoped" => true,
      }.to_json)
      job_id = start["job_id"].as_s
      await_fuzz_done(tools, job_id)

      # Two matches (a, a2) among four stored rows: an offset past the FILTERED end must be
      # empty rather than reaching back into the rows the filter excluded.
      page = call_json(tools, "fuzz_results",
        %({"job_id":#{job_id.to_json},"matched_only":true,"offset":1,"limit":100}))
      page["total_available"].as_i.should eq(2)
      page["returned"].as_i.should eq(1)
      page["results"].as_a.map { |r| r["matched"].as_bool }.should eq([true])

      past = call_json(tools, "fuzz_results",
        %({"job_id":#{job_id.to_json},"matched_only":true,"offset":9}))
      past["returned"].as_i.should eq(0)
      past["results"].as_a.should be_empty
      past["has_more"].as_bool.should be_false
    end
  end
end

# A `marks` token that lands on nothing new must SAY so.
#
# `marks` wraps every occurrence of a literal token in `§…§`, skipping the occurrences that
# already sit inside — or flush against — a `§…§` that `auto` (or an earlier mark, or the
# `flow_id` capture itself) had already made: re-wrapping one splices `§§`, which `Template
# .parse` reads as an escaped literal, so the position silently disappears and a `§` nobody
# typed goes on the wire. The skip is right; its SILENCE was not. `fuzz_start` echoed nothing
# about it, the run is not refusable (the earlier positions are real and the sweep is
# legitimate), and the count is legitimately 0 — indistinguishable from a token that is simply
# not in the template. So an agent that asked for a position on `admin` was told the job was
# running and concluded `admin` was being swept.
describe "MCP fuzz_start — a 'marks' token that made no position" do
  it "warns when every occurrence was already marked, and stays quiet when the mark lands" do
    with_store do |store|
      tools = tools_for(store)
      # Port 9 (discard) — this asserts on the START reply, so nothing needs to answer.
      base = {"url" => "http://127.0.0.1:9/", "payloads" => %([{"list":["a"]}]),
              "allow_unscoped" => true, "record_history" => false}
      shadowed = call_json(tools, "fuzz_start",
        base.merge({"template" => "GET /?role=§admin§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
                    "marks"    => ["admin"]}).to_json)
      warned = shadowed["marks_warning"]?.try(&.as_s) || ""
      warned.should contain(%("admin"))
      warned.should contain("added no position")

      # CONTROL: the same template, a mark that DOES make a position (`role` is one byte clear
      # of the marker) — no warning, or the field would cry wolf on every ordinary run.
      landed = call_json(tools, "fuzz_start",
        base.merge({"template" => "GET /?role=§admin§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
                    "marks"    => ["role"]}).to_json)
      landed["marks_warning"]?.should be_nil
    end
  end

  it "names a mark that is not in the request, and one that sweeps several spots" do
    with_store do |store|
      tools = tools_for(store)
      base = {"url" => "http://127.0.0.1:9/", "payloads" => %([{"list":["a"]}]),
              "allow_unscoped" => true, "record_history" => false,
              "template" => "GET /p?a=1&b=2 HTTP/1.1\r\nHost: 127.0.0.1:9\r\n\r\n"}
      warned = call_json(tools, "fuzz_start", base.merge({"marks" => ["zzz", "b=2"]}).to_json)["marks_warning"].as_s
      warned.should contain(%("zzz": not found in the request))
      warned.should_not contain(%("b=2"))
      call_json(tools, "fuzz_start", base.merge({"marks" => ["1"]}).to_json)["marks_warning"].as_s
        .should contain(%("1" occurs))

      text, is_error = call_raw(tools, "fuzz_start", base.merge({"marks" => ["zzz"]}).to_json)
      is_error.should be_true
      text.should contain(%(none of 'marks' occurs in the request ("zzz")))

      # A repeated token is one mark, not a shadowed one beside a landed one.
      (call_json(tools, "fuzz_start", base.merge({"marks" => ["b=2", "b=2"]}).to_json)["marks_warning"]?.try(&.as_s) || "")
        .should_not contain("added no position")
      text, is_error = call_raw(tools, "fuzz_start", base.merge({"marks" => [""]}).to_json)
      is_error.should be_true
      text.should contain("'marks' has an empty token")
    end
  end
end

describe "MCP fuzz_status — a payload the scope refuses" do
  it "is in sent and blocked, and not in requests or the budget" do
    port = start_origin
    with_store do |store|
      scope = Gori::Scope.load(store)
      scope.add("include", "host", "127.0.0.1")
      scope.add("exclude", "string", "/admin")
      tools = tools_for(store)
      start = call_json(tools, "fuzz_start",
        {"template"     => "GET /§x§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
         "url"          => "http://127.0.0.1:#{port}",
         "payloads"     => %([{"list":["admin","admin/x","ko"]}]),
         "max_requests" => 2}.to_json)
      st = wait_fuzz_done(tools, start["job_id"].as_s)
      {st["status"].as_s, st["sent"].as_i, st["blocked"].as_i, st["requests"].as_i}.should eq({"done", 3, 2, 1})
      st["blocked_note"].as_s.should contain("not in `requests`")
      st["all_blocked"].as_bool.should be_false
    end
  end
end

# A row an agent can never see is a row that did not happen.
#
# `store_fuzz_result` keeps a result for six reasons now. It used to keep four, and the two it
# dropped were the two that carry a FAILURE:
#
#   * `chain_error` — a position's `¦chain` did not run on this payload, so the payload went
#     out UNTRANSFORMED: a different test than the caller declared. `Serialize.fuzz_result`
#     has a field and a paragraph for it, and no unmatched row could ever reach them.
#   * `error` — the scope-refused / dead-target / TLS-failure row. `fuzz_status` counts these
#     in `errors` and `blocked`, but a count names no PAYLOAD, so an agent could read
#     `errors: 40` with an empty `results` page and no way to ask which forty.
#
# The CLI prints both (`emit_fuzz_result`) and the TUI renders every row; MCP was the one
# surface where they vanished. `matched_only:true` is still there for a caller that wants only
# the matches — filtering is the caller's, not the store's.
describe "MCP fuzz_results — a failed row is stored, not silently dropped" do
  it "keeps an errored row against a dead origin, with its payload and reason" do
    probe = TCPServer.new("127.0.0.1", 0)
    port = probe.local_address.port
    probe.close
    with_store do |store|
      tools = tools_for(store)
      start = call_json(tools, "fuzz_start",
        {"template"       => "GET /?q=§x§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
         "url"            => "http://127.0.0.1:#{port}",
         "payloads"       => %([{"list":["a","b"]}]),
         "retries"        => 0,
         "allow_unscoped" => true}.to_json)
      job_id = start["job_id"].as_s
      100.times do
        sleep 0.02.seconds
        break unless call_json(tools, "fuzz_status", %({"job_id":#{job_id.to_json}}))["status"].as_s == "running"
      end

      st = call_json(tools, "fuzz_status", %({"job_id":#{job_id.to_json}}))
      st["errors"].as_i.should eq(2)
      st["stored_results"].as_i.should eq(2) # was 0 — the count said 2 errors and the page was empty

      rows = call_json(tools, "fuzz_results", %({"job_id":#{job_id.to_json}}))["results"].as_a
      rows.size.should eq(2)
      rows.each { |r| r["matched"].as_bool.should be_false }
      rows.map { |r| r["payloads"][0].as_s }.sort!.should eq(["a", "b"])
      rows.first["error"].as_s.should_not be_empty
      # …and the filter still filters: an agent asking for findings gets none of these.
      matched = call_json(tools, "fuzz_results", %({"job_id":#{job_id.to_json},"matched_only":true}))
      matched["returned"].as_i.should eq(0)
      matched["total_stored"].as_i.should eq(2)
    end
  end

  it "keeps an unmatched row whose ¦chain could not run on its payload" do
    port = start_origin
    with_store do |store|
      tools = tools_for(store)
      # `gzip-decompress` over a payload that is not gzip: the chain resolves fine at template
      # time (so `refuse_unrunnable_chains` lets the run start) and raises on THESE bytes, which
      # is exactly the per-payload case `chain_error` exists for. `filter: {status: "200"}`
      # makes every row unmatched, which is what used to erase them.
      start = call_json(tools, "fuzz_start",
        {"template"       => "GET /?q=§v¦gzip-decompress§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
         "url"            => "http://127.0.0.1:#{port}",
         "payloads"       => %([{"list":["notgzip"]}]),
         "filter"         => {"status" => "200"},
         "allow_unscoped" => true}.to_json)
      job_id = start["job_id"].as_s
      100.times do
        sleep 0.02.seconds
        break unless call_json(tools, "fuzz_status", %({"job_id":#{job_id.to_json}}))["status"].as_s == "running"
      end

      st = call_json(tools, "fuzz_status", %({"job_id":#{job_id.to_json}}))
      st["matched"].as_i.should eq(0)
      st["errors"].as_i.should eq(1) # a swallowed chain IS an error in the run's tally

      rows = call_json(tools, "fuzz_results", %({"job_id":#{job_id.to_json}}))["results"].as_a
      rows.size.should eq(1)
      rows[0]["matched"].as_bool.should be_false
      rows[0]["error"].raw.should be_nil # the SEND succeeded — distinct from `chain_error`
      rows[0]["chain_error"].as_s.should contain("gzip-decompress")
    end
  end
end

# …and a run's FAILURES must never crowd its FINDINGS out of the buffer.
#
# Rows are stored in send order under a hard `FUZZ_MAX_STORED` (10 000), so ONE shared FIFO
# lets a target that starts resetting — or a Sandbox that refuses every send — fill every slot
# with errored rows before the first match lands. `fuzz_results{matched_only:true}` would then
# return zero findings for a run that had them, with only `results_truncated` hinting at it:
# the same false-negative-that-reads-clean the widened keep-list exists to prevent, arriving
# from the other side. Non-matched rows get their own `FUZZ_MAX_STORED_UNMATCHED` sub-budget.
#
# Driven end to end against an origin that accepts and hangs up at once: the reset is
# immediate and involves no network, so a run wide enough to cross the sub-budget is still
# fast. Not a CLOSED port: a run whose first sends all fail to connect now stops itself
# (`Engine#check_unanswered`), and a reset is an origin that is there.
describe "MCP fuzz — failures cannot crowd matches out of the stored set" do
  it "stops storing errored rows at the unmatched sub-budget, not at the total cap" do
    posix_only!("an immediate reset; Windows spends about two seconds on each loopback failure")
    hangup = TCPServer.new("127.0.0.1", 0)
    port = hangup.local_address.port
    spawn do
      while conn = hangup.accept?
        conn.close
      end
    end
    cap = Gori::MCP::Tools::FUZZ_MAX_STORED_UNMATCHED
    # The sub-budget is what leaves room for the matches; a run of `cap + 5` failures must
    # stop at `cap` and NOT keep climbing toward FUZZ_MAX_STORED.
    cap.should be < Gori::MCP::Tools::FUZZ_MAX_STORED

    with_store do |store|
      tools = tools_for(store)
      start = call_json(tools, "fuzz_start",
        {"template"       => "GET /?q=§x§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
         "url"            => "http://127.0.0.1:#{port}",
         "payloads"       => %([{"numbers":"1-#{cap + 5}"}]),
         "concurrency"    => 50,
         "retries"        => 0,
         "allow_unscoped" => true}.to_json)
      job_id = start["job_id"].as_s
      start["total"].as_i.should eq(cap + 5)

      done = false
      600.times do
        sleep 0.05.seconds
        next if call_json(tools, "fuzz_status", %({"job_id":#{job_id.to_json}}))["status"].as_s == "running"
        done = true
        break
      end
      done.should be_true

      st = call_json(tools, "fuzz_status", %({"job_id":#{job_id.to_json}}))
      st["sent"].as_i.should eq(cap + 5)
      st["stored_results"].as_i.should eq(cap) # …and NOT cap + 5
      st["results_truncated"].as_bool.should be_true
    ensure
      hangup.close
    end
  end
end

module Gori::MCP
  class Tools
    def __store_fuzz_result(fjob : FuzzJob, r : Fuzz::Result) : Nil
      store_fuzz_result(fjob, r, nil, nil)
    end

    def __drain_fuzz_event(fjob : FuzzJob, ev : Fuzz::Event) : Nil
      drain_fuzz_event(fjob, ev, Fuzz::HistoryRecord::Batch({Fuzz::Result, String}).new(store, ->(_ex : Exception) { nil }))
    end

    def __register_fuzz_job(fjob : FuzzJob) : Nil
      @jobs[fjob.id] = fjob
    end

    def __db_path : String?
      @db_path
    end
  end
end

private class NullFuzzBackend < Gori::Fuzz::Backend
  def origin : Gori::Fuzz::Origin
    Gori::Fuzz::Origin.new("http", "h", 80)
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    raise "not sent"
  end
end

describe "MCP fuzz — the stop row survives a spent unmatched budget" do
  it "stores an unmatched stop_hit row after the unmatched sub-budget is full" do
    with_store do |store|
      tools = tools_for(store)
      cfg = Gori::Fuzz::Config.new
      gen = Gori::Fuzz::Generator.new(Gori::Fuzz::Template.parse("GET / HTTP/1.1\r\nHost: h\r\n\r\n"), [] of Gori::Fuzz::PayloadSet, cfg)
      engine = Gori::Fuzz::Engine.new(gen, Gori::Fuzz::Matcher.new, NullFuzzBackend.new, cfg)
      audit = Gori::MCP::Tools::JobAudit.new("http://h:80", nil, 1, nil, 0_i64)
      fjob = Gori::MCP::Tools::FuzzJob.new("j", 1_i64, engine, :none, Gori::Fuzz::Origin.new("http", "h", 80), false, audit)
      fjob.unmatched_stored = Gori::MCP::Tools::FUZZ_MAX_STORED_UNMATCHED

      errored = Gori::Fuzz::Result.new(0_i64, ["a"], nil, nil, 0_i64, 0, 0, 1_i64, "refused", false, false, nil)
      tools.__store_fuzz_result(fjob, errored)
      fjob.results.should be_empty
      fjob.truncated?.should be_true

      stop = Gori::Fuzz::Result.new(1_i64, ["b"], nil, 200, 2_i64, 1, 1, 1_i64, nil, false, false, nil, stop_hit: true)
      tools.__store_fuzz_result(fjob, stop)
      fjob.results.map(&.index).should eq([1_i64])
    end
  end
end

describe "MCP fuzz — the live stop_index follows the terminal status (#1270)" do
  it "names the stop row on condition_met and none on a job that landed :error" do
    with_store do |store|
      tools = tools_for(store)
      job = ->(id : String) {
        cfg = Gori::Fuzz::Config.new
        gen = Gori::Fuzz::Generator.new(Gori::Fuzz::Template.parse("GET / HTTP/1.1\r\nHost: h\r\n\r\n"), [] of Gori::Fuzz::PayloadSet, cfg)
        engine = Gori::Fuzz::Engine.new(gen, Gori::Fuzz::Matcher.new, NullFuzzBackend.new, cfg)
        audit = Gori::MCP::Tools::JobAudit.new("http://h:80", nil, 1, nil, 0_i64)
        Gori::MCP::Tools::FuzzJob.new(id, 3_i64, engine, :none, Gori::Fuzz::Origin.new("http", "h", 80), false, audit)
      }
      done = Gori::Fuzz::DoneEvent.new(Gori::Fuzz::Progress.new(2_i64, 3_i64, 2_i64, 0_i64), true,
        "reached 2 matches on result 1 after 2 sent", 1_i64)

      met = job.call("met")
      tools.__drain_fuzz_event(met, done)
      met.status.should eq(:condition_met)
      met.stop_index.should eq(1_i64)

      errored = job.call("errored")
      tools.__drain_fuzz_event(errored, Gori::Fuzz::ErrorEvent.new("setup failed"))
      tools.__drain_fuzz_event(errored, done)
      errored.status.should eq(:error)
      errored.stop_index.should be_nil
    end
  end
end

describe "MCP fuzz — a live job's results page in index order (#1432)" do
  it "lists a concurrent run's rows by index, not as they completed" do
    with_store do |store|
      tools = tools_for(store)
      cfg = Gori::Fuzz::Config.new
      gen = Gori::Fuzz::Generator.new(Gori::Fuzz::Template.parse("GET / HTTP/1.1\r\nHost: h\r\n\r\n"), [] of Gori::Fuzz::PayloadSet, cfg)
      engine = Gori::Fuzz::Engine.new(gen, Gori::Fuzz::Matcher.new, NullFuzzBackend.new, cfg)
      audit = Gori::MCP::Tools::JobAudit.new("http://h:80", nil, 1, nil, 0_i64)
      fjob = Gori::MCP::Tools::FuzzJob.new("fz_order", 8_i64, engine, :none,
        Gori::Fuzz::Origin.new("http", "h", 80), false, audit, tools.__db_path)
      tools.__register_fuzz_job(fjob)
      [1, 2, 0, 4, 3, 6, 5, 7].each do |i|
        # #4 is a failed send: kept for its fault, but not a match.
        tools.__store_fuzz_result(fjob, Gori::Fuzz::Result.new(i.to_i64, ["p#{i}"], nil, 200, 1_i64,
          1, 1, 1_i64, i == 4 ? "refused" : nil, i != 4, false, nil).tap { |r| fjob.clusters.add(r) })
      end

      page = ->(args : String) {
        call_json(tools, "fuzz_results", args)["results"].as_a.map(&.["index"].as_i)
      }
      page.call(%({"job_id":"fz_order"})).should eq((0..7).to_a)
      page.call(%({"job_id":"fz_order","offset":2,"limit":3})).should eq([2, 3, 4])
      page.call(%({"job_id":"fz_order","matched_only":true})).should eq([0, 1, 2, 3, 5, 6, 7])

      # One cluster's members page the same way.
      shape = Gori::Fuzz::Shape.hex(Gori::Fuzz::Clusters.key(fjob.results.first)[0])
      members = call_json(tools, "fuzz_results", %({"job_id":"fz_order","cluster":#{shape.to_json}}))
      members["results"].as_a.map(&.["index"].as_i).should eq([0, 1, 2, 3, 5, 6, 7])
    end
  end

  # Index order over a set still growing out of order: a row landing BELOW an offset already
  # read shifted every later row, so the next page repeated one and the lowest was never seen.
  # A live job now pages only the indices that have all completed, and says how many it holds.
  it "pages a live run only up to the lowest index still in flight" do
    with_store do |store|
      tools = tools_for(store)
      cfg = Gori::Fuzz::Config.new
      gen = Gori::Fuzz::Generator.new(Gori::Fuzz::Template.parse("GET / HTTP/1.1\r\nHost: h\r\n\r\n"), [] of Gori::Fuzz::PayloadSet, cfg)
      engine = Gori::Fuzz::Engine.new(gen, Gori::Fuzz::Matcher.new, NullFuzzBackend.new, cfg)
      audit = Gori::MCP::Tools::JobAudit.new("http://h:80", nil, 1, nil, 0_i64)
      fjob = Gori::MCP::Tools::FuzzJob.new("fz_live", 6_i64, engine, :none,
        Gori::Fuzz::Origin.new("http", "h", 80), false, audit, tools.__db_path)
      tools.__register_fuzz_job(fjob)
      land = ->(i : Int32) {
        tools.__store_fuzz_result(fjob, Gori::Fuzz::Result.new(i.to_i64, ["p#{i}"], nil, 200, 1_i64,
          1, 1, 1_i64, nil, true, false, nil).tap { |r| fjob.clusters.add(r) })
      }
      read = ->(args : String) { call_json(tools, "fuzz_results", args) }

      [1, 2].each { |i| land.call(i) }
      first = read.call(%({"job_id":"fz_live"}))
      first["results"].as_a.should be_empty # #0 is still in flight
      first["rows_pending"].as_i.should eq(2)
      first["has_more"].as_bool.should be_false
      # Nothing more NOW, but the job runs on: the next poll continues from here.
      first["next_offset"].as_i.should eq(0)

      # Walked by next_offset alone, each read continues exactly where the last one ended.
      land.call(0)
      p1 = read.call(%({"job_id":"fz_live","limit":2}))
      p1["results"].as_a.map(&.["index"].as_i).should eq([0, 1])
      p1["has_more"].as_bool.should be_true
      [5, 3].each { |i| land.call(i) }
      # #4 is outstanding: offset 2 sees 2 and 3, never a reshuffled 1.
      p2 = read.call(%({"job_id":"fz_live","offset":#{p1["next_offset"]}}))
      p2["results"].as_a.map(&.["index"].as_i).should eq([2, 3])
      p2["next_offset"].as_i.should eq(4)
      land.call(4)
      p3 = read.call(%({"job_id":"fz_live","offset":#{p2["next_offset"]}}))
      p3["results"].as_a.map(&.["index"].as_i).should eq([4, 5])

      # A finished job pages everything, held rows or not, and then says there is no more.
      land.call(7)
      fjob.status = :done
      done = read.call(%({"job_id":"fz_live","offset":4}))
      done["results"].as_a.map(&.["index"].as_i).should eq([4, 5, 7])
      done.as_h.has_key?("rows_pending").should be_false
      done["next_offset"].raw.should be_nil
    end
  end

  # A cluster's member page pages the same done prefix, so it keeps `next_offset` set while
  # the job runs, as `fuzz_results` does; it had dropped it to null with has_more:false.
  it "walks a live cluster's members by next_offset alone, null once the job is done" do
    with_store do |store|
      tools = tools_for(store)
      cfg = Gori::Fuzz::Config.new
      gen = Gori::Fuzz::Generator.new(Gori::Fuzz::Template.parse("GET / HTTP/1.1\r\nHost: h\r\n\r\n"), [] of Gori::Fuzz::PayloadSet, cfg)
      engine = Gori::Fuzz::Engine.new(gen, Gori::Fuzz::Matcher.new, NullFuzzBackend.new, cfg)
      audit = Gori::MCP::Tools::JobAudit.new("http://h:80", nil, 1, nil, 0_i64)
      fjob = Gori::MCP::Tools::FuzzJob.new("fz_cl_live", 6_i64, engine, :none,
        Gori::Fuzz::Origin.new("http", "h", 80), false, audit, tools.__db_path)
      tools.__register_fuzz_job(fjob)
      land = ->(i : Int32) {
        tools.__store_fuzz_result(fjob, Gori::Fuzz::Result.new(i.to_i64, ["p#{i}"], nil, 200, 1_i64,
          1, 1, 1_i64, nil, true, false, nil).tap { |r| fjob.clusters.add(r) })
      }
      [0, 1].each { |i| land.call(i) }
      shape = Gori::Fuzz::Shape.hex(Gori::Fuzz::Clusters.key(fjob.results.first)[0])
      read = ->(offset : JSON::Any | Int32) {
        call_json(tools, "fuzz_results", %({"job_id":"fz_cl_live","cluster":#{shape.to_json},"offset":#{offset}}))
      }

      p1 = read.call(0)
      p1["results"].as_a.map(&.["index"].as_i).should eq([0, 1])
      p1["has_more"].as_bool.should be_false
      p1["next_offset"].as_i.should eq(2) # the job runs on: the next poll continues here
      [2, 3].each { |i| land.call(i) }
      p2 = read.call(p1["next_offset"])
      p2["results"].as_a.map(&.["index"].as_i).should eq([2, 3])
      p2["next_offset"].as_i.should eq(4)

      fjob.status = :done
      done = read.call(p2["next_offset"])
      done["results"].as_a.should be_empty
      done["job_complete"].as_bool.should be_true
      done["next_offset"].raw.should be_nil
    end
  end

  it "walks a live run cut by the reply budget by next_offset, every row once" do
    with_store do |store|
      tools = tools_for(store)
      cfg = Gori::Fuzz::Config.new
      gen = Gori::Fuzz::Generator.new(Gori::Fuzz::Template.parse("GET / HTTP/1.1\r\nHost: h\r\n\r\n"), [] of Gori::Fuzz::PayloadSet, cfg)
      engine = Gori::Fuzz::Engine.new(gen, Gori::Fuzz::Matcher.new, NullFuzzBackend.new, cfg)
      audit = Gori::MCP::Tools::JobAudit.new("http://h:80", nil, 1, nil, 0_i64)
      fjob = Gori::MCP::Tools::FuzzJob.new("fz_cut", 81_i64, engine, :none,
        Gori::Fuzz::Origin.new("http", "h", 80), false, audit, tools.__db_path)
      tools.__register_fuzz_job(fjob)
      (0...80).each do |i|
        tools.__store_fuzz_result(fjob, Gori::Fuzz::Result.new(i.to_i64, ["#{i}:#{"x" * 1500}"], nil, 200, 1_i64,
          1, 1, 1_i64, nil, true, false, nil).tap { |r| fjob.clusters.add(r) })
      end
      cut_seen = false
      seen = [] of Int32
      offset = 0
      loop do
        page = call_json(tools, "fuzz_results", %({"job_id":"fz_cut","limit":1000,"offset":#{offset}}))
        cut_seen ||= page["cut_by"]? == "bytes"
        seen.concat(page["results"].as_a.map(&.["index"].as_i))
        break unless page["has_more"].as_bool
        offset = page["next_offset"].as_i
      end
      cut_seen.should be_true
      seen.should eq((0...80).to_a)
    end
  end
end

# Named extractors (#1592): one value per extractor per row, keyed by label, a sensitive one
# masked unless the caller asked, and the run's specs on the saved record.
private def start_extract_origin : Int32
  origin = TCPServer.new("127.0.0.1", 0)
  port = origin.local_address.port
  spawn do
    while conn = origin.accept?
      Gori::Proxy::Codec::Http1.read_head(conn)
      body = %({"id":7,"code":"E42"})
      conn << "HTTP/1.1 200 OK\r\nX-Request-Id: r1\r\nSet-Cookie: sid=abc\r\n" \
              "Content-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n" << body
      conn.flush
      conn.close
    end
  end
  port
end

describe "MCP fuzz_start extractors (#1592)" do
  it "carries every extractor's value, masks a cookie unless include_sensitive, and saves the specs" do
    port = start_extract_origin
    with_store do |store|
      tools = tools_for(store)
      base = {
        "template"       => "GET /?q=§x§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
        "url"            => "http://127.0.0.1:#{port}",
        "payloads"       => %([{"list":["a"]}]),
        "allow_unscoped" => true,
        "save_results"   => true,
        "extract"        => %("code":"(\\w+)"),
        "extractors"     => ["RID=header:x-request-id", "cookie:sid", "jsonpath:id"],
      }
      job = call_json(tools, "fuzz_start", base.to_json)["job_id"].as_s
      wait_fuzz_done(tools, job)
      row = call_json(tools, "fuzz_results", {job_id: job}.to_json)["results"][0]
      row["extracted"].as_s.should eq("E42")
      row["extracts"].as_h.transform_values(&.as_s).should eq({
        "extracted" => "E42", "RID" => "r1", "sid" => "[REDACTED]", "id" => "7",
      })

      run_id = store.fuzz_runs.first.id
      saved = call_json(tools, "get_fuzz_run", {run_id: run_id}.to_json)
      saved["run"]["extractors"].as_a.map(&.as_s).should eq([%(extracted=regex:"code":"(\\w+)"), "RID=header:x-request-id", "cookie:sid", "jsonpath:id"])
      saved["results"][0]["extracts"]["sid"].as_s.should eq("[REDACTED]")
      open = call_json(tools, "get_fuzz_run", {run_id: run_id, include_sensitive: true}.to_json)
      open["results"][0]["extracts"]["sid"].as_s.should eq("abc")

      job = call_json(tools, "fuzz_start", base.merge({"include_sensitive" => true, "save_results" => false}).to_json)["job_id"].as_s
      wait_fuzz_done(tools, job)
      call_json(tools, "fuzz_results", {job_id: job}.to_json)["results"][0]["extracts"]["sid"].as_s.should eq("abc")
    end
  end

  it "masks `extracted` too when extractor 0 is a cookie" do
    port = start_extract_origin
    with_store do |store|
      tools = tools_for(store)
      job = call_json(tools, "fuzz_start", {
        "template"       => "GET /?q=§x§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
        "url"            => "http://127.0.0.1:#{port}",
        "payloads"       => %([{"list":["a"]}]),
        "allow_unscoped" => true,
        "extractors"     => ["cookie:sid"],
      }.to_json)["job_id"].as_s
      wait_fuzz_done(tools, job)
      call_json(tools, "fuzz_results", {job_id: job}.to_json)["results"][0]["extracted"].as_s.should eq("[REDACTED]")
    end
  end

  it "refuses a request-side, malformed or oversized extractor list before sending" do
    with_store do |store|
      tools = tools_for(store)
      base = {
        "template"       => "GET /?q=§x§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
        "url"            => "http://127.0.0.1:1",
        "payloads"       => %([{"list":["a"]}]),
        "allow_unscoped" => true,
      }
      [["req:header:authorization"], ["bogus:x"], ["regex:x{2,1}"],
       Array.new(Gori::DisplayColumns::MAX_COLUMNS + 1) { |i| "header:h#{i}" }].each do |specs|
        r = tools.call("fuzz_start", JSON.parse(base.merge({"extractors" => specs}).to_json))
        r.is_error.should be_true
        r.error_code.should eq("INVALID_ARGUMENT")
      end
      store.fuzz_runs.should be_empty
    end
  end
end

# The client going away (EOF on stdin) ends the process. A `save_results` run still in flight
# used to stay `running` in the project forever, with `sent` never written.
describe "MCP fuzz_start{save_results} when the client disconnects" do
  it "closes the saved run as stopped" do
    origin = TCPServer.new("127.0.0.1", 0)
    port = origin.local_address.port
    spawn do
      while conn = origin.accept?
        Gori::Proxy::Codec::Http1.read_head(conn)
        sleep 2.seconds # never answers within the run's timeout
        conn.close
      end
    end
    with_store do |store|
      call = {"jsonrpc" => "2.0", "id" => 1, "method" => "tools/call", "params" => {
        "name" => "fuzz_start", "arguments" => {
          "template" => "GET /?q=§x§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", "url" => "http://127.0.0.1:#{port}",
          "payloads" => [{"list" => ["a", "b", "c"]}], "concurrency" => 1, "timeout_ms" => 500,
          "save_results" => true, "allow_unscoped" => true,
        },
      }}.to_json
      mcp_tool_payload(mcp_drive(store, call, verify_upstream: false)[0])["job_id"].as_s.should_not be_empty
      store.fuzz_runs.first.status.should eq("stopped")
    end
    origin.close
  end
end

module Gori::MCP
  class Tools
    def __drain_fuzz_events(fjob : FuzzJob, events : Array(Fuzz::Event)) : Nil
      history = Fuzz::HistoryRecord::Batch({Fuzz::Result, String}).new(store, ->(_ex : Exception) { nil })
      events.each { |ev| drain_fuzz_event(fjob, ev, history) }
    end
  end
end

# A finished job pages metrics, never bytes (History and the saved run hold those), yet every
# stored row kept its head, body, request and wire: 4,000 rows of 256 KB pinned +1 GB per job,
# for as long as the job is retained.
describe "MCP fuzz — a stored row keeps its metrics, not its captured bytes" do
  head = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n".to_slice
  req = "GET /?q=a HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
  rows = ->(cap_body : Bytes) {
    [
      Gori::Fuzz::Result.new(0_i64, ["a"], nil, 200, 9_i64, 1, 1, 10_i64, nil, true, false, nil,
        head: head, body: "<p>a</p>\n".to_slice, request: req, wire: req),
      # Short, and gori kept reading until the origin closed.
      Gori::Fuzz::Result.new(1_i64, ["b"], nil, 200, 3_i64, 1, 0, 10_i64, nil, true, true, nil,
        head: head, body: "<p>".to_slice, request: req, wire: req),
      # Cut at the capture ceiling, which the matcher marks on the row.
      Gori::Fuzz::Result.new(2_i64, ["c"], nil, 200, cap_body.size.to_i64, 1, 0, 10_i64, nil, true, true, nil,
        head: head, body: cap_body, request: req, wire: req, bounded: Gori::Fuzz::Result::CAPPED),
    ]
  }

  {"record_history" => :all, "save_results" => :none}.each do |mode, record|
    it "answers fuzz_results as before and holds no bytes (#{mode})" do
      with_store do |store|
        tools = tools_for(store)
        cfg = Gori::Fuzz::Config.new
        gen = Gori::Fuzz::Generator.new(Gori::Fuzz::Template.parse("GET / HTTP/1.1\r\nHost: h\r\n\r\n"), [] of Gori::Fuzz::PayloadSet, cfg)
        engine = Gori::Fuzz::Engine.new(gen, Gori::Fuzz::Matcher.new, NullFuzzBackend.new, cfg)
        audit = Gori::MCP::Tools::JobAudit.new("http://h:80", nil, 1, nil, 0_i64)
        fjob = Gori::MCP::Tools::FuzzJob.new("fz_bytes_#{mode}", 3_i64, engine, record,
          Gori::Fuzz::Origin.new("http", "h", 80), false, audit, tools.__db_path)
        if mode == "save_results"
          fjob.persistence = Gori::Fuzz::Persistence.new(store, Gori::Fuzz::SavedRunMeta.new(nil, "http://h:80", "sniper", 3_i64))
        end
        tools.__register_fuzz_job(fjob)
        sent = rows.call(Bytes.new(Gori::Proxy::Codec::Body::CAPTURE_READ_MAX, 'x'.ord.to_u8))
        events = sent.map { |r| Gori::Fuzz::ResultEvent.new(r).as(Gori::Fuzz::Event) }
        events << Gori::Fuzz::DoneEvent.new(Gori::Fuzz::Progress.new(3_i64, 3_i64, 3_i64, 0_i64), false)
        tools.__drain_fuzz_events(fjob, events)

        got = call_json(tools, "fuzz_results", %({"job_id":#{fjob.id.to_json}}))["results"].as_a
        got.size.should eq(3)
        got.each_with_index do |row, i|
          flow_id = row["flow_id"]?.try(&.as_i64?)
          (flow_id.nil?).should eq(mode == "save_results")
          want = JSON.build { |j| Gori::MCP::Serialize.fuzz_result(j, sent[i], flow_id) }
          row.to_json.should eq(JSON.parse(want).to_json)
        end
        got[1]["incomplete_reason"].as_s.should contain("origin closed")
        got[2]["incomplete_reason"].as_s.should contain("capture ceiling")

        kept = fjob.results.sort_by(&.index)
        kept.each { |r| {r.head, r.body, r.request, r.wire}.should eq({nil, nil, nil, nil}) }
      end
    end
  end

  it "leaves the saved run's bytes whole" do
    with_store do |store|
      tools = tools_for(store)
      cfg = Gori::Fuzz::Config.new
      gen = Gori::Fuzz::Generator.new(Gori::Fuzz::Template.parse("GET / HTTP/1.1\r\nHost: h\r\n\r\n"), [] of Gori::Fuzz::PayloadSet, cfg)
      engine = Gori::Fuzz::Engine.new(gen, Gori::Fuzz::Matcher.new, NullFuzzBackend.new, cfg)
      audit = Gori::MCP::Tools::JobAudit.new("http://h:80", nil, 1, nil, 0_i64)
      fjob = Gori::MCP::Tools::FuzzJob.new("fz_saved", 3_i64, engine, :none,
        Gori::Fuzz::Origin.new("http", "h", 80), false, audit, tools.__db_path)
      persistence = Gori::Fuzz::Persistence.new(store, Gori::Fuzz::SavedRunMeta.new(nil, "http://h:80", "sniper", 3_i64))
      fjob.persistence = persistence
      sent = rows.call("tiny".to_slice)
      events = sent.map { |r| Gori::Fuzz::ResultEvent.new(r).as(Gori::Fuzz::Event) }
      tools.__drain_fuzz_events(fjob, events)
      persistence.finish(3_i64, 3_i64, 0_i64, "done").should be_true
      saved = store.get_fuzz_result(persistence.run_id, 0_i64).not_nil!
      saved.response_body.should eq("<p>a</p>\n".to_slice)
      saved.request.should eq(req)
    end
  end
end

# A closed port answered every payload with `connect failed`, and fuzz_status said
# `status:"done", error:null` plus a match_note claiming every response counted as matched.
describe "MCP fuzz_status on a run where every send failed" do
  it "names all_failed and the error class, and drops the match_note" do
    dead = TCPServer.new("127.0.0.1", 0)
    port = dead.local_address.port
    dead.close
    with_store do |store|
      tools = tools_for(store)
      start = call_json(tools, "fuzz_start",
        {"template" => "GET /?q=§x§ HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\n\r\n",
         "url" => "http://127.0.0.1:#{port}", "allow_unscoped" => true, "retries" => 0,
         "payloads" => [{"list" => ["a", "b", "c"]}]}.to_json)
      st = wait_fuzz_done(tools, start["job_id"].as_s)
      st["status"].as_s.should eq("done")
      st["incomplete_reason"].as_s?.should eq("all_failed")
      st["first_error_class"].as_s?.should_not be_nil
      st["match_note"]?.should be_nil
    end
  end
end

describe "MCP fuzz params" do
  it "marks the named parameter, and refuses a name the request does not carry" do
    with_store do |store|
      tools = tools_for(store)
      base = {"template" => "GET /?q=1&page=1 HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
              "url" => "http://127.0.0.1:9", "payloads" => [{"list" => ["a"]}]}
      made = call_json(tools, "create_fuzzer", base.merge({"params" => ["q"]}).to_json)
      made["total"].as_i.should eq(1)
      text, err = call_raw(tools, "fuzz_start", base.merge({"params" => ["nope"], "allow_unscoped" => true}).to_json)
      err.should be_true
      text.should start_with(%(no query, cookie or body parameter is named "nope"))
    end
  end
end

# Echoes the decoded `q` into an HTML page, unescaped, and answers a `sleep` payload late.
private def start_echo_origin : Int32
  origin = TCPServer.new("127.0.0.1", 0)
  port = origin.local_address.port
  spawn do
    while conn = origin.accept?
      spawn_echo(conn)
    end
  end
  port
end

private def spawn_echo(conn : TCPSocket) : Nil
  spawn do
    head = String.new(Gori::Proxy::Codec::Http1.read_head(conn) || Bytes.empty)
    q = URI::Params.parse(head.split(' ')[1].partition('?')[2])["q"]? || ""
    sleep 1.2.seconds if q.includes?("sleep")
    body = "<p>No results for #{q}</p>"
    conn << "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n" << body
    conn.close
  rescue IO::Error
  end
end

describe "MCP fuzz — what the counts do not say" do
  it "reports what auto-calibration dropped and kept, and the slowest row, on both reads" do
    port = start_echo_origin
    with_store do |store|
      tools = tools_for(store)
      args = {"template" => "GET /?q=§x§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", "url" => "http://127.0.0.1:#{port}",
              "allow_unscoped" => true, "auto_calibrate" => true,
              "payloads" => [{"list" => ["a", "b", "c", "d", "sleep", "<svg onload=alert(1)>"]}]}
      job_id = call_json(tools, "fuzz_start", args.to_json)["job_id"].as_s
      st = wait_fuzz_done(tools, job_id)
      st["matched"].as_i.should eq(1)
      page = call_json(tools, "fuzz_results", {job_id: job_id}.to_json)
      page["results"].as_a.map(&.["payloads"][0].as_s).should eq(["<svg onload=alert(1)>"])
      [st, page].each do |doc|
        {doc["calibrated_out"], doc["raw_echoes_kept"]}.should eq({5, 1})
        doc["calibration_note"].as_s.should contain("kept 1 that echoes its payload unescaped")
        doc["slowest"]["index"].as_i.should eq(4)
        doc["slowest"]["payloads"].should eq(["sleep"])
        doc["slowest"]["timed_out"].as_bool.should be_false
        doc["slowest"]["duration_us"].as_i.should be > 1_000_000
      end
    end
  end

  it "adds none of it to a run where nothing happened" do
    port = start_echo_origin
    with_store do |store|
      tools = tools_for(store)
      args = {"template" => "GET /?q=§x§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", "url" => "http://127.0.0.1:#{port}",
              "allow_unscoped" => true, "payloads" => [{"list" => ["a", "b", "c", "d", "e", "f"]}]}
      st = wait_fuzz_done(tools, call_json(tools, "fuzz_start", args.to_json)["job_id"].as_s)
      ["calibrated_out", "raw_echoes_kept", "calibration_note", "slowest"].each { |k| st[k]?.should be_nil, k }
    end
  end
end

module Gori::MCP
  class Tools
    def __trim_fuzz_rows(cap : Int64) : Nil
      trim_fuzz_rows(cap)
    end
  end
end

# A hundred finished jobs are kept, and each may hold 64 MB of payloads and extracted values.
describe "MCP fuzz — what the finished jobs' rows hold together" do
  finished = ->(store : Gori::Store, tools : Gori::MCP::Tools, id : String, ended : Int64?, saved : Bool) {
    cfg = Gori::Fuzz::Config.new
    gen = Gori::Fuzz::Generator.new(Gori::Fuzz::Template.parse("GET / HTTP/1.1\r\nHost: h\r\n\r\n"), [] of Gori::Fuzz::PayloadSet, cfg)
    engine = Gori::Fuzz::Engine.new(gen, Gori::Fuzz::Matcher.new, NullFuzzBackend.new, cfg)
    audit = Gori::MCP::Tools::JobAudit.new("http://h:80", nil, 1, nil, 0_i64)
    job = Gori::MCP::Tools::FuzzJob.new(id, 2_i64, engine, :none,
      Gori::Fuzz::Origin.new("http", "h", 80), false, audit, tools.__db_path)
    job.persistence = Gori::Fuzz::Persistence.new(store, Gori::Fuzz::SavedRunMeta.new(nil, "http://h:80", "sniper", 2_i64)) if saved
    tools.__register_fuzz_job(job)
    2.times do |i|
      row = Gori::Fuzz::Result.new(i.to_i64, ["p" * 5000], nil, 200, 1_i64, 1, 1, 1_i64, i == 0 ? "Connection refused" : nil, i == 1, false, nil)
      job.clusters.add(row)
      tools.__store_fuzz_result(job, row)
    end
    if ended
      job.status = :done
      job.ended_at_ms = ended
      job.finalized = true
      job.sent = 2
      job.matched = 1
    end
    job
  }

  it "lets go of the longest-finished rows first, and says so" do
    with_store do |store|
      tools = tools_for(store)
      late = finished.call(store, tools, "late", 300_i64, false)
      live = finished.call(store, tools, "live", nil, false)
      early = finished.call(store, tools, "early", 100_i64, true)
      middle = finished.call(store, tools, "middle", 200_i64, false)
      tools.__trim_fuzz_rows(late.retained_bytes * 3)
      [late, live, early, middle].none?(&.results_emptied?).should be_true
      tools.__trim_fuzz_rows(late.retained_bytes * 2)
      [late, live, early, middle].map(&.results_emptied?).should eq([false, false, true, false])

      status = call_json(tools, "fuzz_status", %({"job_id":"early"}))
      {status["sent"].as_i, status["matched"].as_i, status["stored_results"].as_i, status["results_truncated"].as_bool}
        .should eq({2, 1, 0, true})
      note = "get_fuzz_run{run_id:#{early.persistence.not_nil!.run_id}} pages them"
      status["results_emptied"].as_s.should contain(note)
      page = call_json(tools, "fuzz_results", %({"job_id":"early"}))
      page["results"].as_a.should be_empty
      page["results_emptied"].as_s.should contain(note)
      # The clusters were counted as the run went, and stay.
      clusters = call_json(tools, "fuzz_results", %({"job_id":"early","clusters":true}))
      clusters["clusters"].as_a.sum(&.["count"].as_i).should eq(2)
      clusters["results_emptied"].as_s.should contain(note)
      id = clusters["clusters"].as_a.first["id"].as_s
      matched = clusters["clusters"].as_a.find!(&.["matched"].as_i.>(0))["id"].as_s
      call_json(tools, "fuzz_results", %({"job_id":"early","cluster":"#{id}"}))["members_note"].as_s.should contain(note)
      # An empty page of a cluster that has matches read as "no matches".
      call_json(tools, "fuzz_results", %({"job_id":"early","cluster":"#{matched}","matched_only":true}))["members_note"]
        .as_s.should contain(note)
      early.first_error_class.should_not be_nil

      call_json(tools, "fuzz_results", %({"job_id":"middle"})).as_h.has_key?("results_emptied").should be_false
      tools.__trim_fuzz_rows(late.retained_bytes)
      call_json(tools, "fuzz_status", %({"job_id":"middle"}))["results_emptied"].as_s.should contain("save_results:true")
      live.results.size.should eq(2)
    end
  end

  it "stops storing a job's rows at its own share, long values included" do
    with_store do |store|
      tools = tools_for(store)
      job = finished.call(store, tools, "wide", nil, false)
      page = "x" * (16 * 1024 * 1024)
      8.times do |i|
        tools.__store_fuzz_result(job, Gori::Fuzz::Result.new(i.to_i64 + 2, [page], nil, 200, 1_i64, 1, 1, 1_i64, nil, true, false, nil))
      end
      job.truncated?.should be_true
      job.results.size.should eq(6)
    end
  end
end

private def live_fuzz_job(tools : Gori::MCP::Tools, id : String, total : Int64, save : Gori::Fuzz::Persistence? = nil) : Gori::MCP::Tools::FuzzJob
  cfg = Gori::Fuzz::Config.new
  gen = Gori::Fuzz::Generator.new(Gori::Fuzz::Template.parse("GET / HTTP/1.1\r\nHost: h\r\n\r\n"), [] of Gori::Fuzz::PayloadSet, cfg)
  engine = Gori::Fuzz::Engine.new(gen, Gori::Fuzz::Matcher.new, NullFuzzBackend.new, cfg)
  job = Gori::MCP::Tools::FuzzJob.new(id, total, engine, :none, Gori::Fuzz::Origin.new("http", "h", 80), false,
    Gori::MCP::Tools::JobAudit.new("http://h:80", nil, 1, nil, 0_i64), tools.__db_path)
  job.persistence = save
  tools.__register_fuzz_job(job)
  job
end

# `get_fuzz_run` read the stored rows of a run still going by offset, and they are stored as they
# land: a page later a lower index had pushed every row one along.
describe "MCP get_fuzz_run on a run still going" do
  it "pages only the rows nothing can land below, and the members of a cluster alike" do
    with_store do |store|
      tools = tools_for(store)
      save = Gori::Fuzz::Persistence.new(store, Gori::Fuzz::SavedRunMeta.new(nil, "http://h:80", "sniper", 5_i64), batch_size: 1)
      job = live_fuzz_job(tools, "fz_going", 5_i64, save)
      row = ->(i : Int32) { Gori::Fuzz::Result.new(i.to_i64, ["p#{i}"], nil, 200, 1_i64, 1, 1, 1_i64, nil, true, false, nil) }
      land = ->(i : Int32) do
        save.append(row.call(i)).should be_true
        sleep 5.milliseconds # its batch of one commits
      end
      read = ->(more : String) { call_json(tools, "get_fuzz_run", %({"run_id":#{save.run_id}#{more}})) }

      [1, 2].each { |i| land.call(i) }
      first = read.call("")
      first["results"].as_a.should be_empty
      first["next_offset"].as_i.should eq(0)
      first["run"]["stored_results"].as_i.should eq(2)
      land.call(0)
      page = read.call(%(,"limit":2))
      page["results"].as_a.map(&.["index"].as_i).should eq([0, 1])
      land.call(4)
      rest = read.call(%(,"offset":2))
      rest["results"].as_a.map(&.["index"].as_i).should eq([2])
      rest["next_offset"].as_i.should eq(3)
      cluster = read.call(%(,"clusters":true))["clusters"][0]["id"].as_s
      read.call(%(,"cluster":"#{cluster}"))["results"].as_a.map(&.["index"].as_i).should eq([0, 1, 2])

      land.call(3)
      save.finish(5_i64, 5_i64, 0_i64, "done").should be_true
      job.status = :done
      done = read.call(%(,"offset":3))
      done["results"].as_a.map(&.["index"].as_i).should eq([3, 4])
      done["next_offset"].raw.should be_nil
      done["paging_note"]?.should be_nil
    end
  end

  it "says so when another gori writes the run, whose order it cannot know" do
    with_store do |store|
      tools = tools_for(store)
      run = store.insert_fuzz_run(nil, "http://h", "sniper", 3_i64, status: "running")
      call_json(tools, "get_fuzz_run", %({"run_id":#{run}}))["paging_note"].as_s.should contain("another gori is writing this run")
      store.finish_fuzz_run(run, 0_i64, 0_i64, 0_i64, "done")
      call_json(tools, "get_fuzz_run", %({"run_id":#{run}}))["paging_note"]?.should be_nil
    end
  end
end

# One 1 MB wordlist line made every page that held its row a 1 MB reply.
describe "MCP fuzz rows — a long payload" do
  it "is cut on a page, with its whole size, and is whole when its row is asked for" do
    with_store do |store|
      tools = tools_for(store)
      long = "가" * 2000
      save = Gori::Fuzz::Persistence.new(store, Gori::Fuzz::SavedRunMeta.new(nil, "http://h:80", "sniper", 2_i64))
      job = live_fuzz_job(tools, "fz_long", 2_i64, save)
      rows = [long, "short"].map_with_index { |p, i| Gori::Fuzz::Result.new(i.to_i64, [p], nil, 200, 1_i64, 1, 1, 1_i64, nil, true, false, nil) }
      tools.__drain_fuzz_events(job, rows.map { |r| Gori::Fuzz::ResultEvent.new(r).as(Gori::Fuzz::Event) })
      save.finish(2_i64, 2_i64, 0_i64, "done").should be_true
      job.status = :done

      pages = [call_json(tools, "fuzz_results", %({"job_id":"fz_long"})), call_json(tools, "get_fuzz_run", %({"run_id":#{save.run_id}})),
               call_json(tools, "get_fuzz_run", %({"run_id":#{save.run_id},"include_content":true}))]
      pages.each do |page|
        cut, whole = page["results"].as_a
        cut["payloads"][0].as_s.should eq("가" * 341) # 1023 bytes: a character is not split
        cut["payload_bytes"].as_a.map(&.as_i).should eq([6000])
        whole["payloads"][0].as_s.should eq("short")
        whole["payload_bytes"]?.should be_nil
      end
      call_json(tools, "get_fuzz_run", %({"run_id":#{save.run_id},"result_index":0})).to_json.should contain(long)
    end
  end
end

# A hundred finished jobs are kept, and each held its engine: the template and every payload.
describe "MCP fuzz job — once its run is over" do
  it "answers from what it read of its engine, which it lets go" do
    with_store do |store|
      tools = tools_for(store)
      start = call_json(tools, "fuzz_start",
        {"template" => "GET /?q=§x§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", "url" => "http://127.0.0.1:#{start_echo_origin}",
         "allow_unscoped" => true, "payloads" => [{"list" => ["a", "b"]}]}.to_json)
      wait_fuzz_done(tools, start["job_id"].as_s)["match_note"].as_s.should contain("no match/filter rule")
      tools.@jobs[start["job_id"].as_s].as(Gori::MCP::Tools::FuzzJob).engine.should be_nil
      call_json(tools, "fuzz_results", %({"job_id":"#{start["job_id"].as_s}","clusters":true}))["clusters"].as_a.should_not be_empty
      tools.call("fuzz_stop", JSON.parse(%({"job_id":"#{start["job_id"].as_s}"}))).text.should_not contain("Nil")
    end
  end

  it "names all_failed on a cluster page too" do
    dead = TCPServer.new("127.0.0.1", 0)
    port = dead.local_address.port
    dead.close
    with_store do |store|
      tools = tools_for(store)
      id = call_json(tools, "fuzz_start",
        {"template" => "GET /?q=§x§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", "url" => "http://127.0.0.1:#{port}",
         "allow_unscoped" => true, "retries" => 0, "payloads" => [{"list" => ["a", "b"]}]}.to_json)["job_id"].as_s
      wait_fuzz_done(tools, id)
      page = call_json(tools, "fuzz_results", %({"job_id":"#{id}","clusters":true}))
      page["incomplete_reason"].as_s.should eq("all_failed")
      member = call_json(tools, "fuzz_results", %({"job_id":"#{id}","cluster":"#{page["clusters"][0]["id"].as_s}"}))
      member["incomplete_reason"].as_s.should eq("all_failed")
    end
  end
end
