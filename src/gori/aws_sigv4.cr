require "openssl/hmac"
require "openssl/digest"

module Gori
  # AWS Signature Version 4 over one request, as a pure function: no clock, no environment, no
  # wire format. `SlotSigner` reads the request and the credentials and writes the answer back.
  #
  # Written from the published specification ("Create a signed AWS API request") and held to
  # expected values that a separate implementation derived (spec/aws_sigv4_spec.cr).
  #
  # Everything here is BYTES in a String: a header value or a path need not be valid UTF-8, so
  # nothing iterates characters.
  module AwsSigv4
    ALGORITHM  = "AWS4-HMAC-SHA256"
    TERMINATOR = "aws4_request"

    # S3 signs the path once-encoded and as written: a key may hold `//` and `..`. Every other
    # service signs a normalised path whose escapes are encoded a second time.
    S3_SERVICES = {"s3", "s3-outposts", "s3-object-lambda", "s3express"}

    # The headers this signer owns. Authorization is the only one it does not also sign.
    AUTHORIZATION  = "Authorization"
    DATE           = "X-Amz-Date"
    CONTENT_SHA256 = "X-Amz-Content-Sha256"
    SECURITY_TOKEN = "X-Amz-Security-Token"
    OWNED          = {AUTHORIZATION, DATE, CONTENT_SHA256, SECURITY_TOKEN}

    # Never signed, even when the captured request signed them: a hop, or gori's own engines
    # (keep-alive, a WebSocket handshake, HTTP/2), may add, drop or rewrite these after the
    # signature is taken.
    UNSIGNED = {"authorization", "connection", "keep-alive", "proxy-connection", "te", "trailer",
                "transfer-encoding", "upgrade", "expect"}

    # A region or a service, as a credential scope spells one.
    SCOPE_TOKEN = /\A[A-Za-z0-9._-]{1,64}\z/

    record Credentials, access_key : String, secret_key : String, session_token : String? = nil

    # What an existing `Authorization` value says it was signed for.
    record Signed, region : String, service : String, headers : Array(String) do
      # Strict: exactly `AKID/date/region/service/aws4_request` under AWS4-HMAC-SHA256. SigV4a
      # (AWS4-ECDSA-P256-SHA256) has no region in its scope, so reading one would invent it.
      def self.parse?(value : String) : Signed?
        algorithm, _, rest = value.scrub.strip.partition(' ')
        return nil unless algorithm == ALGORITHM
        parts = rest.split(',').to_h { |part| kv = part.strip.partition('='); {kv[0], kv[2]} }
        scope = (parts["Credential"]? || "").split('/')
        return nil unless scope.size == 5 && scope[4] == TERMINATOR
        return nil unless SCOPE_TOKEN.matches?(scope[2]) && SCOPE_TOKEN.matches?(scope[3])
        new(scope[2], scope[3], (parts["SignedHeaders"]? || "").downcase.split(';', remove_empty: true))
      end
    end

    # The headers to write on the request, in the order they are added, or the reason it cannot
    # be signed. `fields` is every header field the wire carries (`host` included), in order;
    # `body` is the payload as the origin will read it, with any transfer coding removed.
    # `also_sign` names the headers the replaced signature covered.
    def self.sign(method : String, target : String, fields : Array({String, String}), body : Bytes,
                  credentials : Credentials, region : String, service : String, at : Time,
                  also_sign : Array(String) = [] of String) : Array({String, String}) | String
      return "the request is a presigned URL, already signed in its query; AWS refuses a second signature" if presigned?(target)
      s3 = S3_SERVICES.includes?(service)
      stamp = at.to_utc.to_s("%Y%m%dT%H%M%SZ")
      headers = canonical_fields(fields)
      declared = headers[CONTENT_SHA256.downcase]?
      OWNED.each { |name| headers.delete(name.downcase) }
      payload = payload_hash(declared, body) || return "the captured body is signed chunk by chunk " \
                                                       "(#{CONTENT_SHA256}: STREAMING-…), which cannot be signed again as one payload"

      added = [{DATE, stamp}]
      added << {CONTENT_SHA256, payload} if s3 || declared
      credentials.session_token.try { |token| added << {SECURITY_TOKEN, token} }
      added.each { |(name, value)| headers[name.downcase] = value }

      signed = headers.keys.select { |name| sign_header?(name, also_sign) }.sort!
      scope = "#{stamp[0, 8]}/#{region}/#{service}/#{TERMINATOR}"
      canonical = String.build do |io|
        io << method << '\n' << canonical_path(target, s3) << '\n' << canonical_query(target) << '\n'
        signed.each { |name| io << name << ':' << headers[name] << '\n' }
        io << '\n'
        signed.join(io, ';')
        io << '\n' << payload
      end
      signature = signature(credentials.secret_key, stamp, region, service,
        "#{ALGORITHM}\n#{stamp}\n#{scope}\n#{sha256(canonical.to_slice)}")
      added << {AUTHORIZATION, "#{ALGORITHM} Credential=#{credentials.access_key}/#{scope}, " \
                               "SignedHeaders=#{signed.join(';')}, Signature=#{signature}"}
      added
    end

    private def self.sign_header?(name : String, also_sign : Array(String)) : Bool
      return false if UNSIGNED.includes?(name) || name.starts_with?("sec-websocket-")
      name == "host" || name == "content-type" || name.starts_with?("x-amz-") || also_sign.includes?(name)
    end

    # The hash the canonical request ends with. The two unsigned markers are the sender's own
    # statement that the body is not covered, so they stay. nil for a body whose chunks each carry
    # a signature chained from the one being replaced.
    private def self.payload_hash(declared : String?, body : Bytes) : String?
      return declared if declared.in?("UNSIGNED-PAYLOAD", "STREAMING-UNSIGNED-PAYLOAD-TRAILER")
      return nil if declared.try(&.starts_with?("STREAMING-"))
      sha256(body)
    end

    def self.sha256(data : Bytes) : String
      OpenSSL::Digest.new("SHA256").update(data).final.hexstring
    end

    private def self.signature(secret : String, stamp : String, region : String, service : String,
                               string_to_sign : String) : String
      key = "AWS4#{secret}".to_slice
      {stamp[0, 8], region, service, TERMINATOR}.each { |part| key = OpenSSL::HMAC.digest(:sha256, key, part) }
      OpenSSL::HMAC.hexdigest(:sha256, key, string_to_sign)
    end

    # Lower-cased name → value: whitespace trimmed and runs of it folded to one space, repeated
    # fields joined with a comma in wire order.
    private def self.canonical_fields(fields : Array({String, String})) : Hash(String, String)
      out = {} of String => String
      fields.each do |(name, value)|
        key = name.downcase
        value = squeeze(value)
        out[key] = (before = out[key]?) ? "#{before},#{value}" : value
      end
      out
    end

    private def self.squeeze(value : String) : String
      String.build(value.bytesize) do |io|
        gap = false
        value.each_byte do |b|
          if b == 0x20_u8 || b == 0x09_u8
            gap = true
            next
          end
          io << ' ' if gap && io.bytesize > 0
          gap = false
          io.write_byte(b)
        end
      end
    end

    # The path of `target`, which may be origin-form, HTTP/2's `:path` or absolute-form.
    private def self.canonical_path(target : String, s3 : Bool) : String
      path = target.to_slice
      if query = path.index(0x3f_u8) # '?'
        path = path[0, query]
      end
      if path[0]? != 0x2f_u8 && (scheme = target.byte_index("://")) && scheme < path.size
        slash = path.index(0x2f_u8, scheme + 3)
        path = slash ? path[slash..] : Bytes.empty
      end
      return "/" if path.empty?
      return uri_encode(normalize(path), keep_slash: true) unless s3
      # Segment by segment, so a `%2F` inside a key or an ARN is not read as a separator.
      String.build(path.size) do |io|
        first = true
        each_part(path, 0x2f_u8) do |segment|
          io << '/' unless first
          first = false
          io << uri_encode(percent_decode(segment))
        end
      end
    end

    private def self.presigned?(target : String) : Bool
      return false unless start = target.byte_index('?'.ord)
      each_part(target.to_slice[(start + 1)..], 0x26_u8) do |pair|
        name = pair[0, pair.index(0x3d_u8) || pair.size]
        return true if String.new(percent_decode(name)).compare("X-Amz-Signature", case_insensitive: true) == 0
      end
      false
    end

    # `.`, `..` and empty segments resolved, a trailing slash kept.
    private def self.normalize(path : Bytes) : Bytes
      kept = [] of Bytes
      each_part(path, 0x2f_u8) do |segment|
        case segment
        when "".to_slice, ".".to_slice then next
        when "..".to_slice             then kept.pop?
        else                                kept << segment
        end
      end
      io = IO::Memory.new(path.size + 1)
      kept.each { |segment| io << '/'; io.write(segment) }
      io << '/' if kept.empty? || path[-1] == 0x2f_u8
      io.to_slice
    end

    # Every pair decoded once and encoded strictly, then sorted by encoded name and value. A `+`
    # is a space, as AWS reads one.
    private def self.canonical_query(target : String) : String
      start = target.byte_index('?'.ord) || return ""
      pairs = [] of {String, String}
      each_part(target.to_slice[(start + 1)..], 0x26_u8) do |pair| # '&'
        next if pair.empty?
        eq = pair.index(0x3d_u8) || pair.size
        value = eq < pair.size ? pair[(eq + 1)..] : Bytes.empty
        pairs << {uri_encode(percent_decode(pair[0, eq], plus: true)), uri_encode(percent_decode(value, plus: true))}
      end
      pairs.sort!.join('&') { |(name, value)| "#{name}=#{value}" }
    end

    private def self.each_part(data : Bytes, separator : UInt8, & : Bytes ->) : Nil
      from = 0
      while at = data.index(separator, from)
        yield data[from, at - from]
        from = at + 1
      end
      yield data[from..]
    end

    # A `%` that starts no escape is a literal percent sign.
    private def self.percent_decode(data : Bytes, plus : Bool = false) : Bytes
      io = IO::Memory.new(data.size)
      i = 0
      while i < data.size
        b = data[i]
        if b == 0x25_u8 && (hi = hex(data[i + 1]?)) && (lo = hex(data[i + 2]?))
          io.write_byte((hi << 4 | lo).to_u8)
          i += 3
          next
        end
        io.write_byte(plus && b == 0x2b_u8 ? 0x20_u8 : b)
        i += 1
      end
      io.to_slice
    end

    private def self.hex(b : UInt8?) : Int32?
      b.try(&.unsafe_chr.to_i?(16))
    end

    private def self.uri_encode(data : Bytes, keep_slash : Bool = false) : String
      String.build(data.size) do |io|
        data.each do |b|
          c = b.unsafe_chr
          if c.ascii_alphanumeric? || c.in?('-', '.', '_', '~') || (keep_slash && c == '/')
            io << c
          else
            io << '%' << b.to_s(16, upcase: true, precision: 2)
          end
        end
      end
    end
  end
end
