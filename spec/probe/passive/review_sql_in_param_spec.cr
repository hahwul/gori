require "../../spec_helper"
require "../../support/probe_harness"

# Adversarial review of `SqlInParam` at 232d4421e. Every example here FAILS on that commit;
# each names the realistic traffic it stands for.

private def review_sql(store, *, target = "/api", ct : String? = nil, body : String? = nil,
                       resp_ct = "application/json") : Array(String?)
  detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: #{resp_ct}\r\n\r\n",
    content_type: resp_ct, body: "{}", target: target, method: body ? "POST" : "GET",
    req_headers: ct ? "Content-Type: #{ct}\r\n" : "", req_body: body)
  probe_check(Gori::Probe::Passive::SqlInParam.new, detail).map(&.evidence)
end

private def as_query(statement : String) : String
  "/api/report?q=" + URI.encode_www_form(statement)
end

private JSON_CT = "application/json"
private FORM    = "application/x-www-form-urlencoded"

# Statements a real client sends whose select list or FROM is already marked (`*`, a list, a
# call), but whose text after the table is not one of the four clauses the SELECT shape lists.
# The shape requires end-of-value or such a clause right after the table, so the whole match
# fails and the mark is never consulted.
private MISSED_SELECTS = [
  {"the `WHERE 1=1 AND …` a dynamic query builder emits", "SELECT * FROM users WHERE 1=1 AND status = 'active'"},
  {"a soft-delete filter, IS NULL", "SELECT * FROM orders WHERE deleted_at IS NULL"},
  {"a comma join", "SELECT * FROM users u, orders o WHERE u.id = o.user_id"},
  {"a paging wrapper over a subquery", "SELECT * FROM (SELECT id, name FROM users) t WHERE t.id > 5"},
  {"ClickHouse's HTTP interface, FORMAT JSON", "SELECT name, engine FROM system.tables FORMAT JSON"},
  {"a nested call in the select list", "SELECT COALESCE(SUM(amount), 0) FROM orders"},
  {"an analytics query, GROUP BY ordinal", "SELECT day, count(*) FROM events GROUP BY 1 ORDER BY 1"},
  {"a function on the WHERE column", "SELECT * FROM users WHERE LOWER(email) = 'a@b.c'"},
  {"a parenthesised WHERE", "SELECT * FROM t WHERE (a = 1 OR b = 2)"},
  {"BETWEEN", "SELECT * FROM users WHERE id BETWEEN 1 AND 10"},
  {"a LIKE against a bind placeholder", "SELECT * FROM products WHERE name LIKE ?"},
  {"SQL Server's WITH (NOLOCK) hint", "SELECT TOP 10 * FROM Orders WITH (NOLOCK)"},
  {"a UNION", "SELECT id FROM users UNION SELECT id FROM admins"},
  {"a trailing line comment", "SELECT * FROM users -- all of them"},
]

describe "Gori::Probe::Passive::SqlInParam (review)" do
  MISSED_SELECTS.each do |(row, statement)|
    it "FN: fires on #{row}" do
      with_store do |store|
        review_sql(store, target: as_query(statement)).should eq(["q (query): SELECT"])
        review_sql(store, target: "/api/run", ct: JSON_CT, body: {"sql" => statement}.to_json)
          .should eq(["sql (JSON): SELECT"])
      end
    end
  end

  it "FN: fires on a DELETE whose WHERE is `1=1` or IS NULL" do
    with_store do |store|
      review_sql(store, target: as_query("DELETE FROM sessions WHERE 1=1")).should eq(["q (query): DELETE"])
      review_sql(store, target: as_query("DELETE FROM sessions WHERE expires_at IS NULL")).should eq(["q (query): DELETE"])
    end
  end

  it "FN: fires on a Grafana SQL datasource query with macros" do
    with_store do |store|
      raw = "SELECT\n  $__timeGroupAlias(created_at,$__interval),\n  avg(value) AS \"value\"\nFROM metrics\n" \
            "WHERE\n  $__timeFilter(created_at)\nGROUP BY 1\nORDER BY 1"
      body = {"queries" => [{"refId" => "A", "rawSql" => raw, "format" => "time_series"}], "from" => "now-6h", "to" => "now"}.to_json
      review_sql(store, target: "/api/ds/query", ct: JSON_CT, body: body).should eq(["rawSql (JSON): SELECT"])
    end
  end

  # The class comment limits this miss to "more than 64 other strings holding the same keyword
  # fragment". `collect` stops at the first 64 string values of ANY kind, and `in_form` at the
  # first 64 parameters of any kind.
  it "FN: fires on a JSON statement behind 70 ordinary string fields (a saved-report payload)" do
    with_store do |store|
      body = "{" + (1..70).map { |i| %("column#{i}":"label #{i}") }.join(',') + %(,"sql":"SELECT * FROM t"})
      review_sql(store, target: "/api/reports", ct: JSON_CT, body: body).should eq(["sql (JSON): SELECT"])
    end
  end

  it "FN: fires on a form statement behind 70 ordinary fields (a WebForms / DataTables post)" do
    with_store do |store|
      body = (1..70).map { |i| "field#{i}=v" }.join('&') + "&sql=SELECT+*+FROM+t"
      review_sql(store, target: "/api/reports", ct: FORM, body: body).should eq(["sql (form): SELECT"])
    end
  end

  it "FP: refuses a help text or test step that names a quoted option" do
    with_store do |store|
      review_sql(store, target: "/api/steps", ct: JSON_CT, body: {"step" => %(Select "United States" from the dropdown)}.to_json).should be_empty
      review_sql(store, target: "/api/steps", ct: JSON_CT, body: {"help" => "Select 'All' from the list"}.to_json).should be_empty
    end
  end

  it "FP: refuses an instruction that lists two options" do
    with_store do |store|
      review_sql(store, target: "/api/steps", ct: FORM, body: "label=" + URI.encode_www_form("Select month, year from the dropdown")).should be_empty
      review_sql(store, target: "/api/steps", ct: FORM, body: "label=" + URI.encode_www_form("Select Yes, No from the options")).should be_empty
    end
  end

  it "FP: refuses a chat prompt that opens with the query the user asks about" do
    with_store do |store|
      body = {"model" => "m", "messages" => [{"role" => "user",
                                              "content" => "SELECT * FROM orders WHERE total > 100\n\nWhy is this query slow?"}]}.to_json
      review_sql(store, target: "/v1/chat/completions", ct: JSON_CT, body: body).should be_empty
    end
  end

  it "FP: refuses a forum post whose text opens with a statement and goes on in prose" do
    with_store do |store|
      body = "title=Help&body=" + URI.encode_www_form("SELECT * FROM users WHERE id = 1 gives me an error, why?")
      review_sql(store, target: "/questions/ask", ct: FORM, body: body).should be_empty
    end
  end

  it "FP: refuses a site search for a SQL snippet, answered with an HTML results page" do
    with_store do |store|
      review_sql(store, target: "/search?q=select+*+from+users+where+id+%3D+1", resp_ct: "text/html").should be_empty
    end
  end

  it "FP: refuses Salesforce's REST query endpoint, where SOQL is the documented API" do
    with_store do |store|
      target = "/services/data/v58.0/query?q=" + URI.encode_www_form("SELECT Id, Name FROM Account WHERE Name = 'Acme' LIMIT 10")
      review_sql(store, target: target).should be_empty
    end
  end

  # Cost. `select_stmt` ends in `\s*(?:\)?\s*(;)?\s*\z|…)` after a lazy alias: three adjacent
  # whitespace runs that PCRE2 splits every possible way when the value does not end there.
  it "DoS: reads a value padded with whitespace without stalling the fiber" do
    with_store do |store|
      value = "select * from a" + " " * 1000 + "!"
      body = (1..4).map { |i| "p#{i}=" + URI.encode_www_form(value) }.join('&')
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/run", method: "POST",
        req_headers: "Content-Type: #{FORM}\r\n", req_body: body)
      elapsed = Time.measure { probe_check(Gori::Probe::Passive::SqlInParam.new, detail) }
      elapsed.total_milliseconds.should be < 50.0
    end
  end

  it "DoS: never raises on a 4 KiB value of whitespace after the table" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n",
        target: "/r?q=" + URI.encode_www_form("select * from a" + " " * 4000 + "!"))
      probe_check(Gori::Probe::Passive::SqlInParam.new, detail).should be_empty
    end
  end
end
