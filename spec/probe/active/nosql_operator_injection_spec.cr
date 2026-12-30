require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/probe_sim_origin"

private alias A = Gori::Probe::Active
private ID = "nosql_operator_injection"

private USERS = {"alice" => "Alice Liddell, Wonderland", "bob" => "Bob Builder, Sunflower Valley",
                 "carol" => "Carol Danvers, Hala Station"}

private def listing(names : Array(String)) : String
  return "<p>No user matches that name.</p>" if names.empty?
  names.map { |n| "<li>#{USERS[n]}</li>" }.join
end

private def query_of(req : String) : Hash(String, String)
  target = req.lines.first.split(' ')[1]
  target.partition('?')[2].split('&').to_h { |p| k, _, v = p.partition('='); {URI.decode_www_form(k), URI.decode_www_form(v)} }
end

# A Mongo-backed lookup behind a `qs`-style parser: `name[$ne]=x` arrives as an operator.
private def mongo_origin
  ProbeSimOrigin.new(->(req : String) {
    q = query_of(req)
    names = if v = q["name"]?
              USERS.keys.select { |n| n == v }
            elsif v = q["name[$eq]"]?
              USERS.keys.select { |n| n == v }
            elsif v = q["name[$ne]"]?
              USERS.keys.reject { |n| n == v }
            else
              [] of String
            end
    {"200 OK", "", listing(names)}
  })
end

# Same parser, but the app stringifies the value first: both operator legs read `[object Object]`.
private def stringifying_origin
  ProbeSimOrigin.new(->(req : String) {
    q = query_of(req)
    v = q["name"]? || (q.keys.any?(&.starts_with?("name[")) ? "[object Object]" : nil)
    {"200 OK", "", listing(USERS.keys.select { |n| n == v })}
  })
end

private def lookup_flow(store, target = "/users?name=alice&lang=en")
  probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: target)
end

describe A::NosqlOperatorInjection do
  rule = A::NosqlOperatorInjection.new

  it "flags a parameter whose operators are evaluated, and only that one" do
    with_store do |store|
      origin = mongo_origin
      dets = probe_run_only(ID, lookup_flow(store), origin)
      dets.size.should eq(1)
      dets.first.code.should eq(ID)
      dets.first.severity.should eq(Gori::Store::Severity::Medium)
      dets.first.evidence.should eq("query param `name`")
      # The captured request and the quotes of each parameter, then the captured one before `name`'s `$eq`,
      # which goes first where the quotes got another page, both `$ne`, the captured one, 3 controls and
      # `name` twice more, with `$eq` once more behind it.
      origin.wire.size.should eq(16)
      asked = origin.wire.map(&.lines.first.split(' ')[1].partition("&__gori")[0])
      asked[1..2].should eq(["/users?name=alice%27%22&lang=en", "/users?name=alice&lang=en%27%22"])
      asked[4].should eq("/users?name%5B%24eq%5D=alice&lang=en")
      asked[5..6].should eq(["/users?name%5B%24ne%5D=alice&lang=en", "/users?name=alice&lang%5B%24ne%5D=en"])
      # The confirming pairs ask the same under URLs of their own.
      asked[11..].first(4).uniq.size.should eq(4)
      asked[11].should eq("/users?name%5b%24ne%5D=alice&lang=en")
    end
  end

  it "flags an operator that adds rows to a long page, and drops one the second pair does not repeat" do
    with_store do |store|
      filler = (1..80).map { |i| "<li>Section #{%w[alpine birch cedar dogwood][i % 4]} guide and price list</li>" }.join
      page = ->(names : Array(String)) { "<ul>#{filler}</ul>#{names.map { |x| "<p>#{x}</p>" }.join}" }
      flow = lookup_flow(store, "/users?name=alice")
      mongo = ProbeSimOrigin.new(->(req : String) {
        {"200 OK", "", page.call(query_of(req).has_key?("name[$ne]") ? ["bob"] : ["alice"])}
      })
      probe_run_only(ID, flow, mongo).size.should eq(1)
      n = 0
      once = ProbeSimOrigin.new(->(_req : String) { {"200 OK", "", page.call([(n += 1) == 2 ? "offer" : "alice"])} })
      probe_run_only(ID, flow, once).should be_empty
    end
  end

  # The repeated operator legs hold only the captured parameters.
  it "confirms on a server that refuses a parameter it does not know" do
    with_store do |store|
      {"400 Bad Request", "500 Internal Server Error"}.each do |status|
        mongo = mongo_origin
        strict = ProbeSimOrigin.new(->(req : String) {
          known = !req.lines.first.includes?("__gori_cache_bust")
          known ? {"200 OK", "", String.new(mongo.send(req.to_slice).body.not_nil!)} : {status, "", "unknown parameter"}
        })
        probe_run_only(ID, lookup_flow(store), strict).size.should eq(1), status
      end
    end
  end

  # A page that prints the query string in its links changes with every probe.
  it "flags an operator on a page that repeats the parameter's name" do
    with_store do |store|
      mongo = mongo_origin
      paged = ProbeSimOrigin.new(->(req : String) {
        query = req.lines.first.split(' ')[1].partition('?')[2]
        {"200 OK", "", %(#{String.new(mongo.send(req.to_slice).body.not_nil!)}<a href="/users?#{query}&page=2">next</a>)}
      })
      probe_run_only(ID, lookup_flow(store), paged).map(&.evidence).should eq(["query param `name`"])
    end
  end

  it "stays silent when the server stringifies the operator object" do
    with_store do |store|
      probe_run_only(ID, lookup_flow(store), stringifying_origin).should be_empty
    end
  end

  it "stays silent on a server that reflects the parameter name" do
    with_store do |store|
      echo = ProbeSimOrigin.new(->(req : String) {
        {"200 OK", "", "<p>Search fields: #{query_of(req).keys.join(", ")}</p>#{listing(["alice"])}"}
      })
      probe_run_only(ID, lookup_flow(store), echo).should be_empty
    end
  end

  it "does not read a filter's block page as a query result" do
    with_store do |store|
      waf = ProbeSimOrigin.new(->(req : String) {
        req.lines.first.includes?("%24ne") ? {"403 Forbidden", "", "blocked"} : {"200 OK", "", listing(["alice"])}
      })
      probe_run_only(ID, lookup_flow(store), waf).should be_empty
    end
  end

  it "does not read a validator's 400 on one operator as a query result" do
    with_store do |store|
      filter = ProbeSimOrigin.new(->(req : String) {
        req.lines.first.includes?("%24ne") ? {"400 Bad Request", "", "invalid filter"} : {"200 OK", "", listing(["alice"])}
      })
      probe_run_only(ID, lookup_flow(store), filter).should be_empty
      strict = ProbeSimOrigin.new(->(req : String) {
        req.lines.first.includes?("%24ne") ? {"422 Unprocessable Entity", "", "invalid filter"} : {"200 OK", "", listing(["alice"])}
      })
      probe_run_only(ID, lookup_flow(store), strict).should be_empty
    end
  end

  it "declines an endpoint whose two baselines disagree" do
    with_store do |store|
      n = 0
      # The two baselines send identical bytes, but the endpoint answers the second of them differently.
      # The eq/ne legs behave like the mongo origin, so WITHOUT the stability check the eq leg would
      # match the first baseline and the ne leg would not: the two-baseline guard is what declines.
      jitter = ProbeSimOrigin.new(->(req : String) {
        n += 1
        q = query_of(req)
        names = if n == 4
                  USERS.keys # the unstable 2nd baseline
                elsif v = q["name[$ne]"]?
                  USERS.keys.reject { |nm| nm == v }
                else
                  USERS.keys.select { |nm| nm == (q["name"]? || q["name[$eq]"]?) }
                end
        {"200 OK", "", listing(names)}
      })
      probe_run_only(ID, lookup_flow(store), jitter).should be_empty
    end
  end

  it "splices a JSON operator object under allow_unsafe, keeping the value bytes" do
    with_store do |store|
      body = %({"user":"alice","pass":"wrong","remember":true})
      flow = probe_capture_flow(store, "HTTP/1.1 401 Unauthorized\r\n\r\n", method: "POST", target: "/login",
        req_headers: "Content-Type: application/json\r\nContent-Length: #{body.bytesize}\r\n", req_body: body)
      rule.plan(flow).should be_nil
      login = ProbeSimOrigin.new(->(req : String) {
        json = JSON.parse(req.partition("\r\n\r\n")[2])
        pass = json["pass"]
        ok = (h = pass.as_h?) && h["$ne"]? && h["$ne"] != "secret"
        ok ? {"200 OK", "", "<p>Welcome back, Alice. Your dashboard is ready.</p>"} : {"401 Unauthorized", "", "<p>Invalid credentials</p>"}
      })
      dets = probe_run_only(ID, flow, login, A::Options.new(allow_unsafe: true))
      dets.size.should eq(1)
      dets.first.evidence.should eq("json param `pass`")
      sent = login.wire.find!(&.includes?(%("user":"alice","pass":{)))
      sent.should contain(%({"user":"alice","pass":{"\\u0024ne":"wrong"},"remember":true}))
      sent.should contain("Content-Length: #{sent.partition("\r\n\r\n")[2].bytesize}")
    end
  end

  it "puts the operator into a JSON document that a query parameter holds" do
    with_store do |store|
      find = ProbeSimOrigin.new(->(req : String) {
        name = (JSON.parse(query_of(req)["filter"]) rescue nil).try(&.["name"])
        op = name.try(&.as_h?)
        {"200 OK", "", listing(USERS.keys.select { |n| op ? (op.has_key?("$ne") ? n != op["$ne"] : n == op["$eq"]?) : n == name })}
      })
      flow = lookup_flow(store, "/users?filter=%7B%22name%22%3A%22alice%22%7D&page=1")
      probe_run_only(ID, flow, find).map(&.evidence).should eq(["json param `filter.name`"])
    end
  end

  it "renames a form field in place and re-frames the body" do
    with_store do |store|
      flow = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", method: "POST", target: "/find",
        req_headers: "Content-Type: application/x-www-form-urlencoded\r\nContent-Length: 18\r\n", req_body: "a=1&user=alice&b=2")
      plan = rule.plan(flow, A::Options.new(allow_unsafe: true)).not_nil!
      wire = plan.followups.map { |r| String.new(r) }.find!(&.includes?("user%5B%24ne"))
      wire.should end_with("\r\n\r\na=1&user%5B%24ne%5D=alice&b=2")
      wire.should contain("Content-Length: 29")
    end
  end

  # `$ne` in the filter of a write names every other document.
  it "asks a write only under aggressive, whichever way the request says it is one" do
    with_store do |store|
      unsafe = A::Options.new(allow_unsafe: true)
      aggressive = A::Options.new(allow_unsafe: true, aggressive: true)
      form = ->(method : String, body : String, header : String) do
        probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", method: method, target: "/users/find", req_body: body,
          req_headers: "Content-Type: application/x-www-form-urlencoded\r\nContent-Length: #{body.bytesize}\r\n#{header}")
      end
      writes = %w[PUT PATCH DELETE].map { |method| form.call(method, "name=alice", "") }
      writes << form.call("POST", "_method=delete&name=alice", "")
      writes << form.call("POST", "name=alice", "X-HTTP-Method-Override: PATCH\r\n")
      writes.each do |flow|
        origin = mongo_origin
        probe_run_only(ID, flow, origin, unsafe).should be_empty
        origin.wire.should be_empty
        rule.dedup_key(flow, unsafe).should be_nil
        rule.aggressive_only?(flow).should be_true
        rule.plan(flow, aggressive).not_nil!.dedup_key.should eq(rule.dedup_key(flow, aggressive))
      end

      {form.call("POST", "name=alice", ""), form.call("POST", "_method=post&name=alice", "")}.each do |flow|
        rule.plan(flow, unsafe).should_not be_nil
        rule.aggressive_only?(flow).should be_false
      end
      rule.aggressive_only?(lookup_flow(store)).should be_false
    end
  end

  it "keys by endpoint and parameter set, and dedups repeats" do
    with_store do |store|
      flow = lookup_flow(store)
      key = rule.dedup_key(flow).not_nil!
      key.should eq(rule.plan(flow).not_nil!.dedup_key)
      key.should start_with("#{ID}|acme.test:443|GET|/users|")
      seen = Set(String).new
      probe_run_only(ID, flow, mongo_origin, seen: seen).size.should eq(1)
      again = mongo_origin
      probe_run_only(ID, lookup_flow(store, "/users?lang=fr&name=bob"), again, seen: seen).should be_empty
      again.wire.should be_empty
    end
  end

  it "does not plan without a parameter, or for HEAD" do
    with_store do |store|
      rule.dedup_key(lookup_flow(store, "/users")).should be_nil
      head = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", method: "HEAD", target: "/users?name=alice")
      rule.plan(head, A::Options.new(allow_unsafe: true)).should be_nil
    end
  end
end
