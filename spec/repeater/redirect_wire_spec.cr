require "../spec_helper"

private alias RD = Gori::Repeater::Redirect

# The bytes a Repeater redirect chain puts on real sockets, read back per connection: the hop is
# the operator's request with a remote-chosen target, so the assertion is on every octet of it.
private class RecordingOrigin
  getter port : Int32
  getter seen = [] of String

  def initialize(@responses : Array(String))
    @server = TCPServer.new("127.0.0.1", 0)
    @port = @server.local_address.port
    spawn { serve }
  end

  private def serve : Nil
    i = 0
    while conn = @server.accept?
      buf = Bytes.new(16384)
      n = 0
      begin
        conn.read_timeout = 500.milliseconds
        n = conn.read(buf)
      rescue IO::Error
      end
      @seen << String.new(buf[0, n])
      begin
        conn << (@responses[i]? || @responses.last)
        conn.flush
      rescue IO::Error
      end
      i += 1
      conn.close rescue nil
    end
  rescue IO::Error
  end

  def close : Nil
    @server.close rescue nil
  end
end

private def found(location : String) : String
  "HTTP/1.1 302 Found\r\nLocation: #{location}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
end

private OK = "HTTP/1.1 200 OK\r\nContent-Length: 4\r\nConnection: close\r\n\r\ndone"

private def plan_for(port : Int32, request : String, outbound = ungated_outbound) : Gori::Repeater::Plan
  Gori::Repeater::Plan.build(Gori::Repeater::PlanOptions.new([request.to_slice], expand_request: false,
    auto_content_length: false, origin: Gori::Repeater::Origin.new("http", "127.0.0.1", port)), outbound)
end

# Send `plan`, then follow its answer, recording each hop's wire.
private def chain_of(plan : Gori::Repeater::Plan, limit = RD::DEFAULT_LIMIT,
                     elsewhere : Proc(Gori::Outbound) = -> { ungated_outbound }) : {RD::Chain, Array(String)}
  wire = plan.wire_bytes
  first = plan.send_wire(wire)
  hops = [] of String
  chain = RD.follow(plan, wire, first, limit, elsewhere) do |_, _, hop_wire, _, _|
    hops << String.new(hop_wire)
    nil
  end
  {chain, hops}
end

describe "Repeater redirect chain on the wire" do
  it "follows a same-origin hop then a cross-origin one, writing the exact bytes of each" do
    b = RecordingOrigin.new([OK])
    a = RecordingOrigin.new([found("/step2"), found("http://127.0.0.1:#{b.port}/final?x=1#frag")])
    begin
      req = "POST /login HTTP/1.1\r\nHost: 127.0.0.1:#{a.port}\r\nX-Trace: t1\r\nCookie: sid=s3cret\r\n" \
            "Authorization: Bearer tok\r\nContent-Type: text/plain\r\nContent-Length: 4\r\n\r\nbody"
      chain, _ = chain_of(plan_for(a.port, req))
      a.seen.should eq([
        req,
        "GET /step2 HTTP/1.1\r\nHost: 127.0.0.1:#{a.port}\r\nX-Trace: t1\r\nCookie: sid=s3cret\r\n" \
        "Authorization: Bearer tok\r\n\r\n",
      ])
      b.seen.should eq(["GET /final?x=1 HTTP/1.1\r\nHost: 127.0.0.1:#{b.port}\r\nX-Trace: t1\r\n\r\n"])
      chain.steps.size.should eq(2)
      chain.steps[0].hop.dropped.should be_empty
      chain.steps[1].hop.dropped.should eq(["Cookie", "Authorization"])
      chain.steps[1].hop.url.should eq("http://127.0.0.1:#{b.port}/final?x=1")
      chain.final.response.not_nil!.status.should eq(200)
      chain.stopped.should be_nil
    ensure
      a.close
      b.close
    end
  end

  it "runs a loop out at the limit and keeps the last 3xx as the result" do
    a = RecordingOrigin.new([found("/loop")])
    begin
      chain, hops = chain_of(plan_for(a.port, "GET / HTTP/1.1\r\nHost: x\r\n\r\n"), limit: 2)
      hops.size.should eq(2)
      a.seen.size.should eq(3)
      chain.final.response.not_nil!.status.should eq(302)
      chain.stopped.to_s.should contain("limit (2)")
    ensure
      a.close
    end
  end

  it "never substitutes a project secret the Location reflects" do
    with_store_env do |_|
      Gori::Settings.project_env_vars = [{"SECRET", "topsecret-value"}]
      a = RecordingOrigin.new([found("/next?leak=$SECRET")])
      begin
        chain, hops = chain_of(plan_for(a.port, "GET / HTTP/1.1\r\nHost: x\r\n\r\n"))
        hops.should be_empty
        a.seen.size.should eq(1)
        a.seen.join.should_not contain("topsecret")
        chain.stopped.to_s.should contain("expand")
        chain.final.response.not_nil!.status.should eq(302)
      ensure
        a.close
      end
    end
  end

  it "does not stretch a scope waiver to an origin the response chose" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      b = RecordingOrigin.new([OK])
      a = RecordingOrigin.new([found("/same"), found("http://127.0.0.1:#{b.port}/other")])
      begin
        plan = plan_for(a.port, "GET / HTTP/1.1\r\nHost: x\r\n\r\n", Gori::Outbound.agent(scope, true))
        chain, hops = chain_of(plan, elsewhere: -> { Gori::Outbound.agent(scope, false) })
        # The same-origin hop rides the waiver the caller gave for this target…
        a.seen.size.should eq(2)
        hops.size.should eq(1)
        # …the cross-origin one has to pass the scope on its own, and an unscoped project refuses it.
        b.seen.should be_empty
        chain.steps.size.should eq(2)
        chain.steps[1].result.should be_nil
        chain.steps[1].error.to_s.should contain("out of the project scope")
        chain.stopped.to_s.should start_with(RD::HOP_REFUSED)
        chain.final.response.not_nil!.status.should eq(302)
        chain.final.error.should be_nil
      ensure
        a.close
        b.close
      end
    end
  end

  # Review finding 3: nobody chose a chained hop's target, so the sweep rule judges it — an
  # exclude holds even on the named origin and under the caller's waiver.
  it "refuses a chained hop to a URL an exclude rule carves out, even on the named origin" do
    with_store do |store|
      store.add_scope_rule("include", "host", "127.0.0.1")
      store.add_scope_rule("exclude", "string", "/admin")
      scope = Gori::Scope.load(store)
      a = RecordingOrigin.new([found("/admin/panel"), OK])
      begin
        plan = plan_for(a.port, "GET / HTTP/1.1\r\nHost: x\r\n\r\n", Gori::Outbound.agent(scope, true))
        chain, hops = chain_of(plan, elsewhere: -> { Gori::Outbound.agent(scope, false) })
        hops.should be_empty
        a.seen.size.should eq(1)
        chain.steps.size.should eq(1)
        chain.steps[0].result.should be_nil
        chain.steps[0].error.should eq(Gori::Outbound::EXCLUDE_SWEEP_ERROR)
        chain.stopped.to_s.should start_with(RD::HOP_REFUSED)
        chain.final.response.not_nil!.status.should eq(302)
      ensure
        a.close
      end
    end
  end

  # Review finding 8: what the recorder says about the row rides the step, so a surface does
  # not point a pager at a row whose response never landed.
  it "carries whether the recorder's row holds the hop's response" do
    [true, false].each do |saved|
      a = RecordingOrigin.new([found("/two"), OK])
      begin
        plan = plan_for(a.port, "GET / HTTP/1.1\r\nHost: x\r\n\r\n")
        wire = plan.wire_bytes
        chain = RD.follow(plan, wire, plan.send_wire(wire), 5, -> { ungated_outbound }) { {7_i64, saved} }
        chain.steps.map { |s| {s.flow_id, s.response_saved} }.should eq([{7_i64, saved}])
      ensure
        a.close
      end
    end
  end

  it "keeps the SNI on the same host and drops it when the hop changes host" do
    plan = Gori::Repeater::Plan.build(Gori::Repeater::PlanOptions.new(["GET / HTTP/1.1\r\nHost: a.test\r\n\r\n".to_slice],
      expand_request: false, origin: Gori::Repeater::Origin.new("https", "a.test", 443), sni: "front.test"), ungated_outbound)
    same = RD.hop(plan.bytes, "https", "a.test", 443, 302, "/x").as(RD::Hop)
    plan.for_redirect(same, ungated_outbound).sni.should eq("front.test")
    other = RD.hop(plan.bytes, "https", "a.test", 443, 302, "https://b.test/x").as(RD::Hop)
    hp = plan.for_redirect(other, ungated_outbound)
    hp.sni.should be_nil
    {hp.scheme, hp.host, hp.port}.should eq({"https", "b.test", 443})
  end

  it "writes the active session slot on a same-site hop and withholds it on one that leaves the site" do
    with_store do |store|
      slots = Gori::SessionSlots.load(store)
      slots.save([Gori::SessionSlot.new("admin", set_headers: [{"Authorization", "Bearer ADMIN-TOKEN"}])])
      bindings = Gori::Bindings.load(store, slots)
      slots.activate("admin")
      previous = Gori::Env.layer
      Gori::Env.layer = bindings
      b = RecordingOrigin.new([OK])
      a = RecordingOrigin.new([found("/two"), found("http://127.0.0.1:#{b.port}/three")])
      begin
        withheld = [] of String?
        plan = plan_for(a.port, "GET / HTTP/1.1\r\nHost: x\r\n\r\n")
        wire = plan.wire_bytes
        chain = RD.follow(plan, wire, plan.send_wire(wire), 5, -> { ungated_outbound }) do |_, hp, _, _, _|
          withheld << hp.withheld_slot
          nil
        end
        a.seen.size.should eq(2)
        a.seen.each(&.should(contain("Authorization: Bearer ADMIN-TOKEN")))
        b.seen.size.should eq(1)
        b.seen[0].should_not contain("ADMIN-TOKEN")
        withheld.should eq([nil, "admin"])
        chain.steps[1].withheld_slot.should eq("admin")
      ensure
        a.close
        b.close
        Gori::Env.layer = previous
        slots.activate(nil)
      end
    end
  end
end
