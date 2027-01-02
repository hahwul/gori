require "./shape"
require "../ascii_bytes"

module Gori::Fuzz::Shape
  # The last few pages of a run with where their folding stood along the way. A page that differs
  # from one of them by a token, a clock or an echoed payload is folded around the difference
  # only: what stands before it and after it folds as it did there. The keys are those of
  # `Shape.body_keys`.
  class PageFolds
    KEEP = 4
    # A smaller page is folded as soon as it is compared.
    LEAST = 2048

    def initialize
      @pages = [] of Page
      @pause = 0
      @wasted = 0
    end

    # {masked, unmasked}, as `Shape.keys`.
    def keys(body : Bytes, needles : Array(Bytes)) : {BodyKey, BodyKey}
      plain = plain(body)
      {masked(body, needles, plain), plain}
    end

    # The key of `body` with nothing masked.
    def plain(body : Bytes) : BodyKey
      return Shape.body_key(body) if body.size < LEAST
      bytes = Shape.window(body)
      if guide = nearest(bytes, NO_NEEDLES)
        key = Shape.fold(bytes, NO_NEEDLES, BODY_UNITS, guide) { }
        return Shape.cut(key, body) if guide.worth_it? ? serve(guide.page) : waiting?
      end
      Shape.cut(remember(body, bytes), body)
    end

    # The key with `needles` masked: `plain`, the key without, when none of them is.
    def masked(body : Bytes, needles : Array(Bytes), plain : BodyKey) : BodyKey
      bytes = Shape.window(body)
      return plain if needles.none? { |needle| AsciiBytes.index(bytes, needle) }
      guide = nearest(bytes, needles) if body.size >= LEAST
      key = guide ? Shape.fold(bytes, needles, BODY_UNITS, guide) { } : Shape.body_key(body, needles)
      key.hit ? Shape.cut(key, body) : plain
    end

    def clear : Nil
      @pages.clear
    end

    private def nearest(bytes : Bytes, needles : Array(Bytes)) : Guide?
      best = nil
      @pages.each do |page|
        guide = Guide.new(page, bytes, needles)
        return guide if guide.shared * 2 >= bytes.size
        best = guide if best.nil? || guide.shared > best.shared
      end
      best
    end

    private def serve(page : Page) : Bool
      page.served = true
      if at = @pages.index(&.same?(page))
        @pages.unshift(@pages.delete_at(at)) if at > 0
      end
      true
    end

    # Of a target whose pages share nothing, keeping one is a second fold for no use: each that
    # served no other page makes the next wait longer.
    private def waiting? : Bool
      return false if @pause == 0
      @pause -= 1
      true
    end

    private def remember(body : Bytes, bytes : Bytes) : BodyKey
      last = @last
      @wasted = last && !last.served? ? Math.min(@wasted * 2 + 1, 63) : 0
      @pause = @wasted
      # A copy when cut, so the rest of a large body is not held with it.
      page = Page.new(bytes.size == body.size ? bytes : bytes.dup)
      key = Shape.fold(bytes, NO_NEEDLES, BODY_UNITS, page) { }
      @pages.unshift(page)
      @pages.pop if @pages.size > KEEP
      @last = page
      key
    end

    @last : Page? = nil

    # A page and its marks: where its folding stood, each `EVERY` bytes or a little more.
    private class Page
      EVERY = 256

      getter bytes : Bytes
      getter marks = [PageMark.new(0, 0, 0, 0_u64)]
      # Whether another page was folded by it.
      property? served = false
      @last = 0

      def initialize(@bytes : Bytes)
      end

      @[AlwaysInline]
      def advance(i : Int32, units : Int32, sink : Sink) : {Int32, Int32, Sink}
        if i - @last >= EVERY
          @last = i
          @marks << PageMark.new(i, units, sink.steps, sink.hash)
        end
        {i, units, sink}
      end

      def stopped(at : Int32) : Nil
      end
    end

    # Moves the folding of `bytes` on past what it shares with `page`, from one mark to another.
    #
    # At a mark the rest of the folding depends on the bytes ahead alone. So where the two pages
    # hold the same bytes from a mark on, both fold the same up to any later mark, as long as
    # none of what the folding looks at differs: it looks up to `BLOB_MIN` bytes ahead, and for
    # `needles`, none of which may start on the way.
    private class Guide
      getter page : Page
      # How many bytes the pages share at their heads and tails.
      getter shared : Int32

      # How far on the shared tail of `bytes` stands, and where it starts.
      @shift : Int32
      @tail_from : Int32
      # Up to here both hold the same bytes at the same place, from where the last look was.
      @same_to : Int32
      # Where each needle occurs next, as of the last look.
      @upcoming : Array(Int32)
      # The next place worth a look: a mark, or the start of the shared tail.
      @due = 0
      @skipped = 0
      @stopped = 0

      def initialize(@page : Page, @bytes : Bytes, @needles : Array(Bytes))
        known = @page.bytes
        @shift = @bytes.size - known.size
        most = Math.min(@bytes.size, known.size)
        @same_to = Shape.same_head(known.to_unsafe, @bytes.to_unsafe, most)
        tail = Shape.same_tail(known.to_unsafe + known.size, @bytes.to_unsafe + @bytes.size, most - @same_to)
        @tail_from = @bytes.size - tail
        @shared = @same_to + tail
        @upcoming = Array(Int32).new(@needles.size, -1)
      end

      # Whether it spared half of the folding.
      def worth_it? : Bool
        @skipped * 2 >= @stopped
      end

      def stopped(at : Int32) : Nil
        @stopped = at
      end

      @[AlwaysInline]
      def advance(i : Int32, units : Int32, sink : Sink) : {Int32, Int32, Sink}
        i < @due ? {i, units, sink} : leap(i, units, sink)
      end

      private def leap(i : Int32, units : Int32, sink : Sink) : {Int32, Int32, Sink}
        marks = @page.marks
        shift = shift_at(i)
        from = marks.bsearch { |mark| mark.at + shift >= i }
        if from && from.at + shift == i
          to = last_mark(from, i, shift, units)
          if to.at > from.at
            sink.splice(from, to)
            units += to.units - from.units
            @skipped += to.at - from.at
            i = to.at + shift
            shift = shift_at(i)
          end
        end
        following = marks.bsearch { |mark| mark.at + shift > i }
        @due = following ? following.at + shift : Int32::MAX
        @due = Math.min(@due, @tail_from) if i < @tail_from
        {i, units, sink}
      end

      private def shift_at(i : Int32) : Int32
        i >= @tail_from ? @shift : 0
      end

      # The last mark both pages come to alike from `from`, which stands at `i` in `bytes`.
      private def last_mark(from : PageMark, i : Int32, shift : Int32, units : Int32) : PageMark
        stop = Math.min(same_until(i), next_needle(i)) - shift
        most = from.units + BODY_UNITS - units
        marks = @page.marks
        past = marks.bsearch_index { |mark, _| mark.at > stop || mark.units > most } || marks.size
        past > 0 ? marks.unsafe_fetch(past - 1) : from
      end

      private def same_until(i : Int32) : Int32
        return @bytes.size if i >= @tail_from
        known = @page.bytes
        if i >= @same_to
          @same_to = i + Shape.same_head(known.to_unsafe + i, @bytes.to_unsafe + i, Math.min(known.size, @bytes.size) - i)
        end
        # To the end of both, there is nothing ahead that differs.
        @shift == 0 && @same_to == @bytes.size ? @same_to : @same_to - BLOB_MIN
      end

      private def next_needle(i : Int32) : Int32
        nearest = @bytes.size
        @needles.each_with_index do |needle, k|
          next if needle.empty?
          at = @upcoming.unsafe_fetch(k)
          if at < i
            at = AsciiBytes.index(@bytes, needle, i) || @bytes.size
            @upcoming[k] = at
          end
          nearest = at if at < nearest
        end
        nearest
      end
    end
  end

  private BLOCKS = {4096, 256, 1}

  # How many of the next `most` bytes are the same.
  protected def self.same_head(a : Pointer(UInt8), b : Pointer(UInt8), most : Int32) : Int32
    at = 0
    BLOCKS.each do |size|
      while at + size <= most && (a + at).memcmp(b + at, size) == 0
        at += size
      end
    end
    at
  end

  # How many of the last `most` bytes before `a` and `b` are the same.
  protected def self.same_tail(a : Pointer(UInt8), b : Pointer(UInt8), most : Int32) : Int32
    at = 0
    BLOCKS.each do |size|
      while at + size <= most && (a - at - size).memcmp(b - at - size, size) == 0
        at += size
      end
    end
    at
  end
end
