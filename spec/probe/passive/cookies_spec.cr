require "../../spec_helper"
require "../../support/probe_harness"

private def cookie_codes(store, cookie : String, *, date = "Mon, 28 Dec 2026 12:00:00 GMT", host = "acme.test")
  probe_codes_of(probe_analyze(store, host: host, resp_head: "HTTP/1.1 200 OK\r\nDate: #{date}\r\nSet-Cookie: #{cookie}\r\n\r\n"))
end

describe Gori::Probe::Passive::Cookies do
  it "keeps live cookies scorable despite invalid or overridden deletion attributes" do
    with_store do |store|
      ["Expires=garbage", "Max-Age-ignored=0", "Max-Age=+0", "Max-Age=0; Max-Age=60",
       "Max-Age=99999999999999999999999; Expires=Thu, 01 Jan 1970 00:00:00 GMT",
       "Max-Age=60; Expires=Thu, 01 Jan 1970 00:00:00 GMT"].each do |attributes|
        cookie_codes(store, "sid=secret; #{attributes}").should contain("cookie_no_secure")
      end
    end
  end

  it "uses the last valid Max-Age and suppresses real deletions" do
    with_store do |store|
      ["Max-Age=60; Max-Age=0", "Max-Age=0; Max-Age=bad",
       "Max-Age=-999999999999999999999999", "Expires=Thu, 01 Jan 1970 00:00:00 GMT"].each do |attributes|
        cookie_codes(store, "sid=deleted; #{attributes}").should_not contain("cookie_no_secure")
      end
    end
  end

  it "reads the dates a browser reads" do
    with_store do |store|
      ["Thu Jan 01 1970 00:00:00 GMT+0000 (Coordinated Universal Time)", "Thu, 01 Jan 1970 00:00:00",
       "Thu,01-Jan-1970 00:00:00 GMT", "Thu Jan 01 1970 00:00:00 GMT", "Thu, 01-Jan-70 00:00:00 GMT", "1 jan 00 0:0:0",
       "Mon, 01 Jan 1000 00:00:00 GMT"].each do |date|
        cookie_codes(store, "sid=deleted; Expires=#{date}").should_not contain("cookie_no_secure"), date
      end
      # Every browser keeps the last one until 2069.
      ["Thu, 01 Jan 2099 00:00:00 GMT", "Thu, 31-Dec-69 23:59:59 GMT", "Thu, 31 Feb 1970 00:00:00 GMT", "01 Jan 1970", "Jan 1970 00:00:00", "1970-01-01 00:00:00",
       "Thu, 01 Jan 1970 24:00:00 GMT", "Thu, 01 Jan 1970 00:00 GMT", "\xff", ""].each do |date|
        cookie_codes(store, "sid=live; Expires=#{date}").should contain("cookie_no_secure"), date
      end
    end
  end

  it "is through ten thousand unreadable dates at once" do
    with_store do |store|
      flow = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nSet-Cookie: a=b#{"; expires=x" * 20_000}\r\n\r\n")
      Time.measure { probe_check(Gori::Probe::Passive::Cookies.new, flow) }.should be < 250.milliseconds
    end
  end

  it "reads an empty value as a deletion" do
    with_store do |store|
      ["sid=; Path=/", %(sid=""; Path=/), "sid= ; Path=/"].each { |c| cookie_codes(store, c).should_not contain("cookie_no_secure") }
      cookie_codes(store, "sid=0; Path=/").should contain("cookie_no_secure")
    end
  end

  it "parses exact attribute names, whitespace, flag values and last SameSite" do
    with_store do |store|
      cookie_codes(store, "sid=x; SameSiteExtra=Lax").should contain("cookie_no_samesite")
      cookie_codes(store, "sid=x; SameSite = None").should contain("cookie_samesite_none_insecure")
      cookie_codes(store, "sid=x; SameSite=None; SameSite=Lax").should_not contain("cookie_samesite_none_insecure")
      cookie_codes(store, "sid=x; SameSite=Lax; SameSite=invalid").should contain("cookie_invalid_samesite")
      codes = cookie_codes(store, "sid=x; Secure=yes; HttpOnly=yes; SameSite = Strict")
      codes.should_not contain("cookie_no_secure")
      codes.should_not contain("cookie_no_httponly")
    end
  end

  # Laravel and Spring Security issue `XSRF-TOKEN` for Angular/Axios to read, and Django's
  # `csrftoken` is read the same way: HttpOnly on either breaks the CSRF protection.
  it "does not ask a script-read double-submit CSRF cookie to be HttpOnly" do
    with_store do |store|
      ["XSRF-TOKEN=eyJpdiI6IjEyMyJ9; Path=/; Secure; SameSite=Lax",
       "csrftoken=aB3dE5fG7hJ9kL1mN3pQ5rS7tU9vW1xY; Path=/; Secure; SameSite=Lax",
       "__Host-XSRF-TOKEN=abc; Path=/; Secure; SameSite=Strict"].each do |cookie|
        cookie_codes(store, cookie).should_not contain("cookie_no_httponly")
      end
      # A session cookie, and the csurf `_csrf` SECRET cookie, are never read by script.
      cookie_codes(store, "laravel_session=abc; Path=/; Secure; SameSite=Lax").should contain("cookie_no_httponly")
      cookie_codes(store, "_csrf=abc; Path=/; Secure; SameSite=Lax").should contain("cookie_no_httponly")
    end
  end

  it "detects CHIPS and HTTP prefix violations without exposing values" do
    with_store do |store|
      cookie_codes(store, "sid=secret; Partitioned").should contain("cookie_partitioned_insecure")
      cookie_codes(store, "sid=secret; Partitioned; Secure").should_not contain("cookie_partitioned_insecure")
      ["__Http-sid=x; Secure", "__Host-Http-sid=x; Secure; Path=/",
       "__Host-sid=x; Secure; Path=/; Path=/other"].each do |cookie|
        cookie_codes(store, cookie).should contain("cookie_prefix_violation")
      end
      ["__Http-sid=x; Secure; HttpOnly", "__Host-Http-sid=x; Secure; HttpOnly; Path=/"].each do |cookie|
        cookie_codes(store, cookie).should_not contain("cookie_prefix_violation")
      end
    end
  end

  it "does not report a Domain scope that browsers reject as a single-label suffix" do
    with_store do |store|
      root = probe_analyze(store, host: "shop.example.com",
        resp_head: "HTTP/1.1 200 OK\r\nSet-Cookie: sid=x; Domain=com\r\n\r\n")
      probe_codes_of(root).should_not contain("cookie_broad_domain")
      parent = probe_analyze(store, host: "shop.example.com",
        resp_head: "HTTP/1.1 200 OK\r\nSet-Cookie: sid=x; Domain=example.com\r\n\r\n")
      probe_codes_of(parent).should contain("cookie_broad_domain")
    end
  end

  it "reports a cookie of the edge's, a tracker's or a display setting without Secure as Low, any other as Medium" do
    with_store do |store|
      severity = ->(name : String) {
        probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\nSet-Cookie: #{name}=x; Path=/\r\n\r\n")
          .find!(&.code.==("cookie_no_secure")).severity
      }
      %w[AWSALB AWSALBCORS AWSELB __cf_bm _cfuvid ARRAffinity BIGipServerpool_web incap_ses_123_456 datadome
        GCLB GAESA pxcts _pxhd ApplicationGatewayAffinityCORS TS01a2b3c4 TS5bc5f3e3027
        KP_UIDz SCOUTER WMONID WHATAP _fs_ch_st_AbCd1234
        _ga _ga_1A2B _fbp OptanonConsent theme NEXT_LOCALE i18n_redirected].each do |name|
        severity.call(name).should eq(Gori::Store::Severity::Low), name
      end
      %w[sid JSESSIONID auth_token my_WMONID _gat3 cf_token myawsalb TSESSION TSabcdef TS01A2B3C4 TS_token].each do |name|
        severity.call(name).should eq(Gori::Store::Severity::Medium), name
      end
    end
  end

  it "asks no HttpOnly of a cookie the page's own script keeps, or the CDN's" do
    with_store do |store|
      %w[_ga theme locale _shopify_y __cf_bm].each { |name| cookie_codes(store, "#{name}=x; Secure").should_not contain("cookie_no_httponly") }
      %w[sid _csrf cf_token themes].each { |name| cookie_codes(store, "#{name}=x91c; Secure").should contain("cookie_no_httponly") }
    end
  end

  it "asks no HttpOnly of a value that is nobody's secret" do
    with_store do |store|
      ["country=KR", "lang2=en-US", "loc=pt_br", "cur=USD", "seen=true", "q=1", %(ads="off"), "v=1.", "x="].each do |cookie|
        {cookie, cookie_codes(store, "#{cookie}; Secure").includes?("cookie_no_httponly")}.should eq({cookie, false})
      end
      ["sid=1", "session=ab", "auth=true", "cart=8f3a", "pin=4821", "room=KRW1", "uid=1001", "code=abc", "x=truely"].each do |cookie|
        {cookie, cookie_codes(store, "#{cookie}; Secure").includes?("cookie_no_httponly")}.should eq({cookie, true})
      end
      # It can still be read and changed on the way.
      cookie_codes(store, "country=KR").should contain("cookie_no_secure")
    end
  end

  it "knows an embedded service's request to its own host by the header Chrome adds in its frame" do
    with_store do |store|
      sent = ->(cookie : String, headers : String) do
        probe_analyze(store, req_headers: headers, resp_head: "HTTP/1.1 200 OK\r\nSet-Cookie: #{cookie}\r\n\r\n")
          .select(&.category.==(Gori::Probe::Category::COOKIES)).map { |d| {d.code, d.severity.to_s} }
      end
      own = "Sec-Fetch-Site: same-origin\r\nSec-Fetch-Dest: image\r\n"
      framed = "#{own}Sec-Fetch-Storage-Access: active\r\n"
      sent.call("khaos=9f8e7d6c; Secure; SameSite=None", framed).should be_empty
      sent.call("khaos=9f8e7d6c; Secure; SameSite=None", own).should eq([{"cookie_no_httponly", "Low"}])
      sent.call("khaos=9f8e7d6c; SameSite=Lax", framed).should eq([{"cookie_no_secure", "Low"}])
      sent.call("session_id=9f8e7d6c; Secure; SameSite=None", framed).should eq([{"cookie_no_httponly", "Low"}])
    end
  end

  it "reports one missing Secure once" do
    with_store do |store|
      secure = ->(cookie : String) { cookie_codes(store, cookie).select(&.in?("cookie_no_secure", "cookie_samesite_none_insecure", "cookie_partitioned_insecure")) }
      secure.call("sid=abc; HttpOnly; SameSite=None; Partitioned").should eq(["cookie_samesite_none_insecure"])
      secure.call("sid=abc; HttpOnly; SameSite=None").should eq(["cookie_samesite_none_insecure"])
      secure.call("sid=abc; HttpOnly; SameSite=Lax; Partitioned").should eq(["cookie_partitioned_insecure"])
      secure.call("sid=abc; HttpOnly; SameSite=Lax").should eq(["cookie_no_secure"])
    end
  end

  it "weighs a date against the day of the answer, not that of the scan" do
    with_store do |store|
      gone = "a=1; Expires=Mon, 28 Dec 2026 13:00:00 GMT"
      cookie_codes(store, gone, date: "Mon, 28 Dec 2026 12:00:00 GMT").should contain("cookie_no_secure")
      cookie_codes(store, gone, date: "Mon, 28 Dec 2026 14:00:00 GMT").should_not contain("cookie_no_secure")
    end
  end

  it "passes over a cookie that no browser keeps for its Domain" do
    with_store do |store|
      cookie_codes(store, "a=1; Domain=other.com", host: "www.acme.com").should_not contain("cookie_no_secure")
      cookie_codes(store, "a=1; Domain=api.www.acme.com", host: "www.acme.com").should_not contain("cookie_no_secure")
      {"a=1; Domain=acme.com", "a=1; Domain=.WWW.acme.com", "a=1; Domain=", "a=1; Domain=other.com; Domain=acme.com"}.each do |cookie|
        cookie_codes(store, cookie, host: "www.acme.com").should contain("cookie_no_secure"), cookie
      end
      # The server reached by its address, a bare name or a test domain, with its real name in the cookie.
      {"203.0.113.7", "localhost", "shop.localhost", "acme.internal"}.each { |host| cookie_codes(store, "a=1; Domain=acme.com", host: host).should contain("cookie_no_secure"), host }
    end
  end

  it "asks a load balancer's cookie for no SameSite, and an analytics one for no narrower Domain" do
    with_store do |store|
      codes = ->(cookie : String, host : String) { cookie_codes(store, cookie, host: host).select(&.starts_with?("cookie_")) }
      {"AWSALB", "cookiesession1", "f5avraaaaaaaaaaaaaaaa_session_", "BNI_persistence"}.each do |name|
        codes.call("#{name}=x; Secure; HttpOnly; Path=/", "acme.test").should be_empty, name
      end
      codes.call("__cf_bm=x; Secure; HttpOnly; Domain=acme.test", "app.acme.test").should be_empty
      codes.call("dtCookie=v_4; Path=/; SameSite=Lax; Domain=acme.test", "app.acme.test").should eq(["cookie_no_secure"])
      # An application's own, and the login a load balancer keeps for one.
      codes.call("basket=x; Secure; HttpOnly; Domain=acme.test", "app.acme.test").should eq(["cookie_broad_domain", "cookie_no_samesite"])
      codes.call("AWSELBAuthSessionCookie-0=x; Secure; HttpOnly", "acme.test").should eq(["cookie_no_samesite"])
    end
  end

  it "asks no HttpOnly of the number an embedded service gives a browser" do
    with_store do |store|
      sent = ->(cookie : String, site : String, dest : String) do
        probe_analyze(store, req_headers: "Sec-Fetch-Site: #{site}\r\nSec-Fetch-Dest: #{dest}\r\n",
          resp_head: "HTTP/1.1 200 OK\r\nSet-Cookie: #{cookie}\r\n\r\n").select(&.category.==(Gori::Probe::Category::COOKIES)).map { |d| {d.code, d.severity.to_s} }
      end
      visit = "TDID=9f8e7d6c-5b4a-3928; Path=/"
      sent.call("#{visit}; Secure; SameSite=None", "cross-site", "image").should be_empty
      sent.call("#{visit}; SameSite=Lax", "cross-site", "script").should eq([{"cookie_no_secure", "Low"}])
      {"same-site", "same-origin"}.each { |site| sent.call("#{visit}; Secure; SameSite=None", site, "image").should eq([{"cookie_no_httponly", "Low"}]) }
      sent.call("#{visit}; Secure; SameSite=None", "cross-site", "document").should eq([{"cookie_no_httponly", "Low"}])
      sent.call("connect.sid=9f8e7d6c; Secure; SameSite=None", "cross-site", "iframe").should eq([{"cookie_no_httponly", "Low"}])
      sent.call("PHPSESSID=9f8e7d6c; HttpOnly; SameSite=Lax", "cross-site", "iframe").should eq([{"cookie_no_secure", "Medium"}])
      # A token, and the refresh token beside it (Akamai's `RT` is in capitals).
      jwt = "eyJhbGciOiJIUzI1NiJ9.eyJ1aWQiOjQyfQ.c2lnbmF0dXJl"
      sent.call("access=#{jwt}; Secure; SameSite=None", "cross-site", "empty").should eq([{"cookie_no_httponly", "Low"}])
      sent.call("rt=#{jwt}; Secure; SameSite=Lax", "same-origin", "empty").should eq([{"cookie_no_httponly", "Low"}])
      sent.call(%(RT="z=1&dm=acme.test"; Secure; SameSite=Lax), "same-origin", "empty").should be_empty
      {"refresh=99aabbcc", %(at="#{jwt}"), "at=Bearer%20#{jwt}"}.each do |cookie|
        sent.call("#{cookie}; Secure; SameSite=None", "cross-site", "empty").should eq([{"cookie_no_httponly", "Low"}]), cookie
      end
    end
  end

  it "knows a sign-in at another site by the fields it sends" do
    with_store do |store|
      severity = ->(body : String) do
        probe_analyze(store, method: "POST", req_headers: "Sec-Fetch-Site: cross-site\r\nSec-Fetch-Dest: empty\r\n", req_body: body,
          resp_head: "HTTP/1.1 200 OK\r\nSet-Cookie: uid=0f9a; Path=/\r\n\r\n").find(&.code.==("cookie_no_secure")).try(&.severity.to_s)
      end
      ["user=kim&pass=hunter22", "user%5Bpassword%5D=hunter22", "ctl00%24Main%24LoginUser%24Password=hunter22",
       %({"email":"a","passwordHash":"9f86d081"}), %([{"name":"user","value":"a"},{"name":"password","value":"hunter22"}]),
       %q({"body":"{\"email\":\"a\",\"password\":\"hunter22\"}"}), "<u:user>a</u:user><u:password>hunter22</u:password>", %({"otpCode":"482913"}), %({"userId":"kim","userPw":"hunter22"}), %({"phone":"1","otp":"482913"}),
       "--b\r\nContent-Disposition: form-data; name=\"password\"\r\n\r\nhunter22\r\n--b--"].each { |body| {body, severity.call(body)}.should eq({body, "Medium"}) }
      ["t=pageview&dl=https%3A%2F%2Facme.test%2Fforgot-password", %({"url":"https://acme.test/forgot-password"}),
       %({"attributes":{"type":"password","name":"password"}}), "password=&t=view",
       %q({"body":"{\"password\":\"\"}"}), "forgotPasswordUrl=/x"].each { |body| {body, severity.call(body)}.should eq({body, "Low"}) }
    end
  end

  it "reads a cookie whose name is no UTF-8" do
    with_store do |store|
      cookie_codes(store, "s\xE9ssion=k7Qx2Rv9TzLm4Wp8; Path=/").should contain("cookie_no_httponly")
    end
  end

  it "knows the cookies of firewalls, load balancers and trackers, and not what only begins like one" do
    with_store do |store|
      severity = ->(name : String) do
        found = probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\nSet-Cookie: #{name}=k7Qx2Rv9TzLm4Wp8; Path=/\r\n\r\n")
        {found.find(&.code.==("cookie_no_secure")).try(&.severity.to_s), found.any?(&.code.==("cookie_no_httponly"))}
      end
      {"reese84", "acw_tc", "___utmvc", "BEC", "INGRESSCOOKIE", "hwwafsesid", "rbzsessionid", "citrix_ns_id_.acme.test_%2F_wat", "FPID", "PCID", "_harry_hsid", "XTSID",
       "kampyleUserSession", "LPSID-9518691", "mage-cache-sessid", "wp-settings-time-1"}.each { |name| {name, severity.call(name)}.should eq({name, {"Low", false}}) }
      {"bec_session", "apache_session", "pcid_login", "fpid_auth", "gtmx_user", "uids_list", "wp-user", "mage-login", "acwuser", "K", "\u{130}de"}
        .each { |name| {name, severity.call(name)}.should eq({name, {"Medium", true}}) }
    end
  end
end
