require "../../spec_helper"
require "../../support/probe_harness"

private SECRET = "Winter2027x"

private def links(store, target : String, body : String, *, type = "application/json", status = 200, host = "acme.test", headers = "")
  detail = probe_capture_flow(store, "HTTP/1.1 #{status} OK\r\nContent-Type: application/json\r\n\r\n", status: status, host: host,
    content_type: "application/json", body: %({"sent":true}), target: target, method: "POST", req_body: body,
    req_headers: "Content-Type: #{type}\r\n#{headers}")
  probe_check(Gori::Probe::Passive::ResetLinkFromClient.new, detail).map { |d| {d.severity, d.evidence} }
end

private LOW = Gori::Store::Severity::Low

describe Gori::Probe::Passive::ResetLinkFromClient do
  it "flags a request for a mailed link that says where the link leads" do
    with_store do |store|
      {
        {"/api/auth/forgot-password", %({"email":"ann@acme.test","resetUrl":"https://acme.test/reset"})}                       => "resetUrl (JSON): https://acme.test/reset",
        {"/api/Account/ForgotPassword", %({"email":"ann@acme.test","clientURI":"https:\\/\\/acme.test\\/reset"})}              => "clientURI (JSON): https://acme.test/reset",
        {"/api/auth/forget-password", %({"email":"ann@acme.test","redirectTo":"https://acme.test/new?x=1"})}                   => "redirectTo (JSON): https://acme.test/new",
        {"/auth/v1/recover?redirect_to=https%3A%2F%2Facme.test%2Freset", %({"email":"ann@acme.test"})}                         => "redirect_to (query): https://acme.test/reset",
        {"/api/teams/7/invitations", %({"emails":["bob@x.test"],"acceptUrl":"https://acme.test/join"})}                        => "acceptUrl (JSON): https://acme.test/join",
        {"/users/resend-verification", %({"username":"ann","baseUrl":"https://acme.test"})}                                    => "baseUrl (JSON): https://acme.test",
        {"/graphql", %({"query":"mutation($e:String!){r}","variables":{"email":"a@b.test","resetUrl":"https://acme.test/r"}})} => "resetUrl (JSON): https://acme.test/r",
      }.each do |(target, body), evidence|
        links(store, target, body).should eq([{LOW, evidence}]), target
      end
      form = "user%5Bemail%5D=ann%40acme.test&user%5Breset_url%5D=https%3A%2F%2Facme.test%2Freset"
      links(store, "/password/reset", form, type: "application/x-www-form-urlencoded").should eq([{LOW, "reset_url (form): https://acme.test/reset"}])
    end
  end

  it "says nothing about the step that uses the link, a relative address or a refusal" do
    with_store do |store|
      {
        %({"email":"ann@acme.test","token":"8f7e6d5c4b3a2918","redirectUrl":"https://acme.test/login"}),
        %({"email":"ann@acme.test","newPassword":"Winter2027!x","redirectUrl":"https://acme.test/login"}),
        %({"email":"ann@acme.test","redirectUrl":"/login"}),
        %({"redirectUrl":"https://acme.test/login"}),
        %({"email":"ann@acme.test","avatarUrl":"https://acme.test/a.png"}),
      }.each { |body| links(store, "/api/auth/reset-password", body).should be_empty, body }
      asked = %({"email":"ann@acme.test","resetUrl":"https://acme.test/reset"})
      links(store, "/api/auth/forgot-password", asked, status: 422).should be_empty
      links(store, "/v1/accounts:sendOobCode", asked, host: "identitytoolkit.googleapis.com").should be_empty
      links(store, "/api/auth/forgot-password", asked, headers: "User-Agent: curl/8.7.1\r\n").should be_empty
    end
  end

  it "does not take another form with an address and an email for one" do
    with_store do |store|
      {"/api/login" => %({"email":"a@b.test","redirectUrl":"https://acme.test/home"}), "/api/filters/reset" => %({"user":"ann","link":"https://acme.test/x"}),
       "/api/webhooks" => %({"email":"a@b.test","callbackUrl":"https://acme.test/hook"})}.each do |target, body|
        links(store, target, body).should be_empty, target
      end
    end
  end

  it "knows the paths and names of common frameworks" do
    with_store do |store|
      mail, app = %("email":"ann@acme.test"), "https://acme.test/x"
      {
        "/auth/v1/resend?redirect_to=https%3A%2F%2Facme.test%2Fx" => %({#{mail},"type":"signup"}),
        "/api/v1/auth/password"                                   => %({#{mail},"redirect_url":"#{app}"}),
        "/api/auth/change-email"                                  => %({"newEmail":"ann@acme.test","callbackURL":"#{app}"}),
        "/v1/account/recovery"                                    => %({#{mail},"url":"#{app}"}),
        "/v1/auth/magiclink/signup-in/email"                      => %({"loginId":"ann@acme.test","redirectUrl":"#{app}"}),
        # A new account brings a password.
        "/api/v1/auth"           => %({#{mail},"password":"Winter2027!x","confirm_success_url":"#{app}"}),
        "/api/accounts/register" => %({#{mail},"password":"Winter2027!x","clientURI":"#{app}"}),
        "/graphql"               => %({"operationName":"RequestPasswordReset","variables":{#{mail},"redirectUrl":"#{app}"}}),
        "/graphql/"              => %({"query":"mutation { requestPasswordReset(email: $e) { ok } }","variables":{#{mail},"redirectUrl":"#{app}"}}),
      }.each { |target, body| links(store, target, body).size.should eq(1), target }
      form = "Email=ann%40acme.test&CallbackUrl=https%3A%2F%2Facme.test%2Fx&__RequestVerificationToken=CfDJ8Nf3k"
      links(store, "/Account/ForgotPassword", form, type: "application/x-www-form-urlencoded").size.should eq(1)
      links(store, "/api/auth/signin/email", "email=ann%40acme.test&callbackUrl=https%3A%2F%2Facme.test%2Fx&csrfToken=8f7e", type: "application/x-www-form-urlencoded").size.should eq(1)
    end
  end

  it "reads a server action of Next.js, as text and as a form" do
    with_store do |store|
      body = %([{"email":"ann@acme.test","resetUrl":"https://acme.test/reset"}])
      links(store, "/forgot", body, type: "text/plain;charset=UTF-8", headers: "Next-Action: 7f1c2b7a\r\n").should eq([{LOW, "resetUrl (JSON): https://acme.test/reset"}])
      part = ->(name : String, value : String) { %(--x\r\nContent-Disposition: form-data; name="#{name}"\r\n\r\n#{value}\r\n) }
      form = "#{part.call("1_email", "ann@acme.test")}#{part.call("1_resetUrl", "https://acme.test/reset")}--x--\r\n"
      links(store, "/forgot", form, type: "multipart/form-data; boundary=x", headers: "Next-Action: 7f1c2b7a\r\n").should eq([{LOW, "resetUrl (multipart): https://acme.test/reset"}])
    end
  end

  it "does not take a login, a typed code, a payment or a hosted sign-in page for one" do
    with_store do |store|
      {
        "/api/auth/sign-in/email" => %({"email":"a@b.test","password":"Winter2027!x","callbackURL":"https://acme.test/dash"}),
        "/api/auth/verify-email"  => %({"email":"a@b.test","otp":"482913","redirectUrl":"https://acme.test/x"}),
        "/api/payments/request"   => %({"orderId":"A7","email":"a@b.test","amount":1000,"confirmUrl":"https://acme.test/ok"}),
        "/api/auth/otp"           => %({"phone":"01012345678","returnUrl":"https://acme.test/x"}),
        "/password/forgot"        => %({"client_id":"abc","loginId":"a@b.test","redirect_uri":"https://acme.test/cb"}),
      }.each { |target, body| links(store, target, body).should be_empty, target }
    end
  end

  it "is not silenced by an antiforgery field, a captcha or camel case" do
    with_store do |store|
      form = "_token=8f7e6d5c&email=a%40b.test&redirect_url=https%3A%2F%2Facme.test%2Fx"
      links(store, "/password/email", form, type: "application/x-www-form-urlencoded").size.should eq(1)
      links(store, "/api/auth/forgot-password", %({"email":"a@b.test","token":"03AFcWeA7","resetUrl":"https://acme.test/r"})).size.should eq(1)
      links(store, "/api/users/inviteUser", %({"email":"a@b.test","redirectUrl":"https://acme.test/r"})).size.should eq(1)
      links(store, "/graphql", %([{"operationName":"RequestPasswordReset","variables":{"email":"a@b.test","redirectUrl":"https://acme.test/r"}}])).size.should eq(1)
    end
  end

  it "leaves out pictures, an answered invitation, a purchase and an application that registers" do
    with_store do |store|
      {
        "/api/feed"                 => %({"email":"a@b.test","inviterAvatarUrl":"https://acme.test/a.png"}),
        "/api/memberships"          => %({"email":"a@b.test","planId":"gold","successUrl":"https://acme.test/ok"}),
        "/api/events/7/invitations" => %({"email":"a@b.test","url":"https://meet.test/j/99"}),
        "/api/invitations/7/accept" => %({"email":"a@b.test","returnUrl":"https://acme.test/ok"}),
        "/api/apps/register"        => %({"email":"a@b.test","callbackUrl":"https://app.test/cb"}),
        "/api/pay/ready"            => %({"email":"a@b.test","goodsName":"Cap","price":5,"confirmUrl":"https://acme.test/ok"}),
      }.each { |target, body| links(store, target, body).should be_empty, target }
    end
  end

  it "keeps a login and a fragment out of the evidence" do
    with_store do |store|
      {"https://staging:#{SECRET}@app.acme.test/reset", "https://app.acme.test/reset#k=#{SECRET}", "https://app.acme.test/reset?k=#{SECRET}"}.each do |link|
        detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", method: "POST", target: "/api/auth/forgot-password",
          req_headers: "Content-Type: application/json\r\n", req_body: {email: "a@b.test", resetUrl: link}.to_json)
        probe_check(Gori::Probe::Passive::ResetLinkFromClient.new, detail).map(&.evidence).should eq(["resetUrl (JSON): https://app.acme.test/reset"]), link
      end
    end
  end

  it "takes a token that is null for none" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", method: "POST", target: "/api/auth/forgot-password",
        req_headers: "Content-Type: application/json\r\n", req_body: %({"email":"a@b.test","resetUrl":"https://app.acme.test/reset","token":null}))
      probe_check(Gori::Probe::Passive::ResetLinkFromClient.new, detail).size.should eq(1)
    end
  end

  it "reads the host alone where the server puts the rest to it" do
    with_store do |store|
      {"host", "frontendHost", "origin"}.each do |name|
        links(store, "/api/auth/forgot-password", %({"email":"ann@acme.test","#{name}":"app.acme.test"})).should eq([{LOW, "#{name} (JSON): app.acme.test"}]), name
      end
      [%({"email":"ann@acme.test","domain":"acme.test"}), %({"email":"ann@acme.test","host":"web"}), %({"email":"ann@acme.test","linkedinUrl":"https://linkedin.example/in/ann"})]
        .each { |body| links(store, "/api/invitations", body).should be_empty, body }
    end
  end

  it "takes the name of an app, a step, a version or a person for no host" do
    with_store do |store|
      {"com.acme.app", "web.signup", "v1.2", "Kim.Minsu", "storefront.web"}.each do |value|
        links(store, "/api/auth/forgot-password", %({"email":"ann@acme.test","origin":"#{value}"})).should be_empty, value
      end
      {"app.acme.co.kr", "app.acme.team", "acme.shop:8443", "localhost.localdomain.local"}.each do |value|
        links(store, "/api/auth/forgot-password", %({"email":"ann@acme.test","origin":"#{value}"})).size.should eq(1), value
      end
    end
  end
end
