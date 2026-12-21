require "../spec_helper"

private def plant(store : Gori::Store, tokens : Array(String), cap = Gori::Store::PROBE_PLANTED_CAP) : Nil
  store.insert_probe_planted(tokens.map { |t| {t, "query", "q"} }, "reflected_param", "acme.test", 7_i64, cap)
end

private def backdate(store : Gori::Store, token : String, age : Time::Span) : Nil
  past = (Time.utc - age - Time::UNIX_EPOCH).total_microseconds.to_i64
  store.@db.exec("UPDATE probe_planted_tokens SET created_at = ? WHERE token = ?", past, token)
end

describe "Store planted-token ledger" do
  it "answers a planted token with the rule, the insertion point and the flow" do
    with_store do |store|
      plant(store, ["gq00000001"])
      row = store.probe_planted("gq00000001").not_nil!
      {row.rule_id, row.location, row.name, row.host, row.flow_id}
        .should eq({"reflected_param", "query", "q", "acme.test", 7_i64})
      store.probe_planted("gq00000002").should be_nil
    end
  end

  it "keeps the first plant when a token is recorded twice" do
    with_store do |store|
      plant(store, ["gq00000001"])
      store.insert_probe_planted([{"gq00000001", "form", "other"}], "ssti", "b.test", nil)
      store.probe_planted("gq00000001").not_nil!.name.should eq("q")
    end
  end

  it "does not match a token past the age bound, and the next insert drops the row" do
    with_store do |store|
      plant(store, ["gq00000001"])
      backdate(store, "gq00000001", Gori::Store::PROBE_PLANTED_MAX_AGE + 1.minute)
      store.probe_planted("gq00000001").should be_nil
      store.probe_planted("gq00000001", max_age: nil).should_not be_nil

      plant(store, ["gq00000002"])
      store.probe_planted("gq00000001", max_age: nil).should be_nil
      store.probe_planted("gq00000002").should_not be_nil
    end
  end

  it "keeps only the newest rows past the count bound" do
    with_store do |store|
      plant(store, ["gq00000001", "gq00000002", "gq00000003"], cap: 3)
      plant(store, ["gq00000004", "gq00000005"], cap: 3)
      %w[gq00000001 gq00000002].each { |t| store.probe_planted(t).should be_nil }
      %w[gq00000003 gq00000004 gq00000005].each { |t| store.probe_planted(t).should_not be_nil }
    end
  end
end
