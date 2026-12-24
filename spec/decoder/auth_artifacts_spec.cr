require "../spec_helper"

private def b64(data : Bytes | String) : String
  Base64.urlsafe_encode(data.is_a?(String) ? data.to_slice : data, padding: false)
end

describe Gori::Decoder::AuthArtifacts do
  it "shows DPoP header and claims without claiming verification" do
    token = [b64(%({"typ":"dpop+jwt","alg":"ES256","jwk":{"kty":"EC"}})),
             b64(%({"htm":"POST","htu":"https://example.test/token","iat":123,"jti":"one","ath":"hash"})),
             "c2ln"].join('.')
    result = JSON.parse(Gori::Decoder::AuthArtifacts.dpop("DPoP #{token}"))
    result["header"]["typ"].as_s.should eq "dpop+jwt"
    result["payload"]["htm"].as_s.should eq "POST"
    result["payload"]["ath"].as_s.should eq "hash"
    result["verified"].as_bool.should be_false
    expect_raises(Gori::Decoder::DecoderError) { Gori::Decoder::AuthArtifacts.dpop("a.b") }
  end

  it "retains duplicate DPoP header members" do
    token = [b64(%({"typ":"dpop+jwt","typ":"other","alg":"ES256"})), b64(%({"htm":"GET"})), "c2ln"].join('.')
    Gori::Decoder::AuthArtifacts.dpop(token).scan(/"typ":/).size.should eq 2
  end

  it "bounds the indentation of deeply nested claims" do
    claims = %({"a":#{"[" * 400}#{"0," * 50_000}0#{"]" * 400}})
    token = [b64(%({"typ":"dpop+jwt"})), b64(claims), "c2ln"].join('.')
    text = Gori::Decoder::AuthArtifacts.dpop(token)
    text.bytesize.should be < Gori::RawJson::DISPLAY_CAP
    text.should contain(claims)
  end

  it "reads a passkey assertion's client data, flags, counter and signature length" do
    auth = Bytes.new(37, 0_u8)
    auth[32] = 0x05_u8
    auth[36] = 2_u8
    credential = %({"id":"credential","type":"public-key","response":{) +
                 %("clientDataJSON":"#{b64(%({"type":"webauthn.get","challenge":"abc","origin":"https://example.test"}))}",) +
                 %("authenticatorData":"#{b64(auth)}","signature":"#{b64(Bytes[1, 2, 3])}"}})
    result = JSON.parse(Gori::Decoder::AuthArtifacts.webauthn(credential))
    result["ceremony"].as_s.should eq "authentication"
    result["clientDataJSON"]["type"].as_s.should eq "webauthn.get"
    result["authenticatorData"]["userPresent"].as_bool.should be_true
    result["authenticatorData"]["userVerified"].as_bool.should be_true
    result["authenticatorData"]["signCount"].as_i.should eq 2
    result["signatureBytes"].as_i.should eq 3
    result["verified"].as_bool.should be_false
  end

  it "preserves duplicate client data members and shows client extensions" do
    client = %({"type":"webauthn.get","challenge":"first","challenge":"second"})
    credential = %({"clientExtensionResults":{"appid":true},"response":{"clientDataJSON":"#{b64(client)}"}})
    view = Gori::Decoder::AuthArtifacts.webauthn(credential)
    view.scan(/"challenge":/).size.should eq 2
    JSON.parse(view)["clientExtensionResults"]["appid"].as_bool.should be_true
  end

  it "reads attestation authData, credential ID and COSE key" do
    auth = Bytes.new(37, 0_u8)
    auth[32] = 0x41_u8
    data = IO::Memory.new
    data.write(auth)
    data.write(Bytes.new(16, 0_u8))
    data.write(Bytes[0, 2, 0xaa, 0xbb, 0xa1, 1, 2])
    attestation = IO::Memory.new
    attestation.write(Bytes[0xa2, 0x63, 0x66, 0x6d, 0x74, 0x64, 0x6e, 0x6f, 0x6e, 0x65,
      0x68, 0x61, 0x75, 0x74, 0x68, 0x44, 0x61, 0x74, 0x61, 0x58, data.size.to_u8])
    attestation.write(data.to_slice)
    credential = %({"response":{"attestationObject":"#{b64(attestation.to_slice)}"}})
    result = JSON.parse(Gori::Decoder::AuthArtifacts.webauthn(credential))
    result["ceremony"].as_s.should eq "registration"
    result["attestationObject"]["fmt"].as_s.should eq "none"
    result["authenticatorData"]["credentialId"].as_s.should eq "qrs"
    result["authenticatorData"]["credentialPublicKey"]["1"].as_i.should eq 2
  end

  it "keeps duplicate COSE map keys visible in the rendered view" do
    auth = Bytes.new(37, 0_u8)
    auth[32] = 0x41_u8
    data = IO::Memory.new
    data.write(auth)
    data.write(Bytes.new(16, 0_u8))
    data.write(Bytes[0, 0, 0xa2, 1, 2, 1, 3])
    Gori::Decoder::AuthArtifacts.auth_data(data.to_slice).scan(/"1":/).size.should eq 2
  end

  it "reads authenticator extensions after the fixed header" do
    data = IO::Memory.new
    auth = Bytes.new(37, 0_u8)
    auth[32] = 0x81_u8
    data.write(auth)
    data.write(Bytes[0xa1, 0x63, 0x61, 0x70, 0x70, 0xf5])
    result = JSON.parse(Gori::Decoder::AuthArtifacts.auth_data(data.to_slice))
    result["extensionData"].as_bool.should be_true
    result["extensions"]["app"].as_bool.should be_true
  end

  it "rejects truncated authenticator data and invalid nested values" do
    expect_raises(Gori::Decoder::DecoderError) { Gori::Decoder::AuthArtifacts.auth_data(Bytes.new(36, 0_u8)) }
    expect_raises(Gori::Decoder::DecoderError) do
      Gori::Decoder::AuthArtifacts.webauthn(%({"response":{"authenticatorData":"AA"}}))
    end
    expect_raises(Gori::Decoder::DecoderError) do
      Gori::Decoder::AuthArtifacts.webauthn(%({"response":{"clientDataJSON":42}}))
    end
    expect_raises(Gori::Decoder::DecoderError) do
      Gori::Decoder::AuthArtifacts.webauthn(%({"response":{}}))
    end
  end

  it "exposes all views through the shared Decoder registry" do
    registry = Gori::Decoder.default_registry
    registry["dpop-decode"]?.should_not be_nil
    registry["passkey-decode"]?.should_not be_nil
    registry["fido2-auth-data"]?.should_not be_nil
  end
end
