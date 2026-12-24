module Gori::Fuzz
  # Bounds how many BYTES a queue of results holds, beside the channel's own bound on how many
  # rows. 256 rows of a 2 MB response are half a gigabyte, and a channel counts them as 256.
  #
  # The producer calls `acquire` before it queues a row and the consumer `release` once it has
  # taken that row. Admission is in arrival order, so a large row is not passed for ever by small
  # ones, and a row larger than the whole budget goes through alone.
  class ByteGate
    private record Waiter, bytes : Int64, ready : Channel(Nil)

    getter held = 0_i64

    def initialize(@budget : Int64)
      raise ArgumentError.new("byte budget must be positive") if @budget <= 0
      @waiters = Deque(Waiter).new
      @closed = false
    end

    def acquire(bytes : Int64) : Nil
      return if @closed
      if @waiters.empty? && fits?(bytes)
        @held += bytes
        return
      end
      waiter = Waiter.new(bytes, Channel(Nil).new(1))
      @waiters << waiter
      waiter.ready.receive # charged by the `admit` that let it in
    end

    def release(bytes : Int64) : Nil
      @held -= bytes
      admit
    end

    # Nothing will be released again: let every waiter go, and hold nobody from here on.
    def close : Nil
      @closed = true
      while waiter = @waiters.shift?
        waiter.ready.send(nil)
      end
    end

    private def fits?(bytes : Int64) : Bool
      @held <= 0 || @held + bytes <= @budget
    end

    private def admit : Nil
      while (waiter = @waiters.first?) && fits?(waiter.bytes)
        @waiters.shift
        @held += waiter.bytes
        waiter.ready.send(nil)
      end
    end
  end
end
