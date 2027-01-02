require "../../spec_helper"
require "../../support/probe_harness"

describe Gori::Probe::Passive::Cors do
  it "requires exactly one case-sensitive credentials value" do
    with_store do |store|
      ["TRUE", "True", "true, true", "true\r\nAccess-Control-Allow-Credentials: true"].each do |value|
        codes = probe_codes_of(probe_analyze(store,
          req_headers: "Origin: https://other.test\r\n",
          resp_head: "HTTP/1.1 200 OK\r\nAccess-Control-Allow-Origin: https://other.test\r\nAccess-Control-Allow-Credentials: #{value}\r\n\r\n"))
        codes.should_not contain("cors_reflected_origin")
      end
    end
  end

  it "does not treat uppercase NULL as the null origin" do
    with_store do |store|
      probe_codes_of(probe_analyze(store,
        resp_head: "HTTP/1.1 200 OK\r\nAccess-Control-Allow-Origin: NULL\r\n\r\n")).should_not contain("cors_null_origin")
    end
  end

  # A Korean download names its file in EUC-KR, which a pattern refuses to read.
  it "judges an answer whose Content-Type is not UTF-8" do
    with_store do |store|
      name = String.new(Bytes[0xc7, 0xd1, 0xb1, 0xdb])
      ["application/octet-stream name=#{name}.pdf", "applica#{name}tion/json"].each do |type|
        probe_codes_of(probe_analyze(store, content_type: type, body: %({"id":7}), req_headers: "Origin: null\r\n",
          resp_head: "HTTP/1.1 200 OK\r\nContent-Type: #{type}\r\nAccess-Control-Allow-Origin: null\r\nAccess-Control-Allow-Credentials: true\r\n\r\n"))
          .should contain("cors_null_origin")
      end
    end
  end

  # `app.acme.test` calling `api.acme.test` gets this answer from a sound allowlist as well.
  it "reports a same-site Origin as Low, on the browser's word and matching names" do
    with_store do |store|
      severity = ->(origin : String, fetch_site : String) {
        site = fetch_site.empty? ? "" : "Sec-Fetch-Site: #{fetch_site}\r\n"
        probe_analyze(store, host: "api.acme.test", content_type: "application/json", body: %({"id":7}),
          req_headers: "Origin: #{origin}\r\n#{site}",
          resp_head: "HTTP/1.1 200 OK\r\nAccess-Control-Allow-Origin: #{origin}\r\nAccess-Control-Allow-Credentials: true\r\n\r\n")
          .select(&.code.==("cors_reflected_origin")).map(&.severity)
      }
      low, high = [Gori::Store::Severity::Low], [Gori::Store::Severity::High]
      severity.call("https://app.acme.test", "same-site").should eq(low)
      severity.call("https://api.acme.test:8443", "same-site").should eq(low)

      severity.call("https://app.acme.test", "").should eq(high)
      severity.call("https://app.acme.test", "cross-site").should eq(high)
      severity.call("http://app.acme.test", "cross-site").should eq(high)
      severity.call("https://evil.example", "same-site").should eq(high) # the Origin was edited
      severity.call("https://acme.test.evil.example", "same-site").should eq(high)
    end
  end

  # A browser sends `Sec-Fetch-Site` to an https address alone.
  it "goes by the names where both sides are plain http" do
    with_store do |store|
      severity = ->(host : String, origin : String, extra : String) {
        probe_analyze(store, scheme: "http", host: host, content_type: "application/json", body: %({"id":7}),
          req_headers: "Origin: #{origin}\r\n#{extra}",
          resp_head: "HTTP/1.1 200 OK\r\nAccess-Control-Allow-Origin: #{origin}\r\nAccess-Control-Allow-Credentials: true\r\n\r\n")
          .select(&.code.==("cors_reflected_origin")).map(&.severity)
      }
      low, high = [Gori::Store::Severity::Low], [Gori::Store::Severity::High]
      severity.call("api.acme.test", "http://app.acme.test", "").should eq(low)
      severity.call("192.168.0.10", "http://192.168.0.10:3000", "").should eq(low)
      severity.call("192.168.0.10", "http://192.168.0.11", "").should eq(high) # an address has no parent domain
      severity.call("api.acme.test", "http://evil.example", "").should eq(high)
      severity.call("api.acme.test", "https://app.acme.test", "").should eq(high)
      severity.call("api.acme.test", "http://app.acme.test", "Sec-Fetch-Site: cross-site\r\n").should eq(high)
    end
  end

  # `app.hubspot.com` calling `api.hubapi.com`: an allowlist and a server that trusts anyone answer
  # it alike, and only the active check can tell.
  it "reports another site's page that really asked as Medium, and an edited Origin as High" do
    with_store do |store|
      severity = ->(headers : String) do
        probe_analyze(store, host: "api.hub.test", content_type: "application/json", body: %({"id":7}),
          req_headers: "Origin: https://app.site.test\r\nCookie: uid=4821\r\n#{headers}",
          resp_head: "HTTP/1.1 200 OK\r\nAccess-Control-Allow-Origin: https://app.site.test\r\nAccess-Control-Allow-Credentials: true\r\n\r\n")
          .find!(&.code.==("cors_reflected_origin")).severity
      end
      cross = "Sec-Fetch-Site: cross-site\r\n"
      severity.call("#{cross}Referer: https://app.site.test/\r\n").should eq(Gori::Store::Severity::Medium)
      severity.call("#{cross}Referer: https://app.site.test\r\n").should eq(Gori::Store::Severity::Medium)
      # A page with `Referrer-Policy: no-referrer`.
      severity.call("#{cross}Sec-Fetch-Mode: cors\r\n").should eq(Gori::Store::Severity::Medium)
      severity.call("Sec-Fetch-Site: same-origin\r\nSec-Fetch-Mode: cors\r\n").should eq(Gori::Store::Severity::High)
      [cross, "Referer: https://app.site.test/\r\n", "#{cross}Referer: https://www.hub.test/\r\n",
       "#{cross}Referer: https://app.site.test.evil/\r\n"].each { |headers| severity.call(headers).should eq(Gori::Store::Severity::High), headers }
    end
  end

  it "reports a file that everyone is given as Info" do
    with_store do |store|
      severity = ->(type : String, cache : String) {
        probe_analyze(store, target: "/f", req_headers: "Origin: https://other.test\r\nCookie: sid=1\r\n", content_type: type, body: "x" * 200,
          resp_head: "HTTP/1.1 200 OK\r\nContent-Type: #{type}\r\n#{cache}Access-Control-Allow-Origin: https://other.test\r\nAccess-Control-Allow-Credentials: true\r\n\r\n")
          .find(&.code.==("cors_reflected_origin")).try(&.severity)
      }
      year = "Cache-Control: public, max-age=31536000\r\n"
      {"font/woff2", "text/css", "application/wasm"}.each { |type| severity.call(type, "").should eq(Gori::Store::Severity::Info), type }
      {"application/javascript", "image/png", "video/mp4"}.each do |type|
        severity.call(type, year).should eq(Gori::Store::Severity::Info), type
        # A script or a picture made for the one who asks.
        severity.call(type, "").not_nil!.should be > Gori::Store::Severity::Info, type
        severity.call(type, "Cache-Control: private, max-age=31536000\r\n").not_nil!.should be > Gori::Store::Severity::Info, type
      end
      severity.call("application/json", year).not_nil!.should be > Gori::Store::Severity::Info
    end
  end

  it "takes a font for a file though S3 names no type for it, and a beacon's dot for nothing" do
    with_store do |store|
      severity = ->(type : String, body : String) do
        probe_analyze(store, content_type: type, body: body, req_headers: "Origin: https://other.test\r\n",
          resp_head: "HTTP/1.1 200 OK\r\nContent-Type: #{type}\r\nAccess-Control-Allow-Origin: https://other.test\r\nAccess-Control-Allow-Credentials: true\r\n\r\n")
          .select(&.code.==("cors_reflected_origin")).map(&.severity)
      end
      info, high = [Gori::Store::Severity::Info], [Gori::Store::Severity::High]
      severity.call("binary/octet-stream", "wOF2\0\1\0\0").should eq(info)
      severity.call("application/octet-stream", "backup of the shop").should eq(high)
      severity.call("image/gif", "GIF89a" + "\0" * 37).should be_empty
      severity.call("image/png", "\x89PNG" + "\0" * 400).should eq(high)
      severity.call("image/svg+xml", "<svg><text>kim</text></svg>").should eq(high)
      severity.call("application/json", "{}").should eq(high)
    end
  end

  it "takes a file by its name for one, when nobody is signed in and nothing holds it back" do
    with_store do |store|
      severity = ->(target : String, cache : String, cookie : String) {
        probe_analyze(store, target: target, req_headers: "Origin: https://other.test\r\n#{cookie}", content_type: "image/png", body: "x" * 200,
          resp_head: "HTTP/1.1 200 OK\r\nContent-Type: image/png\r\nCache-Control: #{cache}\r\nAccess-Control-Allow-Origin: https://other.test\r\nAccess-Control-Allow-Credentials: true\r\n\r\n")
          .find!(&.code.==("cors_reflected_origin")).severity
      }
      info, high = Gori::Store::Severity::Info, Gori::Store::Severity::High
      severity.call("/img/a.png?v=2", "max-age=31536000, must-revalidate", "").should eq(info)
      severity.call("/img/a.png", "max-age=31536000", "Cookie: _ga=GA1.1\r\n").should eq(info)
      severity.call("/img/a.png", "max-age=31536000", "Cookie: uid=4821\r\n").should eq(high)
      severity.call("/img/a.png", "max-age=31536000\r\nVary: Cookie", "").should eq(high)
      severity.call("/img/a.png", "max-age=31536000", "Cookie: sessionid=k7Qx2Rv9\r\n").should eq(high)
      severity.call("/img/a.png", "max-age=31536000", "Authorization: Bearer x\r\n").should eq(high)
      severity.call("/img/a.png", "max-age=31536000, no-cache", "").should eq(high)
      severity.call("/img/a.png", "max-age=60", "").should eq(high)
      severity.call("/avatar", "max-age=31536000", "").should eq(high)
    end
  end

  it "says nothing of an answer with nothing in it to read" do
    with_store do |store|
      policy = "Access-Control-Allow-Origin: https://app.site.test\r\nAccess-Control-Allow-Credentials: true\r\n"
      found = ->(status : Int32, body : String, headers : String, method : String) do
        probe_analyze(store, host: "api.hub.test", method: method, status: status, content_type: "application/json", body: body,
          req_headers: "Origin: https://app.site.test\r\nSec-Fetch-Site: cross-site\r\nSec-Fetch-Mode: cors\r\n",
          resp_head: "HTTP/1.1 #{status} OK\r\n#{policy}#{headers}\r\n").count(&.code.==("cors_reflected_origin"))
      end
      {"ok", "OK", "{}", "[]", "1", " { } ", %({"success":true}), %({"status":"ok"}), %({"code": 0})}.each do |body|
        found.call(200, body, "", "POST").should eq(0), body
      end
      ["okay then", "[1]", %({"id":7}), %({"success":true,"id":7}), %({"code":4821}), %({"message":"kim"})].each do |body|
        found.call(200, body, "", "POST").should eq(1), body
      end
      found.call(302, "<a href=/next>Found</a>", "Location: /next\r\n", "GET").should eq(0)
      # A header counts when it is there, and says something.
      exposed = "Access-Control-Expose-Headers: Date, X-Request-Id, X-Auth-Token\r\nX-Request-Id: 71f0\r\n"
      found.call(204, "", exposed, "GET").should eq(0)
      found.call(204, "", exposed + "X-Auth-Token: 5f2b9c7e1a4d8036\r\n", "GET").should eq(1)
      found.call(200, "ok", exposed + "X-Auth-Token: 5f2b9c7e1a4d8036\r\n", "GET").should eq(1)
    end
  end

  it "takes the browser's word for the site of names under a suffix, unless the Origin was edited" do
    with_store do |store|
      severity = ->(referer : String) do
        probe_analyze(store, host: "macro.gov.kr", content_type: "application/json", body: %({"id":7}),
          req_headers: "Origin: https://plus.gov.kr\r\nReferer: #{referer}\r\nSec-Fetch-Site: same-site\r\nSec-Fetch-Mode: cors\r\n",
          resp_head: "HTTP/1.1 200 OK\r\nAccess-Control-Allow-Origin: https://plus.gov.kr\r\nAccess-Control-Allow-Credentials: true\r\n\r\n")
          .find!(&.code.==("cors_reflected_origin")).severity
      end
      severity.call("https://plus.gov.kr/").should eq(Gori::Store::Severity::Low)
      severity.call("https://www.gov.kr/").should eq(Gori::Store::Severity::High)
    end
  end

  it "counts an empty answer that a page of another site may ask for again" do
    with_store do |store|
      severity = ->(origin : String, body : String, method : String, request : String, response : String, status : Int32) do
        probe_analyze(store, host: "api.shop.test", content_type: "application/json", body: body, method: method, status: status,
          req_headers: "Origin: #{origin}\r\n#{request}",
          resp_head: "HTTP/1.1 #{status} OK\r\nAccess-Control-Allow-Origin: #{origin}\r\nAccess-Control-Allow-Credentials: true\r\n#{response}\r\n")
          .find(&.category.==(Gori::Probe::Category::CORS)).try(&.severity)
      end
      partner = "https://www.partner.test"
      page = "Referer: #{partner}/\r\nSec-Fetch-Site: cross-site\r\nSec-Fetch-Mode: cors\r\n"
      cookie = "Cookie: session=k7Qx2Rv9TzLm4Wp8\r\n"
      medium, high = Gori::Store::Severity::Medium, Gori::Store::Severity::High
      # A beacon says no more than that it came.
      severity.call(partner, "ok", "POST", page + cookie + "Content-Type: text/plain\r\n", "", 200).should be_nil
      severity.call(partner, "[]", "GET", page, "", 200).should be_nil
      severity.call(partner, "[]", "GET", page + cookie, "", 200).should eq(medium)
      severity.call(partner, %({"success":true}), "POST", page + cookie + "Content-Type: application/json\r\n", "", 200).should eq(medium)
      severity.call(partner, %({"success":true}), "DELETE", page + cookie, "", 200).should eq(medium)
      # Any site has the origin `null` in a sandboxed frame.
      severity.call("null", %({"success":true}), "GET", cookie + "Sec-Fetch-Site: cross-site\r\nSec-Fetch-Mode: cors\r\n", "", 200).should eq(high)
      # Both edited by hand, beside what the browser said of another request.
      severity.call("https://evil.test", %({"id":7}), "GET", "Referer: https://evil.test/\r\nSec-Fetch-Site: same-site\r\n", "", 200).should eq(high)
      # A preflight says what it asks for, and a redirect where to.
      severity.call(partner, %({"id":7}), "OPTIONS", page + "Access-Control-Request-Method: PUT\r\n", "", 200).should be_nil
      severity.call(partner, %({"id":7}), "OPTIONS", page, "", 200).should eq(medium)
      severity.call(partner, %({"id":7}), "GET", page, "Location: /next\r\n", 302).should be_nil
      severity.call(partner, %({"id":7}), "GET", page + cookie, "", 300).should eq(medium)
    end
  end

  it "counts a login under any name, and the origin null from anywhere" do
    with_store do |store|
      severity = ->(origin : String, allowed : String, method : String, headers : String, body : String) do
        probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nAccess-Control-Allow-Origin: #{allowed}\r\nAccess-Control-Allow-Credentials: true\r\n\r\n",
          content_type: "application/json", body: body, method: method, req_headers: "Origin: #{origin}\r\n#{headers}").find(&.code.starts_with?("cors_")).try(&.severity)
      end
      partner, asked = "https://partner.test", "Referer: https://partner.test/\r\nSec-Fetch-Site: cross-site\r\nSec-Fetch-Mode: cors\r\n"
      login = "Cookie: uid=8812; u_tk=99aa88bb77cc66dd\r\n"
      severity.call(partner, partner, "GET", asked + login, "[]").should_not be_nil
      severity.call(partner, partner, "DELETE", asked + login, %({"success":true})).should_not be_nil
      severity.call(partner, partner, "GET", asked + login, "ok").should be_nil # of a beacon
      severity.call(partner, partner, "GET", asked, "[]").should be_nil
      severity.call("https://app.acme.test", "null", "GET", "Sec-Fetch-Site: same-site\r\nCookie: session=k3j9x7q2m5v8b1n4\r\n", "[]").should eq(Gori::Store::Severity::High)
    end
  end

  # Ad exchanges, widgets and measuring services answer every site this way.
  it "is a step lower where neither side named a user" do
    with_store do |store|
      severity = ->(origin : String, request : String, response : String) do
        probe_analyze(store, host: "api.hub.test", content_type: "application/json", body: %({"id":7}),
          req_headers: "Origin: #{origin}\r\nSec-Fetch-Site: cross-site\r\nSec-Fetch-Mode: cors\r\n#{request}",
          resp_head: "HTTP/1.1 200 OK\r\nAccess-Control-Allow-Origin: #{origin}\r\n#{response}\r\n")
          .find(&.category.==(Gori::Probe::Category::CORS)).try(&.severity.to_s)
      end
      site, trusted = "https://app.site.test", "Access-Control-Allow-Credentials: true\r\n"
      {"", "Cookie: _ga=GA1.1.1.1; __cf_bm=abc\r\n"}.each do |request|
        severity.call(site, request, trusted).should eq("Low")
        severity.call("null", request, trusted).should eq("Medium")
      end
      {"Cookie: uid=4821\r\n", "Authorization: Bearer k7Qx2Rv9TzLm4Wp8\r\n"}.each do |request|
        severity.call(site, request, trusted).should eq("Medium")
        severity.call("null", request, trusted).should eq("High")
      end
      severity.call(site, "", trusted + "Set-Cookie: session=k7Qx2Rv9TzLm4Wp8; Secure; HttpOnly; SameSite=None\r\n").should eq("Medium")
      severity.call("null", "Cookie: uid=4821\r\n", "").should eq("Low")
    end
  end

  it "keeps its severity wherever a token may say who asks, and whatever speaks of a person" do
    with_store do |store|
      token = "k7Qx2Rv9TzLm4Wp8Yb3N"
      severity = ->(origin : String, request : String, target : String, sent : String?, body : String, host : String) do
        probe_analyze(store, host: host, content_type: "application/json", body: body, target: target, method: sent ? "POST" : "GET", req_body: sent,
          req_headers: "Origin: #{origin}\r\nSec-Fetch-Site: cross-site\r\nSec-Fetch-Mode: cors\r\n#{request}",
          resp_head: "HTTP/1.1 200 OK\r\nAccess-Control-Allow-Origin: #{origin}\r\nAccess-Control-Allow-Credentials: true\r\n\r\n")
          .find(&.category.==(Gori::Probe::Category::CORS)).try(&.severity.to_s)
      end
      both = ->(request : String, target : String, sent : String?, body : String, host : String) do
        {severity.call("https://app.site.test", request, target, sent, body, host), severity.call("null", request, target, sent, body, host)}
      end
      data, api = %({"items":[1,2]}), "api.hub.test"
      {"Token", "X-Token", "satoken", "X-User-Token", "X-Session-Id", "X-Auth", "X-Api-Key"}
        .each { |name| {name, both.call("#{name}: #{token}\r\n", "/v1/a", nil, data, api)}.should eq({name, {"Medium", "High"}}) }
      both.call("", "/v1/a?access_token=#{token}", nil, data, api).should eq({"Medium", "High"})
      head = "eyJhbGciOiJIUzI1NiJ9"
      {"/v1/a?user_token=#{token}", "/v1/a?t=#{head}.#{head}.#{token}", "/s/#{head}.#{head}.#{token}/plan"}
        .each { |target| {target, both.call("", target, nil, data, api)}.should eq({target, {"Medium", "High"}}) }
      [%({"token":"#{token}"}), "page=1&user_token=#{token}", %({"id":"kim","password":"hunter22"}), %("{\\"accessToken\\":\\"#{token}\\"}"),
       "--b\r\nContent-Disposition: form-data; name=\"token\"\r\n\r\n#{token}\r\n--b--"]
        .each { |sent| {sent, both.call("", "/v1/a", sent, data, api)}.should eq({sent, {"Medium", "High"}}) }
      [%({"data":{"token":"#{token}"}}), %({"refresh_token":"#{token}"}), %({"name":"Kim","email":"kim@acme.test"})]
        .each { |body| {body, both.call("", "/v1/a", nil, body, api)}.should eq({body, {"Medium", "High"}}) }
      {"192.168.0.1", "intranet", "wiki.corp"}.each { |host| {host, both.call("", "/v1/a", nil, data, host)}.should eq({host, {"Medium", "High"}}) }
      # What an ad exchange and a counter are sent and answer.
      {"/v1/a?sid=#{token}&token=", "/v1/a?token=null"}.each { |target| {target, both.call("X-Token: null\r\n", target, nil, data, api)}.should eq({target, {"Low", "Medium"}}) }
      both.call("", "/prebid", %({"imp":[{"id":"1"}],"eventToken":"#{token}"}), %({"seatbid":[],"cur":"USD"}), api).should eq({"Low", "Medium"})
    end
  end

  it "rates `null` without credentials by what a stranger could not fetch" do
    with_store do |store|
      severity = ->(host : String, body : String) do
        probe_analyze(store, host: host, content_type: "application/json", body: body, req_headers: "Origin: null\r\n",
          resp_head: "HTTP/1.1 200 OK\r\nAccess-Control-Allow-Origin: null\r\n\r\n").find!(&.code.==("cors_null_origin")).severity.to_s
      end
      severity.call("api.hub.test", %({"items":[]})).should eq("Low")
      severity.call("api.hub.test", %({"email":"kim@acme.test"})).should eq("Medium")
      {"10.0.0.7", "[fd00::7]", "127.0.0.1", "nas.local"}.each { |host| {host, severity.call(host, %({"items":[]}))}.should eq({host, "Medium"}) }
    end
  end
end
