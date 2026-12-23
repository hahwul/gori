require "../repeater/diff"
require "./shape"

module Gori::Steps
  # Bodies as text that can be compared.
  module BodyText
    # Past this a body is compared by size and digest: a line diff over megabytes would hold the
    # fiber the TUI paints on.
    MAX = 512 * 1024

    # A byte that is not UTF-8 gets a code point of its own from here on, so a page in another
    # charset still compares byte for byte. Scrubbed, two different words would look the same.
    FOREIGN = 0xF700

    # nil when the body is binary or too large.
    def self.of(body : Bytes?) : String?
      return "" if body.nil?
      return nil if body.size > MAX || body.includes?(0_u8)
      text = String.new(body)
      return text if text.valid_encoding?
      String.build(text.bytesize) do |io|
        reader = Char::Reader.new(text)
        while reader.has_next?
          io << (reader.error.try { |byte| (FOREIGN + byte).chr } || reader.current_char)
          reader.next_char
        end
      end
    end

    # The other way, for the eye: `\xB0`.
    def self.legible(text : String) : String
      return text if text.ascii_only?
      text.gsub { |c| FOREIGN + 0x80 <= c.ord <= FOREIGN + 0xFF ? "\\x%02X" % (c.ord - FOREIGN) : c }
    end

    # The text as units a line diff can compare. Minified HTML is one line, so a page with a long
    # one is split at its tags too.
    def self.units(text : String) : Array(String)
      units = [] of String
      text.each_line do |line|
        if line.size > 300 && line.includes?('<')
          line.split(/(?=<)/) { |part| units << part.strip unless part.blank? }
        else
          units << line.rstrip
        end
      end
      units
    end
  end

  # The normal run's body, line by line, with what a second normal run changed about it. What
  # was learnt about a line holds for that line alone: a page has an order number on one row and
  # the total on the next, and the total must not pass for another order number.
  class TextReference
    # Moving lines remembered.
    MAX_SHAPES = 2_000
    # How far past its place a moving line is looked for, where lines came or went around it.
    LOOKAHEAD = 40

    # Lines the two normal runs disagree on.
    getter moved = 0
    @lines : Array(String)

    def initialize(first : Array(String), second : Array(String)? = nil)
      @shapes = {} of Int32 => Shape
      # Lines only one of the two runs had, and what such a line looks like without its ids: a
      # list on a page gets a row per run.
      @optional = Set(String).new
      @growing = Set(String).new
      @lines = first
      learn(first, second) if second
    end

    # Each changed line as `{was, now}`, and whether the bodies were too long to compare whole.
    def changes(body : Array(String)) : {Array({String?, String?}), Bool}
      theirs = body.reject { |line| @optional.includes?(line) }
      plain = {} of Int32 => String
      same = ->(i : Int32, j : Int32) do
        if @lines[i] == theirs[j]
          true
        elsif shape = @shapes[i]?
          shape.fits?(plain.put_if_absent(j) { Shape.without_times(theirs[j]) })
        else
          false
        end
      end
      head, tail = even_ends(theirs.size, same)
      found = [] of {String?, String?}
      cut = TextReference.hunks(@lines[head, @lines.size - head - tail], theirs[head, theirs.size - head - tail]) do |gone, came|
        gone, came = unmatched(gone.map(&.+(head)), came.map(&.+(head)), same)
        gone = without_growth(gone, gone.size - came.size) { |i| @lines[i] }
        came = without_growth(came, came.size - gone.size) { |j| theirs[j] }
        {gone.size, came.size}.max.times { |k| found << {gone[k]?.try { |i| @lines[i] }, came[k]?.try { |j| theirs[j] }} }
      end
      {found, cut}
    end

    private def learn(first : Array(String), second : Array(String)) : Nil
      shapes = {} of Int32 => Shape
      TextReference.hunks(first, second) do |gone, came|
        paired = {gone.size, came.size}.min
        @moved += {gone.size, came.size}.max
        paired.times { |k| shapes[gone[k]] = Shape.new(first[gone[k]], second[came[k]]) if shapes.size < MAX_SHAPES }
        gone.skip(paired).each { |i| comes_and_goes(first[i]) }
        came.skip(paired).each { |j| comes_and_goes(second[j]) }
      end
      @lines = [] of String
      first.each_with_index do |line, i|
        next if @optional.includes?(line)
        shapes[i]?.try { |shape| @shapes[@lines.size] = shape }
        @lines << line
      end
    end

    private def comes_and_goes(line : String) : Nil
      @optional << line
      @growing << TextReference.without_ids(line)
    end

    # `lines` less those one side has more of (`surplus`) that look like a row of such a list. A
    # line in the place of another one stays: it is a value that changed.
    private def without_growth(lines : Array(Int32), surplus : Int32, & : Int32 -> String) : Array(Int32)
      return lines if surplus <= 0 || @growing.empty?
      lines.reject do |i|
        next false unless surplus > 0 && @growing.includes?(TextReference.without_ids(yield i))
        surplus -= 1
        true
      end
    end

    # Where two long pages with the same number of lines differ: in place, as a rule. nil to diff.
    private def self.in_place(a : Array(String), b : Array(String)) : Array(Int32)?
      return unless a.size == b.size && a.size > Repeater::Diff::MAX_LINES
      apart = (0...a.size).reject { |i| a[i] == b[i] }
      apart if apart.size <= MAX_SHAPES
    end

    protected def self.without_ids(line : String) : String
      line.gsub(/\w*\d\w*/, "0")
    end

    # Lines equal, or moving as expected, from the top and from the bottom. A page mostly differs
    # in a few places, and this keeps the rest out of the diff and under its limit.
    private def even_ends(size : Int32, same : Proc(Int32, Int32, Bool)) : {Int32, Int32}
      limit = {@lines.size, size}.min
      head = 0
      while head < limit && same.call(head, head)
        head += 1
      end
      tail = 0
      while tail < limit - head && same.call(@lines.size - 1 - tail, size - 1 - tail)
        tail += 1
      end
      {head, tail}
    end

    # What is left of a changed place once its moving lines found theirs.
    private def unmatched(gone : Array(Int32), came : Array(Int32), same : Proc(Int32, Int32, Bool)) : {Array(Int32), Array(Int32)}
      if gone.size == came.size
        pairs = gone.zip(came).reject { |i, j| same.call(i, j) }
        return {pairs.map(&.[0]), pairs.map(&.[1])}
      end
      left = [] of Int32
      extra = [] of Int32
      at = 0
      gone.each do |i|
        hit = @shapes.has_key?(i) ? (at...{came.size, at + LOOKAHEAD}.min).find { |k| same.call(i, came[k]) } : nil
        next left << i unless hit
        extra.concat(came[at...hit])
        at = hit + 1
      end
      {left, extra.concat(came[at..])}
    end

    # Every run of changed lines, as the line numbers of each side. True when the two are too far
    # apart to diff whole.
    protected def self.hunks(a : Array(String), b : Array(String), & : Array(Int32), Array(Int32) ->) : Bool
      if apart = in_place(a, b)
        apart.each { |i| yield [i], [i] }
        return false
      end
      rows, cut = Repeater::Diff.lines_past_cap(a, b)
      gone = [] of Int32
      came = [] of Int32
      ia = ib = 0
      rows.each do |row|
        if row.kind.same?
          yield gone, came unless gone.empty? && came.empty?
          gone = [] of Int32
          came = [] of Int32
        end
        unless row.kind.add?
          gone << ia if row.kind.del?
          ia += 1
        end
        unless row.kind.del?
          came << ib if row.kind.add?
          ib += 1
        end
      end
      yield gone, came unless gone.empty? && came.empty?
      cut
    end
  end
end
