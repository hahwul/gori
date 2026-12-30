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

  # Chrome 141 and Firefox 143 run it: only `nosniff` keeps a JSON type out of a <script>.
  it "flags a call served as application/json unless the browser is told not to sniff" do
    with_store do |store|
      probe_codes_of(jsonp(store, %(handleMe({"id":42})), ct: "application/json"))
        .should contain("jsonp_credentialed")
      probe_codes_of(probe_analyze(store, content_type: "application/json", body: %(handleMe({"id":42})),
        resp_head: "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nX-Content-Type-Options: nosniff\r\n\r\n",
        target: "/api/me?callback=handleMe", req_headers: "Cookie: sid=s3cr3t\r\n")).should_not contain("jsonp_credentialed")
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

  it "reads data next to an error member that reports nothing" do
    with_store do |store|
      data = ->(body : String) { probe_codes_of(jsonp(store, body)).includes?("jsonp_credentialed") }
      ["null", "false", "0", %(""), "[]", "{}"].each do |none|
        {none, data.call(%(handleMe({"error":#{none},"data":{"email":"a@b.test"}})))}.should eq({none, true})
      end
      data.call(%(handleMe({"errors":[],"data":{"email":"a@b.test"}}))).should be_true
      [%("not logged in"), "401", "true", %({"code":1}), %([{"message":"x"}])].each do |some|
        {some, data.call(%(handleMe({"error":#{some},"data":{"id":1}})))}.should eq({some, false})
      end
    end
  end

  it "reads the wrappers handlers put around the call" do
    with_store do |store|
      {
        %(try{handleMe({"id":42})}catch(e){}), %(try { handleMe({"id":42}); } catch (err) { }),
        %(;handleMe({"id":42});), %(window.handleMe({"id":42})), %(/**/typeof handleMe === 'function' && window.handleMe({"id":42});),
      }.each { |body| {body, probe_codes_of(jsonp(store, body)).includes?("jsonp_credentialed")}.should eq({body, true}) }
      probe_codes_of(jsonp(store, %(window.top.handleMe({"id":42})))).should_not contain("jsonp_credentialed")
      probe_codes_of(jsonp(store, %(window.handleMe({"id":42})), target: "/api/me?callback=window.handleMe")).should contain("jsonp_credentialed")
    end
  end

  it "stays silent when only trackers and the CDN left a cookie" do
    with_store do |store|
      codes = probe_codes_of(probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\nContent-Type: application/javascript\r\n\r\n",
        content_type: "application/javascript", body: %(handleMe({"id":42})), target: "/api/me?callback=handleMe",
        req_headers: "Cookie: _ga=GA1.2.3; __cf_bm=abc\r\n"))
      codes.should_not contain("jsonp_credentialed")
    end
  end

  it "finds the parameter by the function it names, whatever it is called" do
    with_store do |store|
      evidence = ->(target : String, body : String) { jsonp(store, body, target: target).select(&.code.==("jsonp_credentialed")).map(&.evidence) }
      evidence.call("/sync?c=7&j=setId", %(setId({"userid":"u-81"});)).should eq(["j parameter, Cookie sent"])
      evidence.call("/q?json.wrf=load", %(load({"id":7}))).should eq(["json.wrf parameter, Cookie sent"])
      evidence.call("/q?id=7", %(load({"id":7}))).should be_empty
      # A file that starts with a call of its own.
      evidence.call("/q?v=2", %(define({"id":7}))).should be_empty
    end
  end

  it "reads a JSON string, a bare guard and a comment behind the call" do
    with_store do |store|
      {
        %q(handleMe('{"id":42}');), %q(handleMe("{\"id\":42}")), %q(handleMe && handleMe({"id":42});), %q(handleMe({"id":42});/* 12ms */),
        %q(window.handleMe&&window.handleMe({"id":42})),
      }.each { |body| {body, probe_codes_of(jsonp(store, body)).includes?("jsonp_credentialed")}.should eq({body, true}) }
      [%q(handleMe('hello');), %q(other && handleMe({"id":42});)]
        .each { |body| {body, probe_codes_of(jsonp(store, body)).includes?("jsonp_credentialed")}.should eq({body, false}) }
    end
  end

  it "passes over an answer about nothing but itself, and one the browser keeps from other sites" do
    with_store do |store|
      told = ->(body : String) { probe_codes_of(jsonp(store, body)).includes?("jsonp_credentialed") }
      {
        %({"created":true}), %({"httpStatus":200,"response":{"segments":[]}}), %({"api":"x","ret":["FAIL::expired"],"v":"1.0","data":{}}),
        %({"status":"100","message":"none","count":""}), %([[],{}]),
      }.each { |json| {json, told.call("handleMe(#{json})")}.should eq({json, false}) }
      [%({"result":{"name":"a"}}), %({"status":200,"n":3}), %({"message":[{"text":"hi"}]}), %(["a"]),
       %({"code":0,"result":"kim@acme.test"}), %({"message":"Your code is 483920"}), %({"status":"ok","code":"4/0AdQt8qhVb1"}),
       %({"user":{"status":"paid","version":3}}), %({"result":[[7421,"kim"]]}), %({"data":{"message":"hi"}}), %({"ok":true,"result":18250.75}),
       %({"result":"010-1234-5678"}), %({"code":483920}), %({"result":["ADMIN","EDITOR"]}), %({"result":"Kim Lee"})]
        .each { |json| {json, told.call("handleMe(#{json})")}.should eq({json, true}) }
      kept = probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\nContent-Type: application/javascript\r\nCross-Origin-Resource-Policy: same-site\r\n\r\n",
        content_type: "application/javascript", body: %(handleMe({"id":42})), target: "/api/me?callback=handleMe", req_headers: "Cookie: sid=s3cr3t\r\n")
      probe_codes_of(kept).should_not contain("jsonp_credentialed")
    end
  end

  it "tells a callback from a file that is asked for by the name of its function" do
    with_store do |store|
      found = ->(target : String, body : String) { probe_codes_of(jsonp(store, body, target: target)).includes?("jsonp_credentialed") }
      found.call("/nls/messages.js?module=define", %(define({"ok":"OK"}))).should be_false
      found.call("/i18n.js?ns=i18n", %(i18n({"hello":"Hello"}))).should be_false
      found.call("/me?j=load", %(load({"id":42}))).should be_true
      found.call("/me?x=_load1", %(_load1({"id":42}))).should be_true
    end
  end
end
