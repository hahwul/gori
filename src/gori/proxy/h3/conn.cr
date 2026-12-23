require "../../time_slice"
require "./frame"
require "./qpack"
require "../quic/conn"

{% unless flag?(:without_http3) %}
  module Gori::Proxy::H3
    # What one endpoint brings to an HTTP/3 connection.
    #
    # `settings` is the SETTINGS frame's payload as an ordered list, sent exactly as given —
    # duplicates, reserved identifiers and all (P7). nil sends what the QPACK numbers below
    # imply. The decoder's real limits are read back out of whatever is sent, so advertising
    # a table gori does not then honour is not a state this can reach by accident.
    record Config,
      settings : Settings::Pairs? = nil,
      # The dynamic table this endpoint lets the PEER's encoder use.
      qpack_table_capacity : UInt64 = 4096_u64,
      qpack_blocked_streams : UInt64 = 16_u64,
      # The dynamic table gori's own encoder uses. 0 keeps every field section it writes
      # self-contained and byte-for-byte reproducible.
      encoder_table_capacity : UInt64 = 0_u64,
      # The largest field section accepted (RFC 9114 §4.2.2 measure), and the largest
      # HEADERS frame read into memory to get it.
      max_field_section : Int32 = 1 << 20 do
      def effective_settings : Settings::Pairs
        settings || [
          {Settings::QPACK_MAX_TABLE_CAPACITY, qpack_table_capacity},
          {Settings::QPACK_BLOCKED_STREAMS, qpack_blocked_streams},
        ]
      end
    end

    # A field section as it arrived: the decoded fields, and the encoded block they came from.
    record Headers, fields : Array(Qpack::Field), block : Bytes, field_size : Int32
    # Some bytes of a DATA frame's payload. One frame may arrive as several of these.
    record Data, bytes : Bytes
    # Any other frame: a type gori gives no meaning on a request stream, or one it does not
    # know. `payload` is at most the first `RequestStream::OTHER_KEEP` bytes of `length`.
    record Other, type : UInt64, length : UInt64, payload : Bytes

    alias Event = Headers | Data | Other

    # Buffered reads over one QUIC stream: varints a byte at a time, payloads by the slice.
    class StreamReader
      @window = Bytes.empty

      def stream_id : Int64
        @stream.id
      end

      def initialize(@stream : Quic::Stream)
      end

      # Whether nothing read off the stream is still waiting here to be parsed.
      def empty? : Bool
        @window.empty?
      end

      private def fill : Bool
        return true unless @window.empty?
        @window = @stream.read_chunk
        !@window.empty?
      end

      # nil at a clean end of stream; a varint cut short raises.
      def read_varint : UInt64?
        return nil unless fill
        first = @window[0]
        n = 1 << (first >> 6)
        if @window.size >= n
          value, _ = Varint.decode(@window).not_nil!
          @window += n
          return value
        end
        raw = read_exact(n)
        Varint.decode(raw).not_nil![0]
      end

      def read_exact(n : Int) : Bytes
        if @window.size >= n
          taken = @window[0, n]
          @window += n
          return taken
        end
        buf = Bytes.new(n)
        got = 0
        while got < n
          raise IO::EOFError.new("stream ended #{n - got} bytes short") unless fill
          take = Math.min(@window.size, n - got)
          @window[0, take].copy_to(buf + got)
          @window += take
          got += take
        end
        buf
      end

      # Up to `max` bytes, waiting for the first. Empty at the end of the stream.
      def read_some(max : Int) : Bytes
        return Bytes.empty unless fill
        take = Math.min(@window.size, max)
        taken = @window[0, take]
        @window += take
        taken
      end

      # Discard `n` bytes without holding them. False when the stream ended first.
      def skip(n : UInt64) : Bool
        while n > 0
          chunk = read_some(Math.min(n, 65_536_u64).to_i)
          return false if chunk.empty?
          n -= chunk.size
        end
        true
      end
    end

    # One HTTP/3 connection over a `Quic::Conn`: the control stream and the two QPACK streams
    # in each direction (RFC 9114 §6.2), and request streams.
    #
    # ## A lenient receiver
    #
    # RFC 9114 makes most of a peer's mistakes connection errors: a second SETTINGS frame, a
    # DATA frame on the control stream, a closed critical stream. A client is right to hang
    # up on those. A tool whose job is to show what a peer did is not — the first thing it
    # would stop showing is the misbehaviour. So this layer records such things in
    # `anomalies` and keeps reading. Only what leaves it unable to continue is fatal: a QPACK
    # stream it cannot parse (the dynamic table is then unknown) or a frame too large to hold.
    class Conn
      MAX_ANOMALIES     = 32
      MAX_CONTROL_FRAME = 64 * 1024

      getter quic : Quic::Conn
      getter? server : Bool
      getter config : Config
      # The peer's SETTINGS, once its control stream has delivered them.
      getter peer_settings : Settings::Pairs?
      # The stream id (or push id) from the peer's GOAWAY, once it has sent one.
      getter goaway_id : UInt64?
      # Things the peer did that RFC 9114 calls a connection error and gori read past.
      getter anomalies = [] of String
      # Called with the id of the peer's first GOAWAY, on the fiber reading its control
      # stream: it must not wait on anything.
      property on_goaway : Proc(UInt64, Nil)?
      # Called with every frame the peer sends on its control stream — type, the stream's id,
      # payload — before gori acts on it. For the frame log; set it before `start`, or the
      # SETTINGS that opens the stream has already gone by. Must not wait.
      property control_tap : Proc(UInt64, Int64, Bytes, Nil)?

      @control : Quic::Stream?
      @qpack_encoder_stream : Quic::Stream?
      @qpack_decoder_stream : Quic::Stream?
      @decoder : Qpack::Decoder
      @encoder : Qpack::Encoder
      @encode_lock = Mutex.new
      @requests = Deque(RequestStream).new
      @requests_signal = Channel(Nil).new(1)
      @settings_signal = Channel(Nil).new(1)
      @qpack_progress = Channel(Nil).new
      @seen_control = false
      @started = false

      def initialize(@quic : Quic::Conn, *, @server : Bool, @config : Config = Config.new)
        sent = @config.effective_settings
        capacity = Settings.value(sent, Settings::QPACK_MAX_TABLE_CAPACITY) || 0_u64
        blocked = Settings.value(sent, Settings::QPACK_BLOCKED_STREAMS) || 0_u64
        @decoder = Qpack::Decoder.new(Math.min(capacity, 1_u64 << 20), Math.min(blocked, 1024_u64))
        @encoder = Qpack::Encoder.new(@config.encoder_table_capacity)
      end

      # The origin's SETTINGS arrive after this endpoint is constructed, but before its own
      # control stream starts. Keep the QPACK limits unchanged while offering RFC 9220.
      def offer_extended_connect : Nil
        raise Error.new("SETTINGS already sent") if @started
        @config = Config.new(settings: @config.effective_settings +
                                       [{Settings::ENABLE_CONNECT_PROTOCOL, 1_u64}])
      end

      # Open this side's three unidirectional streams, send SETTINGS, and start reading the
      # peer's streams. The QUIC handshake must be done.
      def start(timeout : Time::Span = 10.seconds) : Nil
        return if @started
        @started = true
        @quic.corked do
          control = @quic.open_uni(timeout)
          control.write(Varint.encode(StreamType::CONTROL))
          control.write(Frame.encode(Frame::SETTINGS, Settings.encode(@config.effective_settings)))
          @control = control
          encoder = @quic.open_uni(timeout)
          encoder.write(Varint.encode(StreamType::QPACK_ENCODER))
          @qpack_encoder_stream = encoder
          decoder = @quic.open_uni(timeout)
          decoder.write(Varint.encode(StreamType::QPACK_DECODER))
          @qpack_decoder_stream = decoder
        end
        spawn(name: "gori-h3-accept") { accept_loop }
      end

      def dead? : Bool
        @quic.dead?
      end

      # Why the connection ended, once it has.
      def error : Quic::Error?
        @quic.error
      end

      def close(code : UInt64 = Code::NO_ERROR, reason : String = "") : Nil
        @quic.close(code, reason)
      end

      # Write one frame on this side's control stream, whatever it is.
      def write_control(type : UInt64, payload : Bytes) : Nil
        control = @control || raise Error.new("the HTTP/3 connection is not started")
        control.write(Frame.encode(type, payload))
      end

      # RFC 9114 §5.2: no request stream with an id at or above `id` will be processed.
      def send_goaway(id : UInt64) : Nil
        write_control(Frame::GOAWAY, Varint.encode(id))
      end

      # Wait for the peer's SETTINGS. nil when `timeout` passes or the connection ends first.
      def await_settings(timeout : Time::Span) : Settings::Pairs?
        deadline = Time.instant + timeout
        until settings = @peer_settings
          return nil if dead?
          left = deadline - Time.instant
          return nil if left <= Time::Span.zero
          select
          when @settings_signal.receive?
          when timeout(left)
          end
        end
        settings
      end

      # ---- request streams ------------------------------------------------------------------

      # Open a request stream (client). Raises when the peer has sent GOAWAY: a request it
      # has said it will not process belongs on a new connection.
      def open_request(timeout : Time::Span = 10.seconds) : RequestStream
        raise Error.new("the server sent GOAWAY", Code::REQUEST_REJECTED) if @goaway_id && !@server
        RequestStream.new(self, @quic.open_bidi(timeout))
      end

      # Whether another request can be opened right now without waiting on the peer.
      def can_open_request? : Bool
        !dead? && @goaway_id.nil? && @quic.bidi_streams_left > 0
      end

      # The next request stream the peer opened (server). nil once the connection has ended.
      def accept_request(timeout : Time::Span? = nil) : RequestStream?
        loop do
          if request = @requests.shift?
            return request
          end
          return nil if dead?
          if span = timeout
            select
            when @requests_signal.receive?
            when timeout(span)
              raise IO::TimeoutError.new("no request arrived within #{span.total_seconds.round(1)}s")
            end
          else
            @requests_signal.receive?
          end
        end
      end

      # ---- the request stream's side of the contract ------------------------------------------

      protected def write_field_section(request : RequestStream, fields : Enumerable(Qpack::Field)) : Bytes
        # Encoding and the encoder-stream write are one step: with the dynamic table on, the
        # instructions must reach the encoder stream in the order they were produced.
        @encode_lock.synchronize do
          section, instructions = @encoder.encode(request.id, fields)
          @quic.corked do
            @qpack_encoder_stream.try(&.write(instructions)) unless instructions.empty?
            request.stream.write(Frame.header(Frame::HEADERS, section.size.to_u64))
            request.stream.write(section)
          end
          section
        end
      end

      # `write_field_section` without the write to the request stream: the encoder-stream
      # instructions go out (the section may depend on them), the section comes back.
      protected def encode_field_section(request : RequestStream, fields : Enumerable(Qpack::Field)) : Bytes
        @encode_lock.synchronize do
          section, instructions = @encoder.encode(request.id, fields)
          @qpack_encoder_stream.try(&.write(instructions)) unless instructions.empty?
          section
        end
      end

      protected def decode_field_section(request : RequestStream, block : Bytes) : Headers
        section = @decoder.section(request.id, @config.max_field_section)
        pos = 0
        deadline = Time.instant + (request.stream.read_timeout || 30.seconds)
        request.stream.read_deadline.try { |ends| deadline = ends if ends < deadline }
        loop do
          pos += section.feed(block + pos, true)
          break if section.done?
          raise Error.new("QPACK: the field section ended early", Qpack::DECOMPRESSION_FAILED) unless section.blocked?
          # Blocked on a dynamic-table entry still in flight on the encoder stream.
          left = deadline - Time.instant
          if left <= Time::Span.zero || dead?
            @decoder.cancel(request.id)
            flush_decoder_stream
            raise Error.new("QPACK: the field section references table entries that never arrived", Qpack::DECOMPRESSION_FAILED)
          end
          select
          when @qpack_progress.receive?
          when timeout(left)
          end
        end
        flush_decoder_stream
        Headers.new(section.fields, block, section.size)
      rescue ex : Qpack::Error
        raise Error.new(ex.message || "QPACK error", ex.code)
      end

      private def flush_decoder_stream : Nil
        owed = @decoder.pending_decoder_stream
        @qpack_decoder_stream.try(&.write(owed)) unless owed.empty?
      rescue IO::Error
      end

      protected def note(anomaly : String) : Nil
        @anomalies << anomaly if @anomalies.size < MAX_ANOMALIES
      end

      # ---- the peer's streams -----------------------------------------------------------------

      private def accept_loop : Nil
        while stream = @quic.accept_stream
          if stream.bidi?
            accept_bidi(stream)
          else
            spawn_uni(stream)
          end
        end
      rescue IO::Error
      ensure
        @requests_signal.close
        @settings_signal.close
        @qpack_progress.close
      end

      # A stream fiber can still be reading buffered bytes after `accept_loop` closed these.
      private def wake(signal : Channel(Nil)) : Nil
        select
        when signal.send(nil)
        else
        end
      rescue Channel::ClosedError
      end

      private def accept_bidi(stream : Quic::Stream) : Nil
        unless @server
          # RFC 9114 §6.1: only a client opens request streams.
          note("the server opened bidirectional stream #{stream.id}")
          stream.stop(Code::STREAM_CREATION_ERROR)
          stream.reset(Code::STREAM_CREATION_ERROR)
          return
        end
        @requests << RequestStream.new(self, stream)
        wake(@requests_signal)
      end

      private def spawn_uni(stream : Quic::Stream) : Nil
        spawn(name: "gori-h3-uni") { read_uni(stream) }
      end

      private def read_uni(stream : Quic::Stream) : Nil
        reader = StreamReader.new(stream)
        type = reader.read_varint || return
        case type
        when StreamType::CONTROL
          if @seen_control
            note("the peer opened a second control stream")
            stream.stop(Code::STREAM_CREATION_ERROR)
          else
            @seen_control = true
            read_control(reader)
            note("the peer closed its control stream") unless dead?
          end
        when StreamType::QPACK_ENCODER
          chunks = 0_i64
          loop do
            chunks &+= 1
            TimeSlice.tick(chunks)
            chunk = reader.read_some(65_536)
            break if chunk.empty?
            @decoder.read_encoder(chunk)
            flush_decoder_stream
            qpack_progressed
          end
        when StreamType::QPACK_DECODER
          chunks = 0_i64
          loop do
            chunks &+= 1
            TimeSlice.tick(chunks)
            chunk = reader.read_some(65_536)
            break if chunk.empty?
            @encode_lock.synchronize { @encoder.read_decoder(chunk) }
          end
        when StreamType::PUSH
          # No MAX_PUSH_ID is ever sent, so no push is ever permitted (RFC 9114 §4.6).
          note("the peer opened a push stream gori never allowed")
          stream.stop(Code::ID_ERROR)
        else
          # RFC 9114 §6.2.3: an unknown stream type is not an error; stop reading it.
          stream.stop(Code::STREAM_CREATION_ERROR)
        end
      rescue ex : Qpack::Error
        # The dynamic table can no longer be trusted, so neither can any field section.
        close(ex.code, ex.message || "QPACK error")
      rescue IO::Error
      end

      private def qpack_progressed : Nil
        waiting = @qpack_progress
        @qpack_progress = Channel(Nil).new
        waiting.close
      end

      private def read_control(reader : StreamReader) : Nil
        first = true
        frames = 0_i64
        loop do
          frames &+= 1
          TimeSlice.tick(frames)
          type = reader.read_varint || break
          length = reader.read_varint || break
          note("the control stream opened with #{Frame.name(type)}, not SETTINGS") if first && type != Frame::SETTINGS
          first = false
          if length > MAX_CONTROL_FRAME
            note("a #{length}-byte #{Frame.name(type)} frame on the control stream was skipped")
            break unless reader.skip(length)
            next
          end
          payload = reader.read_exact(length)
          @control_tap.try(&.call(type, reader.stream_id, payload))
          control_frame(type, payload)
        end
      end

      private def control_frame(type : UInt64, payload : Bytes) : Nil
        case type
        when Frame::SETTINGS
          if @peer_settings
            note("the peer sent SETTINGS twice")
            return
          end
          pairs = Settings.decode(payload)
          note("the peer's SETTINGS frame is malformed") unless pairs
          settings = pairs || Settings::Pairs.new
          @peer_settings = settings
          @encode_lock.synchronize do
            @encoder.configure(Settings.value(settings, Settings::QPACK_MAX_TABLE_CAPACITY) || 0_u64,
              Settings.value(settings, Settings::QPACK_BLOCKED_STREAMS) || 0_u64)
          end
          wake(@settings_signal)
        when Frame::GOAWAY
          first = @goaway_id.nil?
          id = @goaway_id = Frame.decode_id(payload) || 0_u64
          @on_goaway.try(&.call(id)) if first
        when Frame::MAX_PUSH_ID, Frame::CANCEL_PUSH
          # Push is never used; nothing to track.
        when Frame::DATA, Frame::HEADERS, Frame::PUSH_PROMISE
          note("a #{Frame.name(type)} frame arrived on the control stream")
        else
          note("an HTTP/2 #{Frame.name(type)} frame arrived on the control stream") if Frame::H2_ONLY.has_key?(type)
        end
      end
    end

    # One request/response exchange: a bidirectional stream carrying HTTP/3 frames.
    #
    # Symmetric on purpose. A client writes a request and reads a response, a server the
    # reverse, and nothing here knows which it is or checks that the frames come in an order
    # that makes an HTTP message — that judgement is the caller's (P7).
    class RequestStream
      # Bytes of an unrecognised frame's payload kept for display.
      OTHER_KEEP = 16 * 1024
      # Frame headers remembered per stream, for the raw-frame view.
      MAX_FRAME_LOG = 4096

      getter stream : Quic::Stream
      # Every frame header read so far, in order: `{type, length}`.
      getter frames = [] of {UInt64, UInt64}
      # Called with the type and payload of each frame WRITTEN through `write_headers`,
      # `write_data` and `write_frame`, after it is queued. `write_raw` is not seen: its
      # bytes need not be a frame, so its caller says what they were. Must not wait.
      property tap : Proc(UInt64, Bytes, Nil)?

      @data_left = 0_u64
      @reads = 0_i64
      @reader : StreamReader

      def initialize(@conn : Conn, @stream : Quic::Stream)
        @reader = StreamReader.new(@stream)
      end

      def id : Int64
        @stream.id
      end

      def read_timeout=(span : Time::Span?)
        @stream.read_timeout = span
      end

      # `Quic::Stream#read_deadline`: no read below, and no wait inside one, outlasts it.
      def read_deadline=(at : Time::Instant?)
        @stream.read_deadline = at
      end

      def write_timeout=(span : Time::Span?)
        @stream.write_timeout = span
      end

      # ---- writing --------------------------------------------------------------------------

      # QPACK-encode `fields` and write them as one HEADERS frame. Returns the encoded block.
      def write_headers(fields : Enumerable(Qpack::Field)) : Bytes
        block = @conn.write_field_section(self, fields)
        @tap.try(&.call(Frame::HEADERS, block))
        block
      end

      # The HEADERS frame `write_headers` would write, as bytes and NOT written — for a caller
      # that decides itself when each byte of it reaches the wire (a last-byte-synchronised
      # race holds the final one back).
      def headers_frame(fields : Enumerable(Qpack::Field)) : Bytes
        Frame.encode(Frame::HEADERS, @conn.encode_field_section(self, fields))
      end

      # Write `bytes` as one DATA frame. An empty slice writes nothing; a zero-length DATA
      # frame is `write_frame(Frame::DATA, Bytes.empty)`.
      def write_data(bytes : Bytes) : Nil
        return if bytes.empty?
        @conn.quic.corked do
          @stream.write(Frame.header(Frame::DATA, bytes.size.to_u64))
          @stream.write(bytes)
        end
        @tap.try(&.call(Frame::DATA, bytes))
      end

      def write_frame(type : UInt64, payload : Bytes) : Nil
        @stream.write(Frame.encode(type, payload))
        @tap.try(&.call(type, payload))
      end

      # Bytes straight onto the stream, framed or not.
      def write_raw(bytes : Bytes) : Nil
        @stream.write(bytes)
      end

      # End this side of the exchange (FIN).
      def finish : Nil
        @stream.close_write
      end

      # Give the exchange up in both directions with one error code.
      def abort(code : UInt64 = Code::REQUEST_CANCELLED) : Nil
        @stream.reset(code)
        @stream.stop(code)
      end

      # ---- reading --------------------------------------------------------------------------

      # Whether the peer has finished its side and every frame it sent has been read: the
      # next `read_event` is nil, and is so without waiting.
      def ended? : Bool
        @data_left == 0 && @reader.empty? && @stream.eof?
      end

      # Wait up to `span` for `read_event` to have something to start on. A frame whose
      # first bytes have arrived may still make that read wait for the rest of it.
      def wait_readable(span : Time::Span) : Bool
        !@reader.empty? || @stream.wait_readable(span)
      end

      # The next thing on the stream, or nil once the peer has finished its side.
      def read_event : Event?
        read_event { }
      end

      # Inspect each frame header before reading or skipping its payload. This also
      # sees empty DATA frames, which produce no event.
      def read_event(& : UInt64, UInt64 ->) : Event?
        loop do
          @reads &+= 1
          TimeSlice.tick(@reads)
          if @data_left > 0
            chunk = @reader.read_some(Math.min(@data_left, 65_536_u64).to_i)
            raise Error.new("the stream ended inside a DATA frame, #{@data_left} bytes short", Code::FRAME_ERROR) if chunk.empty?
            @data_left -= chunk.size
            return Data.new(chunk)
          end
          type = @reader.read_varint || return nil
          length = begin
            @reader.read_varint
          rescue IO::EOFError
            nil
          end
          raise Error.new("the stream ended inside a frame header", Code::FRAME_ERROR) unless length
          yield type, length
          @frames << {type, length} if @frames.size < MAX_FRAME_LOG
          case type
          when Frame::DATA
            @data_left = length
          when Frame::HEADERS
            return read_headers(length)
          else
            return read_other(type, length)
          end
        end
      end

      private def read_headers(length : UInt64) : Headers
        if length > @conn.config.max_field_section
          raise Error.new("a #{length}-byte HEADERS frame is past the #{@conn.config.max_field_section}-byte limit", Code::EXCESSIVE_LOAD)
        end
        block = begin
          @reader.read_exact(length)
        rescue IO::EOFError
          raise Error.new("the stream ended inside a HEADERS frame", Code::FRAME_ERROR)
        end
        @conn.decode_field_section(self, block)
      end

      private def read_other(type : UInt64, length : UInt64) : Other
        keep = Math.min(length, OTHER_KEEP.to_u64).to_i
        payload = begin
          @reader.read_exact(keep)
        rescue IO::EOFError
          raise Error.new("the stream ended inside a #{Frame.name(type)} frame", Code::FRAME_ERROR)
        end
        unless @reader.skip(length - keep)
          raise Error.new("the stream ended inside a #{Frame.name(type)} frame", Code::FRAME_ERROR)
        end
        Other.new(type, length, payload)
      end
    end
  end
{% end %}
