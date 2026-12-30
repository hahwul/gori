require "../../spec_helper"
require "../../support/probe_harness"

private LOW    = Gori::Store::Severity::Low
private MEDIUM = Gori::Store::Severity::Medium

private def fields(store, html : String, *, status = 200, req_body : String? = nil, target = "/settings")
  detail = probe_capture_flow(store, "HTTP/1.1 #{status} OK\r\nContent-Type: text/html\r\n\r\n", status: status, body: html, target: target,
    method: req_body ? "POST" : "GET", req_body: req_body, req_headers: req_body ? "Content-Type: application/x-www-form-urlencoded\r\n" : "")
  probe_check(Gori::Probe::Passive::PasswordValueInForm.new, detail).map { |d| {d.severity, d.evidence} }
end

describe Gori::Probe::Passive::PasswordValueInForm do
  it "leaves a sealed value, a slot and a call to type one in Korean, Japanese and Chinese alone" do
    with_store do |store|
      {"ENC(G6N718UuyPE5bHyWKyuLQSm02auQPUtm)", "%%PASSWORD%%", "UNCHANGED_PASSWORD", "비밀번호를 입력하세요", "새 비밀번호 입력", "パスワードを入力してください", "请输入密码", "請輸入新密碼"}.each do |value|
        fields(store, %(<input type="password" name="p" value="#{value}">)).should be_empty, value
      end
      {"encore(1)", "100%safe", "unchanged_password9", "비밀번호1234"}.each do |value|
        fields(store, %(<input type="password" name="p" value="#{value}">)).should eq([{MEDIUM, "p"}]), value
      end
    end
  end

  it "takes a call to type one for a label with any sign, but not a password with one" do
    with_store do |store|
      {"Enter password!", "Password;", "Password ="}.each { |label| fields(store, %(<input type="password" name="p" value="#{label}">)).should be_empty, label }
    end
  end

  it "reads a label through the signs around it in any script" do
    with_store do |store|
      {"密码：", "パスワード：", "비밀번호：", "Password：", "“Password”", "¿Contraseña?", "Password »", "Password →", "密码。"}.each do |label|
        fields(store, %(<input type="password" name="p" value="#{label}">)).should be_empty, label
      end
    end
  end

  it "takes the field's own code for a label only when it compares the value" do
    with_store do |store|
      [%(value="admin" onchange="adminForm.dirty=true"), %(value="1234" onkeyup="check('f12345')"), %(value="test" onblur="testPassword(this)"),
       %(value="Password!")].each do |rest|
        fields(store, %(<input type="password" name="p" #{rest}>)).should eq([{MEDIUM, "p"}]), rest
      end
      {"PASSWORD_UNCHANGED", "Passphrase", "Leave blank", "Secret key", "API Key", "Pin code", "Password (again)", "Password here"}.each do |label|
        fields(store, %(<input type="password" name="p" value="#{label}">)).should be_empty, label
      end
      fields(store, %(<input type="password" name="p" value="hunter22">), status: 422, req_body: "p=hunter22").should eq([{LOW, "p"}])
    end
  end

  it "keeps a real password that looks a little like a template or a label" do
    with_store do |store|
      {"$ummer2024", "@dmin1234", "#Hunter22", "$ecret", "@dm1n", "MyNewPassword1", "NewPassword2024!", "hiddenvalley99", "dummy123", "unmasked77"}.each do |value|
        fields(store, %(<input type="password" name="p" value="#{value}">)).should eq([{MEDIUM, "p"}]), value
      end
    end
  end

  it "leaves labels in other languages and partial masks alone" do
    with_store do |store|
      {"Contraseña", "Пароль", "비밀번호", "パスワード", "Hasło", "Password:", "Password *", "Repeat password", "Verify password", "รหัสผ่าน",
       "Old password", "Passcode", "PIN", "Leave blank to keep", "sk-...abcd", "xxxxxxxx1234", "XXXX-XXXX-1234", "* * * * *", "••1234", "configured", "(set)", "nochange",
       "\#{bean.password}", "$password", "@(Model.Password)"}.each do |value|
        fields(store, %(<input type="password" name="p" value="#{value}">)).should be_empty, value
      end
      fields(store, %(<input type="password" onfocus="if(this.value=='Geheim 1')this.value=''" value="Geheim 1">)).should be_empty
    end
  end

  it "compares whole values with what the request sent" do
    with_store do |store|
      stored = %(<input type="password" name="pin" value="settings1">)
      fields(store, stored, req_body: "csrf=absettings1cd").should eq([{MEDIUM, "pin"}])
      fields(store, stored, target: "/settings1").should eq([{MEDIUM, "pin"}])
      fields(store, stored, target: "/?p=settings%31").should eq([{LOW, "pin"}])
    end
  end

  it "flags a password printed in the field, however the tag is written" do
    with_store do |store|
      [%(<input type="password" name="smtp_pass" value="hunter22">), %(<INPUT VALUE='hunter22' NAME=smtp_pass TYPE=Password />),
       %(<input type=password name=smtp_pass value=hunter22>), %(<input\n  class="a > b"\n  type = "password"\n  name="smtp_pass"\n  value="p&amp;ss1">),
       %(<input data-value="" type="password" id="smtp_pass" value="hunter22">)].each { |html| fields(store, "<form>#{html}</form>").should eq([{MEDIUM, "smtp_pass"}]), html }
      fields(store, %(<input type="password" name="a" value="hunter22"><input type="password" name="b" value="s3cret!x"><input type="password" name="a" value="again22">))
        .should eq([{MEDIUM, "a"}, {MEDIUM, "b"}])
    end
  end

  it "rates one that the request had sent Low" do
    with_store do |store|
      html = %(<input type="password" name="password" value="hunter22&amp;">)
      fields(store, html, req_body: "user=a&password=hunter22%26").should eq([{LOW, "password"}])
      fields(store, html).should eq([{MEDIUM, "password"}])
    end
  end

  it "leaves masks, templates, labels and code alone" do
    with_store do |store|
      {"", "  ", "********", "••••••••", "xxxxxxxx", "00000000", "{{ password }}", "${password}", "<?= $p ?>", "%PASSWORD%", "Password", "password",
       "Enter password", "Your Password", "unchanged", "__unchanged__", "null", "undefined", "@Model.Password", "****abcd", "PLACEHOLDER"}.each do |value|
        fields(store, %(<input type="password" name="p" value="#{HTML.escape(value)}">)).should be_empty, value
      end
      [%(<input type="password" name="p">), %(<input type="text" name="p" value="hunter22">), %(<input type="text" data-type="password" value="hunter22">),
       %(<input type="text" placeholder='type="password"' value="hunter22">), %(<!-- <input type="password" value="hunter22"> -->),
       %(<script>var a='<input type="password" value="hunter22">'</script>), %(<textarea><input type="password" value="hunter22"></textarea>),
       %(<input type="password" name="Kennung" value="kennung">), %(<input type="password" placeholder="Geheim 1" value="Geheim 1">)].each do |html|
        fields(store, html).should be_empty, html
      end
      fields(store, %(<input type="password" name="p" value="hunter22">), status: 500).should be_empty
    end
  end

  it "stays quick on a page made of open tags and quotes" do
    with_store do |store|
      started = Time.instant
      [%(<input type="password" ), %(<input "), %(<input '"), %(<input type="password" a="x" "), %(<input ""), %(<input type=password value=), "<input type=password x"].each do |piece|
        fields(store, piece * (250_000 // piece.size))
      end
      fields(store, "<input type=password " + "a" * 250_000)
      fields(store, "<input type=password " + "a=\"b\" " * 40_000)
      fields(store, "<input type=" + "password " * 28_000)
      (Time.instant - started).should be < 3.seconds
    end
  end

  it "leaves out a sealed value and what a page writes in other languages" do
    with_store do |store|
      filled = ->(value : String) { probe_analyze_html(store, %(<form method=post action="/x"><input type="password" name="secret_field" value="#{value}"></form>)).count(&.code.==("password_value_in_form")) }
      {"Hunt3rTwoo", "{xor}Lz4sLChvLTs=", "tuclaveX91"}.each { |value| filled.call(value).should eq(1), value }
      {"{AES}kJ8s9dKq2l==", "{cipher}a8f1c9d0e7", "dontchange", "do_not_change", "fakepassword", "Ihr Passwort", "Nueva contraseña", "Votre mot de passe"}.each { |value| filled.call(value).should eq(0), value }
    end
  end
end
