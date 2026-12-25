require "../../spec_helper"
require "json"
require "yaml"

# `gori run issues` — the text listing row, and the JSON / Markdown / SARIF reports the
# `--format` and `--export` flags write (Issues::Export, shared with the TUI's
# issues.export verb).

private def issue(id : Int64, title : String, severity : Gori::Store::Severity,
                  host : String?, flow_id : Int64?, notes = "",
                  status = Gori::Store::Status::Open) : Gori::Store::Issue
  Gori::Store::Issue.new(id, 0_i64, 0_i64, title, severity, host, flow_id, notes, status)
end

# `issues_text` is private CLI glue — reopen the module for a bare-call wrapper.
module Gori::CLI::Run
  def self.issues_text_for_spec(issues : Array(Gori::Store::Issue)) : String
    issues_text(issues)
  end

  def self.issues_list_for_spec(store : Store, filter : Issues::Filter?, format : Symbol = :text)
    {issues_count(store, filter), issues_report(store, "project", filter, format, false)}
  end

  def self.issue_flow_error_for_spec(store : Gori::Store, flow_id : Int64?) : String?
    issue_flow_error(store, flow_id)
  end

  def self.issue_flow_range_error_for_spec(flow_id : Int64?) : String?
    issue_flow_range_error(flow_id)
  end

  def self.issue_created_output_for_spec(store : Gori::Store, id : Int64, format : Symbol,
                                         flow_id : Int64? = nil, repeater_id : Int64? = nil,
                                         db_path : String = "/project dir/test.db") : String
    issue_created_output(store, id, format, db_path, flow_id, repeater_id)
  end

  def self.issue_host_for_spec(store : Gori::Store, host : String?, flow_id : Int64?) : String?
    issue_host(store, host, flow_id)
  end

  def self.issue_delete_confirmation_error_for_spec(ids : Array(Int64), yes : Bool) : String?
    issue_delete_confirmation_error(ids, yes)
  end

  def self.write_issues_file_for_spec(path : String, project : Project) : Nil
    write_issues_file(path, project, "report\n")
  end

  def self.issue_show_content_for_spec(issue : Gori::Store::Issue, store : Gori::Store, format : Symbol,
                                       include_sensitive : Bool, stderr : IO) : String
    issue_show_content(issue, store, format, include_sensitive, stderr)
  end

  def self.write_issues_report_for_spec(content : String, path : String?, stdout : IO, stderr : IO) : Nil
    write_issues_report(content, 2, path, Project.new("spec", "gori.db"), stdout, stderr)
  end
end

private def captured_flow(store : Gori::Store) : Int64
  id = store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: 1_000_i64, scheme: "https", host: "acme.test", port: 443,
    method: "GET", target: "/admin", http_version: "HTTP/1.1",
    head: "GET /admin HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice, body: nil,
    source: Gori::FlowSource::Kind::Proxy))
  store.flush
  id
end

describe "gori run issues show --format nuclei" do
  it "prints the template, its notes on stderr, and redacts the session unless asked" do
    with_store do |store|
      fid = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "https", host: "acme.test", port: 443,
        method: "GET", target: "/admin", http_version: "HTTP/1.1",
        head: "GET /admin HTTP/1.1\r\nHost: acme.test\r\nCookie: sid=s3cret\r\n\r\n".to_slice, body: nil,
        source: Gori::FlowSource::Kind::Proxy))
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: fid, status: 200, head: "HTTP/1.1 200 OK\r\n\r\n".to_slice, body: nil,
        reason: "OK", content_type: nil, duration_us: 1_i64))
      id = store.insert_issue("Open admin", Gori::Store::Severity::High, "acme.test", fid)
      issue = store.get_issue(id).not_nil!
      err = IO::Memory.new
      doc = Gori::CLI::Run.issue_show_content_for_spec(issue, store, :nuclei, false, err)
      YAML.parse(doc)["http"][0]["raw"][0].as_s.should contain("Cookie: [REDACTED]")
      err.to_s.should contain("note: status-only")
      err.to_s.should contain("note: session headers")
      doc = Gori::CLI::Run.issue_show_content_for_spec(issue, store, :nuclei, true, IO::Memory.new)
      YAML.parse(doc)["http"][0]["raw"][0].as_s.should contain("Cookie: sid=s3cret")
    end
  end
end

describe "gori run issues create --flow" do
  # `--flow` went through `parse_flow_id`, which is only `to_i64? || abort` — so
  # `issues create --flow 424242` reported "Issue #4 created" and persisted a reference the
  # listing, the markdown report and the SARIF location then advertise as `flow#424242`
  # evidence that cannot be opened. The sibling `links add --ref flow --ref-id 999999`
  # refuses the identical id.
  it "refuses a flow id no captured flow has" do
    with_store do |store|
      captured_flow(store)
      Gori::CLI::Run.issue_flow_error_for_spec(store, 424_242_i64).should eq("no flow with id 424242")
    end
  end

  # A separate arm: the store has no row at 0 or -5 to disagree with, and "no flow with id -5"
  # would send the reader looking for a capture instead of at their own argument.
  it "refuses a zero or negative flow id as invalid rather than as missing" do
    with_store do |store|
      Gori::CLI::Run.issue_flow_error_for_spec(store, 0_i64)
        .should eq("invalid --flow 0 (expected a positive flow id)")
      Gori::CLI::Run.issue_flow_error_for_spec(store, -5_i64)
        .should eq("invalid --flow -5 (expected a positive flow id)")
    end
  end

  # The `<= 0` half answers with NO store, which is what lets `create` ask it before
  # `--notes-stdin` blocks to EOF (#1019): draining a generator's output and then refusing an
  # argument that was wrong the moment it was typed costs the operator the write-up. A positive
  # id gets nil here on purpose — whether it EXISTS is a question only the store can answer, and
  # that is the one refusal on this command a pipe is legitimately drained for.
  it "answers the zero/negative half without a store, and leaves existence to the store" do
    Gori::CLI::Run.issue_flow_range_error_for_spec(0_i64)
      .should eq("invalid --flow 0 (expected a positive flow id)")
    Gori::CLI::Run.issue_flow_range_error_for_spec(-5_i64)
      .should eq("invalid --flow -5 (expected a positive flow id)")
    Gori::CLI::Run.issue_flow_range_error_for_spec(424_242_i64).should be_nil
    Gori::CLI::Run.issue_flow_range_error_for_spec(nil).should be_nil
  end

  it "accepts a real flow id, and says nothing when --flow was not given" do
    with_store do |store|
      id = captured_flow(store)
      Gori::CLI::Run.issue_flow_error_for_spec(store, id).should be_nil
      Gori::CLI::Run.issue_flow_error_for_spec(store, nil).should be_nil
    end
  end
end

describe "Gori::CLI::Run.issue_host" do
  it "prefers explicit host when present" do
    with_store do |store|
      fid = captured_flow(store)
      Gori::CLI::Run.issue_host_for_spec(store, "other.test", fid).should eq("other.test")
    end
  end

  it "falls back to flow host when host is nil, empty, or whitespace" do
    with_store do |store|
      fid = captured_flow(store)
      Gori::CLI::Run.issue_host_for_spec(store, nil, fid).should eq("acme.test")
      Gori::CLI::Run.issue_host_for_spec(store, "", fid).should eq("acme.test")
      Gori::CLI::Run.issue_host_for_spec(store, "   ", fid).should eq("acme.test")
    end
  end

  it "returns nil when both host and flow are absent" do
    with_store do |store|
      Gori::CLI::Run.issue_host_for_spec(store, nil, nil).should be_nil
      Gori::CLI::Run.issue_host_for_spec(store, "", nil).should be_nil
      Gori::CLI::Run.issue_host_for_spec(store, "   ", nil).should be_nil
    end
  end
end

describe "gori run issues — the text listing" do
  it "leads with the id, then the [severity/status] pair, title, host and flow" do
    # Every triage subcommand addresses an issue BY ID, so the id has to be the first
    # thing on the row — copy-pasteable straight into `issues update <id>`.
    txt = Gori::CLI::Run.issues_text_for_spec([
      issue(12_i64, "Reflected XSS", Gori::Store::Severity::High, "shop.test", 7_i64),
    ])
    txt.should eq("#12  [high/open]  Reflected XSS  (shop.test)  flow#7")
  end

  it "includes CVSS tag when score is present" do
    txt = Gori::CLI::Run.issues_text_for_spec([
      Gori::Store::Issue.new(1_i64, 0_i64, 0_i64, "SQLi", Gori::Store::Severity::Critical, "api.test", nil, "",
        Gori::Store::Status::Open, "9.8"),
    ])
    txt.should eq("#1  [critical/open]  [CVSS 9.8]  SQLi  (api.test)")
  end

  it "omits the host and flow clauses when the issue has neither, and suppresses empty parens" do
    txt = Gori::CLI::Run.issues_text_for_spec([
      issue(3_i64, "manual note", Gori::Store::Severity::Info, nil, nil),
      issue(4_i64, "empty host", Gori::Store::Severity::Info, "", nil),
      issue(5_i64, "whitespace host", Gori::Store::Severity::Info, "   ", nil),
    ])
    txt.should eq("#3  [info/open]  manual note\n#4  [info/open]  empty host\n#5  [info/open]  whitespace host")
  end

  it "flattens a multi-line title so one issue is always one row" do
    # An issue title is free text (and can arrive from an MCP client); a raw newline would
    # split one issue across two rows and desync the id column from the title.
    txt = Gori::CLI::Run.issues_text_for_spec([
      issue(4_i64, "line one\nline two", Gori::Store::Severity::Low, "h\nevil", nil),
    ])
    txt.lines.size.should eq(1)
    txt.should_not contain('\n')
  end

  it "emits one row per issue with no trailing blank line" do
    txt = Gori::CLI::Run.issues_text_for_spec([
      issue(1_i64, "a", Gori::Store::Severity::Low, nil, nil),
      issue(2_i64, "b", Gori::Store::Severity::Low, nil, nil),
    ])
    txt.lines.size.should eq(2)
    txt.ends_with?('\n').should be_false
    Gori::CLI::Run.issues_text_for_spec([] of Gori::Store::Issue).should eq("")
  end
end

describe "gori run issues --format json" do
  it "JSON-escapes embedded NUL bytes in issue notes" do
    body = String.new(Bytes[0x62, 0x65, 0x66, 0x6f, 0x72, 0x65, 0x00, 0x61, 0x66, 0x74, 0x65, 0x72])
    output = Gori::Issues::Export.issue_json(
      issue(1_i64, "NUL notes", Gori::Store::Severity::Low, nil, nil, body))

    output.should contain("\\u0000")
    JSON.parse(output)["notes"].as_s.to_slice.should eq(body.to_slice)
  end

  it "serialises issues with the documented fields" do
    issues = [
      issue(1_i64, "XSS", Gori::Store::Severity::High, "shop.test", 13_i64, "reflected",
        Gori::Store::Status::Confirmed),
      issue(2_i64, "note", Gori::Store::Severity::Info, nil, nil),
    ]
    parsed = JSON.parse(Gori::Issues::Export.json(issues)).as_a
    parsed.size.should eq(2)
    parsed[0]["title"].as_s.should eq("XSS")
    parsed[0]["severity"].as_s.should eq("high")
    parsed[0]["status"].as_s.should eq("confirmed")
    parsed[0]["flow_id"].as_i.should eq(13)
    parsed[0]["links"].as_a.should be_empty
    parsed[1]["host"].raw.should be_nil
    parsed[1]["flow_id"].raw.should be_nil
  end

  it "serialises entity links" do
    with_store do |store|
      fid = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "https", host: "api.test", port: 443, method: "GET",
        target: "/x", http_version: "HTTP/1.1",
        head: "GET /x HTTP/1.1\r\nHost: api.test\r\n\r\n".to_slice, source: Gori::FlowSource::Kind::Proxy))
      issue_id = store.insert_issue("linked", Gori::Store::Severity::Medium, "api.test", fid)
      store.add_link(Gori::Store::LinkOwnerKind::Issue, issue_id,
        Gori::Store::LinkRefKind::Repeater, 9_i64)
      parsed = JSON.parse(Gori::Issues::Export.json(store.issues, store)).as_a
      links = parsed[0]["links"].as_a
      # The primary flow LEADS the list and appears exactly once — it is the issue's first
      # related item, and `flow_id` beside it is the compat spelling of that same entry.
      links.size.should eq(2)
      links[0]["kind"].as_s.should eq("flow")
      links[0]["ref_id"].as_i64.should eq(fid)
      parsed[0]["flow_id"].as_i64.should eq(fid)
      links[1]["kind"].as_s.should eq("repeater")
      # The `links list` / MCP `list_links` names for the same row, beside `kind` (#1685).
      links[1]["ref_kind"].as_s.should eq("repeater")
      links[1]["id"].as_i64.should eq(store.link_id(Gori::Store::LinkOwnerKind::Issue, issue_id,
        Gori::Store::LinkRefKind::Repeater, 9_i64))
      links[1]["ref_id"].as_i.should eq(9)
      links[1]["label"].as_s.should_not be_empty
    end
  end
end

# `issues create --format json` (#1117): a script filing a finding had to scrape the id out of
# "Issue #7 created successfully.". The object is the one the listing prints for that row, so
# reading it back later gives the same shape the create answered with.
describe "gori run issues create --format json" do
  it "prints the new issue's listing object, id included" do
    with_store do |store|
      fid = captured_flow(store)
      id = store.insert_issue("SQLi in /admin", Gori::Store::Severity::High, "acme.test", fid,
        cvss: "9.8", notes: "reproduced twice")
      created = JSON.parse(Gori::CLI::Run.issue_created_output_for_spec(store, id, :json))
      created["id"].as_i64.should eq(id)
      created["title"].as_s.should eq("SQLi in /admin")
      created["severity"].as_s.should eq("high")
      created["notes"].as_s.should eq("reproduced twice")

      listed = JSON.parse(Gori::Issues::Export.json(store.issues, store)).as_a.find! { |o| o["id"].as_i64 == id }
      created.as_h.keys.should eq(listed.as_h.keys)
      created.should eq(listed)
    end
  end

  it "names each committed live link and its project-bound freeze command" do
    with_store do |store|
      { {4_i64, nil}, {nil, 5_i64}, {4_i64, 5_i64} }.each do |(flow, repeater)|
        text = Gori::CLI::Run.issue_created_output_for_spec(store, 7_i64, :text, flow, repeater)
        text.should contain("0 evidence copies frozen by this command.")
        text.scan("gori run evidence freeze").size.should eq({flow, repeater}.count(&.itself))
        text.should contain("project dir")
        text.should contain("test.db")
        text.should contain("--ref=flow --ref-id=4 --db ") if flow
        text.should contain("--ref=repeater --ref-id=5 --db ") if repeater
      end
    end
  end

  it "separates --db from a PowerShell-quoted path so quotes start their own token" do
    prev_shell = ENV["SHELL"]?
    ENV["SHELL"] = "pwsh"
    begin
      with_store do |store|
        db_path = "/project dir/o'neil $var.db"
        expected = Gori::ShellEnv.powershell_quote(File.expand_path(db_path))
        text = Gori::CLI::Run.issue_created_output_for_spec(store, 7_i64, :text, 4_i64, db_path: db_path)
        text.should contain("--ref=flow --ref-id=4 --db #{expected}")
        text.should_not contain("--db='")
      end
    ensure
      prev_shell ? (ENV["SHELL"] = prev_shell) : ENV.delete("SHELL")
    end
  end

  it "keeps control characters in a database path off the terminal" do
    with_store do |store|
      text = Gori::CLI::Run.issue_created_output_for_spec(store, 7_i64, :text, 4_i64, db_path: "/tmp/x\e[2J.db")
      text.should contain("--issue=7 --ref=flow --ref-id=4 and the same project selection")
      text.should_not contain("\e")
    end
  end

  it "keeps the text sentence unchanged" do
    with_store do |store|
      id = store.insert_issue("t", Gori::Store::Severity::Info, nil, nil)
      Gori::CLI::Run.issue_created_output_for_spec(store, id, :text)
        .should eq("Issue ##{id} created successfully.")
    end
  end
end

describe "gori run issues --format markdown" do
  it "renders a report with severity/status labels and notes" do
    with_store do |store|
      issues = [issue(1_i64, "Reflected XSS", Gori::Store::Severity::High, "shop.test", nil,
        "encode on output")]
      md = Gori::Issues::Export.markdown(issues, store, "demo")
      md.should contain("# Issues — demo")
      md.should contain("## [high] Reflected XSS")
      md.should contain("**Severity:** high")
      md.should contain("**Status:** open")
      md.should contain("encode on output")
    end
  end

  it "embeds linked-flow evidence" do
    with_store do |store|
      req = Gori::Store::CapturedRequest.new(
        created_at: 0_i64, scheme: "https", host: "api.test", port: 443, method: "GET",
        target: "/v1/debug", http_version: "HTTP/1.1",
        head: "GET /v1/debug HTTP/1.1\r\nHost: api.test\r\n\r\n".to_slice, source: Gori::FlowSource::Kind::Proxy)
      fid = store.insert_flow(req)
      store.flush
      issues = [issue(1_i64, "leak", Gori::Store::Severity::Medium, "api.test", fid)]
      md = Gori::Issues::Export.markdown(issues, store, "demo")
      md.should contain("### Request")
      md.should contain("GET /v1/debug HTTP/1.1")
      # The flow the report fences is named ONCE, as the first row of Related — there is no
      # `- **Flow:**` bullet above the list saying the same thing in another vocabulary.
      md.should contain("### Related\n\n- **hist** https://api.test/v1/debug — GET api.test/v1/debug\n")
      md.should_not contain("**Flow:**")
      # The header block's terminating CRLF CRLF is trimmed, so the last header
      # line abuts the closing fence (no stack of blank lines inside the block).
      md.should contain("Host: api.test\n```")
      md.should_not contain("\r\n\r\n")
    end
  end

  it "separates evidence headers from the body with exactly one blank line" do
    with_store do |store|
      req = Gori::Store::CapturedRequest.new(
        created_at: 0_i64, scheme: "https", host: "api.test", port: 443, method: "POST",
        target: "/login", http_version: "HTTP/1.1",
        head: "POST /login HTTP/1.1\r\nHost: api.test\r\nContent-Length: 9\r\n\r\n".to_slice,
        body: "user=root".to_slice, source: Gori::FlowSource::Kind::Proxy)
      fid = store.insert_flow(req)
      store.flush
      issues = [issue(1_i64, "creds in body", Gori::Store::Severity::High, "api.test", fid)]
      md = Gori::Issues::Export.markdown(issues, store, "demo")
      # one blank line between the last header and the body — not three
      md.should contain("Content-Length: 9\n\nuser=root")
      md.should_not contain("Content-Length: 9\n\n\nuser=root")
    end
  end

  it "is what the SARIF export wraps too — one module, so CLI and TUI can't drift" do
    # `gori run issues --format sarif --export PATH` and the TUI's Export → SARIF both go
    # through `Issues::Export.sarif` and both append the same missing trailing newline
    # (JSON::Builder emits none), so the two surfaces write byte-identical files.
    with_store do |store|
      issues = [issue(1_i64, "Reflected XSS", Gori::Store::Severity::High, "shop.test", nil,
        "encode on output")]
      content = Gori::Issues::Export.sarif(issues, store, "demo")
      content.ends_with?('\n').should be_false                      # …so both callers add one
      written = content.ends_with?('\n') ? content : "#{content}\n" # the shared write rule
      parsed = JSON.parse(written)
      parsed["runs"][0]["tool"]["driver"]["name"].as_s.should eq("gori")
      parsed["runs"][0]["results"][0]["properties"]["gori/project"].as_s.should eq("demo")
    end
  end

  # #1191: SARIF redacts credential headers unless opted in. `cmd_issues_list` opens a store
  # and writes to STDOUT, so — like `history --include-sensitive` — the forwarding is asserted
  # over the source: the flag is declared, and the SARIF emit site passes it fourth (without it
  # the export silently stays redacted whatever the operator asked for) and, unless it is set,
  # the project's redaction profile fifth — the body redaction the Markdown report already had.
  it "declares --include-sensitive and forwards it to the SARIF export" do
    src = File.read(File.join(__DIR__, "..", "..", "..", "src", "gori", "cli", "run", "issues.cr"))
    src.should contain("p.on(\"--include-sensitive\"")
    sites = src.scan(/Export\.sarif\((.*?\(store\))\)/m)
    sites.size.should eq(1)
    args = sites[0][1].split(',').map(&.strip)
    args.size.should eq(5)
    args[3].should eq("include_sensitive")
    args[4].should eq("include_sensitive ? nil : Redact::Policy.ambient(store)")
  end

  it "scrubs control bytes on the STDOUT path but keeps a file export verbatim" do
    # The Markdown report embeds attacker-controlled evidence bodies; printed to a TTY a
    # raw OSC could drive the terminal. `--export PATH` writes the bytes untouched — a
    # saved file is not a live terminal, and stripping would corrupt captured evidence.
    raw = "head\e]0;pwned\a\ntail\ttab"
    scrubbed = Gori::Issues::Export.scrub_controls(raw)
    scrubbed.should_not contain('\e')
    scrubbed.should_not contain('\a')
    scrubbed.should contain("\n") # structure preserved
    scrubbed.should contain("\ttab")
  end
end

describe "gori run issues delete --yes confirmation" do
  it "refuses without --yes" do
    err = Gori::CLI::Run.issue_delete_confirmation_error_for_spec([12_i64], false).not_nil!
    err.should contain("refusing to delete issue #12 without --yes")
    err.should contain("deleted issues cannot be recovered")
  end

  it "allows deletion with --yes" do
    Gori::CLI::Run.issue_delete_confirmation_error_for_spec([12_i64], true).should be_nil
  end

  it "declares --yes and -y in the delete option parser" do
    src = File.read(File.join(__DIR__, "..", "..", "..", "src", "gori", "cli", "run", "issues.cr"))
    body = src[/private def self\.cmd_issues_delete\(.*?\n      end\n/m]
    body.should contain("p.on(\"-y\", \"--yes\"")
    body.should contain("issue_delete_confirmation_error")
  end
end

# `--repeater` on create/update, at parity with MCP `repeater_id`: checked before the write,
# then linked through `Store#ensure_link` (an already-present link is success).
describe "gori run issues --repeater" do
  it "refuses a repeater id naming no session, and links one that exists" do
    with_store do |store|
      Gori::CLI::Run.issue_repeater_error(store, 77_i64).should eq("no repeater with id 77")
      Gori::CLI::Run.issue_repeater_error(store, nil).should be_nil
      rid = store.insert_repeater("https://a.test", "GET / HTTP/1.1\r\n\r\n".to_slice, false, true, nil, 0)
      Gori::CLI::Run.issue_repeater_error(store, rid).should be_nil
      iid = store.insert_issue("t", Gori::Store::Severity::Info, nil, nil)
      2.times { store.ensure_link(Gori::Store::LinkOwnerKind::Issue, iid, Gori::Store::LinkRefKind::Repeater, rid).should be_true }
    end
  end

  it "declares --repeater on both parsers and says --cvss sets the severity" do
    src = File.read(File.join(__DIR__, "..", "..", "..", "src", "gori", "cli", "run", "issues.cr"))
    src.scan(/p\.on\("--repeater=ID"/).size.should eq(2)
    src.should contain("without --severity it also sets the severity from the score")
  end
end

describe "gori run issues — query, count and several ids" do
  it "keeps only the matching writeups in JSON, Markdown and SARIF reports" do
    with_store do |store|
      store.insert_issue("meeting", Gori::Store::Severity::Low, "keep.test", nil, notes: "주간 일정")
      store.insert_issue("planning", Gori::Store::Severity::High, "skip.test", nil, notes: "keep.test " * 4096)
      filter = Gori::Issues::Filter.parse("host:keep.test")
      {:json, :markdown, :sarif}.each do |format|
        count, report = Gori::CLI::Run.issues_list_for_spec(store, filter, format)
        document, size = report
        {count, size}.should eq({1, 1})
        document.should contain("주간 일정")
        document.should_not contain("planning")
        document.should_not contain("keep.test keep.test")
      end
    end
  end

  it "counts and lists the same rows as the full report, without searching the body" do
    with_store do |store|
      store.insert_issue("weekly 회의", Gori::Store::Severity::High, "a.test", nil, "7.5", notes: "body only\0tail")
      store.insert_issue("weekly plan", Gori::Store::Severity::Low, "b.test", nil)
      all = store.issues
      [nil, "status:open sev:>=high", "cvss:>=7", "회의", "host:b.test", "body"].each do |query|
        filter = query.try { |q| Gori::Issues::Filter.parse(q) }
        expected = filter ? filter.apply(all) : all
        count, report = Gori::CLI::Run.issues_list_for_spec(store, filter)
        text, size = report
        count.should eq(expected.size)
        size.should eq(count)
        text.should eq(Gori::CLI::Run.issues_text_for_spec(expected))
      end

      _, report = Gori::CLI::Run.issues_list_for_spec(store, Gori::Issues::Filter.parse("title:회의"), :json)
      json, size = report
      size.should eq(1)
      JSON.parse(json)[0]["notes"].as_s.should eq("body only\0tail")
    end
  end

  it "opens a query on a field term or a group, and still refuses a bare first word as a verb" do
    Gori::CLI::Run.issues_verb_error("status:open").should be_nil
    Gori::CLI::Run.issues_verb_error("(sev:high").should be_nil
    Gori::CLI::Run.issues_verb_error("NOT").should be_nil # `NOT status:resolved`, the documented grammar
    Gori::CLI::Run.issues_verb_error("--format=json").should be_nil
    Gori::CLI::Run.issues_verb_error(nil).should be_nil
    # `issues remove 1` must not exit 0 having deleted nothing.
    err = Gori::CLI::Run.issues_verb_error("remove").not_nil!
    err.should contain("unknown subcommand 'remove'")
    err.should contain("pass -q 'remove'")
  end

  it "refuses --count beside what shapes a document" do
    Gori::CLI::Run.issues_count_clash(:text, nil, false).should be_nil
    Gori::CLI::Run.issues_count_clash(:json, nil, false).should be_nil
    Gori::CLI::Run.issues_count_clash(:markdown, nil, false).not_nil!.should contain("--format text or json")
    Gori::CLI::Run.issues_count_clash(:text, "r.md", false).not_nil!.should contain("--export")
    Gori::CLI::Run.issues_count_clash(:text, nil, true).not_nil!.should contain("--include-sensitive")
  end

  it "takes several ids only for the fields every issue can share" do
    Gori::CLI::Run.issues_batch_update_error(3, title: false, notes: false, flow: false, repeater: false).should be_nil
    Gori::CLI::Run.issues_batch_update_error(1, title: true, notes: true, flow: true, repeater: true).should be_nil
    err = Gori::CLI::Run.issues_batch_update_error(2, title: true, notes: true, flow: false, repeater: false).not_nil!
    err.should contain("--title, --notes name one issue")
  end

  it "names every id in a batch delete refusal" do
    Gori::CLI::Run.issue_delete_confirmation_error_for_spec([1_i64, 5_i64], false).not_nil!
      .should contain("2 issues (#1, #5) without --yes")
  end
end

# `--export -` wrote a file literally named `-`. It is STDOUT, with the count on STDERR so
# STDOUT is only the document.
describe "gori run issues --export -" do
  it "only adds a missing final newline and leaves piped bytes intact" do
    {"", "abc", "a\0b\n", "a\r\n", "a\n\n"}.each do |doc|
      stdout = IO::Memory.new
      Gori::CLI::Run.write_issues_report_for_spec(doc, "-", stdout, IO::Memory.new)
      stdout.to_s.should eq(doc.ends_with?('\n') ? doc : "#{doc}\n")
    end
  end

  it "writes the document to STDOUT and creates no file" do
    dir = File.tempname("issues-export")
    Dir.mkdir(dir)
    begin
      Dir.cd(dir) do
        stdout, stderr = IO::Memory.new, IO::Memory.new
        Gori::CLI::Run.write_issues_report_for_spec("# report", "-", stdout, stderr)
        stdout.to_s.should eq("# report\n")
        stderr.to_s.should contain("exported 2 issues → stdout")
        File.exists?("-").should be_false
      end
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end

describe "gori run issues --export PATH" do
  it "protects the source database and its sidecars, including ones not created yet" do
    root = File.tempname("issues-export")
    Dir.mkdir(root)
    begin
      Dir.cd(root) do
        project = Gori::Project.new("example", "project.db")
        File.write(project.db_path, "original")
        {"", "-wal", "-shm", "-journal", Gori::OpenLock::SUFFIX}.each do |suffix|
          path = "./project.db#{suffix}"
          expect_raises(IO::Error, /source project database/) do
            Gori::CLI::Run.write_issues_file_for_spec(path, project)
          end
          File.exists?(path).should eq(suffix.empty?)
        end
        if File.exists?("PROJECT.DB") # case-insensitive volume
          expect_raises(IO::Error, /source project database/) do
            Gori::CLI::Run.write_issues_file_for_spec("PROJECT.DB-WAL", project)
          end
          File.exists?("project.db-wal").should be_false
        else
          File.write("PROJECT.DB-WAL", "an unrelated existing report")
          Gori::CLI::Run.write_issues_file_for_spec("PROJECT.DB-WAL", project)
          File.read("PROJECT.DB-WAL").should eq("report\n")
        end
        File.read(project.db_path).should eq("original")
        File.write("project.db.json", "longer old document")
        Gori::CLI::Run.write_issues_file_for_spec("project.db.json", project)
        File.read("project.db.json").should eq("report\n")
      end
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "recognizes linked destinations before truncating them" do
    posix_only!("File.symlink needs Developer Mode")
    root = File.tempname("issues-export")
    Dir.mkdir(root)
    begin
      db = File.join(root, "project.db")
      project = Gori::Project.new("example", db)
      File.write(db, "original")
      alias_path = File.join(root, "report")
      File.link(db, alias_path)
      expect_raises(IO::Error, /source project database/) { Gori::CLI::Run.write_issues_file_for_spec(alias_path, project) }
      File.read(db).should eq("original")
      {"project.db-journal", db + "-journal"}.each do |journal|
        File.delete(alias_path)
        File.symlink(journal, alias_path)
        expect_raises(IO::Error, /source project database/) { Gori::CLI::Run.write_issues_file_for_spec(alias_path, project) }
        File.exists?(db + "-journal").should be_false
      end
    ensure
      FileUtils.rm_rf(root)
    end
  end
end
