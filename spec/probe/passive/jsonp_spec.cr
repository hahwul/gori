require "../../spec_helper"
require "../../support/probe_harness"

private def jsonp(store, body : String, *, target = "/api/me?callback=handleMe",
                  ct = "application/javascript", cookie = true, status = 200)
  probe_analyze(store, resp_head: "HTTP/1.1 #{status} Result\r\nContent-Type: #{ct}\r\n\r\n",
    status: status, content_type: ct, body: body, target: target,
    req_headers: cookie ? "Cookie: sid=s3cr3t\r\n" : "")
end

describe Gori::Probe::Passive::Jsonp do
  it "flags a JSONP call answering a cookie-bearing request" do
    with_store do |store|
      dets = jsonp(store, %(handleMe({"id":42,"email":"a@b.test"});))
      det = dets.find { |d| d.code == "jsonp_credentialed" }.should_not be_nil
      det.evidence.should eq("callback parameter, Cookie sent")
      det.severity.should eq(Gori::Store::Severity::Low)
      # A `cb` cache-buster ahead of the real callback does not hide it.
      busted = jsonp(store, %(handleMe({"id":42});), target: "/api/me?cb=1700000000&callback=handleMe")
      busted.find { |d| d.code == "jsonp_credentialed" }.should_not be_nil
    end
  end

  it "flags the Express res.jsonp shape behind the /**/ prefix and typeof guard" do
    with_store do |store|
      body = %(/**/ typeof jQuery1124_99 === 'function' && jQuery1124_99([{"order":1}]);)
      probe_codes_of(jsonp(store, body, target: "/orders?jsonp=jQuery1124_99&_=1"))
        .should contain("jsonp_credentialed")
    end
  end

  it "flags a successful non-200 JSONP response and ignores client errors" do
    with_store do |store|
      probe_codes_of(jsonp(store, %(handleMe({"id":42});), status: 201))
        .should contain("jsonp_credentialed")
      probe_codes_of(jsonp(store, %(handleMe({"id":42});), status: 404))
        .should_not contain("jsonp_credentialed")
    end
  end

  it "reads a payload past the 64 KiB body prefix to its closing call" do
    with_store do |store|
      rows = (1..2000).map { |i| %({"id":#{i},"note":"order line #{i} with some text"}) }.join(",")
      probe_codes_of(jsonp(store, "handleMe([#{rows}]);")).should contain("jsonp_credentialed")
    end
  end

  it "stays silent without a Cookie (a public widget)" do
    with_store do |store|
      probe_codes_of(jsonp(store, %(handleMe({"temp":21})), cookie: false))
        .should_not contain("jsonp_credentialed")
    end
  end

  it "stays silent when the body is served as application/json" do
    with_store do |store|
      probe_codes_of(jsonp(store, %(handleMe({"id":42})), ct: "application/json"))
        .should_not contain("jsonp_credentialed")
    end
  end

  it "stays silent on an ordinary script that shares the parameter name" do
    with_store do |store|
      body = "(function(){ window.handleMe = function(x){ return x; }; handleMe({\"a\":1}); })();"
      probe_codes_of(jsonp(store, body)).should_not contain("jsonp_credentialed")
    end
  end

  it "stays silent when the call names a different function than the request" do
    with_store do |store|
      probe_codes_of(jsonp(store, %(otherFn({"id":42})))).should_not contain("jsonp_credentialed")
    end
  end

  it "stays silent on an error envelope or an empty payload" do
    with_store do |store|
      probe_codes_of(jsonp(store, %(handleMe({"error":"not logged in"})))).should_not contain("jsonp_credentialed")
      probe_codes_of(jsonp(store, %(handleMe({})))).should_not contain("jsonp_credentialed")
    end
  end

  it "stays silent when the callback value is not an identifier" do
    with_store do |store|
      probe_codes_of(jsonp(store, %(alert(1)//({"id":42})), target: "/api/me?callback=alert(1)//"))
        .should_not contain("jsonp_credentialed")
    end
  end

  it "reads a call sent under a type a browser still runs as a script" do
    with_store do |store|
      {"text/html; charset=UTF-8", "text/plain"}.each do |ct|
        probe_codes_of(jsonp(store, %(handleMe({"id":42});), ct: ct)).should contain("jsonp_credentialed"), ct
        guarded = probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\nContent-Type: #{ct}\r\nX-Content-Type-Options: NoSniff\r\n\r\n",
          content_type: ct, body: %(handleMe({"id":42});), target: "/api/me?callback=handleMe", req_headers: "Cookie: sid=1\r\n")
        probe_codes_of(guarded).should_not contain("jsonp_credentialed"), ct
      end
      untyped = probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\n\r\n", content_type: nil,
        body: %(handleMe({"id":42});), target: "/api/me?callback=handleMe", req_headers: "Cookie: sid=1\r\n")
      probe_codes_of(untyped).should contain("jsonp_credentialed")
    end
  end
end
