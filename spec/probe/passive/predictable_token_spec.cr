require "../../spec_helper"
require "../../support/probe_harness"
require "base64"
require "digest/md5"
require "digest/sha1"
require "digest/sha256"

private HIGH   = Gori::Store::Severity::High
private MEDIUM = Gori::Store::Severity::Medium

# Made on 2026-09-23.
private V1   = "4c1f2a80-b6f1-11f1-9a3b-0242ac120002"
private V4   = "4c1f2a80-b6f1-41f1-9a3b-0242ac120002"
private TIME = "UUID v1 (time-based)"
private MAIL = "ann@acme.test"

private def found(store, target = "/", *, method = "GET", body : String? = nil, ct = "text/html", headers = "",
                  req : String? = nil, req_type = "application/json", status = 200) : Array({Gori::Store::Severity, String?})
  detail = probe_capture_flow(store, "HTTP/1.1 #{status} OK\r\nDate: Mon, 28 Dec 2026 10:00:00 GMT\r\nContent-Type: #{ct}\r\n#{headers}\r\n",
    status: status, content_type: ct, body: body, target: target, method: method, req_body: req,
    req_headers: req ? "Content-Type: #{req_type}\r\nContent-Length: #{req.bytesize}\r\n" : "")
  probe_check(Gori::Probe::Passive::PredictableToken.new, detail).map { |d| {d.severity, d.evidence} }
end

describe Gori::Probe::Passive::PredictableToken do
  it "flags a time-based UUID in an account link that was followed" do
    with_store do |store|
      found(store, "/reset-password?token=#{V1}").should eq([{MEDIUM, "token: #{TIME}"}])
      found(store, "/auth/password/reset/#{V1}").should eq([{MEDIUM, "/password/reset/: #{TIME}"}])
      found(store, "/invite/#{V1.upcase}?lang=en").should eq([{MEDIUM, "/invite/: #{TIME}"}])
      found(store, "/api/v1/accept-invitation?t=#{V1}").should eq([{MEDIUM, "t: #{TIME}"}])
      found(store, "/verifyEmail/#{V1}").should eq([{MEDIUM, "/verifyEmail/: #{TIME}"}])
      found(store, "/welcome?invitation_code=#{V1}&x=1").should eq([{MEDIUM, "invitation_code: #{TIME}"}])
      {"/invite/accept/", "/invitations/accept/", "/reset/password/", "/verify/email/", "/auth/email/verify/", "/auth/reset-password/42/",
       "/reset-password/#{V4}/", "/reset-password/64f0c0ffee/", "/magic-link/", "/api/account/recover/"}.each { |path| found(store, "#{path}#{V1}").size.should eq(1), path }
      {"/change-password?token=", "/user/changePassword?token=", "/password/new?token=", "/registrationConfirm?token=", "/users/confirm?token=",
       "/activate?activation_code=", "/auth/verify?code=", "/users/password/edit?reset_password_token=", "/x?user%5Breset_password_token%5D=",
       "/x?resetpasswordtoken=", "/register/confirm?token=", "/sign-up/confirm?token=", "/signin/verify?token=", "/x?user_reset_token=",
       "/x?userInvitationToken=", "/x?team_invite_token=", "/reset-password?redirect=https://acme.test/login&token=", "/x?user[confirmation_token]="}.each { |target| found(store, "#{target}#{V1}").size.should eq(1), target }
      found(store, "/users/verify_email?user=7&key=#{V1}").should eq([{MEDIUM, "key: #{TIME}"}])
    end
  end

  it "flags one in a request body, a redirect, a link of a page and a JSON answer" do
    with_store do |store|
      found(store, "/api/password/reset", method: "POST", req: %({"token":"#{V1}","password":"x"})).should eq([{MEDIUM, "token: #{TIME}"}])
      found(store, "/api/x", method: "POST", req: "a=1&reset_token=#{V1}", req_type: "application/x-www-form-urlencoded")
        .should eq([{MEDIUM, "reset_token: #{TIME}"}])
      found(store, "/start", status: 302, headers: "Location: https://acme.test/verify?code=#{V1}\r\n").should eq([{MEDIUM, "code: #{TIME}"}])
      found(store, "/team", body: %(<a href="https://acme.test/invite/#{V1}">Join</a>)).should eq([{MEDIUM, "/invite/: #{TIME}"}])
      found(store, "/api/team", ct: "application/json", body: %({"id":"#{V1}","inviteToken" : "#{V1}"})).should eq([{MEDIUM, "inviteToken: #{TIME}"}])
      found(store, "/api/team", ct: "application/json", body: %({"url":"https:\\/\\/acme.test\\/reset?token=#{V1}"})).should eq([{MEDIUM, "token: #{TIME}"}])
      found(store, "/api/team", ct: "application/json", body: %({"url":"https:\\/\\/acme.test\\/invite\\/#{V1}"})).should eq([{MEDIUM, "/invite/: #{TIME}"}])
      found(store, "/api/forgot-password", method: "POST", ct: "application/json", body: %({"token":"#{V1}"})).should eq([{MEDIUM, "token: #{TIME}"}])
    end
  end

  it "leaves a random UUID, an old one and a longer id" do
    with_store do |store|
      {V4, "6ba7b810-9dad-11d1-80b4-00c04fd430c8", "4c1f2a80-b6f1-1fff-9a3b-0242ac120002", "#{V1}-7", "#{V1}a", "a#{V1}"}.each do |id|
        found(store, "/reset-password?token=#{id}").should be_empty, id
      end
    end
  end

  it "flags a time-based UUID without its dashes, made in the last year" do
    with_store do |store|
      recent, old = "6fa459eaee8a11f1b9620242ac120002", "6fa459eaee8a11eeb9620242ac120002"
      found(store, "/reset-password?token=#{recent}").should eq([{Gori::Store::Severity::Medium, "token: UUID v1 (time-based)"}])
      found(store, "/reset-password/#{recent}").map(&.[1]).should eq(["/reset-password/: UUID v1 (time-based)"])
      {"/reset-password?token=#{old}", "/reset-password?token=6fa459eaee8a41f1b9620242ac120002", "/reset-password?token=6fa459eaee8a11f1c9620242ac120002",
       "/track?token=#{recent}", "/files/#{recent}"}.each { |target| {target, found(store, target)}.should eq({target, [] of {Gori::Store::Severity, String?}}) }
    end
  end

  it "leaves an id, a visitor's token and a token of something else" do
    with_store do |store|
      {"/users/#{V1}", "/invitations/#{V1}", "/reset-password?uid=#{V1}", "/collect?token=#{V1}",
       "/verify?csrf_token=#{V1}", "/verify?client_key=#{V1}", "/reset-password?next=/x&visitor=#{V1}", "/resettlement/#{V1}", "/preset/#{V1}", "/verifier/#{V1}",
       "/t?reset_id=#{V1}", "/verify/start?session=#{V1}", "/unsubscribe/#{V1}",
       "/order/confirmation/#{V1}", "/checkout/confirm/#{V1}", "/api/payment/verify/#{V1}", "/api/users/activate/#{V1}", "/admin/campaign/activate/#{V1}",
       "/api/documents/recover/#{V1}", "/cart/reset/#{V1}", "/change-password/history/#{V1}", "/api/email-campaign/activate/#{V1}", "/api/email-domain/verify/#{V1}", "/api/bank-account/verify/#{V1}",
       "/api/password-policy/update/#{V1}", "/new-password-policy/#{V1}", "/email-verification-logs/#{V1}", "/api/order-confirmation-email/#{V1}",
       "/registration/confirmation/#{V1}", "/api/invite/#{V1}", "/api/users/reset-password/#{V1}", "/admin/users/change-password/#{V1}",
       "/api/activate?key=#{V1}", "/certificates/verify/#{V1}", "/api/invitation/#{V1}", "/api/calendar/event-invite/#{V1}",
       "/magic-wand/#{V1}", "/reset/#{V1}", "/license/verify?key=#{V1}", "/captcha/verify?captchaKey=#{V1}", "/x?activation_key=#{V1}",
       "/x?confirmationCode=#{V1}", "/x?presetKey=#{V1}", "/reset-password?resetCsrfToken=#{V1}",
       "/email/verify/#{V1}/#{"0a1b" * 10}?signature=#{"0a1b" * 16}", "/invite/#{V1}?expires=1&signature=#{"0a1b" * 16}",
       "/invite?x-sig=#{"0a1b" * 16}&token=#{V1}", "/reset-password/#{V1}/#{"0a1b" * 16}"}.each do |target|
        found(store, target).should be_empty, target
      end
      found(store, "/api/rows", ct: "application/json", body: %([{"id":"#{V1}","token":"#{V1}","name":"reset"}])).should be_empty
      found(store, "/api/password/reset", method: "POST", req: %({"idempotencyKey":"#{V1}"})).should be_empty
      found(store, "/api/auth/verify", ct: "application/json", body: %({"tenantKey":"#{V1}","warehouseCode":"#{V1}","preset_code":"#{V1}"})).should be_empty
      found(store, "/orders", body: %(<a href="/order/confirmation/#{V1}">1</a><a href="/admin/users/activate/#{V1}">2</a>)).should be_empty
      found(store, "/reset-password", body: %(<script>var c={"analytics":{"token":"#{V1}"},"build":{"hash":"#{V1}"}}</script><img src="https://t.example?token=#{V1}">)).should be_empty
      found(store, "/app.js", ct: "application/javascript", body: %(const resetToken="#{V1}")).should be_empty
      found(store, "/", body: %(<p>reset #{V1}</p><a href="/reset">x</a> token=#{V1})).should be_empty
    end
  end

  it "flags a digest or Base64 of a value in the same request" do
    with_store do |store|
      {
        {"/reset-password?email=#{MAIL}&token=#{Digest::MD5.hexdigest(MAIL)}", HIGH, %(token: MD5 of "email")},
        {"/x?email=#{MAIL}&resetToken=#{Digest::MD5.hexdigest(MAIL)}", HIGH, %(resetToken: MD5 of "email")},
        {"/password/reset/#{Digest::MD5.hexdigest(MAIL)}?email=#{MAIL}", HIGH, %(/password/reset/: MD5 of "email")},
        {"/reset?email=Ann%40acme.test&hash=#{Digest::SHA1.hexdigest(MAIL)}", MEDIUM, %(hash: SHA-1 of "email")},
        {"/account/activate?user_id=1042&key=#{Digest::SHA256.hexdigest("1042").upcase}", MEDIUM, %(key: SHA-256 of "user_id")},
        {"/confirm?user=#{MAIL}&code=#{Base64.urlsafe_encode("#{MAIL}:1798455600", padding: false)}", MEDIUM, %(code: Base64 of "user")},
        {"/invite?u=1&user=#{MAIL}&t=#{URI.encode_www_form(Base64.strict_encode(MAIL))}", MEDIUM, %(t: Base64 of "user")},
      }.each { |(target, severity, evidence)| found(store, target).should eq([{severity, evidence}]), target }
    end
  end

  it "flags one in a request body, beside an anti-CSRF token as well" do
    with_store do |store|
      md5, form = Digest::MD5.hexdigest(MAIL), "application/x-www-form-urlencoded"
      by_mail = [{HIGH, %(token: MD5 of "email")}]
      found(store, "/password/reset", method: "POST", req: %({"email":"#{MAIL}","token":"#{md5}"})).should eq(by_mail)
      found(store, "/password/reset", method: "POST", req: %({"user":{"email":"#{MAIL}","token":"#{md5}"}})).should eq(by_mail)
      {"apikey", "_token", "authenticity_token", "__RequestVerificationToken", "recaptcha_token"}.each do |name|
        found(store, "/password/reset", method: "POST", req: "#{name}=#{"aZ3x" * 10}&email=#{MAIL}&token=#{md5}", req_type: form).should eq(by_mail), name
      end
      found(store, "/password/reset", method: "POST", req: "user[email]=#{MAIL}&user[token]=#{md5}", req_type: form)
        .should eq([{HIGH, %(user[token]: MD5 of "user[email]")}])
    end
  end

  it "flags a digest beside the code of a country" do
    with_store do |store|
      {"zip_code=12345", "country_code=%2B8210", "lang_code=en-US"}.each do |pair|
        found(store, "/reset-password?email=#{MAIL}&#{pair}&token=#{Digest::MD5.hexdigest(MAIL)}").should eq([{HIGH, %(token: MD5 of "email")}]), pair
      end
    end
  end

  it "leaves a digest that is signed, one for a tracker or an avatar and one of nothing in the request" do
    with_store do |store|
      md5, signature = Digest::MD5.hexdigest(MAIL), "0a1b" * 16
      {"/email/verify?id=7&email=#{MAIL}&hash=#{Digest::SHA1.hexdigest(MAIL)}&signature=#{signature}",
       "/verify?email=#{MAIL}&hash=#{md5}&hmac=#{signature}", "/confirm?uid=1042&key=#{Digest::MD5.hexdigest("1042")}&sign=#{signature}",
       "/reset?email=#{MAIL}&token=#{Digest::MD5.hexdigest("x")}", "/pixel?email=#{MAIL}&hash=#{md5}", "/unsubscribe?email=#{MAIL}&token=#{md5}", "/avatar?email=#{MAIL}&token=#{md5}",
       "/confirm?email=#{MAIL}&email_hash=#{md5}", "/confirm?email=#{MAIL}&user_hash=#{md5}", "/confirm?token=#{md5}",
       "/signup/confirm?email=#{MAIL}&gravatar_hash=#{md5}", "/reset-password?email=#{MAIL}&subscriber_hash=#{md5}",
       "/verify?email=#{MAIL}&hash=#{md5}&otp=482913", "/api/members?user_id=1042&page_token=#{Base64.strict_encode("1042")}",
       "/confirm?user=ann&code=#{Base64.strict_encode("ann|admin|signed")}", "/confirm?id=5&code=5555"}.each do |target|
        found(store, target).should be_empty, target
      end
    end
  end

  it "stays quick on names and paths made to be slow" do
    with_store do |store|
      started = Time.instant
      found(store, "/x?id=1&#{"reset" * 12_000}signature=abcd").should be_empty
      found(store, "/x#{"/reset" * 10_000}", ct: "application/json", body: "[#{([%({"token":"#{V1}"})] * 64).join(',')}]")
      found(store, "/#{"reset" * 12_000}/#{V1}").should be_empty
      (Time.instant - started).should be < 1.second
    end
  end

  it "never prints the token, and reports a place once" do
    with_store do |store|
      hits = found(store, "/reset-password?token=#{V1}", body: %(<a href="/reset-password?token=#{V1}">x</a>))
      hits.should eq([{MEDIUM, "token: #{TIME}"}])
      found(store, "/reset-password/64f0c0ffee/#{V1}").should eq([{MEDIUM, "/reset-password/: #{TIME}"}])
    end
  end

  it "reads bytes that are not text" do
    with_store do |store|
      found(store, "/#{"가" * 60}/#{"1" * 240}/#{"a" * 20}?email=#{MAIL}").should be_empty
      found(store, "/reset?\xff=\xfe&token=#{V1}&\xfe=\xff").should eq([{MEDIUM, "token: #{TIME}"}])
    end
  end
end
