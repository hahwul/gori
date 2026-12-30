require "./spec_helper"
require "compress/gzip"
require "json"
require "../src/gori/issues_export"

private def gzip(data : String) : Bytes
  io = IO::Memory.new
  Compress::Gzip::Writer.open(io) { |w| w.print(data) }
  io.to_slice
end

# Returns the markdown with every fenced code block removed, so anything left is
# "live" Markdown that a renderer would interpret structurally.
private def strip_fences(md : String) : String
  out = [] of String
  fence : String? = nil
  md.each_line do |line|
    stripped = line.strip
    if f = fence
      fence = nil if stripped == f # closing fence (bare backticks)
      next
    end
    if stripped.starts_with?("```")
      fence = stripped.gsub(/[^`]/, "") # the run of backticks that must close it
      next
    end
    out << line
  end
  out.join("\n")
end

describe Gori::Issues::Export do
  describe ".one_line" do
    it "collapses control characters so a value stays on one line" do
      Gori::Issues::Export.one_line("pwn\n## FAKE HEADING").should eq("pwn ## FAKE HEADING")
      Gori::Issues::Export.one_line("a\r\n\tb").should eq("a b")
      Gori::Issues::Export.one_line("  clean  ").should eq("clean")
    end

    it "does not raise on invalid UTF-8 (a captured target/host can carry a raw byte)" do
      # The PCRE `gsub` inside one_line raises ArgumentError on invalid UTF-8; without the
      # `.scrub` this crashed `gori run issues --format markdown/text`. Byte 0x80 → U+FFFD.
      out = Gori::Issues::Export.one_line(String.new(Bytes[0x61, 0x80, 0x62]))
      out.should_not be_empty
      out.valid_encoding?.should be_true
    end
  end

  describe ".scrub_controls" do
    it "strips terminal escape sequences (ESC/BEL/OSC/CSI, C0/C1) but preserves newlines and tabs" do
      # An OSC "set window title" (ESC ] 0 ; … BEL) printed raw to a TTY would drive the terminal.
      # scrub_controls removes the control BYTES (defanging the sequence) while keeping the note's
      # own newlines/tabs so a multi-line value stays intact.
      esc = 27.chr                             # ESC 0x1B
      bel = 7.chr                              # BEL 0x07 (OSC terminator)
      raw = "a#{esc}]0;INJECTED#{bel}b\r\n\tc" # ESC-introduced OSC + BEL, a bare CR, then \n\t
      out = Gori::Issues::Export.scrub_controls(raw)
      out.includes?(esc).should be_false  # ESC gone
      out.includes?(bel).should be_false  # BEL gone
      out.includes?('\r').should be_false # lone CR gone (cursor-overwrite defanged)
      out.should contain("INJECTED")      # the payload TEXT remains, only the control bytes go
      out.should contain("\n\tc")         # newline + tab preserved (multi-line structure intact)
    end

    it "leaves ordinary text untouched and does not raise on invalid UTF-8" do
      Gori::Issues::Export.scrub_controls("plain\nmulti-line\ttext").should eq("plain\nmulti-line\ttext")
      out = Gori::Issues::Export.scrub_controls(String.new(Bytes[0x61, 0x80, 0x62])) # invalid byte
      out.valid_encoding?.should be_true
    end

    it "drops C1, format and private-use characters alongside malformed bytes" do
      raw = "\0한\u007f\u009b🙂\u200d\ue000\n\t" + String.new(Bytes[0x80, 0x1b, 0xe2, 0x82])
      Gori::Issues::Export.scrub_controls(raw).should eq("한🙂\n\t���")
    end

    it "matches scrubbing then filtering characters across arbitrary byte runs" do
      rng = Random.new(712)
      128.times do |n|
        raw = String.new(Bytes.new(n) { rng.rand(256).to_u8 })
        expected = raw.scrub.delete { |ch| ch.control? && ch != '\n' && ch != '\t' }
        Gori::Issues::Export.scrub_controls(raw).should eq(expected)
      end
    end
  end

  describe ".json" do
    it "keeps long notes intact when escapes and replacement characters grow the document" do
      raw = ("회의\n\0\"\\\t" * 2048) + String.new(Bytes[0xff, 0xe2, 0x82])
      issue = Gori::Store::Issue.new(1_i64, 0_i64, 0_i64, "title", Gori::Store::Severity::Info, nil, nil, raw)
      json = Gori::Issues::Export.json([issue])
      JSON.parse(json)[0]["notes"].as_s.should eq(raw.scrub)
      Gori::Issues::Export.json([] of Gori::Store::Issue).should eq("[]")
    end

    it "scrubs a linked flow's url/label so the report stays valid UTF-8" do
      with_store do |store|
        # `target` is built by a plain `String.new` over the wire (h2 `:path` included), so a
        # raw 0x80 round-trips through SQLite into Links.resolve's `url`/`label`. Unscrubbed it
        # made Export.json's own return value invalid UTF-8 — and Serialize.issue delegates
        # this very array, so the same byte went out on an MCP JSON-RPC line.
        primary = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "http", host: "h.test", port: 80,
          method: "GET", target: "/a", http_version: "HTTP/1.1",
          head: "GET /a HTTP/1.1\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
        linked = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 2_i64, scheme: "http", host: "h.test", port: 80,
          method: "GET", target: String.new(Bytes[0x2f, 0x80, 0x61]), http_version: "HTTP/1.1",
          head: "GET /b HTTP/1.1\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
        iid = store.insert_issue("t", Gori::Store::Severity::Low, "h.test", primary)
        store.add_link(Gori::Store::LinkOwnerKind::Issue, iid, Gori::Store::LinkRefKind::Flow, linked)

        json = Gori::Issues::Export.json(store.issues, store)
        json.valid_encoding?.should be_true
        JSON.parse(json) # and it is still parseable
      end
    end

    it "keeps a linked flow's url on one line" do
      with_store do |store|
        primary = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "http", host: "h.test", port: 80,
          method: "GET", target: "/a", http_version: "HTTP/1.1",
          head: "GET /a HTTP/1.1\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
        linked = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 2_i64, scheme: "http", host: "h.test", port: 80,
          method: "GET", target: "/b\nX", http_version: "HTTP/1.1",
          head: "GET /b HTTP/1.1\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
        iid = store.insert_issue("t", Gori::Store::Severity::Low, "h.test", primary)
        store.add_link(Gori::Store::LinkOwnerKind::Issue, iid, Gori::Store::LinkRefKind::Flow, linked)

        link = JSON.parse(Gori::Issues::Export.json(store.issues, store))[0]["links"][0]
        link["url"].as_s.should_not contain('\n')
        link["label"].as_s.should_not contain('\n')
      end
    end
  end

  describe ".markdown" do
    it "keeps captured titles, hosts and URLs from being markup, and the operator's notes as written" do
      with_store do |store|
        target = "/a?q=![x](http://e.test/i.png)"
        flow = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "http", host: "h.test", port: 80, method: "GET", target: target,
          http_version: "HTTP/1.1", head: "GET #{target} HTTP/1.1\r\n\r\n".to_slice, body: nil,
          source: Gori::FlowSource::Kind::Proxy))
        issue = store.insert_issue("Server: <img src=//e.test>", Gori::Store::Severity::Low, "<b>.test", flow,
          notes: "See [the ticket](https://t.test/1).")
        store.freeze_evidence(issue, Gori::Evidence.from_flow(store.get_flow(flow).not_nil!))
        issues = store.issues
        md = Gori::Issues::Export.markdown(issues, store, "proj")
        named = Gori::Issues::Export.markdown(issues, store, "Acme ![x](http://evil.test/i.png)")
        named.should start_with("# Issues — Acme !\\[x\\](") # an imported archive names its own project
        md.should contain("## [low] Server: \\<img src=//e.test>\n")
        md.should contain("- **Host:** `<b>.test`\n")
        md.should contain("- **hist** `http://h.test#{target}` — GET h.test/a?q=!\\[x\\](http://e.test/i.png)")
        md.should contain("** GET `http://h.test#{target}` — hist")
        md.should contain("See [the ticket](https://t.test/1).")
        sarif = JSON.parse(Gori::Issues::Export.sarif(issues, store, "proj"))
        block = sarif["runs"][0]["results"][0]["message"]["markdown"].as_s
        block.should start_with("\n## [low] Server: \\<img src=//e.test>\n")
        block.should contain("`http://h.test#{target}`")
      end
    end

    it "redacts request and response credentials in reports and single-issue views" do
      with_store do |store|
        request = "GET / HTTP/1.1\r\nAuthorization: Bearer request-secret\r\n\tfolded-secret\nX-Api-Key: key-secret\rHost: example.test\r\n\r\n"
        response = "HTTP/1.1 200 OK\r\nSet-Cookie: session=response-secret; HttpOnly\r\n\r\n"
        id = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "https", host: "example.test", port: 443, method: "GET", target: "/",
          http_version: "HTTP/1.1", head: request.to_slice, source: Gori::FlowSource::Kind::Proxy))
        store.update_response(Gori::Store::CapturedResponse.new(flow_id: id, status: 200,
          head: response.to_slice, body: "Cookie: ordinary body text".to_slice))
        store.insert_issue("header evidence", Gori::Store::Severity::Low, "example.test", id)
        issues = store.issues
        reports = {Gori::Issues::Export.markdown(issues, store, "proj"), Gori::Issues::Export.issue_markdown(issues.first, store)}
        reports.each do |report|
          %w[request-secret folded-secret key-secret response-secret].each { |secret| report.should_not contain(secret) }
          report.should contain("Authorization: [REDACTED]\r\n\t[REDACTED]\nX-Api-Key: [REDACTED]\rHost: example.test")
          report.should contain("Set-Cookie: session=[REDACTED]; HttpOnly")
          report.should contain("Cookie: ordinary body text")
        end
        stored = store.get_flow(id).not_nil!
        String.new(stored.request_head).should eq(request)
        String.new(stored.response_head.not_nil!).should eq(response)
      end
    end

    it "caps the rendered headers when redaction expands their values" do
      with_store do |store|
        request = "GET / HTTP/1.1\r\n" + "Cookie: x\r\n" * 4096 + "\r\n"
        id = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "https", host: "example.test", port: 443, method: "GET", target: "/",
          http_version: "HTTP/1.1", head: request.to_slice, source: Gori::FlowSource::Kind::Proxy))
        store.insert_issue("bounded headers", Gori::Store::Severity::Low, "example.test", id)
        report = Gori::Issues::Export.issue_markdown(store.issues.first, store)
        head = report.split("```http\n").last
        head.should contain("[… headers truncated,")
        head.split("\n\n[… headers truncated,").first.bytesize.should be <= Gori::Issues::Export::EVIDENCE_CAP
      end
    end

    # The primary flow is the FIRST bullet of `### Related` and appears exactly once. There is
    # no `- **Flow:**` line above the list any more: a report reader asking what backs a
    # finding was being answered twice, in two spellings, one of them above the list of the
    # other. The fenced request/response still come from this flow — it is the report's
    # evidence, and which row it belongs to is the first one.
    it "names the primary flow once, as the first Related bullet" do
      with_store do |store|
        primary = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "https", host: "h.test", port: 443,
          method: "GET", target: "/login", http_version: "HTTP/1.1",
          head: "GET /login HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice, source: Gori::FlowSource::Kind::Proxy))
        extra = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 2_i64, scheme: "https", host: "h.test", port: 443,
          method: "GET", target: "/admin", http_version: "HTTP/1.1",
          head: "GET /admin HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice, source: Gori::FlowSource::Kind::Proxy))
        store.update_response(Gori::Store::CapturedResponse.new(
          flow_id: primary, status: 200, head: "HTTP/1.1 200 OK\r\n\r\n".to_slice,
          body: "ok".to_slice, reason: "OK", content_type: "text/plain", duration_us: 1_i64))
        iid = store.insert_issue("auth bypass", Gori::Store::Severity::High, "h.test", primary)
        store.add_link(Gori::Store::LinkOwnerKind::Issue, iid, Gori::Store::LinkRefKind::Flow, extra)

        md = Gori::Issues::Export.markdown(store.issues, store, "proj")
        md.should_not contain("**Flow:**")
        related = md.lines.skip_while { |l| l != "### Related" }.select(&.starts_with?("- **"))
        related.size.should eq(2)
        related[0].should eq("- **hist** https://h.test/login — GET h.test/login")
        related[1].should eq("- **hist** https://h.test/admin — GET h.test/admin")
        md.scan("h.test/login —").size.should eq(1)
        # The evidence fences are still the primary's bytes.
        md.should contain("### Request")
        md.should contain("GET /login HTTP/1.1")
      end
    end

    # An issue filed before the entity_links migration still names its flow: the bullet is
    # rebuilt from `issues.flow_id` rather than left out of the report.
    it "keeps the primary bullet when the link row is missing" do
      with_store do |store|
        fid = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "https", host: "h.test", port: 443,
          method: "GET", target: "/legacy", http_version: "HTTP/1.1",
          head: "GET /legacy HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice, source: Gori::FlowSource::Kind::Proxy))
        iid = store.insert_issue("old", Gori::Store::Severity::Low, "h.test", fid)
        link = store.list_links(Gori::Store::LinkOwnerKind::Issue, iid)[0]
        store.remove_link(link.owner_kind, link.owner_id, link.ref_kind, link.ref_id).should be_true

        md = Gori::Issues::Export.markdown(store.issues, store, "proj")
        md.should contain("### Related")
        md.should contain("- **hist** https://h.test/legacy — GET h.test/legacy")
      end
    end

    # The project's redaction profile reaches the embedded evidence, as it does `show` and MCP.
    it "sanitizes the embedded bodies through the redaction matcher it is handed" do
      with_store do |store|
        id = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "http", host: "h.test", port: 80,
          method: "POST", target: "/login", http_version: "HTTP/1.1",
          head: "POST /login HTTP/1.1\r\nHost: h.test\r\nContent-Type: application/json\r\n\r\n".to_slice,
          body: %({"password":"hunter2"}).to_slice, source: Gori::FlowSource::Kind::Proxy))
        store.insert_issue("weak login", Gori::Store::Severity::High, "h.test", id)

        Gori::Issues::Export.markdown(store.issues, store, "proj").should contain("hunter2")
        salt = Gori::Redact.salt
        Gori::Redact.salt = "spec-salt"
        begin
          md = Gori::Issues::Export.markdown(store.issues, store, "proj",
            Gori::Redact::Matcher.new(Gori::Redact::DEFAULT_PROFILE))
        ensure
          Gori::Redact.salt = salt
        end
        md.should_not contain("hunter2")
        md.should contain("POST /login HTTP/1.1")
      end
    end

    it "keeps an attacker-controlled body (``` + headings) inside its code fence" do
      with_store do |store|
        id = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "http", host: "h.test", port: 80,
          method: "POST", target: "/", http_version: "HTTP/1.1",
          head: "POST / HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
        # Body tries to break out of the ```http fence and inject a heading.
        evil = "```\n## INJECTED HEADING\n```\nmore".to_slice
        store.update_response(Gori::Store::CapturedResponse.new(
          flow_id: id, status: 200, head: "HTTP/1.1 200 OK\r\n\r\n".to_slice,
          body: evil, reason: "OK", content_type: "text/plain", duration_us: 1_i64))
        store.insert_issue("pwn\n## FAKE TITLE HEADING", Gori::Store::Severity::High, "h.test", id)

        md = Gori::Issues::Export.markdown(store.issues, store, "proj")

        # Body must be fenced with >3 backticks so its own ``` lines can't close it.
        md.should contain("````http")
        # With fences removed, no injected heading survives as live Markdown.
        live = strip_fences(md)
        live.should_not contain("INJECTED HEADING")
        # The newline in the title is collapsed — no fake "## FAKE TITLE HEADING" heading.
        live.lines.any? { |l| l.starts_with?("## FAKE TITLE HEADING") }.should be_false
        live.should contain("## [high] pwn ## FAKE TITLE HEADING") # one real heading line
      end
    end

    it "does not drop a valid-UTF-8 body that truncation splits mid-codepoint" do
      with_store do |store|
        id = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "http", host: "h.test", port: 80,
          method: "GET", target: "/", http_version: "HTTP/1.1",
          head: "GET / HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
        cap = Gori::Issues::Export::EVIDENCE_CAP
        # Pad so a 3-byte char straddles the cap boundary: body[0, cap] ends mid-codepoint,
        # which used to make the slice's valid_encoding? false → whole body dropped as binary.
        big = ("a" * (cap - 1)) + "한" # 65535 ASCII + a 3-byte UTF-8 char → the cut splits it
        store.update_response(Gori::Store::CapturedResponse.new(
          flow_id: id, status: 200, head: "HTTP/1.1 200 OK\r\n\r\n".to_slice,
          body: big.to_slice, reason: "OK", content_type: "text/plain", duration_us: 1_i64))
        store.insert_issue("big utf8 body", Gori::Store::Severity::High, "h.test", id)

        md = Gori::Issues::Export.markdown(store.issues, store, "proj")
        md.should_not contain("binary body omitted") # the valid text must NOT be dropped
        md.should contain("body truncated")          # it's shown (truncated), not omitted
      end
    end

    it "preserves a multibyte character ending exactly at the evidence cap" do
      with_store do |store|
        id = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "http", host: "h.test", port: 80,
          method: "GET", target: "/", http_version: "HTTP/1.1",
          head: "GET / HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
        cap = Gori::Issues::Export::EVIDENCE_CAP
        prefix = "a" * (cap - "한".bytesize) + "한"
        store.update_response(Gori::Store::CapturedResponse.new(
          flow_id: id, status: 200, head: "HTTP/1.1 200 OK\r\n\r\n".to_slice,
          body: (prefix + "outside the cap").to_slice, reason: "OK", content_type: "text/plain", duration_us: 1_i64))
        store.insert_issue("big utf8 body", Gori::Store::Severity::High, "h.test", id)

        md = Gori::Issues::Export.markdown(store.issues, store, "proj")
        md.includes?("aa한\n\n[… body truncated").should be_true
      end
    end

    it "still shows the readable prefix when an invalid byte is deeper than the cap" do
      with_store do |store|
        id = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "http", host: "h.test", port: 80,
          method: "GET", target: "/", http_version: "HTTP/1.1",
          head: "GET / HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
        cap = Gori::Issues::Export::EVIDENCE_CAP
        # Valid ASCII through the cap, then a stray 0xFF byte DEEPER than the cap. The slice
        # (first `cap` bytes) is valid text, so the readable prefix must still be shown —
        # checking the whole body would wrongly call it binary.
        body = ("a" * cap).to_slice + Bytes[0xFF_u8] + ("bbbbb").to_slice
        store.update_response(Gori::Store::CapturedResponse.new(
          flow_id: id, status: 200, head: "HTTP/1.1 200 OK\r\n\r\n".to_slice,
          body: body, reason: "OK", content_type: "text/plain", duration_us: 1_i64))
        store.insert_issue("deep invalid byte", Gori::Store::Severity::High, "h.test", id)

        md = Gori::Issues::Export.markdown(store.issues, store, "proj")
        md.should_not contain("binary body omitted")
        md.should contain("body truncated")
      end
    end

    it "marks a request body truncated before the report was generated" do
      with_store do |store|
        id = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "http", host: "h.test", port: 80,
          method: "POST", target: "/", http_version: "HTTP/1.1",
          head: "POST / HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice,
          body: "request prefix".to_slice, body_truncated: true, body_size: 100_i64,
          source: Gori::FlowSource::Kind::Proxy))
        store.insert_issue("short captured request", Gori::Store::Severity::Low, "h.test", id)

        md = Gori::Issues::Export.markdown(store.issues, store, "proj")
        md.should contain("request prefix\n\n[… body truncated or omitted before export …]")
      end
    end

    it "decodes a gzip Content-Encoding body instead of dropping it as binary" do
      with_store do |store|
        id = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "http", host: "h.test", port: 80,
          method: "GET", target: "/", http_version: "HTTP/1.1",
          head: "GET / HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
        store.update_response(Gori::Store::CapturedResponse.new(
          flow_id: id, status: 200,
          head: "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\n\r\n".to_slice,
          body: gzip("gzip-body-marker-XYZ123"), reason: "OK", content_type: "application/json", duration_us: 1_i64))
        store.insert_issue("gzip evidence", Gori::Store::Severity::Low, "h.test", id)

        md = Gori::Issues::Export.markdown(store.issues, store, "proj")
        md.should contain("gzip-body-marker-XYZ123")
        md.should_not contain("binary body omitted")
      end
    end

    it "de-chunks a Transfer-Encoding: chunked body instead of embedding wire framing" do
      with_store do |store|
        id = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "http", host: "h.test", port: 80,
          method: "GET", target: "/", http_version: "HTTP/1.1",
          head: "GET / HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
        # "5\r\nhello\r\n0\r\n\r\n" — a single 5-byte chunk, then the terminator.
        chunked = "5\r\nhello\r\n0\r\n\r\n".to_slice
        store.update_response(Gori::Store::CapturedResponse.new(
          flow_id: id, status: 200,
          head: "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n".to_slice,
          body: chunked, reason: "OK", content_type: "text/plain", duration_us: 1_i64))
        store.insert_issue("chunked evidence", Gori::Store::Severity::Low, "h.test", id)

        md = Gori::Issues::Export.markdown(store.issues, store, "proj")
        md.should contain("\nhello\n") # the decoded body, on its own line inside the fence
        md.should_not contain("5\r\nhello")
        md.should_not contain("0\r\n\r\n")
      end
    end

    it "collapses the host field so a fence/newline can't open a runaway block" do
      with_store do |store|
        store.insert_issue("clean title", Gori::Store::Severity::Low,
          "evil.test\n```\n## INJECTED VIA HOST", nil)
        md = Gori::Issues::Export.markdown(store.issues, store, "proj")
        # host collapses to one line: the ``` is inline (not its own fence line) and
        # the "## INJECTED" never becomes a heading.
        md.lines.count { |l| l.strip == "```" }.should eq(0)
        md.lines.any? { |l| l.starts_with?("## INJECTED") }.should be_false
        md.should contain("- **Host:** ````evil.test ``` ## INJECTED VIA HOST````")
      end
    end

    it "does not raise on a multi-line notes field with an invalid UTF-8 byte, and keeps its newlines" do
      # Bug: title/host were routed through one_line (which scrubs), but the notes line
      # (`io << f.notes` directly) was not — the ONE field markdown's own .scrub convention
      # missed. notes is multi-line by design, so it needs a bare scrub, not one_line.
      with_store do |store|
        id = store.insert_issue("clean title", Gori::Store::Severity::Low, "clean.host", nil)
        store.update_issue(id, notes: String.new(Bytes[0x6c, 0x31, 0xff, 0x0a, 0x6c, 0x32])) # "l1\xFF\nl2"

        md = Gori::Issues::Export.markdown(store.issues, store, "proj")
        md.valid_encoding?.should be_true
        md.should contain("l1�\nl2") # newline preserved, invalid byte scrubbed to U+FFFD
      end
    end
    it "demotes a heading in the notes below the issue's own, but not inside a code fence" do
      with_store do |store|
        id = store.insert_issue("clean title", Gori::Store::Severity::Low, "clean.host", nil)
        store.update_issue(id, notes: "## Repro\n1. send it\n```\n# shell comment\n```\n##### deep\n# top\n#nohash")
        md = Gori::Issues::Export.markdown(store.issues, store, "proj")
        md.lines.count(&.starts_with?("## ")).should eq(1) # the issue's own heading only
        md.should contain("\n##### Repro\n")
        md.should contain("\n# shell comment\n") # fenced: untouched
        md.should contain("\n###### deep\n")
        md.should contain("\n#### top\n") # below the issue's ### sections
        md.should contain("\n#nohash")    # not a heading
      end
    end

    it "keeps a fence open past a fence line that carries an info string" do
      with_store do |store|
        id = store.insert_issue("t", Gori::Store::Severity::Low, "h", nil)
        store.update_issue(id, notes: "```\n```python\n# still code\n```\n## after")
        md = Gori::Issues::Export.markdown(store.issues, store, "proj")
        md.should contain("\n# still code\n")
        md.should contain("\n##### after")
      end
    end

    it "closes an unfinished notes fence before the next issue" do
      with_store do |store|
        id = store.insert_issue("first", Gori::Store::Severity::High, nil, nil)
        store.update_issue(id, notes: "````sh\n# notes code")
        store.insert_issue("next", Gori::Store::Severity::Low, nil, nil)

        md = Gori::Issues::Export.markdown(store.issues, store, "proj")
        md.should contain("\n````sh\n# notes code\n````\n\n## [low] next\n")
      end
    end

    it "preserves the opener's indentation and fence length in the closing line" do
      notes = "Example\n\n  ~~~~ `info`\n  ~~~\n  ~~~~\u00a0\n  # code\n"
      Gori::Issues::Export.demote_note_headings(notes).should eq(notes + "  ~~~~")
    end

    it "leaves fence-like lines in a list item or HTML block alone" do
      ["- Example\n  ~~~\n  code\n\nAs prose\n", "<div>\n```\n\nAs prose\n"].each do |notes|
        Gori::Issues::Export.demote_note_headings(notes).should eq(notes)
      end
    end

    it "closes an unindented top-level fence after a list" do
      notes = "- Example\n\n```\n# code"
      Gori::Issues::Export.demote_note_headings(notes).should eq(notes + "\n```")
    end

    it "demotes headings after an invalid backtick opener" do
      notes = "``` info `inline code`\n## Notes heading"
      Gori::Issues::Export.demote_note_headings(notes).should eq("``` info `inline code`\n##### Notes heading")
    end

    it "neutralizes terminal escape sequences in an issue's notes field (markdown printed to a TTY)" do
      # notes routes through scrub_controls: an OSC "set window title" (ESC ] 0 ; … BEL) embedded
      # in a notes field would otherwise reach the terminal when `gori run issues --format markdown`
      # prints the report to STDOUT. The payload TEXT survives (defanged); the ESC/BEL bytes go.
      with_store do |store|
        id = store.insert_issue("clean title", Gori::Store::Severity::Low, "clean.host", nil)
        store.update_issue(id, notes: "before#{27.chr}]0;pwn#{7.chr}after")

        md = Gori::Issues::Export.markdown(store.issues, store, "proj")
        md.includes?(27.chr).should be_false # ESC stripped
        md.includes?(7.chr).should be_false  # BEL stripped
        md.should contain("before")
        md.should contain("pwn") # payload text remains, defanged
        md.should contain("after")
      end
    end
  end

  describe ".json" do
    it "does not raise and stays valid UTF-8 when title/host/notes carry a raw invalid byte" do
      # Unlike .markdown's one_line() convention, .json wrote these fields straight into
      # JSON::Builder, which performs NO UTF-8 validation — an invalid byte (e.g. a captured
      # h2 :authority) passed straight through to `gori run issues --format json`.
      with_store do |store|
        id = store.insert_issue(String.new(Bytes[0x62, 0x61, 0x64, 0xff, 0x74]), # "bad\xFFt"
          Gori::Store::Severity::High, String.new(Bytes[0x68, 0xff, 0x6f]),      # "h\xFFo"
          nil        )
        store.update_issue(id, notes: String.new(Bytes[0x6e, 0x31, 0xff, 0x0a, 0x6e, 0x32])) # "n1\xFF\nn2"

        json_out = Gori::Issues::Export.json(store.issues, store)
        json_out.valid_encoding?.should be_true
        parsed = JSON.parse(json_out) # would raise on malformed JSON; also proves it's parseable
        issue = parsed.as_a.first
        issue["title"].as_s.valid_encoding?.should be_true
        issue["host"].as_s.valid_encoding?.should be_true
        issue["notes"].as_s.valid_encoding?.should be_true
        issue["notes"].as_s.lines.size.should eq(2) # notes keeps its newline (scrub, not one_line)
      end
    end

    it "emits null for a nil host, not the string 'null'" do
      with_store do |store|
        store.insert_issue("t", Gori::Store::Severity::Info, nil, nil)
        parsed = JSON.parse(Gori::Issues::Export.json(store.issues, store))
        parsed.as_a.first["host"].raw.should be_nil
      end
    end

    it "emits null in JSON and dash in markdown for an empty or blank host" do
      with_store do |store|
        store.insert_issue("t", Gori::Store::Severity::Info, "", nil)
        parsed = JSON.parse(Gori::Issues::Export.json(store.issues, store))
        parsed.as_a.first["host"].raw.should be_nil

        md = Gori::Issues::Export.markdown(store.issues, store, "proj")
        md.should contain("- **Host:** —\n")
      end
    end

    it "includes CVSS in markdown and json exports" do
      with_store do |store|
        store.insert_issue("SQLi", Gori::Store::Severity::Critical, "app.test", nil,
          cvss: "CVSS:3.1/AV:N/AC:L/PR:N/UI:N/S:U/C:H/I:H/A:H")

        md = Gori::Issues::Export.markdown(store.issues, store, "proj")
        md.should contain("- **CVSS:** 9.8 (CVSS:3.1/AV:N/AC:L/PR:N/UI:N/S:U/C:H/I:H/A:H)")

        json_out = Gori::Issues::Export.json(store.issues, store)
        parsed = JSON.parse(json_out).as_a.first
        parsed["cvss"].as_s.should eq("CVSS:3.1/AV:N/AC:L/PR:N/UI:N/S:U/C:H/I:H/A:H")
        parsed["cvss_score"].as_f.should eq(9.8)
      end
    end
  end

  describe "frozen evidence (#1038)" do
    it "keeps shared evidence, selected order and links across report chunks" do
      with_store do |store|
        flow = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "https", host: "h.test", port: 443,
          method: "GET", target: "/calendar", http_version: "HTTP/1.1",
          head: "GET /calendar HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice, body: nil,
          source: Gori::FlowSource::Kind::Proxy))
        one, two, hidden, plain = ["one", "two", "hidden", "plain"].map do |title|
          store.insert_issue(title, Gori::Store::Severity::Low, nil, nil)
        end
        snap = Gori::Evidence.from_flow(store.get_flow(flow).not_nil!)
        copy, status = store.freeze_evidence(one, snap, link: true)
        status.ok?.should be_true
        store.link_evidence(copy, two).should be_true
        store.link_evidence(copy, hidden).should be_true

        rows = store.issues.index_by(&.id)
        selected = [rows[two], rows[one], rows[plain]]
        expected = selected.map { |issue| JSON.parse(Gori::Issues::Export.issue_json(issue, store)) }
        got = JSON.parse(Gori::Issues::Export.json(selected, store)).as_a
        got.should eq(expected)
        got.first["evidence"][0]["issue_ids"].as_a.map(&.as_i64).should eq([one, two, hidden])
        got[1]["links"][0]["ref_id"].as_i64.should eq(flow)
        got.last["evidence"].as_a.should be_empty

        # Put the second reference to the same copy in the next chunk.
        across = [rows[two]] + Array.new(Gori::Store::ID_CHUNK - 1, rows[plain]) + [rows[one]]
        result = JSON.parse(Gori::Issues::Export.json(across, store)).as_a
        result.size.should eq(across.size)
        result.first.should eq(expected.first)
        result.last.should eq(expected[1])
        md = Gori::Issues::Export.markdown(across, store, "calendar")
        md.scan("**evidence ##{copy}**").size.should eq(2)
        md.scan("gori run evidence show").size.should eq(1)
        md.should_not contain("hidden")
      end
    end

    it "lists each copy's provenance and hashes in Markdown and JSON, never its bytes" do
      with_store do |store|
        fid = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "https", host: "h.test", port: 443,
          method: "POST", target: "/login", http_version: "HTTP/1.1",
          head: "POST /login HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice, body: "u=a".to_slice,
          source: Gori::FlowSource::Kind::Proxy))
        store.update_response(Gori::Store::CapturedResponse.new(
          fid, 200, "HTTP/1.1 200 OK\r\n\r\n".to_slice, "SECRET-BODY".to_slice, duration_us: 5_i64))
        iid = store.insert_issue("t", Gori::Store::Severity::Low, "h.test", nil)
        snap = Gori::Evidence.from_flow(store.get_flow(fid).not_nil!)
        eid, _ = store.freeze_evidence(iid, snap)
        store.delete_flows([fid]).should be_true # the copy must not need the source

        md = Gori::Issues::Export.markdown(store.issues, store, "proj")
        md.should contain("### Frozen evidence")
        md.should contain("- **evidence ##{eid}** POST https://h.test/login — hist ##{fid} (deleted) · ")
        md.should contain("`gori run evidence show #{eid}`")
        md.should contain(" · 200 · #{snap.bytes} bytes · sha256 req #{snap.request_sha256} res #{snap.response_sha256}")
        md.should_not contain("SECRET-BODY")

        ev = JSON.parse(Gori::Issues::Export.json(store.issues, store))[0]["evidence"][0]
        ev["id"].as_i64.should eq(eid)
        ev["source_kind"].as_s.should eq("flow")
        ev["source_id"].as_i64.should eq(-fid)
        ev["source_detached"].as_bool.should be_true
        ev["method"].as_s.should eq("POST")
        ev["url"].as_s.should eq("https://h.test/login")
        ev["status"].as_i.should eq(200)
        ev["request_sha256"].as_s.should eq(snap.request_sha256)
        ev["response_sha256"].as_s.should eq(snap.response_sha256)
        ev["bytes"].as_i64.should eq(snap.bytes)
        Gori::Issues::Export.json(store.issues, store).should_not contain("SECRET-BODY")
      end
    end

    it "prints the lookup hint once across issues, even if the first has no copies" do
      with_store do |store|
        plain = store.insert_issue("no copies", Gori::Store::Severity::Low, nil, nil)
        first = store.insert_issue("first copy", Gori::Store::Severity::Low, nil, nil)
        second = store.insert_issue("second copy", Gori::Store::Severity::Low, nil, nil)
        first_copy = nil
        [first, second].each_with_index do |issue, index|
          fid = store.insert_flow(Gori::Store::CapturedRequest.new(
            created_at: index.to_i64, scheme: "https", host: "h.test", port: 443,
            method: "GET", target: "/", http_version: "HTTP/1.1",
            head: "GET / HTTP/1.1\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
          store.update_response(Gori::Store::CapturedResponse.new(
            fid, 200, "HTTP/1.1 200 OK\r\n\r\n".to_slice, "revision #{index}".to_slice, duration_us: 1_i64))
          snap = Gori::Evidence.from_flow(store.get_flow(fid).not_nil!)
          eid, _ = store.freeze_evidence(issue, snap)
          first_copy ||= eid
          store.delete_flows([fid]).should be_true
          Gori::Issues::Export.issue_markdown(store.get_issue(issue).not_nil!, store).should contain("`gori run evidence show #{eid}`")
        end
        issues = [plain, first, second].map { |id| store.get_issue(id).not_nil! }
        md = Gori::Issues::Export.markdown(issues, store, "proj")
        md.scan("gori run evidence show").size.should eq(1)
        md.should contain("`gori run evidence show #{first_copy}`")
        md.scan("**evidence #").size.should eq(2)
      end
    end

    it "emits an empty array and no section for an issue with nothing frozen" do
      with_store do |store|
        store.insert_issue("t", Gori::Store::Severity::Low, nil, nil)
        md = Gori::Issues::Export.markdown(store.issues, store, "proj")
        md.should_not contain("Frozen evidence")
        md.should_not contain("gori run evidence show")
        JSON.parse(Gori::Issues::Export.json(store.issues, store))[0]["evidence"].as_a.should be_empty
      end
    end
  end
end

describe "Gori::Issues::Export.issue_markdown" do
  it "is the report's own block for that issue (`gori run issues show`)" do
    with_store do |store|
      id = store.insert_issue("SQLi", Gori::Store::Severity::High, "api.test", nil, notes: "the body")
      issue = store.get_issue(id).not_nil!
      block = Gori::Issues::Export.issue_markdown(issue, store)
      block.should contain("## [high] SQLi")
      block.should contain("the body")
      Gori::Issues::Export.markdown([issue], store, "p").should contain(block)
    end
  end
end

describe Gori::Issues::Export do
  it "uses the same cleaned bytes for report notes and Markdown fences" do
    raw = "a\r\n\x00\xff\t한\e"
    cleaned = Gori::Issues::Export.scrub_controls(raw)
    cleaned.should eq("a\n�\t한")
    Gori::Markdown.block(raw).should contain(cleaned)
  end
end
