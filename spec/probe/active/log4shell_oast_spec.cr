require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/probe_sim_origin"

private alias A = Gori::Probe::Active
private ID = "log4shell_oast"

private class DnsMinter < Gori::Probe::OutOfBand::Minter
  getter minted = 0

  def initialize(@payload = "c58bduhe008dovpvhvugcd8xjuyyyyyyn.oast.fun")
  end

  def mint : {String, String, Int64}?
    @minted += 1
    {@payload, @payload.split('/').last.split('.').first, 9_i64}
  end
end

# What a lookup-evaluating logger does with the probe bytes: `${::-c}` becomes `c`, then the
# `jndi:ldap://` target is the host it contacts.
private def evaluated_hosts(wire : String) : Array(String)
  wire.gsub(/\$\{::-(.)\}/) { $1 }.scan(/\$\{jndi:ldap:\/\/([^\/}]+)\//).map(&.[1])
end

private def page(store, method = "GET", target = "/", host = "acme.test")
  probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", method: method, target: target, host: host,
    req_headers: "User-Agent: Mozilla/5.0\r\nAccept: */*\r\n")
end

describe A::Log4ShellOast do
  rule = A::Log4ShellOast.new
  host = "c58bduhe008dovpvhvugcd8xjuyyyyyyn.oast.fun"

  it "plants one lookup per origin that only an evaluating logger turns into the token host" do
    with_store do |store|
      minter = DnsMinter.new
      planted = [] of Gori::Probe::OutOfBand::Candidate
      origin = ProbeSimOrigin.new(->(_req : String) { {"200 OK", "", "ok"} })
      dets = A.analyze(page(store), outbound: ungated_outbound, overrides: nil, backend: origin,
        opts: A::Options.new(oob: minter),
        disabled: A::RULES.map(&.info.id).to_set - Gori::Probe::DEFAULT_DISABLED_RULES - Set{ID},
        on_oob: ->(_id : String, c : Gori::Probe::OutOfBand::Candidate) { planted << c; nil })
      dets.should be_empty
      origin.wire.size.should eq(1)
      wire = origin.wire.first
      wire.should_not contain(host)
      evaluated_hosts(wire).should eq([host, host, host])
      %w[User-Agent Referer X-Api-Version].each { |h| wire.should contain("#{h}: ${jndi:ldap://") }
      wire.should_not contain("Mozilla")
      planted.size.should eq(1)
      planted.first.code.should eq(ID)
      planted.first.token.should eq(host.split('.').first)
      planted.first.severity.should eq(Gori::Store::Severity::High)
    end
  end

  it "takes the host of a URL-minting provider's payload" do
    with_store do |store|
      plan = rule.plan(page(store), A::Options.new(oob: DnsMinter.new("https://webhook.example/abcd1234"))).not_nil!
      evaluated_hosts(String.new(plan.request)).first.should eq("webhook.example")
    end
  end

  it "is inert without an OAST listener" do
    with_store do |store|
      rule.dedup_key(page(store)).should be_nil
      rule.plan(page(store)).should be_nil
    end
  end

  it "re-sends only safe methods unless unsafe is allowed" do
    with_store do |store|
      post = page(store, method: "POST")
      minter = DnsMinter.new
      rule.dedup_key(post, A::Options.new(oob: minter)).should be_nil
      rule.plan(post, A::Options.new(oob: minter)).should be_nil
      minter.minted.should eq(0)
      rule.plan(post, A::Options.new(allow_unsafe: true, oob: minter)).should_not be_nil
    end
  end

  it "keys one probe per origin" do
    with_store do |store|
      opts = A::Options.new(oob: DnsMinter.new)
      a = page(store, target: "/a?x=1")
      key = rule.dedup_key(a, opts).not_nil!
      key.should eq("#{ID}|https://acme.test:443")
      key.should eq(rule.plan(a, opts).not_nil!.dedup_key)
      rule.dedup_key(page(store, target: "/b"), opts).should eq(key)
      rule.dedup_key(page(store, host: "api.acme.test"), opts).should_not eq(key)
    end
  end

  # The first flow speaks for the origin, and a page load begins with its files.
  it "leaves the origin's turn to a flow that a handler answered" do
    with_store do |store|
      opts = A::Options.new(oob: DnsMinter.new)
      script = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/static/app.js?v=3", content_type: "application/javascript")
      rule.dedup_key(script, opts).should be_nil
      rule.plan(script, opts).should be_nil
      rule.dedup_key(page(store, target: "/report.js"), opts).should_not be_nil
    end
  end
end
