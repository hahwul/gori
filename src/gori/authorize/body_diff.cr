module Gori
  module Authorize
    # Two decoded bodies of one shape, compared value by value: the same separators in the same
    # places, and between them values that are equal or not. nil when the shapes differ, which is
    # the answer that claims nothing.
    #
    # With a third body, the baseline's answer to the same request sent again, it tells the values
    # that change on every request (a CSRF token, a nonce, a timestamp) from the ones that differ
    # because somebody else asked. One pass over the bodies, nothing copied.
    module BodyDiff
      # Bodies past this are not walked.
      MAX_BODY = 2 * 1024 * 1024
      # A page is worth asking about again only when most of it stood still: an endpoint that
      # answers with little but a fresh token says nothing by answering everybody.
      STABLE_SHARE = 4

      # Bytes a base64, hex, UUID or JWT value never holds, so a fresh token never changes how many
      # values a body has.
      SEPARATORS = " \t\r\n\"'<>,;:&?(){}[]".to_slice
      SEPARATOR  = Slice(Bool).new(256) { |b| SEPARATORS.includes?(b.to_u8) }

      # `moving`: values that differ here and change on every request, once a third body says so.
      # `fixed`: the ones it shows to stand still for the baseline. `stable`/`shifting`: bytes on
      # each side of that line.
      record Report, moving : Int32, fixed : Int32, stable : Int64, shifting : Int64 do
        def mostly_stable? : Bool
          @stable >= @shifting * STABLE_SHARE
        end

        def differing : Int32
          @moving + @fixed
        end
      end

      # The next value of a body and the separators before it.
      private class Walk
        getter gap = Bytes.empty
        getter value = Bytes.empty

        def initialize(@body : Bytes)
          @at = 0
        end

        def done? : Bool
          @at >= @body.size
        end

        def next? : Bool
          return false if done?
          @gap = take(true)
          @value = take(false)
          true
        end

        # Locals and a pointer: this loop is nearly all a comparison costs.
        private def take(separators : Bool) : Bytes
          ptr = @body.to_unsafe
          stop = @body.size
          from = at = @at
          while at < stop && SEPARATOR.unsafe_fetch(ptr[at]) == separators
            at &+= 1
          end
          @at = at
          @body[from, at - from]
        end
      end

      # What a walk has found so far. A value that differs in ten places counts once.
      private class Tally
        def initialize
          @moving = Set(Bytes).new
          @fixed = Set(Bytes).new
          @stable = @shifting = 0_i64
        end

        def add(base : Bytes, other : Bytes, again : Bytes?) : Nil
          moved = (again || other) != base
          moved ? (@shifting += base.size) : (@stable += base.size)
          return if other == base
          fresh = moved && (again.nil? || BodyDiff.fits?(base, again, other))
          (fresh ? @moving : @fixed) << base
        end

        def report : Report
          Report.new(@moving.size, @fixed.size, @stable, @shifting)
        end
      end

      def self.compare(base : Bytes, other : Bytes, again : Bytes? = nil) : Report?
        return nil if {base.size, other.size, again.try(&.size) || 0}.max > MAX_BODY
        one, two, three = Walk.new(base), Walk.new(other), again.try { |body| Walk.new(body) }
        tally = Tally.new
        while one.next?
          return nil unless two.next? && one.gap == two.gap
          return nil if three && !(three.next? && one.gap == three.gap)
          tally.add(one.value, two.value, three.try(&.value))
        end
        tally.report if two.done? && (three.nil? || three.done?)
      end

      # Could `other` be one more value of what gave the baseline `one` and then `two`? About as
      # long, and holding whatever whole words the two share at either end: in `/u/5/x1` and
      # `/u/5/x2` only the last part moves, and `/u/9/x3` is not a third of them.
      def self.fits?(one : Bytes, two : Bytes, other : Bytes) : Bool
        short, long = {one.size, two.size}.minmax
        return false if other.size > long * 2 + 4 || other.size * 2 + 4 < short
        return true if {one, two, other}.all? { |v| number?(v) }
        head = shared(short) { |i| one[i] == two[i] }
        while head > 0 && word?(one[head - 1])
          head -= 1
        end
        tail = shared(short - head) { |i| one[one.size - 1 - i] == two[two.size - 1 - i] }
        while tail > 0 && word?(one[one.size - tail])
          tail -= 1
        end
        return false if other.size < head + tail
        other[0, head] == one[0, head] && other[other.size - tail, tail] == one[one.size - tail, tail]
      end

      private def self.shared(most : Int32, & : Int32 -> Bool) : Int32
        n = 0
        while n < most && yield n
          n += 1
        end
        n
      end

      private def self.number?(value : Bytes) : Bool
        value.all? { |b| b.unsafe_chr.ascii_number? || b == 0x2e_u8 }
      end

      private def self.word?(byte : UInt8) : Bool
        byte >= 0x80_u8 || byte.unsafe_chr.ascii_alphanumeric?
      end
    end
  end
end
