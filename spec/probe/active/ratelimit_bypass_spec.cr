require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/probe_sim_origin"

describe Gori::Probe::Active::RateLimitBypass do
  probe = Gori::Probe::Active::RateLimitBypass.new

  it "only probes originally rate-limited (429) responses with a safe method" do
    with_store do |store|
      ok = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/api", status: 200, content_type: nil)
      probe.plan(ok).should be_nil
      denied = probe_capture_flow(store, "HTTP/1.1 403 Forbidden\r\n\r\n", target: "/api", status: 403, content_type: nil)
      probe.plan(denied).should be_nil
      limited = probe_capture_flow(store, "HTTP/1.1 429 Too Many Requests\r\n\r\n", target: "/api", status: 429, content_type: nil)
      probe.plan(limited).should_not be_nil
      # A POST is never auto-probed unless the caller opts into unsafe methods.
      post = probe_capture_flow(store, "HTTP/1.1 429 Too Many Requests\r\n\r\n", target: "/api", status: 429,
        method: "POST", content_type: nil)
      probe.plan(post).should be_nil
      unsafe = Gori::Probe::Active::Options.new(allow_unsafe: true)
      probe.plan(post, unsafe).should_not be_nil
      probe.dedup_key(post, unsafe).should eq(probe.plan(post, unsafe).try(&.dedup_key))
    end
  end

  it "sends a clean control before the spoofed probes, two in a row after them, and each kind of probe twice in a row" do
    with_store do |store|
      limited = probe_capture_flow(store, "HTTP/1.1 429 Too Many Requests\r\n\r\n", target: "/api", status: 429, content_type: nil)
      plan = probe.plan(limited).not_nil!
      ([plan.request] + plan.followups).map { |r| String.new(r)[/X-Forwarded-For: (\S+)/, 1]? }
        .should eq([nil, "127.0.0.1", "127.0.0.2", nil, nil, "127.0.0.1", "127.0.0.1", "127.0.0.3", "127.0.0.4"])
    end
  end

  # What a limiter does with one request at a time, driven through the real send loop. `claimed` is
  # the X-Forwarded-For value, or nil.
  run = ->(store : Gori::Store, limiter : (String?, Int32) -> Bool) do
    limited = probe_capture_flow(store, "HTTP/1.1 429 Too Many Requests\r\n\r\n", target: "/api", status: 429, content_type: nil)
    sent = 0
    origin = ProbeSimOrigin.new(->(req : String) {
      sent += 1
      limiter.call(req[/X-Forwarded-For: (\S+)/, 1]?, sent) ? {"200 OK", "", "ok"} : {"429 Too Many Requests", "", "slow down"}
    })
    {probe_run_only("ratelimit_bypass", limited, origin), origin.wire.size}
  end

  it "flags a limiter that exempts loopback, and one that buckets by the claimed IP" do
    with_store do |store|
      exempt, sent = run.call(store, ->(claimed : String?, _n : Int32) { claimed == "127.0.0.1" })
      exempt.map { |d| {d.code, d.severity} }.should eq([{"ratelimit_bypass", Gori::Store::Severity::Medium}])
      sent.should eq(6)
      # One request per bucket and window: only a new IP is served again.
      buckets = Set(String?){nil}
      bucketed, sent = run.call(store, ->(claimed : String?, _n : Int32) { buckets.add?(claimed) })
      bucketed.size.should eq(1)
      sent.should eq(7)
      # The scan comes from loopback too, so the bucket of the first claimed IP is the full one.
      buckets = Set(String?){nil, "127.0.0.1"}
      local, sent = run.call(store, ->(claimed : String?, _n : Int32) { buckets.add?(claimed) })
      local.map(&.evidence.not_nil![0, 38]).should eq(["429 → 200 with X-Forwarded-For=127.0.0.2"[0, 38]])
      sent.should eq(7)
    end
  end

  it "does not flag a limiter that ignores the headers" do
    with_store do |store|
      # Still limited: the two claimed IPs settle it.
      run.call(store, ->(_c : String?, _n : Int32) { false }).should eq({[] of Gori::Probe::Detection, 3})
      # The window elapsed since the capture, for good or for one request (nginx `limit_req` with no
      # burst). Sent first, the probe took that request and read as a bypass.
      run.call(store, ->(_c : String?, _n : Int32) { true }).should eq({[] of Gori::Probe::Detection, 1})
      run.call(store, ->(_c : String?, n : Int32) { n == 1 }).should eq({[] of Gori::Probe::Detection, 1})
      # A slot that frees up exactly under the probe is not there for the ones after it.
      run.call(store, ->(_c : String?, n : Int32) { n == 2 }).should eq({[] of Gori::Probe::Detection, 6})
      run.call(store, ->(_c : String?, n : Int32) { n == 3 }).should eq({[] of Gori::Probe::Detection, 6})
      # Nor is one for every second request, or every third, whichever of them comes first.
      {2, 3}.each do |every|
        every.times do |first|
          run.call(store, ->(_c : String?, n : Int32) { n % every == first })[0].should be_empty, "#{every} from #{first}"
        end
      end
    end
  end

  # Behind a login or an OTP check, what an attacker gains is one more wrong guess.
  it "takes the application's own verdict for served, and a proxy's refusal for none" do
    with_store do |store|
      limited = probe_capture_flow(store, "HTTP/1.1 429 Too Many Requests\r\n\r\n", target: "/api", status: 429, content_type: nil)
      json = "Content-Type: application/json\r\n"
      {
        {"401 Unauthorized", json, 1}, {"422 Unprocessable Entity", json, 1}, {"400 Bad Request", json, 1},
        {"400 Bad Request", "Content-Type: text/html\r\n", 0}, {"403 Forbidden", json, 0}, {"503 Service Unavailable", json, 0},
      }.each do |status, headers, found|
        origin = ProbeSimOrigin.new(->(req : String) {
          req.includes?("X-Forwarded-For") ? {status, headers, "no"} : {"429 Too Many Requests", "", "slow down"}
        })
        probe_run_only("ratelimit_bypass", limited, origin).size.should eq(found), "#{status} #{headers}"
      end
      # AGGRESSIVE names another host as well, which may have no such page.
      origin = ProbeSimOrigin.new(->(req : String) {
        req.includes?("X-Forwarded-For") ? {"404 Not Found", json, "no"} : {"429 Too Many Requests", "", "slow down"}
      })
      probe_run_only("ratelimit_bypass", limited, origin).size.should eq(1)
      probe_run_only("ratelimit_bypass", limited, origin, Gori::Probe::Active::Options.new(aggressive: true)).should be_empty
    end
  end
end
