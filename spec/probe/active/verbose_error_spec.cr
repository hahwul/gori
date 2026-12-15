require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/probe_sim_origin"

private alias A = Gori::Probe::Active
private ID     = "verbose_error"
private PAGE   = "<html><body><h1>Results for shoes</h1><p>12 items</p></body></html>"
private HTML   = "Content-Type: text/html\r\n"
private UNSAFE = A::Options.new(allow_unsafe: true)

private PYTHON_TRACE = "Traceback (most recent call last):\n  File \"/app/views.py\", line 42, in search\n    q = request.args[\"q\"].lower()\nAttributeError: 'list' object has no attribute 'lower'"

private def search_flow(store, target = "/search?q=shoes&page=2", body = PAGE, status = 200,
                        resp_head = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n")
  probe_capture_flow(store, resp_head, target: target, body: body, status: status)
end

private def post_flow(store, ct : String, req_body : String)
  probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n", method: "POST",
    target: "/api/users", req_headers: "Content-Type: #{ct}\r\nContent-Length: #{req_body.bytesize}\r\n",
    req_body: req_body, body: %({"ok":true}))
end

# Answers `broken` to a request carrying an array-shaped parameter, the normal page otherwise.
private def origin(broken : {String, String, String}, normal = {"200 OK", HTML, PAGE})
  ProbeSimOrigin.new(->(req : String) {
    req.includes?("%5B%5D=") || req.includes?(":[\"") ? broken : normal
  })
end

private def run(store, backend, flow = nil, opts = A::Options::DEFAULT) : Array(Gori::Probe::Detection)
  probe_run_only(ID, flow || search_flow(store), backend, opts)
end

describe A::VerboseError do
  rule = A::VerboseError.new

  describe "fires" do
    it "on a query parameter sent as an array, answered with a Python traceback" do
      with_store do |store|
        backend = origin({"500 Internal Server Error", "Content-Type: text/plain\r\n", PYTHON_TRACE})
        dets = run(store, backend)
        dets.size.should eq(1)
        d = dets.first
        d.code.should eq("verbose_error")
        d.severity.should eq(Gori::Store::Severity::Low)
        d.category.should eq(Gori::Probe::Category::INFOLEAK)
        d.evidence.should eq("Python traceback, 2 params sent as arrays (query: q, page)")
        backend.wire.size.should eq(1)
        backend.wire.first.should start_with("GET /search?q%5B%5D=shoes&page%5B%5D=2 HTTP/1.1\r\n")
        Gori::Probe::REMEDIATION.has_key?("verbose_error").should be_true
        Gori::Probe.cwe_id("verbose_error").should eq("CWE-209")
      end
    end

    it "on a form parameter, with a PHP error rendered to the browser on a 200" do
      with_store do |store|
        php = "<br />\n<b>Fatal error</b>:  Uncaught TypeError: strtolower(): Argument #1 must be of type string, array given in <b>/var/www/users.php</b> on line <b>12</b>"
        flow = post_flow(store, "application/x-www-form-urlencoded", "name=bob&role=user")
        backend = origin({"200 OK", HTML, php})
        dets = run(store, backend, flow, UNSAFE)
        dets.map(&.evidence).should eq(["PHP error output, 2 params sent as arrays (form: name, role)"])
        backend.wire.first.should end_with("\r\n\r\nname%5B%5D=bob&role%5B%5D=user")
        backend.wire.first.should contain("Content-Length: 30\r\n")
      end
    end

    it "on a JSON parameter, with a Node.js trace inside a JSON error envelope" do
      with_store do |store|
        envelope = %({"error":"TypeError: name.trim is not a function","stack":"TypeError: name.trim is not a function\\n    at create (/app/routes/users.js:14:22)\\n    at Layer.handle (/app/node_modules/express/lib/router/layer.js:95:5)"})
        flow = post_flow(store, "application/json", %({"name":"bob","age":7}))
        backend = origin({"500 Internal Server Error", "Content-Type: application/json\r\n", envelope})
        dets = run(store, backend, flow, UNSAFE)
        dets.map(&.evidence).should eq(["Node.js stack frame, 1 param sent as an array (json: name)"])
        backend.wire.first.should end_with(%({"name":["bob"],"age":[7]}))
      end
    end

    it "on an HTML-escaped Python frame and on a Django debug page" do
      with_store do |store|
        escaped = "<pre>File &quot;/app/views.py&quot;, line 42, in search</pre>"
        run(store, origin({"500 Internal Server Error", HTML, escaped})).map(&.evidence)
          .should eq(["Python stack frame, 2 params sent as arrays (query: q, page)"])
        django = "<h1>MultiValueDictKeyError</h1><table><tr><th>Django Version:</th><td>4.2</td></tr></table>"
        run(store, origin({"500 Internal Server Error", HTML, django}), search_flow(store, target: "/s?q=1")).map(&.evidence)
          .should eq(["Django debug page (DEBUG=True), 1 param sent as an array (query: q)"])
      end
    end

    it "when only a later parameter is the one the handler reads, in query, form and JSON" do
      with_store do |store|
        crash = {"500 Internal Server Error", "Content-Type: text/plain\r\n", PYTHON_TRACE}
        query = ProbeSimOrigin.new(->(req : String) { req.includes?("&q%5B%5D=shoes ") ? crash : {"200 OK", HTML, PAGE} })
        run(store, query, search_flow(store, target: "/search?utm_source=mail&_=1712&q=shoes")).size.should eq(1)
        form = ProbeSimOrigin.new(->(req : String) { req.ends_with?("&name%5B%5D=bob") ? crash : {"200 OK", HTML, PAGE} })
        run(store, form, post_flow(store, "application/x-www-form-urlencoded", "lang=en&page=1&name=bob"), UNSAFE).size.should eq(1)
        json = ProbeSimOrigin.new(->(req : String) { req.includes?(%("name":["bob"])) ? crash : {"200 OK", HTML, PAGE} })
        run(store, json, post_flow(store, "application/json", %({"lang":"en","page":"1","name":"bob"})), UNSAFE).size.should eq(1)
      end
    end

    it "when the handler reads a non-string JSON member, wrapping every member as valid JSON" do
      with_store do |store|
        body = %({"name":"bob","id":5,"admin":false,"tags":["a"],"meta":{"x":1},"note":null})
        crash = {"500 Internal Server Error", "Content-Type: text/plain\r\n", "java.lang.IllegalStateException: expected int\n\tat com.acme.Api.get(Api.java:42)"}
        backend = ProbeSimOrigin.new(->(req : String) { req.includes?(%("id":[5])) ? crash : {"200 OK", HTML, PAGE} })
        run(store, backend, post_flow(store, "application/json", body), UNSAFE).size.should eq(1)
        sent = backend.wire.first.split("\r\n\r\n", 2)[1]
        sent.should eq(%({"name":["bob"],"id":[5],"admin":[false],"tags":[["a"]],"meta":[{"x":1}],"note":[null]}))
        JSON.parse(sent)["meta"][0]["x"].should eq(1)
      end
    end

    it "keeps an anti-CSRF token scalar so the handler still runs" do
      with_store do |store|
        crash = {"500 Internal Server Error", "Content-Type: text/plain\r\n", PYTHON_TRACE}
        backend = ProbeSimOrigin.new(->(req : String) {
          if !req.includes?("authenticity_token=t0k&")
            {"422 Unprocessable Entity", HTML, "invalid token"}
          elsif req.includes?("name%5B%5D=bob")
            crash
          else
            {"200 OK", HTML, PAGE}
          end
        })
        dets = run(store, backend, post_flow(store, "application/x-www-form-urlencoded", "authenticity_token=t0k&name=bob"), UNSAFE)
        dets.map(&.evidence).should eq(["Python traceback, 1 param sent as an array (form: name)"])
        json = post_flow(store, "application/json", %({"_csrf":"t0k","name":"bob"}))
        String.new(rule.plan(json, UNSAFE).not_nil!.request).should end_with(%({"_csrf":"t0k","name":["bob"]}))
      end
    end
  end

  describe "refuses" do
    it "a flow whose only parameters are anti-CSRF tokens" do
      with_store do |store|
        only = post_flow(store, "application/x-www-form-urlencoded", "_token=t0k&csrfmiddlewaretoken=x")
        rule.plan(only, UNSAFE).should be_nil
        rule.dedup_key(only, UNSAFE).should be_nil
      end
    end

    it "an endpoint whose captured response already shows a signature" do
      with_store do |store|
        flow = search_flow(store, body: "<pre>#{PYTHON_TRACE}</pre>")
        rule.plan(flow).should be_nil
        rule.dedup_key(flow).should be_nil
        escaped = search_flow(store, body: "<pre>File &quot;/app/views.py&quot;, line 42, in search</pre>")
        rule.plan(escaped).should be_nil
      end
    end

    it "a captured response that is missing, cut short, or a 304" do
      with_store do |store|
        d = search_flow(store)
        cut = Gori::Store::FlowDetail.new(d.row, d.http_version, d.request_head, d.request_body,
          d.response_head, d.response_body, response_body_truncated: true)
        none = Gori::Store::FlowDetail.new(d.row, d.http_version, d.request_head, d.request_body, nil, nil)
        not_modified = search_flow(store, body: nil, status: 304, resp_head: "HTTP/1.1 304 Not Modified\r\n\r\n")
        [cut, none, not_modified].each_with_index do |f, i|
          rule.plan(f).should be_nil, "case #{i}"
          rule.dedup_key(f).should be_nil, "case #{i}"
        end
      end
    end

    it "a signature that the error page echoes from the request" do
      with_store do |store|
        value = URI.encode_www_form(%(File "/tmp/x.py", line 3))
        flow = search_flow(store, target: "/search?q=#{value}")
        echo = ProbeSimOrigin.new(->(req : String) {
          if req.includes?("%5B%5D=")
            {"400 Bad Request", HTML, "invalid value: #{URI.decode_www_form(req.lines.first.split(' ')[1].split("=", 2)[1])}"}
          else
            {"200 OK", HTML, PAGE}
          end
        })
        run(store, echo, flow).should be_empty
        echo.wire.size.should eq(1)
      end
    end

    it "error pages that only name an exception, carry no trace, or differ by a request id" do
      with_store do |store|
        {
          {"200 OK", HTML, "<p>A Traceback (most recent call last): line starts every Python crash report.</p>"},
          {"200 OK", HTML, "<p>Catch java.lang.NullPointerException early; see the ActiveRecord::Base guide.</p>"},
          {"500 Internal Server Error", HTML, "<h1>Something went wrong</h1><p>Request id 8f3a1c</p>"},
          {"403 Forbidden", HTML, "<h1>Request blocked</h1><p>Incident ID: 1739-22a. Contact the site owner.</p>"},
          {"200 OK", HTML, PAGE.sub("12 items", "12 items, served 2026-12-15T10:00:00Z")},
        }.each do |answer|
          run(store, origin(answer)).should be_empty, answer[2]
        end
      end
    end

    it "an answer that did not arrive complete" do
      with_store do |store|
        flow = search_flow(store)
        plan = rule.plan(flow).not_nil!
        cut = Gori::Repeater::Result.new("HTTP/1.1 500 Oops\r\n\r\n".to_slice, PYTHON_TRACE.to_slice, nil, 1_i64, incomplete: true)
        rule.detections(plan, cut, flow).should be_empty
      end
    end

    it "HEAD, an unsafe method without the opt-in, and a flow with no parameter" do
      with_store do |store|
        rule.plan(probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", method: "HEAD", target: "/s?q=1")).should be_nil
        rule.plan(probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", method: "HEAD", target: "/s?q=1"), UNSAFE).should be_nil
        post = post_flow(store, "application/json", %({"name":"bob"}))
        rule.plan(post).should be_nil
        rule.dedup_key(post).should be_nil
        rule.plan(post, UNSAFE).should_not be_nil
        rule.plan(search_flow(store, target: "/search")).should be_nil
      end
    end
  end

  it "sends one request per endpoint and parameter set, with a dedup key equal to the plan's" do
    with_store do |store|
      a = search_flow(store)
      key = rule.dedup_key(a).not_nil!
      key.should eq(rule.plan(a).not_nil!.dedup_key)
      key.should eq(rule.dedup_key(search_flow(store, target: "/search?page=3&q=boots")))
      key.should_not eq(rule.dedup_key(search_flow(store, target: "/search?q=shoes")))
      post = post_flow(store, "application/json", %({"name":"bob"}))
      rule.dedup_key(post, UNSAFE).should eq(rule.plan(post, UNSAFE).not_nil!.dedup_key)
      rule.plan(a).not_nil!.followups.should be_empty
      rule.requests_per_flow.should eq(1..1)
    end
  end
end
