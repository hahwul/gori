require "../quic/lib"
require "../quic/error"
require "../h2/hpack"

{% unless flag?(:without_http3) %}
  module Gori::Proxy::H3
    # QPACK (RFC 9204) over nghttp3's codec. This is the one part of nghttp3 gori uses
    # (`quic/lib.cr` says why), and the codec is exactly as neutral as HPACK is: it turns a
    # list of name/value pairs into bytes and back and has no opinion on what the pairs say.
    # An uppercase name, a pseudo-header after a regular field, a `content-length` twice —
    # all encode, all decode, in order (P7).
    #
    # A field is `H2::HPACK::Field`: HTTP/3 kept HTTP/2's field model (name, value, and the
    # "never index this" bit of RFC 9204 §4.5.4), so the head projection and the rewrite
    # path take either without knowing which.
    #
    # ## Limits that are nghttp3's, not gori's
    #
    # nghttp3 refuses to decode a field name longer than 256 bytes or a value longer than
    # 64 KiB (`NGHTTP3_ERR_QPACK_HEADER_TOO_LARGE`). Such a field section fails as a
    # decompression error; there is no switch for it.
    module Qpack
      alias Field = H2::HPACK::Field

      class Error < Exception
        # The HTTP/3 connection error this is (RFC 9204 §6).
        getter code : UInt64

        def initialize(message : String, @code : UInt64 = DECOMPRESSION_FAILED)
          super(message)
        end
      end

      DECOMPRESSION_FAILED = 0x0200_u64
      ENCODER_STREAM_ERROR = 0x0201_u64
      DECODER_STREAM_ERROR = 0x0202_u64

      # The compressing half.
      #
      # With a table capacity of 0 (the default) it emits static-table references and
      # literals only: every field section stands alone, nothing is ever written to the
      # encoder stream, and the same fields always encode to the same bytes — which is what
      # a tool that replays and diffs requests wants. A non-zero capacity turns the dynamic
      # table on, bounded by what the peer's SETTINGS allow (`configure`).
      class Encoder
        @handle : LibNghttp3::Encoder

        def initialize(@max_table_capacity : UInt64 = 0_u64)
          rv = LibNghttp3.qpack_encoder_new(out handle, @max_table_capacity, LibNghttp3.mem_default)
          raise Error.new("nghttp3_qpack_encoder_new: #{Qpack.strerror(rv)}") unless rv == 0
          @handle = handle
        end

        def finalize
          LibNghttp3.qpack_encoder_del(@handle)
        end

        # Apply the peer's SETTINGS_QPACK_MAX_TABLE_CAPACITY and SETTINGS_QPACK_BLOCKED_STREAMS:
        # an encoder may use no more of either than the decoder at the other end offered.
        def configure(peer_capacity : UInt64, peer_blocked_streams : UInt64) : Nil
          LibNghttp3.qpack_encoder_set_max_dtable_capacity(@handle, Math.min(@max_table_capacity, peer_capacity))
          LibNghttp3.qpack_encoder_set_max_blocked_streams(@handle, Math.min(peer_blocked_streams, 1024_u64))
        end

        # Encode one field section for the request stream `stream_id`. Returns the encoded
        # section (prefix and field lines, the HEADERS frame's payload) and whatever must be
        # written to the QPACK encoder stream first — empty unless the dynamic table is on.
        def encode(stream_id : Int64, fields : Enumerable(Field)) : {Bytes, Bytes}
          list = fields.to_a
          nva = Pointer(LibNghttp3::Nv).malloc(Math.max(list.size, 1))
          list.each_with_index do |field, i|
            flags = LibNghttp3::NV_FLAG_NO_COPY_NAME | LibNghttp3::NV_FLAG_NO_COPY_VALUE
            flags |= LibNghttp3::NV_FLAG_NEVER_INDEX if field.never_indexed?
            nva[i] = LibNghttp3::Nv.new(name: field.name.to_unsafe, value: field.value.to_unsafe,
              namelen: LibC::SizeT.new(field.name.bytesize), valuelen: LibC::SizeT.new(field.value.bytesize),
              flags: flags)
          end
          mem = LibNghttp3.mem_default
          pbuf = uninitialized LibNghttp3::Buf
          rbuf = uninitialized LibNghttp3::Buf
          ebuf = uninitialized LibNghttp3::Buf
          LibNghttp3.buf_init(pointerof(pbuf))
          LibNghttp3.buf_init(pointerof(rbuf))
          LibNghttp3.buf_init(pointerof(ebuf))
          begin
            rv = LibNghttp3.qpack_encoder_encode(@handle, pointerof(pbuf), pointerof(rbuf), pointerof(ebuf),
              stream_id, nva, list.size)
            raise Error.new("QPACK encode: #{Qpack.strerror(rv)}") unless rv == 0
            section = Bytes.new(Qpack.len(pointerof(pbuf)) + Qpack.len(pointerof(rbuf)))
            Qpack.bytes(pointerof(pbuf)).copy_to(section)
            Qpack.bytes(pointerof(rbuf)).copy_to(section + Qpack.len(pointerof(pbuf)))
            {section, Qpack.bytes(pointerof(ebuf)).dup}
          ensure
            LibNghttp3.buf_free(pointerof(pbuf), mem)
            LibNghttp3.buf_free(pointerof(rbuf), mem)
            LibNghttp3.buf_free(pointerof(ebuf), mem)
          end
        end

        # Bytes the peer wrote on its QPACK decoder stream: section acknowledgements, stream
        # cancellations, insert-count increments.
        def read_decoder(bytes : Bytes) : Nil
          return if bytes.empty?
          n = LibNghttp3.qpack_encoder_read_decoder(@handle, bytes, bytes.size)
          raise Error.new("QPACK decoder stream: #{Qpack.strerror(n.to_i)}", DECODER_STREAM_ERROR) if n < 0
        end
      end

      # The decompressing half, with the dynamic table: `max_table_capacity` and
      # `max_blocked_streams` are what this endpoint advertises in its SETTINGS.
      class Decoder
        getter max_table_capacity : UInt64
        getter max_blocked_streams : UInt64
        @handle : LibNghttp3::Decoder

        def initialize(@max_table_capacity : UInt64 = 4096_u64, @max_blocked_streams : UInt64 = 16_u64)
          rv = LibNghttp3.qpack_decoder_new(out handle, @max_table_capacity, @max_blocked_streams, LibNghttp3.mem_default)
          raise Error.new("nghttp3_qpack_decoder_new: #{Qpack.strerror(rv)}") unless rv == 0
          @handle = handle
        end

        def finalize
          LibNghttp3.qpack_decoder_del(@handle)
        end

        # Bytes the peer wrote on its QPACK encoder stream: dynamic-table inserts.
        def read_encoder(bytes : Bytes) : Nil
          return if bytes.empty?
          n = LibNghttp3.qpack_decoder_read_encoder(@handle, bytes, bytes.size)
          raise Error.new("QPACK encoder stream: #{Qpack.strerror(n.to_i)}", ENCODER_STREAM_ERROR) if n < 0
        end

        # What this decoder owes the peer on the QPACK decoder stream right now. Empty when
        # nothing is owed.
        def pending_decoder_stream : Bytes
          len = LibNghttp3.qpack_decoder_get_decoder_streamlen(@handle)
          return Bytes.empty if len == 0
          out_bytes = Bytes.new(len)
          buf = LibNghttp3::Buf.new(start: out_bytes.to_unsafe, limit: out_bytes.to_unsafe + len,
            pos: out_bytes.to_unsafe, last: out_bytes.to_unsafe)
          LibNghttp3.qpack_decoder_write_decoder(@handle, pointerof(buf))
          out_bytes[0, (buf.last - buf.pos).to_i]
        end

        # Tell the peer a stream's field section will never be decoded (the stream was reset).
        def cancel(stream_id : Int64) : Nil
          LibNghttp3.qpack_decoder_cancel_stream(@handle, stream_id)
        end

        protected def handle : LibNghttp3::Decoder
          @handle
        end

        # One field section being decoded, possibly across several reads and several waits
        # for the encoder stream.
        def section(stream_id : Int64, max_size : Int32) : Section
          Section.new(self, stream_id, max_size)
        end
      end

      # The decode of one field section (one HEADERS frame's payload).
      #
      # `feed` is resumable because a section that references a dynamic-table entry the
      # decoder has not been sent yet cannot finish: nghttp3 reports it blocked, and the same
      # bytes are offered again once the encoder stream has moved (RFC 9204 §2.1.2).
      class Section
        getter fields = [] of Field
        # Sum of name + value + 32 per field, the measure SETTINGS_MAX_FIELD_SECTION_SIZE
        # uses (RFC 9114 §4.2.2).
        getter size = 0
        getter? done = false
        # The last `feed` stopped at a reference to a dynamic-table entry not received yet.
        getter? blocked = false
        @context : LibNghttp3::StreamContext

        protected def initialize(@decoder : Decoder, stream_id : Int64, @max_size : Int32)
          rv = LibNghttp3.qpack_stream_context_new(out context, stream_id, LibNghttp3.mem_default)
          raise Error.new("nghttp3_qpack_stream_context_new: #{Qpack.strerror(rv)}") unless rv == 0
          @context = context
        end

        def finalize
          LibNghttp3.qpack_stream_context_del(@context)
        end

        # Decode from `bytes`; `fin` says they are the last of the section. Returns how many
        # bytes were taken. Fewer than given means the section is blocked on the encoder
        # stream: offer the rest again after `Decoder#read_encoder`.
        def feed(bytes : Bytes, fin : Bool) : Int32
          taken = 0
          @blocked = false
          loop do
            rest = bytes + taken
            nv = uninitialized LibNghttp3::QpackNv
            flags = 0_u8
            n = LibNghttp3.qpack_decoder_read_request(@decoder.handle, @context, pointerof(nv), pointerof(flags),
              rest, rest.size, fin ? 1 : 0)
            raise Error.new("QPACK: #{Qpack.strerror(n.to_i)}") if n < 0
            taken += n.to_i
            if flags & LibNghttp3::QPACK_DECODE_FLAG_EMIT != 0
              begin
                name = LibNghttp3.rcbuf_get_buf(nv.name)
                value = LibNghttp3.rcbuf_get_buf(nv.value)
                field = Field.new(String.new(name.base, name.len), String.new(value.base, value.len),
                  nv.flags & LibNghttp3::NV_FLAG_NEVER_INDEX != 0)
              ensure
                LibNghttp3.rcbuf_decref(nv.name)
                LibNghttp3.rcbuf_decref(nv.value)
              end
              @size += field.name.bytesize + field.value.bytesize + 32
              raise Error.new("field section larger than #{@max_size} bytes", EXCESSIVE_LOAD) if @size > @max_size
              @fields << field
            end
            if flags & LibNghttp3::QPACK_DECODE_FLAG_FINAL != 0
              @done = true
              break
            end
            if flags & LibNghttp3::QPACK_DECODE_FLAG_BLOCKED != 0
              @blocked = true
              break
            end
            break if taken >= bytes.size && n == 0
            break if taken >= bytes.size && flags & LibNghttp3::QPACK_DECODE_FLAG_EMIT == 0
          end
          taken
        end
      end

      # RFC 9114 §8.1 H3_EXCESSIVE_LOAD — what an oversized field section is.
      EXCESSIVE_LOAD = 0x0107_u64

      def self.strerror(code : Int) : String
        String.new(LibNghttp3.strerror(code.to_i32))
      end

      def self.len(buf : LibNghttp3::Buf*) : Int32
        LibNghttp3.buf_len(buf).to_i
      end

      def self.bytes(buf : LibNghttp3::Buf*) : Bytes
        n = len(buf)
        n == 0 ? Bytes.empty : Bytes.new(buf.value.pos, n)
      end
    end
  end
{% end %}
