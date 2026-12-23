require "html"
require "../spec_helper"
require "../support/probe_harness"
require "../support/probe_sim_origin"
require "../../src/gori/probe/active/boolean_sqli"

private alias P = Gori::Probe

# A hand-built Repeater::Result for a probe/baseline response (status + body). duration is
# irrelevant to the boolean rule (it reads bodies, not latency), so a constant stands in.
private def resp(body : String, status : Int32 = 200) : Gori::Repeater::Result
  head = "HTTP/1.1 #{status} X\r\nContent-Type: text/html\r\n\r\n"
  Gori::Repeater::Result.new(head.to_slice, body.empty? ? Bytes.empty : body.to_slice, nil, 1_i64)
end

# Two bodies with DISJOINT alphabetic token sets, so their SimHashes are far apart (> the
# SIMHASH_DISTANCE of 3) — the shape a boolean FALSE leg takes when the injected clause empties
# the result set. Long enough that the fingerprint is stable.
private BASELINE_BODY = "<html><body><h1>Search results</h1><ul>" \
                        "<li>alpha bravo charlie</li><li>delta echo foxtrot</li>" \
                        "<li>golf hotel india</li><li>juliet kilo lima</li>" \
                        "<li>mike november oscar</li></ul></body></html>"
private EMPTY_BODY = "<html><body><h1>No matching records</h1>" \
                     "<p>Your query returned zero rows; please refine the terms.</p></body></html>"

# The legs with the confirming pairs answered the same way as the first ones.
private def confirmed(results : Array(Gori::Repeater::Result)) : Array(Gori::Repeater::Result)
  results + results[2..]
end

# A listing whose rows are too few of its words to move the SimHash: `rows` of them inside a page
# of several KB, with a number that changes on every request.
private def long_page(rows : Array(String), n = 0) : String
  filler = (1..60).map { |i| "<li class=\"nav\">Section #{%w[alpine birch cedar dogwood elm fir][i % 6]} guide and price list</li>" }.join
  "<html><body><ul>#{filler}</ul><p>served in #{n} ms</p><table>#{rows.map { |r| "<tr><td>#{r}</td></tr>" }.join}</table></body></html>"
end

private def name_of(req : String) : String
  URI::Params.parse(req.split(' ', 3)[1].partition('?')[2])["name"]? || ""
end

# What `WHERE name = '<value>'` (or `LIKE '%<value>%'`) makes of the rule's payloads: the captured
# value alone, or with a predicate that is true, returns the row.
private def sql_rows(value : String, like = false) : Array(String)
  row = ["alice liddell"]
  return row if value == "alice"
  tail = like ? "%" : ""
  m = value.match(/\Aalice#{tail}' AND '(\d)#{tail}'='(\d)\z/) || return [] of String
  m[1] == m[2] ? row : [] of String
end

describe "Gori::Probe::Active::BooleanBlindSqli" do
  rule = Gori::Probe::Active::BooleanBlindSqli.new

  it "plans two baselines + a false/true pair per query param (string breakout by default)" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?id=42")
      plan = rule.plan(detail).not_nil!
      plan.params.map(&.name).should eq(["id"])
      plan.followups.size.should eq(5)                                                # 2nd baseline + (false, true) + the confirming pair
      String.new(plan.request).should contain("/s?id=42 ")                            # baseline unchanged
      String.new(plan.followups[0]).should contain("/s?id=42 ")                       # 2nd baseline unchanged
      String.new(plan.followups[1]).should contain("id=42%27%20AND%20%271%27%3D%272") # ' AND '1'='2
      String.new(plan.followups[2]).should contain("id=42%27%20AND%20%271%27%3D%271") # ' AND '1'='1
      String.new(plan.followups[3]).should contain("id=42%27%20AND%20%273%27%3D%274") # ' AND '3'='4
      String.new(plan.followups[4]).should contain("id=42%27%20AND%20%273%27%3D%273") # ' AND '3'='3
    end
  end

  it "fires Critical/ACTIVE when the true leg matches the baseline and the false leg diverges" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?id=42")
      plan = rule.plan(detail).not_nil!
      # base1, base2, false=empty-result page, true≈baseline.
      results = [resp(BASELINE_BODY), resp(BASELINE_BODY), resp(EMPTY_BODY), resp(BASELINE_BODY)]
      dets = rule.detections_all(plan, confirmed(results), detail)
      dets.size.should eq(1)
      dets.first.code.should eq("sqli_boolean_based")
      dets.first.category.should eq(P::Category::ACTIVE)
      dets.first.severity.should eq(Gori::Store::Severity::Critical)
      dets.first.title.should contain("Boolean-based blind SQL injection")
      dets.first.evidence.not_nil!.should contain("id")
    end
  end

  it "fires when the false leg only changes STATUS (same body shape)" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?id=42")
      plan = rule.plan(detail).not_nil!
      results = [resp(BASELINE_BODY), resp(BASELINE_BODY), resp(BASELINE_BODY, status: 404), resp(BASELINE_BODY)]
      rule.detections_all(plan, confirmed(results), detail).size.should eq(1)
    end
  end

  # The legs go FALSE then TRUE, so a limiter that starts refusing mid-sequence fails the TRUE leg.
  it "does NOT fire when a rate limiter trips after the false leg" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?id=42")
      plan = rule.plan(detail).not_nil!
      results = [resp(BASELINE_BODY), resp(BASELINE_BODY), resp(BASELINE_BODY), resp(EMPTY_BODY, status: 429)]
      rule.detections_all(plan, confirmed(results), detail).should be_empty
    end
  end

  # The false leg is sent once, so one transient refusal on it alone reads as the oracle.
  it "does NOT fire when only the false leg hit a transient refusal" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?id=42")
      plan = rule.plan(detail).not_nil!
      [408, 429, 503, 504].each do |status|
        results = [resp(BASELINE_BODY), resp(BASELINE_BODY), resp(EMPTY_BODY, status: status), resp(BASELINE_BODY)]
        rule.detections_all(plan, confirmed(results), detail).should be_empty, status.to_s
      end
      # A 500 is what an injected false predicate often does produce, so it still fires.
      results = [resp(BASELINE_BODY), resp(BASELINE_BODY), resp(EMPTY_BODY, status: 500), resp(BASELINE_BODY)]
      rule.detections_all(plan, confirmed(results), detail).size.should eq(1)
    end
  end

  it "declines when a limiter answers only the false leg" do
    with_store do |store|
      n = 0
      origin = ProbeSimOrigin.new(->(_req : String) {
        n += 1
        n == 3 ? {"429 Too Many Requests", "Retry-After: 1\r\n", "slow down"} : {"200 OK", "Content-Type: text/html\r\n", BASELINE_BODY}
      })
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n",
        target: "/users?name=alice", body: BASELINE_BODY)
      probe_run_only("sqli_boolean_based", detail, origin).should be_empty
      origin.wire.size.should eq(4)
    end
  end

  # Behind API Gateway or an ALB a Lambda that throws is a 502, and so is a Node worker that dies
  # behind nginx: a handler crashing on an empty result reads 502 on the false leg only.
  it "fires when the false predicate crashes a handler behind a gateway (502)" do
    with_store do |store|
      origin = ProbeSimOrigin.new(->(req : String) {
        if URI::Params.parse(req.split(' ', 3)[1].partition('?')[2])["name"]?.try(&.matches?(/' AND '(?:1'='2|3'='4)\z/))
          {"502 Bad Gateway", "Content-Type: application/json\r\n", %({"message": "Internal server error"})}
        else
          {"200 OK", "Content-Type: text/html\r\n", BASELINE_BODY}
        end
      })
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n",
        target: "/users?name=alice", body: BASELINE_BODY)
      probe_run_only("sqli_boolean_based", detail, origin).map(&.code).should eq(["sqli_boolean_based"])
    end
  end

  it "does NOT fire when the false leg also matches the baseline (inert parameter)" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?id=42")
      plan = rule.plan(detail).not_nil!
      # An inert param: appending either predicate changes nothing, so both legs equal the baseline.
      results = [resp(BASELINE_BODY), resp(BASELINE_BODY), resp(BASELINE_BODY), resp(BASELINE_BODY)]
      rule.detections_all(plan, confirmed(results), detail).should be_empty
    end
  end

  it "does NOT fire on reflection (the true leg diverges from the baseline)" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?id=42")
      plan = rule.plan(detail).not_nil!
      # A reflecting endpoint renders the payload, so the always-true leg no longer matches the
      # baseline — the guard that separates injection from reflection. Here the true leg is the
      # empty-shaped body and the false leg matches the baseline: "true≈baseline" is false → decline.
      results = [resp(BASELINE_BODY), resp(BASELINE_BODY), resp(BASELINE_BODY), resp(EMPTY_BODY)]
      rule.detections_all(plan, confirmed(results), detail).should be_empty
    end
  end

  it "declines when the two baselines disagree (self-varying endpoint)" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?id=42")
      plan = rule.plan(detail).not_nil!
      # base1 and base2 are already different pages → no stable reference → decline, even though
      # the false/true legs below would otherwise look like a clean oracle.
      results = [resp(BASELINE_BODY), resp(EMPTY_BODY), resp(EMPTY_BODY), resp(BASELINE_BODY)]
      rule.detections_all(plan, confirmed(results), detail).should be_empty
    end
  end

  it "declines when the second baseline is missing (no stable reference)" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?id=42")
      plan = rule.plan(detail).not_nil!
      rule.detections_all(plan, [resp(BASELINE_BODY)], detail).should be_empty
    end
  end

  it "aggressive adds the numeric breakout and raises the param cap" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?id=42")
      agg = rule.plan(detail, P::Active::Options.new(aggressive: true)).not_nil!
      # One param × three breakouts × (false, true) = 6 legs after the second baseline, and the
      # same again to confirm → 13 followups.
      agg.followups.size.should eq(13)
      String.new(agg.followups[3]).should contain("id=42%20AND%201%3D2")                    #  AND 1=2 (numeric false)
      String.new(agg.followups[4]).should contain("id=42%20AND%201%3D1")                    #  AND 1=1 (numeric true)
      String.new(agg.followups[5]).should contain("id=42%25%27%20AND%20%271%25%27%3D%272")  # %' AND '1%'='2
      String.new(agg.followups[12]).should contain("id=42%25%27%20AND%20%273%25%27%3D%273") # %' AND '3%'='3
      # Cap: default 3 params, aggressive 10.
      wide = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?" + (0...6).map { |i| "p#{i}=v" }.join("&"))
      rule.plan(wide).not_nil!.params.size.should eq(P::Active::BooleanBlindSqli::MAX_PROBE_PARAMS)
      rule.plan(wide, P::Active::Options.new(aggressive: true)).not_nil!.params.size.should eq(6)
    end
  end

  it "fires via the numeric breakout under aggressive when the string breakout does not land" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?id=42")
      plan = rule.plan(detail, P::Active::Options.new(aggressive: true)).not_nil!
      # Layout: base1, base2, [string, numeric, like] × (false, true), then all of them again.
      # String breakout errors in a numeric column (true diverges) → its pair declines; the numeric
      # breakout confirms.
      results = [resp(BASELINE_BODY), resp(BASELINE_BODY),
                 resp(EMPTY_BODY), resp(EMPTY_BODY),    # string legs: both error-shaped, no oracle
                 resp(EMPTY_BODY), resp(BASELINE_BODY), # numeric legs: false diverges, true≈baseline
                 resp(EMPTY_BODY), resp(EMPTY_BODY)]    # like legs: both error-shaped
      rule.detections_all(plan, confirmed(results), detail).size.should eq(1)
    end
  end

  it "gates unsafe methods: POST nil by default, non-nil under allow_unsafe; HEAD always out" do
    with_store do |store|
      post = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?id=42", method: "POST")
      rule.plan(post).should be_nil
      rule.plan(post, P::Active::Options.new(allow_unsafe: true)).should_not be_nil
      head = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?id=42", method: "HEAD")
      rule.plan(head, P::Active::Options.new(allow_unsafe: true)).should be_nil
    end
  end

  it "dedup_key stays identical to plan.dedup_key (equivalence invariant)" do
    with_store do |store|
      ["/s?id=42", "/s?a=1&b=2&c=3&d=4", "/s?flag&x=9", "/s"].each do |t|
        detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: t)
        rule.dedup_key(detail).should eq(rule.plan(detail).try(&.dedup_key))
      end
      none = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s")
      rule.dedup_key(none).should be_nil
      rule.plan(none).should be_nil
    end
  end

  it "dedup_key distinguishes aggressive mode and matches plan.dedup_key" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?id=42")
      base_key = rule.dedup_key(detail).not_nil!
      aggr_opts = P::Active::Options.new(aggressive: true)
      aggr_key = rule.dedup_key(detail, aggr_opts).not_nil!

      base_key.should_not eq(aggr_key)
      aggr_key.should contain("|aggr")
      rule.plan(detail, aggr_opts).not_nil!.dedup_key.should eq(aggr_key)
    end
  end

  it "requests_per_flow is 4..8, and up to 14 with a candidate (default posture)" do
    rule.requests_per_flow.should eq(4..14)
  end

  # A one-row difference in a page of several KB moves the SimHash by less than its radius.
  it "fires on a missing row in a long page, and still when the page prints the search term" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/users?name=alice")
      {"plain"        => ->(_v : String) { "" },
       "raw echo"     => ->(v : String) { v },
       "escaped echo" => ->(v : String) { HTML.escape(v) },
       "link echo"    => ->(v : String) { "?name=#{URI.encode_www_form(v)}" },
       "not UTF-8"    => ->(_v : String) { String.new(Bytes[0xE9, 0x20, 0xFF]) },
      }.each do |label, echo|
        n = 0
        origin = ProbeSimOrigin.new(->(req : String) {
          v = name_of(req)
          n += 1
          {"200 OK", "Content-Type: text/html\r\n", "<h1>#{echo.call(v)}</h1>#{long_page(sql_rows(v), n)}"}
        })
        dets = probe_run_only("sqli_boolean_based", detail, origin)
        dets.map(&.evidence).should eq(["param `name`"]), label
        origin.wire.size.should eq(6), label
      end
    end
  end

  it "stays silent on a long page that only echoes the parameter" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/users?name=alice")
      origin = ProbeSimOrigin.new(->(req : String) { {"200 OK", "", long_page(["you searched #{name_of(req)}"])} })
      probe_run_only("sqli_boolean_based", detail, origin).should be_empty
      origin.wire.size.should eq(4)
    end
  end

  # Both baselines and the first true leg get one variant, the first false leg the other.
  it "drops a candidate the confirming pair does not repeat" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/users?name=alice")
      n = 0
      origin = ProbeSimOrigin.new(->(_req : String) { {"200 OK", "", long_page([(n += 1) == 3 ? "offer of the week" : "news"])} })
      probe_run_only("sqli_boolean_based", detail, origin).should be_empty
      origin.wire.size.should eq(6)
    end
  end

  it "stops after two requests when the page does not repeat itself" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/users?name=alice")
      n = 0
      origin = ProbeSimOrigin.new(->(_req : String) { {"200 OK", "", (n += 1).odd? ? BASELINE_BODY : EMPTY_BODY} })
      probe_run_only("sqli_boolean_based", detail, origin).should be_empty
      origin.wire.size.should eq(2)
    end
  end

  it "finds a LIKE '%…%' search under aggressive" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/users?name=alice")
      origin = ProbeSimOrigin.new(->(req : String) { {"200 OK", "", long_page(sql_rows(name_of(req), like: true))} })
      probe_run_only("sqli_boolean_based", detail, origin).should be_empty
      probe_run_only("sqli_boolean_based", detail, origin, P::Active::Options.new(aggressive: true)).size.should eq(1)
    end
  end

  it "leaves an anti-CSRF token alone and probes a cache buster last" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n",
        target: "/users?utm_source=a&csrf_token=t&_=1&v=2&name=alice&id=7")
      plan = rule.plan(detail).not_nil!
      plan.params.map(&.name).should eq(["name", "id", "utm_source"])
      rule.dedup_key(detail).should eq(plan.dedup_key)
      only = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/users?csrf_token=t")
      rule.plan(only).should be_nil
    end
  end
end
