require "../spec_helper"
require "../support/probe_harness"
require "../support/probe_sim_origin"
# The rule is not wired into Active::RULES / active.cr yet (the orchestrator does registration
# separately), so require the file directly to load the class for these unit tests.
require "../../src/gori/probe/active/error_based_sqli"

private alias P = Gori::Probe

# ── flow helpers (probe_capture_flow comes from spec/support/probe_harness.cr) ──

# Insert a flow + response and return its full FlowDetail (what the analyzer feeds an active rule).
# A hand-built Repeater::Result for a probe/baseline response (status 200 + body).
private def resp(body : String, status : Int32 = 200) : Gori::Repeater::Result
  head = "HTTP/1.1 #{status} X\r\nContent-Type: text/html\r\n\r\n"
  Gori::Repeater::Result.new(head.to_slice, body.empty? ? Bytes.empty : body.to_slice, nil, 1_i64)
end

# The answers of a one-parameter plan in the order it asks: the captured page, the probe, the captured
# page again and the second probe, which answers like the first unless told otherwise.
private def asked(first : Gori::Repeater::Result, second : Gori::Repeater::Result, probe : Gori::Repeater::Result,
                  again : Gori::Repeater::Result = probe) : Array(Gori::Repeater::Result)
  [first, probe, second, again]
end

describe "Gori::Probe::Active::ErrorBasedSqli" do
  rule = Gori::Probe::Active::ErrorBasedSqli.new

  it "plans a baseline + one payload-appended probe per query param" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?id=42")
      plan = rule.plan(detail).not_nil!
      plan.params.map(&.name).should eq(["id"])
      plan.followups.size.should eq(11)
      String.new(plan.request).should contain("/s?id=42 ")         # baseline: value unchanged
      String.new(plan.followups[0]).should contain("id=42%27%22 ") # probe: id=42'"
      # Only when the probe leaked something: the baseline again, and the quotes the other way round.
      String.new(plan.followups[1]).should contain("/s?id=42 ")
      String.new(plan.followups[2]).should contain("id=42%22%27 ")
      # Only when the probe crashed the handler: two quotes, one, three, and a double one, then four more
      # for a server that fails now and then.
      plan.followups.last(8).map { |r| String.new(r).lines.first.scan("%27").size }.should eq([2, 1, 3, 0, 4, 5, 6, 7])
    end
  end

  it "caps probed params at MAX_PROBE_PARAMS (in query order); aggressive raises it" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?a=1&b=2&c=3&d=4&e=5&f=6&g=7")
      rule.plan(detail).not_nil!.params.map(&.name).should eq(["a", "b", "c", "d", "e", "f"])
      wide = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?" + (0...12).map { |i| "p#{i}=v" }.join("&"))
      rule.plan(wide).not_nil!.params.size.should eq(6)
      rule.plan(wide, P::Active::Options.new(aggressive: true)).not_nil!.params.size.should eq(10)
    end
  end

  it "fires High/ACTIVE when a MySQL error appears only in the probe" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?id=42")
      plan = rule.plan(detail).not_nil!
      results = asked(resp("<p>ok</p>"), resp("<p>ok</p>"),
        resp("You have an error in your SQL syntax; check the manual"))
      dets = rule.detections_all(plan, results, detail)
      dets.size.should eq(1)
      dets.first.code.should eq("sqli_error_based")
      dets.first.category.should eq(P::Category::ACTIVE)
      dets.first.severity.should eq(Gori::Store::Severity::High)
      dets.first.title.should eq("Error-based SQL injection (database error induced)")
      dets.first.evidence.not_nil!.should contain("id")
    end
  end

  it "does NOT fire when the same error is present in the baseline too (permanently-broken endpoint)" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?id=42")
      plan = rule.plan(detail).not_nil!
      err = "You have an error in your SQL syntax; check the manual"
      rule.detections_all(plan, asked(resp(err), resp(err), resp(err)), detail).should be_empty
    end
  end

  it "declines when the DB error is present in the SECOND baseline (self-varying endpoint)" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?id=42")
      plan = rule.plan(detail).not_nil!
      err = "You have an error in your SQL syntax; check the manual"
      # baseline1 clean, baseline2 already shows the error (endpoint jitter), probe shows it too:
      # absent-from-BOTH-baselines is not satisfied, so we decline rather than false-fire.
      rule.detections_all(plan, asked(resp("<p>ok</p>"), resp(err), resp(err)), detail).should be_empty
    end
  end

  it "declines when the second baseline is missing (no stable reference)" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?id=42")
      plan = rule.plan(detail).not_nil!
      # Only one baseline came back — decline rather than diff against a single sample.
      rule.detections_all(plan, [resp("<p>ok</p>")], detail).should be_empty
    end
  end

  it "does NOT fire on a bare reflection of the payload with no DB error" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?id=42")
      plan = rule.plan(detail).not_nil!
      # The probe echoes the '" payload but shows no database diagnostic.
      rule.detections_all(plan, asked(resp("<p>searched for 42</p>"), resp("<p>searched for 42</p>"), resp("<p>searched for 42'\"</p>")), detail).should be_empty
    end
  end

  it "fires on an Oracle ORA-##### diagnostic (regex)" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?id=42")
      plan = rule.plan(detail).not_nil!
      dets = rule.detections_all(plan, asked(resp("<p>ok</p>"), resp("<p>ok</p>"), resp("ORA-00933: SQL command not properly ended")), detail)
      dets.size.should eq(1)
      dets.first.evidence.not_nil!.should contain("id")
    end
  end

  it "returns nil plan for a flow with no query params" do
    with_store do |store|
      rule.plan(probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s")).should be_nil
    end
  end

  it "gates unsafe methods: POST nil by default, non-nil under allow_unsafe" do
    with_store do |store|
      post = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?id=42", method: "POST")
      rule.plan(post).should be_nil
      rule.plan(post, P::Active::Options.new(allow_unsafe: true)).should_not be_nil
      # HEAD stays out even under the opt-in (no body to diff).
      head = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?id=42", method: "HEAD")
      rule.plan(head, P::Active::Options.new(allow_unsafe: true)).should be_nil
    end
  end

  it "dedup_key stays identical to plan.dedup_key (equivalence invariant)" do
    with_store do |store|
      ["/s?id=42", "/s?a=1&b=2&c=3&d=4", "/s?flag&x=9", "/s"].each do |t|
        detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: t)
        rule.dedup_key(detail).should eq(rule.plan(detail).try(&.dedup_key))
      end
      # A no-param flow → both nil.
      none = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s")
      rule.dedup_key(none).should be_nil
      rule.plan(none).should be_nil
    end
  end

  # What reaches no query costs the captured request and one probe per parameter.
  it "asks again only when a probe leaked an error" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?id=42&name=ab")
      inert = ProbeSimOrigin.new(->(_req : String) { {"200 OK", "", "ok"} })
      probe_run_only("sqli_error_based", detail, inert).should be_empty
      inert.wire.size.should eq(3)
      broken = ProbeSimOrigin.new(->(req : String) {
        req.lines.first.includes?("name=ab%2") ? {"500 X", "", "Unclosed quotation mark after the character string"} : {"200 OK", "", "ok"}
      })
      probe_run_only("sqli_error_based", detail, broken).map(&.evidence.not_nil!.partition(':')[0]).should eq(["param `name`"])
      broken.wire.size.should eq(5) # 2 captured, 2 probes, and `name` once more
      # One failure that the second probe does not repeat.
      n = 0
      stray = ProbeSimOrigin.new(->(_req : String) { {"200 OK", "", (n += 1) == 2 ? "Unclosed quotation mark after the character string" : "ok"} })
      probe_run_only("sqli_error_based", detail, stray).should be_empty
    end
  end

  # The message stays on the server: all that shows is a 500.
  it "tells a crash of the query by the parity of its quotes" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?id=42&name=ab")
      quotes = ->(req : String) { req.lines.first.partition("name=")[2].scan("%27").size }
      silent = ProbeSimOrigin.new(->(req : String) { quotes.call(req).odd? ? {"500 X", "", "Server error"} : {"200 OK", "", "ok"} })
      dets = probe_run_only("sqli_error_based", detail, silent)
      dets.map { |d| {d.code, d.severity} }.should eq([{"sqli_error_based", Gori::Store::Severity::High}])
      dets.first.evidence.not_nil!.should start_with("param `name`: ")
      silent.wire.size.should eq(11) # the captured request, two probes and eight of `name`
      {
        "any quote"           => ->(n : Int32) { n > 0 ? "500 X" : "200 OK" },
        "one quote only"      => ->(n : Int32) { n == 1 ? "500 X" : "200 OK" },
        "a gateway that gave" => ->(n : Int32) { n.odd? ? "503 X" : "200 OK" },
      }.each do |label, status|
        origin = ProbeSimOrigin.new(->(req : String) { {status.call(quotes.call(req)), "", "x"} })
        probe_run_only("sqli_error_based", detail, origin).should be_empty, label
      end
      turn = 0
      pool = ProbeSimOrigin.new(->(_req : String) { (turn += 1).even? ? {"500 X", "", "x"} : {"200 OK", "", "ok"} })
      probe_run_only("sqli_error_based", probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?name=ab"), pool).should be_empty
      # A splitter that reads both quotes, and a value in a filter language of the API's own.
      splitter = ProbeSimOrigin.new(->(req : String) {
        quotes.call(req).odd? || req.lines.first.scan("%22").size.odd? ? {"500 X", "", "x"} : {"200 OK", "", "ok"}
      })
      probe_run_only("sqli_error_based", detail, splitter).should be_empty
      filter = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?name=color%20eq%20%27blue%27")
      probe_run_only("sqli_error_based", filter, silent).should be_empty
    end
  end

  it "does not ask for the parity of a page that answers" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?name=ab")
      plain = ProbeSimOrigin.new(->(_req : String) { {"200 OK", "", "ok"} })
      probe_run_only("sqli_error_based", detail, plain).should be_empty
      plain.wire.size.should eq(2)
    end
  end

  it "adds an ORA word boundary so a larger token does not false-match" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?id=42")
      plan = rule.plan(detail).not_nil!
      # 'aurora-12345' contains 'ora-12345' but is not an Oracle diagnostic — must NOT fire.
      rule.detections_all(plan, asked(resp("<p>ok</p>"), resp("<p>ok</p>"), resp("region aurora-12345 ready")), detail).should be_empty
    end
  end
end

describe "Gori::Probe::Active::ErrorBasedSqli (XPath, judged on the same responses)" do
  rule = Gori::Probe::Active::ErrorBasedSqli.new

  # Each engine's own message for an unterminated string literal, as it reaches a page.
  diagnostics = {
    "JAXP"      => "javax.xml.xpath.XPathExpressionException: javax.xml.transform.TransformerException: misquoted literal... expected double quote!",
    ".NET"      => "System.Xml.XPath.XPathException: '//user[name='a'\"']' has an invalid token.",
    ".NET int"  => "   at MS.Internal.Xml.XPath.XPathScanner.ScanString()",
    "DOMXPath"  => "<b>Warning</b>: DOMXPath::query(): Invalid expression in <b>/var/www/login.php</b> on line <b>12</b>",
    "SimpleXML" => "<b>Warning</b>: SimpleXMLElement::xpath(): Invalid expression in /var/www/a.php on line 9",
    "libxml2"   => "XPath error : Invalid expression\n//user[name='a'\"']\n              ^",
    "lxml"      => "lxml.etree.XPathEvalError: Invalid predicate",
    "Nokogiri"  => "Nokogiri::XML::XPath::SyntaxError: ERROR: Invalid expression: //user[name='a'\"']",
    "Saxon"     => "XPST0003: XPath syntax error at char 14 in {//user[name='a'\"']}: Unmatched quote",
  }

  diagnostics.each do |engine, message|
    it "fires xpath_injection_error, and no SQLi, on #{engine}'s error in the probe only" do
      with_store do |store|
        detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/login?user=alice")
        plan = rule.plan(detail).not_nil!
        dets = rule.detections_all(plan, asked(resp("<p>ok</p>"), resp("<p>ok</p>"), resp("<pre>#{message}</pre>", 500)), detail)
        dets.map(&.code).should eq(["xpath_injection_error"])
        dets.first.severity.should eq(Gori::Store::Severity::High)
        dets.first.evidence.not_nil!.should start_with("param `user`: ")
      end
    end
  end

  it "adds no request to the SQL rule's" do
    with_store do |store|
      plan = rule.plan(probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?a=1&b=2")).not_nil!
      plan.followups.size.should eq(21)
      rule.requests_per_flow.should eq(2..84)
    end
  end

  it "does not fire on a page documenting XPath that names the class in baseline and probe" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/docs?q=xpath")
      plan = rule.plan(detail).not_nil!
      doc = "<p>evaluate() throws javax.xml.xpath.XPathExpressionException and DOMXPath::query() warns.</p>"
      rule.detections_all(plan, asked(resp(doc), resp(doc), resp(doc + "<p>q=xpath'\"</p>")), detail).should be_empty
    end
  end

  it "reports a SQL error as SQL injection only" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?id=42")
      plan = rule.plan(detail).not_nil!
      results = asked(resp("ok"), resp("ok"), resp("Unclosed quotation mark after the character string ''\"'."))
      rule.detections_all(plan, results, detail).map(&.code).should eq(["sqli_error_based"])
      # One probe leaking both is one injection, read as the SQL one.
      both = resp("System.Data.SqlClient.SqlException: Incorrect syntax near '\"'.\n   at MS.Internal.Xml.XPath.XPathParser.Parse()")
      rule.detections_all(plan, asked(resp("ok"), resp("ok"), both), detail).map(&.code).should eq(["sqli_error_based"])
    end
  end

  it "does not fire on an XPath signature present in either baseline" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?user=a")
      plan = rule.plan(detail).not_nil!
      err = "XPath error : Invalid predicate"
      rule.detections_all(plan, asked(resp(err), resp("ok"), resp(err)), detail).should be_empty
      rule.detections_all(plan, asked(resp("ok"), resp(err), resp(err)), detail).should be_empty
    end
  end

  it "does not fire on prose about XPath, an unterminated string or an invalid expression" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?user=a")
      plan = rule.plan(detail).not_nil!
      prose = "<p>XPath error: invalid expression, unterminated string literal near user=a'\"</p>"
      rule.detections_all(plan, asked(resp("ok"), resp("ok"), resp(prose)), detail).should be_empty
    end
  end
end

describe "Gori::Probe::Active::ErrorBasedSqli (further engines)" do
  rule = Gori::Probe::Active::ErrorBasedSqli.new

  it "reads PostgreSQL's unterminated identifier and the H2, DB2, Access, ClickHouse and Hibernate wordings" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?user=a")
      plan = rule.plan(detail).not_nil!
      {
        %q(ERROR: unterminated quoted identifier at or near "" LIMIT 1"),
        "org.h2.jdbc.JdbcSQLSyntaxErrorException: Syntax error in SQL statement",
        "DB2 SQL Error: SQLCODE=-10, SQLSTATE=42603",
        "Syntax error in string in query expression 'name = ''\"'.",
        "Code: 62. DB::Exception: Syntax error: failed at position 38",
        "org.hibernate.query.SyntaxException: At 1:40",
        %q({"length":108,"name":"error","severity":"ERROR","code":"42601","routine":"scanner_yyerror"}),
        "Uncaught Error: Call to a member function fetch_assoc() on bool in /var/www/item.php:12",
        "Warning: mysql_num_rows() expects parameter 1 to be resource, boolean given",
        "ER_PARSE_ERROR",
        "Dynamic SQL Error SQL error code = -104",
        "Syntax error (missing operator) in query expression 'id = 42'",
      }.each { |err| rule.detections_all(plan, asked(resp("ok"), resp("ok"), resp(err)), detail).size.should eq(1), err }
    end
  end

  it "reads the parsers of Snowflake, Hibernate and Doctrine" do
    with_store do |store|
      plan = rule.plan(probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=42")).not_nil!
      codes = ->(text : String) { rule.detections_all(plan, asked(resp("ok"), resp("ok"), resp(text, status: 500)), probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=42")).map(&.code) }
      ["001003 (42000): SQL compilation error:\nsyntax error line 1 at position 34 unexpected ''\"'.", %({"error":"SQL compilation error:\\nparse error line 1 at position 9 near '<EOF>'."}),
       "org.hibernate.QueryException: expecting &#39;&#39;&#39;&#39;, found &#39;&lt;EOF&gt;&#39; [from Product]", "org.hibernate.QueryException: unexpected char: '#'",
       "[Syntax Error] line 0, col 41: Error: Expected end of string, got '\"'"].each { |text| codes.call(text).should eq(["sqli_error_based"]), text }
      ["SQL compilation error:\nObject 'ORDERS' does not exist", "org.hibernate.QueryException: could not resolve property: lamp of: Product", "[Semantical Error] line 0, col 7"]
        .each { |text| codes.call(text).should be_empty, text }
    end
  end

  # Each wrong password counts, and the captured one was right.
  it "does not count quotes on a login that let the captured request in" do
    with_store do |store|
      login = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", method: "POST", target: "/login", body: "welcome",
        req_headers: "Content-Type: application/x-www-form-urlencoded\r\n", req_body: "user=ann&password=x")
      origin = ProbeSimOrigin.new(->(req : String) {
        form = URI::Params.parse(req.partition("\r\n\r\n")[2])
        next_page = form["user"] == "ann" && form["password"] == "x" ? {"200 OK", "", "welcome"} : {"401 Unauthorized", "", "wrong"}
        form["user"].count('\'').odd? ? {"500 Internal Server Error", "", "oops"} : next_page
      })
      probe_run_only("sqli_error_based", login, origin, opts: Gori::Probe::Active::Options.new(allow_unsafe: true)).should be_empty
      origin.wire.size.should be <= 5
    end
  end

  # A bound parameter that refuses `42'"` as a value: the statement parsed, so nothing was injected.
  it "does not read a refused value or a failed connection as a broken statement" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?id=42")
      plan = rule.plan(detail).not_nil!
      {
        %q(SQLSTATE[22P02]: Invalid text representation: 7 ERROR: invalid input syntax for type integer: "42'""),
        %q(org.postgresql.util.PSQLException: ERROR: invalid input syntax for type uuid: "42'""),
        %q(Npgsql.PostgresException 22P02: invalid input syntax for type integer: "42'"" in PSQLException),
        "System.Data.SqlClient.SqlException: Conversion failed when converting the varchar value '42''\"' to data type int.",
        "com.mysql.jdbc.exceptions.MySQLException: Incorrect DATE value: '42''\"'",
        "SQLSTATE[HY000] [2002] Connection refused",
        "SQLSTATE[23000]: Integrity constraint violation: 1048 Column 'id' cannot be null",
        "ORA-01722: invalid number",
        "ORA-01858: a non-numeric character was found where a numeric was expected",
        "ORA-06502: PL/SQL: numeric or value error: character to number conversion error\nORA-06512: at \"SHOP.GET_ITEM\", line 12",
        "ORA-12541: TNS:no listener",
        # The statement parsed: a full-text query, a JSON path, a pattern or a column that is not one.
        "SQLSTATE[42601]: Syntax error: 7 ERROR: syntax error in tsquery: \"lamp'\"\"",
        "SQLSTATE[42S22]: Column not found: 1054 Unknown column 'name'\"' in 'order clause'",
        "SQLSTATE[42000]: Syntax error or access violation: 3143 Invalid JSON path expression. The error is around character position 4.",
      }.each { |err| rule.detections_all(plan, asked(resp("ok"), resp("ok"), resp(err)), detail).should be_empty, err }
    end
  end

  # A value error that the page prints either way says nothing about the quote.
  it "reads a driver's error past a value error that the baseline prints too" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?id=42")
      plan = rule.plan(detail).not_nil!
      noise = "Notice: Data too long for column 'note'"
      results = asked(resp(noise), resp(noise), resp("#{noise} Warning: mysqli_query(): (1064)"))
      rule.detections_all(plan, results, detail).size.should eq(1)
    end
  end

  it "still reads a broken statement on a page that also prints a value error" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?id=42")
      plan = rule.plan(detail).not_nil!
      {
        "SQLSTATE[42000]: Syntax error or access violation: 1064 near ''\"' at line 1",
        "SQLSTATE[42601]: 7 ERROR: unterminated quoted string at or near",
        "SQLSTATE[22P02] in an earlier query, then: Incorrect syntax near '\"'.",
        "org.springframework.jdbc.BadSqlGrammarException: StatementCallback; bad SQL grammar [SELECT * FROM t WHERE id = 42'\"]",
      }.each { |err| rule.detections_all(plan, asked(resp("ok"), resp("ok"), resp(err)), detail).size.should eq(1), err }
    end
  end
end
