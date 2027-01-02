require "../../spec_helper"
require "../../support/probe_harness"

# Synthetic values with each family's exact shape; none is the hash of anything.
PWHASH_BCRYPT = "$2y$10$" + "Ab3/Cd4.Ef5Gh6Ij7Kl8Mn" + "O" * 31
PWHASH_SHA512 = "$6$rounds=5000$saltsalt$" + "x/y." * 21 + "zz"
PWHASH_ARGON2 = "$argon2id$v=19$m=65536,t=3,p=4$c29tZXNhbHQxMjM$RdescudvJCsgt3ub+b+dWRWJTmaaJObG"
PWHASH_DJANGO = "pbkdf2_sha256$600000$Q2xhc3NpY1NhbHQ$" + "a" * 43 + "="

private def pw_json(store, body : String, *, ct = "application/json", status = 200,
                    method = "GET", req_body : String? = nil)
  probe_analyze(store, resp_head: "HTTP/1.1 #{status} OK\r\nContent-Type: #{ct}\r\n\r\n",
    content_type: ct, body: body, status: status, method: method, req_body: req_body,
    target: "/api/users/7")
end

describe Gori::Probe::Passive::PasswordHashExposed do
  it "flags a bcrypt hash serialized as a user field, naming family and key only" do
    with_store do |store|
      body = %({"id":7,"email":"a@b.test","password_hash":"#{PWHASH_BCRYPT}"})
      det = pw_json(store, body).find { |d| d.code == "password_hash_exposed" }.should_not be_nil
      det.evidence.should eq(%(bcrypt in "password_hash"))
      det.evidence.not_nil!.should_not contain("$2y$")
    end
  end

  it "reads through PHP's escaped slashes" do
    with_store do |store|
      body = %({"user":{"password":"#{PWHASH_BCRYPT.gsub("/", "\\/")}"}})
      probe_codes_of(pw_json(store, body)).should contain("password_hash_exposed")
    end
  end

  it "recognises SHA-512 crypt, argon2 and Django PBKDF2" do
    with_store do |store|
      {PWHASH_SHA512 => "SHA-512 crypt", PWHASH_ARGON2 => "argon2", PWHASH_DJANGO => "PBKDF2"}.each do |hash, family|
        pw_json(store, %({"pw": "#{hash}"})).find { |d| d.code == "password_hash_exposed" }
          .try(&.evidence).should eq(%(#{family} in "pw"))
      end
    end
  end

  it "stays silent on a tutorial page showing an example hash" do
    with_store do |store|
      html = %(<p>A bcrypt hash looks like <code>#{PWHASH_BCRYPT}</code></p><input value="#{PWHASH_BCRYPT}">)
      probe_codes_of(pw_json(store, html, ct: "text/html")).should_not contain("password_hash_exposed")
    end
  end

  it "does not treat JSON in a non-JSON media type parameter as a JSON response" do
    with_store do |store|
      body = %({"password_hash":"#{PWHASH_BCRYPT}"})
      probe_codes_of(pw_json(store, body, ct: "application/pdf; profile=application/json"))
        .should_not contain("password_hash_exposed")
    end
  end

  it "stays silent when the hash is quoted inside a longer string" do
    with_store do |store|
      body = %({"title":"bcrypt","body":"Example: #{PWHASH_BCRYPT} is a cost-10 hash"})
      probe_codes_of(pw_json(store, body)).should_not contain("password_hash_exposed")
    end
  end

  it "stays silent on a value with a hash prefix but the wrong length" do
    with_store do |store|
      body = %({"password_hash":"#{PWHASH_BCRYPT[0, 50]}","note":"$6$abc$def"})
      probe_codes_of(pw_json(store, body)).should_not contain("password_hash_exposed")
    end
  end

  it "stays silent when the response echoes a hash the request body carried" do
    with_store do |store|
      sent = %({"password_hash":"#{PWHASH_BCRYPT}"})
      probe_codes_of(pw_json(store, sent, method: "PUT", req_body: sent)).should_not contain("password_hash_exposed")
      # The same echo when PHP escapes the slash on the way out, and when a form posted it.
      php = %({"password_hash":"#{PWHASH_BCRYPT.gsub("/", "\\/")}"})
      probe_codes_of(pw_json(store, php, method: "PUT", req_body: sent)).should_not contain("password_hash_exposed")
      form = "password_hash=#{URI.encode_www_form(PWHASH_BCRYPT)}"
      probe_codes_of(pw_json(store, sent, method: "POST", req_body: form)).should_not contain("password_hash_exposed")
    end
  end

  it "names a non-ASCII key, and never calls a long-keyed value an array element" do
    with_store do |store|
      det = pw_json(store, %({"비밀번호":"#{PWHASH_BCRYPT}"})).find { |d| d.code == "password_hash_exposed" }.should_not be_nil
      det.evidence.should eq(%(bcrypt in "비밀번호"))
      long = pw_json(store, %({"#{"k" * 120}":"#{PWHASH_BCRYPT}"})).find { |d| d.code == "password_hash_exposed" }.should_not be_nil
      long.evidence.should eq("bcrypt in a JSON value")
      arr = pw_json(store, %(["#{PWHASH_BCRYPT}"])).find { |d| d.code == "password_hash_exposed" }.should_not be_nil
      arr.evidence.should eq("bcrypt in a JSON array")
    end
  end

  it "stays silent on an .htpasswd served as text (exposed_config owns it)" do
    with_store do |store|
      probe_codes_of(pw_json(store, "admin:#{PWHASH_BCRYPT}\n", ct: "text/plain"))
        .should_not contain("password_hash_exposed")
    end
  end

  it "recognises an ASP.NET Core Identity hash" do
    with_store do |store|
      {"AQAAAAIAAYagAAAAE", "AQAAAAEAACcQAAAAE"}.each do |head|
        found = pw_json(store, %({"passwordHash":"#{head}#{"Ab3/x" * 13}=="})).find(&.code.==("password_hash_exposed"))
        found.try(&.evidence).should eq(%(ASP.NET Identity in "passwordHash"))
      end
      probe_codes_of(pw_json(store, %({"blob":"AQAAAAIAAYagAAAAE#{"Ab3/x" * 12}=="}))).should_not contain("password_hash_exposed")
    end
  end

  it "reads phpass, WordPress, Drupal and MySQL hashes, and a digest its key calls a password" do
    with_store do |store|
      {
        %({"user_pass":"$P$B#{"Ab3/" * 7}xy"})       => %(phpass in "user_pass"),
        %({"user_pass":"$wp$2y$10$#{"Ab3/" * 13}x"}) => %(bcrypt in "user_pass"),
        %({"pass":"$S$E#{"Ab3/" * 12}xyz"})          => %(Drupal SHA-512 in "pass"),
        %({"password":"*#{"0A1B" * 10}"})            => %(MySQL SHA-1 in "password"),
        %({"password":"#{"0a1b" * 8}"})              => %(MD5-length digest in "password"),
        %({"user_pwd_sha1" : "#{"0A1B" * 10}"})      => %(SHA-1-length digest in "user_pwd_sha1"),
        %({"passwordHash":"#{"0a1b" * 16}"})         => %(SHA-256-length digest in "passwordHash"),
      }.each do |body, evidence|
        pw_json(store, body).select(&.code.==("password_hash_exposed")).map(&.evidence).should eq([evidence])
      end
    end
  end

  it "does not read a digest under another key, a mask, or one the request sent" do
    with_store do |store|
      digest = "0a1b" * 8
      [%({"etag":"#{digest}"}), %({"password_reset_token":"#{digest}"}), %({"password":"#{"0" * 32}"}),
       %({"password":"#{digest}ff"}), %({"compass":"#{digest}"})].each do |body|
        probe_codes_of(pw_json(store, body)).should_not contain("password_hash_exposed"), body
      end
      probe_codes_of(pw_json(store, %({"password":"#{digest}"}), method: "POST", req_body: "password=#{digest}"))
        .should_not contain("password_hash_exposed")
    end
  end

  it "does not read a digest under a page's or a chunk's name" do
    with_store do |store|
      digest = "0a1b" * 8
      [%({"ResetPassword":"#{digest}"}), %({"forgot-password":"#{digest}"}), %({"boarding_pass":"#{digest}"}),
       %({"token_for_password":"#{digest}"}), %({"home":"#{digest}","password":"#{digest}"}),
       %({"password":"#{digest}","home":"#{digest}"})].each do |body|
        probe_codes_of(pw_json(store, body)).should_not contain("password_hash_exposed"), body
      end
      [%({"user_pwd_md5":"#{digest}"}), %({"usr_password":"#{digest}"}), %({"salt":"#{digest}","password":"#{digest}"}),
       %({"oldPassword":"#{digest}"})].each do |body|
        probe_codes_of(pw_json(store, body)).should contain("password_hash_exposed"), body
      end
    end
  end

  it "reads the hash behind Spring's and Django's name for its encoder" do
    with_store do |store|
      { %({"password":"{bcrypt}#{PWHASH_BCRYPT.sub("$2y", "$2a")}"})       => %(bcrypt in "password"),
       %({"password":"bcrypt_sha256$#{PWHASH_BCRYPT.sub("$2y", "$2b")}"}) => %(bcrypt in "password"),
       %({"password":"argon2#{PWHASH_ARGON2}"})                           => %(argon2 in "password"),
       %({"password":"{argon2}#{PWHASH_ARGON2}"})                         => %(argon2 in "password"),
      }.each { |body, evidence| pw_json(store, body).select(&.code.==("password_hash_exposed")).map(&.evidence).should eq([evidence]) }
      probe_codes_of(pw_json(store, %({"password":"was #{PWHASH_BCRYPT}"}))).should_not contain("password_hash_exposed")
    end
  end

  # A server component that hands a client one the whole user row. React doubles a leading `$`.
  it "reads the data Next.js puts into a page, under a password's key only" do
    with_store do |store|
      found = ->(ct : String, body : String) { pw_json(store, body, ct: ct).select(&.code.==("password_hash_exposed")).map(&.evidence) }
      row = ->(key : String) { %({"id":7,"#{key}":"$#{PWHASH_BCRYPT}"}) }
      push = ->(key : String) { %(<script>self.__next_f.push([1,"5:[\\"$\\",\\"$L6\\",null,{\\"user\\":#{row.call(key).gsub("\"", "\\\"")}}]"])</script>) }
      found.call("text/x-component", "5:[\"$\",\"$L6\",null,{\"user\":#{row.call("passwordHash")}}]\n").should eq([%(bcrypt in "passwordHash")])
      found.call("text/html", push.call("password")).should eq([%(bcrypt in "password")])
      found.call("text/html", "#{"<p>lorem ipsum</p>" * 5000}#{push.call("password")}").should eq([%(bcrypt in "password")])
      found.call("text/html", %(<script id="__NEXT_DATA__" type="application/json">{"props":{"password":"#{PWHASH_BCRYPT}"}}</script>))
        .should eq([%(bcrypt in "password")])
      found.call("text/html", push.call("children")).should be_empty
      found.call("text/x-component", %(5:["$","code",null,{"children":"#{PWHASH_BCRYPT}"}]\n)).should be_empty
      found.call("text/html", %(<pre>{"password":"#{PWHASH_BCRYPT}"}</pre>)).should be_empty
    end
  end

  it "reads the row any page hands its scripts, and not the text a tutorial prints" do
    with_store do |store|
      found = ->(body : String) { pw_json(store, body, ct: "text/html").select(&.code.==("password_hash_exposed")).map(&.evidence) }
      row = %({"user":{"id":1,"password":"#{PWHASH_BCRYPT}"}})
      found.call(%(<div id="app" data-page="#{row.gsub("\"", "&quot;")}"></div>)).should eq([%(bcrypt in "password")])
      found.call("<script>window.__STATE__ = #{row}</script>").should eq([%(bcrypt in "password")])
      # Nuxt and SvelteKit write it as a script.
      found.call(%(<script>window.__NUXT__=(function(a){return {data:[{user:{id:1,password:"#{PWHASH_BCRYPT}"}}]}}(1))</script>)).should eq([%(bcrypt in "password")])
      found.call(%(<script>a={code:"#{PWHASH_BCRYPT}"}</script>)).should be_empty
      # The same script within a string is one that the page shows.
      found.call(%(<script>window.__STATE__={"md":"db.users.insert({name:\\"ann\\",password:\\"#{PWHASH_BCRYPT}\\"})"}</script>)).should be_empty
      quoted = %(<script type="application/ld+json">{"articleBody":"it answers #{row.gsub("\"", "\\\"")}"}</script>)
      {quoted, "<pre>#{row.gsub("\"", "&quot;")}</pre>", "<pre>#{row}</pre><script>a()</script>", "<script>const example = '#{PWHASH_BCRYPT}'</script>",
       "<script>var a = #{row.sub("password", "example")}</script>"}.each { |body| found.call(body).should be_empty, body }
    end
  end

  it "reads a digest that stands with its salt" do
    with_store do |store|
      found = ->(body : String) { pw_json(store, body).select(&.code.==("password_hash_exposed")).map(&.evidence) }
      long, salt = "a96e78c3403049d3" * 8, "0132f96aa87e5a4bb15d4dcc513d4654"
      found.call(%({"id":1,"username":"kim","password":"#{long}.#{salt}"})).should eq([%(digest with its salt in "password")])
      found.call(%({"email":"kim@acme.test","salt":"#{salt}","hash":"#{long * 8}"})).should eq([%(digest with its salt in "hash")])
      found.call(%({"file":"a.zip","salt":"#{salt}","hash":"#{long}"})).should be_empty
      found.call(%({"id":1,"user_pw":"#{salt}"})).should eq([%(MD5-length digest in "user_pw")])
      found.call(%({"id":1,"etag":"#{long}.#{salt}"})).should be_empty
    end
  end

  it "reads a digest under each spelling of a password's key" do
    with_store do |store|
      %w[password PASSWORD user_passwd pwd Pwd user_pass password_md5].each do |key|
        found = pw_json(store, %({"id":7,"#{key}":"#{"0a1b2c3d" * 4}"})).select(&.code.==("password_hash_exposed")).map(&.evidence)
        found.should eq([%(MD5-length digest in "#{key}")])
      end
    end
  end

  # PHP's default type, under a script that only echoes its JSON.
  it "reads JSON labelled as HTML" do
    with_store do |store|
      body = %({"id":7,"password_hash":"#{PWHASH_BCRYPT}"})
      pw_json(store, body, ct: "text/html").map(&.code).should contain("password_hash_exposed")
      pw_json(store, "[#{body}]", ct: "text/html; charset=UTF-8").map(&.code).should contain("password_hash_exposed")
    end
  end

  it "reads JSON under another label, in an event, a callback and a string, however it is escaped" do
    with_store do |store|
      row = %({"id":7,"password":"#{PWHASH_BCRYPT}"})
      found = ->(body : String, ct : String, status : Int32) { probe_codes_of(pw_json(store, body, ct: ct, status: status)).includes?("password_hash_exposed") }
      found.call(row, "text/plain", 200).should be_true
      found.call("event: user\ndata: #{row}\n\n", "text/event-stream", 200).should be_true
      found.call("/**/cb1(#{row});", "application/javascript", 200).should be_true
      found.call({"data" => row}.to_json, "application/json", 200).should be_true
      found.call({"data" => row.gsub("/", "\\/")}.to_json, "application/json", 200).should be_true
      found.call(row.gsub("$", "\\u0024").gsub("/", "\\u002f"), "application/json", 200).should be_true
      found.call({"data" => %({"password":"5f4dcc3b5aa765d61d8327deb882cf99"})}.to_json, "application/json", 200).should be_true
      # The row that an error stumbled on.
      [400, 409, 500].each { |status| found.call(row, "application/json", status).should be_true }
      found.call("<td>#{PWHASH_BCRYPT}</td>", "text/html", 200).should be_false
      found.call("const row=#{row}", "application/javascript", 200).should be_false
    end
  end

  it "reads the JSON in a string and not the article in one" do
    with_store do |store|
      hash = "$2b$10$" + "N9qo8uLOickgx2ZMRZoMyeIjZAgcfl7p92ldGxad68LJZdL17lhWy"
      found = ->(json : String, type : String) {
        probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\nContent-Type: #{type}\r\n\r\n", content_type: type, body: json).any?(&.code.==("password_hash_exposed"))
      }
      found.call({"row" => {"password" => hash}.to_json}.to_json, "application/json").should be_true
      found.call({"content" => %(<code>{"password": "#{hash}"}</code>)}.to_json, "application/json").should be_false
      found.call({"body" => %(Send:\n{"password":"5f4dcc3b5aa765d61d8327deb882cf99"})}.to_json, "application/json").should be_false
      found.call("data: #{{"delta" => %(const hash = "#{hash}";)}.to_json}\n\n", "text/event-stream").should be_false
      found.call({"openapi" => "3.0.0", "paths" => {"example" => hash}}.to_json, "application/json").should be_false
      found.call({"content" => %(#{"word " * 2_000}<pre>{\n "password": "#{hash}"\n}</pre>)}.to_json, "application/json").should be_false
      found.call(%({"id":5,"body":"C\\u002B\\u002B sample: \\u0022#{hash}\\u0022 is bcrypt"}), "application/json").should be_false
      # The article is passed over, and the row behind it is found.
      found.call({"content" => %(say "#{hash}")}.to_json.rchop('}') + %(,"password":"#{hash}"}), "application/json").should be_true
    end
  end

  it "reads the rows of an answer whose names a description of an API has too" do
    with_store do |store|
      hash = "$2b$10$" + "N9qo8uLOickgx2ZMRZoMyeIjZAgcfl7p92ldGxad68LJZdL17lhWy"
      found = ->(json : String, type : String) {
        probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\nContent-Type: #{type}\r\n\r\n", content_type: type, body: json).any?(&.code.==("password_hash_exposed"))
      }
      row = %("password":"#{hash}")
      [%({"components":[{"effects":{#{row}}}]}), %({"$schema":"https://api.acme.test/UserOutputBody.json","id":5,#{row}}), %({"paths":["/a"],"user":{#{row}}}),
       %({"app":{"openapi":"3.0"},"user":{#{row}}})].each { |json| {json, found.call(json, "application/json")}.should eq({json, true}) }
      [%({"info":{"title":"x","contact":{"name":"a"}},"openapi":"3.0.0","x":{#{row}}}), %({"components":{"schemas":{"User":{#{row}}}}}),
       %({"definitions":{"User":{"type":"object","example":{#{row}}}}})].each { |json| {json, found.call(json, "application/json")}.should eq({json, false}) }
      [%({"id":7,"spec":{"openapi":"3.0.3","info":{"title":"Pay"},"paths":{"/token":{"x":{#{row}}}}}}), %({"info":{"title":"x"},"servers":[{"url":"/"}],"paths":{"/a":{#{row}}},"openapi":"3.0.3"}),
       %({"basePath":"/v1","definitions":{"Tok":{"properties":{"x":{"example":{#{row}}}}}},"swagger":"2.0"}), %({"definitions":{"Tok":{"example":{#{row}},"type":"object"}}})]
        .each { |json| {json, found.call(json, "application/json")}.should eq({json, false}) }
      # The fields of another name do not use up what is looked at.
      many = Array.new(80) { |i| %({"meeting_password":"5f4dcc3b5aa765d61d8327deb8821#{i + 100}"}) }.join(',')
      found.call(%({"meetings":[#{many}],"owner":{"password":"5f4dcc3b5aa765d61d8327deb882cf99"}}), "application/json").should be_true
      # PHP sends JSON as a page, with whatever comes after it.
      list = %([{"ID":"1",#{row}}])
      {"#{list}0", "#{list}<!-- 0.02s -->", "#{list}<br /><b>Warning</b>: x", %({"tpl":"<body>",#{row}}), list.rchop("}]")}
        .each { |json| {json, found.call(json, "text/html")}.should eq({json, true}) }
      found.call(%([]<!DOCTYPE html><html><body>{#{row}}</body></html>), "text/html").should be_false
    end
  end

  it "reads a digest under more names, and the hash of the older ASP.NET Identity" do
    with_store do |store|
      found = ->(row : String) { pw_json(store, %({"id":1,"username":"jdoe",#{row}})).select(&.code.==("password_hash_exposed")).map(&.evidence) }
      md5 = "3ab9f762361ec495a639be4d9f84dfb0"
      {"passWord", "pass", "pw"}.each { |key| found.call(%("#{key}":"#{md5}")).should eq([%(MD5-length digest in "#{key}")]), key }
      old = "A" + "FB7VTsQaxuZY7ev+zTl7RS8EWC73qJMCUQFswa9yyUggjoMfbfaS1HPRcvbrVGe7" + "A=="
      found.call(%("passwordHash":"#{old}")).should eq([%(ASP.NET Identity in "passwordHash")])
      [%("avatar":"#{old}"), %("compass":"#{md5}"), %("boarding_pass_id":"#{md5}")].each { |row| found.call(row).should be_empty, row }
    end
  end
end
