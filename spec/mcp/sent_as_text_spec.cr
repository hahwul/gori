require "../spec_helper"
require "../support/mcp_harness"
require "../support/macro_origin"

# A `$BIND` nothing has bound goes out as the text it is, and the sweep then measures the target
# as a stranger. `send_request` always said so; the jobs that send hundreds of such requests, and
# the minimize that rewrites the stored one from their answers, did not.

private SENT = ["$BIND.SESS (nothing has bound it yet)"]

# Answers every request alike and sets the cookie the extract rule reads.
private def start_session_origin : Int32
  server = TCPServer.new("127.0.0.1", 0)
  spawn do
    while conn = server.accept?
      if (Gori::Proxy::Codec::Http1.read_head(conn) rescue nil)
        conn << "HTTP/1.1 200 OK\r\nSet-Cookie: sid=live#{rand(100_000)}\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
        conn.flush rescue nil
      end
      conn.close rescue nil
    end
  end
  server.local_address.port
end

private def call(tools, name : String, args) : JSON::Any
  r = tools.call(name, JSON.parse(args.to_json))
  fail "tool #{name} errored: #{r.text}" if r.is_error
  JSON.parse(r.text)
end

private def with_unbound_session(&)
  with_store_env do |store|
    with_env_syntax(Gori::Env::Syntax::Namespaced) do
      store.insert_extract_rule("SESS", "", Gori::ExtractKind::Cookie, "sid")
      yield store, tools_for(store), "http://127.0.0.1:#{start_session_origin}"
    end
  end
end

private def head(line : String) : String
  "#{line} HTTP/1.1\r\nHost: 127.0.0.1\r\nCookie: sid=$BIND.SESS\r\nUser-Agent: x\r\n\r\n"
end

describe "MCP sweeps — a $BIND that went out as text" do
  {
    {"fuzz", {"template" => head("GET /?q=§x§"), "payloads" => [{"list" => ["a", "$BIND.SESS"]}]}},
    {"mine", {"template" => head("GET /"), "names" => ["debug"], "locations" => ["query"]}},
    {"sequence", {"template" => head("GET /"), "cookie" => "sid", "count" => 2}},
  }.each do |(tool, args)|
    it "is named by #{tool}_status and #{tool}_results, and not once the value is bound" do
      with_unbound_session do |_, tools, url|
        run = -> do
          job = call(tools, "#{tool}_start", args.merge({"url" => url, "allow_unscoped" => true}))["job_id"].as_s
          %w[status results].map do |half|
            call(tools, "#{tool}_#{half}", {job_id: job, wait_ms: 10_000})["sent_as_text"]?.try(&.as_a.map(&.as_s))
          end
        end
        run.call.should eq([SENT, SENT])
        call(tools, "send_request", {url: url, allow_unscoped: true})
        run.call.should eq([nil, nil])
      end
    end
  end

  it "is not reported for a value the run's own macro binds" do
    origin = MacroTokenOrigin.new
    with_macro_project(origin) do |store, _, _|
      with_env_syntax(Gori::Env::Syntax::Namespaced) do
        tools = tools_for(store)
        job = call(tools, "fuzz_start", {
          "template" => "GET /submit?v=§x§ HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Token: $BIND.CSRF\r\n\r\n",
          "url" => "http://127.0.0.1:#{origin.port}", "payloads" => [{"list" => ["a", "b"]}],
          "allow_unscoped" => true, "macro_steps" => ["csrf-fetch"],
        })["job_id"].as_s
        status = call(tools, "fuzz_status", {job_id: job, wait_ms: 10_000})
        origin.submits.map(&.[1]).should eq([200, 200])
        status["sent_as_text"]?.should be_nil
      end
    end
  end

  it "keeps minimize_repeater from saving what it trimmed" do
    with_unbound_session do |store, tools, url|
      request = head("GET /")
      id = store.insert_repeater(url, request.to_slice, false, true, nil, 0)
      args = {repeater_id: id, apply: true, allow_unscoped: true}

      r = call(tools, "minimize_repeater", args)
      r["removed"].as_a.map(&.["label"].as_s).should contain("sid") # the session itself looked removable
      r["sent_as_text"].as_a.map(&.as_s).should eq(SENT)
      r["applied"].as_bool.should be_false
      r["apply_skipped"].as_s.should contain(SENT.first)
      String.new(store.get_repeater(id).not_nil!.request).should eq(request)

      # Without `apply` there was nothing to skip.
      call(tools, "minimize_repeater", {repeater_id: id, allow_unscoped: true})["apply_skipped"]?.should be_nil

      call(tools, "send_request", {url: url, allow_unscoped: true})
      bound = call(tools, "minimize_repeater", args)
      bound["sent_as_text"]?.should be_nil
      bound["applied"].as_bool.should be_true
    end
  end
end
