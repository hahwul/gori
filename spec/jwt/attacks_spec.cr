require "../spec_helper"
require "../support/jose_keys"
require "base64"

private def header_of(token : String) : JSON::Any
  JSON.parse(String.new(Base64.decode(token.split('.')[0])))
end

private def confusion_rows(token : String, key : String)
  Gori::Jwt.attacks(token, key).select { |a| a.category == "alg-confusion" }
end

describe "Jwt.attacks" do
  it "finds the secret of a token whose signature segment is padded" do
    token = Gori::Jwt.encode("{}", %({"sub":"1"}), "HS256", "secret")
    head, _, sig = token.rpartition('.')
    padded = "#{head}.#{Base64.urlsafe_encode(Base64.decode(sig), padding: true)}"
    padded.should end_with("=")
    Gori::Jwt.verify(padded, "secret").verified.should be_true
    Gori::Jwt.attacks(padded).select(&.verified).map(&.name).should eq(["HS256 secret=secret"])
  end

  it "signs the /dev/null kid under the token's own HS alg" do
    token = Gori::Jwt.encode("{}", %({"sub":"1"}), "HS512", "k")
    row = Gori::Jwt.attacks(token).find! { |a| a.name == "kid=/dev/null" }
    header_of(row.token)["alg"].as_s.should eq("HS512")
    Gori::Jwt.verify(row.token, "").verified.should be_true
  end

  it "generates nothing for a token with more than three segments" do
    token = Gori::Jwt.encode("{}", %({"sub":"1"}), "HS256", "k")
    Gori::Jwt.attacks("#{token}.SMUGGLED").should be_empty
  end

  it "never offers the input token back as a payload" do
    two_part = Gori::Jwt.encode("{}", %({"sub":"1"}), "HS256", "k").rpartition('.')[0]
    Gori::Jwt.attacks(two_part).map(&.token).should_not contain(two_part)
    unsigned = Gori::Jwt.encode("{}", %({"sub":"1"}), "none", "")
    Gori::Jwt.attacks(unsigned).map(&.token).should_not contain(unsigned)
  end

  it "keeps the verified weak-secret row even when it equals the input" do
    token = Gori::Jwt.encode("{}", %({"sub":"1"}), "HS256", "secret")
    Gori::Jwt.attacks(token).find!(&.verified).token.should eq(token)
  end

  it "spells the empty secret as a shell argument in the found-secret note" do
    token = Gori::Jwt.encode("{}", %({"sub":"1"}), "HS256", "")
    Gori::Jwt.attacks(token).find!(&.verified).note.should contain("--secret ''")
  end

  describe "algorithm confusion" do
    it "never keys the HMAC with a private key's text" do
      rs = Gori::Jwt.encode("{}", %({"sub":"a"}), "RS256", JoseKeys::RSA)
      rows = confusion_rows(rs, JoseKeys::RSA)
      rows.map(&.name).should eq(["HS256 = public key (canonical SPKI PEM)", "HS256 = public key (no trailing newline)"])
      rows.each { |row| Gori::Jwt.verify(row.token, JoseKeys::RSA).verified.should be_false }
    end

    it "reads a public key whose comment line mentions a private key" do
      rs = Gori::Jwt.encode("{}", %({"sub":"a"}), "RS256", JoseKeys::RSA)
      rows = confusion_rows(rs, "# not the PRIVATE KEY\n#{JoseKeys::RSA_PUB}")
      rows.map(&.name).should contain("HS256 = public key (as supplied)")
    end

    it "covers an EdDSA token" do
      ed = Gori::Jwt.encode("{}", %({"sub":"a"}), "EdDSA", JoseKeys::ED25519)
      row = confusion_rows(ed, JoseKeys::ED25519_PUB).first
      Gori::Jwt.verify(row.token, Gori::Jwt::Asym.public_spki_pem(JoseKeys::ED25519_PUB)).verified.should be_true
    end
  end
end

describe "Jwt.crack" do
  it "agrees with the attacks pane on a token whose alg is spelled in lowercase" do
    input = "#{Gori::Jwt.b64url(%({"alg":"hs256"}))}.#{Gori::Jwt.b64url(%({"sub":"1"}))}"
    token = "#{input}.#{Gori::Jwt.sign(input, "HS256", "secret")}"
    Gori::Jwt.attacks(token).count(&.verified).should eq(1)
    Gori::Jwt.crack(token, ["nope", "secret"]).secret.should eq("secret")
  end
end

describe "Jwt.attacks on a token that was cut" do
  it "makes no payload out of a segment no server could read" do
    head, payload, _ = Gori::Jwt.encode("{}", %({"sub":"1"}), "HS256", "k").split('.')
    Gori::Jwt.attacks("#{head}.#{payload}.sig").should_not be_empty
    Gori::Jwt.attacks("#{head}.#{payload[0, 3]}…#{payload[-3..]}").should be_empty
  end
end
