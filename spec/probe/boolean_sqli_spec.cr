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

# An identifier gets the string pair, and the one inside a function and the double-quoted one behind it.
private ONE_PAIR = "/s?id=0b0e7d0a-5f0e-4c53-9d4e-0a8d7c1e2f3a"

# `results` as [baseline, baseline, (false, true) per pair], in the order the plan asks: the quotes,
# which break the query, so the second baseline and the true legs come before the false ones and are
# not asked again behind them; then the three controls, answered like the baseline, and the confirming
# pairs, `again` or answered like the first ones, with the last true leg twice. The last of the plan's `pairs` are not asked.
private def confirmed(results : Array(Gori::Repeater::Result), pairs = 3,
                      again : Array(Gori::Repeater::Result)? = nil) : Array(Gori::Repeater::Result)
  unsent = Gori::Probe::Active::Evidence::UNSENT
  asked = results[2..].each_slice(2).to_a
  asked += [[unsent, unsent]] * (pairs - asked.size)
  [results[0], resp("syntax error", status: 500), results[1]] + asked.map(&.[1]) + asked.map(&.[0]) +
    [unsent] * (1 + pairs) + [results[0]] * 3 +
    (again ? again + [again.last] + [unsent] * 5 * (pairs - 1) : asked.flat_map { |pair| pair + pair + [pair[1]] })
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
  m = value.match(/\Aalice#{tail}' and '(\d)#{tail}'='(\d)\z/) || return [] of String
  m[1] == m[2] ? row : [] of String
end

# `value` without the comments a SQL parser drops, nil when it holds something that parses nowhere.
private def comment(value : String) : String?
  bare = value.gsub(/\/\*.*?\*\/|-- [^\n]*(?:\n|\z)/, "")
  bare unless bare.matches?(/['"*\/]/)
end

describe "Gori::Probe::Active::BooleanBlindSqli" do
  rule = Gori::Probe::Active::BooleanBlindSqli.new

  # The legs behind quotes that got another page, then those behind quotes that did not.
  it "plans the quotes, two baselines and a false/true pair for each breakout of a text param" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?id=ab")
      plan = rule.plan(detail).not_nil!
      plan.params.map(&.name).should eq(["id"])
      String.new(plan.request).should contain("/s?id=ab ") # baseline unchanged
      sent = plan.followups.map { |b| String.new(b).split(' ', 3)[1].lchop("/s?") }
      # ' AND '1'='1, %' AND '1%'='1, ') AND ('1'='1 and " AND "1"="1
      truthy = ["id=ab%27%20and%20%271%27%3D%271", "id=ab%25%27%20and%20%271%25%27%3D%271",
                "id=ab%27)%20and%20(%271%27%3D%271", "id=ab%22%20and%20%221%22%3D%221"]
      sent[0, 15].should eq(["id=ab%27%22", "id=ab"] + truthy + truthy.map(&.sub(/1\z/, "2")) + ["id=ab"] + truthy)
      sent[15, 3].each(&.should(start_with("id=ab&__gori_cache_bust=")))
      sent[18, 4].should eq(["id=ab%27%20and%20%273%27%3D%274", "id=ab%27%20and%20%273%27%3D%273",
                             "id=ab%27%20and%20%275%27%3D%276", "id=ab%27%20and%20%275%27%3D%275"])
      sent[22].should eq(sent[21])
      sent.size.should eq(38)
      # The captured request and the quotes are what `sqli_error_based` asks as well.
      plan.shared.should eq(2)
    end
  end

  it "fires Critical/ACTIVE when the true leg matches the baseline and the false leg diverges" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: ONE_PAIR)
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
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: ONE_PAIR)
      plan = rule.plan(detail).not_nil!
      results = [resp(BASELINE_BODY), resp(BASELINE_BODY), resp(BASELINE_BODY, status: 404), resp(BASELINE_BODY)]
      rule.detections_all(plan, confirmed(results), detail).size.should eq(1)
    end
  end

  it "does NOT fire when a rate limiter trips after the false leg" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: ONE_PAIR)
      plan = rule.plan(detail).not_nil!
      results = [resp(BASELINE_BODY), resp(BASELINE_BODY), resp(BASELINE_BODY), resp(EMPTY_BODY, status: 429)]
      rule.detections_all(plan, confirmed(results), detail).should be_empty
    end
  end

  # The false leg is sent once, so one transient refusal on it alone reads as the oracle.
  it "does NOT fire when only the false leg hit a transient refusal" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: ONE_PAIR)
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
      origin.wire.size.should eq(3)
    end
  end

  # Behind API Gateway or an ALB a Lambda that throws is a 502, and so is a Node worker that dies
  # behind nginx: a handler crashing on an empty result reads 502 on the false leg only.
  it "fires when the false predicate crashes a handler behind a gateway (502)" do
    with_store do |store|
      origin = ProbeSimOrigin.new(->(req : String) {
        if URI::Params.parse(req.split(' ', 3)[1].partition('?')[2])["name"]?.try(&.matches?(/' and '(?:1'='2|3'='4|5'='6)\z/))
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
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: ONE_PAIR)
      plan = rule.plan(detail).not_nil!
      # An inert param: appending either predicate changes nothing, so both legs equal the baseline.
      results = [resp(BASELINE_BODY), resp(BASELINE_BODY), resp(BASELINE_BODY), resp(BASELINE_BODY)]
      rule.detections_all(plan, confirmed(results), detail).should be_empty
    end
  end

  it "does NOT fire on reflection (the true leg diverges from the baseline)" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: ONE_PAIR)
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
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: ONE_PAIR)
      plan = rule.plan(detail).not_nil!
      # base1 and base2 are already different pages → no stable reference → decline, even though
      # the false/true legs below would otherwise look like a clean oracle.
      results = [resp(BASELINE_BODY), resp(EMPTY_BODY), resp(EMPTY_BODY), resp(BASELINE_BODY)]
      rule.detections_all(plan, confirmed(results), detail).should be_empty
    end
  end

  it "declines when the second baseline is missing (no stable reference)" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: ONE_PAIR)
      plan = rule.plan(detail).not_nil!
      rule.detections_all(plan, [resp(BASELINE_BODY)], detail).should be_empty
    end
  end

  it "adds the numeric pair for a value that is a number, and only there" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?name=ab&id=42&at=-1.5")
      plan = rule.plan(detail).not_nil!
      plan.params.map(&.name).should eq(["name", "id", "at"])
      sent = plan.followups.map { |b| String.new(b).split(' ', 3)[1] }
      # The quotes, the captured request, the true leg of every pair and the false ones: the string, LIKE,
      # function and double-quote pairs of a text, the string, number, comment and double-quote ones of a number.
      sent[0, 3].should eq(["/s?name=ab%27%22&id=42&at=-1.5", "/s?name=ab&id=42%27%22&at=-1.5", "/s?name=ab&id=42&at=-1.5%27%22"])
      sent[3].should eq("/s?name=ab&id=42&at=-1.5")
      text = {"%27%20and%20%271%27%3D%27_", "%25%27%20and%20%271%25%27%3D%27_", "%27)%20and%20(%271%27%3D%27_", "%22%20and%20%221%22%3D%22_"}
      number = {"%27%20and%20%271%27%3D%27_", "%20and%201%3D_", "", "%22%20and%20%221%22%3D%22_"}
      legs = ->(digit : String, comment : String) {
        text.map { |x| "/s?name=ab#{x.sub('_', digit)}&id=42&at=-1.5" }.to_a +
        number.map { |x| "/s?name=ab&id=42#{x.empty? ? comment : x.sub('_', digit)}&at=-1.5" }.to_a +
        number.map { |x| "/s?name=ab&id=42&at=-1.5#{x.empty? ? comment : x.sub('_', digit)}" }.to_a
      }
      sent[4, 12].should eq(legs.call("1", "%2F%2A1%2F2%2A%2A%2F"))  # /*1/2**/
      sent[16, 12].should eq(legs.call("2", "%2F%2A1%2A%2F%2A%2F2")) # /*1*/*/2
      sent[28, 13].should eq(sent[3, 13])
      # Asked twice more with other literals, after the three controls, and the last true leg once more.
      sent[69, 5].should eq(["/s?name=ab&id=42%20and%203%3D4&at=-1.5", "/s?name=ab&id=42%20and%203%3D3&at=-1.5",
                             "/s?name=ab&id=42%20and%205%3D6&at=-1.5", "/s?name=ab&id=42%20and%205%3D5&at=-1.5",
                             "/s?name=ab&id=42%20and%205%3D5&at=-1.5"])
      sent.size.should eq(104)
    end
  end

  # `WHERE id = <value>`, which the quoted pair only breaks.
  it "finds an injection into a number, and names the right parameter" do
    with_store do |store|
      row = ->(id : String) {
        m = id.match(/\A7(?: and (\d)=(\d))?\z/)
        m.nil? ? {"500 Internal Server Error", "", "oops"} : {"200 OK", "", m[1]? == m[2]? ? "Order 7: a desk lamp" : "No such order"}
      }
      query = ProbeSimOrigin.new(->(req : String) { row.call(URI::Params.parse(req.split(' ', 3)[1].partition('?')[2])["id"]) })
      hit = probe_run_only("sqli_boolean_based",
        probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/orders?name=ab&id=7&sort=up"), query)
      hit.map(&.evidence).should eq(["param `id`"])

      # A JSON number is sent as a string, which is what the server concatenates.
      body = %({"id":7,"q":"ab"})
      json = ProbeSimOrigin.new(->(req : String) { row.call(JSON.parse(req.partition("\r\n\r\n")[2])["id"].to_s) })
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/orders", method: "POST", req_body: body,
        req_headers: "Content-Type: application/json\r\nContent-Length: #{body.bytesize}\r\n")
      hit = probe_run_only("sqli_boolean_based", detail, json, P::Active::Options.new(allow_unsafe: true))
      hit.map(&.evidence).should eq(["param `id`"])
    end
  end

  # `str_replace("'", "", $id)` in front of `WHERE id = $id`.
  it "finds an injection into a number that loses its quotes on the way" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/orders?id=7")
      origin = ProbeSimOrigin.new(->(req : String) {
        id = URI::Params.parse(req.split(' ', 3)[1].partition('?')[2])["id"].delete(%('"))
        m = id.match(/\A7(?: and (\d)=(\d))?\z/)
        m.nil? ? {"500 Internal Server Error", "", "oops"} : {"200 OK", "", m[1]? == m[2]? ? "Order 7: a desk lamp" : "No such order"}
      })
      probe_run_only("sqli_boolean_based", detail, origin).map(&.evidence).should eq(["param `id`"])
    end
  end

  # The same behind a page that marks the captured number alone (`<option selected>`): the quotes and the
  # true leg get one page there, near the captured one.
  it "finds it where the page depends on the number as it was sent, too" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/items?min=20")
      origin = ProbeSimOrigin.new(->(req : String) {
        raw = URI::Params.parse(req.split(' ', 3)[1].partition('?')[2])["min"]
        m = raw.delete(%('")).match(/\A20(?: and (\d)=(\d))?\z/)
        page = m && m[1]? == m[2]? ? long_page(["chair", "desk", "lamp"]) : EMPTY_BODY
        {"200 OK", "", "<h2>#{raw == "20" ? "Over twenty" : "All products"}</h2>#{page}"}
      })
      probe_run_only("sqli_boolean_based", detail, origin).map(&.evidence).should eq(["param `min`"])
    end
  end

  # Two short answers with nothing in common but their shape, so the status is all there is to compare.
  it "finds an injection in a short answer with an id of its own" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/api/item?id=7")
      random = Random.new(5)
      letters = ('0'..'9').to_a + ('A'..'Z').to_a + ('a'..'z').to_a
      found = (1..40).count do
        origin = ProbeSimOrigin.new(->(req : String) {
          raw = URI::Params.parse(req.split(' ', 3)[1].partition('?')[2])["id"]
          m = raw.match(/\A7(?: and (\d)=(\d))?\z/)
          status, rest = if m.nil?
                           {"500 Internal Server Error", %("error":"internal error")}
                         elsif m[1]? == m[2]?
                           {"200 OK", %("path":"items/#{raw.gsub(/\W+/, "-")}","name":"desk lamp")}
                         else
                           {"404 Not Found", %("error":"not found")}
                         end
          {status, "Content-Type: application/json\r\n", %({"request_id":"req_#{Array.new(10) { letters.sample(random) }.join}",#{rest}})}
        })
        !probe_run_only("sqli_boolean_based", detail, origin).empty?
      end
      found.should be >= 32
    end
  end

  # The quotes decide about the LIKE pair alone. A worker that dies on the broken query says nothing.
  it "asks the LIKE pair behind quotes that got no answer, and not behind a limiter" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/users?name=alice")
      run = ->(status : String) {
        origin = ProbeSimOrigin.new(->(req : String) {
          name_of(req).ends_with?(%('")) ? {status, "", "no"} : {"200 OK", "", long_page(sql_rows(name_of(req)))}
        })
        found = probe_run_only("sqli_boolean_based", detail, origin).size
        {found, origin.wire.any?(&.includes?("%25%27%20and"))}
      }
      run.call("503 Service Unavailable").should eq({1, true})
      run.call("429 Too Many Requests").should eq({1, false})
    end
  end

  # `catch { taken = true }` around the query behind `/available?username=`.
  it "finds an injection whose broken query answers like the captured value" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/available?username=alice")
      origin = ProbeSimOrigin.new(->(req : String) {
        name = URI::Params.parse(req.split(' ', 3)[1].partition('?')[2])["username"]
        {"200 OK", "Content-Type: application/json\r\n", %({"available": #{name.count('\'').even? && sql_rows(name).empty?}})}
      })
      probe_run_only("sqli_boolean_based", detail, origin).map(&.evidence).should eq(["param `username`"])
    end
  end

  it "asks both pairs of a search field in any case" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/exists?q=ali")
      origin = ProbeSimOrigin.new(->(req : String) {
        q = URI::Params.parse(req.split(' ', 3)[1].partition('?')[2])["q"]
        # `name LIKE '%…%'`, and true where the query fails.
        m = q.match(/\Aali%' and '(\d)%'='(\d)\z/)
        found = q == "ali" || q.count('\'').odd? || (m && m[1] == m[2])
        {"200 OK", "Content-Type: application/json\r\n", %({"exists": #{!!found}})}
      })
      probe_run_only("sqli_boolean_based", detail, origin).map(&.evidence).should eq(["param `q`"])
    end
  end

  it "asks no LIKE pair of a value that a validator refuses" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/users?name=alice")
      origin = ProbeSimOrigin.new(->(req : String) {
        name_of(req).matches?(/\A\w+\z/) ? {"200 OK", "", "alice"} : {"400 Bad Request", "", "name: letters only"}
      })
      probe_run_only("sqli_boolean_based", detail, origin).should be_empty
      origin.wire.size.should eq(4) # the page twice, the quotes and one true leg
      origin.wire.any?(&.includes?("%25%27")).should be_false
    end
  end

  # A login locks an account after some failures in a row, and a success starts the count anew.
  it "keeps a login below its lockout" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/login", method: "POST",
        req_headers: "Content-Type: application/x-www-form-urlencoded\r\n", req_body: "user=ann&pass=s3cret")
      failures = 0
      origin = ProbeSimOrigin.new(->(req : String) {
        form = URI::Params.parse(req.partition("\r\n\r\n")[2])
        # `WHERE user = '…' AND pass = '…'`
        ok = {"user" => "ann", "pass" => "s3cret"}.all? { |key, value| form[key].matches?(/\A#{value}(?:' and '(\d)'='\1)?\z/) }
        if failures >= 3
          {"429 Too Many Requests", "", "locked"}
        else
          failures = ok ? 0 : failures + 1
          {"200 OK", "", ok ? "welcome back" : "wrong user or password"}
        end
      })
      rules = P::Active::RULES.map(&.info.id).reject(&.in?("sqli_error_based", "sqli_boolean_based")).to_set
      dets = P::Active.analyze(detail, outbound: ungated_outbound, overrides: nil, backend: origin, disabled: rules,
        opts: P::Active::Options.new(allow_unsafe: true))
      dets.map(&.code).should contain("sqli_boolean_based")
    end
  end

  # What applications do with a number that has text behind it.
  it "asks the fields of a login no pair that needs the quotes first" do
    with_store do |store|
      {"tenant=12&user=ann&password=s3cret", "account=1001&pin=4321", "account=ann&login_otp=ab12cd"}.each do |form|
        detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/login", method: "POST",
          req_headers: "Content-Type: application/x-www-form-urlencoded\r\n", req_body: form)
        sent = rule.plan(detail, P::Active::Options.new(allow_unsafe: true)).not_nil!.followups.map { |b| String.new(b) }
        sent.any?(&.includes?("%27%20and")).should be_true, form
        sent.any?(&.matches?(/%2[25](?:%27)?%20and/)).should be_false, form
      end
      # `shopping` and `spin` are no PIN.
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?spin=ab")
      rule.plan(detail).not_nil!.followups.any? { |b| String.new(b).includes?("%22%20and") }.should be_true
    end
  end

  it "stays silent on a number that no query concatenates" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/list?page=2")
      page = ->(req : String) { URI::Params.parse(req.split(' ', 3)[1].partition('?')[2])["page"] }
      # The page, the quotes, and the two false legs. Where the quotes got another page, that page once
      # more and the two true legs instead, and where only the false legs did, those as well.
      cost = {"reads the leading digits" => 4, "prints it" => 4, "falls back to page one" => 6, "keeps every digit" => 7}
      {
        "reads the leading digits" => ->(v : String) { {"200 OK", "", "Page #{v.to_i(strict: false)} of the list"} },
        "refuses the rest"         => ->(v : String) { v == "2" ? {"200 OK", "", "Page 2"} : {"400 Bad Request", "", "page: not a number"} },
        "falls back to page one"   => ->(v : String) { {"200 OK", "", v == "2" ? "Page 2: lamps" : "Page 1: chairs"} },
        "keeps every digit"        => ->(v : String) { {"200 OK", "", v.delete("^0-9") == "2" ? "Page 2: lamps" : "Page #{v.delete("^0-9")}: empty"} },
        "prints it"                => ->(v : String) { {"200 OK", "", "<p>Results for #{HTML.escape(v)}</p>"} },
      }.each do |label, answer|
        origin = ProbeSimOrigin.new(->(req : String) { answer.call(page.call(req)) })
        probe_run_only("sqli_boolean_based", detail, origin).should be_empty, label
        origin.wire.size.should eq(cost[label]? || 5), label
      end
    end
  end

  it "aggressive adds every breakout and raises the param cap" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?id=42")
      agg = rule.plan(detail, P::Active::Options.new(aggressive: true)).not_nil!
      # One param × seven breakouts: the quotes, the second baseline, seven true legs and seven false ones,
      # the baseline and the true legs in their other place, three controls, and every pair twice more to
      # confirm, with one more true leg → 62 followups.
      agg.followups.size.should eq(62)
      String.new(agg.followups[3]).should contain("id=42%20and%201%3D1")                    #  AND 1=1 (numeric true)
      String.new(agg.followups[8]).should contain("id=42%2F%2A1%2F2%2A%2A%2F")              # what a number gets by default
      String.new(agg.followups[10]).should contain("id=42%20and%201%3D2")                   #  AND 1=2 (numeric false)
      String.new(agg.followups[11]).should contain("id=42%25%27%20and%20%271%25%27%3D%272") # %' AND '1%'='2
      String.new(agg.followups[38]).should contain("id=42%25%27%20and%20%273%25%27%3D%273") # %' AND '3%'='3
      # Cap: default 6 params, aggressive 10.
      wide = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?" + (0...12).map { |i| "p#{i}=v" }.join("&"))
      rule.plan(wide).not_nil!.params.size.should eq(6)
      rule.plan(wide, P::Active::Options.new(aggressive: true)).not_nil!.params.size.should eq(10)
    end
  end

  it "fires via the numeric breakout under aggressive when the string breakout does not land" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?id=42")
      plan = rule.plan(detail, P::Active::Options.new(aggressive: true)).not_nil!
      # String breakout errors in a numeric column (true diverges) → its pair declines; the numeric
      # breakout confirms.
      results = [resp(BASELINE_BODY), resp(BASELINE_BODY),
                 resp(EMPTY_BODY), resp(EMPTY_BODY),    # string legs: both error-shaped, no oracle
                 resp(EMPTY_BODY), resp(BASELINE_BODY), # numeric legs: false diverges, true≈baseline
                 resp(EMPTY_BODY), resp(EMPTY_BODY)]    # like legs: both error-shaped
      rule.detections_all(plan, confirmed(results, pairs: 7), detail).size.should eq(1)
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

  # `?q=alice` never got the numeric pair, so it must not stand for `?q=42`.
  it "keys a parameter whose value is a number apart" do
    with_store do |store|
      key = ->(target : String) { rule.dedup_key(probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: target)).not_nil! }
      key.call("/s?id=42&page=1").should_not eq(key.call("/s?id=alice&page=1"))
      key.call("/s?id=42&page=1").should eq(key.call("/s?id=43&page=2"))
      key.call("/s?id=alice").should_not contain("|num")
      # A search box gets the LIKE pair, whatever it holds.
      key.call("/s?q=42&page=1").should eq(key.call("/s?q=alice&page=1"))
      key.call("/s?sort=name").should_not eq(key.call("/s?sort=name:desc"))
      key.call("/s?limit=5").should_not eq(key.call("/s?limit=all"))
    end
  end

  it "requests_per_flow is 2 where nothing moves, and up to 210 with every pair a candidate (default posture)" do
    rule.requests_per_flow.should eq(2..210)
  end

  # A filter form submits every field it has.
  it "spends its parameters on the fields that hold something" do
    with_store do |store|
      asked = ->(query : String) {
        rule.plan(probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/list?#{query}")).not_nil!.params.map(&.name)
      }
      asked.call("min=&max=&brand=&tag=&shop=&city=&cat=light").should eq(["cat", "min", "max", "brand", "tag", "shop"])
      asked.call("active=true&sale=false&new=true&hot=false&used=true&stock=on&cat=light").should eq(["cat", "active", "sale", "new", "hot", "used"])
      asked.call("ids[]=1&ids[]=2&ids[]=3&a=x&b=y&c=z&cat=light").should eq(["ids[]", "a", "b", "c", "cat", "ids[]"])
      # The same name in the body is another parameter.
      body = "id=7&title=a&descr=b&tab=x&more=c"
      both = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/edit?id=7&tab=main", method: "POST",
        req_body: body, req_headers: "Content-Type: application/x-www-form-urlencoded\r\nContent-Length: #{body.bytesize}\r\n")
      rule.plan(both, P::Active::Options.new(allow_unsafe: true)).not_nil!.params.map { |p| "#{p.location} #{p.name}" }
        .should eq(["query id", "query tab", "form id", "form title", "form descr", "form tab"])
      # An empty search box is one all the same, and under the cap nothing is reordered.
      asked.call("q=&min=&max=&brand=&tag=&shop=&city=&cat=light").should eq(["q", "cat", "min", "max", "brand", "tag"])
      asked.call("min=&cat=light").should eq(["min", "cat"])
    end
  end

  # `ORDER BY <column>`, where no predicate can follow.
  it "finds an injection into the column a listing is sorted by" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/list?sort=name")
      origin = ProbeSimOrigin.new(->(req : String) {
        v = URI::Params.parse(req.split(' ', 3)[1].partition('?')[2])["sort"]
        comment(v) == "name" ? {"200 OK", "", long_page(["chair", "desk", "lamp"])} : {"500 Internal Server Error", "", "oops"}
      })
      probe_run_only("sqli_boolean_based", detail, origin).map(&.evidence).should eq(["param `sort`"])
      # An allowlist answers the default order for whatever it does not know.
      listed = ProbeSimOrigin.new(->(req : String) {
        known = req.lines.first.includes?("sort=name ")
        {"200 OK", "", long_page(known ? ["chair", "desk", "lamp"] : ["lamp", "chair", "desk"])}
      })
      probe_run_only("sqli_boolean_based", detail, listed).should be_empty
    end
  end

  # `preg_replace('#/\\*.*?\\*/#', '', $id)` leaves `7*/2` of a broken comment, and binds it.
  it "does not take a filter that strips comments for a query" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/list?page_id=7")
      origin = ->(value : String -> Bool) {
        ProbeSimOrigin.new(->(req : String) {
          v = URI::Params.parse(req.split(' ', 3)[1].partition('?')[2])["page_id"]
          value.call(v) ? {"200 OK", "", long_page(["chair", "desk", "lamp"])} : {"200 OK", "", "nothing found"}
        })
      }
      bound = origin.call(->(v : String) { v.gsub(/\/\*.*?\*\//, "").to_i? == 7 })
      probe_run_only("sqli_boolean_based", detail, bound).should be_empty
      # One that leaves a space in their place, which a number is read without.
      spaced = origin.call(->(v : String) { v.gsub(/\/\*.*?\*\//, " ").to_i? == 7 })
      probe_run_only("sqli_boolean_based", detail, spaced).should be_empty
      # `SELECT TOP 0 7 id`: one zero in front of the number is a query, two are none.
      top = origin.call(->(v : String) { !v.starts_with?("0/*3*/0/*") && comment(v).try(&.lstrip('0')) == "7" })
      probe_run_only("sqli_boolean_based", detail, top).size.should eq(1)
      # What trims a value takes the end of its last line, and the rest of the query stands behind it.
      trimmed = origin.call(->(v : String) { !v.starts_with?("0/*") && comment("#{v.strip} and 1=1\n") == "7 and 1=1\n" })
      probe_run_only("sqli_boolean_based", detail, trimmed).size.should eq(1)
      # What stands directly in front of the number (`FROM stats_2024`), or checks how the value begins,
      # wants nothing between.
      joined = origin.call(->(v : String) { v.matches?(/\A[1-9]/) && comment("stats_#{v.strip} limit 5") == "stats_7 limit 5" })
      probe_run_only("sqli_boolean_based", detail, joined).size.should eq(1)
      # `LIMIT 7`: two numbers side by side are no more of a query than a broken comment.
      query = origin.call(->(v : String) { !v.starts_with?("0/*") && comment(v) == "7" })
      probe_run_only("sqli_boolean_based", detail, query).size.should eq(1)
    end
  end

  # `rows[0].name` of a query that found nothing.
  it "asks a LIKE where no row is an error as well" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/list?name=alice")
      origin = ProbeSimOrigin.new(->(req : String) {
        v = URI::Params.parse(req.split(' ', 3)[1].partition('?')[2])["name"]
        found = v == "alice" || v.match(/\Aalice%' and '(\d)%'='(\d)\z/).try { |m| m[1] == m[2] }
        found ? {"200 OK", "", long_page(["alice liddell"])} : {"500 Internal Server Error", "", "oops"}
      })
      probe_run_only("sqli_boolean_based", detail, origin).map(&.evidence).should eq(["param `name`"])
    end
  end

  it "asks with double quotes behind a filter that knows the single one" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/list?name=alice")
      origin = ProbeSimOrigin.new(->(req : String) {
        v = URI::Params.parse(req.split(' ', 3)[1].partition('?')[2])["name"]
        next_page = v == "alice" || v.match(/\Aalice" and "(\d)"="(\d)\z/).try { |m| m[1] == m[2] }
        v.includes?('\'') ? {"403 Forbidden", "", "blocked"} : {"200 OK", "", next_page ? long_page(["alice liddell"]) : "nothing found"}
      })
      probe_run_only("sqli_boolean_based", detail, origin).map(&.evidence).should eq(["param `name`"])
    end
  end

  # What a comment cannot show: a filter that names it, one that takes the quotes out (and so says
  # nothing in the gate), an error that falls back to the order asked for, and a language without it.
  it "asks a column, a direction and a size as predicates too" do
    with_store do |store|
      rows = ["chair", "desk", "lamp"]
      truth = ->(v : String, shape : Regex) { v.match(shape).try { |m| m[1] == m[2] } }
      sorted = ->(v : String, own : String) {
        ok = v == own ? true : truth.call(v, /\ACASE WHEN (\d)=(\d) THEN #{own} ELSE NULL END\z/)
        ok.nil? ? nil : long_page(ok ? rows : rows.reverse)
      }
      directed = ->(v : String, own : String) {
        ok = v == own ? true : truth.call(v, /\A#{own},\(CASE WHEN (\d)=(\d) THEN 1 ELSE \(SELECT 1 UNION SELECT 2\) END\)\z/)
        ok ? long_page(rows) : nil
      }
      sized = ->(v : String, own : String) {
        ok = v == own ? true : truth.call(v, /\A#{own} and (\d)=(\d)\z/)
        ok.nil? ? nil : long_page(ok ? rows : [] of String)
      }
      {
        {"sort=price", "price", sorted}, {"dir=desc", "desc", directed}, {"sort=name%20desc", "name desc", directed},
        {"size=42", "42", sized}, {"order=7", "7", sized},
      }.each do |query, own, run|
        name = query.partition('=')[0]
        detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/list?#{query}")
        {
          "block list" => ->(v : String) { v.matches?(/\/\*|['"#;]|--/) ? nil : run.call(v, own) },
          "no quotes"  => ->(v : String) { v.includes?("/*") ? nil : run.call(v.delete(%('")), own) },
        }.each do |label, handler|
          origin = ProbeSimOrigin.new(->(req : String) {
            page = handler.call(URI::Params.parse(req.split(' ', 3)[1].partition('?')[2])[name])
            page ? {"200 OK", "", page} : {"400 Bad Request", "", "no"}
          })
          probe_run_only("sqli_boolean_based", detail, origin).map(&.evidence).should eq(["param `#{name}`"]), "#{query}, #{label}"
        end
      end
      # `catch { order = "price" }`
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/list?sort=price")
      falling = ProbeSimOrigin.new(->(req : String) {
        v = URI::Params.parse(req.split(' ', 3)[1].partition('?')[2])["sort"]
        {"200 OK", "", sorted.call(v, "price") || long_page(rows)}
      })
      probe_run_only("sqli_boolean_based", detail, falling).map(&.evidence).should eq(["param `sort`"])
    end
  end

  # A page that prints the value and loses its comments to a minifier, `*/2` of the false leg not.
  it "is not put off by a minifier that takes comments out of the page" do
    with_store do |store|
      ["sort=id", "order=desc", "sort=price:desc"].each do |query|
        detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/list?#{query}")
        origin = ProbeSimOrigin.new(->(req : String) {
          v = URI::Params.parse(req.split(' ', 3)[1].partition('?')[2])[query.partition('=')[0]]
          {"200 OK", "", long_page(["chair", "desk", "lamp", "sorted by #{v}"]).gsub(/\/\*.*?\*\//, "")}
        })
        probe_run_only("sqli_boolean_based", detail, origin).should be_empty, query
      end
    end
  end

  # `?sort={"price":1}`: Ruby's JSON parser and Json.NET read past `/*1*/` and stop at a `*/2`.
  it "asks no comment of a JSON document" do
    with_store do |store|
      ["sort=%7B%22price%22:1%7D", "sort={%22price%22:1}", "fields=[%22id%22]", "select=%5B%22id%22%5D"].each do |query|
        detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/list?#{query}")
        lenient = ProbeSimOrigin.new(->(req : String) {
          v = URI::Params.parse(req.split(' ', 3)[1].partition('?')[2])[query.partition('=')[0]].gsub(/\/\*.*?\*\//, "")
          (JSON.parse(v) rescue nil) ? {"200 OK", "", long_page(["chair", "desk"])} : {"400 Bad Request", "", "no"}
        })
        probe_run_only("sqli_boolean_based", detail, lenient).should be_empty, query
        lenient.wire.none?(&.includes?("%2F%2A")).should be_true, query
      end
    end
  end

  # `ORDER BY name desc`, whole or put together by the server from the two parts.
  it "finds an injection into a column sent with its direction" do
    with_store do |store|
      {"sort=name%20desc" => "sort", "order_by=price+ASC" => "order_by", "sort=name:desc" => "sort", "sort=-name" => "sort"}.each do |query, name|
        detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/list?#{query}")
        own = URI::Params.parse(query)[name].split(/[: ]/)
        origin = ProbeSimOrigin.new(->(req : String) {
          v = URI::Params.parse(req.split(' ', 3)[1].partition('?')[2])[name].split(/[: ]/)
          same = comment(v[0]) == own[0] && v[1]? == own[1]?
          same ? {"200 OK", "", long_page(["chair", "desk", "lamp"])} : {"500 Internal Server Error", "", "oops"}
        })
        probe_run_only("sqli_boolean_based", detail, origin).map(&.evidence).should eq(["param `#{name}`"]), query
        listed = ProbeSimOrigin.new(->(req : String) {
          known = req.lines.first.includes?("#{query} ")
          {"200 OK", "", long_page(known ? ["chair", "desk", "lamp"] : ["lamp", "chair", "desk"])}
        })
        probe_run_only("sqli_boolean_based", detail, listed).should be_empty, query
      end
    end
  end

  # `LIMIT 5` and a list of columns, where neither a quote nor a predicate fits.
  it "finds an injection into a page size and a list of columns" do
    with_store do |store|
      {"limit=5" => "limit", "offset=20" => "offset", "fields=id,name" => "fields", "group_by=city" => "group_by"}.each do |query, name|
        detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/list?#{query}")
        own = URI::Params.parse(query)[name]
        value = ->(req : String) { URI::Params.parse(req.split(' ', 3)[1].partition('?')[2])[name] }
        origin = ProbeSimOrigin.new(->(req : String) {
          comment(value.call(req)) == own ? {"200 OK", "", long_page(["chair", "desk", "lamp"])} : {"500 Internal Server Error", "", "oops"}
        })
        probe_run_only("sqli_boolean_based", detail, origin).map(&.evidence).should eq(["param `#{name}`"]), query
        # What reads the value up to its first odd character, or splits it at a slash, runs no SQL.
        # Nor does one that takes its letters or digits, or minds how long it is and what it is made of.
        {->(v : String) { v[/\A[\w,]*/] }, ->(v : String) { v.split('/')[0] }, ->(v : String) { v.gsub(/[^a-z,]/, "") },
         ->(v : String) { v.gsub(/\D/, "")[0, 1]? || "" }, ->(v : String) { v.size > own.size + 6 ? "long" : own },
         ->(v : String) { v.count("^a-z0-9,") > 5 ? "odd" : own }}.each do |clean|
          tidy = ProbeSimOrigin.new(->(req : String) {
            clean.call(value.call(req)) == clean.call(own) ? {"200 OK", "", long_page(["chair", "desk", "lamp"])} : {"400 Bad Request", "", "no"}
          })
          probe_run_only("sqli_boolean_based", detail, tidy).should be_empty, query
        end
        firewall = ProbeSimOrigin.new(->(req : String) {
          value.call(req).includes?("/*") ? {"403 Forbidden", "", "blocked"} : {"200 OK", "", long_page(["chair", "desk", "lamp"])}
        })
        probe_run_only("sqli_boolean_based", detail, firewall).should be_empty, query
      end
    end
  end

  # A Rails or Django page signs a new token for every render, which is no change of the page.
  it "fires on a page with a per-request token in it" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/users?name=alice")
      random = Random.new(7)
      origin = ProbeSimOrigin.new(->(req : String) {
        {"200 OK", "", %(<meta name="csrf-token" content="#{random.base64(64)}">#{long_page(sql_rows(name_of(req)))})}
      })
      probe_run_only("sqli_boolean_based", detail, origin).map(&.evidence).should eq(["param `name`"])
    end
  end

  # A promotion on one render in three. Chance fits all that is asked now and then, two pairs in a row
  # many times as often.
  it "stays silent on a page that rotates a block by itself" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/users?name=alice&lang=en&tab=a")
      random = Random.new(11)
      found = (1..400).count do
        origin = ProbeSimOrigin.new(->(_req : String) { {"200 OK", "", long_page([random.rand(3) == 0 ? "offer of the week" : "news"])} })
        !probe_run_only("sqli_boolean_based", detail, origin).empty?
      end
      found.should be <= 6
    end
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
        origin.wire.size.should eq(20), label
      end
    end
  end

  it "stays silent on a long page that only echoes the parameter" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/users?name=alice")
      origin = ProbeSimOrigin.new(->(req : String) { {"200 OK", "", long_page(["you searched #{name_of(req)}"])} })
      probe_run_only("sqli_boolean_based", detail, origin).should be_empty
      origin.wire.size.should eq(3)
    end
  end

  # Both baselines and the true legs get one variant, the quotes and the first false leg the other.
  it "drops a candidate the confirming pair does not repeat" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/users?name=alice")
      n = 0
      origin = ProbeSimOrigin.new(->(_req : String) do
        n += 1
        {"200 OK", "", long_page([n.in?(2, 5) ? "offer of the week" : "news"])}
      end)
      probe_run_only("sqli_boolean_based", detail, origin).should be_empty
      origin.wire.size.should eq(13) # the controls, and the first leg that asks again
    end
  end

  # A URL-keyed cache gives both baselines one stored copy of a page that draws one of two offers.
  it "refuses a random block that a cache hides from the baselines, and stops at the controls" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/users?name=alice")
      cache = {} of String => String
      n = 0
      # Renders in order: the baselines' copy, the quotes, a true leg, the four false legs, the controls.
      draws = ["news", "offer of the week", "news", "offer of the week", "news", "news", "news",
               "news", "news", "offer of the week"]
      cdn = ProbeSimOrigin.new(->(req : String) {
        {"200 OK", "", cache.put_if_absent(req.split(' ', 3)[1]) { long_page([draws[n]? || "news"]).tap { n += 1 } }}
      })
      probe_run_only("sqli_boolean_based", detail, cdn).should be_empty
      cdn.wire.size.should eq(12) # 3 baselines, the quotes, a true leg and 4 false ones, 3 controls
    end
  end

  # Two draws of a longer rotation look like two different empty results.
  it "wants one answer from both false legs" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: ONE_PAIR)
      plan = rule.plan(detail).not_nil!
      home, first, second = {"news", "offer of the week", "a word from our founder"}.map { |x| resp(long_page([x])) }
      found = ->(again : Array(Gori::Repeater::Result)) { rule.detections_all(plan, confirmed([home, home, first, home], again: again), detail).size }
      found.call([second, home, first, home]).should eq(0)
      found.call([first, home, second, home]).should eq(0)
      found.call([first, home, first, home]).should eq(1)
    end
  end

  # What the added parameter alone does to an answer is no reason to drop a candidate.
  it "is not put off by a server that refuses or prints the cache buster" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/users?name=alice")
      page = ->(req : String) { long_page(sql_rows(name_of(req))) }
      target = ->(req : String) { req.split(' ', 3)[1] }
      {
        "refuses it" => ->(req : String) {
          target.call(req).includes?("__gori_cache_bust") ? {"400 Bad Request", "", "unknown parameter"} : {"200 OK", "", page.call(req)}
        },
        "fails on it" => ->(req : String) {
          target.call(req).includes?("__gori_cache_bust") ? {"500 Internal Server Error", "", "oops"} : {"200 OK", "", page.call(req)}
        },
        "redirects to the URL without it" => ->(req : String) {
          clean = target.call(req).partition("&__gori_cache_bust")[0]
          clean == target.call(req) ? {"200 OK", "", page.call(req)} : {"301 Moved Permanently", "Location: #{clean}\r\n", ""}
        },
        "filters on it" => ->(req : String) {
          target.call(req).includes?("__gori_cache_bust") ? {"200 OK", "", "<p>Nothing found.</p>"} : {"200 OK", "", page.call(req)}
        },
        "prints the parameters in order" => ->(req : String) {
          sorted = target.call(req).partition('?')[2].split('&').sort!.join("&amp;")
          {"200 OK", "", %(<link rel="canonical" href="/users?#{sorted}">#{page.call(req)})}
        },
        "prints the URL" => ->(req : String) {
          {"200 OK", "", %(<link rel="canonical" href="#{HTML.escape(target.call(req))}">#{page.call(req)})}
        },
        "prints the names" => ->(req : String) {
          names = target.call(req).partition('?')[2].split('&').map(&.partition('=')[0])
          {"200 OK", "", "#{page.call(req)}<pre>#{names.join(", ")}</pre>"}
        },
      }.each do |label, answer|
        probe_run_only("sqli_boolean_based", detail, ProbeSimOrigin.new(answer)).size.should eq(1), label
      end
    end
  end

  # A login or a lookup that answers every outcome with an empty 302.
  it "reads where a redirect leads" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 302 Found\r\nLocation: /home\r\n\r\n", target: "/go?name=alice", status: 302)
      login = ProbeSimOrigin.new(->(req : String) {
        {"302 Found", "Location: #{sql_rows(name_of(req)).empty? ? "/login?error=1" : "/home?t=#{Random.rand(9999)}"}\r\n", ""}
      })
      probe_run_only("sqli_boolean_based", detail, login).size.should eq(1)
      # The value alone moves: the destination is the same page.
      echo = ProbeSimOrigin.new(->(req : String) { {"302 Found", "Location: /login?next=#{URI.encode_www_form(name_of(req))}\r\n", ""} })
      probe_run_only("sqli_boolean_based", detail, echo).should be_empty
    end
  end

  it "reads past the first 64 KiB of a page" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/users?name=alice")
      menu = "<style>#{".c{color:#fff}\n" * 6000}</style>"
      origin = ProbeSimOrigin.new(->(req : String) { {"200 OK", "", menu + long_page(sql_rows(name_of(req)))} })
      probe_run_only("sqli_boolean_based", detail, origin).size.should eq(1)
    end
  end

  it "reads the status on a page that words itself anew every time" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/users?name=alice")
      random = Random.new(5)
      feed = -> { Array.new(40) { "<p>#{%w[lamp chair desk sofa shelf rug vase clock mirror stool].sample(4, random).join(' ')}</p>" }.join }
      origin = ProbeSimOrigin.new(->(req : String) { {sql_rows(name_of(req)).empty? ? "404 Not Found" : "200 OK", "", feed.call} })
      probe_run_only("sqli_boolean_based", detail, origin).map(&.evidence).should eq(["param `name`"])
      same = ProbeSimOrigin.new(->(_req : String) { {"200 OK", "", feed.call} })
      40.times { probe_run_only("sqli_boolean_based", detail, same).should be_empty }
    end
  end

  # `… WHERE name = "$name"`, which the single quotes leave whole.
  it "finds a value between double quotes" do
    with_store do |store|
      run = ->(target : String, matches : String -> Bool) {
        origin = ProbeSimOrigin.new(->(req : String) {
          value = URI::Params.parse(req.split(' ', 3)[1].partition('?')[2])["name"]
          m = value.match(/\A(.*?)" and "(\d)"="(\d)\z/)
          rows = matches.call(m ? m[1] : value) && (m.nil? || m[2] == m[3]) ? ["alice liddell"] : [] of String
          value.count('"').odd? && m.nil? ? {"500 Internal Server Error", "", "oops"} : {"200 OK", "", long_page(rows)}
        })
        {probe_run_only("sqli_boolean_based", probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: target), origin).map(&.evidence),
         origin.wire.any?(&.includes?("%22%20and"))}
      }
      run.call("/users?name=alice", ->(v : String) { v == "alice" }).should eq({["param `name`"], true})
      # MySQL reads the number in front of `7' and '1'='2`.
      run.call("/users?name=7", ->(v : String) { v.to_i(strict: false) == 7 }).should eq({["param `name`"], true})
      # Bound, and nothing that breaks on a quote.
      bound = ProbeSimOrigin.new(->(req : String) { {"200 OK", "", long_page(name_of(req) == "7" ? ["alice liddell"] : [] of String)} })
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/users?name=7")
      probe_run_only("sqli_boolean_based", detail, bound).should be_empty
      bound.wire.any?(&.includes?("%22%20and")).should be_false
    end
  end

  # Every value but the captured one gets another page, so the true legs alone say that it is no query.
  it "asks no false leg of a value that is looked up as it is" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/users?name=alice")
      origin = ProbeSimOrigin.new(->(req : String) { {"200 OK", "", long_page(name_of(req) == "alice" ? ["alice liddell"] : [] of String)} })
      probe_run_only("sqli_boolean_based", detail, origin).should be_empty
      origin.wire.size.should eq(7) # the page twice, the quotes and four true legs
      origin.wire.any?(&.matches?(/1(?:%25)?%2[27]%3D%2[27]2/)).should be_false
    end
  end

  # The controls and the repeats ask in the old order, so a limiter cannot forge the difference there.
  it "does not take a limiter that trips behind the true legs for an answer" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/users?name=alice")
      (3..16).each do |at|
        n = 0
        origin = ProbeSimOrigin.new(->(_req : String) {
          n += 1
          n == 2 ? {"400 Bad Request", "", "no"} : n < at ? {"200 OK", "", BASELINE_BODY} : {"403 Forbidden", "", "blocked"}
        })
        probe_run_only("sqli_boolean_based", detail, origin).should be_empty, at.to_s
      end
    end
  end

  # A limiter that counts what looks like an attack and lets every other one through, whichever leg it is.
  # Nothing but two like legs in a row tells it from an injection.
  it "does not take a limiter that lets every other probe through for an answer" do
    with_store do |store|
      {"/users?name=alice", "/users?id=7", "/users?name=alice&id=7&tab=a"}.each do |target|
        detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: target)
        {0, 1}.each do |odd|
          {true, false}.each do |gateway|
            n = 0
            origin = ProbeSimOrigin.new(->(req : String) {
              probe = URI.decode_www_form(req.lines.first).matches?(/['"]| and /)
              quotes = gateway && req.includes?("%27%22")
              n += 1 if probe && !quotes
              quotes || (probe && n % 2 == odd) ? {"403 Forbidden", "", "blocked"} : {"200 OK", "", BASELINE_BODY}
            })
            probe_run_only("sqli_boolean_based", detail, origin).should be_empty, "#{target} #{odd} #{gateway}"
          end
        end
      end
    end
  end

  # It answers the captured request as well by then, which nothing else would show before the controls.
  it "stops behind the false legs once a limiter has tripped" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/users?name=alice")
      n = 0
      origin = ProbeSimOrigin.new(->(req : String) {
        n += 1
        n > 4 ? {"403 Forbidden", "", "blocked"} : name_of(req).ends_with?(%('")) ? {"400 Bad Request", "", "no"} : {"200 OK", "", BASELINE_BODY}
      })
      probe_run_only("sqli_boolean_based", detail, origin).should be_empty
      origin.wire.size.should eq(9) # the page, the quotes, the page, a true leg, 4 false ones, the page
    end
  end

  # A firewall that knows `'"` and nothing behind it: the first true leg shows that the value is not read.
  it "asks one true leg first where the quotes alone are refused" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/users?name=alice")
      origin = ProbeSimOrigin.new(->(req : String) {
        name_of(req).ends_with?(%('")) ? {"403 Forbidden", "", "blocked"} : {"200 OK", "", BASELINE_BODY}
      })
      probe_run_only("sqli_boolean_based", detail, origin).should be_empty
      origin.wire.size.should eq(8)
      origin.wire.count(&.matches?(/1(?:%25)?%2[27]%3D%2[27]1/)).should eq(1)
    end
  end

  it "stops at the controls when every other request gets another page" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/users?name=alice")
      n = 0
      origin = ProbeSimOrigin.new(->(_req : String) { {"200 OK", "", (n += 1).odd? ? BASELINE_BODY : EMPTY_BODY} })
      probe_run_only("sqli_boolean_based", detail, origin).should be_empty
      origin.wire.size.should eq(13)
    end
  end

  it "finds a LIKE '%…%' search in a search box and in a filter by any other text" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/users?name=alice")
      origin = ProbeSimOrigin.new(->(req : String) { {"200 OK", "", long_page(sql_rows(name_of(req), like: true))} })
      probe_run_only("sqli_boolean_based", detail, origin).size.should eq(1)
      box = ProbeSimOrigin.new(->(req : String) {
        {"200 OK", "", long_page(sql_rows(URI::Params.parse(req.split(' ', 3)[1].partition('?')[2])["q"], like: true))}
      })
      probe_run_only("sqli_boolean_based", probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/users?q=alice"), box).size.should eq(1)
    end
  end

  it "asks a sort direction and a list of numbers in their own way" do
    with_store do |store|
      rows = (1..40).map { |i| "row #{i} of the list" }
      run = ->(target : String, answer : String -> String) {
        detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: target)
        rule.dedup_key(detail).should eq(rule.plan(detail).not_nil!.dedup_key)
        origin = ProbeSimOrigin.new(->(req : String) {
          {"200 OK", "", answer.call(URI::Params.parse(req.split(' ', 3)[1].partition('?')[2])["p"])}
        })
        probe_run_only("sqli_boolean_based", detail, origin).map(&.evidence)
      }
      truth = ->(v : String) { v.match(/(\d)=(\d)/).try { |m| m[1] == m[2] } }
      run.call("/l?p=desc", ->(v : String) {
        comment(v) == "desc" ? long_page(rows) : "Server error"
      }).should eq(["param `p`"])
      run.call("/l?p=3,5,8", ->(v : String) {
        long_page(v == "3,5,8" || (v.starts_with?("3,5,8) and (") && truth.call(v)) ? rows : [] of String)
      }).should eq(["param `p`"])
      # One that knows its two words, and one that prints what it got.
      run.call("/l?p=desc", ->(v : String) { v == "desc" ? long_page(rows) : "no" }).should be_empty
      run.call("/l?p=desc", ->(v : String) { long_page(rows + [v]) }).should be_empty
      run.call("/l?p=3,5,8", ->(v : String) { long_page(rows + [v]) }).should be_empty
    end
  end

  # The address of the page is part of it, so its shape is new under every URL.
  it "fires on an empty result in a page that prints its own address" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/users?name=alice")
      origin = ProbeSimOrigin.new(->(req : String) {
        found = sql_rows(name_of(req))
        {"200 OK", "", "<link rel=canonical data-id=#{req.includes?("cache_bust") ? "a1" : "b2 c3"}>#{found.empty? ? EMPTY_BODY : BASELINE_BODY}"}
      })
      probe_run_only("sqli_boolean_based", detail, origin).size.should eq(1)
    end
  end

  it "leaves an anti-CSRF token alone and probes a cache buster last" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n",
        target: "/users?utm_source=a&csrf_token=t&_=1&v=2&name=alice&id=7&tag=a&shop=b&city=c")
      plan = rule.plan(detail).not_nil!
      plan.params.map(&.name).should eq(["name", "id", "tag", "shop", "city", "utm_source"])
      rule.dedup_key(detail).should eq(plan.dedup_key)
      only = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/users?csrf_token=t")
      rule.plan(only).should be_nil
    end
  end

  # The mark goes by the value as it was sent, so every probe loses it, and on a page of some KB the lost
  # rows move the SimHash no more than that does.
  it "finds an injection in a long page that marks the value it was asked for" do
    with_store do |store|
      page = ->(value : String, rows : Array(String)) {
        long_page(rows).sub("<table>", %(<select>#{%w[lighting decor].map { |c| "<option#{" selected" if c == value}>#{c}</option>" }.join}</select><table>))
      }
      lamps = ["desk lamp, steel", "floor lamp, oak", "table lamp, glass", "wall lamp, brass"]
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?category=lighting")
      run = ->(rows : String -> Array(String)) {
        origin = ProbeSimOrigin.new(->(req : String) {
          value = URI::Params.parse(req.split(' ', 3)[1].partition('?')[2])["category"]
          {"200 OK", "Content-Type: text/html\r\n", page.call(value, rows.call(value))}
        })
        {probe_run_only("sqli_boolean_based", detail, origin).map(&.evidence), origin.wire.size}
      }
      none = [] of String
      found, _ = run.call(->(value : String) {
        m = value.match(/\Alighting(?:' and '(\d)'='(\d))?\z/)
        m && m[1]? == m[2]? ? lamps : none
      })
      found.should eq(["param `category`"])
      # Bound, and a list that falls back to all of its rows.
      run.call(->(value : String) { value == "lighting" ? lamps : none })[0].should be_empty
      run.call(->(value : String) { value == "lighting" ? lamps : lamps + ["red desk"] })[0].should be_empty
    end
  end

  it "does not take the first page of a list, which any value gets that is no number, for a mark" do
    with_store do |store|
      rows = {1 => ["desk lamp", "red lamp", "oak door"], 2 => ["oak desk", "red door", "wall lamp"]}
      origin = ProbeSimOrigin.new(->(req : String) {
        value = URI::Params.parse(req.split(' ', 3)[1].partition('?')[2])["page"].gsub(/--|\/\*|\*\/|'/, "")
        {"200 OK", "Content-Type: text/html\r\n", long_page(value.to_i? ? (rows[value.to_i]? || [] of String) : rows[1] + ["page 1"])}
      })
      probe_run_only("sqli_boolean_based", probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?page=2"), origin).should be_empty
    end
  end

  # What a page with a table or a filter asks for when it is opened.
  it "finds a LIKE in an empty filter, and in the search field of DataTables" do
    with_store do |store|
      {"/s?name=&page=1" => "name", "/s?draw=1&columns%5B0%5D%5Bdata%5D=id&columns%5B0%5D%5Bsearch%5D%5Bvalue%5D=&order%5B0%5D%5Bcolumn%5D=0&start=0&length=10&search%5Bvalue%5D=" => "search[value]"}.each do |target, name|
        origin = ProbeSimOrigin.new(->(req : String) {
          value = URI::Params.parse(req.split(' ', 3)[1].partition('?')[2])[name]
          m = value.match(/\A(?:%' and '(\d)%'='(\d))?\z/)
          {"200 OK", "Content-Type: text/html\r\n", m && m[1]? == m[2]? ? BASELINE_BODY : EMPTY_BODY}
        })
        probe_run_only("sqli_boolean_based", probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: target), origin).map(&.evidence).should eq(["param `#{name}`"]), target
      end
    end
  end
end
