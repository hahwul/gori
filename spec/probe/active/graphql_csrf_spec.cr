require "json"
require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/probe_sim_origin"

private alias A = Gori::Probe::Active
private ID      = "graphql_csrf"
private JSON_CT = "Content-Type: application/json\r\n"
private SESSION = "Cookie: sid=s3ss10n\r\n"

private record Call, method : String, type : String, document : String, headers : String

# The GraphQL document of a request, wherever its method and type put it.
private def call(req : String) : Call
  head, _, body = req.partition("\r\n\r\n")
  method, target, _ = head.lines.first.split(' ')
  type = head[/^content-type: ([^;\r\n]+)/im, 1]? || ""
  document = if method == "GET"
               URI::Params.parse(target.partition('?')[2])["query"]? || ""
             elsif type == "application/x-www-form-urlencoded"
               URI::Params.parse(body)["query"]? || ""
             else
               body[/"query":"([^"]+)"/, 1]? || ""
             end
  Call.new(method, type, document, head)
end

private ME = %({"data":{"me":{"id":"7","orders":[{"id":"1"}]}}})

private def answer(document : String, root = "Mutation") : String
  document.starts_with?("mutation") ? %({"data":{"#{document[/\{(\w+):/, 1]?}":"#{root}"}}) : ME
end

# A server that runs a mutation sent one of the `ways` ("GET" or a media type), and refuses the rest.
private def server(*ways : String, &check : Call -> Bool)
  ProbeSimOrigin.new(->(req : String) {
    c = call(req)
    if ways.includes?(c.method == "GET" ? "GET" : c.type) && check.call(c)
      {"200 OK", JSON_CT, answer(c.document)}
    else
      {"400 Bad Request", JSON_CT, %({"errors":[{"message":"refused"}]})}
    end
  })
end

private def server(*ways : String)
  server(*ways) { true }
end

private def gql_flow(store, headers = SESSION, *, target = "/graphql", method = "POST",
                     body : String? = %({"query":"mutation Like{like(id:7){id}}"}), shown = ME)
  probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n",
    target: target, method: method, content_type: "application/json", body: shown,
    req_headers: "#{headers}#{JSON_CT if body}", req_body: body)
end

private def run(origin, headers = SESSION, **kw) : Array(Gori::Probe::Detection)
  out = [] of Gori::Probe::Detection
  with_store { |store| out = probe_run_only(ID, gql_flow(store, headers, **kw), origin) }
  out
end

private ALL = {"GET", "application/x-www-form-urlencoded", "text/plain", "multipart/form-data"}

describe A::GraphqlCsrf do
  it "flags a mutation that a GET runs, with one request that changes nothing" do
    origin = server("GET")
    d = run(origin).first
    d.code.should eq(ID)
    d.severity.should eq(Gori::Store::Severity::Medium)
    d.evidence.should eq("/graphql: GET (session not checked)")
    origin.wire.size.should eq(1)
    call(origin.wire[0]).document.should match(/\Amutation\{g[0-9a-f]{12}:__typename\}\z/)
    origin.wire[0].should_not contain("Like") # never replays a captured mutation
  end

  ALL.each_with_index do |way, i|
    next if i.zero?
    it "flags one that only a POST of #{way} runs, as Low" do
      origin = server(way)
      d = run(origin).first
      d.severity.should eq(Gori::Store::Severity::Low)
      d.evidence.should eq("/graphql: POST #{way} (session not checked)")
      d.leg.should eq(i)
      origin.wire.size.should eq(i + 1)
    end
  end

  it "sends what a browser sends for another site and nothing the client added" do
    headers = "#{SESSION}X-CSRF-Token: abc\r\nApollo-Require-Preflight: true\r\nX-Requested-With: XMLHttpRequest\r\nReferer: https://acme.test/\r\n"
    origin = server("none")
    run(origin, headers).should be_empty
    origin.wire.size.should eq(4)
    origin.wire.each do |req|
      req.should contain("Cookie: sid=s3ss10n\r\n")
      req.should contain("Sec-Fetch-Site: cross-site\r\n")
      req.should_not match(/csrf-token|preflight|requested-with|referer|application\/json\r\n.*query=/i)
      req.scan(/^host:/im).size.should eq(1)
    end
    origin.wire[0].should_not match(/^(origin|content-type|content-length):/im)
    origin.wire[0].should contain("Accept: text/html") # a link that is followed
    origin.wire[0].should contain("Sec-Fetch-Mode: navigate\r\n")
    origin.wire[1..].each do |req|
      req.should contain("Origin: https://gori-csrf-probe.example\r\n")
      req[/Content-Length: (\d+)/, 1].to_i.should eq(req.partition("\r\n\r\n")[2].bytesize)
    end
  end

  describe "with a captured query" do
    query = %({"operationName":"Me","variables":{"n":2},"query":"query Me($n:Int){me{id orders(first:$n){id}}}"})

    it "asks it once more, the way that worked" do
      origin = server("GET")
      run(origin, body: query).map(&.evidence).should eq(["/graphql: GET"])
      origin.wire.size.should eq(2)
      params = URI::Params.parse(origin.wire[1].lines.first.split(' ')[1].partition('?')[2])
      params["query"].should eq("query Me($n:Int){me{id orders(first:$n){id}}}")
      JSON.parse(params["variables"]).should eq(JSON.parse(%({"n":2})))
      params["operationName"].should eq("Me")
      origin = server("text/plain")
      run(origin, body: query).size.should eq(1)
      JSON.parse(origin.wire.last.partition("\r\n\r\n")[2]).should eq(JSON.parse(query))
    end

    it "stays silent on a server that runs the request as nobody" do
      {
        %({"data":{"me":null}}), %({"data":null,"errors":[{"message":"sign in"}]}), %({"errors":[{"message":"sign in"}]}),
        %({"data":{"me":{"id":"7","orders":[]}}}), "<html>sign in</html>",
      }.each do |nobody|
        origin = ProbeSimOrigin.new(->(req : String) {
          document = call(req).document
          {"200 OK", JSON_CT, document.starts_with?("mutation") ? answer(document) : nobody}
        })
        run(origin, body: query).should be_empty
      end
    end

    it "takes another answer to the same user for what it is" do
      {
        %({"data":{"me":{"id":"7","orders":[{"id":null}]}}}), %({"data":{"me":{"id":"7","orders":[{"total":3}]}}}),
        %({"data":{"me":{"id":"7","orders":[{"id":"1"}]}},"errors":[{"message":"one resolver"}]}),
        %({"data":{"me":{"id":"7","orders":[{"id":"#{"1" * 300_000}"}]}}}),
      }.each do |signed_in|
        origin = ProbeSimOrigin.new(->(req : String) {
          document = call(req).document
          {"200 OK", JSON_CT, document.starts_with?("mutation") ? answer(document) : signed_in}
        })
        run(origin, body: query).map(&.evidence).should eq(["/graphql: GET"])
      end
    end

    it "asks it after an answer that is too long to be compared" do
      long = %({"data":{"me":{"id":"#{"7" * 300_000}"}}})
      nobody = [
        %({"data":{"me":null}}), %({"data":{"me":[]}}), %({"errors":[{"message":"sign in"}]}),
        %({"data":{"me":{"edges":[],"pageInfo":{"hasNextPage":false}}}}), %({"data":{"me":null,"config":{"theme":"dark"}}}),
      ]
      shorter = %({"data":{"me":{"id":"#{"7" * 200_000}"}}})
      ([long, shorter] + nobody).each do |now|
        origin = ProbeSimOrigin.new(->(req : String) {
          document = call(req).document
          {"200 OK", JSON_CT, document.starts_with?("mutation") ? answer(document) : now}
        })
        run(origin, body: query, shown: long).empty?.should eq(nobody.includes?(now))
        origin.wire.size.should eq(2)
      end
    end

    it "judges by the mutation alone when the query was refused for its size or rate, or had no data before" do
      {"429 Too Many Requests", "414 URI Too Long", "431 Request Header Fields Too Large", "413 Content Too Large"}.each do |status|
        origin = ProbeSimOrigin.new(->(req : String) {
          document = call(req).document
          document.starts_with?("mutation") ? {"200 OK", JSON_CT, answer(document)} : {status, "", ""}
        })
        run(origin, body: query).map(&.evidence).should eq(["/graphql: GET (session not checked)"])
      end
      origin = server("GET")
      run(origin, body: query, shown: %({"data":{"me":null},"errors":[{"message":"x"}]})).size.should eq(1)
      origin.wire.size.should eq(1)
    end

    it "never sends again an operation that may write" do
      ["query A{a} mutation B{b}", "subscription S{s}", "mutation{like}"].each do |document|
        origin = server(*ALL)
        run(origin, body: {query: document}.to_json).size.should eq(1)
        origin.wire.size.should eq(1)
      end
    end
  end

  it "stays silent on a server that checks the origin, a header or the fetch metadata" do
    run(server(*ALL) { |c| !c.headers.includes?("cross-site") }).should be_empty
    run(server(*ALL, &.headers.matches?(/x-csrf-token/i)), "#{SESSION}X-CSRF-Token: abc\r\n").should be_empty
    run(server("application/x-www-form-urlencoded") { |c| !c.headers.includes?("gori-csrf-probe") }).should be_empty
  end

  it "reads only a result of its own operation as a hit" do
    reply = ->(status : String, body : String -> String) do
      ProbeSimOrigin.new(->(req : String) { {status, JSON_CT, body.call(call(req).document)} })
    end
    run(reply.call("405 Method Not Allowed", ->(d : String) { answer(d) })).should be_empty
    run(reply.call("200 OK", ->(d : String) { %({"errors":[{"message":"no mutations: #{d}"}]}) })).should be_empty
    run(reply.call("200 OK", ->(d : String) { d })).should be_empty
    run(reply.call("200 OK", ->(d : String) { "<html>#{answer(d)}</html>" })).should be_empty
    run(reply.call("200 OK", ->(_d : String) { %({"data":{"__typename":"Mutation"}}) })).should be_empty
    run(reply.call("200 OK", ->(d : String) { %({"data":{"#{d[/\{(\w+):/, 1]?}":null}}) })).should be_empty
    run(reply.call("200 OK", ->(d : String) { answer(d, "Query") })).should be_empty
    {"query_root", "RootQuery", "RootQueryType"}.each do |root|
      run(reply.call("200 OK", ->(d : String) { answer(d, root) })).should be_empty
    end
    run(reply.call("200 OK", ->(d : String) { answer(d, "mutation_root") })).size.should eq(1)
  end

  it "asks nothing where a cookie is not what signs the request in" do
    [
      "", "Cookie: _ga=GA1.2.3.4; __cf_bm=x\r\n", "#{SESSION}Authorization: Bearer abc\r\n",
      "#{SESSION}X-Access-Token: abc\r\n", "#{SESSION}X-Api-Key: abc\r\n", "#{SESSION}access-token: abc\r\n",
      "#{SESSION}X-Auth: abc\r\n", "#{SESSION}X-Session-Id: abc\r\n", "#{SESSION}X-Hasura-Admin-Secret: abc\r\n",
      "Cookie: csrftoken=abc\r\n", "Cookie: _ga=1; XSRF-TOKEN=abc\r\n",
    ].each do |headers|
      origin = server(*ALL)
      run(origin, headers).should be_empty
      origin.wire.should be_empty
    end
    run(server("GET"), "#{SESSION}Authorization: \r\n").size.should eq(1)
    # A CSRF token, an author and an account index are no credentials.
    {"RequestVerificationToken", "X-Anti-Forgery-Token", "requesttoken", "X-Author", "X-Goog-AuthUser", "X-Authority"}.each do |name|
      run(server("GET"), "#{SESSION}#{name}: abc\r\n").size.should eq(1)
    end
  end

  it "asks nothing of a request that is not GraphQL" do
    origin = server(*ALL)
    run(origin, target: "/api/search", body: %({"query":{"match":{"title":"x"}}})).should be_empty
    run(origin, method: "PUT").should be_empty
    origin.wire.should be_empty
    run(server("GET"), target: "/api/gw").first.evidence.should eq("/api/gw: GET (session not checked)")
  end

  it "cuts a long path rather than what was found there" do
    evidence = run(server("GET"), target: "/#{"a" * 150}/graphql").first.evidence.not_nil!
    evidence.size.should eq(120)
    evidence.should end_with(": GET (session not checked)")
  end

  it "probes an endpoint once, whichever method it was captured with" do
    rule = A::GraphqlCsrf.new
    with_store do |store|
      post = gql_flow(store)
      get = gql_flow(store, method: "GET", target: "/graphql?query=%7Bme%7Bid%7D%7D", body: nil)
      rule.dedup_key(post).should eq(rule.plan(post).try(&.dedup_key))
      rule.dedup_key(post).should eq(rule.dedup_key(get))
    end
    rule.requests_per_flow.should eq(1..5)
  end
end
