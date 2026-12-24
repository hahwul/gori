require "base64"
require "json"
require "openssl/hmac"
require "digest/sha1"
require "digest/sha256"
require "compress/zlib"
require "./raw_json"
require "./secret_crack"
require "./cookie/flask"
require "./cookie/rack"
require "./cookie/django"

module Gori
  # Framework signed-session-cookie workbench — the JWT sibling for the cookies that
  # Flask (itsdangerous), Rack (Ruby), and Django (django.core.signing) hand out. Where
  # `../jwt.cr` is decode-only ("no key material"), this half PARSES a pasted cookie into
  # its structured parts, VERIFIES a candidate secret, BRUTE-FORCES a wordlist, and
  # RE-SIGNS a (possibly edited) payload — the routine "crack the session key, forge an
  # admin cookie" engagement step. HMAC only, secret supplied by the operator, so signing
  # is honest. Reached from the Decoder tab + MCP `decode` (parse), and `gori run cookie` /
  # the MCP cookie_* tools (verify/crack/forge).
  #
  # The three formats and their exact shapes are in the per-format submodules. This facade
  # is the single dispatch point: detect the format from the cookie's punctuation, then
  # delegate. All crypto is pinned to golden vectors generated from the real libraries
  # (see spec/cookie_spec.cr) — itsdangerous 2.x uses plain unix timestamps (the pre-2.0
  # EPOCH offset was removed), Flask derives its key via HMAC(secret, "cookie-session"),
  # Django salts a SHA-256 key with `<salt>signer`, Rack hex-HMAC-SHA1s the base64 value.
  module Cookie
    extend self

    # The help for every surface's salt option, built from the constants: a Django SESSION
    # cookie signs under SESSION_SALT, and naming only the default made the right secret read
    # as "invalid" (#1712).
    SALT_HELP = "Flask/Django signing salt (Flask default #{Flask::SALT}; Django default " \
                "#{Django::DEFAULT_SALT}, a Django session cookie uses #{Django::SESSION_SALT})"

    # A bad-input / unsupported-format signal the surfaces render inline (undetectable
    # format, malformed structure, invalid payload JSON on forge). Parse/verify/forge
    # raise it; the CLI/MCP/decoder paths rescue → message rather than crashing.
    class CookieError < Gori::Error
    end

    # Supported formats, in detection + display order.
    FORMATS = %w[flask django rack]

    # Which framework minted this cookie, from its punctuation alone (no secret needed):
    #   Rack   — "<base64>--<40-hex sha1>"      (the `--` separator + hex tail)
    #   Django — "<b64url>:<base62>:<b64url>"   (colon separator, exactly 3 parts)
    #   Flask  — "<b64url>.<b64ts>.<b64sig>"    (dot separator, ≥3 parts)
    # nil when nothing matches — the caller reports "unrecognized cookie format".
    def detect(cookie : String) : String?
      s = cookie.strip
      return "rack" if Rack.looks_like?(s)
      return "django" if Django.looks_like?(s)
      return "flask" if Flask.looks_like?(s)
      nil
    end

    # The signed cookie in a value pasted from a header — a `Cookie` pair (`session=<c>`) or a
    # `Set-Cookie` value (`<c>; Path=/`) — split as `Jwt`'s header scan splits one, or nil when
    # nothing in it decodes. Each pair whole first: a bare Rack value may carry `=` padding.
    # `detect` alone is not enough: it reads `session=<flask>` as Flask, name and all.
    def locate(input : String) : String?
      input.split(';') do |part|
        part = part.strip
        return part if decodes?(part)
        _, sep, v = part.partition('=')
        return v.strip if !sep.empty? && decodes?(v.strip)
      end
      nil
    end

    # Whether `c` decodes to a payload, read as `type` when one is forced (the CLI's `--type`).
    def decodes?(c : String, type : String? = nil) : Bool
      return false unless type || detect(c)
      j = JSON.parse(decode_json(c, type))
      !(j["payload"]? || j["value_size"]).raw.nil?
    rescue CookieError | JSON::ParseException
      false
    end

    # Pretty, human-readable dump of a cookie's parts — the Decoder-tab / `gori run cookie`
    # (text) / MCP-`decode` projection. Auto-detects the format unless `format` pins it.
    # Never verifies (no key material here). Raises CookieError when undetectable.
    def decode(cookie : String, format : String? = nil) : String
      case resolve(cookie, format)
      when "flask" then Flask.decode_text(cookie)
      when "rack"  then Rack.decode_text(cookie)
      else              Django.decode_text(cookie)
      end
    end

    # {format, payload, signature, …} JSON — the stable shape shared by `gori run cookie
    # --format json` and the MCP cookie_decode tool (the DecodedView lesson: one source).
    #
    # Scrubbed: a payload's bytes are the cookie's, lifted from captured traffic and chosen by
    # whoever set it, and one that is not UTF-8 made the whole document invalid JSON. The
    # structure is ASCII, so a bad byte can only sit inside a string literal.
    def decode_json(cookie : String, format : String? = nil) : String
      case resolve(cookie, format)
      when "flask" then Flask.decode_json(cookie)
      when "rack"  then Rack.decode_json(cookie)
      else              Django.decode_json(cookie)
      end.scrub
    end

    # Does `secret` sign this cookie? False on a structural parse failure too (a malformed
    # cookie verifies under no secret) — so a caller can loop candidates without rescuing.
    #
    # `salt` / `algorithm` thread the per-format knobs a Flask/Django cookie needs (a Django
    # SESSION cookie signs under SESSION_SALT, not the default): nil salt falls back to each
    # format's own default, and Rack ignores both. The three-argument call — used since this
    # module's first callers — keeps signing under those defaults unchanged.
    def verify(cookie : String, secret : String, format : String? = nil, *,
               salt : String? = nil, algorithm : String = Django::DEFAULT_ALGO) : Bool
      case resolve(cookie, format)
      when "flask" then Flask.verify(cookie, secret, salt: salt || Flask::SALT)
      when "rack"  then Rack.verify(cookie, secret)
      else              Django.verify(cookie, secret, salt: salt || Django::DEFAULT_SALT, algorithm: algorithm)
      end
    rescue CookieError
      false
    end

    # First secret in `secrets` (any `.each`-able of String — an Array, or a
    # Fuzz::PayloadSource wordlist) that verifies the cookie, or nil if none do. The
    # cookie is parsed once; each candidate is a cheap HMAC + constant-time compare.
    # `salt` / `algorithm` follow `verify` — the crack must sign under the SAME knobs.
    def crack(cookie : String, secrets, format : String? = nil, *,
              salt : String? = nil, algorithm : String = Django::DEFAULT_ALGO, stop : Proc(Bool)? = nil) : String?
      case resolve(cookie, format)
      when "flask" then Flask.crack(cookie, secrets, salt: salt || Flask::SALT, stop: stop)
      when "rack"  then Rack.crack(cookie, secrets, stop: stop)
      else              Django.crack(cookie, secrets, salt: salt || Django::DEFAULT_SALT, algorithm: algorithm, stop: stop)
      end
    end

    # --- shared segment helpers (used by every format submodule) -----------------

    # base64url, no padding — the itsdangerous / django.core.signing segment encoding.
    def b64url(data : String | Bytes) : String
      Base64.urlsafe_encode(data, padding: false)
    end

    # Tolerant base64 decode: urlsafe or standard alphabet, missing padding OK. Raises
    # CookieError (not a raw Base64::Error) so a malformed segment reports cleanly.
    def b64decode(seg : String) : Bytes
      Base64.decode(seg)
    rescue
      raise CookieError.new("invalid base64 segment")
    end

    # itsdangerous timestamp codec: a big-endian, minimal-length integer, base64url'd.
    # `int_to_bytes(0)` is the empty string (matches Python), so a zero timestamp round-
    # trips to "".
    def int_to_b64(n : Int64) : String
      return b64url(Bytes.empty) if n <= 0
      bytes = [] of UInt8
      x = n
      while x > 0
        bytes.unshift((x & 0xff).to_u8)
        x >>= 8
      end
      b64url(Slice.new(bytes.to_unsafe, bytes.size))
    end

    # The DECODE path's segment reader: nil when the segment isn't valid base64 OR decodes to more than 8 bytes
    # (no real itsdangerous unix second is that wide). A crafted Flask cookie chooses this
    # segment freely, so `Flask.decode_text`/`decode_json` must render "(invalid …)"/null
    # rather than raise and refuse the whole cookie — hiding the perfectly
    # readable payload and signature. This is the exact contract `base62_decode` already
    # gives Django's timestamp (see spec: "decodes a cookie carrying an oversized/invalid
    # timestamp instead of crashing"); Flask had been left the odd sibling out.
    def b64_to_int?(seg : String) : Int64?
      bytes = b64decode(seg)
      return nil if bytes.size > 8
      n = 0_i64
      bytes.each do |byte|
        # itsdangerous timestamps are UNSIGNED big-endian, so an exactly-8-byte segment with
        # the top bit set is a value past Int64::MAX. Left unguarded, `n << 8 | byte` (a
        # bitwise op, NOT overflow-checked) wraps to a NEGATIVE Int64 and renders a bogus
        # pre-1970 timestamp for what is really a far-future one — the same silent-wrap
        # `base62_decode` already guards for Django. Checked before the shift so a value that
        # wraps is refused rather than surfaced (Int64::MAX itself still decodes cleanly).
        return nil if n > (Int64::MAX - byte) >> 8
        n = n << 8 | byte
      end
      n
    rescue CookieError
      nil
    end

    # zlib-inflate a compressed cookie payload (Flask's leading-"." / Django's compress=True).
    # 4 MiB cap: a session cookie is tiny, so anything larger is a crafted zip-bomb — stop
    # rather than drain it. CookieError on a bad stream, so the decode path reports cleanly.
    ZLIB_INFLATE_CAP = 4 * 1024 * 1024

    def zlib_inflate(data : Bytes) : Bytes
      out = IO::Memory.new
      Compress::Zlib::Reader.open(IO::Memory.new(data)) do |r|
        buf = Bytes.new(64 * 1024)
        total = 0
        while (n = r.read(buf)) > 0
          total += n
          raise CookieError.new("compressed payload exceeds #{ZLIB_INFLATE_CAP} bytes") if total > ZLIB_INFLATE_CAP
          out.write(buf[0, n])
        end
      end
      out.to_slice
    rescue ex : CookieError
      raise ex
    rescue
      raise CookieError.new("invalid zlib-compressed payload")
    end

    # The JSON inside a Flask/Django payload segment, inflated first when a leading "."
    # marks it zlib-compressed.
    def payload_bytes(seg : String) : Bytes
      compressed = seg.starts_with?('.')
      raw = b64decode(compressed ? seg[1..] : seg)
      compressed ? zlib_inflate(raw) : raw
    end

    # The session JSON, pretty-printed. "(undecodable payload)" when it doesn't
    # base64url→JSON, mirroring jwt_decode.
    def payload_pretty(seg : String) : String
      RawJson.display(String.new(payload_bytes(seg)))
    rescue
      "(undecodable payload)"
    end

    def payload_json_or_null(seg : String) : String
      RawJson.reformat(String.new(payload_bytes(seg)))
    rescue
      "null"
    end

    def compact_json(json : String) : String
      RawJson.reformat(json) # numbers and duplicate keys as written (#1200, as #1169 for JWT)
    rescue ex : JSON::ParseException
      raise CookieError.new("invalid payload JSON: #{ex.message}")
    end

    # First of `secrets` whose raw HMAC (the block) is `signature`; nil when none is.
    def first_signing(secrets, signature : Bytes, stop : Proc(Bool)? = nil, & : String -> Bytes) : String?
      SecretCrack.search(secrets, signature, stop) { |secret| yield secret }.secret
    end

    # The raw bytes of a base64url signature segment, for `first_signing`. `verify` compares the
    # TEXT, so any other spelling of the same bytes is empty here, which no HMAC equals.
    def signature_bytes(seg : String) : Bytes
      raw = b64decode(seg)
      b64url(raw) == seg ? raw : Bytes.empty
    rescue CookieError
      Bytes.empty
    end

    BASE62 = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"

    # django.core.signing timestamp codec: base62 of the plain unix second.
    def base62_encode(n : Int64) : String
      return "0" if n <= 0
      digits = [] of Char
      while n > 0
        digits << BASE62[n % 62]
        n //= 62
      end
      digits.reverse.join
    end

    # nil on anything that isn't a base62 unix second — an out-of-alphabet character OR a
    # run long enough to overflow the accumulator. A crafted cookie chooses this segment
    # freely, and Crystal's arithmetic is overflow-checked, so an unguarded `n * 62` raised
    # OverflowError straight out of Django's decode_text/decode_json. Callers already
    # render nil as "(invalid base62 …)" / a null field, which is the honest answer for
    # both cases (same reasoning as `unix_to_s`'s rescue below).
    def base62_decode(s : String) : Int64?
      n = 0_i64
      s.each_char do |c|
        idx = BASE62.index(c) || return nil
        # Checked BEFORE the multiply: a wrap-and-test would miss a value that wraps twice
        # and lands positive again.
        return nil if n > (Int64::MAX - idx) // 62
        n = n * 62 + idx
      end
      n
    end

    # Format a unix second as a UTC timestamp, falling back to the raw number when it's
    # out of Crystal's Time range (a crafted cookie can carry an absurd value that would
    # make Time.unix raise and crash the render path — mirrors Jwt#exp_time).
    def unix_to_s(unix : Int64) : String
      "#{Time.unix(unix).to_s("%Y-%m-%d %H:%M:%SZ")} (unix #{unix})"
    rescue
      "unix #{unix}"
    end

    # The Django HMAC algorithm read off a cookie's signature byte length — HMAC-SHA1 is
    # 20 raw bytes, HMAC-SHA256 is 32, an unambiguous tell that needs no secret. nil when the
    # cookie is not a parseable 3-part Django token or the signature is some other length, so a
    # caller can fall back to its default. The three surfaces use this to spare the operator the
    # "correct secret reads as ✗ bad key because the app is still on SHA-1" trap without a flag:
    # the Cookie tab's algorithm badge, and `gori run cookie` / the MCP cookie_verify+cookie_crack
    # tools when no algorithm is pinned. Django ≥3.1 defaults to SHA-256, so a 32-byte signature
    # is the common case; a 20-byte one is the older app the default would otherwise mis-verify.
    def detect_django_algo(cookie : String) : String?
      parts = cookie.strip.split(':')
      return nil unless parts.size == 3
      case b64decode(parts[2]).size
      when 20 then "sha1"
      when 32 then "sha256"
      end
    rescue CookieError
      nil
    end

    # Why a cookie of `format` cannot be signed with `algorithm`, or nil. Flask and Rack use
    # HMAC-SHA1 and have no such knob, so a check asked for under SHA-256 has not been made:
    # its "invalid" and "not found" would be about the wrong signature.
    def algorithm_error(format : String?, algorithm : String) : String?
      unless Django::SUPPORTED_ALGOS.includes?(algorithm)
        return "unknown algorithm #{algorithm.inspect} (use #{Django::SUPPORTED_ALGOS.join("/")})"
      end
      return nil if format.nil? || format == "django" || algorithm == "sha1"
      "#{format} cookies are signed with sha1 only; the algorithm can be chosen for Django"
    end

    # --- internals ----------------------------------------------------------

    # The format name to dispatch on: the explicit `format` (validated) or the detected
    # one. Turns "can't tell what this is" / an unknown pin into a clean CookieError.
    private def resolve(cookie : String, format : String?) : String
      if format
        f = format.downcase
        return f if FORMATS.includes?(f)
        raise CookieError.new("unknown format #{format.inspect} (use flask/rack/django)")
      end
      detect(cookie) ||
        raise CookieError.new("unrecognized cookie format — expected a Flask, Rack, or Django signed cookie")
    end
  end
end
