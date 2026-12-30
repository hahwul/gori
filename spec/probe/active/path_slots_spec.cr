require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/probe_sim_origin"

private alias A = Gori::Probe::Active
private alias Points = Gori::Probe::Active::InsertionPoints
private JSON_TYPE  = "Content-Type: application/json\r\n"
private AGGRESSIVE = A::Options.new(allow_unsafe: true, aggressive: true)

private def flow(store, target = "/api/items/17", *, status = 200, method = "GET", body = %({"id":17,"name":"Red desk lamp"})) : Gori::Store::FlowDetail
  probe_capture_flow(store, "HTTP/1.1 #{status} OK\r\n#{JSON_TYPE}\r\n", target: target, status: status, method: method,
    content_type: "application/json", body: body, req_headers: "Accept: application/json\r\n")
end

private def slots(target : String, opts = A::Options::DEFAULT, **options) : Array(String)
  found = [] of String
  with_store do |store|
    detail = flow(store, target, **options)
    found = Points.path_slots(detail, target.partition('?')[0], opts.aggressive).map { |slot| "#{slot.index}:#{slot.name}" }
  end
  found
end

# The segment behind `/api/items/` as a server hands it to its handler.
private def segment(req : String) : String
  URI.decode(req.lines.first.split(' ')[1].partition('?')[0].lchop("/api/items/"))
end

# Looks the record up with what `sql` makes of the segment.
private def items(loud = true, &sql : String -> String) : ProbeSimOrigin
  db = DB.open("sqlite3::memory:?max_pool_size=1")
  db.exec("CREATE TABLE items (id INTEGER, name TEXT)")
  db.exec("INSERT INTO items VALUES (17, 'Red desk lamp'), (18, 'Blue chair')")
  ProbeSimOrigin.new(->(req : String) do
    row = db.query_one?(sql.call(segment(req)), as: {Int64, String})
    row ? {"200 OK", JSON_TYPE, {id: row[0], name: row[1]}.to_json} : {"404 Not Found", JSON_TYPE, %({"error":"no such item"})}
rescue ex : SQLite3::Exception
  {"500 Internal Server Error", JSON_TYPE, {error: loud ? "sqlite3.OperationalError: #{ex.message}" : "Something went wrong"}.to_json}
  end)
end

private def run(id : String, origin : ProbeSimOrigin, target = "/api/items/17", opts = A::Options::DEFAULT, **options) : Array({String, String})
  hits = [] of {String, String}
  with_store { |store| hits = probe_run_only(id, flow(store, target, **options), origin, opts).map { |found| {found.code, found.evidence.to_s} } }
  hits
end

describe Points do
  describe ".path_slots" do
    it "takes the last two ids of a path that was served" do
      slots("/users/17/orders/42").should eq(["2:17", "4:42"])
      slots("/a/1/b/2/c/3/").should eq(["4:2", "6:3"])
      slots("/u/550e8400-e29b-41d4-a716-446655440000/edit").should eq(["2:550e8400-e29b-41d4-a716-446655440000"])
      slots("/users/17", status: 404).should be_empty
    end

    it "leaves names, versions and files" do
      ["/", "/about", "/api/v2/users/me", "/img/17.png", "/assets/17/app.js"].each { |path| slots(path).should be_empty }
    end

    it "takes a name at the end in an aggressive scan" do
      slots("/tags/lamps", AGGRESSIVE).should eq(["2:lamps"])
      slots("/users/17/orders/42/edit", AGGRESSIVE).should eq(["2:17", "4:42", "5:edit"])
      slots("/users/17", AGGRESSIVE).should eq(["2:17"])
      slots("/assets/app.css", AGGRESSIVE).should be_empty
      slots("/search", AGGRESSIVE).should be_empty
    end
  end

  it "writes the changed segment and nothing else" do
    with_store do |store|
      detail = flow(store, "/a//17/b;x=1/42?q=1&r")
      _, second = Points.path_slots(detail, "/a//17/b;x=1/42", false)
      line = ->(change : Points::Change) { String.new(Points.build(detail, [{second, change}])).lines.first }
      line.call(Points::Change.new(suffix: "%27%22")).should eq("GET /a//17/b;x=1/42%27%22?q=1&r HTTP/1.1")
      line.call(Points::Change.new(replace: "x/<>\"")).should eq("GET /a//17/b;x=1/x%2F%3C%3E%22?q=1&r HTTP/1.1")
    end
  end

  it "asks one route about two records at most" do
    seen = Set(String).new
    with_store do |store|
      {"sqli_error_based", "sqli_boolean_based"}.each do |id|
        origin = items { |value| "SELECT id, name FROM items WHERE id = #{value.to_i? || 0}" }
        (10..17).each { |item| probe_run_only(id, flow(store, "/api/items/#{item}"), origin, seen: seen) }
        origin.wire.map { |req| segment(req)[0, 2] }.uniq!.size.should eq(2)
      end
    end
  end

  it "asks two articles of a site, however their pages are built" do
    article = ->(store : Gori::Store, target : String, i : Int32) do
      tags = %w[b i em ul ol table pre code].each_with_index.select { |(_, k)| i.bit(k) == 1 }.join { |(tag, _)| "<#{tag}>x</#{tag}>" }
      probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n", target: target, content_type: "text/html", body: "<h1>Post</h1>#{tags}")
    end
    routes = [->(i : Int32) { "/articles/#{1000 + i}" }, ->(i : Int32) { "/blog/2024/05/#{10 + i}/my-post-number-#{('a' + i)}/" }]
    with_store do |store|
      routes.each_cartesian({"sqli_error_based", "sqli_boolean_based", "reflected_path", "path_segment_traversal"}) do |route, id|
        seen, origin = Set(String).new, ProbeSimOrigin.new(->(_req : String) { {"404 Not Found", "Content-Type: text/html\r\n", "<p>None</p>"} })
        asked = (0...16).count do |i|
          before = origin.wire.size
          probe_run_only(id, article.call(store, route.call(i), i), origin, seen: seen)
          origin.wire.size > before
        end
        asked.should be <= 2
        asked.should be >= 1
      end
    end
  end

  it "keeps the names of an API apart" do
    with_store do |store|
      rule = A::ErrorBasedSqli.new
      keys = ["/api/get-user-by-id/17", "/api/get-order-by-id/17"].map { |path| rule.dedup_key(flow(store, path)) }
      keys.uniq.size.should eq(2)
    end
  end

  it "keeps the handlers behind an id apart, and most of a site in front of one" do
    names = %w[purchase-order-lines sales-order-lines user-access-logs credit-note-items stock-move-history]
    with_store do |store|
      rule = A::PathSegmentTraversal.new
      names.map { |name| rule.dedup_key(flow(store, "/api/users/17/#{name}")) }.uniq!.size.should eq(5)
      page = ->(path : String) do
        rule.dedup_key(probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n", target: path, content_type: "text/html", body: "<h1>x</h1>"))
      end
      names.map { |name| page.call("/admin/#{name}/17") }.uniq!.size.should be > 1
      (1..200).map { |i| page.call("/shop/a-red-lamp-#{i}/17") }.uniq!.size.should eq(A::Route::TITLES)
      (1..200).map { |i| page.call("/2024/05/17/my-post-#{i}") }.uniq!.size.should eq(1)
    end
  end

  it "takes a password word in the path for no login" do
    with_store do |store|
      {"/api/password?user=ann", "/api/lamps?user=ann"}.map do |target|
        origin = ProbeSimOrigin.new(->(req : String) do
          user = URI.decode_www_form(req.lines.first.split(' ')[1].partition("user=")[2])
          user.count('\'').odd? ? {"500 Internal Server Error", JSON_TYPE, %({"error":"wrong"})} : (user == "ann" ? {"200 OK", JSON_TYPE, %({"name":"ann"})} : {"404 Not Found", JSON_TYPE, "{}"})
        end)
        probe_run_only("sqli_error_based", flow(store, target, body: %({"name":"ann"})), origin, AGGRESSIVE).map(&.code)
      end.should eq({["sqli_error_based"], ["sqli_error_based"]})
    end
  end

  describe "SQL in a path segment" do
    it "is found by its error" do
      run("sqli_error_based", items { |value| "SELECT id, name FROM items WHERE id = #{value}" })
        .should eq([{"sqli_error_based", "path segment `17`: \"unrecognized token:\""}])
    end

    it "is found blind, as a number and as a string" do
      run("sqli_boolean_based", items(loud: false) { |value| "SELECT id, name FROM items WHERE id = #{value}" })
        .should eq([{"sqli_boolean_based", "path segment `17`"}])
      run("sqli_boolean_based", items(loud: false) { |value| "SELECT id, name FROM items WHERE id = '#{value}'" })
        .should eq([{"sqli_boolean_based", "path segment `17`"}])
    end

    it "is not found where the value is bound or read as a number" do
      bound = -> { items { |value| "SELECT id, name FROM items WHERE id = '#{value.gsub("'", "''")}'" } }
      number = -> { items { |value| "SELECT id, name FROM items WHERE id = #{value[/\A\d+/]? || 0}" } }
      {"sqli_error_based", "sqli_boolean_based"}.each do |id|
        run(id, bound.call).should be_empty
        run(id, number.call).should be_empty
      end
    end

    it "is not found where every unknown path gets the error message" do
      page = "<h1>Not found</h1><p>Popular: You have an error in your SQL syntax; check the manual</p>"
      origin = ProbeSimOrigin.new(->(req : String) { segment(req) == "17" ? {"200 OK", "Content-Type: text/html\r\n", "<h1>Why?</h1>"} : {"404 Not Found", "Content-Type: text/html\r\n", page} })
      run("sqli_error_based", origin).should be_empty
      origin.wire.map { |req| segment(req) }.should eq(["17", "17'\"", "17", "17\"'", "1987654321"])
    end

    it "is found where an unknown id gets another error" do
      {
        {"ORA-01756: quoted string not properly terminated", "ORA-01403: no data found"},
        {"PSQLException: ERROR: unterminated quoted string at or near \"'\"", "PSQLException: ERROR: value is out of range for type smallint"},
      }.each do |quoted, other|
        origin = ProbeSimOrigin.new(->(req : String) do
          value = segment(req)
          failed = value.includes?('\'') ? quoted : other
          value == "17" ? {"200 OK", JSON_TYPE, %({"id":17})} : {"500 Internal Server Error", JSON_TYPE, {error: failed}.to_json}
        end)
        run("sqli_error_based", origin).size.should eq(1)
        origin.wire.size.should eq(5)
      end
      # The segment names the table.
      db = DB.open("sqlite3::memory:?max_pool_size=1")
      db.exec("CREATE TABLE lamps (id INTEGER)")
      origin = ProbeSimOrigin.new(->(req : String) do
        db.query_all("SELECT id FROM #{segment(req)}", as: Int64)
        {"200 OK", JSON_TYPE, "[]"}
    rescue ex : SQLite3::Exception
      {"500 Internal Server Error", JSON_TYPE, {error: "sqlite3.OperationalError: #{ex.message}"}.to_json}
      end)
      run("sqli_error_based", origin, "/api/items/lamps", AGGRESSIVE).size.should eq(1)
    end

    it "names no other record in a request that writes" do
      {"DELETE", "PUT"}.each do |method|
        origin = items { |value| "SELECT id, name FROM items WHERE id = #{value}" }
        run("sqli_error_based", origin, opts: A::Options.new(allow_unsafe: true), method: method).size.should eq(1)
        origin.wire.map { |req| segment(req) }.should eq(["17", "17'\"", "17", "17\"'"])
      end
    end

    it "has an unknown id of the same kind" do
      {"17" => "1987654321", "1234567890123" => "1234567890876", "2024-01-15" => "1903-02-01", "550e8400e29b41d4" => "550e8400e29bbe2b"}
        .each { |id, other| A::ErrorBasedSqli.unknown(id).should eq(other) }
      A::ErrorBasedSqli.unknown("lamps").should start_with("gq")
    end

    it "takes no parameter's place" do
      query = (1..6).join('&') { |i| "p#{i}=v#{i}" }
      with_store do |store|
        plan = A::ErrorBasedSqli.new.plan(flow(store, "/api/items/17?#{query}")).not_nil!
        plan.params.map(&.name).should eq(["p1", "p2", "p3", "p4", "p5", "p6", "17"])
      end
    end
  end
end
