require "../../spec_helper"
require "../../support/probe_harness"

# An unsigned Supabase-shaped key: the rule reads its `role` claim only.
private def supabase_key(role : String) : String
  parts = [%({"alg":"HS256","typ":"JWT"}), %({"iss":"supabase","ref":"abcdefghijklmnopqrst","role":"#{role}","iat":1700000000,"exp":2000000000})]
  "#{parts.map { |p| Base64.urlsafe_encode(p, padding: false) }.join('.')}.#{PROBE_KEY_TAIL}"
end

private def reads(store, host : String, target : String, body : String, *, req_headers = "", status = 200, method = "GET")
  detail = probe_capture_flow(store, "HTTP/1.1 #{status} OK\r\nContent-Type: application/json\r\n\r\n", status: status, host: host,
    target: target, content_type: "application/json", body: body, req_headers: req_headers, method: method)
  probe_check(Gori::Probe::Passive::BaasAnonymousRead.new, detail).map { |d| {d.severity, d.evidence} }
end

describe Gori::Probe::Passive::BaasAnonymousRead do
  it "flags a Realtime Database that answers without a token, by what it holds" do
    with_store do |store|
      reads(store, "acme-prod.firebaseio.com", "/users.json", %({"u1":{"email":"a@acme.test","password_hash":"x1"}}))
        .should eq([{Gori::Store::Severity::High, "Firebase Realtime Database /users (password_hash email)"}])
      reads(store, "acme.europe-west1.firebasedatabase.app", "/members.json?limitToFirst=5", %({"u1":{"userPhone":"+155"}}))
        .should eq([{Gori::Store::Severity::Medium, "Firebase Realtime Database /members (phone)"}])
      reads(store, "acme-prod.firebaseio.com", "/v0/item/1.json", %({"by":"pg","id":1}))
        .should eq([{Gori::Store::Severity::Low, "Firebase Realtime Database /v0/item/1"}])
      reads(store, "acme-prod.firebaseio.com", "/.json", %({"config":{"theme":"dark"}}))
        .should eq([{Gori::Store::Severity::Medium, "Firebase Realtime Database /"}])
    end
  end

  it "leaves a Realtime Database read with a token, an empty one and a refusal" do
    with_store do |store|
      host = "acme-prod.firebaseio.com"
      row = %({"u1":{"email":"a@acme.test"}})
      reads(store, host, "/users.json?auth=#{PROBE_JWT}", row).should be_empty
      reads(store, host, "/users.json?access_token=ya29.x", row).should be_empty
      reads(store, host, "/users.json", row, req_headers: "Authorization: Bearer x\r\n").should be_empty
      reads(store, host, "/users.json", "null").should be_empty
      reads(store, host, "/users.json", %({"error":"Permission denied"}), status: 401).should be_empty
      reads(store, "firebaseio.com.evil.test", "/users.json", row).should be_empty
    end
  end

  it "flags Firestore documents read with no Authorization" do
    with_store do |store|
      doc = %({"documents":[{"name":"projects/acme/databases/(default)/documents/users/abc","fields":{"email":{"stringValue":"a@acme.test"}},"createTime":"2026-01-01T00:00:00Z"}]})
      target = "/v1/projects/acme/databases/(default)/documents/users?key=AIzaSyA"
      reads(store, "firestore.googleapis.com", target, doc)
        .should eq([{Gori::Store::Severity::Medium, "Firestore collection users (email)"}])
      reads(store, "firestore.googleapis.com", target, doc, req_headers: "Authorization: Bearer x\r\n").should be_empty
      reads(store, "firestore.googleapis.com", target, "{}").should be_empty
    end
  end

  it "flags Supabase rows read with the project's public key" do
    with_store do |store|
      anon = supabase_key("anon")
      sent = "apikey: #{anon}\r\nAuthorization: Bearer #{anon}\r\n"
      rows = %([{"id":1,"email":"a@acme.test"}])
      host = "abcdefghijklmnopqrst.supabase.co"
      reads(store, host, "/rest/v1/profiles?select=*", rows, req_headers: sent)
        .should eq([{Gori::Store::Severity::Medium, "Supabase table profiles (email)"}])
      reads(store, "db.acme.test", "/rest/v1/profiles?select=*", rows, req_headers: "apikey: sb_publishable_abc\r\n").size.should eq(1)
    end
  end

  it "leaves Supabase rows of a signed-in user, an empty table, a function and an unrelated API" do
    with_store do |store|
      host = "abcdefghijklmnopqrst.supabase.co"
      anon = "apikey: #{supabase_key("anon")}\r\n"
      rows = %([{"id":1,"email":"a@acme.test"}])
      reads(store, host, "/rest/v1/profiles", rows, req_headers: "#{anon}Authorization: Bearer #{supabase_key("authenticated")}\r\n").should be_empty
      reads(store, host, "/rest/v1/profiles", "[]", req_headers: anon).should be_empty
      reads(store, host, "/rest/v1/rpc/search", rows, req_headers: anon).should be_empty
      reads(store, "api.acme.test", "/rest/v1/profiles", rows).should be_empty
      reads(store, "api.acme.test", "/rest/v1/profiles", rows, req_headers: "apikey: 5ecret\r\n").should be_empty
    end
  end

  it "does not take a contract address or an empty column for contact details" do
    with_store do |store|
      reads(store, "acme-prod.firebaseio.com", "/tokens.json", %({"a":{"address":"0xabc","email":"","phone":null}}))
        .should eq([{Gori::Store::Severity::Low, "Firebase Realtime Database /tokens"}])
    end
  end

  it "does not take a label for a value" do
    with_store do |store|
      reads(store, "acme-prod.firebaseio.com", "/i18n/en.json", %({"password":"Password","email":"Email address"}))
        .should eq([{Gori::Store::Severity::Low, "Firebase Realtime Database /i18n/en"}])
    end
  end

  it "leaves a document somebody just wrote" do
    with_store do |store|
      doc = %({"name":"projects/acme/databases/(default)/documents/contact/abc","fields":{"email":{"stringValue":"a@acme.test"}},"createTime":"x"})
      base = "/v1/projects/acme/databases/(default)/documents"
      reads(store, "firestore.googleapis.com", "#{base}/contact", doc, method: "POST").should be_empty
      reads(store, "firestore.googleapis.com", "#{base}:runQuery", "[{\"document\":#{doc}}]", method: "POST").size.should eq(1)
    end
  end

  it "does not take a flag or a count for a password or a phone number" do
    with_store do |store|
      [%({"u1":{"name":"x","has_password":1}}), %({"desktop":120,"mobile":85})].each do |body|
        reads(store, "acme-prod.firebaseio.com", "/stats.json", body)
          .should eq([{Gori::Store::Severity::Low, "Firebase Realtime Database /stats"}]), body
      end
      reads(store, "acme-prod.firebaseio.com", "/u.json", %({"phone":15550100}))[0][0].should eq(Gori::Store::Severity::Medium)
    end
  end
end
