require "../spec_helper"

private alias FieldSandbox = Gori::Proxy::FieldSandbox
private alias Field = Gori::Proxy::H2::HPACK::Field

private def fields(*pairs : {String, String}) : Array(Field)
  pairs.map { |(name, value)| Field.new(name, value) }.to_a
end

private def request(path : String, authority : String? = "acme.test", method : String = "GET") : Array(Field)
  list = [Field.new(":method", method), Field.new(":scheme", "https")]
  list << Field.new(":authority", authority) if authority
  list << Field.new(":path", path)
  list
end

# A sandboxed interceptor whose scope is the one `include` string given.
private def with_sandbox(include_string : String, &)
  with_store do |store|
    scope = Gori::Scope.load(store)
    scope.add("include", "string", include_string)
    scope.enable_sandbox
    yield Gori::Interceptor.new(scope)
  end
end

# The one home of the field-section sandbox judgement (#825): `H2::StreamGate` and
# `H3::Exchange` both ask it, so HTTP/2 and HTTP/3 cannot disagree about which URL a stream
# names. The h2 gate's own specs pin the behaviour through the gate; these pin the module.
describe Gori::Proxy::FieldSandbox do
  describe ".blocked_url" do
    it "allows a request inside the scope and names the one outside it" do
      with_sandbox("https://acme.test/app") do |ic|
        FieldSandbox.blocked_url(ic, request("/app/x"), "https", "acme.test", 443).should be_nil
        FieldSandbox.blocked_url(ic, request("/admin"), "https", "acme.test", 443)
          .should eq({"https", "acme.test", "/admin"})
      end
    end

    # A client may reuse one connection for any origin its certificate covers (RFC 9113
    # §9.1.1, RFC 9114 §3.3), so the stream's authority and the connection's host can differ
    # — and picking either one is picking which half to leak.
    it "tests the stream's authority and the connection's host, and either refusal refuses" do
      with_sandbox("https://acme.test/") do |ic|
        # claims the in-scope name on a connection that goes somewhere else
        FieldSandbox.blocked_url(ic, request("/x"), "https", "evil.test", 443)
          .should eq({"https", "acme.test", "/x"})
        # a coalesced stream to somewhere else on an in-scope connection
        FieldSandbox.blocked_url(ic, request("/x", authority: "evil.test"), "https", "acme.test", 443)
          .should eq({"https", "evil.test", "/x"})
      end
    end

    it "treats a different port as a different origin" do
      with_sandbox("https://acme.test:8443/") do |ic|
        FieldSandbox.blocked_url(ic, request("/x", authority: "acme.test:8443"), "https", "acme.test", 8443).should be_nil
        FieldSandbox.blocked_url(ic, request("/x", authority: "acme.test:8443"), "https", "acme.test", 443)
          .should_not be_nil
      end
    end

    it "falls back to Host, then to the connection, when there is no :authority" do
      with_sandbox("https://acme.test/") do |ic|
        FieldSandbox.blocked_url(ic, request("/x", authority: nil) + fields({"host", "evil.test"}),
          "https", "acme.test", 443).should eq({"https", "evil.test", "/x"})
        FieldSandbox.blocked_url(ic, request("/x", authority: nil), "https", "acme.test", 443).should be_nil
      end
    end

    # `Url.request_url` returns an absolute-form target verbatim, so a peer spelling `:path`
    # as a full URL would otherwise choose the string the gate evaluates.
    it "judges an absolute-form :path by the names gori knows, not the one it spells" do
      with_sandbox("https://acme.test/") do |ic|
        FieldSandbox.blocked_url(ic, request("https://acme.test/x", authority: "evil.test"),
          "https", "evil.test", 443).should_not be_nil
      end
    end

    it "uses the transport's scheme, never the peer's :scheme" do
      with_sandbox("https://acme.test/") do |ic|
        spoofed = fields({":method", "GET"}, {":scheme", "http"}, {":authority", "acme.test"}, {":path", "/x"})
        FieldSandbox.blocked_url(ic, spoofed, "https", "acme.test", 443).should be_nil
      end
    end
  end

  describe ".malformed?" do
    it "is false for an ordinary request" do
      FieldSandbox.malformed?(request("/x"), 443).should be_false
    end

    it "is true when a pseudo-header the URL is built from appears twice" do
      twice = request("/x") + fields({":path", "/y"})
      FieldSandbox.malformed?(twice, 443).should be_true
      FieldSandbox.malformed?(request("/x") + fields({":authority", "evil.test"}), 443).should be_true
    end

    it "is true when :authority and Host name different origins" do
      FieldSandbox.malformed?(request("/x") + fields({"host", "evil.test"}), 443).should be_true
      # the same origin spelled with its default port is not a conflict
      FieldSandbox.malformed?(request("/x") + fields({"host", "acme.test:443"}), 443).should be_false
    end
  end
end
