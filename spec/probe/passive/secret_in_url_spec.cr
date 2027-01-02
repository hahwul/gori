require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/relative_time"

private alias Severity = Gori::Store::Severity

# The severity `secret_in_url` gives this request, or nil when it reports nothing.
private def rate(store, target : String, host = "shop.test") : Severity?
  probe_check(Gori::Probe::Passive::SecretInUrl.new,
    probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: target, host: host)).first?.try(&.severity)
end

describe Gori::Probe::Passive::SecretInUrl do
  it "passes over a parameter that only shares its name with a credential" do
    with_store do |store|
      {
        "/checkout/success?token=5O190127TN364715T&PayerID=7E7MGXCWTTKK2", # PayPal's order
        "/paypal/cancel?token=EC-5O190127TN364715T",
        "/admin/users?_token=8kQ2mZxVb1Lr0PqWs7Yt&search=kim", # a Laravel form sent by GET
        "/order/success?session_id=cs_test_b1kZ4rXq0m2",       # Stripe Checkout
        "/products/shirt?_pos=2&_sid=c1f4d0a83&_ss=r",         # Shopify search
        "/agenda?session=morning",
      }.each { |target| {target, rate(store, target)}.should eq({target, nil}) }
      rate(store, "/checkoutnow?token=5O190127TN364715T", "www.paypal.com").should be_nil
      rate(store, "/agenda?session=42").should eq(Severity::Info)
    end
  end

  it "keeps the credentials next to them" do
    with_store do |store|
      {
        "/cb?token=9f8e7d6c5b4a3928&PayerID=x", "/cb?token=5O190127TN364715T", "/x?token=s3cr3t",
        "/x?_token=#{PROBE_JWT}", "/x?token=8kQ2mZxVb1Lr0PqWs7Yt",
      }.each { |target| {target, rate(store, target)}.should eq({target, Severity::High}) }
      {
        "/x?sid=3f2a9c8b7d6e5f4a", "/x?session_id=3f2a9c8b7d6e5f4a", "/x?sid=1766400000", "/x?sid=aBcD12",
        "/x?_pos=2&_sid=c1f4d0a83",
      }.each { |target| {target, rate(store, target)}.should eq({target, Severity::Medium}) }
    end
  end

  it "knows the names vendors give their secrets, and a password in other languages" do
    with_store do |store|
      {
        "/wp-json/wc/v3/orders?consumer_key=ck_1a2b&consumer_secret=cs_9f8e7d6c", "/x?app_secret=9f8e7d6c5b4a",
        "/login?usuario=kim&senha=hunter2", "/login?contrase%C3%B1a=hunter2", "/login?mot_de_passe=hunter2",
        "/login?passwort=hunter2", "/login?kennwort=hunter2",
      }.each { |target| {target, rate(store, target)}.should eq({target, Severity::High}) }
      rate(store, "/maps?subscription-key=9f8e7d6c5b4a39281706f5e4d3c2b1a0").should eq(Severity::Medium)
      # Stripe's return URL carries one by design.
      rate(store, "/done?payment_intent_client_secret=pi_1_secret_2").should be_nil
    end
  end

  it "knows the token of a mail link, a feed and a job, when it is long enough to be one" do
    with_store do |store|
      token = "9f8e7d6c5b4a39281706f5e4d3c2b1a0"
      %w[email_token magic_token verification_token login_token auth_key session_key sso_token feed_token
        job_token token_auth].each { |name| {name, rate(store, "/x?#{name}=#{token}")}.should eq({name, Severity::Medium}) }
      {"/x?auth_key=on", "/x?feed_token=12", "/x?user_token=#{token}"}.each { |target| {target, rate(store, target)}.should eq({target, nil}) }
    end
  end

  it "passes over what a page shows to everyone" do
    with_store do |store|
      gigya = "3_Uw8oSXzTlQxwqVZ1h0v7g9y4b5n6m7k8l9p0q1r2s3t4u5v6w7x8y9z0a1b2c3d4"
      rate(store, "/js/gigya.js?apikey=#{gigya}").should be_nil
      rate(store, "/x?token=#{gigya}").should eq(Severity::High)
      rate(store, "/tweet-result?id=1629307668568633344&token=4c2mmul6mnh", "cdn.syndication.twimg.com").should be_nil
      rate(store, "/tweet-result?id=1629307668568633344&token=4c2mmul6mnh").should eq(Severity::High)
      rate(store, "/saml/sso?SAMLRequest=fZJN&SigAlg=http%3A%2F%2Fx&Signature=abc%3D").should be_nil
      rate(store, "/file?Signature=abc%3D").should eq(Severity::Low)
    end
  end

  it "reads the URL inside a parameter as it would read that URL" do
    with_store do |store|
      evidence = ->(target : String) do
        probe_check(Gori::Probe::Passive::SecretInUrl.new,
          probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: target, host: "shop.test")).map { |d| {d.severity, d.evidence} }
      end
      reset = "https%3A%2F%2Fapp.test%2Freset%3Freset_password_token%3Dabcdef0123456789"
      evidence.call("/g/collect?v=2&dl=#{reset}&dt=Reset").should eq([{Severity::Medium, "reset_password_token in dl"}])
      evidence.call("/r?url=https%3A%2F%2Fapp.test%2Fcb%3Faccess_token%3D#{PROBE_JWT}").should eq([{Severity::Medium, "access_token in url"}])
      evidence.call("/r?next=/cb%23access_token%3D9f8e7d6c5b4a3928").should eq([{Severity::Medium, "access_token in next"}])
      {
        # A public download link, and the login's own state.
        "/_next/image?url=https%3A%2F%2Ffirebasestorage.googleapis.com%2Fv0%2Fb%2Fa%2Fo%2Fb.png%3Falt%3Dmedia%26token%3D1b2c3d4e&w=64",
        "/login?continue=https%3A%2F%2Fidp.test%2Fauthorize%3Fclient_id%3Dweb%26state%3D#{PROBE_JWT}",
        "/img?u=https%3A%2F%2Fcdn.test%2Fa.png%3FSignature%3Dabc", "/search?q=what%3Ftoken%3Dabc123def",
      }.each { |target| {target, evidence.call(target)}.should eq({target, [] of {Severity, String?}}) }
    end
  end

  it "knows a vendor's key by its shape, whatever the parameter is called" do
    with_store do |store|
      rate(store, "/x?k=ghp_#{"a1B2" * 9}").should eq(Severity::High)
      probe_check(Gori::Probe::Passive::SecretInUrl.new, probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n",
        target: "/x?k=ghp_#{"a1B2" * 9}")).first.evidence.should eq("GitHub token")
      rate(store, "/x?sid=42&k=ghp_#{"a1B2" * 9}").should eq(Severity::High) # not hidden by a weaker name
      rate(store, "/repos/ghp_#{"a1B2" * 9}/x").should eq(Severity::High)
      {
        "/maps/api/js?key=AIza#{"a1B2c" * 7}", # made to be read
        "/x?k=ghp_#{"x" * 36}",                # a README's
        # A presigned URL names the key that signed it.
        "/f.png?X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Credential=AKIAQWERTYUIOPASDFGH%2F20260101%2Fus-east-1%2Fs3%2Faws4_request&X-Amz-Signature=ab",
      }.each { |target| {target, rate(store, target)}.should eq({target, nil}) }
    end
  end

  # `<expires>-<random>-<uid>-<md5>`, on every media file of a site behind Alibaba's CDN.
  it "rates the signature a CDN takes under auth_key like any other" do
    with_store do |store|
      rate(store, "/video/a.mp4?auth_key=1444435200-0-0-23bf85053008f5c0e791667a313e28ce").should eq(Severity::Low)
      rate(store, "/video/a.mp4?auth_key=23bf85053008f5c0e791667a313e28ce").should eq(Severity::Medium)
      # A session of the same shape under another name.
      rate(store, "/me?access_token=1735200000-184223-9f3a-23bf85053008f5c0e791667a313e28ce").should eq(Severity::High)
    end
  end

  it "is through a URL of nothing but token beginnings at once" do
    with_store do |store|
      check = ->(target : String) {
        flow = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: target)
        -> { probe_check(Gori::Probe::Passive::SecretInUrl.new, flow) }
      }
      few = check.call("/?q=#{"-eyJ" * 6_250}%.")
      should_take_no_longer(check.call("/?q=#{"-eyJ" * 50_000}%."), than: -> { 8.times { few.call } }) # not from each one to the end
      # Base64 is not left to refuse each of them: it raises, which takes ten times as long as the rest.
      should_take_no_longer(check.call("/?#{"token=eyJ.A&" * 16_000}"), than: check.call("/?#{"token=eyK.A&" * 16_000}"))
    end
  end

  it "rates a key by who sends it: the page's own script, the page itself, or anybody" do
    with_store do |store|
      key = "/v1/items?apiKey=#{PROBE_KEY_TAIL}"
      sent = ->(fetch : String) {
        probe_check(Gori::Probe::Passive::SecretInUrl.new,
          probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: key, req_headers: fetch)).first?.try(&.severity)
      }
      sent.call("").should eq(Severity::High)
      sent.call("Sec-Fetch-Mode: navigate\r\nSec-Fetch-Dest: document\r\n").should eq(Severity::High)
      sent.call("Sec-Fetch-Mode: cors\r\nSec-Fetch-Dest: empty\r\n").should eq(Severity::Medium)
      sent.call("Sec-Fetch-Mode: no-cors\r\nSec-Fetch-Dest: script\r\n").should eq(Severity::Low)
      # An app that gives its users keys of their own.
      sent.call("Sec-Fetch-Site: same-origin\r\nSec-Fetch-Dest: empty\r\nCookie: sessionid=1\r\n").should eq(Severity::High)
    end
  end

  it "passes over the name of a site, and the visit of a measuring service" do
    with_store do |store|
      {
        "/v2/profile?apikey=nasa.gov&uuid=1",
        "/v1/rgstr?k=client-GkLnOaItF8kwjIvEmYX9&st=javascript&sv=5.0&t=1&sid=0f8fad5b-d9cb-469f-a165-70867728950e",
        "/gampad/ads?iu=/1/x&env=vp&gdfp_req=1&sid=0F8FAD5B-D9CB-469F-A165-70867728950E",
        "/rest/v1/delivery?client=acme&sessionId=72291e190e4144979dce1d3a&version=2.9.0",
      }.each { |target| {target, rate(store, target)}.should eq({target, nil}) }
      rate(store, "/rest/v1/orders?client=acme&sessionId=72291e190e4144979dce1d3a").should_not be_nil
      rate(store, "/v2/profile?apikey=k7Qx2Rv9Tz4WmNb3").should eq(Severity::High)
      rate(store, "/v2/profile?apikey=internal.master.key").should eq(Severity::High)
    end
  end

  it "rates a token that names the one file it opens as a signature" do
    with_store do |store|
      token = ->(claims : String) { "eyJhbGciOiJIUzI1NiJ9.#{Base64.urlsafe_encode(claims, padding: false)}.#{PROBE_KEY_TAIL}" }
      wix = token.call(%({"sub":"urn:app:1","obj":[[{"path":"\\/f\\/1b2c\\/d3-9.png","width":"<=1280"}]],"aud":["urn:service:image.operations"]}))
      rate(store, "/f/1b2c/d3-9.png/v1/fill/w_1280/a.jpg?token=#{wix}").should eq(Severity::Low)
      rate(store, "/f/1b2c/other.png?token=#{wix}").should eq(Severity::High)
      rate(store, "/f/1b2c/d3-9.png2?token=#{wix}").should eq(Severity::High)
      rate(store, "/?token=#{wix}").should eq(Severity::High)
      # A path every file has says nothing.
      rate(store, "/f/1b2c/d3-9.png?token=#{token.call(%({"path":"/f","sub":"user-1842-admin"}))}").should eq(Severity::High)
    end
  end

  it "rates a link that GitHub, Supabase, Mux, Akamai or Bunny signed for one file as a signature" do
    with_store do |store|
      token = ->(claims : String) { "eyJhbGciOiJIUzI1NiJ9.#{Base64.urlsafe_encode(claims, padding: false)}.#{PROBE_KEY_TAIL}" }
      github = token.call(%({"iss":"github.com","path":"/123/398-3e7e.png?X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Date=20261230"}))
      rate(store, "/123/398-3e7e.png?jwt=#{github}").should eq(Severity::Low)
      rate(store, "/123/399-3e7e.png?jwt=#{github}").should eq(Severity::High)
      supabase = token.call(%({"url":"avatars/u42/photo.png","iat":1735529700,"exp":1735533300}))
      rate(store, "/storage/v1/object/sign/avatars/u42/photo.png?token=#{supabase}").should eq(Severity::Low)
      rate(store, "/storage/v1/object/sign/avatars/u43/photo.png?token=#{supabase}").should eq(Severity::High)
      id = "a1B2c3D4e5F6g7H8i9J0k1L2"
      rate(store, "/#{id}.m3u8?token=#{token.call(%({"sub":"#{id}","aud":"v","exp":1735533300}))}").should eq(Severity::Low)
      # The session of the user the path names.
      rate(store, "/users/#{id}?token=#{token.call(%({"sub":"#{id}","aud":"web","exp":1735533300}))}").should eq(Severity::High)
      rate(store, "/v/a.m3u8?token=exp=1735533300~acl=/v/*~hmac=#{"0a1b" * 16}").should eq(Severity::Low)
      rate(store, "/v/playlist.m3u8?token=#{PROBE_KEY_TAIL}&expires=1735533300").should eq(Severity::Low)
      rate(store, "/reset?token=#{PROBE_KEY_TAIL}&expires=1735533300").should eq(Severity::High)
    end
  end

  it "passes over a coin's name and the place in a template that nobody filled in" do
    with_store do |store|
      {"USDT", "eth", "doge", "%7B%7Btoken%7D%7D", "{token}", "$%7BTOKEN%7D", "%3Ctoken%3E", "%25TOKEN%25", "[TOKEN]", "none", "NaN", "your_api_key", "YOUR-TOKEN-HERE"}.each do |value|
        {value, rate(store, "/v1/price?token=#{value}")}.should eq({value, nil})
      end
      {"482913", "USDT42", "yourtokenis1", "[1,2]", "{\"a\":1}x"}.each { |value| rate(store, "/v1/price?token=#{value}").should eq(Severity::High), value }
      rate(store, "/v1/price?password=winter").should eq(Severity::High)
      {"password=mypassword", "pwd=my_password", "api_key=mysecret", "token=secret", "token=XKQPZV"}.each do |pair|
        rate(store, "/login?#{pair}").should eq(Severity::High), pair
      end
      rate(store, "/login?api_key=MY_API_KEY").should be_nil
    end
  end

  it "rates the anti-CSRF token of a shop's cart or of a way out as Low" do
    with_store do |store|
      hex = "9f8e7d6c5b4a39281706f5e4d3c2b1a0"
      rate(store, "/cart?delete=1&id_product=3&token=#{hex}").should eq(Severity::Low)
      rate(store, "/user/logout?token=#{PROBE_KEY_TAIL}Zt4Rm9Q").should eq(Severity::Low)
      rate(store, "/api/v1/user/logout?token=#{PROBE_KEY_TAIL}").should eq(Severity::High)
      rate(store, "/index.php?controller=AdminOrders&token=#{hex}").should eq(Severity::High)
    end
  end

  it "passes over the key that a service's snippet puts in the page" do
    with_store do |store|
      rate(store, "/flags/?token=#{PROBE_KEY_TAIL}", host: "api-js.mixpanel.com").should be_nil
      rate(store, "/config?api_key=#{PROBE_KEY_TAIL}", host: "amplitude.com").should be_nil
      rate(store, "/spaces/x/entries?access_token=#{PROBE_KEY_TAIL}", host: "cdn.contentful.com").should be_nil
      rate(store, "/spaces/x/entries?access_token=#{PROBE_KEY_TAIL}", host: "preview.contentful.com").should eq(Severity::High)
      rate(store, "/flags/?token=#{PROBE_KEY_TAIL}", host: "notmixpanel.com").should eq(Severity::High)
      rate(store, "/v1/reveal?authorization=pk_9f8e7d6c5b4a39281706f5e4d3c2b1a0").should be_nil
    end
  end

  it "passes over the site a measuring service counts for" do
    with_store do |store|
      rate(store, "/v1/beacon/img.gif?token=#{PROBE_KEY_TAIL}&svisitor=&visitor=1&session=#{PROBE_KEY_TAIL}").should be_nil
      rate(store, "/dvtag/signals/ids/pub.json?ctx=1&cmp=DV1&url=x&token=#{PROBE_KEY_TAIL}", host: "pub.doubleverify.com").should be_nil
      rate(store, "/login?ctx=web&cmp=DV1&token=#{PROBE_KEY_TAIL}").should eq(Severity::High)
      rate(store, "/v1/beacon/img.gif?token=#{PROBE_KEY_TAIL}&visitor=1").should eq(Severity::High)
    end
  end

  it "reads more names of a link's token, and Stripe's secret of one payment" do
    with_store do |store|
      {"inviteToken", "verify_token", "confirm-token", "passwordToken", "wstoken", "bearer_token", "sessid"}.each do |name|
        {name, rate(store, "/x?#{name}=#{PROBE_KEY_TAIL}").nil?}.should eq({name, false})
      end
      rate(store, "/v1/payment_intents/x?client_secret=pi_3Abc123_secret_#{PROBE_KEY_TAIL[0, 24]}").should eq(Severity::Low)
      rate(store, "/oauth/x?client_secret=#{PROBE_KEY_TAIL}").should eq(Severity::High)
    end
  end

  it "does not take the visit a page reports to another site for a login" do
    with_store do |store|
      id = "3e7ecf1a-2beb-4c1d-9a0e-5f6b7c8d9e0f"
      sent = ->(target : String, site : String, dest : String, type : String?, body : String?) do
        probe_check(Gori::Probe::Passive::SecretInUrl.new,
          probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: target, content_type: type, body: body,
            req_headers: "Sec-Fetch-Site: #{site}\r\nSec-Fetch-Mode: cors\r\nSec-Fetch-Dest: #{dest}\r\n")).first?.try(&.severity)
      end
      pixel = "GIF89a" + "\u{1}" * 37
      sent.call("/pba.gif?org_id=1101&s_id=#{id}", "cross-site", "empty", "image/gif", pixel).should eq(Severity::Info)
      sent.call("/exd?tid=1&sid=#{id}", "cross-site", "empty", nil, nil).should eq(Severity::Info)
      sent.call("/WTS/event.jpeg?accesskey=#{id}", "cross-site", "image", "image/jpeg", nil).should eq(Severity::Low)
      # It opened something, or it stayed on the site that issued it.
      sent.call("/me?sid=#{id}", "cross-site", "empty", "application/json", %({"name":"kim"})).should eq(Severity::Medium)
      sent.call("/photo?sid=#{id}", "cross-site", "image", "image/jpeg", "x" * 4096).should eq(Severity::Medium)
      sent.call("/photo?accesskey=#{id}", "cross-site", "image", "image/jpeg", "x" * 4096).should eq(Severity::High)
      sent.call("/ping?sid=#{id}", "same-origin", "empty", nil, nil).should eq(Severity::Medium)
      # To a host of its own for that, which gets the cookies of the site along with it. An empty answer may be
      # that of a login.
      sent.call("/log.gif?sid=#{id}", "same-site", "empty", "image/gif", pixel).should eq(Severity::Info)
      sent.call("/log.gif?sid=#{id}", "same-site\r\nCookie: SESSION=1", "empty", "image/gif", pixel).should eq(Severity::Info)
      sent.call("/log?sid=#{id}", "same-site\r\nCookie: SESSION=1", "empty", nil, nil).should eq(Severity::Low)
      # What the tracker keeps in a cookie is still the number of a visit; on the site itself it is a login.
      sent.call("/log.gif?sid=#{id}", "cross-site\r\nCookie: s=#{id}", "empty", "image/gif", pixel).should eq(Severity::Info)
      sent.call("/log.gif?sid=#{id}", "same-origin\r\nCookie: s=#{id}", "empty", "image/gif", pixel).should eq(Severity::Medium)
      # In the address of a script or a frame that the page of another site has.
      sent.call("/ct?sid=#{id}", "cross-site", "script", "text/javascript", "a()").should eq(Severity::Info)
      sent.call("/q.js?token=#{id}", "cross-site", "script", "text/javascript", "a()").should eq(Severity::Low)
      sent.call("/q.js?access_token=#{id}", "cross-site", "script", "text/javascript", "a()").should eq(Severity::High)
      sent.call("/tile?apiKey=#{id}", "cross-site", "image", "image/png", "x" * 4096).should eq(Severity::Medium)
      sent.call("/tile?apiKey=#{id}", "same-origin", "image", "image/png", "x" * 4096).should eq(Severity::High)
      # A chat's, which comes beside the login itself.
      sent.call("/chat?session_id=#{id}", "cross-site\r\nAuthorization: Bearer x", "empty", "application/json", %({"messages":[]})).should eq(Severity::Low)
      sent.call("/chat?session_id=1735529700123", "cross-site", "empty", "application/json", %({"messages":[]})).should eq(Severity::Info)
    end
  end

  it "passes over a waiting line, a shelf, and the number of a visitor that services call a session" do
    with_store do |store|
      {
        {"/ts.wseq?opcode=5101&nfid=0&prefix=NetFunnel.gRtype=5101;&sid=service_1&aid=a_1", "nf.shop.test"},
        {"/pr?sid=mcr,96v,az2", "shop.test"}, {"/ads?sessionId=GA1.1.1093841221.1798609351", "shop.test"},
        {"/embed/Tweet.html?sessionId=0a1b2c3d4e5f60718293a4b5c6d7e8f901234567", "platform.twitter.com"},
        {"/uct?v=1&sid=Zx9_1a2bC&t=1", "uct.eu.usercentrics.eu"},
      }.each { |(target, host)| {target, rate(store, target, host)}.should eq({target, nil}) }
      {
        {"/pr?sid=0a1b2c3d4e5f6071", "shop.test"}, {"/pr?sid=a8Gk,2Lq0-x91MmZp0aQ", "shop.test"}, {"/uct?v=1&sid=Zx9_1a2bC&t=1", "shop.test"},
        {"/ads?sessionId=GA1.1.1093841221", "shop.test"},
      }.each { |(target, host)| {target, rate(store, target, host)}.should eq({target, Severity::Medium}) }
    end
  end

  it "rates the token of a file that every cache may keep as Low" do
    with_store do |store|
      sent = ->(target : String, headers : String) do
        probe_check(Gori::Probe::Passive::SecretInUrl.new,
          probe_capture_flow(store, "HTTP/1.1 200 OK\r\n#{headers}\r\n", target: target, content_type: "video/mp4", body: "x")).first?.try(&.severity)
      end
      token = "token=7b748219-29d3-4685-b573-ff5a1b2c3d4e"
      sent.call("/m/a.mp4?#{token}", "Cache-Control: public, max-age=31536000\r\n").should eq(Severity::Low)
      sent.call("/m/a.mp4?#{token}", "Cache-Control: private, max-age=60\r\n").should eq(Severity::High)
      ["public, max-age=0", "public", "public, no-cache", "no-store, public, max-age=60", "private, public, max-age=60"]
        .each { |value| sent.call("/m/a.mp4?#{token}", "Cache-Control: #{value}\r\n").should eq(Severity::High), value }
      Time.measure { sent.call("/m/a.png?" + "#{token}&" * 5_000, "Cache-Control: public, max-age=31536000\r\n") }.should be < 300.milliseconds
      sent.call("/reports/q3.pdf?#{token}", "Cache-Control: public, max-age=31536000\r\n").should eq(Severity::High)
      sent.call("/m/a.mp4?access_#{token}", "Cache-Control: public, max-age=31536000\r\n").should eq(Severity::High)
      sent.call("/api/me?#{token}", "Cache-Control: public, max-age=31536000\r\n").should eq(Severity::High)
    end
  end

  it "passes over the proof of work of Fastly's bot check" do
    with_store do |store|
      rate(store, "/_fs-ch-1T1wmsGaOgGaSxcX/pat?token=#{PROBE_KEY_TAIL}").should be_nil
      rate(store, "/fs-ch/pat?token=#{PROBE_KEY_TAIL}").should eq(Severity::High)
    end
  end

  it "passes over the signature on a report, and keeps the one on a download" do
    with_store do |store|
      found = ->(site : String, body : String) do
        probe_check(Gori::Probe::Passive::SecretInUrl.new,
          probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/pcs/view?xai=AKAO&sig=Cg0ArKJSzKq7ZtW1xYv3", content_type: "image/gif", body: body,
            req_headers: "Sec-Fetch-Site: #{site}\r\nSec-Fetch-Dest: image\r\n")).map(&.severity)
      end
      found.call("cross-site", "GIF89a" + "\u{1}" * 37).should be_empty
      found.call("cross-site", "x" * 4096).should eq([Severity::Low])
    end
  end

  it "rates a token that opens one picture, one film or nothing of a person Low" do
    with_store do |store|
      hex = "9f8d72c1a4b35e6f7081a2b3c4d5e6f7"
      jwt = ->(claims : String) { "#{Base64.urlsafe_encode(%({"alg":"HS256"}), padding: false)}.#{Base64.urlsafe_encode(claims, padding: false)}.c2lnbmF0dXJl" }
      found = ->(target : String, type : String) do
        probe_check(Gori::Probe::Passive::SecretInUrl.new,
          probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: target, content_type: type, body: "x" * 4096)).first?.try(&.severity)
      end
      found.call("/image?src=https%3A%2F%2Fcdn.acme.test%2Fa.png&width=640&token=#{hex}", "image/png").should eq(Severity::Low)
      found.call("/avatar/42?token=#{hex}", "image/png").should eq(Severity::High)
      found.call("/report?url=https%3A%2F%2Facme.test%2F&token=#{hex}", "text/html").should eq(Severity::High)
      found.call("/mail?tk=#{jwt.call(%({"t":81432,"iat":1798609351,"exp":1798619351}))}", "text/html").should eq(Severity::Low)
      found.call("/r?tid=#{jwt.call(%({"t":81432}))}", "text/html").should eq(Severity::Low)
      [%({"id":5,"exp":1798619351}), %({"idx":5,"exp":1798619351}), %({"t":"alice"}), %({"exp":1798619351,"jti":"k7Qx2Rv9"})].each do |claims|
        {claims, found.call("/mail?tk=#{jwt.call(claims)}", "text/html")}.should eq({claims, Severity::High})
      end
    end
  end

  it "keeps the rating of a token that opens more than a public picture" do
    with_store do |store|
      hex = "3f9a1c7e5b2d8f604a6c9e1b7d3f5a8c0e2b4d6f"
      rate = ->(target : String, type : String, cache : String) {
        probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\nContent-Type: #{type}\r\nCache-Control: #{cache}\r\n\r\n", content_type: type, body: "x" * 2000, target: target,
          req_headers: "Sec-Fetch-Dest: image\r\nSec-Fetch-Site: same-origin\r\n").select(&.code.==("secret_in_url")).map(&.severity.label)
      }
      rate.call("/image?src=%2Fa.png&token=#{hex}", "image/png", "public, max-age=60").should eq(["low"])
      rate.call("/file?url=%2Fpassports%2F8812.jpg&token=#{hex}", "image/jpeg", "private, no-store").should eq(["high"])
      rate.call("/file?url=%2Fa.jpg&token=#{hex}", "application/json", "max-age=60").should eq(["high"])
      rate.call("/export/customers.zip?token=#{hex}&sig=#{hex}", "application/zip", "max-age=60").should eq(["high"])
    end
  end

  it "reports the signature of what an empty answer took" do
    with_store do |store|
      found = ->(method : String, target : String) {
        probe_analyze(store, resp_head: "HTTP/1.1 201 Created\r\n\r\n", status: 201, method: method, target: target,
          req_headers: "Sec-Fetch-Site: cross-site\r\n").any?(&.code.==("secret_in_url"))
      }
      found.call("PUT", "/docs/a.pdf?sv=2024-05-04&sr=b&sp=cw&sig=k3j9x7q2m5v8b1n4").should be_true
      found.call("POST", "/invoke?sp=%2Frun&sv=1.0&sig=k3j9x7q2m5v8b1n4").should be_true
      found.call("GET", "/pagead/adview?ai=x&sig=k3j9x7q2m5v8b1n4").should be_false
      found.call("GET", "/a.png?Expires=1&Key-Pair-Id=K1&Signature=k3j9x7q2m5v8b1n4").should be_true
    end
  end

  it "reads a token of nothing but times in one go" do
    payload = "{#{"\"t\":1#{" " * 200}" * 5}\"x\"}"
    token = [%({"alg":"HS256"}), payload].join('.') { |part| Base64.urlsafe_encode(part, padding: false) } + ".k7Qx2Rv9TzLm4Wp8k7Qx2Rv9"
    with_store do |store|
      probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\n\r\n", target: "/a?access_token=#{token}", body: "x").map(&.code).should contain("secret_in_url")
    end
  end

  it "passes over a word about a credential, and what only shares its name" do
    with_store do |store|
      {
        "/login?token=expired", "/login?password=changed", "/login?session=session_expired", "/x?token=token_has_expired", "/x?session=timed_out",
        "/results?session=2025-2026", "/agenda?session=opening-keynote", "/courses?session=FA26",
        "/trade?token=ETHUSDT", "/tokens?token=color.primary", "/nft?token=42", "/files?pwd=%2Fhome%2Fuser",
        # The visit a search for an address is billed as.
        "/api/places/autocomplete?input=1600%20Amph&sessiontoken=a4c56248-f8e0-45c1-a212-f22fe23d6fd5",
      }.each { |target| {target, rate(store, target)}.should eq({target, nil}) }
      rate(store, "/suggest?token=lapt").should eq(Severity::Low)
      {
        "/login?username=ann&password=invalid", "/login?pwd=/home/ann&user=ann", "/x?password=Success1", "/x?token=483920", "/x?token=ABCDEFGHJKLM",
        "/api/me?sessiontoken=a4c56248-f8e0-45c1-a212-f22fe23d6fd5",
      }.each { |target| {target, rate(store, target)}.should eq({target, Severity::High}) }
      rate(store, "/x?session=a1b2-c3d4-e5f6").should eq(Severity::Medium)
    end
  end

  it "reads the secret of an authenticator that a page has drawn as a QR code" do
    with_store do |store|
      secret = "JBSWY3DP" + "EHPK3PXP" * 2
      rate(store, "/qr?size=200x200&data=otpauth%3A%2F%2Ftotp%2FAcme%3Aann%3Fsecret%3D#{secret}%26issuer%3DAcme").should eq(Severity::Medium)
    end
  end

  it "rates the token an application puts behind its own links Low, next to a session" do
    with_store do |store|
      token = "a4c56248f8e095c10212f22fe23d6fd5"
      click = "Sec-Fetch-Site: same-origin\r\nSec-Fetch-Mode: navigate\r\nSec-Fetch-Dest: document\r\n"
      session = "Cookie: DOLSESSID_1=MGiV2EEsPuOU5HeHiGFGPo2ReU\r\n"
      found = ->(target : String, headers : String) do
        probe_check(Gori::Probe::Passive::SecretInUrl.new, probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: target, req_headers: headers))
          .first?.try(&.severity)
      end
      {"/admin/index.php?controller=AdminProducts&token=#{token}", "/card.php?socid=1&action=delete&token=#{token}"}
        .each { |target| {target, found.call(target, click + session)}.should eq({target, Severity::Low}) }
      # What another program fetches by its address alone.
      {"/export.php?id=77&token=#{token}", "/calendar.ics?id=77&token=#{token}"}.each { |target| found.call(target, click + session).should eq(Severity::High) }
      # The token is all there is, or the link came by mail, or it is the session itself.
      found.call("/card.php?socid=1&token=#{token}", click).should eq(Severity::High)
      found.call("/card.php?socid=1&token=#{token}", session).should eq(Severity::High)
      found.call("/reset?id=12&token=#{token}", click + session).should eq(Severity::High)
      found.call("/card.php?id=1&token=#{token}", "#{click}Cookie: PHPSESSID=#{token}\r\n").should eq(Severity::High)
    end
  end

  it "rates the token of a measuring service's picture Low" do
    with_store do |store|
      pixel = "Sec-Fetch-Site: cross-site\r\nSec-Fetch-Mode: no-cors\r\nSec-Fetch-Dest: image\r\n"
      found = ->(target : String, type : String) do
        probe_check(Gori::Probe::Passive::SecretInUrl.new, probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: #{type}\r\n\r\n",
          target: target, req_headers: pixel, content_type: type, body: "GIF89a")).first?.try(&.severity)
      end
      found.call("/usage.gif?token=a4c56248f8e095c10212f22fe23d6fd5&application=web", "image/gif").should eq(Severity::Low)
    end
  end

  it "keeps a session's token beside a search, and what the session's cookie holds" do
    with_store do |store|
      uuid = "a4c56248-f8e0-45c1-a212-f22fe23d6fd5"
      {"/api/search?q=shoes&session_token=#{uuid}", "/api/orders?query=open&sessionToken=#{uuid}"}.each { |target| {target, rate(store, target)}.should eq({target, Severity::High}) }
      {"/api/places?q=1600%20Amph&session_token=#{uuid}", "/geocode?query=main&sessiontoken=#{uuid}"}.each { |target| {target, rate(store, target)}.should eq({target, nil}) }
      rate(store, "/search/searchbox/v1/suggest?q=1600&session_token=#{uuid}", "api.mapbox.com").should be_nil
      rate(store, "/api/searchAddress?q=1600&session_token=#{uuid}").should be_nil
      rate(store, "/orders?q=shoes&session_token=#{uuid}", "marketplace.example.com").should eq(Severity::High)
      rate(store, "/api/replace?q=a&session_token=#{uuid}").should eq(Severity::High)
      held = ->(target : String, cookie : String) { probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\n\r\n", target: target, req_headers: "Cookie: #{cookie}\r\n").find(&.code.==("secret_in_url")).try(&.severity) }
      held.call("/x?session=kfqa-wzpt-mbnx", "session=kfqa-wzpt-mbnx").should eq(Severity::Medium)
      held.call("/x?session=kfqa-wzpt-mbnx", "theme=kfqa-wzpt-mbnx").should be_nil
      held.call("/x?session=undefined", "session=undefined").should be_nil
      held.call("/app?session=dashboard", "login_redirect=/dashboard").should be_nil
      held.call("/g/collect?v=2&tid=G-AB12CD34EF&sid=1798609351", "user_session=1798609351").should be_nil
    end
  end

  it "tells a password from a word that ends like one, a step or a hash of a ledger" do
    with_store do |store|
      {"/x?tipsw=300", "/x?dispsw=12", "/x?ps=1&psw=640", "/tx?tokenHash=0x#{"ab" * 32}", "/files?pwd=/home", "/files?pwd=/srv/www/a.B"}
        .each { |target| {target, rate(store, target)}.should eq({target, nil}) }
      {"/x?psw=Xk29sdfj", "/x?user_psw=Xk29sdfj", "/x?txtPsw=Xk29sdfj", "/x?j_psw=Xk29sdfj", "/x?psw-repeat=Xk29sdfj", "/x?pwd=/aB3dE5fG"}.each { |target| {target, rate(store, target)}.should eq({target, Severity::High}) }
      rate(store, "/confirm?token_hash=#{"ab" * 28}").should eq(Severity::Medium)
    end
  end

  it "is through a thousand sessions in one address at once" do
    with_store do |store|
      long = "/#{"plac" * 20_000}?q=1&" + "sessiontoken=3f8a1c2e-7b4d-4e9a-9c1f-5d6e7f8a9b0c&" * 1_500
      Time.measure { rate(store, long) }.should be < 400.milliseconds
      target = "/x?" + (1..4_000).join('&') { |i| "sid=opening-keynote-#{i.to_s(2).tr("01", "ab")}" }
      cookie = (1..4_000).join("; ") { |i| "c#{i}=v#{i}" }
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: target, req_headers: "Cookie: #{cookie}\r\n")
      Time.measure { probe_check(Gori::Probe::Passive::SecretInUrl.new, detail) }.should be < 400.milliseconds
    end
  end

  it "rates the signature of one picture or recording Low, whatever its parameter is called" do
    with_store do |store|
      key = "Zk8Qv2Lr0PqWs7YtB4nXc1Jd"
      {"/p/1/cover.jpg?token-hash=#{key}&token-time=1799884800"             => Severity::Low,
       "/v/a.webp?refresh_token=#{key}&x-expires=1799884800&x-signature=a1" => Severity::Low,
       "/live/seg-7.cmfv?session=#{key}&Policy=eyJTdGF0&Signature=Qx7"      => Severity::Low,
       # No picture, nothing that signs it, or a paper of somebody's.
       "/account?refresh_token=#{key}&x-expires=1799884800"  => Severity::High,
       "/v/a.webp?refresh_token=#{key}"                      => Severity::High,
       "/bill.pdf?refresh_token=#{key}&x-expires=1799884800" => Severity::High,
       # The name of a talk.
       "/v/a.mp4?session=keynote&x-expires=1799884800&x-signature=a1" => nil,
      }.each { |target, severity| {target, rate(store, target)}.should eq({target, severity}) }
      # A login that the browser holds in a cookie as well.
      held = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/v/a.webp?refresh_token=#{key}&x-expires=1799884800", req_headers: "Cookie: refresh_token=#{key}\r\n")
      probe_check(Gori::Probe::Passive::SecretInUrl.new, held).map(&.severity).should eq([Severity::High])
    end
  end
end
