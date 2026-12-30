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

  # `app.acme.test` calling `api.acme.test` gets this answer from a sound allowlist as well.
  it "reports a same-site Origin as Low, on the browser's word and matching names" do
    with_store do |store|
      severity = ->(origin : String, fetch_site : String) {
        site = fetch_site.empty? ? "" : "Sec-Fetch-Site: #{fetch_site}\r\n"
        probe_analyze(store, host: "api.acme.test", content_type: "application/json", body: "{}",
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
        probe_analyze(store, scheme: "http", host: host, content_type: "application/json", body: "{}",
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
        probe_analyze(store, host: "api.hub.test", content_type: "application/json", body: "{}",
          req_headers: "Origin: https://app.site.test\r\n#{headers}",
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
end
