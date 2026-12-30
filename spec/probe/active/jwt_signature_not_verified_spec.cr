require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/probe_sim_origin"

private alias A = Gori::Probe::Active
private ID = "jwt_signature_not_verified"

private ACCOUNT = "<h1>Account</h1><p>Signed in as alice. Orders: notebook, pencil case, desk lamp.</p>"
private GUEST   = "<h1>Welcome</h1><p>Please sign in to see your orders and saved addresses here.</p>"

private def token_in(req : String) : String?
  req.match(/Authorization: Bearer (\S+)/).try(&.[1]) || req.match(/session=([^;\r\n]+)/).try(&.[1])
end

# Whether the request has a token with the original's claims, whatever its signature.
private def claims?(req : String) : Bool
  token_in(req).try(&.split('.')[1]?) == PROBE_JWT.split('.')[1]
end

# Accepts any token whose claims segment is the original one — it never checks the signature.
private def trusting_origin
  ProbeSimOrigin.new(->(req : String) {
    tok = token_in(req)
    if tok && tok.split('.')[1]? == PROBE_JWT.split('.')[1]
      {"200 OK", "", ACCOUNT}
    else
      {"401 Unauthorized", "", "unauthorized"}
    end
  })
end

private def verifying_origin
  ProbeSimOrigin.new(->(req : String) {
    token_in(req) == PROBE_JWT ? {"200 OK", "", ACCOUNT} : {"401 Unauthorized", "", "unauthorized"}
  })
end

private def bearer_flow(store, method = "GET", target = "/account", token = PROBE_JWT)
  probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", method: method, target: target,
    req_headers: "Authorization: Bearer #{token}\r\nAccept: text/html\r\n")
end

describe A::JwtSignatureNotVerified do
  rule = A::JwtSignatureNotVerified.new

  it "flags a server that serves a corrupted-signature and an alg:none token like the real one" do
    with_store do |store|
      origin = trusting_origin
      dets = probe_run_only(ID, bearer_flow(store), origin)
      dets.size.should eq(1)
      d = dets.first
      d.code.should eq(ID)
      d.severity.should eq(Gori::Store::Severity::High)
      d.evidence.not_nil!.should contain("corrupted signature and alg=none")
      d.evidence.not_nil!.should contain("401")
      d.evidence.not_nil!.should_not contain(PROBE_JWT.split('.')[1])
      # The two tampered tokens, none, both again, and a value that is no token.
      origin.wire.size.should eq(6)
      origin.wire[2].should_not contain("Authorization")
      origin.wire[5].should contain("Authorization: Bearer gori-no-jwt")
    end
  end

  it "stops at the first leg that rules a finding out" do
    with_store do |store|
      # {what the server does, requests sent}
      public_page = ProbeSimOrigin.new(->(_req : String) { {"200 OK", "", ACCOUNT} })
      expired = ProbeSimOrigin.new(->(_req : String) { {"401 Unauthorized", "", "expired"} })
      n = 0
      moving = ProbeSimOrigin.new(->(_req : String) { {"200 OK", "", (n += 1).odd? ? ACCOUNT : GUEST} })
      { {public_page, 3}, {expired, 2}, {moving, 5}, {verifying_origin, 2} }.each do |origin, sent|
        probe_run_only(ID, bearer_flow(store), origin).should be_empty
        origin.wire.size.should eq(sent)
      end
    end
  end

  it "asks once for paths that differ only in a number" do
    with_store do |store|
      key = ->(target : String) { rule.dedup_key(bearer_flow(store, target: target)).not_nil! }
      key.call("/users/1/orders").should eq(key.call("/users/2/orders"))
      key.call("/users/1/orders").should_not eq(key.call("/users/me/orders"))
      flow = bearer_flow(store, target: "/users/1/orders")
      plan = rule.plan(flow).not_nil!
      plan.dedup_key.should eq(rule.dedup_key(flow))
      String.new(plan.request).should start_with("GET /users/1/orders ") # the request keeps the id
    end
  end

  it "leaves the session cookie on a script or an image alone, and still probes a bearer there" do
    with_store do |store|
      file = ->(target : String, type : String, headers : String) {
        rule.dedup_key(probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: #{type}\r\n\r\n",
          target: target, content_type: type, body: "x", req_headers: headers))
      }
      cookie = "Cookie: session=#{PROBE_JWT}\r\n"
      file.call("/app.js", "application/javascript", cookie).should be_nil
      file.call("/me.png", "image/png", cookie).should be_nil
      file.call("/me.png", "image/png", "Authorization: Bearer #{PROBE_JWT}\r\n").should_not be_nil
      file.call("/report.png", "text/html", cookie).should_not be_nil
      file.call("/account", "text/html", cookie).should_not be_nil
    end
  end

  it "finds the token in a cookie crumb and drops only that crumb for the control" do
    with_store do |store|
      flow = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/account",
        req_headers: "Cookie: theme=dark; session=#{PROBE_JWT}\r\n")
      origin = trusting_origin
      dets = probe_run_only(ID, flow, origin)
      dets.size.should eq(1)
      dets.first.evidence.not_nil!.should start_with("cookie session")
      origin.wire[2].should contain("Cookie: theme=dark")
      origin.wire[2].should_not contain("session=")
    end
  end

  # A front end that keeps the token in a cookie and sends it as a bearer as well.
  it "changes the token in every header that holds it" do
    with_store do |store|
      flow = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/account",
        req_headers: "Authorization: Bearer #{PROBE_JWT}\r\nX-Trace: 1\r\nCookie: theme=dark; session=#{PROBE_JWT}\r\n")
      claims = PROBE_JWT.split('.')[1]
      # Reads the bearer, then the cookie, and checks neither signature.
      origin = ProbeSimOrigin.new(->(req : String) {
        req.includes?(".#{claims}.") ? {"200 OK", "", ACCOUNT} : {"401 Unauthorized", "", "unauthorized"}
      })
      probe_run_only(ID, flow, origin).size.should eq(1)
      origin.wire[2].should contain("X-Trace: 1\r\nCookie: theme=dark\r\n")
      origin.wire[2].should_not contain(claims)
      origin.wire[0].should_not contain(PROBE_JWT)
    end
  end

  # `req.headers.authorization.split(' ')[1]`: no header, no answer.
  it "takes a crash without the token as a refusal only when a value that is no token fails too" do
    with_store do |store|
      crashing = ->(reads : Bool) {
        ProbeSimOrigin.new(->(req : String) {
          token = token_in(req)
          return {"500 Internal Server Error", "", "TypeError"} if token.nil?
          return {"401 Unauthorized", "", "unauthorized"} if reads && token.split('.')[1]? != PROBE_JWT.split('.')[1]
          {"200 OK", "", ACCOUNT}
        })
      }
      trusting = crashing.call(true)
      probe_run_only(ID, bearer_flow(store), trusting).size.should eq(1)
      trusting.wire.size.should eq(7)
      token_in(trusting.wire.last).should eq("gori-no-jwt")
      # A public page that only happens to split the header.
      probe_run_only(ID, bearer_flow(store), crashing.call(false)).should be_empty
      rule.requests_per_flow.should eq(2..7)
    end
  end

  it "reads a token sent without a scheme, and drops the capture's validators" do
    with_store do |store|
      {PROBE_JWT, "JWT #{PROBE_JWT}"}.each do |value|
        flow = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/account",
          req_headers: "Authorization: #{value}\r\nIf-None-Match: \"a1\"\r\nIf-Modified-Since: Mon, 01 Jan 2024 00:00:00 GMT\r\n")
        origin = ProbeSimOrigin.new(->(req : String) {
          claims = req.match(/Authorization: (?:JWT )?[^.\s]+\.([^.]+)\./).try(&.[1])
          claims == PROBE_JWT.split('.')[1] ? {"200 OK", "", ACCOUNT} : {"401 Unauthorized", "", "unauthorized"}
        })
        probe_run_only(ID, flow, origin).size.should eq(1), value
        origin.wire.none?(&.includes?("If-")).should be_true
      end
      basic = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/account", req_headers: "Authorization: Basic #{PROBE_JWT}\r\n")
      rule.plan(basic).should be_nil
    end
  end

  it "takes the access token when a request carries several JWT cookies" do
    with_store do |store|
      flow = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/account",
        req_headers: "Cookie: id_token=#{PROBE_JWT}; refresh_token=#{PROBE_JWT}; prefs=#{PROBE_JWT}; access_token=#{PROBE_JWT}\r\n")
      rule.dedup_key(flow).not_nil!.should end_with("cookie:access_token")
    end
  end

  it "stays silent on a server that verifies the signature" do
    with_store do |store|
      probe_run_only(ID, bearer_flow(store), verifying_origin).should be_empty
    end
  end

  it "stays silent on a public endpoint, where removing the token changes nothing" do
    with_store do |store|
      public = ProbeSimOrigin.new(->(_req : String) { {"200 OK", "", ACCOUNT} })
      probe_run_only(ID, bearer_flow(store), public).should be_empty
    end
  end

  it "stays silent when the control is not an authentication answer" do
    with_store do |store|
      flaky = ProbeSimOrigin.new(->(req : String) {
        token_in(req) ? {"200 OK", "", ACCOUNT} : {"503 Service Unavailable", "", "busy"}
      })
      probe_run_only(ID, bearer_flow(store), flaky).should be_empty
    end
  end

  it "reads a guest page on the baseline status as a rejected control" do
    with_store do |store|
      guest = ProbeSimOrigin.new(->(req : String) { claims?(req) ? {"200 OK", "", ACCOUNT} : {"200 OK", "", GUEST} })
      probe_run_only(ID, bearer_flow(store), guest).size.should eq(1)
      guest.wire.size.should eq(7)
      # The refusal prints the token that it would not take.
      printed = ProbeSimOrigin.new(->(req : String) {
        claims?(req) ? {"200 OK", "", ACCOUNT} : {"200 OK", "", %({"error":"cannot read token","token":"#{token_in(req)}"})}
      })
      probe_run_only(ID, bearer_flow(store), printed).size.should eq(1)
    end
  end

  # The sign-in page is drawn anew each time: a quote, the `state=` of a link, a CSRF field.
  it "reads a guest page that is never quite the same" do
    with_store do |store|
      quotes = {"Great support, five stars, would buy again from these people", "Shipping took nine days but the kettle is lovely",
                "My cat approves of every box, more so than of socks"}
      drawn = 0
      guest = ProbeSimOrigin.new(->(req : String) {
        return {"200 OK", "", ACCOUNT} if claims?(req)
        {"200 OK", "", "<h1>Sign in</h1><q>#{quotes[(drawn += 1) % 3]}</q><a href='/sso?state=#{Random::Secure.hex(16)}'>SSO</a>"}
      })
      probe_run_only(ID, bearer_flow(store), guest).size.should eq(1)
      # A token that makes no sense gets a page of its own.
      expired = ProbeSimOrigin.new(->(req : String) {
        return {"200 OK", "", token_in(req) ? %({"error":"invalid token"}) : "<h1>Sign in</h1><q>#{quotes[(drawn += 1) % 3]}</q>"} unless claims?(req)
        {"200 OK", "", ACCOUNT}
      })
      probe_run_only(ID, bearer_flow(store), expired).size.should eq(1)
      # A page that chance changes on each leg without a token, and on none with one.
      chance = ProbeSimOrigin.new(->(req : String) {
        {"200 OK", "", claims?(req) ? ACCOUNT : ACCOUNT + quotes[(drawn += 1) % 3]}
      })
      probe_run_only(ID, bearer_flow(store), chance).should be_empty
    end
  end

  # None of these reads the token. Only the status of the answer without it is that of the others.
  it "stays silent on a page that anyone gets, whatever it does with the token's value" do
    with_store do |store|
      words = (1..60).map { |i| "word#{('a'.ord + i % 26).unsafe_chr}#{i % 7}" }.join(' ')
      pages = {
        "prints it"           => ->(token : String?, _n : Int32) { %({"path":"/account","authorization":"#{token}"}) },
        "greets a cookie"     => ->(token : String?, _n : Int32) { token ? ACCOUNT : GUEST },
        "varies with chance"  => ->(_t : String?, n : Int32) { n.in?(2, 5) ? GUEST : ACCOUNT },
        "prints it on a page" => ->(token : String?, _n : Int32) { "<p>#{words}</p><pre>#{token}</pre>" },
      }
      pages.each do |what, page|
        n = -1
        origin = ProbeSimOrigin.new(->(req : String) {
          n += 1
          {"200 OK", "", page.call(token_in(req), n)}
        })
        probe_run_only(ID, bearer_flow(store), origin).should be_empty, what
      end
    end
  end

  # A signature-ignoring server whose 2nd baseline call flaps. Without the two-baseline check the
  # corrupted and alg:none legs would match the first baseline and the token-less control would be
  # rejected, so this is exactly the fire the guard must suppress.
  it "declines a self-varying baseline even when the tampered legs match" do
    with_store do |store|
      n = 0
      flaky = ProbeSimOrigin.new(->(req : String) {
        n += 1
        if n == 5
          {"503 Busy", "", "retry"}
        else
          tok = token_in(req)
          tok && tok.split('.')[1]? == PROBE_JWT.split('.')[1] ? {"200 OK", "", ACCOUNT} : {"401 Unauthorized", "", "no"}
        end
      })
      probe_run_only(ID, bearer_flow(store), flaky).should be_empty
    end
  end

  # Every request 403: the control is "rejected" (403) and the tampered legs "match" the 403
  # baseline, so only the 2xx-baseline guard stops a bogus fire.
  it "declines when the baseline itself is not a 2xx" do
    with_store do |store|
      forbidden = ProbeSimOrigin.new(->(_req : String) { {"403 Forbidden", "", "nope"} })
      probe_run_only(ID, bearer_flow(store), forbidden).should be_empty
    end
  end

  # The server rejected the tampered cookie and minted a new one from the refresh cookie, so the
  # page it returned was earned by that one. `sliding` reissues the cookie on every response, and has no
  # other way in.
  {false, true}.each do |sliding|
    it "#{sliding ? "still flags a server that reissues the cookie every time" : "does not flag a server that replaced the tampered cookie"}" do
      with_store do |store|
        reissue = "Set-Cookie: session=new; Path=/\r\n"
        origin = ProbeSimOrigin.new(->(req : String) {
          tok = token_in(req)
          if tok.nil?
            {"302 Found", "Location: /login\r\n", ""}
          elsif sliding && !claims?(req)
            {"302 Found", "Location: /login\r\n", ""}
          elsif tok == PROBE_JWT || sliding
            {"200 OK", sliding ? reissue : "", ACCOUNT}
          else
            {"200 OK", reissue, ACCOUNT}
          end
        })
        detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/account", body: ACCOUNT,
          req_headers: "Cookie: session=#{PROBE_JWT}; refresh=r1\r\n")
        probe_run_only(ID, detail, origin).size.should eq(sliding ? 1 : 0)
      end
    end
  end

  # A duplicate cookie name (set at two paths) is ambiguous: tamper rewrites one copy, the control
  # removes both, so a server reading the surviving copy would look like a bypass. Decline instead.
  it "does not plan when the JWT cookie name is duplicated" do
    with_store do |store|
      flow = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", method: "GET", target: "/account",
        req_headers: "Cookie: session=#{PROBE_JWT}; session=#{PROBE_JWT}\r\n")
      rule.dedup_key(flow).should be_nil
      rule.plan(flow).should be_nil
    end
  end

  # A non-UTF-8 crumb beside the JWT must not make `JWS.matches?` raise: without the encoding guard
  # `dedup_key` raised, so `analyze` reported the flow as an error instead of probing it. With the
  # guard it steps past the bad crumb and keys on the JWT one.
  it "keys the JWT cookie past a non-UTF-8 crumb instead of raising" do
    with_store do |store|
      flow = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", method: "GET", target: "/account",
        req_headers: "Cookie: pref=caf\xE9; session=#{PROBE_JWT}\r\n")
      rule.dedup_key(flow).should_not be_nil
      rule.plan(flow).should_not be_nil
    end
  end

  it "corrupts the first signature character, never the last" do
    with_store do |store|
      plan = rule.plan(bearer_flow(store)).not_nil!
      sent = token_in(String.new(plan.request)).not_nil!
      sig, orig = sent.split('.')[2], PROBE_JWT.split('.')[2]
      sig[0].should_not eq(orig[0])
      sig[1..].should eq(orig[1..])
      token_in(String.new(plan.followups[0])).not_nil!.should end_with(".")
    end
  end

  it "re-sends only GET by default and never HEAD" do
    with_store do |store|
      post = bearer_flow(store, method: "POST")
      rule.dedup_key(post).should be_nil
      rule.plan(post).should be_nil
      rule.plan(post, A::Options.new(allow_unsafe: true)).should_not be_nil
      rule.plan(bearer_flow(store, method: "HEAD"), A::Options.new(allow_unsafe: true)).should be_nil
    end
  end

  it "keys one probe per endpoint and token location, without the token" do
    with_store do |store|
      flow = bearer_flow(store, target: "/account?page=2")
      key = rule.dedup_key(flow).not_nil!
      key.should eq(rule.plan(flow).not_nil!.dedup_key)
      key.should eq("#{ID}|acme.test:443|GET|/account|bearer")
      seen = Set(String).new
      probe_run_only(ID, flow, trusting_origin, seen: seen).size.should eq(1)
      again = trusting_origin
      probe_run_only(ID, bearer_flow(store, target: "/account?page=3"), again, seen: seen).should be_empty
      again.wire.should be_empty
    end
  end

  it "does not plan without a signed, decodable JWT" do
    with_store do |store|
      none = "eyJhbGciOiJub25lIn0.eyJzdWIiOiIxMjM0NTY3ODkwIn0.c2lnbmF0dXJlLXg"
      unsigned = PROBE_JWT.split('.')[0, 2].join('.') + "."
      opaque = "eyJub3QganNvbg.eyJzdWIiOiIxMjM0NTY3ODkwIn0.SflKxwRJSMeKKF2QT4fw"
      [none, unsigned, opaque, "abcdef.ghijkl.mnopqrst"].each do |tok|
        rule.dedup_key(bearer_flow(store, token: tok)).should be_nil
      end
      basic = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", req_headers: "Authorization: Basic dXNlcjpwYXNz\r\n")
      rule.plan(basic).should be_nil
      rule.plan(probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n")).should be_nil
    end
  end

  # A visitor of a public page has a JWT cookie. The page never reads it, and moves by itself.
  it "stays silent on a public page with generated or rotating content" do
    with_store do |store|
      flow = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/", req_headers: "Cookie: access_token=#{PROBE_JWT}\r\n")
      tokens = ->(_req : String) {
        {"200 OK", "", %(<html><script nonce="#{Random::Secure.urlsafe_base64(16)}" src="/a.js"></script><input name="csrf" value="#{Random::Secure.urlsafe_base64(32)}"></html>)}
      }
      probe_run_only(ID, flow, ProbeSimOrigin.new(tokens)).should be_empty
      # Near its other copies by SimHash, never word for word: a different page is no refusal.
      words = PROBE_JWT.split('.')[0].chars.map { |c| "word#{c}" }
      n = 0
      turn = ->(_req : String) { {"200 OK", "", "#{(words * 8).join(' ')} quote #{%w[one two three four five][(n += 1) % 5]}"} }
      probe_run_only(ID, flow, ProbeSimOrigin.new(turn)).should be_empty
    end
  end

  # The control is a login page on 200, and the page never answers twice word for word.
  it "tells a login page from a dashboard that varies a little" do
    with_store do |store|
      rows = (1..40).map { |i| "<tr><td>#{%w[lamp desk chair pencil notebook][i % 5]} #{%w[red blue green][i % 3]}</td><td>shipped</td></tr>" }.join
      login = "<form method=post action=/login><label>Email<input name=email></label><label>Password<input type=password></label></form>"
      n = 0
      seen = ["just now", "a minute ago", "moments ago"]
      dashboard = ProbeSimOrigin.new(->(req : String) {
        claims?(req) ? {"200 OK", "", "<h1>Hello alice</h1><p>Last login #{seen[(n += 1) % 3]}</p><table>#{rows}</table>"} : {"200 OK", "", login}
      })
      probe_run_only(ID, bearer_flow(store), dashboard).size.should eq(1)
      verifying = ProbeSimOrigin.new(->(req : String) {
        token_in(req) == PROBE_JWT ? {"200 OK", "", "<h1>Hello alice</h1><p>Last login #{seen[(n += 1) % 3]}</p><table>#{rows}</table>"} : {"200 OK", "", login}
      })
      probe_run_only(ID, bearer_flow(store), verifying).should be_empty
    end
  end

  it "rates a server that takes any value for a token by where the token is" do
    with_store do |store|
      any = ->(type : String) {
        ProbeSimOrigin.new(->(req : String) {
          token_in(req) ? {"200 OK", "Content-Type: #{type}\r\n", %({"name":"Ada","orders":["lamp"]})} : {"401 Unauthorized", "", "no"}
        })
      }
      # The browser had the answer already.
      fresh = probe_capture_flow(store, "HTTP/1.1 304 Not Modified\r\n\r\n", target: "/account", status: 304, content_type: nil,
        req_headers: "Authorization: Bearer #{PROBE_JWT}\r\n")
      cookie = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/account", req_headers: "Cookie: session=#{PROBE_JWT}\r\n")
      medium, low = Gori::Store::Severity::Medium, Gori::Store::Severity::Low
      { {bearer_flow(store), medium}, {fresh, medium}, {cookie, low} }.each do |flow, severity|
        hit = probe_run_only(ID, flow, any.call("application/json"))
        hit.map { |d| {d.title, d.severity} }.should eq([{"JWT not checked (any value is accepted)", severity}])
      end
      probe_run_only(ID, bearer_flow(store), any.call("text/html")).should be_empty
      # Without one it may be a bad request, or sent to the sign-in, and JSON may come without its type.
      { {"400 Bad Request", ""}, {"302 Found", "Location: /login\r\n"} }.each do |status, headers|
        origin = ProbeSimOrigin.new(->(req : String) {
          token_in(req) ? {"200 OK", "", %({"name":"Ada","orders":["lamp"]})} : {status, headers, ""}
        })
        probe_run_only(ID, bearer_flow(store), origin).map(&.severity).should eq([medium]), status
      end
    end
  end

  # `jwt.decode(token)?.sub ?? 0`
  it "tells a user from nobody by a number" do
    with_store do |store|
      decoding = ProbeSimOrigin.new(->(req : String) {
        token = token_in(req)
        next_answer = %({"userId":#{claims?(req) ? 4711 : 0},"unread":#{claims?(req) ? 12 : 0}})
        token ? {"200 OK", "Content-Type: application/json\r\n", next_answer} : {"401 Unauthorized", "", "no"}
      })
      probe_run_only(ID, bearer_flow(store), decoding).map(&.severity).should eq([Gori::Store::Severity::High])
      long = ProbeSimOrigin.new(->(req : String) {
        rows = (1..800).join(",") { |i| %({"id":#{i},"title":"item"}) }
        body = %({"balance":#{claims?(req) ? 4711 : 0},"items":[#{rows}]})
        token_in(req) ? {"200 OK", "Content-Type: application/json\r\n", body} : {"401 Unauthorized", "", "no"}
      })
      probe_run_only(ID, bearer_flow(store), long).map(&.severity).should eq([Gori::Store::Severity::High])
    end
  end

  it "judges a short JSON answer that carries a request id and a clock" do
    with_store do |store|
      rng = Random.new(1)
      json = ->(body : String) { %({#{body},"requestId":"#{rng.urlsafe_base64(12)}","ts":"#{Time.utc.to_rfc3339(fraction_digits: 3)}"}) }
      origin = ProbeSimOrigin.new(->(req : String) {
        claims?(req) ? {"200 OK", "", json.call(%("id":7,"name":"Ada"))} : {"200 OK", "", json.call(%("error":"sign in"))}
      })
      hit = probe_run_only(ID, bearer_flow(store), origin)
      hit.map(&.evidence).should eq(["Authorization bearer: corrupted signature and alg=none accepted like the original; token removed → 200"])
    end
  end

  # `Access-Token` may name the device. The session of the user is in the cookie, in the query or in a header known for it.
  it "takes a less common token header last" do
    with_store do |store|
      device = PROBE_JWT.sub(PROBE_JWT.split('.')[1], Base64.urlsafe_encode(%({"device":1}), padding: false))
      { {"/account", "Cookie: tok=#{PROBE_JWT}\r\n", "cookie tok"}, {"/account", "X-Access-Token: #{PROBE_JWT}\r\n", "header x-access-token"},
       {"/account?token=#{PROBE_JWT}", "", "query token"} }.each do |(target, line, where)|
        flow = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: target, content_type: "application/json",
          req_headers: "Access-Token: #{device}\r\n#{line}")
        origin = ProbeSimOrigin.new(->(req : String) {
          req.includes?(PROBE_JWT.split('.')[1]) ? {"200 OK", "", ACCOUNT} : {"401 Unauthorized", "", "no"}
        })
        probe_run_only(ID, flow, origin).first.evidence.not_nil!.should start_with("#{where}: ")
      end
    end
  end

  it "finds the token in a token header and behind a stored `Bearer ` prefix" do
    with_store do |store|
      { {"X-Access-Token: #{PROBE_JWT}", "header x-access-token"}, {"X-Auth-Token: Bearer #{PROBE_JWT}", "header x-auth-token"},
       {"Access-Token: #{PROBE_JWT}", "header access-token"},
       {"Cookie: a=1; tok=\"Bearer #{PROBE_JWT}\"", "cookie tok"}, {"Cookie: tok=Bearer%20#{PROBE_JWT}", "cookie tok"} }.each do |(line, where)|
        flow = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/account", req_headers: "#{line}\r\n")
        origin = ProbeSimOrigin.new(->(req : String) {
          req.includes?(PROBE_JWT.split('.')[1]) ? {"200 OK", "", ACCOUNT} : {"401 Unauthorized", "", "no"}
        })
        probe_run_only(ID, flow, origin).first.evidence.not_nil!.should start_with("#{where}: ")
        rule.dedup_key(flow).should eq(rule.plan(flow).not_nil!.dedup_key)
        origin.wire[2].should_not contain("eyJ")
      end
    end
  end

  # Left valid, the second copy would answer for the tampered one.
  it "tampers every cookie that holds the token" do
    with_store do |store|
      flow = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/account",
        req_headers: "Cookie: legacy=#{PROBE_JWT}; access_token=#{PROBE_JWT}\r\n")
      either = ProbeSimOrigin.new(->(req : String) { req.includes?(PROBE_JWT) ? {"200 OK", "", ACCOUNT} : {"401 Unauthorized", "", "no"} })
      probe_run_only(ID, flow, either).should be_empty
      either.wire.size.should eq(2)
      either.wire.each(&.should_not(contain(PROBE_JWT)))
    end
  end

  # `EventSource` and a download link cannot send a header.
  describe "a token in the query" do
    json = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n"
    account = %({"user":"alice","orders":["notebook","pencil case","desk lamp"]})
    query_flow = ->(store : Gori::Store, target : String, type : String) {
      probe_capture_flow(store, json, target: target, content_type: type, body: "x")
    }
    # `knows` judges the parameter, nil when it is missing.
    asked = ->(knows : String? -> Bool) {
      ProbeSimOrigin.new(->(req : String) {
        token = URI::Params.parse(req.lines.first.split(' ')[1].partition('?')[2])["token"]?
        knows.call(token) ? {"200 OK", "Content-Type: application/json\r\n", account} : {"401 Unauthorized", "", "no"}
      })
    }

    it "is asked about like one in a header" do
      with_store do |store|
        flow = query_flow.call(store, "/api/me?x=1&token=#{PROBE_JWT}&y=2", "application/json")
        trusting = asked.call(->(t : String?) { t.try(&.split('.')[1]?) == PROBE_JWT.split('.')[1] })
        dets = probe_run_only(ID, flow, trusting)
        dets.map(&.evidence).should eq(["query token: corrupted signature and alg=none accepted like the original; token removed → 401"])
        trusting.wire.size.should eq(6)
        trusting.wire[2].should start_with("GET /api/me?x=1&y=2 HTTP/1.1\r\n")
        trusting.wire[5].should start_with("GET /api/me?x=1&token=gori-no-jwt&y=2 HTTP/1.1\r\n")
        rule.dedup_key(flow).should eq(rule.plan(flow).not_nil!.dedup_key)
        rule.dedup_key(flow).not_nil!.should_not contain("eyJ")
        verifying = asked.call(->(t : String?) { t == PROBE_JWT })
        probe_run_only(ID, flow, verifying).should be_empty
        verifying.wire.size.should eq(2)
      end
    end

    it "is nothing where the parameter only has to be there" do
      with_store do |store|
        flow = query_flow.call(store, "/api/me?token=#{PROBE_JWT}", "application/json")
        required = asked.call(->(t : String?) { !t.nil? })
        probe_run_only(ID, flow, required).should be_empty
        required.wire.size.should eq(6)
      end
    end

    it "is left alone on a page, a stream, a file, twice, and under the name of another token" do
      with_store do |store|
        [{"/reset?token=#{PROBE_JWT}", "text/html; charset=utf-8"}, {"/events?token=#{PROBE_JWT}", "text/event-stream"},
         {"/a.png?token=#{PROBE_JWT}", "image/png"}, {"/api?token=#{PROBE_JWT}&token=#{PROBE_JWT}", "application/json"},
         {"/api?refresh_token=#{PROBE_JWT}", "application/json"}, {"/api?id_token=#{PROBE_JWT}", "application/json"}].each do |(target, type)|
          rule.dedup_key(query_flow.call(store, target, type)).should be_nil, target
        end
      end
    end

    it "changes together with the same token in a header" do
      with_store do |store|
        both = probe_capture_flow(store, json, target: "/api/me?token=#{PROBE_JWT}&x=1", content_type: "application/json",
          req_headers: "Authorization: Bearer #{PROBE_JWT}\r\n")
        plan = rule.plan(both).not_nil!
        String.new(plan.request).should_not contain(PROBE_JWT)
        String.new(plan.followups[1]).should start_with("GET /api/me?x=1 HTTP/1.1\r\n")
        # One in the path stays, and brings no empty query along.
        path = probe_capture_flow(store, json, target: "/files/#{PROBE_JWT}/a", content_type: "application/json",
          req_headers: "Authorization: Bearer #{PROBE_JWT}\r\n")
        String.new(rule.plan(path).not_nil!.request).should start_with("GET /files/#{PROBE_JWT}/a HTTP/1.1\r\n")
      end
    end
  end
end
