module Gori::Miner
  # A page that prints the name of every parameter it was sent and does not know: "property x
  # should not exist", "Unrecognized keys: x, y", "ignored: x". The name that is missing from it
  # is one the application knows, whatever else it does.
  class Listing
    # A response is read this far, as `Content` reads it.
    WINDOW = 1024 * 1024

    # How often the page says each word when it was not sent it, at the least: "title" is one of
    # its own words as well, and not in every answer.
    @usual = Hash(UInt64, Int32).new
    # What `watch` was told to look for, nil before.
    @watched : Sieve?

    # Names the page writes in its own way, as `ignore` was told.
    @odd = Set(String).new
    # How often it prints a name it does not know, at the least.
    getter times : Int32

    # From pages and the made-up names each of them answers, nil unless every one prints all of its
    # own.
    def self.of(pages : Array({Bytes, Array(String)})) : Listing?
      times = pages.min_of? { |(body, names)| counts(body, names).min }
      new(pages[0][0], times) if times && times > 0
    end

    # How often the page prints each of `names`.
    def self.counts(body : Bytes, names : Array(String)) : Array(Int32)
      seen = Hash(UInt64, Int32).new(0)
      each_name(body, Sieve.of(names)) { |name| seen[name] += 1 }
      names.map { |name| seen[key(name.to_slice)] }
    end

    def initialize(body : Bytes, @times : Int32 = 1)
      Listing.each_name(body) { |name| @usual[name] = usual(name) + 1 }
    end

    # Only the words that are candidates' names matter.
    def watch(names : Array(String)) : Nil
      keys = names.map { |name| Listing.key(name.to_slice) }.to_set
      @usual.select! { |key, _| keys.includes?(key) }
      @watched = Sieve.of(names.select { |name| usual(name) > 0 })
    end

    # Whether the page can be read for `name`: one that is several words to it (`user.id`, `a[b]`)
    # cannot be told missing.
    def readable?(name : String) : Bool
      !@odd.includes?(name) && name.to_slice.all? { |b| Listing.name_byte?(b) }
    end

    # The page leaves out what looks like `name` as well.
    def ignore(name : String) : Nil
      @odd << name
    end

    # Those of `names`, which `body` answers, that it prints less often than names it does not
    # know; and what it says of the other words is learned. Names it may write alike (`userId` and
    # `userid`) have to be there as often as all of them together.
    def unlisted(body : Bytes, names : Array({String, String})) : Array(String)
      sent = Hash(UInt64, Int32).new(0, initial_capacity: names.size)
      names.each { |(name, _)| sent[Listing.key(name.to_slice)] += 1 }
      counts = Hash(UInt64, Int32).new(0)
      sieve = @watched.try(&.with(names.map(&.[0])))
      Listing.each_name(body, sieve) { |key| counts[key] += 1 if sent.has_key?(key) || @usual.has_key?(key) }
      @usual.select! do |key, usual|
        next true if sent.has_key?(key) || counts[key] >= usual
        @usual[key] = counts[key]
        counts[key] > 0
      end
      names.compact_map do |(name, _)|
        key = Listing.key(name.to_slice)
        name if counts[key] < usual(key) + @times * sent[key] && readable?(name)
      end
    end

    # How often the page says `name` by itself.
    def usual(name : String) : Int32
      usual(Listing.key(name.to_slice))
    end

    private def usual(key : UInt64) : Int32
      @usual[key]? || 0
    end

    # The words of a page, those that `sieve` can tell are not wanted left out.
    def self.each_name(body : Bytes, sieve : Sieve? = nil, & : UInt64 ->) : Nil
      stop = {body.size, WINDOW}.min
      at = 0
      while at < stop
        unless NAME_BYTES.unsafe_fetch(body.unsafe_fetch(at))
          at += 1
          next
        end
        from = at
        while at < stop && NAME_BYTES.unsafe_fetch(body.unsafe_fetch(at))
          at += 1
        end
        next if sieve && !sieve.length?(at - from)
        key = key(body[from, at - from])
        yield key if sieve.nil? || sieve.key?(key)
      end
    end

    # A quick no for nearly every word of a page: most are not as long as any name looked for, and
    # most of the others do not share their last bits with one.
    struct Sieve
      @lengths = 0_u64
      @bits = StaticArray(UInt64, 64).new(0_u64)

      def self.of(names : Array(String)) : Sieve
        new.with(names)
      end

      def with(names : Array(String)) : Sieve
        names.each do |name|
          key = Listing.key(name.to_slice)
          @lengths |= bit(name.bytesize)
          @bits[(key >> 6) & 63] |= 1_u64 << (key & 63)
        end
        self
      end

      def length?(size : Int32) : Bool
        @lengths & bit(size) != 0
      end

      def key?(key : UInt64) : Bool
        @bits.unsafe_fetch((key >> 6) & 63) & (1_u64 << (key & 63)) != 0
      end

      private def bit(size : Int32) : UInt64
        1_u64 << {size, 63}.min
      end
    end

    # Whatever the page did to its case: a header name comes back in another one.
    def self.key(name : Bytes) : UInt64
      name.reduce(0x9ae16a3b2f90404f_u64) { |sum, b| sum &* 31 &+ (0x41 <= b <= 0x5a ? b | 0x20 : b) }
    end

    def self.name_byte?(b : UInt8) : Bool
      0x61 <= (b | 0x20) <= 0x7a || 0x30 <= b <= 0x39 || b == 0x5f || b == 0x2d
    end

    NAME_BYTES = Slice(Bool).new(256) { |b| name_byte?(b.to_u8) }
  end
end
