require "base64"

module Gori
  # Which client sent a captured flow, as the client itself names it: the USERNAME of the Basic
  # proxy credential it presents to gori (`HTTPS_PROXY=http://<tag>:x@127.0.0.1:8070`). A host
  # that starts several agents or scripts against one capture gives each its own tag, and every
  # flow that client sends — absolute-form HTTP, and every request inside a CONNECT tunnel, h1,
  # h2 or a WebSocket upgrade — is stored with it (`flow_clients`, V55; QL `client:`).
  #
  # The credential is gori's to consume, not the origin's: `Proxy-Authorization` is addressed to
  # the proxy that receives it (RFC 9110 §11.7.2), so a Basic one is removed from the request
  # before it is forwarded OR recorded. The password half is never read past the colon and never
  # stored or logged — a host passes anything there (`x`), and gori asks for none.
  #
  # The tag is bounded and plain on purpose. It lands in a column every History page reads, in
  # QL, and in machine output, so a client must not be able to put a control byte, a delimiter or
  # a megabyte there. A username outside `VALID` is not stored at all (the flow is untagged and
  # the credential is still consumed); it is never repaired into something the client did not send.
  module ClientTag
    MAX   = 64
    VALID = /\A[A-Za-z0-9][A-Za-z0-9._-]*\z/

    # Whether a `Proxy-Authorization` value is a Basic credential, which is the only scheme gori
    # consumes. Any other scheme (Negotiate, Digest, a token) is left in the request untouched,
    # exactly as before this existed.
    def self.basic?(value : String) : Bool
      v = value.lstrip
      v.size >= 6 && v[0, 5].compare("Basic", case_insensitive: true) == 0 && v[5].ascii_whitespace?
    end

    # The tag a Basic `Proxy-Authorization` value names, or nil when it is not Basic, does not
    # decode, or names a username outside `VALID`/`MAX`.
    def self.from_basic(value : String) : String?
      return nil unless basic?(value)
      encoded = value.lstrip[6..].strip
      return nil if encoded.empty? || encoded.size > 1024 # a tag and any password a client sends
      decoded = Base64.decode(encoded)
      colon = decoded.index(':'.ord.to_u8) || decoded.size
      username = String.new(decoded[0, colon])
      valid?(username) ? username : nil
    rescue Base64::Error | ArgumentError
      nil
    end

    def self.valid?(tag : String) : Bool
      tag.size <= MAX && tag.valid_encoding? && VALID.matches?(tag)
    end
  end
end
