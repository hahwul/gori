require "../time_slice"
require "./socket_tuning"

module Gori::Proxy
  # Raw bidirectional byte pumps. Used for the CONNECT blind tunnel (when TLS
  # MITM is off) and as a fallback for protocol upgrades (e.g. WebSocket 101)
  # until those get first-class capture.
  module Pump
    BUFSIZE         = 64 * 1024
    HALF_CLOSE_IDLE = 5.seconds

    @@forwarded = 0_i64

    # Bytes every `copy` has moved, process-wide and cumulative. A blind tunnel writes nothing to
    # the Store and allocates nothing per chunk, so this is the only sign it is busy (`IdleGc`).
    def self.forwarded : Int64
      @@forwarded
    end

    private class Transfer
      getter bytes = 0_i64
      property? eof = false
      property last_delivery : Time::Instant? = nil

      def delivered(size : Int32) : Nil
        @bytes &+= size
        @last_delivery = Time.instant if @last_delivery
      end
    end

    # Copies bytes in both directions. A TCP FIN ends only that direction, so propagate
    # it as a write shutdown and let the other direction drain while it makes progress.
    #
    # Returns how much each direction moved, named for the ARGUMENTS: `a_to_b` is what flowed
    # out of `a` and into `b`. A blind tunnel understands nothing about the bytes it carries, so
    # the count is the only honest thing it can report about them — the non-WebSocket 101 notice
    # (#736) is built from it. Callers that only pipe may ignore the value.
    def self.blind_tunnel(a : IO, b : IO, *, half_close_idle : Time::Span = HALF_CLOSE_IDLE) : {a_to_b: Int64, b_to_a: Int64}
      done = Channel(Transfer).new(2)
      a_to_b = Transfer.new
      b_to_a = Transfer.new
      spawn relay(a, b, a_to_b, done)
      spawn relay(b, a, b_to_a, done)
      finished = if (left = raw_tcp(a)) && (right = raw_tcp(b))
                   wait_for_raw_tunnel(left, right, a_to_b, b_to_a, done, half_close_idle)
                 else
                   wait_for_tunnel(a, done)
                 end
      # Closing both legs wakes any copy still parked in read or write.
      a.close rescue nil
      b.close rescue nil
      (2 - finished).times { done.receive }
      {a_to_b: a_to_b.bytes, b_to_a: b_to_a.bytes}
    end

    # Return how many copies finished before both legs need to close. On Windows, a TCP
    # shutdown can leave a queued read parked, so also wait for the explicit stop signal.
    private def self.wait_for_raw_tunnel(left : TCPSocket, right : TCPSocket, a_to_b : Transfer, b_to_a : Transfer,
                                         done : Channel(Transfer), idle : Time::Span) : Int32
      stop = left.gori_proxy_stop_signal
      select
      when first = done.receive
        return 1 unless first.eof? && !stop.closed?
        from_left = first.same?(a_to_b)
        return 1 unless finish_writing(from_left ? right : left)
        drain(done, from_left ? b_to_a : a_to_b, idle, stop) ? 2 : 1
      when stop.receive?
        0
      end
    end

    private def self.wait_for_tunnel(a : IO, done : Channel(Transfer)) : Int32
      stop = SocketTuning.underlying_socket(a).as?(TCPSocket).try(&.gori_proxy_stop_signal)
      unless stop
        done.receive
        return 1
      end
      select
      when done.receive
        1
      when stop.receive?
        0
      end
    end

    private def self.relay(src : IO, dst : IO, transfer : Transfer, done : Channel(Transfer)) : Nil
      copy(src, dst, transfer)
      done.send(transfer)
    end

    private def self.raw_tcp(io : IO) : TCPSocket?
      case io
      when TCPSocket then io
      when PrefixIO  then raw_tcp(io.inner)
      end
    end

    private def self.finish_writing(socket : TCPSocket) : Bool
      socket.close_write
      true
    rescue IO::Error
      false
    end

    # A watchdog also covers a read or write already parked when the FIN arrived.
    # Observe delivery only during the drain. Each forwarded chunk renews the idle window.
    private def self.drain(done : Channel(Transfer), active : Transfer, idle : Time::Span, stop : Channel(Nil)) : Bool
      active.last_delivery = Time.instant
      while last_delivery = active.last_delivery
        remaining = idle - (Time.instant - last_delivery)
        return false if remaining <= Time::Span.zero
        select
        when done.receive
          return true
        when stop.receive?
          return false
        when timeout(remaining)
        end
      end
      false
    end

    # One-direction copy until EOF/error, returning the bytes forwarded. Tolerant: a broken
    # pipe just ends it — and still reports what got through before it broke, because a reset
    # tunnel carried exactly as much as it carried.
    def self.copy(src : IO, dst : IO) : Int64
      transfer = Transfer.new
      copy(src, dst, transfer)
      transfer.bytes
    end

    private def self.copy(src : IO, dst : IO, transfer : Transfer) : Nil
      buf = Bytes.new(BUFSIZE)
      reads = 0_i64
      while (n = src.read(buf)) > 0
        dst.write(buf[0, n])
        dst.flush
        transfer.delivered(n)
        @@forwarded &+= n
        reads &+= 1
        TimeSlice.tick(reads)
      end
      transfer.eof = true
    rescue
      # Leave EOF false on transport failure, and retain the bytes forwarded so far.
    end
  end
end
