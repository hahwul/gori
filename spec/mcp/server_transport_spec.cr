require "../spec_helper"
require "../support/mcp_harness"

# An origin that completes the TCP handshake and then says nothing, so a send_request
# against it occupies the tools worker until its own idle timeout fires. The socket is held
# by the fiber for the life of the example (the spec's timeout, not the origin's, ends it).
private def start_silent_origin : Int32
  origin = TCPServer.new("127.0.0.1", 0)
  port = origin.local_address.port
  spawn do
    conn = origin.accept?
    sleep 5.seconds
    conn.try(&.close) rescue nil
    origin.close rescue nil
  rescue
    origin.close rescue nil
  end
  port
end

private INIT = %({"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"t","version":"0"}}})

# Output pipe that dies on the first write (client process vanished). Counts write
# attempts so a test can prove the run loop STOPPED after the broken write rather
# than continuing to process further requests.
private class BrokenOutput < IO
  getter writes = 0

  def read(slice : Bytes) : Int32
    0
  end

  def write(slice : Bytes) : Nil
    @writes += 1
    raise IO::Error.new("broken pipe")
  end
end

# Input pipe that yields one chunk then raises mid-read (connection reset), to
# prove the run loop treats a broken transport as a clean end of session.
private class BrokenInput < IO
  def initialize(@chunk : Bytes)
    @pos = 0
  end

  def read(slice : Bytes) : Int32
    # Serve the whole chunk (across as many reads as gets needs), then blow up on
    # the read that would fetch the NEXT line — the transport died mid-session.
    raise IO::Error.new("connection reset") if @pos >= @chunk.size
    n = Math.min(slice.size, @chunk.size - @pos)
    slice.copy_from(@chunk[@pos, n])
    @pos += n
    n
  end

  def write(slice : Bytes) : Nil
  end
end

# The structuredContent emitter has to answer for shapes no tool in the tree produces
# today (a bare scalar, a text that is not one whole JSON document) — that is the point of
# the guard, so it is reachable from here rather than only through whichever tool happens
# to return the shape this month.
class Gori::MCP::Server
  def spec_structured(text : String) : String
    JSON.build { |j| j.object { emit_structured(j, text) } }
  end
end

# A captured request line is parsed with a plain `String.new` over wire bytes (no scrub) and
# SQLite round-trips those bytes verbatim, so anything derived from captured traffic can be
# invalid UTF-8. The stdio JSON-RPC transport carries UTF-8 TEXT: one bad byte anywhere makes
# a strict client reject the entire response line, not just the offending field.
private def seed_invalid_utf8_flow(store) : Int64
  bad_target = String.new(Bytes[0x2f, 0x63, 0x61, 0x66, 0xe9]) # "/caf\xE9" — not valid UTF-8
  bad_target.valid_encoding?.should be_false
  store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: 1_i64, scheme: "https", host: "acme.test", port: 443,
    method: "GET", target: bad_target, http_version: "HTTP/1.1",
    head: "GET #{bad_target} HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice, source: Gori::FlowSource::Kind::Proxy))
end

# A WS origin that upgrades, then reads until the client stops — so a multi-frame send
# (unlike start_mcp_ws_origin's single read-then-close) is not racing a shut socket.
private def start_mcp_ws_sink_origin : Int32
  origin = TCPServer.new("127.0.0.1", 0)
  port = origin.local_address.port
  spawn do
    next unless conn = origin.accept?
    conn.read_timeout = 2.seconds
    head = Gori::Proxy::Codec::Http1.read_head(conn).not_nil!
    key = String.new(head).each_line
      .find(&.downcase.starts_with?("sec-websocket-key:"))
      .try(&.split(':', 2).[1].strip) || ""
    accept = Base64.strict_encode(Digest::SHA1.digest(key + Gori::Repeater::WsEngine::GUID))
    conn << "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n" \
            "Connection: Upgrade\r\nSec-WebSocket-Accept: #{accept}\r\n\r\n"
    conn.flush
    buf = Bytes.new(4096)
    loop { break if conn.read(buf) == 0 }
  rescue
  ensure
    conn.try(&.close) rescue nil
    origin.close rescue nil
  end
  port
end

describe Gori::MCP::Server do
  describe "transport resilience" do
    it "shuts down cleanly (no unhandled error) when the output pipe breaks mid-write" do
      with_store do |store|
        # Two requests queued; the first response write breaks the pipe. The loop
        # must stop — the second request is never processed (writes stays at 1).
        input = IO::Memory.new("#{INIT}\n#{INIT}\n")
        sink = BrokenOutput.new
        Gori::MCP::Server.new(store,
          allow_actions: true, verify_upstream: false,
          input: input, output: sink).run
        sink.writes.should eq(1)
      end
    end

    # Skipping the queued request's answer is not enough: a `create_*` behind the broken
    # write used to run anyway, a change nobody was left to be told about.
    it "does not run a request queued behind the broken write" do
      with_store do |store|
        note = %({"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"create_note","arguments":{"text":"after-pipe-broke"}}})
        Gori::MCP::Server.new(store, allow_actions: true, verify_upstream: false,
          input: IO::Memory.new("#{INIT}\n#{note}\n"), output: BrokenOutput.new).run
        out = mcp_drive(store, %({"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"list_notes","arguments":{}}}))
        out[0]["result"]["content"][0]["text"].as_s.should_not contain("after-pipe-broke")
      end
    end

    # A real pipe, with the `exit_on_broken_pipe` STDOUT is born with: the EPIPE used to exit
    # the process with 141 before any shutdown ran — here it would kill the spec runner.
    it "survives EPIPE on a file-descriptor output that exits on a broken pipe" do
      with_store do |store|
        reader, writer = IO.pipe
        reader.close
        {% if IO::FileDescriptor.has_method?(:exit_on_broken_pipe=) %} writer.exit_on_broken_pipe = true {% end %}
        Gori::MCP::Server.new(store, allow_actions: true, verify_upstream: false,
          input: IO::Memory.new("#{INIT}\n"), output: writer).run
        writer.close rescue nil
      end
    end

    it "ends the session when the response pipe breaks with stdin still open" do
      input, client_writer = IO.pipe
      client_reader, output = IO.pipe
      client_reader.close
      server = Gori::MCP::Server.new(allow_actions: false, verify_upstream: true, input: input, output: output)
      done = Channel(Nil).new(1)
      spawn do
        server.run
      ensure
        done.send(nil)
      end
      client_writer.puts(INIT)
      stopped = select
      when done.receive then true
      when timeout(3.seconds) then false
      end
      stopped.should be_true
    ensure
      client_writer.try(&.close)
      input.try(&.close)
      output.try(&.close)
    end

    it "answers a line whose bytes are not valid UTF-8 and keeps serving" do
      with_store do |store|
        bad = %({"jsonrpc":"2.0","id":9,"method":"ping","params":) + "\xff\xfe}"
        bad.valid_encoding?.should be_false
        out = mcp_drive(store, bad, INIT)
        out.size.should eq(2)
        out[0]["error"]["code"].as_i.should eq(-32700)
        out[0]["id"].as_i.should eq(9)
        out[1]["result"]["serverInfo"]["name"].as_s.should eq("gori")
      end
    end

    it "accepts a UTF-8 BOM before the handshake only at the start of the stream" do
      replies = mcp_drive(nil, "\uFEFF#{INIT}", "\uFEFF#{INIT}")
      replies.first["result"]["serverInfo"]["name"].as_s.should eq("gori")
      replies.last["error"]["code"].as_i.should eq(-32700)
    end

    it "rejects invalid UTF-8 inside a string before writing and keeps serving" do
      with_store do |store|
        bad = %({"jsonrpc":"2.0","id":"요청","method":"tools/call","params":{"name":"create_note","arguments":{"text":"bad\xff"}}})
        good = %({"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"list_notes"}})
        replies = mcp_drive(store, bad, good)
        replies.size.should eq(2)
        replies.first["id"].as_s.should eq("요청")
        replies.first["error"]["code"].as_i.should eq(-32700)
        mcp_tool_payload(replies.last)["notes"].as_a.should be_empty
      end
    end

    it "keeps multiline structured JSON on one stdio line without changing string escapes" do
      server = Gori::MCP::Server.new(nil, allow_actions: false, verify_upstream: false)
      text = "[\r\n  \"한글\\n두 줄\"\n]"
      frame = server.spec_structured(text)
      frame.should_not match(/[\r\n]/)
      JSON.parse(frame)["structuredContent"]["items"].should eq(JSON.parse(text))
    end

    # structuredContent is copied through from the tool's own JSON text rather than parsed
    # and rebuilt. These pin the two things the copy has to keep doing: the MCP object shape
    # (an array payload is wrapped under `items`), and the refusal to emit anything that is
    # not exactly one JSON document — a raw copy of a half-JSON text would break the frame.
    # oast_presets answered a bare array until #1395; it now answers `{items}` itself, which is
    # the shape the wrapper gave it, so its structuredContent is unchanged. The wrapper itself is
    # pinned on `spec_structured` in the next example.
    it "keeps an {items} tool payload's structuredContent the shape the array wrapper gave it" do
      with_store do |store|
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"oast_presets","arguments":{}}})
        sc = mcp_drive(store, call)[0]["result"]["structuredContent"]
        sc.as_h.keys.should eq(["items"])
        sc["items"].as_a.should_not be_empty
      end
    end

    it "emits no structuredContent for a text a raw copy could not carry" do
      server = Gori::MCP::Server.new(nil, allow_actions: false, verify_upstream: false,
        input: IO::Memory.new, output: IO::Memory.new)
      server.spec_structured(%({"a":1})).should eq(%({"structuredContent":{"a":1}}))
      server.spec_structured(%([1,2])).should eq(%({"structuredContent":{"items":[1,2]}}))
      server.spec_structured("5").should eq(%({"structuredContent":{"value":5}}))
      server.spec_structured("plain sentence").should eq("{}")
      server.spec_structured(%({"a":1} and then some)).should eq("{}")
    end

    # The reader/worker split exists for exactly this: a `ping` is a liveness probe, and a
    # client whose probe stalls behind a long tool call concludes the server is dead and
    # kills it mid-work. `SlowInput` holds the stream open past the tool call the way a real
    # client's idle connection does, so the ping is genuinely concurrent with the tool.
    it "answers ping while a tool call is still running" do
      with_store do |store|
        port = start_silent_origin # accepts, then never answers: send_request waits out its timeout
        send = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":) +
               %({"name":"send_request","arguments":{"url":"http://127.0.0.1:#{port}/",) +
               %("allow_unscoped":true,"timeout_ms":1500}}})
        started = Time.instant
        out = mcp_drive(store, send, %({"jsonrpc":"2.0","id":2,"method":"ping"}))
        # The ping came back FIRST — it did not wait out the request in front of it. Before
        # the reader/worker split this line arrived only after the whole timeout elapsed.
        out.map(&.["id"].as_i).should eq([2, 1])
        (Time.instant - started).should be >= 1.second # …and the slow call really was slow
      end
    end

    it "drops the response to a request the client cancelled" do
      with_store do |store|
        call = %({"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"project_info","arguments":{}}})
        cancel = %({"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":7,"reason":"timed out"}})
        # The cancel is read (and recorded) by the reader before the worker gets to id 7.
        out = mcp_drive(store, call, cancel, %({"jsonrpc":"2.0","id":8,"method":"ping"}))
        out.map(&.["id"].as_i).should eq([8]) # 7's answer suppressed, 8 still served
      end
    end

    it "never runs a request cancelled while it was still queued" do
      with_store do |store|
        call = %({"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"create_note",) +
               %("arguments":{"text":"cancelled-before-start"}}})
        cancel = %({"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":7}})
        list = %({"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"list_notes","arguments":{}}})
        # Suppressing the reply alone left the note written with nothing telling the client so.
        out = mcp_drive(store, call, cancel, list)
        out.map(&.["id"].as_i).should eq([8])
        out[0]["result"]["content"][0]["text"].as_s.should_not contain("cancelled-before-start")
      end
    end

    it "keeps a cancellation for an id it never held from accumulating" do
      with_store do |store|
        cancel = %({"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"never-sent"}})
        out = mcp_drive(store, cancel, %({"jsonrpc":"2.0","id":"never-sent","method":"ping"}))
        # A cancel that arrived before (or without) its request must not silence a LATER
        # request that happens to reuse the id — nothing was pending, so nothing was recorded.
        out.map(&.["id"].as_s).should eq(["never-sent"])
      end
    end

    # stdin closing is the client ending the session. A `wait_ms` hold in flight used to run
    # its whole wait before the shutdown that stops live jobs, so a fuzz run went on hitting the
    # target for up to 30 s after the client had gone. The hold still answers, just at once.
    it "cuts a held wait_ms short once stdin closes, and still answers it" do
      with_store do |store|
        top = mcp_seed_flow(store, "acme.test", "GET", "/a")
        wait = %({"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"list_history",) +
               %("arguments":{"since":#{top},"wait_ms":30000}}})
        started = Time.instant
        out = mcp_drive(store, INIT, wait)
        (Time.instant - started).should be < 5.seconds
        out.map(&.["id"].as_i).should eq([1, 2])
        out[1]["result"]["isError"]?.should_not eq(JSON::Any.new(true))
      end
    end

    it "ends the session cleanly when the input stream raises mid-read" do
      with_store do |store|
        sink = IO::Memory.new
        Gori::MCP::Server.new(store,
          allow_actions: true, verify_upstream: false,
          input: BrokenInput.new("#{INIT}\n".to_slice), output: sink).run
        # The one complete request before the read error was still answered.
        lines = sink.to_s.each_line.reject(&.strip.empty?).to_a
        lines.size.should eq(1)
        JSON.parse(lines[0])["result"]["serverInfo"]["name"].should eq(JSON::Any.new("gori"))
      end
    end
  end

  describe "handshake" do
    it "answers initialize with capabilities + serverInfo" do
      with_store do |store|
        out = mcp_drive(store, INIT)
        out.size.should eq(1)
        res = out[0]["result"]
        res["protocolVersion"].as_s.should eq("2025-06-18")
        res["capabilities"]["tools"].as_h.should be_empty
        res["capabilities"]["prompts"]["listChanged"].as_bool.should be_false
        res["serverInfo"]["name"].as_s.should eq("gori")
        res["serverInfo"]["version"].as_s.should eq(Gori::VERSION)
        out[0]["id"].as_i.should eq(1)
      end
    end

    it "echoes the client's protocolVersion when it is a supported revision" do
      with_store do |store|
        line = %({"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05"}})
        mcp_drive(store, line)[0]["result"]["protocolVersion"].as_s.should eq("2024-11-05")
      end
    end

    # The rest of the era negotiation — the modern `_meta` path, `server/discover`, the
    # version refusal — lives in spec/mcp/protocol_spec.cr beside the module that owns it.
    it "falls back to the newest handshake revision for an unsupported/garbage protocolVersion" do
      with_store do |store|
        line = %({"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"1999-01-01"}})
        mcp_drive(store, line)[0]["result"]["protocolVersion"].as_s.should eq(Gori::MCP::Protocol::LEGACY_LATEST)
      end
    end

    it "preserves the id type (string stays string)" do
      with_store do |store|
        line = %({"jsonrpc":"2.0","id":"abc","method":"ping"})
        out = mcp_drive(store, line)
        out[0]["id"].as_s.should eq("abc")
        out[0]["result"].as_h.should be_empty
      end
    end

    it "treats a notification (no id) as silent — no response" do
      with_store do |store|
        out = mcp_drive(store, %({"jsonrpc":"2.0","method":"notifications/initialized"}))
        out.should be_empty
      end
    end

    it "answers a message carrying no method at all, id or not" do
      with_store do |store|
        # Silence is for a NOTIFICATION — no id, but a method. An object naming no method is
        # malformed, and JSON-RPC answers it at null rather than dropping it on the floor.
        out = mcp_drive(store, %({"jsonrpc":"2.0","params":{}}))
        out.size.should eq(1)
        out[0]["id"].raw.should be_nil
        out[0]["error"]["code"].as_i.should eq(-32600)
      end
    end
  end

  describe "request parameters" do
    it "reports a malformed params object or metadata on both request paths" do
      with_store do |store|
        {
          %({"jsonrpc":"2.0","id":"bad","method":"ping","params":false})              => "params",
          %({"jsonrpc":"2.0","id":"bad","method":"tools/list","params":["cursor"]})   => "params",
          %({"jsonrpc":"2.0","id":"bad","method":"initialize","params":"2025-06-18"}) => "params",
          %({"jsonrpc":"2.0","id":"bad","method":"tools/list","params":{"_meta":[]}}) => "params._meta",
        }.each do |line, field|
          good = %({"jsonrpc":"2.0","id":1,"method":"ping","params":null})
          responses = mcp_drive(store, line, good)
          responses.size.should eq(2)
          error = responses.find! { |r| r["id"] == "bad" }["error"]
          error["code"].as_i.should eq(-32602)
          error["message"].as_s.should contain("'#{field}' must be an object")
          responses.find! { |r| r["id"] == 1 }["result"].as_h.should be_empty
        end
      end
    end

    it "reports malformed parameters per batch member and stays silent for notifications" do
      with_store do |store|
        notification = %({"jsonrpc":"2.0","method":"notifications/initialized","params":[]})
        batch = "[" + {
          notification,
          %({"jsonrpc":"2.0","id":1,"method":"ping","params":[]}),
          %({"jsonrpc":"2.0","id":2,"method":"ping","params":{"_meta":null}}),
        }.join(',') + "]"
        responses = mcp_drive(store, notification, batch)
        responses.size.should eq(1)
        members = responses[0].as_a
        members.size.should eq(2)
        members[0]["id"].as_i.should eq(1)
        members[0]["error"]["code"].as_i.should eq(-32602)
        members[1]["id"].as_i.should eq(2)
        members[1]["result"].as_h.should be_empty
      end
    end
  end

  # SUPPORTED_VERSIONS advertises 2025-03-26 — the one MCP revision that REQUIRES receiving
  # JSON-RPC batches (2025-06-18 removed batching again). A batch used to come back as a
  # single `Invalid Request` at id null, so a client tracking one promise per request in the
  # batch resolved none of them and hung on a revision the server had just claimed.
  describe "JSON-RPC batches" do
    it "answers a batch with one array, correlated per member id" do
      with_store do |store|
        batch = %([{"jsonrpc":"2.0","id":1,"method":"ping"},) +
                %({"jsonrpc":"2.0","method":"notifications/initialized"},) +
                %({"jsonrpc":"2.0","id":"two","method":"ping"}])
        out = mcp_drive(store, batch)
        out.size.should eq(1) # one framed line, not three
        arr = out[0].as_a
        # The notification contributes nothing; the two requests keep their own id types.
        arr.size.should eq(2)
        arr[0]["id"].as_i.should eq(1)
        arr[0]["result"].as_h.should be_empty
        arr[1]["id"].as_s.should eq("two")
        arr[1]["result"].as_h.should be_empty
      end
    end

    it "answers a bad member beside its siblings instead of voiding the batch" do
      with_store do |store|
        batch = %([{"jsonrpc":"2.0","id":1,"method":"ping"},"garbage",) +
                %({"jsonrpc":"2.0","id":9,"method":"nope"}])
        arr = mcp_drive(store, batch)[0].as_a
        arr.size.should eq(3)
        arr[0]["result"].as_h.should be_empty
        arr[1]["id"].raw.should be_nil # a non-object member has no id to answer with
        arr[1]["error"]["code"].as_i.should eq(-32600)
        arr[2]["id"].as_i.should eq(9)
        arr[2]["error"]["code"].as_i.should eq(-32601)
      end
    end

    it "stays silent for an all-notification batch" do
      with_store do |store|
        # `[]` back would be a protocol violation of its own, not a harmless empty answer.
        batch = %([{"jsonrpc":"2.0","method":"notifications/initialized"},) +
                %({"jsonrpc":"2.0","method":"notifications/cancelled"}])
        mcp_drive(store, batch).should be_empty
      end
    end

    it "answers an unparseable batch at id null, not at its first member's id" do
      with_store do |store|
        # `1e400` is legal JSON that Crystal's Float64 parser refuses, so the whole LINE
        # fails to parse. In a batch the first id belongs to member 1, and answering the
        # whole batch under it resolves only one of the client's promises.
        batch = %([{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"limit":1e400}},) +
                %({"jsonrpc":"2.0","id":2,"method":"ping"}])
        out = mcp_drive(store, batch)
        out.size.should eq(1)
        out[0]["id"].raw.should be_nil
        out[0]["error"]["code"].as_i.should eq(-32700)
      end
    end

    it "answers a member with neither method nor id, keeping the array aligned" do
      with_store do |store|
        # A client correlating responses to members BY POSITION needs one element per
        # member; a silently skipped member shifts every response after it.
        batch = %([{"jsonrpc":"2.0","id":1,"method":"ping"},{"jsonrpc":"2.0","params":{}}])
        arr = mcp_drive(store, batch)[0].as_a
        arr.size.should eq(2)
        arr[0]["id"].as_i.should eq(1)
        arr[1]["id"].raw.should be_nil
        arr[1]["error"]["code"].as_i.should eq(-32600)
      end
    end

    it "rejects an empty batch with a single null-id error" do
      with_store do |store|
        out = mcp_drive(store, "[]")
        out.size.should eq(1)
        out[0]["id"].raw.should be_nil
        out[0]["error"]["code"].as_i.should eq(-32600)
      end
    end

    it "runs real tool calls inside a batch" do
      with_store do |store|
        mcp_seed_flow(store, "ex.com", "GET", "/a", 200)
        batch = %([{"jsonrpc":"2.0","id":1,"method":"tools/call",) +
                %("params":{"name":"list_history","arguments":{"limit":1}}},) +
                %({"jsonrpc":"2.0","id":2,"method":"tools/list"}])
        arr = mcp_drive(store, batch)[0].as_a
        arr.size.should eq(2)
        arr[0]["result"]["isError"].as_bool.should be_false
        JSON.parse(arr[0]["result"]["content"][0]["text"].as_s)["flows"].as_a.size.should eq(1)
        arr[1]["result"]["tools"].as_a.should_not be_empty
      end
    end
  end

  describe "tools/list" do
    it "lists read tools and gates action/write tools behind allow_actions" do
      with_store do |store|
        listing = %({"jsonrpc":"2.0","id":2,"method":"tools/list"})

        full = mcp_drive(store, listing, allow_actions: true)[0]["result"]["tools"].as_a
        names = full.map(&.["name"].as_s)
        names.should contain("list_history")
        names.should contain("get_flow")
        names.should contain("ql_reference")
        names.should contain("project_info")
        names.should contain("get_repeater_context")
        names.should contain("send_request")
        names.should contain("send_websocket")
        names.should contain("create_issue")
        names.should contain("update_issue")
        # every tool has a well-formed object schema
        full.each do |t|
          t["name"].as_s.should_not be_empty
          t["description"].as_s.should_not be_empty
          t["inputSchema"]["type"].as_s.should eq("object")
        end

        ro = mcp_drive(store, listing, allow_actions: false)[0]["result"]["tools"].as_a
        ro_names = ro.map(&.["name"].as_s)
        ro_names.should contain("list_history")
        ro_names.should_not contain("send_request")
        ro_names.should_not contain("create_issue")
        ro_names.should_not contain("update_issue")
      end
    end
  end

  describe "error channels" do
    it "returns -32600 with echoed id when method is missing" do
      with_store do |store|
        out = mcp_drive(store, %({"jsonrpc":"2.0","id":"req-1"}))
        out[0]["error"]["code"].as_i.should eq(-32600)
        out[0]["id"].as_s.should eq("req-1")
      end
    end

    # A wrong id is worse than none: it resolves some other request the client is waiting on.
    it "recovers no id from a longer or fractional number than it can echo" do
      with_store do |store|
        [%({"jsonrpc":"2.0","id":12345678901234567890,"method":"ping"}),
         %({"jsonrpc":"2.0","id":1abc,"method":"x"),
         %({"jsonrpc":"2.0","id":1.5,"method":"x","params":{bad),
         %({"jsonrpc":"2.0","id":1.5,"x":{"id":3},"method":"x","params":{bad)].each do |line|
          out = mcp_drive(store, line)
          out.size.should eq(1)
          out[0]["id"].raw.should be_nil
        end
      end
    end

    it "recovers the top-level id regardless of field order, nesting or JSON escapes" do
      with_store do |store|
        lines = {
          %({"jsonrpc":"2.0","trace":{"id":77},"id":44,"method":"tools/list","params":{bad),
          %({"jsonrpc":"2.0","method":"tools/list","id":"method","params":{bad),
          %({"jsonrpc":"2.0","id":"req\\u002d3","method":"tools/list","params":{bad),
        }
        out = mcp_drive(store, *lines)
        out.map(&.["error"]["code"].as_i).should eq([-32700, -32700, -32700])
        out.map(&.["id"].raw).should eq([44_i64, "method", "req-3"])
      end
    end

    it "does not recover an id from a nested field or an ambiguous duplicate" do
      with_store do |store|
        lines = {
          %({"jsonrpc":"2.0","trace":{"id":77},"method":"tools/list","params":{bad),
          %({"jsonrpc":"2.0","id":44,"id":55,"method":"tools/list","params":{bad),
          %({"jsonrpc":"2.0","id":44,"id":55abc,"method":"tools/list"),
          "invalid " + %({"jsonrpc":"2.0","id":77,"method":"ping"}),
        }
        out = mcp_drive(store, *lines)
        out.map(&.["error"]["code"].as_i).should eq([-32700, -32700, -32700, -32700])
        out.each(&.["id"].raw.should(be_nil))
      end
    end

    it "recovers a 19-digit id that still fits Int64" do
      with_store do |store|
        out = mcp_drive(store, %({"jsonrpc":"2.0","id":9007199254740993123,"method":"x","params":{bad))
        out[0]["id"].as_i64.should eq(9007199254740993123_i64)
      end
    end

    it "answers a parse error with id null and keeps serving" do
      with_store do |store|
        # Correlated by id, not by position: `ping` is answered by the READER, ahead of a
        # queue it must never wait behind, so it can legitimately overtake the error that
        # was read before it. JSON-RPC pairs a response to its request by id alone.
        out = mcp_drive(store, "{not json", %({"jsonrpc":"2.0","id":1,"method":"ping"}))
        parse_error = out.find! { |r| r["error"]?.try(&.["code"].as_i) == -32700 }
        parse_error["id"].raw.should be_nil
        pong = out.find! { |r| r["id"]?.try(&.as_i?) == 1 }
        pong["result"].as_h.should be_empty # loop recovered
      end
    end

    it "returns -32601 for an unknown method" do
      with_store do |store|
        out = mcp_drive(store, %({"jsonrpc":"2.0","id":1,"method":"bogus/method"}))
        out[0]["error"]["code"].as_i.should eq(-32601)
      end
    end

    # An unknown tool is a PROTOCOL error, which is where the spec puts it by name
    # ("Protocol Errors … Unknown tool"): the call never reached a tool, so there is no tool
    # result to carry. It used to come back `isError` — the full reasoning, and the line
    # between this and a tool that ran and failed, is in spec/mcp/protocol_spec.cr.
    it "returns -32602 for an unknown tool, in either era" do
      with_store do |store|
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"nope","arguments":{}}})
        resp = mcp_drive(store, call)[0]
        resp["result"]?.should be_nil
        resp["error"]["code"].as_i.should eq(-32602)
        resp["error"]["message"].as_s.should contain("nope")
      end
    end
  end

  describe "structured error contract" do
    # UNKNOWN_TOOL is still the tools-layer code — `Tools#call` answers it, and the
    # registry spec drives every name through that path — but it no longer reaches the wire
    # as a tool result: the server maps it to `-32602` above. The structured-error contract
    # covers the codes that DO, which is every one that came out of a tool that ran.
    it "codes an unknown tool UNKNOWN_TOOL at the tools layer" do
      with_store do |store|
        r = tools_for(store).call("nope", JSON.parse("{}"))
        r.error_code.should eq("UNKNOWN_TOOL")
        r.text.should contain("nope")
        r.retryable.should be_false
      end
    end

    it "codes a missing/invalid id INVALID_ARGUMENT (the residual default)" do
      with_store do |store|
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"get_flow","arguments":{}}})
        err = mcp_drive(store, call)[0]["result"]["structuredContent"]
        err["error_code"].as_s.should eq("INVALID_ARGUMENT")
      end
    end

    it "codes a bad flow id NOT_FOUND" do
      with_store do |store|
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"get_flow","arguments":{"id":9999}}})
        err = mcp_drive(store, call)[0]["result"]["structuredContent"]
        err["error_code"].as_s.should eq("NOT_FOUND")
      end
    end

    it "codes a query that compiles to nothing QUERY_SYNTAX with field:query" do
      with_store do |store|
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_history","arguments":{"query":"status:>=foo"}}})
        err = mcp_drive(store, call)[0]["result"]["structuredContent"]
        err["error_code"].as_s.should eq("QUERY_SYNTAX")
        err["field"].as_s.should eq("query")
      end
    end

    it "codes a disabled action tool TOOL_DISABLED in read-only mode" do
      with_store do |store|
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"create_issue","arguments":{"title":"x"}}})
        err = mcp_drive(store, call, allow_actions: false)[0]["result"]["structuredContent"]
        err["error_code"].as_s.should eq("TOOL_DISABLED")
      end
    end

    it "leaves a success payload's structuredContent unchanged (no error object)" do
      with_store do |store|
        mcp_seed_flow(store, "h.test", "GET", "/a", 200)
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_history","arguments":{}}})
        resp = mcp_drive(store, call)[0]["result"]
        resp["isError"].as_bool.should be_false
        resp["structuredContent"].as_h.has_key?("error_code").should be_false
      end
    end
  end

  describe "sensitive header redaction" do
    it "redacts auth headers in get_flow, reveals them with include_sensitive" do
      with_store do |store|
        id = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "https", host: "h.test", port: 443,
          method: "GET", target: "/", http_version: "HTTP/1.1",
          head: "GET / HTTP/1.1\r\nHost: h.test\r\nAuthorization: Bearer topsecret\r\nCookie: sid=abc\r\n\r\n".to_slice,
          body: nil, source: Gori::FlowSource::Kind::Proxy))
        store.update_response(Gori::Store::CapturedResponse.new(
          flow_id: id, status: 200,
          head: "HTTP/1.1 200 OK\r\nSet-Cookie: sid=xyz\r\nContent-Type: text/plain\r\n\r\n".to_slice, body: nil))

        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"get_flow","arguments":{"id":#{id}}}})
        p = mcp_tool_payload(mcp_drive(store, call)[0])
        p["request_head"].as_s.should contain("Authorization: [REDACTED]")
        p["request_head"].as_s.should contain("Cookie: [REDACTED]")
        p["request_head"].as_s.should_not contain("topsecret")
        p["request_head"].as_s.should_not contain("sid=abc")
        p["request_head"].as_s.should contain("Host: h.test") # non-sensitive kept
        p["response_head"].as_s.should contain("Set-Cookie: sid=[REDACTED]")
        p["response_head"].as_s.should_not contain("sid=xyz")
        p["sensitive_headers_redacted"].as_bool.should be_true
        p["sensitive_headers_note"].as_s.should contain("HEADS only")

        rawc = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"get_flow","arguments":{"id":#{id},"include_sensitive":true}}})
        raw = mcp_tool_payload(mcp_drive(store, rawc)[0])
        raw["request_head"].as_s.should contain("Bearer topsecret")
        raw["request_head"].as_s.should contain("sid=abc")
        raw.as_h.has_key?("sensitive_headers_redacted").should be_false
        raw.as_h.has_key?("sensitive_headers_note").should be_false
      end
    end

    # #2106: the flag used to be true whenever include_sensitive was omitted, so a dotenv
    # body read as "secrets were removed".
    it "leaves a body secret unmarked when no header value was replaced (#2106)" do
      with_store do |store|
        id = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "https", host: "shop.demo.test", port: 443,
          method: "GET", target: "/.env", http_version: "HTTP/1.1",
          head: "GET /.env HTTP/1.1\r\nHost: shop.demo.test\r\n\r\n".to_slice,
          body: nil, source: Gori::FlowSource::Kind::Proxy))
        store.update_response(Gori::Store::CapturedResponse.new(
          flow_id: id, status: 200,
          head: "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\n".to_slice,
          body: "DB_PASSWORD=hunter2\nMAIL_PASSWORD=x\n".to_slice))

        p = mcp_tool_payload(mcp_drive(store, %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"get_flow","arguments":{"id":#{id}}}}))[0])
        p.as_h.has_key?("sensitive_headers_redacted").should be_false
        p.as_h.has_key?("sensitive_headers_note").should be_false
        p.as_h.has_key?("body_redaction").should be_false
        p["response_body"]["text"].as_s.should contain("DB_PASSWORD=hunter2")
        p["response_body"]["text"].as_s.should contain("MAIL_PASSWORD=x")
      end
    end

    it "keeps a body secret when a header value was replaced (#2106)" do
      with_store do |store|
        id = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "https", host: "h.test", port: 443,
          method: "GET", target: "/", http_version: "HTTP/1.1",
          head: "GET / HTTP/1.1\r\nHost: h.test\r\nCookie: sid=abc\r\n\r\n".to_slice,
          body: nil, source: Gori::FlowSource::Kind::Proxy))
        store.update_response(Gori::Store::CapturedResponse.new(
          flow_id: id, status: 200,
          head: "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\n".to_slice,
          body: "DB_PASSWORD=hunter2\n".to_slice))

        p = mcp_tool_payload(mcp_drive(store, %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"get_flow","arguments":{"id":#{id}}}}))[0])
        p["request_head"].as_s.should contain("Cookie: [REDACTED]")
        p["request_head"].as_s.should_not contain("sid=abc")
        p["sensitive_headers_redacted"].as_bool.should be_true
        p["sensitive_headers_note"].as_s.should contain("body_redaction")
        p["response_body"]["text"].as_s.should contain("DB_PASSWORD=hunter2")
      end
    end

    it "sets the header flag when only an interim head withheld a cookie (#2106)" do
      with_store do |store|
        id = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "https", host: "h.test", port: 443,
          method: "GET", target: "/", http_version: "HTTP/1.1",
          head: "GET / HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice,
          body: nil, source: Gori::FlowSource::Kind::Proxy))
        interims = Gori::Store::Interims.new
        interims.add(103, "HTTP/1.1 103 Early Hints\r\nSet-Cookie: sid=early\r\n\r\n".to_slice)
        store.update_response(Gori::Store::CapturedResponse.new(
          flow_id: id, status: 200,
          head: "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\n".to_slice,
          body: "plain".to_slice, interims: interims))

        p = mcp_tool_payload(mcp_drive(store, %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"get_flow","arguments":{"id":#{id}}}}))[0])
        p["response_head"].as_s.should_not contain("[REDACTED]")
        p["interim"][0]["head"].as_s.should contain("sid=[REDACTED]")
        p["interim"][0]["head"].as_s.should_not contain("sid=early")
        p["sensitive_headers_redacted"].as_bool.should be_true
        p["response_body"]["text"].as_s.should eq("plain")
      end
    end

    it "omits the header flag on a report whose flow has only a body secret (#2106)" do
      with_store do |store|
        id = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "https", host: "shop.demo.test", port: 443,
          method: "GET", target: "/.env", http_version: "HTTP/1.1",
          head: "GET /.env HTTP/1.1\r\nHost: shop.demo.test\r\n\r\n".to_slice,
          body: nil, source: Gori::FlowSource::Kind::Proxy))
        store.update_response(Gori::Store::CapturedResponse.new(
          flow_id: id, status: 200,
          head: "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\n".to_slice,
          body: "DB_PASSWORD=hunter2\n".to_slice))
        store.insert_issue("dotenv", Gori::Store::Severity::High, "shop.demo.test", id)
        store.insert_issue("orphan", Gori::Store::Severity::Info, "shop.demo.test", nil)
        authed = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "https", host: "shop.demo.test", port: 443,
          method: "GET", target: "/session", http_version: "HTTP/1.1",
          head: "GET /session HTTP/1.1\r\nHost: shop.demo.test\r\nCookie: sid=abc\r\n\r\n".to_slice,
          body: nil, source: Gori::FlowSource::Kind::Proxy))
        store.update_response(Gori::Store::CapturedResponse.new(
          flow_id: authed, status: 200,
          head: "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\n".to_slice,
          body: "visible-body".to_slice))
        store.insert_issue("session", Gori::Store::Severity::High, "shop.demo.test", authed)
        tools = tools_for(store)

        body_only = mcp_ok_json(tools, "list_issues", %({"format":"markdown","query":"dotenv"}))
        body_only.as_h.has_key?("sensitive_headers_redacted").should be_false
        body_only.as_h.has_key?("sensitive_headers_note").should be_false
        body_only["document"].as_s.should contain("DB_PASSWORD=hunter2")

        none = mcp_ok_json(tools, "list_issues", %({"format":"markdown","query":"orphan"}))
        none.as_h.has_key?("sensitive_headers_redacted").should be_false
        none["document"].as_s.should contain("orphan")

        withheld = mcp_ok_json(tools, "list_issues", %({"format":"markdown","query":"session"}))
        withheld["sensitive_headers_redacted"].as_bool.should be_true
        withheld["sensitive_headers_note"].as_s.should contain("HEADS only")
        withheld["document"].as_s.should_not contain("sid=abc")
        withheld["document"].as_s.should contain("visible-body")
      end
    end

    it "redacts auth headers in get_repeater_context content" do
      with_store do |store|
        rid = store.insert_repeater(target: "https://h.test",
          request: "GET / HTTP/1.1\r\nHost: h.test\r\nAuthorization: Bearer topsecret\r\n\r\n".to_slice,
          http2: false, auto_cl: true, flow_id: nil, position: 0, sni: nil)
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"get_repeater_context","arguments":{"id":#{rid},"include_content":true}}})
        p = mcp_tool_payload(mcp_drive(store, call)[0])
        p["sensitive_headers_redacted"].as_bool.should be_true
        p["sensitive_headers_note"].as_s.should contain("HEADS only")
        sess = p["sessions"][0]
        sess["request"].as_s.should contain("Authorization: [REDACTED]")
        sess["request"].as_s.should_not contain("topsecret")

        rawc = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"get_repeater_context","arguments":{"id":#{rid},"include_content":true,"include_sensitive":true}}})
        raw = mcp_tool_payload(mcp_drive(store, rawc)[0])
        raw["sessions"][0]["request"].as_s.should contain("Bearer topsecret")
        raw.as_h.has_key?("sensitive_headers_redacted").should be_false
      end
    end

    it "omits the header flag when a repeater session withheld nothing (#2106)" do
      with_store do |store|
        rid = store.insert_repeater(target: "https://h.test",
          request: "GET / HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice,
          http2: false, auto_cl: true, flow_id: nil, position: 0, sni: nil)
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"get_repeater_context","arguments":{"id":#{rid},"include_content":true}}})
        p = mcp_tool_payload(mcp_drive(store, call)[0])
        p["sessions"][0]["request"].as_s.should contain("Host: h.test")
        p.as_h.has_key?("sensitive_headers_redacted").should be_false
        p.as_h.has_key?("sensitive_headers_note").should be_false
      end
    end

    it "sets sensitive_headers_redacted when get_flow redacts a chunked trailer" do
      with_store do |store|
        fid = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "https", host: "h.test", port: 443,
          method: "GET", target: "/chunked", http_version: "HTTP/1.1",
          head: "GET /chunked HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice,
          source: Gori::FlowSource::Kind::Proxy))
        store.update_response(Gori::Store::CapturedResponse.new(
          flow_id: fid, status: 200,
          head: "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nTrailer: Authorization\r\n\r\n".to_slice,
          body: "5\r\nhello\r\n0\r\nAuthorization: Bearer trailer-secret\r\n\r\n".to_slice))

        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"get_flow","arguments":{"id":#{fid}}}})
        p = mcp_tool_payload(mcp_drive(store, call)[0])
        p["sensitive_headers_redacted"].as_bool.should be_true
        p["response_body"]["trailers"][0]["value"].as_s.should eq("[REDACTED]")

        raw_call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"get_flow","arguments":{"id":#{fid},"include_sensitive":true}}})
        raw = mcp_tool_payload(mcp_drive(store, raw_call)[0])
        raw.as_h.has_key?("sensitive_headers_redacted").should be_false
        raw["response_body"]["trailers"][0]["value"].as_s.should eq("Bearer trailer-secret")
      end
    end
  end
end

describe "MCP JSON-RPC UTF-8 validity" do
  # Assert on the tool's RAW payload string, never on a parsed field: Crystal's JSON parser
  # reassembles an escaped string char-by-char and silently turns an invalid byte into
  # U+FFFD, so `JSON.parse(...)["target"]` reports clean text for a payload that is NOT.
  # Going through Tools (not Server) also bypasses the transport safety net, so these pin
  # the per-site Serialize.text calls rather than the net that backstops them.
  it "keeps an invalid-UTF-8 captured target out of list_history's payload" do
    with_store do |store|
      seed_invalid_utf8_flow(store)
      # Round-trip check: the store really does hand the invalid bytes back.
      store.recent_flows(10, nil, nil).first.target.valid_encoding?.should be_false

      payload = tools_for(store).call("list_history", JSON.parse("{}")).text
      payload.valid_encoding?.should be_true
      payload.should contain("caf")
    end
  end

  it "keeps it out of list_sitemap's and get_flow's payloads" do
    with_store do |store|
      id = seed_invalid_utf8_flow(store)
      tools = tools_for(store)
      tools.call("list_sitemap", JSON.parse("{}")).text.valid_encoding?.should be_true
      tools.call("get_flow", JSON.parse(%({"id":#{id}}))).text.valid_encoding?.should be_true
    end
  end

  it "keeps a repeater seeded from a captured request out of its payload" do
    with_store do |store|
      bad_host = String.new(Bytes[0x61, 0xe9, 0x2e, 0x74, 0x65, 0x73, 0x74]) # "a\xE9.test"
      store.insert_repeater("https://#{bad_host}/", "GET / HTTP/1.1\r\n\r\n".to_slice, false, true, nil, 0)
      tools_for(store).call("get_repeater_context", JSON.parse("{}")).text.valid_encoding?.should be_true
    end
  end

  it "scrubs at the transport as a last resort so the whole line stays parseable" do
    with_store do |store|
      seed_invalid_utf8_flow(store)
      input = IO::Memory.new(%({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_history","arguments":{}}}) + "\n")
      output = IO::Memory.new
      Gori::MCP::Server.new(store, allow_actions: true, verify_upstream: false,
        input: input, output: output).run
      # The emitted BYTES, not just the decoded field: this is the transport contract.
      output.to_s.each_line.reject(&.strip.empty?).each do |line|
        line.valid_encoding?.should be_true
      end
    end
  end
end

describe "Gori::MCP::Server WebSocket frame shapes" do
  # `messages` was typed "array of strings" and every entry became `OutMsg.new(1, …)`, so
  # opcode 1 / FIN=1 / RSV=0 / masked / honest-length was the only frame this tool could ever
  # produce. A bare string still means exactly that; everything else is opt-in.
  it "accepts the object form and the WsFrameSpec string form, and reports what it framed" do
    with_store do |store|
      port = start_mcp_ws_sink_origin
      request = "GET /ws HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n"
      repeater_id = store.insert_repeater("ws://127.0.0.1:#{port}", request.to_slice, false, true, nil, 0)
      msgs = %([{"opcode":9,"text":"ping-shaped"},) +
             %({"opcode":1,"rsv":4,"text":"rsv1"},) +
             %({"opcode":1,"mask":false,"text":"bare"},) +
             %({"opcode":1,"declared_len":4096,"text":"lies"},) +
             %("opcode=close,hex=03ea627965",) +
             %("plain string is still just text"])
      call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"send_websocket","arguments":) +
             %({"repeater_id":#{repeater_id},"messages":#{msgs},"idle_ms":100,"allow_unscoped":true}}})
      resp = mcp_drive(store, call, verify_upstream: false)[0]
      resp["result"]["isError"].as_bool.should be_false
      out = mcp_tool_payload(resp)["messages"].as_a.select { |m| m["direction"].as_s == "out" }
      out.map(&.["frame"].as_s).should eq([
        "PING", "TEXT rsv=4", "TEXT unmasked", "TEXT len=4096", "CLOSE", "TEXT",
      ])
      out[4]["close_code"].as_i.should eq(1002)
      out[4]["close_reason"].as_s.should eq("bye")
      out[5]["payload"].as_s.should eq("plain string is still just text")
    end
  end

  it "persists a shaped ws_out_messages entry and the key toggle on create_repeater" do
    with_store do |store|
      call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"create_repeater","arguments":) +
             %({"target":"ws://127.0.0.1:1","request":"GET /ws HTTP/1.1\\r\\nHost: h\\r\\nUpgrade: websocket\\r\\n\\r\\n",) +
             %("ws_keep_key":true,"ws_out_messages":[{"opcode":9,"text":"p"},{"opcode":1,"rsv":4,"text":"r"}]}}})
      resp = mcp_drive(store, call)[0]
      resp["result"]["isError"].as_bool.should be_false
      id = JSON.parse(resp["result"]["content"][0]["text"].as_s)["id"].as_i64
      rows = store.ws_messages_for_repeater(id)
      rows.map(&.opcode).should eq([9, 1])
      rows[1].shape.rsv.should eq(4)
      store.get_repeater(id).not_nil!.ws_keep_key?.should be_true
    end
  end
end

# MCP `get_flow`'s ws_messages projection, and the V7 shape reaching it.
#
# `gori run show --format json` has emitted the shape since the shape existed; MCP did not,
# so the AGENT surface — the one that cannot look at the wire itself — was the single place a
# captured RSV1 frame, an unmasked client frame, or a CLOSE's code was invisible. Both
# projections now call one emitter, so they cannot drift again.
describe "MCP ws_messages shape projection" do
  it "emits fin/rsv/masked/frames only when they differ from an ordinary frame" do
    plain = Gori::Store::WsMessage.new(1_i64, 1_i64, nil, 0_i64, "out", 1, "hi".to_slice)
    json = JSON.build { |j| j.object { Gori::MCP::Serialize.emit_ws_messages(j, [plain]) } }
    json.should_not contain("\"fin\"")
    json.should_not contain("\"rsv\"")
    json.should_not contain("\"masked\"")
    json.should_not contain("\"frames\"")
  end

  it "emits the shape for a frame an operator would come here to see" do
    shaped = Gori::Store::WsMessage.new(1_i64, 1_i64, nil, 0_i64, "out", 1, "x".to_slice,
      Gori::Store::WsShape.new(fin: false, rsv: 4, masked: false, frames: 2))
    json = JSON.build { |j| j.object { Gori::MCP::Serialize.emit_ws_messages(j, [shaped]) } }
    json.should contain("\"fin\":false")
    json.should contain("\"rsv\":4")
    json.should contain("\"masked\":false")
    json.should contain("\"frames\":2")
  end

  it "emits a CLOSE's code and reason — the most diagnostic frame there is" do
    payload = Bytes[0x03, 0xEA] + "bye-reason".to_slice
    close = Gori::Store::WsMessage.new(1_i64, 1_i64, nil, 0_i64, "in", 8, payload)
    json = JSON.build { |j| j.object { Gori::MCP::Serialize.emit_ws_messages(j, [close]) } }
    json.should contain("\"close_code\":1002")
    json.should contain("\"close_reason\":\"bye-reason\"")
    json.should contain("\"type\":\"close\"")
  end
end

describe Gori::MCP::Server do
  it "frames a mixed batch with a large catalogue, escaped IDs and no notification reply" do
    with_store do |store|
      requests = [
        {jsonrpc: "2.0", id: "한\n글", method: "tools/list"},
        {jsonrpc: "2.0", method: "notifications/initialized"},
        {jsonrpc: "2.0", id: 2, method: "ping"},
      ]
      messages = mcp_drive(store, requests.to_json, %({"jsonrpc":"2.0","id":3,"method":"ping"}))
      batch = messages.find(&.as_a?).not_nil!.as_a
      batch.map(&.["id"].raw).should eq(["한\n글", 2_i64])
      batch.first["result"]["tools"].as_a.should_not be_empty
      messages.size.should eq(2)
    end
  end
end

class Gori::MCP::Server
  def spec_send_batch(parts : Array(String)) : Bool
    batch = Batch.new(parts.size)
    parts.each { |part| batch << part }
    send_batch(batch)
  end
end

describe Gori::MCP::Server do
  it "validates large batch members independently and emits one newline" do
    output = IO::Memory.new
    server = Gori::MCP::Server.new(allow_actions: false, verify_upstream: false,
      input: IO::Memory.new, output: output)
    parts = [("한" * 4096).to_json, "\"\xff\"", "2"]
    expected = "[" + parts.join(",").scrub + "]\n"
    server.spec_send_batch(parts).should be_true
    output.to_s.should eq(expected)
    JSON.parse(output.to_s)[1].as_s.should eq("�")
  end

  it "stops batch delivery on a closed output" do
    sink = BrokenOutput.new
    server = Gori::MCP::Server.new(allow_actions: false, verify_upstream: false,
      input: IO::Memory.new, output: sink)
    server.spec_send_batch([("a" * 8192).to_json]).should be_false
    server.spec_send_batch(["1"]).should be_false
    sink.writes.should eq(1)
  end
end

describe Gori::MCP::Server do
  it "flattens CR, LF and CRLF only after validating the full document" do
    server = Gori::MCP::Server.new(nil, allow_actions: false, verify_upstream: false)
    text = "\r{\n\"a\":\r\n\"😀\\r\\n\\t한\"\r}\n"
    server.spec_structured(text).should eq("{\"structuredContent\": #{text.strip.tr("\r\n", "  ")} }")
    server.spec_structured(text + "[]").should eq("{}")
  end
end

class Gori::MCP::Server
  def spec_result_frame(text : String) : Bool
    emit_tool_result(JSON::Any.new(12_i64), nil, Gori::MCP::Tools::Result.new(text), nil)
  end
end

describe Gori::MCP::Server do
  it "preserves both copies of compact results across output chunk boundaries" do
    output = IO::Memory.new
    server = Gori::MCP::Server.new(allow_actions: false, verify_upstream: false,
      input: IO::Memory.new, output: output)
    [0, 1, 2, 4093, 4094, 4095, 4096, 8191].each do |n|
      text = {padding: "x" * n, rows: Array.new(350) { |i| {id: i, name: "한글😀", checked: i.odd?, missing: nil, items: [0, i]} }}.to_json
      output.clear
      server.spec_result_frame(text).should be_true
      expected = {jsonrpc: "2.0", id: 12, result: {content: [{type: "text", text: text}], structuredContent: JSON.parse(text), isError: false}}
      output.to_s.should eq(expected.to_json + "\n")
    end
  end

  it "requires a complete document before copying a compact reply" do
    output = IO::Memory.new
    server = Gori::MCP::Server.new(allow_actions: false, verify_upstream: false,
      input: IO::Memory.new, output: output)
    head = %({"pad":"#{"😀" * 64}","k":)
    ["true", "null", "false", "123456789012345678", "-1", "1.5", "1e2", "[]", "{}",
     "plain", "trux", "00", "[]{}", "[false}", %("line\\nbreak"), %("control\u007f"),
     %("first\r\nlast"), %({"bad":}), "[" * 18 + "]" * 18, "0}\n{"].each do |value|
      text = head + value + "}"
      output.clear
      server.spec_result_frame(text).should be_true
      output.to_s.count('\n').should eq(1)
      actual = JSON.parse(output.to_s)["result"]
      actual["content"][0]["text"].as_s.should eq(text)
      reference = JSON.parse(server.spec_structured(text))
      actual["structuredContent"]?.should eq(reference["structuredContent"]?)
    end
  end
end

{% if flag?(:unix) %}
  describe "MCP host approval socket" do
    it "keeps decisions off stdio and ends the session when the host disconnects" do
      with_store do |store|
        UNIXSocket.pair do |agent, stdio|
          UNIXSocket.pair do |host, socket|
            agent.read_timeout = host.read_timeout = 5.seconds
            server = Gori::MCP::Server.new(store, allow_actions: true, verify_upstream: true,
              asked_permissions: Set{"write"}, input: stdio, output: stdio)
            done = Channel(Nil).new(1)
            spawn do
              server.run(socket)
              done.send(nil)
            end
            agent.puts INIT
            agent.gets.not_nil!
            agent.puts %({"jsonrpc":"2.0","method":"notifications/initialized"})
            agent.puts %({"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"create_note","arguments":{"text":"hidden"}}})
            held = agent.gets.not_nil!
            held.should contain("APPROVAL_PENDING")
            host.puts %({"op":"list"})
            snapshot = JSON.parse(host.gets.not_nil!)
            snapshot["version"].should eq(1)
            snapshot.to_json.should_not contain("hidden")
            card = snapshot["pending"][0]
            held.should_not contain(card["token"].as_s)
            answer = {op: "decide", session: snapshot["session"], project: snapshot["project"],
                      id: card["id"], token: card["token"], decision: "deny"}
            agent.puts({jsonrpc: "2.0", id: 3, method: "decide", params: answer}.to_json)
            JSON.parse(agent.gets.not_nil!)["error"]["code"].should eq(-32601)
            host.puts answer.to_json
            JSON.parse(host.gets.not_nil!)["ok"].as_bool.should be_true
            host.puts %({"op":"list"})
            JSON.parse(host.gets.not_nil!)["resolved"][0]["decision"].should eq("deny")
            host.close
            select
            when done.receive
            when timeout(5.seconds)
              fail "host disconnect did not terminate the MCP session"
            end
          end
        end
      end
    end
  end
{% end %}

describe Gori::MCP::Server do
  it "keeps string, numeric and null cancellation ids distinct" do
    input = IO::Memory.new
    [1, "1", 1.0, nil, "null", -0.0, 0.0, "한\n글", "1.0"].each do |id|
      input.puts({jsonrpc: "2.0", id: id, method: "unimplemented"}.to_json)
    end
    ["1", nil, 1.0, -0.0, "한\n글"].each do |id|
      input.puts({jsonrpc: "2.0", method: "notifications/cancelled", params: {requestId: id}}.to_json)
    end
    output = IO::Memory.new
    Gori::MCP::Server.new(allow_actions: false, verify_upstream: true,
      input: input.rewind, output: output).run
    output.to_s.lines.map { |line| JSON.parse(line)["id"].to_json }.should eq(["1", %("null"), "0.0", %("1.0")])
  end

  it "orders malformed envelopes and parse errors among queued requests" do
    frames = mcp_drive(nil,
      %({"jsonrpc":"2.0","id":1,"method":"missing"}),
      %({"jsonrpc":"1.0","id":2,"method":"ping"}),
      %({"jsonrpc":"2.0","id":3,"method":),
      %({"jsonrpc":"1.0","method":"notifications/initialized"}),
      %({"jsonrpc":"2.0","id":4,"method":"missing"}))
    frames.map(&.["id"].raw).should eq([1_i64, 2_i64, 3_i64, nil, 4_i64])
    frames.map(&.["error"]["code"].as_i).should eq([-32601, -32600, -32700, -32600, -32601])
  end
end

describe Gori::MCP::Server do
  it "reuses only the list data across eras, escaped ids and mixed batches" do
    meta = {"io.modelcontextprotocol/protocolVersion"    => Gori::MCP::Protocol::LATEST,
            "io.modelcontextprotocol/clientCapabilities" => {} of String => String}
    %w[tools prompts].each do |field|
      method = "#{field}/list"
      long_id = "한글\n\"\\" * 150
      legacy = {jsonrpc: "2.0", id: long_id, method: method}
      modern = {jsonrpc: "2.0", id: 42, method: method, params: {_meta: meta}}
      other = {jsonrpc: "2.0", id: 55, method: "missing"}
      batch = [legacy, other, legacy.merge({id: 56})]
      replies = mcp_drive(nil, modern.to_json, legacy.to_json, batch.to_json, modern.merge({id: 57}).to_json)
      replies.size.should eq(4)
      replies[0]["id"].as_i.should eq(42)
      replies[1]["id"].as_s.should eq(long_id)
      replies[2].as_a.map(&.["id"].raw).should eq([long_id, 55_i64, 56_i64])
      replies[2][1]["error"]["code"].as_i.should eq(-32601)
      replies[3]["id"].as_i.should eq(57)
      replies[3]["result"].should eq(replies[0]["result"])
      replies[0]["result"]["cacheScope"].as_s.should eq("private")
      replies[1]["result"].as_h.keys.should eq([field])
      replies[1]["result"][field].should eq(replies[0]["result"][field])
      replies[2][0].should eq(replies[1])
      replies[2][2]["result"].should eq(replies[1]["result"])
    end
  end
end

class Gori::MCP::Server
  def spec_courier_started? : Bool
    !@courier.nil?
  end

  def spec_handshake(id : Int64) : Nil
    handle_initialize(JSON::Any.new(id), nil)
  end
end

describe Gori::MCP::Server do
  it "encodes ping ids like the JSON writer on both paths" do
    ids = [Int64::MIN, Int64::MAX, 0_i64, -0.0, 1.25, nil, "", "123", "한글", "a" * 1024,
           "pre\u007fpost", "tab\tquote\"slash\\", "\u0000\r\n", "☀️\u2028🧊"]
    requests = ids.map { |id| {jsonrpc: "2.0", id: id, method: "ping"} }
    input = IO::Memory.new
    requests.each { |request| input.puts(request.to_json) }
    input.puts(requests.to_json)
    output = IO::Memory.new
    Gori::MCP::Server.new(allow_actions: false, verify_upstream: true,
      input: input.rewind, output: output).run
    replies = ids.map { |id| {jsonrpc: "2.0", id: id, result: NamedTuple.new}.to_json }
    output.to_s.lines.should eq(replies + ["[" + replies.join(",") + "]"])
  end

  it "keeps the modern ping result separate from legacy replies and invalid requests" do
    version = Gori::MCP::Protocol::LATEST
    meta = {"io.modelcontextprotocol/protocolVersion"    => version,
            "io.modelcontextprotocol/clientCapabilities" => NamedTuple.new}
    modern = {jsonrpc: "2.0", id: "id\n1", method: "ping", params: {_meta: meta}}
    replies = mcp_drive(nil, modern.to_json, modern.merge({id: 2, params: nil}).to_json,
      modern.merge({id: 3, params: {"_meta" => 1}}).to_json,
      modern.merge({id: 4}).to_json)
    replies.map(&.["id"].raw).should eq(["id\n1", 2_i64, 3_i64, 4_i64])
    result = replies[0]["result"]
    result["resultType"].as_s.should eq("complete")
    result["_meta"][Gori::MCP::Protocol::META_SERVER_INFO]["version"].as_s.should eq(Gori::VERSION)
    replies[1]["result"].as_h.should be_empty
    replies[2]["error"]["code"].as_i.should eq(-32602)
    replies[3]["result"].should eq(result)
  end

  it "keeps channel declarations live across repeated unbound handshakes" do
    previous = Gori::Settings.mcp_channels?
    output = IO::Memory.new
    server = Gori::MCP::Server.new(allow_actions: false, verify_upstream: true,
      input: IO::Memory.new, output: output)
    begin
      Gori::Settings.mcp_channels = false
      server.spec_handshake(1_i64)
      Gori::Settings.mcp_channels = true
      server.spec_handshake(2_i64)
      # Legacy clients still have to send notifications/initialized.
      server.spec_courier_started?.should be_false
    ensure
      Gori::Settings.mcp_channels = previous
    end
    results = output.to_s.lines.map { |line| JSON.parse(line)["result"] }
    results.first["instructions"].should eq(results.last["instructions"])
    results.first["capabilities"]["experimental"]?.should be_nil
    results.last["capabilities"]["experimental"]["claude/channel"].as_h.should be_empty
  end

  it "refreshes bound project descriptions on the same connection" do
    with_store do |store|
      output = IO::Memory.new
      server = Gori::MCP::Server.new(store, allow_actions: false, verify_upstream: true,
        project_name: "Test", input: IO::Memory.new, output: output)
      server.spec_handshake(1_i64)
      store.set_setting(Gori::Project::DESCRIPTION_KEY, "Local notes")
      server.spec_handshake(2_i64)
      text = output.to_s.lines.map { |line| JSON.parse(line)["result"]["instructions"].as_s }
      text.first.should_not contain("engagement description")
      text.last.should contain("engagement description")
      text.last.should_not contain("Local notes")
    end
  end
end

private class BatchWriteSizes < IO
  getter largest = 0
  getter output = IO::Memory.new
  getter flushes = 0

  def read(slice : Bytes) : Int32
    0
  end

  def write(slice : Bytes) : Nil
    @largest = Math.max(@largest, slice.size)
    @output.write(slice)
  end

  def flush : Nil
    @flushes += 1
  end
end

describe Gori::MCP::Server do
  it "streams a large member even when the other responses are very small" do
    output = BatchWriteSizes.new
    server = Gori::MCP::Server.new(allow_actions: false, verify_upstream: true,
      input: IO::Memory.new, output: output)
    big = ("x" * 8192).to_json
    members = Array.new(32, "1")
    members.insert(1, big)
    server.spec_send_batch(members).should be_true
    output.output.to_s.should eq("[" + members.join(',') + "]\n")
    output.flushes.should eq(1)
    output.largest.should be <= big.bytesize
  end
end

describe Gori::MCP::Server do
  it "keeps ping runs, errors and large listings ordered across multiple buffers" do
    pings = Array.new(260) { |i| {jsonrpc: "2.0", id: i, method: "ping"}.to_json }
    pings.insert(120, %({"jsonrpc":"2.0","method":"notifications/other"}))
    pings.insert(150, %({"jsonrpc":"2.0","id":"missing","method":"no_such_method"}))
    pings.insert(151, %({"jsonrpc":"2.0","id":"list","method":"tools/list"}))
    pings.insert(152, %({"jsonrpc":"2.0","id":"again","method":"tools/list"}))
    big_id = "가\n" * 1500
    pings << {jsonrpc: "2.0", id: big_id, method: "ping"}.to_json
    input = IO::Memory.new("[" + pings.join(',') + "]\n")
    output = BatchWriteSizes.new
    Gori::MCP::Server.new(nil, allow_actions: false, verify_upstream: true,
      input: input, output: output).run
    output.flushes.should eq(1)
    output.output.to_s.lines.size.should eq(1)
    replies = JSON.parse(output.output.to_s).as_a
    replies.map(&.["id"]).should eq(pings.compact_map { |request| JSON.parse(request)["id"]? })
    replies[149]["error"]["code"].as_i.should eq(-32601)
    replies[150]["result"]["tools"].as_a.should_not be_empty
    replies[151]["result"].should eq(replies[150]["result"])
    replies.last["id"].as_s.should eq(big_id)
  end

  it "limits coalescing even when every reply is small" do
    output = BatchWriteSizes.new
    server = Gori::MCP::Server.new(allow_actions: false, verify_upstream: true,
      input: IO::Memory.new, output: output)
    parts = Array.new(3000, &.to_s)
    server.spec_send_batch(parts).should be_true
    output.output.to_s.should eq("[" + parts.join(',') + "]\n")
    output.largest.should be < 8192
    output.flushes.should eq(1)
  end
end
