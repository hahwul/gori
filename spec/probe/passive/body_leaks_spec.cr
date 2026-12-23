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
      [200, 201, 302].each { |status| found.call(trace, status).should eq([low]), status.to_s }
      [400, 404, 500, 503].each { |status| found.call(trace, status).should eq([medium]), status.to_s }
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
end
