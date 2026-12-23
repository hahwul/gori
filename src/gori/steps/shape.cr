module Gori::Steps
  # What a value that changes on every run looks like, learnt from two of them: the text both
  # have at the ends, and the kind of filler between. A third value of that shape says nothing
  # about the variant; `denied` where the two had `ord-81` and `ord-82` does.
  struct Shape
    # A date or a clock inside a value. Replaced before the ends are compared, or two answers a
    # second apart would fix the minute as part of the shape.
    TIME = /\d{4}-\d\d-\d\d(?:[T ]\d\d:\d\d(?::\d\d(?:\.\d+)?)?(?:Z|[+-]\d\d:?\d\d)?)?|(?:Mon|Tue|Wed|Thu|Fri|Sat|Sun), \d\d (?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec) \d{4} \d\d:\d\d:\d\d GMT|\b\d\d:\d\d:\d\d\b/

    @prefix : String
    @suffix : String
    @shortest : Int32
    @longest : Int32
    @digits : Bool
    @spaces : Bool

    def initialize(a : String, b : String)
      ca = Shape.without_times(a).chars
      cb = Shape.without_times(b).chars
      p = Shape.common_prefix(ca, cb)
      s = Shape.common_suffix(ca, cb, p)
      @prefix = ca[0, p].join
      @suffix = ca[ca.size - s, s].join
      fillers = {ca[p, ca.size - p - s], cb[p, cb.size - p - s]}
      @shortest, @longest = fillers.minmax_of(&.size)
      @digits = fillers.all?(&.any?(&.ascii_number?))
      @spaces = fillers.any?(&.any?(&.whitespace?))
    end

    # `v` as `without_times` left it: the caller asks many shapes about one value.
    def fits?(v : String) : Bool
      return false if v.size < @prefix.size + @suffix.size
      return false unless v.starts_with?(@prefix) && v.ends_with?(@suffix)
      filler = v[@prefix.size, v.size - @prefix.size - @suffix.size]
      return false unless @shortest // 2 <= filler.size <= @longest * 2
      return false if @digits && filler.each_char.none?(&.ascii_number?)
      @spaces || filler.each_char.none?(&.whitespace?)
    end

    def self.without_times(s : String) : String
      s.gsub(TIME, "<time>")
    end

    # Cut back to the start of a word, so `ord-81` and `ord-82` share `ord-` and not `ord-8`.
    protected def self.common_prefix(a : Array(Char), b : Array(Char)) : Int32
      limit = {a.size, b.size}.min
      n = 0
      while n < limit && a[n] == b[n]
        n += 1
      end
      return n if n == a.size && n == b.size
      while n > 0 && a[n - 1].alphanumeric?
        n -= 1
      end
      n
    end

    protected def self.common_suffix(a : Array(Char), b : Array(Char), prefix : Int32) : Int32
      limit = {a.size, b.size}.min - prefix
      n = 0
      while n < limit && a[-1 - n] == b[-1 - n]
        n += 1
      end
      while n > 0 && a[-n].alphanumeric?
        n -= 1
      end
      # Padding alone (`==`) is part of the filler: a third token may be padded differently.
      a.last(n).any? { |c| c.alphanumeric? || c == '"' || c == '>' } ? n : 0
    end
  end
end
