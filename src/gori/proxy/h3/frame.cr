module Gori::Proxy::H3
  # A QUIC variable-length integer (RFC 9000 §16): the top two bits of the first byte say
  # whether 1, 2, 4 or 8 bytes follow, the rest is the value, big-endian.
  #
  # The encoding is not canonical — 5 may be written in one byte or padded out to eight —
  # and RFC 9114 does not ask a receiver to mind. `write` therefore takes the width as an
  # argument, so a hand-built frame can carry an over-long length on purpose (P7).
  module Varint
    MAX = (1_u64 << 62) - 1

    class Error < Exception
    end

    def self.size(value : UInt64) : Int32
      if value < 0x40
        1
      elsif value < 0x4000
        2
      elsif value < 0x4000_0000
        4
      elsif value <= MAX
        8
      else
        raise Error.new("#{value} does not fit a QUIC varint (62 bits)")
      end
    end

    def self.write(io : IO, value : UInt64, width : Int32? = nil) : Nil
      least = size(value)
      n = width || least
      raise Error.new("a varint is 1, 2, 4 or 8 bytes wide, not #{n}") unless n.in?(1, 2, 4, 8)
      raise Error.new("#{value} needs #{least} bytes, not #{n}") if n < least
      prefix = {1 => 0x00_u8, 2 => 0x40_u8, 4 => 0x80_u8, 8 => 0xc0_u8}[n]
      (n - 1).downto(0) do |i|
        byte = ((value >> (8 * i)) & 0xff).to_u8
        byte |= prefix if i == n - 1
        io.write_byte(byte)
      end
    end

    def self.encode(value : UInt64, width : Int32? = nil) : Bytes
      io = IO::Memory.new(8)
      write(io, value, width)
      io.to_slice
    end

    # Decode one varint at `pos`. Returns the value and how many bytes it took, or nil when
    # `bytes` ends before the varint does.
    def self.decode(bytes : Bytes, pos : Int32 = 0) : {UInt64, Int32}?
      return nil if pos >= bytes.size
      first = bytes[pos]
      n = 1 << (first >> 6)
      return nil if pos + n > bytes.size
      value = (first & 0x3f).to_u64
      1.upto(n - 1) { |i| value = (value << 8) | bytes[pos + i] }
      {value, n}
    end

    # Read one varint from `io`. nil when `io` is at EOF before the first byte; a varint cut
    # off part-way raises, because that is a truncated stream and not an ended one.
    def self.read(io : IO) : UInt64?
      first = io.read_byte || return nil
      n = 1 << (first >> 6)
      value = (first & 0x3f).to_u64
      (n - 1).times do
        byte = io.read_byte || raise IO::EOFError.new("stream ended inside a varint")
        value = (value << 8) | byte
      end
      value
    end
  end

  # HTTP/3 error codes (RFC 9114 §8.1), carried by RESET_STREAM, STOP_SENDING and an
  # application CONNECTION_CLOSE.
  module Code
    NO_ERROR               = 0x0100_u64
    GENERAL_PROTOCOL_ERROR = 0x0101_u64
    INTERNAL_ERROR         = 0x0102_u64
    STREAM_CREATION_ERROR  = 0x0103_u64
    CLOSED_CRITICAL_STREAM = 0x0104_u64
    FRAME_UNEXPECTED       = 0x0105_u64
    FRAME_ERROR            = 0x0106_u64
    EXCESSIVE_LOAD         = 0x0107_u64
    ID_ERROR               = 0x0108_u64
    SETTINGS_ERROR         = 0x0109_u64
    MISSING_SETTINGS       = 0x010a_u64
    REQUEST_REJECTED       = 0x010b_u64
    REQUEST_CANCELLED      = 0x010c_u64
    REQUEST_INCOMPLETE     = 0x010d_u64
    MESSAGE_ERROR          = 0x010e_u64
    CONNECT_ERROR          = 0x010f_u64
    VERSION_FALLBACK       = 0x0110_u64
  end

  # An HTTP/3-level failure on a connection or one request stream.
  class Error < IO::Error
    getter code : UInt64

    def initialize(message : String, @code : UInt64 = Code::GENERAL_PROTOCOL_ERROR)
      super(message)
    end
  end

  # HTTP/3 frames (RFC 9114 §7): `Type (i), Length (i), Payload (..)`.
  #
  # gori writes and reads these itself rather than through `nghttp3_conn`, for the reason its
  # HTTP/2 framing is its own: the library validates the messages it carries and gives no way
  # to switch that off (`quic/lib.cr`). Everything here is byte-exact and judges nothing —
  # the layer above decides what a frame on the wrong stream means.
  module Frame
    DATA         = 0x00_u64
    HEADERS      = 0x01_u64
    CANCEL_PUSH  = 0x03_u64
    SETTINGS     = 0x04_u64
    PUSH_PROMISE = 0x05_u64
    GOAWAY       = 0x07_u64
    MAX_PUSH_ID  = 0x0d_u64

    # HTTP/2 frame types with no HTTP/3 meaning. Receiving one is H3_FRAME_UNEXPECTED
    # (RFC 9114 §7.2.8): they are reserved precisely so a confused peer is caught.
    H2_ONLY = {0x02_u64 => "PRIORITY", 0x06_u64 => "PING", 0x08_u64 => "WINDOW_UPDATE", 0x09_u64 => "CONTINUATION"}

    NAMES = {
      DATA => "DATA", HEADERS => "HEADERS", CANCEL_PUSH => "CANCEL_PUSH", SETTINGS => "SETTINGS",
      PUSH_PROMISE => "PUSH_PROMISE", GOAWAY => "GOAWAY", MAX_PUSH_ID => "MAX_PUSH_ID",
    }

    def self.name(type : UInt64) : String
      NAMES[type]? || H2_ONLY[type]? || (grease?(type) ? "GREASE(0x#{type.to_s(16)})" : "0x#{type.to_s(16)}")
    end

    # `0x1f * N + 0x21`: types reserved so that implementations exercise "ignore what you do
    # not know" (RFC 9114 §7.2.8). The same formula reserves stream types and setting ids.
    def self.grease?(type : UInt64) : Bool
      type >= 0x21 && (type - 0x21) % 0x1f == 0
    end

    def self.header(type : UInt64, length : UInt64) : Bytes
      io = IO::Memory.new(16)
      Varint.write(io, type)
      Varint.write(io, length)
      io.to_slice
    end

    def self.encode(type : UInt64, payload : Bytes) : Bytes
      io = IO::Memory.new(payload.size + 16)
      Varint.write(io, type)
      Varint.write(io, payload.size.to_u64)
      io.write(payload)
      io.to_slice
    end

    # A frame whose payload is one varint: GOAWAY, MAX_PUSH_ID, CANCEL_PUSH.
    def self.encode_id(type : UInt64, id : UInt64) : Bytes
      encode(type, Varint.encode(id))
    end

    def self.decode_id(payload : Bytes) : UInt64?
      value, used = Varint.decode(payload) || return nil
      used == payload.size ? value : nil
    end
  end

  # Unidirectional stream types (RFC 9114 §6.2, RFC 9204 §4.2): the first varint on the stream.
  module StreamType
    CONTROL       = 0x00_u64
    PUSH          = 0x01_u64
    QPACK_ENCODER = 0x02_u64
    QPACK_DECODER = 0x03_u64

    def self.name(type : UInt64) : String
      case type
      when CONTROL       then "control"
      when PUSH          then "push"
      when QPACK_ENCODER then "QPACK encoder"
      when QPACK_DECODER then "QPACK decoder"
      else                    Frame.grease?(type) ? "GREASE(0x#{type.to_s(16)})" : "0x#{type.to_s(16)}"
      end
    end
  end

  # The SETTINGS frame's payload: `(Identifier (i), Value (i))*` (RFC 9114 §7.2.4).
  #
  # Kept as an ordered list of pairs, never a hash: order and repetition are on the wire, a
  # repeated identifier is an error the peer is meant to notice, and an operator sending one
  # is testing exactly that.
  module Settings
    QPACK_MAX_TABLE_CAPACITY = 0x01_u64
    MAX_FIELD_SECTION_SIZE   = 0x06_u64
    QPACK_BLOCKED_STREAMS    = 0x07_u64
    # RFC 9220: extended CONNECT (WebSocket over HTTP/3).
    ENABLE_CONNECT_PROTOCOL = 0x08_u64
    # RFC 9297.
    H3_DATAGRAM = 0x33_u64

    # Identifiers HTTP/2 defined that HTTP/3 forbids (RFC 9114 §7.2.4.1): H3_SETTINGS_ERROR.
    H2_ONLY = {0x00_u64, 0x02_u64, 0x03_u64, 0x04_u64, 0x05_u64}

    NAMES = {
      QPACK_MAX_TABLE_CAPACITY => "QPACK_MAX_TABLE_CAPACITY",
      MAX_FIELD_SECTION_SIZE   => "MAX_FIELD_SECTION_SIZE",
      QPACK_BLOCKED_STREAMS    => "QPACK_BLOCKED_STREAMS",
      ENABLE_CONNECT_PROTOCOL  => "ENABLE_CONNECT_PROTOCOL",
      H3_DATAGRAM              => "H3_DATAGRAM",
    }

    alias Pairs = Array({UInt64, UInt64})

    def self.name(id : UInt64) : String
      NAMES[id]? || (Frame.grease?(id) ? "GREASE(0x#{id.to_s(16)})" : "0x#{id.to_s(16)}")
    end

    def self.encode(pairs : Pairs) : Bytes
      io = IO::Memory.new(pairs.size * 4)
      pairs.each do |(id, value)|
        Varint.write(io, id)
        Varint.write(io, value)
      end
      io.to_slice
    end

    # nil when the payload does not divide into whole pairs.
    def self.decode(payload : Bytes) : Pairs?
      pairs = Pairs.new
      pos = 0
      while pos < payload.size
        id, used = Varint.decode(payload, pos) || return nil
        pos += used
        value, used = Varint.decode(payload, pos) || return nil
        pos += used
        pairs << {id, value}
      end
      pairs
    end

    def self.value(pairs : Pairs, id : UInt64) : UInt64?
      pairs.find { |(key, _)| key == id }.try(&.[1])
    end
  end
end
