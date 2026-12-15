require "compress/gzip"
require "../../spec_helper"
require "../../support/probe_harness"

private def sql_hits(store, *, target = "/api", method = "GET", ct : String? = nil, body : String | Bytes? = nil,
                     extra = "") : Array(String?)
  headers = String.build do |io|
    io << "Content-Type: " << ct << "\r\n" if ct
    io << extra
  end
  req_body = body.is_a?(Bytes) ? String.new(body) : body
  detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n",
    content_type: "application/json", body: "{}", target: target, method: method,
    req_headers: headers, req_body: req_body)
  probe_check(Gori::Probe::Passive::SqlInParam.new, detail).map(&.evidence)
end

private FORM    = "application/x-www-form-urlencoded"
private JSON_CT = "application/json"

# {row, request target, content type, body, expected evidence or nil for a refusal}
private ROWS = [
  {"SELECT * in a query parameter", "/api/report?q=SELECT+*+FROM+users+WHERE+id%3D1", nil, nil, "q (query): SELECT"},
  {"lowercase column list", "/api/r?sql=select%20id,%20name%20from%20accounts", nil, nil, "sql (query): SELECT"},
  {"mixed case", "/api/r?q=SeLeCt%20*%20FrOm%20users", nil, nil, "q (query): SELECT"},
  {"leading newline and spaces", "/api/r?q=%0A%20%20SELECT%20*%20FROM%20users", nil, nil, "q (query): SELECT"},
  {"double URL-encoding", "/api/r?q=SELECT%2520*%2520FROM%2520users", nil, nil, "q (query): SELECT"},
  {"a trailing semicolon", "/api/r?q=SELECT+name+FROM+users;", nil, nil, "q (query): SELECT"},
  {"a WHERE comparison", "/api/r?q=select+name+from+users+where+id+%3D+7", nil, nil, "q (query): SELECT"},
  {"a JOIN", "/api/r?q=select+name+from+users+u+join+orders+o+on+o.uid%3Du.id", nil, nil, "q (query): SELECT"},
  {"ORDER BY and LIMIT", "/api/r?q=select+name+from+users+order+by+name+limit+10", nil, nil, "q (query): SELECT"},
  {"a function call", "/api/r?q=select+count(*)+from+orders", nil, nil, "q (query): SELECT"},
  {"an underscored table", "/api/r?q=select+name+from+user_accounts", nil, nil, "q (query): SELECT"},
  {"a qualified column", "/api/r?q=select+u.name+from+users+u", nil, nil, "q (query): SELECT"},
  {"a CTE", "/api/r?q=WITH+t+AS+(SELECT+1)+SELECT+*+FROM+t", nil, nil, "q (query): WITH"},
  {"UPDATE in a form body", "/api/run", FORM, "query=UPDATE+users+SET+role%3D%27admin%27+WHERE+id%3D1", "query (form): UPDATE"},
  {"INSERT with VALUES", "/api/run", FORM, "stmt=INSERT+INTO+audit+(a,b)+VALUES+(1,2)", "stmt (form): INSERT"},
  {"DELETE with WHERE", "/api/run", FORM, "q=DELETE+FROM+sessions+WHERE+user_id+%3D+7", "q (form): DELETE"},
  {"DELETE of an underscored table", "/api/run", FORM, "q=DELETE+FROM+user_sessions", "q (form): DELETE"},
  {"nested JSON string", "/api/run", JSON_CT, %({"report":{"filters":[{"raw":"DELETE FROM sessions WHERE user_id = 7"}]}}), "raw (JSON): DELETE"},
  {"JSON value opening with an escaped newline", "/api/run", JSON_CT, %({"sql":"\\n  SELECT * FROM t\\n  WHERE id = 1"}), "sql (JSON): SELECT"},
  {"JSON value opening with a paren", "/api/run", JSON_CT, %({"sql":"(SELECT * FROM t)"}), "sql (JSON): SELECT"},
  {"JSON records with updated_at and deleted keys", "/api/run", JSON_CT, %({"items":[{"updated_at":"2026-01-01","deleted":false,"selected":true}]}), nil},
  {"JSON array element", "/api/run", JSON_CT, %({"statements":["SELECT * FROM t"]}), "statements (JSON): SELECT"},
  {"percent-encoded keyword letters", "/api/r?q=%53ELECT+*+FROM+users", nil, nil, "q (query): SELECT"},
  {"+json media type", "/api/run", "application/vnd.api+json", %({"sql":"select * from users"}), "sql (JSON): SELECT"},
  {"English prose with SELECT ... FROM", "/api/r?q=select+a+plan+from+the+list", nil, nil, nil},
  {"short prose with SELECT ... FROM", "/api/r?q=Select+one+from+below", nil, nil, nil},
  {"prose with a number", "/api/r?q=Select+2+from+the+menu", nil, nil, nil},
  {"prose with an article after FROM", "/api/r?q=Select+one+from+the+dropdown+and+continue", nil, nil, nil},
  {"prose with WHERE but no comparison", "/api/r?q=select+one+from+below+where+it+is", nil, nil, nil},
  {"prose DELETE ... FROM", "/api/r?q=delete+from+my+account", nil, nil, nil},
  {"prose DELETE of a single word", "/api/r?q=Delete+from+favorites", nil, nil, nil},
  {"prose UPDATE", "/api/r?q=how+to+update+set+of+items", nil, nil, nil},
  {"prose UPDATE ... SET with no assignment", "/api/r?status=Update+status+set+to+done", nil, nil, nil},
  {"prose about a set list", "/api/r?q=update+the+set+list", nil, nil, nil},
  {"UPDATE ... set without an assignment", "/api/r?q=update+set+of+items", nil, nil, nil},
  {"prose INSERT INTO", "/api/r?q=insert+into+the+slot", nil, nil, nil},
  {"a search for one keyword", "/search?q=update", nil, nil, nil},
  {"keywords mid-sentence", "/api/r?q=Please+select+*+from+the+menu", nil, nil, nil},
  {"a statement inside a longer sentence", "/api/r?comment=I+ran+SELECT+*+FROM+users+and+it+failed", nil, nil, nil},
  {"bare SELECT column FROM table", "/api/r?q=SELECT+name+FROM+users", nil, nil, nil},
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
  {"a JSON statement behind 70 selected fields", "/api/run", JSON_CT,
   %({"rows":[#{(1..70).map { %({"selected":true}) }.join(',')}],"sql":"SELECT * FROM t"}), nil},
  {"a statement in a JSON key", "/api/run", JSON_CT, %({"SELECT * FROM users":1}), nil},
  {"a statement in a text/plain body", "/api/run", "text/plain", "SELECT * FROM users", nil},
  {"a truncated JSON body", "/api/run", JSON_CT, %({"sql":"SELECT * FROM users"), nil},
]

describe Gori::Probe::Passive::SqlInParam do
  ROWS.each do |(row, target, ct, body, expected)|
    it(expected ? "fires: #{row}" : "refuses: #{row}") do
      with_store do |store|
        method = body ? "POST" : "GET"
        hits = sql_hits(store, target: target, method: method, ct: ct, body: body)
        hits.should eq(expected ? [expected] : [] of String?)
      end
    end
  end

  it "reads a gzip-encoded JSON body" do
    with_store do |store|
      io = IO::Memory.new
      Compress::Gzip::Writer.open(io) { |gz| gz << %({"q":"SELECT * FROM users"}) }
      sql_hits(store, method: "POST", ct: JSON_CT, body: io.to_slice, extra: "Content-Encoding: gzip\r\n")
        .should eq(["q (JSON): SELECT"])
    end
  end

  it "reports Medium, and never the statement itself" do
    with_store do |store|
      det = probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\n\r\n", target: "/r?q=SELECT+password+FROM+users+WHERE+id%3D1")
        .find { |d| d.code == "sql_in_param" }.not_nil!
      det.severity.should eq(Gori::Store::Severity::Medium)
      det.category.should eq(Gori::Probe::Category::INFOLEAK)
      det.evidence.not_nil!.includes?("password").should be_false
    end
  end

  it "never raises on hostile parameters, and bounds the work" do
    with_store do |store|
      bad = String.new(Bytes[0x2f, 0x3f, 0x71, 0xff, 0x3d, 0x53, 0x45, 0x4c, 0x45, 0x43, 0x54, 0x25, 0x46, 0x46])
      cases = [
        {bad, nil, nil, nil},
        {"/r?q=SELECT+*+FROM+users+WHERE+x%3D%27#{"a" * 500_000}%27", nil, nil, "q (query): SELECT"},
        {"/r?" + (1..10_000).map { |i| "p#{i}=select" }.join('&') + "&late=SELECT+*+FROM+t", nil, nil, nil},
        {"/run", JSON_CT, "[" * 5000 + "]" * 5000, nil},
        {"/run", JSON_CT, %({"a":"\xff\xfeSELECT * FROM t"}), nil},
        {"/run", JSON_CT, "{" + (1..1000).map { |i| %("k#{i}":"select") }.join(',') + %(,"late":"SELECT * FROM t"}), nil},
        {"/run", FORM, "q=SELECT%FF*%FFFROM%FFt&r=%%%", nil},
        {"/r?name%ff%fe=SELECT+*+FROM+t", nil, nil, "name�� (query): SELECT"},
      ]
      cases.each do |(target, ct, body, expected)|
        detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: target, method: body ? "POST" : "GET",
          req_headers: ct ? "Content-Type: #{ct}\r\n" : "", req_body: body)
        probe_check(Gori::Probe::Passive::SqlInParam.new, detail).map(&.evidence).should eq(expected ? [expected] : [] of String?)
      end
    end
  end
end
