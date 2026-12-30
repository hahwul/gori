require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/probe_sim_origin"

private alias A = Gori::Probe::Active
private ID         = "oauth_redirect_uri"
private FOREIGN    = "gori-oauth-probe.example"
private REGISTERED = "app.acme.com"
private LOOK_ALIKE = "app.acme.com.gori-oauth-acme.com"
private QUERY      = "response_type=code&client_id=app1&redirect_uri=https%3A%2F%2Fapp.acme.com%2Fcb&state=xyz"
private CAPTURED   = "HTTP/1.1 302 Found\r\nLocation: https://app.acme.com/cb?code=REALCODE&state=xyz\r\n\r\n"
private SECRET     = "SECRETCODE123"

# The redirect_uri the request carried, as a server reads it.
private def sent_uri(req : String) : String
  target = req.lines.first.split(' ')[1]
  query = target.partition('?')[2]
  query = req.partition("\r\n\r\n")[2] if query.empty?
  URI::Params.parse(query)["redirect_uri"]? || ""
end

private def redirect(location : String) : {String, String, String}
  {"302 Found", "Location: #{location}\r\n", ""}
end

private REFUSE_PAGE = {"400 Bad Request", "Content-Type: text/html\r\n", "<p>redirect_uri mismatch</p>"}

# Follows any redirect_uri `allowed` accepts with `suffix` appended, else an error page.
private def server(suffix : String, &allowed : String -> Bool) : String -> {String, String, String}
  ->(req : String) {
    uri = sent_uri(req)
    allowed.call(uri) ? redirect("#{uri}#{suffix}") : REFUSE_PAGE
  }
end

private def fixed(*locations : String) : String -> {String, String, String}
  ->(_req : String) { {"302 Found", locations.map { |l| "Location: #{l}\r\n" }.join, ""} }
end

private def auth_flow(store, query = QUERY, resp = CAPTURED, status = 302, method = "GET", req_headers = "Cookie: sid=abc123\r\n",
                      req_body : String? = nil, target : String? = nil)
  probe_capture_flow(store, resp, host: "auth.acme.com", target: target || "/oauth/authorize?#{query}", status: status,
    method: method, req_headers: req_headers, req_body: req_body, content_type: nil)
end

private HIGH = Gori::Store::Severity::High

private CREDENTIAL_TITLE = "OAuth credential sent to an unregistered redirect_uri"
private REDIRECT_TITLE   = "OAuth authorization endpoint redirects to an unregistered redirect_uri"

# {name, server, :credential / :redirect_only / nil (refused), requests sent}. Both findings are High.
private ROWS = [
  # fires
  {"a code delivered to any host", server("?code=#{SECRET}&state=xyz") { true }, :credential, 1},
  {"a fragment-delivered access_token", server("#access_token=#{SECRET}&token_type=bearer") { true }, :credential, 1},
  {"an id_token in the query", server("?id_token=#{SECRET}") { true }, :credential, 1},
  {"an error-only redirect (open redirector)", server("?error=invalid_scope&state=xyz") { true }, :redirect_only, 1},
  {"a bare redirect without code or error", server("") { true }, :redirect_only, 1},
  {"an empty code beside an error", server("?code=&error=access_denied") { true }, :redirect_only, 1},
  {"an undotted suffix match on the registered host", server("?code=#{SECRET}") { |u| (URI.parse(u).host || "").ends_with?("acme.com") }, :credential, 2},
  {"a prefix match on the registered origin", server("?code=#{SECRET}", &.starts_with?("https://app.acme.com")), :credential, 2},
  {"a substring match on the registered host", server("?code=#{SECRET}", &.includes?("app.acme.com")), :credential, 2},
  {"backslashes after the scheme", fixed("https:\\\\#{FOREIGN}/cb?code=#{SECRET}"), :credential, 1},
  {"backslash and slash, no scheme", fixed("/\\#{FOREIGN}/cb?code=#{SECRET}"), :credential, 1},
  # From an http page this is a path, and the plan does not know the page's scheme, so the
  # other legs still go out.
  {"one slash after a different scheme", fixed("http:/#{FOREIGN}/cb?code=#{SECRET}"), :credential, 4},
  {"the registered host as userinfo before the probe host", fixed("https://app.acme.com@#{FOREIGN}/cb?code=#{SECRET}"), :credential, 1},
  {"an upper-case host with a trailing dot", fixed("HTTPS://GORI-OAUTH-PROBE.EXAMPLE./cb?code=#{SECRET}"), :credential, 1},
  {"two identical Location headers", fixed("https://#{FOREIGN}/cb?code=#{SECRET}", "https://#{FOREIGN}/cb?code=#{SECRET}"), :credential, 1},
  # refuses
  {"an exact-match server's error page", server("") { |u| u == "https://app.acme.com/cb" }, nil, 4},
  {"a login redirect with the probe URI nested in a parameter", ->(req : String) {
    redirect("https://auth.acme.com/login?next=#{URI.encode_www_form(sent_uri(req))}")
  }, nil, 4},
  {"a redirect to the registered URI that ignored the probe", fixed("https://app.acme.com/cb?code=#{SECRET}"), nil, 4},
  {"a relative Location", fixed("/cb?to=https://#{FOREIGN}/cb"), nil, 4},
  {"two different Location headers", fixed("https://#{FOREIGN}/cb?code=#{SECRET}", "https://app.acme.com/cb"), nil, 4},
  {"the probe host as userinfo before the real host", fixed("https://#{FOREIGN}@app.acme.com/cb?code=#{SECRET}"), nil, 4},
  {"one slash after the page's own scheme (a path)", fixed("https:/#{FOREIGN}/cb?code=#{SECRET}"), nil, 4},
  {"the probe host on a non-redirect status", ->(req : String) { {"201 Created", "Location: #{sent_uri(req)}?code=#{SECRET}\r\n", ""} }, nil, 4},
  {"a 200 page linking to the probe host", ->(req : String) { {"200 OK", "Content-Type: text/html\r\n", "<a href=\"#{sent_uri(req)}?code=x\">continue</a>"} }, nil, 4},
  {"a custom-scheme Location", fixed("#{FOREIGN}://cb?code=#{SECRET}"), nil, 4},
  {"a wss: Location to the probe host", fixed("wss://#{FOREIGN}/cb?code=#{SECRET}"), nil, 4},
]

describe A::OAuthRedirectUri do
  rule = A::OAuthRedirectUri.new

  describe "fires and refuses" do
    ROWS.each do |name, handler, kind, sent|
      it "#{kind ? "fires (#{kind})" : "refuses"}: #{name}, after #{sent} request(s)" do
        with_store do |store|
          origin = ProbeSimOrigin.new(handler, Gori::Fuzz::Origin.new("https", "auth.acme.com", 443))
          dets = probe_run_only(ID, auth_flow(store), origin)
          origin.wire.size.should eq(sent)
          origin.wire.map { |w| URI.parse(sent_uri(w)).host }.should eq([FOREIGN, LOOK_ALIKE, REGISTERED, REGISTERED].first(sent))
          if kind
            dets.map(&.code).should eq(["oauth_redirect_unchecked"])
            dets.first.severity.should eq(HIGH)
            dets.first.title.should eq(kind == :credential ? CREDENTIAL_TITLE : REDIRECT_TITLE)
            dets.first.url.should eq("https://auth.acme.com/oauth/authorize")
            dets.first.evidence.to_s.should_not contain(SECRET)
          else
            dets.should be_empty
          end
        end
      end
    end
  end

  it "says which leg matched and what was delivered, never the value" do
    with_store do |store|
      code = probe_run_only(ID, auth_flow(store), ProbeSimOrigin.new(server("?code=#{SECRET}&id_token=#{SECRET}") { true }))
      code.first.evidence.should eq("code + id_token sent to a foreign host")
      look = probe_run_only(ID, auth_flow(store),
        ProbeSimOrigin.new(server("#access_token=#{SECRET}", &.includes?("app.acme.com"))))
      look.first.evidence.should eq("access_token sent to a look-alike host (#{LOOK_ALIKE})")
      error = probe_run_only(ID, auth_flow(store), ProbeSimOrigin.new(server("?error=access_denied") { true }))
      error.first.evidence.should eq("redirected to a foreign host without a code or token")
    end
  end

  it "changes only redirect_uri, keeping the session and every other parameter" do
    with_store do |store|
      d = auth_flow(store, req_headers: "Cookie: sid=abc123\r\nUser-Agent: Mozilla/5.0\r\n")
      plan = rule.plan(d).not_nil!
      captured = String.new(d.request_head)
      want = ["https%3A%2F%2Fgori-oauth-probe.example%2Fcb", "https%3A%2F%2Fapp.acme.com.gori-oauth-acme.com%2Fcb",
              "https%3A%2F%2Fapp.acme.com%2Fgori-oauth-probe", "https%3A%2F%2Fapp.acme.com%2Fcb%2F..%2Fgori-oauth-probe"]
      ([plan.request] + plan.followups).map { |r| String.new(r) }.should eq(
        want.map { |w| captured.sub("redirect_uri=https%3A%2F%2Fapp.acme.com%2Fcb", "redirect_uri=#{w}") })
      rule.requests_per_flow.should eq(1..4)
    end
  end

  it "keeps the registered port on every leg, and the path on another host" do
    with_store do |store|
      q = "response_type=code&client_id=app1&redirect_uri=https%3A%2F%2Fapp.acme.com%3A8443%2Fauth%2Fcb%3Fx%3D1"
      plan = rule.plan(auth_flow(store, q)).not_nil!
      ([plan.request] + plan.followups).map { |r| sent_uri(String.new(r)) }.should eq([
        "https://gori-oauth-probe.example:8443/auth/cb?x=1", "https://app.acme.com.gori-oauth-acme.com:8443/auth/cb?x=1",
        "https://app.acme.com:8443/gori-oauth-probe", "https://app.acme.com:8443/auth/cb/../gori-oauth-probe",
      ])
      {"https%3A%2F%2Fapp.acme.com", "https%3A%2F%2Fapp.acme.com%2F"}.each do |bare|
        rule.plan(auth_flow(store, "response_type=code&client_id=app1&redirect_uri=#{bare}")).not_nil!.followups.size.should eq(1)
      end
    end
  end

  describe "another path on the registered host" do
    code = "oauth_redirect_path_unchecked"
    host_only = ->(uri : String) { URI.parse(uri).host == REGISTERED }

    it "is reported by itself, Low since the client may be registered by its host" do
      with_store do |store|
        origin = ProbeSimOrigin.new(server("?code=#{SECRET}", &host_only))
        probe_run_only(ID, auth_flow(store), origin).map { |d| {d.code, d.severity, d.evidence, d.leg} }
          .should eq([{code, Gori::Store::Severity::Low, "redirected to /gori-oauth-probe on the registered host with code", 2}])
        origin.wire.size.should eq(3)
      end
    end

    it "is Medium where the server checks the start of the URI and not what `..` makes of it" do
      with_store do |store|
        origin = ProbeSimOrigin.new(server("#access_token=#{SECRET}", &.starts_with?("https://app.acme.com/cb")))
        probe_run_only(ID, auth_flow(store), origin).map { |d| {d.code, d.severity, d.evidence, d.leg} }
          .should eq([{code, Gori::Store::Severity::Medium,
                       "redirected to the registered path + /../gori-oauth-probe on the registered host with access_token", 3}])
      end
    end

    it "is what a server that takes any subdomain accepts" do
      with_store do |store|
        origin = ProbeSimOrigin.new(server("?code=#{SECRET}") { |uri| (URI.parse(uri).host || "").ends_with?(".acme.com") })
        probe_run_only(ID, auth_flow(store), origin).map(&.code).should eq([code])
      end
    end

    it "is not one that the server turned down and told so" do
      with_store do |store|
        origin = ProbeSimOrigin.new(server("?error=redirect_uri_mismatch&state=xyz", &host_only))
        probe_run_only(ID, auth_flow(store), origin).should be_empty
      end
    end

    it "is not the registered one, nor a page of the server itself" do
      with_store do |store|
        {fixed("https://app.acme.com/cb?code=#{SECRET}"), fixed("https://app.acme.com/login?next=/gori-oauth-probe"),
         fixed("/gori-oauth-probe"), server("?code=#{SECRET}") { |uri| uri == "https://app.acme.com/cb" }}.each do |handler|
          probe_run_only(ID, auth_flow(store), ProbeSimOrigin.new(handler)).should be_empty
        end
      end
    end
  end

  describe "no plan" do
    # {name, flow builder}.
    no_plan = [
      {"a PAR request (request_uri)", ->(s : Gori::Store) { auth_flow(s, "#{QUERY}&request_uri=urn%3Aietf%3Apar%3A1") }},
      {"a JAR request (request)", ->(s : Gori::Store) { auth_flow(s, "#{QUERY}&request=eyJhbGciOiJub25lIn0.e30.") }},
      {"no redirect_uri", ->(s : Gori::Store) { auth_flow(s, "response_type=code&client_id=app1&state=xyz") }},
      {"a capture redirected to the login page (no session yet)", ->(s : Gori::Store) {
        auth_flow(s, resp: "HTTP/1.1 302 Found\r\nLocation: /login\r\n\r\n")
      }},
      {"a capture redirected to another host than the registered one", ->(s : Gori::Store) {
        auth_flow(s, resp: "HTTP/1.1 302 Found\r\nLocation: https://sso.acme.com/login?next=x\r\n\r\n")
      }},
      {"a custom-scheme redirect_uri (no host to compare)", ->(s : Gori::Store) {
        auth_flow(s, "response_type=code&client_id=app1&redirect_uri=com.acme.app%3A%2Fcb",
          "HTTP/1.1 302 Found\r\nLocation: com.acme.app:/cb?code=REAL\r\n\r\n")
      }},
      {"two redirect_uri parameters", ->(s : Gori::Store) { auth_flow(s, "#{QUERY}&redirect_uri=https%3A%2F%2Fother.test%2F") }},
      {"an empty redirect_uri", ->(s : Gori::Store) { auth_flow(s, "response_type=code&client_id=app1&redirect_uri=") }},
      {"no client_id", ->(s : Gori::Store) { auth_flow(s, "response_type=code&redirect_uri=https%3A%2F%2Fapp.acme.com%2Fcb") }},
      {"response_mode=form_post", ->(s : Gori::Store) { auth_flow(s, "#{QUERY}&response_mode=form_post") }},
      {"response_mode=query.jwt (JARM)", ->(s : Gori::Store) { auth_flow(s, "#{QUERY}&response_mode=query.jwt") }},
      {"a capture that answered 200 (consent page)", ->(s : Gori::Store) { auth_flow(s, resp: "HTTP/1.1 200 OK\r\n\r\n", status: 200) }},
      {"a capture that answered 400", ->(s : Gori::Store) { auth_flow(s, resp: "HTTP/1.1 400 Bad Request\r\n\r\n", status: 400) }},
      {"a malformed request line", ->(s : Gori::Store) { auth_flow(s, target: "/oauth/authorize?#{QUERY} x") }},
      {"an obfuscated header", ->(s : Gori::Store) { auth_flow(s, req_headers: "Cookie : sid=abc123\r\n") }},
      {"a chunked form POST, even with unsafe methods", ->(s : Gori::Store) {
        auth_flow(s, target: "/oauth/authorize", method: "POST", req_body: QUERY,
          req_headers: "Content-Type: application/x-www-form-urlencoded\r\nTransfer-Encoding: chunked\r\n")
      }},
      {"a POST without unsafe methods", ->(s : Gori::Store) {
        auth_flow(s, target: "/oauth/authorize", method: "POST", req_body: QUERY,
          req_headers: "Content-Type: application/x-www-form-urlencoded\r\nContent-Length: #{QUERY.bytesize}\r\n")
      }},
    ]
    no_plan.each do |name, build|
      it name do
        with_store do |store|
          d = build.call(store)
          unsafe = A::Options.new(allow_unsafe: true)
          rule.plan(d).should be_nil
          rule.dedup_key(d).should be_nil
          rule.plan(d, unsafe).should be_nil unless name.includes?("without unsafe")
        end
      end
    end
  end

  it "probes a form POST only when unsafe methods are allowed, rewriting the body" do
    with_store do |store|
      d = auth_flow(store, target: "/oauth/authorize", method: "POST", req_body: QUERY,
        req_headers: "Content-Type: application/x-www-form-urlencoded\r\nContent-Length: #{QUERY.bytesize}\r\n")
      unsafe = A::Options.new(allow_unsafe: true)
      plan = rule.plan(d, unsafe).not_nil!
      rule.dedup_key(d, unsafe).should eq(plan.dedup_key)
      head, _, body = String.new(plan.request).partition("\r\n\r\n")
      URI::Params.parse(body)["redirect_uri"].should eq("https://gori-oauth-probe.example/cb")
      "#{head}\r\n".should contain("\r\nContent-Length: #{body.bytesize}\r\n")
      origin = ProbeSimOrigin.new(server("?code=#{SECRET}") { true })
      probe_run_only(ID, d, origin, unsafe).map(&.severity).should eq([HIGH])
    end
  end

  it "probes an authorization endpoint and client once, however many captures" do
    with_store do |store|
      seen = Set(String).new
      origin = ProbeSimOrigin.new(server("") { |u| u == "https://app.acme.com/cb" })
      probe_run_only(ID, auth_flow(store), origin, seen: seen)
      probe_run_only(ID, auth_flow(store, QUERY.sub("state=xyz", "state=other")), origin, seen: seen)
      origin.wire.size.should eq(4)
      probe_run_only(ID, auth_flow(store, QUERY.sub("client_id=app1", "client_id=app2")), origin, seen: seen)
      origin.wire.size.should eq(8)
    end
  end

  it "keeps the credential evidence when it follows a redirect-only finding on the same host" do
    with_store do |store|
      probe_run_only(ID, auth_flow(store), ProbeSimOrigin.new(server("?error=access_denied") { true })).each { |d| store.upsert_probe_issue(d) }
      app2 = auth_flow(store, QUERY.sub("client_id=app1", "client_id=app2"))
      probe_run_only(ID, app2, ProbeSimOrigin.new(server("?code=#{SECRET}") { true })).each { |d| store.upsert_probe_issue(d) }
      issue = store.probe_issues.find(&.code.==("oauth_redirect_unchecked")).not_nil!
      issue.severity.should eq(HIGH)
      issue.title.should eq(REDIRECT_TITLE)
      issue.evidence.should eq("redirected to a foreign host without a code or token, code sent to a foreign host")
    end
  end

  it "does not let a session-less capture spend the endpoint before the signed-in one" do
    with_store do |store|
      # Never checks redirect_uri; wants a session before it redirects anywhere.
      server = ->(req : String) {
        req.includes?("\r\nCookie: sid=") ? redirect("#{sent_uri(req)}?code=#{SECRET}&state=xyz") : redirect("/login")
      }
      anonymous = auth_flow(store, resp: "HTTP/1.1 302 Found\r\nLocation: /login\r\n\r\n", req_headers: "")
      origin = ProbeSimOrigin.new(server)
      seen = Set(String).new
      probe_run_only(ID, anonymous, origin, seen: seen).should be_empty
      origin.wire.should be_empty
      probe_run_only(ID, auth_flow(store), origin, seen: seen).map(&.severity).should eq([HIGH])
    end
  end

  describe "beside open_redirect, which probes the same parameter" do
    error_only = server("?error=invalid_scope&state=xyz") { true }

    it "leaves open_redirect its own probe, so switching this rule off drops no finding" do
      with_store do |store|
        d = auth_flow(store)
        A::OpenRedirect.new.plan(d).not_nil!.params.map(&.name).should eq(["redirect_uri"])
        follows_any = ->(req : String) { redirect(sent_uri(req)) }
        probe_run_only("open_redirect", d, ProbeSimOrigin.new(follows_any)).map(&.code).should eq(["open_redirect"])
      end
    end

    it "rates a redirect-only answer as open_redirect rates a followed redirect" do
      with_store do |store|
        plain = probe_capture_flow(store, "HTTP/1.1 302 Found\r\nLocation: https://app.acme.com/home\r\n\r\n",
          host: "auth.acme.com", target: "/go?next=https%3A%2F%2Fapp.acme.com%2Fhome", status: 302, content_type: nil)
        generic = probe_run_only("open_redirect", plain, ProbeSimOrigin.new(->(req : String) {
          next_value = URI::Params.parse(req.lines.first.split(' ')[1].partition('?')[2])["next"]
          redirect(next_value)
        }))
        oauth = probe_run_only(ID, auth_flow(store), ProbeSimOrigin.new(error_only))
        generic.map(&.severity).should eq(oauth.map(&.severity))
        oauth.first.title.should eq(REDIRECT_TITLE)
      end
    end
  end

  describe "reads the Location's parameters as a client does" do
    it "does not count a code the sent redirect_uri's own query carried" do
      with_store do |store|
        query = "response_type=code&client_id=app1&redirect_uri=https%3A%2F%2Fapp.acme.com%2Fcb%3Fcode%3Dinvite42"
        d = auth_flow(store, query, "HTTP/1.1 302 Found\r\nLocation: https://app.acme.com/cb?code=invite42&code=REAL\r\n\r\n")
        refuses = ->(req : String) { redirect("#{sent_uri(req)}&error=access_denied") }
        dets = probe_run_only(ID, d, ProbeSimOrigin.new(refuses))
        dets.map(&.title).should eq([REDIRECT_TITLE])
      end
    end

    it "does not count `?code=` inside an error_uri value" do
      with_store do |store|
        refuses = ->(req : String) {
          redirect("#{sent_uri(req)}?error=invalid_request&error_uri=https://auth.acme.com/help?code=E42")
        }
        probe_run_only(ID, auth_flow(store), ProbeSimOrigin.new(refuses)).map(&.title).should eq([REDIRECT_TITLE])
      end
    end

    it "still counts a code in the fragment after a query" do
      with_store do |store|
        dets = probe_run_only(ID, auth_flow(store), ProbeSimOrigin.new(server("?state=xyz#code=#{SECRET}") { true }))
        dets.map(&.evidence).should eq(["code sent to a foreign host"])
      end
    end
  end

  it "stops after a failed send" do
    with_store do |store|
      plan = rule.plan(auth_flow(store)).not_nil!
      failed = Gori::Repeater::Result.new(Bytes.empty, nil, nil, 1_i64, "connect refused")
      rule.stop_after?(plan, [failed]).should be_true
    end
  end
end
