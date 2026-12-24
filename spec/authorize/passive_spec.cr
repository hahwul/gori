require "../spec_helper"
require "../../src/gori/authorize/passive"

private alias Passive = Gori::Authorize::Passive
private alias Identity = Gori::Authorize::Identity

private def detail(method = "GET", target = "/orders", headers = "Cookie: session=A\r\n",
                   state = Gori::Store::FlowState::Complete,
                   short_circuited = false) : Gori::Store::FlowDetail
  row = Gori::Store::FlowRow.new(1_i64, 0_i64, "https", method, "h.test", 443, target,
    200, 100_i64, state, 50_i64, 1_i64, "text/html", short_circuited)
  head = "#{method} #{target} HTTP/1.1\r\nHost: h.test\r\n#{headers}\r\n".to_slice
  Gori::Store::FlowDetail.new(row, "HTTP/1.1", head, nil, nil, nil)
end

private def asset(target : String, type : String, header : String) : Bool
  row = Gori::Store::FlowRow.new(1_i64, 0_i64, "https", "GET", "h.test", 443, target,
    200, 100_i64, Gori::Store::FlowState::Complete, 50_i64, 1_i64, type)
  head = "HTTP/1.1 200 OK\r\nContent-Type: #{type}\r\n#{header}\r\n\r\n".to_slice
  Passive.nothing_private?(Gori::Store::FlowDetail.new(row, "HTTP/1.1", "GET #{target} HTTP/1.1\r\n\r\n".to_slice, nil, head, nil))
end

# The shipped default set: as-captured plus an anonymous identity that strips the session.
private def defaults : Array(Identity)
  [
    Identity.as_captured("as-captured"),
    Identity.new("anonymous", remove_headers: ["Cookie", "Authorization"]),
  ]
end

describe Gori::Authorize::Passive do
  describe ".skip_reason" do
    it "takes a safe request an identity would actually change" do
      Passive.skip_reason(detail, defaults).should be_nil
    end

    # THE regression that made this mode look broken. On a site the operator is not logged
    # into, the old "does it carry a Cookie?" test skipped everything and said nothing. The
    # question that matters is whether any identity CHANGES the request — and a session the
    # operator configures answers it immediately.
    describe "when no identity would change the request" do
      it "skips it, because every trial would send identical bytes" do
        d = detail(headers: "") # nothing to strip
        Passive.skip_reason(d, defaults).should eq(:no_effect)
      end

      # Left in, those rows read `⚠ same` — a finding manufactured out of nothing, on every
      # public page of the site.
      it "is what keeps a public site from lighting up as a bypass on every page" do
        Passive.skip_reason(detail(headers: "Accept: */*\r\n"), defaults).should_not be_nil
      end

      it "takes the same request once an identity SETS a session" do
        with_low_priv = defaults + [Identity.new("low-priv", set_headers: [{"Cookie", "session=USER"}])]
        Passive.skip_reason(detail(headers: ""), with_low_priv).should be_nil
      end

      it "skips when only the baseline exists — there is nothing to compare against" do
        Passive.skip_reason(detail, [Identity.as_captured]).should eq(:no_effect)
      end

      # An API authenticating through a header the old heuristic never listed.
      it "takes an X-Api-Key request when an identity replaces that header" do
        ids = defaults + [Identity.new("other-key", set_headers: [{"X-Api-Key", "k2"}])]
        Passive.skip_reason(detail(headers: "X-Api-Key: k1\r\n"), ids).should be_nil
      end
    end

    # Unattended replay of a state-changing request runs its side effect again, once per
    # identity, with nobody there to decide that is acceptable.
    it "skips methods that are not safe to repeat unattended" do
      %w[POST PUT PATCH DELETE].each do |m|
        Passive.skip_reason(detail(method: m), defaults).should eq(:unsafe_method)
      end
      %w[GET HEAD OPTIONS].each do |m|
        Passive.skip_reason(detail(method: m), defaults).should be_nil
      end
    end

    it "skips a flow that never completed" do
      Passive.skip_reason(detail(state: Gori::Store::FlowState::Error), defaults).should eq(:incomplete)
      Passive.skip_reason(detail(state: Gori::Store::FlowState::Pending), defaults).should eq(:incomplete)
    end

    it "skips a response gori fabricated itself" do
      Passive.skip_reason(detail(short_circuited: true), defaults).should eq(:short_circuited)
    end

    it "is case-insensitive about the header an identity strips" do
      Passive.skip_reason(detail(headers: "cookie: s=1\r\n"), defaults).should be_nil
    end
  end

  # A GET that ends the session it is sent with, so every later request is judged without one.
  it "skips a sign-out unless a person asked for it" do
    %w[/logout /account/sign_out /Logoff.aspx /signOut/ /index.php?action=logout&x=1 /?logout].each do |target|
      Passive.skip_reason(detail(target: target), defaults).should eq(:ends_session)
      Passive.manual_skip_reason(detail(target: target), defaults).should be_nil
    end
    Passive.manual_skip_reason(detail(target: "/logout", headers: ""), defaults).should eq(:no_effect)
    %w[/logout-events /logout/history /orders?q=how+to+logout /audit?event=logout /x?logout=0].each do |target|
      Passive.skip_reason(detail(target: target), defaults).should be_nil
    end
  end

  describe ".nothing_private?" do
    it "is a file the response itself says is shared" do
      asset("/app.css", "text/css", "Last-Modified: x").should be_true
      asset("/app.js?v=2", "application/javascript; charset=utf-8", "Cache-Control: max-age=600").should be_true
      asset("/a.woff2", "font/woff2", "Last-Modified: x").should be_true
      asset("/logo.png", "image/png", "Cache-Control: public, max-age=600").should be_true
      asset("/favicon.ico", "text/html", "X-A: 1").should be_true
    end

    # Any of these can hold one user's data, or be kept from another user.
    it "is not one that could be somebody's" do
      asset("/uploads/42.png", "image/png", "Last-Modified: x").should be_false
      asset("/uploads/42.png", "image/png", "Cache-Control: private, max-age=600").should be_false
      asset("/me.js", "application/javascript", "ETag: \"a\"").should be_false
      asset("/me.js", "application/javascript", "Cache-Control: public\r\nVary: Accept, Cookie").should be_false
      asset("/me.js", "application/javascript", "Last-Modified: x\r\nSet-Cookie: a=b").should be_false
      asset("/me.js", "application/javascript", "Cache-Control: public\r\nVary: Accept\r\nVary: Cookie").should be_false
      asset("/me.js?callback=f", "application/javascript", "Cache-Control: public").should be_false
      asset("/me.js", "application/json", "Cache-Control: public").should be_false
      asset("/users/favicon.ico", "text/html", "X-A: 1").should be_false
      asset("/orders", "text/html", "Cache-Control: public").should be_false
    end

    it "is a preflight, and not another OPTIONS" do
      Passive.nothing_private?(detail("OPTIONS", headers: "Access-Control-Request-Method: PUT\r\n")).should be_true
      Passive.nothing_private?(detail("OPTIONS")).should be_false
    end

    it "is asked by passive replay, after what a flow cannot be replayed for" do
      set = [Identity.as_captured, Identity.new("user", set_headers: [{"Cookie", "s=B"}])]
      Passive.passive_skip_reason(detail(target: "/robots.txt"), set).should eq(:nothing_private)
      Passive.passive_skip_reason(detail("POST", "/robots.txt"), set).should eq(:unsafe_method)
      Passive.manual_skip_reason(detail(target: "/robots.txt"), set).should be_nil
    end
  end

  # Every refusal has to be sayable, or the tab can only show a number.
  it "labels every reason it can report" do
    {:no_effect, :unsafe_method, :ends_session, :nothing_private, :incomplete, :short_circuited, :out_of_scope, :duplicate}.each do |r|
      Passive.reason_label(r).should_not be_empty
      Passive.reason_label(r).should_not eq(r.to_s) # a real sentence, not the symbol
    end
  end

  # `any_identity_changes?` compares the RESOLVED overlays, and resolution used to run through
  # `Authorize.resolve` — the SEND seam's door, which reports every `$NAME` a slot header will
  # ship literally so a run summary can say the identity went out unauthenticated. This is a
  # PREDICATE: it decides whether to replay at all, applies nothing to any wire, and runs on
  # every flow the passive watcher looks at. Recording there put "session values went out
  # LITERALLY … their responses are NOT evidence about the identity they name"
  # (`CLI::Run.unbound_overlay_note`) into the summary of a run that DECLINED the flow and sent
  # nothing at all — the report inventing the requests it is warning about.
  describe "the unbound-overlay report" do
    it "is not written by the predicate that only decides whether to replay" do
      Gori::Env.take_unbound_overlay # drain whatever an earlier example left
      # The canonical two-slot setup with NOTHING bound: both `$SESSION`s ship literally, so
      # both identities resolve to the same bytes and the flow is DECLINED as `:no_effect` —
      # nothing is sent, by construction.
      ids = [
        Identity.new("admin", set_headers: [{"Cookie", "sid=$SESSION"}], baseline: true,
          rules: ["SESSION"]),
        Identity.new("victim", set_headers: [{"Cookie", "sid=$SESSION"}], rules: ["SESSION"]),
      ]
      Passive.skip_reason(detail, ids).should eq(:no_effect)
      Gori::Env.take_unbound_overlay.should be_empty
    end

    # …and the seam that DOES put bytes on a wire still reports, so the fix above cannot be
    # mistaken for switching the mechanism off.
    it "is still written by the send seam's resolve" do
      Gori::Env.take_unbound_overlay
      id = Identity.new("admin", set_headers: [{"Authorization", "Bearer $SESSION"}],
        rules: ["SESSION"])
      Gori::Authorize.resolve(id, Gori::Env::Generation.new)
      Gori::Env.take_unbound_overlay.map(&.[1]).should eq(["SESSION"])
    end

    # The half a NAMESPACED install needs, and the one whose absence reads as `enforced`.
    # `--identities FILE` and MCP `create_session_slot` are doors no migration reaches, so a BARE
    # `$SESSION` lands in a slot header the namespaced reader does not look at: those eight
    # characters go out verbatim, the origin's 401 is indistinguishable from anonymous, and the row
    # aggregates as the target holding.
    it "reports a BARE $SESSION under the namespaced grammar, which nothing will ever resolve" do
      with_env_syntax(Gori::Env::Syntax::Namespaced) do
        Gori::Env.take_unbound_overlay
        id = Identity.new("admin", set_headers: [{"Authorization", "Bearer $SESSION"}],
          rules: ["SESSION"])
        Gori::Authorize.resolve(id, Gori::Env::Generation.new)
        Gori::Env.take_unbound_overlay.should eq([{"admin", "SESSION"}])
      end
    end
  end

  # Passive sees a NEW flow per page load, so a flow-id key would add a row every time the
  # browser refetches — the queue would become a traffic log.
  describe ".key" do
    it "keys on the endpoint, so repeat visits do not requeue it" do
      Passive.key(detail).should eq(Passive.key(detail))
    end

    it "separates different resources and different methods" do
      Passive.key(detail(target: "/orders?id=1")).should_not eq(Passive.key(detail(target: "/orders?id=2")))
      Passive.key(detail(method: "GET")).should_not eq(Passive.key(detail(method: "HEAD")))
    end
  end
end
