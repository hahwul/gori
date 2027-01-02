require "html"
require "../spec_helper"
require "../support/probe_harness"
require "../support/probe_sim_origin"

# A backend that returns one fixed response for every probe, so an Active.analyze integration test
# can drive the full plan → send → detections dispatch without a socket.
private class FixedBackend < Gori::Fuzz::Backend
  getter origin : Gori::Fuzz::Origin

  def initialize(@origin : Gori::Fuzz::Origin, @head : String, @body : String = "")
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    Gori::Repeater::Result.new(@head.to_slice, @body.empty? ? Bytes.empty : @body.to_slice, nil, 1_i64)
  end
end

describe "Gori::Probe::Active::BackslashPowered" do
  probe = Gori::Probe::Active::BackslashPowered.new
  # A probe response with a given status + optional body (bodies drive error-signature classing).
  resp = ->(status : Int32, body : String) do
    head = "HTTP/1.1 #{status} X\r\nContent-Type: text/html\r\n\r\n"
    Gori::Repeater::Result.new(head.to_slice, body.empty? ? Bytes.empty : body.to_slice, nil, 1_i64)
  end

  # [baseline, baseline, (`\\`, `\\\\`) per param] in the order the plan asks (`PairedRule`): the quotes of each,
  # which got the first baseline, so nothing goes out before the `\\` legs. Then three controls answered like
  # the first baseline as well, and every pair twice more with its `\\\\` once again.
  held = ->(results : Array(Gori::Repeater::Result)) do
    pairs = results[2..].each_slice(2).to_a
    [results[0]] * (1 + pairs.size) + [Gori::Probe::Active::Evidence::UNSENT] * (1 + pairs.size) + pairs.map(&.[0]) + [results[1]] +
    pairs.map(&.[1]) + [results[0]] * 3 + pairs.flat_map { |pair| pair + pair + [pair[1]] }
  end

  it "plans a GET query param into a baseline, the quotes + a `\\` / `\\\\` follow-up pair, then controls and the pair again" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=hi")
      plan = probe.plan(detail).not_nil!
      plan.params.map(&.name).should eq(["q"])
      plan.followups.size.should eq(14)
      targets = ([plan.request] + plan.followups).map { |b| String.new(b).split(' ')[1] }
      # The value unchanged, with the quotes that `sqli_error_based` asks as well, unchanged again, and a doubled `\`,
      # which goes first where the quotes got another page. Then `\`, unchanged, and the doubled one where it did not.
      targets.first(7).should eq(["/s?q=hi", "/s?q=hi%27%22", "/s?q=hi", "/s?q=hi%5C%5C", "/s?q=hi%5C", "/s?q=hi", "/s?q=hi%5C%5C"])
      # The captured request three times, then the pair twice, each under a URL no cache has seen, and
      # the last one once more.
      targets = targets.skip(7)
      targets.first(3).map(&.partition("&__gori_cache_bust=")[0]).should eq(["/s?q=hi"] * 3)
      targets.skip(3).map { |t| URI.decode(t).count('\\') }.should eq([1, 2, 1, 2, 2])
      targets.uniq.size.should eq(7)
    end
  end

  it "caps the probed params at MAX_PROBE_PARAMS (in query order)" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?a=1&b=2&c=3&d=4&e=5&f=6&g=7")
      plan = probe.plan(detail).not_nil!
      plan.params.map(&.name).should eq(["a", "b", "c", "d", "e", "f"])
      plan.followups.size.should eq(59)                                          # 2 baselines + 9 per probed param + 3 controls
      String.new(plan.request).should contain("/s?a=1&b=2&c=3&d=4&e=5&f=6&g=7 ") # every param kept in the baseline
    end
  end

  it "does not plan a POST, a HEAD, or a paramless GET" do
    with_store do |store|
      probe.plan(probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=1", method: "POST")).should be_nil
      probe.plan(probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=1", method: "HEAD")).should be_nil
      probe.plan(probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s")).should be_nil
    end
  end

  it "plans a POST query param under allow_unsafe, but never HEAD (no body to diff)" do
    with_store do |store|
      unsafe = Gori::Probe::Active::Options.new(allow_unsafe: true)
      post = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=1", method: "POST")
      probe.plan(post, unsafe).not_nil!.params.map(&.name).should eq(["q"])
      probe.dedup_key(post, unsafe).should eq(probe.plan(post, unsafe).try(&.dedup_key))
      probe.plan(probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=1", method: "HEAD"), unsafe).should be_nil
      # A paramless request still has nothing to inject even under the opt-in.
      probe.plan(probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s", method: "POST"), unsafe).should be_nil
    end
  end

  it "raises the param cap under aggressive opts" do
    with_store do |store|
      wide = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?" + (0...12).map { |i| "p#{i}=v" }.join("&"))
      probe.plan(wide).not_nil!.params.size.should eq(6)
      probe.plan(wide, Gori::Probe::Active::Options.new(aggressive: true)).not_nil!.params.size.should eq(10)
    end
  end

  it "dedup_key stays identical to plan.dedup_key (equivalence invariant)" do
    with_store do |store|
      ["/s?q=1", "/s?a=1&b=2&c=3&d=4", "/s?flag&x=9", "/s"].each do |t|
        detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: t)
        probe.dedup_key(detail).should eq(probe.plan(detail).try(&.dedup_key))
      end
      post = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=1", method: "POST")
      probe.dedup_key(post).should be_nil
      probe.plan(post).should be_nil
    end
  end

  it "flags a param whose lone `\\` breaks but doubled `\\\\` does not" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=hi")
      plan = probe.plan(detail).not_nil!
      dets = probe.detections_all(plan,
        held.call([resp.call(200, ""), resp.call(200, ""), resp.call(500, ""), resp.call(200, "")]), detail)
      dets.size.should eq(1)
      dets.first.code.should eq("backslash_powered")
      dets.first.category.should eq(Gori::Probe::Category::ACTIVE)
      dets.first.severity.should eq(Gori::Store::Severity::Medium)
      dets.first.evidence.not_nil!.should contain("q")
    end
  end

  it "fires on an interpreter error surfaced only by the lone backslash (status unchanged)" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=hi")
      plan = probe.plan(detail).not_nil!
      results = [resp.call(200, "welcome"), resp.call(200, "welcome"),
                 resp.call(200, "You have an error in your SQL syntax"), resp.call(200, "welcome")]
      dets = probe.detections_all(plan, held.call(results), detail)
      dets.size.should eq(1)
      dets.first.evidence.not_nil!.downcase.should contain("sql")
    end
  end

  it "does not fire when BOTH `\\` and `\\\\` change the response (generic rejection, not escaping)" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=hi")
      plan = probe.plan(detail).not_nil!
      probe.detections_all(plan,
        held.call([resp.call(200, ""), resp.call(200, ""), resp.call(500, ""), resp.call(500, "")]), detail).should be_empty
    end
  end

  it "does not fire when nothing changed" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=hi")
      plan = probe.plan(detail).not_nil!
      probe.detections_all(plan,
        held.call([resp.call(200, ""), resp.call(200, ""), resp.call(200, ""), resp.call(200, "")]), detail).should be_empty
    end
  end

  it "skips a param whose probe leg failed to send (incomplete comparison)" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=hi")
      plan = probe.plan(detail).not_nil!
      errored = Gori::Repeater::Result.new(Bytes.empty, nil, nil, 1_i64, "connection refused")
      probe.detections_all(plan,
        held.call([resp.call(200, ""), resp.call(200, ""), errored, resp.call(200, "")]), detail).should be_empty
    end
  end

  it "flags only the affected param when several are probed" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?a=1&b=2")
      plan = probe.plan(detail).not_nil!
      # baseline, baseline2, a\, a\\, b\, b\\  — only `a` shows the escape asymmetry
      results = [resp.call(200, ""), resp.call(200, ""),
                 resp.call(500, ""), resp.call(200, ""), resp.call(200, ""), resp.call(200, "")]
      dets = probe.detections_all(plan, held.call(results), detail)
      dets.size.should eq(1)
      ev = dets.first.evidence.not_nil!
      ev.should contain("a")
      ev.should_not contain("b")
    end
  end

  # The whole rule is a difference test against the baseline, which assumes the endpoint answers
  # the same request the same way twice. When it does not, an asymmetry carries no information.
  it "declines when the two baselines disagree (endpoint is not stable enough to diff)" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=hi")
      plan = probe.plan(detail).not_nil!
      # Exactly the asymmetry the rule reports — but the endpoint already contradicted itself
      # on two identical requests, so the `\` leg's 500 proves nothing.
      probe.detections_all(plan,
        held.call([resp.call(200, ""), resp.call(503, ""), resp.call(500, ""), resp.call(200, "")]), detail).should be_empty
      # An error signature that appears on only one baseline is the same problem.
      probe.detections_all(plan,
        held.call([resp.call(200, "welcome"), resp.call(200, "You have an error in your SQL syntax"),
                   resp.call(500, ""), resp.call(200, "welcome")]), detail).should be_empty
    end
  end

  # The technique's central signal is a body that CHANGED, which a {status, error-class}
  # fingerprint alone could not see: same 200, no recognised error string, completely different
  # page read as "identical". The body's shape joins the fingerprint only when the two baselines
  # proved the endpoint reproduces its own page.
  it "fires on a body that changed shape with no status flip and no error string" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=hi")
      plan = probe.plan(detail).not_nil!
      # Both baselines are byte-identical → the shape is trustworthy → the `\` leg's shorter body
      # is a real difference, and the `\\` leg reverting to baseline is the escape asymmetry.
      dets = probe.detections_all(plan,
        held.call([resp.call(200, "the full rendered page"), resp.call(200, "the full rendered page"),
                   resp.call(200, "oops"), resp.call(200, "the full rendered page")]), detail)
      dets.size.should eq(1)
      dets.first.evidence.not_nil!.should contain("body")
    end
  end

  # …but a page that rewords itself must NOT get the sharper comparison, or every page with a
  # timestamp in it becomes a finding. It falls back to status + error-class, not to nothing.
  it "falls back to the status/error fingerprint when the baseline page is not reproducible" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=hi")
      plan = probe.plan(detail).not_nil!
      # Baselines differ ONLY in a word → the shape is dropped from the fingerprint → a `\` leg that
      # differs only in its words is no longer a difference.
      probe.detections_all(plan,
        held.call([resp.call(200, "rendered at 10:00:00"), resp.call(200, "rendered at noon"),
                   resp.call(200, "short"), resp.call(200, "rendered at 10:00:02")]), detail).should be_empty
      # The status flip still fires on that same jittery endpoint — the check is not lost.
      probe.detections_all(plan,
        held.call([resp.call(200, "rendered at 10:00:00"), resp.call(200, "rendered at noon"),
                   resp.call(500, "boom"), resp.call(200, "rendered at 10:00:02")]), detail).size.should eq(1)
    end
  end

  # `"took":9` and `"took":12` are one answer. With digits counted, two baselines agree on length by
  # luck and the next leg does not (178 of 600 simulated scans).
  it "does not read a counter that changes width as a broken string" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=a&r=b&t=c")
      plan = probe.plan(detail).not_nil!
      random = Random.new(3)
      200.times do
        results = Array.new(plan.followups.size + 1) { resp.call(200, %({"took":#{random.rand(1..30)},"hits":[]})) }
        probe.detections_all(plan, results, detail).should be_empty
      end
    end
  end

  it "drops an asymmetry the repeated `\\` does not show again, and spends that request only on one" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=hi&r=b")
      # A stray 500 on q's `\`.
      sent = 0
      flaky = ProbeSimOrigin.new(->(req : String) {
        {query_value(req, "q").count('\\').odd? && (sent += 1) == 1 ? "500 Internal Server Error" : "200 OK", "", "ok"}
      })
      probe_run_only("backslash_powered", detail, flaky).should be_empty
      # The page, the quotes and `\` of each, the page, q's doubled one, 3 controls, q's `\` again.
      flaky.wire.size.should eq(11)
      inert = ProbeSimOrigin.new(->(_req : String) { {"200 OK", "", "ok"} })
      probe_run_only("backslash_powered", detail, inert).should be_empty
      inert.wire.size.should eq(5) # the page, the quotes of each (which the SQL rules ask too), `\` of each
      # A string context: an odd run of backslashes eats the closing quote.
      broken = ProbeSimOrigin.new(->(req : String) {
        query_value(req, "r").count('\\').odd? ? {"500 Internal Server Error", "", "oops"} : {"200 OK", "", "ok"}
      })
      hit = probe_run_only("backslash_powered", detail, broken)
      hit.size.should eq(1)
      hit.first.evidence.should eq("r (200→500)")
    end
  end

  # The search box prints the term, so `\\\\` gives another page as well.
  it "flags a parameter on a page that prints its value" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=lamp")
      results = "<ul>#{(1..30).map { |i| "<li>Desk lamp number #{i} in brushed steel</li>" }.join}</ul>"
      origin = ProbeSimOrigin.new(->(req : String) {
        q = query_value(req, "q")
        {"200 OK", "", %(<input name="q" value="#{HTML.escape(q)}">#{q.count('\\').odd? ? "<p>Something went wrong.</p>" : results})}
      })
      probe_run_only("backslash_powered", detail, origin).size.should eq(1)
      inert = ProbeSimOrigin.new(->(req : String) { {"200 OK", "", %(<input name="q" value="#{HTML.escape(query_value(req, "q"))}">#{results})} })
      probe_run_only("backslash_powered", detail, inert).should be_empty
      inert.wire.size.should eq(3) # the page, the quotes and `\`
    end
  end

  it "confirms on a server that refuses a parameter it does not know" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=hi")
      strict = ProbeSimOrigin.new(->(req : String) {
        if req.lines.first.includes?("__gori_cache_bust")
          {"400 Bad Request", "", "unknown parameter"}
        else
          query_value(req, "q").count('\\').odd? ? {"500 Internal Server Error", "", "oops"} : {"200 OK", "", "ok"}
        end
      })
      probe_run_only("backslash_powered", detail, strict).size.should eq(1)
    end
  end

  # A length without its digits still moved with the letters of a random token, which hex and
  # base64 hold a different number of every time.
  it "does not read a fresh token as a broken string" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=a&r=b&t=c")
      random = Random.new(5)
      page = ProbeSimOrigin.new(->(_req : String) { {"200 OK", "", %(<meta name="csrf" content="#{random.hex(16)}"><p>Lamps</p>)} })
      60.times { probe_run_only("backslash_powered", detail, page).should be_empty }
    end
  end

  # A URL-keyed cache answers both baselines with one stored copy, so they agree on a page that
  # draws one of three quotes per render, while every probe is a render of its own.
  it "refuses a random block that a cache hides from the baselines" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=hi")
      random = Random.new(11)
      hits = 0
      100.times do
        cache = {} of String => String
        quotes = ["Great lamps, fast delivery", "My second order from them", "Would buy again any time"]
        cdn = ProbeSimOrigin.new(->(req : String) {
          {"200 OK", "", cache.put_if_absent(req.split(' ', 3)[1]) { "<h1>Lamps</h1><blockquote>#{quotes.sample(random)}</blockquote>" }}
        })
        hits += probe_run_only("backslash_powered", detail, cdn).size
      end
      hits.should be <= 3 # 24 before the controls
    end
  end

  it "declines when the second baseline is missing or failed to send" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=hi")
      plan = probe.plan(detail).not_nil!
      errored = Gori::Repeater::Result.new(Bytes.empty, nil, nil, 1_i64, "connection refused")
      probe.detections_all(plan, [resp.call(200, "")], detail).should be_empty
      probe.detections_all(plan,
        [resp.call(200, ""), errored, resp.call(500, ""), resp.call(200, "")], detail).should be_empty
    end
  end
end

describe "Gori::Probe::Active::GraphqlIntrospection" do
  probe = Gori::Probe::Active::GraphqlIntrospection.new
  resp = ->(status : Int32, ct : String, body : String) do
    head = "HTTP/1.1 #{status} X\r\nContent-Type: #{ct}\r\n\r\n"
    Gori::Repeater::Result.new(head.to_slice, body.empty? ? Bytes.empty : body.to_slice, nil, 1_i64)
  end

  it "re-POSTs a read-only introspection body when the captured flow was a GraphQL POST" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/graphql", method: "POST",
        req_headers: "Content-Type: application/json\r\n", req_body: %({"query":"{me{id}}"}))
      plan = probe.plan(detail).not_nil!
      req = String.new(plan.request)
      req.should contain("POST /graphql ")
      req.should contain("Content-Type: application/json")
      req.should contain(%({"query":"{__schema{queryType{name}}}"}))
      req.should_not contain("{me{id}}") # NEVER replays the captured body
    end
  end

  it "plans for a /gql path, a batched body and a persisted query, and not for a look-alike" do
    with_store do |store|
      json = "Content-Type: application/json\r\n"
      {
        {"/gql", ""}                                                                                        => true,
        {"/v1/gql?x=1", ""}                                                                                 => true,
        {"/api", %([{"query":"{me{id}}"},{"query":"{me{id}}"}])}                                            => true,
        {"/api", %({"operationName":"Me","extensions":{"persistedQuery":{"version":1,"sha256Hash":"ab"}}})} => true,
        {"/gqlite", ""}                                                                                     => false,
        {"/api", %({"query":{"match_all":{}}})}                                                             => false,
        {"/api", %([{"query":"shoes"}])}                                                                    => false,
        {"/api", %({"query":"shoes"})}                                                                      => false,
      }.each do |(target, body), planned|
        detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: target, method: "POST", req_headers: json, req_body: body)
        probe.plan(detail).nil?.should eq(!planned), "#{target} #{body}"
        probe_codes_of(Gori::Probe::Passive.analyze(detail)).includes?("tech_graphql").should eq(planned), "#{target} #{body}"
      end
    end
  end

  it "strips Transfer-Encoding from a chunked source so the POST probe is well-framed" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/graphql", method: "POST",
        req_headers: "Content-Type: application/json\r\nTransfer-Encoding: chunked\r\n", req_body: "1\r\nx\r\n0\r\n\r\n")
      req = String.new(probe.plan(detail).not_nil!.request)
      req.downcase.should_not contain("transfer-encoding")
      req.should contain("Content-Length:")
      req.should contain(%({"query":"{__schema{queryType{name}}}"}))
    end
  end

  # The probe's body is not compressed, whatever the captured one was.
  it "drops the captured Content-Encoding" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/graphql", method: "POST",
        req_headers: "Content-Type: application/json\r\nContent-Encoding: gzip\r\nX-Trace: 1\r\n")
      req = String.new(probe.plan(detail).not_nil!.request)
      req.should_not contain("Content-Encoding")
      req.should contain("X-Trace: 1\r\n")
    end
  end

  it "leaves the handshake of a subscription behind" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 101 S\r\n\r\n", target: "/graphql", status: 101,
        req_headers: "Connection: keep-alive, Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Key: dGhl\r\nX-Trace: 1\r\n")
      plan = probe.plan(detail).not_nil!
      [plan.request, *plan.followups].each do |request|
        String.new(request).downcase.should_not match(/upgrade|websocket/)
        String.new(request).should contain("X-Trace: 1\r\n")
      end
    end
  end

  it "sends a GET introspection query for a GET graphql endpoint" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/graphql?x=1", method: "GET")
      req = String.new(probe.plan(detail).not_nil!.request)
      req.should contain("GET /graphql?query=%7B__schema")
      req.should contain("\r\nApollo-Require-Preflight: true\r\nAccept: application/graphql-response+json, application/json;q=0.9\r\n\r\n")
      {"text/html,*/*;q=0.8" => false, "application/vnd.acme.v2+json" => true}.each do |accept, kept|
        head = "GET /graphql HTTP/1.1\r\nHost: a.test\r\nAccept: #{accept}\r\n\r\n".to_slice
        sent = String.new(Gori::Probe::Active::GraphqlIntrospection.post(head, "/graphql", "{}"))
        sent.scan(/^Accept: /m).size.should eq(1)
        sent.includes?("Accept: #{accept}\r\n").should eq(kept), accept
      end
      req.should_not contain("x=1") # the original query is replaced, not appended
    end
  end

  it "detects introspection from the `\"__schema\":{` result envelope" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/graphql", method: "POST",
        req_headers: "Content-Type: application/json\r\n", req_body: %({"query":"{me{id}}"}))
      plan = probe.plan(detail).not_nil!
      body = %({"data":{"__schema":{"queryType":{"name":"Query"}}}})
      dets = probe.detections(plan, resp.call(200, "application/json", body), detail)
      dets.size.should eq(1)
      dets.first.code.should eq("graphql_introspection")
      dets.first.category.should eq(Gori::Probe::Category::INFOLEAK)
      dets.first.severity.should eq(Gori::Store::Severity::Medium)
    end
  end

  it "does not fire on a disabled-introspection error, nor on a query echo" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/graphql?x=1", method: "GET")
      plan = probe.plan(detail).not_nil!
      probe.detections(plan, resp.call(200, "application/json",
        %({"errors":[{"message":"introspection is disabled"}]})), detail).should be_empty
      # A response that merely echoes the query has `__schema` UNQUOTED — the anchor rejects it.
      probe.detections(plan, resp.call(200, "application/json",
        %({"data":null,"query":"{ __schema { queryType { name } } }"})), detail).should be_empty
    end
  end

  # A POST-only server answers a GET with 404 or 405, an Apollo one with its explorer page.
  it "asks again by POST where the GET was not answered as GraphQL" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/graphql", method: "GET")
      schema = {"200 OK", "Content-Type: application/json\r\n", %({"data":{"__schema":{"queryType":{"name":"Query"}}}})}
      run = ->(get : {String, String, String}) {
        origin = ProbeSimOrigin.new(->(req : String) { req.starts_with?("POST /graphql ") ? schema : get })
        {probe_run_only("graphql_introspection_active", detail, origin).map(&.leg), origin.wire.size}
      }
      run.call({"405 Method Not Allowed", "", "POST only"}).should eq({[1], 2})
      run.call({"404 Not Found", "", "Cannot GET /graphql"}).should eq({[1], 2})
      run.call({"200 OK", "Content-Type: text/html\r\n", "<title>Sandbox</title>"}).should eq({[1], 2})
      run.call({"400 Bad Request", "Content-Type: application/json\r\n", %({"errors":[{"message":"transport not supported"}],"data":null})}).should eq({[1], 2})
      run.call(schema).should eq({[0], 1})
      # Answered as GraphQL, or refused for who asks: the POST would get the same.
      run.call({"400 Bad Request", "Content-Type: application/json\r\n", %({"errors":[{"message":"introspection is disabled"}]})}).should eq({[] of Int32, 1})
      run.call({"401 Unauthorized", "", "sign in"}).should eq({[] of Int32, 1})
      run.call({"503 Service Unavailable", "", "later"}).should eq({[] of Int32, 1})
    end
  end

  it "ignores a JSON-shaped introspection result mislabeled as a PDF profile" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/graphql", method: "GET")
      plan = probe.plan(detail).not_nil!
      body = %({"data":{"__schema":{"queryType":{"name":"Query"}}}})
      probe.detections(plan, resp.call(200, "application/pdf; profile=application/json", body), detail).should be_empty
      # What a server guesses for a handler that sets no type, and a page that shows the result of somebody else.
      {"text/html; charset=UTF-8", "text/plain"}.each { |type| probe.detections(plan, resp.call(200, type, body), detail).size.should eq(1), type }
      probe.detections(plan, resp.call(200, "text/html", "<pre>#{body}</pre>"), detail).should be_empty
    end
  end

  it "recognizes a GraphQL JSON body whose variables carry a number past Int64 (#1200)" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/api/gw", method: "POST",
        req_headers: "Content-Type: application/json\r\n",
        req_body: %({"query":"query($id:ID){node(id:$id){id}}","variables":{"id":18446744073709551615}}))
      probe.plan(detail).should_not be_nil
    end
  end

  it "plans nothing for a non-GraphQL flow" do
    with_store do |store|
      probe.plan(probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/api/users")).should be_nil
      # A POST with a non-GraphQL JSON body (query is an object, not a string) is not GraphQL.
      es = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/search", method: "POST",
        req_headers: "Content-Type: application/json\r\n", req_body: %({"query":{"match_all":{}}}))
      probe.plan(es).should be_nil
    end
  end

  it "dedup_key stays identical to plan.dedup_key (equivalence invariant)" do
    with_store do |store|
      [{"/graphql", "GET"}, {"/graphql?x=1", "GET"}, {"/api/graphql", "POST"}, {"/graphql", "HEAD"},
       {"http://acme.test/graphql", "GET"}, {"/users", "GET"}].each do |(t, m)|
        detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: t, method: m)
        probe.dedup_key(detail).should eq(probe.plan(detail).try(&.dedup_key))
      end
      # GET and HEAD both probe with GET → the SAME dedup key (folded).
      g = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/graphql", method: "GET")
      h = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/graphql", method: "HEAD")
      probe.dedup_key(g).should eq(probe.dedup_key(h))
    end
  end
end

# A backend whose answer is a function of the request, so a spec can simulate a server's logic
# and count what the analyzer actually sent.
private class SimBackend < Gori::Fuzz::Backend
  getter origin : Gori::Fuzz::Origin = Gori::Fuzz::Origin.new("https", "acme.test", 443)
  getter sent = [] of String

  def initialize(&@answer : String -> {String, String})
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    req = String.new(bytes)
    @sent << req
    head, body = @answer.call(req)
    Gori::Repeater::Result.new(head.to_slice, body.empty? ? Bytes.empty : body.to_slice, nil, 1_i64)
  end
end

# The stored disabled set that leaves only rule `id` running (a default-OFF id in the set is ON).
private def only_rule(id : String) : Set(String)
  Gori::Probe::Active::RULES.map(&.info.id).to_set - Gori::Probe::DEFAULT_DISABLED_RULES - Set{id}
end

# The decoded value of query param `name` in a raw request.
describe "Gori::Probe::Active batch rules and anti-CSRF tokens" do
  # One request carries every parameter's payload, so a rewritten token got the whole batch refused.
  it "leaves the token as captured and rewrites the rest" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=hi&csrf_token=t0k&authenticity_token=a1")
      only = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?csrf_token=t0k")
      {"reflected_param", "ssti", "crlf_injection", "cmd_injection"}.each do |id|
        rule = Gori::Probe::Active::RULES.find!(&.info.id.==(id))
        plan = rule.plan(detail).not_nil!
        plan.dedup_key.should eq(rule.dedup_key(detail))
        sent = String.new(plan.request)
        sent.should contain("&csrf_token=t0k&authenticity_token=a1 HTTP/1.1"), id
        sent.should_not contain("?q=hi&"), id
        rule.plan(only).should be_nil, id
        rule.dedup_key(only).should be_nil, id
      end
    end
  end
end

private def query_value(req : String, name : String) : String
  target = req.split(' ', 3)[1]
  URI::Params.parse(target.partition('?')[2])[name]? || ""
end

describe "Gori::Probe::Active::LfiParamTraversal" do
  probe = Gori::Probe::Active::LfiParamTraversal.new
  resp = ->(status : Int32, body : String) do
    head = "HTTP/1.1 #{status} X\r\n\r\n"
    Gori::Repeater::Result.new(head.to_slice, body.empty? ? Bytes.empty : body.to_slice, nil, 1_i64)
  end

  # The confirming answers of a candidate: a second refusal, then the capture again, twice.
  confirm = ->(body : String) { [resp.call(404, "nope"), resp.call(200, body), resp.call(200, body)] }

  it "plans three folds, two controls, the captured value twice and the legs that tell what confines it" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/dl?file=doc.pdf", body: "X")
      plan = probe.plan(detail).not_nil!
      sent = ([plan.request] + plan.followups).map { |b| String.new(b).split(' ', 3)[1].lchop("/dl?file=") }
      sent[0, 6].should eq(["x/../doc.pdf", "x/%2e%2e/doc.pdf", "x/....//doc.pdf", "x/zzznope/doc.pdf", "x/zzzgone/doc.pdf", "doc.pdf"])
      sent[6].should start_with("doc.pdf&__gori_cache_bust=")
      sent[7..].should eq(["x/#{"%2e%2e/" * 8}doc.pdf", "x/#{"....//" * 8}doc.pdf",
                           "#{"x/" * 8}#{"%2e%2e/" * 8}doc.pdf", "#{"x/" * 8}#{"....//" * 8}doc.pdf",
                           "x/%2e%2e/%2e%2e/doc.pdf", "x/....//....//doc.pdf"])
    end
  end

  it "flags Medium when a folded `..` returns byte-identical content and the control differs" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/dl?file=doc.pdf", body: "PDFDATA")
      plan = probe.plan(detail).not_nil!
      dets = probe.detections_all(plan, [resp.call(200, "PDFDATA"), resp.call(200, "PDFDATA"), resp.call(200, "PDFDATA"), resp.call(404, "nope")] + confirm.call("PDFDATA"), detail)
      dets.size.should eq(1)
      dets.first.code.should eq("lfi_param_traversal")
      dets.first.severity.should eq(Gori::Store::Severity::Medium)
      dets.first.evidence.not_nil!.should contain("file")
    end
  end

  it "fires on the encoded-fold variant when the literal fold is blocked" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/dl?file=doc.pdf", body: "PDFDATA")
      plan = probe.plan(detail).not_nil!
      probe.detections_all(plan, [resp.call(403, "blocked"), resp.call(200, "PDFDATA"), resp.call(200, "PDFDATA"), resp.call(404, "nope")] + confirm.call("PDFDATA"), detail)
        .size.should eq(1)
    end
  end

  # An included page carries a per-request token, so no two renders are byte-identical.
  page = ->(token : String, content : String) do
    %(<html><form><input type="hidden" name="csrf" value="#{token}"></form><main>#{content}</main>) +
    %(<footer>rendered at 1734300000</footer></html>)
  end

  it "fires when the folded page differs from the capture only by per-request tokens" do
    with_store do |store|
      base = page.call("q8Lr2ZtX0pWm4KcN7bVd3HsJ", "About acme: we sell anvils")
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/i?page=about.html", body: base)
      plan = probe.plan(detail).not_nil!
      fold = page.call("Zt7Yp1WqX9cRb4MnL2kHs8Dv", "About acme: we sell anvils").sub("1734300000", "1734300042")
      probe.detections_all(plan, [resp.call(200, fold), resp.call(200, fold), resp.call(200, fold), resp.call(404, "nope")] + confirm.call(fold), detail)
        .map(&.code).should eq(["lfi_param_traversal"])
    end
  end

  it "refuses token-tolerant matches that are not the same page" do
    with_store do |store|
      base = page.call("q8Lr2ZtX0pWm4KcN7bVd3HsJ", "About acme: we sell anvils")
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/i?page=about.html", body: base)
      plan = probe.plan(detail).not_nil!
      # A catch-all layout with a fresh token per render: the control matches too.
      same = page.call("Zt7Yp1WqX9cRb4MnL2kHs8Dv", "About acme: we sell anvils")
      ctrl = page.call("Hn3Kd8Qw2Ls6Pz1Xc5Vb9Mj", "About acme: we sell anvils")
      probe.detections_all(plan, [resp.call(200, same), resp.call(200, same), resp.call(200, same), resp.call(200, ctrl)] + confirm.call(base), detail).should be_empty
      # The include failed inside the same layout: one sentence differs, the tokens alone do not.
      failed = page.call("Zt7Yp1WqX9cRb4MnL2kHs8Dv", "About acme: file not found")
      probe.detections_all(plan, [resp.call(200, failed), resp.call(200, failed), resp.call(200, failed), resp.call(404, "nope")] + confirm.call(base), detail).should be_empty
      # A single word differs.
      word = page.call("Zt7Yp1WqX9cRb4MnL2kHs8Dv", "About acme: we sell hammers")
      probe.detections_all(plan, [resp.call(200, word), resp.call(200, word), resp.call(200, word), resp.call(404, "nope")] + confirm.call(base), detail).should be_empty
      # The same page, but not served as a success.
      same_err = page.call("Zt7Yp1WqX9cRb4MnL2kHs8Dv", "About acme: we sell anvils")
      probe.detections_all(plan, [resp.call(500, same_err), resp.call(403, same_err), resp.call(403, same_err), resp.call(404, "nope")] + confirm.call(base), detail).should be_empty
    end
  end

  it "does not fire on a catch-all where the control also matches the baseline" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/dl?file=doc.pdf", body: "PDFDATA")
      plan = probe.plan(detail).not_nil!
      probe.detections_all(plan, [resp.call(200, "PDFDATA"), resp.call(200, "PDFDATA"), resp.call(200, "PDFDATA"), resp.call(200, "PDFDATA")] + confirm.call("PDFDATA"), detail)
        .should be_empty
    end
  end

  it "does not fire when the folded value returns different content" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/dl?file=doc.pdf", body: "PDFDATA")
      plan = probe.plan(detail).not_nil!
      probe.detections_all(plan, [resp.call(200, "OTHER"), resp.call(200, "OTHER"), resp.call(200, "OTHER"), resp.call(404, "nope")] + confirm.call("PDFDATA"), detail)
        .should be_empty
    end
  end

  it "gates on a path-like param, 2xx, a body, and a safe method" do
    with_store do |store|
      # Not path-like (no `/`, no extension, unknown name).
      probe.plan(probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=hi", body: "X")).should be_nil
      # A known file-ish name qualifies even without an extension.
      probe.plan(probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/dl?file=secret", body: "X")).should_not be_nil
      # Captured non-2xx / no body / value already traversing / unsafe method → nil.
      probe.plan(probe_capture_flow(store, "HTTP/1.1 404 NF\r\n\r\n", target: "/dl?file=doc.pdf", body: "X", status: 404)).should be_nil
      probe.plan(probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/dl?file=doc.pdf")).should be_nil
      probe.plan(probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/dl?file=../etc/passwd", body: "X")).should be_nil
      probe.plan(probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/dl?file=doc.pdf", body: "X", method: "POST")).should be_nil
    end
  end

  # The name list is checked REGARDLESS of the value, so an everyday application parameter in it
  # sent three probes at a large share of all traffic for nothing.
  it "does not treat ordinary application parameters as file parameters" do
    with_store do |store|
      ["/u?name=John", "/l?view=grid", "/l?page=2", "/l?load=more", "/go?url=alpha"].each do |t|
        probe.plan(probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: t, body: "X")).should be_nil, t
      end
      # A bare identifier under a real file param is an id, not a filename.
      probe.plan(probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/d?doc=1234", body: "X")).should be_nil
      # …but a file-SHAPED value still qualifies under ANY name, so nothing is lost.
      probe.plan(probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/l?page=home.html", body: "X")).should_not be_nil
      probe.plan(probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/go?url=a/b", body: "X")).should_not be_nil
    end
  end

  # `includes?(".js")` fired inside `.json`, and `.md` inside `.mdx`.
  it "requires a real extension boundary, not a substring of a longer one" do
    with_store do |store|
      # `data.jsonp` / `notes.mdx` are not the .js / .md files the old substring test saw — and
      # neither name is a file param, so nothing else qualifies them.
      probe.plan(probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/a?asset=data.jsonp", body: "X")).should be_nil
      probe.plan(probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/a?asset=notes.mdx", body: "X")).should be_nil
      # The real extensions still qualify.
      ["/a?asset=app.js", "/a?asset=data.json", "/a?asset=notes.md"].each do |t|
        probe.plan(probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: t, body: "X")).should_not be_nil, t
      end
    end
  end

  # `q=TCP/../TCP/IP` holds the words of `q=TCP/IP`, and the control adds one no document has.
  it "leaves a search box alone unless its value is a path" do
    with_store do |store|
      flow = ->(target : String) { probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: target, body: "X") }
      ["/s?q=TCP/IP", "/s?q=node.js", "/s?keyword=a/b", "/s?search=readme.md"].each { |t| probe.plan(flow.call(t)).should be_nil, t }
      probe.plan(flow.call("/s?q=/docs/a.pdf")).should_not be_nil
      # The next parameter still gets its turn.
      probe.plan(flow.call("/s?q=TCP/IP&file=a.pdf")).not_nil!.params.map(&.name).should eq(["file"])
    end
  end

  it "requires one refusal for both controls, and the capture under a fresh URL" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/dl?file=doc.pdf", body: "PDFDATA")
      plan = probe.plan(detail).not_nil!
      folds = [resp.call(200, "PDFDATA")] * 3 + [resp.call(404, "nope")]
      again = resp.call(200, "PDFDATA")
      probe.detections_all(plan, folds + [resp.call(404, "another page"), again, again], detail).should be_empty
      probe.detections_all(plan, folds + [resp.call(404, "nope"), again, resp.call(200, "another draw")], detail).should be_empty
      # A server that knows its parameters and refuses the cache buster is not held to it.
      probe.detections_all(plan, folds + [resp.call(404, "nope"), again, resp.call(400, "unknown parameter")], detail).size.should eq(1)
    end
  end

  it "dedup_key stays identical to plan.dedup_key (equivalence invariant)" do
    with_store do |store|
      ["/dl?file=doc.pdf", "/dl?file=secret", "/s?q=hi", "/dl?file=../x",
       "/p?page=home.html&x=1", "http://acme.test/dl?file=a.pdf"].each do |t|
        detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: t, body: "X")
        probe.dedup_key(detail).should eq(probe.plan(detail).try(&.dedup_key))
      end
      post = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/dl?file=doc.pdf", body: "X", method: "POST")
      probe.dedup_key(post).should be_nil
      probe.plan(post).should be_nil
    end
  end
end

# Served pages for the traversal rule: each origin is a function of the request, driven through
# `Active.analyze`, so the rule's own plan is what reaches it.

# ~50 KB of inline CSS: under the 64 KiB the rule decodes, over the fuzz shape's 16,384 units.
private LFI_BIG_HEAD = String.build do |io|
  io << "<!doctype html><html><head><title>Acme</title><style>\n"
  700.times { |i| io << ".c" << i << "-primary{color:#fff;background-color:#0d6efd;border-color:#0d6efd}\n" }
  io << "</style></head><body><nav><a href=\"/\">Home</a></nav>\n"
end
private LFI_SMALL_HEAD = "<!doctype html><html><head><title>Acme</title></head><body><nav><a href=\"/\">Home</a></nav>\n"
private LFI_FOOTER     = "<footer>Acme Ltd</footer></body></html>"
private LFI_HTML       = "Content-Type: text/html\r\n"
private LFI_PAGES      = {"about.html" => "<main><h1>About</h1><p>We sell anvils.</p></main>",
                          "home.html"  => "<main><h1>Welcome</h1><p>Pick a product to begin.</p></main>"}

private def lfi_target(req : String) : String
  req.split(' ', 3)[1]
end

private def lfi_query(req : String, name : String) : String
  URI::Params.parse(lfi_target(req).partition('?')[2])[name]? || ""
end

private def lfi_capture(store, target : String, body : String) : Gori::Store::FlowDetail
  probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n", target: target, body: body)
end

private def lfi_run(detail : Gori::Store::FlowDetail, origin : ProbeSimOrigin) : Array(String)
  probe_run_only("lfi_param_traversal", detail, origin).map(&.code)
end

# `include 'pages/'.$_GET['page']` between a header and a footer, with `..` folded as text and
# nothing confining it. A failed include leaves header + footer, 200. `layout` gets the target.
private def lfi_include_app(&layout : String -> String) : ProbeSimOrigin
  ProbeSimOrigin.new(->(req : String) {
    inner = LFI_PAGES[Path.posix(lfi_query(req, "page")).normalize.to_s]? || ""
    {"200 OK", LFI_HTML, layout.call(lfi_target(req)) + inner + LFI_FOOTER}
  })
end

describe "Gori::Probe::Active::LfiParamTraversal on served pages" do
  it "fires on an include app under a small layout" do
    with_store do |store|
      origin = lfi_include_app { LFI_SMALL_HEAD }
      detail = lfi_capture(store, "/index.php?page=about.html", LFI_SMALL_HEAD + LFI_PAGES["about.html"] + LFI_FOOTER)
      lfi_run(detail, origin).should eq(["lfi_param_traversal"])
      origin.wire.size.should eq(6)
    end
  end

  # The parameter is ignored, so every answer is the capture except the ones something else spoils.
  {"a limiter that trips on the control"      => {3, "429 Too Many Requests"},
   "a backend that drops out for one request" => {3, "503 Service Unavailable"},
   "a refusal of the first control alone"     => {3, "500 Internal Server Error"}}.each do |label, (nth, status)|
    it "refuses #{label}" do
      with_store do |store|
        page = LFI_SMALL_HEAD + LFI_PAGES["about.html"] + LFI_FOOTER
        n = 0
        origin = ProbeSimOrigin.new(->(_req : String) {
          (n += 1) == nth ? {status, LFI_HTML, "<h1>Slow down</h1>"} : {"200 OK", LFI_HTML, page}
        })
        lfi_run(lfi_capture(store, "/login?next=/dashboard", page), origin).should be_empty
      end
    end
  end

  it "refuses a page that stops matching the capture by the time it is confirmed" do
    with_store do |store|
      page = LFI_SMALL_HEAD + LFI_PAGES["about.html"] + LFI_FOOTER
      n = 0
      origin = ProbeSimOrigin.new(->(_req : String) {
        {"200 OK", LFI_HTML, (n += 1) <= 2 ? page : LFI_SMALL_HEAD + LFI_PAGES["home.html"] + LFI_FOOTER}
      })
      lfi_run(lfi_capture(store, "/login?next=/dashboard", page), origin).should be_empty
    end
  end

  it "spends the confirming requests only on a candidate" do
    with_store do |store|
      page = LFI_SMALL_HEAD + LFI_PAGES["about.html"] + LFI_FOOTER
      ignored = ProbeSimOrigin.new(->(_req : String) { {"200 OK", LFI_HTML, page} })
      lfi_run(lfi_capture(store, "/login?next=/dashboard", page), ignored).should be_empty
      ignored.wire.size.should eq(2) # the fold and a control that got the page too
      strict = ProbeSimOrigin.new(->(_req : String) { {"404 Not Found", LFI_HTML, "<h1>Not Found</h1>"} })
      lfi_run(lfi_capture(store, "/view?page=about.html", page), strict).should be_empty
      strict.wire.size.should eq(3) # no fold was served, so no control
    end
  end

  it "fires when the failed-include control shares a layout longer than the fuzz shape window" do
    with_store do |store|
      origin = lfi_include_app { LFI_BIG_HEAD }
      detail = lfi_capture(store, "/index.php?page=about.html", LFI_BIG_HEAD + LFI_PAGES["about.html"] + LFI_FOOTER)
      lfi_run(detail, origin).should eq(["lfi_param_traversal"])
    end
  end

  it "refuses a fold that returned a different page behind a long shared layout" do
    with_store do |store|
      origin = ProbeSimOrigin.new(->(req : String) {
        v = lfi_query(req, "page")
        v = "home.html" if v.includes?("..")
        if inner = LFI_PAGES[v]?
          {"200 OK", LFI_HTML, LFI_BIG_HEAD + inner + LFI_FOOTER}
        else
          {"404 Not Found", LFI_HTML, "<h1>Not Found</h1>"}
        end
      })
      detail = lfi_capture(store, "/view?page=about.html", LFI_BIG_HEAD + LFI_PAGES["about.html"] + LFI_FOOTER)
      lfi_run(detail, origin).should be_empty
    end
  end

  it "fires when the vulnerable page prints its own URL" do
    with_store do |store|
      layout = ->(target : String) {
        LFI_SMALL_HEAD + %(<link rel="canonical" href="https://acme.test#{HTML.escape(target)}">\n)
      }
      origin = lfi_include_app { |target| layout.call(target) }
      detail = lfi_capture(store, "/index.php?page=about.html",
        layout.call("/index.php?page=about.html") + LFI_PAGES["about.html"] + LFI_FOOTER)
      lfi_run(detail, origin).should eq(["lfi_param_traversal"])
    end
  end

  it "refuses a catch-all that echoes the value it was sent" do
    with_store do |store|
      page = ->(target : String) {
        LFI_SMALL_HEAD + %(<p>You asked for #{HTML.escape(lfi_query("GET #{target} HTTP/1.1", "page"))}</p>) +
        LFI_PAGES["about.html"] + LFI_FOOTER
      }
      origin = ProbeSimOrigin.new(->(req : String) { {"200 OK", LFI_HTML, page.call(lfi_target(req))} })
      detail = lfi_capture(store, "/index.php?page=about.html", page.call("/index.php?page=about.html"))
      lfi_run(detail, origin).should be_empty
    end
  end

  it "fires when the control answers another status with a body that differs only in numbers" do
    with_store do |store|
      origin = ProbeSimOrigin.new(->(req : String) {
        found = Path.posix(lfi_query(req, "file")).normalize.to_s == "doc.pdf"
        found ? {"200 OK", "Content-Type: application/json\r\n", %({"exists":1,"size":48213})} : {"404 Not Found", "Content-Type: application/json\r\n", %({"exists":0,"size":0})}
      })
      detail = lfi_capture(store, "/api/stat?file=doc.pdf", %({"exists":1,"size":48213}))
      lfi_run(detail, origin).should eq(["lfi_param_traversal"])
    end
  end

  it "fires when the control differs from the capture in ordinary numbers under the same status" do
    with_store do |store|
      origin = ProbeSimOrigin.new(->(req : String) {
        found = Path.posix(lfi_query(req, "file")).normalize.to_s == "doc.pdf"
        {"200 OK", "Content-Type: application/json\r\n",
         found ? %({"exists":1,"size":48213,"mtime":1734300000}) : %({"exists":0,"size":0,"mtime":0})}
      })
      detail = lfi_capture(store, "/api/stat?file=doc.pdf", %({"exists":1,"size":48213,"mtime":1734300000}))
      lfi_run(detail, origin).should eq(["lfi_param_traversal"])
    end
  end

  it "misses a control that differs from the capture only in a timestamp under the same status (known miss)" do
    with_store do |store|
      origin = ProbeSimOrigin.new(->(req : String) {
        found = Path.posix(lfi_query(req, "file")).normalize.to_s == "doc.pdf"
        {"200 OK", "Content-Type: application/json\r\n",
         found ? %({"ok":true,"mtime":1734300000}) : %({"ok":true,"mtime":1734300001})}
      })
      detail = lfi_capture(store, "/api/stat?file=doc.pdf", %({"ok":true,"mtime":1734300000}))
      lfi_run(detail, origin).should be_empty
    end
  end

  it "fires when the folded page differs from the capture only by a fresh hex request id" do
    with_store do |store|
      page = ->(id : String) { "About acme: we sell anvils\nrequest #{id}\n" }
      n = 0
      origin = ProbeSimOrigin.new(->(req : String) {
        v = lfi_query(req, "page")
        if Path.posix(v).normalize.to_s == "about.html" || v == "about.html"
          n += 1
          {"200 OK", LFI_HTML, page.call("a1b2c3d#{n}")}
        else
          {"404 Not Found", LFI_HTML, "<h1>Not Found</h1>"}
        end
      })
      detail = lfi_capture(store, "/view?page=about.html", page.call("a1b2c3d0"))
      lfi_run(detail, origin).should eq(["lfi_param_traversal"])
    end
  end

  # A server that drops every `..` serves the climb the file it serves the fold.
  it "refuses a server that keeps the path inside its directory" do
    with_store do |store|
      ["about.html", "docs/about.html"].each do |value|
        page = LFI_SMALL_HEAD + LFI_PAGES["about.html"] + LFI_FOOTER
        origin = ProbeSimOrigin.new(->(req : String) {
          clean = Path.posix("/#{lfi_query(req, "page")}").normalize.to_s.lchop('/')
          clean == value ? {"200 OK", LFI_HTML, page} : {"404 Not Found", LFI_HTML, "<h1>Not Found</h1>"}
        })
        lfi_run(lfi_capture(store, "/view?page=#{value}", page), origin).should be_empty, value
      end
    end
  end

  it "refuses a fold answered with another report that differs only in numbers" do
    with_store do |store|
      reports = {"2023.csv" => "month,orders,revenue\n1,118,20450.10\n2,131,22871.55\n",
                 "2024.csv" => "month,orders,revenue\n1,164,31022.40\n2,170,32990.05\n"}
      origin = ProbeSimOrigin.new(->(req : String) {
        v = lfi_query(req, "file")
        v = "2024.csv" if v.includes?("..")
        data = reports[v]?
        data ? {"200 OK", "Content-Type: text/csv\r\n", data} : {"404 Not Found", LFI_HTML, "<h1>Not Found</h1>"}
      })
      detail = lfi_capture(store, "/export?file=2023.csv", reports["2023.csv"])
      lfi_run(detail, origin).should be_empty
    end
  end

  # The climb is refused, so the rule cannot call the path confined. The fold answered
  # with the other year's report, whose figures are not the capture's.
  it "refuses a fold whose other report differs only in numbers and whose climb is refused" do
    with_store do |store|
      reports = {"2023.csv" => "month,orders,revenue\n1,118,20450.10\n2,131,22871.55\n",
                 "2024.csv" => "month,orders,revenue\n1,164,31022.40\n2,170,32990.05\n"}
      origin = ProbeSimOrigin.new(->(req : String) {
        v = lfi_query(req, "file")
        if v.includes?("..") && v.scan("..").size > 1
          {"404 Not Found", LFI_HTML, "<h1>Not Found</h1>"}
        else
          v = "2024.csv" if v.includes?("..")
          data = reports[v]?
          data ? {"200 OK", "Content-Type: text/csv\r\n", data} : {"404 Not Found", LFI_HTML, "<h1>Not Found</h1>"}
        end
      })
      detail = lfi_capture(store, "/export?file=2023.csv", reports["2023.csv"])
      lfi_run(detail, origin).should be_empty
    end
  end

  it "fires on a normaliser that confines the result, such as werkzeug safe_join (known false positive)" do
    with_store do |store|
      files = {"doc.pdf" => "%PDF-1.7 acme price list"}
      origin = ProbeSimOrigin.new(->(req : String) {
        name = Path.posix(lfi_query(req, "file")).normalize.to_s
        data = files[name]? unless name.starts_with?('/') || name == ".." || name.starts_with?("../")
        data ? {"200 OK", "Content-Type: application/pdf\r\n", data} : {"404 Not Found", LFI_HTML, "<h1>Not Found</h1>"}
      })
      detail = lfi_capture(store, "/download?file=doc.pdf", files["doc.pdf"])
      lfi_run(detail, origin).should eq(["lfi_param_traversal"])
    end
  end

  # POSIX only: the kernel looks `x` up before `..`, so the fold needs a directory that exists.
  # Windows folds the path as text first.
  {% unless flag?(:win32) %}
    it "finds a handler that opens BASE + value on the real filesystem, given a directory in the value" do
      with_store do |store|
        dir = File.tempname("lfi-fs")
        begin
          Dir.mkdir_p(File.join(dir, "docs"))
          File.write(File.join(dir, "docs", "readme.txt"), "Acme readme: anvils ship on Tuesdays.\n")
          File.write(File.join(dir, "readme.txt"), "Acme readme: anvils ship on Tuesdays.\n")
          origin = ProbeSimOrigin.new(->(req : String) {
            path = File.join(dir, lfi_query(req, "file"))
            File.file?(path) ? {"200 OK", "Content-Type: text/plain\r\n", File.read(path)} : {"404 Not Found", LFI_HTML, "<h1>Not Found</h1>"}
          })
          get = ->(value : String) {
            origin.send("GET /download?file=#{URI.encode_www_form(value)} HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice)
          }
          # The handler is unconfined, yet the kernel resolves `x` before `..`.
          String.new(get.call("../#{File.basename(dir)}/docs/readme.txt").head).should start_with("HTTP/1.1 200")
          String.new(get.call("x/../docs/readme.txt").head).should start_with("HTTP/1.1 404")
          detail = lfi_capture(store, "/download?file=docs/readme.txt", "Acme readme: anvils ship on Tuesdays.\n")
          lfi_run(detail, origin).should eq(["lfi_param_traversal"])
          # A bare name has no directory to fold through: still a known miss without AGGRESSIVE.
          bare = lfi_capture(store, "/download?file=readme.txt", "Acme readme: anvils ship on Tuesdays.\n")
          lfi_run(bare, origin).should be_empty
        ensure
          FileUtils.rm_rf(dir)
        end
      end
    end
  {% end %}
end

describe "Gori::Probe::Active::OpenRedirect" do
  probe = Gori::Probe::Active::OpenRedirect.new
  resp = ->(status : Int32, location : String) do
    head = location.empty? ? "HTTP/1.1 #{status} X\r\n\r\n" : "HTTP/1.1 #{status} X\r\nLocation: #{location}\r\n\r\n"
    Gori::Repeater::Result.new(head.to_slice, Bytes.empty, nil, 1_i64)
  end

  it "plans a probe replacing the redirect-driving parameter with the probe host" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 302 Found\r\nLocation: https://acme.test/cb\r\n\r\n",
        target: "/login?next=https%3A%2F%2Facme.test%2Fcb", status: 302)
      plan = probe.plan(detail).not_nil!
      plan.params.map(&.name).should eq(["next"])
      String.new(plan.request).should contain("next=https%3A%2F%2Fgori-redir-probe.example")
    end
  end

  it "mirrors the captured value's encoding (literal :// gets a literal probe URL)" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 302 Found\r\nLocation: https://acme.test/cb\r\n\r\n",
        target: "/login?next=https://acme.test/cb", status: 302)
      req = String.new(probe.plan(detail).not_nil!.request)
      req.should contain("next=https://gori-redir-probe.example")
    end
  end

  it "flags High when the probe Location follows to the probe host" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 302 Found\r\nLocation: https://acme.test/cb\r\n\r\n",
        target: "/login?next=https%3A%2F%2Facme.test%2Fcb", status: 302)
      plan = probe.plan(detail).not_nil!
      dets = probe.detections(plan, resp.call(302, "https://gori-redir-probe.example/cb"), detail)
      dets.size.should eq(1)
      dets.first.code.should eq("open_redirect")
      dets.first.severity.should eq(Gori::Store::Severity::High)
    end
  end

  it "does not fire on a relative Location, the userinfo trick, or a non-redirect" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 302 Found\r\nLocation: https://acme.test/cb\r\n\r\n",
        target: "/login?next=https%3A%2F%2Facme.test%2Fcb", status: 302)
      plan = probe.plan(detail).not_nil!
      probe.detections(plan, resp.call(302, "/dashboard"), detail).should be_empty
      probe.detections(plan, resp.call(302, "https://gori-redir-probe.example@evil.test/"), detail).should be_empty
      probe.detections(plan, resp.call(200, ""), detail).should be_empty
    end
  end

  it "gates on a 3xx whose Location authority a parameter drives" do
    with_store do |store|
      # Captured 200 → not a redirect.
      probe.plan(probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n",
        target: "/login?next=https%3A%2F%2Facme.test%2Fcb")).should be_nil
      # Relative Location that NO parameter accounts for: the only param carries an absolute
      # value, so it cannot be what produced `/home`.
      probe.plan(probe_capture_flow(store, "HTTP/1.1 302 F\r\nLocation: /home\r\n\r\n",
        target: "/login?next=https%3A%2F%2Facme.test%2Fcb", status: 302)).should be_nil
      # A bare "/" must not nominate a parameter: it prefixes every relative Location there is.
      probe.plan(probe_capture_flow(store, "HTTP/1.1 302 F\r\nLocation: /home\r\n\r\n",
        target: "/login?next=%2F", status: 302)).should be_nil
      # Redirect present but no parameter matches its authority.
      probe.plan(probe_capture_flow(store, "HTTP/1.1 302 F\r\nLocation: https://acme.test/cb\r\n\r\n",
        target: "/login?foo=bar", status: 302)).should be_nil
    end
  end

  it "gates on a RELATIVE Location a parameter drives, and probes it unencoded" do
    with_store do |store|
      # `/login?next=/dashboard` → `Location: /dashboard` is the dominant open-redirect shape;
      # the rule used to skip it entirely because the captured Location named no authority.
      detail = probe_capture_flow(store, "HTTP/1.1 302 F\r\nLocation: /dashboard\r\n\r\n",
        target: "/login?next=%2Fdashboard", status: 302)
      plan = probe.plan(detail).not_nil!
      plan.params.first.name.should eq("next")
      # This capture arrived percent-encoded, so the app decodes: send the ENCODED probe.
      String.new(plan.request).should contain(Gori::Probe::Active::OpenRedirect::PROBE_VALUE)
      probe.detections(plan, resp.call(302, "https://gori-redir-probe.example/x"), detail)
        .map(&.code).should eq(["open_redirect"])
      # Confirmation is unchanged: only the probe response's OWN authority counts.
      probe.detections(plan, resp.call(302, "/dashboard"), detail).should be_empty
      probe.detections(plan, resp.call(302, "https://gori-redir-probe.example@evil.test/"), detail).should be_empty
    end
  end

  it "sends the LITERAL probe when the relative driver arrived undecoded" do
    with_store do |store|
      # A raw `/dashboard` in the query is the app telling us it does not url-decode this
      # parameter. Sending the percent-encoded probe to it would put a literal
      # `https%3A%2F%2F…` in Location — no authority to parse — and the rule would report
      # clean on an endpoint it never actually asked.
      detail = probe_capture_flow(store, "HTTP/1.1 302 F\r\nLocation: /dashboard\r\n\r\n",
        target: "/login?next=/dashboard", status: 302)
      req = String.new(probe.plan(detail).not_nil!.request)
      req.should contain(Gori::Probe::Active::OpenRedirect::PROBE_LITERAL)
      req.should_not contain(Gori::Probe::Active::OpenRedirect::PROBE_VALUE)
    end
  end

  it "accepts a relative driver whose Location gained the app's own query" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 302 F\r\nLocation: /dashboard?welcome=1\r\n\r\n",
        target: "/login?next=%2Fdashboard", status: 302)
      probe.plan(detail).not_nil!.params.first.name.should eq("next")
      # …but not one that merely shares a path PREFIX — /dash is a different endpoint.
      probe.plan(probe_capture_flow(store, "HTTP/1.1 302 F\r\nLocation: /dashboard\r\n\r\n",
        target: "/login?next=%2Fdash", status: 302)).should be_nil
    end
  end

  it "dedup_key stays identical to plan.dedup_key (equivalence invariant)" do
    with_store do |store|
      ["/login?next=https%3A%2F%2Facme.test%2Fcb", "/go?u=https%3A%2F%2Facme.test%2Fx&t=1",
       "/login?foo=bar"].each do |t|
        detail = probe_capture_flow(store, "HTTP/1.1 302 F\r\nLocation: https://acme.test/cb\r\n\r\n",
          target: t, status: 302)
        probe.dedup_key(detail).should eq(probe.plan(detail).try(&.dedup_key))
      end
      plain = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/login?next=https%3A%2F%2Facme.test%2Fcb")
      probe.dedup_key(plain).should be_nil
    end
  end

  # The usual return-URL guard: a value with a scheme is refused, a path is followed. `//host` is
  # a path to that check and an off-site redirect to a browser.
  it "follows a scheme-relative probe when the endpoint refuses an absolute one" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 302 F\r\nLocation: /dashboard\r\n\r\n",
        target: "/login?next=%2Fdashboard", status: 302)
      server = SimBackend.new do |req|
        v = query_value(req, "next")
        {"HTTP/1.1 302 F\r\nLocation: #{v.includes?("://") || !v.starts_with?('/') ? "/dashboard" : v}\r\n\r\n", ""}
      end
      dets = Gori::Probe::Active.analyze(detail, outbound: ungated_outbound, overrides: nil, backend: server,
        disabled: only_rule("open_redirect"))
      dets.map(&.code).should eq(["open_redirect"])
      dets.first.evidence.not_nil!.should contain("scheme-relative")
      server.sent.size.should eq(2)
    end
  end

  it "sends the scheme-relative leg only when the absolute probe was negative" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 302 F\r\nLocation: /dashboard\r\n\r\n",
        target: "/login?next=%2Fdashboard", status: 302)
      server = SimBackend.new { |req| {"HTTP/1.1 302 F\r\nLocation: #{query_value(req, "next")}\r\n\r\n", ""} }
      dets = Gori::Probe::Active.analyze(detail, outbound: ungated_outbound, overrides: nil, backend: server,
        disabled: only_rule("open_redirect"))
      dets.map(&.code).should eq(["open_redirect"])
      server.sent.size.should eq(1)
    end
  end

  it "costs 1..4 requests per flow" do
    probe.requests_per_flow.should eq(1..4)
  end

  # A guard that allows a path and refuses `//`, and one that compares a host by its first characters.
  it "asks behind the guard the captured value suggests, after two negatives" do
    with_store do |store|
      path = probe_capture_flow(store, "HTTP/1.1 302 F\r\nLocation: /dashboard\r\n\r\n", target: "/login?next=%2Fdashboard", status: 302)
      host = probe_capture_flow(store, "HTTP/1.1 302 F\r\nLocation: https://app.test/cb\r\n\r\n",
        target: "/login?next=https%3A%2F%2Fapp.test%2Fcb", status: 302)
      {
        {path, ->(v : String) { v.starts_with?('/') && !v.starts_with?("//") }, "gori-redir-probe.example (backslash)"},
        {host, ->(v : String) { v.starts_with?("https://app.test") }, "app.test.gori-redir-app.test (look-alike)"},
        {host, ->(v : String) { v.ends_with?("app.test") }, "app.test.gori-redir-app.test (look-alike)"},
      }.each do |detail, allowed, to|
        server = SimBackend.new do |req|
          v = query_value(req, "next")
          {"HTTP/1.1 302 F\r\nLocation: #{allowed.call(v) ? v : "/"}\r\n\r\n", ""}
        end
        dets = Gori::Probe::Active.analyze(detail, outbound: ungated_outbound, overrides: nil, backend: server,
          disabled: only_rule("open_redirect"))
        dets.map(&.evidence).should eq(["param `next` redirected to #{to}"])
        server.sent.size.should eq(3)
      end
      # A guard that compares the whole host holds.
      strict = SimBackend.new do |req|
        v = query_value(req, "next")
        {"HTTP/1.1 302 F\r\nLocation: #{v.starts_with?("https://app.test/") ? v : "/"}\r\n\r\n", ""}
      end
      Gori::Probe::Active.analyze(host, outbound: ungated_outbound, overrides: nil, backend: strict,
        disabled: only_rule("open_redirect")).should be_empty
    end
  end

  it "mirrors the captured encoding in the scheme-relative leg" do
    with_store do |store|
      encoded = probe_capture_flow(store, "HTTP/1.1 302 F\r\nLocation: /dashboard\r\n\r\n",
        target: "/login?next=%2Fdashboard", status: 302)
      String.new(probe.plan(encoded).not_nil!.followups[0]).should contain("next=%2F%2Fgori-redir-probe.example ")
      literal = probe_capture_flow(store, "HTTP/1.1 302 F\r\nLocation: /dashboard\r\n\r\n",
        target: "/login?next=/dashboard", status: 302)
      String.new(probe.plan(literal).not_nil!.followups[0]).should contain("next=//gori-redir-probe.example ")
    end
  end

  # The second leg is read exactly like the first: only the Location's own authority counts.
  it "refuses a scheme-relative answer that does not leave the site" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 302 F\r\nLocation: /dashboard\r\n\r\n",
        target: "/login?next=%2Fdashboard", status: 302)
      plan = probe.plan(detail).not_nil!
      refused = resp.call(302, "/dashboard")
      [
        "https://acme.test//gori-redir-probe.example", # app prefixed its own origin
        "/gori-redir-probe.example",                   # app collapsed the double slash
        "//gori-redir-probe.example@evil.test/",       # userinfo trick
        "/dashboard?next=//gori-redir-probe.example",  # probe only in a sub-param
      ].each do |loc|
        probe.detections_all(plan, [refused, resp.call(302, loc)], detail).should be_empty, loc
      end
      probe.detections_all(plan, [refused, resp.call(200, "//gori-redir-probe.example/")], detail).should be_empty
      probe.detections_all(plan, [refused, resp.call(302, "//gori-redir-probe.example/x")], detail)
        .map(&.code).should eq(["open_redirect"])
    end
  end

  # A browser reads `\` as `/` and skips extra slashes in an http(s) URL. A server that answers
  # `"/" + next` turns the `//host` leg into `///host`; the backslash forms need a rewrite.
  # Pending: wire `Url.redirect_target` (track A) into `redirects_to_probe?` at integration.
  it "flags a backslash or extra-slash Location that a browser resolves to the probe host" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 302 F\r\nLocation: /dashboard\r\n\r\n",
        target: "/login?next=%2Fdashboard", status: 302)
      plan = probe.plan(detail).not_nil!
      ["/\\gori-redir-probe.example/", "https:\\\\gori-redir-probe.example/", "///gori-redir-probe.example/"].each do |loc|
        probe.detections_all(plan, [resp.call(302, "/dashboard"), resp.call(302, loc)], detail)
          .map(&.code).should eq(["open_redirect"]), loc
      end
    end
  end

  it "plans for a value that is the path of an absolute, file-shaped or undecoded Location" do
    with_store do |store|
      {"/login?next=%2Fdashboard" => "https://acme.test/dashboard",
       "/login?next=/dashboard"   => "https://acme.test/dashboard?ok=1",
       "/go?url=home.php"         => "home.php",
       "/go?url=home.php&x=1"     => "/home.php",
       "/go?next=/a%20b"          => "/a%20b",
       "/go?tab=home"             => "/home",
       "/go?next=/home"           => "/home/",
       "/go?next=/a%3Fb=1"        => "/a?b=1&sid=7",
       "/go?to=example.com"       => "https://example.com/",
      }.each do |target, loc|
        detail = probe_capture_flow(store, "HTTP/1.1 302 F\r\nLocation: #{loc}\r\n\r\n", target: target, status: 302)
        plan = probe.plan(detail)
        plan.should_not be_nil, "#{target} → #{loc}"
        probe.dedup_key(detail).should eq(plan.not_nil!.dedup_key)
      end
      {"/login?next=%2Fdashboard" => "https://sso.example/dashboard",
       "/go?lang=en"              => "/en",
       "/go?tab=home"             => "/home/page",
       "/go?next=/a"              => "/a&b",
       "/go?to=example.com"       => "https://www.example.com/",
       "/go?url=home.php"         => "/home.php5",
       "/go?next=%2F"             => "https://acme.test/",
      }.each do |target, loc|
        detail = probe_capture_flow(store, "HTTP/1.1 302 F\r\nLocation: #{loc}\r\n\r\n", target: target, status: 302)
        probe.plan(detail).should be_nil, "#{target} → #{loc}"
      end
    end
  end

  it "reads a one-slash Location by the page's scheme, as a browser does" do
    with_store do |store|
      {"https" => {"https:/gori-redir-probe.example/" => false, "http:/gori-redir-probe.example/" => true},
       "http"  => {"https:/gori-redir-probe.example/" => true, "http:/gori-redir-probe.example/" => false}}.each do |scheme, rows|
        detail = probe_capture_flow(store, "HTTP/1.1 302 F\r\nLocation: /dashboard\r\n\r\n",
          target: "/login?next=%2Fdashboard", status: 302, scheme: scheme)
        plan = probe.plan(detail).not_nil!
        rows.each do |loc, hit|
          probe.detections_all(plan, [resp.call(302, loc)], detail).empty?.should eq(!hit), "#{scheme} page, #{loc}"
          probe.stop_after?(plan, [resp.call(302, loc)]).should be_false
        end
        probe.stop_after?(plan, [resp.call(302, "//gori-redir-probe.example/")]).should be_true
      end
    end
  end

  it "surfaces through the full Active.analyze dispatch (plan → send → detections)" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 302 Found\r\nLocation: https://acme.test/cb\r\n\r\n",
        target: "/login?next=https%3A%2F%2Facme.test%2Fcb", status: 302)
      backend = FixedBackend.new(Gori::Fuzz::Origin.new("https", "acme.test", 443),
        "HTTP/1.1 302 Found\r\nLocation: https://gori-redir-probe.example/cb\r\n\r\n")
      Gori::Probe::Active.analyze(detail, outbound: ungated_outbound, overrides: nil, backend: backend).map(&.code).should contain("open_redirect")
    end
  end
end

describe "Gori::Probe::Active::HostHeaderInjection" do
  probe = Gori::Probe::Active::HostHeaderInjection.new
  body_resp = ->(body : String) do
    Gori::Repeater::Result.new("HTTP/1.1 200 OK\r\n\r\n".to_slice, body.to_slice, nil, 1_i64)
  end
  loc_resp = ->(location : String) do
    Gori::Repeater::Result.new("HTTP/1.1 302 F\r\nLocation: #{location}\r\n\r\n".to_slice, Bytes.empty, nil, 1_i64)
  end

  it "plans one authoritative X-Forwarded-Host, dropping any the browser sent" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nCache-Control: public, max-age=600\r\n\r\n",
        target: "/page", req_headers: "X-Forwarded-Host: original.test\r\n")
      req = String.new(probe.plan(detail).not_nil!.request)
      req.should contain("X-Forwarded-Host: gori-host-probe.example")
      req.should_not contain("original.test")
    end
  end

  it "probes under a cache key of its own, keeping the captured query" do
    with_store do |store|
      line = ->(target : String) do
        detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nCache-Control: public, max-age=600\r\n\r\n", target: target)
        String.new(probe.plan(detail).not_nil!.request).each_line.first
      end
      line.call("/page").should match(/\AGET \/page\?__gori_cache_bust=[0-9a-f]{16} HTTP\/1\.1/)
      line.call("/page?a=1").should match(/\AGET \/page\?a=1&__gori_cache_bust=[0-9a-f]{16} /)
      line.call("http://acme.test/b").should match(/\AGET \/b\?__gori_cache_bust=[0-9a-f]{16} /)
      line.call("/page").should_not eq(line.call("/page"))
    end
  end

  # A CDN keyed on path and query in front of an app that builds its canonical link from the
  # forwarded host. `warm` is whether the capture's own entry is still in the cache.
  [true, false].each do |warm|
    it "finds the reflection behind a #{warm ? "warm" : "cold"} cache and leaves nothing for the next visitor" do
      with_store do |store|
        render = ->(host : String) { %(<html><link rel="canonical" href="https://#{host}/pricing"></html>) }
        cache = warm ? {"/pricing" => render.call("acme.test")} : {} of String => String
        origin = ProbeSimOrigin.new(->(req : String) {
          host = req[/^X-Forwarded-Host: (\S+)/m, 1]? || "acme.test"
          {"200 OK", "Content-Type: text/html\r\n", cache[req.split(' ')[1]] ||= render.call(host)}
        })
        detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nCache-Control: public, max-age=600\r\n\r\n",
          target: "/pricing", body: render.call("acme.test"))
        probe_run_only("host_header_injection", detail, origin).map(&.code).should eq(["host_header_injection"])
        (cache["/pricing"]? || "").should_not contain("gori-host-probe.example")
      end
    end
  end

  it "is not told anything by a server that knows no such host" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nCache-Control: public, max-age=600\r\n\r\n", target: "/page", body: "<p>x</p>")
      {"404 Not Found", "421 Misdirected Request", "400 Bad Request"}.each do |status|
        origin = ProbeSimOrigin.new(->(req : String) {
          host = req[/^X-Forwarded-Host: (\S+)/m, 1]? || "acme.test"
          host == "acme.test" ? {"200 OK", "", "<p>x</p>"} : {status, "", "No site at https://#{host}/page"}
        })
        probe_run_only("host_header_injection", detail, origin).should be_empty, status
      end
    end
  end

  it "probes a page only a shared cache keeps, as s-maxage says" do
    with_store do |store|
      page = ->(policy : String) {
        probe.plan(probe_capture_flow(store, "HTTP/1.1 200 OK\r\nCache-Control: #{policy}\r\n\r\n", target: "/page", body: "<p>x</p>"))
      }
      page.call("max-age=0, s-maxage=600").should_not be_nil
      page.call("s-maxage=0").should be_nil
      page.call("max-age=0").should be_nil
    end
  end

  it "flags Medium when the probe host is reflected as an absolute-URL authority" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nCache-Control: public, max-age=600\r\n\r\n", target: "/page")
      plan = probe.plan(detail).not_nil!
      dets = probe.detections(plan, body_resp.call("<a href='https://gori-host-probe.example/reset?token=abc'>x</a>"), detail)
      dets.size.should eq(1)
      dets.first.code.should eq("host_header_injection")
      dets.first.severity.should eq(Gori::Store::Severity::Medium)
      probe.detections(plan, loc_resp.call("https://gori-host-probe.example/x"), detail).size.should eq(1)
    end
  end

  # PHP's `json_encode` escapes every slash, and some template engines write them as code points.
  it "reads an address in JSON whose slashes are escaped" do
    with_store do |store|
      [%({"url":"https:\\/\\/%s\\/a"}), %({"url":"https:\\u002F\\u002F%s\\u002Fa"}), %({"url":"\\/\\/%s"})].each do |page|
        detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nCache-Control: public, max-age=600\r\n\r\n", target: "/page",
          content_type: "application/json", body: page % "acme.test")
        plan = probe.plan(detail).not_nil!
        probe.detections(plan, body_resp.call(page % "gori-host-probe.example"), detail).size.should eq(1), page
        # A longer name, a path and a bare word are no address of ours.
        {"gori-host-probe.example.acme.test", "acme.test\\/gori-host-probe.example"}.each do |other|
          probe.detections(plan, body_resp.call(page % other), detail).should be_empty, other
        end
      end
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nCache-Control: public, max-age=600\r\n\r\n", target: "/page")
      probe.detections(probe.plan(detail).not_nil!, body_resp.call(%({"host":"gori-host-probe.example"})), detail).should be_empty
    end
  end

  it "survives a Cache-Control max-age past Int32 (hand-rolled accumulator overflowed)" do
    # `positive_max_age?` accumulated digits into an Int32 with checked arithmetic, so a
    # 10-digit delta-seconds (here a 100-year max-age, which RFC 9111 §1.2.2 says to clamp)
    # raised OverflowError out of `gate`. Nothing rescues between there and the TUI event
    # loop, so the `A` keypress took the whole process down. No "public" token, so the
    # `||` cannot short-circuit before the accumulator runs.
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nCache-Control: max-age=3153600000\r\n\r\n", target: "/page")
      probe.plan(detail).should_not be_nil
    end
  end

  it "does not fire on a bare mention, a path segment, or a longer hostname" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nCache-Control: public\r\n\r\n", target: "/page")
      plan = probe.plan(detail).not_nil!
      probe.detections(plan, body_resp.call("see /gori-host-probe.example/ and gori-host-probe.example.evil.com"), detail)
        .should be_empty
    end
  end

  it "probes JSON and XML that carry links to the own host, and no other data" do
    with_store do |store|
      plan = ->(type : String, body : String) {
        probe.plan(probe_capture_flow(store, "HTTP/1.1 200 OK\r\nCache-Control: public\r\n\r\n", target: "/api", content_type: type, body: body))
      }
      plan.call("application/hal+json", %({"_links":{"self":{"href":"https://acme.test/orders/1"}}})).should_not be_nil
      plan.call("text/xml; charset=utf-8", %(<service><port location="https://acme.test/soap"/></service>)).should_not be_nil
      plan.call("application/json", %({"next":"https://cdn.other.test/acme.test"})).should be_nil
      plan.call("application/javascript", %(var api = "https://acme.test/api")).should be_nil
    end
  end

  it "gates on a host-reflection-prone captured response" do
    with_store do |store|
      # Cacheable → prone.
      probe.plan(probe_capture_flow(store, "HTTP/1.1 200 OK\r\nCache-Control: public, max-age=600\r\n\r\n", target: "/p")).should_not be_nil
      # Self-referential (body reflects own Host as an authority) → prone.
      probe.plan(probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/p", body: "<a href='https://acme.test/x'>x</a>")).should_not be_nil
      # Neither cacheable nor self-referential → nil.
      probe.plan(probe_capture_flow(store, "HTTP/1.1 200 OK\r\nCache-Control: no-store\r\n\r\n", target: "/p", body: "no urls")).should be_nil
      # A cacheable NON-HTML asset (JS/CSS/image) is not a host-reflection surface → not probed.
      probe.plan(probe_capture_flow(store, "HTTP/1.1 200 OK\r\nCache-Control: public, max-age=600\r\n\r\n", target: "/app.js", content_type: "application/javascript")).should be_nil
      # A parameter mentioning HTML does not make a JSON response an HTML host-reflection surface.
      probe.plan(probe_capture_flow(store, "HTTP/1.1 200 OK\r\nCache-Control: public, max-age=600\r\n\r\n",
        target: "/api", content_type: "application/json; profile=text/html")).should be_nil
      # A redirect that reflects its own Host is prone regardless of content type.
      probe.plan(probe_capture_flow(store, "HTTP/1.1 302 F\r\nLocation: https://acme.test/next\r\n\r\n", target: "/r", status: 302, content_type: nil)).should_not be_nil
      # Unsafe method not probed by default.
      probe.plan(probe_capture_flow(store, "HTTP/1.1 200 OK\r\nCache-Control: public\r\n\r\n", target: "/p", method: "POST")).should be_nil
    end
  end

  it "dedup_key stays identical to plan.dedup_key (equivalence invariant)" do
    with_store do |store|
      ["/page", "/a?x=1", "http://acme.test/b"].each do |t|
        d = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nCache-Control: public\r\n\r\n", target: t)
        probe.dedup_key(d).should eq(probe.plan(d).try(&.dedup_key))
      end
      none = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nCache-Control: no-store\r\n\r\n", target: "/p", body: "nope")
      probe.dedup_key(none).should be_nil
      probe.plan(none).should be_nil
    end
  end
end

describe "Gori::Probe::Active::CrlfInjection" do
  probe = Gori::Probe::Active::CrlfInjection.new

  it "injects an encoded CRLF + per-parameter canary into every query value" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=hi&r=yo")
      plan = probe.plan(detail).not_nil!
      plan.params.map(&.name).should eq(["q", "r"])
      req = String.new(plan.request)
      req.should contain("q=hi%0d%0aGori-Probe:%20gq")
      req.should contain("r=yo%0d%0aGori-Probe:%20gq")
    end
  end

  it "flags only the parameter whose canary comes back as a real response header" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=hi&r=yo")
      plan = probe.plan(detail).not_nil!
      qc = plan.params.find { |p| p.name == "q" }.not_nil!.canary
      result = Gori::Repeater::Result.new("HTTP/1.1 200 OK\r\nGori-Probe: #{qc}\r\n\r\n".to_slice, Bytes.empty, nil, 1_i64)
      dets = probe.detections(plan, result, detail)
      dets.size.should eq(1)
      dets.first.code.should eq("crlf_injection")
      dets.first.severity.should eq(Gori::Store::Severity::High)
      dets.first.evidence.not_nil!.should eq("q")
    end
  end

  it "matches a canary reflected with a trailing suffix (mid-header reflection)" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=hi")
      plan = probe.plan(detail).not_nil!
      qc = plan.params.first.canary
      # The param was reflected mid-header, so the split header carries the canary + a suffix.
      result = Gori::Repeater::Result.new("HTTP/1.1 200 OK\r\nGori-Probe: #{qc}/dashboard\r\n\r\n".to_slice, Bytes.empty, nil, 1_i64)
      probe.detections(plan, result, detail).size.should eq(1)
    end
  end

  it "does not fire on a missing or a static (non-canary) Gori-Probe header" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=hi")
      plan = probe.plan(detail).not_nil!
      probe.detections(plan, Gori::Repeater::Result.new("HTTP/1.1 200 OK\r\n\r\n".to_slice, Bytes.empty, nil, 1_i64), detail).should be_empty
      probe.detections(plan, Gori::Repeater::Result.new("HTTP/1.1 200 OK\r\nGori-Probe: 1\r\n\r\n".to_slice, Bytes.empty, nil, 1_i64), detail).should be_empty
    end
  end

  it "gates on a safe method with at least one query parameter" do
    with_store do |store|
      probe.plan(probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s")).should be_nil
      probe.plan(probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=1", method: "POST")).should be_nil
    end
  end

  it "dedup_key stays identical to plan.dedup_key (equivalence invariant)" do
    with_store do |store|
      ["/s?q=1", "/s?a=1&b=2", "/s?flag&x=9", "/s"].each do |t|
        detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: t)
        probe.dedup_key(detail).should eq(probe.plan(detail).try(&.dedup_key))
      end
      post = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=1", method: "POST")
      probe.dedup_key(post).should be_nil
      probe.plan(post).should be_nil
    end
  end

  it "injects into form and JSON bodies under allow_unsafe (broadened surfaces)" do
    with_store do |store|
      unsafe = Gori::Probe::Active::Options.new(allow_unsafe: true)

      form = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s", method: "POST",
        req_headers: "Content-Type: application/x-www-form-urlencoded\r\n", req_body: "a=1&b=2")
      fplan = probe.plan(form, unsafe).not_nil!
      fplan.params.map(&.name).sort!.should eq(["a", "b"])
      fplan.params.map(&.location).uniq!.should eq(["form"])
      String.new(fplan.request).should contain("a=1%0d%0aGori-Probe:%20")

      json = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s", method: "POST",
        req_headers: "Content-Type: application/json\r\n", req_body: %({"u":"x"}))
      jplan = probe.plan(json, unsafe).not_nil!
      jplan.params.map(&.name).should eq(["u"])
      jplan.params.map(&.location).should eq(["json"])
      String.new(jplan.request).should contain(jplan.params.first.canary)
    end
  end
end

# The opening and closing canaries of the plan's only parameter, read off the probe it sends.
private def ssti_pair(plan : Gori::Probe::Active::Plan) : {String, String}
  value = query_value(String.new(plan.request), "q")
  {value[0, 10], value[-10..]}
end

describe "Gori::Probe::Active::Ssti" do
  probe = Gori::Probe::Active::Ssti.new
  resp = ->(body : String) { Gori::Repeater::Result.new("HTTP/1.1 200 OK\r\n\r\n".to_slice, body.to_slice, nil, 1_i64) }

  it "plans two canary-wrapped polyglot probes (49 and 56), URL-encoded, and `${…}` alone for each" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=hi")
      plan = probe.plan(detail).not_nil!
      plan.params.map(&.name).should eq(["q"])
      plan.followups.size.should eq(3)
      plan.followups[1, 2].map { |b| query_value(String.new(b), "q")[10...-10] }.should eq(["${7*7}", "${7*8}"])
      req_a = String.new(plan.request)
      req_a.should contain(plan.params.first.canary)
      req_a.should_not contain("{{")                     # the markers are URL-encoded
      req_a.should_not eq(String.new(plan.followups[0])) # A (7*7) and B (7*8) differ
    end
  end

  it "flags High only when BOTH products evaluate inside the parameter's canary region" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=hi")
      plan = probe.plan(detail).not_nil!
      c, e = ssti_pair(plan)
      dets = probe.detections_all(plan, [resp.call("x#{c}49#{e}y"), resp.call("x#{c}56#{e}y")], detail)
      dets.size.should eq(1)
      dets.first.code.should eq("ssti")
      dets.first.severity.should eq(Gori::Store::Severity::High)
      dets.first.evidence.not_nil!.should eq("q")
    end
  end

  # Django and Go's `text/template` have no arithmetic, so no product comes back.
  it "flags an engine that says it cannot parse the expression" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=hi")
      plan = probe.plan(detail).not_nil!
      ["Could not parse the remainder: &#x27;*N&#x27; from &#x27;7*N&#x27;", "Could not parse the remainder: '*N' from '7*N'",
       %(template: m:1: unexpected "*" in operand), %({"error":"template: m:1: unexpected \\"*\\" in operand"})].each do |page|
        dets = probe.detections_all(plan, [resp.call(page.gsub('N', '7')), resp.call(page.gsub('N', '8'))], detail)
        dets.map { |d| {d.severity, d.evidence} }.should eq([{Gori::Store::Severity::High, "q"}]), page
      end
      probe.detections_all(plan, [resp.call("Could not parse the remainder of your order")] * 2, detail).should be_empty
      # A search that finds a post on the message prints the operand of the post, whatever was asked.
      post = "Could not parse the remainder: '*7' from '7*7'"
      probe.detections_all(plan, [resp.call(post)] * 2, detail).should be_empty
      # A forum thread about Go's message has it without being asked.
      go = %(template: m:1: unexpected "*" in operand)
      thread = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=hi", body: go)
      probe.detections_all(plan, [resp.call(go)] * 2, thread).should be_empty
    end
  end

  # Mako reads `<%=` as the start of a tag, Smarty `{{7*7}}` as two braces of its own: neither gets past
  # the polyglot, and both evaluate `${7*7}`.
  it "asks for `${…}` alone where the polyglot crashed the page, and only there" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=hi")
      mako = ->(evaluates : Bool) {
        ProbeSimOrigin.new(->(req : String) {
          value = query_value(req, "q")
          page = "Hello #{evaluates ? value.gsub(/\$\{7\*(\d)\}/) { 7 * $1.to_i } : value}"
          value.includes?("<%") ? {"500 Internal Server Error", "", "Internal Server Error"} : {"200 OK", "", page}
        })
      }
      hit = mako.call(true)
      found = probe_run_only("ssti", detail, hit)
      found.map { |d| {d.severity, d.evidence} }.should eq([{Gori::Store::Severity::High, "q"}])
      query_value(hit.wire[found[0].leg], "q").should contain("${7*8}")
      probe_run_only("ssti", detail, mako.call(false)).should be_empty
      quiet = ProbeSimOrigin.new(->(req : String) { {"200 OK", "", "Hello #{HTML.escape(query_value(req, "q"))}"} })
      probe_run_only("ssti", detail, quiet).should be_empty
      quiet.wire.size.should eq(1)
      # Beside a parameter that takes numbers only, and fails on each of these.
      pair = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=hi&id=7")
      typed = ProbeSimOrigin.new(->(req : String) {
        value = query_value(req, "q")
        failed = query_value(req, "id").to_i?.nil? || value.includes?("<%")
        failed ? {"500 Internal Server Error", "", "Internal Server Error"} : {"200 OK", "", "Hello #{value.gsub(/\$\{7\*(\d)\}/) { 7 * $1.to_i }}"}
      })
      probe_run_only("ssti", pair, typed).map(&.evidence).should eq(["q"])
    end
  end

  it "names the one parameter that an engine refused, and the request that shows it" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?msg=hi&page=1")
      django = ProbeSimOrigin.new(->(req : String) {
        operand = query_value(req, "msg")[/\{\{7(\*\d)\}\}/, 1]?
        operand ? {"500 Internal Server Error", "", "Could not parse the remainder: '#{operand}'"} : {"200 OK", "", "Hello"}
      })
      found = probe_run_only("ssti", detail, django)
      found.map(&.evidence).should eq(["msg"])
      django.wire[found.first.leg].should contain("page=1 ")
    end
  end

  # A simulated Razor: it evaluates only `@(…)` not preceded by a letter or digit, and every
  # other marker passes through as text.
  it "flags a Razor engine, which evaluates only @(…)" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=hi")
      plan = probe.plan(detail).not_nil!
      razor = ->(req : Bytes) do
        v = query_value(String.new(req), "q")
        out = v.gsub(/(?<![0-9A-Za-z])@\((\d+)\*(\d+)\)/) { "#{$1.to_i * $2.to_i}" }
        resp.call("<p>Hello #{out}</p>")
      end
      results = [razor.call(plan.request), razor.call(plan.followups[0])]
      probe.detections_all(plan, results, detail).map(&.code).should eq(["ssti"])
    end
  end

  it "does not fire on verbatim reflection, a single product, or a stray number outside the region" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=hi")
      plan = probe.plan(detail).not_nil!
      c, e = ssti_pair(plan)
      # Verbatim echo: the region carries the literal markers, never the products.
      probe.detections_all(plan, [resp.call("#{c}{{7*7}}#{e}"), resp.call("#{c}{{7*8}}#{e}")], detail).should be_empty
      # Only 49 evaluated (B lacks 56) → not confirmed.
      probe.detections_all(plan, [resp.call("#{c}49#{e}"), resp.call("#{c}{{7*8}}#{e}")], detail).should be_empty
      # 49/56 present only OUTSIDE the canary region → ignored.
      probe.detections_all(plan, [resp.call("49 56 #{c}safe#{e} 49"), resp.call("49 56 #{c}safe#{e} 56")], detail).should be_empty
    end
  end

  # A page that prints the value twice, cut to 24 characters, with prices in between: no closing
  # canary survives, so nothing on the page is the parameter's region.
  it "does not read the page between two truncated copies as the evaluated region" do
    with_store do |store|
      origin = ProbeSimOrigin.new(->(req : String) {
        v = HTML.escape(query_value(req, "q")[0, 24])
        {"200 OK", "Content-Type: text/html\r\n", "<title>#{v}</title><p>$49.99 <s>$56.00</s></p><h1>#{v}</h1>"}
      })
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=hi", body: "x")
      probe_run_only("ssti", detail, origin).should be_empty
    end
  end

  it "does not let a truncated copy run on into a complete one, and still finds an evaluated copy after an echo" do
    with_store do |store|
      evaluate = ->(v : String) { v.gsub(/\{\{(\d+)\*(\d+)\}\}/) { ($1.to_i * $2.to_i).to_s } }
      page = ->(first : String, second : String) {
        {"200 OK", "Content-Type: text/html\r\n", "<title>#{HTML.escape(first)}</title><p>$49.99 <s>$56.00</s></p><h1>#{HTML.escape(second)}</h1>"}
      }
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=hi", body: "x")
      inert = ProbeSimOrigin.new(->(req : String) { v = query_value(req, "q"); page.call(v[0, 24], v) })
      probe_run_only("ssti", detail, inert).should be_empty
      # The raw echo comes first (a search box), the template output second.
      real = ProbeSimOrigin.new(->(req : String) { v = query_value(req, "q"); page.call(v, evaluate.call(v)) })
      probe_run_only("ssti", detail, real).map(&.code).should eq(["ssti"])
    end
  end

  # A calculator works out `7*7` wherever it stands and leaves the delimiters, which an engine eats.
  it "does not read arithmetic done inside untouched delimiters as a template" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=hi")
      sums = ->(v : String) { v.gsub(/(\d+)\*(\d+)/) { ($1.to_i * $2.to_i).to_s } }
      {"raw" => ->(v : String) { v }, "escaped" => ->(v : String) { HTML.escape(v) }}.each do |label, print|
        calculator = ProbeSimOrigin.new(->(req : String) { {"200 OK", "Content-Type: text/html\r\n", "<p>#{print.call(sums.call(query_value(req, "q")))}</p>"} })
        probe_run_only("ssti", detail, calculator).should be_empty, label
      end
    end
  end

  it "gates on a body-comparable method with query params (POST only under allow_unsafe)" do
    with_store do |store|
      probe.plan(probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s")).should be_nil
      probe.plan(probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=1", method: "HEAD")).should be_nil
      probe.plan(probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=1", method: "POST")).should be_nil
      unsafe = Gori::Probe::Active::Options.new(allow_unsafe: true)
      probe.plan(probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=1", method: "POST"), unsafe).should_not be_nil
    end
  end

  it "dedup_key stays identical to plan.dedup_key (equivalence invariant)" do
    with_store do |store|
      ["/s?q=1", "/s?a=1&b=2", "/s?flag&x=9", "/s"].each do |t|
        detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: t)
        probe.dedup_key(detail).should eq(probe.plan(detail).try(&.dedup_key))
      end
      post = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?q=1", method: "POST")
      probe.dedup_key(post).should be_nil
      probe.plan(post).should be_nil
    end
  end
end
