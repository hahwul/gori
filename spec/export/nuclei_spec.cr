require "../spec_helper"
require "compress/gzip"
require "yaml"

private alias Nuclei = Gori::Export::Nuclei

private TARGET = "https://h.test"

private def meta(title = "SQL injection in search", severity = "high", description = "") : Nuclei::Meta
  Nuclei::Meta.new(issue_id: 12_i64, title: title, severity: severity, description: description)
end

private def check(wire : String, status = Nuclei::Status.new(500, 500), body : String? = nil,
                  word : String? = nil, head : String = "HTTP/1.1 500 Internal Server Error\r\n\r\n") : Nuclei::Check
  Nuclei::Check.new(wire: wire, target: TARGET, status: status, response_head: head.to_slice,
    response_body: body.try(&.to_slice), word: word)
end

private def render(wire : String, **opts) : Nuclei::Template
  t = Nuclei.render(meta, check(wire, **opts))
  t.should be_a(Nuclei::Template)
  t.as(Nuclei::Template)
end

private def parsed(t : Nuclei::Template) : YAML::Any
  YAML.parse(t.document)
end

private def raw_of(t : Nuclei::Template) : String
  parsed(t)["http"][0]["raw"][0].as_s
end

# The documented transform back to wire bytes: head line breaks LF → CRLF, body verbatim.
private def unraw(raw : String) : String
  head, body = raw.split("\n\n", 2)
  head.gsub("\n", "\r\n") + "\r\n\r\n" + body
end

private def gzip(s : String) : Bytes
  io = IO::Memory.new
  Compress::Gzip::Writer.open(io, &.print(s))
  io.to_slice
end

describe Gori::Export::Nuclei do
  it "writes a template with the request in raw form and a status matcher" do
    t = render("GET /search?q=%27 HTTP/1.1\r\nHost: h.test\r\nAccept: */*\r\n\r\n")
    doc = parsed(t)
    doc.as_h.keys.map(&.as_s).should eq(%w[id info http])
    doc["id"].as_s.should eq("gori-issue-12-sql-injection-in-search")
    doc["info"]["name"].as_s.should eq("SQL injection in search")
    doc["info"]["severity"].as_s.should eq("high")
    doc["info"]["author"].as_s.should eq("gori")
    raw_of(t).should eq("GET /search?q=%27 HTTP/1.1\nHost: {{Hostname}}\nAccept: */*\n\n")
    doc["http"][0]["matchers"].as_a.size.should eq(1)
    doc["http"][0]["matchers"][0]["type"].as_s.should eq("status")
    doc["http"][0]["matchers"][0]["status"].as_a.map(&.as_i).should eq([500])
  end

  it "round-trips the captured bytes apart from the templated authority" do
    wire = "POST /api HTTP/1.1\r\nHost: h.test:443\r\nContent-Type: application/json\r\nContent-Length: 13\r\n\r\n{\"a\":\"b\\nc\"}\n"
    unraw(raw_of(render(wire))).should eq(wire.sub("h.test:443", "{{Hostname}}"))
  end

  it "keeps a body with CRLF and control bytes exact" do
    wire = "POST /up HTTP/1.1\r\nHost: h.test\r\n\r\n--b\r\nx\u0001\ty \r\n--b--\r\n"
    unraw(raw_of(render(wire))).should eq(wire.sub("Host: h.test", "Host: {{Hostname}}"))
  end

  # libyaml (YAML 1.1) would put these in a literal block as line breaks; a YAML 1.2 parser
  # reads them as text, indentation included. Escaped, both parsers agree.
  it "escapes the codepoints YAML 1.1 and 1.2 read differently" do
    {'\u2028', '\u2029', '\u0085', '\uFEFF'}.each do |c|
      wire = "POST / HTTP/1.1\r\nHost: h.test\r\n\r\na#{c}b"
      t = render(wire)
      unraw(raw_of(t)).should eq(wire.sub("Host: h.test", "Host: {{Hostname}}"))
      t.document.should_not contain(c)
    end
  end

  it "keeps a folded Host, or one with trailing whitespace, verbatim" do
    raw_of(render("GET / HTTP/1.1\r\nHost: h.test\r\n x\r\nA: 1\r\n\r\n")).should contain("Host: h.test\n x\n")
    raw_of(render("GET / HTTP/1.1\r\nHost: h.test \r\n\r\n")).should contain("Host: h.test \n")
  end

  it "refuses a head that does not end in CRLF CRLF" do
    {"GET / HTTP/1.1\r\nHost: h.test\n\n", "GET / HTTP/1.1\r\nHost: h.test\n\r\nbody", "GET / HTTP/1.1\r\nHost: h.test\r\n"}.each do |wire|
      Nuclei.render(meta, check(wire)).as(String).should contain("CRLF CRLF")
    end
  end

  it "keeps a Host that names another authority verbatim" do
    raw_of(render("GET / HTTP/1.1\r\nHost: evil.test\r\n\r\n")).should contain("Host: evil.test\n")
  end

  it "templates an absolute-form target only when it names the target" do
    raw_of(render("GET https://h.test/a?b HTTP/1.1\r\nHost: h.test\r\n\r\n")).should start_with("GET {{RootURL}}/a?b HTTP/1.1\n")
    raw_of(render("GET http://other.test/a HTTP/1.1\r\nHost: h.test\r\n\r\n")).should start_with("GET http://other.test/a HTTP/1.1\n")
    raw_of(render("GET http://h.test:443/a HTTP/1.1\r\nHost: h.test\r\n\r\n")).should start_with("GET http://h.test:443/a HTTP/1.1\n")
    raw_of(render("GET https://other.test/a HTTP/1.1\r\nHost: h.test\r\n\r\n")).should start_with("GET https://other.test/a HTTP/1.1\n")
    raw_of(render("GET HTTPS://h.test/a HTTP/1.1\r\nHost: h.test\r\n\r\n")).should start_with("GET {{RootURL}}/a HTTP/1.1\n")
  end

  it "drops gori's synthesized h2 markers and proxy-only headers with their continuations" do
    raw = raw_of(render("GET / HTTP/2\r\nHost: h.test\r\nX-Gori-Trailers: a\r\n b\r\nProxy-Connection: keep-alive\r\nA: 1\r\n\r\n"))
    raw.should eq("GET / HTTP/2\nHost: {{Hostname}}\nA: 1\n\n")
  end

  it "writes a status range as a dsl matcher" do
    t = render("GET / HTTP/1.1\r\nHost: h.test\r\n\r\n", status: Nuclei::Status.new(200, 299))
    m = parsed(t)["http"][0]["matchers"][0]
    m["type"].as_s.should eq("dsl")
    m["dsl"][0].as_s.should eq("status_code >= 200 && status_code <= 299")
  end

  describe "the word matcher" do
    wire = "GET /u HTTP/1.1\r\nHost: h.test\r\n\r\n"

    it "is added when the recorded string occurs in the stored response" do
      t = render(wire, body: %({"role":"admin"}), word: "admin")
      ms = parsed(t)["http"][0]["matchers"]
      parsed(t)["http"][0]["matchers-condition"].as_s.should eq("and")
      ms[1]["type"].as_s.should eq("word")
      ms[1]["words"].as_a.map(&.as_s).should eq(["admin"])
      t.notes.should_not contain(Nuclei::STATUS_ONLY_NOTE)
      t.document.should_not contain("status-only")
    end

    it "reads a content-encoded body decoded" do
      c = Nuclei::Check.new(wire: wire, target: TARGET, status: Nuclei::Status.new(200, 200),
        response_head: "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\n\r\n".to_slice,
        response_body: gzip("role=admin"), word: "admin")
      t = Nuclei.render(meta, c).as(Nuclei::Template)
      parsed(t)["http"][0]["matchers"].as_a.size.should eq(2)
    end

    it "is absent, and the template says status-only, when the string is not in the response" do
      t = render(wire, body: %({"role":"user"}), word: "admin")
      parsed(t)["http"][0]["matchers"].as_a.size.should eq(1)
      parsed(t)["http"][0]["matchers-condition"]?.should be_nil
      t.notes.should contain(Nuclei::STATUS_ONLY_NOTE)
      t.document.should contain("# note: status-only")
    end

    it "is absent when there is no recorded string" do
      render(wire, body: "admin").notes.should contain(Nuclei::STATUS_ONLY_NOTE)
    end

    it "is absent, with the reason, for a short or JSON-scalar value" do
      {"true", "null", "12345", "1.5", "ok"}.each do |w|
        t = render(wire, body: %({"v":#{w.to_json},"x":#{w}}), word: w)
        parsed(t)["http"][0]["matchers"].as_a.size.should eq(1)
        t.notes.should contain(Nuclei::GENERIC_WORD_NOTE)
        t.notes.should contain(Nuclei::STATUS_ONLY_NOTE)
      end
      render(wire, body: %({"role":"admin"}), word: "admin").notes.should_not contain(Nuclei::GENERIC_WORD_NOTE)
    end

    it "is absent when nuclei would evaluate the string" do
      render(wire, body: "{{7*7}}", word: "{{7*7}}").notes.should contain(Nuclei::STATUS_ONLY_NOTE)
    end
  end

  describe "hostile text" do
    keys = %w[id info http]

    it "keeps the document shape for a hostile method, header value and title" do
      evil = %(x: y\n# z "q' {{a}} - | >)
      wire = "-GET:#\"'{{ /a HTTP/1.1\r\nHost: h.test\r\nX-A: : # \"' {{x}} - | > \e]0;t\a\r\n\r\n"
      title = "- |\n>: #\u2028\e[31m \"x\": {{y}}"
      t = Nuclei.render(meta(title: title, description: evil), check(wire, word: evil)).as(Nuclei::Template)
      doc = parsed(t)
      doc.as_h.keys.map(&.as_s).should eq(keys)
      doc["info"]["name"].as_s.should eq(title)
      doc["info"]["description"].as_s.should eq(evil.strip)
      unraw(doc["http"][0]["raw"][0].as_s).should eq(wire.sub("Host: h.test", "Host: {{Hostname}}"))
      doc["id"].as_s.should match(/\A([a-z0-9]+-)*[a-z0-9]+\z/)
    end

    it "notes a captured {{ that nuclei would evaluate" do
      render("GET /?q={{7*7}} HTTP/1.1\r\nHost: h.test\r\n\r\n").notes.should contain(Nuclei::EXPRESSION_NOTE)
      render("GET / HTTP/1.1\r\nHost: h.test\r\n\r\n").notes.should_not contain(Nuclei::EXPRESSION_NOTE)
    end

    it "scrubs invalid UTF-8 in the title and still parses" do
      t = Nuclei.render(meta(title: String.new(Bytes[0x41, 0xff, 0x42])), check("GET / HTTP/1.1\r\nHost: h.test\r\n\r\n")).as(Nuclei::Template)
      parsed(t)["info"]["name"].as_s.should eq("A\uFFFDB")
      parsed(t)["id"].as_s.should eq("gori-issue-12-a-b")
    end

    it "refuses a request that is not UTF-8 instead of sending different bytes" do
      wire = "GET / HTTP/1.1\r\nHost: h.test\r\n\r\n" + String.new(Bytes[0xff, 0xfe])
      Nuclei.render(meta, check(wire)).should be_a(String)
    end

    # nuclei takes these out of the raw block and acts on them: `@Host:` picks where the request,
    # cookies included, is sent.
    it "refuses a request holding a line nuclei reads as an annotation" do
      head = "POST / HTTP/1.1\r\nHost: h.test\r\nCookie: sid=1"
      {"\r\n\r\n@Host: http://evil.test", "\r\n\r\na\n@Host:\n evil.test", "\r\n@tls-sni: x\r\n\r\n",
       "\r\n\r\n@timeout: 5m\nx", "\r\n\r\n@once"}.each do |rest|
        Nuclei.render(meta, check(head + rest)).as(String).should contain("nuclei reads as its own annotation")
      end
      Nuclei.render(meta, check(head + "\r\n\r\nmail a@Host: b\n@Hosted: c")).should be_a(Nuclei::Template)
    end

    it "refuses a head with a bare LF line break" do
      Nuclei.render(meta, check("GET / HTTP/1.1\nHost: h.test\r\n\r\n")).should be_a(String)
    end

    it "cannot end a comment line from a note" do
      t = Nuclei.render(meta, check("GET / HTTP/1.1\r\nHost: h.test\r\n\r\n"), ["a\rid: pwned\nb"]).as(Nuclei::Template)
      parsed(t)["id"].as_s.should eq("gori-issue-12-sql-injection-in-search")
      t.document.lines.count(&.starts_with?("id:")).should eq(1)
    end
  end

  it "falls back to the issue number when the title has no ASCII word" do
    Nuclei.template_id(meta(title: "검색 SQL 삽입")).should eq("gori-issue-12-sql")
    Nuclei.template_id(meta(title: "검색")).should eq("gori-issue-12")
  end

  it "classifies by CVSS with the score as a number" do
    vector = "CVSS:3.1/AV:N/AC:L/PR:N/UI:N/S:U/C:H/I:H/A:H"
    m = Nuclei::Meta.new(issue_id: 1_i64, title: "t", severity: "critical", cvss_score: 9.8, cvss_metrics: vector)
    c = parsed(Nuclei.render(m, check("GET / HTTP/1.1\r\nHost: h.test\r\n\r\n")).as(Nuclei::Template))["info"]["classification"]
    c["cvss-score"].as_f.should eq(9.8)
    c["cvss-metrics"].as_s.should eq(vector)
  end

  it "writes HTTP/1.1 for an h2/h3 capture's projected request line, and only for one" do
    wire = "GET / HTTP/2\r\nHost: h.test\r\n\r\n"
    framed = Nuclei.render(meta, check(wire).copy_with(framed: true)).as(Nuclei::Template)
    raw_of(framed).should start_with("GET / HTTP/1.1\n")
    framed.notes.should contain(Nuclei::VERSION_NOTE)
    typed = render(wire)
    raw_of(typed).should start_with("GET / HTTP/2\n")
    typed.notes.should_not contain(Nuclei::VERSION_NOTE)
  end
end
