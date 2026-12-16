require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/probe_sim_origin"

# Round-3 adversarial review of the transient-status refusal in `sqli_boolean_based`
# (a FALSE leg answered 408/429/502/503/504 declines its pair). The example marked FAILS is
# the finding.

private R3_ROWS = "<html><body><h1>Search results</h1><ul>" \
                  "<li>alpha bravo charlie</li><li>delta echo foxtrot</li>" \
                  "<li>golf hotel india</li><li>juliet kilo lima</li>" \
                  "<li>mike november oscar</li></ul></body></html>"

private def r3_value(req : String, name : String) : String
  URI::Params.parse(req.split(' ', 3)[1].partition('?')[2])[name]? || ""
end

describe "review r3: sqli_boolean_based (transient false leg)" do
  # "A truth value never produces these" does not hold for 502. Behind API Gateway or an ALB, a
  # Lambda that throws is answered `502 Bad Gateway` with `{"message": "Internal server error"}`;
  # behind nginx, a Node worker that dies on an unhandled exception is a 502 as well. So the
  # handler that crashes on an empty result set (`rows[0].name`), which this rule's own comment
  # keeps as a signal when it reads 500, reads 502 on those stacks, every time, on the FALSE leg
  # only. Before the refusal this fired.
  it "FAILS (FN): fires when the false predicate crashes a handler behind a gateway (502)" do
    with_store do |store|
      origin = ProbeSimOrigin.new(->(req : String) {
        if r3_value(req, "name").ends_with?("' AND '1'='2")
          {"502 Bad Gateway", "Content-Type: application/json\r\n", %({"message": "Internal server error"})}
        else
          {"200 OK", "Content-Type: text/html\r\n", R3_ROWS}
        end
      })
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n",
        target: "/users?name=alice", body: R3_ROWS)
      probe_run_only("sqli_boolean_based", detail, origin).map(&.code).should eq(["sqli_boolean_based"])
    end
  end

  # What the refusal is for, and it holds: one refill-paced limiter slot lands on the FALSE leg.
  it "declines when a limiter answers only the false leg (passes)" do
    with_store do |store|
      n = 0
      origin = ProbeSimOrigin.new(->(_req : String) {
        n += 1
        n == 3 ? {"429 Too Many Requests", "Retry-After: 1\r\n", "slow down"} : {"200 OK", "Content-Type: text/html\r\n", R3_ROWS}
      })
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n",
        target: "/users?name=alice", body: R3_ROWS)
      probe_run_only("sqli_boolean_based", detail, origin).should be_empty
      origin.wire.size.should eq(4)
    end
  end
end
