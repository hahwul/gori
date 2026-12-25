require "../../spec_helper"
require "../../support/probe_harness"

private alias Severity = Gori::Store::Severity

# The severity `secret_in_url` gives this request, or nil when it reports nothing.
private def rate(store, target : String, host = "shop.test") : Severity?
  probe_check(Gori::Probe::Passive::SecretInUrl.new,
    probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: target, host: host)).first?.try(&.severity)
end

describe Gori::Probe::Passive::SecretInUrl do
  it "passes over a parameter that only shares its name with a credential" do
    with_store do |store|
      {
        "/checkout/success?token=5O190127TN364715T&PayerID=7E7MGXCWTTKK2", # PayPal's order
        "/paypal/cancel?token=EC-5O190127TN364715T",
        "/admin/users?_token=8kQ2mZxVb1Lr0PqWs7Yt&search=kim", # a Laravel form sent by GET
        "/order/success?session_id=cs_test_b1kZ4rXq0m2",       # Stripe Checkout
        "/products/shirt?_pos=2&_sid=c1f4d0a83&_ss=r",         # Shopify search
        "/agenda?session=morning",
      }.each { |target| {target, rate(store, target)}.should eq({target, nil}) }
      rate(store, "/checkoutnow?token=5O190127TN364715T", "www.paypal.com").should be_nil
      rate(store, "/agenda?session=42").should eq(Severity::Info)
    end
  end

  it "keeps the credentials next to them" do
    with_store do |store|
      {
        "/cb?token=9f8e7d6c5b4a3928&PayerID=x", "/cb?token=5O190127TN364715T", "/x?token=s3cr3t",
        "/x?_token=#{PROBE_JWT}", "/x?token=8kQ2mZxVb1Lr0PqWs7Yt",
      }.each { |target| {target, rate(store, target)}.should eq({target, Severity::High}) }
      {
        "/x?sid=3f2a9c8b7d6e5f4a", "/x?session_id=3f2a9c8b7d6e5f4a", "/x?sid=1766400000", "/x?sid=aBcD12",
        "/x?_pos=2&_sid=c1f4d0a83",
      }.each { |target| {target, rate(store, target)}.should eq({target, Severity::Medium}) }
    end
  end

  it "knows the names vendors give their secrets, and a password in other languages" do
    with_store do |store|
      {
        "/wp-json/wc/v3/orders?consumer_key=ck_1a2b&consumer_secret=cs_9f8e7d6c", "/x?app_secret=9f8e7d6c5b4a",
        "/login?usuario=kim&senha=hunter2", "/login?contrase%C3%B1a=hunter2", "/login?mot_de_passe=hunter2",
        "/login?passwort=hunter2", "/login?kennwort=hunter2",
      }.each { |target| {target, rate(store, target)}.should eq({target, Severity::High}) }
      rate(store, "/maps?subscription-key=9f8e7d6c5b4a39281706f5e4d3c2b1a0").should eq(Severity::Medium)
      # Stripe's return URL carries one by design.
      rate(store, "/done?payment_intent_client_secret=pi_1_secret_2").should be_nil
    end
  end
end
