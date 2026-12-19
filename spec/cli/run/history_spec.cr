require "../../spec_helper"
require "../../support/demo_descriptor"
require "base64"
require "file_utils"
require "json"
require "compress/gzip"

# `gori run history` / `gori run show` — the QL gate on the listing, the flow-row text and
# JSON contract in CLI::Output, and the `show --format json` document. Split out of the
# monolithic spec/cli/run_spec.cr so each subcommand mirrors src/gori/cli/run/.

private def flow_row(*, target : String, host : String, status : Int32?, state : Gori::Store::FlowState)
  Gori::Store::FlowRow.new(
    id: 42_i64, created_at: 1_700_000_000_000_000_i64, scheme: "https", method: "GET",
    host: host, port: 443, target: target, status: status, size: 1536_i64, state: state,
    response_size: 1400_i64, duration_us: 3000_i64, content_type: "text/html")
end

private def flow_detail(scheme : String, host : String, port : Int32, request_head : String,
                        http_version = "HTTP/1.1",
                        response_head : String? = nil, response_body : String? = nil,
                        request_body : String? = nil)
  row = Gori::Store::FlowRow.new(
    id: 7_i64, created_at: 0_i64, scheme: scheme, method: "GET", host: host, port: port,
    target: "/", status: 200, size: 0_i64, state: Gori::Store::FlowState::Complete)
  Gori::Store::FlowDetail.new(row, http_version, request_head.to_slice, request_body.try(&.to_slice),
    response_head.try(&.to_slice), response_body.try(&.to_slice))
end

private def capped_detail(*, request_capped : Bool, response_capped : Bool) : Gori::Store::FlowDetail
  row = Gori::Store::FlowRow.new(
    id: 14_i64, created_at: 0_i64, scheme: "http", method: "POST", host: "example.test",
    port: 80, target: "/big", status: 200, size: 0_i64, state: Gori::Store::FlowState::Complete)
  Gori::Store::FlowDetail.new(row, "HTTP/1.1",
    "POST /big HTTP/1.1\r\nContent-Length: 9999\r\n\r\n".to_slice, "short".to_slice,
    "HTTP/1.1 200 OK\r\nContent-Length: 9999\r\n\r\n".to_slice, "short".to_slice,
    request_body_truncated: request_capped, response_body_truncated: response_capped)
end

# gRPC length-prefixed frame (1-byte flag + 4-byte big-endian length + payload).
private def grpc_frame_for_spec(payload : Bytes, flag : UInt8 = 0_u8) : Bytes
  io = IO::Memory.new
  io.write_byte(flag)
  io.write_bytes(payload.size.to_u32, IO::ByteFormat::BigEndian)
  io.write(payload)
  io.to_slice
end

# `show_json` is `private` (CLI-command glue, not a public API) — reopen the module to
# expose a thin bare-call wrapper for testing, same trick Crystal allows for whitebox
# specs of private `self.` methods (a bare call from within the same type is permitted;
# only an explicit-receiver call from outside is not).
module Gori::CLI::Run
  def self.history_query_args_for_spec(args : Array(String))
    negations, options = prepare_query_args(args)
    view : String? = nil
    query : String? = nil
    positional = parse_args(options, "gori run history") do |p|
      p.on("--view=NAME", "Saved view") { |v| view = v }
      p.on("-qQL", "--query=QL", "Filter") { |v| query = v }
    end
    {view, query, positional, negations}
  end

  def self.show_json_for_spec(detail : Store::FlowDetail, req : Bool, resp : Bool,
                              ws_msgs : Array(Store::WsMessage) = [] of Store::WsMessage,
                              interims : Store::Interims? = nil) : String
    show_json(detail, req, resp, ws_msgs, interims: interims)
  end

  def self.show_transcript_for_spec(detail : Store::FlowDetail) : String
    String.build { |io| show_transcript(detail, io) }
  end

  def self.show_side_error_for_spec(format : Symbol, req_only : Bool, resp_only : Bool) : String?
    show_side_error(format, req_only, resp_only)
  end

  def self.raw_truncation_notes_for_spec(detail : Store::FlowDetail, req : Bool, resp : Bool,
                                         interims : Store::Interims? = nil) : Array(String)
    raw_truncation_notes(detail, req, resp, interims)
  end

  def self.write_raw_for_spec(detail : Store::FlowDetail, req : Bool, resp : Bool,
                              interims : Store::Interims?) : String
    io = IO::Memory.new
    write_raw(io, detail, req, resp, interims)
    io.to_s
  end

  def self.original_detail_for_spec(store : Store, d : Store::FlowDetail) : Store::FlowDetail?
    original_detail(store, d, true)
  end

  def self.sse_event_text_for_spec(e : Sse::Event, idx : Int32 = 0, times : Array(Int64)? = nil) : String
    sse_event_text(e, idx, times)
  end

  def self.print_decoded_text_for_spec(detail : Store::FlowDetail, req = true, resp = true) : String
    io = IO::Memory.new
    print_decoded_text(detail, req, resp, io: io)
    io.to_s
  end
end

describe "gori run history — query argument boundaries" do
  it "passes flag-shaped view names to OptionParser unchanged" do
    ["-path:/drop", "-qhost:example.test", "--"].each do |name|
      view, query, positional, negations = Gori::CLI::Run.history_query_args_for_spec(
        ["--view", name, "-q", "host:example.test", "-path:/hidden"])
      view.should eq(name)
      query.should eq("host:example.test")
      positional.should be_empty
      negations.should eq(["-path:/hidden"])
    end
  end

  it "keeps flag-shaped arguments after the separator positional and byte-exact" do
    view, query, positional, negations = Gori::CLI::Run.history_query_args_for_spec(
      %w[--view saved -- -qhost:example.test -path:/drop])
    view.should eq("saved")
    query.should be_nil
    positional.should eq(%w[-qhost:example.test -path:/drop])
    negations.should be_empty
  end

  it "accepts the existing short and long query spellings for a negated value" do
    value = "-path:/drop"
    [["-q", value], ["-q#{value}"], ["-q=#{value}"], ["--query", value], ["--query=#{value}"]].each do |args|
      _, query, positional, negations = Gori::CLI::Run.history_query_args_for_spec(args)
      query.should eq(value)
      positional.should be_empty
      negations.should be_empty
    end
  end
end

describe "gori run history — the QL gate" do
  # `gori run history -q` relies on this: a query that fails to compile to any
  # clause collapses to the match-all EMPTY filter. The CLI special-cases that so
  # a typo like `status:>=foo` errors instead of silently dumping every flow.
  it "collapses an un-compilable query to EMPTY (so the CLI can reject it)" do
    Gori::QL.parse("status:>=foo").should eq(Gori::QL::EMPTY)
    Gori::QL.parse("-status:bar").should eq(Gori::QL::EMPTY)
    Gori::QL.parse("login").should_not eq(Gori::QL::EMPTY)
    Gori::QL.parse("status:>=500").should_not eq(Gori::QL::EMPTY)
  end
end

describe "gori run history — CLI::Output rows" do
  it "shows an absolute-form target as-is and prefixes an origin-form one with the host" do
    abs = Gori::CLI::Output.flow_row_text(flow_row(target: "http://e.test/a", host: "e.test", status: 200, state: Gori::Store::FlowState::Complete))
    abs.should contain("http://e.test/a")
    abs.should_not contain("e.testhttp://") # no double host

    rel = Gori::CLI::Output.flow_row_text(flow_row(target: "/a", host: "api.test", status: 200, state: Gori::Store::FlowState::Complete))
    rel.should contain("api.test/a")
  end

  # The location cell was `Url.location(row.host, row.target)` — host + target, no PORT — so
  # every origin-form (HTTPS/CONNECT) capture printed its host bare and two services on one
  # host were the SAME cell. `--format json` told them apart the whole time (it emits `port`,
  # and its `url` goes through `FlowRow#url`), which is exactly what makes the text list
  # misleading rather than merely terse.
  it "keeps the non-default port of an origin-form flow, so two services on one host differ" do
    a = Gori::Store::FlowRow.new(
      id: 1_i64, created_at: 0_i64, scheme: "https", method: "GET", host: "127.0.0.1",
      port: 19315, target: "/service-A", status: 200, size: 0_i64, state: Gori::Store::FlowState::Complete)
    b = Gori::Store::FlowRow.new(
      id: 2_i64, created_at: 0_i64, scheme: "https", method: "GET", host: "127.0.0.1",
      port: 19316, target: "/service-B", status: 200, size: 0_i64, state: Gori::Store::FlowState::Complete)
    Gori::CLI::Output.flow_row_text(a).should contain("127.0.0.1:19315/service-A")
    Gori::CLI::Output.flow_row_text(b).should contain("127.0.0.1:19316/service-B")
    # The SCHEME column already says https; the cell must not repeat it.
    Gori::CLI::Output.flow_row_text(a).should_not contain("https://")
  end

  it "leaves a default-port flow and an IPv6 literal spelled the way FlowRow#url spells them" do
    plain = Gori::Store::FlowRow.new(
      id: 3_i64, created_at: 0_i64, scheme: "https", method: "GET", host: "api.test",
      port: 443, target: "/a", status: 200, size: 0_i64, state: Gori::Store::FlowState::Complete)
    Gori::CLI::Output.flow_row_text(plain).should contain("api.test/a")
    Gori::CLI::Output.flow_row_text(plain).should_not contain(":443")

    v6 = Gori::Store::FlowRow.new(
      id: 4_i64, created_at: 0_i64, scheme: "http", method: "GET", host: "::1",
      port: 8080, target: "/a", status: 200, size: 0_i64, state: Gori::Store::FlowState::Complete)
    Gori::CLI::Output.flow_row_text(v6).should contain("[::1]:8080/a")
  end

  # R4. `target.starts_with?("http")` is not the absolute-form test — RFC 3986 §3.1 makes a
  # URI scheme case-insensitive, and gori captures the request line the client wrote. Driven
  # live through the proxy: `GET HTTP://127.0.0.1:19594/upper HTTP/1.1` printed as
  # `127.0.0.1HTTP://127.0.0.1:19594/upper`, the doubling `FlowRow.absolute_form?` exists to
  # stop. `Gori::Url.location` is the one spelling now.
  it "does not double the authority when the captured scheme is UPPERCASE" do
    txt = Gori::CLI::Output.flow_row_text(flow_row(
      target: "HTTP://127.0.0.1:19594/upper", host: "127.0.0.1", status: 200,
      state: Gori::Store::FlowState::Complete))
    txt.should contain("HTTP://127.0.0.1:19594/upper")
    txt.should_not contain("127.0.0.1HTTP://")
  end

  # R4. `[!]` is the scannable pointer, exactly like `[stub]` beside it: a text-mode reader
  # must be able to see that gori has something to SAY about a row without opening it.
  it "chips a row gori has an advisory about, and leaves an ordinary row unmarked" do
    plain = flow_row(target: "/a", host: "h", status: 200, state: Gori::Store::FlowState::Complete)
    Gori::CLI::Output.flow_row_text(plain).should_not contain("[!]")
    noted = Gori::Store::FlowRow.new(
      id: 1_i64, created_at: 0_i64, scheme: "https", method: "GET", host: "h", port: 443,
      target: "/a", status: 200, size: 0_i64, state: Gori::Store::FlowState::Complete,
      advisory: "Match&Replace was NOT applied to this request head")
    Gori::CLI::Output.flow_row_text(noted).should contain("[!]")
  end

  it "marks a pending flow with a dash status and a state tag" do
    txt = Gori::CLI::Output.flow_row_text(flow_row(target: "/p", host: "h", status: nil, state: Gori::Store::FlowState::Pending))
    txt.should contain("—")
    txt.should contain("[Pending]")
  end

  it "neutralizes terminal escape sequences in an untrusted captured target" do
    # A malicious client puts ANSI/OSC escapes in its request line; the text row must
    # not inject them into the operator's terminal (they'd be replayed on every view).
    evil = "/p\e[31m\r\n\e]0;pwned\a"
    txt = Gori::CLI::Output.flow_row_text(flow_row(target: evil, host: "h", status: 200, state: Gori::Store::FlowState::Complete))
    txt.should_not contain('\e') # no ESC
    txt.should_not contain('\r') # no CR
    txt.should_not contain('\a') # no BEL
    txt.should contain("⟨ESC⟩")
    txt.should contain("⟨CR⟩")
    txt.should contain("⟨BEL⟩")
  end

  it "scrubs the METHOD and SCHEME columns too, not just the target" do
    # All three come off the wire on the CLI's headless path; an escape in the method
    # would land in the operator's terminal exactly like one in the target.
    row = Gori::Store::FlowRow.new(
      id: 1_i64, created_at: 0_i64, scheme: "ht\etp", method: "G\eET", host: "h", port: 80,
      target: "/", status: 200, size: 0_i64, state: Gori::Store::FlowState::Complete)
    txt = Gori::CLI::Output.flow_row_text(row)
    txt.should_not contain('\e')
    txt.should contain("G⟨ESC⟩ET")
  end

  # `ljust(7)` guarantees a separator only while the method is SHORTER than 7 — so the two
  # most ordinary long methods in the registry ran flush into SCHEME and the row printed
  # `#87    OPTIONShttps  api.demo.test …`, which nothing can split back apart.
  it "keeps a space between a 7+-character METHOD and the SCHEME column" do
    {"OPTIONS", "CONNECT", "PROPFIND", "VERSION-CONTROL", "M" * 40}.each do |method|
      row = Gori::Store::FlowRow.new(
        id: 87_i64, created_at: 0_i64, scheme: "https", method: method, host: "api.demo.test",
        port: 443, target: "/", status: 204, size: 0_i64, state: Gori::Store::FlowState::Complete)
      txt = Gori::CLI::Output.flow_row_text(row)
      txt.should contain("#{method} https") # the method survives WHOLE, with a separator
      txt.should_not contain("#{method}https")
    end
  end

  # The same `ljust` shape on the id: a six-digit id (any project past 100k captures) ran
  # into the method, `#123456GET`, and `awk '{print $1}'` split it back apart wrong.
  it "keeps a space between a 6+-digit id and the METHOD column" do
    {100_000_i64, 1_234_567_i64}.each do |id|
      row = Gori::Store::FlowRow.new(
        id: id, created_at: 0_i64, scheme: "https", method: "GET", host: "h", port: 443,
        target: "/", status: 200, size: 0_i64, state: Gori::Store::FlowState::Complete)
      Gori::CLI::Output.flow_row_text(row).should start_with("##{id} GET")
    end
  end

  it "still pads a short METHOD to its column, so the rows stay aligned" do
    row = Gori::Store::FlowRow.new(
      id: 1_i64, created_at: 0_i64, scheme: "https", method: "GET", host: "h", port: 443,
      target: "/", status: 200, size: 0_i64, state: Gori::Store::FlowState::Complete)
    Gori::CLI::Output.flow_row_text(row).should contain("GET    https")
  end

  it "term_safe leaves ordinary UTF-8 untouched and names hidden characters" do
    Gori::CLI::Output.term_safe("api.test/π/데이터").should eq("api.test/π/데이터")
    Gori::CLI::Output.term_safe("a\tb\nc").should eq("a⟨TAB⟩b⟨LF⟩c")
    Gori::CLI::Output.term_safe("a\u{200b}b").should eq("a⟨ZWSP⟩b")
    Gori::CLI::Output.term_safe("👨‍👩‍👧‍👦").should eq("👨‍👩‍👧‍👦")
  end

  it "term_safe also scrubs invalid UTF-8 (not just control bytes) so JSON output stays valid" do
    # A captured host/path is raw bytes off the wire (see Sitemap.template_class's comment)
    # and can be invalid UTF-8 with NO control bytes at all — the old short-circuit
    # (`return s unless s.each_char.any?(&.control?)`) let such a value straight through
    # unchanged, since a replacement char isn't itself "control".
    bad = String.new(Bytes[0x68, 0x69, 0xff, 0x68, 0x69]) # "hi\xFFhi"
    bad.valid_encoding?.should be_false
    out = Gori::CLI::Output.term_safe(bad)
    out.valid_encoding?.should be_true
    out.should eq("hi�hi")
  end

  it "term_safe_multiline keeps newlines and names tabs and ANSI/OSC controls" do
    # This is the `show`/`repeater` TEXT view's scrubber: a captured head/body must keep
    # its layout (a head flattened to one line is unreadable) while escapes still die.
    src = "HTTP/1.1 200 OK\r\nX-A:\t1\nbare\rcr\n\e[31mred\e]0;title\a"
    out = Gori::CLI::Output.term_safe_multiline(src)
    out.should contain("\n") # line breaks survive
    out.should contain("⟨TAB⟩")
    out.should_not contain('\t')
    out.should_not contain('\e')
    out.should_not contain('\a')
    out.should_not contain('\r')
    out.should contain("bare⟨CR⟩cr") # a LONE CR is still named
    out.should contain("⟨ESC⟩")
    out.should contain("⟨BEL⟩")
  end

  # "\r\n" is ONE grapheme cluster, so a walk that only let "\n" through badged every CRLF as
  # `⟨CR⟩⟨LF⟩` and printed a whole HTTP head on one line. The fixture above passed anyway
  # because it also carries a bare "\n"; this one has CRLF endings and nothing else.
  it "term_safe_multiline keeps a CRLF-only head on separate lines" do
    out = Gori::CLI::Output.term_safe_multiline("GET / HTTP/1.1\r\nHost: x\r\n\r\n")
    out.should eq("GET / HTTP/1.1\nHost: x\n\n")
    out.should_not contain("⟨CR⟩")
    out.should_not contain("⟨LF⟩")
  end

  it "term_safe_multiline still names hidden characters on a CRLF line" do
    out = Gori::CLI::Output.term_safe_multiline("X-A: 1\e[31m\r\nX-B:\u{200b}2\r\n")
    out.should eq("X-A: 1⟨ESC⟩[31m\nX-B:⟨ZWSP⟩2\n")
  end

  it "emits a valid JSON object with the expected keys" do
    json = JSON.parse(Gori::CLI::Output.flow_row_json(flow_row(target: "/a", host: "h", status: 200, state: Gori::Store::FlowState::Complete)))
    json["id"].as_i.should eq(42)
    json["method"].as_s.should eq("GET")
    json["status"].as_i.should eq(200)
    json["state"].as_s.should eq("complete") # lowercased to match the MCP serializer
  end

  # CLI::Output is the shape `gori run history --format json`, `gori run capture`'s
  # JSON-Lines stream, and the MCP list_history tool all mirror. A field added to one
  # serializer and not the other is a silent three-surface drift, and nothing else in the
  # tree compares them. The ONE remaining difference is the CLI's extra human `time`.
  #
  # This used to subtract `time` from one side and `created_at_iso` from the other and assert
  # neither carried both, which made the pin PASS while the two surfaces rendered the same
  # instant as different strings — `time` is local at second precision, `created_at_iso` is
  # UTC at millisecond. The keys matched and the values could not be compared. Now the CLI
  # carries both and the shared key is asserted on VALUE, not just presence.
  it "keeps the flow-row JSON keys in lockstep with the MCP serializer" do
    row = flow_row(target: "/a", host: "h", status: 200, state: Gori::Store::FlowState::Complete)
    cli = JSON.parse(Gori::CLI::Output.flow_row_json(row)).as_h.keys
    mcp = JSON.parse(JSON.build { |j| Gori::MCP::Serialize.flow_row(j, row) }).as_h.keys

    # Sorted: the point is a missing/extra FIELD, not the emission order.
    (cli - ["time"]).sort!.should eq(mcp.sort!)
    cli.should contain("time")           # the CLI's extra, human-facing, local
    cli.should contain("created_at_iso") # …alongside the machine-readable one MCP names
  end

  it "puts an errored flow's error on both row feeds, null on any other (#1680)" do
    ok = flow_row(target: "/a", host: "h", status: 200, state: Gori::Store::FlowState::Complete)
    JSON.parse(Gori::CLI::Output.flow_row_json(ok))["error"].raw.should be_nil
    failed = Gori::Store::FlowRow.new(
      id: 7_i64, created_at: 1_i64, scheme: "https", method: "GET", host: "h", port: 443,
      target: "/x", status: nil, size: 79_i64, state: Gori::Store::FlowState::Error,
      error: "upstream TLS verification failed: h:443")
    cli = JSON.parse(Gori::CLI::Output.flow_row_json(failed))
    mcp = JSON.parse(JSON.build { |j| Gori::MCP::Serialize.flow_row(j, failed) })
    cli["error"].as_s.should eq("upstream TLS verification failed: h:443")
    mcp["error"].should eq(cli["error"])
  end

  # The half the key-set pin cannot see: the two surfaces spell the same instant the same way.
  it "renders created_at_iso byte-for-byte the same as the MCP serializer" do
    row = Gori::Store::FlowRow.new(
      id: 1_i64, created_at: 1_700_000_000_123_456_i64, scheme: "https", method: "GET",
      host: "h", port: 443, target: "/a", status: 200, size: 0_i64,
      state: Gori::Store::FlowState::Complete)
    cli = JSON.parse(Gori::CLI::Output.flow_row_json(row))
    mcp = JSON.parse(JSON.build { |j| Gori::MCP::Serialize.flow_row(j, row) })
    cli["created_at_iso"].as_s.should eq(mcp["created_at_iso"].as_s)
    # UTC, milliseconds, Z — and the sub-second micros `time` drops are kept here.
    cli["created_at_iso"].as_s.should eq("2023-11-14T22:13:20.123Z")
  end

  # Two renderings of ONE instant must not disagree about whether that instant exists. `time`
  # is local and `created_at_iso` is UTC, and `to_local` raises `ArgumentError` when a stored
  # instant near `Time::MAX` plus a POSITIVE offset lands past it — so the same row printed
  # under `TZ=Asia/Seoul` died where `TZ=UTC` printed it, after `[` and some rows had already
  # gone out. Reachable from ordinary data (a HAR entry dated `9999-12-31T23:59:59.999Z`
  # imports without complaint) and PERSISTENT, because the row is then stored.
  it "prints a far-future row in every timezone, falling back to UTC where local cannot hold it" do
    far = 253_402_300_799_999_000_i64 # 9999-12-31T23:59:59.999Z
    ["Asia/Seoul", "Europe/Berlin", "UTC", "America/New_York"].each do |tz|
      Time::Location.local = Time::Location.load(tz)
      row = Gori::Store::FlowRow.new(
        id: 1_i64, created_at: far, scheme: "https", method: "GET",
        host: "h", port: 443, target: "/a", status: 200, size: 0_i64,
        state: Gori::Store::FlowState::Complete)
      json = JSON.parse(Gori::CLI::Output.flow_row_json(row))
      json["time"].as_s.should contain("9999-12-31")
      json["created_at_iso"].as_s.should eq("9999-12-31T23:59:59.999Z")
    end
  ensure
    Time::Location.local = Time::Location.load_local
  end

  # The UTC field sits one line after the local one in the same object, and staying in UTC only
  # avoids the OFFSET half of the problem: the Span addition still raises past year 9999. A
  # column that far out is hand-edited or foreign rather than imported, but hardening only the
  # local rendering would leave `--format json` writing the same truncated document.
  it "prints a created_at past the end of Time in both renderings" do
    row = Gori::Store::FlowRow.new(
      id: 1_i64, created_at: Int64::MAX, scheme: "https", method: "GET",
      host: "h", port: 443, target: "/a", status: 200, size: 0_i64,
      state: Gori::Store::FlowState::Complete)
    json = JSON.parse(Gori::CLI::Output.flow_row_json(row))
    json["time"].as_s.should eq("—")
    json["created_at_iso"].as_s.should eq("—")
  end

  # The class this round closed: `JSON::Builder#string` escapes JSON metacharacters but writes
  # raw bytes through, so ONE non-UTF-8 byte in a captured field makes the whole document
  # unparseable to a strict reader (python's json.loads raises UnicodeDecodeError) — and in the
  # JSON-Lines stream, every later line with it. Proven reachable end-to-end: `flows.host` /
  # `flows.target` round-trip such a byte through SQLite unchanged.
  it "emits valid UTF-8 for a captured target and host holding a non-UTF-8 byte" do
    row = Gori::Store::FlowRow.new(
      id: 1_i64, created_at: 0_i64, scheme: "https", method: "GET",
      host: String.new(Bytes[104, 255, 120]), port: 443,
      target: String.new(Bytes[47, 97, 255, 98]), status: 200, size: 0_i64,
      state: Gori::Store::FlowState::Complete,
      content_type: String.new(Bytes[116, 255]))
    json = Gori::CLI::Output.flow_row_json(row)
    json.valid_encoding?.should be_true
    parsed = JSON.parse(json)
    parsed["target"].as_s.should eq("/a�b")
    parsed["host"].as_s.should eq("h�x")
    parsed["content_type"].as_s.should eq("t�")
    # …and the MCP row for the same flow was already clean, which is what made this a drift.
    JSON.build { |j| Gori::MCP::Serialize.flow_row(j, row) }.valid_encoding?.should be_true
  end

  it "emits valid UTF-8 for a fuzz row whose extract captured non-UTF-8 response bytes" do
    bad = String.new(Bytes[115, 61, 255, 254])
    r = Gori::Fuzz::Result.new(0_i64, ["p"], 0, 200, 10_i64, 2, 1, 100_i64, nil, true, false, bad)
    Gori::CLI::Output.fuzz_row_json(r).valid_encoding?.should be_true
    JSON.parse(Gori::CLI::Output.fuzz_row_json(r))["extracted"].as_s.should eq("s=��")

    # …and the same for `error`, the sibling field the `payloads` fix did not cover.
    e = Gori::Fuzz::Result.new(1_i64, ["p"], 0, nil, 0_i64, 0, 0, 5_i64, bad, false, false, nil)
    Gori::CLI::Output.fuzz_row_json(e).valid_encoding?.should be_true
  end

  it "emits valid UTF-8 for a discover finding and a sequencer sample" do
    bad = String.new(Bytes[47, 255])
    f = Gori::Discover::Finding.new(
      url: "http://h/#{bad}", method: "GET", status: 200, length: 1_i64,
      content_type: bad, source: Gori::Discover::Source::Crawled, depth: 0,
      confidence: 1.0, note: nil)
    Gori::CLI::Output.discover_row_json(f).valid_encoding?.should be_true

    s = Gori::Sequencer::Sample.new(
      index: 0, token: bad, status: 200, length: 2, duration_us: 1_i64, error: nil)
    Gori::CLI::Output.sequence_sample_json(s).valid_encoding?.should be_true
    JSON.parse(Gori::CLI::Output.sequence_sample_json(s))["token"].as_s.should eq("/�")
  end

  # The same lockstep for the field this round added, since a conditional field is exactly
  # the kind that gets added to one serializer and forgotten in the other.
  it "keeps `advisory` in lockstep too, and omits it on an ordinary row" do
    noted = Gori::Store::FlowRow.new(
      id: 1_i64, created_at: 0_i64, scheme: "https", method: "GET", host: "h", port: 443,
      target: "/a", status: 200, size: 0_i64, state: Gori::Store::FlowState::Complete,
      advisory: "line one\nline two")
    cli = JSON.parse(Gori::CLI::Output.flow_row_json(noted))
    mcp = JSON.parse(JSON.build { |j| Gori::MCP::Serialize.flow_row(j, noted) })
    cli["advisory"].as_a.map(&.as_s).should eq(["line one", "line two"])
    mcp["advisory"].as_a.map(&.as_s).should eq(["line one", "line two"])

    plain = flow_row(target: "/a", host: "h", status: 200, state: Gori::Store::FlowState::Complete)
    JSON.parse(Gori::CLI::Output.flow_row_json(plain)).as_h.has_key?("advisory").should be_false
    JSON.parse(JSON.build { |j| Gori::MCP::Serialize.flow_row(j, plain) }).as_h.has_key?("advisory").should be_false
  end

  it "humanises sizes and durations" do
    Gori::CLI::Output.human_size(500_i64).should eq("500B")
    Gori::CLI::Output.human_size(1536_i64).should eq("1.5kB")
    Gori::CLI::Output.human_us(500_i64).should eq("500µs")
    Gori::CLI::Output.human_us(1_500_i64).should eq("1.5ms")
  end

  it "scales human_size up to GB and TB (no '1024.0MB')" do
    Gori::CLI::Output.human_size(1_073_741_824_i64).should eq("1.0GB")     # exactly 1 GiB
    Gori::CLI::Output.human_size(5_368_709_120_i64).should eq("5.0GB")     # 5 GiB
    Gori::CLI::Output.human_size(2_199_023_255_552_i64).should eq("2.0TB") # 2 TiB
  end

  it "rolls human_us over to seconds" do
    Gori::CLI::Output.human_us(1_000_000_i64).should eq("1.0s")
    # The boundary edge these two used to be pinned at — `1000.0ms` and `1024.0kB` — was
    # pinned as deliberate ("the tier check runs before round1"), and the example above it
    # is titled "no '1024.0MB'". Both cannot be true, and `Tui::Fmt` settles it: the unit
    # comes from the value that will be PRINTED, so a size or a latency never names a
    # quantity outside its own scale. See spec/cli/output_spec.cr for the whole rule.
    Gori::CLI::Output.human_us(999_999_i64).should eq("1.0s")
    Gori::CLI::Output.human_size(1_048_575_i64).should eq("1.0MB")
  end
end

describe "gori run show --format json" do
  it "nests the flow row under `flow` and carries the http version + error" do
    detail = flow_detail("https", "x", 443, "GET / HTTP/1.1\r\nHost: x\r\n\r\n",
      response_head: "HTTP/1.1 200 OK\r\n\r\n", response_body: "hi", http_version: "HTTP/2")
    json = JSON.parse(Gori::CLI::Run.show_json_for_spec(detail, true, true))
    json["flow"]["id"].as_i.should eq(7)
    json["flow"]["state"].as_s.should eq("complete")
    json["http_version"].as_s.should eq("HTTP/2")
    json["error"].raw.should be_nil
    json["request"]["head"].as_s.should contain("GET /")
    json["response"]["head"].as_s.should contain("200 OK")
  end

  it "omits the side the --request-only / --response-only flags exclude" do
    # --request-only must not leak a response-side token into the document; the flags are
    # the only thing standing between a redacted export and the whole flow.
    detail = flow_detail("https", "x", 443, "GET / HTTP/1.1\r\nHost: x\r\n\r\n",
      response_head: "HTTP/1.1 200 OK\r\n\r\n", response_body: "secret")
    req_only = JSON.parse(Gori::CLI::Run.show_json_for_spec(detail, true, false)).as_h
    req_only.has_key?("request").should be_true
    req_only.has_key?("response").should be_false

    resp_only = JSON.parse(Gori::CLI::Run.show_json_for_spec(detail, false, true)).as_h
    resp_only.has_key?("request").should be_false
    resp_only.has_key?("response").should be_true
  end

  # #1912: `--format transcript`, the headless twin of the copy menu's "LLM transcript" row.
  it "writes an LLM call as a Markdown transcript, the whole exchange or nothing" do
    detail = flow_detail("http", "ai.test", 80, "POST /v1/chat/completions HTTP/1.1\r\nHost: ai.test\r\n\r\n",
      request_body: %({"model":"gpt-4o","messages":[{"role":"user","content":"hi\\tthere"}]}),
      response_head: "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n",
      response_body: %({"choices":[{"index":0,"message":{"content":"hello"},"finish_reason":"stop"}]}))
    # Into a pipe or a file the text is as written: a report keeps the tab of a code block.
    Gori::CLI::Run.show_transcript_for_spec(detail).should eq(
      "# LLM call: openai-chat · gpt-4o · stop\n\n## user\n\nhi\tthere\n\n## assistant\n\nhello\n")
    Gori::CLI::Run.show_side_error_for_spec(:transcript, true, false).not_nil!.should contain("whole exchange")
    Gori::CLI::Run.show_side_error_for_spec(:transcript, false, true).not_nil!.should contain("whole exchange")
    Gori::CLI::Run.show_side_error_for_spec(:transcript, false, false).should be_nil
  end

  # Regression for the `sse_events.truncated` field: it used to be hardcoded `false`
  # regardless of how many events were parsed, while the MCP `get_flow` serializer
  # computed it from `events.size > SSE_EVENTS_MAX`. The two must agree.
  it "reports sse_events.truncated as false at or under the cap" do
    body = String.build { |io| 3.times { |i| io << "data: e#{i}\n\n" } }
    head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n"
    detail = flow_detail("http", "x", 80, "GET / HTTP/1.1\r\nHost: x\r\n\r\n",
      response_head: head, response_body: body)
    sse = JSON.parse(Gori::CLI::Run.show_json_for_spec(detail, true, true))["sse_events"]
    sse["count"].as_i.should eq(3)
    sse["truncated"].as_bool.should be_false
  end

  it "reports sse_events.truncated once past SSE_EVENTS_MAX, matching the MCP serializer" do
    n = Gori::MCP::Serialize::SSE_EVENTS_MAX + 1
    body = String.build { |io| n.times { |i| io << "data: e#{i}\n\n" } }
    head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n"
    detail = flow_detail("http", "x", 80, "GET / HTTP/1.1\r\nHost: x\r\n\r\n",
      response_head: head, response_body: body)
    sse = JSON.parse(Gori::CLI::Run.show_json_for_spec(detail, true, true))["sse_events"]
    sse["count"].as_i.should eq(n)
    sse["truncated"].as_bool.should be_true
    # the CLI path stays unclipped (a script can read whole values) — unlike MCP, it
    # does NOT drop events past the cap; `truncated` is a signal, not a clip.
    sse["events"].as_a.size.should eq(n)
  end

  it "neutralizes escapes in an SSE event's origin-written event: and id: fields" do
    detail = flow_detail("http", "x", 80, "GET / HTTP/1.1\r\nHost: x\r\n\r\n",
      response_head: "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n",
      response_body: "event: \e]52;c;ZXZpbA==\a\nid: \e[2J\ndata: x\n\n")
    e = Gori::Sse.from_response(detail.response_head, detail.response_body).first
    txt = Gori::CLI::Run.sse_event_text_for_spec(e)
    txt.should_not contain('\e')
    txt.should_not contain('\a')
    txt.should contain("⟨ESC⟩")
  end

  it "prints every SSE data line, including an empty event and terminal empty lines" do
    rows = Gori::Sse.events("data:\n\ndata: a\ndata:\ndata:\n\n".to_slice)
    Gori::CLI::Run.sse_event_text_for_spec(rows.first).should eq("#1\n  ")
    Gori::CLI::Run.sse_event_text_for_spec(rows.last, 1).should eq("#2\n  a\n  \n  ")
  end

  it "marks a clipped event in text and JSON without marking its neighbour" do
    body = "data: " + "a" * (Gori::Sse::MAX_EVENT_DATA + 1) + "\n\ndata: done\n\n"
    head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n"
    detail = flow_detail("http", "x", 80, "GET / HTTP/1.1\r\nHost: x\r\n\r\n",
      response_head: head, response_body: body)
    event = Gori::Sse.events(body.to_slice).first
    Gori::CLI::Run.sse_event_text_for_spec(event).should start_with("#1 [data truncated]\n  a")
    sse = JSON.parse(Gori::CLI::Run.show_json_for_spec(detail, false, true))["sse_events"]
    sse["count"].as_i.should eq(2)
    sse["truncated"].as_bool.should be_false
    sse["events"][0]["data_truncated"].as_bool.should be_true
    sse["events"][0]["data"].as_s.bytesize.should eq(Gori::Sse::MAX_EVENT_DATA)
    sse["events"][1]["data_truncated"]?.should be_nil
    sse["events"][1]["data"].as_s.should eq("done")
  end

  it "prints an SSE event's arrival after the first one when the capture timed it (#1631)" do
    e = Gori::Sse.events("event: message\ndata: x\n\n".to_slice).first
    Gori::CLI::Run.sse_event_text_for_spec(e, 1, [5_000_i64, 417_900_i64]).lines.first.should eq("#2 +0.412s type=message")
    Gori::CLI::Run.sse_event_text_for_spec(e, 1).lines.first.should eq("#2 type=message")
  end

  it "prints RPC and LLM sections for JSON-RPC and LLM calls" do
    row = Gori::Store::FlowRow.new(
      id: 7_i64, created_at: 0_i64, scheme: "https", method: "POST", host: "x", port: 443,
      target: "/", status: 200, size: 0_i64, state: Gori::Store::FlowState::Complete)
    head = "POST / HTTP/1.1\r\nHost: x\r\n\r\n".to_slice
    ok = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n".to_slice
    rpc = Gori::Store::FlowDetail.new(row, "HTTP/1.1", head,
      %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"search"}}).to_slice,
      ok, %({"jsonrpc":"2.0","id":1,"result":{"content":[]}}).to_slice)
    out = Gori::CLI::Run.print_decoded_text_for_spec(rpc)
    out.should contain("=== RPC (MCP · 1 call · tools/call search) ===")
    out.should contain("# → tools/call id=1 · search")
    # One side excluded: the call is answered, so it is not printed as unanswered.
    Gori::CLI::Run.print_decoded_text_for_spec(rpc, resp: false).should_not contain("=== RPC")
    Gori::CLI::Run.print_decoded_text_for_spec(rpc, req: false).should_not contain("=== RPC")
    llm = Gori::Store::FlowDetail.new(row, "HTTP/1.1", head,
      %({"model":"claude-x","system":"s","messages":[{"role":"user","content":"hi"}]}).to_slice,
      ok, %({"type":"message","model":"claude-x","content":[{"type":"text","text":"Hello"}],"stop_reason":"end_turn"}).to_slice)
    out = Gori::CLI::Run.print_decoded_text_for_spec(llm)
    out.should contain("=== LLM (anthropic · claude-x · end_turn) ===")
    out.should contain("Hello")
    Gori::CLI::Run.print_decoded_text_for_spec(llm, resp: false).should_not contain("=== LLM")
  end

  it "neutralizes escapes in a decoded JWT heading's alg" do
    header = Base64.urlsafe_encode(%q({"alg":"\u001b]0;pwned\u0007","typ":"JWT"}), padding: false)
    token = "#{header}.#{Base64.urlsafe_encode(%({"sub":"1"}), padding: false)}.sig"
    detail = flow_detail("http", "x", 80, "GET / HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer #{token}\r\n\r\n")
    out = Gori::CLI::Run.print_decoded_text_for_spec(detail)
    out.should contain("=== JWT (1) ===")
    out.should_not contain('\e')
    out.should contain("⟨ESC⟩")
  end

  it "carries a non-UTF-8 head byte-exact beside the scrubbed text, as get_flow does" do
    head = String.new("HTTP/1.1 200 OK\r\nX-Hi: \xE9t\xE9\r\n\r\n".to_slice)
    detail = flow_detail("http", "x", 80, "GET / HTTP/1.1\r\nHost: x\r\n\r\n", response_head: head)
    json = JSON.parse(Gori::CLI::Run.show_json_for_spec(detail, true, true))
    resp = json["response"]
    resp["head_lossy"].as_bool.should be_true
    Base64.decode(resp["head_base64"].as_s).should eq(head.to_slice)
    json["request"].as_h.has_key?("head_lossy").should be_false
  end

  it "emits ws_messages with base64 for a binary frame and text for a text frame" do
    detail = flow_detail("https", "ws.test", 443, "GET /ws HTTP/1.1\r\nHost: ws.test\r\n\r\n",
      response_head: "HTTP/1.1 101 Switching Protocols\r\n\r\n")
    msgs = [
      Gori::Store::WsMessage.new(1_i64, 7_i64, nil, 0_i64, "out", 1, "hello".to_slice),
      Gori::Store::WsMessage.new(2_i64, 7_i64, nil, 0_i64, "in", 2, Bytes[0x00, 0xFF]),
    ]
    ws = JSON.parse(Gori::CLI::Run.show_json_for_spec(detail, true, true, msgs))["ws_messages"]
    ws["count"].as_i.should eq(2)
    entries = ws["messages"].as_a
    entries[0]["text"].as_s.should eq("hello")
    entries[0]["direction"].as_s.should eq("out")
    entries[1]["binary"].as_bool.should be_true
    entries[1]["size"].as_i.should eq(2)
    Base64.decode(entries[1]["base64"].as_s).should eq(Bytes[0x00, 0xFF])
  end

  # gRPC + schema-less protobuf: `request/response.grpc_messages` carries the
  # framed messages and each uncompressed non-trailer payload's protobuf tree.
  describe "grpc_messages" do
    it "decodes a unary gRPC request/response into protobuf field trees" do
      # protobuf field 1 = "alice" / field 1 = "Hello, alice"
      hello = Bytes[0x0a, 0x05, 0x61, 0x6c, 0x69, 0x63, 0x65]
      # "Hello, alice" is 12 bytes
      reply = Bytes[0x0a, 0x0c, 0x48, 0x65, 0x6c, 0x6c, 0x6f, 0x2c, 0x20, 0x61, 0x6c, 0x69, 0x63, 0x65]
      req_body = grpc_frame_for_spec(hello)
      resp_body = grpc_frame_for_spec(reply)

      req_head = "POST /demo.Greeter/SayHello HTTP/2\r\nHost: api.test\r\ncontent-type: application/grpc\r\n\r\n"
      resp_head = "HTTP/2 200 OK\r\ncontent-type: application/grpc\r\ngrpc-status: 0\r\n\r\n"
      row = Gori::Store::FlowRow.new(
        id: 7_i64, created_at: 0_i64, scheme: "https", method: "POST", host: "api.test", port: 443,
        target: "/demo.Greeter/SayHello", status: 200, size: 0_i64, state: Gori::Store::FlowState::Complete,
        content_type: "application/grpc")
      detail = Gori::Store::FlowDetail.new(row, "HTTP/2", req_head.to_slice, req_body,
        resp_head.to_slice, resp_body)

      json = JSON.parse(Gori::CLI::Run.show_json_for_spec(detail, true, true))
      req_msgs = json["request"]["grpc_messages"]
      req_msgs["count"].as_i.should eq(1)
      m0 = req_msgs["messages"].as_a[0]
      m0["compressed"].as_bool.should be_false
      m0["trailer"].as_bool.should be_false
      m0["protobuf"]["complete"].as_bool.should be_true
      m0["protobuf"]["fields"].as_a[0]["string"].as_s.should eq("alice")

      resp_msgs = json["response"]["grpc_messages"]
      resp_msgs["messages"].as_a[0]["protobuf"]["fields"].as_a[0]["string"].as_s.should eq("Hello, alice")
    end

    # #823: with a descriptor set loaded the payload gains a `schema` object BESIDE its raw
    # `protobuf` tree — never in place of it, so the octet-level report an operator can check
    # the lens against is still in the same object (P7).
    it "adds the .proto lens beside the raw tree when a schema resolves" do
      dir = File.tempname("gori-protos-cli")
      Dir.mkdir_p(dir)
      File.write(File.join(dir, "demo.desc"), Base64.decode(DEMO_DESC_B64))
      Gori::Protobuf::Schemas.apply(dir)

      body = grpc_frame_for_spec(Base64.decode(DEMO_USER_B64))
      req_head = "POST /demo.Users/GetUser HTTP/2\r\nHost: api.test\r\ncontent-type: application/grpc\r\n\r\n"
      resp_head = "HTTP/2 200 OK\r\ncontent-type: application/grpc\r\ngrpc-status: 0\r\n\r\n"
      row = Gori::Store::FlowRow.new(
        id: 9_i64, created_at: 0_i64, scheme: "https", method: "POST", host: "api.test", port: 443,
        target: "/demo.Users/GetUser", status: 200, size: 0_i64, state: Gori::Store::FlowState::Complete,
        content_type: "application/grpc")
      detail = Gori::Store::FlowDetail.new(row, "HTTP/2", req_head.to_slice, nil,
        resp_head.to_slice, body)

      msgs = JSON.parse(Gori::CLI::Run.show_json_for_spec(detail, true, true))["response"]["grpc_messages"]
      msgs["schema_method"].should eq("/demo.Users/GetUser")
      msgs["schema_message"].should eq("demo.User")
      m0 = msgs["messages"].as_a[0]
      # The raw tree is untouched — same shape, same schema-less readings.
      m0["protobuf"]["fields"].as_a[1]["string"].should eq("hahwul")
      fields = m0["schema"]["fields"].as_a
      fields[1]["name"].should eq("name")
      fields[1]["value"].should eq("hahwul")
      fields[2]["enum"].should eq("ROLE_ADMIN")
    ensure
      Gori::Protobuf::Schemas.clear
      FileUtils.rm_rf(dir) if dir
    end

    it "leaves grpc_messages byte-identical when no schema is loaded" do
      Gori::Protobuf::Schemas.clear
      body = grpc_frame_for_spec(Base64.decode(DEMO_USER_B64))
      resp_head = "HTTP/2 200 OK\r\ncontent-type: application/grpc\r\n\r\n"
      row = Gori::Store::FlowRow.new(
        id: 9_i64, created_at: 0_i64, scheme: "https", method: "POST", host: "api.test", port: 443,
        target: "/demo.Users/GetUser", status: 200, size: 0_i64, state: Gori::Store::FlowState::Complete,
        content_type: "application/grpc")
      req_head = "POST /demo.Users/GetUser HTTP/2\r\nHost: api.test\r\n\r\n"
      detail = Gori::Store::FlowDetail.new(row, "HTTP/2", req_head.to_slice, nil, resp_head.to_slice, body)
      msgs = JSON.parse(Gori::CLI::Run.show_json_for_spec(detail, true, true))["response"]["grpc_messages"]
      msgs.as_h.has_key?("schema_method").should be_false
      msgs["messages"].as_a[0].as_h.has_key?("schema").should be_false
    end

    # A stored body is WIRE bytes: scanned raw, a gzipped grpc-web response reported its
    # frames as residual garbage and lost the trailer frame carrying the call's outcome.
    it "deframes a response body under a Content-Encoding" do
      io = IO::Memory.new
      Compress::Gzip::Writer.open(io) do |gz|
        gz.write(grpc_frame_for_spec("hi".to_slice))
        gz.write(Gori::Proxy::H2::Grpc.frame(false, "grpc-status: 7\r\n".to_slice, trailer: true))
      end
      resp_head = "HTTP/1.1 200 OK\r\ncontent-type: application/grpc-web\r\ncontent-encoding: gzip\r\n\r\n"
      row = Gori::Store::FlowRow.new(
        id: 9_i64, created_at: 0_i64, scheme: "https", method: "POST", host: "api.test", port: 443,
        target: "/S/M", status: 200, size: 0_i64, state: Gori::Store::FlowState::Complete,
        content_type: "application/grpc-web")
      req_head = "POST /S/M HTTP/1.1\r\nHost: api.test\r\n\r\n"
      detail = Gori::Store::FlowDetail.new(row, "HTTP/1.1", req_head.to_slice, nil, resp_head.to_slice, io.to_slice)
      msgs = JSON.parse(Gori::CLI::Run.show_json_for_spec(detail, true, true))["response"]["grpc_messages"]
      msgs["count"].as_i.should eq(2)
      msgs.as_h.has_key?("framing_error").should be_false
      msgs["grpc_status"].as_i.should eq(7)
    end

    it "does not feed a compressed gRPC payload to the protobuf decoder" do
      body = grpc_frame_for_spec(Bytes[0xab, 0xcd], flag: 0x01_u8)
      req_head = "POST /S/M HTTP/2\r\nHost: api.test\r\ncontent-type: application/grpc\r\n\r\n"
      row = Gori::Store::FlowRow.new(
        id: 1_i64, created_at: 0_i64, scheme: "https", method: "POST", host: "api.test", port: 443,
        target: "/S/M", status: nil, size: 0_i64, state: Gori::Store::FlowState::Pending)
      detail = Gori::Store::FlowDetail.new(row, "HTTP/2", req_head.to_slice, body, nil, nil)
      json = JSON.parse(Gori::CLI::Run.show_json_for_spec(detail, true, false))
      m = json["request"]["grpc_messages"]["messages"].as_a[0]
      m["compressed"].as_bool.should be_true
      m["protobuf"]?.should be_nil
      m["note"].as_s.should contain("compressed")
      Base64.decode(m["bytes"].as_s).should eq(Bytes[0xab, 0xcd])
    end

    # #1629: the same projection MCP `get_flow` makes — inflated, then decoded.
    it "inflates a gzip-compressed unary message and decodes its fields" do
      hello = Bytes[0x0a, 0x05, 0x61, 0x6c, 0x69, 0x63, 0x65]
      body = grpc_frame_for_spec(Gori::Proxy::H2::Grpc.compress("gzip", hello).not_nil!, flag: 0x01_u8)
      req_head = "POST /S/M HTTP/2\r\nHost: api.test\r\ncontent-type: application/grpc\r\ngrpc-encoding: gzip\r\n\r\n"
      row = Gori::Store::FlowRow.new(
        id: 1_i64, created_at: 0_i64, scheme: "https", method: "POST", host: "api.test", port: 443,
        target: "/S/M", status: nil, size: 0_i64, state: Gori::Store::FlowState::Pending)
      detail = Gori::Store::FlowDetail.new(row, "HTTP/2", req_head.to_slice, body, nil, nil)
      m = JSON.parse(Gori::CLI::Run.show_json_for_spec(detail, true, false))["request"]["grpc_messages"]["messages"].as_a[0]
      m["compressed"].as_bool.should be_true
      m["encoding"].as_s.should eq("gzip")
      m["inflated_size"].as_i.should eq(hello.size)
      m["protobuf"]["fields"].as_a[0]["string"].as_s.should eq("alice")
      m["note"]?.should be_nil
    end

    it "parses a grpc-web trailer frame as headers, not protobuf" do
      trailer_payload = "grpc-status: 5\r\ngrpc-message: not found\r\n"
      body = grpc_frame_for_spec(trailer_payload.to_slice, flag: 0x80_u8)
      resp_head = "HTTP/2 200 OK\r\ncontent-type: application/grpc-web+proto\r\n\r\n"
      row = Gori::Store::FlowRow.new(
        id: 1_i64, created_at: 0_i64, scheme: "https", method: "POST", host: "api.test", port: 443,
        target: "/S/M", status: 200, size: 0_i64, state: Gori::Store::FlowState::Complete)
      detail = Gori::Store::FlowDetail.new(row, "HTTP/2",
        "POST /S/M HTTP/2\r\nHost: api.test\r\ncontent-type: application/grpc-web+proto\r\n\r\n".to_slice, nil,
        resp_head.to_slice, body)
      json = JSON.parse(Gori::CLI::Run.show_json_for_spec(detail, false, true))
      m = json["response"]["grpc_messages"]["messages"].as_a[0]
      m["trailer"].as_bool.should be_true
      m["protobuf"]?.should be_nil
      m["headers"]["grpc-status"].as_s.should eq("5")
      m["headers"]["grpc-message"].as_s.should eq("not found")
      # …and the CALL's outcome beside the frames, so nothing has to hand-parse that map.
      # grpc-web has no HTTP trailers, so this body is the only copy of it.
      msgs = json["response"]["grpc_messages"]
      msgs["grpc_status"].as_i.should eq(5)
      msgs["grpc_status_name"].as_s.should eq("NOT_FOUND")
      msgs["grpc_message"].as_s.should eq("not found")
    end

    # A length prefix that lies about the payload size is one of the standard gRPC parser
    # tests. The guard used to be `msgs.empty?`, so the whole object vanished — which reads
    # identically to "this flow is not gRPC", and the operator concludes the probe was never
    # framed as gRPC at all.
    it "reports a lying length prefix as a framing error instead of omitting the object" do
      body = Bytes[0x00, 0x00, 0x00, 0x00, 0x63, 0x0a, 0x05, 0x68, 0x65, 0x6c, 0x6c, 0x6f] # claims 99, has 7
      head = "POST /S/M HTTP/2\r\nHost: api.test\r\ncontent-type: application/grpc\r\n\r\n"
      row = Gori::Store::FlowRow.new(
        id: 1_i64, created_at: 0_i64, scheme: "https", method: "POST", host: "api.test", port: 443,
        target: "/S/M", status: nil, size: 0_i64, state: Gori::Store::FlowState::Pending)
      detail = Gori::Store::FlowDetail.new(row, "HTTP/2", head.to_slice, body, nil, nil)
      msgs = JSON.parse(Gori::CLI::Run.show_json_for_spec(detail, true, false))["request"]["grpc_messages"]
      msgs["count"].as_i.should eq(0)
      msgs["residual_bytes"].as_i.should eq(12)
      msgs["framing_error"].as_s.should contain("not a complete gRPC frame")
    end

    # A clean message followed by a truncated one: the good message must still decode AND the
    # leftover must be counted, not dropped without trace.
    it "counts the residual bytes of a trailing partial frame" do
      good = grpc_frame_for_spec(Bytes[0x0a, 0x02, 0x68, 0x69])
      partial = Bytes[0x00, 0x00, 0x00, 0x00, 0x09, 0x61, 0x62] # claims 9, has 2
      body = Bytes.new(good.size + partial.size)
      good.copy_to(body)
      partial.copy_to(body + good.size)
      head = "POST /S/M HTTP/2\r\nHost: api.test\r\ncontent-type: application/grpc\r\n\r\n"
      row = Gori::Store::FlowRow.new(
        id: 1_i64, created_at: 0_i64, scheme: "https", method: "POST", host: "api.test", port: 443,
        target: "/S/M", status: nil, size: 0_i64, state: Gori::Store::FlowState::Pending)
      detail = Gori::Store::FlowDetail.new(row, "HTTP/2", head.to_slice, body, nil, nil)
      msgs = JSON.parse(Gori::CLI::Run.show_json_for_spec(detail, true, false))["request"]["grpc_messages"]
      msgs["count"].as_i.should eq(1)
      msgs["residual_bytes"].as_i.should eq(7)
    end

    # The complement, pinned so the residual field never becomes noise on a healthy body.
    it "omits residual_bytes when the body frames cleanly" do
      body = grpc_frame_for_spec(Bytes[0x0a, 0x02, 0x68, 0x69])
      head = "POST /S/M HTTP/2\r\nHost: api.test\r\ncontent-type: application/grpc\r\n\r\n"
      row = Gori::Store::FlowRow.new(
        id: 1_i64, created_at: 0_i64, scheme: "https", method: "POST", host: "api.test", port: 443,
        target: "/S/M", status: nil, size: 0_i64, state: Gori::Store::FlowState::Pending)
      detail = Gori::Store::FlowDetail.new(row, "HTTP/2", head.to_slice, body, nil, nil)
      msgs = JSON.parse(Gori::CLI::Run.show_json_for_spec(detail, true, false))["request"]["grpc_messages"].as_h
      msgs.has_key?("residual_bytes").should be_false
      msgs.has_key?("framing_error").should be_false
    end

    it "omits grpc_messages on a non-gRPC flow" do
      detail = flow_detail("https", "x", 443, "GET / HTTP/1.1\r\nHost: x\r\n\r\n",
        response_head: "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n",
        response_body: %({"a":1}))
      json = JSON.parse(Gori::CLI::Run.show_json_for_spec(detail, true, true)).as_h
      json["request"].as_h.has_key?("grpc_messages").should be_false
      json["response"].as_h.has_key?("grpc_messages").should be_false
    end
  end

  # #1632: a Connect call's outcome, and its messages, the way a gRPC call's are surfaced —
  # with the `connect` object in lockstep with MCP `get_flow`.
  describe "connect" do
    connect_detail = ->(req_head : String, status : Int32, resp_head : String, resp_body : Bytes, req_body : Bytes?) do
      row = Gori::Store::FlowRow.new(
        id: 21_i64, created_at: 0_i64, scheme: "https", method: "POST", host: "api.test", port: 443,
        target: "/demo.Users/GetUser", status: status, size: 0_i64, state: Gori::Store::FlowState::Complete)
      Gori::Store::FlowDetail.new(row, "HTTP/1.1", req_head.to_slice, req_body, resp_head.to_slice, resp_body)
    end
    mcp_connect = ->(d : Gori::Store::FlowDetail) { JSON.parse(Gori::MCP::Serialize.flow_detail_json(d))["connect"]? }

    it "surfaces a unary error's code and message, and decodes its proto request" do
      d = connect_detail.call(
        "POST /demo.Users/GetUser HTTP/1.1\r\nHost: api.test\r\ncontent-type: application/proto\r\nconnect-protocol-version: 1\r\n\r\n",
        403, "HTTP/1.1 403 Forbidden\r\ncontent-type: application/json\r\n\r\n",
        %({"code":"permission_denied","message":"not yours"}).to_slice,
        Bytes[0x0a, 0x05, 0x61, 0x6c, 0x69, 0x63, 0x65])
      json = JSON.parse(Gori::CLI::Run.show_json_for_spec(d, true, true))
      json["connect"].should eq(JSON.parse(%({"streaming":false,"code":"permission_denied","message":"not yours"})))
      json["connect"].should eq(mcp_connect.call(d))
      req = json["request"]["grpc_messages"]
      req["count"].as_i.should eq(1)
      req["messages"][0]["protobuf"]["fields"][0]["string"].as_s.should eq("alice")
      # The JSON error body is readable as JSON already: no framed view is invented for it.
      json["response"].as_h.has_key?("grpc_messages").should be_false
    end

    it "surfaces a stream's end-stream error, and shows that message as JSON" do
      end_stream = %({"error":{"code":"unauthenticated","message":"token expired"}})
      body = grpc_frame_for_spec(Bytes[0x0a, 0x01, 0x61]) + grpc_frame_for_spec(end_stream.to_slice, 0x02_u8)
      d = connect_detail.call(
        "POST /demo.Users/Watch HTTP/1.1\r\nHost: api.test\r\ncontent-type: application/connect+proto\r\n\r\n",
        200, "HTTP/1.1 200 OK\r\ncontent-type: application/connect+proto\r\n\r\n", body, nil)
      json = JSON.parse(Gori::CLI::Run.show_json_for_spec(d, true, true))
      json["connect"].should eq(JSON.parse(%({"streaming":true,"end_stream":true,"code":"unauthenticated","message":"token expired"})))
      json["connect"].should eq(mcp_connect.call(d))
      msgs = json["response"]["grpc_messages"]["messages"].as_a
      msgs[0]["protobuf"]["fields"][0]["string"].as_s.should eq("a")
      msgs[0].as_h.has_key?("end_stream").should be_false
      msgs[1]["end_stream"].as_bool.should be_true
      msgs[1]["json"].as_s.should eq(end_stream)
      msgs[1].as_h.has_key?("protobuf").should be_false
      mcp_msgs = JSON.parse(Gori::MCP::Serialize.flow_detail_json(d))["response_grpc_messages"]["messages"]
      mcp_msgs[1]["json"].as_s.should eq(end_stream)
    end

    # A JSON message is held to MCP's MAX_TEXT on both surfaces, as a body is: the protobuf
    # branch beside it has a budget, and this one had none.
    it "caps a long JSON message at MAX_TEXT and says so, on both surfaces" do
      long = %({"error":{"message":"#{"é" * 40_000}"}})
      body = grpc_frame_for_spec(Bytes[0x0a, 0x01, 0x61]) + grpc_frame_for_spec(long.to_slice, 0x02_u8)
      d = connect_detail.call(
        "POST /demo.Users/Watch HTTP/1.1\r\nHost: api.test\r\ncontent-type: application/connect+proto\r\n\r\n",
        200, "HTTP/1.1 200 OK\r\ncontent-type: application/connect+proto\r\n\r\n", body, nil)
      cli = JSON.parse(Gori::CLI::Run.show_json_for_spec(d, true, true))["response"]["grpc_messages"]["messages"][1]
      mcp = JSON.parse(Gori::MCP::Serialize.flow_detail_json(d))["response_grpc_messages"]["messages"][1]
      [cli, mcp].each do |m|
        m["json_truncated"].as_bool.should be_true
        m["json"].as_s.bytesize.should be <= Gori::MCP::Serialize::MAX_TEXT
        m["json"].as_s.valid_encoding?.should be_true
        m["json"].as_s.ends_with?("é").should be_true
        long.starts_with?(m["json"].as_s).should be_true
      end
    end

    it "tells a stream cut before its end-stream message from one that ended cleanly" do
      req = "POST /demo.Users/Watch HTTP/1.1\r\nHost: api.test\r\ncontent-type: application/connect+proto\r\n\r\n"
      resp = "HTTP/1.1 200 OK\r\ncontent-type: application/connect+proto\r\n\r\n"
      cut = connect_detail.call(req, 200, resp, grpc_frame_for_spec(Bytes[0x0a, 0x01, 0x61]), nil)
      json = JSON.parse(Gori::CLI::Run.show_json_for_spec(cut, true, true))
      json["connect"].should eq(JSON.parse(%({"streaming":true,"end_stream":false})))
      json["connect"].should eq(mcp_connect.call(cut))
      clean = connect_detail.call(req, 200, resp,
        grpc_frame_for_spec(Bytes[0x0a, 0x01, 0x61]) + grpc_frame_for_spec(%({}).to_slice, 0x02_u8), nil)
      json = JSON.parse(Gori::CLI::Run.show_json_for_spec(clean, true, true))
      json["connect"].should eq(JSON.parse(%({"streaming":true,"end_stream":true})))
      json["connect"].should eq(mcp_connect.call(clean))
    end

    it "omits connect on a plain JSON flow without connect-protocol-version" do
      d = connect_detail.call(
        "POST /api/users HTTP/1.1\r\nHost: api.test\r\ncontent-type: application/json\r\n\r\n",
        403, "HTTP/1.1 403 Forbidden\r\ncontent-type: application/json\r\n\r\n",
        %({"code":"permission_denied"}).to_slice, nil)
      JSON.parse(Gori::CLI::Run.show_json_for_spec(d, true, true)).as_h.has_key?("connect").should be_false
      mcp_connect.call(d).should be_nil
    end
  end
end

# --- `gori run history --format json/jsonl`'s listing extras, and `history delete` ----------
#
# The private glue below is reached the same whitebox way `show_json_for_spec` is: a bare call
# from inside the module, which Crystal permits where an explicit-receiver call from outside
# would not.
module Gori::CLI::Run
  def self.curl_command_for_spec(detail : Store::FlowDetail) : String?
    curl_command_for(detail)
  end

  def self.delete_selector_error_for_spec(positional : Array(String), query : String?) : String?
    delete_selector_error(positional, query)
  end

  def self.delete_confirmation_error_for_spec(q : String, count : Int32, yes : Bool) : String?
    delete_confirmation_error(q, count, yes)
  end

  def self.delete_query_error_for_spec(q : String) : String?
    delete_query_error(q)
  end

  def self.delete_scope_error_for_spec(q : String, lens : QL::ScopeLens) : String?
    delete_scope_error(q, lens)
  end

  def self.matching_flow_ids_for_spec(store : Store, filter : QL::Filter) : Array(Int64)
    matching_flow_ids(store, filter)
  end

  def self.fts_backlog_error_for_spec(store : Store, filter : QL::Filter,
                                      consequence : String) : String?
    fts_backlog_error(store, filter, consequence)
  end
end

private def history_store(&)
  path = File.tempname("gori-history-delete", ".db")
  db = DB.open("sqlite3:#{path}?journal_mode=wal&busy_timeout=5000")
  Gori::Store::Schema.migrate!(db)
  store = Gori::Store.new(db, nil)
  begin
    yield store
  ensure
    store.close
    File.delete?(path)
    File.delete?("#{path}-wal")
    File.delete?("#{path}-shm")
  end
end

private def captured(host : String, target : String) : Gori::Store::CapturedRequest
  Gori::Store::CapturedRequest.new(
    created_at: 1_000_i64, scheme: "https", host: host, port: 443,
    method: "GET", target: target, http_version: "HTTP/1.1",
    head: "GET #{target} HTTP/1.1\r\nHost: #{host}\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy)
end

describe "gori run history --format json — the listing's url and headers" do
  # The two fields exist because the metadata-only row could not answer "what request was
  # this?": a script had to re-derive the URL from four columns (getting the default-port and
  # IPv6 cases wrong) and could not see a single header at all.
  head = ("POST /login?next=/home HTTP/1.1\r\nHost: accounts.test\r\n" \
          "Content-Type: application/json\r\nCookie: a=1\r\nCookie: b=2\r\n\r\n").to_slice

  it "adds the absolute url and a compact request-header object when the head is supplied" do
    row = Gori::Store::FlowRow.new(
      id: 1_i64, created_at: 0_i64, scheme: "https", method: "POST", host: "accounts.test",
      port: 443, target: "/login?next=/home", status: 200, size: 0_i64,
      state: Gori::Store::FlowState::Complete)
    json = JSON.parse(Gori::CLI::Output.flow_row_json(row, head))
    json["url"].as_s.should eq("https://accounts.test/login?next=/home")
    json["headers"]["Host"].as_s.should eq("accounts.test")
    json["headers"]["Content-Type"].as_s.should eq("application/json")
  end

  it "keeps a repeated header name as an ARRAY rather than collapsing it to last-wins" do
    row = Gori::Store::FlowRow.new(
      id: 1_i64, created_at: 0_i64, scheme: "https", method: "POST", host: "accounts.test",
      port: 443, target: "/login", status: 200, size: 0_i64,
      state: Gori::Store::FlowState::Complete)
    # `include_sensitive`, because `Cookie` is the fixture's repeated name and the default is
    # now redaction — the fold is a property of the OBJECT, so it has to be pinned on the
    # values the caller asked for. The redacted counterpart is pinned below.
    json = JSON.parse(Gori::CLI::Output.flow_row_json(row, head, include_sensitive: true))
    json["headers"]["Cookie"].as_a.map(&.as_s).should eq(["a=1", "b=2"])
  end

  # `FlowRow#url` is the one definition; these are the two cases a script re-deriving it
  # from scheme/host/port/target gets wrong.
  it "carries a non-default port and passes an absolute-form target through untouched" do
    ported = Gori::Store::FlowRow.new(
      id: 2_i64, created_at: 0_i64, scheme: "http", method: "GET", host: "acme.test",
      port: 8080, target: "/a", status: 404, size: 0_i64,
      state: Gori::Store::FlowState::Complete)
    JSON.parse(Gori::CLI::Output.flow_row_json(ported, "GET /a HTTP/1.1\r\n\r\n".to_slice))["url"]
      .as_s.should eq("http://acme.test:8080/a")

    absolute = Gori::Store::FlowRow.new(
      id: 3_i64, created_at: 0_i64, scheme: "http", method: "GET", host: "plain.test",
      port: 80, target: "http://plain.test/x", status: 200, size: 0_i64,
      state: Gori::Store::FlowState::Complete)
    JSON.parse(Gori::CLI::Output.flow_row_json(absolute, "GET http://plain.test/x HTTP/1.1\r\n\r\n".to_slice))["url"]
      .as_s.should eq("http://plain.test/x")
  end

  # `headers` is OPT-IN so the shape `gori run capture`'s live JSON-Lines stream and MCP's
  # `list_history` mirror stays header-free; `url` is on every row, as MCP's is (#1560).
  it "emits url but not headers when no request head is supplied" do
    row = flow_row(target: "/a", host: "h", status: 200, state: Gori::Store::FlowState::Complete)
    keys = JSON.parse(Gori::CLI::Output.flow_row_json(row)).as_h.keys
    keys.should contain("url")
    keys.should_not contain("headers")
  end
end

# #1002: the `headers` block rides along on an INVENTORY row, so `gori run history
# --format json` — a command run to answer "what did I capture?" — was putting live session
# material into whatever terminal log or agent transcript read the listing. The MCP surface
# has redacted by default since it shipped (`get_flow`, `compare_flows`, `intercept_get`);
# on the CLI only `gori run intercept list/get` did, and this is the listing brought level
# with it, `--include-sensitive` spelled the same way.
describe "gori run history --format json — sensitive header values" do
  private_head = ("POST /login HTTP/1.1\r\nHost: accounts.test\r\n" \
                  "Authorization: Bearer supersecret\r\nCookie: sid=AAAA\r\nCOOKIE: csrf=BBBB\r\n" \
                  "X-Api-Key: key-9999\r\nSet-Cookie: echoed=1\r\nProxy-Authorization: Basic Zm9v\r\n" \
                  "X-Auth-Token: tok\r\nApi-Key: k\r\nAccept: application/json\r\n\r\n").to_slice

  row = Gori::Store::FlowRow.new(
    id: 1_i64, created_at: 0_i64, scheme: "https", method: "POST", host: "accounts.test",
    port: 443, target: "/login", status: 200, size: 0_i64,
    state: Gori::Store::FlowState::Complete)

  it "redacts every sensitive header value by default and leaves the rest alone" do
    headers = JSON.parse(Gori::CLI::Output.flow_row_json(row, private_head))["headers"]
    headers["Authorization"].as_s.should eq("[REDACTED]")
    headers["X-Api-Key"].as_s.should eq("[REDACTED]")
    headers["Set-Cookie"].as_s.should eq("[REDACTED]")
    headers["Proxy-Authorization"].as_s.should eq("[REDACTED]")
    headers["X-Auth-Token"].as_s.should eq("[REDACTED]")
    headers["Api-Key"].as_s.should eq("[REDACTED]")
    # NAMES, wire order and the non-sensitive values are untouched: the row still answers
    # "what request was this?", which is the whole reason the block exists.
    headers["Host"].as_s.should eq("accounts.test")
    headers["Accept"].as_s.should eq("application/json")
  end

  # The fold emits the FIRST spelling seen as the key, so a redaction keyed off the emitted
  # key rather than the downcased name would let `COOKIE: csrf=BBBB` through whenever it
  # arrived first. Both occurrences stay in the array — the count is the shape of the
  # message (a split `Cookie`), not the secret.
  it "redacts a case-varying repeat of a sensitive name, keeping one entry per occurrence" do
    headers = JSON.parse(Gori::CLI::Output.flow_row_json(row, private_head))["headers"]
    headers["Cookie"].as_a.map(&.as_s).should eq(["[REDACTED]", "[REDACTED]"])
  end

  it "returns the exact bytes with include_sensitive" do
    headers = JSON.parse(Gori::CLI::Output.flow_row_json(row, private_head, include_sensitive: true))["headers"]
    headers["Authorization"].as_s.should eq("Bearer supersecret")
    headers["Cookie"].as_a.map(&.as_s).should eq(["sid=AAAA", "csrf=BBBB"])
    headers["X-Api-Key"].as_s.should eq("key-9999")
  end

  # Presence, not a boolean on every row: the same discipline `advisory`/`headers`/`columns`
  # keep, and on a JSON-Lines feed a `false` per row is a per-row cost for a fact about the
  # invocation.
  it "marks the row only when a value actually was redacted" do
    JSON.parse(Gori::CLI::Output.flow_row_json(row, private_head))["sensitive_headers_redacted"]
      .as_bool.should be_true

    plain = "GET /a HTTP/1.1\r\nHost: h\r\nAccept: */*\r\n\r\n".to_slice
    JSON.parse(Gori::CLI::Output.flow_row_json(row, plain)).as_h
      .has_key?("sensitive_headers_redacted").should be_false
    JSON.parse(Gori::CLI::Output.flow_row_json(row, private_head, include_sensitive: true)).as_h
      .has_key?("sensitive_headers_redacted").should be_false
    JSON.parse(Gori::CLI::Output.flow_row_json(row)).as_h
      .has_key?("sensitive_headers_redacted").should be_false
  end

  # `flow_row_fields` is the seam a NEW emitter reaches for (`show_json` already does, with no
  # head), and its own default has to be the fail-closed one — a caller that never heard of
  # the flag must redact. Pinned directly, because every example above goes through
  # `flow_row_json`, which passes the flag explicitly and so hides what the inner default is.
  it "fails closed at the flow_row_fields seam too, not only at flow_row_json" do
    doc = JSON.parse(JSON.build { |j| Gori::CLI::Output.flow_row_fields(j, row, private_head) })
    doc["headers"]["Authorization"].as_s.should eq("[REDACTED]")
    doc["sensitive_headers_redacted"].as_bool.should be_true
  end

  # An obs-fold continuation is part of the field it continues (RFC 9110 §5.2), but
  # `Codec::Http1.parse_headers` has no fold handling: it splits every colon-bearing line at
  # its own first colon, so a folded `Cookie` carrying a URL arrived as a SECOND header named
  # `" redirect=https"` whose value printed in the clear beside `Cookie: [REDACTED]`. Redacting
  # only the value would not have closed it either — the split put `redirect=https` in the KEY.
  it "does not leak an obs-fold continuation of a sensitive header, in the key or the value" do
    folded = ("GET /a HTTP/1.1\r\nHost: h\r\n" \
              "Cookie: sid=X;\r\n redirect=https://evil/?tok=SECRET\r\n\r\n").to_slice
    doc = Gori::CLI::Output.flow_row_json(row, folded)
    doc.should_not contain("SECRET")
    doc.should_not contain("evil")
    doc.should_not contain("redirect")
    headers = JSON.parse(doc)["headers"]
    # ONE `Cookie`, redacted — not a Cookie plus an invented sibling.
    headers.as_h.keys.should eq(["Host", "Cookie"])
    headers["Cookie"].as_s.should eq("[REDACTED]")
  end

  # The same unfold, without redaction in the way: the continuation joins the field it
  # continues (one SP, RFC 7230 §3.2.4) instead of becoming a header of its own. Correct
  # independent of #1002 — this projection used to invent a field the wire never carried.
  it "joins an obs-fold continuation into the field it continues" do
    folded = ("GET /a HTTP/1.1\r\nHost: h\r\n" \
              "X-Trace: a=1;\r\n b=https://x/?q=2\r\n\r\n").to_slice
    headers = JSON.parse(Gori::CLI::Output.flow_row_json(row, folded))["headers"]
    headers.as_h.keys.should eq(["Host", "X-Trace"])
    headers["X-Trace"].as_s.should eq("a=1; b=https://x/?q=2")
  end

  # A continuation with nothing to continue is malformed. Dropped, not hung on an invented
  # field — and it must not crash the emitter, which is the whole listing for that run.
  it "drops a continuation that has no field before it" do
    orphan = "GET /a HTTP/1.1\r\n oops=https://x/?t=1\r\nHost: h\r\n\r\n".to_slice
    headers = JSON.parse(Gori::CLI::Output.flow_row_json(row, orphan))["headers"]
    headers.as_h.keys.should eq(["Host"])
  end

  # The emitter fails closed, so the dangerous direction is safe whatever the call site does.
  # The other direction is not: a `--include-sensitive` that silently changes nothing is a
  # shape this CLI has already shipped twice (`gori run` flag-before-verb, the `--` guards).
  # `cmd_history_list` opens a store and writes to STDOUT, so there is no in-process harness
  # for it — asserted over the SOURCE, the way `unknown_args_sweep_spec` asserts its guard,
  # and DERIVED rather than listed so a second `--format json` emit site is covered too.
  it "forwards the flag from every listing emit site in history.cr" do
    src = File.read(File.join(__DIR__, "..", "..", "..", "src", "gori", "cli", "run", "history.cr"))
    src.should contain("p.on(\"--include-sensitive\"")
    # Three things this guard got wrong the first time, each of which made it green on the
    # drift it exists to catch:
    #
    # 1. It matched `CLI::Output.flow_row_json(`. history.cr is `module Gori::CLI::Run`, so the
    #    bare `Output.flow_row_json(...)` spelling resolves and compiles — this file already
    #    writes bare `Output.term_safe(...)` elsewhere. A site written that way scored zero
    #    matches while the existing qualified call kept the population floor satisfied.
    # 2. It asserted `include_sensitive: include_sensitive`, pinning a LOCAL's name rather than
    #    the argument being passed — a future site correctly passing `include_sensitive: true`
    #    would have failed.
    # 3. It was line-anchored, and the json branch's call now wraps across lines. Each site's
    #    window is therefore the call line plus the three after it. Loose on purpose: a drift
    #    guard that under-matches is worthless, and one that over-matches only ever costs a
    #    reader looking one line further.
    lines = src.lines
    sites = [] of String
    lines.each_with_index do |l, i|
      sites << lines[i, 4].join('\n') if l.includes?("Output.flow_row_json(")
    end
    sites.empty?.should be_false
    sites.each(&.should(contain("include_sensitive:")))
  end
end

describe "gori run show --format curl" do
  it "builds the command from the stored head AND body, through the shared serializer" do
    head = "POST /api/login HTTP/1.1\r\nHost: example.com\r\nContent-Type: application/json\r\n" \
           "Content-Length: 14\r\n\r\n"
    row = Gori::Store::FlowRow.new(
      id: 9_i64, created_at: 0_i64, scheme: "https", method: "POST", host: "example.com",
      port: 443, target: "/api/login", status: 200, size: 0_i64,
      state: Gori::Store::FlowState::Complete)
    detail = Gori::Store::FlowDetail.new(row, "HTTP/1.1", head.to_slice, %({"user":"neo"}).to_slice, nil, nil)
    cmd = Gori::CLI::Run.curl_command_for_spec(detail).not_nil!
    cmd.should contain("curl 'https://example.com/api/login'")
    cmd.should contain("-X 'POST'")
    cmd.should contain(%q(--data-raw '{"user":"neo"}'))
    cmd.should_not contain("Content-Length")
  end

  # The URL comes from the flow's OWN scheme/host/port, not from the Host header — a capture
  # on a non-default port would otherwise produce a command aimed at the wrong socket.
  it "targets the flow's scheme and non-default port" do
    row = Gori::Store::FlowRow.new(
      id: 10_i64, created_at: 0_i64, scheme: "http", method: "GET", host: "acme.test",
      port: 8080, target: "/a", status: 404, size: 0_i64,
      state: Gori::Store::FlowState::Complete)
    detail = Gori::Store::FlowDetail.new(row, "HTTP/1.1", "GET /a HTTP/1.1\r\nHost: acme.test:8080\r\n\r\n".to_slice,
      nil, nil, nil)
    Gori::CLI::Run.curl_command_for_spec(detail).not_nil!.should contain("curl 'http://acme.test:8080/a'")
  end

  # A stored request body is WIRE bytes. `--format json` reports this flow's body as
  # `{"text":"hello","note":"de-chunked"}` and the SARIF export as `"hello"`; the curl command
  # used to hand over the chunk-framed bytes UNDER the capture's own `Transfer-Encoding: chunked`,
  # which curl frames a second time — so the one artifact of the three that can be RUN was the one
  # sending something else (14 bytes decoded at the origin, not 5). Fixed in the shared serializer,
  # so the TUI's copy menu got it too.
  it "hands over the de-chunked entity, not the chunk framing curl would re-apply" do
    head = "POST /a HTTP/1.1\r\nHost: h.test\r\nTransfer-Encoding: chunked\r\n\r\n"
    row = Gori::Store::FlowRow.new(
      id: 11_i64, created_at: 0_i64, scheme: "https", method: "POST", host: "h.test",
      port: 443, target: "/a", status: 200, size: 0_i64,
      state: Gori::Store::FlowState::Complete)
    detail = Gori::Store::FlowDetail.new(row, "HTTP/1.1", head.to_slice,
      "5\r\nhello\r\n0\r\n\r\n".to_slice, nil, nil)
    cmd = Gori::CLI::Run.curl_command_for_spec(detail).not_nil!
    cmd.should contain("--data-raw 'hello'")
    cmd.should_not contain("Transfer-Encoding")
    cmd.should contain("# body de-chunked")
  end

  # `resolve_url` falls back to the flow's own target base, so a flow with NO captured head came
  # out as `curl 'https://h.test'` — a request nobody made, handed over as if it were the capture.
  # nil here is what makes `show_curl` say the head is empty instead.
  it "has no command for a flow whose captured head is empty" do
    row = Gori::Store::FlowRow.new(
      id: 12_i64, created_at: 0_i64, scheme: "https", method: "GET", host: "h.test",
      port: 443, target: "/a", status: nil, size: 0_i64,
      state: Gori::Store::FlowState::Error)
    detail = Gori::Store::FlowDetail.new(row, "HTTP/1.1", Bytes.empty, nil, nil, nil)
    Gori::CLI::Run.curl_command_for_spec(detail).should be_nil
  end

  # The snippet's own note names the TUI's copy "Body" row, which this command does not have,
  # and the snippet must stay byte-identical to the TUI's, so the route is said on STDERR (#1708).
  it "names the route this command has to a body the snippet had to leave out" do
    row = Gori::Store::FlowRow.new(
      id: 15_i64, created_at: 0_i64, scheme: "https", method: "POST", host: "h.test",
      port: 443, target: "/a", status: 200, size: 0_i64,
      state: Gori::Store::FlowState::Complete)
    head = "POST /a HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice
    nul = Gori::Store::FlowDetail.new(row, "HTTP/1.1", head, Bytes[0x61, 0x00, 0x62], nil, nil)
    note = Gori::CLI::Run.omitted_body_note(nul, :curl).not_nil!
    note.should contain("gori run show 15 --request-only --format raw")
    Gori::CLI::Run.omitted_body_note(nul, :httpie).should_not be_nil
    Gori::CLI::Run.omitted_body_note(nul, :python).should be_nil
    # httpie also drops a body that is not UTF-8; curl carries it in '…'.
    latin = Gori::Store::FlowDetail.new(row, "HTTP/1.1", head, Bytes[0x63, 0xe9], nil, nil)
    Gori::CLI::Run.omitted_body_note(latin, :httpie).should_not be_nil
    Gori::CLI::Run.omitted_body_note(latin, :curl).should be_nil
    plain = Gori::Store::FlowDetail.new(row, "HTTP/1.1", head, "a=1".to_slice, nil, nil)
    Gori::CLI::Run.omitted_body_note(plain, :curl).should be_nil
    # The serializers judge the de-chunked body, so the note must too: a chunked 'é' split
    # across two chunks is valid UTF-8 once joined, and a NUL in a chunk extension never
    # reaches the command.
    chunked = "POST /a HTTP/1.1\r\nHost: h.test\r\nTransfer-Encoding: chunked\r\n\r\n".to_slice
    split = Gori::Store::FlowDetail.new(row, "HTTP/1.1", chunked,
      Bytes[0x31, 0x0d, 0x0a, 0xc3, 0x0d, 0x0a, 0x31, 0x0d, 0x0a, 0xa9, 0x0d, 0x0a, 0x30, 0x0d, 0x0a, 0x0d, 0x0a], nil, nil)
    Gori::CLI::Run.omitted_body_note(split, :httpie).should be_nil
    ext = Gori::Store::FlowDetail.new(row, "HTTP/1.1", chunked,
      "3;x=\u0000\r\nabc\r\n0\r\n\r\n".to_slice, nil, nil)
    Gori::CLI::Run.omitted_body_note(ext, :curl).should be_nil
  end

  # curl speaks the upgrade handshake and nothing after it, so for a socket the command is a
  # faithful reproduction of a request that is not what the operator was looking at — the frames
  # are the capture. `show_har` refuses a transcript-less socket BY NAME and the TUI's copy menu
  # has a separate wscat row; this format printed the handshake with a silent STDERR.
  describe "a WebSocket flow" do
    ws_head = "GET /s HTTP/1.1\r\nHost: h.test\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
              "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
    ws_row = Gori::Store::FlowRow.new(
      id: 13_i64, created_at: 0_i64, scheme: "https", method: "GET", host: "h.test",
      port: 443, target: "/s", status: 101, size: 0_i64,
      state: Gori::Store::FlowState::Complete)
    ws_detail = Gori::Store::FlowDetail.new(ws_row, "HTTP/1.1", ws_head.to_slice, nil,
      "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n\r\n".to_slice, nil)
    msg = Gori::Store::WsMessage.new(1_i64, 13_i64, nil, 0_i64, "out", 1, "hi".to_slice)

    it "names what the handshake command leaves out, and how many frames that is" do
      note = Gori::CLI::Run.socket_curl_note(ws_detail, [msg]).not_nil!
      note.should contain("#13 is a WebSocket flow")
      note.should contain("UPGRADE HANDSHAKE only")
      note.should contain("1 captured message is not in it")
      note.should contain("wscat")
    end

    it "says so even with an empty transcript, and stays silent on a plain HTTP flow" do
      Gori::CLI::Run.socket_curl_note(ws_detail, [] of Gori::Store::WsMessage)
        .not_nil!.should contain("no messages were captured")
      http = Gori::Store::FlowDetail.new(
        Gori::Store::FlowRow.new(id: 14_i64, created_at: 0_i64, scheme: "https", method: "GET",
          host: "h.test", port: 443, target: "/a", status: 200, size: 0_i64,
          state: Gori::Store::FlowState::Complete),
        "HTTP/1.1", "GET /a HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice, nil,
        "HTTP/1.1 200 OK\r\n\r\n".to_slice, nil)
      Gori::CLI::Run.socket_curl_note(http, [] of Gori::Store::WsMessage).should be_nil
    end
  end
end

describe "gori run history delete — the selector" do
  it "refuses an empty selector rather than reading it as `every flow`" do
    err = Gori::CLI::Run.delete_selector_error_for_spec([] of String, nil).not_nil!
    err.should contain("nothing selected")
    err.should contain("history clear --yes")
  end

  it "refuses an id and a query together — the two disagree about scope" do
    Gori::CLI::Run.delete_selector_error_for_spec(["1"], "host:a").not_nil!.should contain("not both")
  end

  it "accepts exactly one of the two" do
    Gori::CLI::Run.delete_selector_error_for_spec(["1"], nil).should be_nil
    Gori::CLI::Run.delete_selector_error_for_spec([] of String, "host:a").should be_nil
  end
end

describe "gori run history delete -q — the refusals" do
  it "refuses without --yes and puts the COUNT in the sentence" do
    err = Gori::CLI::Run.delete_confirmation_error_for_spec("host:a", 12, false).not_nil!
    err.should contain("12 flows")
    err.should contain("--yes")
    Gori::CLI::Run.delete_confirmation_error_for_spec("host:a", 12, true).should be_nil
  end

  # The one this whole gate exists for. QL free-texts a field it does not know, so `methd:GET`
  # compiles CLEAN (nothing in `QL.analyze` reports it) and the delete quietly matches nothing
  # — exiting 0 against a query the operator believes they ran.
  it "aborts on an unrecognized field instead of silently deleting nothing" do
    err = Gori::CLI::Run.delete_query_error_for_spec("methd:GET").not_nil!
    err.should contain("unknown field")
    err.should contain("`methd:`")
    Gori::QL.analyze("methd:GET").ignored.should be_empty # …which is why `analyze` alone is not enough
  end

  it "aborts on a `req.`/`resp.` prefixed field QL does not implement" do
    Gori::CLI::Run.delete_query_error_for_spec("resp.status:200").not_nil!.should contain("unknown field")
  end

  it "aborts on a query that folds to match-all, which would take the whole project" do
    err = Gori::CLI::Run.delete_query_error_for_spec("status:>=foo").not_nil!
    err.should contain("EVERY flow")
    Gori::CLI::Run.delete_query_error_for_spec("   ").not_nil!.should contain("empty -q query")
  end

  it "aborts on an invalid regex, which compiles to a never-match clause" do
    Gori::CLI::Run.delete_query_error_for_spec("host~[").not_nil!.should contain("invalid regex")
  end

  it "lets an ordinary query through" do
    Gori::CLI::Run.delete_query_error_for_spec("host:accounts.google.com").should be_nil
    Gori::CLI::Run.delete_query_error_for_spec("status:>=500 -method:GET").should be_nil
  end

  # The two states a `scope:` query is silently empty in. Pinned as text because the fix differs
  # per state (add scope rules; drop one of the two lenses) and the TUI carries the same pair.
  it "notes the two states a scope: query comes back empty in" do
    none = Gori::QL::ScopeLens.new(nil)
    configured = Gori::QL::ScopeLens.new(Gori::QL::Filter.new("(1)", [] of DB::Any))
    Gori::CLI::Run.scope_query_notes("scope:in", none).join(" ").should contain("no scope rules are configured")
    Gori::CLI::Run.scope_query_notes("scope:in", configured).should be_empty
    # Says what COMPOSES, not which spelling empties: `--in-scope` narrows flows on `history` and
    # whole HOSTS on `sitemap`/`probe`, and it is the un-negated `scope:out` that goes empty.
    Gori::CLI::Run.scope_query_notes("scope:out", configured, in_scope: true)
      .join(" ").should contain("already narrowing to what is in scope")
    # Both at once, and neither for a query that never asked — including `scope~in`, which QL
    # free-texts (so it names no scope term at all).
    Gori::CLI::Run.scope_query_notes("scope:out", none, in_scope: true).size.should eq(2)
    Gori::CLI::Run.scope_query_notes("host:acme", none, in_scope: true).should be_empty
    Gori::CLI::Run.scope_query_notes("scope~in", none, in_scope: true).should be_empty
  end

  # `scope:` on a project with no scope rules. `scope:out` compiles to a never-match, so the
  # positive spelling would delete nothing — but a NEGATED one is that never-match inverted, i.e.
  # every flow, and it clears every other guard here: the match-all test compares the compiled
  # SQL against `1`, and `NOT (0)` is not that string.
  it "aborts a scope query on a project that has no scope rules" do
    none = Gori::QL::ScopeLens.new(nil)
    err = Gori::CLI::Run.delete_scope_error_for_spec("-scope:in", none).not_nil!
    err.should contain("NO scope rules")
    err.should contain("NEGATED")
    Gori::CLI::Run.delete_scope_error_for_spec("scope:out", none).should_not be_nil
    # The guard it is NOT: the pre-store checks read the query's SHAPE under a lens that has no
    # rules, and `NOT (0)` is a real clause under it — so they pass this, and must, or a scope
    # query would be refused on every project including the ones that can answer it.
    Gori::CLI::Run.delete_query_error_for_spec("-scope:in").should be_nil
    Gori::CLI::Run.delete_query_error_for_spec("scope:in").should be_nil
    Gori::CLI::Run.delete_query_error_for_spec("host:acme scope:in").should be_nil
    Gori::QL.parse("-scope:in", scope: none).sql.should eq("(NOT (0))") # …which is every flow

    # With rules configured the term answers, and the delete proceeds like any other query.
    configured = Gori::QL::ScopeLens.new(Gori::QL::Filter.new("(1)", [] of DB::Any))
    Gori::CLI::Run.delete_scope_error_for_spec("-scope:in", configured).should be_nil
    Gori::CLI::Run.delete_scope_error_for_spec("host:acme", none).should be_nil
  end
end

describe "gori run history delete -q --yes" do
  it "names every match, not just the first page, and deletes exactly those" do
    history_store do |store|
      # More than one DELETE_BATCH page of matches, so the cursor walk is exercised rather
      # than a single LIMIT that happened to cover the set.
      600.times { store.insert_flow(captured("accounts.google.com", "/a")) }
      3.times { store.insert_flow(captured("acme.test", "/b")) }
      store.flush

      ids = Gori::CLI::Run.matching_flow_ids_for_spec(store, Gori::QL.parse("host:accounts.google.com"))
      ids.size.should eq(600)
      store.delete_flows(ids).should be_true
      store.flush

      remaining = store.recent_flows(100)
      remaining.size.should eq(3)
      remaining.map(&.host).uniq!.should eq(["acme.test"])
    end
  end

  it "names nothing when nothing matches" do
    history_store do |store|
      store.insert_flow(captured("acme.test", "/b"))
      store.flush
      Gori::CLI::Run.matching_flow_ids_for_spec(store, Gori::QL.parse("host:nope.test")).should be_empty
    end
  end
end

# The guard behind three aborts: `history` (listing), `history delete -q`, and — same `Run`
# module — `sitemap`. Spec'd at the helper, the way every other refusal in this file is
# (`delete_query_error`, `delete_confirmation_error`): the abort itself is `exit`, which a
# spec process cannot survive, and the helper holds the whole decision.
#
# `index_pending!` reports a batch that lost SQLite's single writer slot to a capturing peer as
# "0 indexed" and takes its `break if n == 0` there (Store#index_pending!), so it returns
# NORMALLY with rows still dirty. Every caller read that as success: the listing printed a short
# match set with no marker on it, and the DELETE spared flows the operator had asked to remove
# while printing a count for the ones it did take.
private def contended_history_store(&)
  path = File.tempname("gori-history-fts", ".db")
  url = "sqlite3:#{path}?journal_mode=wal&busy_timeout=1" # the real 5 s wait is what this skips
  db = DB.open(url)
  Gori::Store::Schema.migrate!(db)
  store = Gori::Store.new(db, nil)
  # Without this the idle indexer drains the backlog within one FAST tick (5 ms), before the peer
  # lock can be taken — the order these examples need is unreachable with it running. A real
  # product state (#752: a view-only Session that lost the capture lock pauses it); explicit
  # `index_pending!` is an op on the write channel and still runs, which is what is under test.
  store.pause_background_index
  peer = DB.open(url)
  begin
    yield store, peer
  ensure
    done = Channel(Nil).new(1)
    spawn do
      store.close
      done.send(nil)
    end
    select
    when done.receive
      # closed cleanly
    when timeout(20.seconds)
      # a wedged writer must fail the example, never hang the run
    end
    peer.close rescue nil
    File.delete?(path)
    File.delete?("#{path}-wal")
    File.delete?("#{path}-shm")
  end
end

# Holds the WAL write lock the way a peer gori's writer would.
private def while_history_peer_writes(peer : DB::Database, &)
  lock = peer.checkout
  lock.exec("BEGIN IMMEDIATE")
  begin
    yield
  ensure
    lock.exec("ROLLBACK") rescue nil
    lock.release rescue nil
  end
end

# A flow whose RESPONSE body carries `needle` (≥3 chars → the trigram path in QL's `body_cond`,
# not the `instr` fallback), left DIRTY: nothing flushes and the idle indexer is paused.
private def seed_dirty_body_flow(store, needle : String) : Int64
  id = store.insert_flow(captured("acme.test", "/login"))
  store.update_response(Gori::Store::CapturedResponse.new(
    flow_id: id, status: 200,
    head: "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n".to_slice,
    body: "<p>#{needle}</p>".to_slice, reason: "OK", content_type: "text/html", duration_us: 1_i64))
  id
end

describe "gori run history / sitemap — the FTS drain that did not finish" do
  it "refuses a body: query when the drain lost the writer slot, naming the count and the consequence" do
    contended_history_store do |store, peer|
      seed_dirty_body_flow(store, "needleone")
      store.fts_backlog.should be > 0 # the drain has real work to fail at

      err = nil.as(String?)
      while_history_peer_writes(peer) do
        err = Gori::CLI::Run.fts_backlog_error_for_spec(store, Gori::QL.parse("body:needleone"),
          "\"body:needleone\" would silently omit them. Nothing was listed;")
      end

      msg = err.not_nil!
      msg.should contain("1 flow could not be indexed")
      msg.should contain("writer is busy")
      msg.should contain("Nothing was listed")
      msg.should contain("Retry in a moment")
      # The rows are still there and still dirty: this refused, it did not lose anything.
      store.fts_backlog.should be > 0
    end
  end

  # The delete's own consequence clause, because under-deleting is the failure this command
  # cannot have: it printed "Deleted 3 flows" for a query whose match set it could not see.
  it "carries the caller's own consequence — a delete spares flows, a listing omits rows" do
    contended_history_store do |store, peer|
      seed_dirty_body_flow(store, "needletwo")
      err = nil.as(String?)
      while_history_peer_writes(peer) do
        err = Gori::CLI::Run.fts_backlog_error_for_spec(store, Gori::QL.parse("body:needletwo"),
          "\"body:needletwo\" cannot see all of them and this delete would silently spare some. " \
          "NOTHING was deleted;")
      end
      err.not_nil!.should contain("NOTHING was deleted")
    end
  end

  # The complement, and the reason the guard is not unconditional: with nothing holding the
  # writer the drain finishes, and the same filter is cleared to run.
  it "clears a body: query once the drain actually completes" do
    contended_history_store do |store, _peer|
      seed_dirty_body_flow(store, "needlethree")
      Gori::CLI::Run.fts_backlog_error_for_spec(store, Gori::QL.parse("body:needlethree"),
        "anything;").should be_nil
      store.fts_backlog.should eq(0) # it drained here — not a pre-indexed pass
    end
  end

  # A filter that never reads `flows_fts` must not be refused by, or pay for, a backlog it does
  # not depend on.
  it "leaves a non-FTS filter alone while the backlog is stuck" do
    contended_history_store do |store, peer|
      seed_dirty_body_flow(store, "needlefour")
      while_history_peer_writes(peer) do
        Gori::CLI::Run.fts_backlog_error_for_spec(store, Gori::QL.parse("host:acme.test"),
          "anything;").should be_nil
      end
    end
  end
end

describe "gori run show --format raw" do
  # `raw` is documented as "exact bytes", so it is the one format where a body the capture
  # cap cut short reads as a whole message: the octets carry no marker and the head above
  # them still declares the origin's length. `text` says `[response body truncated]`, `json`
  # carries `truncated`/`wire_truncated`, `har` writes a note — `raw` said nothing at all.
  it "says on STDERR when the bytes it printed are a capped prefix" do
    detail = capped_detail(request_capped: false, response_capped: true)
    notes = Gori::CLI::Run.raw_truncation_notes_for_spec(detail, true, true)
    notes.size.should eq(1)
    notes.first.should contain("response body was truncated at the capture cap")
    notes.first.should contain("stored prefix")
  end

  # The note used to point at `--format json` for "the true size", and that document's body
  # `size` is the STORED prefix. `source_size` is the wire size the cap cut, as on MCP.
  it "points at a JSON field that holds the whole body's size" do
    req_head = "POST /big HTTP/1.1\r\nContent-Length: 9000\r\n\r\n"
    resp_head = "HTTP/1.1 200 OK\r\nContent-Length: 7000\r\n\r\n"
    row = Gori::Store::FlowRow.new(
      id: 15_i64, created_at: 0_i64, scheme: "http", method: "POST", host: "example.test",
      port: 80, target: "/big", status: 200, state: Gori::Store::FlowState::Complete,
      size: (req_head.bytesize + 9000 + resp_head.bytesize + 7000).to_i64,
      response_size: (resp_head.bytesize + 7000).to_i64)
    detail = Gori::Store::FlowDetail.new(row, "HTTP/1.1", req_head.to_slice, "short".to_slice,
      resp_head.to_slice, "short".to_slice, request_body_truncated: true, response_body_truncated: true)
    Gori::CLI::Run.raw_truncation_notes_for_spec(detail, true, true).first.should contain("as source_size")
    doc = JSON.parse(Gori::CLI::Run.show_json_for_spec(detail, true, true))
    doc["request"]["body"]["size"].should eq(5)
    doc["request"]["body"]["source_size"].should eq(9000)
    doc["response"]["body"]["source_size"].should eq(7000)
    whole = capped_detail(request_capped: false, response_capped: false)
    JSON.parse(Gori::CLI::Run.show_json_for_spec(whole, true, true))["request"]["body"]["source_size"]?.should be_nil
  end

  # The interim 1xx heads went to the client before the final response, so the exact-bytes view
  # prints them there — and only on the side it prints.
  it "writes the interim 1xx heads ahead of the final response, in wire order" do
    hint = "HTTP/1.1 103 Early Hints\r\nLink: </a.css>; rel=preload\r\n\r\n"
    interims = Gori::Store::Interims.new
    interims.add(103, hint.to_slice)
    detail = flow_detail("http", "example.test", 80, "GET / HTTP/1.1\r\nHost: example.test\r\n\r\n",
      response_head: "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n", response_body: "ok")
    Gori::CLI::Run.write_raw_for_spec(detail, true, true, interims).should eq(
      "GET / HTTP/1.1\r\nHost: example.test\r\n\r\n" + hint + "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok")
    Gori::CLI::Run.write_raw_for_spec(detail, true, false, interims).should_not contain("103")

    doc = JSON.parse(Gori::CLI::Run.show_json_for_spec(detail, true, true, interims: interims))
    doc["response"]["interim"].as_a.map { |e| {e["status"].as_i, e["head"].as_s} }.should eq([{103, hint}])
    doc["response"]["interim_omitted"]?.should be_nil
    doc["response"]["head"].as_s.should start_with("HTTP/1.1 200 OK")
    JSON.parse(Gori::CLI::Run.show_json_for_spec(detail, true, true))["response"]["interim"]?.should be_nil
  end

  # A head the client never received (an HTTP/1.0 client) is not part of the exchange's bytes:
  # raw leaves it out and says so, JSON keeps it with `relayed: false`.
  it "leaves an unrelayed interim out of the raw bytes and marks it in JSON" do
    hint = "HTTP/1.1 103 Early Hints\r\n\r\n"
    interims = Gori::Store::Interims.new
    interims.add(103, hint.to_slice, relayed: false)
    detail = flow_detail("http", "example.test", 80, "GET / HTTP/1.0\r\n\r\n",
      response_head: "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n", response_body: "ok")
    Gori::CLI::Run.write_raw_for_spec(detail, false, true, interims).should eq("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok")
    notes = Gori::CLI::Run.raw_truncation_notes_for_spec(detail, false, true, interims)
    notes.size.should eq(1)
    notes.first.should contain("not relayed to the client")
    entry = JSON.parse(Gori::CLI::Run.show_json_for_spec(detail, true, true, interims: interims))["response"]["interim"][0]
    entry["relayed"].as_bool.should be_false
    entry["head"].as_s.should eq(hint)
  end

  it "names the interims the cap left out, on the response side only" do
    interims = Gori::Store::Interims.new
    (Gori::Store::Interims::MAX_KEPT + 1).times { interims.add(103, "HTTP/1.1 103 Early Hints\r\n\r\n".to_slice) }
    detail = capped_detail(request_capped: false, response_capped: false)
    notes = Gori::CLI::Run.raw_truncation_notes_for_spec(detail, true, true, interims)
    notes.size.should eq(1)
    notes.first.should contain("did not record the other 1")
    Gori::CLI::Run.raw_truncation_notes_for_spec(detail, true, false, interims).should be_empty
    JSON.parse(Gori::CLI::Run.show_json_for_spec(detail, true, true, interims: interims))["response"]["interim_omitted"].as_i.should eq(1)
  end

  it "stays silent for a flow whose bodies are whole" do
    detail = capped_detail(request_capped: false, response_capped: false)
    Gori::CLI::Run.raw_truncation_notes_for_spec(detail, true, true).should be_empty
  end

  # The note names bytes that were actually written, so a one-sided print says one side.
  it "does not warn about a side it did not print" do
    detail = capped_detail(request_capped: true, response_capped: true)
    Gori::CLI::Run.raw_truncation_notes_for_spec(detail, true, false).size.should eq(1)
    Gori::CLI::Run.raw_truncation_notes_for_spec(detail, true, false).first.should contain("request body")
    Gori::CLI::Run.raw_truncation_notes_for_spec(detail, false, true).size.should eq(1)
    Gori::CLI::Run.raw_truncation_notes_for_spec(detail, false, true).first.should contain("response body")
    Gori::CLI::Run.raw_truncation_notes_for_spec(detail, true, true).size.should eq(2)
  end
end

# The `--limit` cut, said out loud.
#
# `gori run history` returned exactly `-n` rows and said nothing, so a script (or an
# operator) could not tell a project holding 50 matches from one holding 5,000 — the one
# question a capped listing raises. Both of the other two surfaces already answer it:
# MCP's `list_history` carries `has_more` + `next_before_id`, and the sibling command in
# this very tree, `gori run fuzz show`, prints "showing 1-200 of 5000" on STDERR.
#
# The listing over-reads by one row to decide, so the answer is EXACT rather than the
# `rows.size >= limit` guess `gori run sitemap` has to make — that read is a scan whose
# cap cannot be probed, this one is a page.
describe "gori run history — the --limit cut" do
  it "says nothing when the listing is the whole answer" do
    Gori::CLI::Run.history_truncation_note(false, 50).should be_nil
  end

  it "names the flag and the number when the cut hid rows" do
    note = Gori::CLI::Run.history_truncation_note(true, 50)
    note.should_not be_nil
    note.not_nil!.should contain("50")
    note.not_nil!.should contain("--limit")
  end

  it "says which end a --sort listing is cut at" do
    Gori::CLI::Run.history_truncation_note(true, 50, Gori::Store::Rank::Slowest).not_nil!.should contain("the slowest 50")
  end

  it "reads the over-read row as 'there are more', and drops it from the listing" do
    # limit 3, four rows came back → the fourth is the probe, not a row to print.
    Gori::CLI::Run.limit_page([1, 2, 3, 4], 3).should eq({[1, 2, 3], true})
    Gori::CLI::Run.limit_page([1, 2, 3], 3).should eq({[1, 2, 3], false})
    Gori::CLI::Run.limit_page([1, 2], 3).should eq({[1, 2], false})
  end

  it "asks the store for one row past the page, without overflowing the flag's own maximum" do
    Gori::CLI::Run.limit_probe(50).should eq(51)
    Gori::CLI::Run.limit_probe(Int32::MAX).should eq(Int32::MAX)
  end
end

# #1588 — `--ws-match` narrows the transcript `show` fetches, with the QL `ws` term's predicate.
describe "gori run show --ws-match" do
  it "fetches only the matching messages" do
    with_store do |store|
      id = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "https", host: "ws.test", port: 443,
        method: "GET", target: "/s", http_version: "HTTP/1.1",
        head: "GET /s HTTP/1.1\r\nHost: ws.test\r\n\r\n".to_slice, body: nil,
        source: Gori::FlowSource::Kind::Proxy))
      store.insert_ws_message(id, "out", 1, "login token=abc".to_slice)
      store.insert_ws_message(id, "in", 1, "welcome".to_slice)
      detail = store.get_flow(id)
      Gori::CLI::Run.show_ws_messages(store, detail, Gori::QL.ws_match("ws~token=\\w+"))
        .map { |m| String.new(m.payload) }.should eq(["login token=abc"])
      Gori::CLI::Run.show_ws_messages(store, detail).size.should eq(2)
    end
  end
end

# `gori run show --original` (#1589): each side swapped for its bytes before Match&Replace (or
# the Intercept edit, which keeps the whole client request), the rest as stored.
describe "gori run show --original" do
  it "swaps in each side's original, keeps a body the rules left alone, and refuses an unchanged flow" do
    with_store do |store|
      req = Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "http", host: "o.test", port: 80, method: "POST", target: "/",
        http_version: "HTTP/1.1", head: "POST / HTTP/1.1\r\nX-Rule: 1\r\n\r\n".to_slice,
        body: "sent".to_slice, source: Gori::FlowSource::Kind::Proxy)
      ref = Gori::Store::RuleRef.new(Gori::Store::RuleScope::Project, 1_i64)
      req.rewrite = Gori::Store::Rewrite.new([ref], "POST / HTTP/1.1\r\n\r\n".to_slice)
      id = store.insert_flow(req)
      resp = Gori::Store::CapturedResponse.new(flow_id: id, status: 200,
        head: "HTTP/1.1 200 OK\r\n\r\n".to_slice, body: "client-got".to_slice)
      resp.rewrite = Gori::Store::Rewrite.new([ref], "HTTP/1.1 200 OK\r\n\r\n".to_slice, "origin-sent".to_slice)
      store.update_response(resp)
      plain = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "http", host: "o.test", port: 80, method: "GET", target: "/",
        http_version: "HTTP/1.1", head: "GET / HTTP/1.1\r\n\r\n".to_slice, source: Gori::FlowSource::Kind::Proxy))

      o = Gori::CLI::Run.original_detail_for_spec(store, store.get_flow(id).not_nil!).not_nil!
      String.new(o.request_head).should_not contain("X-Rule")
      String.new(o.request_body.not_nil!).should eq("sent") # no body rule: the stored body
      String.new(o.response_body.not_nil!).should eq("origin-sent")
      Gori::CLI::Run.original_detail_for_spec(store, store.get_flow(plain).not_nil!).should be_nil
    end
  end
end

# #1648: `--count` prints a number, so every flag that shapes the listing's ROWS is refused
# beside it — `--redact` included, or it would send the operator to `--format har`, which is
# refused here too.
describe "gori run history --count — the clashes" do
  it "runs beside the filters and refuses each row-shaping flag by name" do
    Gori::CLI::Run.history_count_clash([] of String, false, :text, false).should be_nil
    Gori::CLI::Run.history_count_clash([] of String, false, :json, false).should be_nil
    {
      {["header:x"], false, :text, false, "--column"},
      {[] of String, true, :text, false, "--no-columns"},
      {[] of String, false, :har, false, "--format har"},
      {[] of String, false, :text, true, "--redact/--no-redact"},
    }.each do |cols, no_cols, fmt, redact, flag|
      msg = Gori::CLI::Run.history_count_clash(cols, no_cols, fmt, redact).not_nil!
      msg.should contain("--count prints a number, so #{flag} does not apply")
    end
    Gori::CLI::Run.history_count_clash([] of String, false, :json, false, true).not_nil!
      .should contain("so --include-sensitive does not apply")
  end
end

describe "gori run history — `ls` and the reserved verbs" do
  it "takes `ls` off before refusing a verb, so `history ls delete 42` is refused, not searched" do
    words = %w[ls delete 42]
    Gori::CLI::Run.history_verb_error(words).not_nil!.should contain("unknown subcommand 'delete'")
  end

  it "takes `ls` / `list` off a plain listing and leaves the query words" do
    words = %w[list host:a.test]
    Gori::CLI::Run.history_verb_error(words).should be_nil
    words.should eq(%w[host:a.test])
  end
end

# #1671: a body-reading `--column` on the text/json listing read the captured body while `show`
# and MCP `list_history` read the profile's sanitized copy, so `default on` leaked exactly the
# fields the profile names — and `--redact` was refused outright.
describe "gori run history — body columns under a redaction profile" do
  it "reads a body column through the configured profile, and refuses --redact only without one" do
    with_store do |store|
      before = Gori::Redact.salt
      Gori::Redact.salt = "spec-salt"
      begin
        Gori::Redact::Policy.write_project_scope(store, Gori::Redact::Policy::ProjectScope.new(default: true))
        id = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "http", host: "r.test", port: 80, method: "POST", target: "/login",
          http_version: "HTTP/1.1", head: "POST /login HTTP/1.1\r\nContent-Type: application/json\r\n\r\n".to_slice,
          body: %({"password":"hunter2"}).to_slice, source: Gori::FlowSource::Kind::Proxy))
        cols = ->(specs : Array(String)) do
          parsed = Gori::DisplayColumns.parse_specs(specs).as(Array(Gori::DisplayColumns::Spec))
          Gori::DisplayColumns::Prepared.new(parsed.map_with_index { |sp, i| sp.to_column(i) })
        end
        flags = ->(mode : Bool?) { Gori::CLI::Run::RedactFlags.new.tap(&.mode = mode) }

        body = cols.call(["PW=req:jsonpath:password"])
        m = Gori::CLI::Run.history_columns_redaction(store, body, flags.call(nil)).as(Gori::Redact::Matcher)
        body.row_values(store, id, m).first.should_not contain("hunter2")
        Gori::CLI::Run.history_columns_redaction(store, body, flags.call(true)).should be_a(Gori::Redact::Matcher)
        Gori::CLI::Run.history_columns_redaction(store, body, flags.call(false)).should be_nil

        head = cols.call(["req:header:content-type"])
        Gori::CLI::Run.history_columns_redaction(store, head, flags.call(nil)).should be_nil
        Gori::CLI::Run.history_columns_redaction(store, head, flags.call(true)).as(String).should contain("--format har")

        # A stale active profile under default-on: the plain listing fails closed onto the
        # built-in rather than aborting, and only an explicit flag is refused over it.
        Gori::Redact::Policy.write_project_scope(store, Gori::Redact::Policy::ProjectScope.new(active: "gone", default: true))
        Gori::CLI::Run.history_columns_redaction(store, body, flags.call(nil)).as(Gori::Redact::Matcher).profile.name.should eq("default")
        Gori::CLI::Run.history_columns_redaction(store, body, flags.call(true)).as(String).should contain("no redaction profile named")
      ensure
        Gori::Redact.salt = before
      end
    end
  end
end

module Gori::CLI::Run
  def self.empty_listing_notice_for_spec(io : IO) : Nil
    listing_notice(empty_listing_note(nil, nil, false), io)
  end
end

describe "gori run history listing notices" do
  it "can print the empty result even if the reader of stderr has gone away" do
    reader, writer = IO.pipe
    begin
      writer.sync = false
      writer.flush_on_newline = true
      {% if IO::FileDescriptor.has_method?(:exit_on_broken_pipe=) %}
        writer.exit_on_broken_pipe = true
      {% end %}
      Gori::CLI::Run.empty_listing_notice_for_spec(writer)
      reader.gets.should eq("no flows")
      {% if IO::FileDescriptor.has_method?(:exit_on_broken_pipe=) %}
        writer.exit_on_broken_pipe?.should be_true
        writer.exit_on_broken_pipe = false
      {% end %}
      reader.close
      Gori::CLI::Run.empty_listing_notice_for_spec(writer)
      writer.flush # The runtime flushes stderr again on exit.
    ensure
      reader.close
      writer.close
    end
  end
end
