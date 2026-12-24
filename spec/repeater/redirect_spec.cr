require "../spec_helper"

private alias RD = Gori::Repeater::Redirect

private def resp(status : Int32, *locations) : Gori::Proxy::Codec::RawResponse
  head = String.build do |io|
    io << "HTTP/1.1 " << status << " X\r\n"
    locations.each { |l| io << "Location: " << l << "\r\n" }
    io << "Content-Length: 0\r\n\r\n"
  end
  Gori::Proxy::Codec::Http1.parse_response_head(head.to_slice)
end

private def hop!(request : String, status : Int32, location : String, *, scheme = "http",
                 host = "a.test", port = 80, base : String? = nil) : RD::Hop
  r = RD.next_hop(request.to_slice, scheme, host, port, resp(status, location), base)
  r.should be_a(RD::Hop)
  r.as(RD::Hop)
end

private def refusal!(request : String, status : Int32, location : String, **opts) : RD::Refusal
  r = RD.next_hop(request.to_slice, "http", "a.test", 80, resp(status, location))
  r.should be_a(RD::Refusal)
  r.as(RD::Refusal)
end

private POST = "POST /login HTTP/1.1\r\nHost: a.test\r\nX-Trace: 1\r\nContent-Type: application/x-www-form-urlencoded\r\n" \
               "Content-Length: 7\r\nCookie: sid=1\r\nAuthorization: Bearer t\r\n\r\nuser=me"

describe Gori::Repeater::Redirect do
  describe "the method and body table" do
    it "turns a POST into a bodyless GET on 301/302 and drops only the body headers" do
      {301, 302}.each do |status|
        hop = hop!(POST, status, "/home")
        String.new(hop.request).should eq("GET /home HTTP/1.1\r\nHost: a.test\r\nX-Trace: 1\r\nCookie: sid=1\r\n" \
                                          "Authorization: Bearer t\r\n\r\n")
      end
    end

    it "keeps any other method and its body on 301/302" do
      put = "PUT /x HTTP/1.1\r\nHost: a.test\r\nContent-Length: 2\r\n\r\nhi"
      String.new(hop!(put, 302, "/y").request).should eq("PUT /y HTTP/1.1\r\nHost: a.test\r\nContent-Length: 2\r\n\r\nhi")
    end

    it "makes every 303 a bodyless GET, except that a HEAD stays a HEAD" do
      String.new(hop!(POST, 303, "/done").request).should start_with("GET /done HTTP/1.1\r\n")
      String.new(hop!(POST, 303, "/done").request).should_not contain("user=me")
      head = "HEAD /x HTTP/1.1\r\nHost: a.test\r\n\r\n"
      String.new(hop!(head, 303, "/y").request).should eq("HEAD /y HTTP/1.1\r\nHost: a.test\r\n\r\n")
    end

    it "keeps the method and the body byte-for-byte on 307/308" do
      {307, 308}.each do |status|
        String.new(hop!(POST, status, "/again").request).should eq(POST.sub("POST /login", "POST /again"))
      end
    end
  end

  describe "header carry-over" do
    it "keeps every other line verbatim, in order and spelling, with its own terminator" do
      req = "GET /a HTTP/1.1\nhost: a.test\nX-Odd:  spaced \r\nx-lower: v\n\n"
      String.new(hop!(req, 302, "/b").request).should eq("GET /b HTTP/1.1\nhost: a.test\nX-Odd:  spaced \r\nx-lower: v\n\n")
    end

    it "rewrites Host only when the authority moves" do
      req = "GET /a HTTP/1.1\r\nHOST: a.test\r\nAccept: */*\r\n\r\n"
      String.new(hop!(req, 302, "http://a.test/b").request).should contain("HOST: a.test\r\n")
      String.new(hop!(req, 302, "http://A.TEST:80/b").request).should contain("HOST: a.test\r\n")
      moved = hop!(req, 302, "http://b.test:8080/b")
      String.new(moved.request).should eq("GET /b HTTP/1.1\r\nHOST: b.test:8080\r\nAccept: */*\r\n\r\n")
      {moved.scheme, moved.host, moved.port}.should eq({"http", "b.test", 8080})
    end

    it "keeps an absolute-form request line absolute" do
      req = "GET http://a.test/a HTTP/1.1\r\nHost: a.test\r\n\r\n"
      String.new(hop!(req, 302, "/b").request).should start_with("GET http://a.test/b HTTP/1.1\r\n")
    end
  end

  describe "a hop that leaves the origin" do
    it "is followed without the credential headers, and names them" do
      req = "GET /a HTTP/1.1\r\nHost: a.test\r\ncookie: sid=1\r\nAuthorization: Basic x\r\n" \
            "Proxy-Authorization: Basic y\r\nX-Amz-Security-Token: t\r\nX-Keep: 1\r\n\r\n"
      hop = hop!(req, 302, "https://evil.test/x")
      hop.cross_origin.should be_true
      hop.credentials_kept.should be_false
      hop.dropped.should eq(["Cookie", "Authorization", "Proxy-Authorization", "X-Amz-Security-Token"])
      String.new(hop.request).should eq("GET /x HTTP/1.1\r\nHost: evil.test\r\nX-Keep: 1\r\n\r\n")
      hop.url.should eq("https://evil.test/x")
    end

    it "drops a folded continuation with the credential line it belongs to" do
      req = "GET /a HTTP/1.1\r\nHost: a.test\r\nCookie: a=1;\r\n b=2\r\nX: y\r\n\r\n"
      String.new(hop!(req, 302, "http://b.test/").request).should eq("GET / HTTP/1.1\r\nHost: b.test\r\nX: y\r\n\r\n")
    end

    it "keeps the credentials on an http to https upgrade of the same host on the default ports" do
      req = "GET /a HTTP/1.1\r\nHost: a.test\r\nCookie: sid=1\r\n\r\n"
      hop = hop!(req, 301, "https://a.test/a")
      hop.cross_origin.should be_true
      hop.credentials_kept.should be_true
      hop.dropped.should be_empty
      String.new(hop.request).should contain("Cookie: sid=1")
      {hop.scheme, hop.port}.should eq({"https", 443})
      # …but not to another port, or from https down to http.
      hop!(req, 301, "https://a.test:8443/a").credentials_kept.should be_false
      https = hop!(req, 301, "http://a.test/a", scheme: "https", port: 443)
      https.credentials_kept.should be_false
    end

    # Review finding 4: the upgrade is judged on the DIAL host, not the `Host` header's name.
    it "drops the credentials on an https upgrade that leaves a pinned address for the Host name" do
      req = "GET /a HTTP/1.1\r\nHost: shop.example.com\r\nCookie: s=1\r\n\r\n"
      hop = hop!(req, 301, "https://shop.example.com/", host: "10.0.0.5")
      {hop.scheme, hop.host, hop.port}.should eq({"https", "shop.example.com", 443})
      hop.credentials_kept.should be_false
      hop.dropped.should eq(["Cookie"])
      String.new(hop.request).should_not contain("Cookie")
    end

    # Review finding 6: a templated `Host` is compared by the value its env pass sends.
    it "reads the addressed authority off the expanded request and leaves a token Host line alone" do
      draft = "GET /a HTTP/1.1\r\nHost: $ENV.API\r\nCookie: s=1\r\n\r\n"
      sent = "GET /a HTTP/1.1\r\nHost: app.test:8080\r\nCookie: s=1\r\n\r\n"
      hop = RD.next_hop(draft.to_slice, "http", "10.0.0.5", 8080, resp(302, "http://app.test:8080/b"),
        expanded: sent.to_slice).as(RD::Hop)
      hop.cross_origin.should be_false
      hop.credentials_kept.should be_true
      {hop.host, hop.port}.should eq({"10.0.0.5", 8080})
      String.new(hop.request).should eq("GET /b HTTP/1.1\r\nHost: $ENV.API\r\nCookie: s=1\r\n\r\n")
    end

    it "reads the host the request addressed as the same origin on the dial port" do
      req = "GET /a HTTP/1.1\r\nHost: app.test:8080\r\nCookie: s=1\r\n\r\n"
      hop = hop!(req, 302, "http://APP.test:8080/b", host: "10.0.0.5", port: 8080)
      hop.cross_origin.should be_false
      {hop.host, hop.port}.should eq({"10.0.0.5", 8080})
      String.new(hop.request).should eq("GET /b HTTP/1.1\r\nHost: app.test:8080\r\nCookie: s=1\r\n\r\n")
    end
  end

  describe "the reference forms" do
    req = "GET /dir/page?x=1 HTTP/1.1\r\nHost: a.test\r\n\r\n"

    it "resolves relative references against the answered request" do
      hop!(req, 302, "next").target.should eq("/dir/next")
      hop!(req, 302, "?page=2").target.should eq("/dir/page?page=2")
      hop!(req, 302, "../up").target.should eq("/up")
      # against the WIRE's target when the surface names it
      hop!(req, 302, "next", base: "/other/x").target.should eq("/other/next")
    end

    # Review finding 7: a wire base is expanded text the hop's own seam would expand again.
    it "refuses a relative reference whose WIRE base carries token text, and allows the draft's own" do
      with_env_syntax(Gori::Env::Syntax::Namespaced) do
        tokened = "GET /a/$BIND.ID/page HTTP/1.1\r\nHost: a.test\r\n\r\n"
        r = RD.next_hop(tokened.to_slice, "http", "a.test", 80, resp(302, "next"), "/a/$BIND.ID/page")
        r.as(RD::Refusal).reason.should contain("expand")
        # No base: the target is the operator's draft path, theirs to resolve.
        hop!(tokened, 302, "next").target.should eq("/a/$BIND.ID/next")
      end
    end

    # Review finding 2: the request line is found as the codec finds it.
    it "keeps blank lines before the request line and rewrites the request line itself" do
      led = "\r\nGET /a HTTP/1.1\r\nHost: example.com\r\n\r\n"
      hop = hop!(led, 302, "/next", host: "example.com")
      String.new(hop.request).should eq("\r\nGET /next HTTP/1.1\r\nHost: example.com\r\n\r\n")
    end

    it "keeps a relative reference on the dial origin even when Host spells no port" do
      hop = hop!(req, 302, "next", port: 8080)
      {hop.cross_origin, hop.host, hop.port}.should eq({false, "a.test", 8080})
      String.new(hop.request).should contain("Host: a.test\r\n")
    end

    it "drops a fragment on every form" do
      hop!(req, 302, "/p#frag").target.should eq("/p")
      hop!(req, 302, "next#frag").target.should eq("/dir/next")
      hop!(req, 302, "http://b.test/q?z=1#f").target.should eq("/q?z=1")
    end

    it "reads a network-path reference as another authority under the request's scheme" do
      hop = hop!(req, 302, "//b.test:81/x")
      {hop.scheme, hop.host, hop.port, hop.target}.should eq({"http", "b.test", 81, "/x"})
      hop.cross_origin.should be_true
      same = hop!(req, 302, "//a.test/x")
      same.cross_origin.should be_false
    end

    it "brackets an IPv6 literal in Host and dials it bare" do
      hop = hop!(req, 302, "http://[::1]:8080/v6")
      {hop.host, hop.port}.should eq({"::1", 8080})
      String.new(hop.request).should contain("Host: [::1]:8080\r\n")
      hop.url.should eq("http://[::1]:8080/v6")
    end

    it "treats a scheme and host in another case, and a spelled default port, as the same origin" do
      hop!(req, 302, "HTTP://A.Test:80/x").cross_origin.should be_false
    end
  end

  describe "refusals" do
    req = "GET / HTTP/1.1\r\nHost: a.test\r\n\r\n"

    it "refuses a redirect without a Location, or with two" do
      RD.next_hop(req.to_slice, "http", "a.test", 80, resp(302)).as(RD::Refusal).reason.should contain("no Location")
      RD.next_hop(req.to_slice, "http", "a.test", 80, resp(302, "/a", "/b")).as(RD::Refusal).reason.should contain("2 Location")
    end

    it "is not a redirect at all for a non-3xx or an unfollowed 3xx" do
      RD.next_hop(req.to_slice, "http", "a.test", 80, resp(200, "/a")).should be_nil
      RD.next_hop(req.to_slice, "http", "a.test", 80, resp(304, "/a")).should be_nil
    end

    it "refuses a non-http(s) scheme and an unparsable Location" do
      refusal!(req, 302, "javascript:alert(1)").reason.should contain("not http or https")
      refusal!(req, 302, "ftp://b.test/x").reason.should contain("\"ftp\"")
      refusal!(req, 302, "http://b.test:99999/").reason.should_not be_empty
    end

    it "refuses a target that would frame rather than repairing it" do
      refusal!(req, 302, "/a b").reason.should contain("whitespace or control")
      refusal!(req, 302, "/a\nGET /smuggled HTTP/1.1").reason.should contain("whitespace or control")
      refusal!(req, 302, "http://b.test/a\tb").reason.should contain("whitespace or control")
    end

    it "refuses a Location carrying text a send seam would expand" do
      refusal!(req, 302, "/next?k=$SECRET").reason.should contain("expand")
      with_env_syntax(Gori::Env::Syntax::Namespaced) do
        refusal!(req, 302, "/next?k=$ENV.SECRET").reason.should contain("expand")
        refusal!(req, 302, "/n?$BIND.TOKEN").reason.should contain("expand")
        refusal!(req, 302, "/n?$$ENV.X").reason.should contain("expand")
        # Not a token under the namespaced grammar: OData's `$filter` is followed.
        hop!(req, 302, "/odata?$filter=x").target.should eq("/odata?$filter=x")
      end
      refusal!(req, 302, "/a§b§").reason.should contain("expand")
    end

    # `refusal!` passes no wire base, as the Repeater tab does: its hop is a draft that expands.
    it "refuses a host that is token text only once it is percent-decoded" do
      with_env_syntax(Gori::Env::Syntax::Namespaced) do
        ["http://%24ENV.SECRET.evil.test/x", "https://%24ENV%2ESECRET.evil.test/x", "//%24GEN.TOTP.evil.test/x",
         "http://%24BIND.TOKEN.evil.test/", "http://%24%24ENV.SECRET.evil.test/"].each do |loc|
          refusal!(req, 302, loc).reason.should contain("expand"), loc
        end
        hop!(req, 302, "http://%62.test/x").host.should eq("b.test")
      end
      refusal!(req, 302, "http://%24SECRET.evil.test/x").reason.should contain("expand")
      refusal!(req, 302, "http://%C2%A7a%C2%A7.evil.test/x").reason.should contain("expand")
    end

    it "reads the operator's own token prefix in a decoded host" do
      Gori::Settings.env_prefix = "@@"
      begin
        with_env_syntax(Gori::Env::Syntax::Namespaced) do
          refusal!(req, 302, "http://%40%40ENV.SECRET.evil.test/x").reason.should_not be_empty
        end
        Gori::Settings.env_prefix = "~~"
        with_env_syntax(Gori::Env::Syntax::Namespaced) do
          refusal!(req, 302, "http://%7E%7EENV.SECRET.evil.test/x").reason.should contain("expand")
        end
      ensure
        Gori::Settings.env_prefix = "$"
      end
    end

    it "refuses a decoded host that is more than a host" do
      ["http://b.test%2Fx.a.test/", "http://a.test%40b.test/", "http://b.test%3Fx/", "http://b.test%23x/",
       "http://b.test%5Cx/", "http://b%20c.test/", "http://b.test%3A80.a.test/", "http://%2524ENV.X/"].each do |loc|
        refusal!(req, 302, loc).reason.should contain("not a plain host"), loc
      end
    end
  end
end
