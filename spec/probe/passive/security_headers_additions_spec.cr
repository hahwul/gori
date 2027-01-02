require "../../spec_helper"

# --- file-local harness (mirrors spec/probe/passive/jwt_spec.cr's private with_store/capture_flow) ---

private def capture_flow(store, resp_head : String = "HTTP/1.1 200 OK\r\n\r\n", *,
                         scheme = "https", host = "acme.test", target = "/", status = 200,
                         content_type : String? = "text/html", body : String? = nil,
                         method = "GET", req_headers = "", version = "HTTP/1.1") : Gori::Store::FlowDetail
  head = String.build do |io|
    io << method << " " << target << " HTTP/1.1\r\nHost: " << host << "\r\n" << req_headers << "\r\n"
  end
  req = Gori::Store::CapturedRequest.new(
    created_at: 1_000_i64, scheme: scheme, host: host, port: scheme == "https" ? 443 : 80,
    method: method, target: target, http_version: version, head: head.to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy)
  id = store.insert_flow(req)
  store.update_response(Gori::Store::CapturedResponse.new(
    flow_id: id, status: status, head: resp_head.to_slice, body: body.try(&.to_slice),
    reason: "OK", content_type: content_type, duration_us: 1_i64))
  store.get_flow(id).not_nil!
end

# Only the SecurityHeaders rule's detections, taken straight off the rule (not the whole
# registry) so an unrelated rule's code can never satisfy or spoil an assertion here.
private def sec(store, **kw) : Array(Gori::Probe::Detection)
  detail = capture_flow(store, **kw)
  acc = [] of Gori::Probe::Detection
  Gori::Probe::Passive::SecurityHeaders.new.check(Gori::Probe::Passive::Context.new(detail), acc)
  acc
end

private def codes(dets) : Array(String)
  dets.map(&.code)
end

describe Gori::Probe::Passive::SecurityHeaders do
  describe "Strict-Transport-Security parsing" do
    it "matches the exact max-age directive and its whole decimal value" do
      with_store do |store|
        valid = "HTTP/1.1 200 OK\r\n" \
                "Strict-Transport-Security: x-max-age=0; max-age=31536000\r\n\r\n"
        codes(sec(store, resp_head: valid)).should_not contain("missing_hsts")

        trailing = "HTTP/1.1 200 OK\r\n" \
                   "Strict-Transport-Security: max-age=31536000junk\r\n\r\n"
        codes(sec(store, resp_head: trailing)).should contain("missing_hsts")
      end
    end

    it "rejects duplicate max-age directives but accepts a wholly quoted decimal" do
      with_store do |store|
        duplicate = "HTTP/1.1 200 OK\r\n" \
                    "Strict-Transport-Security: max-age=31536000; max-age=60\r\n\r\n"
        codes(sec(store, resp_head: duplicate)).should contain("missing_hsts")

        quoted = "HTTP/1.1 200 OK\r\n" \
                 "Strict-Transport-Security: includeSubDomains; max-age=\"31536000\"\r\n\r\n"
        codes(sec(store, resp_head: quoted)).should_not contain("missing_hsts")
      end
    end
  end

  describe "HSTS on an IP-literal host" do
    # RFC 6797 §8.1: the UA never notes an IP literal as a Known HSTS Host, so an internal
    # appliance on `https://10.20.0.15` cannot be helped by the header it lacks.
    it "does not report missing HSTS on an IPv4 or IPv6 literal, but still on a name" do
      with_store do |store|
        bare = "HTTP/1.1 200 OK\r\n\r\n"
        codes(sec(store, resp_head: bare, host: "10.20.0.15")).should_not contain("missing_hsts")
        codes(sec(store, resp_head: bare, host: "2001:db8::5")).should_not contain("missing_hsts")
        codes(sec(store, resp_head: bare, host: "[2001:db8::5]")).should_not contain("missing_hsts")
        codes(sec(store, resp_head: bare, host: "intranet.acme.test")).should contain("missing_hsts")
      end
    end
  end

  describe "X-Frame-Options and X-Content-Type-Options lists" do
    # IIS with the header set both in applicationHost.config and the site's web.config, or nginx
    # `add_header` in front of an app that sets it too, folds the duplicate into one field.
    it "accepts a doubled protective value folded into one field" do
      with_store do |store|
        doubled = "HTTP/1.1 200 OK\r\nX-Frame-Options: SAMEORIGIN, SAMEORIGIN\r\n" \
                  "X-Content-Type-Options: nosniff, nosniff\r\n\r\n"
        found = codes(sec(store, resp_head: doubled))
        found.should_not contain("missing_x_frame_options")
        found.should_not contain("missing_x_content_type_options")
      end
    end

    # The browser reads the FIRST nosniff member and the whole XFO set, not the last field line.
    # PHP answers a beacon with `text/html` and nothing in it, and in chunks no length says so.
    it "asks no headers of an answer that has no page" do
      with_store do |store|
        named = ->(headers : String, body : String?) { codes(sec(store, resp_head: "HTTP/1.1 200 OK\r\n#{headers}\r\n", body: body)).includes?("missing_csp") }
        chunked = "Transfer-Encoding: chunked\r\n"
        named.call(chunked, "0\r\n\r\n").should be_false
        named.call(chunked, "2\r\n\n\n\r\n0\r\n\r\n").should be_false
        named.call(chunked, "8\r\n<p>x</p>\r\n0\r\n\r\n").should be_true
        named.call("Content-Length: 0\r\n", nil).should be_false
        sec(store, resp_head: "HTTP/2 200\r\n\r\n", version: "HTTP/2").map(&.code).should_not contain("missing_csp")
        # Nothing says the body was empty: it may only not have been recorded.
        named.call("", nil).should be_true
        named.call("Content-Length: 7\r\n", nil).should be_true
      end
    end

    it "judges every field line, not only the last one" do
      with_store do |store|
        first_wins = "HTTP/1.1 200 OK\r\nX-Content-Type-Options: nosniff\r\nX-Content-Type-Options: none\r\n\r\n"
        codes(sec(store, resp_head: first_wins)).should_not contain("missing_x_content_type_options")
        late = "HTTP/1.1 200 OK\r\nX-Content-Type-Options: none\r\nX-Content-Type-Options: nosniff\r\n\r\n"
        codes(sec(store, resp_head: late)).should contain("missing_x_content_type_options")

        # Two distinct values that include neither deny, sameorigin nor allowall allow framing.
        open = "HTTP/1.1 200 OK\r\nX-Frame-Options: ALLOW-FROM https://a.test\r\nX-Frame-Options: bogus\r\n\r\n"
        codes(sec(store, resp_head: open)).should contain("missing_x_frame_options")
        mixed = "HTTP/1.1 200 OK\r\nX-Frame-Options: SAMEORIGIN\r\nX-Frame-Options: ALLOW-FROM https://a.test\r\n\r\n"
        codes(sec(store, resp_head: mixed)).should_not contain("missing_x_frame_options")
      end
    end
  end

  describe "CSP delivered by <meta http-equiv>" do
    html_head = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n"

    # A static site on a host that sets no response headers (GitHub Pages, an S3 bucket) ships its
    # policy in the document head, and the browser enforces it like the header.
    it "treats a head meta policy as an enforced CSP" do
      with_store do |store|
        page = %(<!doctype html><html><head><meta charset="utf-8">) +
               %(<meta http-equiv="Content-Security-Policy" content="default-src 'self'; base-uri 'self'">) +
               %(<title>Docs</title></head><body><h1>Docs</h1></body></html>)
        found = codes(sec(store, resp_head: html_head, body: page))
        found.should_not contain("missing_csp")
        found.should_not contain("weak_csp")

        trailing = %(<html><head><meta http-equiv="Content-Security-Policy" content="default-src 'self'; base-uri 'self';"></head><body></body></html>)
        codes(sec(store, resp_head: html_head, body: trailing)).should_not contain("missing_csp")

        weak = %(<html><head><meta http-equiv='content-security-policy' content="script-src * 'unsafe-inline' 'unsafe-eval'; base-uri 'none'"></head><body></body></html>)
        codes(sec(store, resp_head: html_head, body: weak)).should contain("weak_csp")
      end
    end

    it "does not enforce a meta policy that is commented out" do
      with_store do |store|
        page = %(<html><head><!-- <meta http-equiv="Content-Security-Policy" content="default-src 'self'"> --></head><body>x</body></html>)
        codes(sec(store, resp_head: html_head, body: page)).should contain("missing_csp")
      end
    end

    it "ignores frame-ancestors in a meta policy and a meta tag outside the head" do
      with_store do |store|
        framing = %(<html><head><meta http-equiv="Content-Security-Policy" content="default-src 'self'; frame-ancestors 'none'"></head><body></body></html>)
        codes(sec(store, resp_head: html_head, body: framing)).should contain("missing_x_frame_options")

        in_body = %(<html><head><title>x</title></head><body><meta http-equiv="Content-Security-Policy" content="default-src 'self'"></body></html>)
        codes(sec(store, resp_head: html_head, body: in_body)).should contain("missing_csp")
      end
    end
  end

  describe "Referrer-Policy fallback lists" do
    it "judges the last recognised token instead of every token in the list" do
      with_store do |store|
        safe = "HTTP/1.1 200 OK\r\n" \
               "Referrer-Policy: unsafe-url, strict-origin-when-cross-origin\r\n\r\n"
        codes(sec(store, resp_head: safe)).should_not contain("weak_referrer_policy")

        weak = "HTTP/1.1 200 OK\r\n" \
               "Referrer-Policy: strict-origin, unknown-future-policy, unsafe-url\r\n\r\n"
        codes(sec(store, resp_head: weak)).should contain("weak_referrer_policy")
      end
    end

    it "combines repeated fields in wire order" do
      with_store do |store|
        safe = "HTTP/1.1 200 OK\r\nReferrer-Policy: unsafe-url\r\n" \
               "Referrer-Policy: no-referrer\r\n\r\n"
        codes(sec(store, resp_head: safe)).should_not contain("weak_referrer_policy")

        weak = "HTTP/1.1 200 OK\r\nReferrer-Policy: strict-origin\r\n" \
               "Referrer-Policy: unsafe-url\r\n\r\n"
        codes(sec(store, resp_head: weak)).should contain("weak_referrer_policy")
      end
    end

    # A static host that sets no headers leaves the policy to the page.
    it "reads the page's own <meta name=referrer> where there is no header" do
      with_store do |store|
        found = ->(meta : String) {
          codes(sec(store, resp_head: "HTTP/1.1 200 OK\r\n\r\n", body: "<html><head>#{meta}</head><body>x</body></html>"))
            .select(&.in?("missing_referrer_policy", "weak_referrer_policy"))
        }
        found.call(%(<meta name="referrer" content="no-referrer">)).should be_empty
        found.call(%(<META content='never' name=referrer>)).should be_empty
        found.call(%(<meta name="referrer" content="always">)).should eq(["weak_referrer_policy"])
        # As a minifier leaves it.
        ["<meta name=referrer content=origin>", "<meta content=no-referrer name=referrer />"].each { |meta| found.call(meta).should be_empty, meta }
        found.call("<meta content=always name=referrer>").should eq(["weak_referrer_policy"])
        found.call("<meta name=referrer data-content=origin>").should eq(["missing_referrer_policy"])
        ["", %(<meta name="referrer" content="whatever">), %(<!-- <meta name="referrer" content="no-referrer"> -->),
         %(<meta name="twitter:referrer" content="no-referrer">)].each do |meta|
          found.call(meta).should eq(["missing_referrer_policy"]), meta
        end
        strict = "HTTP/1.1 200 OK\r\nReferrer-Policy: same-origin\r\n\r\n"
        codes(sec(store, resp_head: strict, body: %(<head><meta name="referrer" content="always"></head>)))
          .should_not contain("weak_referrer_policy") # the header is there, and stricter
      end
    end

    it "treats a present field with no recognised policy as ineffective" do
      with_store do |store|
        invalid = "HTTP/1.1 200 OK\r\nReferrer-Policy: unsafe-url-ish, future-policy\r\n\r\n"
        found = codes(sec(store, resp_head: invalid))
        found.should contain("missing_referrer_policy")
        found.should_not contain("weak_referrer_policy")
      end
    end
  end

  describe "an error answer" do
    # nginx leaves `add_header` out of a 4xx or 5xx that does not say `always`.
    it "says nothing about the host's HSTS, unless it has one" do
      with_store do |store|
        codes(sec(store, resp_head: "HTTP/1.1 404 Not Found\r\n\r\n", status: 404)).should_not contain("missing_hsts")
        codes(sec(store, resp_head: "HTTP/1.1 502 Bad Gateway\r\n\r\n", status: 502)).should_not contain("missing_hsts")
        off = "HTTP/1.1 404 Not Found\r\nStrict-Transport-Security: max-age=0\r\n\r\n"
        codes(sec(store, resp_head: off, status: 404)).should contain("missing_hsts")
        codes(sec(store, resp_head: "HTTP/1.1 302 Found\r\n\r\n", status: 302)).should contain("missing_hsts")
      end
    end

    it "is no document when an image, a script or an XHR asked for it" do
      with_store do |store|
        head = "HTTP/1.1 404 Not Found\r\nContent-Type: text/html\r\n\r\n"
        at = ->(dest : String) { codes(sec(store, resp_head: head, status: 404, body: "<h1>404</h1>", req_headers: dest)) }
        at.call("").should contain("missing_csp")
        at.call("Sec-Fetch-Dest: document\r\n").should contain("missing_csp")
        at.call("Sec-Fetch-Dest: iframe\r\n").should contain("missing_csp")
        {"image", "script", "empty"}.each { |dest| at.call("Sec-Fetch-Dest: #{dest}\r\n").should be_empty }
        # A 200 of the same kind can still be opened by itself.
        codes(sec(store, body: "<p>part</p>", req_headers: "Sec-Fetch-Dest: empty\r\n")).should contain("missing_csp")
      end
    end
  end

  describe "missing_coop" do
    it "is not asked of a page over plain http, where the browser ignores the header" do
      with_store { |store| codes(sec(store, scheme: "http")).should_not contain("missing_coop") }
    end

    it "flags an HTML 200 with no Cross-Origin-Opener-Policy" do
      with_store do |store|
        dets = sec(store)
        codes(dets).should contain("missing_coop")
        d = dets.find { |x| x.code == "missing_coop" }.not_nil!
        d.title.should eq("Missing Cross-Origin-Opener-Policy")
        d.severity.should eq(Gori::Store::Severity::Info)
        d.category.should eq(Gori::Probe::Category::HEADERS)
      end
    end

    it "does not flag when Cross-Origin-Opener-Policy: same-origin is set" do
      with_store do |store|
        head = "HTTP/1.1 200 OK\r\nCross-Origin-Opener-Policy: same-origin\r\n\r\n"
        codes(sec(store, resp_head: head)).should_not contain("missing_coop")
      end
    end

    it "treats any COOP value as present (unsafe-none is the default, not a finding)" do
      with_store do |store|
        head = "HTTP/1.1 200 OK\r\nCross-Origin-Opener-Policy: unsafe-none\r\n\r\n"
        codes(sec(store, resp_head: head)).should_not contain("missing_coop")
      end
    end

    it "does not flag a missing COEP/CORP on their own" do
      with_store do |store|
        head = "HTTP/1.1 200 OK\r\nCross-Origin-Opener-Policy: same-origin\r\n\r\n"
        codes(sec(store, resp_head: head)).each do |c|
          c.should_not contain("coep")
          c.should_not contain("corp")
        end
      end
    end
  end

  it "says what makes a policy weak, however late in it that stands" do
    with_store do |store|
      evidence = ->(policy : String) do
        sec(store, resp_head: "HTTP/1.1 200 OK\r\nContent-Security-Policy: #{policy}\r\n\r\n")
          .find(&.code.==("weak_csp")).try(&.evidence)
      end
      long = "default-src 'self'; base-uri 'self'; font-src 'self' https: data:; form-action 'self'; script-src 'self' "
      evidence.call("#{long}'unsafe-inline'").should eq("allows inline scripts · #{long[0, 80]}")
      evidence.call("script-src https: 'unsafe-eval'").should eq("allows 'unsafe-eval' + scripts from any host · script-src https: 'unsafe-eval'")
      evidence.call("#{long}'nonce-abc'").should be_nil
    end
  end

  describe "csp_missing_base_uri" do
    # `default-src 'none'` is what Express answers its own 404 with.
    it "does not flag a policy that admits no script" do
      with_store do |store|
        ["default-src 'none'", "default-src 'none'; sandbox", "script-src 'none'", "default-src 'self'; script-src 'none'",
         "object-src 'none'; frame-ancestors 'self'"].each do |policy|
          head = "HTTP/1.1 404 Not Found\r\nContent-Security-Policy: #{policy}\r\n\r\n"
          codes(sec(store, resp_head: head)).should_not contain("csp_missing_base_uri"), policy
        end
        ["default-src 'none'; script-src 'self'", "script-src 'none'; script-src-elem 'nonce-abc'"].each do |policy|
          head = "HTTP/1.1 200 OK\r\nContent-Security-Policy: #{policy}\r\n\r\n"
          codes(sec(store, resp_head: head)).should contain("csp_missing_base_uri"), policy
        end
      end
    end

    it "flags an enforcing CSP that has no base-uri directive" do
      with_store do |store|
        head = "HTTP/1.1 200 OK\r\nContent-Security-Policy: default-src 'self'\r\n\r\n"
        dets = sec(store, resp_head: head)
        codes(dets).should contain("csp_missing_base_uri")
        d = dets.find { |x| x.code == "csp_missing_base_uri" }.not_nil!
        d.title.should eq("CSP without base-uri (base-tag hijacking)")
        d.severity.should eq(Gori::Store::Severity::Low)
        d.category.should eq(Gori::Probe::Category::HEADERS)
      end
    end

    it "does not flag a CSP that declares base-uri 'self'" do
      with_store do |store|
        head = "HTTP/1.1 200 OK\r\n" \
               "Content-Security-Policy: default-src 'self'; base-uri 'self'\r\n\r\n"
        codes(sec(store, resp_head: head)).should_not contain("csp_missing_base_uri")
      end
    end

    it "matches base-uri case-insensitively (parse_csp downcases directive names)" do
      with_store do |store|
        head = "HTTP/1.1 200 OK\r\n" \
               "Content-Security-Policy: default-src 'self'; BASE-URI 'none'\r\n\r\n"
        codes(sec(store, resp_head: head)).should_not contain("csp_missing_base_uri")
      end
    end

    it "does not fire when no CSP is present at all (missing_csp covers that)" do
      with_store do |store|
        dets = sec(store)
        codes(dets).should contain("missing_csp")
        codes(dets).should_not contain("csp_missing_base_uri")
      end
    end

    it "does not fire on a report-only-only response" do
      with_store do |store|
        head = "HTTP/1.1 200 OK\r\n" \
               "Content-Security-Policy-Report-Only: default-src 'self'\r\n\r\n"
        dets = sec(store, resp_head: head)
        codes(dets).should contain("csp_report_only")
        codes(dets).should_not contain("csp_missing_base_uri")
      end
    end

    it "still fires when the enforcing CSP is also weak (both codes, independent axes)" do
      with_store do |store|
        head = "HTTP/1.1 200 OK\r\n" \
               "Content-Security-Policy: default-src 'self' 'unsafe-inline'\r\n\r\n"
        c = codes(sec(store, resp_head: head))
        c.should contain("weak_csp")
        c.should contain("csp_missing_base_uri")
      end
    end

    it "does not fire on a transport/frame-only CSP (no script source to bypass)" do
      with_store do |store|
        head = "HTTP/1.1 200 OK\r\n" \
               "Content-Security-Policy: upgrade-insecure-requests; frame-ancestors 'none'\r\n\r\n"
        # No script-src/default-src/object-src allowlist for a rebased <base> to walk around, so
        # base-uri is moot — CSP Evaluator only flags the gap in that context.
        codes(sec(store, resp_head: head)).should_not contain("csp_missing_base_uri")
      end
    end
  end

  describe "document gating" do
    it "emits neither code on a 3xx redirect (never rendered)" do
      with_store do |store|
        head = "HTTP/1.1 302 Found\r\nLocation: /login\r\n\r\n"
        c = codes(sec(store, resp_head: head, status: 302))
        c.should_not contain("missing_coop")
        c.should_not contain("csp_missing_base_uri")
      end
    end

    it "emits neither code on a non-HTML response" do
      with_store do |store|
        head = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n"
        c = codes(sec(store, resp_head: head, content_type: "application/json"))
        c.should_not contain("missing_coop")
        c.should_not contain("csp_missing_base_uri")
      end
    end

    it "still emits both on a 4xx error page (a rendered document)" do
      with_store do |store|
        head = "HTTP/1.1 404 Not Found\r\nContent-Security-Policy: default-src 'self'\r\n\r\n"
        c = codes(sec(store, resp_head: head, status: 404))
        c.should contain("missing_coop")
        c.should contain("csp_missing_base_uri")
      end
    end
  end

  # A browser enforces every CSP field, and repeated Permissions-Policy lines are one list:
  # reading only the last field judged an app+proxy header pair by its weakest half.
  describe "repeated policy fields" do
    it "judges CSP and framing across every Content-Security-Policy field" do
      with_store do |store|
        head = "HTTP/1.1 200 OK\r\n" \
               "Content-Security-Policy: default-src 'self'; frame-ancestors 'none'; base-uri 'self'\r\n" \
               "Content-Security-Policy: upgrade-insecure-requests\r\n\r\n"
        c = codes(sec(store, resp_head: head))
        c.should_not contain("weak_csp")
        c.should_not contain("missing_x_frame_options")
        c.should_not contain("csp_missing_base_uri")
      end
    end

    it "still flags weak_csp when every CSP field is weak" do
      with_store do |store|
        head = "HTTP/1.1 200 OK\r\n" \
               "Content-Security-Policy: script-src 'unsafe-eval'\r\n" \
               "Content-Security-Policy: upgrade-insecure-requests\r\n\r\n"
        codes(sec(store, resp_head: head)).should contain("weak_csp")
      end
    end

    it "reads a weak feature from any Permissions-Policy field" do
      with_store do |store|
        head = "HTTP/1.1 200 OK\r\nPermissions-Policy: camera=*\r\nPermissions-Policy: geolocation=()\r\n\r\n"
        dets = sec(store, resp_head: head)
        dets.find(&.code.==("weak_permissions_policy")).not_nil!.evidence.should eq("camera")
      end
    end
  end

  describe "CSP3 script capabilities" do
    it "uses element and attribute directives before their fallbacks" do
      with_store do |store|
        [
          "default-src 'none'; script-src-elem https:",
          "default-src 'none'; script-src-elem 'unsafe-inline'",
          "default-src 'none'; script-src-attr 'unsafe-inline'",
          "default-src 'unsafe-inline'; script-src-elem 'none'",
        ].each do |policy|
          head = "HTTP/1.1 200 OK\r\nContent-Security-Policy: #{policy}\r\n\r\n"
          codes(sec(store, resp_head: head)).should contain("weak_csp"), policy
        end

        [
          "script-src https: 'unsafe-inline'; script-src-elem 'self'; script-src-attr 'none'",
          "script-src https: 'unsafe-inline'; script-src-elem; script-src-attr",
          "default-src 'none'; script-src-elem 'unsafe-inline' 'nonce-abc'; script-src-attr 'unsafe-inline' 'strict-dynamic'",
          "default-src 'none'; script-src-attr https: data:",
        ].each do |policy|
          head = "HTTP/1.1 200 OK\r\nContent-Security-Policy: #{policy}\r\n\r\n"
          codes(sec(store, resp_head: head)).should_not contain("weak_csp"), policy
        end
      end
    end

    it "evaluates unsafe-eval using the page-wide script policy" do
      with_store do |store|
        narrow = "script-src-elem 'self'; script-src-attr 'none'"
        weak = "HTTP/1.1 200 OK\r\nContent-Security-Policy: default-src 'unsafe-eval'; #{narrow}\r\n\r\n"
        codes(sec(store, resp_head: weak)).should contain("weak_csp")

        safe = "HTTP/1.1 200 OK\r\nContent-Security-Policy: default-src 'none'; " \
               "script-src-elem 'self' 'unsafe-eval'; script-src-attr 'unsafe-eval'\r\n\r\n"
        codes(sec(store, resp_head: safe)).should_not contain("weak_csp")
      end
    end

    it "finds only capabilities allowed by every policy in either header representation" do
      with_store do |store|
        [", ", "\r\nContent-Security-Policy: "].each do |separator|
          [
            {"script-src 'unsafe-eval'", "script-src 'unsafe-inline'"},
            {"default-src 'none'; script-src-elem https:", "default-src 'none'; script-src-elem data:"},
            {"script-src *; object-src 'none'", "script-src 'none'"},
            {"default-src 'none'; script-src-elem 'unsafe-inline'", "default-src 'none'; script-src-attr 'unsafe-inline'"},
          ].each do |(first, second)|
            head = "HTTP/1.1 200 OK\r\nContent-Security-Policy: #{first}#{separator}#{second}\r\n\r\n"
            codes(sec(store, resp_head: head)).should_not contain("weak_csp"), head
          end

          shared = "HTTP/1.1 200 OK\r\nContent-Security-Policy: default-src 'none'; script-src-elem http:" \
                   "#{separator}default-src 'none'; script-src-elem https:\r\n\r\n"
          codes(sec(store, resp_head: shared)).should contain("weak_csp")
        end
      end
    end

    it "ignores report-only fields when checking effective script behavior" do
      with_store do |store|
        report_only = "HTTP/1.1 200 OK\r\nContent-Security-Policy-Report-Only: script-src *\r\n\r\n"
        found = codes(sec(store, resp_head: report_only))
        found.should contain("csp_report_only")
        found.should_not contain("weak_csp")

        enforce = "HTTP/1.1 200 OK\r\nContent-Security-Policy: default-src 'none'; script-src-attr 'unsafe-inline'\r\n" \
                  "Content-Security-Policy-Report-Only: default-src 'none'\r\n\r\n"
        codes(sec(store, resp_head: enforce)).should contain("weak_csp")
      end
    end

    it "honors an enforcing sandbox's script restriction" do
      with_store do |store|
        policy = "default-src 'none'; script-src-elem 'unsafe-inline'"
        enforce = "HTTP/1.1 200 OK\r\nContent-Security-Policy: #{policy}"
        codes(sec(store, resp_head: "#{enforce}; sandbox allow-same-origin\r\n\r\n")).should_not contain("weak_csp")
        codes(sec(store, resp_head: "#{enforce}, , sandbox\r\n\r\n")).should_not contain("weak_csp")
        codes(sec(store, resp_head: "#{enforce}; sandbox allow-scripts\r\n\r\n")).should contain("weak_csp")
        codes(sec(store, resp_head: "#{enforce}\r\nContent-Security-Policy-Report-Only: sandbox\r\n\r\n")).should contain("weak_csp")
      end
    end

    it "ignores a non-ASCII directive without discarding the rest of the policy" do
      with_store do |store|
        head = "HTTP/1.1 200 OK\r\nContent-Security-Policy: default-src 'none'; "
        ["✦", String.new(Bytes[255])].each do |non_ascii|
          malformed = "#{head}script-src-elem https: #{non_ascii}\r\n\r\n"
          codes(sec(store, resp_head: malformed)).should_not contain("weak_csp")
        end

        valid = "#{head}script-src-elem https:; ignored ✦\r\n\r\n"
        codes(sec(store, resp_head: valid)).should contain("weak_csp")
      end
    end

    it "checks the script element allowlist for a missing base-uri" do
      with_store do |store|
        head = "HTTP/1.1 200 OK\r\nContent-Security-Policy: script-src-elem 'self'\r\n\r\n"
        codes(sec(store, resp_head: head)).should contain("csp_missing_base_uri")

        restricted = "HTTP/1.1 200 OK\r\nContent-Security-Policy: script-src-elem 'self', " \
                     "base-uri 'none'; frame-ancestors 'none'\r\n\r\n"
        found = codes(sec(store, resp_head: restricted))
        found.should_not contain("csp_missing_base_uri")
        found.should_not contain("missing_x_frame_options")
      end
    end
  end

  it "surfaces both new codes through the registered Passive.analyze pipeline" do
    with_store do |store|
      detail = capture_flow(store, resp_head: "HTTP/1.1 200 OK\r\nContent-Security-Policy: default-src 'self'\r\n\r\n")
      c = Gori::Probe::Passive.analyze(detail).map(&.code)
      c.should contain("missing_coop")
      c.should contain("csp_missing_base_uri")
    end
  end

  it "lets frame-ancestors decide over X-Frame-Options, as a browser does" do
    with_store do |store|
      framed = ->(headers : String) do
        sec(store, resp_head: "HTTP/1.1 200 OK\r\n#{headers}\r\n\r\n").select(&.code.==("missing_x_frame_options"))
      end
      {"*", "https:", "'self' https://*"}.each do |open|
        hit = framed.call("X-Frame-Options: SAMEORIGIN\r\nContent-Security-Policy: frame-ancestors #{open}")
        hit.size.should eq(1), open
        hit.first.evidence.not_nil!.should contain("frame-ancestors")
      end
      framed.call("X-Frame-Options: SAMEORIGIN\r\nContent-Security-Policy: frame-ancestors 'self'").should be_empty
      framed.call("X-Frame-Options: SAMEORIGIN\r\nContent-Security-Policy: script-src 'self'").should be_empty
      framed.call("X-Frame-Options: SAMEORIGIN\r\nContent-Security-Policy-Report-Only: frame-ancestors *").should be_empty
      framed.call("Content-Security-Policy: frame-ancestors *\r\nContent-Security-Policy: frame-ancestors 'none'").should be_empty
    end
  end

  it "reads `https://*` in script-src as any host" do
    with_store do |store|
      weak = ->(src : String) { codes(sec(store, resp_head: "HTTP/1.1 200 OK\r\nContent-Security-Policy: script-src #{src}\r\n\r\n")).includes?("weak_csp") }
      weak.call("https://*").should be_true
      weak.call("https://*.acme.test").should be_false
    end
  end

  it "reads a host wildcard with a port as every host" do
    with_store do |store|
      ["https://*:*", "*:443", "*:*", "HTTP://*:8080"].each do |source|
        csp = sec(store, body: "<html>", resp_head: "HTTP/1.1 200 OK\r\nContent-Security-Policy: script-src #{source}; base-uri 'none'\r\n\r\n")
        csp.map(&.code).should contain("weak_csp"), source
      end
      ["https://*.acme.test:443", "https://cdn.test:*", "'self'"].each do |source|
        csp = sec(store, body: "<html>", resp_head: "HTTP/1.1 200 OK\r\nContent-Security-Policy: script-src #{source}; base-uri 'none'\r\n\r\n")
        csp.map(&.code).should_not contain("weak_csp"), source
      end
    end
  end

  it "reads an empty frame-ancestors as 'none'" do
    with_store do |store|
      framed = ->(list : String) { sec(store, body: "<html>", resp_head: "HTTP/1.1 200 OK\r\nContent-Security-Policy: frame-ancestors#{list}\r\n\r\n").map(&.code) }
      framed.call("").should_not contain("missing_x_frame_options")
      framed.call(" *:*").should contain("missing_x_frame_options")
    end
  end

  it "asks nothing of a download, or of a page that no one sees" do
    with_store do |store|
      page = ->(fetch : String, head : String) { sec(store, body: "<html>", req_headers: fetch, resp_head: "HTTP/1.1 200 OK\r\n#{head}\r\n").map(&.code) }
      page.call("", "").should contain("missing_csp")
      page.call("", "Content-Disposition: attachment; filename=a.html\r\n").should_not contain("missing_csp")
      page.call("Sec-Fetch-Dest: image\r\n", "").should_not contain("missing_csp")
      page.call("Sec-Fetch-Dest: script\r\n", "").should_not contain("missing_csp")
      page.call("Sec-Fetch-Dest: iframe\r\n", "").should contain("missing_csp")
      page.call("Sec-Fetch-Dest: empty\r\n", "").should contain("missing_csp") # PJAX
    end
  end

  # The browser enforces both.
  it "reads the policy a page adds to a weak one of the header" do
    with_store do |store|
      codes = ->(meta : String) {
        sec(store, body: %(<html><head>#{meta}</head>),
          resp_head: "HTTP/1.1 200 OK\r\nContent-Security-Policy: frame-ancestors 'self'\r\n\r\n").map(&.code)
      }
      codes.call("").should contain("weak_csp")
      codes.call(%(<meta http-equiv="Content-Security-Policy" content="script-src 'self'; base-uri 'none'">)).should_not contain("weak_csp")
      codes.call(%(<meta http-equiv="Content-Security-Policy" content="script-src * 'unsafe-inline'">)).should contain("weak_csp")
    end
  end

  it "takes a nonce that was never filled in for none" do
    with_store do |store|
      codes = ->(nonce : String) {
        sec(store, body: "<html>", resp_head: "HTTP/1.1 200 OK\r\nContent-Security-Policy: script-src 'unsafe-inline' 'nonce-#{nonce}'; base-uri 'none'\r\n\r\n").map(&.code)
      }
      codes.call("").should contain("weak_csp")
      codes.call("r4nd0m").should_not contain("weak_csp")
    end
  end

  it "finds the wildcard of a Permissions-Policy beside other origins and in front of a parameter" do
    with_store do |store|
      codes = ->(value : String) { sec(store, body: "<html>", resp_head: "HTTP/1.1 200 OK\r\nPermissions-Policy: #{value}\r\n\r\n").map(&.code) }
      wide = codes.call("camera=*") - codes.call("camera=()")
      wide.size.should eq(1)
      {"camera=(self *)", "camera=(* \"https://a.test\")", "camera=*;report-to=x"}.each { |value| codes.call(value).should contain(wide[0]), value }
      {"camera=(self \"https://*.a.test\")", "camera=self;report-to=x"}.each { |value| codes.call(value).should_not contain(wide[0]), value }
    end
  end

  it "sets a weak header against a policy of the page's own only where a browser reads one" do
    with_store do |store|
      meta = %(<meta http-equiv="Content-Security-Policy" content="script-src 'self'; base-uri 'none'">)
      codes = ->(html : String) {
        sec(store, body: html, resp_head: "HTTP/1.1 200 OK\r\nContent-Security-Policy: script-src * 'unsafe-inline'\r\n\r\n").map(&.code)
      }
      {
        "<html><head><title>x</title>#{meta}</head><body></body></html>", "<!DOCTYPE HTML><HTML><HEAD><STYLE>a{}</STYLE>#{meta}</HEAD></HTML>",
        "<html><head><meta name=\"description\" content=\"one<br>two <script>\"></div>#{meta}</head></html>",
      }.each { |html| codes.call(html).should_not contain("weak_csp"), html }
      {
        "<html><head><script>var t='#{meta}'</script></head></html>", "<html><head><noscript>#{meta}</noscript></head></html>",
        "<html><p>x</p>#{meta}</html>", "<html><head></head><body>#{meta}</body></html>",
      }.each { |html| codes.call(html).should contain("weak_csp"), html }
    end
  end

  it "asks no page's headers of an answer to a script without a tag in it" do
    with_store do |store|
      codes = ->(body : String, dest : String) do
        sec(store, body: body, resp_head: "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n",
          req_headers: "Sec-Fetch-Dest: #{dest}\r\n").map(&.code)
      end
      {"success", %({"a":"b < c"}), "1|2"}.each { |body| codes.call(body, "empty").should_not contain("missing_csp"), body }
      {"<li>one</li>", "<!-- none -->", "</div>"}.each { |body| codes.call(body, "empty").should contain("missing_csp"), body }
      codes.call("success", "document").should contain("missing_csp")
      codes.call("<p>hi</p>", "track").should_not contain("missing_csp")
    end
  end

  it "leaves the framing of a page that another site has in a frame" do
    with_store do |store|
      codes = ->(dest : String, site : String) do
        sec(store, body: "<p>hi</p>", resp_head: "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n",
          req_headers: "Sec-Fetch-Dest: #{dest}\r\nSec-Fetch-Site: #{site}\r\n").map(&.code) & ["missing_csp", "missing_x_frame_options", "missing_coop"]
      end
      codes.call("iframe", "cross-site").should eq(["missing_csp"])
      codes.call("iframe", "same-origin").should eq(["missing_csp", "missing_x_frame_options"])
      codes.call("document", "cross-site").sort.should eq(["missing_coop", "missing_csp", "missing_x_frame_options"])
      # Two headers that contradict each other are a mistake there as well.
      sec(store, body: "<p>hi</p>", req_headers: "Sec-Fetch-Dest: iframe\r\nSec-Fetch-Site: cross-site\r\n",
        resp_head: "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nX-Frame-Options: DENY\r\nContent-Security-Policy: frame-ancestors *\r\n\r\n")
        .map(&.code).should contain("missing_x_frame_options")
    end
  end
end
