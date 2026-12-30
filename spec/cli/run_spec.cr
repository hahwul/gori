require "../spec_helper"
require "json"

# What is LEFT of the old monolithic `gori run` spec.
#
# MOVED to spec/cli/run/<subcommand>_spec.cr, mirroring src/gori/cli/run/:
#   history · sitemap · notes · issues · links · decoder · jwt · compare · project · import
#   · rewriter (incl. the `extract` sub-CRUD)
#   plus spec/cli/run/replay_reconstruct_spec.cr — the P7 "never reject malformed input on
#   replay" invariant over Repeater::FlowRequest's HOSTILE inputs, and two seams that cut
#   ACROSS subcommands: spec/cli/run/list_leftovers_spec.cr (the discarded-verb refusal all
#   twelve list dispatchers share) and spec/cli/run/fuzz_args_spec.cr (the payload flag
#   parsers `fuzz` and `discover` share).
#
# PARTLY moved: the active-sender subcommands whose pure ARGUMENT parsing does not wait on
# the sender — spec/cli/run/probe_helpers_spec.cr covers `probe`'s flag parses and rule-id
# decoding, while its scan stays below.
#
# STILL HERE, and why:
#   • describe Gori::Repeater::FlowRequest — the WELL-FORMED reconstruct cases (absolute→
#     origin rewrite, http2 flag, truncated-capture Content-Length/chunked re-frame).
#   • describe Gori::CLI::Output — the probe group JSON/text rows. `gori run probe` is an
#     active-sender subcommand, so the SCAN's spec waits with the rest of them.
#   • describe Gori::Notes — the notes ENGINE (parse/serialize/load/title/line_count), not
#     the `gori run notes` output; spec/cli/run/notes_spec.cr covers the CLI formatting.
#   • The active-sender subcommands: repeater send (h1/WS), fuzz/mine/sequence host
#     overrides, intercept bridge state, probe categories. Their semantics are being
#     changed under separate issues, so specs written against today's behaviour would be
#     rewritten anyway — split them out with that work.
#
# Two more `gori run` specs predate the split and still sit at the top level:
# spec/cli/run/oast_stop_spec.cr and spec/cli/run/sequence_tokens_spec.cr (oast / sequence,
# also active-sender). Fold them into spec/cli/run/ when those subcommands are covered.

# Builds a minimal FlowDetail without touching the DB (the structs have public
# initializers) — enough to exercise the pure reconstruction/formatting code.
private def flow_detail(scheme : String, host : String, port : Int32, request_head : String,
                        request_body : Bytes? = nil, http_version = "HTTP/1.1",
                        target = "/", response_head : String? = nil, response_body : String? = nil,
                        request_body_truncated = false)
  row = Gori::Store::FlowRow.new(
    id: 7_i64, created_at: 0_i64, scheme: scheme, method: "GET", host: host, port: port,
    target: target, status: 200, size: 0_i64, state: Gori::Store::FlowState::Complete)
  Gori::Store::FlowDetail.new(row, http_version, request_head.to_slice, request_body,
    response_head.try(&.to_slice), response_body.try(&.to_slice),
    request_body_truncated: request_body_truncated)
end

describe Gori::Repeater::FlowRequest do
  it "rewrites an absolute-form request line to origin-form, keeping the rest exact" do
    head = "GET http://example.com/a?b=1 HTTP/1.1\r\nHost: example.com\r\nX-T: 1\r\n\r\n"
    built = Gori::Repeater::FlowRequest.build(flow_detail("http", "example.com", 80, head))
    String.new(built.bytes).should eq("GET /a?b=1 HTTP/1.1\r\nHost: example.com\r\nX-T: 1\r\n\r\n")
    built.target.should eq("http://example.com") # default port omitted
    built.http2.should be_false
  end

  it "leaves an origin-form request byte-exact and derives the https target" do
    head = "GET /x HTTP/1.1\r\nHost: api.test\r\n\r\n"
    built = Gori::Repeater::FlowRequest.build(flow_detail("https", "api.test", 443, head))
    String.new(built.bytes).should eq(head)
    built.target.should eq("https://api.test")
  end

  it "keeps a non-default port in the target" do
    built = Gori::Repeater::FlowRequest.build(flow_detail("https", "api.test", 8443, "GET / HTTP/1.1\r\n\r\n"))
    built.target.should eq("https://api.test:8443")
  end

  it "flags HTTP/2 flows" do
    built = Gori::Repeater::FlowRequest.build(flow_detail("https", "h", 443, "GET / HTTP/1.1\r\n\r\n", http_version: "HTTP/2"))
    built.http2.should be_true
  end

  it "preserves a binary body byte-for-byte (no text round-trip corruption)" do
    head = "POST /u HTTP/1.1\r\nHost: h\r\nContent-Length: 4\r\n\r\n"
    body = Bytes[0x00, 0x0A, 0xFF, 0x0D] # contains LF/CR bytes a line-splitter would mangle
    built = Gori::Repeater::FlowRequest.build(flow_detail("https", "h", 443, head, request_body: body))
    expected = head.to_slice.to_a + body.to_a
    built.bytes.to_a.should eq(expected)
  end

  it "rewrites the request line but keeps an absolute-form body exact" do
    head = "POST http://h/p HTTP/1.1\r\nHost: h\r\n\r\n"
    body = Bytes[0x0A, 0x41, 0x0A]
    built = Gori::Repeater::FlowRequest.build(flow_detail("http", "h", 80, head, request_body: body))
    String.new(built.bytes).should eq("POST /p HTTP/1.1\r\nHost: h\r\n\r\n\nA\n")
  end

  it "re-syncs Content-Length to the stored body when the capture was truncated" do
    # Head over-promises CL: 9999 but only 3 bytes survived the capture cap — replaying the
    # original CL would hang the origin. build() rewrites CL to the actual length.
    head = "POST /u HTTP/1.1\r\nHost: h\r\nContent-Length: 9999\r\nX-T: 1\r\n\r\n"
    body = Bytes[0x41, 0x42, 0x43] # "ABC"
    built = Gori::Repeater::FlowRequest.build(
      flow_detail("http", "h", 80, head, request_body: body, request_body_truncated: true))
    String.new(built.bytes).should eq("POST /u HTTP/1.1\r\nHost: h\r\nContent-Length: 3\r\nX-T: 1\r\n\r\nABC")
  end

  it "leaves Content-Length untouched when the body was NOT truncated" do
    head = "POST /u HTTP/1.1\r\nHost: h\r\nContent-Length: 3\r\n\r\n"
    body = Bytes[0x41, 0x42, 0x43]
    built = Gori::Repeater::FlowRequest.build(flow_detail("http", "h", 80, head, request_body: body))
    String.new(built.bytes).should eq("POST /u HTTP/1.1\r\nHost: h\r\nContent-Length: 3\r\n\r\nABC")
  end

  it "re-frames a truncated CHUNKED request to Content-Length so it can't hang" do
    # A chunked body cut at the cap (no terminating 0-chunk) would block the origin; replace
    # Transfer-Encoding with a Content-Length over the stored bytes so the request terminates.
    head = "POST /u HTTP/1.1\r\nHost: h\r\nTransfer-Encoding: chunked\r\n\r\n"
    body = "5\r\nhello\r\n".to_slice # 10 bytes of wire-form chunk data (cut before the 0-chunk)
    built = Gori::Repeater::FlowRequest.build(
      flow_detail("http", "h", 80, head, request_body: body, request_body_truncated: true))
    String.new(built.bytes).should eq("POST /u HTTP/1.1\r\nHost: h\r\nContent-Length: 10\r\n\r\n5\r\nhello\r\n")
  end

  it "preserves a bare-LF request-line terminator when rewriting (no mixed endings)" do
    head = "GET http://h/p HTTP/1.1\nHost: h\n\n" # LF-only, absolute-form
    built = Gori::Repeater::FlowRequest.build(flow_detail("http", "h", 80, head))
    String.new(built.bytes).should eq("GET /p HTTP/1.1\nHost: h\n\n") # stays LF — no \r introduced
  end

  it "parses targets (the inverse of build_target)" do
    Gori::Repeater::FlowRequest.parse_target("https://h").should eq({"https", "h", 443})
    Gori::Repeater::FlowRequest.parse_target("http://h:8080").should eq({"http", "h", 8080})
    Gori::Repeater::FlowRequest.parse_target("h:9000").should eq({"http", "h", 9000}) # bare → http
    Gori::Repeater::FlowRequest.parse_target("https://h:8443/p").should eq({"https", "h", 8443})
    # ws/wss carry their own defaults, and an IPv6 literal comes back BRACKET-FREE (what
    # TCPSocket dials) — which is why `authority` has to put the brackets back.
    Gori::Repeater::FlowRequest.parse_target("wss://h").should eq({"wss", "h", 443})
    Gori::Repeater::FlowRequest.parse_target("ws://h").should eq({"ws", "h", 80})
    Gori::Repeater::FlowRequest.parse_target("https://[::1]:8443").should eq({"https", "::1", 8443})
  end

  # The `Host:` header value, shared by the engine, the CLI's --target sync and the TUI editor.
  # Both surfaces used to hand-roll it, and both got it wrong — see the authority specs below.
  describe "Gori::Repeater::FlowRequest.authority" do
    auth = ->(s : String, h : String, p : Int32) { Gori::Repeater::FlowRequest.authority(s, h, p) }

    it "omits the port when it is the scheme default, ws/wss included" do
      auth.call("http", "h", 80).should eq("h")
      auth.call("https", "h", 443).should eq("h")
      auth.call("ws", "h", 80).should eq("h")
      # The CLI omitted `wss` from this test, so a wss target (parse_target → 443) produced
      # `Host: h:443` while the TUI produced `Host: h` for the same session.
      auth.call("wss", "h", 443).should eq("h")
    end

    it "keeps a non-default port, including one that is default for the other scheme" do
      auth.call("http", "h", 8080).should eq("h:8080")
      auth.call("wss", "h", 8443).should eq("h:8443")
      auth.call("http", "h", 443).should eq("h:443")
      auth.call("https", "h", 80).should eq("h:80")
    end

    it "brackets an IPv6 literal (RFC 7230 §5.4) — neither surface did" do
      # `Host: ::1:8443` is not a valid authority; a strict origin rejects it and any splitter
      # reading it back gets host "::" and garbage for the port. Verified on the wire.
      auth.call("https", "::1", 8443).should eq("[::1]:8443")
      auth.call("https", "::1", 443).should eq("[::1]")
      auth.call("wss", "fe80::1", 443).should eq("[fe80::1]")
    end

    it "does not double-bracket a host that already carries them" do
      auth.call("https", "[::1]", 8443).should eq("[::1]:8443")
    end

    it "is the authority half of build_target, so the two cannot drift" do
      {"https://h", "http://h:8080", "wss://h", "https://[::1]:8443", "wss://[::1]"}.each do |t|
        scheme, host, port = Gori::Repeater::FlowRequest.parse_target(t)
        Gori::Repeater::FlowRequest.build_target(scheme, host, port)
          .should eq("#{scheme}://#{auth.call(scheme, host, port)}")
      end
    end
  end

  it "only rewrites a well-formed absolute request line" do
    Gori::Repeater::FlowRequest.rewrite_request_line("GET http://e/a HTTP/1.1").should eq("GET /a HTTP/1.1")
    Gori::Repeater::FlowRequest.rewrite_request_line("GET /a HTTP/1.1").should be_nil # already origin-form
    Gori::Repeater::FlowRequest.rewrite_request_line("garbage").should be_nil
  end
end

describe Gori::CLI::Output do
  it "serialises a probe group to JSON with the documented fields (incl. remediation)" do
    g = Gori::Probe::Group.new("secret_in_url", "infoleak", "api.test", "Secret in URL",
      Gori::Store::Severity::High, 3, ["https://api.test/a", "https://api.test/b"], "token", 7_i64)
    parsed = JSON.parse(JSON.build { |j| Gori::Probe.group_json(j, g) })
    parsed["code"].as_s.should eq("secret_in_url")
    parsed["category"].as_s.should eq("infoleak")
    parsed["severity"].as_s.should eq("high")
    parsed["hit_count"].as_i.should eq(3)
    parsed["affected"].as_a.size.should eq(2)
    parsed["affected_count"].as_i.should eq(2)
    parsed["evidence"].as_s.should eq("token")
    parsed["sample_flow_id"].as_i.should eq(7)
    parsed["remediation"].as_s.should_not be_empty
  end

  it "renders probe text with the severity tag, ×hit_count, and a representative affected URL" do
    g = Gori::Probe::Group.new("missing_csp", "headers", "api.test", "Missing CSP",
      Gori::Store::Severity::Medium, 4,
      ["https://api.test/a", "https://api.test/b", "https://api.test/c"], nil, nil)
    txt = Gori::CLI::Output.probe_group_text(g)
    txt.should contain("[medium]")
    txt.should contain("missing_csp")
    txt.should contain("×4")
    txt.should contain("https://api.test/a")
    txt.should contain("(+2 more)") # 3 affected − 1 shown
  end

  # Fields gori writes from its own enums, read back from a project file anybody can author.
  it "badges the control bytes of a stored probe code and category" do
    osc = "x\e]0;PWNED\a"
    g = Gori::Probe::Group.new(osc, "headers", "h.test", "t", Gori::Store::Severity::Low, 1, ["https://h.test/"], nil, nil)
    Gori::CLI::Output.probe_group_text(g).should_not contain('\e')
    issue = Gori::Store::ProbeIssue.new(1_i64, osc, osc, "h.test", "t", Gori::Store::Severity::Low,
      Gori::Store::Status::Open, 1_i64, ["https://h.test/"], nil, nil, 0_i64, 0_i64)
    Gori::CLI::Output.probe_issue_text(issue).should_not contain('\e')
    Gori::CLI::Output.probe_issue_detail_text(issue).should_not contain('\e')
  end
end

def notes_spec_entries(texts : Array(String)) : Array(Gori::Notes::NoteEntry)
  texts.map_with_index { |t, i| Gori::Notes::NoteEntry.new((i + 1).to_i64, t) }
end

def notes_spec_doc(cur : Int32, texts : Array(String), next_id : Int64 = 0_i64) : Gori::Notes::Doc
  entries = notes_spec_entries(texts)
  nid = next_id > 0 ? next_id : (entries.size + 1).to_i64
  Gori::Notes::Doc.new(cur, entries, nid)
end

describe Gori::Notes do
  # Doc is a record (struct) → value equality, so whole-Doc comparison avoids
  # unwrapping the nilable parse result (and keeps the spec ameba-clean).
  it "parses a well-formed document set" do
    Gori::Notes.parse(%({"cur":1,"notes":["a","b"]})).should eq(notes_spec_doc(1, ["a", "b"]))
  end

  it "defaults cur to 0 and coerces non-string note entries to empty strings" do
    Gori::Notes.parse(%({"notes":[1,"x",null]})).should eq(notes_spec_doc(0, ["", "x", ""]))
  end

  it "treats an empty notes array as a (non-nil) empty set" do
    Gori::Notes.parse(%({"cur":0,"notes":[]})).should eq(Gori::Notes::Doc.new(0, [] of Gori::Notes::NoteEntry, 1_i64))
  end

  it "exposes size/empty? on a Doc" do
    notes_spec_doc(0, ["a", "b"]).size.should eq(2)
    notes_spec_doc(0, ["a", "b"]).empty?.should be_false
    Gori::Notes::Doc.new(0, [] of Gori::Notes::NoteEntry, 1_i64).empty?.should be_true
  end

  it "returns nil for malformed JSON or a missing notes key (so callers fall back)" do
    Gori::Notes.parse("not json {{{").should be_nil
    Gori::Notes.parse(%({"cur":0})).should be_nil
  end

  it "round-trips through serialize/parse" do
    entries = notes_spec_entries(["alpha", "beta\ngamma", ""])
    raw = Gori::Notes.serialize(2, entries, 4_i64)
    Gori::Notes.parse(raw).should eq(Gori::Notes::Doc.new(2, entries, 4_i64))
  end

  it "loads the JSON set, the legacy single note, and prefers the JSON set over legacy" do
    with_store do |store|
      Gori::Notes.load(store).empty?.should be_true # nothing stored yet

      store.set_setting("notes", "legacy body")
      legacy = Gori::Notes.load(store)
      legacy.texts.should eq(["legacy body"]) # migrated single note

      store.set_setting("notes.docs", %({"cur":0,"notes":["fresh"]}))
      Gori::Notes.load(store).texts.should eq(["fresh"]) # JSON set wins
    end
  end

  it "falls back through malformed JSON to the legacy key, then to empty" do
    with_store do |store|
      store.set_setting("notes.docs", "not json {{{")
      Gori::Notes.load(store).empty?.should be_true # malformed + no legacy → empty

      store.set_setting("notes", "kept")
      Gori::Notes.load(store).texts.should eq(["kept"]) # malformed docs → legacy
    end
  end

  it "derives a title from the first non-blank line (trimmed, CRLF-tolerant); nil when blank" do
    Gori::Notes.title("  hello world  ").should eq("hello world")
    Gori::Notes.title("\n\n  second\nthird").should eq("second") # leading blank lines skipped
    Gori::Notes.title("done\r\nmore").should eq("done")          # trailing CR trimmed
    Gori::Notes.title("").should be_nil
    Gori::Notes.title("   \n\t ").should be_nil # all whitespace
  end

  it "counts editor lines (an empty note is one line)" do
    Gori::Notes.line_count("").should eq(1)
    Gori::Notes.line_count("a\nb").should eq(2)
    Gori::Notes.line_count("a\n").should eq(2) # trailing newline → a second (empty) line
  end
end

describe "gori run probe --active" do
  it "includes Category::ACTIVE in PROBE_CATEGORIES" do
    Gori::CLI::Run::PROBE_CATEGORIES.should contain(Gori::Probe::Category::ACTIVE)
  end
end

# The guard behind `unknown subcommand` on the verb-dispatching subcommands. `issues`/`links`
# used to end their `case` with `else <the read command>`, so an unrecognized verb silently
# LISTED and exited 0: `gori run issues remove 1` deleted nothing and reported success. The
# dispatch itself calls `abort`, so the classification is spec'd here and the messages are
# covered by the subcommand help.
module Gori::CLI::Run
  def self.verb_token_for_spec(sub : String?) : Bool
    verb_token?(sub)
  end
end

describe "Gori::CLI::Run.verb_token?" do
  it "is true for a bare word — a verb the case must recognize or reject" do
    Gori::CLI::Run.verb_token_for_spec("remove").should be_true
    Gori::CLI::Run.verb_token_for_spec("delet").should be_true # a typo is still a verb token
    Gori::CLI::Run.verb_token_for_spec("severity:high").should be_true
  end

  it "is false for a flag, which means the default read command" do
    # `gori run issues --project x` and `gori run links --owner note --id 2` still list.
    Gori::CLI::Run.verb_token_for_spec("--project").should be_false
    Gori::CLI::Run.verb_token_for_spec("-h").should be_false
    Gori::CLI::Run.verb_token_for_spec("--format=json").should be_false
  end

  it "is false when there is no first token at all" do
    Gori::CLI::Run.verb_token_for_spec(nil).should be_false
    Gori::CLI::Run.verb_token_for_spec("").should be_false
  end
end

# #410: `gori run fuzz` dropped every errored send from all output formats (the CLI showed only
# matches), so a headless run that 100%-failed looked identical to one that cleanly matched
# nothing. `emit_fuzz_result` now emits an errored row too — proven here via a whitebox wrapper.
module Gori::CLI::Run
  def self.emit_fuzz_result_for_spec(r : Gori::Fuzz::Result,
                                     stream : Gori::CLI::Output::FuzzArrayStream) : Bool
    emit_fuzz_result(r, :json, stream)
  end
end

private def fuzz_result(matched : Bool, error : String?) : Gori::Fuzz::Result
  Gori::Fuzz::Result.new(index: 0_i64, payloads: ["p"], position: 0, status: (matched ? 200 : nil),
    length: 0_i64, words: 0, lines: 0, duration_us: 1_i64, error: error, matched: matched,
    incomplete: false, extracted: nil)
end

describe "gori run fuzz — errored result visibility (#410)" do
  it "emits an errored send, not just a matched one" do
    io = IO::Memory.new
    stream = Gori::CLI::Output::FuzzArrayStream.new(io)
    # A send failure (scope-blocked / target down): matched? false, error set.
    Gori::CLI::Run.emit_fuzz_result_for_spec(fuzz_result(false, "connect failed"), stream).should be_true
    # A plain non-match with no error is still dropped (unchanged).
    Gori::CLI::Run.emit_fuzz_result_for_spec(fuzz_result(false, nil), stream).should be_false
    # A match is emitted as before.
    Gori::CLI::Run.emit_fuzz_result_for_spec(fuzz_result(true, nil), stream).should be_true
    stream.close
    rows = JSON.parse(io.to_s).as_a
    rows.size.should eq(2) # the errored row + the match; the bare no-match was not emitted
    rows.any? { |row| row["error"]?.try(&.as_s?) == "connect failed" }.should be_true
  end

  # B1/B2: the retention gate must also keep a row whose only distinction is that its response
  # was TRUNCATED (incomplete) or that `--retries` RE-SENT it — each a fact the run observed
  # that a matched-only gate would drop, leaving the surface reading a clean short body / a
  # single clean send. Both were added to the `emit_fuzz_result` predicate alongside `retried?`.
  it "keeps an unmatched row that was re-sent by --retries, or whose response was incomplete" do
    io = IO::Memory.new
    stream = Gori::CLI::Output::FuzzArrayStream.new(io)
    resent = Gori::Fuzz::Result.new(index: 0_i64, payloads: ["p"], position: 0, status: 200,
      length: 0_i64, words: 0, lines: 0, duration_us: 1_i64, error: nil, matched: false,
      incomplete: false, extracted: nil, resent_count: 2)
    incomplete = Gori::Fuzz::Result.new(index: 1_i64, payloads: ["p"], position: 0, status: 200,
      length: 2_i64, words: 0, lines: 0, duration_us: 1_i64, error: nil, matched: false,
      incomplete: true, extracted: nil)
    Gori::CLI::Run.emit_fuzz_result_for_spec(resent, stream).should be_true
    Gori::CLI::Run.emit_fuzz_result_for_spec(incomplete, stream).should be_true
    stream.close
    JSON.parse(io.to_s).as_a.size.should eq(2)
  end
end

# `gori run repeater send`'s session-replay resolution used to live in a private CLI helper
# (`build_repeater_send`). Since #356 the RESOLUTION is `Repeater::Plan.build`, asserted once
# for all three surfaces in spec/repeater/plan_spec.cr — but the row → options MAPPING is
# still CLI glue, and a spec that hand-builds its own `PlanOptions` never executes it. These
# call the real `session_plan_options`, so dropping any field from it fails here.
module Gori::CLI::Run
  def self.session_plan_options_for_spec(rec : Gori::Store::RepeaterRecord, insecure : Bool = false)
    session_plan_options(rec, insecure, nil)
  end
end

# #406: `gori run repeater send/<flow-id>/minimize` ran only the Layer-2 (Sandbox/exclude)
# gate, so a configured project scope was silently inert and there was no --allow-unscoped
# waiver — unlike fuzz/mine/sequence/discover and MCP. `repeater_scope_verdict` is the Layer-1
# decision `abort_if_out_of_scope!` acts on; a Gate::Configured outbound must refuse an
# out-of-scope origin and a waived one must not.
module Gori::CLI::Run
  def self.repeater_out_of_scope_for_spec(ob : Gori::Outbound, plan : Gori::Repeater::Plan) : Bool
    repeater_scope_verdict(ob, plan).blocked?
  end
end

describe "gori run repeater — Layer-1 scope gate (#406)" do
  it "refuses an out-of-scope origin under a configured scope, and honours --allow-unscoped" do
    path = File.tempname("gori-repscope", ".db")
    store = Gori::Store.open(path)
    begin
      scope = Gori::Scope.load(store)
      scope.add("include", "host", "in.test") # 127.0.0.1 is NOT in scope
      plan = Gori::Repeater::Plan.build(
        Gori::Repeater::PlanOptions.new(["GET /x HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n".to_slice],
          target: "http://127.0.0.1:9/x"), Gori::Outbound.cli(scope, false))
      # Layer 1 (Gate::Configured) refuses it...
      Gori::CLI::Run.repeater_out_of_scope_for_spec(Gori::Outbound.cli(scope, false), plan).should be_true
      # ...and --allow-unscoped (the operator waiver) lets it through.
      Gori::CLI::Run.repeater_out_of_scope_for_spec(Gori::Outbound.cli(scope, true), plan).should be_false
      # An in-scope origin is never refused.
      in_plan = Gori::Repeater::Plan.build(
        Gori::Repeater::PlanOptions.new(["GET /x HTTP/1.1\r\nHost: in.test\r\n\r\n".to_slice],
          target: "http://in.test/x"), Gori::Outbound.cli(scope, false))
      Gori::CLI::Run.repeater_out_of_scope_for_spec(Gori::Outbound.cli(scope, false), in_plan).should be_false
    ensure
      store.close
      File.delete?(path); File.delete?("#{path}-wal"); File.delete?("#{path}-shm")
    end
  end

  it "judges a $BIND path where it resolves, not as authored" do
    with_env_syntax(Gori::Env::Syntax::Namespaced) do
      with_store_env do |store|
        Gori::Env.layer = SpecBindingLayer.new(["PATH"], {"PATH" => "admin"})
        scope = Gori::Scope.load(store)
        scope.add("include", "string", "/$BIND.PATH") # matches the draft, not the wire
        plan = Gori::Repeater::Plan.build(
          Gori::Repeater::PlanOptions.new(["GET /$BIND.PATH HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n".to_slice],
            target: "http://127.0.0.1:9/", expand_request: false), Gori::Outbound.cli(scope, false))
        Gori::CLI::Run.repeater_out_of_scope_for_spec(Gori::Outbound.cli(scope, false), plan).should be_true
      end
    end
  end
end

describe "gori run repeater race/timing — Layer-1 scope gate over every member" do
  it "refuses a group whose later member is out of scope" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      scope.add("include", "string", "in.test/api/")
      wires = ["GET /api/ok HTTP/1.1\r\nHost: in.test\r\n\r\n", "GET /internal HTTP/1.1\r\nHost: in.test\r\n\r\n"]
      plan = Gori::Repeater::Plan.build(
        Gori::Repeater::PlanOptions.new(wires.map(&.to_slice), target: "http://in.test/"),
        Gori::Outbound.cli(scope, false))
      Gori::CLI::Run.repeater_out_of_scope_for_spec(Gori::Outbound.cli(scope, false), plan).should be_true
      Gori::CLI::Run.repeater_out_of_scope_for_spec(Gori::Outbound.cli(scope, true), plan).should be_false
    end
  end
end

describe "gori run repeater send (session row → PlanOptions mapping)" do
  it "maps the session's target, http2, SNI and auto-CL toggle onto the plan" do
    rec = Gori::Store::RepeaterRecord.new(1_i64, "https://h.test:8443",
      "POST /x HTTP/1.1\r\nHost: api.test\r\nContent-Length: 999\r\n\r\nhello".to_slice,
      true, true, nil, 0, sni: "front.test") # http2=true, auto_content_length=true
    plan = Gori::Repeater::Plan.build(
      Gori::CLI::Run.session_plan_options_for_spec(rec), ungated_outbound)
    String.new(plan.bytes).should eq("POST /x HTTP/1.1\r\nHost: api.test\r\nContent-Length: 5\r\n\r\nhello")
    plan.scheme.should eq("https")
    plan.host.should eq("h.test")
    plan.port.should eq(8443)
    plan.http2?.should be_true
    plan.sni.should eq("front.test")
  end

  # The mapping a `Plan`-only spec cannot catch: if `auto_content_length:` stopped reading the
  # row, `repeater create --no-auto-cl` would have its deliberately-wrong CL overwritten on
  # every replay — the "fix #15" guarantee, silently gone.
  it "carries auto_content_length=OFF from the row, preserving a hand-set Content-Length" do
    rec = Gori::Store::RepeaterRecord.new(1_i64, "https://api.test",
      "POST /x HTTP/1.1\r\nHost: api.test\r\nContent-Length: 999\r\n\r\nhello".to_slice,
      false, false, nil, 0) # http2=false, auto_content_length=false
    plan = Gori::Repeater::Plan.build(
      Gori::CLI::Run.session_plan_options_for_spec(rec), ungated_outbound)
    String.new(plan.bytes).should eq("POST /x HTTP/1.1\r\nHost: api.test\r\nContent-Length: 999\r\n\r\nhello")
    plan.http2?.should be_false
  end

  it "maps -k/--insecure-upstream onto the plan's verify flag" do
    rec = Gori::Store::RepeaterRecord.new(1_i64, "https://api.test",
      "GET / HTTP/1.1\r\nHost: api.test\r\n\r\n".to_slice, false, true, nil, 0)
    Gori::CLI::Run.session_plan_options_for_spec(rec, insecure: false).verify?.should be_true
    Gori::CLI::Run.session_plan_options_for_spec(rec, insecure: true).verify?.should be_false
  end
end

# cli_host_overrides is private CLI glue (R2-1 parity for the fuzz/mine/sequence senders);
# reopen the module for a bare-call wrapper (same whitebox trick as the others above).
module Gori::CLI::Run
  def self.cli_host_overrides_for_spec(pn : String?, db : String?, fid : Int64?) : Gori::HostOverrides?
    cli_host_overrides(pn, db, fid)
  end
end

describe "gori run fuzz/mine/sequence — project host overrides (R2-1)" do
  it "loads a project's host overrides when --db/--project/flow-id is in play, nil otherwise" do
    path = File.tempname("gori-cliov", ".db")
    store = Gori::Store.open(path)
    closed = false
    begin
      Gori::HostOverrides.load(store).add("api.invalid", "127.0.0.1")
      store.close; closed = true # Store#close is NOT idempotent (a 2nd @done.receive blocks forever)
      ov = Gori::CLI::Run.cli_host_overrides_for_spec(nil, path, nil)
      ov.should_not be_nil
      ov.not_nil!.connect_address("api.invalid").should eq("127.0.0.1")
      # --request/stdin with no project in play → nil (global Settings overrides still apply)
      Gori::CLI::Run.cli_host_overrides_for_spec(nil, nil, nil).should be_nil
    ensure
      store.close unless closed
      File.delete?(path); File.delete?("#{path}-wal"); File.delete?("#{path}-shm")
    end
  end

  # #1669: `GORI_PROJECT` names the project as surely as `--project` does, so a --request/stdin
  # run under it loads that project instead of going out project-less.
  it "treats an explicit GORI_PROJECT as a project in play" do
    registry = Gori::ProjectRegistry.new(Gori::Paths.projects_dir)
    project = registry.create("ov-env-1669")
    store = Gori::Store.open(project.db_path)
    Gori::HostOverrides.load(store).add("env.invalid", "127.0.0.2")
    store.close
    saved = ENV["GORI_PROJECT"]?
    begin
      ENV["GORI_PROJECT"] = "ov-env-1669"
      ov = Gori::CLI::Run.cli_host_overrides_for_spec(nil, nil, nil)
      ov.should_not be_nil
      ov.not_nil!.connect_address("env.invalid").should eq("127.0.0.2")
    ensure
      saved ? (ENV["GORI_PROJECT"] = saved) : ENV.delete("GORI_PROJECT")
      registry.delete(project) rescue nil
    end
  end
end

# `ws_out_messages` is private CLI glue (mirrors MCP send_websocket's default-messages
# fallback) — reopen the module for a bare-call wrapper.
module Gori::CLI::Run
  def self.ws_out_messages_for_spec(store : Gori::Store, id : Int64, override : Array(String),
                                    verbatim : Bool = false) : Array(Gori::Repeater::WsEngine::OutMsg)
    ws_out_messages(store, id, override.map { |t| Gori::Store::WsOutMessage.text(t) }, verbatim)
  end

  # `--message-frame` overrides carry a shape, so they cannot go through the String wrapper.
  def self.ws_out_messages_shaped_for_spec(store : Gori::Store, id : Int64,
                                           override : Array(Gori::Store::WsOutMessage),
                                           verbatim : Bool = false) : Array(Gori::Repeater::WsEngine::OutMsg)
    ws_out_messages(store, id, override, verbatim)
  end

  def self.parse_message_frame_for_spec(spec : String) : Gori::Store::WsOutMessage
    parse_message_frame(spec)
  end
end

# `Settings` env vars are a process-wide singleton — set, yield, always restore. `env_prefix`
# is pinned too: another spec file sets it and does not restore it.
private def with_ws_env_vars(pairs : Array({String, String}), &)
  saved_global = Gori::Settings.env_vars
  saved_project = Gori::Settings.project_env_vars
  saved_prefix = Gori::Settings.env_prefix
  Gori::Settings.env_vars = pairs
  Gori::Settings.project_env_vars = [] of {String, String}
  Gori::Settings.env_prefix = "$"
  yield
ensure
  Gori::Settings.env_vars = saved_global || [] of {String, String}
  Gori::Settings.project_env_vars = saved_project || [] of {String, String}
  Gori::Settings.env_prefix = saved_prefix || "$"
end

describe "gori run repeater send (WebSocket)" do
  it "uses --message overrides as text frames when given" do
    with_store do |store|
      msgs = Gori::CLI::Run.ws_out_messages_for_spec(store, 1_i64, ["ping", "pong"])
      msgs.map(&.opcode).should eq([1, 1])
      msgs.map { |m| String.new(m.payload) }.should eq(["ping", "pong"])
    end
  end

  it "falls back to the repeater's stored OUT messages when no override is given" do
    with_store do |store|
      id = store.insert_repeater("ws://x.test", "GET /ws HTTP/1.1\r\n\r\n".to_slice, false, true, nil, 0)
      store.update_repeater_ws_messages(id, [Gori::Store::WsOutMessage.text("hello")])
      msgs = Gori::CLI::Run.ws_out_messages_for_spec(store, id, [] of String)
      msgs.size.should eq(1)
      String.new(msgs[0].payload).should eq("hello")
    end
  end

  it "round-trips a BINARY message and an invalid-UTF-8 TEXT one, byte for byte" do
    # The session store took `Array(String)` and wrote a hardcoded opcode 1, so a captured
    # binary out-frame could not be persisted at all, and `String#scrub` on the text path
    # turned `696e76616c6964fffe` (9 bytes) into `…efbfbdefbfbd` (13) — the §8.1/§5.6
    # validation payload rewritten and then SENT, with no warning on any surface.
    bad = Bytes[0x69, 0x6e, 0x76, 0x61, 0x6c, 0x69, 0x64, 0xff, 0xfe] # "invalid" + ff fe
    bin = Bytes[0x00, 0xff, 0x00, 0xff]
    with_store do |store|
      id = store.insert_repeater("ws://x.test", "GET /ws HTTP/1.1\r\n\r\n".to_slice, false, true, nil, 0)
      store.update_repeater_ws_messages(id, [
        Gori::Store::WsOutMessage.new(1, bad),
        Gori::Store::WsOutMessage.new(2, bin),
      ])
      stored = store.ws_messages_for_repeater(id)
      stored.map(&.opcode).should eq([1, 2])
      stored.map(&.payload).should eq([bad, bin])

      msgs = Gori::CLI::Run.ws_out_messages_for_spec(store, id, [] of String)
      msgs.map(&.opcode).should eq([1, 2])
      msgs.map(&.payload).should eq([bad, bin]) # what goes on the wire
    end
  end

  it "leaves $VAR literal under --verbatim, as the flag's own help text promises" do
    # `verbatim` was threaded into the handshake's PlanOptions but was not a parameter of
    # `cmd_repeater_send_ws`, so a WS message was expanded anyway — and `Env.expand` has no
    # escape form, making a literal `$TOKEN` (the payload you send at a server-side template
    # or shell sink) unsendable whenever a var of that name exists.
    with_ws_env_vars([{"TOKEN", "SECRETVAL"}]) do
      with_store do |store|
        id = store.insert_repeater("ws://x.test", "GET /ws HTTP/1.1\r\n\r\n".to_slice, false, true, nil, 0)
        store.update_repeater_ws_messages(id, [Gori::Store::WsOutMessage.text("hello $TOKEN")])

        expanded = Gori::CLI::Run.ws_out_messages_for_spec(store, id, [] of String)
        String.new(expanded[0].payload).should eq("hello SECRETVAL")
        verbatim = Gori::CLI::Run.ws_out_messages_for_spec(store, id, [] of String, verbatim: true)
        String.new(verbatim[0].payload).should eq("hello $TOKEN")

        over = Gori::CLI::Run.ws_out_messages_for_spec(store, 1_i64, ["x $TOKEN"], verbatim: true)
        String.new(over[0].payload).should eq("x $TOKEN")
      end
    end
  end
end

# `apply_repeater_metadata` is private CLI glue (the optional post-insert labels `insert_repeater`
# does not take) — reopen the module for a bare-call wrapper, like the shims above.
#
# Deliberately NOT annotated `: Bool`: the shim has to keep compiling against the pre-fix `: Nil`
# body so the examples below fail on their assertions rather than on a type error.
module Gori::CLI::Run
  def self.apply_repeater_metadata_for_spec(store : Gori::Store, id : Int64,
                                            name : String?, tags : String?)
    apply_repeater_metadata(store, id, name, tags)
  end

  def self.persist_repeater_response_for_spec(id : Int64, head : Bytes, body : Bytes?, error : String?,
                                              duration_us : Int64, project : Gori::Project,
                                              request_sha256 : String?) : String?
    persist_repeater_response(id, head, body, error, duration_us, project, request_sha256)
  end
end

# `persist_repeater_response` goes through `open_store`, which installs the project's env layer
# and settings into process globals exactly as a real `gori run` would. Put them back.
private def with_cli_env_restored(&)
  prev_env = Gori::Settings.project_env_vars
  prev_layer = Gori::Env.layer
  begin
    yield
  ensure
    Gori::Env.layer = prev_layer
    Gori::Settings.project_env_vars = prev_env
    Gori::Env.bump_highlight_rev
  end
end

private def with_project_db(&)
  path = File.tempname("gori-post-send", ".db")
  begin
    yield path
  ensure
    File.delete?(path)
    File.delete?("#{path}-wal")
    File.delete?("#{path}-shm")
    File.delete?("#{path}.open.lock")
  end
end

describe "gori run repeater post-send persistence" do
  # …and the sentence carries the reason `open_store`'s own abort would have given, not the
  # generic "busy or unwritable" every open failure used to collapse into: a non-database file
  # is not busy, and "retry" is the wrong advice for it (and for a read-only file or directory,
  # which reach here the same way).
  it "turns an unopenable project into a failed write result that says what was wrong" do
    path = File.tempname("gori-post-send-invalid", ".db")
    File.write(path, "not a sqlite database")
    begin
      why = Gori::CLI::Run.persist_repeater_response_for_spec(
        1_i64, Bytes.empty, nil, nil, 0_i64, Gori::Project.new("broken", path), nil).not_nil!
      why.should start_with("response was NOT saved: gori run: cannot open database #{path}")
      why.should_not contain("busy")
    ensure
      File.delete?(path)
    end
  end

  it "composes the open-failure sentence from SQLite's words plus the hint" do
    project = Gori::Project.new("p", "/tmp/p/gori.db")
    locked = Gori::CLI::Run.open_failure_message(Exception.new("database is locked"), project)
    locked.should start_with("gori run: cannot open database /tmp/p/gori.db: database is locked")
    locked.should contain("read it with a read-only subcommand")
    Gori::CLI::Run.open_failure_message(Exception.new(nil), project)
      .should eq("gori run: cannot open database /tmp/p/gori.db: not a valid SQLite database (or unreadable)")
  end
end

# `open_store` hydrates the process (env layer, settings, schemas, slots) AFTER `Store.open`
# returned. A raise in that stretch used to propagate with the Store still alive — open-lock
# flock held, writer fiber parked — which only looked harmless because every caller then
# exited; the post-send writes call it with `abort_on_failure: false` and carry on. Every
# hydration step rescues its own malformed input today, so there is no input that makes this
# stretch raise on demand; the shape is pinned instead: the hydration is one call, and the
# rescue around it closes the store before re-raising.
describe "gori run — a store that could not finish opening is closed" do
  it "closes the Store when hydration raises, before the open-failure rescue sees it" do
    src = File.read(File.join(__DIR__, "..", "..", "src", "gori", "cli", "run.cr"))
    open_store = src[/private def self\.open_store\(.*?\n      end\n/m].not_nil!
    hydrate = open_store.index("hydrate_cli_store(store, project, busy_ms)").not_nil!
    close = open_store.index("store.close").not_nil!
    outer = open_store.index("rescue ex : DB::Error | SQLite3::Exception").not_nil!
    hydrate.should be < close
    close.should be < outer
    # Nothing between `Store.open` and the hydration call: a step that lands there is a step
    # the close does not cover.
    open_store[/Store\.open\(.*?\n        begin\n          hydrate_cli_store/m].should_not be_nil
  end
end

it "answers nil once the row holds the response" do
  with_cli_env_restored do
    with_project_db do |path|
      store = Gori::Store.open(path)
      id = store.insert_repeater("https://a.test", "GET / HTTP/1.1\r\n\r\n".to_slice, false, true, nil, 0)
      store.close
      Gori::CLI::Run.persist_repeater_response_for_spec(
        id, "HTTP/1.1 200 OK\r\n\r\n".to_slice, nil, nil, 5_i64, Gori::Project.new("p", path), nil).should be_nil
      reopened = Gori::Store.open(path)
      begin
        String.new(reopened.repeaters.find!(&.id.==(id)).response_head.not_nil!).should start_with("HTTP/1.1 200")
      ensure
        reopened.close
      end
    end
  end
end

describe "gori run repeater post-send persistence — the window between send and write" do
  # The window: `send` read the row and closed the store, dialled for seconds, and reopens to
  # write. A peer removed the row meanwhile. The UPDATE matches nothing and used to commit,
  # answer true, print nothing and exit 0 — the operator believed the response was on a tab
  # that no longer existed. The sentence has to name THAT, not the project's busy-ness.
  it "names the session as gone when it was deleted during the send, not the project as busy" do
    with_cli_env_restored do
      with_project_db do |path|
        store = Gori::Store.open(path)
        id = store.insert_repeater("https://a.test", "GET / HTTP/1.1\r\n\r\n".to_slice, false, true, nil, 0)
        store.delete_repeater(id).should be_true
        store.close
        why = Gori::CLI::Run.persist_repeater_response_for_spec(
          id, "HTTP/1.1 200 OK\r\n\r\n".to_slice, nil, nil, 5_i64, Gori::Project.new("p", path), nil).not_nil!
        why.should contain("session ##{id} no longer exists")
        why.should_not contain("busy")
      end
    end
  end
end

# #210: both writes it makes are now `exec_task_ok`, and it threw the answer away — so
# `cmd_repeater_create` printed "Repeater session #N created successfully." over a rolled-back
# batch (a busy store, or a TUI capturing into the same project), naming a session that carries
# neither the name nor the tags the operator passed. It now answers whether every write it made
# COMMITTED and the caller `abort`s on false.
#
# The DECISION is what is pinned here. `abort` calls `exit`, so neither the abort message nor
# `cmd_repeater_create`'s second new guard (the `update_repeater_ws_messages` on a `--flow`-seeded
# WebSocket session) is reachable in-process — the same limit every other `gori run` spec in this
# tree works under, and the reason the decision is a function of its own.
describe "gori run repeater create — did the name/tags write commit? (#210)" do
  it "answers true for the writes it made, and false once the store cannot be written" do
    with_store do |store|
      id = store.insert_repeater("https://a.test", "GET / HTTP/1.1\r\n\r\n".to_slice, false, true, nil, 0)
      Gori::CLI::Run.apply_repeater_metadata_for_spec(store, id, "login", "auth idor").should be_true
      store.repeaters.first.name.should eq("login")
      store.repeaters.first.tags.should eq("auth idor")

      store.close # every write from here answers false
      Gori::CLI::Run.apply_repeater_metadata_for_spec(store, id, "login", "auth idor").should be_false
    end
  end

  it "answers false when EITHER half alone was asked for and failed" do
    # Both flags are optional and independent, so a run that passed only `--tags` has to refuse
    # too — an `ok` that only ever watched the name would report that one as a success.
    with_store do |store|
      id = store.insert_repeater("https://a.test", "GET / HTTP/1.1\r\n\r\n".to_slice, false, true, nil, 0)
      store.close
      Gori::CLI::Run.apply_repeater_metadata_for_spec(store, id, "login", nil).should be_false
      Gori::CLI::Run.apply_repeater_metadata_for_spec(store, id, nil, "auth").should be_false
    end
  end

  it "answers true when it was asked for nothing, even on a dead store" do
    # The overwhelmingly common `gori run repeater create` passes neither flag. Answering false
    # for a function that attempted no write would abort every one of those runs.
    with_store do |store|
      id = store.insert_repeater("https://a.test", "GET / HTTP/1.1\r\n\r\n".to_slice, false, true, nil, 0)
      store.close
      Gori::CLI::Run.apply_repeater_metadata_for_spec(store, id, nil, nil).should be_true
    end
  end
end

# #538 — `CLI::Run.open_store` is the second caller of Settings.load_project_network. Every
# `gori run` subcommand except `capture` reads its project through here, and none of them
# LISTENS (capture opens its project through Session.open instead), so the loader is called
# with bind: false: the pinned upstream/auth / timeouts / capture cap apply, the bind pair does not.
module Gori::CLI::Run
  def self.open_store_for_spec(project : Project) : Store
    open_store(project)
  end
end

describe "Gori::CLI::Run.open_store per-project network overrides" do
  it "installs the outbound + capture pins and leaves the bind pair alone" do
    path = File.tempname("gori-clirun-net", ".db")
    seed = Gori::Store.open(path)
    seed.set_setting(Gori::Settings::PROJECT_BIND_HOST_KEY, "0.0.0.0")
    seed.set_setting(Gori::Settings::PROJECT_BIND_PORT_KEY, "9100")
    seed.set_setting(Gori::Settings::PROJECT_UPSTREAM_KEY, "jump:8888")
    seed.set_setting(Gori::Settings::PROJECT_UPSTREAM_DESTINATION_KEY, "*.example.com")
    seed.set_setting(Gori::Settings::PROJECT_UPSTREAM_AUTH_KEY,
      Gori::Settings::ProjectProxyAuth.new("basic", "runner", "secret").to_json)
    seed.set_setting(Gori::Settings::PROJECT_CONNECT_TIMEOUT_KEY, "7")
    seed.set_setting(Gori::Settings::PROJECT_IO_TIMEOUT_KEY, "9")
    seed.set_setting(Gori::Settings::PROJECT_CAPTURE_MAX_KEY, "16")
    seed.close

    store = Gori::CLI::Run.open_store_for_spec(Gori::Project.new("net", path))
    begin
      # The dial decision the fuzzer/miner/repeater actually consult.
      route = Gori::Settings.upstream_route("example.com")
      route.direct?.should be_true
      route = Gori::Settings.upstream_route("api.example.com")
      {route.kind, route.host, route.port}.should eq({"http", "jump", 8888})
      {route.username, route.password}.should eq({"runner", "secret"})
      Gori::Settings.effective_connect_timeout_secs.should eq(7)
      Gori::Settings.effective_io_timeout_secs.should eq(9)
      Gori::Settings.effective_capture_max_mib.should eq(16)
      # Not one command routed through open_store binds a socket, so the pinned listen
      # address must NOT be installed — widening it here would be a behaviour change.
      Gori::Settings.project_bind_host.should be_nil
      Gori::Settings.project_bind_port.should be_nil
    ensure
      store.close
      Gori::Settings.project_upstream_proxy = nil
      Gori::Settings.project_upstream_destination = nil
      Gori::Settings.project_upstream_auth = nil
      Gori::Settings.project_upstream_auth_error = nil
      Gori::Settings.project_connect_timeout_secs = nil
      Gori::Settings.project_io_timeout_secs = nil
      Gori::Settings.project_capture_max_mib = nil
      File.delete?(path)
      File.delete?("#{path}-wal")
      File.delete?("#{path}-shm")
    end
  end

  it "falls back to the globals for a project with no pins" do
    path = File.tempname("gori-clirun-nonet", ".db")
    Gori::Store.open(path).close
    store = Gori::CLI::Run.open_store_for_spec(Gori::Project.new("plain", path))
    begin
      Gori::Settings.project_upstream_proxy.should be_nil
      Gori::Settings.project_upstream_destination.should be_nil
      Gori::Settings.effective_capture_max_mib.should eq(Gori::Settings.capture_max_mib)
      Gori::Settings.effective_connect_timeout_secs.should eq(Gori::Settings.connect_timeout_secs)
    ensure
      store.close
      File.delete?(path)
      File.delete?("#{path}-wal")
      File.delete?("#{path}-shm")
    end
  end
end

# ── headless session bindings (F5, revised round 7) ───────────────────────────────────
#
# A binding lives in the memory of the gori that observed it and is never persisted, and only
# `Repeater::Sender` / the proxy write the table. `gori run` is one-shot per process, so a
# `$SESSION` in a headless template could never acquire a value — and gori used to REFUSE
# every such send, with a pre-flight abort and a prescription naming `--bind-from`.
#
# That refusal is GONE. These three specs are inverted deliberately: the owner's policy is
# that `$NAME` with a value follows the value and `$NAME` without one is a literal string on
# the wire, never a refusal. The refusal's collateral was the reason — the token grammar is
# byte-identical to GraphQL's `$id`, Mongo's `$ne` and JSON Schema's `$ref`, so one extract
# rule named `id` made every captured GraphQL body in the project unsendable.
#
# `--bind-from` still exists and is still the way to give the name a value; it is simply no
# longer the difference between a run and an abort.
# A minimal `Env::Layer` for the two policy halves: `declared` names an extract rule holds,
# `values` the subset that has actually bound.
private class SpecBindingLayer < Gori::Env::Layer
  def initialize(@declared : Array(String), @values : Hash(String, String))
  end

  def declared : Array(String)
    @declared
  end

  def values : Hash(String, String)
    @values
  end

  def rev : UInt64
    1_u64
  end
end

private def with_env_layer(layer : Gori::Env::Layer, &)
  prev_layer = Gori::Env.layer
  prev_prefix = Gori::Settings.env_prefix
  prev_global = Gori::Settings.env_vars
  prev_project = Gori::Settings.project_env_vars
  Gori::Settings.env_prefix = "$"
  Gori::Settings.env_vars = [] of {String, String}
  Gori::Settings.project_env_vars = [] of {String, String}
  Gori::Env.layer = layer
  begin
    yield
  ensure
    Gori::Env.layer = prev_layer
    Gori::Settings.env_prefix = prev_prefix
    Gori::Settings.env_vars = prev_global
    Gori::Settings.project_env_vars = prev_project
  end
end

describe "Gori::CLI::Run — a headless unbound binding" do
  it "reports the name without refusing anything" do
    layer = SpecBindingLayer.new(declared: ["SESS"], values: {} of String => String)
    with_env_layer(layer) do
      # Still a REPORT — `Rules#report_refused` is its one remaining consumer.
      Gori::Env.unbound("Cookie: sid=$SESS").should eq(["SESS"])
      # …and the bytes are unchanged, so the token reaches the wire literally.
      wire = "GET /a HTTP/1.1\r\nCookie: sid=$SESS\r\n\r\n"
      String.new(Gori::Env.expand_bindings(wire.to_slice)).should eq(wire)
    end
  end

  it "expands the same name once it HAS a value (the other half of the policy)" do
    layer = SpecBindingLayer.new(declared: ["SESS"], values: {"SESS" => "TOKENVALUE"})
    with_env_layer(layer) do
      wire = "GET /a HTTP/1.1\r\nCookie: sid=$SESS\r\n\r\n"
      String.new(Gori::Env.expand_bindings(wire.to_slice))
        .should eq("GET /a HTTP/1.1\r\nCookie: sid=TOKENVALUE\r\n\r\n")
    end
  end

  it "gives the operator $$ as the escape when the name DOES resolve" do
    layer = SpecBindingLayer.new(declared: ["SESS"], values: {"SESS" => "TOKENVALUE"})
    with_env_layer(layer) do
      wire = "POST /g HTTP/1.1\r\nContent-Length: 9\r\n\r\n{\"q\":\"$$SESS\"}"
      String.new(Gori::Env.expand_bindings(wire.to_slice)).should contain("{\"q\":\"$SESS\"}")
    end
  end
end

# --- `--message-frame` / WsFrameSpec, and the shape round trip through the session ---
#
# `--message TEXT` can only ever mean "TEXT, FIN=1, RSV=0, masked, honest length". A separate
# flag rather than a prefix syntax on `--message`: a prefix would make some literal payload
# unsendable the moment it started with the marker, which is the byte-exactness invariant
# this codebase treats as P0.
describe "Gori::Repeater::WsFrameSpec" do
  it "parses every field, and `text=` runs to the end so a payload may hold commas and =" do
    msg, err = Gori::Repeater::WsFrameSpec.parse(
      "opcode=ping,fin=0,rsv=4,mask=0,mask_key=deadbeef,len=99,text=a,b=c,d")
    err.should be_nil
    m = msg.not_nil!
    m.opcode.should eq(9)
    String.new(m.payload).should eq("a,b=c,d")
    m.shape.fin.should be_false
    m.shape.rsv.should eq(4)
    m.shape.masked.should be_false
    m.shape.mask_key.should eq(Bytes[0xDE, 0xAD, 0xBE, 0xEF])
    m.shape.declared_len.should eq(99)
  end

  it "reads `fin=0` and `mask=0` as FALSE, not as a parse error" do
    # `b = bool(value) || return {nil, …}` took the error branch on a legitimate FALSE — the
    # one value these two fields exist to express. Caught at the wire, not by the compiler.
    Gori::Repeater::WsFrameSpec.parse("fin=0,text=x")[0].not_nil!.shape.fin.should be_false
    Gori::Repeater::WsFrameSpec.parse("mask=0,text=x")[0].not_nil!.shape.masked.should be_false
  end

  it "defaults to TEXT for a bare shape and to BINARY for a hex/base64 payload" do
    Gori::Repeater::WsFrameSpec.parse("fin=0,text=x")[0].not_nil!.opcode.should eq(1)
    Gori::Repeater::WsFrameSpec.parse("hex=00ff")[0].not_nil!.opcode.should eq(2)
    Gori::Repeater::WsFrameSpec.parse("b64=AP8=")[0].not_nil!.opcode.should eq(2)
    # ... but a stated opcode always wins, so a CLOSE's code+reason goes in as hex.
    close, _ = Gori::Repeater::WsFrameSpec.parse("opcode=close,hex=03ea627965")
    close.not_nil!.opcode.should eq(8)
    close.not_nil!.payload.should eq(Bytes[0x03, 0xEA, 0x62, 0x79, 0x65])
  end

  it "names the field it could not read instead of guessing" do
    Gori::Repeater::WsFrameSpec.parse("opcode=nope,text=x")[1].not_nil!.should contain("bad opcode")
    Gori::Repeater::WsFrameSpec.parse("rsv=9,text=x")[1].not_nil!.should contain("bad rsv")
    Gori::Repeater::WsFrameSpec.parse("wat=1")[1].not_nil!.should contain("unknown")
    Gori::Repeater::WsFrameSpec.parse("hex=0f0,text=x")[1].not_nil!.should contain("bad hex")
  end

  it "leaves a plain payload EXACTLY as typed — no shape, no opcode, nothing inferred" do
    msg, err = Gori::Repeater::WsFrameSpec.parse("text=$IFS`id` --not-a-flag")
    err.should be_nil
    String.new(msg.not_nil!.payload).should eq("$IFS`id` --not-a-flag")
    msg.not_nil!.shape.default?.should be_true
  end
end

describe "gori run repeater — WebSocket frame shape round trip" do
  it "stores and reads back every shape column on a repeater session" do
    with_store do |store|
      id = store.insert_repeater("ws://x.test", "GET /ws HTTP/1.1\r\n\r\n".to_slice, false, true, nil, 0)
      shape = Gori::Store::WsShape
      store.update_repeater_ws_messages(id, [
        Gori::Store::WsOutMessage.new(9, "p".to_slice),
        Gori::Store::WsOutMessage.new(1, "r".to_slice, shape.new(rsv: 4)),
        Gori::Store::WsOutMessage.new(1, "b".to_slice, shape.new(masked: false)),
        Gori::Store::WsOutMessage.new(1, "k".to_slice, shape.new(mask_key: Bytes[1, 2, 3, 4])),
        Gori::Store::WsOutMessage.new(1, "f".to_slice, shape.new(fin: false)),
        # The one field capture can NEVER produce: a receiver believes the length header, so
        # a frame whose header disagrees with its payload cannot be read back off a wire.
        Gori::Store::WsOutMessage.new(1, "l".to_slice, shape.new(declared_len: 4096)),
      ])
      rows = store.ws_messages_for_repeater(id)
      rows.map(&.opcode).should eq([9, 1, 1, 1, 1, 1])
      rows[1].shape.rsv.should eq(4)
      rows[2].shape.masked.should be_false
      rows[3].shape.mask_key.should eq(Bytes[1, 2, 3, 4])
      rows[4].shape.fin.should be_false
      rows[5].shape.declared_len.should eq(4096)
      # An untouched message keeps the encoder's own defaults, so nothing changes for a
      # session that predates this.
      rows[0].shape.fin.should be_true
      rows[0].shape.rsv.should eq(0)
      rows[0].shape.declared_len.should be_nil
    end
  end

  it "carries the stored shape into the OutMsg the engine sends" do
    with_store do |store|
      id = store.insert_repeater("ws://x.test", "GET /ws HTTP/1.1\r\n\r\n".to_slice, false, true, nil, 0)
      store.update_repeater_ws_messages(id, [
        Gori::Store::WsOutMessage.new(9, "ping".to_slice),
        Gori::Store::WsOutMessage.new(1, "rsv".to_slice, Gori::Store::WsShape.new(rsv: 4)),
      ])
      msgs = Gori::CLI::Run.ws_out_messages_for_spec(store, id, [] of String)
      msgs.map(&.opcode).should eq([9, 1])
      msgs[1].shape.rsv.should eq(4)
    end
  end

  it "carries a --message-frame override's shape too" do
    with_store do |store|
      id = store.insert_repeater("ws://x.test", "GET /ws HTTP/1.1\r\n\r\n".to_slice, false, true, nil, 0)
      override = [Gori::CLI::Run.parse_message_frame_for_spec("opcode=close,hex=03ea6279e5")]
      msgs = Gori::CLI::Run.ws_out_messages_shaped_for_spec(store, id, override)
      msgs.size.should eq(1)
      msgs[0].opcode.should eq(8)
      msgs[0].payload.should eq(Bytes[0x03, 0xEA, 0x62, 0x79, 0xE5])
    end
  end

  it "seeds a captured frame's shape onto a session — but never its mask KEY" do
    # rsv/fin carry across: replaying an RSV1 frame as RSV1 is the whole reason for recording
    # it. A masking key is a NONCE (§5.3 wants it unpredictable), so pinning the captured one
    # onto every future send would be a fixed nonce nobody asked for. `frames` is capture-only.
    captured = Gori::Store::WsShape.new(rsv: 4, masked: false, fin: false,
      mask_key: Bytes[9, 9, 9, 9], frames: 3)
    seeded = Gori::CLI::Run.seed_shape(captured)
    seeded.rsv.should eq(4)
    seeded.masked.should be_false # a §5.1-violating unmasked client frame IS the test
    seeded.fin.should be_false
    seeded.mask_key.should be_nil
    seeded.frames.should eq(1)
  end

  it "does NOT restate `masked: true` — it is the encoder's own default, and stating it lies" do
    # Every captured client frame is masked, so seeding `masked: true` would make EVERY
    # ordinary TEXT frame fail `Shape#default?` — and the TUI reads that to decide whether a
    # message is one editable line. The built TUI showed the result: `+7 not shown: TEXT,
    # TEXT rsv=4, …` over an empty MESSAGES pane, with nothing editable at all.
    ordinary = Gori::Store::WsShape.new(masked: true, mask_key: Bytes[1, 2, 3, 4])
    Gori::CLI::Run.seed_shape(ordinary).default?.should be_true
  end
end

# `--bind-from FLOW-ID` replays somebody else's captured request so an extract rule can mint a
# `$SESSION` token before the sweep starts. Each command already guards its own `--target` with
# `guard_outbound`, but the seed dials a SECOND, unrelated host — whatever that capture was taken
# from — and that send ran with Layer 1 never applied: a configured project scope was silently
# inert for it, and only Sandbox/excludes (Layer 2, inside `Repeater::Sender`) could stop gori
# replaying a captured request, cookies included, to an out-of-scope host the very same
# invocation would have refused as a `--target`. Same gap and same fix as #406 gave
# `gori run repeater`. `bind_from_scope_parts` is what `guard_outbound` is handed.
module Gori::CLI::Run
  def self.bind_from_scope_parts_for_spec(built : Gori::Repeater::FlowRequest::Built)
    bind_from_scope_parts(built)
  end
end

private def seed_built(raw : String, target : String) : Gori::Repeater::FlowRequest::Built
  Gori::Repeater::FlowRequest::Built.new(target: target, bytes: raw.to_slice,
    http2: false, sni: nil, rewrote_request_line: false)
end

describe "gori run --bind-from — Layer-1 scope gate on the SEED's host" do
  it "judges the seed's own scheme/host/target, recovering the target from the raw bytes" do
    built = seed_built("GET /admin?q=1 HTTP/1.1\r\nHost: seed.test\r\n\r\n", "http://seed.test/admin?q=1")
    Gori::CLI::Run.bind_from_scope_parts_for_spec(built).should eq({"http", "seed.test", "/admin?q=1", 80})
    # An irregular request line must not degrade the gate to an empty path (the shape
    # `Outbound.request_target` exists for) — the seed's bytes are a CAPTURE, so gori did not
    # author them and cannot assume they are well-formed.
    doubled = seed_built("GET  /admin HTTP/1.1\r\nHost: seed.test\r\n\r\n", "http://seed.test/admin")
    Gori::CLI::Run.bind_from_scope_parts_for_spec(doubled).should eq({"http", "seed.test", "/admin", 80})
  end

  it "refuses an out-of-scope seed under a configured scope, and honours --allow-unscoped" do
    path = File.tempname("gori-bindscope", ".db")
    store = Gori::Store.open(path)
    begin
      scope = Gori::Scope.load(store)
      scope.add("include", "host", "in.test") # seed.test is NOT in scope
      built = seed_built("GET /login HTTP/1.1\r\nHost: seed.test\r\n\r\n", "http://seed.test/login")
      s, h, t, pt = Gori::CLI::Run.bind_from_scope_parts_for_spec(built)

      # Layer 1 (Gate::Configured) refuses the replay — this is what `guard_outbound` aborts on.
      Gori::Outbound.cli(scope, false).check_request(s, h, t, pt).blocked?.should be_true
      # ...and the operator waiver lets it through, exactly as it does for the sweep's target.
      Gori::Outbound.cli(scope, true).check_request(s, h, t, pt).blocked?.should be_false

      # An in-scope seed is never refused.
      ok = seed_built("GET /login HTTP/1.1\r\nHost: in.test\r\n\r\n", "http://in.test/login")
      os, oh, ot, op = Gori::CLI::Run.bind_from_scope_parts_for_spec(ok)
      Gori::Outbound.cli(scope, false).check_request(os, oh, ot, op).blocked?.should be_false
    ensure
      store.close
      File.delete?(path); File.delete?("#{path}-wal"); File.delete?("#{path}-shm")
    end
  end
end

# `prepare_query_args` pulls `-field:value` out of argv before OptionParser can abort it as an
# unknown option — so a negation term is a filter the CLI reclassified on the operator's behalf,
# not a positional they chose. `query ||= (positional + neg_terms).join` threw those terms away
# whenever `--query` was also given, silently BROADENING the result set (measured: with 3 flows,
# `history 'host:x' '-path:/b'` returned 2 and `history --query='host:x' '-path:/b'` returned 3)
# and skipping `warn_query_terms`, the apparatus built to shout about exactly that.
describe "CLI::Run.compose_history_query" do
  it "ANDs negation terms into an explicit --query instead of dropping them" do
    q, dropped = Gori::CLI::Run.compose_history_query("host:x", [] of String, ["-path:/b"])
    q.should eq("(host:x) -path:/b")
    dropped.should be_nil
  end

  it "reports nothing swallowed when --query stands alone" do
    # The warning must fire ONLY when something was actually dropped: `gori run history
    # --format=har --query=… > out.har` is piped, so a line on STDERR every time would be new
    # noise in an existing workflow.
    Gori::CLI::Run.compose_history_query("host:x", [] of String, [] of String)
      .should eq({"host:x", nil})
  end

  it "keeps --query winning over a plain positional, but reports what it swallowed" do
    q, dropped = Gori::CLI::Run.compose_history_query("host:x", ["status:404"], [] of String)
    q.should eq("host:x")
    dropped.should eq("status:404") # the caller warns; silence is what made this a bug
  end

  it "ANDs negations AND reports the swallowed positional when both are present" do
    q, dropped = Gori::CLI::Run.compose_history_query("host:x", ["status:404"], ["-path:/b", "-method~PO"])
    q.should eq("(host:x) -path:/b -method~PO")
    dropped.should eq("status:404")
  end

  it "parenthesizes --query so a trailing negation cannot bind only the last OR arm" do
    q, dropped = Gori::CLI::Run.compose_history_query("host:a OR host:b", [] of String, ["-path:/admin"])
    q.should eq("(host:a OR host:b) -path:/admin")
    dropped.should be_nil
  end

  it "joins positionals and negations when there is no --query (unchanged)" do
    q, dropped = Gori::CLI::Run.compose_history_query(nil, ["host:x"], ["-path:/b"])
    q.should eq("host:x -path:/b")
    dropped.should be_nil
  end

  it "is nil — match everything — only when the operator asked for nothing" do
    Gori::CLI::Run.compose_history_query(nil, [] of String, [] of String).should eq({nil, nil})
    # A negation ALONE is still a query: `history -status:404` must not dump every flow.
    Gori::CLI::Run.compose_history_query(nil, [] of String, ["-status:404"]).should eq({"-status:404", nil})
  end
end

# `gori run rewriter --project=t1 rm 1` — a global flag BEFORE the verb, the ordering every other
# `gori run` command accepts. The dispatcher sees a first token starting with '-', assumes the rest
# are list options, and routes to the list command, whose OptionParser had no `unknown_args`
# handler: the verb and its id were dropped, the rules printed, exit 0. A destructive mutation that
# silently no-ops with a SUCCESS status. Verified against the built binary for all three list
# commands; this pins the shared decision and message, which `abort` cannot be spec'd for.
describe "CLI::Run.list_leftover_error" do
  it "is nil when a list command got no positionals (the ordinary list)" do
    Gori::CLI::Run.list_leftover_error([] of String, "rewriter", "add, rm").should be_nil
  end

  it "names the discarded verb, the ordering, and the real verbs" do
    msg = Gori::CLI::Run.list_leftover_error(["rm", "1"], "rewriter", "add, rm/delete, enable")
    msg.should_not be_nil
    m = msg.not_nil!
    m.should contain("unknown subcommand 'rm'") # the token that was about to be swallowed
    m.should contain("global flags go AFTER")   # the fix the operator has to apply
    m.should contain("gori run rewriter rm")    # the corrected invocation, spelled out
    m.should contain("add, rm/delete, enable")  # what they could have meant
  end

  it "names only the FIRST leftover — the verb, not its arguments" do
    Gori::CLI::Run.list_leftover_error(["disable", "custom_p_1"], "probe rules", "add, enable")
      .not_nil!.should contain("unknown subcommand 'disable'")
  end
end

# `--bind-from` refused a run in a project that DOES declare extract rules, with the sentence for a
# project that declares none. `preflight_bind_from` reads `Env.layer`, hydrated only by
# `open_store`, and on the `--request`/stdin path with no --project/--db nothing has opened a
# project by then — so a nil layer means "no project in play", not "no rules". Measured: a project
# holding an enabled `$SESSION` rule was told to run `rewriter extract add` and write it again.
#
# Asserted through `preflight_bind_from_blocker`, the function that MAKES the choice — not through
# the constants alone. Constant-only assertions all stay green if the classification is deleted,
# which is exactly the coverage gap that let this ship. (`bind_from_blocker_for_spec` already
# exists in spec/cli/run/bind_from_disabled_rule_spec.cr; do not redefine it here — two reopens of
# one module silently let the later-parsed body win.)
describe "gori run --bind-from — no project vs no rules" do
  it "classifies a nil layer as NO PROJECT, not as a project without rules" do
    # The fix itself: delete the nil branch in preflight_bind_from_blocker and only this fails.
    Gori::CLI::Run.preflight_bind_from_blocker(nil)
      .should eq(Gori::CLI::Run::BIND_FROM_NO_PROJECT)
  end

  it "sends the no-project case to name the project, NOT to add a rule it may already have" do
    msg = Gori::CLI::Run.preflight_bind_from_blocker(nil).not_nil!
    msg.should contain("no project is in play")
    msg.should contain("--project")
    # The wrong remedy is the whole bug: following it persists a duplicate rule and the run is
    # still refused, because the project was never named.
    msg.should_not contain("rewriter extract add")
    msg.should_not eq(Gori::CLI::Run::BIND_FROM_NO_RULES)
  end

  it "still defers to the blocker for a project that IS loaded" do
    with_store do |store|
      # An opened project with no rules keeps the add-a-rule remedy, so the split did not swallow
      # the case the sentence was written for.
      Gori::CLI::Run.preflight_bind_from_blocker(Gori::Bindings.load(store))
        .should eq(Gori::CLI::Run::BIND_FROM_NO_RULES)
    end
  end
end

# STDOUT on the read-side `gori run` commands is DATA — a flow listing, a sitemap tree,
# `--format json` on its way into `jq`. Nothing had ever pointed the root logger anywhere, so it
# sat on Crystal's default STDOUT backend and every `Log.warn` these commands can reach landed in
# the middle of that data.
#
# Reproduced with `OpenLock`'s "held by a destructive operation" warning, which #771 made newly
# reachable: the operator got a raw timestamped log line on STDOUT and the clean sentence on
# STDERR — the same failure said twice, on two streams, one of which a pipe was reading.
#
# A source-grep spec, deliberately. What is being pinned is that the setup happens at the DISPATCH
# gate and therefore covers every subcommand: an example that ran one command and found its stdout
# clean would keep passing after somebody added a subcommand that logs, which is exactly how this
# was missed the first time.
describe "gori run — the root logger" do
  it "writes to STDERR once the dispatch gate has run, whatever the subcommand" do
    # Driven through the real entry point rather than the setup method: `-h` is the cheapest
    # path that crosses the gate, and every other subcommand crosses the same one. The root
    # logger is pointed somewhere else FIRST, so the assertion cannot pass on whatever an
    # earlier file left behind, and put back after, so this file leaves nothing behind either.
    root = ::Log.for("")
    prev_backend, prev_level = root.backend, root.level
    begin
      ::Log.setup(:info, ::Log::MemoryBackend.new)
      stdout_silenced { Gori::CLI::Run.dispatch(["-h"]) }
      backend = ::Log.for("").backend.should be_a(::Log::IOBackend)
      backend.io.should be(STDERR)
    ensure
      if prev_backend
        ::Log.setup(prev_level, prev_backend)
      else
        ::Log.setup(:none)
      end
    end
  end

  it "is pointed at STDERR before any subcommand runs" do
    src = File.read(File.join(__DIR__, "..", "..", "src", "gori", "cli", "run.cr"))
    body = src.lines.reject(&.lstrip.starts_with?('#')).join('\n')
    %w[dispatch dispatch_listing].each do |name|
      entry = body[/^ *def self\.#{name}\(args.*?\n( *)end\n/m].not_nil!
      entry.should contain("with_run_args(args)")
    end
    dispatch = body[/^ *private def self\.with_run_args\(args.*?\n( *)end\n/m].not_nil!
    dispatch.should contain("route_logs_to_stderr")
    # BEFORE the work, not after it: a warning raised while resolving the project or opening the
    # store is exactly the one that was polluting stdout.
    dispatch.index("route_logs_to_stderr").not_nil!
      .should be < dispatch.index("yield args").not_nil!
    # And it must be STDERR — the stream `gori mcp` and `App#run_capture` already use — through
    # `StderrLog`, which survives a closed one.
    setup = body[/^ *private def self\.route_logs_to_stderr.*?\n( *)end\n/m].not_nil!
    setup.should contain("StderrLog")
    setup.should_not contain("STDOUT")
  end
end

# A closed STDERR made the stdlib backend's write raise, which killed the async log fiber and
# then blocked every later `Log` call (`gori mcp` stopped answering tools).
describe Gori::CLI::StderrLog do
  it "drops an entry it cannot write instead of raising" do
    r, w = IO.pipe
    r.close
    backend = Gori::CLI::StderrLog.new
    backend.io = w
    entry = Log::Entry.new("spec", Log::Severity::Info, "nobody reads this", Log::Metadata.empty, nil)
    3.times { backend.write(entry) }
    w.close rescue nil
  end

  # A log message quotes peer bytes (`alt-svc #{host}: #{note}` carries the origin's Alt-Svc
  # value), so the formatter folds the message onto one line (`term_line`) and badges the
  # exception rather than handing an OSC to the terminal.
  it "writes a message and an exception without their raw control bytes" do
    backend = Gori::CLI::StderrLog.new
    io = IO::Memory.new
    backend.io = io
    ex = Exception.new("boom\e[2J")
    entry = Log::Entry.new("proxy", Log::Severity::Warn, %(alt-svc h: h3=":443\e]0;PWNED\a"), Log::Metadata.empty, ex)
    backend.write(entry)
    backend.close
    out = io.to_s
    out.should contain(%(alt-svc h: h3=":443 ]0;PWNED "))
    out.should contain("boom⟨ESC⟩[2J")
    out.should_not contain('\e')
  end
end

# `gori run show 99999 --json` printed nothing on stdout while a failed `send --json` prints an
# object: a script reading stdout had two error paths. A single-document reader's not-found
# now prints the same failed-call shape, coded as MCP codes it. `not_found_abort` exits, so
# the object is pinned here and the call sites by name.
describe "gori run <reader> --format json — a not-found id" do
  it "is the failed-call object with error_code NOT_FOUND" do
    j = JSON.parse(Gori::CLI::Run.failure_json("no flow #99999", "not_found", "NOT_FOUND"))
    j.as_h.keys.should eq(%w[ok error error_kind error_code retryable])
    j["ok"].as_bool.should be_false
    j["error"].as_s.should eq("no flow #99999")
    j["error_code"].as_s.should eq("NOT_FOUND")
    j["retryable"].as_bool.should be_false
    # The scope refusal keeps its exact bytes, `delivered` last.
    Gori::CLI::Run.scope_blocked_json("x").should eq(
      %({"ok":false,"error":"x","error_kind":"scope","error_code":"SCOPE_BLOCKED","retryable":false,"delivered":false}))
  end

  # …and every reader keyed by a parent id, and every resend of a named flow or session.
  it "routes every single-document reader's not-found through not_found_abort" do
    root = File.join(__DIR__, "..", "..", "src", "gori", "cli", "run")
    {
      {"history.cr", "gori run show"}, {"issues.cr", "gori run issues show"},
      {"repeater.cr", "gori run repeater show"}, {"evidence.cr", "gori run evidence show"},
      {"fuzz_saved.cr", "gori run fuzz show"},
      {"retest.cr", "gori run retest show"}, {"session.cr", "gori run session show"},
      {"wordlist.cr", "gori run wordlist show"}, {"intercept.cr", "gori run intercept get"},
      {"compare.cr", "gori run compare"},
      {"links.cr", "gori run links"}, {"evidence.cr", "gori run evidence"},
      {"repeater.cr", "gori run repeater"}, {"repeater.cr", "gori run repeater send"},
      {"repeater_minimize.cr", "gori run repeater minimize"}, {"fuzz.cr", "gori run fuzz"},
      {"mine.cr", "gori run mine"}, {"sequence.cr", "gori run sequence"},
      {"authorize.cr", "gori run authorize"},
    }.each do |file, prefix|
      File.read(File.join(root, file)).should contain("not_found_abort(\"#{prefix}\""), failure_message: file
    end
    # `notes <n>` resolves through the resolver `update`/`delete` share, which ends in `not_found_abort(cmd`.
    File.read(File.join(root, "notes.cr")).should contain(%(resolve_note_index(store, doc, index, note_id, "gori run notes", format, !position.nil?)))
  end

  # `project scope delete 999 --json` was "unknown option: --json" while its siblings took it.
  # Every single-row delete that takes --json answers a missing id the same way, and a
  # deleted one with `{ok: true, deleted: true, <key>: …}`.
  it "routes every --json delete's not-found through not_found_abort" do
    root = File.join(__DIR__, "..", "..", "src", "gori", "cli", "run")
    {
      {"project.cr", "gori run project scope delete"}, {"project.cr", "gori run project scope update"},
      {"project.cr", "gori run project host-override delete"}, {"project.cr", "gori run project host-override update"},
      {"project.cr", "gori run project env delete"}, {"evidence.cr", "gori run evidence delete"},
      {"fuzz_saved.cr", "gori run fuzz delete"}, {"colormarker.cr", "gori run colormarker rm"},
      {"colormarker.cr", "gori run colormarker color rm"}, {"rewriter.cr", "gori run rewriter rm"},
      {"retest.cr", "gori run retest remove"}, {"retest.cr", "gori run retest forget"},
      {"session.cr", "gori run session rm"}, {"probe.cr", "gori run probe rules delete"},
      {"repeater.cr", "gori run repeater delete"},
    }.each do |file, prefix|
      File.read(File.join(root, file)).should contain("not_found_abort(\"#{prefix}\""), failure_message: file
    end
    JSON.parse(Gori::CLI::Run.deleted_json("id", 7_i64)).as_h.should eq({
      "ok" => JSON::Any.new(true), "deleted" => JSON::Any.new(true), "id" => JSON::Any.new(7_i64),
    })
    JSON.parse(Gori::CLI::Run.deleted_json("name", "x"))["name"].as_s.should eq("x")
  end
end

# A project a peer gori holds, or a file that cannot be written, printed nothing on stdout
# under `--json` — on every command. MCP codes a write that did not commit `PROJECT_BUSY`
# (retryable) and answers `NO_PROJECT` over a database it could not open.
describe "gori run <cmd> --format json — a project that is busy or will not open" do
  it "codes a peer's lock PROJECT_BUSY and retryable" do
    ex = Exception.new("database is locked")
    j = JSON.parse(Gori::CLI::Run.open_failure_json(ex, "cannot open", false))
    j["ok"].as_bool.should be_false
    j["error"].as_s.should eq("cannot open")
    j["error_kind"].as_s.should eq("busy")
    j["error_code"].as_s.should eq("PROJECT_BUSY")
    j["retryable"].as_bool.should be_true
  end

  it "codes a file that is not a database NO_PROJECT and not retryable" do
    j = JSON.parse(Gori::CLI::Run.open_failure_json(Exception.new("file is not a database"), "cannot open", false))
    j["error_kind"].as_s.should eq("open_failed")
    j["error_code"].as_s.should eq("NO_PROJECT")
    j["retryable"].as_bool.should be_false
  end

  # …and a project that does not resolve at all: every refusal of `resolve_read_project`
  # goes through `project_abort`, and a file that is not a database is answered in `open_store`.
  it "routes every project-resolution refusal through project_abort" do
    src = File.read(File.join(__DIR__, "..", "..", "src", "gori", "cli", "run.cr"))
    body = src[/def self\.resolve_read_project\(.*?\n      end\n/m].not_nil!
    body.scan("project_abort(").size.should eq(5)
    body.lines.count(&.lstrip.starts_with?("abort ")).should eq(0)
    src[/def self\.open_store\(.*?\n      end\n/m].not_nil!.should contain(%("open_failed", "NO_PROJECT"))
  end

  it "prints several deleted ids as ids, and an emptied table as count" do
    Gori::CLI::Run.deleted_json([3_i64, 5_i64]).should eq(%({"ok":true,"deleted":true,"ids":[3,5]}))
    Gori::CLI::Run.deleted_count_json(12_i64).should eq(%({"ok":true,"deleted":true,"count":12}))
  end
end

# `project scope add --json` of a rule that already existed printed nothing on stdout. The
# refusal is MCP's `add_scope_rule` one (non-retryable INVALID_ARGUMENT), plus the row that is
# already there, so a script that meant "make sure this rule exists" can go on with its id.
describe "gori run <write> --format json — a refused duplicate" do
  it "is the failed-call object with error_code INVALID_ARGUMENT and existing_id" do
    j = JSON.parse(Gori::CLI::Run.failure_json("rule NOT added", "duplicate", "INVALID_ARGUMENT", existing_id: 3_i64))
    j.as_h.keys.should eq(%w[ok error error_kind error_code retryable existing_id])
    j["ok"].as_bool.should be_false
    j["error_code"].as_s.should eq("INVALID_ARGUMENT")
    j["retryable"].as_bool.should be_false
    j["existing_id"].as_i64.should eq(3)
  end

  it "routes scope add/update and both host-override writes through duplicate_abort" do
    src = File.read(File.join(__DIR__, "..", "..", "src", "gori", "cli", "run", "project.cr"))
    src.should contain("duplicate_abort(\"gori run project scope add\"")
    src.should contain("duplicate_abort(\"gori run project scope update\"")
    src[/def self\.abort_if_override_taken\(.*?\n      end\n/m].not_nil!.should contain("duplicate_abort(prefix")
    src.scan("abort_if_override_taken(store, ov, h, \"gori run project host-override").size.should eq(2)
    # …and `scope add --help` says so.
    src.should contain(%(with the existing rule's id as \\"existing_id\\"))
  end
end

# `history --help` (QL's DOC) calls an invalid `~` regex a HARD ERROR and MCP answers it
# `QUERY_SYNTAX`; the CLI only warned and printed `[]` with exit 0, which a script reads as
# "nothing matched". `--strict` is MCP's `strict:true`: a dropped term refuses too.
describe "CLI::Run.query_terms_error" do
  it "refuses an invalid regex, strict or not" do
    Gori::CLI::Run.query_terms_error("host~[unclosed").not_nil!.should contain(%(invalid regex in "host~[unclosed"))
    Gori::CLI::Run.query_terms_error("host:a path~(", strict: true).not_nil!.should contain("invalid regex")
  end

  it "lets a dropped term through with a warning unless --strict" do
    Gori::CLI::Run.query_terms_error("host:a status:2OO").should be_nil
    Gori::CLI::Run.query_terms_error("host:a status:2OO", strict: true).not_nil!.should contain(%(--strict refuses "status:2OO"))
  end

  it "passes a clean query either way" do
    Gori::CLI::Run.query_terms_error("host:a path~^/api", strict: true).should be_nil
  end
end

# Four parent `--help` pages showed only the list's options, never the verbs the top-level
# help says they have; `rewriter --help` and `project scope --help` always named theirs.
describe "gori run — a parent's --help names its subcommands" do
  it "lists them on probe rules, oast providers, session and wordlist" do
    root = File.join(__DIR__, "..", "..", "src", "gori", "cli", "run")
    {
      {"probe.cr", "Usage: gori run probe rules [list]", "add, update, enable, disable, delete/rm"},
      {"oast.cr", "Usage: gori run oast providers [list]", "add, update, enable, disable, delete/rm"},
      {"session.cr", "Usage: gori run session [list] [options]", "show, add, from-flow, from-request, edit, rm/delete"},
      {"wordlist.cr", "Usage: gori run wordlist [list]", "show, save, rename, delete"},
    }.each do |file, usage, verbs|
      src = File.read(File.join(root, file))
      at = src.index(usage).not_nil!
      banner = src[at, 900].split(/\n\s*(?:project_options|p\.on|format_flag)/).first
      banner.should contain("Or run with a subcommand: #{verbs}"), failure_message: file
    end
  end
end

# A `gori run` command that can add a sweep's worth of flows (an import) says a project over
# `retention.max_flows` once on stderr, in `gori run capture`'s words (`App.over_retention_line`);
# a read, or a writable open that adds no flow (`notes create`), says nothing.
module Gori::CLI::Run
  def self.reset_over_retention_for_spec : Nil
    @@said_over_retention = false
  end
end

describe "gori run — a project opened over its retention cap" do
  it "is said once per process by an import, and never by a read or a non-inserting write" do
    db = File.tempname("gori-over-cap", ".db")
    urls = File.tempname("gori-over-cap", ".txt")
    seed = Gori::Store.open(db, retention_flows: Gori::Store::RETENTION_UNLIMITED)
    5.times do |i|
      seed.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: i.to_i64 + 1, scheme: "http", host: "cap.test", port: 80, method: "GET",
        target: "/#{i}", http_version: "HTTP/1.1", head: "GET /#{i} HTTP/1.1\r\nHost: cap.test\r\n\r\n".to_slice,
        source: Gori::FlowSource::Kind::Proxy))
    end
    seed.close
    prev_cap = Gori::Settings.retention_max_flows
    prev_io = Gori::CLI::Run.over_retention_io
    io = IO::Memory.new
    begin
      Gori::Settings.retention_max_flows = 2
      Gori::CLI::Run.over_retention_io = io
      Gori::CLI::Run.reset_over_retention_for_spec
      stdout_silenced { Gori::CLI::Run.dispatch(["history", "--db", db]) }
      stdout_silenced { Gori::CLI::Run.dispatch(["notes", "create", "--text", "x", "--json", "--db", db]) }
      io.to_s.should be_empty
      File.write(urls, "http://cap.test/a\n")
      2.times { stdout_silenced { Gori::CLI::Run.dispatch(["import", "--urls", urls, "--db", db]) } }
      io.to_s.should eq("gori run: #{Gori::App.over_retention_line(3_i64, 2, capture: false)}\n")
    ensure
      Gori::Settings.retention_max_flows = prev_cap
      Gori::CLI::Run.over_retention_io = prev_io
      Gori::CLI::Run.reset_over_retention_for_spec
      delete_db_files(db)
      File.delete?(urls)
    end
  end

  it "keeps capture's wording, and drops its stop for a command that is not one" do
    Gori::App.over_retention_line(3_i64, 2).should eq(
      "3 old flows will be deleted as capture runs: retention keeps the newest 2. " \
      "To keep them, stop and raise retention.max_flows in settings.json.")
    Gori::App.over_retention_line(1_i64, 2, capture: false).should eq(
      "1 old flow will be deleted as flows are added: retention keeps the newest 2. " \
      "To keep them, raise retention.max_flows in settings.json.")
  end
end

describe "gori run with non-UTF-8 arguments" do
  it "keeps failure JSON readable when a missing path contains invalid bytes" do
    path = String.new(Bytes[0x61, 0xff])
    output = Gori::CLI::Run.failure_json("missing #{path}", "not_found", "NOT_FOUND")
    output.valid_encoding?.should be_true
    JSON.parse(output)["error"].as_s.should eq("missing a\u{fffd}")
  end

  it "leaves a non-ASCII positional query to the query parser without running the verb regex" do
    word = String.new(Bytes[0x73, 0xff])
    Gori::CLI::Run.reserved_query_verb_error([word], "history", %w[show], "show").should be_nil
  end
end
