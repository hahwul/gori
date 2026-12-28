require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/probe_sim_origin"

private alias A = Gori::Probe::Active
private ID     = "verbose_error"
private PAGE   = "<html><body><h1>Results for shoes</h1><p>12 items</p></body></html>"
private HTML   = "Content-Type: text/html\r\n"
private UNSAFE = A::Options.new(allow_unsafe: true)

private PYTHON_TRACE = "Traceback (most recent call last):\n  File \"/app/views.py\", line 42, in search\n    q = request.args[\"q\"].lower()\nAttributeError: 'list' object has no attribute 'lower'"

# Express 4 with NODE_ENV unset: `finalhandler` escapes the stack, then replaces every newline
# with `<br>` and every double space with ` &nbsp;`, so the whole trace is ONE line.
private EXPRESS_DEFAULT = "<!DOCTYPE html>\n<html lang=\"en\">\n<head>\n<meta charset=\"utf-8\">\n<title>Error</title>\n</head>\n<body>\n" \
                          "<pre>TypeError: q.trim is not a function<br> &nbsp; &nbsp;at /srv/app/routes/search.js:12:19" \
                          "<br> &nbsp; &nbsp;at Layer.handle [as handle_request] (/srv/app/node_modules/express/lib/router/layer.js:95:5)" \
                          "<br> &nbsp; &nbsp;at next (/srv/app/node_modules/express/lib/router/route.js:149:13)" \
                          "<br> &nbsp; &nbsp;at Route.dispatch (/srv/app/node_modules/express/lib/router/route.js:119:3)" \
                          "<br> &nbsp; &nbsp;at Function.process_params (/srv/app/node_modules/express/lib/router/index.js:346:12)</pre>\n</body>\n</html>\n"

# Laravel with APP_DEBUG=true answering a request that expects JSON
# (`Handler::convertExceptionToArray`, encoded JSON_PRETTY_PRINT | JSON_UNESCAPED_SLASHES).
private LARAVEL_JSON = <<-JSON
  {
      "message": "trim(): Argument #1 ($string) must be of type string, array given",
      "exception": "TypeError",
      "file": "/var/www/html/app/Http/Controllers/SearchController.php",
      "line": 17,
      "trace": [
          {
              "file": "/var/www/html/app/Http/Controllers/SearchController.php",
              "line": 17,
              "function": "trim"
          },
          {
              "file": "/var/www/html/vendor/laravel/framework/src/Illuminate/Routing/Controller.php",
              "line": 54,
              "function": "index",
              "class": "App\\\\Http\\\\Controllers\\\\SearchController",
              "type": "->"
          },
          {
              "file": "/var/www/html/vendor/laravel/framework/src/Illuminate/Routing/ControllerDispatcher.php",
              "line": 43,
              "function": "callAction",
              "class": "Illuminate\\\\Routing\\\\Controller",
              "type": "->"
          }
      ]
  }
  JSON

# ASP.NET Core in Development, the developer exception page's text form (a non-HTML Accept):
# a minimal API whose required `string q` is no longer bound once the key is `q[]`.
private ASPNET_MINIMAL = "Microsoft.AspNetCore.Http.BadHttpRequestException: Required parameter \"string q\" was not provided from query string.\r\n" \
                         "   at Microsoft.AspNetCore.Http.RequestDelegateFactory.Log.RequiredParameterNotProvided(HttpContext httpContext, String parameterType, String parameterName, String source, Boolean shouldThrow)\r\n" \
                         "   at lambda_method5(Closure, Object, HttpContext)\r\n" \
                         "   at Microsoft.AspNetCore.Diagnostics.DeveloperExceptionPageMiddlewareImpl.Invoke(HttpContext context)\r\n\r\n" \
                         "HEADERS\r\n=======\r\nAccept: */*\r\nHost: acme.test\r\n"

# The same page for a handler that indexes a dictionary with the now-missing key. The exception
# type lives one namespace below `System`, as most BCL exceptions an app meets do.
private ASPNET_KEY = "System.Collections.Generic.KeyNotFoundException: The given key 'q' was not present in the dictionary.\r\n" \
                     "   at System.Collections.Generic.Dictionary`2.get_Item(TKey key)\r\n" \
                     "   at Acme.Web.Controllers.SearchController.Index() in /src/Acme.Web/Controllers/SearchController.cs:line 31\r\n" \
                     "   at Microsoft.AspNetCore.Diagnostics.DeveloperExceptionPageMiddlewareImpl.Invoke(HttpContext context)\r\n"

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
  it "unescapes a JSON body once from the left, as five gsubs in a row did" do
    gsubs = ->(t : String) { t.gsub("\\n", "\n").gsub("\\t", "\t").gsub("\\r", "\r").gsub("\\\"", "\"").gsub("\\/", "/") }
    pieces = ["\\", "n", "t", "r", "\"", "/", "u0041", "é", " "]
    pieces.each_repeated_permutation(4) do |parts|
      text = parts.join
      A::VerboseError.json_unescaped(text).should eq(gsubs.call(text))
    end
    A::VerboseError.json_unescaped("").should eq("")
  end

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
        dets.map(&.evidence).should eq(["Node.js stack frame, 2 params sent as arrays (json: name, age)"])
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

    it "on default debug answers: Express finalhandler HTML, Laravel's JSON envelope, ASP.NET Core's developer page" do
      with_store do |store|
        {
          {"500 Internal Server Error", HTML, EXPRESS_DEFAULT, "Node.js stack frame"},
          {"500 Internal Server Error", "Content-Type: application/json\r\n", LARAVEL_JSON, "Laravel exception (APP_DEBUG)"},
          {"400 Bad Request", "Content-Type: text/plain; charset=utf-8\r\n", ASPNET_MINIMAL, ".NET exception"},
          {"500 Internal Server Error", "Content-Type: text/plain; charset=utf-8\r\n", ASPNET_KEY, ".NET exception"},
        }.each do |(status, headers, body, label)|
          run(store, origin({status, headers, body})).map { |d| d.evidence.not_nil!.partition(',')[0] }.should eq([label]), label
        end
        frame_only = ASPNET_KEY.lines.reject(&.includes?("KeyNotFoundException")).join("\n")
        run(store, origin({"500 Internal Server Error", "Content-Type: text/plain\r\n", frame_only})).map { |d| d.evidence.not_nil!.partition(',')[0] }
          .should eq([".NET stack frame"])
      end
    end

    it "on a runtime diagnostic printed into the page, on a 2xx and on a 5xx" do
      with_store do |store|
        php = "<b>Warning</b>:  trim() expects parameter 1 to be string, array given in <b>/var/www/search.php</b> on line <b>9</b><br />#{PAGE}"
        run(store, origin({"200 OK", HTML, php})).size.should eq(1)
        run(store, origin({"500 Internal Server Error", HTML, "SQLSTATE[42000]: Syntax error"}), search_flow(store, target: "/s?q=2")).size.should eq(1)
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

    it "inside the envelope of a GraphQL or JSON-RPC call, which would not reach the handler broken" do
      with_store do |store|
        {
          %({"operationName":"U","query":"query U($id: ID!){user(id:$id){name}}","variables":{"id":"42"}}) => %("variables":{"id":["42"]}}),
          %({"jsonrpc":"2.0","method":"user.get","params":{"id":"42","n":5},"id":1})                       => %("params":{"id":["42"],"n":[5]},"id":1}),
        }.each do |body, sent|
          crash = {"500 Internal Server Error", "Content-Type: text/plain\r\n", PYTHON_TRACE}
          backend = ProbeSimOrigin.new(->(req : String) { req.ends_with?(sent) ? crash : {"400 Bad Request", HTML, "bad request"} })
          run(store, backend, post_flow(store, "application/json", body), UNSAFE).size.should eq(1), sent
        end
        # Nothing to change inside, so the envelope itself.
        backend = origin({"200 OK", HTML, PAGE})
        run(store, backend, post_flow(store, "application/json", %({"jsonrpc":"2.0","method":"ping","id":1})), UNSAFE)
        backend.wire.first.should end_with(%({"jsonrpc":["2.0"],"method":["ping"],"id":[1]}))
      end
    end

    it "on a parameter that holds a JSON document, sent as an array itself" do
      with_store do |store|
        backend = origin({"200 OK", HTML, PAGE})
        run(store, backend, search_flow(store, target: "/s?filter=%7B%22q%22:%22x%22,%22n%22:1%7D&ids=%5B1%5D"))
        backend.wire.first.should start_with("GET /s?filter%5B%5D=%7B%22q%22:%22x%22,%22n%22:1%7D&ids%5B%5D=%5B1%5D ")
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
        {"_wpnonce", "_csrf-frontend", "csrfToken", "_xsrf", "XSRF-TOKEN", "nonce", "__RequestVerificationToken"}.each do |token|
          flow = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n", method: "POST",
            target: "/submit", req_headers: "Content-Type: application/x-www-form-urlencoded\r\n",
            req_body: "#{token}=t0k&name=bob", body: PAGE)
          String.new(rule.plan(flow, UNSAFE).not_nil!.request).should end_with("#{token}=t0k&name%5B%5D=bob"), token
        end
        json = post_flow(store, "application/json", %({"_csrf":"t0k","name":"bob"}))
        String.new(rule.plan(json, UNSAFE).not_nil!.request).should end_with(%({"_csrf":"t0k","name":["bob"]}))
      end
    end
  end

  describe "refuses" do
    # Spring, Django, Flask, ASP.NET and Go read `q[]` as a different key, so an OPTIONAL filter
    # is simply absent and the handler renders its unfiltered default, which on a tracker, forum,
    # log viewer or docs search lists user-written text.
    it "a trace on a 2xx answer: an unfiltered default listing that quotes a user-reported trace" do
      with_store do |store|
        empty = "<html><body><h1>Issues</h1><p>No issues match label:billing.</p></body></html>"
        listing = "<html><body><h1>Issues</h1><ul>" \
                  "<li><a href=\"/issues/412\">Invoice total crashes</a><pre>java.lang.NullPointerException: null\n" \
                  "\tat com.acme.billing.InvoiceService.total(InvoiceService.java:88)</pre></li>" \
                  "<li><a href=\"/issues/411\">Typo on the pricing page</a></li></ul></body></html>"
        flow = search_flow(store, target: "/issues?q=label%3Abilling", body: empty)
        tracker = ProbeSimOrigin.new(->(req : String) {
          req.lines.first.includes?("?q=") ? {"200 OK", HTML, empty} : {"200 OK", HTML, listing}
        })
        run(store, tracker, flow).should be_empty
        run(store, origin({"200 OK", HTML, "<pre>#{PYTHON_TRACE}</pre>"}), search_flow(store, target: "/s?q=3")).should be_empty
      end
    end

    it "a runtime diagnostic the captured page already printed" do
      with_store do |store|
        flow = search_flow(store, body: "<b>Notice</b>:  Undefined index: q in <b>/var/www/search.php</b> on line <b>4</b>")
        rule.plan(flow).should be_nil
        rule.dedup_key(flow).should be_nil
      end
    end

    it "a body it cannot rebuild: chunked, encoded or truncated (no body slots)" do
      with_store do |store|
        form = "Content-Type: application/x-www-form-urlencoded\r\n"
        chunked = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", method: "POST", target: "/api/users",
          req_headers: "#{form}Transfer-Encoding: chunked\r\n", req_body: "e\r\nname=bob&age=7\r\n0\r\n\r\n", body: PAGE)
        rule.plan(chunked, UNSAFE).should be_nil
        rule.dedup_key(chunked, UNSAFE).should be_nil
        gz = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", method: "POST", target: "/api/users",
          req_headers: "#{form}Content-Encoding: gzip\r\n", req_body: "name=bob", body: PAGE)
        rule.plan(gz, UNSAFE).should be_nil
        d = post_flow(store, "application/x-www-form-urlencoded", "name=bob")
        cut = Gori::Store::FlowDetail.new(d.row, d.http_version, d.request_head, d.request_body,
          d.response_head, d.response_body, request_body_truncated: true)
        rule.plan(cut, UNSAFE).should be_nil
        # A query beside a chunked body is still probed, and the body goes out byte for byte.
        with_query = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", method: "POST", target: "/api/users?q=1",
          req_headers: "#{form}Transfer-Encoding: chunked\r\n", req_body: "e\r\nname=bob&age=7\r\n0\r\n\r\n", body: PAGE)
        sent = String.new(rule.plan(with_query, UNSAFE).not_nil!.request)
        sent.should start_with("POST /api/users?q%5B%5D=1 HTTP/1.1\r\n")
        sent.should end_with("\r\n\r\ne\r\nname=bob&age=7\r\n0\r\n\r\n")
        sent.should_not contain("Content-Length")
      end
    end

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
          {"500 Internal Server Error", HTML, "<p>A Traceback (most recent call last): line starts every Python crash report.</p>"},
          {"500 Internal Server Error", HTML, "<p>Catch java.lang.NullPointerException early; see the ActiveRecord::Base guide.</p>"},
          {"500 Internal Server Error", HTML, "<p>Catch System.Collections.Generic.KeyNotFoundException when a key is absent.</p>"},
          {"500 Internal Server Error", HTML, "<h1>Something went wrong</h1><p>Request id 8f3a1c</p>"},
          {"403 Forbidden", HTML, "<h1>Request blocked</h1><p>Incident ID: 1739-22a. Contact the site owner.</p>"},
          {"200 OK", HTML, PAGE.sub("12 items", "12 items, served 2026-12-15T10:00:00Z")},
        }.each do |answer|
          run(store, origin(answer)).should be_empty, answer[2]
        end
      end
    end

    it "the messages that a script of the page lists as not worth a report, there before as well" do
      with_store do |store|
        list = "<script>report({ignoreErrors:[\"TypeError: Cannot read properties of undefined (reading 'id')\"]})</script>"
        page = PAGE.sub("</body>", "#{list}</body>")
        run(store, origin({"500 Internal Server Error", HTML, page})).should be_empty
        rule.plan(search_flow(store, body: page)).should_not be_nil
        run(store, origin({"500 Internal Server Error", HTML, page.gsub(/<\/?script>/, "")})).size.should eq(1)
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
