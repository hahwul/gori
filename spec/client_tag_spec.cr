require "./spec_helper"

private def basic(userpass : String) : String
  "Basic #{Base64.strict_encode(userpass)}"
end

describe Gori::ClientTag do
  it "reads the username of a Basic credential and never the password" do
    Gori::ClientTag.from_basic(basic("agent-1:x")).should eq("agent-1")
    Gori::ClientTag.from_basic(basic("sess.42_a:a:b:c")).should eq("sess.42_a")
    Gori::ClientTag.from_basic(basic("only-user")).should eq("only-user")
    Gori::ClientTag.from_basic("  basic   #{Base64.strict_encode("t:p")}  ").should eq("t")
  end

  it "recognises only the Basic scheme" do
    Gori::ClientTag.basic?(basic("a:b")).should be_true
    Gori::ClientTag.basic?("Bearer abc").should be_false
    Gori::ClientTag.basic?("Negotiate YII=").should be_false
    Gori::ClientTag.basic?("Basicx").should be_false
    Gori::ClientTag.from_basic("Bearer abc").should be_nil
  end

  it "stores no tag for a username outside the safe charset or length" do
    Gori::ClientTag.from_basic(basic(":x")).should be_nil
    Gori::ClientTag.from_basic(basic("has space:x")).should be_nil
    Gori::ClientTag.from_basic(basic("ctl\e[31m:x")).should be_nil
    Gori::ClientTag.from_basic(basic("-leading:x")).should be_nil
    Gori::ClientTag.from_basic(basic("한글:x")).should be_nil
    Gori::ClientTag.from_basic(basic("#{"a" * 64}:x")).should eq("a" * 64)
    Gori::ClientTag.from_basic(basic("#{"a" * 65}:x")).should be_nil
  end

  it "survives a credential that does not decode" do
    Gori::ClientTag.from_basic("Basic !!!not-base64").should be_nil
    Gori::ClientTag.from_basic("Basic ").should be_nil
    Gori::ClientTag.from_basic("Basic #{"A" * 2000}").should be_nil
  end
end
