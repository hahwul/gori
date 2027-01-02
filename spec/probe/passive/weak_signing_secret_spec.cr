require "uri"
require "../../spec_helper"
require "../../support/probe_harness"

private alias Rule = Gori::Probe::Passive::WeakSigningSecret
private alias Django = Gori::Cookie::Django

private RESP_200 = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n"
private TS       = 1_700_000_000_i64

private def jwt(secret : String, alg = "HS256", payload = %({"sub":"alice","role":"user"})) : String
  Gori::Jwt.encode(%({"typ":"JWT"}), payload, alg, secret)
end

private def flask(secret : String) : String
  Gori::Cookie::Flask.forge(%({"user_id":7}), secret, TS)
end

private def django(secret : String, salt = Django::SESSION_SALT, algo = "sha256", pad = "") : String
  Django.forge(%({"_auth_user_id":"7","p":"#{pad}"}), secret, TS, salt, algo)
end

private def rack(secret : String) : String
  Gori::Cookie::Rack.forge(Base64.strict_encode("\x04\b{\x06I\"\x0Fsession_id\x06:\x06ETI\"\x06x\x06;\x00T"), secret)
end

private def express(id : String, secret : String) : String
  "s%3A#{id}.#{URI.encode_www_form(Base64.strict_encode(OpenSSL::HMAC.digest(:sha256, secret, id)).rstrip('='))}"
end

# One flow through the rule's own `check` (a fresh instance: the verdict memo starts cold).
private def run(*, req_headers = "", resp_head = RESP_200, status = 200, body : String? = nil,
                method = "GET", req_body : String? = nil, rule = Rule.new,
                restamp : Proc(Gori::Store::FlowDetail, Gori::Store::FlowDetail)? = nil) : Array(Gori::Probe::Detection)
  out = [] of Gori::Probe::Detection
  with_store do |store|
    detail = probe_capture_flow(store, resp_head, req_headers: req_headers, status: status, body: body,
      method: method, req_body: req_body)
    detail = restamp.call(detail) if restamp
    out = probe_check(rule, detail)
  end
  out
end

# The same flow with its provenance changed, as a Repeater send, an Intercept edit or a
# Match&Replace rewrite would have stored it.
private def stamped(source : Gori::FlowSource::Kind? = Gori::FlowSource::Kind::Proxy, *, edited_req = false,
                    edited_resp = false, rewritten : Array(Gori::Store::RuleRef)? = nil)
  ->(d : Gori::Store::FlowDetail) do
    r = d.row
    row = Gori::Store::FlowRow.new(r.id, r.created_at, r.scheme, r.method, r.host, r.port, r.target,
      r.status, r.size, r.state, r.response_size, r.duration_us, r.content_type,
      source: source, intercept_edited_request: edited_req, rewritten_by: rewritten,
      intercept_edited_response: edited_resp)
    Gori::Store::FlowDetail.new(row, d.http_version, d.request_head, d.request_body, d.response_head, d.response_body)
  end
end

# A flow written through the store as the proxy writes it, so the provenance flags on the row are
# the ones `get_flow` loads, not ones a spec set by hand.
private def stored(store, req_headers : String, resp_head : String, *, req_original : Bytes? = nil,
                   resp_original : Bytes? = nil, rewrite : Gori::Store::Rewrite? = nil) : Gori::Store::FlowDetail
  head = "GET / HTTP/1.1\r\nHost: acme.test\r\n#{req_headers}\r\n"
  req = Gori::Store::CapturedRequest.new(created_at: 1_000_i64, scheme: "https", host: "acme.test", port: 443,
    method: "GET", target: "/", http_version: "HTTP/1.1", head: head.to_slice,
    source: Gori::FlowSource::Kind::Proxy, intercept_original: req_original)
  req.rewrite = rewrite
  id = store.insert_flow(req)
  resp = Gori::Store::CapturedResponse.new(flow_id: id, status: 200, head: resp_head.to_slice, body: nil,
    reason: "OK", content_type: "text/html", duration_us: 1_i64)
  resp.intercept_original = resp_original
  store.update_response(resp)
  store.get_flow(id).not_nil!
end

private def bearer(token : String) : String
  "Authorization: Bearer #{token}\r\n"
end

describe Gori::Probe::Passive::WeakSigningSecret do
  describe "fires" do
    it "on an HS256 JWT in Authorization signed with a listed secret, naming no secret" do
      dets = run(req_headers: bearer(jwt("secret")))
      dets.size.should eq(1)
      d = dets.first
      d.code.should eq("jwt_weak_secret")
      d.severity.should eq(Gori::Store::Severity::High)
      d.evidence.should eq("Authorization: HS256")
    end

    it "on HS384 and HS512" do
      run(req_headers: bearer(jwt("your-384-bit-secret", "HS384"))).map(&.evidence).should eq(["Authorization: HS384"])
      run(req_headers: bearer(jwt("changeme", "HS512"))).map(&.evidence).should eq(["Authorization: HS512"])
    end

    it "on a JWT in the header applications use instead of Authorization" do
      run(req_headers: "x-access-token: #{jwt("secret")}\r\n").map(&.evidence).should eq(["x-access-token: HS256"])
      run(req_headers: "X-Trace: #{jwt("secret")}\r\n").should be_empty
    end

    it "on the keys Superset, Airflow and self-hosted Supabase ship" do
      superset = "\u0002\u0001thisismyscretkey\u0001\u0002\\e\\y\\y\\h"
      [superset, "CHANGE_ME_TO_A_COMPLEX_RANDOM_SECRET", "temporary_key"].each do |key|
        run(req_headers: "Cookie: session=#{flask(key)}\r\n").map(&.evidence).should eq(["Cookie session: Flask"])
      end
      run(req_headers: bearer(jwt("super-secret-jwt-token-with-at-least-32-characters-long")))
        .map(&.code).should eq(["jwt_weak_secret"])
    end

    it "on the empty HMAC key" do
      run(req_headers: bearer(jwt(""))).map(&.code).should eq(["jwt_weak_secret"])
    end

    it "on a weak JWT in a request Cookie" do
      run(req_headers: "Cookie: theme=dark; access_token=#{jwt("keyboard cat")}\r\n").map(&.evidence)
        .should eq(["Cookie access_token: HS256"])
    end

    it "on a Flask session in Set-Cookie" do
      dets = run(resp_head: "HTTP/1.1 200 OK\r\nSet-Cookie: session=#{flask("dev")}; HttpOnly; Path=/\r\n\r\n")
      dets.map(&.code).should eq(["cookie_weak_secret"])
      dets.first.evidence.should eq("Set-Cookie session: Flask")
    end

    it "on a compressed Flask session" do
      big = %({"cart":") + "x" * 400 + %("})
      compressed = String.build do |io|
        z = IO::Memory.new
        Compress::Zlib::Writer.open(z, &.print(big))
        io << '.' << Gori::Cookie.b64url(z.to_slice)
      end
      ts = Gori::Cookie.int_to_b64(TS)
      input = "#{compressed}.#{ts}"
      cookie = "#{input}.#{Gori::Cookie::Flask.compute_sig(input, "secret")}"
      run(req_headers: "Cookie: session=#{cookie}\r\n").map(&.evidence).should eq(["Cookie session: Flask"])
    end

    it "on a Django signed cookie under either salt and either algorithm" do
      {Django::SESSION_SALT, Django::DEFAULT_SALT}.each do |salt|
        {"sha256", "sha1"}.each do |algo|
          run(req_headers: "Cookie: sessionid=#{django("secret_key", salt, algo)}\r\n").map(&.evidence)
            .should eq(["Cookie sessionid: Django"])
        end
      end
    end

    it "on a Rack session cookie, escaped as Rack writes it" do
      c = rack("change_me")
      run(resp_head: "HTTP/1.1 302 Found\r\nSet-Cookie: rack.session=#{c}; path=/\r\n\r\n", status: 302)
        .map(&.evidence).should eq(["Set-Cookie rack.session: Rack"])
    end

    it "on the signed cookie of Express" do
      weak = express("aXo3kQ.9fLm2", "keyboard cat")
      run(req_headers: "Cookie: theme=dark; connect.sid=#{weak}\r\n").map(&.evidence).should eq(["Cookie connect.sid: Express"])
      run(resp_head: "HTTP/1.1 200 OK\r\nSet-Cookie: connect.sid=#{weak}; Path=/; HttpOnly\r\n\r\n").map(&.code).should eq(["cookie_weak_secret"])
      {express("aXo3kQ", "9f2c7d41b6e85a03"), weak.rchop, "s%3A5", "s%3A.", "s%3A%ff%fe.abc", "s%3Aa.#{"!" * 43}"}
        .each { |value| run(req_headers: "Cookie: connect.sid=#{value}\r\n").should be_empty, value }
    end

    it "on a Set-Cookie whatever the status, and on a request token answered 2xx or 3xx" do
      run(resp_head: "HTTP/1.1 401 Unauthorized\r\nSet-Cookie: session=#{flask("dev")}\r\n\r\n", status: 401)
        .map(&.code).should eq(["cookie_weak_secret"])
      run(req_headers: bearer(jwt("secret")), resp_head: "HTTP/1.1 304 Not Modified\r\n\r\n", status: 304)
        .map(&.code).should eq(["jwt_weak_secret"])
    end

    it "reports each location and remembers a verdict across flows" do
      rule = Rule.new
      tok = jwt("admin")
      run(req_headers: bearer(tok), rule: rule).size.should eq(1)
      run(req_headers: bearer(tok), rule: rule).size.should eq(1)
      both = run(req_headers: bearer(tok) + "Cookie: t=#{tok}\r\n", rule: rule)
      both.map(&.evidence).should eq(["Authorization: HS256", "Cookie t: HS256"])
    end

    it "fires through the headless scan of a stored proxy flow" do
      with_store do |store|
        probe_capture_flow(store, RESP_200, req_headers: bearer(jwt("secret")))
        ids = Gori::Probe::Scan.flow_ids(store, nil)
        Gori::Probe::Scan.scan_flows(store, ids, active: false).map(&.code).should contain("jwt_weak_secret")
      end
    end

    it "fires through Passive.analyze" do
      with_store do |store|
        probe_codes_of(probe_analyze(store, resp_head: RESP_200, req_headers: bearer(jwt("secret"))))
          .should contain("jwt_weak_secret")
      end
    end
  end

  describe "refuses" do
    it "a token signed with a secret not on the list" do
      run(req_headers: bearer(jwt("a-real-random-key-9f2c1e"))).should be_empty
      run(req_headers: "Cookie: session=#{flask("8c1f0e2a9d")}; sessionid=#{django("8c1f0e2a9d")}; rack.session=#{rack("8c1f0e2a9d")}\r\n")
        .should be_empty
    end

    it "an RS256, ES256 or alg:none token" do
      sig = Gori::Cookie.b64url(Bytes.new(256, 7_u8))
      head = Gori::Cookie.b64url(%({"alg":"RS256","typ":"JWT"}))
      body = Gori::Cookie.b64url(%({"sub":"alice"}))
      run(req_headers: bearer("#{head}.#{body}.#{sig}")).should be_empty
      es = Gori::Cookie.b64url(%({"alg":"ES256"}))
      run(req_headers: bearer("#{es}.#{body}.#{Gori::Cookie.b64url(Bytes.new(64, 1_u8))}")).should be_empty
      none = Gori::Cookie.b64url(%({"alg":"none"}))
      run(req_headers: bearer("#{none}.#{body}.")).should be_empty
    end

    it "the jwt.io sample token in a response body or a request body" do
      sample = jwt("your-256-bit-secret")
      run(body: %(<pre>#{sample}</pre>)).should be_empty
      run(method: "POST", req_body: %({"token":"#{sample}"}),
        req_headers: "Content-Type: application/json\r\n").should be_empty
      # The same token where a client authenticates with it is a finding.
      run(req_headers: bearer(sample)).map(&.code).should eq(["jwt_weak_secret"])
    end

    it "a request-borne weak token the server answered 401 or 403" do
      {401, 403}.each do |status|
        run(req_headers: bearer(jwt("secret")), resp_head: "HTTP/1.1 #{status} No\r\n\r\n", status: status).should be_empty
        run(req_headers: "Cookie: session=#{flask("dev")}\r\n", resp_head: "HTTP/1.1 #{status} No\r\n\r\n", status: status)
          .should be_empty
      end
    end

    it "a request-borne weak token on a flow the proxy did not capture" do
      [nil, Gori::FlowSource::Kind::Repeater, Gori::FlowSource::Kind::Import].each do |source|
        run(req_headers: bearer(jwt("secret")), restamp: stamped(source)).should be_empty
      end
      # The proxy's own row still fires, so the stamp itself is not what refuses.
      run(req_headers: bearer(jwt("secret")), restamp: stamped).size.should eq(1)
    end

    it "a token the operator put there at Intercept or with Match&Replace" do
      run(req_headers: bearer(jwt("secret")), restamp: stamped(edited_req: true)).should be_empty
      rewritten = [Gori::Store::RuleRef.new(Gori::Store::RuleScope::Project, 1_i64)]
      run(req_headers: bearer(jwt("secret")), restamp: stamped(rewritten: rewritten)).should be_empty
      set = "HTTP/1.1 200 OK\r\nSet-Cookie: session=#{flask("dev")}\r\n\r\n"
      run(resp_head: set, restamp: stamped(edited_resp: true)).should be_empty
      run(resp_head: set, restamp: stamped(rewritten: rewritten)).should be_empty
    end

    it "a Set-Cookie that echoes the request's own token, unless the request is proven" do
      tok = flask("dev")
      echo = "HTTP/1.1 200 OK\r\nSet-Cookie: session=#{tok}; Path=/\r\n\r\n"
      run(req_headers: "Cookie: session=#{tok}\r\n", resp_head: echo,
        restamp: stamped(Gori::FlowSource::Kind::Repeater)).should be_empty
      run(req_headers: "Cookie: session=#{tok}\r\n", resp_head: "HTTP/1.1 401 No\r\nSet-Cookie: session=#{tok}\r\n\r\n",
        status: 401).should be_empty
      run(req_headers: "Cookie: session=#{tok}\r\n", resp_head: echo).map(&.evidence)
        .should eq(["Cookie session: Flask", "Set-Cookie session: Flask"])
      # A fresh token minted on a Repeater send is still the server's own.
      run(req_headers: "Cookie: session=#{flask("8c1f0e2a9d")}\r\n", resp_head: echo,
        restamp: stamped(Gori::FlowSource::Kind::Repeater)).map(&.evidence).should eq(["Set-Cookie session: Flask"])
    end

    it "a request cookie the response expires, by an empty value, Max-Age=0 or a past Expires" do
      tok = flask("dev")
      {"session=; Expires=Thu, 01 Jan 1970 00:00:00 GMT; Path=/", "session=deleted; Max-Age=0",
       "session=x; Max-Age=-1", "session=\"\"; Path=/", "session=; Path=/",
       "session=x; Expires=Wed, 01 Jan 2020 00:00:00 GMT"}.each do |clear|
        run(req_headers: "Cookie: session=#{tok}\r\n", status: 302,
          resp_head: "HTTP/1.1 302 Found\r\nLocation: /login\r\nDate: Thu, 01 Jan 2026 00:00:00 GMT\r\nSet-Cookie: #{clear}\r\n\r\n")
          .should be_empty, clear
      end
      # The clearing line can still carry the token. That is a rejection of the echo too.
      {"session=#{tok}; Max-Age=0", "session=#{tok}; Expires=Wed, 01 Jan 2020 00:00:00 GMT"}.each do |clear|
        run(req_headers: "Cookie: session=#{tok}\r\n", status: 200,
          resp_head: "HTTP/1.1 200 OK\r\nDate: Thu, 01 Jan 2026 00:00:00 GMT\r\nSet-Cookie: #{clear}\r\n\r\n")
          .should be_empty, clear
      end
      # Expiring another cookie, or re-setting this one for an hour, is no rejection.
      run(req_headers: "Cookie: session=#{tok}\r\n", status: 302,
        resp_head: "HTTP/1.1 302 Found\r\nLocation: /\r\nSet-Cookie: flash=; Max-Age=0\r\n\r\n").map(&.evidence)
        .should eq(["Cookie session: Flask"])
      run(req_headers: "Cookie: session=#{tok}\r\n",
        resp_head: "HTTP/1.1 200 OK\r\nDate: Thu, 01 Jan 2026 00:00:00 GMT\r\nSet-Cookie: session=#{tok}; Max-Age=3600; Expires=Thu, 01 Jan 2026 01:00:00 GMT\r\n\r\n")
        .map(&.evidence).should eq(["Cookie session: Flask", "Set-Cookie session: Flask"])
    end

    it "a Set-Cookie copying a token an unproven request carried in its target, a header or its body" do
      tok = jwt("secret", payload: %({"sub":"alice","role":"admin"}))
      set = "HTTP/1.1 302 Found\r\nLocation: /\r\nSet-Cookie: token=#{tok}; Path=/; HttpOnly\r\n\r\n"
      repeater = stamped(Gori::FlowSource::Kind::Repeater)
      with_store do |store|
        {probe_capture_flow(store, set, status: 302, target: "/sso/callback?token=#{tok}"),
         probe_capture_flow(store, set, status: 302, req_headers: "X-Sso-Assertion: #{tok}\r\n"),
         probe_capture_flow(store, set, status: 302, method: "POST", req_body: "token=#{tok}")}.each do |detail|
          probe_check(Rule.new, repeater.call(detail)).should be_empty
          probe_check(Rule.new, detail).map(&.evidence).should eq(["Set-Cookie token: HS256"])
        end
      end
    end

    it "a Set-Cookie copying a token an unproven request carried percent- or form-encoded" do
      tok = django("secret_key")
      tok.should contain(":")
      set = "HTTP/1.1 302 Found\r\nLocation: /\r\nSet-Cookie: sessionid=#{tok}; Path=/; HttpOnly\r\n\r\n"
      repeater = stamped(Gori::FlowSource::Kind::Repeater)
      with_store do |store|
        {probe_capture_flow(store, set, status: 302, method: "POST", target: "/sso/callback",
          req_headers: "Content-Type: application/x-www-form-urlencoded\r\n",
          req_body: "session=#{URI.encode_www_form(tok)}&next=%2F"),
         probe_capture_flow(store, set, status: 302, target: "/sso/callback?session=#{URI.encode_path_segment(tok)}")}.each do |detail|
          probe_check(Rule.new, repeater.call(detail)).should be_empty
          probe_check(Rule.new, detail).map(&.evidence).should eq(["Set-Cookie sessionid: Django"])
        end
        # Rack escapes its value; a request copying that spelling carried the token too.
        data = Base64.strict_encode("\x04\b{\x06I\"\x0Fsession_id\x06:\x06ETI\"\x07xy\x06;\x00T")
        c = Gori::Cookie::Rack.forge(data.gsub("=", "%3D"), "change_me")
        c.should contain("%3D")
        detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nSet-Cookie: rack.session=#{c}; path=/\r\n\r\n",
          req_headers: "Cookie: rack.session=#{c}\r\n")
        probe_check(Rule.new, repeater.call(detail)).should be_empty
        probe_check(Rule.new, detail).map(&.evidence).should contain("Set-Cookie rack.session: Rack")
      end
    end

    it "the edit and rewrite flags exactly as the store loads them" do
      weak = jwt("secret")
      set = "HTTP/1.1 200 OK\r\nSet-Cookie: session=#{flask("dev")}\r\n\r\n"
      with_store do |store|
        plain = stored(store, bearer(weak), set)
        probe_check(Rule.new, plain).map(&.code).sort!.should eq(["cookie_weak_secret", "jwt_weak_secret"])

        edited_req = stored(store, bearer(weak), set, req_original: "GET / HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice)
        edited_req.row.intercept_edited_request?.should be_true
        probe_check(Rule.new, edited_req).map(&.code).should eq(["cookie_weak_secret"])

        edited_resp = stored(store, bearer(weak), set, resp_original: "HTTP/1.1 200 OK\r\n\r\n".to_slice)
        edited_resp.row.intercept_edited_response?.should be_true
        probe_check(Rule.new, edited_resp).map(&.code).should eq(["jwt_weak_secret"])

        hit = Gori::Store::RuleRef.new(Gori::Store::RuleScope::Project, 1_i64)
        rewritten = stored(store, bearer(weak), set, rewrite: Gori::Store::Rewrite.new([hit]))
        rewritten.row.rewritten?.should be_true
        probe_check(Rule.new, rewritten).should be_empty
      end
    end

    it "a JWT whose payload was altered after signing" do
      h, _, s = jwt("secret").split('.')
      forged = "#{h}.#{Gori::Cookie.b64url(%({"sub":"alice","role":"admin"}))}.#{s}"
      run(req_headers: bearer(forged)).should be_empty
    end

    it "a token longer than MAX_TOKEN" do
      long = jwt("secret", payload: %({"sub":"#{"a" * Rule::MAX_TOKEN}"}))
      long.bytesize.should be > Rule::MAX_TOKEN
      run(req_headers: bearer(long)).should be_empty
    end

    it "a cookie that merely looks dotted, coloned or dashed" do
      run(req_headers: "Cookie: _ga=GA1.2.123456789.1700000000; v=a.b.c; x=eyJ.eyJ.eyJ; d=a:b:c; r=abc--#{"0" * 40}\r\n")
        .should be_empty
      run(resp_head: "HTTP/1.1 200 OK\r\nSet-Cookie: s=eyJhIjoxfQ.ZXhh.short\r\n\r\n").should be_empty
    end

    it "verifies at most MAX_NEW_TOKENS unseen tokens per flow" do
      jar = (1..6).map { |i| "t#{i}=#{jwt("secret", payload: %({"n":#{i}}))}" }.join("; ")
      run(req_headers: "Cookie: #{jar}\r\n").size.should eq(Rule::MAX_NEW_TOKENS)
    end

    it "gives the cookies of Express a budget of their own" do
      strong = (1..Rule::MAX_CANDIDATES + 1).map { |i| "c#{i}=#{express("id#{i}", "9f2c7d41b6e85a03")}" }.join("; ")
      token = jwt("secret")
      run(req_headers: "Cookie: #{strong}; token=#{token}\r\n").map(&.code).should eq(["jwt_weak_secret"])
      run(req_headers: "Cookie: #{strong}\r\n#{bearer(token)}").map(&.code).should eq(["jwt_weak_secret"])
      weak = (1..6).map { |i| "c#{i}=#{express("id#{i}", "keyboard cat")}" }.join("; ")
      run(req_headers: "Cookie: #{weak}\r\n").size.should eq(Rule::MAX_NEW_TOKENS)
      run(req_headers: "Cookie: #{weak}; token=#{token}\r\n").map(&.code).tally.should eq({"cookie_weak_secret" => Rule::MAX_NEW_TOKENS, "jwt_weak_secret" => 1})
    end

    # The memo is observable through the budget: on the second sight of a flow the first two
    # verdicts are remembered, so the third token is verified too.
    it "remembers verdicts, so a token left over by the budget is verified on the next flow" do
      rule = Rule.new
      jar = (1..3).map { |i| "t#{i}=#{jwt("secret", payload: %({"n":#{i}}))}" }.join("; ")
      run(req_headers: "Cookie: #{jar}\r\n", rule: rule).size.should eq(2)
      run(req_headers: "Cookie: #{jar}\r\n", rule: rule).size.should eq(3)
    end

    it "reads at most MAX_CANDIDATES distinct values a flow" do
      rule = Rule.new
      toks = (1..Rule::MAX_CANDIDATES + 1).map { |i| jwt("secret", payload: %({"n":#{i}})) }
      toks.each { |t| run(req_headers: bearer(t), rule: rule).size.should eq(1) }
      jar = toks.map_with_index { |t, i| "t#{i}=#{t}" }.join("; ")
      run(req_headers: "Cookie: #{jar}\r\n", rule: rule).size.should eq(Rule::MAX_CANDIDATES)
      run(req_headers: "Cookie: a=#{toks[0]}; a=#{toks[0]}\r\n", rule: rule).size.should eq(1)
    end

    # A 60 KiB jar on the request and a response head full of candidate Set-Cookies: no request
    # scan may run per candidate on a flow with no hit.
    it "judges a full jar against a full Set-Cookie head quickly" do
      jar = (0...1500).map { |i| "k#{i}=#{"v" * 36}" }.join("; ")
      head = String.build do |io|
        io << "HTTP/1.1 401 Unauthorized\r\n"
        i = 0
        while io.bytesize < Gori::Proxy::Codec::Http1::MAX_HEAD_BYTES - 64
          io << "Set-Cookie: c" << i << "=eyJ" << i << "\r\n"
          i += 1
        end
        io << "\r\n"
      end
      with_store do |store|
        detail = probe_capture_flow(store, head, status: 401, req_headers: "Cookie: #{jar}\r\n")
        rule = Rule.new
        probe_check(rule, detail)
        elapsed = (1..3).min_of { Time.measure { probe_check(rule, detail).should be_empty } }
        elapsed.should be < 150.milliseconds # 4 ms, and over 5 s with a request scan per candidate
      end
    end

    # Every Set-Cookie carries an Expires: the expiry test may run only after a hit, never per
    # Set-Cookie line, whether the lines name other cookies or the request's own. Told by what
    # it allocates, over 2 MiB for the lines of a full head: the time it takes hardly shows.
    it "parses no Set-Cookie Expires on a flow whose request token does not verify" do
      {->(i : Int32) { "c#{i}" }, ->(_i : Int32) { "session" }}.each do |name|
        head = String.build do |io|
          io << "HTTP/1.1 200 OK\r\n"
          i = 0
          while io.bytesize < Gori::Proxy::Codec::Http1::MAX_HEAD_BYTES - 64
            io << "Set-Cookie: " << name.call(i) << "=v; Expires=0\r\n"
            i += 1
          end
          io << "\r\n"
        end
        with_store do |store|
          rule = Rule.new
          {"plain", flask("an-unlisted-secret")}.each do |value|
            detail = probe_capture_flow(store, head, req_headers: "Cookie: session=#{value}\r\n")
            probe_check(rule, detail).should be_empty
            ctx = Gori::Probe::Passive::Context.new(detail)
            ctx.req
            ctx.response
            acc = [] of Gori::Probe::Detection
            before = GC.stats.total_bytes
            rule.check(ctx, acc)
            (GC.stats.total_bytes - before).should be < 8 * 1024
            acc.should be_empty
          end
        end
      end
    end

    # A 60 KiB request body and a Set-Cookie token that verifies under no listed secret: the
    # request is read for the token only after a hit, so judging the flow allocates no copy of it.
    it "reads no request body for a Set-Cookie token that does not verify" do
      set = "HTTP/1.1 200 OK\r\nSet-Cookie: session=#{flask("an-unlisted-secret")}\r\n\r\n"
      with_store do |store|
        detail = stamped(Gori::FlowSource::Kind::Repeater).call(probe_capture_flow(store, set, method: "POST",
          req_headers: "Content-Type: application/x-www-form-urlencoded\r\n", req_body: "note=#{"x" * 60_000}"))
        rule = Rule.new
        probe_check(rule, detail).should be_empty
        ctx = Gori::Probe::Passive::Context.new(detail)
        ctx.req
        ctx.response
        acc = [] of Gori::Probe::Detection
        before = GC.stats.total_bytes
        rule.check(ctx, acc)
        (GC.stats.total_bytes - before).should be < 8 * 1024
        acc.should be_empty
      end
    end

    it "verifies a hostile jar of unseen tokens at the size cap quickly" do
      pad = "a" * 1400
      jar = (1..16).map { |i| "d#{i}=#{django("unlisted-#{i}", pad: pad)}" }
      jar.each(&.bytesize.should(be <= Rule::MAX_TOKEN + 4))
      jar.first.bytesize.should be > Rule::MAX_TOKEN - 200
      with_store do |store|
        detail = probe_capture_flow(store, RESP_200, req_headers: "Cookie: #{jar.join("; ")}\r\n")
        elapsed = Time.measure { probe_check(Rule.new, detail).should be_empty }
        elapsed.total_milliseconds.should be < 20.0
      end
    end
  end

  it "reads a JWT under any scheme spelling, without one, and after `Bearer ` in a cookie" do
    token = jwt("secret")
    {"Authorization: bearer #{token}", "Authorization: JWT #{token}", "Authorization: #{token}",
     "Cookie: access_token=\"Bearer #{token}\"", "Cookie: access_token=Bearer%20#{token}"}.each do |header|
      run(req_headers: "#{header}\r\n").map(&.code).should eq(["jwt_weak_secret"]), header.partition("eyJ")[0]
    end
    run(req_headers: "Authorization: bearer #{jwt("a-long-random-value-no-list-holds-91b7")}\r\n").should be_empty
  end

  it "tries the keys tutorials sign with, and a JWT sent as `Token`" do
    fastapi = "09d25e094faa6ca2556c818166b7a9563b93f7099f6f0f4caa6cf63b88e8d3e7"
    [fastapi, "changethis", "my_secret_key", "TOP_SECRET"].each do |key|
      run(req_headers: "Authorization: Token #{jwt(key)}\r\n").map(&.evidence).should eq(["Authorization: HS256"]), key
    end
  end

  it "tries the Flask documentation's keys, and those of two self-hosted chat front ends" do
    ["_5#y2L\"F4Q8z\n\xec]/", "A0Zr98j/3yX R~XHH!jmN]LWX/,?RT",
     "192b9bdd22ab9ed4d12e236c78afcb9a393ec15f71bbf5dc987d54727823bcbf"].each do |key|
      run(req_headers: "Cookie: session=#{flask(key)}\r\n").map(&.code).should eq(["cookie_weak_secret"]), key.scrub
    end
    ["16f8c0ef4a5d391b26034086c628469d3f9f497f08163ab9b40137092f2909ef", "t0p-s3cr3t", "bezkoder-secret-key",
     "a-string-secret-at-least-256-bits-long", # jwt.io's
     "DO NOT USE THIS VALUE, INSTEAD CREATE A COMPLEX SECRET AND KEEP IT SAFE OUTSIDE OF THE SOURCE CODE.",
     "abcdefghijklmnopqrstuvwxyz"].each do |key|
      run(req_headers: "Authorization: Bearer #{jwt(key)}\r\n").map(&.code).should eq(["jwt_weak_secret"]), key
    end
  end

  it "tries what a Base64-decoded default comes to, for a JWT" do
    decoded = ->(text : String) { String.new(Base64.decode(text)) }
    {decoded.call("SecretKey01234567890123456789012345678901234567890123456789012345678"),
     decoded.call("404E635266556A586E3272357538782F413F4428472B4B6250645367566B5970"),
     decoded.call("secr"), decoded.call("secret"), decoded.call("mySecretKey"),
     decoded.call("abcdefghijklmnopqrstuvwxyz")}.each do |key|
      run(req_headers: "Authorization: Bearer #{jwt(key, "HS512")}\r\n").map(&.evidence).should eq(["Authorization: HS512"]), key.to_slice.hexstring
      run(req_headers: "Cookie: session=#{flask(key)}\r\n").should be_empty
    end
  end
end
