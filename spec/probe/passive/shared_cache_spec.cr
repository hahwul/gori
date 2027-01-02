require "../../spec_helper"

# --- file-local harness (mirrors spec/probe_spec.cr's private with_store/capture_flow) ---

private def capture_flow(store, *, host = "api.acme.test", origin : String? = nil,
                         resp_headers : String = "", status = 200,
                         content_type : String? = "text/html", method = "GET",
                         created_at = 1_000_i64) : Gori::Store::FlowDetail
  head = String.build do |io|
    io << method << " /me HTTP/1.1\r\nHost: " << host << "\r\n"
    io << "Origin: " << origin << "\r\n" if origin
    io << "\r\n"
  end
  req = Gori::Store::CapturedRequest.new(
    created_at: created_at, scheme: "https", host: host, port: 443,
    method: method, target: "/me", http_version: "HTTP/1.1", head: head.to_slice, body: nil,
    source: Gori::FlowSource::Kind::Proxy)
  id = store.insert_flow(req)
  resp_head = "HTTP/1.1 #{status} OK\r\nContent-Type: #{content_type}\r\n#{resp_headers}\r\n"
  store.update_response(Gori::Store::CapturedResponse.new(
    flow_id: id, status: status, head: resp_head.to_slice, body: "ok".to_slice,
    reason: "OK", content_type: content_type, duration_us: 1_i64))
  store.get_flow(id).not_nil!
end

private def dets(store, code : String, **kw) : Array(Gori::Probe::Detection)
  Gori::Probe::Passive.analyze(capture_flow(store, **kw)).select { |d| d.code == code }
end

describe Gori::Probe::Passive::SharedCache do
  describe "cacheable_set_cookie" do
    it "flags a session cookie on a publicly cacheable response" do
      with_store do |store|
        found = dets(store, "cacheable_set_cookie",
          resp_headers: "Cache-Control: public, max-age=600\r\nSet-Cookie: sessionid=abc; Path=/\r\n")
        found.size.should eq(1)
        found[0].severity.should eq(Gori::Store::Severity::High)
        found[0].category.should eq(Gori::Probe::Category::HEADERS)
        found[0].evidence.should eq("sessionid (Cache-Control: public)")
      end
    end

    # What a cache kept although the headers ask it not to.
    it "flags a session cookie on an answer that came out of a cache" do
      with_store do |store|
        hit = "X-Cache: Hit from cloudfront\r\nAge: 812\r\n"
        found = dets(store, "cacheable_set_cookie", resp_headers: "Set-Cookie: sessionid=abc; Path=/\r\n" + hit)
        found.map { |d| {d.severity, d.evidence} }.should eq([{Gori::Store::Severity::High, "sessionid (served from cache, Age: 812)"}])
        found[0].title.should contain("served from a shared cache")
        # The miss is an inner cache's, which the one that answered stored along.
        {"X-Cache-Status: MISS\r\nX-Varnish: 32770 5\r\nAge: 541\r\n", "X-Cache: TCP_HIT\r\nX-Cache-Status: MISS\r\nAge: 5\r\n"}.each do |cached|
          dets(store, "cacheable_set_cookie", resp_headers: "Set-Cookie: sessionid=abc; Path=/\r\n#{cached}").size.should eq(1), cached
        end
        {"Set-Cookie: cart=17; Path=/\r\n" + hit,
         "Set-Cookie: sessionid=abc; Path=/\r\nX-Cache: HIT\r\nAge: 0\r\n",
         "Set-Cookie: sessionid=abc; Path=/\r\nX-Cache: HIT\r\n",
         # Put on behind the cache, by code at the edge.
         "Set-Cookie: sessionid=abc; Path=/\r\nCF-Cache-Status: HIT\r\nAge: 812\r\n",
         "Set-Cookie: sessionid=abc; Path=/\r\nX-Vercel-Cache: HIT\r\nAge: 812\r\n",
         "Set-Cookie: sessionid=abc; Path=/\r\nX-NF-Request-ID: 01J\r\nCache-Status: \"Netlify Edge\"; hit\r\nAge: 812\r\n",
         "Set-Cookie: sessionid=abc; Path=/\r\nX-Served-By: cache-icn1450023-ICN\r\nX-Cache: HIT\r\nAge: 812\r\n",
         "Set-Cookie: sessionid=; Path=/; Max-Age=0\r\n" + hit,
         # The cache asked the origin, which took two seconds.
         "Set-Cookie: authSession=abc; Path=/\r\nX-Cache: cp5027 miss, cp5027 pass\r\nX-Cache-Status: pass\r\nAge: 2\r\n",
         "Set-Cookie: sessionid=abc; Path=/\r\nX-Cache: TCP_MISS\r\nAge: 4\r\n",
        }.each { |headers| {headers, dets(store, "cacheable_set_cookie", resp_headers: headers)}.should eq({headers, [] of Gori::Probe::Detection}) }
      end
    end

    it "flags s-maxage, and drops to Medium for a non-session cookie" do
      with_store do |store|
        found = dets(store, "cacheable_set_cookie",
          resp_headers: "Cache-Control: s-maxage=60\r\nSet-Cookie: cart=17; Path=/\r\n")
        found.size.should eq(1)
        found[0].severity.should eq(Gori::Store::Severity::Medium)
        found[0].evidence.should eq("cart (s-maxage=60)")
      end
    end

    it "is Low for a country or an experiment on what a cache just served" do
      with_store do |store|
        served = "Cache-Control: public, max-age=60\r\nX-Cache: HIT\r\nAge: 30\r\n"
        {"countryCode=KR" => Gori::Store::Severity::Low, "ab-experiment=7" => Gori::Store::Severity::Low,
         "cart=17" => Gori::Store::Severity::Medium, "visitor_id=17" => Gori::Store::Severity::Medium,
         "SPGR-User=17" => Gori::Store::Severity::Medium, "sessionid=abc" => Gori::Store::Severity::High,
        }.each do |cookie, severity|
          found = dets(store, "cacheable_set_cookie", resp_headers: "#{served}Set-Cookie: #{cookie}; Path=/\r\n")
          {cookie, found.map(&.severity)}.should eq({cookie, [severity]})
        end
      end
    end

    # Nobody gets anything from another visitor's country or flag.
    it "is Low for settings alone, whoever sent the answer" do
      with_store do |store|
        stored = "Cache-Control: public, max-age=60\r\n"
        {"geo=KR" => Gori::Store::Severity::Low, "is_admin=1" => Gori::Store::Severity::Medium, "role=no" => Gori::Store::Severity::Medium, "tier=2" => Gori::Store::Severity::Medium, "zoom_level=3" => Gori::Store::Severity::Low, "push_permission=1" => Gori::Store::Severity::Low,
         "x-location=kr\r\nSet-Cookie: consent=1" => Gori::Store::Severity::Low,
         "geo=KR\r\nSet-Cookie: visitor=8f14e45f-ceea-467f-9f0b-3a1c5d7e9b20" => Gori::Store::Severity::Medium,
         "geo=KR\r\nSet-Cookie: sid=1" => Gori::Store::Severity::High, "uid=17" => Gori::Store::Severity::Medium,
        }.each do |cookie, severity|
          found = dets(store, "cacheable_set_cookie", resp_headers: "#{stored}Set-Cookie: #{cookie}\r\n")
          {cookie, found.map(&.severity)}.should eq({cookie, [severity]})
        end
      end
    end

    # Cloudflare and an AWS load balancer add these after the cache, to every static file.
    it "ignores the cookies the edge adds itself" do
      with_store do |store|
        edge = "Cache-Control: public, max-age=600\r\nSet-Cookie: __cf_bm=a; path=/\r\nSet-Cookie: AWSALB=b; Path=/\r\n"
        dets(store, "cacheable_set_cookie", resp_headers: edge).should be_empty
        found = dets(store, "cacheable_set_cookie", resp_headers: "#{edge}Set-Cookie: sessionid=abc; Path=/\r\n")
        found.map(&.evidence).should eq(["sessionid (Cache-Control: public)"])
      end
    end

    it "ignores a display setting" do
      with_store do |store|
        dets(store, "cacheable_set_cookie", resp_headers: "Cache-Control: s-maxage=60\r\nSet-Cookie: locale=ko; Path=/\r\n").should be_empty
      end
    end

    it "ignores a cookie that is being taken away, and reads `author` as no login" do
      with_store do |store|
        cached = "Cache-Control: public, max-age=600\r\n"
        dets(store, "cacheable_set_cookie", resp_headers: "#{cached}Set-Cookie: sessionid=; Max-Age=0; Path=/\r\n").should be_empty
        dets(store, "cacheable_set_cookie",
          resp_headers: "#{cached}Set-Cookie: sessionid=deleted; Expires=Thu, 01 Jan 1970 00:00:00 GMT\r\n").should be_empty
        dets(store, "cacheable_set_cookie", resp_headers: "#{cached}Set-Cookie: author_id=7; Path=/\r\n")
          .map(&.severity).should eq([Gori::Store::Severity::Medium])
        dets(store, "cacheable_set_cookie", resp_headers: "#{cached}Set-Cookie: authz=7; Path=/\r\n")
          .map(&.severity).should eq([Gori::Store::Severity::High])
      end
    end

    # The RFC-prescribed way to cache a page that also sets a cookie: the shared copy is kept,
    # but the named field is never replayed without revalidating with the origin.
    it "stays silent when Cache-Control withholds Set-Cookie from the shared copy" do
      with_store do |store|
        dets(store, "cacheable_set_cookie",
          resp_headers: "Cache-Control: public, max-age=300, no-cache=\"Set-Cookie\"\r\nSet-Cookie: sessionid=abc; Path=/\r\n").should be_empty
        dets(store, "cacheable_set_cookie",
          resp_headers: "Cache-Control: s-maxage=60, no-cache=\"Set-Cookie, Set-Cookie2\"\r\nSet-Cookie: sessionid=abc\r\n").should be_empty
        # Withholding a different field leaves the cookie exposed.
        dets(store, "cacheable_set_cookie",
          resp_headers: "Cache-Control: public, max-age=300, no-cache=\"X-Debug\"\r\nSet-Cookie: sessionid=abc\r\n").size.should eq(1)
      end
    end

    # The cache may keep the page but has to ask before every reuse, so nobody is handed the copy.
    it "stays silent when the shared copy is stale on arrival" do
      with_store do |store|
        ["public, max-age=0, must-revalidate", "public, max-age=600, s-maxage=0", "public, no-cache"].each do |cc|
          dets(store, "cacheable_set_cookie",
            resp_headers: "Cache-Control: #{cc}\r\nSet-Cookie: sessionid=abc\r\n").should be_empty, cc
        end
        # `s-maxage` is the lifetime a shared cache reads, and `public` alone leaves it to guess.
        ["public, max-age=0, s-maxage=600", "public", "public, max-age=0, stale-while-revalidate=600"].each do |cc|
          dets(store, "cacheable_set_cookie",
            resp_headers: "Cache-Control: #{cc}\r\nSet-Cookie: sessionid=abc\r\n").size.should eq(1), cc
        end
      end
    end

    it "stays silent when the server kept shared caches out" do
      with_store do |store|
        dets(store, "cacheable_set_cookie",
          resp_headers: "Cache-Control: private, max-age=600\r\nSet-Cookie: sessionid=abc\r\n").should be_empty
        dets(store, "cacheable_set_cookie",
          resp_headers: "Cache-Control: no-store\r\nSet-Cookie: sessionid=abc\r\n").should be_empty
        # No directives at all: the heuristic-cacheability guess this rule deliberately refuses.
        dets(store, "cacheable_set_cookie", resp_headers: "Set-Cookie: sessionid=abc\r\n").should be_empty
        # Publicly cacheable but nothing to leak.
        dets(store, "cacheable_set_cookie", resp_headers: "Cache-Control: public, max-age=600\r\n").should be_empty
      end
    end

    it "combines repeated fields and lets a veto win regardless of field order" do
      with_store do |store|
        dets(store, "cacheable_set_cookie",
          resp_headers: "Cache-Control: private\r\nCache-Control: public\r\n" \
                        "Set-Cookie: sessionid=abc\r\n").should be_empty
        dets(store, "cacheable_set_cookie",
          resp_headers: "Cache-Control: public\r\nCache-Control: no-store\r\n" \
                        "Set-Cookie: sessionid=abc\r\n").should be_empty
      end
    end

    it "does not read directive names out of quoted extension values" do
      with_store do |store|
        # The quoted `private` is only extension data; the real public directive still applies.
        dets(store, "cacheable_set_cookie",
          resp_headers: "Cache-Control: note=\"safe, private\", public\r\n" \
                        "Set-Cookie: sessionid=abc\r\n").size.should eq(1)
        # Conversely, a quoted `public` does not invite a shared cache.
        dets(store, "cacheable_set_cookie",
          resp_headers: "Cache-Control: note=\"safe, public\"\r\n" \
                        "Set-Cookie: sessionid=abc\r\n").should be_empty
      end
    end
  end

  describe "cors_no_vary_origin" do
    it "flags a reflected origin cached without Vary: Origin" do
      with_store do |store|
        found = dets(store, "cors_no_vary_origin", origin: "https://app.other.test",
          resp_headers: "Access-Control-Allow-Origin: https://app.other.test\r\nCache-Control: public, max-age=60\r\n")
        found.size.should eq(1)
        found[0].severity.should eq(Gori::Store::Severity::Low)
        found[0].category.should eq(Gori::Probe::Category::CORS)
      end
    end

    it "is satisfied by Vary: Origin, and by Vary: *" do
      with_store do |store|
        dets(store, "cors_no_vary_origin", origin: "https://app.other.test",
          resp_headers: "Access-Control-Allow-Origin: https://app.other.test\r\n" \
                        "Cache-Control: public, max-age=60\r\nVary: Accept-Encoding, Origin\r\n").should be_empty
        dets(store, "cors_no_vary_origin", origin: "https://app.other.test",
          resp_headers: "Access-Control-Allow-Origin: https://app.other.test\r\n" \
                        "Cache-Control: public, max-age=60\r\nVary: *\r\n").should be_empty
      end
    end

    it "ignores the constant ACAO values and an uncacheable response" do
      with_store do |store|
        dets(store, "cors_no_vary_origin", origin: "https://app.other.test",
          resp_headers: "Access-Control-Allow-Origin: *\r\nCache-Control: public, max-age=60\r\n").should be_empty
        dets(store, "cors_no_vary_origin", origin: "https://app.other.test",
          resp_headers: "Access-Control-Allow-Origin: null\r\nCache-Control: public, max-age=60\r\n").should be_empty
        dets(store, "cors_no_vary_origin", origin: "https://app.other.test",
          resp_headers: "Access-Control-Allow-Origin: https://app.other.test\r\nCache-Control: no-store\r\n").should be_empty
        # `private` is the shared-cache veto even with a positive max-age.
        dets(store, "cors_no_vary_origin", origin: "https://app.other.test",
          resp_headers: "Access-Control-Allow-Origin: https://app.other.test\r\nCache-Control: private, max-age=60\r\n").should be_empty
      end
    end

    it "stays silent when a cache asks the origin before each reuse" do
      with_store do |store|
        {"public, max-age=0, must-revalidate", "no-cache, max-age=600"}.each do |cc|
          dets(store, "cors_no_vary_origin", origin: "https://evil.test",
            resp_headers: "Access-Control-Allow-Origin: https://evil.test\r\nCache-Control: #{cc}\r\n").should be_empty, cc
        end
      end
    end

    it "still fires on max-age without public (a shared cache may honour it)" do
      with_store do |store|
        dets(store, "cors_no_vary_origin", origin: "https://app.other.test",
          resp_headers: "Access-Control-Allow-Origin: https://app.other.test\r\nCache-Control: max-age=60\r\n").size.should eq(1)
      end
    end

    it "is about answers a cache reuses, which a preflight's is not" do
      with_store do |store|
        headers = "Access-Control-Allow-Origin: https://app.other.test\r\nCache-Control: public, max-age=60\r\n"
        ["OPTIONS", "POST"].each do |method|
          dets(store, "cors_no_vary_origin", origin: "https://app.other.test", resp_headers: headers, method: method).should be_empty
        end
        dets(store, "cors_no_vary_origin", origin: "https://app.other.test", resp_headers: headers, method: "HEAD").size.should eq(1)
      end
    end

    it "needs the ACAO to demonstrably echo THIS request's Origin" do
      with_store do |store|
        # A constant, hard-coded allowlist entry that happens not to be the caller: nothing varies,
        # so a cache cannot mis-serve it.
        dets(store, "cors_no_vary_origin", origin: "https://third.test",
          resp_headers: "Access-Control-Allow-Origin: https://app.other.test\r\nCache-Control: public, max-age=60\r\n").should be_empty
      end
    end
  end

  it "knows the session cookies of more frameworks, and no `anonymousId`" do
    with_store do |store|
      severity = ->(name : String) {
        dets(store, "cacheable_set_cookie", resp_headers: "Cache-Control: public, max-age=600\r\nSet-Cookie: #{name}=abc; Path=/\r\n").first?.try(&.severity)
      }
      {"_gh_sess", "SESS49960de5880e8c687434170f6476605b", "wordpress_logged_in_ab", ".AspNetCore.Identity", "connect.sid", "SID", "koa.sess", "CASTGC", "_identity",
       "Authorization", "CF_Authorization", "PrestaShop-0f1e2d3c4b5a69788796a5b4c3d2e1f0", "be_typo_user", "AWSELBAuthSessionCookie-0"}.each do |name|
        severity.call(name).should eq(Gori::Store::Severity::High), name
      end
      {"anonymousId", "author_id", ".AspNetCore.Mvc.CookieTempDataProvider"}.each { |name| severity.call(name).should eq(Gori::Store::Severity::Medium), name }
      # A firewall's, a pixel's and a setting, whatever they are called.
      {"cookiesession1", "aws-waf-token", "ai_session", "didomi_token", "ttcsid", "_gd_session", ".AspNet.Consent",
       "kndctr_1_AdobeOrg_identity"}.each { |name| severity.call(name).should be_nil, name }
    end
  end

  it "reads a cookie the browser refuses, and passes over an answer Akamai handles" do
    with_store do |store|
      cached = "Cache-Control: public, max-age=600\r\n"
      # The value is in the cache for everyone, whether or not a browser keeps it.
      dets(store, "cacheable_set_cookie", resp_headers: cached + "Set-Cookie: sessionid=abc; Domain=other.test\r\n").size.should eq(1)
      hit = "Set-Cookie: sessionid=abc; Path=/\r\nX-Cache: TCP_HIT from a1.deploy.akamaitechnologies.com\r\nAge: 812\r\n"
      dets(store, "cacheable_set_cookie", resp_headers: hit).size.should eq(1)
      dets(store, "cacheable_set_cookie", resp_headers: hit + "Akamai-GRN: 0.1.2\r\n").should be_empty
    end
  end

  it "passes over the Origin of the host's own site" do
    with_store do |store|
      headers = "Cache-Control: public, max-age=600\r\nAccess-Control-Allow-Origin: https://api.acme.test\r\n"
      dets(store, "cors_no_vary_origin", origin: "https://api.acme.test", resp_headers: headers).should be_empty
      # And that of the site it serves, which a configuration names as often as not.
      headers = "Cache-Control: public, max-age=600\r\nAccess-Control-Allow-Origin: https://www.acme.test\r\n"
      dets(store, "cors_no_vary_origin", origin: "https://www.acme.test", resp_headers: headers).should be_empty
    end
  end

  # Some caches keep the `Date` of the stored answer, some write their own.
  it "passes over a cookie that was made after the copy left the cache" do
    with_store do |store|
      now = Time.utc(2026, 12, 30, 1, 0, 0)
      found = ->(date : Time, expires : Time, age : Int32) do
        headers = "Cache-Control: public, max-age=86400\r\nDate: #{HTTP.format_time(date)}\r\nAge: #{age}\r\n" \
                  "Set-Cookie: session_id=k7Qx2Rv9; Path=/; Expires=#{HTTP.format_time(expires)}\r\n"
        dets(store, "cacheable_set_cookie", resp_headers: headers, created_at: now.to_unix * 1_000_000).size
      end
      age = 437
      stored = now - age.seconds
      found.call(now, now + 30.minutes, age).should eq(0)
      found.call(stored, now + 30.minutes, age).should eq(0)
      found.call(now, stored + 30.minutes, age).should eq(1)
      found.call(stored, stored + 30.minutes, age).should eq(1)
      found.call(now, now + 30.minutes, 420).should eq(1)          # fits both
      found.call(now - 1.hour, now + 30.minutes, age).should eq(1) # no telling the clocks apart
      found.call(now, now + 30.minutes, 5).should eq(1)
    end
  end

  it "goes by what the CDN alone is told" do
    with_store do |store|
      cookie = "Set-Cookie: session_id=k7Qx2Rv9; Path=/\r\n"
      found = ->(headers : String) { dets(store, "cacheable_set_cookie", resp_headers: headers + cookie).size }
      {"CDN-Cache-Control", "Cloudflare-CDN-Cache-Control", "Surrogate-Control"}.each do |name|
        found.call("Cache-Control: private\r\n#{name}: max-age=600\r\n").should eq(1), name
        found.call("Cache-Control: public, max-age=600\r\n#{name}: no-store\r\n").should eq(0), name
      end
      found.call("CDN-Cache-Control: max-age=600\r\nCloudflare-CDN-Cache-Control: no-store\r\n").should eq(1) # another CDN may
      # Akamai's and Varnish's own words, and ones that do not say whether it is kept.
      {"max-age=600+300", "max-age=600;varnish", %(max-age=600, content="ESI/1.0")}.each do |told|
        found.call("Cache-Control: private\r\nSurrogate-Control: #{told}\r\n").should eq(1), told
      end
      ["must-revalidate", "stale-while-revalidate=60", %(content="ESI/1.0")].each do |told|
        found.call("Cache-Control: public, max-age=600\r\nSurrogate-Control: #{told}\r\n").should eq(1), told
      end
      {"public, max-age=0, must-revalidate", "no-cache"}.each do |told|
        found.call("Cache-Control: private\r\nCDN-Cache-Control: #{told}\r\n").should eq(0), told
      end
      found.call("Cache-Control: private\r\nCDN-Cache-Control: max-age=600\r\nCF-Cache-Status: DYNAMIC\r\n").should eq(0)
      # The browser's own copy is a matter of `Cache-Control`.
      cors = "Cache-Control: max-age=600\r\nCDN-Cache-Control: no-store\r\nAccess-Control-Allow-Origin: https://app.other.test\r\n"
      dets(store, "cors_no_vary_origin", origin: "https://app.other.test", resp_headers: cors).size.should eq(1)
    end
  end

  it "knows a bucket and an API of Amazon's for a site of its own" do
    with_store do |store|
      found = ->(origin : String, host : String) do
        dets(store, "cors_no_vary_origin", origin: origin, host: host, resp_headers: "Access-Control-Allow-Origin: #{origin}\r\nCache-Control: public, max-age=60\r\n").size
      end
      found.call("https://shop.s3.amazonaws.com", "a1b2c3.execute-api.us-east-1.amazonaws.com").should eq(1)
      found.call("https://shop.s3.cn-north-1.amazonaws.com.cn", "a1b2c3.execute-api.cn-north-1.amazonaws.com.cn").should eq(1)
      found.call("https://shop.s3.amazonaws.com", "shop.s3.amazonaws.com").should eq(0)
    end
  end

  it "takes what a cookie says of a login in words, or of its end, for no session" do
    with_store do |store|
      severity = ->(cookie : String) {
        dets(store, "cacheable_set_cookie", resp_headers: "Cache-Control: public, max-age=600\r\nSet-Cookie: #{cookie}; Path=/\r\n").first?.try(&.severity)
      }
      {"auth_status=NOT_AUTHENTICATED", "auth_status=anonymous", "session_state=logged-out", "session_expiry=Thu, 31 Dec 2026 09:00:00 GMT"}
        .each { |cookie| {cookie, severity.call(cookie)}.should_not eq({cookie, Gori::Store::Severity::High}) }
      {"auth_status=qhvkzmwp", "session=k7Qx2Rv9Lm", "sessionid=abc", "auth_status=anonymous\r\nSet-Cookie: sid=k7Qx2Rv9Lm",
      # Somebody's name, and a login that is on.
       "login=ann-smith", "login_name=Ann%20Smith", "auth_status=LOGGED_IN"}
        .each { |cookie| {cookie, severity.call(cookie)}.should eq({cookie, Gori::Store::Severity::High}) }
    end
  end

  it "weighs what the cookie is: a login, what comes before one, a machine, a visitor" do
    with_store do |store|
      severity = ->(cookies : String, type : String) do
        dets(store, "cacheable_set_cookie", content_type: type, resp_headers: "Cache-Control: public, max-age=600\r\n#{cookies}\r\n").first?.try(&.severity.to_s)
      end
      page, hash = "text/html", "0123456789abcdef0123456789abcdef"
      # Auth.js gives each visitor these, and the session after the sign-in.
      visitor = "Set-Cookie: __Host-authjs.csrf-token=#{hash}\r\nSet-Cookie: __Secure-authjs.callback-url=https%3A%2F%2Facme.test"
      severity.call(visitor, page).should eq("Medium")
      severity.call("#{visitor}\r\nSet-Cookie: __Secure-authjs.session-token=k7Qx2Rv9", page).should eq("High")
      severity.call("Set-Cookie: XSRF-TOKEN=k7Qx2Rv9", page).should eq("Medium")
      {"SERVERID=#{hash}|1700000004|1700000000", "gw-prod-affinityCORS=#{hash}", "route=1700000000.123.45.6789|#{hash}", "heroku-session-affinity=k7Qx2Rv9"}
        .each { |cookie| {cookie, severity.call("Set-Cookie: #{cookie}", page)}.should eq({cookie, nil}) }
      {"route=k7Qx2Rv9" => "Medium", "session=1700000000.123.45.6789|abc" => "High", "affinity_group=17abc" => "Medium",
       "geoinfo=CC:US, CT:SPRINGFIELD" => "Low", "timezoneName=Asia%2FSeoul" => "Low", "theme_owner=k7Qx2Rv9" => "Medium"}
        .each { |cookie, found| {cookie, severity.call("Set-Cookie: #{cookie}", page)}.should eq({cookie, found}) }
      severity.call("Set-Cookie: s\xE9ssion_token=k7Qx2Rv9", page).should eq("High")
      # A number that came along with a style sheet.
      {"v=k7Qx2Rv9" => "Low", "customer_id=4821" => "Medium", "sessionid=k7Qx2Rv9" => "High",
      # PHP's session under the name of a framework, or an id as PHP makes them.
       "CAKEPHP=k7Qx2Rv9" => "Medium", "frontend=k7Qx2Rv9" => "Medium", "symfony=k7Qx2Rv9" => "Medium", "advanced-backend=k7Qx2Rv9" => "Medium",
       "acme=k3j9x7q2m5v8b1n4k3j9x7q2m5" => "Medium", "acme=7c9e6679-7425-40de-944b-e07fc1f90ae7" => "Low"}
        .each { |cookie, found| {cookie, severity.call("Set-Cookie: #{cookie}", "text/css")}.should eq({cookie, found}) }
      # Against what its headers ask, a cache handed this one out.
      dets(store, "cacheable_set_cookie", resp_headers: "Set-Cookie: XSRF-TOKEN=k7Qx2Rv9\r\nX-Cache: Hit from cloudfront\r\nAge: 812\r\n").map(&.severity.to_s).should eq(["Medium"])
    end
  end
end
