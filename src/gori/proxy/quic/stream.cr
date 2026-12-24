require "./lib"
require "./error"

{% unless flag?(:without_http3) %}
  module Gori::Proxy::Quic
    # One QUIC stream, as an `IO`.
    #
    # ## Who owns the bytes
    #
    # ngtcp2 does not copy stream data it is asked to send: it keeps the pointer and may read
    # it again for a retransmission until the peer acknowledges the range. So written bytes
    # live here, in `@chunks`, from `write` until `acked`, and that is also the send-side
    # backpressure: `write` parks once `SEND_HIGH_WATER` bytes are waiting on an ACK.
    #
    # Received bytes are copied out of the packet buffer into `@rx`. The peer's flow-control
    # window is only reopened as a reader actually takes them (`Conn#consumed`), so a reader
    # that stalls stalls the peer at one window's worth of memory, never more.
    class Stream < IO
      # Bytes that may sit unacknowledged before `write` waits.
      SEND_HIGH_WATER = 1_u64 << 20
      # A large write is queued in pieces this size, so the high-water check sits between them
      # and one call cannot buffer an entire body.
      WRITE_PIECE = 64 * 1024

      getter id : Int64
      # Whether this side opened the stream.
      getter? local : Bool
      property? queued : Bool = false
      property? blocked : Bool = false
      property read_timeout : Time::Span?
      # An absolute end to reading, over whatever `read_timeout` allows each wait. Checked for
      # bytes already here too, so a peer that never pauses is held to it as well.
      property read_deadline : Time::Instant?
      property write_timeout : Time::Span?
      # The application error code the peer reset its sending side with (RESET_STREAM).
      getter reset_code : UInt64?
      # The code the peer refused this side's bytes with (STOP_SENDING).
      getter stop_code : UInt64?
      # Called with that code when the STOP_SENDING arrives, for a writer that is not in a
      # write at the time and so would not otherwise learn of it. It runs INSIDE ngtcp2's
      # callback, on the fiber feeding the connection a datagram: it must not wait, and must
      # not call back into a connection (spawn a fiber for anything that does).
      property on_peer_stop : Proc(UInt64, Nil)?

      @chunks = Deque(Bytes).new
      @base = 0_u64    # stream offset of @chunks[0][0]
      @sent = 0_u64    # next offset to hand ngtcp2
      @written = 0_u64 # offset one past the last queued byte
      @cursor = 0      # index of the chunk holding offset @sent
      @cursor_off = 0  # and the offset inside it
      @fin_queued = false
      @fin_sent = false
      @tx_dead = false
      @refused = false
      @rx = Deque(Bytes).new
      @rx_bytes = 0
      @rx_fin = false
      @finished = false
      @abandoned = false
      @lost : Quic::Error?
      @rx_signal = Channel(Nil).new(1)
      @tx_signal = Channel(Nil).new(1)

      def initialize(@conn : Conn, @id : Int64, *, @local : Bool)
      end

      def bidi? : Bool
        @id & 0x2 == 0
      end

      def readable? : Bool
        bidi? || !@local
      end

      def writable? : Bool
        bidi? || @local
      end

      # ngtcp2 has forgotten the stream: both directions are done, or it was reset.
      def finished? : Bool
        @finished
      end

      # ---- reading ------------------------------------------------------------------------

      # Bytes received and not yet read.
      def buffered : Int32
        @rx_bytes
      end

      # Whether the peer finished its side cleanly and everything it sent has been read.
      def eof? : Bool
        @rx.empty? && @rx_fin
      end

      def read(slice : Bytes) : Int32
        return 0 if slice.empty?
        chunk = read_chunk(slice.size)
        chunk.copy_to(slice)
        chunk.size
      end

      # Up to `max` received bytes, waiting for some to arrive; empty once the peer has
      # finished its side. The slice is this stream's own buffer handed over, not a copy.
      def read_chunk(max : Int32 = Int32::MAX) : Bytes
        loop do
          span = read_span
          chunk = read_available(max)
          return chunk unless chunk.empty?
          return Bytes.empty if @rx_fin
          if code = @reset_code
            raise Quic::Error.new(:stream, "the peer reset the stream: #{Quic.h3_error_name(code)}", code: code, application: true)
          end
          if error = @lost
            raise error
          end
          raise Quic::Error.new(:stream, "the stream closed before the peer finished it") if @finished || @abandoned
          wait(@rx_signal, span, "read")
        end
      end

      # How long the next read may wait: `read_timeout`, or what is left of `read_deadline`.
      private def read_span : Time::Span?
        ends = @read_deadline || return @read_timeout
        left = ends - Time.instant
        raise IO::TimeoutError.new("QUIC stream read timed out") if left <= Time::Span.zero
        (idle = @read_timeout) && idle < left ? idle : left
      end

      # Wait up to `span` for a read that would not block: bytes, the peer's FIN, a reset, or
      # the stream's end. Nothing is consumed. False when `span` passes first.
      def wait_readable(span : Time::Span) : Bool
        deadline = Time.instant + span
        loop do
          return true if !@rx.empty? || @rx_fin || @reset_code || @lost || @finished || @abandoned
          left = deadline - Time.instant
          return false if left <= Time::Span.zero
          select
          when @rx_signal.receive?
          when timeout(left)
          end
        end
      end

      # Up to `max` bytes already received, without waiting. Empty when there are none.
      def read_available(max : Int32 = Int32::MAX) : Bytes
        chunk = @rx.first? || return Bytes.empty
        if chunk.size <= max
          @rx.shift
        else
          @rx[0] = chunk + max
          chunk = chunk[0, max]
        end
        @rx_bytes -= chunk.size
        @conn.consumed(self, chunk.size)
        chunk
      end

      # ---- writing ------------------------------------------------------------------------

      def write(slice : Bytes) : Nil
        until slice.empty?
          check_writable
          while @written - @base >= SEND_HIGH_WATER
            # Whatever holds packets back (`Conn#corked`), a writer about to wait for an ACK
            # must first make sure the bytes it is waiting on have actually left.
            @conn.flush
            wait(@tx_signal, @write_timeout, "write")
            check_writable
          end
          piece = slice[0, Math.min(slice.size, WRITE_PIECE)]
          @chunks << piece.dup
          @written += piece.size
          slice += piece.size
          @conn.stream_ready(self)
        end
      end

      # Finish this side of the stream (FIN). Bytes already written still go out first.
      def close_write : Nil
        return if @fin_queued || @tx_dead || !writable?
        @fin_queued = true
        @conn.stream_ready(self)
      end

      def write_closed? : Bool
        @fin_queued || @tx_dead
      end

      # Whether the peer said it will read no more of this stream (STOP_SENDING).
      def peer_stopped? : Bool
        !@stop_code.nil? || @refused
      end

      # Abandon this side's bytes: RESET_STREAM with `code`. What was queued is discarded.
      def reset(code : UInt64) : Nil
        return if @tx_dead || @fin_sent && @sent == @written && @chunks.empty? || !writable?
        @tx_dead = true
        @conn.reset_stream(self, code)
        wake(@tx_signal)
      end

      # Tell the peer to stop sending: STOP_SENDING with `code`. What was received and not
      # read is dropped, and its flow-control credit returned.
      def stop(code : UInt64) : Nil
        return if @abandoned || !readable?
        @abandoned = true
        discard_received
        @conn.stop_stream(self, code) unless @rx_fin || @reset_code
        wake(@rx_signal)
      end

      # Wait until every byte written (and the FIN, if one was queued) has been acknowledged.
      def drain(timeout : Time::Span) : Bool
        deadline = Time.instant + timeout
        until @chunks.empty? && @sent == @written || @tx_dead || @lost
          left = deadline - Time.instant
          return false if left <= Time::Span.zero
          select
          when @tx_signal.receive?
          when timeout(left)
          end
        end
        !@tx_dead && @lost.nil?
      end

      private def check_writable : Nil
        if error = @lost
          raise error
        end
        if code = @stop_code
          raise Quic::Error.new(:stream, "the peer stopped reading the stream: #{Quic.h3_error_name(code)}", code: code, application: true)
        end
        # ngtcp2 stopped taking bytes for a stream this side never finished or reset: the peer
        # sent STOP_SENDING, and this ngtcp2 predates the callback that carries its code.
        raise Quic::Error.new(:stream, "the peer stopped reading the stream", application: true) if @refused
        raise Quic::Error.new(:stream, "the stream is closed for writing") if @fin_queued || @tx_dead || @finished || !writable?
      end

      private def wait(signal : Channel(Nil), span : Time::Span?, what : String) : Nil
        if timeout = span
          select
          when signal.receive?
          when timeout(timeout)
            raise IO::TimeoutError.new("QUIC stream #{what} timed out")
          end
        else
          signal.receive?
        end
      end

      private def wake(signal : Channel(Nil)) : Nil
        select
        when signal.send(nil)
        else
        end
      rescue Channel::ClosedError
      end

      private def discard_received : Nil
        dropped = @rx_bytes
        @rx.clear
        @rx_bytes = 0
        @conn.consumed(self, dropped)
      end

      # ---- the connection's side of the contract ------------------------------------------

      protected def sendable? : Bool
        return false if @blocked || @tx_dead
        @sent < @written || (@fin_queued && !@fin_sent)
      end

      # Point `vecs` at the bytes not yet handed to ngtcp2. Returns how many vectors were
      # filled, whether the FIN rides with them, and how many bytes they hold.
      protected def fill(vecs : LibNgtcp2::Vec*, max : Int32) : {Int32, Bool, UInt64}
        count = 0
        given = 0_u64
        index = @cursor
        offset = @cursor_off
        while count < max && index < @chunks.size
          chunk = @chunks[index]
          rest = chunk + offset
          unless rest.empty?
            # A struct read through a pointer is a copy: assign the whole element.
            vecs[count] = LibNgtcp2::Vec.new(base: rest.to_unsafe, len: LibC::SizeT.new(rest.size))
            count += 1
            given += rest.size
          end
          index += 1
          offset = 0
        end
        {count, @fin_queued && !@fin_sent && @sent + given == @written, given}
      end

      # ngtcp2 took `n` of the bytes `fill` offered, and the FIN when `fin`.
      protected def sent(n : UInt64, fin : Bool) : Nil
        @sent += n
        left = n
        while left > 0 && @cursor < @chunks.size
          room = (@chunks[@cursor].size - @cursor_off).to_u64
          if left >= room
            left -= room
            @cursor += 1
            @cursor_off = 0
          else
            @cursor_off += left.to_i
            left = 0_u64
          end
        end
        @fin_sent = true if fin
      end

      # The peer acknowledged every byte below stream offset `upto`.
      protected def acked(upto : UInt64) : Nil
        while chunk = @chunks.first?
          break if @base + chunk.size > upto || @cursor == 0
          @chunks.shift
          @base += chunk.size
          @cursor -= 1
        end
        wake(@tx_signal)
      end

      protected def received(data : Bytes, fin : Bool) : Nil
        if @abandoned
          @conn.consumed(self, data.size)
        elsif !data.empty?
          @rx << data.dup
          @rx_bytes += data.size
        end
        @rx_fin = true if fin
        wake(@rx_signal)
      end

      protected def peer_reset(code : UInt64) : Nil
        return if @rx_fin
        @reset_code = code
        discard_received
        wake(@rx_signal)
      end

      protected def peer_stopped(code : UInt64) : Nil
        first = @stop_code.nil?
        @stop_code = code
        @tx_dead = true
        wake(@tx_signal)
        @on_peer_stop.try(&.call(code)) if first
      end

      # ngtcp2 refused bytes for a stream whose sending side it considers over.
      protected def write_refused : Nil
        @refused = true unless @tx_dead || @fin_queued
        @tx_dead = true
        wake(@tx_signal)
      end

      protected def finished(code : UInt64?) : Nil
        @finished = true
        @reset_code ||= code unless @rx_fin
        # A closed stream is fully acknowledged or reset; either way nothing is retransmitted.
        @chunks.clear
        @cursor = 0
        @cursor_off = 0
        @base = @sent = @written
        @rx_signal.close
        @tx_signal.close
      end

      protected def connection_lost(error : Quic::Error) : Nil
        @lost = error
        @tx_dead = true
        @rx_signal.close
        @tx_signal.close
      end
    end
  end
{% end %}
