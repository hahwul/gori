require "../spec_helper"
require "../../src/gori/authorize/plan"

private alias Plan = Gori::Authorize::Plan
private alias PlanOptions = Gori::Authorize::PlanOptions
private alias PlanError = Gori::Authorize::PlanError
private alias Identity = Gori::Authorize::Identity
private alias Reason = Gori::Authorize::PlanError::Reason

# Two identities that genuinely differ on a request carrying a Cookie — the shape every
# selection spec needs, since `Passive.skip_reason` declines a flow no identity changes.
private IDENTS_JSON = <<-JSON
  [{"name": "as-captured", "baseline": true, "set": [], "remove": []},
   {"name": "anonymous", "set": [], "remove": ["Cookie"]}]
  JSON

# One identity, NOT flagged baseline — the ordinary CLI shape (`--identity '{…}'`), which
# only works because the builder prepends `Identity.as_captured`.
private ONE_IDENT_JSON = <<-JSON
  [{"name": "anonymous", "set": [], "remove": ["Cookie"]}]
  JSON

# One captured flow. `complete: false` leaves it Pending (`:incomplete`); `short_circuited`
# marks it as answered by gori.
private def seed(store : Gori::Store, method : String = "GET", target : String = "/admin",
                 host : String = "acme.test", complete : Bool = true,
                 short_circuited : Bool = false, cookie : Bool = true,
                 source : Gori::FlowSource::Kind = Gori::FlowSource::Kind::Proxy,
                 session : String = "ADMIN", headers : String = "", body : String? = nil,
                 status : Int32 = 200, sni : String? = nil) : Int64
  head = String.build do |s|
    s << method << ' ' << target << " HTTP/1.1\r\nHost: " << host << "\r\n"
    s << "Cookie: session=" << session << "\r\n" if cookie
    s << headers << "\r\n"
  end
  id = store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: 1_i64, scheme: "https", host: host, port: 443,
    method: method, target: target, http_version: "HTTP/1.1",
    head: head.to_slice, body: body.try(&.to_slice), short_circuited: short_circuited, source: source, sni: sni))
  if complete
    store.update_response(Gori::Store::CapturedResponse.new(
      flow_id: id, status: status, head: "HTTP/1.1 #{status} OK\r\n\r\n".to_slice,
      body: "ok".to_slice, duration_us: 1_000_i64))
  end
  store.flush
  id
end

private def options(store : Gori::Store, flow_ids : Array(Int64) = [] of Int64,
                    query : String? = nil, limit : Int32 = Plan::DEFAULT_LIMIT,
                    unsafe_methods : Bool = false) : PlanOptions
  PlanOptions.new(store, flow_ids: flow_ids, query: query, limit: limit,
    unsafe_methods: unsafe_methods, identities_json: IDENTS_JSON)
end

# A backend that answers everything 200, so `Plan#run` can be exercised with no socket.
private class FakeBackend < Gori::Fuzz::Backend
  getter sent = [] of Bytes

  def initialize(@origin : Gori::Fuzz::Origin)
  end

  def origin : Gori::Fuzz::Origin
    @origin
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    @sent << bytes
    Gori::Repeater::Result.new("HTTP/1.1 200 OK\r\n\r\n".to_slice, "hello world".to_slice, nil, 1_i64)
  end
end

# A capture whose stored request head is an h2 FIELD DUMP rather than a request line. It
# passes every skip test — complete, GET, and an identity that drops `cookie` changes it — and
# then `FlowRequest.build` refuses it, which is the point.
private def pseudo_header_seed(store : Gori::Store) : Int64
  head = ":method: GET\r\n:path: /admin\r\n:authority: acme.test\r\ncookie: session=ADMIN\r\n\r\n"
  id = store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: 1_i64, scheme: "https", host: "acme.test", port: 443,
    method: "GET", target: "/admin", http_version: "HTTP/1.1", head: head.to_slice, source: Gori::FlowSource::Kind::Proxy))
  store.update_response(Gori::Store::CapturedResponse.new(
    flow_id: id, status: 200, head: "HTTP/1.1 200 OK\r\n\r\n".to_slice,
    body: "ok".to_slice, duration_us: 1_000_i64))
  store.flush
  id
end

private def fake_engine(backend : FakeBackend) : Gori::Authorize::Engine
  Gori::Authorize::Engine.new(->(_o : Gori::Fuzz::Origin, _h : Bool, _s : String?) { backend.as(Gori::Fuzz::Backend) })
end

describe Gori::Authorize::Plan do
  describe "target selection" do
    it "resolves explicit flow ids, in the order they were given" do
      with_store do |store|
        a = seed(store, target: "/admin")
        b = seed(store, target: "/orders")
        plan = Plan.build(options(store, flow_ids: [b, a]), ungated_outbound)
        plan.targets.map(&.row.id).should eq([b, a])
        plan.skipped.should be_empty
        # 2 requests × 2 identities.
        plan.total_sends.should eq(4)
      end
    end

    it "does not count an identity that changes nothing, which is never sent" do
      with_store do |store|
        a = seed(store, target: "/admin")
        idents = %([{"name": "anonymous", "remove": ["Cookie"]}, {"name": "noop", "remove": ["X-Absent"]}])
        opts = PlanOptions.new(store, flow_ids: [a], identities_json: idents)
        plan = Plan.build(opts, ungated_outbound)
        plan.identities.size.should eq(3) # the as-captured baseline is prepended
        plan.total_sends.should eq(2)     # baseline + anonymous; `noop` is NoEffect
        # The cap is judged on the strict bound, not the prediction the engine re-decides per send.
        # A GET can take the baseline once more (`Round#settle`).
        plan.send_bound.should eq(4)

        # …and the prediction is what the run puts on the wire, and what `sent_count` reports.
        backend = FakeBackend.new(Gori::Fuzz::Origin.new("https", "acme.test", 443))
        run = Plan.new(engine: fake_engine(backend), identities: plan.identities,
          targets: plan.targets, skipped: plan.skipped)
        wire = 0
        run.run { |_detail, target| wire += target.sent_count }
        backend.sent.size.should eq(2)
        wire.should eq(2)
      end
    end

    it "resolves a QL query over history" do
      with_store do |store|
        seed(store, host: "acme.test", target: "/admin")
        other = seed(store, host: "other.test", target: "/admin")
        plan = Plan.build(options(store, query: "host:acme.test"), ungated_outbound)
        plan.targets.map(&.row.host).should eq(["acme.test"])
        plan.targets.map(&.row.id).should_not contain(other)
      end
    end

    # Ids first, then the query's rows — and a flow reached twice is REPORTED as a duplicate
    # rather than silently uniq'd, so `--flow 7 --query host:acme.test` says what it did.
    it "dedups a flow reached by both an id and the query, naming it" do
      with_store do |store|
        id = seed(store, target: "/admin")
        plan = Plan.build(options(store, flow_ids: [id], query: "host:acme.test"), ungated_outbound)
        plan.targets.map(&.row.id).should eq([id])
        plan.skipped.map(&.reason).should eq([:duplicate])
        plan.skipped.first.flow_id.should eq(id)
        Plan.skip_tally(plan.skipped).should eq("1 already queued")
      end
    end

    describe "one request captured several times" do
      it "is replayed once for a query, as its newest capture" do
        with_store do |store|
          ids = Array.new(3) { |i| seed(store, headers: "Referer: https://acme.test/#{i}\r\nIf-None-Match: \"#{i}\"\r\n") }
          plan = Plan.build(options(store, query: "host:acme.test"), ungated_outbound)
          plan.targets.map(&.row.id).should eq([ids.last])
          Plan.skip_tally(plan.skipped).should eq("2 the same request as another one here")
        end
      end

      it "is replayed each time when it is named by id" do
        with_store do |store|
          ids = Array.new(2) { seed(store) }
          plan = Plan.build(options(store, flow_ids: ids, query: "host:acme.test"), ungated_outbound)
          plan.targets.map(&.row.id).should eq(ids)
        end
      end

      it "is another question from another session, with another body, or answered with another status" do
        with_store do |store|
          seed(store)
          seed(store, session: "BOB")
          seed(store, status: 302)
          seed(store, headers: "X-Tenant: 2\r\n")
          seed(store, target: "/admin?p=2")
          seed(store, method: "POST", body: "a=1")
          seed(store, method: "POST", body: "a=2")
          seed(store, method: "POST", body: "a=2", headers: "If-Match: \"1\"\r\n")
          seed(store, sni: "front.test")
          plan = Plan.build(options(store, query: "host:acme.test", unsafe_methods: true), ungated_outbound)
          {plan.targets.size, plan.skipped.size}.should eq({9, 0})
        end
      end
    end

    # An unknown id among real ones is named, not dropped, or the run looks complete (#1684).
    it "reports an unknown flow id as a missing skip" do
      with_store do |store|
        id = seed(store, target: "/admin")
        plan = Plan.build(options(store, flow_ids: [id, 9999_i64]), ungated_outbound)
        plan.targets.map(&.row.id).should eq([id])
        plan.skipped.map { |s| {s.flow_id, s.reason} }.should eq([{9999_i64, :missing}])
        Plan.skip_tally(plan.skipped).should eq("1 no flow with that id")
      end
    end

    # `scope:` selects by the project's scope rules (#754), and on a project that HAS none a
    # negated scope term is a negated never-match — every flow — which `Plan.search`'s
    # `reject_empty?` cannot catch (it compares the compiled SQL against `1`, and `NOT (0)` is not
    # that string). Every row selected here becomes `identities.size` real requests against a live
    # target, so the query is refused rather than run — the same guard `gori run history delete`
    # takes for the same reason.
    it "refuses a scope: query on a project with no scope rules" do
      with_store do |store|
        seed(store, host: "acme.test", target: "/admin")
        %w[-scope:in scope:out].each do |q|
          ex = expect_raises(PlanError) { Plan.build(options(store, query: q), ungated_outbound) }
          ex.reason.should eq(PlanError::Reason::BadQuery)
          ex.message.not_nil!.should contain("NO scope rules")
        end

        # Configured, it is an ordinary term: the boundary selects, and nothing is refused.
        Gori::Scope.load(store).add("include", "host", "acme.test")
        Plan.build(options(store, query: "scope:in"), ungated_outbound)
          .targets.map(&.row.host).should eq(["acme.test"])
        # …and a term that legitimately selects nothing is `NoFlows` — an empty RESULT, not a
        # refused query. The two reasons send an operator to different places.
        empty = expect_raises(PlanError) { Plan.build(options(store, query: "scope:out"), ungated_outbound) }
        empty.reason.should eq(PlanError::Reason::NoFlows)
      end
    end

    it "caps how many rows a query may contribute" do
      with_store do |store|
        3.times { |i| seed(store, target: "/p#{i}") }
        plan = Plan.build(options(store, query: "host:acme.test", limit: 2), ungated_outbound)
        plan.targets.size.should eq(2)
      end
    end
  end

  describe "identity resolution" do
    it "reads explicit JSON in the shape SessionSlot.parse_json already takes" do
      with_store do |store|
        id = seed(store)
        plan = Plan.build(options(store, flow_ids: [id]), ungated_outbound)
        plan.identities.map(&.name).should eq(["as-captured", "anonymous"])
        plan.identities.count(&.baseline?).should eq(1)
        plan.identities[1].remove_headers.should eq(["Cookie"])
      end
    end

    # The SAME settings row the TUI's identities pane writes, so a headless run defaults to
    # the set the operator already configured in the tab.
    it "falls back to the project's saved identities" do
      with_store do |store|
        id = seed(store)
        saved = [Identity.as_captured, Identity.new("low-priv", set_headers: [{"Cookie", "session=USER"}])]
        store.set_setting(Gori::Store::AUTHORIZE_IDENTITIES_KEY, Gori::SessionSlot.serialize(saved))
        plan = Plan.build(PlanOptions.new(store, flow_ids: [id]), ungated_outbound)
        plan.identities.map(&.name).should eq(["as-captured", "low-priv"])
      end
    end

    # Without this a lone `--identity` would be promoted to baseline by the engine and judged
    # against itself — a run that compares nothing.
    it "prepends the as-captured baseline when no identity claims it" do
      with_store do |store|
        id = seed(store)
        plan = Plan.build(PlanOptions.new(store, flow_ids: [id], identities_json: ONE_IDENT_JSON),
          ungated_outbound)
        plan.identities.map(&.name).should eq(["as-captured", "anonymous"])
        plan.identities.first.baseline?.should be_true
        plan.identities.first.passthrough?.should be_true
      end
    end

    # Saved slots took the first one as baseline without a word, so `bob` and `anonymous` were
    # compared with each other and an endpoint that served bob ALICE's order read `enforced`.
    it "compares saved slots with the request as captured when none is the baseline" do
      with_store do |store|
        id = seed(store)
        slots = Gori::SessionSlots.load(store)
        slots.add(Gori::SessionSlot.new("bob", set_headers: [{"Cookie", "session=BOB"}])).should be_true
        slots.add(Gori::SessionSlot.new("anon", remove_headers: ["Cookie"])).should be_true
        plan = Plan.build(PlanOptions.new(store, flow_ids: [id]), ungated_outbound)
        plan.identities.map(&.name).should eq(["as-captured", "bob", "anon"])
        plan.identities.select(&.baseline?).map(&.name).should eq(["as-captured"])
      end
    end

    it "keeps the operator's own baseline when the JSON flags one" do
      with_store do |store|
        id = seed(store)
        json = <<-JSON
          [{"name": "admin", "baseline": true, "set": [{"name": "Cookie", "value": "a=1"}]},
           {"name": "user", "set": [{"name": "Cookie", "value": "b=2"}]}]
          JSON
        plan = Plan.build(PlanOptions.new(store, flow_ids: [id], identities_json: json), ungated_outbound)
        plan.identities.map(&.name).should eq(["admin", "user"])
      end
    end

    # The name is the only column that tells the per-identity rows apart, and the TUI's form
    # has always refused a duplicate. The headless surfaces took one and produced a table (and
    # a `bypasses[].identities` array) with two rows under one label.
    it "refuses two identities under one name" do
      with_store do |store|
        id = seed(store)
        json = <<-JSON
          [{"name": "admin", "baseline": true, "set": [{"name": "Cookie", "value": "a=1"}]},
           {"name": "Admin", "set": [{"name": "Cookie", "value": "b=2"}]}]
          JSON
        ex = expect_raises(PlanError) do
          Plan.build(PlanOptions.new(store, flow_ids: [id], identities_json: json), ungated_outbound)
        end
        ex.reason.should eq(Reason::DuplicateIdentity)
        ex.detail.should eq("Admin") # the second one — the row that collided
      end
    end

    # …and the baseline gori PREPENDS must not be the collision. An operator whose own set has
    # a non-baseline "as-captured" would otherwise be told off for a duplicate gori created.
    it "names the prepended baseline around an operator's own as-captured" do
      with_store do |store|
        id = seed(store)
        json = <<-JSON
          [{"name": "as-captured", "set": [], "remove": ["Cookie"]}]
          JSON
        plan = Plan.build(PlanOptions.new(store, flow_ids: [id], identities_json: json), ungated_outbound)
        plan.identities.map(&.name).should eq(["as-captured 2", "as-captured"])
        plan.identities.first.baseline?.should be_true
        plan.identities.first.passthrough?.should be_true
      end
    end
  end

  describe "PlanError" do
    it "NoTarget — neither a flow id nor a query" do
      with_store do |store|
        ex = expect_raises(PlanError) { Plan.build(options(store), ungated_outbound) }
        ex.reason.should eq(Reason::NoTarget)
      end
    end

    # The bare `gori run authorize` on a fresh project — nothing named AND no identities
    # saved. Both are missing, so the order the builder resolves them in decides which
    # mistake the operator is told about. It has to be the one they actually made:
    # `NoIdentities` sends them to configure the Authorize tab, when all they did was
    # forget to name a request. The helper above always supplies identities, so this is
    # the one place the ordering is observable.
    it "NoTarget wins over NoIdentities when neither was supplied" do
      with_store do |store|
        seed(store)
        ex = expect_raises(PlanError) do
          Plan.build(PlanOptions.new(store), ungated_outbound)
        end
        ex.reason.should eq(Reason::NoTarget)
      end
    end

    it "NoFlows — the selection resolved to nothing" do
      with_store do |store|
        seed(store)
        ex = expect_raises(PlanError) { Plan.build(options(store, flow_ids: [9999_i64]), ungated_outbound) }
        ex.reason.should eq(Reason::NoFlows)

        ex2 = expect_raises(PlanError) { Plan.build(options(store, query: "host:nope.test"), ungated_outbound) }
        ex2.reason.should eq(Reason::NoFlows)
        ex2.detail.should eq("host:nope.test")
      end
    end

    # `QL::EMPTY` matches EVERY flow, so a typo would replay the whole history under every
    # identity. Refused, exactly as `gori run history` refuses it.
    it "BadQuery — a query that compiles to no clause at all" do
      with_store do |store|
        seed(store)
        ex = expect_raises(PlanError) { Plan.build(options(store, query: "status:>=foo"), ungated_outbound) }
        ex.reason.should eq(Reason::BadQuery)
        ex.detail.should eq("status:>=foo")
      end
    end

    # A dropped term widens the selection, and each extra row is a replay per identity. History
    # warns and runs broader; this refuses.
    it "BadQuery — a query with a term QL would drop" do
      with_store do |store|
        seed(store)
        ex = expect_raises(PlanError) { Plan.build(options(store, query: "host:api.test status:abc"), ungated_outbound) }
        ex.reason.should eq(Reason::BadQuery)
        ex.message.to_s.should contain("status:abc")
      end
    end

    it "NoIdentities — a set that cannot produce a comparison, naming its source" do
      with_store do |store|
        id = seed(store)
        ex = expect_raises(PlanError) { Plan.build(PlanOptions.new(store, flow_ids: [id], identities_json: "[]"), ungated_outbound) }
        ex.reason.should eq(Reason::NoIdentities)
        ex.detail.should eq("json")

        # A malformed blob degrades to "no identities" in `parse_json`; the emptiness is what
        # gets named rather than swallowed.
        ex2 = expect_raises(PlanError) { Plan.build(PlanOptions.new(store, flow_ids: [id], identities_json: "not json"), ungated_outbound) }
        ex2.reason.should eq(Reason::NoIdentities)

        # Nothing saved on the project either.
        ex3 = expect_raises(PlanError) { Plan.build(PlanOptions.new(store, flow_ids: [id]), ungated_outbound) }
        ex3.reason.should eq(Reason::NoIdentities)
        ex3.detail.should eq("project")
      end
    end

    # DESIGN.md §7 (2026-07-26): a run that sends nothing says so. The per-flow reasons ride
    # on the error, so the refusal can list what it looked at.
    it "NothingToSend — flows were found and every one of them was skipped" do
      with_store do |store|
        a = seed(store, method: "POST", target: "/transfer")
        b = seed(store, method: "DELETE", target: "/orders/1")
        ex = expect_raises(PlanError) { Plan.build(options(store, flow_ids: [a, b]), ungated_outbound) }
        ex.reason.should eq(Reason::NothingToSend)
        ex.skipped.map(&.reason).should eq([:unsafe_method, :unsafe_method])
        ex.skipped.map(&.flow_id).should eq([a, b])
        ex.skipped.first.label.should eq("not a safe method to repeat")
        ex.detail.should eq("2 not a safe method to repeat")
      end
    end

    # The cap took the rows that were then skipped, so a sendable match past it was never seen.
    it "NothingToSend names the query cap when the query filled `limit`" do
      with_store do |store|
        seed(store, method: "POST", target: "/transfer")
        seed(store, method: "DELETE", target: "/orders/1")
        ex = expect_raises(PlanError) { Plan.build(options(store, query: "host:acme.test", limit: 2), ungated_outbound) }
        ex.reason.should eq(Reason::NothingToSend)
        ex.detail.not_nil!.should contain("the query was capped at 2 rows (`limit`/`--limit`)")
        ex = expect_raises(PlanError) { Plan.build(options(store, query: "host:acme.test", limit: 5), ungated_outbound) }
        ex.detail.should eq("2 not a safe method to repeat")
      end
    end

    it "remembers its limit, so a surface can ask query_capped? with no argument" do
      with_store do |store|
        seed(store, target: "/admin")
        Plan.build(options(store, query: "host:acme.test", limit: 1), ungated_outbound).query_capped?.should be_true
        Plan.build(options(store, query: "host:acme.test", limit: 5), ungated_outbound).query_capped?.should be_false
      end
    end
  end

  describe "skip reporting" do
    it "keeps the runnable flows and names each refusal on the plan" do
      with_store do |store|
        ok = seed(store, target: "/admin")
        post = seed(store, method: "POST", target: "/transfer")
        pending = seed(store, target: "/slow", complete: false)
        gori = seed(store, target: "/mocked", short_circuited: true)
        plan = Plan.build(options(store, flow_ids: [ok, post, pending, gori]), ungated_outbound)
        plan.targets.map(&.row.id).should eq([ok])
        plan.skipped.map { |s| {s.flow_id, s.reason} }.should eq([
          {post, :unsafe_method}, {pending, :incomplete}, {gori, :short_circuited},
        ])
      end
    end

    # `--unsafe-methods` is the opt-in a surface offers where a human named the request — the
    # same split the TUI draws between its manual queue and passive replay.
    it "replays an unsafe method only when the surface opted in" do
      with_store do |store|
        id = seed(store, method: "POST", target: "/transfer")
        plan = Plan.build(options(store, flow_ids: [id], unsafe_methods: true), ungated_outbound)
        plan.targets.map(&.row.id).should eq([id])
        plan.skipped.should be_empty
      end
    end

    # Lifting `:unsafe_method` must not lift `:no_effect` behind it. `Passive.skip_reason` is
    # an ordered chain and the unsafe rung comes FIRST, so a builder that simply returns nil
    # there never asks whether any identity changes the request. The cost of getting this
    # wrong is not a spurious row: every trial sends identical bytes, every verdict comes
    # back `Same`, and the run reports a bypass it manufactured — after re-running a POST
    # once per identity to do it.
    it "leaves out a public file a query brought in, and replays the one named by id" do
      with_store do |store|
        page, icon = seed(store, target: "/admin"), seed(store, target: "/favicon.ico")
        plan = Plan.build(options(store, query: "host:acme.test"), ungated_outbound)
        plan.targets.map(&.row.id).should eq([page])
        plan.skipped.map { |s| {s.flow_id, s.reason} }.should eq([{icon, :nothing_private}])
        Plan.build(options(store, flow_ids: [icon]), ungated_outbound).targets.map(&.row.id).should eq([icon])
      end
    end

    it "still declines an unsafe method no identity changes, even with the opt-in" do
      with_store do |store|
        # No Cookie on the wire, so the `anonymous` identity's `remove` is a no-op.
        id = seed(store, method: "POST", target: "/transfer", cookie: false)
        ex = expect_raises(PlanError) do
          Plan.build(options(store, flow_ids: [id], unsafe_methods: true), ungated_outbound)
        end
        ex.reason.should eq(Reason::NothingToSend)
        ex.skipped.map(&.reason).should eq([:no_effect])
      end
    end

    # `:no_effect` — every trial would send identical bytes, so the responses match by
    # construction and the row would read `same`: a finding manufactured out of nothing.
    it "declines a flow no identity actually changes" do
      with_store do |store|
        ok = seed(store, target: "/admin")
        json = <<-JSON
          [{"name": "as-captured", "baseline": true},
           {"name": "nudge", "remove": ["X-Not-Present"]}]
          JSON
        ex = expect_raises(PlanError) do
          Plan.build(PlanOptions.new(store, flow_ids: [ok], identities_json: json), ungated_outbound)
        end
        ex.reason.should eq(Reason::NothingToSend)
        ex.skipped.map(&.reason).should eq([:no_effect])
      end
    end

    # LAYER 1, judged on the DIAL target via `Outbound.scope_url` — not the request line.
    # `Outbound.allowlist` over a project with no include rule refuses everything, which is
    # the strictest surface policy and the one the TUI's passive path picks.
    it "reports a flow the scope gate refuses as out-of-scope rather than sending it" do
      with_store do |store|
        id = seed(store, target: "/admin")
        gated = Gori::Outbound.allowlist(Gori::Scope.load(store))
        ex = expect_raises(PlanError) { Plan.build(options(store, flow_ids: [id]), gated) }
        ex.reason.should eq(Reason::NothingToSend)
        ex.skipped.map(&.reason).should eq([:out_of_scope])
        ex.skipped.first.label.should eq("outside project scope")
      end
    end

    it "leaves an in-scope flow alone once the project includes it" do
      with_store do |store|
        id = seed(store, target: "/admin")
        store.add_scope_rule("include", "host", "acme.test")
        store.flush
        gated = Gori::Outbound.allowlist(Gori::Scope.load(store))
        plan = Plan.build(options(store, flow_ids: [id]), gated)
        plan.targets.map(&.row.id).should eq([id])
      end
    end
  end

  describe "#run" do
    it "replays every target under every identity and yields each finished Target" do
      with_store do |store|
        a = seed(store, target: "/admin")
        b = seed(store, target: "/orders")
        built = Plan.build(options(store, flow_ids: [a, b]), ungated_outbound)
        backend = FakeBackend.new(Gori::Fuzz::Origin.new("https", "acme.test", 443))
        plan = Plan.new(engine: fake_engine(backend), identities: built.identities,
          targets: built.targets, skipped: built.skipped)

        seen = [] of Gori::Authorize::Target
        sent = plan.run { |_detail, target| seen << target }
        sent.should eq(2)
        seen.map(&.url).should eq(["https://acme.test/admin", "https://acme.test/orders"])
        seen.each(&.trials.size.should(eq(2)))
        backend.sent.size.should eq(4)
        # The anonymous identity's overlay reached the wire.
        backend.sent.count { |wire| String.new(wire).includes?("Cookie:") }.should eq(2)
      end
    end

    # A stop that lands part-way through one request's identities yields NOTHING for it: a
    # partial set of trials must not become a Target (see `Engine#run`).
    it "stops between requests and never yields a half-run one" do
      with_store do |store|
        ids = (1..20).map { |n| seed(store, target: "/admin/#{n}") }
        built = Plan.build(options(store, flow_ids: ids), ungated_outbound)
        backend = FakeBackend.new(Gori::Fuzz::Origin.new("https", "acme.test", 443))
        plan = Plan.new(engine: fake_engine(backend), identities: built.identities,
          targets: built.targets, skipped: built.skipped)

        # The flows in flight when the stop lands are the only ones that may still finish.
        seen = [] of Int32
        stop = false
        sent = plan.run(-> { stop }) { |_d, t| seen << t.trials.size; stop = true }
        sent.should eq(seen.size)
        seen.uniq.should eq([2])
        sent.should be <= Gori::Authorize::Sweep::WINDOW + 1
        backend.sent.size.should be <= sent * 2 + Gori::Authorize::Sweep::CONCURRENCY
      end
    end

    # A few flows RAISE before any send — a stored h2 pseudo-header head is the reachable one
    # (`FlowRequest::PseudoHeaderHead`). Letting that escape the loop cost the whole selection:
    # `gori run authorize` lost every remaining flow AND its buffered `--format json` array,
    # and an MCP job went `:error` holding results it had already collected. The TUI never had
    # the problem, because its own loop rescues per request.
    describe "a flow that cannot be replayed at all" do
      it "reports it through on_error and replays the rest" do
        with_store do |store|
          bad = pseudo_header_seed(store)
          good = seed(store, target: "/orders")
          built = Plan.build(options(store, flow_ids: [bad, good]), ungated_outbound)
          built.targets.size.should eq(2) # nothing about it is a SKIP — it looks replayable
          backend = FakeBackend.new(Gori::Fuzz::Origin.new("https", "acme.test", 443))
          plan = Plan.new(engine: fake_engine(backend), identities: built.identities,
            targets: built.targets, skipped: built.skipped)

          failures = [] of {Int64, String}
          replayed = [] of String
          sent = plan.run(nil, ->(d : Gori::Store::FlowDetail, ex : Exception) {
            failures << {d.row.id, ex.class.name}
            nil
          }) { |d, _t| replayed << d.row.target }

          sent.should eq(1)
          replayed.should eq(["/orders"])
          failures.map(&.[0]).should eq([bad])
          failures.first[1].should eq("Gori::Repeater::FlowRequest::PseudoHeaderHead")
        end
      end

      # Absent a handler the raise still escapes: a surface has to DECIDE what to do with an
      # unreplayable flow rather than inherit silence from the seam.
      it "still raises when the caller passed no on_error" do
        with_store do |store|
          bad = pseudo_header_seed(store)
          built = Plan.build(options(store, flow_ids: [bad]), ungated_outbound)
          backend = FakeBackend.new(Gori::Fuzz::Origin.new("https", "acme.test", 443))
          plan = Plan.new(engine: fake_engine(backend), identities: built.identities,
            targets: built.targets, skipped: built.skipped)
          expect_raises(Gori::Repeater::FlowRequest::PseudoHeaderHead) do
            plan.run { |_d, _t| }
          end
        end
      end
    end
  end
end

# A `--query body:…` selection drains the off-commit trigram index (Store V4) before selecting
# rows, because an under-reporting query here means REPLAYING FEWER FLOWS than asked — and an
# access-control sweep that quietly skipped flows reports the same "no bypasses found" as one
# that actually looked at them.
#
# `index_pending!` reports a batch that lost SQLite's single writer slot to a capturing peer as
# "0 indexed" and takes its `break if n == 0` there (Store#index_pending!), so it returns
# normally with rows still dirty and the drain's return says nothing. The peer connection stands
# in for that second gori: SQLite locks per CONNECTION, so one pool holding BEGIN IMMEDIATE is
# the same contention a second process produces. `busy_timeout=1` skips the real 5 s wait.
private def contended_authz_store(&)
  path = File.tempname("gori-authz-fts", ".db")
  url = "sqlite3:#{path}?journal_mode=wal&busy_timeout=1"
  db = DB.open(url)
  Gori::Store::Schema.migrate!(db)
  store = Gori::Store.new(db, nil)
  # Without this the idle indexer drains the backlog within one FAST tick (5 ms), before the peer
  # lock can be taken. Pausing it is a real product state (#752); the explicit `index_pending!`
  # under test is an op on the write channel and still runs.
  store.pause_background_index
  peer = DB.open(url)
  begin
    yield store, peer
  ensure
    done = Channel(Nil).new(1)
    spawn do
      store.close
      done.send(nil)
    end
    select
    when done.receive
      # closed cleanly
    when timeout(20.seconds)
      # a wedged writer must fail the example, never hang the run
    end
    peer.close rescue nil
    File.delete?(path)
    File.delete?("#{path}-wal")
    File.delete?("#{path}-shm")
  end
end

private def while_authz_peer_writes(peer : DB::Database, &)
  lock = peer.checkout
  lock.exec("BEGIN IMMEDIATE")
  begin
    yield
  ensure
    lock.exec("ROLLBACK") rescue nil
    lock.release rescue nil
  end
end

# `seed` above flushes (which drains the index); this one deliberately does not, and gives the
# response a body carrying `needle` (≥3 chars → QL's trigram path, not the `instr` fallback).
private def seed_dirty_authz_flow(store, needle : String) : Int64
  id = store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: 1_i64, scheme: "https", host: "acme.test", port: 443,
    method: "GET", target: "/admin", http_version: "HTTP/1.1",
    head: "GET /admin HTTP/1.1\r\nHost: acme.test\r\nCookie: session=ADMIN\r\n\r\n".to_slice, source: Gori::FlowSource::Kind::Proxy))
  store.update_response(Gori::Store::CapturedResponse.new(
    flow_id: id, status: 200,
    head: "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n".to_slice,
    body: "<p>#{needle}</p>".to_slice, content_type: "text/html", duration_us: 1_000_i64))
  id
end

describe "Authorize::Plan — a body: selection whose FTS drain did not finish" do
  it "refuses the whole plan rather than replaying the flows it could see" do
    contended_authz_store do |store, peer|
      seed_dirty_authz_flow(store, "needleone")
      store.fts_backlog.should be > 0 # the drain has real work to fail at

      ex = nil.as(Exception?)
      while_authz_peer_writes(peer) do
        ex = expect_raises(Gori::Error) do
          Plan.build(options(store, query: "body:needleone"), ungated_outbound)
        end
      end
      # NOT a PlanError: every `PlanError::Reason` arm on both surfaces concatenates its own tail
      # to the message, and `BadQuery`'s ("a query that compiles to no clause matches EVERY
      # captured flow") would contradict this sentence for whoever reads it.
      #
      # It also has to be distinguishable from what HEAD raised HERE, which was
      # `PlanError(NoFlows)` — "no captured flows matched the selection", about a flow that was
      # sitting in the store the whole time. That is the lie, in the surface's own words.
      ex.should_not be_a(PlanError)
      msg = ex.not_nil!.message.not_nil!
      msg.should contain("1 flow could not be indexed")
      msg.should contain("clean sweep")
      msg.should contain("Nothing was sent")
    end
  end

  # The complement, and what stops the guard from being unconditional: with the writer free the
  # drain finishes and the same query selects its flow.
  it "plans the flow once the drain actually completes" do
    contended_authz_store do |store, _peer|
      id = seed_dirty_authz_flow(store, "needletwo")
      plan = Plan.build(options(store, query: "body:needletwo"), ungated_outbound)
      plan.targets.map(&.row.id).should eq([id])
      store.fts_backlog.should eq(0) # it drained here — not a pre-indexed pass
    end
  end

  # A query that never reads `flows_fts` must not be refused by a backlog it does not depend on.
  it "leaves a non-FTS query alone while the backlog is stuck" do
    contended_authz_store do |store, peer|
      id = seed_dirty_authz_flow(store, "needlethree")
      while_authz_peer_writes(peer) do
        plan = Plan.build(options(store, query: "host:acme.test"), ungated_outbound)
        plan.targets.map(&.row.id).should eq([id])
      end
    end
  end
end

describe "Gori::Authorize::Passive provenance" do
  # Passive replay follows the BROWSER. Since the Repeater records its sends by default, a flow
  # gori itself put on the wire now arrives on the same live feed — and replaying it fans one
  # `^R` out into a shadow request per identity while telling the operator nothing they did not
  # just ask for. `AuthorizeController`'s watcher comment used to argue a self-loop was
  # structurally impossible; the `source` column is the explicit marker it said would be needed.
  it "declines a flow gori sent, by name, on the unattended path" do
    with_store do |store|
      idents = Gori::SessionSlot.parse_json(IDENTS_JSON)
      sent_by_gori = store.get_flow(seed(store, source: Gori::FlowSource::Kind::Repeater)).not_nil!
      Gori::Authorize::Passive.passive_skip_reason(sent_by_gori, idents).should eq(:gori_originated)
      Gori::Authorize::Passive.reason_label(:gori_originated).should eq("sent by gori, not the browser")
    end
  end

  it "still replays what the browser produced, and what somebody else captured" do
    with_store do |store|
      idents = Gori::SessionSlot.parse_json(IDENTS_JSON)
      captured = store.get_flow(seed(store, source: Gori::FlowSource::Kind::Proxy)).not_nil!
      Gori::Authorize::Passive.passive_skip_reason(captured, idents).should be_nil
      # An import is not gori's traffic: it describes a real endpoint somebody captured, and
      # replaying it is exactly what an operator handed a HAR wants.
      imported = store.get_flow(seed(store, target: "/orders",
        source: Gori::FlowSource::Kind::Import)).not_nil!
      Gori::Authorize::Passive.passive_skip_reason(imported, idents).should be_nil
    end
  end

  it "replays a flow gori sent when a HUMAN named it" do
    # The refusal is about UNATTENDED fan-out, not about the bytes. Every explicit path — the
    # manual queue, `gori run authorize 42`, MCP `authorize_start{flow_ids}` — asks
    # `skip_reason` / `manual_skip_reason`, neither of which consults provenance.
    with_store do |store|
      idents = Gori::SessionSlot.parse_json(IDENTS_JSON)
      id = seed(store, source: Gori::FlowSource::Kind::Repeater)
      detail = store.get_flow(id).not_nil!
      Gori::Authorize::Passive.skip_reason(detail, idents).should be_nil
      Gori::Authorize::Passive.manual_skip_reason(detail, idents).should be_nil
      plan = Plan.build(options(store, flow_ids: [id]), ungated_outbound)
      plan.targets.map(&.row.id).should eq([id])
    end
  end

  it "leaves a pre-provenance flow replayable" do
    # Those rows are overwhelmingly proxy captures — nothing else recorded by default when they
    # were written — so reading "not recorded" as "gori's own" would switch passive replay off
    # for every project captured with an older gori.
    with_store do |store|
      idents = Gori::SessionSlot.parse_json(IDENTS_JSON)
      detail = store.get_flow(seed(store)).not_nil!
      row = detail.row
      legacy = Gori::Store::FlowRow.new(row.id, row.created_at, row.scheme, row.method, row.host,
        row.port, row.target, row.status, row.size, row.state, row.response_size,
        row.duration_us, row.content_type)
      Gori::Authorize::Passive.gori_originated?(legacy).should be_false
    end
  end
end

# ── exactly one baseline ────────────────────────────────────────────────────────────────
#
# The MCP schema has always promised "Exactly one may carry baseline:true" and nothing
# enforced it. A set with two of them does not say which response the others are judged
# against, and running it anyway compared NOTHING: both rows came back `baseline`, no row was
# left to compare, and the three surfaces then gave the same Target three different words —
# `gori run authorize` `[x] error`, the TUI `review`, MCP `enforced`.
describe Gori::Authorize::Plan do
  describe "MultipleBaselines" do
    it "refuses a set where two identities claim the baseline" do
      with_store do |store|
        id = seed(store)
        json = <<-JSON
          [{"name": "admin", "baseline": true, "set": [{"name": "Cookie", "value": "a=1"}]},
           {"name": "anonymous", "baseline": true, "set": [], "remove": ["Cookie"]}]
          JSON
        ex = expect_raises(PlanError) do
          Plan.build(PlanOptions.new(store, flow_ids: [id], identities_json: json), ungated_outbound)
        end
        ex.reason.should eq(Reason::MultipleBaselines)
        ex.detail.should eq(%("admin", "anonymous")) # BOTH named — one of them has to lose the flag
      end
    end

    it "still takes the ordinary set with exactly one" do
      with_store do |store|
        id = seed(store)
        plan = Plan.build(options(store, flow_ids: [id]), ungated_outbound)
        plan.identities.count(&.baseline?).should eq(1)
      end
    end

    # …and the baseline gori PREPENDS is not a second claim: a set with none gets exactly one.
    it "prepends exactly one baseline to a set that claims none" do
      with_store do |store|
        id = seed(store)
        plan = Plan.build(PlanOptions.new(store, flow_ids: [id], identities_json: ONE_IDENT_JSON),
          ungated_outbound)
        plan.identities.count(&.baseline?).should eq(1)
      end
    end
  end

  # ── what --limit actually caps ─────────────────────────────────────────────────────────
  #
  # `--limit` governs the QUERY's contribution and nothing else. The CLI warned off
  # `targets + skipped >= limit`, which counts the explicit flow ids too — so
  # `gori run authorize 2 3 4 -q 'path:/soft' -n 4` announced a cap on a query that matched one
  # row, and raising --limit changed nothing because the cap had never applied.
  describe "#query_capped?" do
    it "counts the query's rows only, not the ids the operator named" do
      with_store do |store|
        ids = [seed(store, target: "/a"), seed(store, target: "/b"), seed(store, target: "/c")]
        seed(store, target: "/soft")
        plan = Plan.build(options(store, flow_ids: ids, query: "path:/soft", limit: 4), ungated_outbound)
        plan.targets.size.should eq(4) # the three ids plus the query's one row
        plan.query_rows.should eq(1)   # …of which the query contributed one
        plan.query_capped?(4).should be_false
      end
    end

    it "is true when the query filled the cap" do
      with_store do |store|
        3.times { |i| seed(store, target: "/p#{i}") }
        plan = Plan.build(options(store, query: "host:acme.test", limit: 2), ungated_outbound)
        plan.query_rows.should eq(2)
        plan.query_capped?(2).should be_true
      end
    end

    it "is false with no query at all" do
      with_store do |store|
        id = seed(store)
        plan = Plan.build(options(store, flow_ids: [id], limit: 1), ungated_outbound)
        plan.query_rows.should eq(0)
        plan.query_capped?(1).should be_false
      end
    end
  end
end

describe "Gori::Authorize::Plan with an object id test" do
  test_options = ->(store : Gori::Store, ids : Array(Int64), param : String?, owners : Array({String, String})) do
    PlanOptions.new(store, flow_ids: ids, object_param: param, object_owners: owners,
      identities_json: %([{"name":"bob","set":[{"name":"Cookie","value":"s=bob"}]}]))
  end

  it "plans one flow, counting a send per id for its owner, the others and nobody" do
    with_store do |store|
      id = seed(store, target: "/orders/1042")
      plan = Plan.build(test_options.call(store, [id], "path:2", [{"bob", "2077"}]), ungated_outbound)
      plan.object_test.not_nil!.owners.should eq([{"as-captured", "1042"}, {"bob", "2077"}])
      plan.total_sends.should eq(6)
      plan.send_bound.should eq(6)
    end
  end

  it "runs through the same loop as an ordinary plan" do
    with_store do |store|
      id = seed(store, target: "/orders/1042")
      built = Plan.build(test_options.call(store, [id], "path:2", [{"bob", "2077"}]), ungated_outbound)
      fake = FakeBackend.new(Gori::Fuzz::Origin.new("https", "acme.test", 443))
      engine = Gori::Authorize::Engine.new(->(_o : Gori::Fuzz::Origin, _h : Bool, _s : String?) { fake.as(Gori::Fuzz::Backend) })
      plan = Plan.new(engine, built.identities, built.targets, built.skipped, object_test: built.object_test)
      seen = [] of Gori::Authorize::Target
      plan.run { |_, t| seen << t }.should eq(1)
      seen.first.object_position.should eq("path 2")
      fake.sent.map { |b| String.new(b).lines.first.split[1] }.should eq(["/orders/1042"] * 3 + ["/orders/2077"] * 3)
    end
  end

  it "refuses what cannot be one test" do
    with_store do |store|
      id = seed(store, target: "/orders/1042")
      other = seed(store, target: "/orders/9")
      refused = ->(ids : Array(Int64), param : String?, owners : Array({String, String})) do
        ex = expect_raises(PlanError) { Plan.build(test_options.call(store, ids, param, owners), ungated_outbound) }
        ex.reason.should eq(Reason::BadObjectTest)
        ex.message.not_nil!
      end
      refused.call([id, other], "path:2", [{"bob", "2077"}]).should contain("exactly one flow")
      refused.call([id], nil, [{"bob", "2077"}]).should contain("path:2 (1042)")
      refused.call([id], "path:9", [{"bob", "2077"}]).should contain(%(no "path:9"))
      refused.call([id], "path:2", [] of {String, String}).should contain("only 1 has one")
      refused.call([pseudo_header_seed(store)], "path:1", [{"bob", "2"}]).should_not be_empty
    end
  end

  it "skips a flow it cannot test" do
    with_store do |store|
      id = seed(store, method: "DELETE", target: "/orders/1042")
      options = test_options.call(store, [id], "path:2", [{"bob", "2077"}])
      options.unsafe_methods = true
      ex = expect_raises(PlanError) { Plan.build(options, ungated_outbound) }
      ex.skipped.map(&.reason).should eq([:not_get])
    end
  end

  # The captured URL is in scope and the other user's object is not.
  it "judges scope on every URL it would send" do
    with_store do |store|
      id = seed(store, target: "/orders/1042")
      scope = Gori::Scope.load(store)
      scope.add("include", "string", "/orders/1042").should be_true
      outbound = Gori::Outbound.agent(scope, false)
      ex = expect_raises(PlanError) { Plan.build(test_options.call(store, [id], "path:2", [{"bob", "2077"}]), outbound) }
      ex.skipped.map { |s| {s.reason, s.url} }.should eq([{:out_of_scope, "https://acme.test/orders/2077"}])
    end
  end
end
