require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/probe_sim_origin"

private alias A = Gori::Probe::Active
private ID = "api_version_bypass"

private USERS = %({"users":[{"id":1,"email":"alice@acme.test"},{"id":2,"email":"bob@acme.test"}]})
private DENY  = {"401 Unauthorized", "Content-Type: application/json\r\n", %({"error":"token required"})}
private GONE  = {"404 Not Found", "Content-Type: application/json\r\n", %({"error":"no route"})}
private OPEN  = {"200 OK", "Content-Type: application/json\r\n", USERS}

private NO_ROUTES = {} of String => Tuple(String, String, String)

private def path_of(req : String) : String
  req.lines.first.split(' ')[1]
end

private def denied_flow(store, target = "/api/v2/admin/users?page=1", status = 401, method = "GET")
  probe_capture_flow(store, "HTTP/1.1 #{status} X\r\nContent-Type: application/json\r\n\r\n", target: target,
    status: status, content_type: "application/json", body: DENY[2], method: method)
end

private def routes(table : Hash(String, {String, String, String}), otherwise = GONE)
  ProbeSimOrigin.new(->(req : String) { table[path_of(req)]? || otherwise })
end

describe A::ApiVersionBypass do
  rule = A::ApiVersionBypass.new

  it "flags an old version that answers what the new one refuses" do
    with_store do |store|
      origin = routes({"/api/v2/admin/users?page=1" => DENY, "/api/v1/admin/users?page=1" => OPEN})
      dets = probe_run_only(ID, denied_flow(store), origin)
      dets.map(&.code).should eq([ID])
      dets.first.severity.should eq(Gori::Store::Severity::Medium)
      dets.first.evidence.should eq("401 → 200 under v1; still 401 as captured")
      origin.wire.size.should eq(7)
    end
  end

  it "tries the version before and the first one" do
    with_store do |store|
      origin = routes({"/api/v4/admin/users" => DENY, "/api/v3/admin/users" => DENY, "/api/v1/admin/users" => OPEN})
      dets = probe_run_only(ID, denied_flow(store, "/api/v4/admin/users"), origin)
      dets.map(&.evidence).should eq(["401 → 200 under v1; still 401 as captured"])
      origin.wire.size.should eq(8)
      # The first of the two that answers is enough.
      both = routes({"/api/v4/admin/users" => DENY, "/api/v3/admin/users" => OPEN, "/api/v1/admin/users" => OPEN})
      probe_run_only(ID, denied_flow(store, "/api/v4/admin/users"), both).map(&.evidence).should eq(["401 → 200 under v3; still 401 as captured"])
      both.wire.map { |req| path_of(req) }.count("/api/v1/admin/users").should eq(0)
    end
  end

  # {what, the origin, requests}
  {
    {"an old version that is refused too", routes(NO_ROUTES, DENY), 1},
    {"an old version that is gone", routes({"/api/v2/admin/users?page=1" => DENY}), 1},
    {"an error in words with a 200", routes({"/api/v2/admin/users?page=1" => DENY}, {"200 OK", "", %({"error":"Unauthorized"})}), 1},
    {"a refusal that is over", routes(NO_ROUTES, OPEN), 2},
    {"a catch-all for every version", routes({"/api/v2/admin/users?page=1" => DENY}, OPEN), 3},
  }.each do |what, origin, sent|
    it "does not flag #{what}" do
      with_store do |store|
        probe_run_only(ID, denied_flow(store), origin).should be_empty
        origin.wire.size.should eq(sent)
      end
    end
  end

  # What an old API answers with a 200 where only the real route exists.
  ["[]", "null", %({"data":[],"total":0,"page":1}), %({"code":401,"message":"로그인이 필요합니다"}), %({"code":40101,"msg":"请先登录"}),
   %({"success":false,"error":"AUTH_REQUIRED"}), %({"message":"API v1 was retired"}), %({"error":{"code":401,"message":"no"}}),
   %({"authenticated":false}), "Please log in to continue", "session expired", "No API key provided",
   "<form action=/login><input type=\"password\" name=p></form>"].each do |body|
    it "does not take #{body[0, 40]} for access" do
      with_store do |store|
        origin = routes({"/api/v2/admin/users?page=1" => DENY, "/api/v1/admin/users?page=1" => {"200 OK", "", body}})
        probe_run_only(ID, denied_flow(store), origin).should be_empty
        origin.wire.size.should eq(1)
      end
    end
  end

  [%({"warning":"v1 is deprecated, please use v2","users":[{"id":1,"email":"alice@acme.test"}]}),
   %({"id":7,"email":"alice@acme.test","_meta":{"deprecated":true}}), %([{"path":"/x","action":"forbidden"}]),
   "id,email\n1,alice@acme.test\n"].each do |body|
    it "takes #{body[0, 40].inspect} for access" do
      with_store do |store|
        origin = routes({"/api/v2/admin/users?page=1" => DENY, "/api/v1/admin/users?page=1" => {"200 OK", "", body}})
        probe_run_only(ID, denied_flow(store), origin).map(&.code).should eq([ID])
      end
    end
  end

  it "does not flag up to four backends that are asked in turn" do
    with_store do |store|
      {"/api/v2/admin/users", "/api/v4/admin/users"}.each do |target|
        flow = denied_flow(store, target)
        (2..4).each do |size|
          (1...(1 << size) - 1).each do |open|
            n = -1
            pool = ProbeSimOrigin.new(->(req : String) {
              served = open.bit((n += 1) % size) == 1
              served ? (path_of(req).matches?(/\/v[1-4]\/admin\/users\z/) ? OPEN : GONE) : DENY
            })
            probe_run_only(ID, flow, pool).should be_empty, "#{target}, #{size} backends, #{open.to_s(2)}"
          end
        end
      end
    end
  end

  it "does not flag one notice for everything below the old version" do
    with_store do |store|
      origin = ProbeSimOrigin.new(->(req : String) {
        path = path_of(req)
        if path.starts_with?("/api/v2/admin/users")
          DENY
        else
          path.starts_with?("/api/v1/") ? {"200 OK", "", "Version 1 has moved, see the docs at docs.acme.test"} : GONE
        end
      })
      probe_run_only(ID, denied_flow(store), origin).should be_empty
      origin.wire.size.should eq(4)
    end
  end

  it "asks about a refused path with a version of 2 or more only" do
    with_store do |store|
      %w[/api/v1/users /v2 /v2/ /users /files/v2x/a /item/2/edit].each do |target|
        rule.dedup_key(denied_flow(store, target)).should be_nil
        rule.plan(denied_flow(store, target)).should be_nil
      end
      rule.dedup_key(denied_flow(store, "/api/v2/users", 404)).should be_nil
      rule.dedup_key(denied_flow(store, "/api/v2/users", method: "DELETE")).should be_nil
      %w[/v3/users/12 /rest/api/3/issue /api/v2.1/users].each do |target|
        flow = denied_flow(store, target)
        rule.dedup_key(flow).should eq(rule.plan(flow).not_nil!.dedup_key)
      end
      String.new(rule.plan(denied_flow(store, "/api/v2.1/users")).not_nil!.request).should start_with("GET /api/v1.0/users ")
      String.new(rule.plan(denied_flow(store, "/rest/api/3/issue")).not_nil!.request).should start_with("GET /rest/api/2/issue ")
      rule.dedup_key(denied_flow(store, "/v2/users/1")).should eq(rule.dedup_key(denied_flow(store, "/v2/users/2")))
    end
  end
end
