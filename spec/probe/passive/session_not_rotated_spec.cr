require "../../spec_helper"
require "../../support/probe_harness"

private ID = "8d1f0c2b7a6e5d4c3b2a19"

private def login(store, *, path = "/login", body = "username=ann&password=hunter22", type = "application/x-www-form-urlencoded",
                  cookies = "PHPSESSID=#{ID}; theme=dark", status = 302, headers = "Location: /dashboard\r\n",
                  answer : String? = nil, referer = "https://acme.test/login")
  json = answer.try(&.starts_with?('{'))
  head = "HTTP/1.1 #{status} OK\r\n#{headers}#{json ? "Content-Type: application/json\r\n" : ""}\r\n"
  detail = probe_capture_flow(store, head, status: status, content_type: json ? "application/json" : "text/html", body: answer, target: path,
    method: "POST", req_body: body, req_headers: "Content-Type: #{type}\r\nCookie: #{cookies}\r\nReferer: #{referer}\r\n")
  probe_check(Gori::Probe::Passive::SessionNotRotated.new, detail).map { |d| {d.severity, d.evidence} }
end

private FOUND = [{Gori::Store::Severity::Medium, "PHPSESSID"}]

describe Gori::Probe::Passive::SessionNotRotated do
  it "reads a refusal that only the message says" do
    with_store do |store|
      [%({"ok":true,"message":"Wrong password","code":1003}), %({"status":"success","message":"Invalid username or password"}),
       %({"success":true,"data":{"errorMsg":"User not found"}}), %({"result":"success","msg":"비밀번호가 일치하지 않습니다."}),
       {result: "success", msg: "비밀번호가 일치하지 않습니다."}.to_json.gsub(/[^\x00-\x7F]/) { |c| "\\u%04x" % c[0].ord },
       %({"success":true,"message":"用户名或密码错误"}), %({"success":true,"message":"Your account is locked"})].each do |answer|
        login(store, status: 200, headers: "", answer: answer).should be_empty, answer
      end
      [%({"success":true,"message":"Login successful"}), %({"success":true,"message":"로그인되었습니다."}), %({"success":true,"message":"Account unlocked, \\ud83d welcome"}),
       %({"success":true,"user":{"bio":"Wrong is my middle name"}})].each do |answer|
        login(store, status: 200, headers: "", answer: answer).should eq(FOUND), answer
      end
    end
  end

  it "does not take a remembered name or a date for the login" do
    with_store do |store|
      {"last_login=2026-12-30", "SERVERID=backend-01", "username=ann.smith", "user_type=customer", "last_login=1767088800"}.each do |cookie|
        login(store, headers: "Location: /dashboard\r\nSet-Cookie: #{cookie}; Path=/\r\n").should eq(FOUND), cookie
      end
      login(store, headers: "Location: /dashboard\r\nSet-Cookie: auth=a1b2c3d4e5f6a7b; Path=/\r\n").should be_empty
      [%({"success":true,"user":{"isMfaEnabled":false,"approvalLimit":5000,"lastLoginOtpAt":null}}), %({"success":true,"country":{"code":"410"},"code":4021})].each do |answer|
        login(store, status: 200, headers: "", answer: answer).should eq(FOUND), answer
      end
    end
  end

  it "does not find a second step inside another word" do
    with_store do |store|
      [%({"status":"success","statusMsg":"OK"}), %({"success":true,"successMsg":"Welcome"}), %({"success":true,"rootPath":"/"}),
       %({"success":true,"user":{"smsNotifications":true,"sms_opt_in":true}})].each do |answer|
        login(store, status: 200, headers: "", answer: answer).should eq(FOUND), answer
      end
      login(store, status: 200, headers: "", answer: %({"success":true,"nextStep":"SMS_CODE"})).should be_empty
      {"/iotplatform/login", "/footprint/login"}.each { |path| login(store, path: path).should eq(FOUND), path }
      {"/iotportal/dashboard", "/depotportal", "/approvals"}.each { |to| login(store, headers: "Location: #{to}\r\n").should eq(FOUND), to }
      {"/locked-account", "/locked_user", "/lockedUser", "/Account/LockedAccount"}.each { |to| login(store, headers: "Location: #{to}\r\n").should be_empty, to }
    end
  end

  it "knows a sign-in by the page its form was on" do
    with_store do |store|
      {"/member/check.do" => "/member/loginForm.do", "/admin/check.php" => "/admin_login.php", "/member/check.php" => "/member/login_form.php",
       "/app/j_spring_security_check" => "/app/loginPage", "/api/user/access" => "/user-login", "/checkauth.php" => "/x"}.each do |path, page|
        login(store, path: path, referer: "https://acme.test#{page}").should eq(FOUND), path
      end
      login(store, path: "/api/account/close", body: "password=hunter22", status: 200, headers: "", answer: %({"success":true}),
        referer: "https://acme.test/settings/login-and-security").should be_empty
    end
  end

  it "sees a second step or a refusal in any spelling" do
    with_store do |store|
      {"requiresMfa", "requiresOtp", "isMfaRequired", "needsOtp", "requires2FA", "requireTotp"}.each do |name|
        login(store, status: 200, headers: "", answer: %({"success":true,"#{name}":true})).should be_empty, name
      end
      login(store, status: 200, headers: "", answer: %({"status":"success","next":"TOTP"})).should be_empty
      login(store, status: 200, headers: "", answer: %({"result":"success","code":401})).should be_empty
      {"/totp", "/login-totp", "/blocked", "/account-blocked", "/accountlocked", "/wrongpassword", "/?loginerr=1", "/?wrongpw=1", "/account/pin", "/device-approval",
       "home\0x.php"}.each { |to| login(store, headers: "Location: #{to}\r\n").should be_empty, to }
      login(store, path: "/a\0b/login", headers: "Location: home.php\r\n").should be_empty
    end
  end

  it "does not take every password from a page about signing in for a sign-in" do
    with_store do |store|
      login(store, path: "/account/two-step/enable", body: "current_password=hunter22", headers: "Location: /account/two-step\r\n",
        referer: "https://acme.test/account/authentication").should be_empty
      login(store, path: "/api/account/close", body: "password=hunter22", status: 200, headers: "", answer: %({"success":true}),
        referer: "https://acme.test/account/authentication").should be_empty
      login(store, path: "/admin/auths/new", body: "name=ldap&bind_password=hunter22", headers: "Location: /admin/auths\r\n", referer: "").should be_empty
      {"", "https://acme.test/"}.each do |page|
        login(store, path: "/admin/login", headers: "Location: /admin\r\n", referer: page).should be_empty, page
        login(store, path: "/admin/login", headers: "Location: /dashboard\r\n", referer: page).should eq(FOUND), page
      end
    end
  end

  it "resolves the address it is sent to before comparing it with the form's" do
    with_store do |store|
      {"/index.php" => {"/login.php", "index.php"}, "/admin/index.php" => {"/admin/login.php", "index.php"}, "/" => {"/login.php", "/index.php"},
       "/members/" => {"/auth/login.php", "../members/"}, "/members" => {"/auth/do", "/members/"}}.each do |form, (path, to)|
        login(store, path: path, headers: "Location: #{to}\r\n", referer: "https://acme.test#{form}").should be_empty, form
      end
      login(store, path: "/login.php", headers: "Location: home.php\r\n", referer: "https://acme.test/index.php").should eq(FOUND)
      login(store, headers: "Location: /\r\n", referer: "").should be_empty
    end
  end

  it "reads the words of an address, not letters inside a word or the host" do
    with_store do |store|
      {"https://cherry.test/dashboard", "https://hotpics.test/home", "/home?referrer=%2Fx", "/blocked-dates"}.each do |to|
        login(store, headers: "Location: #{to}\r\n").should eq(FOUND), to
      end
      {"/exchange/login", "/registry/login", "/login/password", "/Account/LogOn"}.each { |path| login(store, path: path).should eq(FOUND), path }
    end
  end

  it "leaves other forms with a password alone" do
    with_store do |store|
      {"/api/settings/smtp", "/settings/email", "/api/connections/test", "/api/users", "/join", "/sessions/sudo", "/reauthenticate", "/share/abc/auth",
       "/Account/ChangePassword", "/account/register"}.each do |path|
        login(store, path: path, referer: "https://acme.test/start").should be_empty, path
      end
    end
  end

  it "says nothing of a second step, a hidden refusal or a token in another place" do
    with_store do |store|
      {"/second-factor", "/users/second_factor", "/passcode", "/security-code", "/webauthn", "/authenticator", "/u2f", "/auth/duo", "/Account/SendCode",
       "/security-questions", "/?msg=Bad+credentials", "/home?message=not+correct", "/account-disabled", "/unauthenticated", "/app#token=abc"}.each do |to|
        login(store, headers: "Location: #{to}\r\n").should be_empty, to
      end
      [%({"success":true,"data":{"requires_verification":true}}), %({"status":"success","next":"verify_code"}), %({"success":true,"second_factor_required":true}),
       %({"user":true,"authenticated":false,"status":"ok"}), %({"success":true,"data":{"loggedIn":false}}), %({"status":"ok","error":"Invalid username or password"}),
       %({"success":true,"access":"eyJhbGciOiJI"}), %({"success":true,"key":"abc"}), %({"success":true,"token":{"value":"x"}}), %({"success":true,"sessionId":"x"})].each do |answer|
        login(store, status: 200, headers: "", answer: answer).should be_empty, answer
      end
      login(store, status: 200, headers: "", answer: %({"success":true,"error":"","user":{"email_verified":true},"csrfToken":"x"})).should eq(FOUND)
      login(store, status: 204, headers: "Authorization: Bearer abc\r\n").should be_empty
      login(store, status: 204, headers: "X-Auth-Token: abc\r\n").should be_empty
    end
  end

  it "flags a sign-in that keeps the session id" do
    with_store do |store|
      login(store).should eq(FOUND)
      login(store, headers: "Location: https://acme.test/\r\nSet-Cookie: PHPSESSID=#{ID}; path=/\r\n").should eq(FOUND)
      login(store, headers: "Location: /dashboard\r\nSet-Cookie: XSRF-TOKEN=abcdefghijklmnopqrst\r\nSet-Cookie: lang=en\r\n").should eq(FOUND)
      login(store, path: "/", body: "email=a%40b.c&pwd=hunter22", referer: "https://acme.test/login").should eq(FOUND)
      login(store, path: "/users/sign_in", body: "user%5Bemail%5D=a&user%5Bpassword%5D=hunter22", referer: "https://acme.test/users/sign_in").should eq(FOUND)
      login(store, path: "/api/login", type: "application/json", body: %({"email":"a@b.c","password":"hunter22"}), status: 200, headers: "",
        answer: %({"success":true,"redirect":"/home"})).should eq(FOUND)
      login(store, cookies: "connect.sid=s%3A#{ID}.sig", status: 204, headers: "").should eq([{Gori::Store::Severity::Medium, "connect.sid"}])
    end
  end

  it "says nothing when the answer brings a new id, another login cookie or a token" do
    with_store do |store|
      login(store, headers: "Location: /dashboard\r\nSet-Cookie: PHPSESSID=0000aaaa1111bbbb2222cc; path=/\r\n").should be_empty
      login(store, cookies: "ASP.NET_SessionId=#{ID}", headers: "Location: /dashboard\r\nSet-Cookie: .ASPXAUTH=0102030405060708090A0B0C0D0E0F; HttpOnly\r\n").should be_empty
      login(store, status: 200, headers: "", answer: %({"success":true,"accessToken":"abc"})).should be_empty
    end
  end

  it "says nothing of a sign-in that failed or is not done" do
    with_store do |store|
      {"/login", "/login?error=1", "/?login=failed", "/two-factor", "/otp", "?err=1", "/session/new?msg=invalid", "/reset-password", "https://sso.acme.test/login"}.each do |to|
        login(store, headers: "Location: #{to}\r\n").should be_empty, to
      end
      login(store, path: "/", headers: "Location: /\r\n", referer: "https://acme.test/").should be_empty
      login(store, path: "/do", headers: "Location: /start\r\n", referer: "https://acme.test/start").should be_empty
      login(store, status: 200, headers: "", answer: "<html>Wrong password</html>").should be_empty
      login(store, status: 200, headers: "", answer: %({"success":false})).should be_empty
      login(store, status: 200, headers: "", answer: %({"success":true,"mfaRequired":true})).should be_empty
      login(store, status: 401, headers: "").should be_empty
      login(store, status: 307).should be_empty
    end
  end

  it "says nothing of other steps with a password, or without a session" do
    with_store do |store|
      login(store, path: "/register").should be_empty
      login(store, path: "/account/change-password").should be_empty
      login(store, body: "username=ann&password=a1b2c3&password_confirmation=a1b2c3").should be_empty
      login(store, body: "username=ann&password=").should be_empty
      login(store, body: "username=ann").should be_empty
      login(store, path: "/smtp", body: "host=x&password=hunter22").should be_empty
      login(store, cookies: "theme=dark").should be_empty
      login(store, cookies: "PHPSESSID=short").should be_empty
      login(store, cookies: "_ga=#{ID}; ai_session=#{ID}").should be_empty
    end
  end

  it "reads JSON that is served as a page, and a yes of other words" do
    with_store do |store|
      detail = ->(answer : String) do
        probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n", content_type: "text/html", body: answer, target: "/ajax/login.php",
          method: "POST", req_body: "email=a%40b.test&password=hunter22", req_headers: "Content-Type: application/x-www-form-urlencoded\r\nCookie: PHPSESSID=#{ID}\r\n")
      end
      found = ->(answer : String) { probe_check(Gori::Probe::Passive::SessionNotRotated.new, detail.call(answer)).size }
      [%({"success":true}), %({"error":false,"user":{"id":7}}), %({"status":true}), %({"user":{"id":7,"email":"a@b.test"}}),
       %({"message":"Logged in successfully"}), %({"statusCode":200,"message":"Login success"}), %({"result":"Y"})].each { |answer| {answer, found.call(answer)}.should eq({answer, 1}) }
      [%({"success":false}), %({"error":true}), %({"error":false,"otp_required":true}), "<p>success</p>", %({"status":1}), %({"user":null}), %({"message":"Login"}), %({"result":"N"})]
        .each { |answer| {answer, found.call(answer)}.should eq({answer, 0}) }
    end
  end

  it "hears a no that stands beside a yes" do
    with_store do |store|
      found = ->(answer : String) do
        detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n", content_type: "application/json", body: answer, target: "/api/login",
          method: "POST", req_body: "email=a%40b.test&password=hunter22", req_headers: "Content-Type: application/x-www-form-urlencoded\r\nCookie: PHPSESSID=#{ID}\r\n")
        probe_check(Gori::Probe::Passive::SessionNotRotated.new, detail).size
      end
      [%({"error":false,"msg":"비밀번호가 맞지 않습니다"}), %({"status":true,"msg":"아이디 또는 비밀번호를 다시 확인해 주세요"}), %({"result":"Y","loginYn":"N"}),
       %({"status":true,"data":{"login":false}}), %({"user":{"id":1,"locked":true}}), %({"user":{"exists":true}}), %({"message":"Signed in users only"}), %({"error":false,"authCode":"4f1c9a7be2d05836"})]
        .each { |answer| {answer, found.call(answer)}.should eq({answer, 0}) }
      # A right that is called a code, a list with a locked entry and a notice beside the welcome.
      [%({"result":"success","user":{"userId":"ann","authCode":"ROLE_USER"}}), %({"success":true,"boards":[{"id":1,"locked":true}]}),
       %({"success":true,"message":"로그인되었습니다. 새 공지를 확인해 주세요."})].each { |answer| {answer, found.call(answer)}.should eq({answer, 1}) }
      [%({"error":false,"msg":"로그인되었습니다"}), %({"result":"Y","loginYn":"Y"}), %({"message":"Signed in as ann"})].each { |answer| {answer, found.call(answer)}.should eq({answer, 1}) }
    end
  end

  it "wants a message that says yes, for there are too many ways to say no" do
    with_store do |store|
      said = ->(message : String) { login(store, status: 200, headers: "", answer: {success: true, message: message}.to_json) }
      ["비밀번호가 다릅니다.", "등록되지 않은 회원입니다.", "계정이 잠겼습니다", "휴면 계정입니다", "로그인이 제한되었습니다", "로그인되지 않았습니다", "정상적으로 처리되지 않았습니다", "비정상적인 접근입니다",
       "パスワードが違います", "ログインできませんでした", "密码有误", "登录不成功", "Senha inválida", "Falsches Passwort", "Anmeldung nicht erfolgreich", "Your password has expired", "Too many attempts",
       "Unknown user", "Login was not successful", "Unsuccessful login", "You must be signed in"].each { |message| said.call(message).should be_empty, message }
      ["로그인 성공", "로그인에 성공하였습니다", "환영합니다", "정상 처리되었습니다", "OK", "SUCCESS", "Logged in", "Welcome back, Ann", "Signed in as ann", "登录成功", "ログインしました", "Bienvenido",
       "Connexion réussie", "Login realizado com sucesso", "Erfolgreich angemeldet", "Hello Ann", "", "200"].each { |message| said.call(message).should eq(FOUND), message }
      # Whose account it is says more than a message.
      login(store, status: 200, headers: "", answer: %({"success":true,"user":{"id":1},"message":"Dashboard"})).should eq(FOUND)
      { %({"status":"success","result":false}) => 0, %({"status":"success","errorCode":"PWD_ERR"}) => 0, %({"status":"success","loginResult":"FAIL"}) => 0, %({"success":true,"isLogin":false}) => 0,
       %({"status":"success","errorCode":"0000"}) => 1, %({"status":"success","errorCode":0}) => 1, %({"success":true,"data":null}) => 1 }.each do |answer, count|
        login(store, status: 200, headers: "", answer: answer).size.should eq(count), answer
      end
    end
  end

  it "knows many ways to say yes, and takes what it does not know for a no" do
    with_store do |store|
      said = ->(answer : String) { login(store, status: 200, headers: "", answer: answer) }
      ["Login succeeded", "LOGGED_IN", "loginOk", "Done", "Authorized", "Redirecting...", "No error", "NORMAL SERVICE.", "로그인이 되었습니다", "인증되었습니다", "안녕하세요 앤님", "메인 페이지로 이동합니다", "오류 없음",
       "正常終了", "ログイン完了", "おかえりなさい", "已登录", "验证通过", "您好", "Vous êtes connecté", "Bonjour Ann", "Eingeloggt", "Sesión iniciada", "Login efetuado", "Accesso effettuato", "Zalogowano",
       "Вход выполнен", "Giriş yapıldı", "Selamat datang", "S0000"].each { |message| said.call({success: true, message: message}.to_json).should eq(FOUND), message }
      ["Outside of working hours", "Session timed out", "Email unverified", "Logged in elsewhere", "OK, but your password has expired", "You are not yet logged in", "Welcome! Please activate your account",
       "퇴사한 직원입니다", "접근 권한 없음", "다른 곳에서 로그인됨", "이메일 인증 완료 후 이용해 주세요", "휴면 처리되었습니다", "IDが間違っています", "ログインに成功しませんでした", "未登录成功", "账号异常", "Compte désactivé",
       "Sie sind nicht angemeldet", "Giriş başarısız", "Доступ запрещен"].each { |message| said.call({success: true, message: message}.to_json).should be_empty, message }
    end
  end

  it "reads the message of the envelope, its codes and who was let in" do
    with_store do |store|
      { %({"success":true,"notice":{"message":"Maintenance at 2"}}) => 1, %({"success":true,"data":{"id":1,"popup":[{"message":"New year sale"}]}}) => 1, %({"success":true,"message":"Go","redirectUrl":"/main"}) => 1,
       %({"success":true,"message":"Go","redirectUrl":"/login"}) => 0, %({"success":true,"message":"Go","data":{"userId":"ann"}}) => 1, %({"success":true,"result":{"message":"휴면 계정입니다"}}) => 0,
       %({"success":true,"errorCode":200,"message":"success"}) => 1, %({"success":true,"errorCode":"NO_ERROR"}) => 1, %({"success":true,"errCode":"S0000"}) => 1, %({"success":true,"errorCode":"E1001"}) => 0,
       %({"success":true,"data":{"name":"Ann","paymentStatus":"failed"}}) => 1, %({"success":true,"data":false,"message":"login success"}) => 1, %({"success":true,"data":false}) => 0,
      }.each { |answer, count| login(store, status: 200, headers: "", answer: answer).size.should eq(count), answer }
    end
  end
end
