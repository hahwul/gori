require "../../spec_helper"
require "../../support/probe_harness"

private alias Kind = Gori::FlowSource::Kind

private DSL = %({"query":{"match_all":{}}})

private def insert(store, *, source : Kind = Kind::Proxy, headers = "", rewrite : Gori::Store::Rewrite? = nil, body = DSL,
                   original : Bytes? = nil) : Gori::Store::FlowDetail
  head = "POST /api/search HTTP/1.1\r\nHost: acme.test\r\nContent-Type: application/json\r\n#{headers}\r\n"
  request = Gori::Store::CapturedRequest.new(created_at: 1_000_i64, scheme: "https", host: "acme.test", port: 443,
    method: "POST", target: "/api/search", http_version: "HTTP/1.1", head: head.to_slice, body: body.to_slice, source: source,
    intercept_original: original)
  request.rewrite = rewrite
  id = store.insert_flow(request)
  store.update_response(Gori::Store::CapturedResponse.new(flow_id: id, status: 200,
    head: "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n".to_slice, body: "[]".to_slice, reason: "OK",
    content_type: "application/json", duration_us: 1_i64))
  store.get_flow_for_scan(id, 65_536).not_nil!
end

private def app(detail) : Gori::Probe::Passive::Context?
  Gori::Probe::Passive::Context.new(detail).app
end

describe "Gori::Probe::Passive::Context#app" do
  it "is a request the proxy captured, or one read from somebody's capture" do
    with_store do |store|
      {Kind::Proxy, Kind::Import}.each { |source| app(insert(store, source: source)).should_not be_nil, source.to_s }
      Kind.values.select(&.sent_by_gori?).each { |source| app(insert(store, source: source)).should be_nil, source.to_s }
    end
  end

  it "is not one the tester edited, typed into the browser or sent with a tool" do
    with_store do |store|
      app(insert(store, original: "POST /api/search HTTP/1.1\r\n\r\n".to_slice)).should be_nil
      app(insert(store, headers: "Sec-Fetch-Site: none\r\n")).should be_nil
      app(insert(store, headers: "Sec-Fetch-Site: same-origin\r\n")).should_not be_nil
      {"curl/8.7.1", "python-requests/2.32", "sqlmap/1.8 (https://sqlmap.org)", "Mozilla/5.00 (Nikto/2.5.0)", "Fuzz Faster U Fool v2.1.0",
       "PostmanRuntime/7.39.0", "insomnia/9.3.2", "httpx - Open-source project (github.com/projectdiscovery/httpx)",
       "Mozilla/5.0 (Windows NT; Windows NT 10.0; en-US) WindowsPowerShell/5.1.22621"}.each do |agent|
        app(insert(store, headers: "User-Agent: #{agent}\r\n")).should be_nil, agent
      end
      {"Mozilla/5.0 (Macintosh)", "okhttp/4.12.0", "Curly/1.0", "Go-http-client/2.0"}.each do |agent|
        app(insert(store, headers: "User-Agent: #{agent}\r\n")).should_not be_nil, agent
      end
    end
  end

  it "tells a typed address from a request of an extension, and without Sec-Fetch-* over plain HTTP" do
    with_store do |store|
      typed = "Upgrade-Insecure-Requests: 1\r\n"
      app(insert(store, headers: "Sec-Fetch-Site: none\r\nSec-Fetch-Mode: navigate\r\n")).should be_nil
      app(insert(store, headers: "Sec-Fetch-Site: none\r\nSec-Fetch-Mode: cors\r\n")).should_not be_nil
      get = ->(scheme : String, headers : String) { app(probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", scheme: scheme, req_headers: headers)) }
      get.call("http", typed).should be_nil
      get.call("http", "#{typed}Referer: http://acme.test/\r\n").should_not be_nil
      get.call("http", "").should_not be_nil
      get.call("https", typed).should_not be_nil
    end
  end

  it "asks who sent it by the headers from before a Match&Replace rule" do
    with_store do |store|
      hits = [Gori::Store::RuleRef.new(Gori::Store::RuleScope::Project, 1_i64)]
      chrome, curl = "User-Agent: Mozilla/5.0 (Macintosh)\r\n", "User-Agent: curl/8.7.1\r\n"
      same, none = "Sec-Fetch-Site: same-origin\r\n", "Sec-Fetch-Site: none\r\n"
      { {curl, chrome, false}, {chrome, curl, true}, {same, none, true}, {none, "", false} }.each do |before, after, counts|
        original = "POST /api/search HTTP/1.1\r\nHost: acme.test\r\nContent-Type: application/json\r\n#{before}\r\n".to_slice
        detail = insert(store, headers: after, rewrite: Gori::Store::Rewrite.new(hits, original, nil))
        (!app(detail).nil?).should eq(counts), "#{before} -> #{after}"
      end
    end
  end

  it "knows a WebSocket over HTTP/2 by the stored head" do
    row = Gori::Store::FlowRow.new(1_i64, 1_i64, "https", "CONNECT", "acme.test", 443, "/ws", 200, 1_i64, Gori::Store::FlowState::Complete,
      nil, nil, nil, source: Kind::Proxy)
    detail = Gori::Store::FlowDetail.new(row, "HTTP/2", "CONNECT /ws HTTP/2\r\nHost: acme.test\r\nX-Gori-Protocol: websocket\r\n\r\n".to_slice, nil,
      "HTTP/2 200 OK\r\n\r\n".to_slice, nil)
    detail.client_request = {"CONNECT /ws HTTP/2\r\nHost: acme.test\r\n\r\n".to_slice, nil}
    context = Gori::Probe::Passive::Context.new(detail)
    context.websocket?.should be_true
    context.app.not_nil!.websocket?.should be_true
    context.app.not_nil!.response.should be_nil
  end

  it "reads a request that a Match&Replace rule changed as it was before" do
    with_store do |store|
      hits = [Gori::Store::RuleRef.new(Gori::Store::RuleScope::Project, 1_i64)]
      before = "POST /api/search HTTP/1.1\r\nHost: acme.test\r\nContent-Type: application/json\r\n\r\n".to_slice
      tagged = insert(store, headers: "X-User-Role: admin\r\n", rewrite: Gori::Store::Rewrite.new(hits, before, nil))
      seen = app(tagged).not_nil!
      seen.req.headers.get?("X-User-Role").should be_nil
      seen.request_body_text.should eq(DSL)

      changed = insert(store, rewrite: Gori::Store::Rewrite.new(hits, before, %({"query":"shoes"}).to_slice))
      app(changed).not_nil!.request_body_text.should eq(%({"query":"shoes"}))
    end
  end

  it "is not a send from a Repeater tab" do
    record = Gori::Store::RepeaterRecord.new(1_i64, "https://acme.test", "GET / HTTP/1.1\nHost: acme.test\n\n".to_slice, false, true, nil, 0,
      "HTTP/1.1 200 OK\r\n\r\n".to_slice, nil, nil, 1_i64, nil, nil)
    detail = Gori::Probe.detail_from_repeater(record).not_nil!
    app(detail).should be_nil
  end
end

describe "Gori::Probe::Passive::Context#inputs" do
  it "names each value by its own name, whatever holds it" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", method: "POST", target: "/x?a%5Bb%5D=1&list[]=2",
        req_headers: "Content-Type: application/json\r\n", req_body: %({"user":{"resetUrl":"https:\\/\\/a.test"},"tags":["x"]}))
      inputs = Gori::Probe::Passive::Context.new(detail).inputs
      inputs.map { |input| {input.name, input.value, input.where} }.should eq([
        {"b", "1", "query"}, {"list", "2", "query"}, {"resetUrl", "https://a.test", "JSON"}, {"tags", "x", "JSON"},
      ])
    end
  end

  it "leaves a long body alone, whatever the query holds" do
    with_store do |store|
      {"/api/save", "/api/save?next=https%3A%2F%2Facme.test%2F"}.each do |target|
        detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", method: "POST", target: target,
          req_headers: "Content-Type: application/json\r\n", req_body: %({"src":"http://media.internal/a.png","text":"#{"a" * 40_000}"}))
        Gori::Probe::Passive::Context.new(detail).inputs.map(&.name).should_not contain("src")
      end
    end
  end

  it "reads a null as a field left empty, and the word as a word" do
    with_store do |store|
      {"application/json", "text/plain"}.each do |type|
        detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", method: "POST", target: "/x",
          req_headers: "Content-Type: #{type}\r\n", req_body: %({"token":null,"name":"null","on":true,"data":"{\\"id\\":null}"}))
        inputs = Gori::Probe::Passive::Context.new(detail).inputs.map { |input| {input.path, input.value} }
        inputs.should eq([{"token", ""}, {"name", "null"}, {"on", "true"}, {"data", %({"id":null})}, {"data.id", ""}]), type
      end
    end
  end

  it "reads the JSON that a page put into a form as a Blob, and no file" do
    with_store do |store|
      part = ->(head : String, type : String, value : String) { "--x\r\nContent-Disposition: form-data; #{head}\r\nContent-Type: #{type}\r\n\r\n#{value}\r\n" }
      read = ->(form : String) do
        detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", method: "POST", target: "/x",
          req_headers: "Content-Type: multipart/form-data; boundary=x\r\n", req_body: form)
        Gori::Probe::Passive::Context.new(detail).inputs.map { |input| {input.name, input.path, input.value, input.where} }
      end
      json = %({"user":{"id":7}})
      blob = part.call(%(name="request"; filename="blob"), "application/json", json)
      read.call("#{blob}--x--\r\n").should eq([{"id", "request.user.id", "7", "multipart"}])
      # Cut off, or with a part behind it that is none.
      read.call("#{blob}--x junk\r\n").size.should eq(1)
      read.call("#{part.call(%(name="f"; filename="data.json"), "application/json", json)}--x--\r\n").should be_empty
      read.call("#{part.call(%(name="f"; filename="blob"), "image/png", json)}--x--\r\n").should be_empty
    end
  end
end
