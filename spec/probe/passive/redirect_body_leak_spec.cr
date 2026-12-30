require "../../spec_helper"
require "../../support/probe_harness"

private TEXT = "<p>" + "Customer orders waiting for review by the finance team today. " * 10 + "</p>"

private def leaks(store, body : String, *, status = 302, location : String? = "/login", ct = "text/html") : Array({Gori::Store::Severity, String?})
  head = "HTTP/1.1 #{status} Found\r\nContent-Type: #{ct}\r\n#{location ? "Location: #{location}\r\n" : ""}\r\n"
  detail = probe_capture_flow(store, head, status: status, content_type: ct, body: body, target: "/admin")
  probe_check(Gori::Probe::Passive::RedirectBodyLeak.new, detail).map { |d| {d.severity, d.evidence} }
end

private def page(inner : String) : String
  "<html><head><title>Admin</title><style>a{color:red}</style></head><body>#{inner}</body></html>"
end

describe Gori::Probe::Passive::RedirectBodyLeak do
  it "flags an admin page behind a redirect to the sign-in page" do
    with_store do |store|
      leaks(store, page("<table><tr><td>1</td></tr></table><form action='/admin/save'></form>#{TEXT}"))
        .should eq([{Gori::Store::Severity::Medium, "302 to /login with a page (form and table)"}])
      leaks(store, page("<table></table>#{TEXT}"), location: "https://acme.test/users/sign_in?next=%2Fadmin")
        .should eq([{Gori::Store::Severity::Medium, "302 to /users/sign_in with a page (table)"}])
    end
  end

  it "is Low when the redirect goes elsewhere" do
    with_store do |store|
      nav = (1..6).join { |i| %(<a href="/section/#{i}">Section #{i}</a>) }
      leaks(store, page(nav + TEXT), location: "/dashboard/home", status: 303)
        .should eq([{Gori::Store::Severity::Low, "303 to /dashboard/home with a page (links)"}])
    end
  end

  it "flags a JSON record behind a redirect" do
    with_store do |store|
      record = "{" + (1..20).join(",") { |i| %("field_#{i}":"value number #{i} of the record") } + "}"
      leaks(store, record, ct: "application/json").should eq([{Gori::Store::Severity::Medium, "302 to /login with a JSON record"}])
    end
  end

  it "leaves the notice a framework writes" do
    with_store do |store|
      styled = page(%(<div class="card"><h1>Redirecting</h1><p>If you are not redirected <a href="/login">click here</a>.</p></div>))
      long_target = "/login?next=" + "%2Fadmin" * 200
      {"Found. Redirecting to /login",
       "<html><head><title>302 Found</title></head><body><center><h1>302 Found</h1></center><hr><center>nginx</center></body></html>" + "<!-- padding -->" * 40,
       styled + "<style>" + "a{color:red}" * 200 + "</style>",
       page("<script>" + "var orders = 1; " * 200 + "</script>"),
       %(<html><head><meta http-equiv="refresh" content="0;url='#{long_target}'" /></head><body>Redirecting to <a href="#{long_target}">#{long_target}</a>.</body></html>),
      }.each { |body| leaks(store, body).should be_empty, body[0, 60] }
    end
  end

  it "leaves a body that is itself the sign-in form, text without structure, and other statuses" do
    with_store do |store|
      leaks(store, page("<form><input type=\"password\" name=\"p\"></form><table></table>#{TEXT}")).should be_empty
      leaks(store, page(TEXT)).should be_empty
      leaks(store, page("<table></table>#{TEXT}"), status: 200).should be_empty
      leaks(store, page("<table></table>#{TEXT}"), status: 304).should be_empty
      leaks(store, page("<table></table>#{TEXT}"), location: nil).should be_empty
    end
  end

  it "reads a page in a language that writes no spaces" do
    with_store do |store|
      leaks(store, page("<table></table><p>" + "本日の注文一覧を確認してください" * 14 + "</p>")).size.should eq(1)
    end
  end

  it "judges the target, not an address inside its query" do
    with_store do |store|
      body = page("<table></table>#{TEXT}")
      leaks(store, body, location: "/login?next=https://acme.test/admin")
        .should eq([{Gori::Store::Severity::Medium, "302 to /login with a page (table)"}])
      leaks(store, body, location: "index.php?page=login")
        .should eq([{Gori::Store::Severity::Medium, "302 to index.php with a page (table)"}])
    end
  end

  it "flags the user list whose page also holds the form that adds one" do
    with_store do |store|
      rows = (1..8).join { |i| "<tr><td>#{i}</td><td>user#{i}@acme.test</td></tr>" }
      leaks(store, page("<table>#{rows}</table><form><input type='password' name='new'></form>#{TEXT}"), location: "login.php")
        .should eq([{Gori::Store::Severity::Medium, "302 to login.php with a page (form and table)"}])
    end
  end

  it "leaves a sign-in page with no password field, and a REST answer" do
    with_store do |store|
      sso = "<html><head><title>Sign in - Acme</title></head><body><form><button>Continue with SSO</button></form>#{TEXT}</body></html>"
      leaks(store, sso).should be_empty
      job = "{" + (1..20).join(",") { |i| %("field_#{i}":"value number #{i} of the job state") } + "}"
      leaks(store, job, status: 303, location: "/jobs/7/result", ct: "application/json").should be_empty
    end
  end

  # A page of data with a box to sign in with.
  it "does not take a small sign-in heading for the page when a table of data stands beside it" do
    with_store do |store|
      box = "<div class='modal'><h2>Sign in</h2></div>"
      rows = (1..8).map { |i| "<tr><td>#{i}</td><td>Administrator</td></tr>" }.join
      leaks(store, page("<h1>Users</h1><table>#{rows}</table>#{box}#{TEXT}")).map(&.[0]).should eq([Gori::Store::Severity::Medium])
      leaks(store, page("<form action='/x'></form>#{box}#{TEXT}")).should be_empty
      leaks(store, page("<h1>Sign in</h1><table>#{rows}</table>#{TEXT}")).should be_empty
    end
  end

  it "flags a list of small JSON records" do
    with_store do |store|
      list = "[" + (1..50).join(",") { |i| %({"id":#{i},"email":"u#{i}@acme.test","role":"user"}) } + "]"
      leaks(store, list, ct: "application/json").size.should eq(1)
    end
  end

  it "says nothing about a small JSON body, and never quotes one" do
    with_store do |store|
      small = %({"code":"login_required","detail":"#{"x" * 600}"})
      leaks(store, small, ct: "application/json").should be_empty
      error = %({"timestamp":"t","status":302,"error":"Found",) + (1..12).join(",") { |i| %("k#{i}":"#{"v" * 50}") } + "}"
      leaks(store, error, ct: "application/json").should be_empty
    end
  end

  it "flags a page of a signed-in user that asks for a password" do
    with_store do |store|
      nav = (1..12).join { |i| %(<a href="/admin/#{i}">Item #{i}</a>) }
      {"<form><input type=password name=p><input type=password name=confirm></form>",
       "#{nav}<form><input name=smtp_host><input type=password name=smtp_pass></form>",
       "<h2>Last login: yesterday</h2><table></table>", "<h1>Login history</h1><table></table>"}.each do |inner|
        leaks(store, page(inner + TEXT)).size.should eq(1), inner
      end
      links = (1..12).map { |i| "<a href='/p#{i}'>#{i}</a>" }.join
      {"<h2>Sign in</h2><h1>Sign in to Acme</h1>#{links}", "<h2>로그인</h2>#{links}<form><input type=password name=p></form>",
       "<h1>로그인</h1><form></form>", "<h2>Sign in to your account</h2><form></form>", "<form><input type=password name=p></form>"}.each do |inner|
        leaks(store, page(inner + TEXT)).should be_empty, inner
      end
    end
  end

  it "tells a sign-in heading in another language from a word like it" do
    with_store do |store|
      {"Входящие", "Anmeldungen", "로그인 기록", "Dernière connexion : hier", "登录日志"}.each do |heading|
        leaks(store, page("<h1>#{heading}</h1><table></table>#{TEXT}")).size.should eq(1), heading
      end
      {"Вход в систему", "Anmelden bei Acme", "로그인하세요", "Connexion à votre compte", "登录"}.each do |heading|
        leaks(store, page("<h1>#{heading}</h1><form></form>#{TEXT}")).should be_empty, heading
      end
    end
  end

  it "flags a page whose forms post to the front controller it redirects to" do
    with_store do |store|
      leaks(store, page(%(<form action="index.php"></form><table></table>#{TEXT})), location: "index.php")
        .should eq([{Gori::Store::Severity::Low, "302 to index.php with a page (form and table)"}])
    end
  end

  it "stays cheap on a hostile body" do
    with_store do |store|
      {"<script>" * 8_000, "<!--" * 16_000, "<style " * 9_000, "<a " * 20_000, "<a href=" * 8_000, "< " * 32_000,
       "<script><" * 7_000}.each do |body|
        head = "HTTP/1.1 302 Found\r\nContent-Type: text/html\r\nLocation: /login\r\n\r\n"
        detail = probe_capture_flow(store, head, status: 302, content_type: "text/html", body: body)
        took = Time.measure { probe_check(Gori::Probe::Passive::RedirectBodyLeak.new, detail) }
        took.should be < 200.milliseconds, body[0, 10]
      end
    end
  end

  it "leaves the passwordless page the redirect leads to" do
    with_store do |store|
      leaks(store, page(%(<form action="/login"><input type="email" name="e"></form>#{TEXT}))).should be_empty
      sso = %(<h1>Sign in to Acme</h1>) + (1..5).join { |i| %(<a href="/auth/#{i}">Provider #{i}</a>) }
      leaks(store, page(sso + TEXT)).should be_empty
    end
  end

  it "knows the sign-in page of more languages" do
    with_store do |store|
      links = (0...14).join { |i| %(<li><a href="/p#{i}">Link #{i}</a> some words here to read on</li>) }
      page = ->(title : String) { probe_analyze(store, resp_head: "HTTP/1.1 302 Found\r\nContent-Type: text/html\r\nLocation: /auth/login\r\n\r\n", status: 302, target: "/account",
        body: "<html><head><title>#{title}</title></head><body><h1>#{title}</h1><ul>#{links}</ul>#{"word " * 60}</body></html>").count(&.code.==("redirect_body_leak")) }
      page.call("Orders").should eq(1)
      {"Entrar", "Accedi", "Inloggen", "Zaloguj się", "Giriş Yap", "Войти", "Đăng nhập", "Masuk", "Logga in"}.each { |title| page.call(title).should eq(0), title }
    end
  end

  it "tells the word for a sign-in from a page of what came in, and from a history of logins" do
    with_store do |store|
      links = (0...14).join { |i| %(<li><a href="/p#{i}">Link #{i}</a> some words here to read on</li>) }
      page = ->(title : String) { probe_analyze(store, resp_head: "HTTP/1.1 302 Found\r\nContent-Type: text/html\r\nLocation: /auth/login\r\n\r\n", status: 302, target: "/account",
        body: "<html><head><title>#{title}</title></head><body><ul>#{links}</ul>#{"word " * 60}</body></html>").count(&.code.==("redirect_body_leak")) }
      {"Data Barang Masuk", "Surat Masuk", "Depo Giriş", "Stok Giriş İşlemleri", "Entrar em contato", "Lịch sử đăng nhập", "Quản lý đăng nhập", "Laatst inloggen", "Historique de connexion"}.each { |title| page.call(title).should eq(1), title }
      {"Masuk ke akun Anda", "Toko | Masuk", "Silakan Masuk", "Admin - Giriş Yap", "Entrar no sistema", "Page de connexion", "Connexion à votre compte"}.each { |title| page.call(title).should eq(0), title }
    end
  end
end
