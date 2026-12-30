require "../../spec_helper"
require "../../support/probe_harness"

private def named(store, body : String, *, ct = "application/javascript", req_headers = "", method = "GET", status = 200)
  probe_analyze(store, resp_head: "HTTP/1.1 #{status} X\r\nContent-Type: #{ct}\r\n\r\n", status: status, content_type: ct,
    body: body, req_headers: req_headers, method: method)
    .select(&.code.==("named_secret_in_body")).map { |d| {d.severity, d.evidence} }
end

describe Gori::Probe::Passive::NamedSecret do
  medium, low = Gori::Store::Severity::Medium, Gori::Store::Severity::Low

  it "reports a random value under a name that ends in secret, by the name alone" do
    with_store do |store|
      {
        %(const c={TOP_SECRET_KEY:"#{PROBE_KEY_TAIL}"})        => "TOP_SECRET_KEY",
        %(t.__SIGNATURE_SECRET__="#{PROBE_KEY_TAIL}";)         => "__SIGNATURE_SECRET__",
        %(var signingSecret = '#{PROBE_KEY_TAIL}';)            => "signingSecret",
        %({"vtp_secret":"#{PROBE_KEY_TAIL}"})                  => "vtp_secret",
        %({secretKey:`#{PROBE_KEY_TAIL}`})                     => "secretKey",
        %(const s=process.env.JWT_SECRET||"#{PROBE_KEY_TAIL}") => "JWT_SECRET",
        # A framework's prefix says that the variable is in the page, not that the value may be.
        %(const c={NEXT_PUBLIC_API_SECRET:"#{PROBE_KEY_TAIL}"}) => "NEXT_PUBLIC_API_SECRET",
        %(const c={latestSecret:"#{PROBE_KEY_TAIL}"})           => "latestSecret",
        # Not what a button does.
        %(const c={RESET_TOKEN_SECRET:"#{PROBE_KEY_TAIL}"}) => "RESET_TOKEN_SECRET",
        # No OAuth rule reads this one.
        %(const c={clientSecretKey:"#{PROBE_KEY_TAIL}"}) => "clientSecretKey",
        # The option of the AWS SDK, for a store whose key ids have no format of their own.
        %(new S3Client({credentials:{accessKeyId:"DO00F7UUMRX4",secretAccessKey:"#{PROBE_KEY_TAIL}"}})) => "secretAccessKey",
        %(AWS_SECRET_ACCESS_KEY:"#{PROBE_KEY_TAIL}")                                                    => "AWS_SECRET_ACCESS_KEY",
        # JSON inside of a string.
        %(JSON.parse("{\\"appSecret\\":\\"#{PROBE_KEY_TAIL}\\"}")) => "appSecret",
      }.each { |code, name| {code, named(store, code)}.should eq({code, [{medium, name}]}) }
      found = named(store, %({A_SECRET:"#{PROBE_KEY_TAIL}",b:1,B_SECRET:"#{PROBE_KEY_TAIL}",A_SECRET:"#{PROBE_KEY_TAIL}"}))
      found.should eq([{medium, "A_SECRET, B_SECRET"}])
    end
  end

  it "reports the Basic credentials that a script sends with every request" do
    basic = ->(pair : String) { Base64.strict_encode(pair) }
    with_store do |store|
      pair = "svc:#{PROBE_KEY_TAIL[0, 12]}"
      [%(fetch("/api",{headers:{Authorization:'Basic #{basic.call(pair)}'}})), %(x.setRequestHeader("Authorization","Basic #{basic.call(pair)}")),
       %(h.Authorization=`Basic #{basic.call(pair)}`), %(h.Authorization="Basic "+btoa("#{pair}")), %(h.Authorization=`Basic ${btoa("#{pair}")}`), %(h.Authorization="Basic ".concat(window.btoa("#{pair}")))]
        .each { |code| {code, named(store, code)}.should eq({code, [{medium, "Authorization: Basic"}]}) }
      # By way of a variable, and over two lines.
      [%(h.Authorization="Basic " +\n        btoa(\n          "#{pair}"\n        );), "const credentials = btoa('#{pair}');\nh.Authorization=`Basic ${credentials}`;",
       %(var e=window.btoa("#{pair}");x.set("Authorization","Basic "+e)), %(let t=btoa("#{pair}");h.a="Basic ".concat(t);)]
        .each { |code| {code, named(store, code)}.should eq({code, [{medium, "Authorization: Basic"}]}) }
      [%(var e=btoa("#{pair}");h.a="Basic "+t;), %(var e=btoa("#{pair}");h.a="Basic "+e.token;), %(var e=btoa("#{pair}");h.a="Basic "+e(1);), %(var e=btoa("user:password");h.a="Basic "+e;),
       %(localStorage.k=btoa("#{pair}");h.a="Basic "+k;), %(var e=btoa("#{pair}");#{"f();" * 600}h.a="Basic "+e;)].each { |code| {code[-40..], named(store, code)}.should eq({code[-40..], [] of {Gori::Store::Severity, String?}}) }
      named(store, "<script>var a='Basic #{basic.call(pair)}'</script>", ct: "text/html").should eq([{medium, "Authorization: Basic"}])
      # A guide's pair, a client with no secret, the user's name again, a sample in a string, a comment, text.
      ["user:pass", "username:password", "web:", "admin:admin", "Aladdin:open sesame", "app:YOUR_SECRET", "client_id:client_secret", "clientId:clientSecret", "API_KEY:API_SECRET", "elastic:changeme", "anonymous:anonymous@", "no pair in here"]
        .each { |value| {value, named(store, "a='Basic #{basic.call(value)}'")}.should eq({value, [] of {Gori::Store::Severity, String?}}) }
      [%(s="headers:{Authorization:'Basic #{basic.call(pair)}'}"), "/* 'Basic #{basic.call(pair)}' */", "t('Basic Authentication')",
       "btoa(user+\":\"+pass)", "btoa(`${user}:${pass}123`)", %(s="'Basic '+btoa('#{pair}')"), %(btoa("gid://shopify/Product/632910392")), %(btoa("Product:12345"))].each { |code| named(store, code).should be_empty, code }
      named(store, "<pre>'Basic #{basic.call(pair)}'</pre>", ct: "text/html").should be_empty
    end
  end

  it "reads a page's scripts and a settings file, and spares a signed-in user's own" do
    with_store do |store|
      config = %({"API_SECRET":"#{PROBE_KEY_TAIL}"})
      page = "<script>window.env=#{config}</script>"
      named(store, page, ct: "text/html").should eq([{medium, "API_SECRET"}])
      named(store, page, ct: "text/html", req_headers: "Cookie: sessionid=1\r\n").should eq([{low, "API_SECRET"}])
      named(store, config, ct: "application/json").should eq([{medium, "API_SECRET"}])
      named(store, config, ct: "application/json", req_headers: "Authorization: Bearer x\r\n").should be_empty
      named(store, config, ct: "application/json", method: "POST").should be_empty
      named(store, config, ct: "application/json", status: 404).should be_empty
      named(store, %({"openapi":"3.0.0","x":#{config}}), ct: "application/json").should be_empty
    end
  end

  it "passes over the temporary keys of an upload" do
    with_store do |store|
      named(store, %({accessKeyId:"DO00F7UUMRX4",secretAccessKey:"#{PROBE_KEY_TAIL}",sessionToken:"FwoGZXIv"})).should be_empty
      named(store, %({"aws-secret-access-key":"#{PROBE_KEY_TAIL}","aws-session-token":"FwoGZXIv"})).should be_empty
      named(store, %({jwt:{accessTokenSecret:"#{PROBE_KEY_TAIL}"},sessionTokenTtl:3600})).should_not be_empty
      # The inch mark is a part of its string.
      named(store, %q({title:"55\u0022 TV"},cfg={signingSecret:") + PROBE_KEY_TAIL + %("})).should_not be_empty
      named(store, %q({title:"55\u0022 TV",code:"new Client({ apiSecret: ') + PROBE_KEY_TAIL + %(' })"})).should be_empty
      # The sample of a guide, and JSON, with quotes that are escaped so.
      quoted = ->(text : String) { text.gsub('"', "\\u0022") }
      [%(const apiSecret = "#{PROBE_KEY_TAIL}";), %(Add WEBHOOK_SECRET="#{PROBE_KEY_TAIL}" to it), %(s = process.env.JWT_SECRET || "#{PROBE_KEY_TAIL}")]
        .each { |sample| named(store, %({html:"#{quoted.call(sample)}"})).should be_empty, sample }
      [%({"apiSecret":"#{PROBE_KEY_TAIL}"}), %({"apiSecret": "#{PROBE_KEY_TAIL}", "a": 1})]
        .each { |json| named(store, %(c=JSON.parse("#{quoted.call(json)}"))).should_not be_empty, json }
    end
  end

  it "passes over names that say something else" do
    with_store do |store|
      {"secret", "client_secret", "clientSecret", "csrfSecret", "visitor_secret", "secretName", "SECRET_ID", "secrets", "secretary", "publicSecret", "PUBLIC_SECRET", "testSecret", "API_TEST_SECRET", "exampleSecret", "createSecret", "ROTATE_SECRET"}.each do |name|
        {name, named(store, %({"#{name}":"#{PROBE_KEY_TAIL}"}))}.should eq({name, [] of {Gori::Store::Severity, String?}})
      end
    end
  end

  it "passes over values that are no secret" do
    with_store do |store|
      {
        "aws_secret_access_1", "settings.keys.v2.title1", "/api/v1/projects/keys", "../v2/config/keys", "Form_secretKey__3xK2p9q",
        "https://acme.test/1", "abcdefghijklmnopqrst", "1234567890123456", "your-secret-key-123", "xxxxxxxxxxxxxxxx1", "a1b2c3",
        "${process.env.KEY_1}", "SECRET_KEY_2_VALUE_X", "/static/media/lock.3fa9c1b2.svg", "sk_test_#{PROBE_KEY_TAIL}",
      }.each { |value| {value, named(store, %(c={apiSecret:"#{value}"}))}.should eq({value, [] of {Gori::Store::Severity, String?}}) }
      # One with a format is reported by that, once.
      named(store, %(c={apiSecret:"sk_live_#{PROBE_KEY_TAIL}"})).should be_empty
    end
  end

  it "passes over the code sample of a guide" do
    with_store do |store|
      named(store, %(<pre>new Client({ secretKey: "#{PROBE_KEY_TAIL}" })</pre>), ct: "text/html").should be_empty
      named(store, %(e.jsx(code,{children:"const c = new Client({\\n  secretKey: '#{PROBE_KEY_TAIL}',\\n})"}))).should be_empty
      {
        %("npm i acme\\nACME_SECRET_KEY='#{PROBE_KEY_TAIL}'"),
        %("npm i acme\\nsecret = '#{PROBE_KEY_TAIL}'"),
        %(e.jsx(code,{children:"new Acme({ secretKey: '#{PROBE_KEY_TAIL}' });"})),
        %(e.jsx(code,{children:'curl -d {"secretKey":"#{PROBE_KEY_TAIL}"}'})),
        %(// apiSecret: "#{PROBE_KEY_TAIL}"),
      }.each { |code| {code, named(store, code)}.should eq({code, [] of {Gori::Store::Severity, String?}}) }
      page = %(<script>var a=1</script><pre>{"secretKey":"#{PROBE_KEY_TAIL}"}</pre><script>var b={appSecret:"#{PROBE_KEY_TAIL}"}</script>)
      named(store, page, ct: "text/html").should eq([{medium, "appSecret"}])
      # A member behind a string of several lines is the script's own.
      {
        %({"about":"one\\ntwo","apiSecret":"#{PROBE_KEY_TAIL}"}),
        %(x.split("\\n");var h={apiSecret:"#{PROBE_KEY_TAIL}"}),
        %(self.__next_f.push([1,"3:I[4]\\n5:{\\"apiSecret\\":\\"#{PROBE_KEY_TAIL}\\"}"])),
      }.each { |code| {code, named(store, code)}.should eq({code, [{medium, "apiSecret"}]}) }
    end
  end

  it "is through a body of nothing but names at once" do
    with_store do |store|
      [%(<secretKey:"a1), %(xSecret:"aaaaaaaaaaaaaaaa1",), "secret" * 3, %(\\"secret\\":\\"), %(aSecret:"#{PROBE_KEY_TAIL}",), %(<script>"aSecret:'#{PROBE_KEY_TAIL}'</script>)].each do |unit|
        body = unit * (250_000 // unit.bytesize)
        Time.measure { named(store, body, ct: "text/html") }.should be < 500.milliseconds, unit
      end
    end
  end

  it "reads the JSON of an attribute, and JSON under another label" do
    with_store do |store|
      json = %({"apiSecret":"#{PROBE_KEY_TAIL}","region":"eu"})
      found = [{medium, "apiSecret"}]
      named(store, %(<div data-config="#{json.gsub('"', "&quot;")}"></div>), ct: "text/html").should eq(found)
      named(store, %(<div data-config='#{json}'></div>), ct: "text/html").should eq(found)
      named(store, %(<div data-code="#{json.gsub('"', "&quot;")}"></div>), ct: "text/html").should be_empty
      ["text/plain", "text/html"].each do |type|
        named(store, json, ct: type).should eq(found)
        # A page that a signed-in user is shown counts for less, a file of theirs for nothing.
        mine = named(store, json, ct: type, req_headers: "Cookie: session=k3j9x7q2m5v8b1n4\r\n")
        mine.should eq(type == "text/html" ? [{Gori::Store::Severity::Low, "apiSecret"}] : [] of {Gori::Store::Severity, String?})
      end
    end
  end

  it "takes the hash of a query, the digest of a chunk and an error's name for no secret" do
    with_store do |store|
      hash = ->(seed : String) { Digest::SHA256.hexdigest(seed) }
      {
        "const m={RegenerateSigningSecret:\"#{hash.call("a")}\",ListWebhooks:\"#{hash.call("b")}\"}",
        %(const m={"RevokeAppSecret":"#{hash.call("a")}"}),
        %("static/js/"+e+"."+{"settings-secret":"#{hash.call("a")[0, 20]}",vault:"#{hash.call("b")[0, 20]}"}[e]+".js"),
        %(const E={INVALID_SECRET:"ERR_AUTH_401_INVALID"}), %(const T={appSecret:"app-credentials-modal-2"}),
      }.each { |body| named(store, body).should be_empty, body }
      # Beside its own id, and under a name that says nothing of a call.
      {
        %(const c={"app-id":"#{hash.call("a")[0, 32]}","app-secret":"#{hash.call("b")[0, 32]}"}) => "app-secret",
        %(const c={appId:"#{hash.call("a")[0, 32]}",appSecret:"#{hash.call("b")[0, 32]}"})       => "appSecret",
      }.each { |body, name| named(store, body).map(&.[1]).should eq([name]), body }
    end
  end

  it "leaves the keys that Alibaba and Tencent hand out for an upload" do
    with_store do |store|
      key = "D2Rg0O14Jf7WvaD02cFJQtiO3HyyNkeSEuafCBgV5vF0"
      [%({"AccessKeySecret":"#{key}","SecurityToken":"CAISrADtzi0DTm0g"}), %({"accessKeySecret":"#{key}","stsToken":"CAISrADtzi0DTm0g"}),
       %({"tmpSecretKey":"#{key}","sessionToken":"Vo186eKqW3dIq8LZ"})].each { |body| named(store, body, ct: "application/json").should be_empty, body }
      named(store, %({"accessKeySecret":"#{key}"}), ct: "application/json").map(&.[1]).should eq(["accessKeySecret"])
    end
  end

  it "keeps the secrets that a wider list of what is none once let go" do
    with_store do |store|
      key = PROBE_KEY_TAIL
      {"REFRESH_SECRET", "refreshSecret", "verify_secret_key", "PAYMENT_SESSION_SECRET"}.each { |name| {name, named(store, %(c={#{name}:"#{key}"}))}.should_not eq({name, [] of String}) }
      {"refreshAppSecret", "paymentSessionSecret"}.each { |name| {name, named(store, %(c={#{name}:"#{key}"}))}.should eq({name, [] of String}) }
      # An empty slot for a session's token, beside keys that last.
      [%({accessKeySecret:"#{key}",stsToken:""}), %({secretAccessKey:"#{key}",sessionToken:null}), %({secretAccessKey:"#{key}",sessionToken:undefined})]
        .each { |code| {code, named(store, "c=#{code}")}.should_not eq({code, [] of String}) }
      digest = ->(seed : String) { Digest::SHA256.hexdigest(seed)[0, 32] }
      [%({"jwt-secret":"#{digest.call("a")}","vault":"#{digest.call("b")}"}), %({"api-secret":"#{digest.call("a")}","build":"#{digest.call("b")}"}),
       %({"store-secret":"#{digest.call("a")}","revision":"#{digest.call("b")}"})].each { |code| {code, named(store, "c=#{code}")}.should_not eq({code, [] of String}) }
    end
  end
end
