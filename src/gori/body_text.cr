require "./ascii_bytes"
require "./media_type"
require "./proxy/codec/content_decode"

module Gori
  # How a search reads a stored body. gori keeps wire bytes (P7), so a body may be compressed or
  # cut up by chunk-size lines, and the words in it are only there once that is undone. One rule
  # for everything that has to agree about it: the signatures (`Store::BodySignature`) and the SQL
  # function that settles a match (`Store::BodyMatchFn`). Changing what this reads makes every
  # stored signature stale, so it needs a migration that empties `body_signatures.sig`.
  module BodyText
    # Decoded bytes read per body. A capture is capped at `Settings.capture_max` (2 MiB unless
    # raised) but a decompression bomb is not, and a query decodes on the event loop.
    DECODE_MAX = 8 * 1024 * 1024

    # `entity` is the body as its reader sees it. `extra` is what it leaves out and a search must
    # still look at: the wire form of a chunked body, or the bytes after a compressed one's last
    # chunk (a smuggled request). `opaque` marks an entity still under a coding gori cannot undo,
    # `capped` one that a larger `max` would read more of.
    record Reading, entity : Bytes, extra : Bytes? = nil, opaque : Bool = false, capped : Bool = false

    def self.read(head : Bytes, body : Bytes, max : Int32 = DECODE_MAX) : Reading
      codec = Proxy::Codec::ContentDecode
      return Reading.new(body) unless codec.head_has_encoding?(head)
      if codec.declared_codings(head).empty?
        plain = codec.unframed(head, body)
        return plain.to_unsafe == body.to_unsafe ? Reading.new(body) : Reading.new(plain, body)
      end
      decoded, note, _ = codec.decode_full(head, body, max)
      Reading.new(decoded || body, codec.chunked_tail(head, body).try(&.bytes), codec.coding_left?(note),
        codec.stopped_at_cap?(note))
    end

    # Is this a body someone could read? Judged by its bytes only where the declared type says it
    # is not one, so a `.env` or a `.git/config` served as `application/octet-stream` counts, and
    # so does markup behind an `image/png`. An undeclared type is always read.
    def self.text?(reading : Reading, content_type : String?) : Bool
      return !binary_bytes?(reading.entity) if reading.opaque
      !binary_type?(content_type) || !binary_bytes?(reading.entity)
    end

    BINARY_FAMILIES = {"image/", "video/", "audio/", "font/"}
    BINARY_WORDS    = {"octet-stream", "pdf", "zip", "protobuf", "grpc", "wasm", "msgpack", "cbor", "dns-message",
                       "font", "x-tar", "x-rar", "x-7z", "java-archive", "officedocument", "vnd.ms-", "x-shockwave"}

    def self.binary_type?(content_type : String?) : Bool
      type = MediaType.essence(content_type) || return false
      return false if type.ends_with?("+xml") || type.includes?("json")
      BINARY_FAMILIES.any? { |family| type.starts_with?(family) } || BINARY_WORDS.any? { |word| type.includes?(word) }
    end

    SNIFF_BYTES = 1024

    # A NUL, or more than 1 byte in 50 a control character no text uses. High bytes are not
    # counted: a legacy charset (EUC-KR, Shift_JIS) is made of them and is still text.
    def self.binary_bytes?(bytes : Bytes) : Bool
      return true if bytes.size >= 5 && bytes[0, 5] == "%PDF-".to_slice # readable syntax around compressed streams
      sample = bytes[0, Math.min(bytes.size, SNIFF_BYTES)]
      controls = 0
      sample.each do |b|
        return true if b == 0
        controls += 1 if (b < 0x20 && !(0x08 <= b <= 0x0d) && b != 0x1b) || b == 0x7f
      end
      controls * 50 > sample.size
    end
  end
end
