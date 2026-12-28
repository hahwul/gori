require "../spec_helper"
require "../support/jose_jwks"

private alias Jwt = Gori::Jwt

private def token(alg : String) : String
  Jwt.encode(%({"typ":"JWT"}), %({"sub":"7"}), alg, JoseJwks::PRIVATE[alg])
end

describe Gori::Jwt::Jwk do
  JoseJwks::MEMBERS.each do |alg, members|
    it "writes the #{alg} key as the PEM OpenSSL writes for it" do
      pem = Jwt::Jwk.public_pem(JSON.parse("{#{members}}")).not_nil!
      pem.should eq(Jwt::Asym.public_spki_pem(JoseJwks::PEMS[alg]))
    end
  end

  it "picks the key that verifies the token, whatever the order and the kid" do
    set = JoseJwks.set("ES384", "EdDSA", "ES256", "RS256", "ES512")
    JoseJwks::MEMBERS.each_key do |alg|
      Jwt::Jwk.signer(set, token(alg)).should eq(Jwt::Asym.public_spki_pem(JoseJwks::PEMS[alg]))
    end
  end

  it "has no key for a token another issuer signed, an HMAC token or an unsigned one" do
    Jwt::Jwk.signer(JoseJwks.set("ES256"), token("RS256")).should be_nil
    Jwt::Jwk.signer(JoseJwks.set("RS256"), Jwt.encode("{}", "{}", "HS256", "secret")).should be_nil
    Jwt::Jwk.signer(JoseJwks.set("RS256"), "eyJhbGciOiJub25lIn0.e30.").should be_nil
    tampered = token("RS256").sub(".eyJ", ".eyK")
    Jwt::Jwk.signer(JoseJwks.set("RS256"), tampered).should be_nil
  end

  it "reads a set that is malformed as none" do
    good = token("RS256")
    [
      "", "<html></html>", "[]", "{}", %({"keys":{}}), %({"keys":[1,null,"x",{}]}), "[" * 5000,
      %({"keys":[{"kty":"RSA","n":"","e":""}]}), %({"keys":[{"kty":"RSA","n":"%%%","e":"AQAB"}]}),
      %({"keys":[{"kty":"RSA","n":"AAAA","e":"AA"}]}), %({"keys":[{"kty":"EC","crv":"P-256","x":"AQ","y":"AQ"}]}),
      %({"keys":[{"kty":"EC","crv":"P-192","x":"AQ","y":"AQ"}]}), %({"keys":[{"kty":"oct","k":"AQ"}]}),
      %({"keys":[{"kty":"RSA","n":"#{"_" * 60_000}","e":"AQAB"}]}),
    ].each { |set| Jwt::Jwk.signer(set, good).should be_nil }
  end

  it "reads a coordinate and a modulus with leading zeros" do
    pad = ->(alg : String, name : String) do
      JoseJwks::MEMBERS[alg].sub(/"#{name}":"([^"]+)"/) { %("#{name}":"#{Base64.urlsafe_encode(Bytes[0] + Base64.decode($1), padding: false)}") }
    end
    {"ES256" => "x", "ES512" => "y", "RS256" => "n"}.each do |alg, name|
      Jwt::Jwk.public_pem(JSON.parse("{#{pad.call(alg, name)}}")).should eq(Jwt::Asym.public_spki_pem(JoseJwks::PEMS[alg]))
    end
  end

  it "tries the key the token names first, behind any number of others" do
    others = Array.new(40) { |i| %({#{JoseJwks::MEMBERS["ES256"]},"kid":"#{i}"}) }
    signer = %({#{JoseJwks::MEMBERS["RS256"]},"kid":"now"})
    set = %({"keys":[#{others.join(',')},#{signer}]})
    Jwt::Jwk.signer(set, token("RS256")).should be_nil
    named = Jwt.encode(%({"typ":"JWT","kid":"now"}), "{}", "RS256", JoseKeys::RSA)
    Jwt::Jwk.signer(set, named).should_not be_nil
  end

  it "refuses an RSA key that only costs time" do
    big = ->(bytes : Int32) { Base64.urlsafe_encode(Bytes.new(bytes, 0xff_u8), padding: false) }
    Jwt::Jwk.public_pem(JSON.parse(%({"kty":"RSA","n":"#{big.call(256)}","e":"#{big.call(256)}"}))).should be_nil
    Jwt::Jwk.public_pem(JSON.parse(%({"kty":"RSA","n":"#{big.call(2048)}","e":"AQAB"}))).should be_nil
    Jwt::Jwk.public_pem(JSON.parse(%({"kty":"RSA","n":"#{big.call(1024)}","e":"AQAB"}))).should_not be_nil
    signed = Base64.urlsafe_encode(Bytes[0] + Bytes.new(1024, 0xff_u8), padding: false)
    Jwt::Jwk.public_pem(JSON.parse(%({"kty":"RSA","n":"#{signed}","e":"AQAB"}))).should_not be_nil
  end

  it "leaves no OpenSSL error behind for the next TLS connection to find" do
    wrong = %({"kty":"RSA","e":"AQAB","n":"#{Base64.urlsafe_encode(Bytes.new(256, 0xfd_u8), padding: false)}"})
    Jwt::Jwk.signer(%({"keys":[#{wrong}]}), token("RS256")).should be_nil
    LibCrypto.err_get_error.should eq(0)
  end

  it "steps past a broken key to the good one" do
    set = %({"keys":[{"kty":"RSA","n":"%%%","e":"AQAB"},{"kty":"EC","crv":"P-256","x":"AQ","y":"AQ"},{#{JoseJwks::MEMBERS["RS256"]}}]})
    Jwt::Jwk.signer(set, token("RS256")).should_not be_nil
  end
end
