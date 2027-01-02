require "../../spec_helper"
require "../../support/probe_harness"

private def leaks(store, body : String, status = 500) : Array(String?)
  probe_analyze(store, resp_head: "HTTP/1.1 #{status} X\r\nContent-Type: application/json\r\n\r\n",
    content_type: "application/json", body: body, status: status).select(&.code.==("error_stack_leak")).map(&.evidence)
end

describe Gori::Probe::Passive::BodyLeaks do
  it "reads a stack trace inside a JSON string" do
    with_store do |store|
      leaks(store, %q({"stack":"TypeError: x is not a function\n    at Object.handler (/srv/app/user.js:12:15)\n    at next (/srv/app/r.js:1:2)"}))
        .should contain("Node.js stack frame")
      leaks(store, %q({"errors":[{"extensions":{"stacktrace":["TypeError: x","    at async Object.user (/srv/app/r.js:4:2)"]}}]}))
        .should contain("Node.js stack frame")
      leaks(store, %q({"trace":"com.acme.UserNotFound: boom\r\n\tat com.acme.UserController.get(UserController.java:42)\r\n"}))
        .should contain("Java stack frame")
      leaks(store, %q({"error":"System.Data.SqlClient.SqlException (0x80131904): Login failed for user"}))
        .should contain(".NET exception")
    end
  end

  it "does not read indented prose in a JSON string as a frame" do
    with_store do |store|
      leaks(store, %q({"text":"we meet at 10:30:15 at the office","b":"    at noon"}), 200).should be_empty
      leaks(store, %q({"code":"import a\n    at the end (see 1:2)"}), 200).should be_empty
    end
  end

  it "reads what each database says about a broken statement, on any status" do
    with_store do |store|
      {
        "You have an error in your SQL syntax; check the manual that corresponds to your MySQL server version" => "MySQL error",
        %q({"code":"ER_PARSE_ERROR","sqlMessage":"You have an error"})                                         => "MySQL error",
        %q(pq: syntax error at or near "'")                                                                    => "PostgreSQL error",
        %q({"error":"unterminated quoted string at or near \"'1'\""})                                          => "PostgreSQL error",
        "ERROR: syntax error at end of input (SQLSTATE 42601)"                                                 => "SQL error",
        "Unclosed quotation mark after the character string ''."                                               => "SQL Server error",
        "SQLITE_ERROR: unrecognized token"                                                                     => "SQLite error",
        %q({"error":{"message":"SQLITE_ERROR: near \"%'\": syntax error"}})                                    => "SQLite error",
        "<pre>SQLITE_ERROR: near &quot;x&quot;: syntax error</pre>"                                            => "SQLite error",
        "sqlite3.OperationalError: near \"x\": syntax error"                                                   => "SQLite error",
        "E11000 duplicate key error collection: shop.users index: email_1"                                     => "MongoDB error",
      }.each do |body, label|
        leaks(store, body, 200).should contain(label)
      end
      leaks(store, "Check the SQL syntax near the top; SQLSTATE codes are listed below", 200).should be_empty
    end
  end

  it "reads the trace spellings of Tomcat, Kotlin, Web API and PHP's JSON handlers" do
    with_store do |store|
      {
        "<pre>com.acme.CartException: gone\n\tcom.acme.Cart.add(Cart.java:41)\n\tjava.base/java.lang.Thread.run(Thread.java:833)</pre>" => "Java stack frame",
        %q({"trace":"x\n\tat com.acme.CartKt.add(Cart.kt:9)\n"})                                                                        => "Java stack frame",
        %q({"Message":"An error has occurred.","ExceptionType":"System.FormatException","StackTrace":"   at Acme.Cart.Add()"})          => ".NET exception",
        %q({"error":{"message":"boom","file":"/srv/app/src/Cart.php","line":41}})                                                       => "PHP exception",
      }.each do |body, label|
        leaks(store, body).should contain(label)
      end
      leaks(store, "Cart.java:41 and (Cart.java:41)", 200).should be_empty
    end
  end

  # An error page and a documentation page escape the same text; only the status tells them apart.
  it "reads an HTML-escaped Python frame on an error page only" do
    with_store do |store|
      frame = "<pre>Traceback (most recent call last):\n  File &quot;/srv/app.py&quot;, line 12, in get</pre>"
      leaks(store, frame).should contain("Python stack frame")
      leaks(store, frame, 200).should be_empty
    end
  end

  # An issue tracker quoting a trace and an API answering its error with a 200 look the same.
  it "reports a trace as Low on a page that is not an error, and what PHP or a driver prints as Medium" do
    with_store do |store|
      trace = "java.lang.IllegalStateException: gone\n\tat com.acme.Cart.add(Cart.java:41)"
      found = ->(body : String, status : Int32) {
        probe_analyze(store, resp_head: "HTTP/1.1 #{status} X\r\nContent-Type: text/html\r\n\r\n", content_type: "text/html",
          body: body, status: status).select(&.code.==("error_stack_leak")).map { |d| {d.severity.label, d.title} }.uniq!
      }
      low = {"low", "Error/stack trace in a non-error response (may be quoted)"}
      medium = {"medium", "Error/stack trace disclosed"}
      [200, 201].each { |status| found.call(trace, status).should eq([low]), status.to_s }
      # Nobody reads the body of a redirect, so nothing is quoted there.
      [302, 400, 404, 500, 503].each { |status| found.call(trace, status).should eq([medium]), status.to_s }
      found.call("<b>Warning</b>: x in <b>/srv/db.php</b> on line <b>12</b>", 200).should eq([medium])
      found.call("SQLSTATE[42S02]: Base table not found", 200).should eq([medium])
    end
  end

  it "raises the issue to Medium once an error page shows a trace, and keeps it there" do
    with_store do |store|
      trace = "java.lang.IllegalStateException: gone\n\tat com.acme.Cart.add(Cart.java:41)"
      see = ->(status : Int32) {
        store.upsert_probe_issues(probe_analyze(store, resp_head: "HTTP/1.1 #{status} X\r\nContent-Type: text/html\r\n\r\n",
          content_type: "text/html", body: trace, status: status).select(&.code.==("error_stack_leak")))
        issue = store.probe_issues.find!(&.code.==("error_stack_leak"))
        {issue.severity.label, issue.title}
      }
      see.call(200).should eq({"low", "Error/stack trace in a non-error response (may be quoted)"})
      see.call(500).should eq({"medium", "Error/stack trace disclosed"})
      see.call(200).should eq({"medium", "Error/stack trace disclosed"})
    end
  end

  it "does not read a namespaced Rails class as an error" do
    with_store do |store|
      leaks(store, "ActiveRecord::Associations::CollectionProxy", 200).should be_empty
      leaks(store, "ActiveRecord::RecordNotFound: Couldn't find User").should contain("Rails error")
      leaks(store, %({"error":"ActiveRecord::Encryption::Errors::Decryption: bad key"})).should contain("Rails error")
    end
  end

  it "does not read a table of SQLite's result codes as an error" do
    with_store do |store|
      leaks(store, "const codes = { SQLITE_OK: 0, SQLITE_ERROR: 1, SQLITE_BUSY: 5 };", 200).should be_empty
      ["no such table: users", %(near "x": syntax error)].each do |message|
        leaks(store, "Error: SQLITE_ERROR: #{message}", 200).should contain("SQLite error")
      end
    end
  end

  it "does not read a cache buster as a private address" do
    with_store do |store|
      code = ->(body : String) { probe_codes_of(probe_analyze_html(store, body)).includes?("private_ip_leak") }
      code.call(%(<link href="/a.css?ver=10.4.2.1"><script src="/a.js?x=1&amp;v=10.2.0.1"></script>)).should be_false
      code.call(%(<a href="/status?host=10.4.2.1">)).should be_true
    end
  end

  it "reads a private address behind an escape and at the end of a sentence" do
    with_store do |store|
      ip = ->(body : String) { probe_analyze_html(store, body).select(&.code.==("private_ip_leak")).map(&.evidence) }
      ip.call(%(<script>s={"api":"http:\\u002F\\u002F10.0.3.21:8080\\u002Fapi"}</script>)).should eq(["10.0.3.21"])
      ip.call(%(<script>s="{\\u0022db\\u0022:\\u002210.0.3.21\\u0022}"</script>)).should eq(["10.0.3.21"])
      ip.call(%(<a href="/go?to=http%3A%2F%2F10.0.3.21%2F">)).should eq(["10.0.3.21"])
      ip.call("<p>The upstream is 10.0.3.21.</p>").should eq(["10.0.3.21"])
      ip.call("<p>10.0.3.21.4 and x10.0.3.21 and 10.0.3.21a</p>").should be_empty
    end
  end

  it "does not read a version in a table or a path as a private address" do
    with_store do |store|
      ip = ->(body : String) { probe_analyze_html(store, body).select(&.code.==("private_ip_leak")).map(&.evidence) }
      ["<dt>Version</dt><dd>10.2.4.1</dd>", "<b>Build number:</b>&nbsp;<span class=\"v\">10.2.4.1</span>", "버전: 10.2.4.1",
       "Router firmware ver 10.2.4.1", "<th>Ver</th><td>10.2.4.1</td>", "/apps/remote/10.2.4.1/remoteEntry.js", "https://cdn.test/10.2.4.1/img/a.png",
       "player-10.2.4.1.min.js", "agent-10.0.1.2.zip", %({"ver":"10.2.4.1"}), "ver. 10.2.4.1",
       %(<script src="/libs/player/10.2.4.1/player.min.js">), %(<a href="https:\\/\\/cdn.test\\/app\\/10.2.4.1\\/setup.exe">)]
        .each { |body| {body, ip.call(body)}.should eq({body, [] of String?}) }
      ["<dt>Version 2 runs on</dt><dd>10.2.4.1</dd>", "<tr><th>Host</th><th>Version</th></tr><tr><td>10.2.4.1</td></tr>",
       "Echec de la connexion vers 10.2.4.1", "/unsafe/300x200/10.2.4.1/uploads/cat.jpg", "/proxy/10.2.4.1/static/app.js", "/fit/w_300,h_200/10.2.4.1/a/cat.jpg",
       "/resize/300/10.2.4.1/uploads/cat.jpg", "https://i0.acme.test/10.2.4.1/a/cat.jpg", "http://10.2.4.1.nip.io/admin", "It runs on 10.2.4.1.",
       %(<img src="http://10.2.4.1/logo.png">), "/api/nodes/10.2.4.1/metrics",
       %(<a href="http:\\/\\/10.2.4.1\\/setup.exe">)].each { |body| {body, ip.call(body)}.should eq({body, ["10.2.4.1"]}) }
    end
  end

  # The code to embed a player, and a script's own frame.
  it "reads the markup of a page, not what it shows as text or has in a script" do
    with_store do |store|
      codes = ->(body : String) do
        probe_codes_of(probe_analyze_html(store, body)).select(&.in?("mixed_content", "mixed_passive", "insecure_form_action", "inline_js_uri", "reverse_tabnabbing"))
      end
      embed = %(<iframe src="http://cdn.test/embed"></iframe><a href="javascript:go()" target="_blank">x</a>)
      codes.call(embed).sort!.should eq(["inline_js_uri", "mixed_content"])
      codes.call("<textarea readonly>#{embed}</textarea><xmp>#{embed}</xmp>").should be_empty
      codes.call("<textarea readonly>#{embed}").should_not be_empty
      copy = %(<script>$("<textarea>").val(t).appendTo("body")</script>)
      codes.call("#{copy}#{embed}<textarea></textarea>").should_not be_empty
      codes.call("#{copy}<p>x</p><textarea>#{embed}</textarea>").should be_empty
      codes.call(%(<script>f.src="javascript:var d=document.open();"</script><!-- <a href="javascript:go()"> -->)).should be_empty
      codes.call(%(<form action="javascript:throw new Error(&#x27;React form unexpectedly submitted.&#x27;)">)).should be_empty
      codes.call(%(<pre>&lt;a href="javascript:alert(1)"&gt;</pre><p>Never use href="javascript:foo()"</p>)).should be_empty
      codes.call(%(<p>1 < 2</p><a class="a>b" href="javascript:foo()">x</a>)).should eq(["inline_js_uri"])
      codes.call(%(<a title=it's href="javascript:foo()">x</a>)).should eq(["inline_js_uri"])
      codes.call(%(<a data-content="<b>Ann</b> <b>Sales</b> <i>x</i>" href="javascript:foo()">x</a>)).should eq(["inline_js_uri"])
      codes.call(%(<a data-x="#{"y" * 3_000}" href="javascript:foo()">x</a>)).should eq(["inline_js_uri"])
    end
  end

  it "asks a new tab's link for noopener only where it leads to another site" do
    with_store do |store|
      found = ->(tag : String) { probe_codes_of(probe_analyze_html(store, tag)).includes?("reverse_tabnabbing") }
      {"https://other.test/", "//other.test", "http://acme.test.evil.test/", "{{ item.url }}", "<%= url %>"}.each do |href|
        found.call(%(<a target="_blank" href="#{href}">x</a>)).should be_true, href
      end
      {"/terms", "terms.html", "#top", "mailto:a@b.test", "https://acme.test/terms", "//ACME.test:443/x", ""}.each do |href|
        found.call(%(<a target="_blank" href="#{href}">x</a>)).should be_false, href
      end
      found.call(%(<a target="_blank" data-href="https://other.test/">x</a>)).should be_false
    end
  end

  it "does not read the numbers of an SVG path as a private address" do
    with_store do |store|
      code = ->(body : String) { probe_codes_of(probe_analyze_html(store, body)).includes?("private_ip_leak") }
      code.call(%(<path d="M7.09,3.58,10.63.18.84-1.11,1.02,2.2"/>)).should be_false
      code.call(%(<path d="M7.09 3.58 10.71.75.47 .5 1.1z"/>)).should be_false
      code.call(%(<path d="M31 5.31 38.48 10.78.46.22 1.24.59 1.24.59"/>)).should be_false
      code.call("up 10.0.0.1-10.0.0.9").should be_true
      code.call("load 0.58, 10.0.0.1, 10.0.0.2").should be_true
      code.call("version 1.5 10.0.0.1 is up").should be_true
      code.call("10.0.0.1 0.5 ms").should be_true
      code.call("1703779200.512,10.0.3.14,0.034").should be_true
      code.call(%(<script type="application/json">{"paths":["M7.09,3.58,10.63.18.84-1.11"]}</script>)).should be_false
      probe_codes_of(probe_analyze(store, content_type: "application/json", body: %({"icon":"\\u003cpath d=\\"M7.09,3.58,10.63.18.84-1.11\\"/>"}),
        resp_head: "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n")).should_not contain("private_ip_leak")
    end
  end

  # nginx sends a `.key` or a `.yml` it has no type for as octet-stream.
  it "reads a file served as a download for credentials, when it is text" do
    with_store do |store|
      key = "-----BEGIN PRIVATE KEY-----\n" + "MIIEvQIBADANBgkqhkiG9w0B" * 3 + "\n"
      code = ->(type : String, body : String) do
        probe_codes_of(probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\nContent-Type: #{type}\r\n\r\n",
          content_type: type, body: body))
      end
      code.call("application/octet-stream", key).should contain("secret_in_body")
      code.call("application/x-x509-ca-cert", key).should contain("secret_in_body")
      code.call("application/octet-stream", "\0\u0001#{key}").should_not contain("secret_in_body")
      code.call("application/octet-stream", "java.lang.IllegalStateException: x").should_not contain("error_stack_leak")
      code.call("application/pdf", key).should_not contain("secret_in_body")
    end
  end

  describe "cleartext sub-resources" do
    script = %(<script src="http://cdn.test/a.js"></script>)
    form = %(<form action="http://acme.test/login">)

    it "ignores markup inside a comment" do
      with_store do |store|
        old_ie = "<!--[if lt IE 9]>#{script}<![endif]--><!-- #{form} -->"
        probe_codes_of(probe_analyze_html(store, old_ie)).should_not contain("mixed_content")
        probe_codes_of(probe_analyze_html(store, old_ie)).should_not contain("insecure_form_action")
        probe_codes_of(probe_analyze_html(store, "#{old_ie}#{script}")).should contain("mixed_content")
        # In a script it is a string, and hides nothing.
        probe_codes_of(probe_analyze_html(store, %(<script>var open = "<!--";</script>#{script}))).should contain("mixed_content")
      end
    end

    it "takes the comments out of a page and leaves the scripts" do
      strip = ->(html : String) { Gori::Probe::Passive.without_comments(html) }
      strip.call("a<!-- b -->c<!-->d<!-- é -->é").should eq("acdé")
      strip.call("a<!-- b").should eq("a")
      strip.call(%(<!--x--><SCRIPT>"<!--"</Script>y<!-- <script> -->z<script>"<!--")).should eq(%(<SCRIPT>"<!--"</Script>yz<script>"<!--"))
      strip.call("plain").should eq("plain")
    end

    it "reads a page of unclosed tags and empty comments in one pass" do
      with_store do |store|
        [%(<meta ) * 40_000, %(<link ) * 40_000, "<!---->" * 35_000, "<!--" * 60_000, "<script" * 35_000].each do |filler|
          page = %(<img src="http://x.test/a.png">#{filler})
          Time.measure { probe_analyze_html(store, page) }.should be < 2.seconds
        end
      end
    end

    it "stays silent when the page upgrades insecure requests" do
      with_store do |store|
        page = script + form
        csp = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n%s: upgrade-insecure-requests\r\n\r\n"
        {csp % "Content-Security-Policy" => false, csp % "Content-Security-Policy-Report-Only" => true}.each do |head, flagged|
          found = probe_codes_of(probe_analyze(store, resp_head: head, content_type: "text/html", body: page))
          found.includes?("mixed_content").should eq(flagged)
          found.includes?("insecure_form_action").should eq(flagged)
        end
        meta = %(<meta http-equiv="Content-Security-Policy" content="upgrade-insecure-requests">)
        probe_codes_of(probe_analyze_html(store, meta + page)).should_not contain("mixed_content")
        probe_codes_of(probe_analyze_html(store, "<!-- #{meta} -->#{page}")).should contain("mixed_content")
      end
    end
  end

  it "reads any package's exception on an error response, not in a page about one" do
    with_store do |store|
      {
        "org.postgresql.util.PSQLException: ERROR: relation \"x\" does not exist",
        %({"exception":"org.springframework.dao.DataIntegrityViolationException","message":"x"}),
        "Request processing failed; nested exception is java.io.FileNotFoundException: /srv/a (No such file)",
        "java.util.Map$NoSuchEntryException\r\n\tat x",
      }.each do |body|
        leaks(store, body, 500).should contain("Java exception"), body
        leaks(store, body, 200).should_not contain("Java exception"), body
      end
      leaks(store, "see org.postgresql.util.PSQLException for details", 500).should_not contain("Java exception")
      leaks(store, %({"exception":"NotFound"}), 500).should be_empty
      leaks(store, "java.lang.IllegalStateException: boom", 500).should eq(["Java exception"])
    end
  end

  it "reads a database driver's own class in front of the server's message" do
    with_store do |store|
      {
        "PG::UndefinedTable: ERROR:  relation \"x\" does not exist"                           => "PostgreSQL error",
        "(psycopg2.errors.UndefinedColumn) column \"x\" does not exist"                       => "PostgreSQL error",
        "Mysql2::Error: Unknown column 'x' in 'where clause'"                                 => "MySQL error",
        "<font>Microsoft OLE DB Provider for SQL Server</font> <font>error '80040e14'</font>" => "OLE DB error",
      }.each do |body, label|
        leaks(store, body).should eq([label])
      end
    end
  end

  it "reads a credential past the first 64 KiB of a page or a bundle" do
    with_store do |store|
      body = "var a=1;" * 20_000 + %(k="#{PROBE_AWS_KEY_ID}")
      dets = probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\n\r\n", content_type: "application/javascript", body: body)
      dets.select(&.code.==("secret_in_body")).map(&.evidence).should eq(["AWS access key id"])
    end
  end

  it "rates the keys AWS issues to a browser Low, and the same keys elsewhere High" do
    with_store do |store|
      temporary = "ASIA" + PROBE_AWS_KEY_ID[4..]
      rate = ->(host : String, body : String) do
        det = probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\n\r\n", content_type: "application/json", host: host, body: body)
          .find(&.code.==("secret_in_body")).not_nil!
        return {det.severity, det.evidence}
      end
      low = {Gori::Store::Severity::Low, "temporary AWS credentials"}
      high = {Gori::Store::Severity::High, "AWS access key id"}
      body = %({"Credentials":{"AccessKeyId":"#{temporary}"}})
      rate.call("cognito-identity.us-east-1.amazonaws.com", body).should eq(low)
      rate.call("sts.amazonaws.com", body).should eq(low)
      rate.call("acme.test", body).should eq(high)
      rate.call("sts.amazonaws.com.evil.test", body).should eq(high)
      rate.call("sts.amazonaws.com", %({"k":"#{PROBE_AWS_KEY_ID}","t":"#{temporary}"})).should eq(high)
    end
  end

  it "does not report the name of a private range as an address" do
    with_store do |store|
      ip = ->(body : String) do
        probe_analyze_html(store, body).select(&.code.==("private_ip_leak")).map(&.evidence)
      end
      ip.call("<p>We block 10.0.0.0/8, 172.16.0.0/12 and 192.168.0.0/16.</p>").should be_empty
      ip.call("<p>10.0.0.0/8 holds 10.20.3.4</p>").should eq(["10.20.3.4"])
    end
  end

  it "does not report a loopback URL as cleartext content" do
    with_store do |store|
      codes = {"mixed_content", "mixed_passive", "insecure_form_action"}
      found = ->(host : String) do
        body = %(<script src="http://#{host}/a.js"></script><img src="http://#{host}/a.png"><form action="http://#{host}/a">)
        probe_codes_of(probe_analyze_html(store, body)).select(&.in?(codes)).sort!
      end
      {"localhost:35729", "127.0.0.1", "[::1]:3000"}.each { |host| found.call(host).should be_empty, host }
      {"localhost.example", "cdn.example", "127.0.0.1.example"}.each { |host| found.call(host).should eq(codes.to_a.sort), host }
    end
  end

  it "reports a javascript: URL that runs something, not one that does nothing or navigates" do
    with_store do |store|
      flagged = ->(js : String) { probe_codes_of(probe_analyze_html(store, %(<a href="javascript:#{js}">x</a>))).includes?("inline_js_uri") }
      flagged.call(" " * 600 + "go()").should be_true # PCRE gave up on it, and the rule with it
      flagged.call(" " * 600 + "void(0)").should be_false
      {"false", "undefined;", "{}", "0", "(void 0)", "%20void(0)", "return false;", "//", "//nop", "/**/", "#", "history.back()", "history.go(-1);",
       "window.print()", "location.reload()", "__doPostBack('ctl00$a','')", "__doPostBack(&#39;a&#39;,&#39;&#39;)"}.each do |js|
        flagged.call(js).should be_false, js
      end
      {"alert(1)", "doIt(location.hash)", "falsey()", "//%0aalert(1)", "history.back();alert(1)", "0||alert(1)", "/**/alert(1)", "print(document.cookie)"}.each do |js|
        flagged.call(js).should be_true, js
      end
      slow = "<p>#{"href=javascript://" * 13_900}>" # each of them read up to the one `>`
      Time.measure { probe_analyze_html(store, slow) }.should be < 250.milliseconds
      # Runs of blanks: read again from each of them (0.4 s), or given up on with the rest of the rule.
      blanks = " " * 20_000
      Time.measure { flagged.call("history.back(#{blanks}x").should be_true }.should be < 200.milliseconds
      link = %(<a target="_blank" href=#{blanks}//other.test/a>x</a>)
      probe_codes_of(probe_analyze_html(store, link)).should contain("reverse_tabnabbing")
    end
  end

  it "reads a driver's message through .NET's JSON escapes, and an ORM's own" do
    with_store do |store|
      {
        %q({"detail":"Incorrect syntax near \u0027x\u0027."})                                              => "SQL Server error",
        %q({"detail":"Invalid column name \u0027x\u0027."})                                                => "SQL Server error",
        %q({"detail":"42601: syntax error at or near \u0022x\u0022"})                                      => "PostgreSQL error",
        %q({"length":110,"name":"error","severity":"ERROR","code":"42703","position":"8"})                 => "PostgreSQL error",
        %q({"error":"Unknown column 'x' in 'where clause'"})                                               => "MySQL error",
        %q({"error":"Mysql2::Error: Unknown column 'x' in 'where clause'"})                                => "MySQL error",
        %q({"error":"Access denied for user 'root'@'localhost' (using password: YES)"})                    => "MySQL error",
        %q({"error":"bad connection\n(Background on this error at: https://sqlalche.me/e/20/e3q8)"})       => "SQLAlchemy error",
        %q({"message":"\nInvalid `prisma.user.findUnique()` invocation in\n/app/src/user.ts:12:34"})       => "Prisma error",
        %q({"html":"<b>Warning</b>:  Undefined variable in <b>/var/www/home.phtml</b> on line <b>12</b>"}) => "PHP error output",
        %q({"html":"<h4>A PHP Error was encountered</h4>"})                                                => "PHP error output",
      }.each { |body, label| {body, leaks(store, body)}.should eq({body, [label]}) }
      [%q({"message":"Unknown column in the table"}), %q({"severity":"ERROR","code":"E_FOO"}), %q({"doc":"the Prisma Client"}),
       %q({"doc":"Invalid column name"})].each { |body| {body, leaks(store, body)}.should eq({body, [] of String?}) }
    end
  end

  # Laravel's `@js` and Django's `escapejs` write a quote so, and .NET one inside of a string.
  it "reads a credential behind an escaped quote" do
    with_store do |store|
      found = ->(body : String, type : String) do
        probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\nContent-Type: #{type}\r\n\r\n", content_type: type, body: body)
          .select(&.code.in?("secret_in_body", "named_secret_in_body", "google_api_key_in_body")).map(&.evidence)
      end
      page = ->(json : String) { "<script>const c = JSON.parse('#{json.gsub('"', "\\u0022").gsub('-', "\\u002D")}')</script>" }
      found.call(page.call(%({"id":"#{PROBE_AWS_KEY_ID}"})), "text/html").should eq(["AWS access key id"])
      found.call(page.call(%({"key":"sk-ant-api03-#{PROBE_KEY_TAIL}Zt4Rm9Qw"})), "text/html").should eq(["Anthropic API key"])
      found.call(page.call(%({"appSecret":"#{PROBE_KEY_TAIL}"})), "text/html").should eq(["appSecret"])
      found.call(page.call(%({"maps":"AIza#{"a1" * 17}b"})), "text/html").should eq([nil])
      found.call(%({"log":"{\\u0022id\\u0022:\\u0022#{PROBE_AWS_KEY_ID}\\u0022}"}), "application/json").should eq(["AWS access key id"])
      found.call(page.call(%({"id":"x#{PROBE_AWS_KEY_ID}"})), "text/html").should be_empty
      # What rules after this one ask of the body still holds.
      Gori::Probe::Passive::BodyLeaks.unescaped("a\\u0022b\\\\u002Fc\\u0041\\u00\\u002").should eq("a\"b\\/c\\u0041\\u00\\u002")
    end
  end

  it "does not report the key id that S3 repeats from a signature it refuses" do
    with_store do |store|
      settings = "<cfg><AWSAccessKeyId>#{PROBE_AWS_KEY_ID}</AWSAccessKeyId>\n<AWSSecretKey>x</AWSSecretKey></cfg>"
      probe_codes_of(probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\nContent-Type: application/xml\r\n\r\n",
        content_type: "application/xml", body: settings)).should contain("secret_in_body")
      error = "<Error><Code>SignatureDoesNotMatch</Code><AWSAccessKeyId>#{PROBE_AWS_KEY_ID}</AWSAccessKeyId></Error>"
      probe_codes_of(probe_analyze(store, resp_head: "HTTP/1.1 403 X\r\nContent-Type: application/xml\r\n\r\n",
        content_type: "application/xml", body: error, status: 403)).should_not contain("secret_in_body")
    end
  end

  it "reads a Supabase service_role key as a secret, wherever in a script it is, and its anon key as public" do
    with_store do |store|
      token = ->(claims : String) { "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.#{Base64.urlsafe_encode(claims, padding: false)}.#{"s3cr3tSig" * 4}" }
      found = ->(body : String) do
        probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\nContent-Type: application/javascript\r\n\r\n",
          content_type: "application/javascript", body: body)
          .select(&.code.in?("secret_in_body", "jwt_in_body")).map { |d| {d.severity, d.evidence} }
      end
      anon = token.call(%({"iss":"supabase","ref":"abcdefghijklmnopqrst","role":"anon","iat":1}))
      service = token.call(%({"iss":"supabase","ref":"abcdefghijklmnopqrst","role":"service_role","iat":1}))
      info = {Gori::Store::Severity::Info, nil}
      found.call(%(createClient(u,"#{anon}"))).should eq([info])
      found.call(%(createClient(u,"#{anon}","#{service}"))).should eq([{Gori::Store::Severity::High, "Supabase service_role key"}, info])
      found.call("#{"var a=1;" * 12_000}createClient(u,\"#{service}\")").should contain({Gori::Store::Severity::High, "Supabase service_role key"})
    end
  end

  it "reads the whole of a script longer than the client cap for a secret, not of a page" do
    with_store do |store|
      token = "ghp" + "_#{"a1" * 18}"
      found = ->(type : String, at : Int32) do
        probe_codes_of(probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\nContent-Type: #{type}\r\n\r\n",
          content_type: type, body: "#{"var a=1;".ljust(16) * (at // 16)}var t=\"#{token}\";#{"var b=2;" * 100}")).includes?("secret_in_body")
      end
      found.call("application/javascript", 700 * 1024).should be_true
      found.call("application/javascript", Gori::Probe::Passive::Context::LONG_SCRIPT_CAP + 1024).should be_false
      found.call("text/html", 700 * 1024).should be_false
    end
  end

  it "reads a key out of a file S3 or Debian gave a type of its own" do
    with_store do |store|
      key = "-----BEGIN RSA PRIVATE KEY-----\n#{"MIIEpAIB" * 8}\n"
      ["binary/octet-stream", "application/x-trash", "application/octet-stream"].each do |type|
        probe_codes_of(probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\nContent-Type: #{type}\r\n\r\n", content_type: type, body: key))
          .should contain("secret_in_body"), type
      end
    end
  end

  it "reads what a database says to a value of the wrong type or a missing table" do
    with_store do |store|
      {
        %q({"message":"Cast to ObjectId failed for value \"abc'\" (type string) at path \"_id\" for model \"User\""})                               => "MongoDB error",
        %({"ok":0.0,"errmsg":"not authorized on shop to execute command { find: \\"#{"u" * 400}\\" }","code":7548706,"codeName":"Location7548706"}) => "MongoDB error",
        "ERROR: relation \"users\" does not exist at org.postgresql.core.v3.QueryExecutorImpl"                                                      => "PostgreSQL error",
        %q({"ok":0,"code":2,"codeName":"BadValue"})                                                                                                 => "MongoDB error",
        "MongoServerError: unknown operator: $foo"                                                                                                  => "MongoDB error",
        %q({"error":"invalid input syntax for type integer: \"1'\""})                                                                               => "PostgreSQL error",
        %q({"error":"invalid input value for enum status: \"x\""})                                                                                  => "PostgreSQL error",
        "pq: syntax error in WHERE"                                                                                                                 => "PostgreSQL error",
        %q({"error":"relation \"usrs\" does not exist"})                                                                                            => "PostgreSQL error",
        "Table 'shop.usrs' doesn't exist"                                                                                                           => "MySQL error",
        "no such table: usrs"                                                                                                                       => "SQLite error",
        %q({"error":"near \"FROM\": syntax error"})                                                                                                 => "SQLite error",
        %q(unrecognized token: "'1")                                                                                                                => "SQLite error",
        "Conversion failed when converting the varchar value 'x' to data type int."                                                                 => "SQL Server error",
        "The multi-part identifier could not be bound."                                                                                             => "SQL Server error",
        "Code: 62. DB::Exception: Failed at position 8"                                                                                             => "ClickHouse error",
        "PreparedStatementCallback; bad SQL grammar [select 1]"                                                                                     => "SQL error",
        "error returned from database: column missing"                                                                                              => "SQL error",
        "<h1>Software error:</h1>\n<pre>Can't locate Foo.pm</pre>"                                                                                  => "Perl error",
      }.each { |body, label| {body, leaks(store, body)}.should eq({body, [label]}) }
      # Plain words, on a page that is no error, and near misses.
      ["The relation \"works for\" does not exist in this model", "no such table: usrs", "Table 'shop.usrs' doesn't exist yet"].first(2)
        .each { |body| {body, leaks(store, body, 200)}.should eq({body, [] of String?}) }
      ["User does not exist", "Your seat does not exist: Table 4", %q({"code":1001,"codeName":"SESSION_EXPIRED"}), %q({"error":"column \"email\" does not exist in the uploaded file"}), "no such page: usrs", "DB exception"]
        .each { |body| {body, leaks(store, body)}.should eq({body, [] of String?}) }
      leaks(store, %(<div id="error"><p class="wpdberror"><strong>WordPress database error:</strong> [Unknown]</p></div>), 200).should eq(["WordPress database error"])
    end
  end

  it "knows the frames and errors of the runtimes that print them their own way" do
    with_store do |store|
      {
        "java.lang.Exception: x\n\tat controllers.Home$.index(Home.scala:21)"                               => ["Java stack frame", "Java exception"],
        %q({"stackTrace":["  File \"/var/task/app.py\", line 9, in handler\n    x()\n"]})                   => ["Python stack frame"],
        "Error: boom\n    at /srv/app/index.js:10:3\n    at async /srv/app/b.js:3:1"                        => ["Node.js stack frame"],
        "Error: boom\n    at async Object.get [as x] (/srv/app/index.js:10:3)"                              => ["Node.js stack frame"],
        "Error: boom\r\n    at new Foo (C:\\app\\b.js:3:1)\r\n"                                             => ["Node.js stack frame"],
        "error: boom\n      at file:///app/main.ts:5:9"                                                     => ["Node.js stack frame"],
        "thread 'main' (12) panicked at src/main.rs:12:5:\ncalled `Option::unwrap()`"                       => ["Rust panic"],
        "** (KeyError) key :name not found\n    (app 0.1.0) lib/a/page.ex:7: AppWeb.PageController.index/2" => ["Elixir stack frame"],
        "Can't locate object method \"x\" via package \"Y\" at /usr/lib/cgi-bin/a.pl line 12."              => ["Perl error"],
        "The error occurred in <b>C:/inetpub/wwwroot/a.cfm: line 12</b>"                                    => ["ColdFusion error"],
        "/usr/local/openresty/lua/a.lua:12: attempt to index a nil value (local 'x')"                       => ["Lua error"],
        "jinja2.exceptions.UndefinedError: 'x' is undefined"                                                => ["Python exception"],
        "django.db.utils.OperationalError: could not connect"                                               => ["Python exception"],
        %q(Twig\\Error\\SyntaxError: Unexpected token in "a.twig" at line 3)                                => ["Twig error"],
        "FreeMarker template error (DEBUG mode; use RETHROW in production!):"                               => ["FreeMarker error"],
        "DB2 SQL Error: SQLCODE=-104, SQLSTATE=42601, SQLERRMC=x"                                           => ["DB2 error"],
        %q({"query":"SELECT u.id FROM user u","parameters":[],"driverError":{"length":109,"severity":"X"}}) => ["SQL error"],
        %q({"name":"QueryFailedError","driverError":{"name":"error"}})                                      => ["SQL error"],
        %q({"driverError":{"errorNum":942,"offset":14}})                                                    => ["SQL error"],
        %q({"name":"SequelizeUniqueConstraintError","fields":{"email":"a"}})                                => ["SQL error"],
      }.each { |body, labels| {body, leaks(store, body)}.should eq({body, labels}) }
      ["Meet at new York (12:30:15)", "    at the office, 10:30:15", "see lib/page.ex:7: the index/2 function", "Look at line 12.", "at a.pl line",
       "The error occurred in the office", "config.lua:12: attempts", "a new thread 'main' was started", %q({"driverError":null}), %q({"driverError":{"title":"Driver not found"}}), %q({"driverError":{"code":"NOT_FOUND"}}), %q({"Twig\\Error\\LoaderError":"/src/a"}), %q(throws Twig\Error\LoaderError when), %q({"name":"SequelizeStore"})]
        .each { |body| {body, leaks(store, body)}.should eq({body, [] of String?}) }
    end
  end

  it "reads what a database says to an ordinary statement that does not fit" do
    with_store do |store|
      {
        %q({"error":"operator does not exist: integer = text"})                                  => "PostgreSQL error",
        "column u.pasword does not exist"                                                        => "PostgreSQL error",
        "function lower(integer) does not exist"                                                 => "PostgreSQL error",
        "syntax error at end of input"                                                           => "PostgreSQL error",
        "value too long for type character varying(20)"                                          => "PostgreSQL error",
        %q({"error":"value \"99999999999\" is out of range for type integer"})                   => "PostgreSQL error",
        %q(column "u.id" must appear in the GROUP BY clause or be used in an aggregate function) => "PostgreSQL error",
        "permission denied for table users"                                                      => "PostgreSQL error",
        "Incorrect syntax near the keyword 'WHERE'."                                             => "SQL Server error",
        "Procedure or function 'GetUser' expects parameter '@id', which was not supplied."       => "SQL Server error",
        "Could not find stored procedure 'dbo.GetUser'."                                         => "SQL Server error",
        "Error converting data type varchar to int."                                             => "SQL Server error",
        "Cannot insert the value NULL into column 'name'"                                        => "SQL Server error",
        "String or binary data would be truncated."                                              => "SQL Server error",
        "[Microsoft][ODBC Driver 17 for SQL Server][SQL Server]Login failed"                     => "SQL Server error",
        "Data too long for column 'name' at row 1"                                               => "MySQL error",
        "Incorrect integer value: 'abc' for column 'id' at row 1"                                => "MySQL error",
        "Field 'email' doesn't have a default value"                                             => "MySQL error",
        "Column 'id' in where clause is ambiguous"                                               => "MySQL error",
        "XPATH syntax error: '~8.0.36'"                                                          => "MySQL error",
      }.each { |body, label| {body, leaks(store, body)}.should eq({body, [label]}) }
      ["value too long for type character varying(20)", "permission denied for table users"].each { |body| leaks(store, body, 200).should be_empty }
      ["The column does not exist", "the operator does not exist in this region", "This field is ambiguous",
       "Permission denied for tables", "Value is out of range"].each { |body| {body, leaks(store, body)}.should eq({body, [] of String?}) }
    end
  end

  it "reads a .NET trace that has no source positions, and a frame as Jackson writes it" do
    with_store do |store|
      {
        %q({"Message":"An error has occurred.","StackTrace":"   at Acme.Web.CartController.Get(Int32 id)\r\n   at lambda_method(Closure , Object)"}) => ".NET stack frame",
        "Oops\n   at Acme.Web.Cart.Get(Int32 id)\r\n   at Acme.Web.Global.Run()\r\n"                                                                 => ".NET stack frame",
        "   at Acme.Web.Cart.Get(Int32 id) in c:\\src\\Cart.vb:line 12"                                                                              => ".NET stack frame",
        %q({"stackTrace":[{"methodName":"get","fileName":"Cart.java","lineNumber":42,"className":"com.acme.Cart"}]})                                 => "Java stack frame",
      }.each { |body, label| {body, leaks(store, body)}.should eq({body, [label]}) }
      # Java's own lines without a position, and prose that is laid out alike.
      leaks(store, "\tat com.acme.Cart.get(Native Method)\n\tat com.acme.Cart.run(Unknown Source)\n").should be_empty
      leaks(store, %q({"stacktrace":"at the time of writing (see below)"})).should be_empty
    end
  end

  # GraphQL and JSON-RPC say in the body what the status does not.
  it "reads an error answer that GraphQL or JSON-RPC sent with a 200" do
    with_store do |store|
      message = "Cannot read properties of undefined (reading 'id')"
      [%({"errors":[{"message":"#{message}","path":["user"]}],"data":null}), %({"data":{"user":null},"errors":[{"message":"#{message}"}]}),
       %({"jsonrpc":"2.0","id":1,"error":{"code":-32603,"message":"#{message}"}})].each do |body|
        {body, leaks(store, body, 200)}.should eq({body, ["JavaScript exception message"]})
      end
      [%({"data":{"post":{"title":"#{message}"}}}), %({"errors":[],"data":{"title":"#{message}"}}), %({"message":"#{message}"}),
       %({"jsonrpc":"2.0","id":1,"result":{"text":"#{message}"}})].each do |body|
        {body, leaks(store, body, 200)}.should eq({body, [] of String?})
      end
    end
  end

  it "names an error once, however many of its spellings are there" do
    with_store do |store|
      leaks(store, %(MongoServerError: bad\n{"code":2,"codeName":"BadValue"})).should eq(["MongoDB error"])
    end
  end

  it "reads a Go trace, an Oracle error and a PHP frame inside a JSON string" do
    with_store do |store|
      leaks(store, %q({"stack":"panic: boom\n\ngoroutine 7 [running]:\nmain.main()"})).should eq(["Go stack trace"])
      leaks(store, %q({"error":"failed:\nORA-00933: SQL command not properly ended"})).should eq(["Oracle error"])
      leaks(store, "#0 /var/www/app/Kernel.php(120): App\\Kernel->handle()\n#1 /var/www/index.php(9): run()").should_not be_empty
      leaks(store, "see Kernel.php(120) for the list").should be_empty
    end
  end

  # What an API sends back for a second sign-up, or for a row that others refer to.
  it "reads a broken constraint, which names the table and the key" do
    with_store do |store|
      {
        %q({"error":"duplicate key value violates unique constraint \"users_email_key\""})                                        => "PostgreSQL error",
        %q({"error":"null value in column \"id\" of relation \"t\" violates not-null constraint"})                                => "PostgreSQL error",
        %q({"error":"Duplicate entry 'a@b.test' for key 'users.email'"})                                                          => "MySQL error",
        %q({"error":"Duplicate entry \u0027a@b.test\u0027 for key \u0027users.email\u0027"})                                      => "MySQL error",
        %q({"error":"Cannot delete or update a parent row: a foreign key constraint fails (`shop`.`orders`, CONSTRAINT `fk` …)"}) => "MySQL error",
        %q({"error":"Violation of UNIQUE KEY constraint 'UQ_Users'. Cannot insert duplicate key in object 'dbo.Users'."})         => "SQL Server error",
        %q({"error":"The INSERT statement conflicted with the FOREIGN KEY constraint \"FK_Orders\"."})                            => "SQL Server error",
        %q({"error":"UNIQUE constraint failed: users.email"})                                                                     => "SQLite error",
        "Invalid `prisma.$queryRaw()` invocation:"                                                                                => "Prisma error",
        "Invalid `this.db.user.create()` invocation in /srv/app.ts"                                                               => "Prisma error",
      }.each { |body, label| {body, leaks(store, body, 409)}.should eq({body, [label]}) }
      ["This violates our unique constraint on names", "Duplicate entry for key accounts", "The constraint failed to load",
       "Invalid `user` value"].each { |body| {body, leaks(store, body, 409)}.should eq({body, [] of String?}) }
    end
  end

  # `err.message` or `str(e)` on its own names a member of the code. The same words fill scripts and
  # documentation, so only an error answer counts.
  it "reads the message of a runtime's exception in an error answer" do
    with_store do |store|
      {
        %q({"message":"Cannot invoke \"com.acme.User.getId()\" because \"user\" is null"})                 => "Java exception message",
        %q({"message":"Cannot read properties of undefined (reading 'id')"})                               => "JavaScript exception message",
        %q({"message":"Cannot read property 'id' of null"})                                                => "JavaScript exception message",
        %q({"detail":"'NoneType' object is not subscriptable"})                                            => "Python exception message",
        %q({"message":"Call to a member function getId() on null"})                                        => "PHP exception message",
        %q({"message":"Call to undefined method App\\Models\\User::foo()"})                                => "PHP exception message",
        %q({"message":"undefined method 'name' for nil"})                                                  => "Ruby exception message",
        %q({"error":"runtime error: invalid memory address or nil pointer dereference"})                   => "Go exception message",
        %q({"error":"json: cannot unmarshal string into Go struct field User.age of type int"})            => "Go exception message",
        %q({"error":"Key: 'Login.Email' Error:Field validation for 'Email' failed on the 'required' tag"}) => "Go exception message",
        %q({"message":"Object reference not set to an instance of an object."})                            => ".NET exception message",
        %q({"message":"JSON parse error: Cannot deserialize value of type `int` from String \"x\""})       => "Java exception message",
        %q({"message":"Failed to convert value of type 'java.lang.String' to required type 'long'"})       => "Java exception message",
        %q({"message":"No enum constant com.acme.Status.FOO"})                                             => "Java exception message",
        %q({"message":"Cannot destructure property 'id' of 'req.body' as it is undefined."})               => "JavaScript exception message",
        %q({"message":"connect ECONNREFUSED 10.1.2.3:5432"})                                               => "JavaScript exception message",
        %q({"message":"ENOENT: no such file or directory, open '/srv/app/x.json'"})                        => "JavaScript exception message",
        %q({"detail":"invalid literal for int() with base 10: 'abc'"})                                     => "Python exception message",
        %q({"detail":"'User' object has no attribute 'naem'"})                                             => "Python exception message",
        %q({"message":"Undefined array key \"id\""})                                                       => "PHP exception message",
        %q({"error":"dial tcp: lookup db.internal: no such host"})                                         => "Go exception message",
      }.each do |body, label|
        {body, leaks(store, body)}.should eq({body, [label]})
        {body, leaks(store, body, 200)}.should eq({body, [] of String?})
      end
    end
  end

  it "reads .NET's seam between two traces and Drupal's own error line" do
    with_store do |store|
      leaks(store, %q({"trace":"--- End of inner exception stack trace ---"})).should eq([".NET stack frame"])
      drupal = %q(<em class="placeholder">PDOException</em>: x in <em class="placeholder">f()</em> (line <em class="placeholder">12</em> of <em class="placeholder">core/x.php</em>).)
      leaks(store, drupal, 200).should eq(["PHP error output"])
    end
  end

  it "passes over the field of a bug report, and a word that only looks like an Oracle code" do
    with_store do |store|
      leaks(store, "Steps:\nStack trace:\n(paste it here)", 200).should be_empty
      leaks(store, "Stack trace:\n\nHost: api.acme.com:8080\nSteps to reproduce:\n1. open", 200).should be_empty
      leaks(store, "Stack trace:\n#0 /srv/a.php(3): f()\n", 200).should contain("stack trace")
      {
        "   at System.Linq.Enumerable.First[TSource](IEnumerable`1 source)", "java.base/java.lang.Thread.run(Thread.java:829)",
        "main.handler\n\t/app/main.go:12", "   0: acme::handler\n             at ./src/main.rs:12:5",
        "TypeError: x is not a function\n    at f (/app/x.js:1:2)", "  File \"/app/x.py\", line 3, in f",
      }.each { |frame| leaks(store, "Error: 1\nStack trace:\n#{frame}\n", 200).should contain("stack trace"), frame }
      leaks(store, "Order code ORA-10250 (orange)", 200).should be_empty
      leaks(store, "ORA-00933: SQL command not properly ended", 200).should eq(["Oracle error"])
      leaks(store, "<b>ORA-06550</b>: line 1, column 7", 200).should eq(["Oracle error"])
      leaks(store, %q({"code":"ORA-00942"})).should eq(["Oracle error"])
      leaks(store, "Message: x\nStack trace:\r\n   at Acme.Orders.Service.Load(Int32 id)\n").should contain("stack trace")
      leaks(store, "Error\nStack trace:\n  main.main\n").should contain("stack trace")
    end
  end

  # A list of errors to leave out of a report, as Sentry's loader has it, on the page of a 404.
  it "reads the message of an exception outside of scripts only" do
    with_store do |store|
      page = ->(body : String, type : String) {
        probe_analyze(store, resp_head: "HTTP/1.1 404 X\r\nContent-Type: #{type}\r\n\r\n", content_type: type, body: body, status: 404)
          .select(&.code.==("error_stack_leak")).map(&.evidence)
      }
      list = %q(ignoreErrors:["Cannot read property 'x' of undefined"])
      page.call("<html><script>S.init({#{list}})</script><p>Not found</p></html>", "text/html").should be_empty
      page.call("S.init({#{list}})", "application/javascript").should be_empty
      page.call("<html><script>a()</script><p>Cannot read property 'x' of undefined</p></html>", "text/html")
        .should eq(["JavaScript exception message"])
    end
  end

  it "reads the whole of a page for a private address, and neither an arc nor a release for one" do
    with_store do |store|
      ip = ->(body : String) { probe_analyze_html(store, body).select(&.code.==("private_ip_leak")).map(&.evidence) }
      ip.call("<p>" + "lorem ipsum " * 8_000 + %(</p><script src="http://192.168.77.10/a.js"></script>)).should eq(["192.168.77.10"])
      ip.call(%(<path d="M1 1a9.75 9.75 0 10-10.421 10.42.75.75 0 01-.107 1.496"/>)).should be_empty
      ip.call(%(<path d="M1 1a68 68 0 0 1-1.54 10.74.8.8 0 0 1-.76.64"/>)).should be_empty
      ip.call(%(<path d="M1 1"/><pre>tcp 10.42.75.75 0 0 LISTEN</pre>)).should eq(["10.42.75.75"])
      ip.call(%(<img src="https://cdn.acme.test/window/10.13.0.5-release_5314/icons/sprites.png">)).should be_empty
    end
  end

  it "finds a key right behind an escape" do
    with_store do |store|
      key = "gh" + "p_a7Kd92LmQx4TzRb81VnYc3WsPfG65HjEuXoN"
      found = ->(body : String) { probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n", content_type: "application/json", body: body).any?(&.code.==("secret_in_body")) }
      ["\\n", "\\t", "\\u003d", "\\u0026", "\\u003e", "%3D", "\\u001b[32m", "\\u001b[1;32m"].each do |mark|
        {mark, found.call(%({"log":"token:#{mark}#{key}"}))}.should eq({mark, true})
      end
      # Letters of a word are no escape.
      ["n", "zz", "%zz"].each { |mark| {mark, found.call(%({"log":"token:#{mark}#{key}"}))}.should eq({mark, false}) }
    end
  end

  it "takes the errors of a batched GraphQL answer for an error" do
    with_store do |store|
      body = %([{"errors":[{"message":"java.lang.NullPointerException: x\\n\\tat com.shop.user.UserService.load(UserService.java:88)"}],"data":null}])
      probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n", content_type: "application/json", body: body)
        .select(&.code.==("error_stack_leak")).map(&.severity.label).uniq!.should eq(["medium"])
    end
  end

  it "finds a button that sends the form over http, and a javascript: URL behind a space" do
    with_store do |store|
      found = ->(tag : String) { probe_codes_of(probe_analyze_html(store, tag)).select(&.in?("insecure_form_action", "inline_js_uri")) }
      found.call(%(<form action="/a"><button formaction="http://acme.test/pay">x</button></form>)).should eq(["insecure_form_action"])
      found.call(%(<button formaction="https://acme.test/pay">x</button>)).should be_empty
      found.call(%(<button data-formaction="http://acme.test/pay">x</button>)).should be_empty
      found.call(%(<a href="/docs?x&formaction=http://acme.test/pay">x</a><p>formaction="http://acme.test/pay"</p>)).should be_empty
      found.call(%(<button title="use formaction=http://acme.test/pay">x</button>)).should be_empty
      found.call(%(<button onclick="a>b&&go()" formaction="http://acme.test/pay">x</button>)).should eq(["insecure_form_action"])
      found.call(%(<a href=" javascript:run(q)">x</a>)).should eq(["inline_js_uri"])
    end
  end

  it "tells the address in a log on a page with a drawing from an arc" do
    with_store do |store|
      found = ->(text : String) { probe_codes_of(probe_analyze_html(store, "<svg><path d='M0 0'/></svg>#{text}")).includes?("private_ip_leak") }
      ["<td>10.0.0.12 200 1024</td>", "<pre>10.20.3.12,443,100</pre>", "<pre>node1 10.0.0.5 443 1 0 12</pre>", "<pre>3,10.0.0.5,80,1,0,42</pre>"].each { |text| {text, found.call(text)}.should eq({text, true}) }
      found.call(%(<path d="M1 1a68 68 0 0 1-1.54 10.42.75.75 0 01-.1 1"/>)).should be_false
    end
  end

  it "knows what parsers, drivers and runtimes say of a request they could not take" do
    with_store do |store|
      {
        %({"error":"strconv.Atoi: parsing "abc": invalid syntax"})                                                     => "Go exception message",
        %({"error":"sql: no rows in result set"})                                                                      => "Go exception message",
        %({"error":"open /srv/app/data/7.json: no such file or directory"})                                            => "Go exception message",
        %({"error":"Get "http://billing:8080/v1/7": context deadline exceeded"})                                       => "Go exception message",
        %({"message":"For input string: "abc""})                                                                       => "Java exception message",
        %({"message":"Required request body is missing: public void a.b.C.d(a.b.E)"})                                  => "Java exception message",
        %({"message":"class java.lang.String cannot be cast to class java.lang.Integer"})                              => "Java exception message",
        %({"message":"Index 5 out of bounds for length 3"})                                                            => "Java exception message",
        %({"message":"could not execute statement"})                                                                   => "SQL error",
        %({"message":"db.users.findById is not a function"})                                                           => "JavaScript exception message",
        %({"error":"undefined local variable or method `usr' for main:Object"})                                        => "Ruby exception message",
        %({"error":"no implicit conversion of String into Integer"})                                                   => "Ruby exception message",
        %({"detail":"get_user() missing 1 required positional argument: 'id'"})                                        => "Python exception message",
        %({"detail":"unsupported operand type(s) for +: 'int' and 'str'"})                                             => "Python exception message",
        %({"detail":"Field 'id' expected a number but got 'abc'."})                                                    => "Python exception message",
        %({"Message":"Sequence contains no elements"})                                                                 => ".NET exception message",
        %({"Message":"Login failed for user 'app'."})                                                                  => "SQL Server error",
        %({"message":"User: arn:aws:sts::123456789012:assumed-role/api/x is not authorized to perform: s3:GetObject"}) => "AWS error",
        %({"error":{"root_cause":[{"type":"parsing_exception","reason":"x"}]}})                                        => "Elasticsearch error",
        %({"message":"App\\\\Cart::add(): Argument #1 ($id) must be of type int, string given"})                       => "PHP exception message",
      }.each do |body, label|
        leaks(store, body).should eq([label]), body
        leaks(store, body, 200).should be_empty, body
      end
      [%({"message":"x is not defined in your plan"}), %({"message":"Password is not a function of age"}), %({"message":"Login failed for user"}),
       %({"message":"The list is out of range"}), %({"message":"You are not authorized to perform this action"})].each { |body| leaks(store, body).should be_empty, body }
    end
  end

  it "rates an error that a page, a script or a guide only writes about as quoted" do
    with_store do |store|
      sql = "SQLSTATE[42S22]: Column not found"
      found = ->(type : String, body : String) do
        probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\nContent-Type: #{type}\r\n\r\n", content_type: type, body: body)
          .select(&.code.==("error_stack_leak")).map(&.severity.label)
      end
      {
        {"text/html", "<h1>Fix</h1><pre><code class=x>#{sql}</code></pre>"}, {"text/html", "<title>php - #{sql}</title><h1>#{sql}</h1>"},
        {"application/javascript", %(const m={"42S22":"#{sql}"};)}, {"text/markdown", "# Errors\n#{sql}\n"},
      }.each { |(type, body)| found.call(type, body).should eq(["low"]), body }
      {
        {"text/html", "<title>Shop</title><p>#{sql}</p>"}, {"text/html", "<code>SELECT 1</code><p>#{sql}</p>"}, {"text/html", "<pre>#{sql}</pre>"},
        {"application/json", %({"message":"#{sql}"})}, {"text/plain", sql},
        {"application/javascript", "<br />\n<b>Warning</b>:  x in <b>/srv/a.php</b> on line <b>12</b><br />\nvar a=1;"},
      }.each { |(type, body)| found.call(type, body).should eq(["medium"]), body }
    end
  end

  it "reads the line of a PHP error as Xdebug prints it" do
    with_store do |store|
      probe_analyze_html(store, "<th>Warning: Undefined variable $x in /srv/a.php on line <i>7</i></th>")
        .select(&.code.==("error_stack_leak")).map(&.evidence).should eq(["PHP error output"])
    end
  end

  it "takes the address that shows how to fill a field in, a range's last one and a release for no host" do
    with_store do |store|
      found = ->(html : String) { probe_codes_of(probe_analyze_html(store, html)).includes?("private_ip_leak") }
      [%(<input name="gw" placeholder="192.168.1.1">), %(<textarea placeholder="e.g. 10.0.0.1"></textarea>), "<small>an address such as 192.168.1.10</small>",
       "<td>10.0.0.0 - 10.255.255.255</td>", %(<meta name="app-version" content="10.4.0.2">), %(<script>{"latest":"10.2.0.14"}</script>),
       %(<script>{"versions":["10.2.0.14","10.2.0.13"]}</script>)].each { |html| {html, found.call(html)}.should eq({html, false}) }
      [%(<input name="gw" value="192.168.1.1">), %(<input placeholder="Host" value="10.0.0.5">), "<p>such a host is 10.0.0.5</p>", %(<meta name="origin" content="10.4.0.2">),
       %(<script>{"servers":["10.2.0.14"]}</script>)].each { |html| {html, found.call(html)}.should eq({html, true}) }
    end
  end

  it "reads JSON that is served as a script, and what PHP printed in front of one" do
    with_store do |store|
      found = ->(type : String, body : String) do
        probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\nContent-Type: #{type}\r\n\r\n", content_type: type, body: body)
          .select(&.code.==("error_stack_leak")).map(&.severity.label).uniq!
      end
      sql = "SQLSTATE[42S22]: Column not found"
      warning = "<br />\n<b>Warning</b>:  Can't use x in <b>/srv/a.php</b> on line <b>12</b><br />\n"
      [%({"ok":0,"error":"#{sql}"}), %(cb({"error":"#{sql}"});), %(cb({error:"#{sql}"});), %(/**/ typeof cb === 'function' && cb({"error":"#{sql}"});), "#{warning}var a=1;"]
        .each { |body| {body, found.call("application/javascript", body)}.should eq({body, ["medium"]}) }
      [%(define(["a"],function(){return "#{sql}"})), %(Search.setIndex({"docs":["#{sql}"]})), %(i18n.addMessages({"db":"#{sql}"})), %(requirejs(["a"],function(){return "#{sql}"})), %(webpackJsonp([[1],{2:function(e){e.exports="#{sql}"}}]))].each { |body| {body, found.call("application/javascript", body)}.should eq({body, ["low"]}) }
      title = "\nWarning: Undefined variable $title in /srv/header.php on line 5\n"
      found.call("text/html", "<title>#{title}</title><p>x</p>").should eq(["medium"])
    end
  end

  it "takes a failed login for SQL Server's only where that says so" do
    with_store do |store|
      message = %({"Message":"Login failed for user 'ann'."})
      leaks(store, message, 401).should be_empty
      leaks(store, message, 500).should eq(["SQL Server error"])
      leaks(store, %({"Message":"[Microsoft][ODBC Driver 17 for SQL Server]Login failed for user 'ann'."}), 400).should contain("SQL Server error")
    end
  end

  it "is through a body of nothing but names at once" do
    with_store do |store|
      body = %({"message":"#{"$" * 60_000} #{"$a" * 30_000} is not a function"})
      Time.measure { leaks(store, body) }.should be < 400.milliseconds
    end
  end

  it "reads the names of a version, and none in the name of a server" do
    with_store do |store|
      found = ->(body : String, target : String) { probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n", content_type: "application/json", body: body, target: target).select(&.code.==("private_ip_leak")).map(&.evidence) }
      %w[app_ver appVer os_ver minVer latestVer verName version appVersion minVersionCode APP_VER verCd].each { |key| found.call(%({"#{key}":"10.4.2.1"}), "/").should be_empty, key }
      %w[server driver cover receiver dbServer serverIp apiServer serverName DRIVER verdict nodeVerifier].each { |key| found.call(%({"#{key}":"10.4.2.1"}), "/").should eq(["10.4.2.1"]), key }
      # The address that the request asked about is no news, and another one beside it is.
      found.call(%({"up":"10.0.0.9"}), "/ping?host=10.0.0.9").should be_empty
      found.call(%({"up":"http://10.0.0.9/x"}), "/ping?url=http%3A%2F%2F10.0.0.9%2Fx").should be_empty
      found.call(%({"up":"10.0.0.9","via":"10.0.0.77"}), "/ping?host=10.0.0.9").should eq(["10.0.0.77"])
      found.call(%({"up":"10.0.0.9"}), "/ping?host=10.0.0.99").should eq(["10.0.0.9"])
    end
  end

  it "passes over the exceptions that a script names in a string" do
    with_store do |store|
      found = ->(type : String, body : String, status : Int32, target : String) do
        probe_analyze(store, resp_head: "HTTP/1.1 #{status} OK\r\n\r\n", status: status, content_type: type, body: body, target: target)
          .select(&.code.==("error_stack_leak")).map(&.evidence)
      end
      named = %(var known={"java.lang.NullPointerException: Cannot invoke":1};)
      found.call("text/javascript", named, 200, "/assets/app-3f2a.js?v=2").should be_empty
      # What an application answers as a script has no such address.
      {"/dwr/call/plaincall/Order.find.dwr" => %(dwr.engine._remoteHandleException('0','0',{message:"java.lang.NullPointerException: null"});),
       "/api/order?callback=cb"             => %(cb({resultCode:"E999",resultMsg:"java.lang.NullPointerException: null"})),
       "/api/order.js?callback=cb"          => %(cb({resultMsg:"java.lang.NullPointerException: null"})),
      }.each { |target, body| {target, found.call("text/javascript", body, 200, target)}.should eq({target, ["Java exception"]}) }
      # A frame says more than a name: what webpack serves when a build failed.
      frames = %(throw new Error("Module build failed:\\nSyntaxError: /srv/shop/src/App.js\\n    at Parser._raise (/srv/shop/node_modules/parser/index.js:541:17)\\n    at Parser.next (/srv/shop/node_modules/parser/index.js:12:3)");)
      found.call("text/javascript", frames, 200, "/static/js/main.js").should eq(["Node.js stack frame"])
      found.call("text/javascript", named, 500, "/app.js").should eq(["Java exception"])
      found.call("application/json", %({"error":"java.lang.NullPointerException: Cannot invoke"}), 500, "/api").should eq(["Java exception"])
    end
  end

  it "tells an address from the numbers of a path and from the network of every home" do
    with_store do |store|
      ip = ->(body : String) { probe_analyze_html(store, body).select(&.code.==("private_ip_leak")).map(&.evidence) }
      drawing = ->(data : String) { ip.call(%(<svg><path class="st2" d="#{data}"/></svg>)) }
      drawing.call("M160.1,109.2c2.2.9,8.1.5,10.7.5.4-1,.8-2.1,1.2-3.1").should be_empty
      drawing.call("M160.1,109.2c8.1.5,10.7.5.4 12-3.5,2.1,1.2").should be_empty
      ip.call("<svg><path d='M1 1'/></svg><p>v1.5,10.7.5.4, 20 ms</p>").should eq(["10.7.5.4"])
      ip.call("<p>HBA 192.168.1.0/24, docker0 172.17.0.0/16</p>").should be_empty
      ip.call("<p>allow 10.20.30.0/24</p>").should be_empty # a page tells how to set one up
      probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\n\r\n", content_type: "application/json", body: %({"allow":"10.20.30.0/24"}))
        .select(&.code.==("private_ip_leak")).map(&.evidence).should eq(["10.20.30.0"])
      ip.call("<p>HBA 192.168.1.0/24 on 192.168.1.7</p>").should eq(["192.168.1.7"])
      # A log beside a drawing: the time taken, the address, the status and the time again.
      ["0.004 10.20.30.40 200 0.512", "t1,0.5,10.20.30.40,443,0.25"].each { |line| ip.call("<svg><path d='M1 1'/></svg><pre>#{line}</pre>").should eq(["10.20.30.40"]) }
    end
  end

  it "reads a private address in a script where it is the host of a URL or behind a key that says so" do
    with_store do |store|
      found = ->(body : String) do
        probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\n\r\n", content_type: "application/javascript", body: body)
          .select(&.code.==("private_ip_leak")).map(&.evidence)
      end
      {
        %(//var url = "http://10.47.58.98/search/service.do";) => "10.47.58.98",
        %(new WebSocket(`wss://172.20.4.11:9001/live`))        => "172.20.4.11",
        %(JSON.parse('{"gw":"http:\\/\\/10.20.30.41\\/v1"}'))  => "10.20.30.41",
        "NetFunnel.TS_HOST        \t= '192.168.140.2';"        => "192.168.140.2",
        %(k={uru:{hostname:"10.83.33.55",basePath:"/v1/"}})    => "10.83.33.55",
        %(s="{\\"apiHost\\":\\"10.83.33.55\\"}")               => "10.83.33.55",
        # Far behind in a bundle, where the first megabytes are read.
        %(#{"function a(e){return e}\n" * 12_000}b="http://10.40.3.7/api") => "10.40.3.7",
      }.each { |body, address| {address, found.call(body)}.should eq({address, [address]}) }
      [%(t.VERSION="10.13.1.2";n.serverVersion="10.2.33.4"), %(w=["w43","10.1.5.0"]), %({status:"10.20.0.15"}), %(u.startsWith("http://10.")),
       %({example:"http://10.1.2.80:8080/hook"}), %(a({placeholder:"http://192.168.20.15:11434"})), %(examples:["https://10.20.0.4/webhook"]),
       %(x={description:"The proxy, such as 'http://10.1.2.3:3128'"}), %({server:"10.4.1.0",client:"3.2"}), %(localhost="10.0.9.3"),
       %(fetch("http://10.0.2.2:3000/api")), %(d="http://172.17.0.1:11434"), %(m="http://192.168.1.1"), %(src="//cdn.test/10.2.4.1/p.js"),
       %(d="M5.778 23.429a24.8 24.8 0 0 1 5.426-10.418.75.75 0 0 0-.224-1.162")].each { |body| {body, found.call(body)}.should eq({body, [] of String?}) }
    end
  end

  it "takes the address that a page only explains something with for no host" do
    with_store do |store|
      found = ->(body : String, status : Int32) do
        probe_analyze(store, resp_head: "HTTP/1.1 #{status} X\r\nContent-Type: text/html\r\n\r\n", content_type: "text/html", status: status, body: body)
          .select(&.code.==("private_ip_leak")).map(&.evidence)
      end
      ["<h1>How to leave 192.168.1.0/24 out?</h1>", "<p>It hands out 10.8.0.0/24.</p>", "<p>Type http://192.168.0.1/ in the address bar.</p>",
       %(<a href="/d/jdk-10.0.2.1-linux.tar.gz">Get 10.0.2.1</a>), "<h2>Version 10.2.4.1</h2><td>10.2.4.1</td>", "<p>Run <code>ssh admin@10.20.4.18</code></p>"]
        .each { |body| {body, found.call(body, 200)}.should eq({body, [] of String?}) }
      {"<p>http://192.168.1.1:8443/cgi-bin/luci</p>" => "192.168.1.1", "<p>host-10.20.4.18 is down</p>" => "10.20.4.18",
       "<code>npm i</code> on 10.20.4.18 <code>x</code>" => "10.20.4.18"}.each { |body, address| {body, found.call(body, 200)}.should eq({body, [address]}) }
      found.call("<p>upstream 192.168.1.1 refused</p>", 502).should eq(["192.168.1.1"])
      # What explains it in one place says nothing of another, unless it was called a version.
      {"<td>Last build: 10.20.1.5</td><td>http://10.20.1.5:8080/job/a/</td>"                         => "10.20.1.5",
       %(<script src="/http/10.20.1.5/static/app.js"></script><a href="/http/10.20.1.5/login">x</a>) => "10.20.1.5",
       "<p>Router 192.168.1.1</p><a href='http://192.168.1.1:8443/admin'>x</a>"                      => "192.168.1.1",
       "<script>window.APP={api:'http://192.168.0.1'}</script>"                                      => "192.168.0.1",
       "<form action='http://192.168.1.1'></form>"                                                   => "192.168.1.1",
       %(<a href="/f/fw-10.20.30.40-cfg.tgz">cfg</a><p>firewall 10.20.30.40:22 up</p>)               => "10.20.30.40"}
        .each { |body, address| {body, found.call(body, 200)}.should eq({body, [address]}) }
      found.call(%(<a href="http://192.168.1.1">http://192.168.1.1</a>), 200).should be_empty
      # A `<code>` with nothing but the address in it shows a value.
      {"<li>Pod IP: <code>10.244.1.17</code></li>" => "10.244.1.17", "<td><code class=\"v\">10.20.0.11:5432</code></td>" => "10.20.0.11",
       "<code>ssh a@10.1.1.7</code> or <code>http://10.20.0.11:9090</code>" => "10.20.0.11", "<code>redis://10.42.3.17:6379/0</code>" => "10.42.3.17",
       "<code>jdbc:mysql://10.42.3.17/app</code>" => "10.42.3.17", "<code>root@10.42.3.17</code>" => "10.42.3.17"}
        .each { |body, address| {body, found.call(body, 200)}.should eq({body, [address]}) }
      ["Version <code>10.2.3.4</code>", "bind <code>10.20.0.0/16</code>", "open <code>http://192.168.1.1</code>"]
        .each { |body| {body, found.call(body, 200)}.should eq({body, [] of String?}) }
    end
  end

  it "does not read a number of a path for an address, whatever its command" do
    with_store do |store|
      code = ->(body : String) { probe_codes_of(probe_analyze_html(store, body)).includes?("private_ip_leak") }
      ["M12.7 1c-8.1.5-1.2.3-3.6 1-4.2 1.1-5.3 2.2-8.1.5,10.7.5.4-1,.8-2.1 1.2-3.2z", "M8.1 2c.5.4-.6 1.2-.2 1.7 2.5 3.4 4.6 7.1 6.3 10.9.3.6 1 .9 1.6.6",
       "M1.72 3c-.231.15-.136.272.054.095.218.095.272 0m-10.939.041.054-.054c.014-.041.109-.136.19-.204z"]
        .each { |path| {path, code.call(%(<svg><path d="#{path}"/></svg>))}.should eq({path, false}) }
      code.call(%(<svg><path d="M1 2z"/></svg><p>m5 10.20.4.18, 10.20.4.19</p>)).should be_true
    end
  end

  it "is through a body of nothing but addresses at once" do
    with_store do |store|
      {"application/javascript" => %("10.1.1.1",), "text/html" => "10.1.1.0/24 "}.each do |type, unit|
        detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", content_type: type, body: unit * (256 * 1024 // unit.size))
        Time.measure { Gori::Probe::Passive::BodyLeaks.new.check(Gori::Probe::Passive::Context.new(detail), [] of Gori::Probe::Detection) }
          .should be < 1.second
      end
    end
  end

  it "reads a list of frames, a classic ASP error and SQL Server in other languages" do
    with_store do |store|
      [%({"stacktrace":["a.HomeController.index(HomeController.scala:22)","play.api.Action.apply(Action.scala:380)"]}),
       %({"trace":"[com.acme.Foo.bar(Foo.java:42), java.base/java.lang.Thread.run(Thread.java:840)]"})]
        .each { |body| {body, leaks(store, body)}.should eq({body, ["Java stack frame"]}) }
      leaks(store, %({"note":"see bar(Foo.java:42), and run() again","files":["Foo.java:42","Bar.java:10"]})).should be_empty
      leaks(store, "<p>Microsoft VBScript runtime </font> <font size=2>error '800a000d'</font>").should eq(["Classic ASP error"])
      leaks(store, "<p>The Microsoft VBScript runtime library and its error handling</p>").should be_empty
      ["')' 근처의 구문이 잘못되었습니다.", "')' 付近に不適切な構文があります。", "“)”附近有语法错误。", "Falsche Syntax in der Nähe von ')'."]
        .each { |message| {message, leaks(store, %({"error":"#{message}"}))}.should eq({message, ["SQL Server error"]}) }
    end
  end

  it "reads PHP's own line by its two spaces on a page, and by its name in an error" do
    with_store do |store|
      found = ->(body : String) { probe_codes_of(probe_analyze_html(store, body)).includes?("error_stack_leak") }
      found.call("PHP Warning:  Undefined variable $a in /srv/a.inc:3").should be_true
      found.call(%(<p>PHP Warning: what does "Undefined array key" mean?</p>)).should be_false
      leaks(store, "PHP Parse error: unexpected end of file").should eq(["PHP error"])
      # A log wrapper leaves one space, and the file.
      found.call("<p>PHP Fatal error: Uncaught Error: Call to undefined function x() in /var/www/html/a.php:33</p>").should be_true
      found.call("<p>PHP Notice: Undefined index: a in /srv/includes/menu.inc on line 12</p>").should be_true
      found.call("<p>PHP Warning: what does it mean? Open index.php and look</p>").should be_false
    end
  end
end
