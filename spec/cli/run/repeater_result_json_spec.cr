require "../../spec_helper"
require "json"

# `gori run repeater --format json` renders a `Repeater::Result`. The repeater writes NO
# History row and has no `--format raw`, so this object is the only record of the response
# bytes that surface produces — and a header value's 8-bit octets (the standard
# header-parsing probe) did not survive `scrub`, which replaced each with U+FFFD. They were
# unrecoverable from the CLI entirely. MCP had already been fixed with a
# `<field>_lossy` + `<field>_base64` pair; this is the same shape.
module Gori::CLI::Run
  def self.repeater_json_for_spec(result : Repeater::Result,
                                  response_write : WriteOutcome? = nil,
                                  history_write : WriteOutcome? = nil,
                                  recorded_flow_id : Int64? = nil,
                                  saved_repeater_id : Int64? = nil,
                                  repeater_write : WriteOutcome? = nil,
                                  repeater_response_write : WriteOutcome? = nil) : String
    repeater_json(result, nil, recorded_flow_id, nil,
      response_write: response_write, history_write: history_write,
      saved_repeater_id: saved_repeater_id, repeater_write: repeater_write,
      repeater_response_write: repeater_response_write)
  end

  def self.repeater_diff_json_for_spec(result : Repeater::Result, diff : Repeater::MessageDiff::Comparison) : String
    repeater_json(result, diff)
  end

  def self.response_diff_for_spec(base_head : Bytes?, base_body : Bytes?, new_head : Bytes, new_body : Bytes?,
                                  cap : BodyCap = BodyCap.new, raw_lines : Bool = false)
    response_diff(base_head, base_body, new_head, new_body, cap, raw_lines)
  end

  def self.ws_result_json_for_spec(id : Int64, result : Repeater::WsEngine::Result,
                                   response_write : WriteOutcome? = nil) : String
    ws_result_json(id, result, response_write)
  end

  def self.emit_ws_result_for_spec(result : Repeater::WsEngine::Result, format : Symbol)
    stdout = IO::Memory.new
    stderr = IO::Memory.new
    emit_ws_result(3_i64, result, format, stdout: stdout, stderr: stderr)
    {stdout.to_s, stderr.to_s}
  end

  def self.incomplete_reason_for_spec(result : Repeater::Result) : String
    incomplete_reason(result)
  end
end

private def result_of(head : Bytes, body : Bytes? = nil, error : String? = nil,
                      incomplete : Bool = false) : Gori::Repeater::Result
  Gori::Repeater::Result.new(head, body, nil, 1000_i64, error, incomplete)
end

describe "gori run repeater --format json — a lossy response head" do
  it "emits head_base64 + head_lossy when the head is not valid UTF-8" do
    head = "HTTP/1.1 200 OK\r\nX-Bad: A".to_slice + Bytes[0x80] + "B".to_slice + Bytes[0xFF] +
           "C\r\nContent-Length: 2\r\n\r\n".to_slice
    j = JSON.parse(Gori::CLI::Run.repeater_json_for_spec(result_of(head, "ok".to_slice)))
    j["head_lossy"].as_bool.should be_true
    Base64.decode(j["head_base64"].as_s).to_a.should eq(head.to_a)
    # The scrubbed text stays, so an ordinary reader is unaffected.
    j["head"].as_s.should contain("X-Bad: ")
  end

  it "emits neither field for an ordinary head, so the common object is unchanged" do
    j = JSON.parse(Gori::CLI::Run.repeater_json_for_spec(
      result_of("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n".to_slice, "ok".to_slice)))
    j["head_lossy"]?.should be_nil
    j["head_base64"]?.should be_nil
  end

  # The engine deliberately KEEPS the response head on a framing error ("must NOT throw the
  # head away as a bare error string"), and the conflicting-Content-Length answer IS the
  # finding. JSON always rendered it; the default TEXT view printed one sentence and dropped
  # it — see `emit_repeater_result`, which now falls through to `print_message_text`.
  it "still carries the head of a FAILED result" do
    head = "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nContent-Length: 7\r\n\r\n".to_slice
    j = JSON.parse(Gori::CLI::Run.repeater_json_for_spec(
      result_of(head, nil, "conflicting Content-Length values")))
    j["ok"].as_bool.should be_false
    j["head"].as_s.should contain("Content-Length: 5\r\nContent-Length: 7")
  end

  # An error and a RESPONSE are not exclusive. Since RST_STREAM codes stopped being discarded,
  # an h2 stream reset AFTER a partial response yields a named error alongside a real status,
  # head and body — the second shape whose text rendering used to be one sentence.
  it "carries head AND body alongside a named error (h2 RST after a partial response)" do
    head = "HTTP/2 200\r\ncontent-type: application/json\r\n\r\n".to_slice
    j = JSON.parse(Gori::CLI::Run.repeater_json_for_spec(result_of(
      head, %({"partial":).to_slice, "h2 RST_STREAM CANCEL on stream 1", incomplete: true)))
    j["ok"].as_bool.should be_false
    j["error"].as_s.should contain("RST_STREAM CANCEL")
    j["head"].as_s.should contain("HTTP/2 200")
    j["body"]["text"].as_s.should eq(%({"partial":))
    j["incomplete"].as_bool.should be_true
    j["body"]["truncated"].as_bool.should be_true
    j["body"]["wire_truncated"].as_bool.should be_true
  end
end

# `Result#incomplete?` conflates TWO causes: the origin closed before the framed body
# finished, and gori's own capture ceiling stopping the read. The single sentence the CLI
# printed named only the first, so gori blamed the target for something gori did — and that
# got more visible once a genuinely-stated cause (an RST code) started taking the other
# branch. Told apart by the only evidence available here: a body sitting at the ceiling was
# cut by the ceiling.
describe "gori run repeater — why a response is incomplete" do
  head = "HTTP/1.1 200 OK\r\nContent-Length: 999999999\r\n\r\n".to_slice

  it "names the ORIGIN when the body stopped short of gori's ceiling" do
    Gori::CLI::Run.incomplete_reason_for_spec(result_of(head, "short".to_slice, incomplete: true))
      .should eq("incomplete — origin closed before the framed body finished")
  end

  it "names GORI'S OWN ceiling when the body is sitting exactly on it" do
    cap = Gori::Proxy::Codec::Body::CAPTURE_READ_MAX
    Gori::CLI::Run.incomplete_reason_for_spec(result_of(head, Bytes.new(cap), incomplete: true))
      .should eq("incomplete — gori stopped reading at its 8 MiB capture ceiling")
  end

  it "reaches the JSON object too, so the two surfaces agree" do
    j = JSON.parse(Gori::CLI::Run.repeater_json_for_spec(
      result_of(head, "short".to_slice, incomplete: true)))
    j["incomplete_reason"].as_s.should contain("origin closed")
  end
end

# What happened to the two writes a `repeater send` makes AFTER the origin answered — the
# stored response and the `--record-history` flow — as fields on the one object `--format
# json` prints. Both used to be STDERR prose under exit 0, emitted AFTER the JSON: `send 7
# --format json | jq` under a busy project was byte-identical to a success while the row still
# held the previous response, so the next `send 7 --diff` reported "no differences" against a
# stale baseline. Exit 0 is deliberate (the request reached the origin; a shell must not
# resend it), which is why the machine-readable half has to carry the answer.
describe "gori run repeater send --format json — did the post-send writes land?" do
  ok = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n".to_slice

  it "says nothing about a write that was not attempted, so the common object is unchanged" do
    j = JSON.parse(Gori::CLI::Run.repeater_json_for_spec(result_of(ok, "ok".to_slice)))
    j["response_saved"]?.should be_nil
    j["response_save_error"]?.should be_nil
    j["history_saved"]?.should be_nil
    j["history_error"]?.should be_nil
  end

  it "carries response_saved:true when the row took the response" do
    j = JSON.parse(Gori::CLI::Run.repeater_json_for_spec(result_of(ok, "ok".to_slice),
      response_write: Gori::CLI::Run::WriteOutcome.new(nil)))
    j["response_saved"].as_bool.should be_true
    j["response_save_error"]?.should be_nil
  end

  it "carries response_saved:false AND the reason, over an otherwise successful send" do
    j = JSON.parse(Gori::CLI::Run.repeater_json_for_spec(result_of(ok, "ok".to_slice),
      response_write: Gori::CLI::Run::WriteOutcome.new("response was NOT saved: session #7 no longer exists")))
    j["ok"].as_bool.should be_true
    j["response_saved"].as_bool.should be_false
    j["response_save_error"].as_s.should contain("session #7 no longer exists")
  end

  # `recorded_flow_id: null` alone read the same as `--record-history` not passed.
  it "tells a failed History record from --record-history not passed" do
    failed = JSON.parse(Gori::CLI::Run.repeater_json_for_spec(result_of(ok, "ok".to_slice),
      history_write: Gori::CLI::Run::WriteOutcome.new("History was NOT saved: the project is busy")))
    failed["recorded_flow_id"]?.should be_nil
    failed["history_saved"].as_bool.should be_false
    failed["history_error"].as_s.should contain("History was NOT saved")

    recorded = JSON.parse(Gori::CLI::Run.repeater_json_for_spec(result_of(ok, "ok".to_slice),
      history_write: Gori::CLI::Run::WriteOutcome.new(nil), recorded_flow_id: 42_i64))
    recorded["recorded_flow_id"].as_i64.should eq(42)
    recorded["history_saved"].as_bool.should be_true
    recorded["history_error"]?.should be_nil
  end

  it "carries the same pair on the WebSocket object" do
    result = Gori::Repeater::WsEngine::Result.new(
      "HTTP/1.1 101 Switching Protocols\r\n\r\n".to_slice, [] of Gori::Repeater::WsEngine::Message,
      10_i64, nil, nil, nil, true)
    plain = JSON.parse(Gori::CLI::Run.ws_result_json_for_spec(3_i64, result))
    plain["response_saved"]?.should be_nil
    failed = JSON.parse(Gori::CLI::Run.ws_result_json_for_spec(3_i64, result,
      Gori::CLI::Run::WriteOutcome.new("response was NOT saved: project is busy")))
    failed["upgraded"].as_bool.should be_true
    failed["response_saved"].as_bool.should be_false
    failed["response_save_error"].as_s.should contain("NOT saved")
  end

  # The principle, pinned on the source: a report emitted before the side effect cannot carry
  # it. Both writes have to happen before the one emit.
  it "makes both writes before it emits the result" do
    src = File.read(File.join(__DIR__, "..", "..", "..", "src", "gori", "cli", "run", "repeater.cr"))
    send_body = src[/private def self\.cmd_repeater_send\(.*?\n      end\n/m].not_nil!
    emit_at = send_body.index("emit_repeater_result(result, new_body").not_nil!
    send_body.index("record_repeater_send_to_history(plan, wire, result").not_nil!.should be < emit_at
    send_body.index("persist_repeater_response(id, result.head").not_nil!.should be < emit_at
    ws_body = src[/private def self\.cmd_repeater_send_ws\(.*?\n      end\n/m].not_nil!
    ws_body.index("persist_repeater_response(id, result.handshake_head").not_nil!
      .should be < ws_body.index("emit_ws_result(id, result, format").not_nil!
  end

  # A failed `send --json` printed its object on stdout and nothing on STDERR, while every other
  # `--json` refusal says its sentence there too. Both emitters say it in both formats.
  it "says a failed send on STDERR under --format json too, terminal-safe" do
    line = Gori::CLI::Run.send_failed_line("gori run send", "connect failed: \e[2Jx")
    line.should start_with("gori run send: send failed: connect failed:")
    line.should_not contain('\e')
    src = File.read(File.join(__DIR__, "..", "..", "..", "src", "gori", "cli", "run", "repeater.cr"))
    emit = src[/private def self\.emit_repeater_result\(.*?\n      end\n/m].not_nil!
    json_branch = emit[/if format == :json\n.*?\n        elsif/m].not_nil!
    json_branch.should contain("STDERR.puts send_failed_line(prefix, result.error) unless result.ok?")
    ws = src[/private def self\.emit_ws_result\(.*?\n      end\n/m].not_nil!
    ws.should contain("if !result.ok?\n          stderr.puts send_failed_line(")
  end
end

describe "gori run send/repeater --save-as-repeater --format json" do
  ok = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n".to_slice

  it "returns the new session id and both write outcomes in the single result object" do
    j = JSON.parse(Gori::CLI::Run.repeater_json_for_spec(result_of(ok, "ok".to_slice),
      saved_repeater_id: 17_i64,
      repeater_write: Gori::CLI::Run::WriteOutcome.new(nil),
      repeater_response_write: Gori::CLI::Run::WriteOutcome.new(nil)))

    j["saved_repeater_id"].as_i64.should eq(17)
    j["repeater_saved"].as_bool.should be_true
    j["repeater_response_saved"].as_bool.should be_true
  end

  it "reports a session write failure without changing the completed send result" do
    j = JSON.parse(Gori::CLI::Run.repeater_json_for_spec(result_of(ok, "ok".to_slice),
      repeater_write: Gori::CLI::Run::WriteOutcome.new("Repeater session was NOT saved")))

    j["ok"].as_bool.should be_true
    j["repeater_saved"].as_bool.should be_false
    j["repeater_save_error"].as_s.should contain("NOT saved")
    j["saved_repeater_id"]?.should be_nil
  end
end

# #1384: a script branching on a failed `gori run send`/`repeater` had only the `error` sentence
# to match. MCP's result has carried `error_kind` / `error_code` / `retryable` / `delivered` and
# the parsed headers all along; the CLI object now carries the same fields, from the same
# classifier (`Repeater::SendError`), additively — `head` is still there.
describe "gori run repeater --format json — the MCP error and header fields (#1384)" do
  it "classifies a refused connection as a retryable connect error" do
    j = JSON.parse(Gori::CLI::Run.repeater_json_for_spec(
      result_of(Bytes.empty, nil, "connect failed: 127.0.0.1:19999 — host unreachable (DNS/refused/timeout)")))
    j["error_kind"].as_s.should eq("connect")
    j["error_code"].as_s.should eq("NETWORK_ERROR")
    j["retryable"].as_bool.should be_true
    j["delivered"].as_bool.should be_false
  end

  it "tells a timeout from a refused connection, and a framing refusal from both" do
    timeout = JSON.parse(Gori::CLI::Run.repeater_json_for_spec(result_of(Bytes.empty, nil, "read timed out after 10s")))
    timeout["error_kind"].as_s.should eq("timeout")
    framing = JSON.parse(Gori::CLI::Run.repeater_json_for_spec(
      result_of(Bytes.empty, nil, "conflicting Content-Length values")))
    framing["error_kind"].as_s.should eq("protocol")
    framing["retryable"].as_bool.should be_false
  end

  it "does not offer a retry of a request the origin already answered" do
    r = Gori::Repeater::Result.new(Bytes.empty, nil, nil, 1_i64, "connection closed mid-body", delivered: true)
    j = JSON.parse(Gori::CLI::Run.repeater_json_for_spec(r))
    j["delivered"].as_bool.should be_true
    j["retryable"].as_bool.should be_false
  end

  it "omits the error fields on a success, and lists the response headers in wire order" do
    head = "HTTP/1.1 201 Created\r\nX-B: 2\r\nSet-Cookie: a=1\r\nX-B: 3\r\n\r\n".to_slice
    raw = Gori::Proxy::Codec::Http1.parse_response_head(head)
    j = JSON.parse(Gori::CLI::Run.repeater_json_for_spec(Gori::Repeater::Result.new(head, Bytes.empty, raw, 1_i64)))
    j["error_kind"]?.should be_nil
    j["retryable"]?.should be_nil
    j["reason"].as_s.should eq("Created")
    j["http_version"].as_s.should eq("HTTP/1.1")
    j["headers"].as_a.map { |h| {h["name"].as_s, h["value"].as_s} }.should eq(
      [{"X-B", "2"}, {"Set-Cookie", "a=1"}, {"X-B", "3"}])
    # Unredacted, like `head`: the operator's own send is not an inventory listing.
    j["head"].as_s.should contain("Set-Cookie: a=1")
  end

  it "gives an 8-bit header value the lossy + base64 pair head carries" do
    head = "HTTP/1.1 200 OK\r\nX-Bad: A".to_slice + Bytes[0xFF] + "\r\n\r\n".to_slice
    raw = Gori::Proxy::Codec::Http1.parse_response_head(head)
    j = JSON.parse(Gori::CLI::Run.repeater_json_for_spec(Gori::Repeater::Result.new(head, Bytes.empty, raw, 1_i64)))
    bad = j["headers"].as_a.find! { |h| h["name"].as_s == "X-Bad" }
    bad["value_lossy"].as_bool.should be_true
    Base64.decode(bad["value_base64"].as_s).to_a.should eq("A".to_slice.to_a + [0xFF_u8])
  end
end

describe "gori run repeater --diff --format json" do
  # The text mode prints the diff; the JSON carried only `changed_lines`.
  it "carries the diff rows beside the count, in compare's row shape" do
    diff = [Gori::Repeater::DiffLine.new(Gori::Repeater::DiffKind::Same, "HTTP/1.1 200 OK"),
            Gori::Repeater::DiffLine.new(Gori::Repeater::DiffKind::Del, "a"),
            Gori::Repeater::DiffLine.new(Gori::Repeater::DiffKind::Add, "b")]
    j = JSON.parse(Gori::CLI::Run.repeater_diff_json_for_spec(
      result_of("HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\n".to_slice, "b".to_slice),
      Gori::Repeater::MessageDiff::Comparison.new([] of String, [] of String, diff, false,
        Gori::Repeater::MessageDiff::Layout::Raw)))
    j["changed_lines"].as_i.should eq(2)
    j["diff"].as_a.map { |r| {r["kind"].as_s, r["text"].as_s} }.should eq(
      [{"same", "HTTP/1.1 200 OK"}, {"del", "a"}, {"add", "b"}])
    j["json_layout"]?.should be_nil
  end

  it "re-indents one-line JSON bodies and says so, unless --raw-lines" do
    head = "HTTP/1.1 200 OK\r\n\r\n".to_slice
    chunked = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n".to_slice
    old = %(f\r\n{"id":1,"ok":0}\r\n0\r\n\r\n).to_slice # the baseline is stored as sent
    new = %({"id":1,"ok":1}).to_slice
    diff = Gori::CLI::Run.response_diff_for_spec(chunked, old, head, new)
    j = JSON.parse(Gori::CLI::Run.repeater_diff_json_for_spec(result_of(head, new), diff))
    j["json_layout"].as_s.should eq("reindented")
    j["json_layout_note"].as_s.should contain("--raw-lines")
    j["diff"].as_a.map(&.["text"].as_s).should contain(%(  "ok": 0))

    raw = Gori::CLI::Run.response_diff_for_spec(chunked, old, head, new, raw_lines: true)
    raw.rows.map(&.text).should contain(%({"id":1,"ok":0}))
  end

  it "compares the heads alone under --headers-only" do
    head = "HTTP/1.1 200 OK\r\n\r\n".to_slice
    cap = Gori::CLI::Run::BodyCap.new(omit: true)
    Gori::CLI::Run.response_diff_for_spec(head, "a".to_slice, head, "b".to_slice, cap).change_count.should eq(0)
  end
end

# #1631: a stream gori stopped at its bound is a success that says which bound, in the same
# `bounded` field MCP `send_request` uses.
describe "gori run repeater --format json — an event stream stopped at its bound" do
  it "reports ok, the bound, and a reason that names it" do
    head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n".to_slice
    {"events" => "event bound", "time" => "time bound"}.each do |bound, words|
      result = Gori::Repeater::Result.new(head, "data: 1\n\n".to_slice, nil, 1000_i64,
        incomplete: true, bounded: bound)
      j = JSON.parse(Gori::CLI::Run.repeater_json_for_spec(result))
      j["ok"].as_bool.should be_true
      j["bounded"].as_s.should eq(bound)
      j["incomplete_reason"].as_s.should contain(words)
    end
  end
end

# A scope refusal under `--format json` used to reach stderr only, so a script reading stdout
# saw nothing where a network failure prints an object. It now prints the same failed-send
# shape, coded as MCP codes a scope refusal.
describe "gori run send/repeater --format json — a scope refusal" do
  it "is the failed-send object with error_code SCOPE_BLOCKED" do
    j = JSON.parse(Gori::CLI::Run.scope_blocked_json("evil.test is out of the project scope — pass --allow-unscoped"))
    failure = JSON.parse(Gori::CLI::Run.repeater_json_for_spec(result_of(Bytes.empty, nil, "connect failed")))
    # The same keys as a failed send, so one reader handles both.
    %w[ok error error_kind error_code retryable delivered].each do |k|
      failure.as_h.has_key?(k).should be_true
      j.as_h.has_key?(k).should be_true
    end
    j["ok"].as_bool.should be_false
    j["error_code"].as_s.should eq("SCOPE_BLOCKED")
    j["error"].as_s.should contain("out of the project scope")
    j["retryable"].as_bool.should be_false
    j["delivered"].as_bool.should be_false
  end
end

describe "gori run repeater send WebSocket error output" do
  it "retains received evidence in text and JSON after a decode failure" do
    messages = [
      Gori::Repeater::WsEngine::Message.new("in", 1, "valid evidence".to_slice),
      Gori::Repeater::WsEngine::Message.new("in", 1, Bytes[0xff, 0xff],
        Gori::Store::WsShape.new(rsv: 4)),
    ]
    result = Gori::Repeater::WsEngine::Result.new(
      "HTTP/1.1 101 Switching Protocols\r\n\r\n".to_slice, messages, 10_i64,
      "invalid permessage-deflate reply", upgraded: true, truncated: "decode failed")
    text, diagnostic = Gori::CLI::Run.emit_ws_result_for_spec(result, :text)
    text.should contain("valid evidence")
    diagnostic.should contain("send failed: invalid permessage-deflate reply")
    diagnostic.should contain("truncated: decode failed")
    json, diagnostic = Gori::CLI::Run.emit_ws_result_for_spec(result, :json)
    j = JSON.parse(json)
    j["error"].as_s.should eq("invalid permessage-deflate reply")
    j["messages"].as_a.size.should eq(2)
    json.should contain("valid evidence")
    diagnostic.should contain("send failed:")
    diagnostic.should_not contain("→ WebSocket")
  end

  it "keeps a handshake failure with no transcript to its error diagnostic" do
    result = Gori::Repeater::WsEngine::Result.new(Bytes.empty,
      [] of Gori::Repeater::WsEngine::Message, 10_i64, "no upgrade")
    text, diagnostic = Gori::CLI::Run.emit_ws_result_for_spec(result, :text)
    text.should be_empty
    diagnostic.should contain("send failed: no upgrade")
    diagnostic.should_not contain("→ WebSocket")
  end
end
