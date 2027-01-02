require "../../spec_helper"
require "../../support/probe_harness"

private SID = "k3j9x7q2m5v8b1n4"

private def echoed(store, cookie : String, body : String, *, req_headers = "", target = "/", resp_headers = "",
                   ct = "text/html", req_body : String? = nil) : Array(String?)
  detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: #{ct}\r\n#{resp_headers}\r\n", content_type: ct, body: body,
    target: target, req_headers: "Cookie: #{cookie}\r\n#{req_headers}", req_body: req_body)
  probe_check(Gori::Probe::Passive::SessionCookieInBody.new, detail).map(&.evidence)
end

describe Gori::Probe::Passive::SessionCookieInBody do
  it "flags a session cookie the page prints, by name only" do
    with_store do |store|
      echoed(store, "theme=dark; PHPSESSID=#{SID}", "<td>$_COOKIE['PHPSESSID']</td><td>#{SID}</td>").should eq(["PHPSESSID"])
      echoed(store, "app_session=#{SID}", %({"cookies":{"app_session":"#{SID}"}}), ct: "application/json").should eq(["app_session"])
      echoed(store, "remember_web_59ba36addc2b2f9401580f014c7f58ea4e30989d=#{SID}", SID).size.should eq(1)
      echoed(store, "__Host-auth.token=#{SID}", SID).size.should eq(1)
    end
  end

  it "finds the decoded form of a percent-encoded cookie" do
    with_store do |store|
      echoed(store, "connect.sid=s%3A#{SID}.abc%2Fdef", "sid is s:#{SID}.abc/def").should eq(["connect.sid"])
    end
  end

  it "leaves cookies that are no session" do
    with_store do |store|
      {"csrf_token", "XSRF-TOKEN", "_ga", "visitor_session_id", "cart_session", "ai_session", "device_token", "theme", "anonymous_id",
       "oauth_state", "lang", "guest_token", "__Secure-ROLLOUT_TOKEN", "experiment_session"}.each do |name|
        echoed(store, "#{name}=#{SID}", SID).should be_empty, name
      end
    end
  end

  it "leaves a value that is too short or too plain" do
    with_store do |store|
      echoed(store, "sid=ab12", "ab12").should be_empty
      echoed(store, "session-id=13098245761234567", "13098245761234567").should be_empty
      echoed(store, "session=abcdefghijklmnopqrst", "abcdefghijklmnopqrst").should be_empty
    end
  end

  it "leaves a value a script already holds" do
    with_store do |store|
      echoed(store, "access_token=#{SID}", SID, req_headers: "Authorization: Bearer #{SID}\r\n").should be_empty
      echoed(store, "access_token=#{SID}", SID, target: "/?t=#{SID}").should be_empty
      echoed(store, "access_token=#{SID}", SID, req_body: "t=#{SID}").should be_empty
      echoed(store, "sid=#{SID}", SID, resp_headers: "Set-Cookie: sid=#{SID}; Path=/\r\n").should be_empty
      echoed(store, "sid=#{SID}", SID, resp_headers: "Set-Cookie: sid=#{SID}; Path=/; HttpOnly\r\n").should eq(["sid"])
    end
  end

  it "leaves a date, an e-mail address and a conversation under a name like a session's" do
    with_store do |store|
      {"last_login=2026-12-28T09:12:44Z", "login=jsmith42@acme.test", "last_session=2026-12-28T09:12:44Z",
       "chat_session_id=3f0c1d8e-1b2a-4c5d-8e9f-0a1b2c3d4e5f"}.each do |cookie|
        echoed(store, cookie, cookie.partition('=')[2]).should be_empty, cookie
      end
    end
  end

  it "reads the capitals of a classic ASP session" do
    with_store do |store|
      echoed(store, "ASPSESSIONIDQQABCDEF=KJHGFDSAPOIUYTREWQLKJHGF", "KJHGFDSAPOIUYTREWQLKJHGF").size.should eq(1)
    end
  end

  it "searches for a few of the cookies a site sets, not for all" do
    with_store do |store|
      cookies = (1..170).join("; ") { |i| "s#{i}_session=#{SID}#{i}" }
      echoed(store, cookies, "k3j9x7q2" * 30_000 + SID + "1").size.should eq(1)
    end
  end

  it "judges the words of a cookie's name from their start" do
    with_store do |store|
      {"real_estate_session", "chatwoot_session", "fleet_tracker_session"}.each { |name| echoed(store, "#{name}=#{SID}", SID).should eq([name]) }
      {"oauth_state_session", "chat_session", "guestSessionId", "myappcsrftoken", "visitor.session"}.each do |name|
        echoed(store, "#{name}=#{SID}", SID).should be_empty, name
      end
    end
  end

  it "leaves a name with a number, an address and a language under such a name" do
    with_store do |store|
      {"remember_me=christopher.smith42", "sso=https://idp1.acme.test/login", ".AspNetCore.Culture=c%3Den-US%7Cuic%3Den-US1"}.each do |cookie|
        echoed(store, cookie, cookie.partition('=')[2]).should be_empty, cookie
      end
    end
  end

  it "reads the page that comes with the cookie, but not a login's JSON nor a link that carries it" do
    with_store do |store|
      first = ->(body : String, flags : String, ct : String) do
        echoed(store, "theme=dark", body, ct: ct, resp_headers: "Set-Cookie: PHPSESSID=#{SID}; Path=/#{flags}\r\n")
      end
      first.call("<script>var sid='#{SID}'</script>", "; HttpOnly", "text/html").should eq(["PHPSESSID"])
      first.call("sid='#{SID}'", "; Secure; httponly", "application/javascript").should eq(["PHPSESSID"])
      first.call("<script>var sid='#{SID}'</script>", "", "text/html").should be_empty
      first.call(%({"sid":"#{SID}"}), "; HttpOnly", "application/json").should be_empty
      first.call("<a href='/cart;jsessionid=#{SID}'>", "; HttpOnly", "text/html").should be_empty
      echoed(store, "PHPSESSID=#{SID}", SID, resp_headers: "Set-Cookie: PHPSESSID=#{SID}; HttpOnly\r\n").should eq(["PHPSESSID"])
    end
  end

  it "leaves the first id where a server hands it on in a form or an encoded link" do
    with_store do |store|
      first = ->(name : String, body : String) do
        echoed(store, "theme=dark", body, ct: "text/html", resp_headers: "Set-Cookie: #{name}=#{SID}; HttpOnly\r\n")
      end
      first.call("PHPSESSID", %(<form><input type="hidden" name="PHPSESSID" value="#{SID}"></form>)).should be_empty
      first.call("JSESSIONID", "<a href='/login?returnUrl=%2Fcart%3Bjsessionid%3D#{SID}'>").should be_empty
      [%(<input type="hidden" value="#{SID}" name="PHPSESSID">), %(<input type="hidden" name="_token" value="#{SID}">), %(<meta name="token" content="#{SID}">),
       %(<script>u="/a?x=1\\u0026PHPSESSID=#{SID}"</script>)].each { |body| {body, first.call("PHPSESSID", body)}.should eq({body, [] of String}) }
      first.call("PHPSESSID", %(<input type="hidden" name="q"><p>#{SID}</p>)).should eq(["PHPSESSID"])
    end
  end

  it "leaves a token that a form sends beside its cookie, and the ids that a site gives its scripts" do
    with_store do |store|
      field = %(<form method="post"><input type="hidden" name="t" value="#{SID}"></form>)
      echoed(store, "github_token=#{SID}", field).should be_empty
      {"auth_token", "access_token", "token", "PHPSESSID", "admin_token", "member_token", "customer_token", "account_token", "client_token", "app_token",
       "portal-token", "person_token", "staff_token", "operator_token", "employee_token", "acme.token"}.each { |name| echoed(store, "#{name}=#{SID}", field).should eq([name]) }
      echoed(store, "github_token=#{SID}", "<script>var t='#{SID}'</script>").should eq(["github_token"])
      echoed(store, "git\xE9hub_token=#{SID}", field).should be_empty
      # What GitHub gives out is one all the same, and so is a value that stands elsewhere on the page too.
      echoed(store, "github_token=gho_#{SID}", field.sub(SID, "gho_#{SID}")).should eq(["github_token"])
      echoed(store, "form_token=#{SID}", field + field).should be_empty
      echoed(store, "form_token=#{SID}", "#{field}<script>var t='#{SID}'</script>").should eq(["form_token"])
      echoed(store, "form_token=#{SID}", field * 2000).should eq(["form_token"])
      echoed(store, "sessionid=#{SID}", %(<script>var g_sessionID = "#{SID}";</script>)).should be_empty
      echoed(store, "sessionid=#{SID}", %(<script>var sessionID = "#{SID}";</script>)).should eq(["sessionid"])
      echoed(store, %(JSESSIONID="ajax:4821907731228860011"), %(<head data-csrf="ajax:4821907731228860011">)).should be_empty
    end
  end

  it "leaves what a frame of another site sets on its first answer" do
    with_store do |store|
      page = "<script>const id='#{SID}'</script>"
      set = "Set-Cookie: app_session_id=#{SID}; Secure; HttpOnly; SameSite=None\r\n"
      frame = "Sec-Fetch-Site: cross-site\r\nSec-Fetch-Dest: iframe\r\n"
      echoed(store, "theme=dark", page, req_headers: frame, resp_headers: set).should be_empty
      echoed(store, "theme=dark", page, req_headers: "Sec-Fetch-Site: cross-site\r\nSec-Fetch-Dest: document\r\n", resp_headers: set).should eq(["app_session_id"])
      echoed(store, "app_session_id=#{SID}", page, req_headers: frame).should eq(["app_session_id"])
      # A login page in a frame: a name that a framework gives.
      {"JSESSIONID", "PHPSESSID", "ASP.NET_SessionId", "connect.sid", "sessionid", "_session_id", "acme_session", "__Host-session_id", "login_session_id", "user-session-id"}
        .each { |name| echoed(store, "theme=dark", page, req_headers: frame, resp_headers: set.sub("app_session_id", name)).should eq([name]) }
    end
  end
end
