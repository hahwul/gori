require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/probe_sim_origin"

private JS        = "Content-Type: application/javascript\r\n"
private JSON_TYPE = "Content-Type: application/json\r\n"
private DATA      = %({"id":7,"email":"kim@shop.test","balance":120})
private LOGIN     = {"401 Unauthorized", JSON_TYPE, %({"error":"login"})}

private def run(target = "/api/me", headers = "X-Requested-With: XMLHttpRequest\r\nCookie: sid=s3ss10n; lang=ko\r\n", body = DATA, type = "application/json",
                method = "GET", &server : String, URI::Params -> {String, String, String}) : {Array(Gori::Probe::Detection), Array(String)}
  hits = [] of Gori::Probe::Detection
  origin = ProbeSimOrigin.new(->(req : String) { server.call(req, URI::Params.parse(req.lines.first.split(' ')[1].partition('?')[2])) })
  with_store do |store|
    detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: #{type}\r\n\r\n", target: target, content_type: type, body: body,
      req_headers: headers, method: method)
    hits = probe_run_only("jsonp_active", detail, origin)
  end
  {hits, origin.wire}
end

private def signed_in?(req : String) : Bool
  req.includes?("sid=s3ss10n")
end

describe Gori::Probe::Active::JsonpActive do
  it "flags data that is wrapped in a call when a callback is named" do
    hits, sent = run do |req, query|
      next LOGIN unless signed_in?(req)
      (name = query["callback"]?) ? {"200 OK", JS, "/**/#{name}(#{DATA});"} : {"200 OK", JSON_TYPE, DATA}
    end
    hits.map { |hit| {hit.code, hit.severity, hit.evidence} }
      .should eq([{"jsonp_credentialed", Gori::Store::Severity::Medium, "callback parameter added, other data without the session"}])
    sent.size.should eq(2)
    sent[0].should contain("Sec-Fetch-Dest: script")
    sent[0].should_not contain("X-Requested-With")
    sent[1].should_not contain("sid=")
  end

  it "knows the other names, and keeps the query" do
    hits, sent = run("/api/me?fields=all") do |req, query|
      signed_in?(req) && query["fields"]? == "all" && query["cb"]? ? {"200 OK", JS, "#{query["cb"]}(#{DATA})"} : LOGIN
    end
    hits.map(&.evidence).should eq(["cb parameter added, other data without the session"])
    sent[0].lines.first.should match(/\AGET \/api\/me\?fields=all&callback=gq/)
  end

  it "counts a call in a JSON type only where a browser runs it" do
    call = ->(extra : String) do
      ->(req : String, query : URI::Params) { signed_in?(req) ? {"200 OK", JSON_TYPE + extra, "#{query["callback"]}(#{DATA})"} : LOGIN }
    end
    run(&call.call("")).[0].size.should eq(1)
    run(&call.call("X-Content-Type-Options: nosniff\r\n")).[0].should be_empty
  end

  it "leaves an answer that the browser keeps from other sites" do
    {"same-origin" => 0, "same-site" => 0, "cross-origin" => 1}.each do |policy, found|
      head = "#{JS}Cross-Origin-Resource-Policy: #{policy}\r\n"
      run { |req, query| signed_in?(req) ? {"200 OK", head, "#{query["callback"]}(#{DATA})"} : LOGIN }[0].size.should eq(found)
    end
  end

  it "reads the ways in which servers write the call" do
    [->(name : String) { "typeof #{name} === 'function' && #{name}(#{DATA});" }, ->(name : String) { "window.#{name} && window.#{name}(#{DATA})" },
     ->(name : String) { "#{name}(#{DATA.to_json})" }, ->(name : String) { "#{name}(#{DATA});/* 12ms */" }].each do |call|
      run { |req, query| signed_in?(req) ? {"200 OK", JS, call.call(query["callback"])} : LOGIN }[0].size.should eq(1)
    end
  end

  it "leaves public data that changes by itself" do
    views = 0
    {-> { %({"id":7,"email":"kim@shop.test","balance":#{views += 1}}) }, -> { %([{"n":1},{"n":2},{"n":3}]).tr("123", %w[231 312 123][(views += 1) % 3]) }}.each do |data|
      run(body: data.call) { |_, query| {"200 OK", JS, "#{query["callback"]}(#{data.call})"} }[0].should be_empty
    end
    run(body: %({"user":"kim","at":1})) { |req, query| {"200 OK", JS, %(#{query["callback"]}({"user":#{signed_in?(req) ? %("kim") : "null"},"at":#{views += 1}}))} }[0].size.should eq(1)
  end

  it "flags what grew since the capture" do
    [[%({"ok":true,"messages":[{"id":1}]}), %({"ok":true,"messages":[{"id":2},{"id":1}]}), %({"ok":true,"messages":[]})],
     [%({"total":1,"orders":[{"id":1}]}), %({"total":2,"orders":[{"id":1},{"id":2}]}), %({"total":0,"orders":[]})],
     [%({"code":0,"data":{"name":"kim","email":"kim@shop.test"}}), %({"code":0,"data":{"name":"kim","email":"kim@shop.test","badge":1}}), %({"code":0,"data":{"name":"guest","email":null}})]].each do |(captured, mine, theirs)|
      run(body: captured) { |req, query| {"200 OK", JS, "#{query["callback"]}(#{signed_in?(req) ? mine : theirs})"} }[0].size.should eq(1)
    end
  end

  it "reads a hostile answer in linear time" do
    nested = ->(last : String) { "[" * 500 + %("",) * 60_000 + last + "]" * 500 }
    started = Time.instant
    run(body: nested.call("1")) { |req, query| {"200 OK", JS, "#{query["callback"]}(#{nested.call(signed_in?(req) ? "2" : "3")})"} }
    (Time.instant - started).should be < 1.second
  end

  it "leaves a refusal that is wrapped in the call" do
    [%({"code":403,"message":"Referer not allowed"}), %({"success":false,"message":"no"})].each do |refusal|
      hits, sent = run { |req, query| {"200 OK", JS, "#{query["callback"]}(#{signed_in?(req) ? refusal : %({"code":401})})"} }
      hits.should be_empty
      sent.size.should eq(1)
    end
  end

  it "leaves what anybody gets" do
    hits, sent = run { |_, query| {"200 OK", JS, "#{query["callback"]}(#{DATA})"} }
    hits.should be_empty
    sent.size.should eq(2)
  end

  it "leaves an endpoint that ignores the parameter, repeats it or refuses it, after one request" do
    [->(_req : String, _query : URI::Params) { {"200 OK", JSON_TYPE, DATA} },
     ->(_req : String, query : URI::Params) { {"200 OK", JSON_TYPE, {args: {callback: query["callback"]}}.to_json} },
     ->(_req : String, query : URI::Params) { {"400 Bad Request", JS, "#{query["callback"]}(#{DATA})"} },
     ->(_req : String, query : URI::Params) { {"200 OK", JS, %(#{query["callback"]}({"error":"login"}))} },
     ->(_req : String, query : URI::Params) { {"200 OK", JS, "#{query["callback"]}()"} }].each do |server|
      hits, sent = run(&server)
      hits.should be_empty
      sent.size.should eq(1)
    end
  end

  it "asks nothing where no cookie signs in, a callback was named already or there was no data" do
    echo = ->(_req : String, query : URI::Params) { {"200 OK", JS, "#{query["callback"]}(#{DATA})"} }
    run(headers: "Authorization: Bearer abc\r\nCookie: sid=s3ss10n\r\n", &echo)[1].should be_empty
    run(headers: "Accept: */*\r\n", &echo)[1].should be_empty
    run("/api/me?callback=cb1", &echo)[1].should be_empty
    run(body: %({"error":"login"}), &echo)[1].should be_empty
    run(body: "[]", &echo)[1].should be_empty
    run(type: "text/html", &echo)[1].should be_empty
    run(method: "POST", &echo)[1].should be_empty
  end
end
