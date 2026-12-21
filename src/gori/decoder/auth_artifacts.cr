require "base64"
require "json"
require "../cbor"
require "../raw_json"

module Gori::Decoder
  # Read-only projections of authentication artifacts. They describe captured bytes;
  # none of these views verifies a signature, challenge, origin, RP ID, or token binding.
  module AuthArtifacts
    extend self

    MAX_INPUT = 1024 * 1024

    private def object(value : JSON::Any, label : String) : Hash(String, JSON::Any)
      value.as_h? || raise DecoderError.new("#{label}: expected a JSON object")
    end

    private def member(obj : Hash(String, JSON::Any), key : String) : String?
      obj[key]?.try(&.as_s?)
    end

    private def encoded(obj : Hash(String, JSON::Any), key : String) : Bytes?
      field = obj[key]? || return nil
      return nil if field.raw.nil? && key == "userHandle"
      value = field.as_s? || raise DecoderError.new("#{key}: expected a base64url string")
      raise DecoderError.new("#{key}: encoded value is too large") if value.bytesize > MAX_INPUT
      begin
        Codecs.base64_decode(value)
      rescue ex : DecoderError
        raise DecoderError.new("#{key}: #{ex.message}")
      end
    end

    private def parse_json(text : String, label : String) : JSON::Any
      raise DecoderError.new("#{label}: input is too large") if text.bytesize > MAX_INPUT
      JSON.parse(text)
    rescue ex : JSON::ParseException
      raise DecoderError.new("#{label}: invalid JSON: #{ex.message}")
    end

    private def raw_object(text : String, label : String) : Hash(String, JSON::Any)
      raise DecoderError.new("#{label}: input is too large") if text.bytesize > MAX_INPUT
      object(Gori::RawJson.parse(text), label)
    rescue ex : JSON::ParseException
      raise DecoderError.new("#{label}: invalid JSON: #{ex.message}")
    end

    # RFC 9449: keep the JOSE header and claims as supplied, and label the checks
    # deliberately omitted by this offline view. Never present a parsed proof as valid.
    def dpop(input : String) : String
      token = input.strip
      token = token[5..].strip if token.size >= 5 && token[0, 5].compare("DPoP ", case_insensitive: true) == 0
      raise DecoderError.new("dpop: input is too large") if token.bytesize > MAX_INPUT
      parts = token.split('.')
      raise DecoderError.new("dpop: expected a three-part JWS") unless parts.size == 3 && parts.all? { |part| !part.empty? }
      header = String.new(Codecs.base64_decode(parts[0]))
      claims = String.new(Codecs.base64_decode(parts[1]))
      raw_object(header, "dpop header")
      raw_object(claims, "dpop payload")
      json = JSON.build do |j|
        j.object do
          j.field "header" { j.raw(header) }
          j.field "payload" { j.raw(claims) }
          j.field "signature_present", true
          j.field "verified", false
          j.field "note", "Signature, htm/htu, iat, jti, ath and nonce have not been verified against a request or access token."
        end
      end
      Gori::RawJson.reformat(json, "  ")
    end

    # W3C WebAuthn credential response, as applications commonly send it in JSON.
    # Authentication and registration use different response members; show whichever
    # was actually captured instead of inventing the other ceremony.
    def webauthn(input : String) : String
      root = object(parse_json(input, "webauthn"), "webauthn")
      response_value = root["response"]? || raise DecoderError.new("webauthn: missing response")
      response = object(response_value, "webauthn response")
      unless response.has_key?("clientDataJSON") || response.has_key?("authenticatorData") || response.has_key?("attestationObject")
        raise DecoderError.new("webauthn: response has no WebAuthn data")
      end
      result = {} of String => JSON::Any
      client_json = read_client_data(response)
      authenticator_json : String? = nil
      attestation_json : String? = nil
      %w[id type authenticatorAttachment clientExtensionResults].each do |key|
        result[key] = root[key] if root.has_key?(key)
      end
      result["ceremony"] = JSON::Any.new(response.has_key?("attestationObject") ? "registration" : "authentication")
      if data = encoded(response, "authenticatorData")
        authenticator_json = auth_data(data)
      end
      if data = encoded(response, "attestationObject")
        attestation_json, authenticator_json = read_attestation(data)
      end
      response_extras(response, result)
      result["verified"] = JSON::Any.new(false)
      result["note"] = JSON::Any.new("Challenge, origin, RP ID hash, signature, attestation and counter have not been verified.")
      json = JSON.build do |j|
        j.object do
          result.each { |key, value| j.field(key) { value.to_json(j) } }
          j.field("clientDataJSON") { j.raw(client_json) } if client_json
          j.field("authenticatorData") { j.raw(authenticator_json) } if authenticator_json
          j.field("attestationObject") { j.raw(attestation_json) } if attestation_json
        end
      end
      Gori::RawJson.reformat(json, "  ")
    end

    private def read_client_data(response : Hash(String, JSON::Any)) : String?
      return nil unless data = encoded(response, "clientDataJSON")
      client_json = String.new(data)
      raw_object(client_json, "clientDataJSON")
      client_json
    end

    private def read_attestation(data : Bytes) : {String, String}
      rendering = Gori::Cbor.render(data)
      raise DecoderError.new("attestationObject: invalid CBOR") unless rendering.complete
      attestation = object(Gori::RawJson.parse(rendering.json), "attestationObject")
      wrapped = attestation["authData"]?.try(&.as_h?) || raise DecoderError.new("attestationObject: missing authData bytes")
      b64 = member(wrapped, "$bin") || raise DecoderError.new("attestationObject: authData is not a byte string")
      {rendering.json, auth_data(Codecs.base64_decode(b64))}
    end

    private def response_extras(response : Hash(String, JSON::Any), result : Hash(String, JSON::Any)) : Nil
      if data = encoded(response, "signature")
        result["signatureBytes"] = JSON::Any.new(data.size.to_i64)
      end
      if data = encoded(response, "userHandle")
        result["userHandle"] = JSON::Any.new(Base64.urlsafe_encode(data, padding: false))
      end
      nil
    end

    # The first 37 bytes are fixed by the WebAuthn authenticatorData grammar.
    # Preserve the COSE key as CBOR's lossless JSON projection if AT is present.
    def auth_data(data : Bytes) : String
      raise DecoderError.new("authenticatorData: need at least 37 bytes") if data.size < 37
      raise DecoderError.new("authenticatorData: input is too large") if data.size > MAX_INPUT
      flags = data[32]
      count = (33..36).reduce(0_u32) { |n, i| (n << 8) | data[i].to_u32 }
      result = {
        "rpIdHash"               => JSON::Any.new(data[0, 32].hexstring),
        "flags"                  => JSON::Any.new(flags.to_i64),
        "userPresent"            => JSON::Any.new((flags & 0x01) != 0),
        "userVerified"           => JSON::Any.new((flags & 0x04) != 0),
        "backupEligible"         => JSON::Any.new((flags & 0x08) != 0),
        "backupState"            => JSON::Any.new((flags & 0x10) != 0),
        "attestedCredentialData" => JSON::Any.new((flags & 0x40) != 0),
        "extensionData"          => JSON::Any.new((flags & 0x80) != 0),
        "signCount"              => JSON::Any.new(count.to_i64),
      }
      offset = 37
      cose_json : String? = nil
      extension_json : String? = nil
      if (flags & 0x40) != 0
        raise DecoderError.new("authenticatorData: truncated credential header") if data.size < 55
        length = (data[53].to_i << 8) | data[54].to_i
        raise DecoderError.new("authenticatorData: truncated credential ID") if data.size < 55 + length
        result["aaguid"] = JSON::Any.new(data[37, 16].hexstring)
        result["credentialId"] = JSON::Any.new(Base64.urlsafe_encode(data[55, length], padding: false))
        offset = 55 + length
        cose = Gori::Cbor.render(data[offset..])
        raise DecoderError.new("authenticatorData: invalid COSE key") unless cose.decoded
        cose_json = cose.json
        offset += cose.consumed
      end
      if (flags & 0x80) != 0
        extension = Gori::Cbor.render(data[offset..])
        raise DecoderError.new("authenticatorData: invalid extensions") unless extension.complete
        extension_json = extension.json
      elsif offset < data.size
        result["trailingBytes"] = JSON::Any.new((data.size - offset).to_i64)
      end
      json = JSON.build do |j|
        j.object do
          result.each { |key, value| j.field(key) { value.to_json(j) } }
          j.field("credentialPublicKey") { j.raw(cose_json) } if cose_json
          j.field("extensions") { j.raw(extension_json) } if extension_json
        end
      end
      Gori::RawJson.reformat(json, "  ")
    end
  end
end
