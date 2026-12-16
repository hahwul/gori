require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/probe_sim_origin"

# Round 3 review of `cors_reflection`. Each example is named for the claim it tests and FAILS
# against the branch under review; see the review report for how sure each expectation is.

private alias A = Gori::Probe::Active
private ID    = "cors_reflection"
private CREDS = "Access-Control-Allow-Credentials: true\r\n"
private HIGH  = Gori::Store::Severity::High

private def header_of(req : String, name : String) : String?
  req.split("\r\n").each do |l|
    n, sep, v = l.partition(':')
    return v.strip if !sep.empty? && n.strip.compare(name, case_insensitive: true) == 0
  end
  nil
end

# An allowed origin is echoed with credentials; any other gets no CORS headers (rack-cors,
# django-cors-headers and Express `cors` with a function all answer a refused origin this way).
private def allowlist(&allowed : String -> Bool) : String -> {String, String, String}
  ->(req : String) {
    o = header_of(req, "Origin") || ""
    allowed.call(o) ? {"200 OK", "Access-Control-Allow-Origin: #{o}\r\nVary: Origin\r\n#{CREDS}", "{}"} : {"200 OK", "Vary: Origin\r\n", "{}"}
  }
end

describe "review r3: cors_reflection" do
  # Express answers a conditional GET through `res.send`: `req.fresh` turns the status into 304
  # and only Content-* is stripped, so the `cors` middleware's ACAO/ACAC/Vary stay on it (from
  # knowledge of Express 4 `response.js`). A browser re-visiting an API page revalidates, so the
  # capture is `If-None-Match` -> 304. The probe replays the validator and gets a 304 on all
  # three legs; an attacker's page has no cached entry for the victim and gets the 200.
  it "FN: fires on a server that reflects any origin when the capture was a conditional GET" do
    with_store do |store|
      captured = "HTTP/1.1 304 Not Modified\r\nVary: Origin\r\nETag: W/\"2-vyGp6PvFo4RvsFtPoIWeCReyIC8\"\r\n\r\n"
      d = probe_capture_flow(store, captured, host: "api.acme.com", target: "/api/me", status: 304, content_type: nil,
        req_headers: "Cookie: sid=abc\r\nIf-None-Match: W/\"2-vyGp6PvFo4RvsFtPoIWeCReyIC8\"\r\n")
      express = ->(req : String) {
        cors = "Access-Control-Allow-Origin: #{header_of(req, "Origin")}\r\nVary: Origin\r\n#{CREDS}"
        header_of(req, "If-None-Match") ? {"304 Not Modified", cors, ""} : {"200 OK", cors, "{\"email\":\"a@b\"}"}
      }
      origin = ProbeSimOrigin.new(express, Gori::Fuzz::Origin.new("https", "api.acme.com", 443))
      probe_run_only(ID, d, origin).map(&.code).should eq(["cors_arbitrary_origin"])
      origin.wire.size.should eq(1)
    end
  end

  # The look-alike is built from the TARGET's host. The usual deployment is an API on one host
  # and its front end on another, and the allowlist names the front end. The capture carries
  # that origin (request `Origin`, echoed in ACAO), so the rule knows which name the weak check
  # is anchored on and still probes a different one.
  it "FN: a prefix allowlist on the front-end origin the capture shows the server trusts" do
    with_store do |store|
      captured = "HTTP/1.1 200 OK\r\nAccess-Control-Allow-Origin: https://app.acme.com\r\nVary: Origin\r\n#{CREDS}\r\n"
      d = probe_capture_flow(store, captured, host: "api.acme.com", target: "/api/me", content_type: "application/json",
        req_headers: "Origin: https://app.acme.com\r\nCookie: sid=abc\r\n")
      origin = ProbeSimOrigin.new(allowlist(&.starts_with?("https://app.acme.com")),
        Gori::Fuzz::Origin.new("https", "api.acme.com", 443))
      probe_run_only(ID, d, origin).map(&.code).should eq(["cors_reflected_origin"])
    end
  end

  it "FN: an undotted suffix allowlist on a front end under another base domain than the API" do
    with_store do |store|
      captured = "HTTP/1.1 200 OK\r\nAccess-Control-Allow-Origin: https://www.acme.com\r\nVary: Origin\r\n#{CREDS}\r\n"
      d = probe_capture_flow(store, captured, host: "api.acmeapis.net", target: "/v1/me", content_type: "application/json",
        req_headers: "Origin: https://www.acme.com\r\nCookie: sid=abc\r\n")
      origin = ProbeSimOrigin.new(allowlist(&.ends_with?("acme.com")),
        Gori::Fuzz::Origin.new("https", "api.acmeapis.net", 443))
      probe_run_only(ID, d, origin).map(&.code).should eq(["cors_reflected_origin"])
    end
  end

  # Legs 2 and 3 report under the passive rule's codes, and an issue is one row per
  # (code, host) with first-wins evidence. The passive rule fires `cors_reflected_origin` on
  # every SPA + API pair whose API echoes the SPA's origin with credentials, correct allowlist
  # or not, so that row is normally there before the probe runs.
  describe "the look-alike confirmation shares the passive rule's (code, host) row" do
    captured = "HTTP/1.1 200 OK\r\nAccess-Control-Allow-Origin: https://app.acme.com\r\nVary: Origin\r\n#{CREDS}\r\n"

    it "reporting: a confirmed look-alike bypass reads differently from the passive echo of the trusted origin" do
      with_store do |store|
        d = probe_capture_flow(store, captured, host: "api.acme.com", target: "/api/me", content_type: "application/json",
          req_headers: "Origin: https://app.acme.com\r\nCookie: sid=abc\r\n")
        passive = Gori::Probe::Passive.analyze(d).select(&.code.==("cors_reflected_origin"))
        passive.size.should eq(1) # the precondition: an exact allowlist already produces this row
        store.upsert_probe_issues(passive)
        before = store.probe_issues.find(&.code.==("cors_reflected_origin")).not_nil!

        origin = ProbeSimOrigin.new(allowlist(&.ends_with?("acme.com")), Gori::Fuzz::Origin.new("https", "api.acme.com", 443))
        active = probe_run_only(ID, d, origin)
        active.map(&.code).should eq(["cors_reflected_origin"])
        store.upsert_probe_issues(active)

        after = store.probe_issues.select { |i| i.host == "api.acme.com" && i.category == "cors" }
        # Somewhere the operator can read that a name an attacker can register was accepted.
        after.any? { |i| i.evidence.to_s.includes?("gori-cors") }.should be_true
        after.map { |i| {i.title, i.evidence} }.should_not eq([{before.title, before.evidence}])
      end
    end

    it "reporting: deleting the passive echo as noise does not drop the later look-alike confirmation" do
      with_store do |store|
        d = probe_capture_flow(store, captured, host: "api.acme.com", target: "/api/me", content_type: "application/json",
          req_headers: "Origin: https://app.acme.com\r\nCookie: sid=abc\r\n")
        store.upsert_probe_issues(Gori::Probe::Passive.analyze(d).select(&.code.==("cors_reflected_origin")))
        store.delete_probe_issue(store.probe_issues.find(&.code.==("cors_reflected_origin")).not_nil!.id)

        origin = ProbeSimOrigin.new(allowlist(&.ends_with?("acme.com")), Gori::Fuzz::Origin.new("https", "api.acme.com", 443))
        active = probe_run_only(ID, d, origin)
        active.size.should eq(1)
        store.upsert_probe_issues(active)
        store.probe_issues.count { |i| i.host == "api.acme.com" && i.category == "cors" }.should eq(1)
      end
    end
  end

  # Question 2. `Access-Control-Allow-Origin: *` is the commonest CORS answer there is (S3,
  # CDNs, public APIs) and cannot carry credentials. Before this branch it cost one request per
  # path; now it costs three, and there is no static-asset gate in front of the rule.
  it "cost: a wildcard answer to the foreign origin ends the run after one request" do
    with_store do |store|
      d = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nAccess-Control-Allow-Origin: *\r\n\r\n", host: "cdn.acme.com",
        target: "/fonts/inter.woff2", content_type: "font/woff2")
      origin = ProbeSimOrigin.new(->(_r : String) { {"200 OK", "Access-Control-Allow-Origin: *\r\n", "x"} },
        Gori::Fuzz::Origin.new("https", "cdn.acme.com", 443))
      probe_run_only(ID, d, origin).should be_empty
      origin.wire.size.should eq(1)
    end
  end

  # Question 1. A 401 that echoes the foreign origin with credentials is the CORS layer
  # answering before the auth layer (every middleware-based stack). It proves the policy and
  # not the read, so High is wrong, and so is silence: the passive rule in this tool reports a
  # credentialed echo on any status, and the probe then spends two more requests learning nothing.
  it "policy: a 401 that echoes the foreign origin with credentials is reported below High, and stops the run" do
    with_store do |store|
      d = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nVary: Origin\r\n\r\n", host: "api.acme.com", target: "/api/me",
        content_type: "application/json", req_headers: "Cookie: sid=expired\r\n")
      expired = ->(req : String) {
        {"401 Unauthorized", "Access-Control-Allow-Origin: #{header_of(req, "Origin")}\r\nVary: Origin\r\n#{CREDS}", "{}"}
      }
      origin = ProbeSimOrigin.new(expired, Gori::Fuzz::Origin.new("https", "api.acme.com", 443))
      dets = probe_run_only(ID, d, origin)
      dets.size.should eq(1)
      (dets.first.severity < HIGH).should be_true
      origin.wire.size.should eq(1)
    end
  end
end
