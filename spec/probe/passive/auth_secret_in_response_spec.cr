require "../../spec_helper"
require "../../support/probe_harness"

private def json_flow(store, body : String, *, target = "/api/login", method = "POST", req_headers = "",
                      req_body : String? = %({"phone":"+15550100"}), status = 200) : Gori::Store::FlowDetail
  probe_capture_flow(store, "HTTP/1.1 #{status} OK\r\nContent-Type: application/json\r\n\r\n", status: status,
    content_type: "application/json", body: body, method: method, target: target,
    req_headers: req_headers, req_body: req_body)
end

private def secrets_in(store, body : String, **kw) : Array(String?)
  probe_check(Gori::Probe::Passive::AuthSecretInResponse.new, json_flow(store, body, **kw)).map(&.evidence)
end

describe Gori::Probe::Passive::AuthSecretInResponse do
  it "flags a one-time code in the answer that says it was sent, whatever the key's spelling" do
    with_store do |store|
      secrets_in(store, %({"status":"sent","otp":"482913"})).should eq([%(one-time code in "otp")])
      secrets_in(store, %({"data":{"verification_code":7391}})).should eq([%(one-time code in "verification_code")])
      secrets_in(store, %({"list":[{"smsCode":"059218"}]})).should eq([%(one-time code in "smsCode")])
      secrets_in(store, %({"oneTimePassword":"K7Q2ZX"})).should eq([%(one-time code in "oneTimePassword")])
      secrets_in(store, %({"mfa-code": 48291377})).should eq([%(one-time code in "mfa-code")])
      secrets_in(store, %(\u{FEFF}{"status":"sent","otp":"482913"})).should eq([%(one-time code in "otp")])
    end
  end

  it "is High, names the field and never prints the value" do
    with_store do |store|
      det = probe_check(Gori::Probe::Passive::AuthSecretInResponse.new, json_flow(store, %({"otp":"482913"})))[0]
      det.severity.should eq(Gori::Store::Severity::High)
      det.code.should eq("auth_secret_in_response")
      det.evidence.to_s.should_not contain("482913")
    end
  end

  it "leaves alone what only looks like a one-time code" do
    with_store do |store|
      [%({"otp":true,"otp_length":6,"otpRequired":"1"}),
       %({"otp":"sent"}),
       %({"code":482913}),
       %({"error_code":"482913","postal_code":"94105","countryCode":4021}),
       %({"otp":"123456"}),
       %({"otp":"000000"}),
       %({"verificationCode":"INVALID"}),
       %({"otp":""}),
      ].each { |body| secrets_in(store, body).should be_empty, body }
    end
  end

  it "does not take the echo of a submitted code for a leak" do
    with_store do |store|
      secrets_in(store, %({"otp":"482913","valid":true}), req_body: %({"otp":"482913"})).should be_empty
      secrets_in(store, %({"otp":"482913"}), method: "GET", target: "/verify?otp=482913", req_body: nil).should be_empty
    end
  end

  it "flags a reset token or link handed to whoever asked for one" do
    with_store do |store|
      token = "9f2c7e41b0d84a6fa1c35e7d"
      ask = %({"email":"victim@acme.test"})
      secrets_in(store, %({"reset_token":"#{token}"}), req_body: ask).should eq([%(password reset token in "reset_token")])
      secrets_in(store, %({"resetLink":"https://acme.test/reset?token=#{token}"}), req_body: ask)
        .should eq([%(password reset link in "resetLink")])
      secrets_in(store, %({"passwordResetUrl":"/account/reset/#{token}/"}), req_body: ask)
        .should eq([%(password reset link in "passwordResetUrl")])
    end
  end

  it "leaves the reset token of a flow that asked for proof first" do
    with_store do |store|
      body = %({"resetToken":"9f2c7e41b0d84a6fa1c35e7d"})
      [%({"email":"a@acme.test","otp":"482913"}), %(email=a%40acme.test&code=482913), %({"answer":"blue","user":"bob"}),
       %({"oldPassword":"x"})].each { |sent| secrets_in(store, body, req_body: sent).should be_empty, sent }
    end
  end

  it "leaves the address of the reset page" do
    with_store do |store|
      {"/reset-password", "https://auth-2.acme.test/forgot", "https://acme.test/account/reset-password-v2?lang=en",
       "https://login2.eu-west-1.acme.test"}.each do |link|
        secrets_in(store, %({"resetUrl":"#{link}"})).should be_empty, link
      end
    end
  end

  it "flags a TOTP seed in a profile but not at enrolment" do
    with_store do |store|
      seed = "JBSWY3DPEHPK3PXP" * 2
      secrets_in(store, %({"id":7,"totp_secret":"#{seed}"}), method: "GET", target: "/api/me", req_body: nil)
        .should eq([%(TOTP seed in "totp_secret")])
      secrets_in(store, %({"mfaSecret":"#{seed}"}), target: "/api/2fa/setup").should be_empty
      secrets_in(store, %({"mfaSecret":"#{seed}","url":"otpauth://totp/x"}), target: "/api/2fa").should be_empty
      secrets_in(store, %({"mfaSecret":"#{seed}","qrCode":"data:image/png;base64,AA"}), target: "/api/2fa").should be_empty
      secrets_in(store, %({"totp_secret":"configured"}), target: "/api/me").should be_empty
    end
  end

  it "flags a clear-text password in a user's record" do
    with_store do |store|
      secrets_in(store, %({"users":[{"id":1,"email":"bob@acme.test","password":"Summer2024!"}]}), method: "GET", req_body: nil)
        .should eq([%(plaintext password in "password")])
      secrets_in(store, %({"login":"bob","temp_password":"x9#Lkq"}), method: "GET", req_body: nil)
        .should eq([%(plaintext password in "temp_password")])
    end
  end

  it "takes a password of letters or digits alone in a stored record only" do
    with_store do |store|
      {"emilyspass", "12345678"}.each do |value|
        secrets_in(store, %({"id":1,"email":"emily@acme.test","password":"#{value}"}), method: "GET", req_body: nil).size.should eq(1)
        secrets_in(store, %({"email":"emily@acme.test","password":"#{value}"}), method: "GET", req_body: nil).should be_empty
      end
      secrets_in(store, %({"id":1,"username":"admin","password":"letmein"}), method: "GET", req_body: nil).size.should eq(1)
      [%({"id":1,"email":"emily@acme.test","password":"required"}), %({"id":12,"username":"Benutzername","password":"Kennwort"}),
       %({"id":"integer","username":"string","password":"string"})].each do |body|
        secrets_in(store, body, method: "GET", req_body: nil).should be_empty, body
      end
    end
  end

  it "leaves hashes, masks, labels, rules and passwords that belong to no user" do
    with_store do |store|
      [%({"email":"bob@acme.test","password":"$2y$10$abcdefghijklmnopqrstuv"}),
       %({"email":"bob@acme.test","password":"5f4dcc3b5aa765d61d8327deb882cf99"}),
       %({"email":"bob@acme.test","password":"********"}),
       %({"email":"bob@acme.test","password":"[REDACTED]1"}),
       %({"email":"Email","username":"Username","password":"Password1"}),
       %({"username":"Required","password":"Required!"}),
       %({"username":"required|max:20","password":"required|min:8"}),
       %({"username":"bob","password":""}),
       %({"topic":"weekly","password":"Zx81kk"}),
       %({"user":"bob","pwd":"/home/bob1"}),
       %({"username":"1700000000:bob","password":"p4Zk2l"}),
      ].each { |body| secrets_in(store, body, method: "GET", req_body: nil).should be_empty, body }
    end
  end

  it "reads the login answer that repeats the request's own password as an echo" do
    with_store do |store|
      secrets_in(store, %({"email":"bob@acme.test","password":"Summer2024!"}),
        req_body: %({"email":"bob@acme.test","password":"Summer2024!"})).should be_empty
      secrets_in(store, %({"email":"bob@acme.test","password":"Summer2024!"}),
        req_body: "email=bob%40acme.test&password=Summer2024%21").should be_empty
    end
  end

  it "leaves API descriptions, errors and other content types" do
    with_store do |store|
      secrets_in(store, %({"openapi":"3.0.0","example":{"otp":"482913"}})).should be_empty
      secrets_in(store, %({"otp":"482913"}), status: 400).should be_empty
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", content_type: "text/html", body: %({"otp":"482913"}))
      probe_check(Gori::Probe::Passive::AuthSecretInResponse.new, detail).should be_empty
    end
  end

  # `echo json_encode(…)` without a header, the way PHP sends it.
  it "reads the JSON a request got under the type of a page, and no page" do
    with_store do |store|
      found = ->(type : String?, body : String) do
        probe_check(Gori::Probe::Passive::AuthSecretInResponse.new, probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n",
          content_type: type, body: body, method: "POST", target: "/api/send_otp.php", req_body: "phone=01012345678")).size
      end
      ["text/html; charset=UTF-8", "text/plain", nil].each { |type| found.call(type, %(\n{"status":"success","otp":"482913"}\n)).should eq(1), type }
      found.call("text/html", %(<pre>{"status":"success","otp":"482913"}</pre>)).should eq(0)
      found.call("application/javascript", %({"status":"success","otp":"482913"})).should eq(0)
    end
  end

  it "reads the token and the link of a forgotten-password step under a plain name" do
    with_store do |store|
      hex = "9f2c7e41b0d84a6fa1c35e7d"
      rated = ->(body : String, target : String, sent : String) do
        probe_check(Gori::Probe::Passive::AuthSecretInResponse.new, json_flow(store, body, target: target, req_body: sent)).map(&.severity)
      end
      mail = %({"email":"a@acme.test"})
      rated.call(%({"message":"sent","token":"#{hex}"}), "/api/auth/forgot-password", mail).should eq([Gori::Store::Severity::Medium])
      rated.call(%({"url":"https://acme.test/reset?token=#{hex}"}), "/api/password/forgot", mail).should eq([Gori::Store::Severity::High])
      # A login's token, a page of the site, the next step of a flow that asked for the mailed code.
      rated.call(%({"token":"#{hex}"}), "/api/login", mail).should be_empty
      rated.call(%({"url":"https://acme.test/check-your-mail"}), "/api/password/forgot", mail).should be_empty
      rated.call(%({"token":"#{hex}"}), "/api/password/reset", %({"email":"a@acme.test","code":"482913"})).should be_empty
      # A host with a placeholder's word in it.
      rated.call(%({"resetLink":"https://www.findyourhome.test/reset?token=#{hex}"}), "/api/password/forgot", mail).should eq([Gori::Store::Severity::High])
      # The flow's token does not hide the one behind it, nor the user's id the token of the link.
      rated.call(%({"token":"#{hex.reverse}","resetToken":"#{hex}"}), "/api/password/forgot", mail)
        .should eq([Gori::Store::Severity::Medium, Gori::Store::Severity::High])
      rated.call(%({"link":"https://acme.test/reset-password/64f0c2ab91d2e3f4a5b6c7d8/#{hex}"}), "/api/password/forgot", %({"id":"64f0c2ab91d2e3f4a5b6c7d8"}))
        .should eq([Gori::Store::Severity::High])
    end
  end

  it "knows a code by its debugging names and its Korean ones, but not a card's approval" do
    with_store do |store|
      secrets_in(store, %({"success":true,"debugOtp":"482913"})).size.should eq(1)
      secrets_in(store, %({"result":"0000","authNo":"482913"}), target: "/member/sendSms.do").size.should eq(1)
      secrets_in(store, %({"result":"0000","authNo":"30012345"}), target: "/payment/approve").should be_empty
      secrets_in(store, %({"result":"0000","authNo":"30012345"}), target: "/mobile/payment").should be_empty
      secrets_in(store, %({"authNo":"482913"}), method: "GET", target: "/sms/1", req_body: nil).should be_empty
      {"/api/certificates/search" => %({"certNo":"20231234"}), "/mobile/v1/transactions" => %({"authNo":"30012345"}),
       "/mobile/sendInfo" => %({"authCode":"ROLE01"}), "/api/certificate/issue" => %({"certNo":"20231234"}),
       "/api/certification/issue" => %({"certNo":"482917"}), "/api/email/authors" => %({"authNo":"482917"})}.each do |target, body|
        secrets_in(store, body, target: target).should be_empty, target
      end
      {"/api/phone/request", "/member/requestMobileCert.do", "/api/auth-no", "/api/phone/auth", "/join/phoneAuth.do", "/auth/email",
       "/api/users/certification/send"}.each do |target|
        secrets_in(store, %({"authNo":"482913"}), target: target).size.should eq(1), target
      end
    end
  end

  it "leaves the number a passenger tells the driver" do
    with_store do |store|
      secrets_in(store, %({"id":91,"status":"assigned","otp":"4821"}), method: "GET", target: "/api/rides/91", req_body: nil).should be_empty
      secrets_in(store, %({"id":7,"name":"kim","otp":"4821"}), method: "GET", target: "/api/users/7", req_body: nil).size.should eq(1)
      secrets_in(store, %({"id":7,"name":"kim","otp":"4821"}), method: "GET", target: "/api/borders/7", req_body: nil).size.should eq(1)
      secrets_in(store, %({"otp":"482913"}), method: "GET", target: "/api/bookings/send-otp?phone=1", req_body: nil).size.should eq(1)
      secrets_in(store, %({"verificationCode":"482913"}), method: "GET", target: "/api/rides/7781/verification-code", req_body: nil).should be_empty
      secrets_in(store, %({"verificationCode":"482913"}), method: "GET", target: "/api/orders/91/pickup-verification", req_body: nil).should be_empty
      secrets_in(store, %({"otp":"482913"}), method: "GET", target: "/api/orders/7781/payment/verify-otp", req_body: nil).size.should eq(1)
      secrets_in(store, %({"verificationCode":"482913"}), method: "GET", target: "/api/orders/verify?phone=1", req_body: nil).size.should eq(1)
      secrets_in(store, %({"otp":"482913"}), method: "GET", target: "/delivery/login/otp?mobile=1", req_body: nil).size.should eq(1)
    end
  end

  it "reads a record the body cap cut short" do
    with_store do |store|
      secrets_in(store, %({"otp":"482913","blob":") + "x" * 70_000 + %("})).should eq([%(one-time code in "otp")])
    end
  end

  it "reads the code in the sentence that says it was sent" do
    with_store do |store|
      {"Your OTP is 482913", "OTP: 4829", "482913 is your Acme verification code", "Your one-time password is: 482913."}.each do |text|
        secrets_in(store, %({"message":"#{text}"})).should eq([%(one-time code in "message")]), text
      end
      {"OTP sent to ****4829", "OTP has been sent to 15550100", "Error code 10012", "Your OTP is valid for 3000 seconds", "Your OTP is 123456"}.each do |text|
        secrets_in(store, %({"message":"#{text}"})).should be_empty, text
      end
      {"OTP sent successfully: 482913", "OTP has been sent (482913)", "인증번호는 [482913] 입니다", "인증번호 482913", "您的验证码为482913", "認証コード：482913",
       "Su código de verificación es 482913"}.each do |text|
        secrets_in(store, %({"message":"#{text}"})).should eq([%(one-time code in "message")]), text
      end
      {"OTP sent successfully to 15550100", "인증번호는 1800초 동안 유효합니다", "인증번호 오류: 4003", "인증번호를 010-1234-5678로 보냈습니다"}.each do |text|
        secrets_in(store, %({"message":"#{text}"})).should be_empty, text
      end
      # Somebody reading their own messages.
      secrets_in(store, %([{"text":"Your OTP is 482913"}]), method: "GET", req_body: nil).should be_empty
    end
  end

  it "reads a code of letters under a name that ends in code, and one followed by stray output" do
    with_store do |store|
      secrets_in(store, %({"verificationCode":"K7Q2ZX"})).size.should eq(1)
      secrets_in(store, %({"otp":"482913"}<br />)).size.should eq(1)
    end
  end

  it "reads a code of letters only in the answer to a request that asks for one" do
    with_store do |store|
      secrets_in(store, %({"certificate":{"course":"X","verificationCode":"A1B2C3D4"}}), method: "GET", req_body: nil).should be_empty
      secrets_in(store, %({"class":{"name":"5B","loginCode":"QX7R2M"}}), method: "GET", req_body: nil).should be_empty
    end
  end

  it "reads behind the guard some servers put before their JSON" do
    with_store do |store|
      secrets_in(store, ")]}',\n{\"otp\":\"482913\"}").size.should eq(1)
    end
  end

  it "does not read the name of the GraphQL input as proof" do
    with_store do |store|
      secrets_in(store, %({"data":{"forgotPassword":{"resetToken":"9f2c7e41b0d84a6fa1c35e7d"}}}), target: "/graphql",
        req_body: %({"operationName":"F","variables":{"forgotPasswordInput":{"email":"v@acme.test"}}})).size.should eq(1)
    end
  end

  it "leaves a constant named OTP" do
    with_store do |store|
      secrets_in(store, %({"errorCodes":{"OTP":10012}})).should be_empty
      secrets_in(store, %({"AAPL":190221,"OTP":234501})).should be_empty
      secrets_in(store, %({"OTP":482913})).size.should eq(1)
    end
  end

  it "leaves the settings that name a page of another service" do
    with_store do |store|
      {"https://id.acme.test/forgot?returnUrl=https%3A%2F%2Fapp1.acme2.test%2Flogin",
       "https://acme.b2clogin.com/3f0c1d8e-1b2a-4c5d-8e9f-0a1b2c3d4e5f/oauth2/v2.0/authorize?p=B2C_1_reset&client_id=3f0c1d8e-1b2a-4c5d-8e9f-0a1b2c3d4e5f",
       "https://acme.auth.us-east-1.amazoncognito.com/forgotPassword?client_id=7abc8def9ghi0jkl1mno2pqr3s&response_type=code"}.each do |link|
        secrets_in(store, %({"resetPasswordUrl":"#{link}"}), method: "GET", target: "/config.json", req_body: nil).should be_empty, link
      end
    end
  end

  it "does not read the address of the client's reset page as proof" do
    with_store do |store|
      secrets_in(store, %({"resetToken":"9f2c7e41b0d84a6fa1c35e7d"}),
        req_body: %({"email":"a@acme.test","resetPasswordUrl":"https://acme.test/reset"})).size.should eq(1)
    end
  end

  it "leaves a seed answered to the request that adds an authenticator" do
    with_store do |store|
      seed = "JBSWY3DPEHPK3PXP" * 2
      secrets_in(store, %({"totpSecret":"#{seed}"}), target: "/api/account/mfa/totp").should be_empty
      secrets_in(store, %({"totpSecret":"#{seed}","recovery_codes":["a"]}), target: "/api/account").should be_empty
      secrets_in(store, %({"totpSecret":"#{seed}"}), target: "/api/login").size.should eq(1)
    end
  end

  it "takes an issued password as a leak unless a signed-in administrator asked for it" do
    with_store do |store|
      body = %({"username":"bob","temporaryPassword":"x9#Lkq81"})
      secrets_in(store, body, target: "/api/forgot-password").size.should eq(1)
      detail = probe_capture_flow(store, "HTTP/1.1 201 Created\r\n\r\n", status: 201, content_type: "application/json", body: body,
        method: "POST", target: "/admin/users", req_headers: "Authorization: Bearer x\r\n", req_body: %({"username":"bob"}))
      probe_check(Gori::Probe::Passive::AuthSecretInResponse.new, detail).should be_empty
    end
  end

  it "leaves the many other things that stand under the name password" do
    with_store do |store|
      [%({"username":"@:fields.username","password":"@:fields.password"}),
       %({"username":"$t(common.user1)","password":"$t(common.password1)"}),
       %({"username":"%username1%","password":"%password1%"}),
       %({"id":1,"email":"bob@acme.test","password":"redacted"}),
       %({"id":1,"email":"bob@acme.test","password":"undefined"}),
       %({"id":1,"email":"bob@acme.test","password":"keycloak"}),
       %({"username":"ci","password":"#~NXRM~PLACEHOLDER~PASSWORD~#"}),
       %({"username":"bob","password":"S******1"}),
       %({"username":"varchar(255)","password":"varchar(255)"}),
       %({"username":"#username","password":"#password"}),
       %({"username":"ERR_1001","password":"ERR_1002"}),
       %({"username":"form1.username","password":"form1.password"}),
       %({"username":"bob","password":"W6ph5Mm5Pz8GgiULbPgzG37mj9g="}),
       %({"username":"dc2d1f","password":"tE2D9x","ice_servers":[{"url":"stun:x"}]}),
       %({"x-generator":"NSwag v14","openapi":"3.0.0","example":{"username":"bob","password":"Passw0rd!"}}),
      ].each { |body| secrets_in(store, body, method: "GET", req_body: nil).should be_empty, body }
      secrets_in(store, %({"username":"admin","password":"admin123"}), method: "GET", req_body: nil).size.should eq(1)
    end
  end

  it "does not take the row a user_id points at for an account" do
    with_store do |store|
      [%({"id":5,"user_id":77,"topic":"Weekly","password":"483920"}), %({"id":5,"user":77,"topic":"Weekly","password":"x9Lkq1"}),
       %({"id":5,"user":"3f0c1d8e-1b2a-4c5d-8e9f-0a1b2c3d4e5f","password":"x9Lkq1"})].each do |body|
        secrets_in(store, body, method: "GET", req_body: nil).should be_empty, body
      end
    end
  end

  it "leaves a number under otp that counts something" do
    with_store do |store|
      [%({"ttl":{"otp":3600,"session":86400}}), %({"timers":{"otp":30000}}), %({"loginMethods":{"password":12034,"otp":4821}})].each do |body|
        secrets_in(store, body).should be_empty, body
      end
      secrets_in(store, %({"status":200,"otp":482913})).size.should eq(1)
    end
  end

  it "takes a GraphQL query for the read it is" do
    with_store do |store|
      [%({"data":{"certificate":{"verificationCode":"A1B2C3D4"}}}), %({"data":{"inbox":[{"text":"Your OTP is 482913"}]}})].each do |body|
        secrets_in(store, body, target: "/graphql", req_body: %({"query":"query Q { me { id } }"})).should be_empty, body
        secrets_in(store, body, target: "/graphql", req_body: %({"query":"mutation M { send { id } }"})).size.should eq(1), body
      end
      seed = %({"data":{"enableTotp":{"totpSecret":"#{"JBSWY3DPEHPK3PXP" * 2}"}}})
      secrets_in(store, seed, target: "/graphql", req_body: %({"query":"mutation { enableTotp { totpSecret } }"})).should be_empty
    end
  end

  it "tells the seed a user is shown from the one a user row carries" do
    with_store do |store|
      seed = "JBSWY3DPEHPK3PXP" * 2
      secrets_in(store, %({"secret":"x","mfaSecret":"#{seed}","enabled":false}), method: "GET", target: "/api/account/mfa", req_body: nil).should be_empty
      secrets_in(store, %({"id":7,"email":"bob@acme.test","totp_secret":"#{seed}","backup_codes":"a,b"}), method: "GET", target: "/api/me", req_body: nil)
        .should eq([%(TOTP seed in "totp_secret")])
    end
  end

  it "reads weak and default passwords in a stored row, and no word or digest" do
    with_store do |store|
      {"admin", "1234", "Sunshine!", "super_secret", "letmein"}.each do |password|
        secrets_in(store, %({"id":1,"username":"admin","password":"#{password}"}), method: "GET", req_body: nil).size.should eq(1), password
        secrets_in(store, %({"username":"admin","password":"#{password}"}), method: "GET", req_body: nil).should be_empty, password
      end
      {"microsoft", "hashed", "no_password", "NOT_SET", "local", "*2470C0C06DEE42FD1618BB99005ADCA2EC9D1E19", "5f4dcc3b5aa765d6",
       "5f4dcc3b5aa765d61d8327deb882cf99:x9L", "op://Prod/db1/password"}.each do |value|
        secrets_in(store, %({"id":1,"email":"bob@acme.test","password":"#{value}"}), method: "GET", req_body: nil).should be_empty, value
      end
    end
  end

  it "takes the forgotten-password step as open whatever a visitor's request carries" do
    with_store do |store|
      body = %({"username":"bob","newPassword":"x9#Lkq81"})
      {"Cookie: PHPSESSID=abc123def456\r\n", "Authorization: Bearer null\r\n", "X-Recaptcha-Token: x\r\n"}.each do |header|
        secrets_in(store, body, target: "/api/forgot-password", req_headers: header).size.should eq(1), header
      end
      secrets_in(store, body, target: "/api/users/5/reset-password", req_headers: "Authorization: Bearer x\r\n").should be_empty
    end
  end

  it "does not read the name of the reset step as proof" do
    with_store do |store|
      secrets_in(store, %({"reset_token":"9f2c7e41b0d84a6fa1c35e7d"}), req_body: %({"password_reset":{"email":"v@acme.test"}})).size.should eq(1)
    end
  end

  it "reads the link of a single-page app, and leaves the tenant in a settings link" do
    with_store do |store|
      secrets_in(store, %({"resetLink":"https://acme.test/#/reset/9f2c7e41b0d84a6fa1c35e7d"})).size.should eq(1)
      {"https://id.acme.test/reset-password/3f0c1d8e-1b2a-4c5d-8e9f-0a1b2c3d4e5f", "https://id.acme.test/reset?id=3f0c1d8e-1b2a-4c5d-8e9f-0a1b2c3d4e5f",
       "https://id.acme.test/reset?apiKey=3_Ab12Cd34Ef56Gh78"}.each do |link|
        secrets_in(store, %({"resetPasswordUrl":"#{link}"}), method: "GET", target: "/config.json", req_body: nil).should be_empty, link
      end
    end
  end

  it "reads the usual sentences around a code, and leaves the ones that turn it down" do
    with_store do |store|
      {"Your OTP for login is 482913", "Your one-time password (OTP) is 482913", "Use 482913 as your verification code",
       "Your OTP is: 482913. Valid for 5 minutes"}.each { |text| secrets_in(store, %({"message":"#{text}"})).size.should eq(1), text }
      {"Invalid OTP code: 4003", "OTP code 4003 expired", "Login code 1002", "You can request another OTP: 1800 seconds left"}.each do |text|
        secrets_in(store, %({"message":"#{text}"})).should be_empty, text
      end
    end
  end

  # Each value was searched for in the whole request, and each password compared with a long user name.
  it "judges a few values of a body against the request, not all of them" do
    with_store do |store|
      took = [{ %({#{%("resettoken":"a1b2c3d4",) * 2_600}"x":1}), "ab=c&" * 12_000 + "code=1" },
              { %({#{%("otp":"482913",) * 4_000}"x":1}), "1" * 60_000 + "&a=482913" },
              { %({"username":"#{"user1" * 6_000}",#{%("pwd":"a1@b2c",) * 2_000}"x":1}), "a=1" }].max_of do |(body, request)|
        flow = json_flow(store, body, req_body: request)
        Time.measure { probe_check(Gori::Probe::Passive::AuthSecretInResponse.new, flow) }
      end
      took.should be < 400.milliseconds
    end
  end

  it "reads a short code beside the numbers an answer has about itself" do
    with_store do |store|
      [%({"status":200,"otp":4821}), %({"success":1,"otp":4821,"expires_in":300})].each { |body| secrets_in(store, body).size.should eq(1), body }
    end
  end

  it "reads a code whatever the sentence says after it" do
    with_store do |store|
      {"Your OTP is 482913 and will be expired in 5 minutes", "Your OTP is 482913. Ignore this if you have already signed in."}.each do |text|
        secrets_in(store, %({"message":"#{text}"})).size.should eq(1), text
      end
    end
  end

  it "leaves the password a signed-in administrator resets, whatever the path" do
    with_store do |store|
      secrets_in(store, %({"username":"bob","temporaryPassword":"x9#Lkq81"}), target: "/api/reset-password",
        req_headers: "Authorization: Bearer abc.def.ghi\r\n", req_body: %({"userId":5})).should be_empty
    end
  end

  it "stays cheap on a hostile body" do
    with_store do |store|
      link = "/" + "a1" * 2_000
      [%({"resetLink":"#{link}!"}), "[" * 60_000, %({"otp":) * 9_000, %({"otp":"1"},) * 5_000, %("Reset) * 11_000,
       %({"password":") + "a" * 60_000 + %("}), "{" + %("pwd":"a1@b2c",) * 4_000 + %("x":1}), %({"message":"Your OTP is ) * 3_000].each do |body|
        detail = json_flow(store, body)
        took = Time.measure { probe_check(Gori::Probe::Passive::AuthSecretInResponse.new, detail) }
        took.should be < 200.milliseconds, body[0, 20]
      end
    end
  end
end

describe Gori::Probe::Passive::JsonObjects do
  it "gives each object with its own scalars, innermost first" do
    seen = [] of Array(String)
    Gori::Probe::Passive::JsonObjects.each(%({"a":1,"b":{"c":"x","d":[{"e":null,"f":2.5}]},"g":"y"})) do |members|
      seen << members.map { |m| "#{m.key}=#{m.value}" }
      true
    end
    seen.should eq([["f=2.5"], ["c=x"], ["a=1", "g=y"]])
  end

  it "stops when told to" do
    count = 0
    Gori::Probe::Passive::JsonObjects.each(%([{"a":1},{"a":2},{"a":3}])) { (count += 1) < 2 }
    count.should eq(2)
  end

  it "finds a reset token in an answer that failed and in JSON within JSON, and no code of a refusal" do
    with_store do |store|
      token = "c7d1f0a94be24c6f8f5b3f2d1a0e9b8c7d6e5f4a"
      found = [%(password reset token in "resetToken")]
      ask = %({"email":"a@b.test"})
      [400, 500].each do |status|
        secrets_in(store, %({"error":"mail failed","resetToken":"#{token}"}), target: "/api/password/forgot", req_body: ask, status: status).should eq(found)
        secrets_in(store, %({"error":"wrong code","otp":"482913"}), status: status).should be_empty
      end
      secrets_in(store, {"ok" => true, "data" => %({"resetToken":"#{token}"})}.to_json, target: "/api/password/forgot", req_body: ask).should eq(found)
    end
  end

  it "does not take the name of an error for a token" do
    with_store do |store|
      found = ->(token : String) {
        probe_analyze(store, resp_head: "HTTP/1.1 400 Bad Request\r\nContent-Type: application/json\r\n\r\n", status: 400, content_type: "application/json",
          body: %({"errors":{"resetToken":"#{token}"}}), method: "POST", target: "/api/password/reset",
          req_headers: "Content-Type: application/json\r\n", req_body: %({"email":"a@b.test"})).any?(&.code.==("auth_secret_in_response"))
      }
      found.call("ERR_TOKEN_4003").should be_false
      ["k3j9x7q2m5v8b1n4c6z0", "RST_938271", "PWD_20394", "AB_CDEF_1234"].each { |token| {token, found.call(token)}.should eq({token, true}) }
    end
  end

  it "reads the passwords of a list that PHP serves as a page" do
    with_store do |store|
      found = ->(type : String, body : String) do
        probe_check(Gori::Probe::Passive::AuthSecretInResponse.new, probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", content_type: type, body: body, target: "/get_users.php")).map(&.evidence)
      end
      users = %([{"id":1,"username":"jdoe","password":"Summer2024!"}])
      {"text/html", "text/plain"}.each { |type| found.call(type, users).should eq([%(plaintext password in "password")]), type }
      found.call("text/html", "<pre>#{users}</pre>").should be_empty
    end
  end

  it "knows more names of a password, and the labels and selectors of its field" do
    with_store do |store|
      read = ->(body : String) { secrets_in(store, body, method: "GET", target: "/api/users", req_body: nil) }
      {"passWord", "memberPw", "memberPwd", "user_pw"}.each { |key| read.call(%({"id":1,"userName":"jdoe","#{key}":"summer2024!"})).should eq([%(plaintext password in "#{key}")]), key }
      [%({"username":"txtUserName","password":"txtPassword1"}), %({"username":"input[name=user]","password":"input[name=pass1]"}),
       %({"login":"auth.login","username":"auth.username_1","password":"auth.password_1"})].each { |body| read.call(body).should be_empty, body }
      read.call(%({"username":"testuser","password":"testpass1"})).size.should eq(1)
    end
  end

  it "takes a password made of the user's name for one" do
    with_store do |store|
      read = ->(user : String, password : String) { secrets_in(store, %({"username":"#{user}","password":"#{password}"}), method: "GET", target: "/api/x", req_body: nil).size }
      { {"james.passmore", "james.passmore1"}, {"user.kim", "user.kim2024"}, {"john.login", "john.2024"}, {"a.name", "a.name2024"} }.each { |(user, password)| {user, read.call(user, password)}.should eq({user, 1}) }
      { {"form.user1", "form.password1"}, {"#user-1", "#pass-1"} }.each { |(user, password)| {user, read.call(user, password)}.should eq({user, 0}) }
    end
  end

  it "tells the number of a result from a code, and knows an account by the name one signs in with" do
    with_store do |store|
      { %("loginCode":"10001") => 0, %("verifyCode":"1000") => 0, %("smsCode":"2001") => 0, %("mfaCode":"1003") => 0,
       %("smsCode":"4030") => 1, %("verifyCode":"8431") => 1, %("smsCode":"482913") => 1 }.each { |member, count| secrets_in(store, %({#{member},"message":"x"})).size.should eq(count), member }
      { %("userId":"annlee","userPw":"Hunter2222") => 1, %("memberId":"kim_01","password":"Hunter2222") => 1, %("mb_id":"annlee","mb_password":"Hunter2222") => 1, %("memId":"annlee","memPw":"Hunter2222") => 1,
       %("userId":"dc2d1f","password":"Hunter2222") => 0, %("userId":"48213","password":"Hunter2222") => 0, %("userId":"65a1f0c2e4b0a1d2c3e4f5a6","password":"x9Lkq1") => 0,
       %("userId":"kZ3xPq9TRmW","password":"x9Lkq1") => 0 }.each { |members, count| secrets_in(store, "{#{members}}", method: "GET", req_body: nil).size.should eq(count), members }
    end
  end

  it "wants a row beside the name somebody signs in with, and nothing that has a password of its own" do
    with_store do |store|
      { %("userId":"ann4821","password":"mismatch") => 0, %("id":7,"userId":"ann4821","password":"sunshine") => 1, %("roomNo":12,"title":"talk","userId":"ann4821","password":"free") => 0,
       %("meetingId":"M20261230","topic":"Weekly","userId":"ann4821","password":"k3J9d2") => 0, %("url":"https://acme.test/s/k3","userId":"ann4821","password":"x7k2pq") => 0,
       %("title":"Lead","userId":"ann4821","userPw":"x7k2pq") => 1, %("title":"Dr","email":"ann@acme.test","password":"x7k2pq") => 1, %("userId":"mb_id","password":"mb_password1") => 0,
       %("userId":"ann4821","pwd":"90days") => 0, %("id":3,"userId":"string","password":"stringa1") => 0, %("id":1,"userId":"left","password":"center") => 0,
       %("userId":"invalid_format","password":"too_short1") => 0, %("userId":"ann4821","password":"8A3F09C1D2E4B576") => 0 }.each { |members, count| secrets_in(store, "{#{members}}", method: "GET", req_body: nil).size.should eq(count), members }
      # One code in a hundred looks like the number of a result, which comes with a message.
      secrets_in(store, %({"smsCode":"1003"})).size.should eq(1)
    end
  end

  it "knows a code by what Korean and Chinese services call it, where one is sent" do
    with_store do |store|
      { {"/api/member/auth/send-code", "authNo"}, {"/member/sendSms.do", "smsAuthNo"}, {"/member/sendSms.do", "smsCertNo"}, {"/auth/email/send", "emailAuthNum"},
       {"/api/cert/request-phone", "verifyNumber"}, {"/api/sms/send", "vcode"}, {"/api/sms/send", "validateCode"} }.each do |(path, name)|
        {name, secrets_in(store, %({"result":"ok","#{name}":"482913"}), target: path)}.should eq({name, [%(one-time code in "#{name}")]})
      end
      # Nothing is sent there, a card was charged, or it is no code.
      { {"/api/company/check", "verifyNo"}, {"/api/pay/sms", "smsAuthNo"}, {"/api/cert/list", "certNo"}, {"/api/coupon/send-code", "couponCode"}, {"/api/author/send-code", "authNo"} }.each do |(path, name)|
        {name, secrets_in(store, %({"result":"ok","#{name}":"482913"}), target: path)}.should eq({name, [] of String?})
      end
      # The digits of a product, unless a telephone was named.
      {"checkCode", "verifyNo"}.each do |name|
        row = %({"goodsNo":"A1","#{name}":"48291377"})
        {name, secrets_in(store, row, target: "/goods/verify", req_body: %({"goodsNo":"A1"}))}.should eq({name, [] of String?})
        {name, secrets_in(store, row, target: "/goods/verify", req_body: %({"mobile":"01023456789"}))}.should eq({name, [%(one-time code in "#{name}")]})
      end
      # The version of an Android app, and the number of a case that somebody looks into.
      secrets_in(store, %({"verCode":"1023","verName":"3.2.1"}), target: "/api/app/verifyVersion").should be_empty
      secrets_in(store, %({"verificationNumber":"483920","status":"PENDING"}), target: "/api/identity/verifications").should be_empty
      secrets_in(store, %({"verifyNumberLength":6,"authNoExpire":1800,"smsAuthNo":""}), target: "/api/sms/send").should be_empty
      secrets_in(store, %({"smsAuthNo":"482913"}), target: "/api/sms/verify", req_body: %({"smsAuthNo":"482913"})).should be_empty
    end
  end
end
