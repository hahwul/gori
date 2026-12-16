require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/probe_sim_origin"

# Round 3 review of `oauth_redirect_uri`. Each example is named for the claim it tests and
# FAILS against the branch under review; see the review report for how sure each expectation is.

private alias A = Gori::Probe::Active
private ID    = "oauth_redirect_uri"
private QUERY = "response_type=code&client_id=app1&redirect_uri=https%3A%2F%2Fapp.acme.com%2Fcb&state=xyz"
private AS    = Gori::Fuzz::Origin.new("https", "auth.acme.com", 443)

private def sent_uri(req : String) : String
  query = req.lines.first.split(' ')[1].partition('?')[2]
  URI::Params.parse(query)["redirect_uri"]? || ""
end

private def auth_flow(store, location : String, req_headers : String)
  probe_capture_flow(store, "HTTP/1.1 302 Found\r\nLocation: #{location}\r\n\r\n", host: "auth.acme.com",
    target: "/oauth2/authorize?#{QUERY}", status: 302, req_headers: req_headers, content_type: nil)
end

describe "review r3: oauth_redirect_uri" do
  # The first authorization request of a browse has no session at the authorization server, so
  # the answer is a redirect to the login page; after the login the browser is sent back to the
  # SAME endpoint with the same client_id and now gets the code. Spring Authorization Server
  # (302 /login, then the saved request), Ory Hydra (`/oauth2/auth` again with a
  # `login_verifier`), Doorkeeper behind Devise and django-oauth-toolkit all work this way (from
  # knowledge of each). The gate is "the capture answered 3xx", so the session-less capture is
  # probed, both legs come back as the login redirect, and the dedup key (endpoint + client_id)
  # is spent: the capture that could have shown the bug is never probed.
  it "FN: the login-redirect capture does not spend the endpoint's probe before the signed-in capture arrives" do
    with_store do |store|
      # Never checks redirect_uri; wants a session before it redirects anywhere.
      server = ->(req : String) {
        if req.includes?("\r\nCookie: sid=")
          {"302 Found", "Location: #{sent_uri(req)}?code=SECRETCODE&state=xyz\r\n", ""}
        else
          {"302 Found", "Location: /login\r\n", ""}
        end
      }
      anonymous = auth_flow(store, "/login", "")
      signed_in = auth_flow(store, "https://app.acme.com/cb?code=REALCODE&state=xyz", "Cookie: sid=abc123\r\n")
      # Control: probed on its own, the signed-in capture shows the bug.
      probe_run_only(ID, signed_in, ProbeSimOrigin.new(server, AS)).map(&.severity).should eq([Gori::Store::Severity::High])

      origin = ProbeSimOrigin.new(server, AS)
      seen = Set(String).new
      probe_run_only(ID, anonymous, origin, seen: seen).should be_empty
      spent = origin.wire.size
      probe_run_only(ID, signed_in, origin, seen: seen).map(&.code).should eq(["oauth_redirect_unchecked"])
      # A capture whose redirect never reached the registered redirect_uri has nothing to compare.
      spent.should eq(0)
    end
  end

  # Question 3, and a duplicate. `open_redirect` (default ON, not part of this branch) already
  # gates on this exact capture: a 3xx whose Location host is the host of a query parameter's
  # value. It swaps `redirect_uri` for its own foreign host and rates a followed redirect High
  # whether or not a code rides along.
  describe "against the tool's own open_redirect on the same captured authorization request" do
    it "consistency: an error-only redirect is rated as open_redirect rates the same answer" do
      with_store do |store|
        error_only = ->(req : String) { {"302 Found", "Location: #{sent_uri(req)}?error=invalid_scope&state=xyz\r\n", ""} }
        d = auth_flow(store, "https://app.acme.com/cb?code=REALCODE&state=xyz", "Cookie: sid=abc123\r\n")
        generic = probe_run_only("open_redirect", d, ProbeSimOrigin.new(error_only, AS))
        oauth = probe_run_only(ID, d, ProbeSimOrigin.new(error_only, AS))
        generic.size.should eq(1)
        oauth.size.should eq(1)
        oauth.first.severity.should eq(generic.first.severity)
      end
    end

    it "cost: a foreign-host redirect_uri is sent once per authorization endpoint, not once per rule" do
      with_store do |store|
        exact = ->(req : String) {
          sent_uri(req) == "https://app.acme.com/cb" ? {"302 Found", "Location: https://app.acme.com/cb?code=C\r\n", ""} : {"400 Bad Request", "", "redirect_uri mismatch"}
        }
        d = auth_flow(store, "https://app.acme.com/cb?code=REALCODE&state=xyz", "Cookie: sid=abc123\r\n")
        origin = ProbeSimOrigin.new(exact, AS)
        probe_run_only("open_redirect", d, origin)
        probe_run_only(ID, d, origin)
        foreign = origin.wire.count { |w| (URI.parse(sent_uri(w)).host || "").ends_with?("-probe.example") }
        foreign.should eq(1)
      end
    end

    it "reporting: a server that follows any redirect_uri with a code is one finding, not two" do
      with_store do |store|
        follows = ->(req : String) { {"302 Found", "Location: #{sent_uri(req)}?code=SECRETCODE&state=xyz\r\n", ""} }
        d = auth_flow(store, "https://app.acme.com/cb?code=REALCODE&state=xyz", "Cookie: sid=abc123\r\n")
        dets = probe_run_only("open_redirect", d, ProbeSimOrigin.new(follows, AS)) +
               probe_run_only(ID, d, ProbeSimOrigin.new(follows, AS))
        dets.map(&.code).should eq(["oauth_redirect_unchecked"])
      end
    end
  end

  # `delivered` splits the Location on every `?`, `#` and `&`. A client reads the query as
  # `&`-separated pairs after the FIRST `?`, so both of these are error-only redirects (Low by
  # the rule's own table) that it reports as a credential sent to a foreign host (High). Both
  # server shapes are GUESSES: the URL reading is certain, a server that emits them is not.
  describe "what counts as a delivered credential (guessed server shapes)" do
    it "FP (severity): a `code` the registered redirect_uri's own query already carried was not issued by the server" do
      with_store do |store|
        query = "response_type=code&client_id=app1&redirect_uri=https%3A%2F%2Fapp.acme.com%2Fcb%3Fcode%3Dinvite42"
        d = probe_capture_flow(store, "HTTP/1.1 302 Found\r\nLocation: https://app.acme.com/cb?code=invite42&code=REAL\r\n\r\n",
          host: "auth.acme.com", target: "/oauth2/authorize?#{query}", status: 302, req_headers: "Cookie: sid=abc123\r\n", content_type: nil)
        refuses = ->(req : String) { {"302 Found", "Location: #{sent_uri(req)}&error=access_denied\r\n", ""} }
        dets = probe_run_only(ID, d, ProbeSimOrigin.new(refuses, AS))
        dets.map(&.severity).should eq([Gori::Store::Severity::Low])
      end
    end

    it "FP (severity): `?code=` inside an error_uri value is not a `code` parameter" do
      with_store do |store|
        d = auth_flow(store, "https://app.acme.com/cb?code=REALCODE&state=xyz", "Cookie: sid=abc123\r\n")
        refuses = ->(req : String) {
          {"302 Found", "Location: #{sent_uri(req)}?error=invalid_request&error_uri=https://auth.acme.com/help?code=E42\r\n", ""}
        }
        dets = probe_run_only(ID, d, ProbeSimOrigin.new(refuses, AS))
        dets.map(&.severity).should eq([Gori::Store::Severity::Low])
      end
    end
  end
end
