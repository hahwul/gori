require "base64"
require "json"
require "../raw_json"
require "./asym"
require "./forge"

module Gori
  module Jwt
    # The public keys of a JWK Set (RFC 7517), as the PEM a server would load the same key from.
    module Jwk
      extend self

      # Keys read out of one set. An issuer that rotates its keys publishes two or three.
      MAX_KEYS = 20

      # Bytes of an RSA modulus and exponent. A longer one is no key a server uses, and costs tens of
      # milliseconds to verify with.
      MAX_MODULUS  = 1024
      MAX_EXPONENT =    8

      # The PEM of the key in `jwks` that `token`'s own signature verifies with, or nil: no such key,
      # another issuer's set, or no set at all. The signature decides rather than `kid`, which may be
      # missing or name a key that has been replaced; it only says which key to try first.
      def signer(jwks : String, token : String) : String?
        input, dot, signature = token.rpartition('.')
        alg = Jwt.token_alg(token)
        return nil if dot.empty? || alg.nil? || !Asym.alg?(alg)
        sig = Base64.decode(signature)
        keys = RawJson.parse(jwks).as_h?.try(&.["keys"]?).try(&.as_a?) || return nil
        kid = Jwt.claim_s(token.partition('.')[0], "kid")
        named, others = keys.partition { |key| kid && key.as_h?.try(&.["kid"]?).try(&.as_s?) == kid }
        (named + others).first(MAX_KEYS).each do |key|
          pem = public_pem(key) || next
          return pem if Asym.verify(input, alg, sig, pem)
        rescue ForgeError
          next # a key of another type, or no point of its curve
        end
        nil
      rescue JSON::ParseException | Base64::Error
        nil
      end

      # A public JWK as a SubjectPublicKeyInfo PEM, nil for a kind that signs no JWS or a value that is
      # malformed.
      def public_pem(jwk : JSON::Any) : String?
        members = jwk.as_h? || return nil
        case members["kty"]?.try(&.as_s?)
        when "RSA" then rsa(members)
        when "EC"  then elliptic(members)
        when "OKP" then edwards(members)
        end
      rescue Base64::Error
        nil
      end

      private def rsa(members : Hash(String, JSON::Any)) : String?
        n, e = magnitude(members, "n"), magnitude(members, "e")
        return nil unless n && e && n.size <= MAX_MODULUS && e.size <= MAX_EXPONENT
        spki(RSA_ENCRYPTION, sequence(integer(n), integer(e)))
      end

      private def elliptic(members : Hash(String, JSON::Any)) : String?
        curve, size = CURVES[members["crv"]?.try(&.as_s?)]? || return nil
        x, y = coordinate(members, "x", size), coordinate(members, "y", size)
        spki(sequence(EC_PUBLIC_KEY, curve), Bytes[4] + x + y) if x && y
      end

      private def edwards(members : Hash(String, JSON::Any)) : String?
        x = number(members, "x")
        spki(sequence(ED25519), x) if x && x.size == 32 && members["crv"]?.try(&.as_s?) == "Ed25519"
      end

      private def number(members : Hash(String, JSON::Any), name : String) : Bytes?
        bytes = Base64.decode(members[name]?.try(&.as_s?) || return nil)
        bytes unless bytes.empty?
      end

      # A number without the leading zeros that some issuers write.
      private def magnitude(members : Hash(String, JSON::Any), name : String) : Bytes?
        bytes = number(members, name) || return nil
        bytes[(bytes.index { |b| b != 0 } || bytes.size - 1)..]
      end

      private def coordinate(members : Hash(String, JSON::Any), name : String, size : Int32) : Bytes?
        bytes = magnitude(members, name) || return nil
        Bytes.new(size - bytes.size) + bytes if bytes.size <= size
      end

      # DER of the algorithm identifiers (RFC 3279, RFC 5480, RFC 8410).
      private RSA_ENCRYPTION = "300d06092a864886f70d0101010500".hexbytes
      private EC_PUBLIC_KEY  = "06072a8648ce3d0201".hexbytes
      private ED25519        = "06032b6570".hexbytes

      # A curve's identifier and the bytes of one coordinate.
      private CURVES = {
        "P-256" => {"06082a8648ce3d030107".hexbytes, 32},
        "P-384" => {"06052b81040022".hexbytes, 48},
        "P-521" => {"06052b81040023".hexbytes, 66},
      }

      private def spki(algorithm : Bytes, key : Bytes) : String
        der = sequence(algorithm, element(0x03, Bytes[0] + key))
        body = Base64.strict_encode(der).scan(/.{1,64}/).join('\n', &.[0])
        "-----BEGIN PUBLIC KEY-----\n#{body}\n-----END PUBLIC KEY-----\n"
      end

      private def sequence(*parts : Bytes) : Bytes
        element(0x30, parts.reduce(Bytes.empty) { |all, part| all + part })
      end

      # A positive INTEGER: a zero in front where the top bit is set.
      private def integer(value : Bytes) : Bytes
        element(0x02, value[0] >= 0x80 ? Bytes[0] + value : value)
      end

      private def element(tag : Int32, content : Bytes) : Bytes
        size = content.size
        length = if size < 0x80
                   Bytes[size.to_u8]
                 else
                   bytes = [] of UInt8
                   while size > 0
                     bytes.unshift((size & 0xff).to_u8)
                     size >>= 8
                   end
                   Bytes[(0x80 | bytes.size).to_u8] + Slice.new(bytes.to_unsafe, bytes.size)
                 end
        Bytes[tag.to_u8] + length + content
      end
    end
  end
end
