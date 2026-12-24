require "../grow_read"
require "../socket_tuning"

module Gori::Proxy::H2
  # Pure, byte-exact HTTP/2 framing (sans-IO), mirroring the h1 codec's stance:
  # the raw payload bytes ARE the truth (P7); per-type interpretation (HPACK,
  # DATA assembly) is layered above. We never reject unknown frame types — the
  # `type` is kept as a raw octet so extensions/garbage forward verbatim.
  #
  # Wire layout (RFC 7540 §4.1): a 9-octet header
  #   Length (24) | Type (8) | Flags (8) | R (1) + Stream Identifier (31)
  # followed by `Length` payload octets.
  module Frame
    # The client connection preface (RFC 7540 §3.5): sent once, before any frame,
    # right after the h2 ALPN handshake. A SETTINGS frame follows it.
    PREFACE = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n".to_slice # 24 octets

    # How few bytes of PREFACE are still enough to decide. Four is `"PRI "` — the method plus its
    # delimiter, which is the discriminating part; below that a buffer holding only `"P"` decides
    # nothing, and `"PR"` still admits `PROPFIND`.
    PREFACE_FLOOR = 4

    # Does this connection open with the HTTP/2 client preface (RFC 9113 §3.4)? nil, or fewer
    # than PREFACE_FLOOR bytes, is not a yes.
    #
    # The FLOOR is the whole point, and it is why this is not a first-byte test. `0x50` also
    # opens `POST`, `PUT`, `PATCH` and `PROPFIND`, so a first-byte branch diverts every form
    # submission into the h2 relay, where it dies at `read_preface` with the connection already
    # committed and the origin already dialled. That was true of the LISTENER routing this was
    # written for (`Server#serve_reverse`, `#serve_transparent`) and it is equally true inside a
    # CONNECT tunnel (`ClientConn#handle_connect`) — the assumption that a tunnel carries only a
    # ClientHello or a preface is exactly what #755 refutes. One home, so the two cannot drift.
    #
    # Compares only what the caller HAS: a listener passes the whole `peek` buffer, the CONNECT
    # path passes the four octets it read back. Either way a true answer means the rest of the
    # preface is still ahead of `read_preface`.
    def self.preface_prefix?(peeked : Bytes?) : Bool
      return false unless peeked
      n = Math.min(peeked.size, PREFACE.size)
      return false if n < PREFACE_FLOOR
      peeked[0, n] == PREFACE[0, n]
    end

    HEADER_SIZE = 9

    # The largest value the 24-bit frame length field can hold (RFC 7540 §4.1) — the
    # inherent hard ceiling on one frame's payload, so `read`'s default never rejects a
    # well-formed frame (a relay must forward whatever the peer legally sends). It was
    # `16 * 1024 * 1024` (= 1<<24), one MORE than any 24-bit length, so the `len > max_payload`
    # guard could never fire; naming the true maximum makes the guard honest and lets a caller
    # that wants a tighter cap pass a smaller `max_payload` to `read` and have it bite.
    MAX_PAYLOAD = (1 << 24) - 1

    # What holding one frame for later costs beside its payload: every buffer that keeps frames
    # charges it. A ceiling that counts payload alone lets a peer fill the buffer for nothing,
    # nine wire octets at a time, with frames that carry none.
    HELD_OVERHEAD = 64

    enum Type : UInt8
      Data         = 0x0
      Headers      = 0x1
      Priority     = 0x2
      RstStream    = 0x3
      Settings     = 0x4
      PushPromise  = 0x5
      Ping         = 0x6
      Goaway       = 0x7
      WindowUpdate = 0x8
      Continuation = 0x9
    end

    # Flag bits. END_STREAM and ACK share bit 0x1 (meaning is per frame type);
    # callers pick the right predicate for the frame they hold.
    END_STREAM  =  0x1_u8
    ACK         =  0x1_u8
    END_HEADERS =  0x4_u8
    PADDED      =  0x8_u8
    PRIORITY    = 0x20_u8

    # One parsed frame. `payload` excludes the 9-octet header (the raw octets of
    # the frame body, P7). `type` is the raw octet so unknown types round-trip.
    struct Header
      getter type : UInt8
      getter flags : UInt8
      getter stream_id : UInt32
      getter payload : Bytes
      # The full wire octets (header + payload) for frames READ off the wire —
      # `payload` is a non-copying view into it. Lets the relay forward the frame
      # without a second allocation + memcpy (to_bytes). nil for SYNTHETIC frames
      # (the repeater engine builds Headers with no wire buffer).
      getter raw : Bytes?

      def initialize(@type : UInt8, @flags : UInt8, @stream_id : UInt32, @payload : Bytes, @raw : Bytes? = nil)
      end

      # Wire octets to forward: the original bytes when read off the wire (no
      # re-serialization, byte-exact incl. the reserved stream-id bit), else
      # to_bytes for a synthetic frame.
      def wire_bytes : Bytes
        @raw || to_bytes
      end

      # The known frame type, or nil for an extension/unknown type octet.
      def frame_type : Type?
        Type.from_value?(type)
      end

      def end_stream? : Bool
        flags.bits_set?(END_STREAM)
      end

      def ack? : Bool
        flags.bits_set?(ACK)
      end

      def end_headers? : Bool
        flags.bits_set?(END_HEADERS)
      end

      def padded? : Bool
        flags.bits_set?(PADDED)
      end

      def priority? : Bool
        flags.bits_set?(PRIORITY)
      end

      # Serialize back to wire octets (header + payload), byte-exact.
      def to_bytes : Bytes
        len = payload.size
        buf = Bytes.new(HEADER_SIZE + len)
        buf[0] = ((len >> 16) & 0xff).to_u8
        buf[1] = ((len >> 8) & 0xff).to_u8
        buf[2] = (len & 0xff).to_u8
        buf[3] = type
        buf[4] = flags
        # Reserved top bit cleared.
        IO::ByteFormat::BigEndian.encode(stream_id & 0x7fffffff_u32, buf[5, 4])
        payload.copy_to(buf + HEADER_SIZE) if len > 0
        buf
      end
    end

    # Reads one frame from `io`. Returns nil on a clean EOF before any header
    # byte (peer closed). Raises Gori::Error on a truncated frame or a length
    # exceeding `max_payload` (malformed / abusive).
    def self.read(io : IO, max_payload : Int32 = MAX_PAYLOAD) : Header?
      # The 9-byte frame header reads into a STACK buffer — this runs once per h2 frame
      # (every DATA/HEADERS/WINDOW_UPDATE/PING/SETTINGS, both directions), so a heap
      # `Bytes.new(9)` per frame was pure GC churn on the shared single thread. The
      # contiguous `buf` (header + payload, forwarded verbatim as wire_bytes) is still the
      # one unavoidable allocation; the header's 9 bytes are copied into its front below.
      header = uninitialized UInt8[HEADER_SIZE]
      hslice = header.to_slice
      first = io.read(hslice)
      return nil if first == 0 # clean EOF at a frame boundary
      read_exact(io, hslice + first) if first < HEADER_SIZE

      len = (header[0].to_i32 << 16) | (header[1].to_i32 << 8) | header[2].to_i32
      raise Gori::Error.new("h2 frame too large: #{len}") if len > max_payload
      type = header[3]
      flags = header[4]
      stream_id = IO::ByteFormat::BigEndian.decode(UInt32, hslice[5, 4]) & 0x7fffffff_u32

      # One contiguous buffer holds header + payload so the relay can forward the
      # frame verbatim (wire_bytes) without a second alloc + payload memcpy.
      # `payload` is a view into it. `GrowRead`, because `len` is only the peer's claim:
      # sized from the header alone, ten bytes and a stall held 16 MiB per connection.
      buf = GrowRead.read?(io, hslice, len) || raise Gori::Error.new("h2: unexpected EOF mid-frame")
      Header.new(type, flags, stream_id, buf[HEADER_SIZE, len], buf)
    end

    # A read that ran out of time inside a frame. What follows on the connection is the rest of
    # that frame, not the next one, so nothing more can be read from it.
    class TornError < IO::TimeoutError
    end

    # `read` with an absolute end, for a caller waiting on a peer it does not trust: the
    # socket's own timeout starts again with every read, so a frame sent a byte at a time held
    # the caller for as long as the peer liked. Raises `IO::TimeoutError` when the time runs out
    # between frames and `TornError` when either clock does inside one. The proxy's relays pass
    # no deadline and never come here.
    def self.read(io : IO, max_payload : Int32 = MAX_PAYLOAD, *, deadline : Time::Instant) : Header?
      timed = TimedIO.new(io, deadline)
      begin
        read(timed, max_payload)
      rescue ex : IO::TimeoutError
        raise timed.started? ? TornError.new("h2: the peer stopped part-way through a frame") : ex
      ensure
        timed.restore
      end
    end

    # Reads from `io` with its socket's timeout cut down to what is left until `deadline`.
    private class TimedIO < IO
      getter? started = false

      def initialize(@io : IO, @deadline : Time::Instant)
        @sock = SocketTuning.underlying_socket(@io).as(::Socket?)
        @idle = @sock.try(&.read_timeout).as(Time::Span?)
      end

      def read(slice : Bytes) : Int32
        left = @deadline - Time.instant
        raise IO::TimeoutError.new("h2: no frame before the deadline") if left <= Time::Span.zero
        idle = @idle
        @sock.try(&.read_timeout = idle && idle < left ? idle : left)
        n = @io.read(slice)
        @started = true if n > 0
        n
      end

      def write(slice : Bytes) : Nil
        raise IO::Error.new("TimedIO is read-only")
      end

      def restore : Nil
        @sock.try(&.read_timeout = @idle)
      end
    end

    # Reads the 24-octet client preface from `io`, returning the exact bytes.
    # Raises if the stream does not begin with the expected preface.
    def self.read_preface(io : IO) : Bytes
      buf = Bytes.new(PREFACE.size)
      read_exact(io, buf)
      raise Gori::Error.new("bad h2 client preface") unless buf == PREFACE
      buf
    end

    # Fills `buf` completely or raises on EOF mid-frame (a truncated frame is a
    # protocol error, unlike a clean boundary EOF).
    private def self.read_exact(io : IO, buf : Bytes) : Nil
      io.read_fully?(buf) || raise Gori::Error.new("h2: unexpected EOF mid-frame")
    end
  end
end
