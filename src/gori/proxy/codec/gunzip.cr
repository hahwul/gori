require "compress/gzip"

lib LibZ
  fun inflateReset(stream : ZStream*) : Error
end

module Gori::Proxy::Codec
  # One gzip member that is all in memory, which is nearly every compressed body a server sends.
  # `Compress::Gzip::Reader` sets up a new inflate state, a window and two 32 KiB buffers for each
  # one: about 100 KiB of garbage to read a 2 KiB response, and `body:` and the search index read
  # tens of thousands. This keeps one zlib stream and allocates the output alone.
  module Gunzip
    WHOLE = LibZ::MAX_BITS + 16 # zlib reads the header and checks the trailer itself

    # On the heap: a C struct in a class variable is initialized on first use, over what zlib put there.
    @@stream : LibZ::ZStream*?
    @@reuse = false
    @@scratch = Bytes.empty

    # A larger scratch buffer is not kept between two `reusing` blocks.
    SCRATCH_KEPT = 1024 * 1024

    # Inside the block each output overwrites the last, for a reader that is done with one body
    # before it asks for the next. The block must not yield to another fiber.
    def self.reusing(&)
      @@reuse = true
      yield
    ensure
      @@reuse = false
      @@scratch = Bytes.empty if @@scratch.size > SCRATCH_KEPT
    end

    # What `ContentDecode` returns for `data`, `{bytes, ended cleanly}`, holding at most `max_out`.
    # nil for all it does not settle: a second member, bytes after the trailer, corrupt data, and a
    # stream cut before its first byte. `size` is the first capacity of the output.
    #
    # The stream is shared: a call runs start to finish without yielding.
    def self.read(data : Bytes, max_out : Int32, size : Int32) : {Bytes, Bool}?
      stream = open(data) || return nil
      reuse = @@reuse && !in_scratch?(data)
      room = {max_out.to_i64 + 1, Int32::MAX.to_i64}.min.to_i32 # one more says the stream went on past the cap
      buffer = output({size, 64}.max.clamp(..room), reuse)
      used = 0
      loop do
        full = {buffer.size, room}.min
        stream.value.next_out = buffer.to_unsafe + used
        stream.value.avail_out = (full - used).to_u32
        status = LibZ.inflate(stream, LibZ::Flush::NO_FLUSH)
        used = full - stream.value.avail_out.to_i32
        return nil unless status.ok? || status.stream_end? || status.buf_error?
        return {buffer[0, max_out], false} if used > max_out
        return stream.value.avail_in == 0 ? {buffer[0, used], true} : nil if status.stream_end?
        # Room left, so it is the input that ran out. Or there is no more room to give.
        return used == 0 ? nil : {buffer[0, used], false} if used < full || full == room
        grown = output((full.to_i64 * 2).clamp(..room).to_i32, reuse)
        buffer[0, used].copy_to(grown)
        buffer = grown
      end
    end

    private def self.output(size : Int32, reuse : Bool) : Bytes
      return @@scratch if reuse && @@scratch.size >= size
      buffer = Bytes.new(GC.malloc_atomic(size).as(UInt8*), size)
      @@scratch = buffer if reuse
      buffer
    end

    # gzip inside gzip: the next layer's input is the last one's output.
    private def self.in_scratch?(data : Bytes) : Bool
      from = @@scratch.to_unsafe
      from <= data.to_unsafe < from + @@scratch.size
    end

    private def self.open(data : Bytes) : LibZ::ZStream*?
      return nil if data.empty?
      stream = fresh || return nil
      stream.value.next_in = data.to_unsafe
      stream.value.avail_in = data.size.to_u32
      stream
    end

    private def self.fresh : LibZ::ZStream*?
      if stream = @@stream
        return LibZ.inflateReset(stream).ok? ? stream : nil
      end
      # `zalloc` stays null: zlib's own malloc, for the one state the process keeps.
      stream = Pointer(LibZ::ZStream).malloc(1)
      return nil unless LibZ.inflateInit2(stream, WHOLE, LibZ.zlibVersion, sizeof(LibZ::ZStream)).ok?
      @@stream = stream
    end
  end
end
