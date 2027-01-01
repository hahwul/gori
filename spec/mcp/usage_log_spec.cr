require "../spec_helper"
require "../support/mcp_harness"

# `MCP::UsageLog` — what `gori mcp` records about its own use, once the operator has opted in.
#
# The property these examples hold is the one the file is allowed to exist for: a line names
# what was CALLED and never what it was called WITH. So the server examples send values that
# would be recognisable anywhere (a host, a query, an argument key made of free text) and
# search the whole file for them, rather than reading the fields that are expected to be there.

private def with_usage_file(&)
  dir = File.tempname("gori-usage")
  Dir.mkdir_p(dir)
  begin
    yield File.join(dir, "mcp-usage.jsonl")
  ensure
    FileUtils.rm_rf(dir)
  end
end

private def usage_rows(path : String) : Array(JSON::Any)
  File.read_lines(path).map { |line| JSON.parse(line) }
end

private def usage_session(client : String? = "probe", tools : String? = nil,
                          read_only = false) : Gori::MCP::UsageLog::Session
  Gori::MCP::UsageLog::Session.new(client, "1.0", tools, 7, read_only)
end

# The server over scripted lines, with a usage log at `path`.
private def drive_with_usage(path : String, *lines, tools : String? = nil,
                             denied : Set(String)? = nil) : Array(JSON::Any)
  filter = tools.try do |spec|
    Gori::MCP::ToolFilter.parse(spec, Gori::MCP::Tools::TOOL_NAMES,
      Gori::MCP::Tools::TOOL_DEPENDENCIES).as(Gori::MCP::ToolFilter)
  end
  input = IO::Memory.new(lines.join('\n') + "\n")
  output = IO::Memory.new
  Gori::MCP::Server.new(nil, allow_actions: true, verify_upstream: true, tool_filter: filter,
    denied_permissions: denied, usage_log: Gori::MCP::UsageLog.new(path),
    input: input, output: output).run
  output.to_s.each_line.reject(&.strip.empty?).map { |l| JSON.parse(l) }.to_a
end

private def rpc(id : Int32, method : String, params : String = "{}") : String
  %({"jsonrpc":"2.0","id":#{id},"method":"#{method}","params":#{params}})
end

private def call(id : Int32, name : String, args : String = "{}") : String
  rpc(id, "tools/call", %({"name":#{name.to_json},"arguments":#{args}}))
end

USAGE_HANDSHAKE = %({"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-03-26",) +
                  %("clientInfo":{"name":"probe-client","version":"9.9"},"capabilities":{}}})

# A client that went away: every write fails, as a closed pipe's does.
private class UsageBrokenPipe < IO
  def read(slice : Bytes) : Int32
    0
  end

  def write(slice : Bytes) : Nil
    raise IO::Error.new("Broken pipe")
  end
end

describe Gori::MCP::UsageLog do
  describe "writing" do
    it "writes nothing until a session line is asked for" do
      with_usage_file do |path|
        log = Gori::MCP::UsageLog.new(path)
        log.started?.should be_false
        File.exists?(path).should be_false
      end
    end

    it "writes the session line once, with the client and the profile" do
      with_usage_file do |path|
        log = Gori::MCP::UsageLog.new(path, "abcd1234", -> { Time.unix(1_000) })
        log.session(usage_session(tools: "@recon", read_only: true))
        log.session(usage_session(client: "other"))
        rows = usage_rows(path)
        rows.size.should eq(1)
        row = rows.first
        row["t"].as_s.should eq("s")
        row["at"].as_i64.should eq(1_000)
        row["sid"].as_s.should eq("abcd1234")
        row["gori"].as_s.should eq(Gori::VERSION)
        row["client"].as_s.should eq("probe")
        row["client_version"].as_s.should eq("1.0")
        row["tools"].as_s.should eq("@recon")
        row["advertised"].as_i.should eq(7)
        row["read_only"].as_bool.should be_true
      end
    end

    it "leaves out a client that never named itself and a profile that was not narrowed" do
      with_usage_file do |path|
        log = Gori::MCP::UsageLog.new(path)
        log.session(Gori::MCP::UsageLog::Session.new(nil, nil, nil, 3, false))
        row = usage_rows(path).first.as_h
        row.has_key?("client").should be_false
        row.has_key?("client_version").should be_false
        row.has_key?("tools").should be_false
      end
    end

    it "writes a call's declared argument names, outcome, size and duration" do
      with_usage_file do |path|
        log = Gori::MCP::UsageLog.new(path)
        log.call("list_history", ["limit", "q"], 2, "INVALID_ARGUMENT", "q", 87, 12_i64, false)
        row = usage_rows(path).first
        row["t"].as_s.should eq("c")
        row["tool"].as_s.should eq("list_history")
        row["args"].as_a.map(&.as_s).should eq(["limit", "q"])
        row["extra"].as_i.should eq(2)
        row["result"].as_s.should eq("INVALID_ARGUMENT")
        row["field"].as_s.should eq("q")
        row["bytes"].as_i.should eq(87)
        row["ms"].as_i.should eq(12)
        row["undelivered"].as_bool.should be_true
      end
    end

    it "keeps a clean call's line to what happened" do
      with_usage_file do |path|
        Gori::MCP::UsageLog.new(path).call("get_flow", ["id"], 0, "ok", nil, 10, 1_i64, true)
        row = usage_rows(path).first.as_h
        row.has_key?("extra").should be_false
        row.has_key?("field").should be_false
        row.has_key?("undelivered").should be_false
      end
    end

    it "tells a real tool this server left out from a name nobody declared" do
      with_usage_file do |path|
        log = Gori::MCP::UsageLog.new(path)
        log.refused("send_request", known: true)
        log.refused("Search History; rm -rf /etc", known: false)
        hidden, invented = usage_rows(path)
        hidden["tool"].as_s.should eq("send_request")
        hidden["result"].as_s.should eq(Gori::MCP::UsageLog::NOT_SERVED)
        invented.as_h.has_key?("tool").should be_false
        invented["unknown"].as_s.should eq("searchhistoryrmrfetc")
        invented["result"].as_s.should eq(Gori::MCP::UsageLog::UNKNOWN_TOOL)
      end
    end

    it "creates the file private to the operator" do
      with_usage_file do |path|
        posix_only!("POSIX permission bits")
        Gori::MCP::UsageLog.new(path).list(100, 3)
        (File.info(path).permissions.value & 0o777).should eq(0o600)
      end
    end

    it "appends, so several servers share one file" do
      with_usage_file do |path|
        Gori::MCP::UsageLog.new(path, "aaaa").list(1, 1)
        Gori::MCP::UsageLog.new(path, "bbbb").list(2, 2)
        usage_rows(path).map(&.["sid"].as_s).should eq(["aaaa", "bbbb"])
      end
    end

    it "names the permission groups that were switched off, and only when some were" do
      with_usage_file do |path|
        Gori::MCP::UsageLog.new(path, "aaaa").session(usage_session)
        Gori::MCP::UsageLog.new(path, "bbbb").session(
          Gori::MCP::UsageLog::Session.new("probe", nil, nil, 7, false, ["send", "write"]))
        rows = usage_rows(path)
        rows[0]["denied"]?.should be_nil
        rows[1]["denied"].as_a.map(&.as_s).should eq(["send", "write"])
      end
    end

    it "writes a marker in place of a --tools spec too long to keep whole" do
      with_usage_file do |path|
        spec = (["get_flow"] * 400).join(',')
        Gori::MCP::UsageLog.new(path).session(usage_session(tools: spec))
        usage_rows(path).first["tools"].as_s.should eq(Gori::MCP::UsageLog::SPEC_TOO_LONG)
      end
    end

    it "switches itself off instead of raising when the file cannot be written" do
      with_usage_file do |path|
        # A DIRECTORY where the file should be: every open fails, on every platform.
        Dir.mkdir_p(path)
        log = Gori::MCP::UsageLog.new(path)
        log.session(usage_session)
        log.call("get_flow", ["id"], 0, "ok", nil, 10, 1_i64, true)
        log.list(1, 1)
        File.directory?(path).should be_true
      end
    end
  end

  describe ".token" do
    it "keeps only the alphabet a tool name is spelled in" do
      Gori::MCP::UsageLog.token("list_history").should eq("list_history")
      Gori::MCP::UsageLog.token("List-History 2").should eq("listhistory2")
      Gori::MCP::UsageLog.token("../../etc/passwd").should eq("etcpasswd")
      Gori::MCP::UsageLog.token("https://secret.example/?q=1").should eq("httpssecretexampleq1")
    end

    it "caps the length and never returns an empty name" do
      Gori::MCP::UsageLog.token("a" * 500).size.should eq(Gori::MCP::UsageLog::NAME_MAX)
      Gori::MCP::UsageLog.token("").should eq("?")
      Gori::MCP::UsageLog.token("한글 \u0000 !!").should eq("?")
    end

    it "does not raise on bytes that are not UTF-8" do
      Gori::MCP::UsageLog.token(String.new(Bytes[0xff, 0x61, 0xfe])).should eq("a")
    end
  end

  describe ".outcome" do
    it "is ok for a call that worked, and the code for one that was refused" do
      Gori::MCP::UsageLog.outcome(false, nil, "{}").should eq("ok")
      Gori::MCP::UsageLog.outcome(true, "NOT_FOUND", "no such flow").should eq("NOT_FOUND")
    end

    it "reads a failed send's code out of the envelope gori answered with" do
      envelope = %({"error":"connection refused","error_kind":"connect","error_code":"NETWORK_ERROR"})
      Gori::MCP::UsageLog.outcome(true, nil, envelope).should eq("NETWORK_ERROR")
    end

    it "keeps nothing from an envelope that is not shaped like a code" do
      Gori::MCP::UsageLog.outcome(true, nil, %({"error_code":"https://secret.example/x"})).should eq("error")
      Gori::MCP::UsageLog.outcome(true, nil, %({"error_code":7})).should eq("error")
      Gori::MCP::UsageLog.outcome(true, nil, %({"error":"no code")).should eq("error")
      Gori::MCP::UsageLog.outcome(true, nil, "plain words").should eq("error")
    end
  end

  describe ".clean" do
    it "drops control characters, collapses whitespace and caps the length" do
      Gori::MCP::UsageLog.clean("claude\u001b[31m-code\n\t x", 48).should eq("claude[31m-code x")
      Gori::MCP::UsageLog.clean("a" * 100, 48).try(&.size).should eq(48)
    end

    it "is nil when nothing printable is left" do
      Gori::MCP::UsageLog.clean(nil, 48).should be_nil
      Gori::MCP::UsageLog.clean(" \n\u0000", 48).should be_nil
    end
  end

  describe "rotation" do
    it "moves an oversized file aside before a session's first line" do
      with_usage_file do |path|
        File.write(path, "x" * (Gori::MCP::UsageLog::MAX_BYTES + 1))
        Gori::MCP::UsageLog.new(path).session(usage_session)
        File.size("#{path}.1").should eq(Gori::MCP::UsageLog::MAX_BYTES + 1)
        usage_rows(path).size.should eq(1)
      end
    end

    it "leaves a file under the bound where it is" do
      with_usage_file do |path|
        File.write(path, %({"t":"l","at":1,"sid":"old","bytes":1,"tools":1}\n))
        Gori::MCP::UsageLog.new(path).session(usage_session)
        File.exists?("#{path}.1").should be_false
        usage_rows(path).size.should eq(2)
      end
    end

    it "replaces the previous rotation, so two files are the bound" do
      with_usage_file do |path|
        File.write("#{path}.1", "older")
        File.write(path, "y" * (Gori::MCP::UsageLog::MAX_BYTES + 1))
        Gori::MCP::UsageLog.new(path).session(usage_session)
        File.read("#{path}.1").should start_with("yyy")
      end
    end

    it "rotates in the middle of a session too, and names the session again in the fresh file" do
      with_usage_file do |path|
        log = Gori::MCP::UsageLog.new(path, "aaaa")
        log.session(usage_session)
        log.call("get_flow", ["id"], 0, "ok", nil, 10, 1_i64, true)
        File.open(path, "a", &.print("z" * (Gori::MCP::UsageLog::MAX_BYTES + 1)))
        log.call("decode", ["input"], 0, "ok", nil, 10, 1_i64, true)

        File.read("#{path}.1").should contain(%("tool":"get_flow"))
        rows = usage_rows(path)
        rows.map(&.["t"].as_s).should eq(["s", "c"])
        rows[0]["client"].as_s.should eq("probe")
        rows[1]["tool"].as_s.should eq("decode")
        summary = Gori::MCP::UsageLog::Summary.read(path)
        summary.sessions.should eq(1)
        summary.clients.should eq({"probe" => 1})
      end
    end

    it "names a session again in a file another server rotated, so a second rotation keeps it" do
      with_usage_file do |path|
        a = Gori::MCP::UsageLog.new(path, "aaaa")
        b = Gori::MCP::UsageLog.new(path, "bbbb")
        a.session(usage_session("claude-code"))
        b.session(usage_session("codex"))
        2.times do
          File.open(path, "a", &.print("z" * (Gori::MCP::UsageLog::MAX_BYTES + 1) + "\n"))
          a.call("get_flow", ["id"], 0, "ok", nil, 10, 1_i64, true) # A wins the rotation
          b.call("decode", ["input"], 0, "ok", nil, 10, 1_i64, true)
        end

        rows = usage_rows(path)
        rows.map { |r| {r["sid"].as_s, r["t"].as_s} }.should eq(
          [{"aaaa", "s"}, {"aaaa", "c"}, {"bbbb", "s"}, {"bbbb", "c"}])
        summary = Gori::MCP::UsageLog::Summary.read(path)
        summary.sessions.should eq(2)
        summary.clients.should eq({"claude-code" => 1, "codex" => 1})
      end
    end

    it "names the session again when the file was removed under it" do
      with_usage_file do |path|
        log = Gori::MCP::UsageLog.new(path, "aaaa")
        log.session(usage_session)
        File.delete(path)
        log.call("decode", ["input"], 0, "ok", nil, 10, 1_i64, true)
        log.call("decode", ["input"], 0, "ok", nil, 10, 1_i64, true)
        usage_rows(path).map(&.["t"].as_s).should eq(["s", "c", "c"])
      end
    end

    it "does not wait for a rotation another server is doing, and keeps writing" do
      posix_only!("flock is advisory here; Windows' lock is mandatory on the lock file itself")
      with_usage_file do |path|
        File.write(path, "y" * (Gori::MCP::UsageLog::MAX_BYTES + 1) + "\n")
        File.open("#{path}.lock", "w") do |held|
          held.flock_exclusive(blocking: false)
          Gori::MCP::UsageLog.new(path).session(usage_session)
        end
        File.exists?("#{path}.1").should be_false
        File.read_lines(path).last.should contain(%("t":"s"))
      end
    end
  end

  describe "the server" do
    it "writes nothing when no log was handed to it" do
      with_usage_file do |path|
        mcp_drive(nil, USAGE_HANDSHAKE, call(1, "ql_reference"))
        File.exists?(path).should be_false
      end
    end

    it "records the session, the catalogue and each call" do
      with_usage_file do |path|
        replies = drive_with_usage(path, USAGE_HANDSHAKE, rpc(1, "tools/list"), call(2, "ql_reference"), tools: "@recon")
        session, listing, called = usage_rows(path)
        session["t"].as_s.should eq("s")
        session["client"].as_s.should eq("probe-client")
        session["client_version"].as_s.should eq("9.9")
        session["tools"].as_s.should eq("@recon")
        listing["t"].as_s.should eq("l")
        listing["tools"].as_i.should eq(session["advertised"].as_i)
        listing["bytes"].as_i.should eq(replies[1]["result"]["tools"].to_json.bytesize)
        called["tool"].as_s.should eq("ql_reference")
        called["result"].as_s.should eq("ok")
        called["bytes"].as_i.should be > 0
        called.as_h.has_key?("undelivered").should be_false
      end
    end

    it "never writes an argument's value, an undeclared key, or a made-up tool name as sent" do
      with_usage_file do |path|
        drive_with_usage(path, USAGE_HANDSHAKE,
          call(1, "decode", %({"input":"c2VjcmV0LXZhbHVl","zz free text/key":"leak-me"})),
          call(2, "list_history", %({"query":"host:secret.example status:500","limit":5})),
          call(3, "Steal Cookies from secret.example", %({"q":"host:secret.example"})))
        text = File.read(path)
        %w[c2VjcmV0LXZhbHVl secret.example status:500 leak-me free\ text Steal].each do |leak|
          text.should_not contain(leak)
        end
        rows = usage_rows(path).select { |r| r["t"].as_s == "c" }
        rows[0]["args"].as_a.map(&.as_s).should eq(["input"])
        rows[0]["extra"].as_i.should eq(1)
        rows[0]["result"].as_s.should eq("INVALID_ARGUMENT")
        # The argument an unknown-argument refusal blames is the caller's own spelling.
        rows[0].as_h.has_key?("field").should be_false
        rows[1]["args"].as_a.map(&.as_s).should eq(["limit", "query"])
        rows[1]["result"].as_s.should eq("NO_PROJECT")
        rows[2]["unknown"].as_s.should eq("stealcookiesfromsecretexample")
      end
    end

    it "names the declared argument an error blames" do
      with_usage_file do |path|
        drive_with_usage(path, USAGE_HANDSHAKE, call(1, "ql_explain", %({"query":"  "})))
        row = usage_rows(path).find! { |r| r["t"].as_s == "c" }
        row["result"].as_s.should eq("INVALID_ARGUMENT")
        row["field"].as_s.should eq("query")
      end
    end

    it "records a real tool the --tools filter left out as not served" do
      with_usage_file do |path|
        resp = drive_with_usage(path, USAGE_HANDSHAKE, call(1, "ql_reference"), tools: "decode")
        resp.last["error"]["code"].as_i.should eq(-32602)
        row = usage_rows(path).find! { |r| r["t"].as_s == "c" }
        row["tool"].as_s.should eq("ql_reference")
        row["result"].as_s.should eq(Gori::MCP::UsageLog::NOT_SERVED)
      end
    end

    it "names the permission groups Preferences switched off" do
      with_usage_file do |path|
        drive_with_usage(path, USAGE_HANDSHAKE, call(1, "ql_reference"), denied: Set{"send"})
        usage_rows(path).first["denied"].as_a.map(&.as_s).should eq(["send"])
      end
    end

    it "cleans what the client called itself before writing it" do
      with_usage_file do |path|
        hostile = %({"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-03-26",) +
                  %("clientInfo":{"name":"evil\\n{\\"t\\":\\"c\\"}\\u202e#{"x" * 200}","version":"1\\u0000\\t2"},"capabilities":{}}})
        drive_with_usage(path, hostile, call(1, "ql_reference"))
        File.read_lines(path).size.should eq(2)
        session = usage_rows(path).first
        session["client"].as_s.size.should eq(Gori::MCP::UsageLog::CLIENT_MAX)
        session["client"].as_s.should start_with(%(evil{"t":"c"}xxx))
        session["client_version"].as_s.should eq("12")
      end
    end

    it "answers exactly as it would without a log when the log cannot be written" do
      with_usage_file do |path|
        Dir.mkdir_p(path) # a directory where the file should be: every write fails
        lines = {USAGE_HANDSHAKE, rpc(1, "tools/list"), call(2, "ql_reference"),
                 call(3, "search_history"), call(4, "ql_explain", %({"query":"  "}))}
        with_log = drive_with_usage(path, *lines)
        without = mcp_drive(nil, *lines)
        with_log.should eq(without)
        with_log.map(&.["id"].as_i).should eq([0, 1, 2, 3, 4])
      end
    end

    it "marks an answer the client never received as undelivered" do
      with_usage_file do |path|
        input = IO::Memory.new(call(1, "ql_reference") + "\n")
        Gori::MCP::Server.new(nil, allow_actions: true, verify_upstream: true,
          usage_log: Gori::MCP::UsageLog.new(path), input: input, output: UsageBrokenPipe.new).run
        row = usage_rows(path).find! { |r| r["t"].as_s == "c" }
        row["tool"].as_s.should eq("ql_reference")
        row["undelivered"].as_bool.should be_true
      end
    end

    it "records each delivered catalogue and tool result in a legacy batch" do
      with_usage_file do |path|
        batch = "[#{rpc(1, "tools/list")},#{call(2, "ql_reference")},#{rpc(3, "tools/list")}]"
        replies = drive_with_usage(path, batch, tools: "ql_reference")
        replies.size.should eq(1)
        replies.first.as_a.map(&.["id"].as_i).should eq([1, 2, 3])
        rows = usage_rows(path)
        rows.map(&.["t"].as_s).should eq(["s", "l", "c", "l"])
        rows[2].as_h.has_key?("undelivered").should be_false
      end
    end

    it "omits a catalogue whose response could not be written" do
      with_usage_file do |path|
        input = IO::Memory.new(rpc(1, "tools/list") + "\n")
        Gori::MCP::Server.new(nil, allow_actions: false, verify_upstream: true,
          usage_log: Gori::MCP::UsageLog.new(path), input: input, output: UsageBrokenPipe.new).run

        File.exists?(path).should be_false
      end
    end

    it "accounts for a failed write of the entire legacy batch" do
      with_usage_file do |path|
        input = IO::Memory.new("[#{rpc(1, "tools/list")},#{call(2, "ql_reference")}]\n")
        Gori::MCP::Server.new(nil, allow_actions: false, verify_upstream: true,
          usage_log: Gori::MCP::UsageLog.new(path), input: input, output: UsageBrokenPipe.new).run

        rows = usage_rows(path)
        rows.map(&.["t"].as_s).should eq(["s", "c"])
        rows.last["tool"].as_s.should eq("ql_reference")
        rows.last["undelivered"].as_bool.should be_true
      end
    end

    it "omits an UNKNOWN_TOOL refusal whose error response could not be written" do
      with_usage_file do |path|
        input = IO::Memory.new(call(1, "no_such_tool") + "\n")
        Gori::MCP::Server.new(nil, allow_actions: false, verify_upstream: true,
          usage_log: Gori::MCP::UsageLog.new(path), input: input, output: UsageBrokenPipe.new).run

        File.exists?(path).should be_false
      end
    end

    it "records UNKNOWN_TOOL refusals in batch order after delivery" do
      with_usage_file do |path|
        batch = "[#{rpc(1, "tools/list")},#{call(2, "no_such_tool")}]"
        drive_with_usage(path, batch, tools: "ql_reference")
        rows = usage_rows(path)
        rows.map(&.["t"].as_s).should eq(["s", "l", "c"])
        rows[2]["result"].as_s.should eq("UNKNOWN_TOOL")
      end
    end

    it "defers the session line in a legacy batch until delivery so initialize names the client" do
      with_usage_file do |path|
        init = %({"jsonrpc":"2.0","id":2,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"late-client","version":"1.0"}}})
        batch = "[#{call(1, "ql_reference")},#{init}]"
        drive_with_usage(path, batch, tools: "ql_reference")
        rows = usage_rows(path)
        rows.map(&.["t"].as_s).should eq(["s", "c"])
        rows[0]["client"].as_s.should eq("late-client")
      end
    end
  end

  describe Gori::MCP::UsageLog::Summary do
    it "is empty for a file that does not exist" do
      with_usage_file do |path|
        summary = Gori::MCP::UsageLog::Summary.read(path)
        summary.empty?.should be_true
        summary.calls.should eq(0)
      end
    end

    it "adds up sessions, calls, errors, arguments and sizes" do
      with_usage_file do |path|
        a = Gori::MCP::UsageLog.new(path, "aaaa")
        a.session(usage_session(client: "claude-code", tools: "@recon"))
        a.list(40_000, 39)
        a.call("list_history", ["limit", "q"], 0, "ok", nil, 6_000, 10_i64, true)
        a.call("list_history", ["q"], 0, "INVALID_ARGUMENT", "q", 80, 2_i64, true)
        a.call("list_history", ["q"], 1, "INVALID_ARGUMENT", "q", 90, 4_i64, false)
        a.call("get_flow", ["id"], 0, "ok", nil, 2_000, 1_i64, true)
        a.refused("send_request", known: true)
        a.refused("search_history", known: false)
        b = Gori::MCP::UsageLog.new(path, "bbbb")
        b.session(usage_session(client: "codex", read_only: true))
        b.list(90_000, 200)

        summary = Gori::MCP::UsageLog::Summary.read(path)
        summary.sessions.should eq(2)
        summary.idle_sessions.should eq(1)
        summary.calls.should eq(4)
        summary.clients.should eq({"claude-code" => 1, "codex" => 1})
        none = [] of String
        summary.profiles.should eq({ {"@recon", false, none, none} => 1, {nil, true, none, none} => 1 })
        summary.catalogue_bytes.should eq([40_000_i64, 90_000_i64])
        summary.not_served.should eq({"send_request" => 1})
        summary.unknown.should eq({"search_history" => 1})

        history = summary.tools["list_history"]
        history.calls.should eq(3)
        history.errors.should eq(2)
        history.undelivered.should eq(1)
        history.extra_args.should eq(1)
        history.error_codes.should eq({"INVALID_ARGUMENT:q" => 2})
        history.args.should eq({"limit" => 1, "q" => 3})
        history.bytes.should eq([6_000_i64, 80_i64, 90_i64])
        summary.tools.has_key?("send_request").should be_false
      end
    end

    it "reads the rotated file before the live one" do
      with_usage_file do |path|
        Gori::MCP::UsageLog.new("#{path}.1", "old1").call("get_flow", ["id"], 0, "ok", nil, 1, 1_i64, true)
        Gori::MCP::UsageLog.new(path, "new1").call("get_flow", ["id"], 0, "ok", nil, 2, 1_i64, true)
        Gori::MCP::UsageLog::Summary.read(path).tools["get_flow"].bytes.should eq([1_i64, 2_i64])
      end
    end

    it "counts only what falls inside the window, and still names a session that began before it" do
      with_usage_file do |path|
        now = 10_000_i64
        clock = -> { Time.unix(now) }
        log = Gori::MCP::UsageLog.new(path, "long", clock)
        now = 1_000
        log.session(usage_session(client: "claude-code"))
        log.call("get_flow", ["id"], 0, "ok", nil, 1, 1_i64, true)
        now = 9_000
        log.call("list_history", ["q"], 0, "ok", nil, 2, 1_i64, true)
        old = Gori::MCP::UsageLog.new(path, "gone", -> { Time.unix(500) })
        old.session(usage_session(client: "codex"))

        summary = Gori::MCP::UsageLog::Summary.read(path, Time.unix(5_000))
        summary.sessions.should eq(1)
        summary.clients.should eq({"claude-code" => 1})
        summary.tools.keys.should eq(["list_history"])
      end
    end

    it "skips a line that is not one of its own" do
      with_usage_file do |path|
        File.write(path, [
          %(not json at all),
          %(["an","array"]),
          %({"t":"c","sid":7,"tool":"get_flow"}),
          %({"t":"c","at":1,"sid":"ok","tool":"get_flow","bytes":99999999999999999999,"result":"ok"}),
          %({"t":"c","at":1,"sid":"ok","tool":"get_flow","args":"nope","bytes":"big","ms":"x","result":"ok"}),
          %({"t":"c","at":1,"sid":"ok","tool":"get_flow","args":["id",3],"bytes":5,"ms":1,"result":"ok"}),
          %({"t":"c","at":1,"sid":"ok","tool":"get_fl),
        ].join('\n'))
        summary = Gori::MCP::UsageLog::Summary.read(path)
        summary.sessions.should eq(1)
        summary.clients.should eq({"(unnamed)" => 1})
        stat = summary.tools["get_flow"]
        stat.calls.should eq(2)
        stat.args.should eq({"id" => 1})
        stat.bytes.should eq([5_i64])
      end
    end

    it "reads back a string no gori wrote as the writer would have kept it" do
      with_usage_file do |path|
        File.write(path, [
          %({"t":"s","at":1,"sid":"a","client":"cl\\u001b]0;x\\u0007i","tools":"#{"q" * 5000}","read_only":false}),
          %({"t":"s","at":1,"sid":"b","client":"\\u0000","tools":"decode,  ql_reference"}),
          %({"t":"c","at":1,"sid":"a","tool":"get\\u0008_flow","result":"ok"}),
          %({"t":"c","at":1,"sid":"b","unknown":"../Etc Passwd","result":"UNKNOWN_TOOL"}),
        ].join('\n'))
        summary = Gori::MCP::UsageLog::Summary.read(path)
        summary.clients.should eq({"cl]0;xi" => 1, "(unnamed)" => 1})
        summary.profiles.keys.map(&.[0].to_s).sort!.should eq(
          [Gori::MCP::UsageLog::SPEC_TOO_LONG, "decode, ql_reference"])
        summary.tools.keys.should eq(["get_flow"])
        summary.unknown.should eq({"etcpasswd" => 1})
      end
    end

    it "adds up counts no gori wrote without overflowing, and ignores negative ones" do
      with_usage_file do |path|
        File.write(path, [
          %({"t":"c","at":1,"sid":"a","tool":"get_flow","extra":2000000000,"bytes":2147483647,"ms":1,"result":"ok"}),
          %({"t":"c","at":1,"sid":"a","tool":"get_flow","extra":2000000000,"bytes":4294967296,"ms":-5,"result":"ok"}),
          %({"t":"c","at":1,"sid":"a","tool":"get_flow","extra":-3,"bytes":-1,"ms":9223372036854775807,"result":"ok"}),
          %({"t":"c","at":1,"sid":"a","tool":"get_flow","extra":9223372036854775807,"result":"ok"}),
          %({"t":"l","at":1,"sid":"a","bytes":-1,"tools":1}),
        ].join('\n'))
        summary = Gori::MCP::UsageLog::Summary.read(path)
        stat = summary.tools["get_flow"]
        stat.calls.should eq(4)
        stat.extra_args.should eq(4_000_000_000_i64)
        stat.bytes.should eq([2_147_483_647_i64])
        stat.ms.should eq([1_i64])
        summary.catalogue_bytes.should be_empty
      end
    end

    it "takes the upper median" do
      Gori::MCP::UsageLog::Summary.median([] of Int64).should be_nil
      Gori::MCP::UsageLog::Summary.median([3_i64]).should eq(3)
      Gori::MCP::UsageLog::Summary.median([9_i64, 1_i64, 5_i64]).should eq(5)
      Gori::MCP::UsageLog::Summary.median([4_i64, 1_i64]).should eq(4)
    end
  end
end

describe Gori::MCP::UsageLog do
  it "preserves space folding, controls and limits on plain and mixed labels" do
    ["", " ", " a b ", " a  b  ", "a\tb", "한\u202e글", "\xff"].each do |s|
      cleaned = s.scrub.gsub(/\p{C}/, "").gsub(/\s+/, " ").strip
      Gori::MCP::UsageLog.clean(s, 2).should eq(cleaned.empty? ? nil : cleaned[0, 2])
    end
  end
end

describe Gori::MCP::UsageLog do
  it "bounds unknown names after folding and retains only the name alphabet" do
    Gori::MCP::UsageLog.token("K!α/\xffA_3").should eq("ka_3")
    Gori::MCP::UsageLog.token("/#?!").should eq("?")
    Gori::MCP::UsageLog.token("!Z" * 200).should eq("z" * 64)
  end
end

describe Gori::MCP::UsageLog::Summary do
  it "takes an upper median without reordering constant, sorted or mixed samples" do
    [Array(Int64).new, [1_i64, 1_i64], [1_i64, 2_i64], [3_i64, 1_i64, 2_i64]].each do |values|
      before = values.dup
      Gori::MCP::UsageLog::Summary.median(values).should eq(before.sort[before.size // 2]?)
      values.should eq(before)
    end
  end
end

describe Gori::MCP::UsageLog do
  it "ends each append once when another writer replaces the log" do
    with_usage_file do |path|
      log = Gori::MCP::UsageLog.new(path, "local")
      log.session(usage_session)
      log.list(700, 2)
      File.rename(path, "#{path}.1")
      2.times { log.list(800, 2) }
      File.read(path).ends_with?("\n").should be_true
      usage_rows(path).map(&.["t"].as_s).should eq(%w[s l l])
      Gori::MCP::UsageLog::Summary.read(path).catalogue_bytes.should eq([700, 800, 800])
    end
  end

  it "keeps a printable name up to its exact limit and trims outer spaces" do
    %w[A _x a.b].each do |name|
      Gori::MCP::UsageLog.clean(name, name.size).should eq(name)
      Gori::MCP::UsageLog.clean("  #{name} ", name.size).should eq(name)
    end
    Gori::MCP::UsageLog.clean("ABC", 2).should eq("AB")
    Gori::MCP::UsageLog.clean("", 0).should be_nil
  end
end

describe Gori::MCP::UsageLog::Summary do
  it "counts repeated cleaned arguments and skips nonstrings" do
    with_usage_file do |path|
      File.write(path, %({"t":"c","sid":"a","tool":"test","args":[" x ",3,false,"","x","  ","한글"]}))
      args = Gori::MCP::UsageLog::Summary.read(path).tools["test"].args
      args.should eq({"x" => 2, "한글" => 1})
    end
  end

  it "keeps refused sessions active across later list records" do
    with_usage_file do |path|
      File.write(path, <<-JSONL)
        {"t":"l","sid":"one"}
        {"t":"c","sid":"two","unknown":"local"}
        {"t":"l","sid":"two"}
        {"t":"l","sid":"three"}
        {"t":"c","sid":"three","result":"NOT_SERVED","tool":"local"}
        {"t":"s","sid":"three","client":"local"}
        JSONL
      summary = Gori::MCP::UsageLog::Summary.read(path)
      {summary.sessions, summary.idle_sessions, summary.calls}.should eq({3, 1, 0})
      summary.clients["local"].should eq(1)
    end
  end

  it "honours later time and type keys around a cutoff including escaped keys" do
    with_usage_file do |path|
      File.write(path, <<-'JSONL')
        {"t":"c","at":9,"sid":"a","tool":"old"}
        {"t":"c","at":9,"sid":"a","t":"s","client":"before"}
        {"t":"c","at":9,"sid":"a","tool":"new","at":10}
        {"t":"c","at":9,"sid":"a","tool":"new","a\u0074":11}
        {"t":"c","at":10,"sid":"a","tool":"equal"}
        {"t":"c","at":9,"sid":
        JSONL
      summary = Gori::MCP::UsageLog::Summary.read(path, Time.unix(10))
      summary.tools.keys.sort!.should eq(%w[equal new])
      summary.tools["new"].calls.should eq(2)
      summary.clients.keys.should eq(["before"])
    end
  end

  it "finds the upper rank around bin edges and leaves long samples intact" do
    values = Array(Int64).new(256) { |i| i.even? ? 255_i64 : 0_i64 }
    [255_i64, 256_i64, Int64::MAX, -1_i64].each do |extra|
      [1, 127, 128, 129].each do |n|
        sample = values.dup
        n.times { |i| sample[i] = extra }
        before = sample.dup
        Gori::MCP::UsageLog::Summary.median(sample).should eq(before.sort[128])
        sample.should eq(before)
      end
    end
  end
end

describe Gori::MCP::UsageLog::Summary do
  it "uses the remainder of the rank inside each 256-value band" do
    [255_i64, 256_i64, 511_i64, 512_i64, 65534_i64, 65535_i64].each do |edge|
      [256, 257, 4096].each do |length|
        values = Array(Int64).new(length) { |i| i.even? ? edge : edge - 1 }
        original = values.dup
        Gori::MCP::UsageLog::Summary.median(values).should eq(edge)
        values.should eq(original)
      end
    end
  end

  it "matches a sorted copy for mixed bands and out-of-range samples" do
    rng = Random.new(257)
    [255, 256, 257, 512, 1023, 4096].each do |n|
      base = Array(Int64).new(n) { rng.rand(0_i64..65535_i64) }
      [0_i64, 256_i64, 65535_i64, 65536_i64, -1_i64, Int64::MAX].each do |value|
        [0, n // 2, n - 1].each do |pos|
          values = base.dup
          values[pos] = value
          expected = values.sort[n // 2]
          Gori::MCP::UsageLog::Summary.median(values).should eq(expected)
        end
      end
    end
  end
end

describe Gori::MCP::UsageLog::Summary do
  it "counts literal arguments and error fields at the time and size boundaries" do
    with_usage_file do |path|
      File.write(path, <<-JSONL)
        {"t":"s","at":1,"sid":"0000dead","client":"editor"}
        {"t":"c","at":9,"sid":"0000dead","tool":"old","args":[],"result":"ok","bytes":0,"ms":0}
        {"t":"c","at":10,"sid":"0000dead","tool":"list_views","args":[],"result":"ok","bytes":0,"ms":2147483647}
        {"t":"c","at":11,"sid":"0000dead","tool":"list_views","args":["limit","fields","limit"],"result":"INVALID_ARGUMENT","field":"limit","bytes":2147483647,"ms":2147483648}
        {"t":"c","at":9999999999,"sid":"0000dead","tool":"list_views","args":["x"],"result":"error","bytes":9999999999,"ms":0}
        {"t":"c","at":11,"sid":"0000dead","tool":"hidden","args":[],"result":"NOT_SERVED","bytes":0,"ms":1}
        JSONL
      summary = Gori::MCP::UsageLog::Summary.read(path, Time.unix(10))
      summary.sessions.should eq(1)
      summary.idle_sessions.should eq(0)
      summary.clients.should eq({"editor" => 1})
      summary.not_served.should eq({"hidden" => 1})
      summary.tools.keys.should eq(["list_views"])
      stat = summary.tools["list_views"]
      stat.calls.should eq(3)
      stat.errors.should eq(2)
      stat.args.should eq({"limit" => 2, "fields" => 1, "x" => 1})
      stat.error_codes.should eq({"INVALID_ARGUMENT:limit" => 1, "error" => 1})
      stat.bytes.should eq([0_i64, 2147483647_i64])
      stat.ms.should eq([2147483647_i64, 0_i64])
    end
  end

  it "keeps edited and incomplete usage lines on the general reader" do
    with_usage_file do |path|
      line = %({"t":"c","at":10,"sid":"12345678","tool":"list_notes","args":["id"],"result":"ok","bytes":20,"ms":2})
      lines = [line, line + " trailing", line[0...-1],
               line.sub(%("id"), %("i\\u0064")),
               line.sub(%("args":), %("undelivered":true,"extra":3,"args":)),
               line.sub(%("ms":2), %("ms":2,"result":"error")),
               line.sub(%("id"), %("한글","😀","#{"a" * 70}"))]
      File.write(path, lines.join('\n'))
      summary = Gori::MCP::UsageLog::Summary.read(path)
      stat = summary.tools["list_notes"]
      stat.calls.should eq(5)
      stat.args.should eq({"id" => 4, "한글" => 1, "😀" => 1, "a" * 64 => 1})
      stat.errors.should eq(1)
      stat.undelivered.should eq(1)
      stat.extra_args.should eq(3)
    end
  end
end

describe Gori::MCP::UsageLog do
  it "recreates a missing parent and repeats the session before the next event" do
    with_usage_file do |path|
      nested = File.join(path, "child", "usage.jsonl")
      log = Gori::MCP::UsageLog.new(nested, "deadbeef")
      log.session(usage_session)
      log.list(42, 1)
      FileUtils.rm_rf(path)
      log.list(84, 2)
      rows = usage_rows(nested)
      rows.map(&.["t"].as_s).should eq(%w[s l])
      rows.last["bytes"].as_i.should eq(84)
    end
  end
end

describe Gori::MCP::UsageLog do
  it "only keeps the last top-level error code from a complete envelope" do
    nested = %({"details":[{"error_code":"INNER"}],"error_code":"OUTER"})
    Gori::MCP::UsageLog.outcome(true, nil, nested).should eq("OUTER")
    Gori::MCP::UsageLog.outcome(true, nil, %({"error_code":"A","error_code":false})).should eq("error")
    Gori::MCP::UsageLog.outcome(true, nil, %({"error_code":false,"error_code":"B"})).should eq("B")
    Gori::MCP::UsageLog.outcome(true, nil, nested + "{}").should eq("error")
    Gori::MCP::UsageLog.outcome(true, nil, %({"error_code":"OK","n":9223372036854775808})).should eq("error")
    Gori::MCP::UsageLog.outcome(true, nil, %({"error_code":"OK","data":[1,:2]})).should eq("error")
    Gori::MCP::UsageLog.outcome(true, nil, %q({"err\u006fr_code":"OK"})).should eq("OK")
    Gori::MCP::UsageLog.outcome(true, nil, %({"error_code":"OK","rest":[})).should eq("error")
  end
end

describe Gori::MCP::UsageLog::Summary do
  it "counts optional call fields independently and bounds extra argument counts" do
    with_usage_file do |path|
      log = Gori::MCP::UsageLog.new(path, "abcd0001")
      log.call("list_notes", ["limit"], 2, "ok", nil, 8, 1_i64, true)
      log.call("list_notes", [] of String, 3, "INVALID_ARGUMENT", "limit", 9, 2_i64, false)
      log.call("list_notes", [] of String, 0, "ok", nil, 10, 3_i64, false)
      File.open(path, "a") do |io|
        io.puts File.read_lines(path).first.sub(%("extra":2), %("extra":2147483648))
      end
      stat = Gori::MCP::UsageLog::Summary.read(path).tools["list_notes"]
      stat.extra_args.should eq(5)
      stat.undelivered.should eq(2)
      stat.error_codes.should eq({"INVALID_ARGUMENT:limit" => 1})
      stat.bytes.should eq([8, 9, 10, 8])
      stat.ms.should eq([1, 2, 3, 1])
    end
  end
end

describe Gori::MCP::UsageLog::Summary do
  it "filters listings by time and keeps sessions with earlier calls active" do
    with_usage_file do |path|
      File.write(path, <<-JSONL)
        {"t":"l","at":9,"sid":"00000000","bytes":3,"tools":2}
        {"t":"l","at":10,"sid":"00000001","bytes":0,"tools":0}
        {"t":"c","at":10,"sid":"00000002","tool":"test"}
        {"t":"l","at":11,"sid":"00000002","bytes":2147483647,"tools":1}
        {"t":"l","at":12,"sid":"00000003","bytes":2147483648,"tools":1}
        {"t":"l","at":13,"sid":"00000003","bytes":8,"tools":1,"bytes":4}
        {"t":"l","at":13,"sid":"00000003","bytes":8,"tools":1}!
        JSONL
      summary = Gori::MCP::UsageLog::Summary.read(path, Time.unix(10))
      summary.catalogue_bytes.should eq([0_i64, 2147483647_i64, 4_i64])
      {summary.sessions, summary.idle_sessions}.should eq({3, 2})
    end
  end
end

describe Gori::MCP::UsageLog::Summary do
  it "aggregates recurring labels across many distinct sessions and a rotation" do
    with_usage_file do |path|
      File.open("#{path}.1", "w") do |file|
        2500.times do |i|
          sid = i.to_s(16).rjust(8, '0')
          file.puts %({"t":"l","at":1,"sid":"#{sid}","bytes":8,"tools":1})
        end
      end
      log = Gori::MCP::UsageLog.new(path, "00000000")
      log.session(usage_session("editor"))
      log.call("list_notes", ["limit"], 0, "ok", nil, 1, 0_i64, true)
      summary = Gori::MCP::UsageLog::Summary.read(path)
      {summary.sessions, summary.idle_sessions}.should eq({2500, 2499})
      summary.clients["editor"].should eq(1)
      summary.tools["list_notes"].args["limit"].should eq(1)
    end
  end
end

describe Gori::MCP::UsageLog::Summary do
  it "keeps the last session active across tool changes, alternate spellings and a rotation" do
    with_usage_file do |path|
      File.write("#{path}.1", <<-JSONL)
        {"t":"l","at":1,"sid":"00000001","bytes":10,"tools":2}
        {"t":"l","at":2,"sid":"00000001","bytes":11,"tools":2}
        {"t":"c","at":2,"sid":"00000001","tool":"first","args":["a","a","b"],"result":"ok","bytes":5,"ms":2}
        JSONL
      File.write(path, <<-JSONL)
        {"t":"l","at":3,"sid":"00000001","bytes":12,"tools":2}
        {"t":"c","at":4,"sid":"00000001","tool":"second","args":["a","b"],"result":"ok","bytes":7,"ms":3,"undelivered":true}
        {"t":"c","at":4,"sid":"00000002","tool":"second","args":[],"result":"ok","bytes":8,"ms":4}
        {"t":"c","at":5,"sid":"00000002","tool":"first","args":["b","a","c"],"result":"ok","bytes":9,"ms":5}
        {"t":"l","at":6,"sid":"00000003","bytes":13,"tools":2}
        {"sid":"00000003","at":7,"t":"c","tool":"first"}
        {"t":"l","at":8,"sid":"00000003","bytes":14,"tools":2}
        {"t":"l","at":9,"sid":"00000004","bytes":15,"tools":2}
        JSONL
      summary = Gori::MCP::UsageLog::Summary.read(path)
      {summary.sessions, summary.idle_sessions}.should eq({4, 1})
      summary.catalogue_bytes.should eq([10, 11, 12, 13, 14, 15])
      summary.tools["first"].args.should eq({"a" => 3, "b" => 2, "c" => 1})
      summary.tools["second"].args.should eq({"a" => 1, "b" => 1})
      summary.tools["second"].undelivered.should eq(1)
      summary.tools["first"].bytes.should eq([5, 9])
    end
  end

  it "keeps refusals separate and honors later timestamp and kind keys on edited lines" do
    with_usage_file do |path|
      File.write(path, <<-'JSONL')
        {"t":"c","at":9,"sid":"11111111","unknown":"past","result":"UNKNOWN_TOOL"}
        {"t":"c","at":10,"sid":"22222222","unknown":"?","result":"UNKNOWN_TOOL"}
        {"t":"c","at":11,"sid":"22222222","unknown":"bad_2","result":"UNKNOWN_TOOL"}
        {"t":"c","at":12,"sid":"33333333","tool":"list_notes","result":"NOT_SERVED"}
        {"t":"c","at":12,"sid":"44444444","unknown":"BAD-!_2","result":"UNKNOWN_TOOL"}
        {"t":"l","at":1,"sid":"55555555","bytes":11,"tools":2,"at":13}
        {"t":"l","at":1,"sid":"66666666","bytes":12,"tools":2,"t":"s","client":"editor"}
        {"t":"l","at":10,"sid":"66666666","bytes":13,"tools":2}
        {"t":"l","at":1,"sid":"77777777","bytes":14,"tools":2,"a\u0074":12}
        {"t":"l","at":2,"sid":"88888888","bytes":15,"tools":2}
        JSONL
      summary = Gori::MCP::UsageLog::Summary.read(path, Time.unix(10))
      summary.unknown.should eq({"?" => 1, "bad_2" => 2})
      summary.not_served.should eq({"list_notes" => 1})
      summary.catalogue_bytes.should eq([11, 13, 14])
      summary.clients["editor"].should eq(1)
      {summary.sessions, summary.idle_sessions, summary.calls}.should eq({6, 3, 0})
    end
  end

  it "selects exact upper medians across all four counter bytes without mutating inputs" do
    rng = Random.new(431)
    [65536_i64, 1_i64 << 24, Int32::MAX.to_i64].each do |top|
      [256, 257, 4096].each do |n|
        [0_i64, top - 512].each do |bottom|
          values = Array.new(n) { rng.rand(bottom..top) }
          values[0] = top
          values[1] = bottom
          original = values.dup
          Gori::MCP::UsageLog::Summary.median(values).should eq(original.sort[n // 2])
          values.should eq(original)
        end
      end
    end
  end
end

describe Gori::MCP::UsageLog do
  it "encodes a listing exactly once with the original session id and current counters" do
    with_usage_file do |path|
      sid = "q\"\n한글\\\u0001"
      now = 1_i64
      log = Gori::MCP::UsageLog.new(path, sid, -> { Time.unix(now) })
      log.list(0, 11)
      now = 2147483648_i64
      log.list(Int32::MAX, 12)
      log.refused("list_notes", true)
      expected = [
        {t: "l", at: 1, sid: sid, bytes: 0, tools: 11}.to_json,
        {t: "l", at: now, sid: sid, bytes: Int32::MAX, tools: 12}.to_json,
        {t: "c", at: now, sid: sid, tool: "list_notes", result: "NOT_SERVED"}.to_json,
      ]
      File.read(path).should eq(expected.join('\n') + "\n")
    end
  end
end

describe Gori::MCP::UsageLog::Summary do
  it "owns labels across buffer refills, CRLF, long rows, rotation and missing final newlines" do
    with_usage_file do |path|
      session = %({"t":"s","at":1,"sid":"1234abcd","client":"terminal","other":"#{"x" * 70000}"})
      prefix = %({"t":"c","at":10,"sid":"1234abcd","tool":"projects","args":["limit","limit"],)
      suffix = %(,"bytes":1000,"ms":2})
      call = prefix + %("result":"BAD","field":"limit") + suffix
      File.write(path + ".1", session + "\r\n" + (call + "\r\n") * 800 + call)
      File.write(path, (prefix + %("result":"ok") + suffix + "\n") * 800 + call)
      summary = Gori::MCP::UsageLog::Summary.read(path, Time.unix(10))
      summary.clients.should eq({"terminal" => 1})
      stat = summary.tools["projects"]
      stat.calls.should eq(1602)
      stat.args.should eq({"limit" => 3204})
      stat.error_codes.should eq({"BAD:limit" => 802})
      stat.ms.should eq(Array.new(1602, 2_i64))
    end
  end

  it "fully validates a row before dropping it or recording any fields" do
    with_usage_file do |path|
      head = %({"t":"c","at":3,"sid":"abcdef12","tool":"tool","args":["key"],)
      row = head + %("result":"FAIL","bytes":7,"ms":11)
      File.write(path, [
        row + "}",
        row + %(,"at":5,"tool":"other","result":"ok"}),
        row + %(,"\\u0061t":5,"field":"a b"}),
        row.sub(%("at":3), %("at":05)) + "}",
        row.sub(%("at":3), %("at":5)) + "}trailing",
        row.sub(%("at":3), %("at":5)) + %(,"at":2}),
        row.sub(%("at":3), %("at":5)) + %(,"result":"NOT_SERVED"}),
        %({"t":"c","at":5,"sid":"abcd1234","unknown":"?","result":"UNKNOWN_TOOL"}),
        %({"t":"c","at":5,"sid":"abcd1234","unknown":"UPPER","result":"UNKNOWN_TOOL"}),
      ].join('\n'))
      s = Gori::MCP::UsageLog::Summary.read(path, Time.unix(5))
      s.calls.should eq(2)
      s.tools["other"].errors.should eq(0)
      s.tools["tool"].error_codes.should eq({"FAIL:a b" => 1})
      s.tools["tool"].args.should eq({"key" => 1})
      s.not_served.should eq({"tool" => 1})
      s.unknown.should eq({"?" => 1, "upper" => 1})
    end
  end
end
