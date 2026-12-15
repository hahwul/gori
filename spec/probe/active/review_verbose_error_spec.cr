require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/probe_sim_origin"

# Adversarial review of `verbose_error` at d8a3d4a30. Every example here FAILS on that commit;
# each name states the realistic server behind it.

private alias A = Gori::Probe::Active
private ID     = "verbose_error"
private HTML   = "Content-Type: text/html; charset=utf-8\r\n"
private JSON_T = "Content-Type: application/json\r\n"
private PAGE   = "<html><body><h1>Results for shoes</h1><p>12 items</p></body></html>"
private UNSAFE = A::Options.new(allow_unsafe: true)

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

private def search_flow(store, target = "/search?q=shoes&page=2", body = PAGE)
  probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n", target: target, body: body)
end

# Answers `broken` to a request carrying an array-shaped parameter, the normal page otherwise.
private def origin(broken : {String, String, String}, normal = {"200 OK", HTML, PAGE})
  ProbeSimOrigin.new(->(req : String) { req.includes?("%5B%5D=") ? broken : normal })
end

private def run(store, backend, flow = nil, opts = A::Options::DEFAULT) : Array(Gori::Probe::Detection)
  probe_run_only(ID, flow || search_flow(store), backend, opts)
end

describe "review: verbose_error" do
  rule = A::VerboseError.new

  describe "false negatives: a default debug answer from a stack the rule names, matching no signature" do
    it "Express default error handler (finalhandler HTML, NODE_ENV unset) after qs turns q[] into an array" do
      with_store do |store|
        plain = "TypeError: q.trim is not a function\n    at next (/srv/app/node_modules/express/lib/router/route.js:149:13)"
        run(store, origin({"500 Internal Server Error", "Content-Type: text/plain\r\n", plain})).size.should eq(1) # control
        run(store, origin({"500 Internal Server Error", HTML, EXPRESS_DEFAULT})).size.should eq(1)
      end
    end

    it "Laravel with APP_DEBUG=true answering an API request with its JSON exception envelope" do
      with_store do |store|
        run(store, origin({"500 Internal Server Error", JSON_T, LARAVEL_JSON})).size.should eq(1)
      end
    end

    it "ASP.NET Core developer exception page for a minimal API that lost its required parameter" do
      with_store do |store|
        run(store, origin({"400 Bad Request", "Content-Type: text/plain; charset=utf-8\r\n", ASPNET_MINIMAL})).size.should eq(1)
      end
    end

    it "ASP.NET Core developer exception page for a System.Collections.Generic.KeyNotFoundException" do
      with_store do |store|
        run(store, origin({"500 Internal Server Error", "Content-Type: text/plain; charset=utf-8\r\n", ASPNET_KEY})).size.should eq(1)
      end
    end
  end

  describe "false positives" do
    # Spring, Django, Flask, ASP.NET and Go read `q[]` as a different key, so an OPTIONAL filter
    # is simply absent and the handler renders its unfiltered default. On a tracker, forum, log
    # viewer or docs search that default lists user-written text.
    it "an issue tracker whose unfiltered default listing quotes a user-reported Java stack trace" do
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
      end
    end
  end

  describe "the probe on the wire" do
    # The capture keeps a chunked body's framing (P7), and this rule does not ask
    # `body_eligible?` the way ssrf_oast and rfi_oast do, so the key is renamed inside a chunk
    # whose size line is left as it was.
    it "leaves a chunked form body well framed (Node http.request, Go and Java clients send these)" do
      with_store do |store|
        chunked = "e\r\nname=bob&age=7\r\n0\r\n\r\n"
        flow = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n", method: "POST",
          target: "/api/users", req_headers: "Content-Type: application/x-www-form-urlencoded\r\nTransfer-Encoding: chunked\r\n",
          req_body: chunked, body: %({"ok":true}))
        if plan = rule.plan(flow, UNSAFE)
          body = String.new(plan.request).split("\r\n\r\n", 2)[1]
          size, _, rest = body.partition("\r\n")
          rest.byte_slice(size.to_i(16), 2).should eq("\r\n"), "chunk size #{size} no longer matches its data: #{body.inspect}"
        end
      end
    end

    # A token name outside ANTI_CSRF is reshaped with the rest, so the framework refuses the
    # request before the handler that would have crashed runs.
    it "keeps WordPress, Yii 2, Play and Tornado anti-CSRF tokens scalar" do
      with_store do |store|
        {"_wpnonce", "_csrf-frontend", "csrfToken", "_xsrf"}.each do |token|
          flow = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n", method: "POST",
            target: "/submit", req_headers: "Content-Type: application/x-www-form-urlencoded\r\n",
            req_body: "#{token}=t0k&name=bob", body: PAGE)
          String.new(rule.plan(flow, UNSAFE).not_nil!.request).should end_with("#{token}=t0k&name%5B%5D=bob"), token
        end
      end
    end
  end
end
