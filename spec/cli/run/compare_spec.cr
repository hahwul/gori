require "../../spec_helper"

# `gori run compare` — the two flows' lines are built the same way the TUI Comparer does
# it: REQUEST byte-faithful (no decoding — you are diffing what went on the wire) and
# RESPONSE decoded (gzip/chunked), because a diff of two compressed blobs says nothing.

private def flow_detail(request_head : String, request_body : Bytes? = nil,
                        response_head : String? = nil, response_body : Bytes? = nil)
  row = Gori::Store::FlowRow.new(
    id: 7_i64, created_at: 0_i64, scheme: "https", method: "GET", host: "a.test", port: 443,
    target: "/", status: 200, size: 0_i64, state: Gori::Store::FlowState::Complete)
  Gori::Store::FlowDetail.new(row, "HTTP/1.1", request_head.to_slice, request_body,
    response_head.try(&.to_slice), response_body)
end

# `compare_side` / `compare_messages` are private CLI glue — reopen the module for bare-call
# wrappers.
module Gori::CLI::Run
  def self.compare_lines_for_spec(d : Gori::Store::FlowDetail, pane : Symbol) : Array(String)
    compare_side(d, pane).lines
  end

  # What the command prints for two flows: {captured, shown}, through its own redaction step.
  def self.compare_messages_for_spec(a : Gori::Store::FlowDetail, b : Gori::Store::FlowDetail, pane : Symbol,
                                     matcher : Gori::Redact::Matcher? = nil, raw : Bool = false)
    shown_a, shown_b, reports = compare_redaction(a, b, matcher)
    compare_messages({a, b}, reports.empty? ? nil : {shown_a, shown_b}, pane, raw)
  end

  def self.compare_redaction_for_spec(a : Gori::Store::FlowDetail, b : Gori::Store::FlowDetail,
                                      matcher : Gori::Redact::Matcher?)
    compare_redaction(a, b, matcher)
  end

  def self.compare_pane_for_spec(v : String) : Symbol | String
    compare_pane(v)
  end

  def self.compare_context_for_spec(v : String) : Int64 | String
    compare_context(v)
  end
end

describe "gori run compare" do
  it "builds request lines byte-faithful (no decoding) and response lines decoded" do
    d = flow_detail("GET / HTTP/1.1\r\nHost: a.test\r\n\r\n",
      response_head: "HTTP/1.1 200 OK\r\n\r\n", response_body: "hello".to_slice)
    req_lines = Gori::CLI::Run.compare_lines_for_spec(d, :request)
    req_lines.first.should eq("GET / HTTP/1.1")
    resp_lines = Gori::CLI::Run.compare_lines_for_spec(d, :response)
    resp_lines.should contain("hello")
  end

  it "leaves a chunked request body FRAMED — the request side never decodes" do
    # Diffing two smuggling probes is the point of comparing requests: the chunk sizes and
    # the framing ARE the payload. Decoding here would erase exactly what is being compared.
    head = "POST /u HTTP/1.1\r\nHost: a.test\r\nTransfer-Encoding: chunked\r\n\r\n"
    body = "5\r\nhello\r\n0\r\n\r\n".to_slice
    lines = Gori::CLI::Run.compare_lines_for_spec(flow_detail(head, request_body: body), :request)
    lines.should contain("5") # the chunk-size line survives verbatim
    lines.should contain("hello")
    lines.should contain("0")
  end

  it "dechunks the RESPONSE body, so the diff is over content and not framing" do
    d = flow_detail("GET / HTTP/1.1\r\n\r\n",
      response_head: "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n",
      response_body: "5\r\nhello\r\n0\r\n\r\n".to_slice)
    lines = Gori::CLI::Run.compare_lines_for_spec(d, :response)
    lines.should contain("hello")
    lines.should_not contain("5") # the chunk header is framing, decoded away
  end

  it "handles a flow with no response at all (a pending or errored capture)" do
    # `compare <a> <b>` does not require either flow to have completed; a nil response
    # pane must yield no lines rather than raising.
    lines = Gori::CLI::Run.compare_lines_for_spec(flow_detail("GET / HTTP/1.1\r\n\r\n"), :response)
    lines.should be_empty
  end

  it "counts changed lines through the shared differ" do
    a = ["GET /a HTTP/1.1", "Host: x"]
    b = ["GET /b HTTP/1.1", "Host: x"]
    diff = Gori::Repeater::Diff.lines(a, b)
    Gori::Repeater::Diff.change_count(diff).should be > 0
    Gori::Repeater::Diff.change_count(Gori::Repeater::Diff.lines(a, a)).should eq(0)
  end
end

describe "gori run compare over one-line JSON bodies" do
  head = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n"
  pair = ->(body_a : String, body_b : String) do
    {flow_detail("POST / HTTP/1.1\r\n\r\n", body_a.to_slice, head, body_a.to_slice),
     flow_detail("POST / HTTP/1.1\r\n\r\n", body_b.to_slice, head, body_b.to_slice)}
  end
  changed = ->(cmp : Gori::Repeater::MessageDiff::Comparison) do
    cmp.rows.reject(&.kind.same?).map { |r| {r.kind.to_s, r.text} }
  end

  it "prints one changed field, on either pane" do
    a, b = pair.call(%({"id":1,"role":"user","ok":true}), %({"id":1,"role":"admin","ok":true}))
    [:request, :response].each do |pane|
      captured, shown = Gori::CLI::Run.compare_messages_for_spec(a, b, pane)
      changed.call(shown).should eq([{"Del", %(  "role": "user",)}, {"Add", %(  "role": "admin",)}])
      captured.change_count.should eq(2)
      shown.note("--raw-lines").not_nil!.should contain("--raw-lines")
    end
  end

  it "keeps the bodies on one line under --raw-lines" do
    a, b = pair.call(%({"id":1,"n":2}), %({"id":1,"n":3}))
    _, shown = Gori::CLI::Run.compare_messages_for_spec(a, b, :response, raw: true)
    changed.call(shown).should eq([{"Del", %({"id":1,"n":2})}, {"Add", %({"id":1,"n":3})}])
    shown.note("--raw-lines").should be_nil
  end

  it "folds the re-indented rows like any other" do
    members = (1..40).map { |i| %("k#{i}":#{i}) }
    a, b = pair.call("{#{members.join(',')}}", "{#{members.join(',').sub(%("k20":20), %("k20":0))}}")
    _, shown = Gori::CLI::Run.compare_messages_for_spec(a, b, :response)
    kept = Gori::Repeater::Diff.fold(shown.rows, 1).compact_map(&.line).map(&.text)
    kept.should eq([%(  "k19": 19,), %(  "k20": 20,), %(  "k20": 0,), %(  "k21": 21,)])
  end

  describe "under a redaction profile" do
    redacted = ->(a : Gori::Store::FlowDetail, b : Gori::Store::FlowDetail) do
      salt = Gori::Redact.salt
      Gori::Redact.salt = "spec-salt"
      begin
        Gori::CLI::Run.compare_messages_for_spec(a, b, :response, Gori::Redact::Matcher.new(Gori::Redact::DEFAULT_PROFILE))
      ensure
        Gori::Redact.salt = salt
      end
    end

    it "shows a changed token as a change, never as its value" do
      a, b = pair.call(%({"id":1,"token":"aaa-secret","ok":true}), %({"id":1,"token":"bbb-secret","ok":true}))
      captured, shown = redacted.call(a, b)
      captured.change_count.should eq(2)
      (shown.rows.map(&.text) + shown.a + shown.b).join("\n").should_not contain("secret")
      rows = changed.call(shown)
      rows.map(&.[0]).should eq(["Del", "Add"])
      rows.each { |(_, text)| text.should start_with(%(  "token": "[REDACTED)) }
    end

    it "shows the visible change beside an unchanged token" do
      a, b = pair.call(%({"token":"aaa-secret","role":"user"}), %({"token":"aaa-secret","role":"admin"}))
      _, shown = redacted.call(a, b)
      shown.rows.map(&.text).join("\n").should_not contain("secret")
      # The sanitized head carries the new length, so that row differs as well.
      changed.call(shown).reject(&.[1].starts_with?("Content-Length"))
        .should eq([{"Del", %(  "role": "user")}, {"Add", %(  "role": "admin")}])
    end

    # Redaction rebuilds the JSON, so a respelled value reads the same in both copies. The
    # captured pair still counts it.
    it "still counts a change the redacted copies no longer show" do
      a, b = pair.call(%({"token":"aaa-secret","n":"A"}), %({"token":"aaa-secret","n":"\\u0041"}))
      captured, shown = redacted.call(a, b)
      captured.change_count.should eq(2)
      shown.change_count.should eq(0)
      shown.rows.map(&.text).join("\n").should_not contain("secret")
    end

    it "says a whitespace-only pair is one, after redaction made the copies equal" do
      a, b = pair.call(%({"token":"aaa-secret"}), %({"token": "aaa-secret"}))
      captured, shown = redacted.call(a, b)
      captured.change_count.should eq(2)
      shown.layout.whitespace_only?.should be_true
      shown.rows.map(&.text).join("\n").should_not contain("secret")
    end
  end
end

# `--context` (CLI), `context` (MCP) and `f` (the Comparer tab) are ONE rule, so the fold
# lives with the differ and every surface asks it the same question.
describe Gori::Repeater::Diff do
  private_lines = ->(mid : String) { (1..40).map { |i| i == 20 ? mid : "l#{i}" } }

  it "keeps `context` lines around each change and collapses the rest into counted markers" do
    diff = Gori::Repeater::Diff.lines(private_lines.call("BEFORE"), private_lines.call("AFTER"))
    folded = Gori::Repeater::Diff.fold(diff, 3)
    kept = folded.compact_map(&.line).map(&.text)
    kept.should contain("BEFORE")
    kept.should contain("AFTER")
    kept.should contain("l17") # 3 lines of context before the change
    kept.should_not contain("l16")
    kept.should contain("l23") # …and 3 after
    kept.should_not contain("l24")
    # Nothing is lost: every collapsed line is accounted for by a marker's count.
    hidden = folded.select { |f| f.line.nil? }.sum(&.hidden)
    (kept.size + hidden).should eq(diff.size)
  end

  it "leaves a one-line run alone — the marker replacing it is a row too" do
    # `x` `SAME` `y` on one side vs `X` `SAME` `Y`: the single unchanged line between two
    # changes must survive rather than becoming "1 unchanged line".
    diff = Gori::Repeater::Diff.lines(%w(a SAME b), %w(A SAME B))
    Gori::Repeater::Diff.fold(diff, 0).any? { |f| f.line.try(&.text) == "SAME" }.should be_true
  end

  # #1691: `i + context` overflowed Int32 on `--context 2147483647`; the clamp lives in `fold`, so
  # neither surface has to remember it, and an Int64 past Int32 is folded the same way.
  it "folds nothing, rather than overflowing, for a context at or past the diff's length" do
    diff = Gori::Repeater::Diff.lines(private_lines.call("BEFORE"), private_lines.call("AFTER"))
    [Int32::MAX, 5_000_000_000_i64, diff.size].each do |n|
      Gori::Repeater::Diff.fold(diff, n).map(&.line).should eq(diff)
    end
  end

  it "collapses an identical pair to one marker and nothing else" do
    diff = Gori::Repeater::Diff.lines((1..20).map(&.to_s), (1..20).map(&.to_s))
    folded = Gori::Repeater::Diff.fold(diff, 3)
    folded.size.should eq(1)
    folded[0].line.should be_nil
    folded[0].hidden.should eq(20)
  end
end

describe Gori::Repeater::ExchangeMeta do
  it "states the pair's status flip, size and timing shift" do
    a = Gori::Repeater::ExchangeMeta.new(403, "403", 1234_i64, 31_000_i64)
    b = Gori::Repeater::ExchangeMeta.new(200, "200", 1250_i64, 402_000_i64)
    a.line.should eq("403 · 1.2 KB · 31 ms")
    d = Gori::Repeater::ExchangeMeta.delta(a, b).not_nil!
    d.should contain("status 403 → 200")
    d.should contain("size +16 B")
    d.should contain("time +371 ms")
  end

  # An unmeasured field is DROPPED, never zeroed: "0 B" would be a claim about the origin
  # that nothing observed, and an agent reading the JSON would have no way to tell.
  it "drops the fields a source cannot name instead of printing zeros" do
    m = Gori::Repeater::ExchangeMeta.of(nil, nil, nil, nil)
    m.line.should eq("—")
    m.size.should be_nil
    Gori::Repeater::ExchangeMeta.delta(m, m).should be_nil
  end

  it "labels an errored flow ERR rather than printing its status 0" do
    row = Gori::Store::FlowRow.new(
      id: 1_i64, created_at: 0_i64, scheme: "https", method: "GET", host: "a.test", port: 443,
      target: "/", status: 0, size: 0_i64, state: Gori::Store::FlowState::Error)
    m = Gori::Repeater::ExchangeMeta.of(row)
    m.status_text.should eq("ERR")
    m.errored?.should be_true
  end

  # #1162: a diff cut at MAX_LINES with no change in the compared part printed a bare
  # "no differences", over lines it never looked at.
  it "never gives a bare 'no differences' over a truncated comparison" do
    Gori::CLI::Run.compare_verdict(0, false).should eq("no differences")
    Gori::CLI::Run.compare_verdict(0, true).should_not eq("no differences")
    Gori::CLI::Run.compare_verdict(0, true).should contain("unknown")
    Gori::CLI::Run.compare_verdict(2, true).should eq("2 lines changed")
  end

  it "reports two same-size binary response bodies as changed" do
    a = flow_detail("GET / HTTP/1.1\r\n\r\n", response_head: "HTTP/1.1 200 OK\r\n\r\n",
      response_body: "\0ROLE=user\0\1\2".to_slice)
    b = flow_detail("GET / HTTP/1.1\r\n\r\n", response_head: "HTTP/1.1 200 OK\r\n\r\n",
      response_body: "\0ROLE=admn\0\1\2".to_slice)
    diff = Gori::Repeater::Diff.lines(Gori::CLI::Run.compare_lines_for_spec(a, :response),
      Gori::CLI::Run.compare_lines_for_spec(b, :response))
    Gori::Repeater::Diff.change_count(diff).should be > 0
  end

  # The diff prints bodies, so it takes the profile `show` takes (MCP compare_flows did already).
  it "runs both flows through the redaction profile before their lines are shown" do
    head = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n"
    a = flow_detail("GET / HTTP/1.1\r\n\r\n", response_head: head, response_body: %({"token":"aaa-secret"}).to_slice)
    b = flow_detail("GET / HTTP/1.1\r\n\r\n", response_head: head, response_body: %({"token":"bbb-secret"}).to_slice)
    _, _, none = Gori::CLI::Run.compare_redaction_for_spec(a, b, nil)
    none.should be_empty
    salt = Gori::Redact.salt
    Gori::Redact.salt = "spec-salt"
    begin
      shown_a, shown_b, reports = Gori::CLI::Run.compare_redaction_for_spec(a, b,
        Gori::Redact::Matcher.new(Gori::Redact::DEFAULT_PROFILE))
      reports.size.should eq(2)
      (Gori::CLI::Run.compare_lines_for_spec(shown_a, :response) +
        Gori::CLI::Run.compare_lines_for_spec(shown_b, :response)).join.should_not contain("secret")
    ensure
      Gori::Redact.salt = salt
    end
  end

  describe "--pane / --context errors name the value typed (#1786)" do
    it "accepts request and response, case- and space-insensitively" do
      Gori::CLI::Run.compare_pane_for_spec("request").should eq(:request)
      Gori::CLI::Run.compare_pane_for_spec(" Response ").should eq(:response)
    end

    it "quotes a bad --pane value back" do
      Gori::CLI::Run.compare_pane_for_spec("reponse")
        .should eq(%(--pane must be request or response (got "reponse")))
    end

    it "keeps the default fold context for an empty --context=" do
      Gori::CLI::Run.compare_context_for_spec("").should eq(Gori::Repeater::Diff::FOLD_CONTEXT.to_i64)
      Gori::CLI::Run.compare_context_for_spec("5").should eq(5_i64)
      Gori::CLI::Run.compare_context_for_spec("0").should eq(0_i64)
    end

    it "quotes a non-numeric --context value back" do
      Gori::CLI::Run.compare_context_for_spec("five")
        .should eq(%(--context must be a number (got "five")))
    end

    it "still refuses a negative --context, naming it (#1691)" do
      Gori::CLI::Run.compare_context_for_spec("-3").should eq("--context must be >= 0 (got -3)")
    end
  end
end

describe Gori::Repeater::Diff::Projection do
  it "streams the same rows for plain output, a huge context and changes only" do
    rows = Gori::Repeater::Diff.lines(%w[title a b c old end], %w[title a b c new end])
    full = Gori::Repeater::Diff::Projection.new(rows)
    full.map(&.line).should eq(rows)
    Gori::Repeater::Diff::Projection.new(rows, Int64::MAX).to_a.should eq(full.to_a)
    edits = Gori::Repeater::Diff::Projection.new(rows, changes_only: true)
    edits.map(&.line.not_nil!.kind.label).should eq(%w[del add])
    edits.map(&.line.not_nil!.text).should eq(%w[old new])
  end
end
