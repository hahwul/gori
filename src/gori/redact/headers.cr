require "../redact"

module Gori
  module Redact
    # Header names whose VALUES carry credentials or session material — the ONE list behind
    # every header `[REDACTED]` in the tree: MCP's read tools, `gori run history --format
    # json`, `gori run evidence show` and the SARIF issues export (#1191). Kept here rather
    # than in `MCP::Serialize` so a core exporter can ask without depending on a surface.
    #
    # A different axis from the body `Profile`s in redact.cr: those are operator-configured
    # and match structure; this is fixed and matches a field NAME.
    SENSITIVE_HEADERS = {"authorization", "proxy-authorization", "cookie", "set-cookie",
                         "x-api-key", "api-key", "x-auth-token", "x-amz-security-token"}

    # What a withheld value prints as when it carries no tag, and how one that does begins.
    PLACEHOLDER = "[REDACTED]"
    TAGGED      = "[REDACTED:"

    # Finds or makes the tag key the first time a mask needs it (`Settings.arm_header_tags`, set by
    # `CLI.run`), and is asked once. Without a key the masks carry no tag.
    class_property mint : Proc(Nil)? = nil

    # One withheld header value: `[REDACTED:<tag>]`, the placeholder body redaction writes, so a
    # reader can tell two users' cookies apart and see one token come back without being shown
    # either. Trimmed first, because some callers hold the raw line and some the parsed value, and
    # both have to give one value one tag.
    #
    # No tag for a value that is not valid UTF-8: some callers hold it scrubbed, where two
    # different values can read the same. A value that already is a mask stays as it is: a tag of a
    # tag would match nothing.
    def self.mask(value : String) : String
      return PLACEHOLDER if !value.valid_encoding? || value.includes?(Char::REPLACEMENT)
      value = value.strip
      return value if mask?(value)
      if salt.empty? && (ask = mint)
        self.mint = nil
        ask.call
      end
      salt.empty? ? PLACEHOLDER : placeholder(value)
    end

    private def self.mask?(value : String) : Bool
      return true if value == PLACEHOLDER
      return false unless value.bytesize == TAGGED.bytesize + TAG_HEX + 1
      value.starts_with?(TAGGED) && value.ends_with?(']') &&
        value.byte_slice(TAGGED.bytesize, TAG_HEX).each_char.all?(&.hex?)
    end

    # Whether text holds gori's mask, with a tag or without.
    def self.holds_mask?(text : String) : Bool
      text.includes?(PLACEHOLDER) || text.includes?(TAGGED)
    end

    # The sensitive headers of `head` that hold the placeholder where a value belongs, one entry
    # a line: a masked read written back.
    def self.placeholder_headers(head : String) : Array(String)
      return [] of String unless holds_mask?(head)
      sensitive_values(head).select { |(_, value)| holds_mask?(value) }.map(&.[0].downcase)
    end

    # The sensitive headers of `head` that hold a value of their own.
    def self.valued_headers(head : String) : Array(String)
      sensitive_values(head).reject { |(_, value)| value.blank? || holds_mask?(value) }
        .map(&.[0].downcase).uniq!
    end

    private def self.sensitive_values(head : String) : Array({String, String})
      found = [] of {String, String}
      head.each_line do |line|
        break if line.empty?
        name, colon, value = line.partition(':')
        found << {name.strip, value} if !colon.empty? && sensitive_header?(name)
      end
      found
    end

    def self.sensitive_header?(name : String) : Bool
      SENSITIVE_HEADERS.includes?(name.strip.downcase)
    end

    # A credential field in place of the request line can also have its value
    # stored as the method, target or HTTP version.
    def self.credential_start_line?(head : Bytes, *projections : String) : Bool
      return true if credential_start_line?(head)
      # A strict HTTP/1 start-line token can itself contain a bare CR or LF and
      # a credential header. Only suppress columns which picked up such a line.
      projections.each do |value|
        next unless value.includes?('\r') || value.includes?('\n')
        value.scrub.split(/[\r\n]/) { |line| return true if credential_start_line?(line.to_slice) }
      end
      false
    end

    def self.credential_start_line?(head : Bytes) : Bool
      stop = head.index(&.in?(0x3a_u8, 0x0d_u8, 0x0a_u8))
      !!(stop && head[stop] == 0x3a_u8 && sensitive_header?(String.new(head[0, stop]).scrub))
    end

    # Project just the header lines, preserving line endings, public fields and any body.
    # A clipped sensitive field cannot safely identify even a Set-Cookie attribute, and the tag of
    # half a value would say it differs from the whole one.
    def self.redact_head(text : String, include_sensitive : Bool = false, *, truncated : Bool = false) : String
      redact_head_with_status(text, include_sensitive, truncated: truncated)[0]
    end

    # SARIF records whether it withheld a field, even when the parser would treat
    # the malformed line as a continuation or a reason phrase.
    def self.redact_head_with_status(text : String, include_sensitive : Bool, *, truncated : Bool = false) : {String, Bool}
      return {text, false} if include_sensitive || !text.includes?(':')
      bytes = text.to_slice
      buffer = IO::Memory.new(bytes.size)
      pos = 0
      sensitive_continuation = false
      redacted = false
      while pos < bytes.size
        stop = pos
        while stop < bytes.size && !bytes[stop].in?(0x0a_u8, 0x0d_u8)
          stop += 1
        end
        if stop == pos
          buffer.write(bytes[pos..]) # first empty line ends the header block
          break
        end
        line = bytes[pos, stop - pos]
        sensitive_continuation = write_header_line(buffer, line, sensitive_continuation, truncated && stop == bytes.size)
        redacted ||= sensitive_continuation
        pos = stop
        if pos < bytes.size
          pos += 1
          pos += 1 if bytes[stop] == 0x0d_u8 && bytes[pos]? == 0x0a_u8
          buffer.write(bytes[stop, pos - stop])
        end
      end
      {String.new(buffer.to_slice), redacted}
    end

    private def self.write_header_line(buffer : IO, line : Bytes, sensitive_continuation : Bool, truncated : Bool) : Bool
      if sensitive_continuation && line[0].in?(0x20_u8, 0x09_u8)
        indent = 0
        while indent < line.size && line[indent].in?(0x20_u8, 0x09_u8)
          indent += 1
        end
        buffer.write(line[0, indent])
        buffer << (truncated ? PLACEHOLDER : mask(String.new(line[indent..])))
        return true
      end
      # A malformed head can start directly with a credential field.
      if colon = line.index(0x3a_u8)
        name = String.new(line[0, colon]).scrub
        if sensitive_header?(name)
          buffer.write(line[0, colon])
          buffer << ": " << (truncated ? PLACEHOLDER : redacted_value(name, String.new(line[colon + 1..]).scrub.strip))
          return true
        end
      end
      buffer.write(line)
      false
    end

    # The attributes a Set-Cookie may carry (RFC 6265 §4.1, plus Partitioned and Priority).
    COOKIE_ATTRIBUTES = {"path", "domain", "expires", "max-age", "secure", "httponly", "samesite",
                         "partitioned", "priority"}

    # What a sensitive header's value prints as: one `mask`, except a Set-Cookie keeps its
    # cookie name and its attributes: whether a cookie is `HttpOnly`, `Secure` or `SameSite` is
    # what a tester reads it for, and only the value is session material. An agent shown
    # `Set-Cookie: [REDACTED]` fetched flow after flow and still could not say which cookies
    # lacked HttpOnly. Allowlisted, not just "everything after the first `;`": a segment that is
    # not a known attribute, or an attribute value holding `=` (a comma-folded second cookie,
    # `a=1; Path=/, b=2`), is redacted too.
    def self.redacted_value(name : String, value : String) : String
      return mask(value) unless name.strip.downcase == "set-cookie"
      first, *attrs = value.split(';')
      cookie, eq, secret = first.partition('=')
      parts = [eq.empty? ? mask(first) : "#{cookie.strip}=#{mask(secret)}"]
      attrs.each do |seg|
        attr, aeq, avalue = seg.strip.partition('=')
        parts << if !COOKIE_ATTRIBUTES.includes?(attr.downcase)
          mask(seg)
        elsif aeq.empty?
          attr
        elsif avalue.includes?('=')
          "#{attr}=#{mask(avalue)}"
        else
          "#{attr}=#{avalue}"
        end
      end
      parts.join("; ")
    end
  end
end
