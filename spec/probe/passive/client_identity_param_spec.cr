require "../../spec_helper"
require "../../support/probe_harness"

private UUID    = "7f1c2b7a-6e5d-4c3b-8a19-f07e6d5c4b3a"
private SESSION = "Cookie: sessionid=8d1f0c2b7a6e5d4c3b2a19f07e6d5c4b\r\n"

private def named(store, headers : String, *, status = 200, host = "acme.test", method = "GET", target = "/api/orders")
  detail = probe_capture_flow(store, "HTTP/1.1 #{status} OK\r\nContent-Type: application/json\r\n\r\n", status: status, host: host,
    content_type: "application/json", body: "{}", method: method, target: target, req_headers: headers)
  probe_check(Gori::Probe::Passive::ClientIdentityParam.new, detail).map(&.evidence)
end

describe Gori::Probe::Passive::ClientIdentityParam do
  it "flags the user or a role in a header, without the id itself" do
    with_store do |store|
      {"X-User-Id: 48213\r\n" => "X-User-Id header", "X-User-Role: customer\r\n" => "X-User-Role header: customer", "userId: 48213\r\n" => "userId header",
       "X-Is-Admin: false\r\n" => "X-Is-Admin header: false", "X-User-Email: ann@acme.test\r\n" => "X-User-Email header", "x-member-no: 77\r\n" => "x-member-no header",
       "X-Auth-User: ann\r\n" => nil, "role: editor\r\n" => "role header: editor"}.each do |headers, evidence|
        named(store, headers).should eq([evidence].compact), headers
      end
    end
  end

  it "flags a role in a plain cookie" do
    with_store do |store|
      named(store, "Cookie: a=1; role=user; is_admin=false\r\n").should eq(["role cookie: user, is_admin cookie: false"])
      named(store, "Cookie: user_role=editor\r\n").should eq(["user_role cookie: editor"])
      {"role=guest", "role=", "myrole=user", "roles_seen=1", "admin_bar=1", "user_type=buyer", "role=%7B%22a%22%3A1%7D8f7e6d5c4b3a"}.each do |cookie|
        named(store, "Cookie: #{cookie}\r\n").should be_empty, cookie
      end
    end
  end

  it "counts an id nobody could guess only beside a login" do
    with_store do |store|
      named(store, "X-User-Id: #{UUID}\r\n").should be_empty
      named(store, "X-User-Id: #{UUID}\r\n#{SESSION}").should eq(["X-User-Id header"])
      named(store, "X-User-Id: #{UUID}\r\nAuthorization: Bearer abcdef\r\n").should eq(["X-User-Id header"])
    end
  end

  it "says nothing about nobody, other ids, a preflight, a refusal or analytics" do
    with_store do |store|
      {"X-User-Id: 0\r\n", "X-User-Id: undefined\r\n", "X-User-Id:\r\n", "X-User-Role: anonymous\r\n", "X-Client-Id: 48213\r\n", "X-Account-Id: 48213\r\n",
       "X-Tenant-Id: 4\r\n", "X-Goog-AuthUser: 0\r\n", "User-Agent: a\r\n", "X-Username-Hash: 7\r\n"}.each do |headers|
        named(store, headers).should be_empty, headers
      end
      named(store, "X-User-Id: 48213\r\n", method: "OPTIONS").should be_empty
      named(store, "X-User-Id: 48213\r\n", status: 401).should be_empty
      named(store, "X-User-Id: 48213\r\n", host: "o1.ingest.sentry.io").should be_empty
      named(store, "X-User-Id: 48213\r\n", target: "/api/analytics").should be_empty
    end
  end

  it "flags the names that Hasura and gateways give, and a right that is 0" do
    with_store do |store|
      {"X-Hasura-Role: user\r\n" => "X-Hasura-Role header: user", "X-Hasura-User-Id: 48213\r\n" => "X-Hasura-User-Id header", "X-Current-User: ann\r\n" => "X-Current-User header",
       "X-Is-Admin: 0\r\n" => "X-Is-Admin header: 0", "Cookie: isAdmin=0\r\n" => "isAdmin cookie: 0", "Cookie: role=\"user\"\r\n" => "role cookie: user"}.each do |headers, evidence|
        named(store, headers).should eq([evidence]), headers
      end
    end
  end

  it "says nothing about a visitor nobody signed in" do
    with_store do |store|
      {"X-User-Id: #{UUID}\r\nx-api-key: da2-abcdefabcdef\r\n", "X-User-Id: 1734512345678\r\n", "X-User-Id: guest-1734\r\n", "X-User-Id: anon_8f3a2b\r\n",
       "X-User-Role: ROLE_ANONYMOUS\r\n", "uid: ann@acme.test\r\naccess-token: a1b2\r\nclient: c3d4\r\n"}.each do |headers|
        named(store, headers).should be_empty, headers
      end
    end
  end

  it "says nothing about consent, a login checked with its token or a logged-out state" do
    with_store do |store|
      {"Cookie: permission=granted\r\n", "Cookie: permissions=necessary,analytics\r\n", "X-User-Role: NOT_LOGGED_IN\r\n", "X-User-Id: false\r\n",
       "X-Auth-Token: 8f7e6d5c4b3a\r\nX-User-Id: aobEdbYhXfu5hkeqG\r\n", "X-User-Id: 00000000-0000-0000-0000-000000000000\r\n#{SESSION}"}.each do |headers|
        named(store, headers).should be_empty, headers
      end
    end
  end

  it "names the header or the cookie alone when its value may be a key" do
    with_store do |store|
      {
        "X-Admin: 9f8a7b6c5d4e3f2a1b0c9d8e\r\n"          => "X-Admin header",
        "X-Permissions: eyJhbGci.eyJyb2xl.c2lnbmVk1\r\n" => "X-Permissions header",
        "X-Admin: s3cr3tKey\r\n"                         => "X-Admin header",
        "Cookie: admin=s3cr3tKey\r\n"                    => "admin cookie",
        "X-User-Role: admin, billing-editor\r\n"         => "X-User-Role header: admin billing-editor",
      }.each { |headers, evidence| named(store, headers).should eq([evidence]), headers }
    end
  end

  it "reads a list of roles, a flag of staff and the number of a user in a cookie" do
    with_store do |store|
      {
        "userType=ADMIN" => "userType cookie: ADMIN", "user_type=2" => "user_type cookie: 2", "is_staff=0" => "is_staff cookie: 0", "isSuperAdmin=0" => "isSuperAdmin cookie: 0",
        "roles=%5B%22ROLE_USER%22%5D" => "roles cookie: ROLE_USER", %(roles=["member","editor"]) => "roles cookie: member editor", "userRole=%22ADMIN%22" => "userRole cookie: ADMIN",
        "user_id=48213" => "user_id cookie", "memberNo=77" => "memberNo cookie",
      }.each { |cookie, evidence| named(store, "Cookie: #{cookie}; a=1\r\n").should eq([evidence]), cookie }
      {"user_type=member", "user_id=0", "uid=48213", "user_id=1735533300123", "is_user=1a2b3c4d5e6f7a8b9c", "roles=%5B%5D"}.each do |cookie|
        named(store, "Cookie: #{cookie}\r\n").should be_empty, cookie
      end
    end
  end
end
