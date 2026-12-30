require "json"
require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/probe_sim_origin"

private alias A = Gori::Probe::Active
private ID      = "graphql_batching"
private JSON_CT = "Content-Type: application/json\r\n"

# The aliases of each `{<alias>:__typename}` operation in a batch request body, in order.
private def aliases(req : String) : Array(String)
  body = req.split("\r\n\r\n", 2)[1]? || ""
  JSON.parse(body).as_a.map { |op| op["query"].as_s[/\{(\w+):/, 1] }
rescue
  [] of String
end

# Answers every request with `reply.call(aliases)`, so a refusal can only come from the rule.
private def origin(status = "200 OK", &reply : Array(String) -> String)
  ProbeSimOrigin.new(->(req : String) { {status, JSON_CT, reply.call(aliases(req))} })
end

private def gql_flow(store, *, target = "/graphql", method = "POST", body : String? = %({"query":"query Me{me{id}}"}))
  probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n",
    target: target, method: method, content_type: "application/json",
    req_headers: body ? JSON_CT : "", req_body: body)
end

private def run(origin, **kw) : Array(Gori::Probe::Detection)
  out = [] of Gori::Probe::Detection
  with_store { |store| out = probe_run_only(ID, gql_flow(store, **kw), origin) }
  out
end

private def batching_server
  origin { |names| "[" + names.map { |n| %({"data":{"#{n}":"Query"}}) }.join(",") + "]" }
end

describe A::GraphqlBatching do
  describe "fires on" do
    it "a server that answers each operation of an array in its own result" do
      o = batching_server
      dets = run(o)
      dets.size.should eq(1)
      d = dets.first
      d.code.should eq("graphql_batching")
      d.category.should eq(Gori::Probe::Category::INFOLEAK)
      d.severity.should eq(Gori::Store::Severity::Low)
      d.evidence.should eq("/graphql")
      o.wire.size.should eq(1)
      req = o.wire.first
      req.should start_with("POST /graphql HTTP/1.1\r\n")
      req.should contain("Content-Type: application/json")
      req.should_not contain("query Me") # never replays the captured operation
      names = aliases(req)
      names.size.should eq(2)
      names.uniq.size.should eq(2)
      names.each(&.should(match(/\A[_A-Za-z][_0-9A-Za-z]*\z/)))
    end

    it "an endpoint known only by its GraphQL JSON body" do
      run(batching_server, target: "/api/gw").size.should eq(1)
    end
  end

  describe "refuses" do
    it "an error object, a single result (bare or in an array), an array of errors and null data" do
      run(origin { %({"errors":[{"message":"Batching is disabled"}]}) }).should be_empty
      run(origin { |n| %({"data":{"#{n[0]}":"Query"}}) }).should be_empty
      run(origin { |n| %([{"data":{"#{n[0]}":"Query"}}]) }).should be_empty
      run(origin { %([{"errors":[{"message":"x"}]},{"errors":[{"message":"x"}]}]) }).should be_empty
      run(origin { %([{"data":null},{"data":null}]) }).should be_empty
    end

    it "an echo of the request body, whose aliases are not data keys" do
      echo = ProbeSimOrigin.new(->(req : String) { {"200 OK", JSON_CT, req.split("\r\n\r\n", 2)[1]} })
      run(echo).should be_empty
    end

    it "results that answer the wrong operation, both of them, or a third" do
      run(origin { |n| %([{"data":{"#{n[1]}":"Query"}},{"data":{"#{n[0]}":"Query"}}]) }).should be_empty
      both = ->(n : Array(String)) { %({"data":{"#{n[0]}":"Query","#{n[1]}":"Query"}}) }
      run(origin { |n| "[#{both.call(n)},#{both.call(n)}]" }).should be_empty
      run(origin { |n| %([{"data":{"#{n[0]}":"Query"}},{"data":{"#{n[1]}":"Query"}},{"data":{}}]) }).should be_empty
    end

    it "a batch answered with a non-2xx status" do
      run(origin("400 Bad Request") { |n| "[" + n.map { |a| %({"data":{"#{a}":"Query"}}) }.join(",") + "]" }).should be_empty
    end
  end

  describe "plans nothing for" do
    it "a GET or HEAD endpoint, where an array batch has no spelling" do
      o = batching_server
      run(o, method: "GET", body: nil).should be_empty
      run(o, target: "/graphql?query=%7Bme%7D", method: "GET", body: nil).should be_empty
      run(o, method: "HEAD", body: nil).should be_empty
      o.wire.should be_empty
    end

    it "a POST that is not GraphQL, and a malformed request line" do
      o = batching_server
      run(o, target: "/api/search", body: %({"query":{"match":{"title":"x"}}})).should be_empty
      run(o, target: "/graph ql", body: %({"query":"{me{id}}"})).should be_empty
      o.wire.should be_empty
    end
  end

  it "probes an endpoint once and keys the plan as dedup_key does" do
    rule = A::GraphqlBatching.new
    with_store do |store|
      a = gql_flow(store)
      b = gql_flow(store, body: %({"query":"query Other{x}"}))
      rule.dedup_key(a).should eq(rule.plan(a).try(&.dedup_key))
      rule.dedup_key(a).should eq(rule.dedup_key(b))
      rule.dedup_key(a).should_not eq(A::GraphqlIntrospection.new.dedup_key(a))
      seen = Set(String).new
      o = batching_server
      [a, b].each { |f| probe_run_only(ID, f, o, seen: seen) }
      o.wire.size.should eq(1)
    end
    rule.requests_per_flow.should eq(1..1)
  end

  # A server that turns a stranger away may answer a user.
  it "asks once for a stranger and once for a user" do
    with_store do |store|
      key = ->(headers : String) {
        A::GraphqlBatching.new.dedup_key(probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/graphql", method: "POST",
          req_headers: "#{JSON_CT}#{headers}", req_body: %({"query":"{me{id}}"})))
      }
      key.call("Cookie: _ga=1\r\n").should eq(key.call(""))
      key.call("Cookie: sessionid=1\r\n").should_not eq(key.call(""))
      key.call("Authorization: Bearer x\r\n").should eq(key.call("Cookie: sessionid=2\r\n"))
    end
  end
end
