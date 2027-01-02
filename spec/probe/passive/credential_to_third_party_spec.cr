require "../../spec_helper"
require "../../support/probe_harness"
require "base64"
require "compress/gzip"

private RESET = "9f8a7c6d5e4b3a291807f6e5"

private def sent(store, *, host = "api.mixpanel.test", body : (String | Bytes)? = nil, headers = "", origin = "https://app.acme.test", target = "/track") : Array(String?)
  text = body.is_a?(Bytes) ? String.new(body) : body
  detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", host: host, content_type: nil, target: target, method: "POST", req_body: text,
    req_headers: "User-Agent: Mozilla/5.0\r\n#{origin.empty? ? "" : "Origin: #{origin}\r\n"}#{headers}")
  probe_check(Gori::Probe::Passive::CredentialToThirdParty.new, detail).map do |d|
    d.severity.should eq(Gori::Store::Severity::Medium)
    d.evidence
  end
end

private def jwt(claims : String) : String
  part = ->(text : String) { Base64.urlsafe_encode(text, padding: false) }
  "#{part.call(%({"alg":"RS256","typ":"JWT"}))}.#{part.call(claims)}.#{part.call("s" * 48)}"
end

describe Gori::Probe::Passive::CredentialToThirdParty do
  it "leaves an address to come back to alone, and still reads the page's own beside it" do
    back = "https://app.acme.test/checkout/done?token=#{RESET}"
    with_store do |store|
      {"return_url", "success_url", "callback", "redirectUrl", "merchantReturnUrl", "RelayState", "next"}.each do |name|
        sent(store, host: "pay.test", body: "amount=10&#{name}=#{URI.encode_www_form(back)}").should be_empty, name
        sent(store, host: "pay.test", body: {"amount" => 10, name => back}.to_json).should be_empty, name
        sent(store, host: "pay.test", body: {data: {name => back}.to_json}.to_json).should be_empty, name
        sent(store, host: "pay.test", body: %({"#{name}": "#{URI.encode_www_form(back)}"})).should be_empty, name
        sent(store, body: {name => back, "page" => back}.to_json).size.should eq(1), name
      end
      {"url", "errorUrl", "feedback_url", "href", "page_location"}.each do |name|
        sent(store, body: {name => back}.to_json).size.should eq(1), name
        sent(store, body: "#{name}=#{URI.encode_www_form(back)}").size.should eq(1), name
      end
    end
  end

  it "finds the page behind a long list of other sites' addresses" do
    page = "https://app.acme.test/reset?token=#{RESET}"
    with_store do |store|
      {63, 64, 500}.each do |n|
        others = (0...n).map { |i| "https://cdn.other.test/a#{i}.js" }
        sent(store, body: {resources: others, view: {url: page}}.to_json).size.should eq(1), n.to_s
        sent(store, body: {resources: ["https://app.acme.test/app.js"] * n, view: {url: page}}.to_json).size.should eq(1), n.to_s
      end
    end
  end

  it "leaves a token that belongs to a person, and one a service asks for, alone" do
    with_store do |store|
      {"lin_api_" + "aB3d" * 10, "sbp_" + "ab12" * 10, "dop_v1_" + "ab12" * 16}.each do |key|
        sent(store, host: "api.vendor.test", headers: "Authorization: Bearer #{key}\r\n").should be_empty, key[0, 7]
      end
      sent(store, host: "app.pendo.io", body: {jwt: jwt(%({"iss":"https://acme.test","sub":"7"}))}.to_json).should be_empty
      basic = Base64.strict_encode("sk_live_#{PROBE_KEY_TAIL}:")
      {"Basic", "basic", "BASIC"}.each do |scheme|
        sent(store, host: "api.stripe.com", headers: "Authorization: #{scheme} #{basic}\r\n").size.should eq(1), scheme
      end
    end
  end

  it "reads a token behind a nested address, and one of digits" do
    with_store do |store|
      nested = "https%3A%2F%2Fapp.acme.test%2Fprojects%3Fq%3Dmy%20team"
      sent(store, body: %({"url":"https://app.acme.test/invite?redirect=#{nested}&invite_token=#{RESET}"})).size.should eq(1)
      sent(store, body: %({"url":"https://app.acme.test/reset-password/483920-118273-998877"})).size.should eq(1)
    end
  end

  it "reads an address that JSON holds percent-encoded, and Base64 with a bare plus" do
    with_store do |store|
      sent(store, body: %({"dl":"https%3A%2F%2Fapp.acme.test%2Freset%3Ftoken%3D#{RESET}","n":"100%"})).size.should eq(1)
      # `>>>` and `???` make a `+` and a `/`.
      packed = Base64.strict_encode(%({"a":">>>>>>???","url":"https://app.acme.test/reset?token=#{RESET}"}))
      packed.should contain('+')
      sent(store, body: "data=#{packed}").size.should eq(1)
    end
  end

  it "does not take an article, a short number or a payment page's session for a credential" do
    with_store do |store|
      {"https://app.acme.test/verify-email/why-did-i-get-this-email", "https://app.acme.test/?sid=abc123"}.each do |url|
        sent(store, body: {url: url}.to_json).should be_empty, url
      end
    end
  end

  it "keeps the fields of a form apart" do
    with_store do |store|
      page = URI.encode_www_form("https://app.acme.test/?lang=en")
      sent(store, body: "returnUrl=#{page}&username=ann&password=hunter22").should be_empty
      {"token", "sid", "session_id", "api_key"}.each { |name| sent(store, body: "url=#{page}&#{name}=#{RESET}").should be_empty, name }
      sent(store, body: "dl=#{URI.encode_www_form("https://app.acme.test/reset-password/#{RESET}")}&en=view").should eq(["token of /reset-password/ in a URL of app.acme.test"])
    end
  end

  it "reads the address of a hash router, a trailing slash, a code, and nested JSON" do
    with_store do |store|
      {"https://app.acme.test/#/reset?token=#{RESET}" => "token (parameter)", "https://app.acme.test/#/reset-password/#{RESET}" => "token of /reset-password/",
       "https://app.acme.test/reset-password/#{RESET}/" => "token of /reset-password/", "https://app.acme.test/reset-password?code=#{RESET}" => "code of /reset-password/",
       "https://app.acme.test/cb#access_token=#{RESET}" => "access_token (parameter)"}.each do |url, label|
        sent(store, body: {url: url}.to_json).should eq(["#{label} in a URL of app.acme.test"]), url
      end
      page = {url: "https://app.acme.test/reset?token=#{RESET}"}.to_json
      sent(store, body: {batch: page.gsub("/", "\\/")}.to_json).size.should eq(1)
      sent(store, body: page.gsub("/", "\\u002F")).size.should eq(1)
      sent(store, body: "ip=1&data=#{URI.encode_www_form(Base64.strict_encode(page))}").size.should eq(1)
    end
  end

  it "takes a page address that is no text" do
    with_store do |store|
      sent(store, origin: "", headers: "Referer: https://app.acme.test/\xFF\r\n", body: "x" * 40).should be_empty
      sent(store, origin: "https://\xFFapp.acme.test", body: "x" * 40).should be_empty
    end
  end

  it "flags a page address with a token in the body of a report" do
    page = "https://app.acme.test/reset?token=#{RESET}&x=1"
    found = ["token (parameter) in a URL of app.acme.test"]
    json = {event: "$pageview", properties: {"$current_url": page}}.to_json
    zipped = IO::Memory.new
    Compress::Gzip::Writer.open(zipped, &.print(json))
    with_store do |store|
      sent(store, body: json).should eq(found)
      sent(store, body: json.gsub("/", "\\/")).should eq(found)
      sent(store, body: "v=2&dl=#{URI.encode_www_form(page)}&en=view").should eq(found)
      sent(store, body: "data=#{URI.encode_www_form(Base64.strict_encode(json))}").should eq(found)
      sent(store, body: zipped.to_slice).should eq(found)
      sent(store, body: json.sub("app.acme.test", "www.acme.test")).should eq(found)
      sent(store, body: %({"url":"https://app.acme.test/reset-password/#{RESET}"})).should eq(["token of /reset-password/ in a URL of app.acme.test"])
    end
  end

  it "leaves other addresses and requests to the site itself alone" do
    with_store do |store|
      page = %({"url":"https://app.acme.test/reset?token=#{RESET}"})
      sent(store, host: "api.acme.test", body: page).should be_empty
      sent(store, origin: "", body: page).should be_empty
      sent(store, headers: "Sec-Fetch-Site: same-site\r\n", body: page).should be_empty
      {"https://app.acme.test/?page=2&utm_source=x", "https://app.acme.test/reset?token=", "https://other.test/reset?token=#{RESET}",
       "https://app.acme.test/articles/how-to-write-a-good-spec-2026", "https://app.acme.test/cb?code=abc&state=def", "https://app.acme.test/flags?sessionId=824174986&appName=ui",
       "https://t.acme.test/rest/v1/delivery?client=acme&sessionId=e6c38db48a834cc6b233d481e32f9df1&version=2.11"}.each do |url|
        sent(store, body: {url: url}.to_json).should be_empty, url
      end
    end
  end

  it "does not read the next field of a form as part of the address" do
    with_store do |store|
      sent(store, body: "dl=#{URI.encode_www_form("https://app.acme.test/?a=1")}&token=#{RESET}&en=view").should be_empty
    end
  end

  it "flags the site's own JWT at a service that has no use for it" do
    own = jwt(%({"iss":"https://auth.acme.test/","sub":"7"}))
    with_store do |store|
      sent(store, host: "o1.ingest.sentry.io", headers: "Authorization: Bearer #{own}\r\n").should eq(["JWT of app.acme.test in Authorization"])
      sent(store, host: "o1.ingest.sentry.io", body: %({"request":{"headers":{"Authorization":"Bearer #{own}"}}})).should eq(["JWT of app.acme.test in the body"])
      sent(store, host: "api.segment.io", body: %({"t":"#{jwt(%({"iss":"x","aud":["api","acme.test"]}))}"})).size.should eq(1)
      sent(store, host: "acme-api.example", headers: "Authorization: Bearer #{own}\r\n").should be_empty
      sent(store, host: "notsentry.io", headers: "Authorization: Bearer #{own}\r\n").should be_empty
      # One of a user that names no issuer, as most applications sign their own.
      user = jwt(%({"userId":7,"email":"ann@acme.test","iat":1767090000}))
      sent(store, host: "api.segment.io", headers: "Authorization: Bearer #{user}\r\n").should eq(["JWT of app.acme.test in Authorization"])
      sent(store, host: "api.segment.io", body: %({"t":"#{user}"})).should be_empty
      sent(store, host: "api.segment.io", headers: "Authorization: Bearer #{jwt(%({"sub":"7","scope":"track"}))}\r\n").should be_empty
      sent(store, host: "api.segment.io", headers: "Authorization: Bearer #{jwt(%({"workspace":"7"}))}\r\n").should be_empty
      sent(store, host: "sentry.io", headers: "Authorization: Bearer #{jwt(%({"iss":"https://sentry.io","sub":"7"}))}\r\n").should be_empty
    end
  end

  it "flags a provider's secret key that a page sends" do
    stripe = "sk_live_" + PROBE_KEY_TAIL
    with_store do |store|
      sent(store, host: "api.stripe.com", headers: "Authorization: Bearer #{stripe}\r\n").should eq(["Stripe secret key in Authorization"])
      sent(store, host: "api.stripe.com", headers: "Authorization: Basic #{Base64.strict_encode("#{stripe}:")}\r\n").should eq(["Stripe secret key in Authorization"])
      sent(store, host: "api.stripe.com", origin: "", headers: "Authorization: Bearer #{stripe}\r\n").should be_empty
      sent(store, host: "api.stripe.com", headers: "Authorization: Bearer pk_live_#{PROBE_KEY_TAIL}\r\n").should be_empty
      sent(store, host: "api.github.com", headers: "Authorization: Bearer gho_#{"a1B2" * 9}\r\n").should be_empty
    end
  end

  it "stays quick on a body made of addresses" do
    with_store do |store|
      started = Time.instant
      {"https://", "https://app.acme.test/?a=", "https://app.acme.test/a/", "eyJ.", "eyJhbGciOiJub25lIn0."}.each { |piece| sent(store, host: "sentry.io", body: piece * (64_000 // piece.size)) }
      (Time.instant - started).should be < 2.seconds
    end
  end
end

describe Gori::Probe::Passive::Site do
  it "tells a site from another" do
    of = ->(host : String) { Gori::Probe::Passive::Site.of(host) }
    of.call("a.b.acme.com").should eq("acme.com")
    of.call("www.acme.co.kr").should eq("acme.co.kr")
    of.call("acme.kr").should eq("acme.kr")
    of.call("api.ing.nl").should eq("ing.nl")
    of.call("app.x.ai").should eq("x.ai")
    of.call("one.vercel.app").should eq("one.vercel.app")
    of.call("127.0.0.1").should eq("127.0.0.1")
    {"web.de", "in.gr", "ad.nl", "id.me"}.each { |site| of.call("img.#{site}").should eq(site) }
    {"acme.pe.kr", "acme.me.uk", "acme.web.id", "acme.id.au"}.each { |site| of.call("img.#{site}").should eq(site) }
    Gori::Probe::Passive::Site.host("https://u:p@acme.com:8443/x?y").should eq("acme.com")
    Gori::Probe::Passive::Site.host("null").should be_nil
  end
end
