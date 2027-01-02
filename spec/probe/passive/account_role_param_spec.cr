require "../../spec_helper"
require "../../support/probe_harness"

private JSON_TYPE = "Content-Type: application/json\r\n"
private BEARER    = "Authorization: Bearer 9f8a7c6d5e4b3a291807f6e5d4c3b2a1\r\n"
private SESSION   = "Cookie: sid=9f8a7c6d5e4b3a291807f6e5d4c3b2a1\r\n"

private def roles(store, target : String, body : String, *, method = "POST", from = "/signup", headers = "", type = JSON_TYPE, status = 200, host = "acme.test")
  detail = probe_capture_flow(store, "HTTP/1.1 #{status} OK\r\nContent-Type: application/json\r\n\r\n", status: status, host: host,
    content_type: "application/json", body: %({"ok":true}), target: target, method: method, req_body: body,
    req_headers: "#{type}Origin: https://acme.test\r\nReferer: https://acme.test#{from}\r\n#{headers}")
  probe_check(Gori::Probe::Passive::AccountRoleParam.new, detail)
end

private def account(more : String) : String
  %({"email":"b@mail.test","password":"hunter2hunter2",#{more}})
end

describe Gori::Probe::Passive::AccountRoleParam do
  it "flags a role, a flag or a permission in a sign-up" do
    with_store do |store|
      { %("role":"user") => "role=user (JSON)", %("isAdmin":false) => "isAdmin=false (JSON)", %("roleId":2) => "roleId=2 (JSON)",
       %("user_type":"USER") => "user_type=USER (JSON)", %("roles":["ROLE_USER"]) => "roles=ROLE_USER (JSON)", %("role":"admin") => "role=admin (JSON)",
       %("permissions":["orders:read"]) => "permissions=orders:read (JSON)" }.each do |more, evidence|
        found = roles(store, "/api/auth/register", account(more))
        found.map(&.evidence).should eq([evidence]), more
        found[0].title.should eq("Client sends its own role at sign-up")
      end
      {"superAdmin", "siteAdmin", "superuser", "is_staff"}.each { |name| roles(store, "/api/auth/register", account(%("#{name}":false))).size.should eq(1), name }
      roles(store, "/api/auth/register", account(%("userLevel":1))).size.should eq(1)
      {"/register", "/api/v1/signUp", "/users/create-account", "/api/users", "/auth/v1/signup"}.each do |path|
        roles(store, path, account(%("role":"user"))).size.should eq(1), path
      end
      roles(store, "/register", "user%5Bemail%5D=b%40mail.test&user%5Bpassword%5D=hunter22&user%5Brole_id%5D=2", type: "Content-Type: application/x-www-form-urlencoded\r\n")
        .map(&.evidence).should eq(["role_id=2 (form)"])
      roles(store, "/graphql", %({"operationName":"SignUp","query":"mutation SignUp($input: X!) { signUp(input: $input) { id } }","variables":{"input":#{account(%("role":"USER"))}}}))
        .map(&.evidence).should eq(["role=USER (JSON)"])
    end
  end

  it "flags them in a change of one's own profile" do
    with_store do |store|
      {"/api/me", "/api/2/me", "/api/v1/users/me", "/api/user/profile", "/profile/update", "/api/updateProfile"}.each do |path|
        found = roles(store, path, %({"name":"Bob","role":"customer","isAdmin":false}), method: "PUT", from: "/dashboard/profile", headers: BEARER)
        found.map(&.evidence).should eq(["role=customer (JSON), isAdmin=false (JSON)"]), path
        found[0].title.should eq("Client sends its own role with its profile")
      end
    end
  end

  it "knows the user's own record by the id in the token" do
    with_store do |store|
      token = [%({"alg":"HS256"}), %({"sub":"48213","exp":4102444800}), "s" * 32].map { |part| Base64.urlsafe_encode(part, padding: false) }.join('.')
      {"/api/users/48213" => 1, "/api/users/48214" => 0}.each do |path, count|
        roles(store, path, %({"name":"Bob","role":"customer"}), method: "PUT", from: "/account", headers: "Authorization: Bearer #{token}\r\n").size.should eq(count), path
        roles(store, path, %({"name":"Bob","role":"customer"}), method: "PUT", from: "/admin/users", headers: "Authorization: Bearer #{token}\r\n").should be_empty, path
      end
    end
  end

  it "says nothing of a job, a part the visitor picks or a survey" do
    with_store do |store|
      { %("role":"Marketing"), %("role":"seller"), %("userType":"teacher"), %("accountType":"business"), %("userType":"guest"), %("companySize":"11-50","roleId":3),
       %("jobTitle":"x","role":"user"), %("role":"customer","shopname":""), %("userType":1), %("members":[{"email":"c@mail.test","role":"member"}]), %("permissions":{"marketing":true}),
       %("messages":[{"role":"user","content":"hi"}]), %("role":"System Administrator"), %("role":"Administrator"), %("userType":"Customer"), %("businessType":"agency","roleId":"3"), %("staff":"no"),
       %("meetingNumber":"123","role":0) }.each do |more|
        roles(store, "/api/auth/register", account(more)).should be_empty, more
      end
      {"Frontend developer", "Manager", "Owner"}.each do |job|
        roles(store, "/api/me", {"role" => job}.to_json, method: "PUT", headers: BEARER).should be_empty, job
      end
    end
  end

  it "says nothing of one who manages others" do
    with_store do |store|
      body = account(%("role":"user"))
      roles(store, "/api/users", body, from: "/admin/users/new", headers: BEARER).should be_empty
      roles(store, "/api/auth/register", body, from: "/settings/team", headers: SESSION).should be_empty
      roles(store, "/api/users", body, headers: SESSION).should be_empty
      roles(store, "/api/auth/register", body, headers: BEARER).should be_empty
      roles(store, "/admin/register", body).should be_empty
      roles(store, "/api/users/7", body, method: "PATCH", headers: SESSION).should be_empty
      roles(store, "/api/teams/5/invite", body, headers: SESSION).should be_empty
      {"/api/users/97/profile", "/api/users/usr_2NkQ8xT4vB/profile", "/api/members/cat.smith/profile", "/api/profile"}.each do |path|
        roles(store, path, %({"id":97,"role":"user"}), method: "PUT", from: "/users/97", headers: BEARER).should be_empty, path
      end
    end
  end

  it "says nothing of other requests and of a refusal" do
    with_store do |store|
      body = account(%("role":"user"))
      {"/api/login", "/api/events/5/register", "/api/devices/register", "/api/newsletter/signup", "/api/rooms/join", "/oauth/register", "/api/chat"}.each { |path| roles(store, path, body).should be_empty, path }
      roles(store, "/api/auth/register", %({"role":"user"})).should be_empty
      roles(store, "/api/auth/register", body, status: 422).should be_empty
      roles(store, "/api/auth/register?role=user", account(%("name":"x"))).should be_empty
      roles(store, "/api/auth/register", body, headers: "User-Agent: python-requests/2.32\r\n").should be_empty
    end
  end

  it "knows a console by its short name, and somebody signed in by a JWT in a cookie" do
    with_store do |store|
      sign_up = account(%("role":"user"))
      {"adm.acme.test", "bo.acme.test", "admin2.acme.test", "mng-api.acme.test"}.each { |host| roles(store, "/api/auth/register", sign_up, host: host).should be_empty, host }
      {"/mng/member/join", "/adm/member/register", "/bo/user/register", "/system/user/register", "/kanri/user/register"}.each { |path| roles(store, path, sign_up).should be_empty, path }
      {"tienda.com.bo", "nadm.acme.test"}.each { |host| roles(store, "/api/auth/register", sign_up, host: host).size.should eq(1), host }
      {"token=#{PROBE_JWT}" => 0, "theme=dark; access=#{PROBE_JWT}" => 0, "XSRF-TOKEN=#{PROBE_JWT}" => 1, "guest=#{PROBE_JWT}" => 1}.each do |cookie, count|
        roles(store, "/api/auth/register", sign_up, headers: "Cookie: #{cookie}\r\n").size.should eq(count), cookie
      end
      {"/api/auth/register/check-email", "/api/users/register/send", "/api/register/exists"}.each { |path| roles(store, path, sign_up).should be_empty, path }
    end
  end

  it "reads the sign-ups of Strapi, of a GraphQL input and of a server action" do
    with_store do |store|
      sign_up = account(%("role":"user"))
      roles(store, "/api/auth/local/register", sign_up).size.should eq(1)
      roles(store, "/api/auth/register", %({"registerInput":#{sign_up}})).size.should eq(1)
      roles(store, "/api/auth/register", %({"invitee":#{sign_up}})).should be_empty
      roles(store, "/signup", "[#{sign_up}]", headers: "Next-Action: 7f3a9c\r\n").map(&.evidence).should eq(["role=user (JSON)"])
      roles(store, "/signup", "[#{sign_up}]").should be_empty
      roles(store, "/sys/user/register", sign_up).size.should eq(1)
      roles(store, "/sys/member/join", sign_up).should be_empty
      # JSON in base64 opens like a JWT does.
      sealed = Base64.urlsafe_encode(%({"iv":"abcdef","value":"0123456789"}), padding: false)
      {"XSRF-TOKEN=#{sealed}; laravel_session=#{sealed}" => 1, "_hjSessionUser_1=#{sealed}" => 1, "pkce.code_verifier=#{PROBE_JWT}" => 1, "token=#{PROBE_JWT}" => 0, "session-token=#{sealed}..#{sealed}.x.y" => 0}.each do |cookie, count|
        roles(store, "/signup", sign_up, headers: "Cookie: #{cookie}\r\n").size.should eq(count), cookie
      end
    end
  end

  it "reads Spring's own word for a role in the field of an authority" do
    with_store do |store|
      {"authorCode", "authCd", "authority_id"}.each do |name|
        roles(store, "/api/auth/register", account(%("#{name}":"ROLE_USER"))).map(&.evidence).should eq(["#{name}=ROLE_USER (JSON)"]), name
      end
      [%("authCd":"KAKAO"), %("nickname":"ROLE_ADMIN"), %("memo":"ROLE_MODEL"), %("author":"ROLE_USER")]
        .each { |more| roles(store, "/api/auth/register", account(more)).should be_empty, more }
    end
  end
end
