require "../../spec_helper"
require "../../support/probe_harness"

private def referer_detections(store, value : String, *, host : String = "acme.test",
                               scheme : String = "https", target : String = "/asset", extra_headers : String = "")
  detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", scheme: scheme, host: host,
    target: target, req_headers: "rEfErEr: #{value}\r\n#{extra_headers}")
  Gori::Probe::Passive.analyze(detail).select(&.code.==("secret_in_referer"))
end

private def supabase_key(role : String) : String
  Gori::Jwt.encode(%({"typ":"JWT"}), %({"iss":"supabase","ref":"abcd","role":"#{role}"}), "HS256", "k3y-of-no-project")
end

describe Gori::Probe::Passive::RefererCredentials do
  it "reports the receiving origin and a fixed label without copying credentials or paths" do
    with_store do |store|
      detections = referer_detections(store, "https://source.test/REF_FIXTURE?Refresh%5FToken=TOKEN_FIXTURE",
        target: "https://target-in-request-line.test/TOKEN_FIXTURE?echo=TOKEN_FIXTURE",
        extra_headers: "Host: header-host.test\r\n")
      detections.size.should eq(1)
      finding = detections.first
      finding.code.should eq("secret_in_referer")
      finding.host.should eq("acme.test")
      finding.url.should eq("https://acme.test/")
      finding.evidence.should eq("Named credential parameter in Referer")
      finding.flow_id.should_not be_nil
    end
  end

  it "compares the scheme, hostname and effective port, including IPv6 spellings" do
    with_store do |store|
      referer_detections(store, "HTTPS://ACME.TEST:443/?access_token=fixture").should be_empty
      referer_detections(store, "https://%61cme.test/?access_token=fixture").should be_empty
      referer_detections(store, "https://[0:0:0:0:0:0:0:1]:443/?access_token=fixture", host: "::1").should be_empty

      referer_detections(store, "http://acme.test/?access_token=fixture").size.should eq(1)
      referer_detections(store, "https://acme.test:8443/?access_token=fixture").size.should eq(1)
      referer_detections(store, "https://login.acme.test/a,b?access_token=fixture").size.should eq(1)
      referer_detections(store, "https://source.test/?redirect_urls=https://a.test/,https://b.test/&access_token=fixture").size.should eq(1)
    end
  end

  it "recognizes known credential values under arbitrary query names" do
    with_store do |store|
      jwt = referer_detections(store, "https://source.test/?context=%65#{PROBE_JWT[1..]}").first
      jwt.evidence.should eq("JSON Web Token")
      provider_key = referer_detections(store, "https://source.test/?context=#{PROBE_AWS_KEY_ID}").first
      provider_key.evidence.should eq("AWS access key id")
    end
  end

  it "ignores empty credentials, generic query names and parameters inside another value" do
    with_store do |store|
      [
        "https://source.test/",
        "https://source.test/?access_token=&refresh_token=+%20&password",
        "https://source.test/?code=ordinary&state=active&token=cursor",
        "https://source.test/?password=false&access_token=null",
        "https://source.test/?note=ordinary;access_token=fixture",
      ].each { |value| referer_detections(store, value).should be_empty }
    end
  end

  # The link of a password-reset mail stays in the address bar while the page loads its scripts.
  it "reads the token of a mailed link, and skips a value made to be public" do
    with_store do |store|
      found = ->(query : String) { {query, referer_detections(store, "https://source.test/p?#{query}").size} }
      google = "AIza" + "SyD3f7Kq9LmN2pRsTuVwXyZ01234aBcDeFg"
      anon = supabase_key("anon")
      {"reset_password_token=Zk3x9", "confirmation_token=Zk3x9", "x-api-key=Zk3x9", "apikey=#{supabase_key("service_role")}", "t=#{PROBE_JWT}"}
        .each { |q| found.call(q).should eq({q, 1}) }
      {"access_token=pk.eyJ1IjoiYWNtZSJ9.abcde", "api_key=#{google}", "apikey=#{anon}", "api_key=pk_" + "live_51abcdefghijkl", "state=#{PROBE_JWT}"}
        .each { |q| found.call(q).should eq({q, 0}) }
      # The names and the values `secret_in_url` knows.
      {"api_token=Zk3x9", "app_secret=Zk3x9", "user_password=Zk3x9", "senha=Zk3x9"}.each { |q| found.call(q).should eq({q, 1}) }
      {"password=********", "api_token={{token}}", "apikey=3_#{PROBE_KEY_TAIL}Zt4Rm9", "client_id=a&request=#{PROBE_JWT}", "pass=2", "pw=1280",
       "reset_password=1", "secret=santa", "password_hint=cat", "verify_token=expired", "password=reset"}.each { |q| found.call(q).should eq({q, 0}) }
    end
  end

  it "requires one well-formed absolute HTTP Referer with a bounded value" do
    with_store do |store|
      [
        "//source.test/?access_token=fixture",
        "ftp://source.test/?access_token=fixture",
        "https:///missing-host?access_token=fixture",
        "https://bad host/?access_token=fixture",
        "https://bad\\host/?access_token=fixture",
        "https://[invalid]/?access_token=fixture",
        "https://[::1/?access_token=fixture",
        "https://%3A%3A1/?access_token=fixture",
        "https://%5B%3A%3A1%5D/?access_token=fixture",
        "https://source.test:65536/?access_token=fixture",
        "https://source.test:9999999999999999999999/?access_token=fixture",
        "https://source.test/?access_token=fixture#fragment",
        "https://user:pass@source.test/?access_token=fixture",
        "https://source.test/?access_token=fixture,https://other.test/",
        "https://source.test/?access_token=%GG",
        "https://source.test/?access_token=\xff",
        "https://source.test/?access_token=#{"x" * 8192}",
      ].each { |value| referer_detections(store, value).should be_empty }
      referer_detections(store, "https://source.test/?access_token=fixture",
        extra_headers: "Referer: https://other.test/\r\n").should be_empty
    end
  end

  it "reads a Referer with the marks a browser leaves in a query" do
    with_store do |store|
      referer_detections(store, "https://source.test/?f=a|b&g={1}^`&access_token=fixture").size.should eq(1)
    end
  end
end
