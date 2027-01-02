require "../../spec_helper"

# --- file-local harness (mirrors spec/probe_spec.cr's private with_store/capture_flow) ---

private def capture_flow(store, *, scheme = "http", host = "shop.acme.test",
                         method = "POST", target = "/login",
                         req_content_type : String? = "application/x-www-form-urlencoded",
                         req_body : String? = nil,
                         content_type : String? = "text/html",
                         status : Int32 = 200,
                         state = Gori::Store::FlowState::Complete,
                         body : String? = nil) : Gori::Store::FlowDetail
  head = String.build do |io|
    io << method << " " << target << " HTTP/1.1\r\nHost: " << host << "\r\n"
    io << "Content-Type: " << req_content_type << "\r\n" if req_content_type
    io << "\r\n"
  end
  req = Gori::Store::CapturedRequest.new(
    created_at: 1_000_i64, scheme: scheme, host: host, port: scheme == "http" ? 80 : 443,
    method: method, target: target, http_version: "HTTP/1.1", head: head.to_slice,
    body: req_body.try(&.to_slice), source: Gori::FlowSource::Kind::Proxy)
  id = store.insert_flow(req)
  store.update_response(Gori::Store::CapturedResponse.new(
    flow_id: id, status: status,
    head: "HTTP/1.1 #{status}\r\nContent-Type: #{content_type}\r\n\r\n".to_slice,
    body: body.try(&.to_slice), reason: "OK", content_type: content_type, duration_us: 1_i64, state: state))
  store.get_flow(id).not_nil!
end

private def dets(store, **kw) : Array(Gori::Probe::Detection)
  Gori::Probe::Passive.analyze(capture_flow(store, **kw))
    .select { |d| d.code.in?("cleartext_credentials", "cleartext_password_form", "cleartext_saml_assertion") }
end

private SAML_BEARER = <<-XML
  <sp:Response xmlns:sp="urn:oasis:names:tc:SAML:2.0:protocol" Version="2.0" ID="_response"
               IssueInstant="2026-11-19T00:00:00Z">
    <sp:Status><sp:StatusCode Value="urn:oasis:names:tc:SAML:2.0:status:Success"/></sp:Status>
    <Assertion xmlns="urn:oasis:names:tc:SAML:2.0:assertion" Version="2.0" ID="_assertion"
               IssueInstant="2026-11-19T00:00:00Z">
      <Issuer>https://issuer.example.test/metadata</Issuer>
      <Subject>
        <NameID>example-identity</NameID>
        <SubjectConfirmation Method="urn:oasis:names:tc:SAML:2.0:cm:bearer"/>
      </Subject>
    </Assertion>
  </sp:Response>
  XML

private def saml_form(xml : String = SAML_BEARER, *, name = "SAMLResponse", binding = :post) : String
  "#{name}=#{Gori::Saml.encode_value(xml, binding)}"
end

describe Gori::Probe::Passive::CleartextCredentials do
  it "flags a form-encoded password submitted over http" do
    with_store do |store|
      found = dets(store, req_body: "user=alice&password=hunter2&remember=1")
      creds = found.select { |d| d.code == "cleartext_credentials" }
      creds.size.should eq(1)
      creds[0].severity.should eq(Gori::Store::Severity::High)
      creds[0].category.should eq(Gori::Probe::Category::HEADERS)
      creds[0].evidence.should eq("password") # the NAME, never the value
    end
  end

  # The per-byte `(?:[^"\\]|\\.)+` value pattern hit PCRE2's JIT stack limit near 60 KB,
  # inside the passive body cap, and the finding was lost to a debug log line.
  it "flags a JSON password member with a ~60 KB value" do
    with_store do |store|
      found = dets(store, req_content_type: "application/json",
        req_body: %({"password":"#{"a" * 60_000}"}))
      found.count { |d| d.code == "cleartext_credentials" }.should eq(1)
    end
  end

  it "normalises punctuated and suffixed parameter names" do
    with_store do |store|
      dets(store, req_body: "user%5Bpassword%5D=hunter2").any?(&.code.== "cleartext_credentials").should be_true
      dets(store, req_body: "confirm-password=hunter2").any?(&.code.== "cleartext_credentials").should be_true
      dets(store, req_body: "client_secret=s3cr3t").any?(&.code.== "cleartext_credentials").should be_true
    end
  end

  # Django's stock forms, WordPress, Drupal and ASP.NET.
  it "reads the numbered and `…pass` names frameworks use" do
    with_store do |store|
      form = ->(name : String) { dets(store, req_body: "#{name}=hunter2").any?(&.code.== "cleartext_credentials") }
      ["password1", "new_password2", "pass1", "pass%5Bpass1%5D", "user_pass", "ctl00%24Main%24txtPass"].each do |name|
        {name, form.call(name)}.should eq({name, true})
      end
      ["bypass", "compass", "boarding_pass", "password_hint", "pass_count", "password12"].each do |name|
        {name, form.call(name)}.should eq({name, false})
      end
      json = ->(name : String) do
        dets(store, req_content_type: "application/json", req_body: %({"#{name}":"hunter2"}))
          .any?(&.code.== "cleartext_credentials")
      end
      json.call("password1").should be_true
      json.call("userPass").should be_true
      json.call("bypass").should be_false
    end
  end

  # `pw` alone is a page width as often; `id=…&pw=…` is how a Korean login form spells itself.
  it "reads `pw` beside a login name, and `pswd` anywhere" do
    with_store do |store|
      form = ->(body : String) { {body, dets(store, req_body: body).any?(&.code.== "cleartext_credentials")} }
      json = ->(body : String) { {body, dets(store, req_content_type: "application/json", req_body: body).any?(&.code.== "cleartext_credentials")} }
      ["id=alice&pw=hunter2", "mb_id=alice&mb_password=hunter2", "userPw=hunter2", "pswd=hunter2",
       "update_password=Tiger%2123", "reset_password=hunter2"].each { |b| form.call(b).should eq({b, true}) }
      ["pw=1280&ph=720", "pwa=1", "forgot_password=Send", "change_password=Change+password", "reset_password=1"].each { |b| form.call(b).should eq({b, false}) }
      [%({"loginId":"alice","pw":"hunter2"}), %({"user_id":"alice","pw":"hunter2"}), %({"mem-id" : "alice","pw":"hunter2"}), %({"userPw":"hunter2"})].each { |b| json.call(b).should eq({b, true}) }
      %({"pw":"1280","ph":"720"}).try { |b| json.call(b).should eq({b, false}) }
    end
  end

  it "does not flag a value the page masked" do
    with_store do |store|
      dets(store, req_body: "password=********").should be_empty
      dets(store, req_content_type: "application/json", req_body: %({"password":"••••••••"})).should be_empty
      dets(store, req_body: "password=***x").size.should eq(1)
    end
  end

  it "flags a JSON password member" do
    with_store do |store|
      found = dets(store, req_content_type: "application/json",
        req_body: %({"email":"a@b.test","password":"hunter2"}))
      found.count { |d| d.code == "cleartext_credentials" }.should eq(1)
    end
  end

  it "chooses the password parser from the media type, not its parameters" do
    with_store do |store|
      form = dets(store, req_content_type: "application/x-www-form-urlencoded; profile=application/json",
        req_body: "user=alice&password=hunter2")
      form.count(&.code.== "cleartext_credentials").should eq(1)
      json = dets(store, req_content_type: "application/json; profile=multipart/form-data",
        req_body: %({"password":"hunter2"}))
      json.count(&.code.== "cleartext_credentials").should eq(1)
    end
  end

  it "continues past JSON UI state and covers exact client-secret names" do
    with_store do |store|
      dets(store, req_content_type: "application/json",
        req_body: %({"showPassword":"false","password":"hunter2"}))
        .count(&.code.== "cleartext_credentials").should eq(1)
      dets(store, req_content_type: "application/json",
        req_body: %({"client_secret":"s3cr3t"}))
        .count(&.code.== "cleartext_credentials").should eq(1)
      dets(store, req_content_type: "application/json",
        req_body: %({"apiKey":"s3cr3t"}))
        .count(&.code.== "cleartext_credentials").should eq(1)
    end
  end

  it "does not flag UI state carried under a password-ish name" do
    with_store do |store|
      dets(store, req_body: "showPassword=false&password=").should be_empty
      # An unquoted JSON boolean never matches the "…" value pattern to begin with.
      dets(store, req_content_type: "application/json",
        req_body: %({"showPassword":false})).should be_empty
      # A boolean a serialiser wrote as a QUOTED string is screened by NON_SECRET_VALUES, the
      # same as the form-encoded path — otherwise `"showPassword":"false"` reads as a High
      # cleartext password.
      dets(store, req_content_type: "application/json",
        req_body: %({"showPassword":"false"})).should be_empty
      # …but a real quoted secret under the very same key is still flagged (the screen is the
      # value, not the name).
      dets(store, req_content_type: "application/json",
        req_body: %({"showPassword":"hunter2"})).any?(&.code.== "cleartext_credentials").should be_true
    end
  end

  it "does not flag a password_hint field" do
    with_store do |store|
      dets(store, req_body: "password_hint=my+first+pet").should be_empty
    end
  end

  it "leaves HTTPS alone" do
    with_store do |store|
      dets(store, scheme: "https", req_body: "password=hunter2",
        body: %(<form><input type="password" name="password"></form>)).should be_empty
    end
  end

  it "leaves a loopback origin alone (a browser trusts it)" do
    with_store do |store|
      dets(store, host: "localhost", req_body: "password=hunter2").should be_empty
      dets(store, host: "127.0.0.1", req_body: "password=hunter2").should be_empty
      dets(store, host: "127.0.0.2", req_body: "password=hunter2").should be_empty
      dets(store, host: "127.attacker.test", req_body: "password=hunter2")
        .any?(&.code.==("cleartext_credentials")).should be_true
    end
  end

  it "flags a password input served over http" do
    with_store do |store|
      found = dets(store, method: "GET", target: "/login", req_content_type: nil,
        body: %(<form action="https://shop.acme.test/login"><input type="password" name="pw"></form>))
      form = found.select { |d| d.code == "cleartext_password_form" }
      form.size.should eq(1)
      form[0].severity.should eq(Gori::Store::Severity::Medium)
    end
  end

  it "does not read a data-type attribute as an input type" do
    with_store do |store|
      dets(store, method: "GET", req_content_type: nil,
        body: %(<div data-type="password">enter your password</div>)).should be_empty
    end
  end

  it "does not treat commented-out password fields as rendered login forms" do
    with_store do |store|
      ["<!-- <input type=\"password\" name=\"pw\"> -->",
       "<!-- <input type=\"password\" name=\"pw\">"].each do |body|
        dets(store, method: "GET", req_content_type: nil, body: body).should be_empty
      end
      dets(store, method: "GET", req_content_type: nil,
        body: "<!-- example --> <input type=\"password\" name=\"pw\">").should_not be_empty
    end
  end

  it "does not parse multipart bodies (an empty field is not a transmitted password)" do
    with_store do |store|
      body = "--x\r\nContent-Disposition: form-data; name=\"password\"\r\n\r\n\r\n--x--\r\n"
      dets(store, req_content_type: "multipart/form-data; boundary=x", req_body: body).should be_empty
    end
  end

  it "reports the SAML assertion crossing cleartext without asserting authentication succeeded" do
    with_store do |store|
      detail = capture_flow(store, status: 403,
        target: "http://shop.acme.test/sso/acs/path-secret?flag=query-secret",
        req_body: "RelayState=relay-secret&#{saml_form(name: "SAML%52esponse")}",
        req_content_type: "Application/X-WWW-Form-Urlencoded; charset=UTF-8")
      hit = Gori::Probe::Passive.analyze(detail).find!(&.code.==("cleartext_saml_assertion"))
      hit.severity.should eq(Gori::Store::Severity::High)
      hit.category.should eq(Gori::Probe::Category::HEADERS)
      hit.flow_id.should eq(detail.row.id)
      hit.url.should eq("http://shop.acme.test/")
      hit.evidence.should eq("SAMLResponse (HTTP-POST, bearer subject confirmation)")
    end
  end

  it "requires the captured POST's form field over non-loopback cleartext HTTP" do
    with_store do |store|
      form = saml_form
      dets(store, req_body: form).count(&.code.==("cleartext_saml_assertion")).should eq(1)
      dets(store, req_body: form, scheme: "https").should be_empty
      dets(store, req_body: form, host: "127.0.0.1").should be_empty
      dets(store, req_body: form, host: "local.localhost").should be_empty
      dets(store, req_body: form, method: "GET").should be_empty
      dets(store, req_body: form, req_content_type: "application/json").should be_empty
      dets(store, req_body: form, status: 0, state: Gori::Store::FlowState::Aborted).should be_empty
      dets(store, target: "/sso/acs?#{form}").should be_empty
      dets(store, req_body: saml_form(name: "SAMLRequest")).should be_empty
      dets(store, req_body: "note=#{form}").should be_empty
      dets(store, req_body: saml_form(binding: :redirect)).should be_empty
    end
  end

  it "requires a namespaced assertion and bearer method within a SAML protocol response" do
    with_store do |store|
      [
        "<sample>#{SAML_BEARER}</sample>",
        SAML_BEARER.sub("SAML:2.0:protocol", "SAML:1.0:protocol"),
        SAML_BEARER.sub("SAML:2.0:assertion", "SAML:1.0:assertion"),
        SAML_BEARER.sub(%( ID="_response"), ""),
        SAML_BEARER.sub(%( ID="_assertion"), ""),
        SAML_BEARER.sub("<Issuer>https://issuer.example.test/metadata</Issuer>", ""),
        SAML_BEARER.sub("cm:bearer", "cm:holder-of-key"),
        SAML_BEARER.sub(%(Method="), %(sp:Method=")),
        SAML_BEARER.sub("<Subject>", "<Advice><Subject>").sub("</Subject>", "</Subject></Advice>"),
        SAML_BEARER.gsub("Assertion", "EncryptedAssertion"),
        SAML_BEARER.sub("</sp:Response>", ""),
        "<!DOCTYPE sp:Response>#{SAML_BEARER}",
      ].each do |xml|
        dets(store, req_body: saml_form(xml)).should be_empty
      end
      dets(store, req_body: "SAMLResponse=%21invalid").should be_empty
    end
  end

  it "skips a form beyond the passive body budget" do
    with_store do |store|
      body = "#{saml_form}&padding=#{"x" * 65_536}"
      dets(store, req_body: body).should be_empty
    end
  end

  it "reads a JSON login sent as text/plain or with no type at all" do
    with_store do |store|
      {"text/plain;charset=UTF-8", nil}.each do |ct|
        dets(store, req_content_type: ct, req_body: %({"user":"a","password":"hunter22"}))
          .map(&.code).should contain("cleartext_credentials")
      end
      dets(store, req_content_type: "text/plain", req_body: "password reset {now}").map(&.code)
        .should_not contain("cleartext_credentials")
    end
  end

  it "goes by the first byte of a JSON or XML body that is labelled a form" do
    with_store do |store|
      found = ->(body : String) { dets(store, req_body: body).map(&.evidence) }
      found.call(%({"username":"kim","password":"hunter2!A"})).should eq(["password"])
      found.call(%([{"variables":{"password":"hunter2!A"}}])).should eq(["password"])
      found.call("<login><password>hunter2!A</password></login>").should eq(["password"])
      found.call("[user]=kim&[password]=hunter2!A").should eq(["[password]"])
      found.call(%({"username":"kim"})).should be_empty
    end
  end

  it "reads a name that ends in a `pw` of its own, beside who signs in" do
    with_store do |store|
      found = ->(body : String) { dets(store, req_body: body).map(&.evidence) }
      found.call("empNo=1024&empPw=hunter2%21").should eq(["empPw"])
      found.call("cust_id=1024&cust_pw=hunter2%21").should eq(["cust_pw"])
      found.call("CUST_ID=1024&CUST_PW=hunter2%21").should eq(["CUST_PW"])
      dets(store, req_content_type: "application/json", req_body: %({"empNo":"1024","empPw":"hunter2!"})).map(&.evidence).should eq(["empPw"])
      ["maxPw=1280&maxPh=720", "max_pw=1280", "id=7&viewpw=1280x"].each { |body| {body, found.call(body)}.should eq({body, [] of String?}) }
    end
  end

  it "reads a password in an XML body, and not its digest or its settings" do
    with_store do |store|
      name = ->(body : String) { dets(store, req_content_type: "text/xml; charset=utf-8", req_body: body).map(&.evidence) }
      name.call(%(<?xml version="1.0"?><Login><User>kim</User><Password>hunter2</Password></Login>)).should eq(["Password"])
      name.call(%(<s:Envelope><wsse:Password Type="http://docs.oasis-open.org/x#PasswordText">hunter2</wsse:Password></s:Envelope>)).should eq(["Password"])
      name.call("<r><userid><![CDATA[kim]]></userid><password><![CDATA[hunter2!A]]></password></r>").should eq(["password"])
      name.call("<r><password><![CDATA[]]></password></r>").should be_empty
      [%(<wsse:Password Type="http://docs.oasis-open.org/x#PasswordDigest">9f8e7d==</wsse:Password>), "<Password></Password>", "<Password/>",
       "<PasswordPolicy>strong</PasswordPolicy>", "<showPassword>false</showPassword>", "<bypass>yes please</bypass>"].each do |body|
        {body, name.call("<a>#{body}</a>")}.should eq({body, [] of String?})
      end
    end
  end

  it "knows the password field of a login form in other languages" do
    with_store do |store|
      %w[senha contrasena mot_de_passe mdp passwort kennwort wachtwoord].each do |name|
        dets(store, req_body: "usuario=kim&#{name}=hunter2").map(&.evidence).should eq([name])
      end
    end
  end

  it "takes a word under a name that says what a page does for a button, in JSON as in a form" do
    with_store do |store|
      dets(store, req_content_type: "application/json", req_body: %({"forgotPassword":"clicked"})).should be_empty
      dets(store, req_content_type: "application/json", req_body: %({"forgotPassword":"clicked","password":"hunter2"})).size.should eq(1)
    end
  end

  it "asks once whether a body of ten thousand pw fields is a login" do
    with_store do |store|
      form = "pw=abcde&" * 7_000
      json = "{#{%("pw":"abcde",) * 5_000}\"x\":1}"
      Time.measure { dets(store, req_body: form).should be_empty }.should be < 500.milliseconds
      Time.measure { dets(store, req_body: json, req_content_type: "application/json").should be_empty }.should be < 500.milliseconds
      dets(store, req_body: "id=kim&#{form}").map(&.code).should eq(["cleartext_credentials"])
    end
  end

  it "reads the password of a multipart form, a GraphQL query and a blog's XML-RPC" do
    with_store do |store|
      part = ->(name : String, value : String) { "--x\r\nContent-Disposition: form-data; name=\"#{name}\"\r\n\r\n#{value}\r\n" }
      found = ->(type : String, body : String) { dets(store, req_content_type: type, req_body: body).map(&.code) }
      form = "multipart/form-data; boundary=x"
      found.call(form, part.call("username", "alice") + part.call("password", "Summer2026!") + "--x--\r\n").should eq(["cleartext_credentials"])
      found.call(form, part.call("username", "") + part.call("password", "") + "--x--\r\n").should be_empty
      found.call(form, "--x\r\nContent-Disposition: form-data; name=\"password\"; filename=\"a.txt\"\r\n\r\nSummer2026!\r\n--x--\r\n").should be_empty
      found.call("application/json", %({"query":"mutation{login(email:\\"a@b.test\\",password:\\"Summer2026!\\"){t}}"})).should eq(["cleartext_credentials"])
      found.call("application/json", %({"query":"mutation($p:String!){login(password:$p){t}}","variables":{}})).should be_empty
      call = ->(name : String) { "<methodCall><methodName>#{name}</methodName><params><param><value>alice</value></param><param><value>Summer2026!</value></param></params></methodCall>" }
      found.call("text/xml", call.call("wp.getUsersBlogs")).should eq(["cleartext_credentials"])
      found.call("text/xml", call.call("system.multicall")).should be_empty
    end
  end

  it "reads the argument of a GraphQL query and not the code a comment quotes" do
    with_store do |store|
      sent = ->(json : String) {
        probe_analyze(store, scheme: "http", resp_head: "HTTP/1.1 200 OK\r\n\r\n", method: "POST", req_headers: "Content-Type: application/json\r\n",
          req_body: json).any?(&.code.==("cleartext_credentials"))
      }
      sent.call(%({"query":"mutation{login(user:\\"a\\",password:\\"Str0ng!pw\\"){id}}"})).should be_true
      sent.call(%({"comment":"Use connect(user: \\"app\\", password: \\"Str0ng!pw\\") as told"})).should be_false
    end
  end

  it "knows more names of a password, and a post that only its writer reads" do
    with_store do |store|
      {"uname=ann&psw=Xy12345", "username=ann&passwrd=Xy12345"}
        .each { |body| dets(store, req_body: body).map(&.code).should eq(["cleartext_credentials"]), body }
      {"subject=x&secret=secret&content=hi", "subject=x&secret=Y&content=hi"}.each { |body| dets(store, target: "/board/write", req_body: body).should be_empty, body }
      dets(store, req_body: "client_id=a&secret=Xy12345abcd").map(&.code).should eq(["cleartext_credentials"])
    end
  end

  it "rates a password Low that the page encrypted with RSA, and no hash of one" do
    with_store do |store|
      block = Random.new(1).random_bytes(256)
      encoded = Base64.strict_encode(block)
      {block.hexstring, block[0, 128].hexstring, URI.encode_www_form(encoded), Base64.urlsafe_encode(block, padding: false), URI.encode_www_form(Base64.strict_encode(block[0, 128]))}
        .each { |value| dets(store, req_body: "userid=kim&passwd=#{value}").map { |d| {d.code, d.severity.to_s, d.evidence} }.should eq([{"cleartext_credentials", "Low", "passwd"}]), value }
      {block[0, 64].hexstring, block[0, 32].hexstring, block[0, 16].hexstring, encoded[0, 340], "Str0ng!pw" * 38}
        .each { |value| dets(store, req_body: "userid=kim&passwd=#{value}").map(&.severity.to_s).should eq(["High"]), value }
      # One that is not encrypted goes first, wherever it stands, and a client secret is as long as a block.
      {"userid=kim&encPw=#{block.hexstring}&password=Xy12345" => {"High", "password"}, "client_id=a&client_secret=#{block[0, 128].hexstring}" => {"High", "client_secret"},
       "userid=kim&password=#{block.hexstring}&api_secret=#{block.hexstring}" => {"High", "api_secret"}}
        .each { |sent, found| dets(store, req_body: sent).map { |d| {d.severity.to_s, d.evidence} }.should eq([found]), sent }
      {"application/json" => %({"user":"kim","password":"%s"}), "text/xml" => "<Login><Password>%s</Password></Login>"}.each do |type, form|
        {Base64.strict_encode(block[0, 128]) => ["Low"], "Xy12345" => ["High"]}
          .each { |value, found| dets(store, req_content_type: type, req_body: form % value).map(&.severity.to_s).should eq(found), type }
      end
    end
  end
end
