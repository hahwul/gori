require "../../spec_helper"
require "../../support/probe_harness"

private def queries(store, body : String? = nil, *, target = "/api/search", type = "application/json", status = 200, host = "acme.test", headers = "")
  detail = probe_capture_flow(store, "HTTP/1.1 #{status} OK\r\nContent-Type: application/json\r\n\r\n", status: status, host: host,
    content_type: "application/json", body: "{}", target: target, method: body ? "POST" : "GET", req_body: body,
    req_headers: "#{"Content-Type: #{type}\r\n" if body}#{headers}")
  probe_check(Gori::Probe::Passive::SearchDslInParam.new, detail).map(&.evidence)
end

private ES = %({"query":{"bool":{"must":[{"match":{"name":"x"}}],"must_not":[{"term":{"hidden":true}}]}}})

describe Gori::Probe::Passive::SearchDslInParam do
  it "reads a header whose name is not UTF-8" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", method: "POST", target: "/api/search",
        req_headers: "Content-Type: application/json\r\nX-\xff: 1\r\n", req_body: %({"query":{"match_all":{}}}))
      probe_check(Gori::Probe::Passive::SearchDslInParam.new, detail).size.should eq(1)
    end
  end

  it "flags an Elasticsearch query, in a body, a parameter, a string or a line" do
    with_store do |store|
      queries(store, ES).should eq(["Elasticsearch query (bool)"])
      queries(store, %({"index":"a","body":{"query":{"match_all":{}}}})).should eq(["Elasticsearch query (match_all)"])
      queries(store, %({"query":{"range":{"price":{"gte":1}}}})).should eq(["Elasticsearch query (range)"])
      queries(store, %({"index":"a"}\n#{ES}\n), type: "application/x-ndjson").should eq(["Elasticsearch query (bool)"])
      queries(store, target: "/api/search?q=#{URI.encode_www_form(ES)}").should eq(["q (query): Elasticsearch query (bool)"])
      queries(store, {"dsl" => ES}.to_json).should eq(["dsl (JSON): Elasticsearch query (bool)"])
    end
  end

  it "flags a MongoDB pipeline or condition" do
    with_store do |store|
      queries(store, %({"pipeline":[{"$match":{"status":"open"}},{"$group":{"_id":"$owner"}}]})).should eq(["MongoDB pipeline ($match $group)"])
      queries(store, %({"where":{"$or":[{"a":1},{"b":2}]}})).should eq(["MongoDB condition ($or)"])
      queries(store, target: "/api/x?filter=#{URI.encode_www_form(%({"$where":"1"}))}").should eq(["filter (query): MongoDB condition ($where)"])
      queries(store, target: "/api/x?q=#{URI.encode_www_form(%({"filter":{"$where":"1"}}))}").should eq(["q (query): MongoDB condition ($where)"])
    end
  end

  it "leaves an application's own search alone" do
    with_store do |store|
      [%({"query":"shoes","filters":{"term":"a"}}), %({"query":{"term":"shoes"}}), %({"query":{"range":{"from":1,"to":5}}}), %({"query":{"match":"a","size":5}}),
       %({"query":"query { match(id: 1) { id } }","variables":{"range":{"a":1}}}), %({"bool":true,"match":{"home":"a"}}), %({"events":[{"$set":{"a":1}}]}),
       %({"range":{"start":1}}), %([{"$sort":{"a":1}}]), %({"where":{"age":{"$gt":5}}})].each do |body|
        queries(store, body).should be_empty, body
      end
    end
  end

  it "leaves out services made to be asked like this" do
    with_store do |store|
      queries(store, ES, host: "x-dsn.algolia.net").should be_empty
      queries(store, ES, headers: "kbn-version: 8.1.0\r\n").should be_empty
      queries(store, %({"where":{"$or":[{"a":1}]}}), headers: "X-Parse-Application-Id: a\r\n").should be_empty
      queries(store, ES, status: 403).should be_empty
    end
  end

  it "reads a deep or a broken body without harm" do
    with_store do |store|
      queries(store, %({"a":) * 2000 + ES + "}" * 2000).should be_empty
      queries(store, ES[0..-2]).should be_empty
    end
  end

  it "flags the less common stages and clauses, and a body that says no type" do
    with_store do |store|
      queries(store, %({"pipeline":[{"$geoNear":{"near":1}},{"$limit":5}]})).should eq(["MongoDB pipeline ($geoNear $limit)"])
      queries(store, %({"query":{"ids":{"values":["1"]}}})).should eq(["Elasticsearch query (ids)"])
      queries(store, %({"size":0,"aggs":{"by":{"terms":{"field":"owner"}}}})).should eq(["Elasticsearch query (aggs)"])
      queries(store, ES, type: "text/plain").should eq(["Elasticsearch query (bool)"])
      queries(store, %({"aggs":{"by":"owner"}})).should be_empty
    end
  end

  it "leaves out OpenSearch Dashboards, Grafana and a Parse body" do
    with_store do |store|
      {"osd-version: 2.11.0\r\n", "X-Grafana-Org-Id: 1\r\n"}.each { |headers| queries(store, ES, headers: headers).should be_empty, headers }
      queries(store, %({"where":{"$or":[{"a":1}]},"_ApplicationId":"a"}), type: "text/plain").should be_empty
    end
  end

  it "tells a clause from an application's word of the same name" do
    with_store do |store|
      [%({"query":{"term":{"year":2026,"season":"fall"}}}), %({"query":{"terms":{"netDays":30}}}), %({"query":{"ids":{"in":[1]}}}), %({"query":{"range":{"price":{"from":1,"to":5}}}}),
       %({"aggregations":{"revenue":{"filter":{"a":1},"type":"sum"}}})].each { |body| queries(store, body).should be_empty, body }
      queries(store, %({"query":{"term":{"owner":"ann"}}})).should eq(["Elasticsearch query (term)"])
      queries(store, %({"query":{"bool":{"must":[{"term":{"event_type":"login"}}]}}}), target: "/api/logs").should eq(["Elasticsearch query (bool)"])
    end
  end
end
