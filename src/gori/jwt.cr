require "base64"
require "json"
require "uri"
require "./decoder/codecs"
require "./utf8"
require "./jwt/forge"
require "./jwt/crack"
require "./jwt/jwe"
require "./jwt/attacks"
require "./jwt/present"

require "./entity"

module Gori
  # Finds and decodes the JSON Web Tokens a flow carries. Unlike Pretty's whole-body
  # JWT reflow, this SCANS where tokens actually live — the Authorization / Cookie /
  # Set-Cookie header values, the URL query, and any `eyJ`-shaped token embedded in a
  # request/response body — and decodes each (header + payload pretty-JSON; signature
  # noted, never verified — no key material). A DISPLAY-time projection, no table.
  module Jwt
    extend self

    # Structural test: three (or two) base64url segments — the JWS shape. A five-part JWE
    # is a different predicate and lives in `Jwe::JWE_RE`; `jose?` is the union.
    JWT_RE = /\A[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+(?:\.[A-Za-z0-9_-]*)?\z/

    # The body/header scan, anchored on `eyJ` (base64url of `{"`, which opens every JOSE
    # header). Up to FIVE segments so an encrypted token is matched whole rather than
    # truncated after its IV — `narrow` steps a greedy over-match back down (a JWS that
    # ends a sentence, "…a.b.c.Next", would otherwise be swallowed and then rejected).
    SCAN_RE = /eyJ[A-Za-z0-9_-]+(?:\.[A-Za-z0-9_-]*){1,4}/

    MAX_TOKENS = 16              # distinct tokens surfaced per flow
    MAX_SCAN   = 2 * 1024 * 1024 # don't regex-scan a body larger than this

    # One located + decoded token.
    record Found,
      location : String, # human label: "Authorization", "Cookie sid", "request body", …
      token : String,
      brief : String?, # short claims line (alg / exp) for the pane header, if parseable
      decoded : String # Decoder::Codecs.jwt_decode output (header / payload / signature)

    # Every distinct JWT in a flow's heads, query, and bodies — deduped by token,
    # capped at MAX_TOKENS. Empty when the flow carries none.
    def from_flow(target : String, req_head : Bytes?, req_body : Bytes?,
                  resp_head : Bytes?, resp_body : Bytes?) : Array(Found)
      found = [] of Found
      seen = Set(String).new
      misses = 0
      # Scrubbed: a header or a decoded query value holds any octet, and PCRE raises on one that is
      # not UTF-8. A token is ASCII, so this never changes one.
      # Its misses are counted too, as `locate` counts them and across the whole flow: 4 KB of
      # gzip holds enough `eyJ` fragments to stall the pane for seconds.
      add = ->(loc : String, value : String) do
        if found.size < MAX_TOKENS && misses < LOCATE_MISSES
          raw = value.scrub
          if tok = narrow(raw) || held(raw)
            found << Found.new(loc, tok, brief(tok), decode(tok)) if seen.add?(tok)
          else
            misses += anchors(raw)
          end
        end
        nil
      end
      scan_head(req_head, "request") { |loc, tok| add.call(loc, tok) }
      scan_head(resp_head, "response") { |loc, tok| add.call(loc, tok) }
      scan_query(target) { |loc, tok| add.call(loc, tok) }
      # The ENTITIES, not the wire bodies. The response side is the point: real API responses
      # are gzip/br compressed almost always, so scanning the stored bytes meant the pane whose
      # whole job is finding tokens was off for the majority of responses that carry one.
      #
      # Capped at `MAX_SCAN + 1`, NOT the 32 MiB decode default: `scan_body` refuses a body
      # over `MAX_SCAN` anyway, so decoding further only inflates a bomb into memory to throw
      # it away. The `+ 1` lets the size guard still see "larger than the cap" rather than a
      # value clamped to exactly the cap.
      scan_body("request body", Entity.bytes(req_head, req_body, MAX_SCAN + 1)) { |loc, tok| add.call(loc, tok) }
      scan_body("response body", Entity.bytes(resp_head, resp_body, MAX_SCAN + 1)) { |loc, tok| add.call(loc, tok) }
      found
    end

    # A structurally-valid JWT (JWS): matches the shape AND its header base64url-decodes to
    # a JSON object (the strong signal that rules out a dotted-word false positive).
    def jwt?(s : String) : Bool
      return false unless s =~ JWT_RE
      header = Base64.decode(s.split('.', 2).first)
      # `RawJson`: an oversized number in the header must not hide the token (#1169).
      !RawJson.members(String.new(header)).nil?
    rescue
      false
    end

    # Either JOSE shape: a signed JWS or an encrypted JWE. Everything that LOCATES tokens
    # asks this; `jwt?` stays JWS-only because the projections downstream of it (claims,
    # attack payloads, re-signing) are meaningless on a JWE and must keep refusing one.
    def jose?(s : String) : Bool
      jwt?(s) || Jwe.jwe?(s)
    end

    # The JOSE token inside a scan match, or nil when there is none. SCAN_RE is greedy up to
    # five segments so a JWE matches whole; that same greed can swallow the word after a
    # three-part token ("…a.b.c.Next" — no separator in between), so a match that is not
    # itself a token is retried at the JWS segment counts before it is dropped.
    #
    # Judged without each segment's `=` padding and returned with it: a padded token is signed
    # over the padded text. A `SCAN_RE` match never carries any.
    def narrow(candidate : String) : String?
      return candidate if jose?(unpadded(candidate))
      parts = candidate.split('.')
      {3, 2}.each do |n|
        next unless parts.size > n
        shorter = parts[0, n].join('.')
        return shorter if jwt?(unpadded(shorter))
      end
      nil
    end

    private def unpadded(token : String) : String
      token.split('.').join('.', &.rstrip('='))
    end

    # `SCAN_RE` with each segment's `=` padding, for a pasted value only: the flow scanners
    # share `SCAN_RE` and stay on the conforming shape.
    LOCATE_MISSES  = 1024
    PADDED_SCAN_RE = /eyJ[A-Za-z0-9_-]+={0,2}(?:\.[A-Za-z0-9_-]*={0,2}){1,4}/

    # The JOSE token in a value pasted from a header (`Bearer <t>`, `session=<t>; Path=/`),
    # found as a flow's body is scanned; the input itself when it already is one or holds none.
    # Only a value a token cannot be (a space, `;` or `=`) is scanned: in a malformed bare token
    # the scan would find `payload.sig` and decode the claims as the header. A newline is not
    # scanned either. Once `rejoined` declines, a scan of a later line reads that same
    # `payload.sig`, because the header was on the line above, so the first line is judged alone.
    def locate(input : String) : String
      s = input.strip
      return s if jose?(s) || !s.valid_encoding? || !s.matches?(/[\s;="]/)
      return s if jose?(unpadded(s))
      if joined = rejoined(s)
        return joined
      end
      return locate(s.split(/\s*\n\s*/, 2).first) if s.includes?('\n')
      # A pasted value holds one token. Each miss raises inside `jwt?`, so a megabyte of
      # `eyJ` fragments is cut off here instead of stalling the pane that called.
      misses = 0
      s.scan(PADDED_SCAN_RE) do |m|
        tok = narrow(m[0])
        return tok if tok
        return s if (misses += 1) >= LOCATE_MISSES
      end
      s
    end

    # The token inside a header or query VALUE that is not one itself (`JWT <t>`, `"<t>"`).
    # Gated as `locate` is, so a body's `SCAN_RE` match, which holds none of these, costs
    # nothing more when it is not a token.
    private def held(raw : String) : String?
      narrow(locate(raw)) if raw.matches?(/[\s;="]/)
    end

    # A bare JWS wrapped across lines, or nil when the lines are not one. What follows a
    # signature cannot be told from the signature's last line, and a wrong join glues it on.
    # The alg fixes a single width for HMAC, ES and EdDSA, so the token ends at that width
    # and later bytes are dropped. RS/PS has several legal widths: the paste is joined only
    # when every line together is exactly one of them, because a later line could be the next
    # modulus. The header's alg is read case-folded, as `attacks` and `crack` read it. One
    # pass: a hostile paste of many lines stays linear.
    private def rejoined(s : String) : String?
      lines = s.split(/\s*\n\s*/)
      return nil if lines.size < 2 || lines.any?(&.matches?(/\s/))
      joined = lines.join
      dot = joined.index('.')
      return nil unless dot
      sig_dot = joined.index('.', dot + 1)
      return nil unless sig_dot
      # `hs256` is not the wire spelling, but a wrapped paste of one still has an HS256 width.
      alg = claim_s(joined[0, dot], "alg").try(&.upcase)
      return nil unless alg && (HMAC_DIGEST.has_key?(alg) || Asym.alg?(alg))
      sig_at = sig_dot + 1
      if want = sig_width(alg)
        fixed_rejoin(joined, lines, sig_at, want)
      else
        rsa_rejoin(joined, lines, sig_at, alg)
      end
    end

    private def fixed_rejoin(joined : String, lines : Array(String), sig_at : Int32, bytes : Int32) : String?
      tok = cut_at_width(joined, lines, sig_at, unpadded_chars(bytes))
      tok if tok && jwt?(unpadded(tok))
    end

    # An earlier line ending on a smaller modulus is text after a finished token, or the
    # next modulus reached by more text. Either way the whole paste is not the token.
    private def rsa_rejoin(joined : String, lines : Array(String), sig_at : Int32, alg : String) : String?
      return nil unless joined.count('.') == 2 && jwt?(unpadded(joined))
      data_end = sig_at
      stop = 0
      full_at = lines.each do |line|
        data = line.rstrip('=').bytesize
        data_end = stop + data if data > 0 && stop + data > data_end
        stop += line.bytesize
        next if stop < sig_at
        chars = data_end - sig_at
        break stop if chars % 4 != 1 && full_signature?(alg, chars * 3 // 4)
      end
      full_at == joined.bytesize ? joined : nil
    end

    # `joined` through the unpadded signature char `need`. A fixed width has one legal
    # length, so bytes past it on the same line are not the signature. At most the base64
    # padding that belongs on that length is kept, and only when it sits on the same line.
    private def cut_at_width(joined : String, lines : Array(String), sig_at : Int32, need : Int32) : String?
      chars = 0
      pos = 0
      pad = b64_pad(need)
      lines.each do |line|
        content_end = pos + line.rstrip('=').bytesize
        from = pos > sig_at ? pos : sig_at
        if content_end > from
          before = chars
          after = before + (content_end - from)
          if before < need && need <= after
            data_at = from + (need - before)
            line_end = pos + line.bytesize
            eq = 0
            while eq < pad && data_at + eq < line_end && joined.byte_at(data_at + eq) == '='.ord
              eq += 1
            end
            return joined.byte_slice(0, data_at + eq)
          end
          chars = after
        end
        pos += line.bytesize
      end
      nil
    end

    # Unpadded base64url length of a signature that decodes to `bytes`.
    private def unpadded_chars(bytes : Int32) : Int32
      whole = bytes // 3 * 4
      case bytes % 3
      when 0 then whole
      when 1 then whole + 2
      else        whole + 3
      end
    end

    private def b64_pad(chars : Int32) : Int32
      case chars % 4
      when 2 then 2
      when 3 then 1
      else        0
      end
    end

    # RS/PS signatures are as wide as the key's modulus: 1024 to 4096 bits.
    RSA_SIGNATURE_BYTES = {128, 256, 384, 512}

    private def full_signature?(alg : String?, bytes : Int32) : Bool
      return false unless alg && (HMAC_DIGEST.has_key?(alg) || Asym.alg?(alg))
      (want = sig_width(alg)) ? bytes == want : RSA_SIGNATURE_BYTES.includes?(bytes)
    end

    # The `exp` claim of a JWS payload SEGMENT (the token's second part), or nil. Public for
    # `SessionRefresh`'s `jwt-exp` policy (#1233), which reads the expiry of a bound value.
    def claim_exp(payload_segment : String) : Int64?
      claim_i(payload_segment, "exp")
    end

    # --- internals ----------------------------------------------------------

    private def decode(tok : String) : String
      Decoder::Codecs.jwt_decode(tok.to_slice)
    rescue
      tok
    end

    # A short claims line: alg (from the header) and exp (from the payload, rendered
    # as a UTC timestamp). Deterministic — no "now" comparison. nil when nothing parses.
    #
    # A JWE gets its own line (alg/enc/kid, "encrypted"): its second segment is a wrapped
    # key, not claims, so reading `exp` out of it would print a number that means nothing.
    private def brief(tok : String) : String?
      if jwe = Jwe.parse(tok)
        return Jwe.brief(jwe)
      end
      parts = tok.split('.')
      return nil if parts.size < 2
      bits = [] of String
      if alg = claim_s(parts[0], "alg")
        bits << "alg #{alg}"
      end
      if exp = claim_i(parts[1], "exp")
        bits << "exp #{exp_time(exp)}"
      end
      bits.empty? ? nil : bits.join(" · ")
    end

    # Format a unix `exp` as a UTC date, falling back to the raw number when it's out
    # of Crystal's Time range — a crafted token can carry an absurd exp that would make
    # Time.unix raise (which, unguarded, would crash the render/CLI/MCP path).
    private def exp_time(exp : Int64) : String
      Time.unix(exp).to_s("%Y-%m-%d %H:%M:%SZ")
    rescue
      exp.to_s
    end

    # The string claim `key` of a base64url JSON segment, or nil when unreadable. Public for
    # the Decoder's `jwt-decode` alg:none warning and `token_alg`.
    def claim_s(seg : String, key : String) : String?
      RawJson.member(String.new(Base64.decode(seg)), key).try(&.as_s?)
    rescue
      nil
    end

    private def claim_i(seg : String, key : String) : Int64?
      # RFC 7519 NumericDate permits a non-integer value (sub-second precision), so `exp`
      # can arrive as a JSON float — take its integer part rather than dropping the claim.
      v = RawJson.member(String.new(Base64.decode(seg)), key)
      v.try(&.as_i64?) || v.try(&.as_f?).try(&.to_i64)
    rescue
      nil
    end

    # Header-value scan: Authorization (Bearer prefix stripped), DPoP proof, and each
    # Cookie / Set-Cookie name=value pair. `side` disambiguates the location label.
    private def scan_head(head : Bytes?, side : String, & : String, String ->)
      return unless head
      pfx = side == "response" ? "response " : "" # request headers are the common case → unprefixed
      String.new(head).each_line do |line|
        l = line.chomp
        break if l.empty? # end of the header block
        colon = l.index(':') || next
        name = l[0, colon].strip.downcase
        value = l[(colon + 1)..].strip
        case name
        when "authorization"
          # RFC 7235: the auth scheme is case-insensitive. Only "Bearer "/"bearer " were
          # stripped, so `BEARER` / mixed-case schemes left the whole value in place and
          # jwt? rejected it — tokens present on the wire were silently dropped from the
          # scan. A 7-char case-insensitive prefix match covers every spelling.
          tok = if value.size >= 7 && value[0, 7].compare("Bearer ", case_insensitive: true) == 0
                  value[7..]
                else
                  value
                end
          yield "#{pfx}Authorization", tok.strip
        when "dpop"
          yield "#{pfx}DPoP", value
        when "cookie", "set-cookie"
          label = name == "cookie" ? "Cookie" : "Set-Cookie"
          value.split(';').each do |part|
            k, sep, v = part.partition('=')
            yield "#{pfx}#{label} #{k.strip}", v.strip unless sep.empty?
          end
        end
      end
    end

    private def scan_query(target : String, & : String, String ->)
      idx = target.index('?') || return
      target[(idx + 1)..].split('&').each do |pair|
        k, sep, v = pair.partition('=')
        next if sep.empty?
        yield "query #{k}", (URI.decode_www_form(v) rescue v)
      end
    end

    private def scan_body(label : String, body : Bytes?, & : String, String ->)
      return unless body
      return if body.size > MAX_SCAN
      # SCAN_RE anchors on `eyJ`; a body without those 3 ASCII bytes can't match, so a cheap
      # raw-byte scan skips the whole-body `String.new(...).scrub` + regex for the vast majority
      # of flows (which carry no JWT). Equivalent: `eyJ` is ASCII, and scrub never alters ASCII
      # bytes nor synthesizes them, so its presence in the raw bytes == presence in the string.
      return unless contains_eyj?(body)
      Utf8.text(body).scan(SCAN_RE) { |m| yield label, m[0] }
    end

    # How many tokens could open in `value`: each one that is not a token costs `narrow` a raise.
    private def anchors(value : String) : Int32
      n = 0
      at = 0
      while at = value.byte_index("eyJ", at)
        n += 1
        at += 3
      end
      n
    end

    # Raw-byte search for the ASCII sequence `eyJ` (0x65 0x79 0x4a) — the JWT header anchor.
    private def contains_eyj?(body : Bytes) : Bool
      n = body.size
      return false if n < 3
      last = n - 3
      i = 0
      while i <= last
        if body.unsafe_fetch(i) == 0x65_u8 && body.unsafe_fetch(i + 1) == 0x79_u8 && body.unsafe_fetch(i + 2) == 0x4a_u8
          return true
        end
        i += 1
      end
      false
    end
  end
end
