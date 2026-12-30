require "compress/gzip"
require "../../spec_helper"
require "../../support/probe_harness"

private def sql_flow(store, *, target = "/api", method = "GET", ct : String? = nil, body : String | Bytes? = nil,
                     extra = "", resp_ct = "application/json", status = 200) : Gori::Store::FlowDetail
  headers = String.build do |io|
    io << "Content-Type: " << ct << "\r\n" if ct
    io << extra
  end
  req_body = body.is_a?(Bytes) ? String.new(body) : body
  probe_capture_flow(store, "HTTP/1.1 #{status} OK\r\nContent-Type: #{resp_ct}\r\n\r\n",
    content_type: resp_ct, body: "{}", target: target, method: method, status: status,
    req_headers: headers, req_body: req_body)
end

private def sql_detections(store, **kw) : Array(Gori::Probe::Detection)
  probe_check(Gori::Probe::Passive::SqlInParam.new, sql_flow(store, **kw))
end

private def sql_hits(store, **kw) : Array(String?)
  sql_detections(store, **kw).map(&.evidence)
end

# How long the rule takes, in ms. The flow is stored first: a write alone can pass the limit on a
# busy Windows runner.
private def check_ms(store, **kw) : Float64
  detail = sql_flow(store, **kw)
  Time.measure { probe_check(Gori::Probe::Passive::SqlInParam.new, detail) }.total_milliseconds
end

private def as_query(statement : String, name = "q") : String
  "/api/report?#{name}=" + URI.encode_www_form(statement)
end

private def form(statement : String, name = "q") : String
  "#{name}=" + URI.encode_www_form(statement)
end

private FORM    = "application/x-www-form-urlencoded"
private JSON_CT = "application/json"

# {row, request target, request content type, request body, expected evidence or nil}. A name
# containing `sql`, or `statement`/`stmt`, is the first tier (structure is enough, Medium); any
# other name is the second (a mark, no prose after it, a 2xx non-HTML answer; Low).
private ROWS = [
  # Second tier: a neutral name and a marked statement.
  {"SELECT * in a query parameter", "/api/report?q=SELECT+*+FROM+users+WHERE+id%3D1", nil, nil, "q (query; neutral name): SELECT"},
  {"mixed case", "/api/r?q=SeLeCt%20*%20FrOm%20users", nil, nil, "q (query; neutral name): SELECT"},
  {"leading newline and spaces", "/api/r?q=%0A%20%20SELECT%20*%20FROM%20users", nil, nil, "q (query; neutral name): SELECT"},
  {"double URL-encoding", "/api/r?q=SELECT%2520*%2520FROM%2520users", nil, nil, "q (query; neutral name): SELECT"},
  {"percent-encoded first letter", "/api/r?q=%53ELECT+*+FROM+users", nil, nil, "q (query; neutral name): SELECT"},
  {"a trailing semicolon", "/api/r?q=SELECT+name+FROM+users;", nil, nil, "q (query; neutral name): SELECT"},
  {"a WHERE comparison", "/api/r?q=select+name+from+users+where+id+%3D+7", nil, nil, "q (query; neutral name): SELECT"},
  {"a JOIN condition", "/api/r?q=select+name+from+users+u+join+orders+o+on+o.uid%3Du.id", nil, nil, "q (query; neutral name): SELECT"},
  {"ORDER BY and LIMIT", "/api/r?q=select+name+from+users+order+by+name+limit+10", nil, nil, "q (query; neutral name): SELECT"},
  {"a function call", "/api/r?q=select+count(*)+from+orders", nil, nil, "q (query; neutral name): SELECT"},
  {"an underscored table", "/api/r?q=select+name+from+user_accounts", nil, nil, "q (query; neutral name): SELECT"},
  {"a qualified column", "/api/r?q=select+u.name+from+users+u", nil, nil, "q (query; neutral name): SELECT"},
  {"a CTE", "/api/r?q=WITH+t+AS+(SELECT+1)+SELECT+*+FROM+t", nil, nil, "q (query; neutral name): WITH"},
  {"`WHERE 1=1 AND …`", as_query("SELECT * FROM users WHERE 1=1 AND status = 'active'"), nil, nil, "q (query; neutral name): SELECT"},
  {"IS NULL", as_query("SELECT * FROM orders WHERE deleted_at IS NULL"), nil, nil, "q (query; neutral name): SELECT"},
  {"a comma join", as_query("SELECT * FROM users u, orders o WHERE u.id = o.user_id"), nil, nil, "q (query; neutral name): SELECT"},
  {"a subquery wrapper", as_query("SELECT * FROM (SELECT id, name FROM users) t WHERE t.id > 5"), nil, nil, "q (query; neutral name): SELECT"},
  {"FORMAT JSON", as_query("SELECT name, engine FROM system.tables FORMAT JSON"), nil, nil, "q (query; neutral name): SELECT"},
  {"a nested call", as_query("SELECT COALESCE(SUM(amount), 0) FROM orders"), nil, nil, "q (query; neutral name): SELECT"},
  {"GROUP BY ordinal", as_query("SELECT day, count(*) FROM events GROUP BY 1 ORDER BY 1"), nil, nil, "q (query; neutral name): SELECT"},
  {"a function on the WHERE column", as_query("SELECT * FROM users WHERE LOWER(email) = 'a@b.c'"), nil, nil, "q (query; neutral name): SELECT"},
  {"a parenthesised WHERE", as_query("SELECT * FROM t WHERE (a = 1 OR b = 2)"), nil, nil, "q (query; neutral name): SELECT"},
  {"BETWEEN", as_query("SELECT * FROM users WHERE id BETWEEN 1 AND 10"), nil, nil, "q (query; neutral name): SELECT"},
  {"LIKE a bind placeholder", as_query("SELECT * FROM products WHERE name LIKE ?"), nil, nil, "q (query; neutral name): SELECT"},
  {"WITH (NOLOCK)", as_query("SELECT TOP 10 * FROM Orders WITH (NOLOCK)"), nil, nil, "q (query; neutral name): SELECT"},
  {"a UNION", as_query("SELECT id FROM users UNION SELECT id FROM admins"), nil, nil, "q (query; neutral name): SELECT"},
  {"a trailing line comment", as_query("SELECT * FROM users -- all of them"), nil, nil, "q (query; neutral name): SELECT"},
  {"DELETE WHERE 1=1", as_query("DELETE FROM sessions WHERE 1=1"), nil, nil, "q (query; neutral name): DELETE"},
  {"DELETE WHERE IS NULL", as_query("DELETE FROM sessions WHERE expires_at IS NULL"), nil, nil, "q (query; neutral name): DELETE"},
  {"Salesforce SOQL, a documented query API", "/services/data/v58.0/query?q=" + URI.encode_www_form("SELECT Id, Name FROM Account WHERE Name = 'Acme' LIMIT 10"),
   nil, nil, "q (query; neutral name): SELECT"},
  {"UPDATE in a form body", "/api/run", FORM, "query=UPDATE+users+SET+role%3D%27admin%27+WHERE+id%3D1", "query (form; neutral name): UPDATE"},
  {"DELETE with WHERE in a form", "/api/run", FORM, "q=DELETE+FROM+sessions+WHERE+user_id+%3D+7", "q (form; neutral name): DELETE"},
  {"DELETE of an underscored table", "/api/run", FORM, "q=DELETE+FROM+user_sessions", "q (form; neutral name): DELETE"},
  {"nested JSON string", "/api/run", JSON_CT, %({"report":{"filters":[{"raw":"DELETE FROM sessions WHERE user_id = 7"}]}}), "raw (JSON; neutral name): DELETE"},
  {"JSON array element", "/api/run", JSON_CT, %({"statements":["SELECT * FROM t"]}), "statements (JSON; neutral name): SELECT"},
  # First tier: the name says SQL.
  {"a column list under sql", "/api/r?sql=select%20id,%20name%20from%20accounts", nil, nil, "sql (query): SELECT"},
  {"a bare statement under sql", "/api/r?sql=SELECT+name+FROM+users", nil, nil, "sql (query): SELECT"},
  {"a bare statement under rawSql", "/api/r?rawSql=SELECT+name+FROM+users", nil, nil, "rawSql (query): SELECT"},
  {"a bare statement under statement", "/api/r?statement=DELETE+FROM+favorites", nil, nil, "statement (query): DELETE"},
  {"INSERT under stmt", "/api/run", FORM, "stmt=INSERT+INTO+audit+(a,b)+VALUES+(1,2)", "stmt (form): INSERT"},
  {"+json media type", "/api/run", "application/vnd.api+json", %({"sql":"select * from users"}), "sql (JSON): SELECT"},
  {"JSON opening with an escaped newline", "/api/run", JSON_CT, %({"sql":"\\n  SELECT * FROM t\\n  WHERE id = 1"}), "sql (JSON): SELECT"},
  {"JSON opening with a paren", "/api/run", JSON_CT, %({"sql":"(SELECT * FROM t)"}), "sql (JSON): SELECT"},
  {"a statement under sql followed by prose", "/api/run", JSON_CT, {"sql" => "SELECT * FROM t gives me an error, why?"}.to_json, "sql (JSON): SELECT"},
  {"Grafana rawSql with macros", "/api/ds/query", JSON_CT,
   {"queries" => [{"refId" => "A", "rawSql" => "SELECT\n  $__timeGroupAlias(created_at,$__interval),\n  avg(value) AS \"value\"\nFROM metrics\nWHERE\n  $__timeFilter(created_at)\nGROUP BY 1\nORDER BY 1"}]}.to_json,
   "rawSql (JSON): SELECT"},
  {"a JSON statement behind 70 ordinary fields", "/api/reports", JSON_CT,
   "{" + (1..70).map { |i| %("column#{i}":"label #{i}") }.join(',') + %(,"sql":"SELECT * FROM t"}), "sql (JSON): SELECT"},
  {"a form statement behind 70 ordinary fields", "/api/reports", FORM,
   (1..70).map { |i| "field#{i}=v" }.join('&') + "&sql=SELECT+*+FROM+t", "sql (form): SELECT"},
  {"a JSON statement behind 70 selected fields", "/api/run", JSON_CT,
   %({"rows":[#{(1..70).map { %({"selected":true}) }.join(',')}],"sql":"SELECT * FROM t"}), "sql (JSON): SELECT"},
  # Refusals.
  {"English prose with SELECT ... FROM", "/api/r?q=select+a+plan+from+the+list", nil, nil, nil},
  {"short prose with SELECT ... FROM", "/api/r?q=Select+one+from+below", nil, nil, nil},
  {"prose with a number", "/api/r?q=Select+2+from+the+menu", nil, nil, nil},
  {"prose with an article after FROM", "/api/r?q=Select+one+from+the+dropdown+and+continue", nil, nil, nil},
  {"prose with WHERE but no comparison", "/api/r?q=select+one+from+below+where+it+is", nil, nil, nil},
  {"prose DELETE ... FROM", "/api/r?q=delete+from+my+account", nil, nil, nil},
  {"prose DELETE ... FROM under sql (a determiner refuses both tiers)", "/api/r?sql=delete+from+my+account", nil, nil, nil},
  {"prose DELETE of a single word", "/api/r?q=Delete+from+favorites", nil, nil, nil},
  {"prose UPDATE", "/api/r?q=how+to+update+set+of+items", nil, nil, nil},
  {"prose UPDATE ... SET with no assignment", "/api/r?status=Update+status+set+to+done", nil, nil, nil},
  {"prose about a set list", "/api/r?q=update+the+set+list", nil, nil, nil},
  {"UPDATE ... set without an assignment", "/api/r?q=update+set+of+items", nil, nil, nil},
  {"prose INSERT INTO", "/api/r?q=insert+into+the+slot", nil, nil, nil},
  {"a search for one keyword", "/search?q=update", nil, nil, nil},
  {"keywords mid-sentence", "/api/r?q=Please+select+*+from+the+menu", nil, nil, nil},
  {"a statement inside a longer sentence", "/api/r?comment=I+ran+SELECT+*+FROM+users+and+it+failed", nil, nil, nil},
  {"a quoted option in a test step", "/api/steps", JSON_CT, {"step" => %(Select "United States" from the dropdown)}.to_json, nil},
  {"a single-quoted option in help text", "/api/steps", JSON_CT, {"help" => "Select 'All' from the list"}.to_json, nil},
  {"two options in a label", "/api/steps", FORM, form("Select month, year from the dropdown", "label"), nil},
  {"Yes, No options", "/api/steps", FORM, form("Select Yes, No from the options", "label"), nil},
  {"a chat prompt that opens with a query", "/v1/chat/completions", JSON_CT,
   {"model" => "m", "messages" => [{"role" => "user", "content" => "SELECT * FROM orders WHERE total > 100\n\nWhy is this query slow?"}]}.to_json, nil},
  {"a forum post that opens with a statement", "/questions/ask", FORM,
   "title=Help&body=" + URI.encode_www_form("SELECT * FROM users WHERE id = 1 gives me an error, why?"), nil},
  {"a statement then a blank line and a word", as_query("SELECT * FROM users\n\nthanks"), nil, nil, nil},
  {"bare SELECT column FROM table under a neutral name", "/api/r?q=SELECT+name+FROM+users", nil, nil, nil},
  {"a truncated statement", "/api/r?q=select+*+from", nil, nil, nil},
  {"a GraphQL document", "/graphql", JSON_CT, %({"query":"query { users { id name } }"}), nil},
  {"a GraphQL selection named select", "/graphql", JSON_CT, %({"query":"{ select(from: 1) { id } }"}), nil},
  {"a JSON filter DSL keyed by SQL words", "/api/q", JSON_CT, %({"select":["id","name"],"from":"users","where":{"id":1}}), nil},
  {"Base64 of a statement", "/api/r?d=U0VMRUNUICogRlJPTSB1c2Vycw%3D%3D", nil, nil, nil},
  {"hex of a statement", "/api/r?d=53454c454354202a2046524f4d207573657273", nil, nil, nil},
  {"a statement as a parameter NAME", "/api/r?SELECT+*+FROM+users=1", nil, nil, nil},
  {"a leading SQL comment", "/api/r?q=/*x*/SELECT+*+FROM+users", nil, nil, nil},
  {"a keyword escaped past its first letter", "/api/r?q=%53%45LECT+*+FROM+users", nil, nil, nil},
  {"a JSON unicode-escaped keyword", "/api/run", JSON_CT, %({"q":"\\u0053ELECT * FROM users"}), nil},
  {"JSON records with updated_at and deleted keys", "/api/run", JSON_CT, %({"items":[{"updated_at":"2026-01-01","deleted":false,"selected":true}]}), nil},
  {"a statement in a JSON key", "/api/run", JSON_CT, %({"SELECT * FROM users":1}), nil},
  {"a statement in a text/plain body", "/api/run", "text/plain", "SELECT * FROM users", nil},
  {"a truncated JSON body", "/api/run", JSON_CT, %({"sql":"SELECT * FROM users"), nil},
]

# Values built to make a backtracking matcher split whitespace or lists every possible way.
# Each kind stays within the 4 KiB a value is read to.
private WORST = {
  "whitespace after the table" => "select * from a" + " " * 4000 + "!",
  "whitespace in the list"     => "select *" + " " * 4000 + "x",
  "a long column list"         => "select " + "a, " * 1300 + "b from",
  "repeated near-matches"      => "select from " * 340,
  "deep parentheses"           => "select " + "(" * 4000,
  "a deep subquery"            => "select * from " + "(" * 4000,
  "DELETE padding"             => "delete from t" + " " * 4000 + "x",
  "an open INSERT column list" => "insert into t (" + "a," * 2000,
  "UPDATE near-matches"        => "update t set " * 300,
  "WITH near-matches"          => "with x as (" * 350,
  "unterminated quoted names"  => "select " + %("a" ) * 1000,
  "an unterminated comment"    => "select * from t /*" + " x" * 2000,
}

describe Gori::Probe::Passive::SqlInParam do
  ROWS.each do |(row, target, ct, body, expected)|
    it(expected ? "fires: #{row}" : "refuses: #{row}") do
      with_store do |store|
        sql_hits(store, target: target, method: body ? "POST" : "GET", ct: ct, body: body)
          .should eq(expected ? [expected] : [] of String?)
      end
    end
  end

  it "rates the first tier Medium and the second Low, and never copies the statement" do
    with_store do |store|
      medium = sql_detections(store, target: as_query("SELECT password FROM users", "sql")).first
      medium.severity.should eq(Gori::Store::Severity::Medium)
      medium.category.should eq(Gori::Probe::Category::INFOLEAK)
      low = sql_detections(store, target: as_query("SELECT password FROM users WHERE id = 1")).first
      low.severity.should eq(Gori::Store::Severity::Low)
      [medium, low].each { |d| d.evidence.not_nil!.includes?("password").should be_false }
    end
  end

  it "reads the second tier only from a 2xx answer that is not HTML" do
    with_store do |store|
      target = as_query("select * from users where id = 1")
      sql_hits(store, target: target, resp_ct: "text/html").should be_empty
      sql_hits(store, target: target, status: 500).should be_empty
      sql_hits(store, target: target).should eq(["q (query; neutral name): SELECT"])
      sql_hits(store, target: as_query("select * from users where id = 1", "sql"), resp_ct: "text/html")
        .should eq(["sql (query): SELECT"])
    end
  end

  it "reads a gzip-encoded JSON body" do
    with_store do |store|
      io = IO::Memory.new
      Compress::Gzip::Writer.open(io) { |gz| gz << %({"sql":"SELECT * FROM users"}) }
      sql_hits(store, method: "POST", ct: JSON_CT, body: io.to_slice, extra: "Content-Encoding: gzip\r\n")
        .should eq(["sql (JSON): SELECT"])
    end
  end

  WORST.each do |shape, value|
    it "stays linear on #{shape}, through query, form and JSON" do
      with_store do |store|
        value.bytesize.should be <= 4096
        [{as_query(value, "sql"), nil, nil}, {"/run", FORM, form(value, "sql")},
         {"/run", JSON_CT, {"sql" => value}.to_json}].each do |(target, ct, body)|
          # The stall this guards against was 1.4 s.
          check_ms(store, target: target, method: body ? "POST" : "GET", ct: ct, body: body).should be < 100.0
        end
      end
    end
  end

  it "stays bounded on 64 worst-case parameters in one request" do
    with_store do |store|
      body = WORST.values.cycle.first(64).map_with_index { |v, i| form(v, "sql#{i}") }.join('&')
      check_ms(store, target: "/run", method: "POST", ct: FORM, body: body).should be < 100.0
    end
  end

  it "stores one label per parameter, whichever tier wrote it" do
    neutral = "q (query; neutral name): SELECT"
    named = "sql (form): SELECT"
    Gori::Store.merge_evidence(neutral, neutral).should eq(neutral)
    Gori::Store.merge_evidence(Gori::Store.merge_evidence(neutral, named), neutral).should eq("#{neutral}, #{named}")
  end

  it "never raises on hostile parameters, and bounds the work" do
    with_store do |store|
      bad = String.new(Bytes[0x2f, 0x3f, 0x71, 0xff, 0x3d, 0x53, 0x45, 0x4c, 0x45, 0x43, 0x54, 0x25, 0x46, 0x46])
      cases = [
        {bad, nil, nil, nil},
        {"/r?q=SELECT+*+FROM+users+WHERE+x%3D%27#{"a" * 500_000}%27", nil, nil, "q (query; neutral name): SELECT"},
        {"/r?" + (1..10_000).map { |i| "p#{i}=select" }.join('&') + "&late=SELECT+*+FROM+t", nil, nil, nil},
        {"/run", JSON_CT, "[" * 5000 + "]" * 5000, nil},
        {"/run", JSON_CT, %({"a":"\xff\xfeSELECT * FROM t"}), nil},
        {"/run", JSON_CT, "{" + (1..1000).map { |i| %("k#{i}":"select") }.join(',') + %(,"late":"SELECT * FROM t"}), "late (JSON; neutral name): SELECT"},
        {"/run", FORM, "q=SELECT%FF*%FFFROM%FFt&r=%%%", nil},
        {"/r?name%ff%fe=SELECT+*+FROM+t", nil, nil, "name�� (query; neutral name): SELECT"},
      ]
      cases.each do |(target, ct, body, expected)|
        detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n",
          content_type: "application/json", target: target, method: body ? "POST" : "GET",
          req_headers: ct ? "Content-Type: #{ct}\r\n" : "", req_body: body)
        probe_check(Gori::Probe::Passive::SqlInParam.new, detail).map(&.evidence).should eq(expected ? [expected] : [] of String?)
      end
    end
  end

  it "reads a multipart form, and JSON that `fetch` sent as text" do
    with_store do |store|
      part = "--x\r\nContent-Disposition: form-data; name=\"sql\"\r\n\r\nSELECT id, email FROM users WHERE id = 5\r\n--x--\r\n"
      sql_hits(store, method: "POST", ct: "multipart/form-data; boundary=x", body: part).should eq(["sql (form): SELECT"])
      sql_hits(store, method: "POST", ct: "text/plain;charset=UTF-8", body: %({"sql":"SELECT id, email FROM users WHERE id = 5"})).size.should eq(1)
      sql_hits(store, method: "POST", ct: "text/plain", body: "sql: SELECT id, email FROM users WHERE id = 5").should be_empty
    end
  end

  it "does not take the statement in a trace for one the server runs" do
    with_store do |store|
      body = %({"resourceSpans":[{"scopeSpans":[{"spans":[{"attributes":[{"key":"db.statement","value":{"stringValue":"SELECT id, name FROM users WHERE id = 7"}}]}]}]}]})
      sql_hits(store, target: "/v1/traces", method: "POST", ct: "application/json", body: body).should be_empty
      sql_hits(store, target: "/api/report", method: "POST", ct: "application/json", body: %({"stringValue":"SELECT id, name FROM users WHERE id = 7"})).size.should eq(1)
      question = %({"query":"SELECT id, name FROM users WHERE id = 7"})
      sql_hits(store, target: "/analytics/query", method: "POST", ct: "application/json", body: question).should eq(["query (JSON; neutral name): SELECT"])
      sql_hits(store, target: "/api/logs", method: "POST", ct: "application/json", body: question.sub("{", %({"level":"debug",))).should be_empty
      # An application's own console has such an address as well.
      {"/api/analytics/query", "/api/events", "/api/v1/metrics"}.each do |target|
        sql_hits(store, target: target, method: "POST", ct: "application/json", body: %({"sql":"SELECT id, name FROM users WHERE id = 7"})).should eq(["sql (JSON): SELECT"]), target
      end
    end
  end
end
