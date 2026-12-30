module Gori::Proxy::Codec
  # The output buffers of the decoders, written over by one body after another, for a reader that is done
  # with a body before it asks for the next: ten thousand responses otherwise allocate ten thousand times
  # their decoded size, and the garbage collector's share of a passive scan was a sixth of its time.
  class Scratch
    @@current : Scratch?

    @io = IO::Memory.new(0)
    @bytes = Bytes.empty

    # At most `kept` bytes of each buffer stay from one body to the next. A larger body gets one of its own.
    def initialize(@kept : Int32 = 1024 * 1024)
    end

    # What a decoder returns inside the block is good until the next decode in a `use` of this scratch.
    # The block must not yield to another fiber.
    def use(&)
      before, @@current = @@current, self
      yield
    ensure
      @@current = before
    end

    # Nobody reads the last output any more: a buffer that grew past that is let go.
    def trim : self
      @io = IO::Memory.new(0) if @io.bytesize > @kept
      self
    end

    # An empty buffer for the output of about `size` bytes that `input` decodes to.
    def self.io(size : Int32, input : Bytes) : IO::Memory
      return IO::Memory.new(size) unless scratch = @@current
      scratch.io(size, input)
    end

    # `size` bytes or more, with anything in them.
    def self.bytes(size : Int32, input : Bytes) : Bytes
      return allocate_bytes(size) unless scratch = @@current
      scratch.bytes(size, input)
    end

    protected def io(size : Int32, input : Bytes) : IO::Memory
      return IO::Memory.new(size) if size > @kept || inside?(input, @io.to_slice)
      return @io = IO::Memory.new(size) if @io.bytesize == 0
      @io.clear
      @io
    end

    protected def bytes(size : Int32, input : Bytes) : Bytes
      return Scratch.allocate_bytes(size) if size > @kept || inside?(input, @bytes)
      @bytes = Scratch.allocate_bytes(size) if @bytes.size < size
      @bytes
    end

    # gzip inside gzip: the next layer's input is the last one's output.
    private def inside?(input : Bytes, output : Bytes) : Bool
      from = output.to_unsafe
      from <= input.to_unsafe < from + output.size
    end

    protected def self.allocate_bytes(size : Int32) : Bytes
      Bytes.new(GC.malloc_atomic(size).as(UInt8*), size)
    end
  end
end
