require "../spec_helper"
require "../support/probe_harness"
require "../support/probe_sim_origin"

# A Fuzz::Backend that never touches the network — it just counts sends and returns a
# benign OK response — so a scope test can distinguish "blocked before the socket" (sent
# == 0) from "sent but the response failed a check".
private class CountingBackend < Gori::Fuzz::Backend
  getter origin : Gori::Fuzz::Origin
  getter sent = 0

  def initialize(@origin : Gori::Fuzz::Origin)
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    @sent += 1
    Gori::Repeater::Result.new("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n".to_slice, "ok".to_slice, nil, 1_i64)
  end
end

# A backend whose send ALWAYS raises — the "a rule blew up on this input" case. Before
# Active.analyze isolated each rule, one of these aborted the entire scan: every rule after it
# AND (through Scan.scan_flows) every remaining flow, discarding findings already collected.
private class RaisingBackend < Gori::Fuzz::Backend
  getter origin : Gori::Fuzz::Origin
  getter sent = 0

  def initialize(@origin : Gori::Fuzz::Origin)
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    @sent += 1
    raise "backend exploded"
  end
end

# Raises on the FIRST send only, then answers every later probe with a CORS response echoing the
# probe origin — so a rule that runs AFTER the one that died can be shown to still produce its
# finding, which is the actual promise of per-rule isolation.
private class FlakyCorsBackend < Gori::Fuzz::Backend
  getter origin : Gori::Fuzz::Origin
  getter sent = 0

  def initialize(@origin : Gori::Fuzz::Origin)
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    @sent += 1
    raise "first probe exploded" if @sent == 1
    head = "HTTP/1.1 200 OK\r\n" \
           "Access-Control-Allow-Origin: #{Gori::Probe::Active::CorsReflection::PROBE_ORIGIN}\r\n" \
           "Access-Control-Allow-Credentials: true\r\n\r\n"
    Gori::Repeater::Result.new(head.to_slice, "{}".to_slice, nil, 1_i64)
  end
end

describe Gori::Probe::Active do
  it "builds a canary probe from existing query params and detects reflection" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/search?q=hello", content_type: nil)
      plan = Gori::Probe::Active::PRIMARY.plan(detail).not_nil!
      plan.params.size.should eq(1)
      plan.params.first.name.should eq("q")
      canary = plan.params.first.canary
      String.new(plan.request).should contain("q=#{canary}") # original value replaced

      reflected = Gori::Repeater::Result.new(
        "HTTP/1.1 200 OK\r\n\r\n".to_slice, "<p>you searched #{canary}</p>".to_slice, nil, 1_i64)
      dets = Gori::Probe::Active::PRIMARY.detections(plan, reflected, detail)
      dets.size.should eq(1)
      dets.first.code.should eq("reflected_param")

      not_reflected = Gori::Repeater::Result.new("HTTP/1.1 200 OK\r\n\r\n".to_slice, "<p>nothing</p>".to_slice, nil, 1_i64)
      Gori::Probe::Active::PRIMARY.detections(plan, not_reflected, detail).should be_empty
    end
  end

  # `canary_pairs`/`canary_json` rebuild the BODY THE PROBE SENDS, only ever generating a
  # FRESH value for the param they canary — every other byte in the body (a bare flag with no
  # `=`, another param's NAME, an untouched JSON field) is carried through from the captured
  # request. A `.scrub` before that rebuild corrupted invalid UTF-8 anywhere in it, so a probe
  # for an unrelated field sent the origin `U+FFFD` where the capture had a raw byte. Raw
  # fixture, searched byte-wise.
  it "sends a form-body probe with an untouched non-UTF-8 field byte-exact" do
    with_store do |store|
      buf = IO::Memory.new
      buf.write(Bytes[0x66_u8, 0x6c_u8, 0xff_u8, 0x67_u8]) # "fl" 0xFF "g" — no '=', never touched
      buf << "&a=1"
      req_body = String.new(buf.to_slice)
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/submit", method: "POST",
        req_headers: "Content-Type: application/x-www-form-urlencoded\r\n", req_body: req_body,
        content_type: nil)
      plan = Gori::Probe::Active::ReflectedParam.new.plan(detail, Gori::Probe::Active::Options.new(allow_unsafe: true)).not_nil!
      plan.request.hexstring.should contain(Bytes[0x66_u8, 0x6c_u8, 0xff_u8, 0x67_u8].hexstring)
    end
  end

  it "sends a JSON-body probe with an untouched non-UTF-8 nested string byte-exact" do
    with_store do |store|
      buf = IO::Memory.new
      buf << %({"a":"s","b":{"x":")
      buf.write_byte(0xff_u8)
      buf << %("}})
      req_body = String.new(buf.to_slice)
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/j", method: "POST",
        req_headers: "Content-Type: application/json\r\n", req_body: req_body, content_type: nil)
      plan = Gori::Probe::Active::ReflectedParam.new.plan(detail, Gori::Probe::Active::Options.new(allow_unsafe: true)).not_nil!
      # `"x":"<0xFF>"` must survive as one raw byte, not the three-byte U+FFFD `efbfbd`.
      plan.request.hexstring.should contain(Bytes[0x22_u8, 0xff_u8, 0x22_u8].hexstring)
    end
  end

  it "has no probe for a request without parameters" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/static/app.js", content_type: nil)
      Gori::Probe::Active::PRIMARY.plan(detail).should be_nil
    end
  end

  it "sends an ORIGIN-FORM request line even for an absolute-form (forward-proxy) target" do
    with_store do |store|
      # A plaintext forward-proxy flow is captured absolute-form; the probe goes DIRECT to
      # the origin, so its request line must be origin-form (some origins reject absolute-form).
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", scheme: "http", host: "target.com",
        target: "http://target.com/search?q=hello", content_type: nil)
      plan = Gori::Probe::Active::PRIMARY.plan(detail).not_nil!
      line = String.new(plan.request).each_line.first
      line.should start_with("GET /search?q=")
      line.should_not contain("http://target.com")
    end
  end

  # The analyzer now checks `rule.dedup_key(detail)` BEFORE building the full `plan`, to skip the
  # canary generation + request rebuild on a repeat surface. This is only correct if the cheap key
  # is IDENTICAL to `plan(detail).dedup_key` (and nil in exactly the same cases) — otherwise the
  # seen-set would re-probe or wrongly suppress. Assert that equivalence across a broad corpus.
  it "dedup_key equals plan.dedup_key across query/form/json/edge-case flows (both rules)" do
    with_store do |store|
      form_ct = "Content-Type: application/x-www-form-urlencoded\r\n"
      json_ct = "Content-Type: application/json\r\n"
      cors_resp = "HTTP/1.1 200 OK\r\nAccess-Control-Allow-Origin: https://app.example\r\n\r\n"
      plain_resp = "HTTP/1.1 200 OK\r\n\r\n"
      many = (0..50).map { |i| "p#{i}=v" }.join("&") # 51 params → over MAX_PARAMS

      cases = [
        {target: "/search?q=hello&lang=en", method: "GET", rh: "", rb: nil, resp: plain_resp},
        {target: "/a?x=1&x=2", method: "GET", rh: "", rb: nil, resp: plain_resp},            # duplicate name
        {target: "/a?%6eame=v&z=2", method: "GET", rh: "", rb: nil, resp: plain_resp},       # URL-encoded name
        {target: "/a?flag&y=2&=nope&w=3", method: "GET", rh: "", rb: nil, resp: plain_resp}, # bare flag / empty name
        {target: "/nothing", method: "GET", rh: "", rb: nil, resp: plain_resp},              # no params → nil
        {target: "/a?x=1", method: "POST", rh: "", rb: nil, resp: plain_resp},               # unsafe method → nil
        {target: "/a?x=1", method: "HEAD", rh: "", rb: nil, resp: plain_resp},               # HEAD is safe
        {target: "/submit", method: "GET", rh: form_ct, rb: "user=alice&pass=x&token=", resp: plain_resp},
        {target: "/j", method: "GET", rh: json_ct, rb: %({"a":"s","b":2,"c":"t","d":null}), resp: plain_resp}, # str fields a,c
        {target: "/j", method: "GET", rh: json_ct, rb: %({"a":1,"b":2}), resp: plain_resp},                    # no string field → nil
        {target: "/j?q=1", method: "GET", rh: json_ct, rb: %({"a":1}), resp: plain_resp},                      # query only (json no str)
        {target: "/j?q=1", method: "GET", rh: "", rb: %({"a":"s"}), resp: plain_resp},                         # body but non-json/form ct
        {target: "/many?#{many}", method: "GET", rh: "", rb: nil, resp: plain_resp},                           # > MAX_PARAMS → nil
        {target: "http://target.com/s?q=hello", method: "GET", rh: "", rb: nil, resp: plain_resp},             # absolute-form
        {target: "/cors", method: "GET", rh: "", rb: nil, resp: cors_resp},                                    # CORS present
        {target: "/cors?q=1", method: "GET", rh: "", rb: nil, resp: cors_resp},                                # CORS + query
        {target: "/nocors", method: "GET", rh: "", rb: nil, resp: plain_resp},                                 # CORS absent → nil
        {target: "/cors", method: "POST", rh: "", rb: nil, resp: cors_resp},                                   # CORS unsafe method → nil
        {target: "/has space?q=1", method: "GET", rh: "", rb: nil, resp: plain_resp},                          # malformed start-line (space→4 parts) → nil, both paths
        {target: "/has space", method: "GET", rh: form_ct, rb: "a=1", resp: cors_resp},                        # malformed + body + CORS: fast path must still reject pre-body-parse
      ]

      reflected = Gori::Probe::Active::ReflectedParam.new
      cors = Gori::Probe::Active::CorsReflection.new
      cases.each do |c|
        d = probe_capture_flow(store, c[:resp], scheme: "http", host: "t.example",
          target: c[:target], method: c[:method], req_headers: c[:rh], req_body: c[:rb], content_type: nil)
        reflected.dedup_key(d).should eq(reflected.plan(d).try(&.dedup_key)), "reflected_param #{c[:target]} #{c[:method]}"
        cors.dedup_key(d).should eq(cors.plan(d).try(&.dedup_key)), "cors #{c[:target]} #{c[:method]}"
      end
    end
  end

  # A server emits ACAO only when the REQUEST carried an Origin, and a browser sends none on a
  # same-origin GET — so gating on ACAO alone skipped the reflecting endpoint nobody had happened
  # to drive cross-origin, and mostly re-confirmed CORS the capture already showed. `Vary: Origin`
  # is the standing advertisement of the very behaviour this rule tests.
  it "gates cors_reflection on Vary: Origin as well as ACAO, and keeps both paths in step" do
    with_store do |store|
      cors = Gori::Probe::Active::CorsReflection.new
      vary_only = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nVary: Accept-Encoding, Origin\r\n\r\n"
      d = probe_capture_flow(store, vary_only, host: "t.example", target: "/api/items?q=1")
      cors.plan(d).should_not be_nil
      cors.dedup_key(d).should eq(cors.plan(d).try(&.dedup_key))
      # Whole TOKEN, not substring: a Vary naming some other origin-ish header is not a CORS
      # endpoint, and neither is a response with no Vary at all.
      ["HTTP/1.1 200 OK\r\nVary: X-Origin-Hint\r\n\r\n",
       "HTTP/1.1 200 OK\r\nVary: Accept-Encoding\r\n\r\n",
       "HTTP/1.1 200 OK\r\n\r\n"].each do |resp|
        nd = probe_capture_flow(store, resp, host: "t.example", target: "/api/items?q=1")
        cors.plan(nd).should be_nil
        cors.dedup_key(nd).should be_nil
      end
    end
  end

  # The equivalence invariant must hold PER-opts: threading allow_unsafe/aggressive into plan and
  # dedup_key together keeps them from drifting, and the widened method gate / raised caps make the
  # previously-nil POST + over-cap flows non-nil (so both paths must agree on the SAME non-nil key).
  it "dedup_key equals plan.dedup_key under allow_unsafe / aggressive opts (both rules)" do
    with_store do |store|
      cors_resp = "HTTP/1.1 200 OK\r\nAccess-Control-Allow-Origin: https://app.example\r\n\r\n"
      plain_resp = "HTTP/1.1 200 OK\r\n\r\n"
      many = (0..50).map { |i| "p#{i}=v" }.join("&") # 51 params: > MAX_PARAMS, < MAX_PARAMS_AGGRESSIVE
      unsafe = Gori::Probe::Active::Options.new(allow_unsafe: true)
      aggr = Gori::Probe::Active::Options.new(allow_unsafe: true, aggressive: true)

      reflected = Gori::Probe::Active::ReflectedParam.new
      cors = Gori::Probe::Active::CorsReflection.new

      post = probe_capture_flow(store, plain_resp, host: "t.example", target: "/a?x=1&y=2", method: "POST")
      put = probe_capture_flow(store, cors_resp, host: "t.example", target: "/cors", method: "PUT")
      wide = probe_capture_flow(store, plain_resp, host: "t.example", target: "/many?#{many}", method: "POST")

      # allow_unsafe widens the method gate: a POST/PUT is now planned, and both paths agree.
      reflected.plan(post, unsafe).should_not be_nil
      reflected.dedup_key(post, unsafe).should eq(reflected.plan(post, unsafe).try(&.dedup_key))
      cors.plan(put, unsafe).should_not be_nil
      cors.dedup_key(put, unsafe).should eq(cors.plan(put, unsafe).try(&.dedup_key))

      # A 51-param POST: nil under allow_unsafe alone (over MAX_PARAMS), non-nil under aggressive.
      reflected.plan(wide, unsafe).should be_nil
      reflected.plan(wide, aggr).should_not be_nil
      reflected.dedup_key(wide, aggr).should eq(reflected.plan(wide, aggr).try(&.dedup_key))

      # Default opts leave the POST unprobed (automatic-pipeline behaviour unchanged).
      reflected.plan(post).should be_nil
      cors.plan(put).should be_nil
    end
  end

  it "normalizes an absolute-form target to origin-form, preserving a query on a PATHLESS URI" do
    # The authority ends at the first '/', '?' or '#': a pathless absolute-URI carrying a query
    # must keep it (was collapsed to "/", silently dropping the reflectable surface), and a '/'
    # that appears only inside the query must not be mistaken for the path.
    Gori::Probe::Active.origin_form("http://h/p?q=1").should eq("/p?q=1")
    Gori::Probe::Active.origin_form("http://h?q=1").should eq("/?q=1")
    Gori::Probe::Active.origin_form("https://h?a=1&b=2").should eq("/?a=1&b=2")
    Gori::Probe::Active.origin_form("http://h?next=/x").should eq("/?next=/x")
    Gori::Probe::Active.origin_form("http://h").should eq("/")
    Gori::Probe::Active.origin_form("/already?x=1").should eq("/already?x=1") # already origin-form
  end

  it "builds a reflected-param probe for a PATHLESS absolute-form target that carries a query" do
    with_store do |store|
      # Captured plaintext forward-proxy flow, absolute-form, empty path + query. Previously
      # origin_form dropped the query to "/", so plan() found no params and returned nil.
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", scheme: "http", host: "target.com",
        target: "http://target.com?name=hello", content_type: nil)
      plan = Gori::Probe::Active::PRIMARY.plan(detail).not_nil!
      plan.params.map(&.name).should eq(["name"])
      line = String.new(plan.request).each_line.first
      line.should start_with("GET /?name=")
      line.should_not contain("http://target.com")
    end
  end
end

describe "Gori::Probe::Active (safety + coverage)" do
  it "does not probe mutating methods (POST) by default, but opts-in widens it" do
    with_store do |store|
      post = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/comment", method: "POST",
        req_headers: "Content-Type: application/x-www-form-urlencoded\r\n", req_body: "text=hi", content_type: nil)
      Gori::Probe::Active::PRIMARY.plan(post).should be_nil # automatic pipeline (default opts) never mutates
      # The manual opt-in / AGGRESSIVE mode probes the reflectable form params on the POST.
      Gori::Probe::Active::PRIMARY.plan(post, Gori::Probe::Active::Options.new(allow_unsafe: true)).should_not be_nil
      get = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=hi", content_type: nil)
      Gori::Probe::Active::PRIMARY.plan(get).should_not be_nil
    end
  end

  it "keys the dedup signature by method and parameter location" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=hi", content_type: nil)
      key = Gori::Probe::Active::PRIMARY.plan(detail).not_nil!.dedup_key
      key.should contain("GET")
      key.should contain("q@query")
    end
  end

  it "never sends an active probe when the scope EXCLUDES the target (ScopedBackend hard-block)" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=hi", content_type: nil)
      scope = Gori::Scope.load(store)
      scope.add("exclude", "host", "acme.test")
      fake = CountingBackend.new(Gori::Fuzz::Origin.new(detail.row.scheme, detail.row.host, detail.row.port))
      dets = Gori::Probe::Active.analyze(detail, outbound: Gori::Outbound.interactive(scope), overrides: nil, backend: fake)
      fake.sent.should eq(0) # blocked before the socket — proves scope, not a send failure
      dets.should be_empty
    end
  end

  it "caps active sends via active_limit but never truncates the passive scan (R1-5)" do
    with_store do |store|
      probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/a?token=aaaaaaaa", content_type: nil)
      probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/b?token=bbbbbbbb", content_type: nil)
      ids = Gori::Probe::Scan.flow_ids(store, nil)
      ids.size.should eq(2)
      passive = Gori::Probe::Scan.scan_flows(store, ids, active: false)
      # active:true with a 0 active budget → ZERO active sends (no network), and the
      # request-free passive scan must still cover BOTH flows — not be truncated with it.
      scope = Gori::Scope.load(store)
      scope.add("include", "host", "acme.test")
      capped = Gori::Probe::Scan.scan_flows(store, ids, active: true, scope: scope, active_limit: 0)
      capped.size.should eq(passive.size)
      capped.count { |d| d.code == "secret_in_url" }.should eq(2) # both flows' passive issue kept
    end
  end

  # `scan_repeaters` had no budget at all, so an MCP `probe_scan active:true` could send far
  # past its own PROBE_ACTIVE_MAX_FLOWS: repeater tabs are unbounded and the rule set costs 33
  # requests per tab (47 aggressive). The cap now covers the whole scan.
  it "spends ONE active budget across flows and repeater tabs" do
    with_store do |store|
      probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/a?token=aaaaaaaa", content_type: nil)
      store.insert_repeater("http://acme.test/r", "GET /r?token=cccccccc HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice,
        false, true, nil, 0)
      scope = Gori::Scope.load(store)
      scope.add("include", "host", "acme.test")
      ids = Gori::Probe::Scan.flow_ids(store, nil)

      budget = Gori::Probe::Scan::Budget.new(0)
      Gori::Probe::Scan.scan_all(store, ids, active: true, scope: scope, active_budget: budget)
      # Nothing was sent, so the cap was reached — which is the question `active_flows_capped`
      # should answer, rather than `ids.size > limit` on a pre-filter count.
      budget.exhausted?.should be_true
    end
  end

  # The disabled-rule set is the only thing between an ACTIVE rule the operator switched off
  # and a real request. Its read used to degrade to an EMPTY set — "nothing is disabled" — on
  # a store error, which is a fail-OPEN on the half of this config that authorises traffic.
  it "skips ACTIVE probing when the disabled-rule list could not be read" do
    with_store do |store|
      probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/a?token=aaaaaaaa", content_type: nil)
      scope = Gori::Scope.load(store)
      scope.add("include", "host", "acme.test")
      ids = Gori::Probe::Scan.flow_ids(store, nil)
      degraded = Gori::Probe::Scan::RuleConfig.new(Set(String).new, [] of Gori::Probe::CustomRule, degraded: true)
      said = [] of String
      groups = Gori::Probe::Scan.scan_all(store, ids, active: true, scope: scope, rules: degraded,
        on_error: ->(where : String, ex : Exception) { said << "#{where}: #{ex.message}"; nil })[0]
      # It is NAMED, not silent — a scan that quietly stopped probing would read as clean.
      said.first.should contain("active probing was skipped")
      # …and the request-free passive half still ran.
      groups.count { |g| g.code == "secret_in_url" }.should eq(1)
    end
  end

  it "sends active probes when the scope ALLOWLISTS the target" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=hi", content_type: nil)
      scope = Gori::Scope.load(store)
      scope.add("include", "host", "acme.test")
      fake = CountingBackend.new(Gori::Fuzz::Origin.new(detail.row.scheme, detail.row.host, detail.row.port))
      Gori::Probe::Active.analyze(detail, outbound: Gori::Outbound.interactive(scope), overrides: nil, backend: fake)
      fake.sent.should be > 0 # an include rule (no exclude, sandbox off) lets the probe through
    end
  end

  # --- surface dedup across one scan (`seen:`) --------------------------------------------

  it "probes a surface once per `seen` set, whatever its parameter values" do
    with_store do |store|
      first = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=one", content_type: nil)
      again = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=two", content_type: nil)
      other = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/t?q=one", content_type: nil)
      fake = CountingBackend.new(Gori::Fuzz::Origin.new(first.row.scheme, first.row.host, first.row.port))
      seen = Set(String).new
      Gori::Probe::Active.analyze(first, outbound: ungated_outbound, overrides: nil, backend: fake, seen: seen)
      once = fake.sent
      once.should be > 0
      seen.should_not be_empty
      # Same method, path and parameter NAMES: every rule's dedup key is already in the set.
      Gori::Probe::Active.fresh?(again, Gori::Probe::Active::Options::DEFAULT, Set(String).new, seen).should be_false
      Gori::Probe::Active.analyze(again, outbound: ungated_outbound, overrides: nil, backend: fake, seen: seen)
      fake.sent.should eq(once)
      # A different path is a different surface.
      Gori::Probe::Active.fresh?(other, Gori::Probe::Active::Options::DEFAULT, Set(String).new, seen).should be_true
      Gori::Probe::Active.analyze(other, outbound: ungated_outbound, overrides: nil, backend: fake, seen: seen)
      fake.sent.should be > once
    end
  end

  it "reports a short-circuited flow as not fresh (so it never spends the active budget)" do
    with_store do |store|
      id = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "https", host: "acme.test", port: 443,
        method: "GET", target: "/s?q=hi", http_version: "HTTP/1.1",
        head: "GET /s?q=hi HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice, body: nil,
        short_circuited: true, source: Gori::FlowSource::Kind::Proxy))
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: id, status: 200, head: "HTTP/1.1 200 OK\r\n\r\n".to_slice))
      detail = store.get_flow(id).not_nil!
      # A rule WOULD apply to this surface — the only reason it is not fresh is the stub —
      # so this proves the short-circuit guard, not a missing insertion point.
      Gori::Probe::Active.fresh?(detail, Gori::Probe::Active::Options::DEFAULT,
        Set(String).new, Set(String).new).should be_false
    end
  end

  it "keeps probing every flow in isolation when no `seen` set is passed" do
    with_store do |store|
      first = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=one", content_type: nil)
      again = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=two", content_type: nil)
      fake = CountingBackend.new(Gori::Fuzz::Origin.new(first.row.scheme, first.row.host, first.row.port))
      Gori::Probe::Active.analyze(first, outbound: ungated_outbound, overrides: nil, backend: fake)
      once = fake.sent
      Gori::Probe::Active.analyze(again, outbound: ungated_outbound, overrides: nil, backend: fake)
      fake.sent.should eq(once * 2)
    end
  end

  # --- per-rule error isolation (the headless path used to have none) ---------------------
  #
  # The TUI analyzer has always wrapped each rule in its own rescue (execute_active), so a rule
  # that raised was merely skipped there. Active.analyze — the CLI / MCP path — had no such
  # rescue, so the SAME rule killed a whole `gori run probe` batch. These pin the parity.

  it "isolates a rule that raises and keeps running the rest" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=hi", content_type: nil)
      scope = Gori::Scope.load(store)
      scope.add("include", "host", "acme.test")
      origin = Gori::Fuzz::Origin.new(detail.row.scheme, detail.row.host, detail.row.port)
      backend = RaisingBackend.new(origin)
      failed = [] of String
      dets = Gori::Probe::Active.analyze(detail, outbound: Gori::Outbound.interactive(scope), overrides: nil,
        backend: backend, on_error: ->(where : String, _ex : Exception) { failed << where; nil })
      dets.should be_empty # nothing could be detected — every send blew up
      # ...but the loop did not abort on the first raise: more than one rule got to run and
      # report. Without the rescue this example never reaches an assertion at all.
      failed.size.should be > 1
      backend.sent.should eq(failed.size)
    end
  end

  it "still produces a later rule's finding after an earlier rule raises" do
    with_store do |store|
      # An ACAO on the captured response is cors_reflection's gate; reflected_param (RULES[0])
      # sends first and is the one that dies.
      detail = probe_capture_flow(store,
        "HTTP/1.1 200 OK\r\nAccess-Control-Allow-Origin: https://app.acme.test\r\n\r\n",
        target: "/s?q=hi", content_type: nil)
      scope = Gori::Scope.load(store)
      scope.add("include", "host", "acme.test")
      origin = Gori::Fuzz::Origin.new(detail.row.scheme, detail.row.host, detail.row.port)
      failed = [] of String
      dets = Gori::Probe::Active.analyze(detail, outbound: Gori::Outbound.interactive(scope), overrides: nil,
        backend: FlakyCorsBackend.new(origin),
        on_error: ->(where : String, _ex : Exception) { failed << where; nil })
      # on_error carries the RULE id; the Detection carries its own finding CODE.
      failed.should eq(["reflected_param"])                    # the first rule died...
      dets.map(&.code).should contain("cors_arbitrary_origin") # ...a later rule still reported
    end
  end

  it "reports no scan errors on a clean Scan.scan_flows run" do
    with_store do |store|
      probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/a?token=aaaaaaaa", content_type: nil)
      ids = Gori::Probe::Scan.flow_ids(store, nil)
      failed = [] of String
      dets = Gori::Probe::Scan.scan_flows(store, ids, active: false,
        on_error: ->(where : String, _ex : Exception) { failed << where; nil })
      failed.should be_empty
      dets.should_not be_empty
    end
  end

  it "detects a canary reflected ONLY in a response header (e.g. Location)" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/go?url=here", content_type: nil)
      plan = Gori::Probe::Active::PRIMARY.plan(detail).not_nil!
      canary = plan.params.first.canary
      result = Gori::Repeater::Result.new(
        "HTTP/1.1 302 Found\r\nLocation: https://site/?url=#{canary}\r\n\r\n".to_slice,
        Bytes.empty, nil, 1_i64)
      dets = Gori::Probe::Active::PRIMARY.detections(plan, result, detail)
      dets.size.should eq(1)
      dets.first.code.should eq("reflected_param")
    end
  end

  # The canary carries a `"'<>` marker; the grade is decided by which of those characters came
  # back VERBATIM, not by "the value came back" (which is true of correctly-escaped output too).
  it "grades a reflection by which marker characters survived" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=hi", content_type: nil)
      plan = Gori::Probe::Active::PRIMARY.plan(detail).not_nil!
      canary = plan.params.first.canary
      raw = Gori::Probe::Active::ReflectedParam.probe_value(canary)
      html_head = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n"
      res = ->(head : String, body : String) do
        Gori::Repeater::Result.new(head.to_slice, body.to_slice, nil, 1_i64)
      end

      # `<` came back raw in HTML → tag injection possible → the historic Medium.
      d = Gori::Probe::Active::PRIMARY.detections(plan, res.call(html_head, "<p>#{raw}</p>"), detail).first
      d.severity.should eq(Gori::Store::Severity::Medium)
      d.title.should contain("unencoded")

      # Same raw echo in a JSON body: not an HTML sink → Low.
      json_head = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n"
      Gori::Probe::Active::PRIMARY.detections(plan, res.call(json_head, %({"q":"#{raw}"})), detail)
        .first.severity.should eq(Gori::Store::Severity::Low)

      # A JSON profile mentioning HTML is still JSON, so raw markup does not receive HTML severity.
      profiled_json = "HTTP/1.1 200 OK\r\nContent-Type: application/json; profile=text/html\r\n\r\n"
      Gori::Probe::Active::PRIMARY.detections(plan, res.call(profiled_json, %({"q":"#{raw}"})), detail)
        .first.severity.should eq(Gori::Store::Severity::Low)

      # Quotes survived but `<` was escaped: Medium where one of them ends the attribute that holds the
      # value, else Low.
      attr_echo = %(<a title="#{canary}"'&lt;&gt;">x</a>)
      Gori::Probe::Active::PRIMARY.detections(plan, res.call(html_head, attr_echo), detail)
        .first.severity.should eq(Gori::Store::Severity::Medium)
      attr_echo = %(<a title="a">#{canary}"'&lt;&gt;</a>)
      d2 = Gori::Probe::Active::PRIMARY.detections(plan, res.call(html_head, attr_echo), detail).first
      d2.severity.should eq(Gori::Store::Severity::Low)
      d2.title.should contain("attribute context")

      # Everything escaped → a reflection POINT, not a vulnerability → Info, not Medium.
      escaped = "<p>#{canary}&quot;&#39;&lt;&gt;</p>"
      d3 = Gori::Probe::Active::PRIMARY.detections(plan, res.call(html_head, escaped), detail).first
      d3.severity.should eq(Gori::Store::Severity::Info)
      d3.title.should contain("escaped or filtered")

      # Quotes escaped, then the page's OWN `</p>` follows. The `<` is markup, not our marker:
      # the stepped read stops at the unmatched `>` and keeps nothing, so this is Info, not a
      # false "tag injection". A survival is trusted only when all four marker positions resolve.
      own_markup = "<p>#{canary}&quot;&#39;</p>"
      d4 = Gori::Probe::Active::PRIMARY.detections(plan, res.call(html_head, own_markup), detail).first
      d4.severity.should eq(Gori::Store::Severity::Info)
    end
  end

  # `json_encode` into an inline script escapes the double quote and nothing else, so `</script>`
  # still breaks out; `addslashes` escapes both quotes and leaves `<` raw. Reading the marker as a
  # strict prefix stopped at the backslash and graded both as "escaped".
  it "reads past an escaped quote to the raw `<` behind it" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=hi", content_type: nil)
      plan = Gori::Probe::Active::PRIMARY.plan(detail).not_nil!
      canary = plan.params.first.canary
      html_head = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n"
      {
        %(<script>var search = "#{canary}\\"'<>";</script>),
        %(<p>You searched for #{canary}\\"\\'<></p>),
      }.each do |body|
        d = Gori::Probe::Active::PRIMARY.detections(plan,
          Gori::Repeater::Result.new(html_head.to_slice, body.to_slice, nil, 1_i64), detail).first
        d.severity.should eq(Gori::Store::Severity::Medium)
        d.title.should contain("tag injection")
      end
    end
  end

  # With escapes stepped over, a survival is a subsequence of the marker, so a longer one is not
  # always the weaker sink: `"'>` (an escaped `<`) outnumbers `<>` (raw tags behind escaped quotes).
  it "grades the raw `<` sink above a longer quote-only survival elsewhere in the page" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=hi", content_type: nil)
      plan = Gori::Probe::Active::PRIMARY.plan(detail).not_nil!
      canary = plan.params.first.canary
      body = %(<input value="#{canary}"'&lt;>"><p>#{canary}\\"\\'<></p>)
      d = Gori::Probe::Active::PRIMARY.detections(plan,
        Gori::Repeater::Result.new("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n".to_slice,
          body.to_slice, nil, 1_i64), detail).first
      d.severity.should eq(Gori::Store::Severity::Medium)
    end
  end

  # A value routinely lands in several places in one response, and the ESCAPED one is as likely
  # to come first as the raw one — a value is only as safe as its weakest sink.
  it "grades on the weakest sink when the value is reflected more than once" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=hi", content_type: nil)
      plan = Gori::Probe::Active::PRIMARY.plan(detail).not_nil!
      canary = plan.params.first.canary
      raw = Gori::Probe::Active::ReflectedParam.probe_value(canary)
      # Escaped in the page text FIRST, raw inside a later script block.
      body = "<p>#{canary}&quot;&#39;&lt;&gt;</p><script>var q=\"#{raw}\";</script>"
      d = Gori::Probe::Active::PRIMARY.detections(plan,
        Gori::Repeater::Result.new("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n".to_slice,
          body.to_slice, nil, 1_i64), detail).first
      d.severity.should eq(Gori::Store::Severity::Medium)
      d.title.should contain("unencoded")
    end
  end

  # Same reasoning across the head/body split: a header echo must not mask a raw body echo.
  it "grades on the weakest sink across the response head and body" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=hi", content_type: nil)
      plan = Gori::Probe::Active::PRIMARY.plan(detail).not_nil!
      canary = plan.params.first.canary
      raw = Gori::Probe::Active::ReflectedParam.probe_value(canary)
      head = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nX-Echo: #{canary}\r\n\r\n"
      d = Gori::Probe::Active::PRIMARY.detections(plan,
        Gori::Repeater::Result.new(head.to_slice, "<p>#{raw}</p>".to_slice, nil, 1_i64), detail).first
      d.severity.should eq(Gori::Store::Severity::Medium)
    end
  end

  # A raw `<` in a header, or in the body of a redirect no browser renders, is not a tag.
  it "keeps Medium for a raw `<` in a page that a browser renders" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=hi", content_type: nil)
      plan = Gori::Probe::Active::PRIMARY.plan(detail).not_nil!
      raw = Gori::Probe::Active::ReflectedParam.probe_value(plan.params.first.canary)
      {
        {"HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nX-Echo: #{raw}\r\n\r\n", "<p>hi</p>"},
        {"HTTP/1.1 302 Found\r\nContent-Type: text/html\r\nLocation: /n\r\n\r\n", "<a href=\"/n\">#{raw}</a>"},
      }.each do |head, body|
        d = Gori::Probe::Active::PRIMARY.detections(plan,
          Gori::Repeater::Result.new(head.to_slice, body.to_slice, nil, 1_i64), detail).first
        d.severity.should eq(Gori::Store::Severity::Low), head
      end
    end
  end

  # The marker has to reach the server as real characters, and the canary must still be findable.
  it "sends the marker URL-encoded in the query and JSON-escaped in a body" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=hi", content_type: nil)
      plan = Gori::Probe::Active::PRIMARY.plan(detail).not_nil!
      canary = plan.params.first.canary
      req = String.new(plan.request)
      req.should contain("q=#{canary}%22%27%3C%3E")
      req.should_not contain("<") # nothing raw on the request line

      body_detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/api", method: "POST",
        req_headers: "Content-Type: application/json\r\n", req_body: %({"q":"hi"}), content_type: nil)
      unsafe = Gori::Probe::Active::Options.new(allow_unsafe: true)
      jplan = Gori::Probe::Active::ReflectedParam.new.plan(body_detail, unsafe).not_nil!
      jc = jplan.params.first.canary
      String.new(jplan.request).should contain(%(#{jc}\\"'<>))
    end
  end

  it "skips active analysis safely when active probe target connection fails or yields no plan" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/no-params", content_type: nil)
      dets = Gori::Probe::Active.analyze(detail, outbound: ungated_outbound, overrides: nil)
      dets.should be_empty
    end
  end
end

describe "Gori::Probe::Active (manual run estimate)" do
  it "requests_per_flow is a sane bounded range for every built-in active rule" do
    Gori::Probe::Active::RULES.each do |rule|
      r = rule.requests_per_flow
      r.begin.should be >= 1
      r.end.should be >= r.begin
      # Nothing floods a single flow with probes. The exceptions are the OFF-BY-DEFAULT, opt-in
      # rules, which run only when the operator explicitly enables them: request_smuggling (an h1
      # aggressive flow: 2 baselines + 5 variants × 2 timing probes [CL.TE/TE.CL/TE.TE/Expect/
      # Expect-obf] + 3 controls + the differential's 2 controls and 4 members = 21) and sqli_time_based (2
      # baselines + 2 families × 2 delays × 2 params) — see Probe::DEFAULT_DISABLED_RULES.
      # `sqli_error_based` asks a parameter whose probe crashed the handler for the parity of its quotes,
      # and ssti and cmd_injection ask about fewer parameters when the server refused them all.
      # The other default rules reach past 9 only when a probe already looks like a hit: backslash_powered,
      # sqli_boolean_based and nosql_operator_injection ask their pairs twice more after three
      # controls (the time-based rules repeat theirs),
      # path_normalization_bypass and forbidden_method_bypass add their controls and two repeats, and
      # lfi_param_traversal asks what confines the value. Those five rules look at up to 6 parameters.
      cap = {"request_smuggling" => 21, "backslash_powered" => 54, "sqli_boolean_based" => 210,
             "nosql_operator_injection" => 54, "lfi_param_traversal" => 11, "path_normalization_bypass" => 25, "forbidden_method_bypass" => 14,
             "sqli_error_based" => 84, "ssti" => 12, "cmd_injection" => 12, "sqli_time_based" => 18, "cmd_injection_time_based" => 10,
             # Two or four requests a parameter, thirteen for one that looks like a hit; the key and two forged tokens.
             "backend_request_injection" => 88, "jwt_key_confusion" => 11,
             # Three unless the detour works, in either spelling of its slash.
             "path_segment_traversal" => 12}[rule.info.id]? || 9
      r.end.should be <= cap
    end
    by_id = Gori::Probe::Active::RULES.to_h { |rule| {rule.info.id, rule.requests_per_flow} }
    # The three paired rules: the captured request and one leg per pair (`PairedRule`); only a page
    # that moved costs the second baseline, the other legs, three controls and two repeats a pair.
    # A param has one pair, or up to four for sqli_boolean_based; 6 params at most, and there two ids of the path.
    by_id["backslash_powered"].should eq(2..54)
    # TimeBlindSqli (off-by-default): TWO baselines + 2 delays × 2 families × 2 params, and those
    # again to confirm → 6..18.
    by_id["sqli_boolean_based"].should eq(2..210)
    by_id["nosql_operator_injection"].should eq(2..54)
    by_id["sqli_time_based"].should eq(4..18)
    # The bypass family each carry a control leg, so none of them is a single request:
    # forbidden_bypass probe+control, both again and each on an unknown path, url_rewrite_bypass probe+control+control2, an unknown path and two more
    # rounds (each goes out only while the ones before it show another page),
    # path_normalization_bypass 8-10 variants, + their controls once a variant is served.
    by_id["forbidden_bypass"].should eq(1..7)
    by_id["url_rewrite_bypass"].should eq(1..9)
    by_id["forbidden_method_bypass"].should eq(1..14)
    by_id["jwt_signature_not_verified"].should eq(2..7)
    by_id["jwt_key_confusion"].should eq(1..11)
    by_id["graphql_csrf"].should eq(1..5)
    by_id["csrf_token_unchecked"].should eq(1..3)
    by_id["backend_request_injection"].should eq(2..88)
    by_id["lfi_param_traversal"].should eq(2..11)
    by_id["ssti"].should eq(1..12)
    by_id["cmd_injection"].should eq(1..12)
    by_id["path_normalization_bypass"].should eq(5..25)
    by_id["ratelimit_bypass"].should eq(1..8)
    # The off-by-default request-smuggling detector: two baselines that do not answer alike are the
    # floor, and an h1 aggressive flow where everything hangs is the ceiling (2 baselines + 5 variants ×
    # 2 timing probes + 3 controls + the differential's 2 controls and 4 members = 21).
    by_id["request_smuggling"].should eq(2..21)
    by_id["reflected_param"].should eq(1..8)
    by_id["crlf_injection"].should eq(1..8)
    # cors_reflection: a foreign origin, then a look-alike only when the first was refused;
    # `null` once per host, in cors_null_active.
    by_id["cors_reflection"].should eq(1..2)
    by_id["cors_null_active"].should eq(1..1)
    # One request where nothing is wrong; the controls follow what looks like a hit.
    by_id["reflected_context"].should eq(1..6)
    by_id["reflected_query"].should eq(1..2)
    by_id["ssrf_error"].should eq(1..2)
    by_id["identity_header_bypass"].should eq(1..8)
    by_id["api_version_bypass"].should eq(1..8)
    by_id["signed_url_unchecked"].should eq(1..4)
    by_id["directory_listing_active"].should eq(1..1)
    by_id["cloud_bucket_listing_active"].should eq(1..2)
    by_id["reflected_path"].should eq(1..4)
    by_id["reflected_navigation"].should eq(1..8)
    by_id["path_segment_traversal"].should eq(3..12)
    by_id["jsonp_active"].should eq(1..2)
    by_id["csrf_unprotected"].should eq(1..2)
    by_id["csrf_as_get"].should eq(1..3)
    by_id["oauth_redirect_uri"].should eq(1..4)
  end

  it "estimate_label renders a fixed count and a range" do
    Gori::Probe::Active.estimate_label(1..1).should eq("1 req/flow")
    Gori::Probe::Active.estimate_label(1..3).should eq("1–3 req/flow")
  end

  it "estimates the applicable rules for a GET with a reflectable query param + CORS" do
    with_store do |store|
      detail = probe_capture_flow(store,
        "HTTP/1.1 200 OK\r\nAccess-Control-Allow-Origin: https://evil.test\r\nContent-Type: text/html\r\n\r\n",
        target: "/search?q=hi", body: "<p>hi</p>")
      a = Gori::Probe::Analyzer.new(store, Gori::Scope.load(store),
        Channel(Gori::Store::FlowEvent).new(1), Gori::Probe::Mode::Passive, true)
      est = a.active_estimate(detail)
      # reflected_param, cors_reflection, backslash_powered all apply — plus crlf_injection, ssti,
      # sqli_error_based and sqli_boolean_based, which reuse the same reflectable-query-param gate;
      # nosql_operator_injection, verbose_error, cmd_injection and backend_request_injection reuse it too. insecure_http_methods, exposed_files_active, ops_endpoints_active and api_docs_active apply
      # to any GET (their own OPTIONS/TRACE and file fetches, deduped per host / per origin).
      # sqli_time_based also gates on the query param but is off-by-default, so the estimate omits it.
      est.map(&.info.id).sort!.should eq(["api_docs_active", "backend_request_injection", "backslash_powered", "cmd_injection", "cors_null_active", "cors_reflection", "crlf_injection", "exposed_files_active", "insecure_http_methods", "nosql_operator_injection", "ops_endpoints_active", "reflected_param", "sqli_boolean_based", "sqli_error_based", "ssti", "verbose_error"])
      # reflected_param (8) + cors_reflection (≤2) + cors_null_active (1) + backslash_powered (≤54) + crlf_injection (8) + ssti (12) + sqli_error_based (≤84) + sqli_boolean_based (≤210) + insecure_http_methods (2) + nosql_operator_injection (≤54) + exposed_files_active (8) + ops_endpoints_active (4) + api_docs_active (9) + verbose_error (1) + cmd_injection (12) + backend_request_injection (≤88) = 557
      est.sum(&.requests.end).should eq(557)
    end
  end

  it "omits a disabled active rule from the estimate" do
    with_store do |store|
      store.set_probe_disabled_rules(Set{"cors_reflection", "cors_null_active"})
      detail = probe_capture_flow(store,
        "HTTP/1.1 200 OK\r\nAccess-Control-Allow-Origin: https://evil.test\r\nContent-Type: text/html\r\n\r\n",
        target: "/search?q=hi")
      a = Gori::Probe::Analyzer.new(store, Gori::Scope.load(store),
        Channel(Gori::Store::FlowEvent).new(1), Gori::Probe::Mode::Passive, true)
      # RULES order (both CORS rules disabled): reflected_param, backslash_powered, sqli_error_based,
      # sqli_boolean_based, then the other reflectable-query-param rules crlf_injection and ssti,
      # then the host-level insecure_http_methods, nosql_operator_injection on the same param, and
      # the per-origin exposed_files_active, ops_endpoints_active and api_docs_active, then verbose_error, cmd_injection and backend_request_injection on the param. sqli_time_based sits in the registry between them but
      # is off-by-default, so it is omitted.
      a.active_estimate(detail).map(&.info.id).should eq(["reflected_param", "backslash_powered", "sqli_error_based", "sqli_boolean_based", "crlf_injection", "ssti", "insecure_http_methods", "nosql_operator_injection", "exposed_files_active", "ops_endpoints_active", "api_docs_active", "verbose_error", "cmd_injection", "backend_request_injection"])
    end
  end

  it "estimates only the host-level check for an unsafe-method / paramless / non-CORS flow" do
    with_store do |store|
      a = Gori::Probe::Analyzer.new(store, Gori::Scope.load(store),
        Channel(Gori::Store::FlowEvent).new(1), Gori::Probe::Mode::Passive, true)
      # No param/CORS/denied signal ⇒ only the method-independent checks apply: insecure_http_methods
      # (OPTIONS/TRACE) and the per-origin anonymous GETs of exposed_files_active, ops_endpoints_active and api_docs_active;
      # the targeted param checks do not.
      post = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/x?q=1", method: "POST")
      a.active_estimate(post).map(&.info.id).should eq(["insecure_http_methods", "exposed_files_active", "ops_endpoints_active", "api_docs_active"])
      # …but the allow_unsafe estimate (the run popup's opt-in) surfaces the reflectable-param check.
      unsafe_est = a.active_estimate(post, Gori::Probe::Active::Options.new(allow_unsafe: true))
      unsafe_est.map(&.info.id).should contain("reflected_param")
      # GET with no params + no ACAO has nothing param-shaped to test, opt-in or not; only the
      # origin-level file and spec checks join the host-level one.
      bare = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/nothing")
      a.active_estimate(bare).map(&.info.id).should eq(["insecure_http_methods", "exposed_files_active", "ops_endpoints_active", "api_docs_active"])
      a.active_estimate(bare, Gori::Probe::Active::Options.new(allow_unsafe: true)).map(&.info.id).should eq(["insecure_http_methods", "exposed_files_active", "ops_endpoints_active", "api_docs_active"])
    end
  end

  it "run_active_now runs regardless of mode / notify choice without raising" do
    with_store do |store|
      detail = probe_capture_flow(store,
        "HTTP/1.1 200 OK\r\nAccess-Control-Allow-Origin: https://evil.test\r\n\r\n",
        target: "/search?q=hi")
      scope = Gori::Scope.load(store)
      {Gori::Probe::Mode::Passive, Gori::Probe::Mode::Off}.each do |mode|
        a = Gori::Probe::Analyzer.new(store, scope, Channel(Gori::Store::FlowEvent).new(1), mode, true)
        a.start
        # Every notify mode; sends to acme.test won't resolve, so the error is swallowed and the
        # Always completion is suppressed (errored run — verified by not raising).
        Gori::Miner::NotifyMode.values.each { |n| a.run_active_now(detail, notify: n) }
        # The unsafe-method opt-in path must also run without raising (a POST manual scan).
        post = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/x?q=1", method: "POST")
        a.run_active_now(post, allow_unsafe: true)
        sleep 50.milliseconds
        a.stop
      end
    end
  end
end

# Every active rule but `only` switched off, as the store records it: a default-OFF rule is
# switched ON by its presence, so it is left out.
private def only_rule(id : String) : Set(String)
  Gori::Probe::Active::RULES.map(&.info.id).reject { |i| i == id || Gori::Probe::DEFAULT_DISABLED_RULES.includes?(i) }.to_set
end

# A loopback origin that answers every request on its own connection with `acao` echoing the
# request's Origin (no credentials), or with a fixed allowlisted origin. Returns the requests seen.
private def with_cors_server(echo : Bool, &)
  server = TCPServer.new("127.0.0.1", 0)
  seen = [] of String
  spawn do
    while sock = server.accept?
      begin
        buf = Bytes.new(16384)
        n = sock.read(buf)
        req = String.new(buf[0, n])
        seen << req if n > 0
        origin = req.match(/^Origin: (.*)\r$/m).try(&.[1]) || ""
        acao = echo ? origin : "https://app.example"
        sock << "HTTP/1.1 200 OK\r\nAccess-Control-Allow-Origin: #{acao}\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}"
        sock.flush
      rescue
      ensure
        sock.close rescue nil
      end
    end
  end
  begin
    yield server.local_address.port, seen
  ensure
    server.close
  end
end

private def loopback_cors_flow(store, port : Int32) : Gori::Store::FlowDetail
  head = "GET /api HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\n\r\n"
  id = store.insert_flow(Gori::Store::CapturedRequest.new(created_at: 1_000_i64, scheme: "http", host: "127.0.0.1",
    port: port, method: "GET", target: "/api", http_version: "HTTP/1.1", head: head.to_slice, body: nil,
    source: Gori::FlowSource::Kind::Proxy))
  store.update_response(Gori::Store::CapturedResponse.new(flow_id: id, status: 200,
    head: "HTTP/1.1 200 OK\r\nVary: Origin\r\n\r\n".to_slice, body: nil, reason: "OK",
    content_type: nil, duration_us: 1_i64))
  store.get_flow(id).not_nil!
end

# `Rule#stop_after?` is read by BOTH send loops: `Active.analyze` (headless) and
# `Analyzer#execute_active` (TUI). cors_reflection stops after a leg that echoes its origin
# without credentials, so one request goes out instead of two.
describe "Gori::Probe::Active::Rule#stop_after? (both send loops)" do
  [{true, 1}, {false, 2}].each do |echo, expected|
    it "Active.analyze sends #{expected} cors_reflection request(s) when the server #{echo ? "echoes" : "does not echo"}" do
      with_cors_server(echo) do |port, seen|
        with_store do |store|
          Gori::Probe::Active.analyze(loopback_cors_flow(store, port), outbound: ungated_outbound, overrides: nil,
            disabled: only_rule("cors_reflection"))
        end
        seen.size.should eq(expected)
      end
    end

    it "Analyzer#execute_active sends #{expected} cors_reflection request(s) when the server #{echo ? "echoes" : "does not echo"}" do
      with_cors_server(echo) do |port, seen|
        with_store do |store|
          store.set_probe_disabled_rules(only_rule("cors_reflection"))
          scope = Gori::Scope.load(store)
          scope.add("include", "host", "127.0.0.1")
          a = Gori::Probe::Analyzer.new(store, scope, Channel(Gori::Store::FlowEvent).new(1), Gori::Probe::Mode::Active, false)
          a.start
          a.run_active_now(loopback_cors_flow(store, port))
          # Poll to a deadline, then a grace period for any request the loop should NOT have sent.
          deadline = Time.instant + 8.seconds
          while seen.size < expected && Time.instant < deadline
            sleep 20.milliseconds
          end
          sleep 300.milliseconds
          a.stop
        end
        seen.size.should eq(expected)
      end
    end
  end
end

describe "Gori::Probe::Active early stops" do
  html = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n"
  ok = {"200 OK", "", "<p>account page</p>"}
  denied = {"403 Forbidden", "", "no"}
  root = {"200 OK", "", "home"}

  # {rule, capture status, target, what the origin answers in order (the last one repeats), requests}
  [
    {"forbidden_bypass", 403, "/admin", [denied], 1},
    {"forbidden_bypass", 403, "/admin", [ok, denied], 4},     # the second probe was denied
    {"forbidden_bypass", 403, "/admin", [ok, denied, ok], 3}, # a pool that takes turns
    {"forbidden_bypass", 403, "/admin", [ok], 2},             # the gate is open
    {"forbidden_method_bypass", 403, "/admin", [denied], 1},
    {"forbidden_method_bypass", 403, "/admin", [ok, denied], 4}, # then the leg on an unknown path, and again
    {"forbidden_method_bypass", 403, "/admin", [ok], 2},         # the gate is open
    {"url_rewrite_bypass", 403, "/admin", [denied], 1},
    {"url_rewrite_bypass", 403, "/admin", [root], 2},               # the header was ignored
    {"url_rewrite_bypass", 403, "/admin", [ok, root], 5},           # an unknown path too, and the second probe got the root
    {"url_rewrite_bypass", 403, "/admin", [ok, root, ok], 3},       # the root moves
    {"url_rewrite_bypass", 403, "/admin", [ok, root, root, ok], 4}, # any path gets that page
    {"ssti", 200, "/s?q=1", [ok], 1},
    {"backslash_powered", 200, "/s?q=1", [ok, denied], 3}, # the captured request is denied too
    {"backslash_powered", 200, "/s?q=1", [ok], 3},         # the quotes and `\\`
  ].each do |id, status, target, answers, sent|
    it "#{id} sends #{sent} when the origin answers #{answers.map(&.[0][0, 3]).join(", ")}" do
      with_store do |store|
        flow = probe_capture_flow(store, status == 200 ? html : "HTTP/1.1 403 Forbidden\r\n\r\n",
          target: target, status: status, body: "x")
        n = -1
        origin = ProbeSimOrigin.new(->(_req : String) { answers[{n += 1, answers.size - 1}.min] })
        Gori::Probe::Active::UrlRewriteBypass::ROOTS.clear
        probe_run_only(id, flow, origin)
        origin.wire.size.should eq(sent)
      end
    end
  end

  # No sleep is injected, and no quote is sent, once a baseline has already declined the flow.
  it "stops the timing rules at a baseline that was not read in full" do
    with_store do |store|
      flow = probe_capture_flow(store, html, target: "/s?id=1", body: "x")
      head = "HTTP/1.1 200 OK\r\n\r\n".to_slice
      whole = Gori::Repeater::Result.new(head, "x".to_slice, nil, 1_i64)
      cut = Gori::Repeater::Result.new(head, "x".to_slice, nil, 1_i64, incomplete: true)
      [Gori::Probe::Active::TimeBlindSqli.new, Gori::Probe::Active::CmdInjectionTimeBased.new].each do |rule|
        plan = rule.plan(flow).not_nil!
        rule.stop_after?(plan, [whole]).should be_false
        rule.stop_after?(plan, [whole, whole]).should be_false
        rule.stop_after?(plan, [whole, cut]).should be_true
      end
      rule = Gori::Probe::Active::ErrorBasedSqli.new
      plan = rule.plan(flow).not_nil!
      rule.stop_after?(plan, [cut]).should be_true
      rule.stop_after?(plan, [whole]).should be_false
      rule.stop_after?(plan, [whole, whole]).should be_true # the probe leaked nothing
    end
  end
end

describe "Gori::Probe::Active cache busters on static files" do
  rules = {Gori::Probe::Active::ReflectedParam.new, Gori::Probe::Active::BooleanBlindSqli.new, Gori::Probe::Active::CrlfInjection.new}
  aggressive = Gori::Probe::Active::Options.new(allow_unsafe: true, aggressive: true)
  probed = ->(store : Gori::Store, target : String, type : String, opts : Gori::Probe::Active::Options) {
    flow = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: #{type}\r\n\r\n", target: target,
      content_type: type, body: "x")
    keys = rules.map(&.dedup_key(flow, opts))
    keys.should eq(rules.map(&.plan(flow, opts).try(&.dedup_key)))
    keys.all?
  }
  default = Gori::Probe::Active::Options::DEFAULT

  it "are not probed, and everything else still is" do
    with_store do |store|
      probed.call(store, "/app.js?v=3", "text/javascript", default).should be_false
      probed.call(store, "/logo.png?v=3&utm_source=x", "image/png", default).should be_false
      probed.call(store, "/app.js?v=3", "text/javascript", aggressive).should be_true
      # A parameter with a name of its own, a handler with no extension, and one that answers HTML.
      probed.call(store, "/app.js?v=3&lang=en", "text/javascript", default).should be_true
      probed.call(store, "/image?v=3", "image/png", default).should be_true
      probed.call(store, "/logo.png?v=3", "text/html", default).should be_true
      probed.call(store, "/page?v=3", "text/html", default).should be_true
    end
  end
end

describe "Gori::Probe::Active.url_authority" do
  ua = ->(s : String) { Gori::Probe::Active.url_authority(s) }

  it "parses an absolute URL's host (and port), lower-cased" do
    ua.call("https://gori-redir-probe.example").should eq({"gori-redir-probe.example", nil})
    ua.call("https://gori-redir-probe.example/x?y=1").should eq({"gori-redir-probe.example", nil})
    ua.call("https://gori-redir-probe.example:8443/x").should eq({"gori-redir-probe.example", 8443})
    ua.call("http://HOST.TEST/").should eq({"host.test", nil})
    ua.call("//scheme-relative.test/x").should eq({"scheme-relative.test", nil})
    ua.call("http://[::1]:9000/").should eq({"::1", 9000})
  end

  it "returns the host AFTER userinfo (rejects the user@host redirect trick)" do
    ua.call("https://gori-redir-probe.example@evil.test/").should eq({"evil.test", nil})
    ua.call("https://gori-redir-probe.example:pass@evil.test:81/").should eq({"evil.test", 81})
  end

  it "is nil for a relative value — even one carrying :// inside the query" do
    ua.call("/go?next=https://evil.test").should be_nil
    ua.call("relative/path").should be_nil
    ua.call("/account").should be_nil
    ua.call("").should be_nil
  end
end

# The headless scan orchestrator (`gori run probe` + MCP probe_scan) must honour the SAME
# Rules sub-tab config the TUI Analyzer does — disabled built-ins stay off, custom rules run.
# Before this, Scan called Passive.analyze/Active.analyze with neither, so a headless scan
# silently re-reported rules the operator had turned off and never ran a custom rule at all.
describe "Gori::Probe::Scan rules config parity" do
  it "honours the operator's disabled built-ins in a headless passive scan" do
    with_store do |store|
      probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/a?token=aaaaaaaa", content_type: nil)
      ids = Gori::Probe::Scan.flow_ids(store, nil)

      before = Gori::Probe::Scan.scan_flows(store, ids, active: false)
      before.count { |d| d.code == "secret_in_url" }.should eq(1)

      store.set_probe_disabled_rules(Set{"secret_in_url"})
      after = Gori::Probe::Scan.scan_flows(store, ids, active: false)
      after.count { |d| d.code == "secret_in_url" }.should eq(0)
    end
  end

  # `probe_disabled_rules` stores the operator's DEVIATION FROM DEFAULT, so membership FLIPS
  # meaning for `DEFAULT_DISABLED_RULES` ids — which is why `Probe.rule_disabled?` exists and why
  # issue.cr claims the flip lives in exactly ONE place. `Passive.analyze` and `analyze_ws` had
  # drifted to a bare `disabled.includes?`. It was inert only because every default-OFF id today is
  # an ACTIVE rule, so no passive rule ever reached the branch where the two disagree; the first
  # default-OFF passive rule would have shipped silently dead for the operator who enabled it.
  #
  # No behavioural spec can pin this while `DEFAULT_DISABLED_RULES` has no passive member, so the
  # pin is structural — the same shape as spec/tui/color_semantics_spec.cr, which re-derives a rule
  # by grepping source rather than by exercising a case that does not exist yet.
  it "gates every probe rule through Probe.rule_disabled?, never a bare set lookup" do
    root = File.join(__DIR__, "..", "src", "gori", "probe")
    offenders = [] of String
    glob_files(root, "**", "*.cr").sort.each do |path|
      File.read(path).lines.each_with_index do |line, i|
        next if line.lstrip.starts_with?('#') # a comment may name the old shape; code may not
        next unless line.matches?(/\bdisabled\.includes\?\(/)
        offenders << "#{File.basename(path)}:#{i + 1} — #{line.strip}"
      end
    end
    offenders.should be_empty
  end

  it "runs the operator's custom match rules in a headless passive scan" do
    with_store do |store|
      probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/a",
        content_type: "text/html", body: "leak sk_live_abc")
      ids = Gori::Probe::Scan.flow_ids(store, nil)

      Gori::Probe::Scan.scan_flows(store, ids, active: false)
        .any?(&.title.includes?("stripe key")).should be_false

      store.insert_probe_custom_rule("stripe key", "d", "response", "body", "regex",
        "sk_live_[a-z]+", Gori::Store::Severity::High)
      dets = Gori::Probe::Scan.scan_flows(store, ids, active: false)
      hit = dets.find(&.title.includes?("stripe key")).not_nil!
      hit.severity.should eq(Gori::Store::Severity::High)
    end
  end

  it "honours disabled built-ins for ACTIVE rules too (no probe is even planned)" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=hi", content_type: nil)
      origin = Gori::Fuzz::Origin.new(detail.row.scheme, detail.row.host, detail.row.port)

      baseline = CountingBackend.new(origin)
      Gori::Probe::Active.analyze(detail, outbound: ungated_outbound, overrides: nil, backend: baseline)
      baseline.sent.should be > 0

      # Disabling every active rule must stop the sends at the source, not just drop findings.
      # The stored set records the DEVIATION from default, so "everything off" is every default-ON
      # id present MINUS the default-OFF ids (whose absence already means off — including their id
      # would FLIP them on). See Probe::DEFAULT_DISABLED_RULES.
      all_ids = Gori::Probe::Active::RULES.map(&.info.id).to_set - Gori::Probe::DEFAULT_DISABLED_RULES
      muted = CountingBackend.new(origin)
      Gori::Probe::Active.analyze(detail, outbound: ungated_outbound, overrides: nil, backend: muted, disabled: all_ids)
      muted.sent.should eq(0)
    end
  end

  it "scans Repeater tabs under the same rules config as History flows" do
    with_store do |store|
      probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/a?token=aaaaaaaa", content_type: nil)
      ids = Gori::Probe::Scan.flow_ids(store, nil)
      store.set_probe_disabled_rules(Set{"secret_in_url"})

      groups, _ = Gori::Probe::Scan.scan_all(store, ids, active: false)
      groups.count { |g| g.code == "secret_in_url" }.should eq(0)
    end
  end
end

describe "Gori::Probe::Active (what is not asked again)" do
  it "leaves a flow that the edge answered with a challenge" do
    with_store do |store|
      sent = ->(headers : String) {
        flow = probe_capture_flow(store, "HTTP/1.1 403 Forbidden\r\n#{headers}\r\n", target: "/admin?q=1", status: 403)
        origin = ProbeSimOrigin.new(->(_req : String) { {"403 Forbidden", "", "denied"} })
        Gori::Probe::Active.analyze(flow, outbound: ungated_outbound, overrides: nil, backend: origin)
        origin.wire.size
      }
      sent.call("").should be > 0
      sent.call("cf-mitigated: challenge\r\n").should eq(0)
      sent.call("x-amzn-waf-action: captcha\r\n").should eq(0)
      sent.call("X-Note: cf-mitigated: challenge\r\n").should be > 0
    end
  end

  # What a request that somebody composed is asked is its own; a list of paths is the origin's.
  it "asks what concerns the origin once, of composed requests as well" do
    with_store do |store|
      seen = Set(String).new
      sent = (1..3).map do
        flow = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=1", body: "<p>x</p>")
        origin = ProbeSimOrigin.new(->(req : String) { req.starts_with?("GET /s?") ? {"200 OK", "", "<p>x</p>"} : {"404 Not Found", "", "no"} })
        Gori::Probe::Active.analyze(flow, outbound: ungated_outbound, overrides: nil, backend: origin, seen: seen, whole: true)
        {origin.wire.count(&.includes?("/.env ")), origin.wire.count(&.includes?("/s?q=1"))}
      end
      sent.map(&.[0]).should eq([1, 0, 0])
      sent.map(&.[1]).to_set.size.should eq(1)
      sent[0][1].should be > 0
    end
  end

  # An origin that was away was asked nothing.
  it "gives back the questions about an origin that did not answer" do
    with_store do |store|
      seen, up = Set(String).new, false
      lists = {"exposed_files_active", "ops_endpoints_active", "api_docs_active"}
      off = Gori::Probe::Active::RULES.map(&.info.id).reject { |id| lists.includes?(id) || Gori::Probe::DEFAULT_DISABLED_RULES.includes?(id) }.to_set
      run = -> {
        flow = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=1", body: "<p>x</p>")
        origin = AwayOrigin.new(up)
        Gori::Probe::Active.analyze(flow, outbound: ungated_outbound, overrides: nil, backend: origin, seen: seen, disabled: off)
        origin.wire.count(&.includes?("/.env "))
      }
      run.call
      up = true
      run.call.should eq(1)
      run.call.should eq(0)
    end
  end
end

# Every request to it times out unless it is `up`.
private class AwayOrigin < ProbeSimOrigin
  def initialize(@up : Bool)
    super(->(_req : String) { {"404 Not Found", "", "no"} })
  end

  def send(bytes : Bytes, verbatim : Array({Int32, Int32})?) : Gori::Repeater::Result
    result = super
    @up ? result : Gori::Repeater::Result.new(Bytes.empty, nil, nil, 10_000_000_i64, "timed out")
  end
end
