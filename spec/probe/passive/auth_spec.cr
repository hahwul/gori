require "../../spec_helper"
require "../../support/probe_harness"

describe Gori::Probe::Passive::Auth do
  it "detects opaque Bearer tokens over HTTP even behind a duplicate header and redacts evidence" do
    with_store do |store|
      detections = probe_analyze(store, scheme: "http",
        req_headers: "Authorization: bEaReR opaque-secret\r\nAuthorization: Digest example\r\n",
        resp_head: "HTTP/1.1 401 Unauthorized\r\n\r\n", status: 401)
      hit = detections.find(&.code.==("insecure_bearer_auth")).not_nil!
      hit.severity.should eq(Gori::Store::Severity::High)
      hit.evidence.to_s.should_not contain("opaque-secret")
    end
  end

  it "reads a token under the schemes frameworks use, or under none" do
    with_store do |store|
      code = ->(auth : String) do
        probe_codes_of(probe_analyze(store, scheme: "http", req_headers: "Authorization: #{auth}\r\n",
          resp_head: "HTTP/1.1 200 OK\r\n\r\n")).includes?("insecure_bearer_auth")
      end
      ["Token 9944b09199c62bcf", "JWT #{PROBE_JWT}", PROBE_JWT].each { |auth| {auth, code.call(auth)}.should eq({auth, true}) }
      ["Token", "eyJub3Q", "Digest a", "Tokenised x"].each { |auth| {auth, code.call(auth)}.should eq({auth, false}) }
    end
  end

  # `"Bearer " + localStorage.getItem("token")` before anyone signed in, and `curl -u :`.
  it "does not read a header that was built from nothing as a credential" do
    with_store do |store|
      codes = ->(auth : String) do
        probe_codes_of(probe_analyze(store, scheme: "http", req_headers: "Authorization: #{auth}\r\n",
          resp_head: "HTTP/1.1 401 Unauthorized\r\n\r\n", status: 401)).select(&.in?("insecure_bearer_auth", "insecure_basic_auth"))
      end
      ["Bearer undefined", "Bearer null", "bearer NaN", "Token [object Object]", "Basic Og==",
       "Basic #{Base64.strict_encode("undefined:undefined")}"].each { |auth| {auth, codes.call(auth)}.should eq({auth, [] of String}) }
      codes.call("Bearer undefined1x9").should eq(["insecure_bearer_auth"])
      # The key that Supabase hands to every visitor.
      key = ->(role : String) { [%({"alg":"HS256","typ":"JWT"}), %({"iss":"supabase","ref":"abcdefghijklmnopqrst","role":"#{role}"}), "c2ln"].map { |part| part == "c2ln" ? part : Base64.urlsafe_encode(part, padding: false) }.join('.') }
      codes.call("Bearer #{key.call("anon")}").should be_empty
      codes.call("Bearer #{key.call("service_role")}").should eq(["insecure_bearer_auth"])
      codes.call("Basic #{Base64.strict_encode("null:hunter2")}").should eq(["insecure_basic_auth"])
    end
  end

  it "names the scheme it saw" do
    with_store do |store|
      probe_analyze(store, scheme: "http", req_headers: "Authorization: Token 9944b0\r\n", resp_head: "HTTP/1.1 200 OK\r\n\r\n")
        .find!(&.code.==("insecure_bearer_auth")).evidence.should eq("request Authorization: Token (token redacted)")
    end
  end

  it "ignores empty tokens, scheme lookalikes, challenges and TLS-protected submissions" do
    with_store do |store|
      ["Bearer", "Bearer   ", "BearerExtra secret", "Digest secret"].each do |auth|
        probe_codes_of(probe_analyze(store, scheme: "http", req_headers: "Authorization: #{auth}\r\n",
          resp_head: "HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Bearer\r\n\r\n")).should_not contain("insecure_bearer_auth")
      end
      probe_codes_of(probe_analyze(store, req_headers: "Authorization: Bearer secret\r\n",
        resp_head: "HTTP/1.1 200 OK\r\n\r\n")).should_not contain("insecure_bearer_auth")
    end
  end

  it "reads a token or a key in a header of its own" do
    with_store do |store|
      found = ->(header : String) do
        probe_analyze(store, scheme: "http", req_headers: "#{header}\r\n", resp_head: "HTTP/1.1 200 OK\r\n\r\n")
          .select(&.code.==("insecure_bearer_auth")).map { |d| {d.severity, d.evidence} }
      end
      value = "9f8e7d6c5b4a39281706f5e4d3c2b1a0"
      ["X-Auth-Token", "x-access-token", "token", "X-Vault-Token", "PRIVATE-TOKEN"].each do |name|
        found.call("#{name}: #{value}").should eq([{Gori::Store::Severity::High, "request #{name} (value redacted)"}])
      end
      ["X-API-Key", "Ocp-Apim-Subscription-Key"].each do |name|
        found.call("#{name}: #{value}").should eq([{Gori::Store::Severity::Medium, "request #{name} (value redacted)"}])
      end
      # With the scheme it would have in `Authorization`, and in the headers of products that listen on http.
      {"X-Auth-Token: Bearer", "X-Authorization: Bearer", "auth-token:", "X-Consul-Token:", "X-Emby-Token:"}.each do |line|
        found.call("#{line} #{value}").should eq([{Gori::Store::Severity::High, "request #{line.partition(':')[0]} (value redacted)"}]), line
      end
      found.call("X-Redmine-API-Key: #{value}").map(&.[0]).should eq([Gori::Store::Severity::Medium])
      found.call(%(Authorization: MediaBrowser Client="Web", Device="Chrome", Token="#{value}")).map(&.[1])
        .should eq(["request Authorization: MediaBrowser (token redacted)"])
      found.call(%(Authorization: MediaBrowser Client="Web", Device="Chrome")).should be_empty
      found.call("Authorization: ApiKey #{value}").should eq([{Gori::Store::Severity::High, "request Authorization: ApiKey (token redacted)"}])
      found.call("Authorization: #{value}").should eq([{Gori::Store::Severity::High, "request Authorization: a token with no scheme (token redacted)"}])
      # One finding says it, whichever header comes first, and the user's token outranks the key.
      found.call("X-API-Key: #{value}\r\nX-Auth-Token: #{value}").should eq([{Gori::Store::Severity::High, "request X-Auth-Token (value redacted)"}])
      ["X-Auth-Token: undefined", "token: 42", "X-API-Key: pk_live_#{value}", "X-API-Key: AIza#{"a" * 35}",
       "X-Request-Token: #{value}", "token: not a token at all, just words"].each { |header| found.call(header).should be_empty, header }
    end
  end
end
