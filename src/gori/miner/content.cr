require "../fuzz/sample_facts"
require "./types"

module Gori::Miner
  # What the pages at one location say, beside how large they are.
  #
  # The length, word and line counts have to leave room for the page's own churn: 1% of a 60 KB
  # page is 600 bytes, and "Invalid sort key" is 16. A parameter that swaps one word for another
  # moves no count at all. So the calibration responses are also read as TEXT: what every one of
  # them says, and which words any of them used. A probe that lost one of the first, or says a
  # word none of them did, is a different page however well its size fits.
  #
  # A handful of samples cannot name everything a page varies, so a difference is only ever a
  # nomination: a control is asked before it is believed (`Engine#judge`), and what moved
  # in the control is `learn`ed as the page's own. Both sets therefore only ever narrow, which
  # is what lets a probe be judged again from what `read` recorded about it.
  class Content
    # What a page holds between the landmarks `from` and `to`, where 0 is the start or the end of it:
    # the sum of its words and values, and whether a word of the candidates' names is one that it
    # says there and usually does not. By their tokens and not their numbers: it may be asked about
    # when the target has turned and another page has been calibrated.
    record Gap, from : UInt64, to : UInt64, sum : UInt64, own : Bool = false do
      def place : {UInt64, UInt64}
        {from, to}
      end
    end

    # How `read` found a response to differ: agreed tokens it holds too few of, words nobody had
    # used, whether its bytes differ at all on a page that had not varied by one, by how many
    # words and values it is longer on a page that always had as many, words it says more often
    # than every page did, landmarks that follow one another the wrong way round, and gaps between
    # two of them that hold something else; and whether it says a word of the candidates' names that
    # it usually does not.
    record Moved, missing : Array(UInt64), fresh : Array(UInt64), bytes : Bool, longer : Int32,
      more : Array(UInt64) = [] of UInt64, turned : Array({UInt64, UInt64}) = [] of {UInt64, UInt64},
      gaps : Array(Gap) = [] of Gap,
      own : Bool = false do
      # Whether `other` is the same difference, as a parameter's is each time it is sent.
      def like?(other : Moved) : Bool
        (bytes && other.bytes) || (longer != 0 && longer == other.longer) ||
          share?(missing, other.missing) || share?(fresh, other.fresh) || share?(more, other.more) ||
          share?(turned, other.turned) || share?(gaps, other.gaps)
      end

      # Whether `other`, the answer to another name, moved the page where this one did. New words and
      # another order are as good as the same: a page that writes each name in its own way, or sorts
      # by it, has others for each.
      def beside?(other : Moved) : Bool
        like?(other) || !(fresh.empty? || other.fresh.empty?) || !(turned.empty? || other.turned.empty?) ||
          share?(gaps.map(&.place), other.gaps.map(&.place))
      end

      # What is left to go by beside a control that moved too: a page that writes new words for
      # anything it is sent, says others of its own more often, or puts something new anywhere, did
      # not do it for the candidate.
      def beside(control : Moved) : Moved
        copy_with(
          fresh: control.fresh.empty? ? fresh : [] of UInt64,
          more: control.more.empty? ? more : [] of UInt64,
          turned: control.turned.empty? ? turned : [] of {UInt64, UInt64},
          gaps: control.gaps.empty? ? gaps : [] of Gap)
      end

      private def share?(some : Array(T), others : Array(T)) : Bool forall T
        return false if some.empty? || others.empty?
        held = others.to_set
        some.any? { |key| held.includes?(key) }
      end
    end

    NONE = Moved.new([] of UInt64, [] of UInt64, false, 0)

    # A response is read this far. What the samples agree on is taken from a little less of
    # them, and the words they used from a little more, so text a probe adds near the top cannot
    # push either across the edge.
    WINDOW = 1024 * 1024
    MARGIN = 64 * 1024
    # Distinct tokens in a page past which it is judged by its counts alone.
    TOKENS_MAX = 65_536
    # New words of one response that are kept, the first ones: a page of nothing else needs no
    # more to be told apart, and all of them are held until it is judged.
    FRESH_MAX = 4096
    # A static page is kept whole for the byte comparison up to this size.
    EXACT_MAX = 2 * 1024 * 1024
    # Controls that each taught the run something new, before the page is taken for one that
    # never stops changing.
    LESSONS_MAX = 6

    # The pages of one calibration: `samples` answered the untouched request, `controls` the
    # location's made-up names. nil when there is nothing to hold a probe against.
    def self.of(samples : Array(Bytes), controls : Array(Bytes)) : Content?
      return nil if samples.empty? || samples.size + controls.size < 2
      content = new(samples, controls)
      content.oversized? ? nil : content
    end

    # The last bit tells a value from a word, and takes the first one's place: two numbers in a
    # row differ in nothing but the last.
    def self.token(run : UInt64, value : Bool) : UInt64
      (run << 1) | (value ? 1 : 0)
    end

    # A canary, whatever the page did to its case. One in 2,600 of them holds no digit and
    # would pass for a word.
    def self.ours?(run : Bytes) : Bool
      run.size == Canary::LEN && (run[0] | 0x20) == 0x67_u8 && (run[1] | 0x20) == 0x71_u8 && Canary.hex_tail?(run, 2, any_case: true)
    end

    # Whether these letters are a piece of something drawn at random — a script's nonce, a token
    # in base64, a UUID — and not a word. Usually its digits say so, but it may have none, or
    # have them in the next piece, past a `+` or a `-`.
    def self.random?(body : Bytes, from : Int32, size : Int32) : Bool
      return true if size >= 12 && case_changes(body[from, size]) * 5 >= size * 2
      chunk = around(body, from, size)
      return false if chunk.size < 16
      return false unless chunk.any? { |b| 0x30 <= b <= 0x39 }
      case_changes(chunk) * 4 >= chunk.size || chunk.all? { |b| b == 0x2d || b.unsafe_chr.hex? }
    end

    # The run at `from` with the base64 it stands in, 64 bytes of it to either side.
    private def self.around(body : Bytes, from : Int32, size : Int32) : Bytes
      first, last = from, from + size
      while first > 0 && from - first < 64 && code?(body[first - 1])
        first -= 1
      end
      while last < body.size && last - from < 64 && code?(body[last])
        last += 1
      end
      body[first, last - first]
    end

    # A byte base64 is written with, in either alphabet.
    private def self.code?(b : UInt8) : Bool
      0x61 <= (b | 0x20) <= 0x7a || 0x30 <= b <= 0x39 || b == 0x2b || b == 0x2f || b == 0x3d || b == 0x2d || b == 0x5f
    end

    private def self.case_changes(run : Bytes) : Int32
      (1...run.size).count { |i| (run[i] ^ run[i - 1]) & 0x20 != 0 }
    end

    # Every token seen, open-addressed: how many of it each page holds (0 for a word some page
    # used and another did not), and how many of those the page at hand has yet to show.
    @keys = Slice(UInt64).new(1024, 0_u64)
    @wanted = Slice(Int32).new(1024, 0)
    @left = Slice(Int32).new(1024, 0)
    # The words every page said equally often: saying one more often is a change as well.
    @steady = Slice(Bool).new(1024, false)
    @mask = 1023
    @used = 0
    # Tokens a page has to hold, and their occurrences.
    @agreed = 0
    @total = 0
    # Occurrences in all, when every page had as many.
    @runs : Int32?
    @exact : Bytes?
    @least : Int32
    @lost_lessons = 0
    @word_lessons = 0
    @count_lessons = 0
    @reads_words = true
    # A page's landmarks: where a word or a value first stands that each page said equally often, as
    # far as those are in the same order in all of them. They show a list that is sorted another way,
    # and they take the page apart: an advertisement that is another one each time says nothing about
    # the rest of it.
    # The number of the landmark in each slot, from 1; the slot of each number, and its token.
    @rank = Slice(Int32).new(1024, 0)
    @marks = [0]
    @named = [0_u64]
    # What each page held in the gap behind each landmark, up to the next, and nil where that varied.
    # The first gap is the one in front of them all. And, up to each landmark, the sum of the gaps
    # with the landmarks between them, and how many of the gaps vary.
    @held = [nil] of UInt64?
    @upto = [0_u64]
    @varied = [0]
    @reads_gaps = false
    # The landmarks of the page at hand, in its order: their slots, and the sum of all in front.
    @trail = [] of {Int32, UInt64}
    # The words of the candidates' names that the pages said as well: their slots. And where the page
    # at hand says such a word, as the number of `@trail` entries in front, and its slot or nil.
    @own = Slice(Bool).new(1024, false)
    @owned = [] of {Int32, Int32?}
    # Whether the page prints the names it is sent. What is around one is no more the candidate's
    # doing than the name is, and each may be put in another place.
    @prints = false
    @order_lessons = 0
    @gap_lessons = 0
    getter? oversized = false

    private def initialize(samples : Array(Bytes), controls : Array(Bytes))
      first = samples.first
      @least = samples.max_of(&.size) <= Fuzz::AnswerFacts::SMALL_BODY ? 1 : Fuzz::AnswerFacts::WORD_MIN
      @runs = survey(first)
      @wanted.copy_from(@left)
      static = steady = true
      # Every page used a word none before it did: it writes new ones each time (a nonce, a
      # feed), and so will every probe.
      restless = samples.size + controls.size > 2
      # Pages that said words more often which all before them had said equally often.
      repeats = 0
      {samples, controls}.each_with_index do |pages, kind|
        pages.each_with_index do |body, i|
          next if kind == 0 && i == 0
          if body == first
            restless = false
            next
          end
          static = false
          @left.fill(0)
          known = @used
          steady &= survey(body, only_words: true) == @runs
          restless &= @used > known
          repeats += 1 if settle(control: kind == 1)
          Fiber.yield # several large pages take long enough to hold up the proxy (P6)
        end
      end
      @runs = nil unless steady
      @reads_words = false if restless
      @steady.fill(false) if often?(repeats, samples.size + controls.size - 1)
      @exact = first.dup if static && first.size <= EXACT_MAX
      @agreed = @wanted.count { |count| count > 0 }
      @total = @wanted.sum
      @oversized = @used > TOKENS_MAX
      mark(samples + controls)
    end

    # Whether every other page did that: too many to learn each of them from a control.
    private def often?(count : Int32, pages : Int32) : Bool
      count > 1 && count * 2 >= pages
    end

    # Find the landmarks of the calibration pages, and what stays the same between them.
    private def mark(pages : Array(Bytes)) : Nil
      # Past the margin a sample is not counted as `read` counts a probe.
      return @steady.fill(false) if pages.any? { |page| page.size > WINDOW - MARGIN }
      return if @oversized
      first = pages.first
      Fuzz::AnswerFacts.each_run(first, WINDOW) do |run, _, _, value|
        key = Content.token(run, value)
        at = slot(key)
        next unless @keys.unsafe_fetch(at) == key && @wanted.unsafe_fetch(at) > 0 && @rank.unsafe_fetch(at) == 0
        @rank[at] = @marks.size
        @marks << at
        @named << key
      end
      Fiber.yield # as above
      _, gaps = follow(count(first), all: true)
      @held = Array(UInt64?).new(@marks.size, nil)
      gaps.each { |gap| @held[rank_of(gap.from)] = gap.sum }
      add_up
      @reads_gaps = true
      others = pages.reject { |body| body == first }
      # Each page has something new in a place where the ones before had not: it may be anywhere.
      restless = others.size > 2
      others.each_with_index do |body, i|
        turned, gaps = follow(count(body))
        news = vary(gaps)
        restless = false if i > 0 && !news
        loosen(turned)
        Fiber.yield # as above
      end
      @reads_gaps = false if restless
    end

    # Tick the tokens of `body` off in `@left`, and note where its landmarks are. The sum of them all.
    private def count(body : Bytes) : UInt64
      @left.copy_from(@wanted)
      @trail.clear
      sum = 0_u64
      Fuzz::AnswerFacts.each_run(body, WINDOW) do |run, from, size, value|
        next if Content.ours?(body[from, size])
        key = Content.token(run, value)
        at = slot(key)
        tick(at, sum) if @keys.unsafe_fetch(at) == key
        sum &+= Content.weight(key)
      end
      sum
    end

    # Tick the token in this slot off, with `sum` in front of it. False when the page had already said
    # it as often as every page does.
    private def tick(at : Int32, sum : UInt64) : Bool
      left = @left.unsafe_fetch(at)
      @trail << {at, sum} if @rank.unsafe_fetch(at) > 0 && left == @wanted.unsafe_fetch(at)
      @left.unsafe_put(at, left > 0 ? left - 1 : -1)
      left > 0
    end

    # What a token adds to the sum of a gap.
    protected def self.weight(key : UInt64) : UInt64
      (key ^ (key >> 31)) &* 0xbf58476d1ce4e5b9_u64
    end

    # Walk the landmarks of the page at hand, whose tokens add up to `total`: those that follow one
    # another the wrong way round, and the gaps that hold something else than they did, or `all` of
    # them. What the page says more often or less often than usual is no landmark in it.
    private def follow(total : UInt64, all : Bool = false) : {Array({UInt64, UInt64}), Array(Gap)}
      turned = [] of {UInt64, UInt64}
      gaps = [] of Gap
      last, behind, since = 0, 0_u64, 0
      @owned.select! { |(_, at)| at.nil? || @left.unsafe_fetch(at) < 0 }
      @trail.each_with_index(1) do |(at, sum), i|
        rank = @rank.unsafe_fetch(at)
        next unless @left.unsafe_fetch(at) == 0 && standing?(rank)
        if rank > last
          own = own?(since, i)
          if all || (gaps.size < FRESH_MAX && changed?(last, rank, sum &- behind, own))
            gaps << Gap.new(@named[last], @named[rank], sum &- behind, own)
          end
        elsif turned.size < FRESH_MAX
          turned << {@named[last], @named[rank]}
        end
        last, behind, since = rank, sum &+ Content.weight(@named.unsafe_fetch(rank)), i
      end
      own = own?(since, @trail.size + 1)
      gaps << Gap.new(@named[last], 0_u64, total &- behind, own) if all || changed?(last, @named.size, total &- behind, own)
      {turned, gaps}
    end

    # Whether one of `@owned` has `from` or more entries of `@trail` in front, and fewer than `to`.
    private def own?(from : Int32, to : Int32) : Bool
      own = @owned.bsearch { |(before, _)| before >= from }
      !own.nil? && own[0] < to
    end

    # Whether every page had the same in this gap, and it holds something else now. One that spans
    # landmarks this page has not in their place holds what the gaps between them do, and them.
    private def changed?(from : Int32, to : Int32, sum : UInt64, own : Bool) : Bool
      return false if !@reads_gaps || (own && @prints)
      return false unless @varied.unsafe_fetch(to) == @varied.unsafe_fetch(from)
      sum != @upto.unsafe_fetch(to) &- @upto.unsafe_fetch(from) &- Content.weight(@named.unsafe_fetch(from))
    end

    private def changed?(gap : Gap) : Bool
      (between = stretch(gap)) ? changed?(between[0], between[1], gap.sum, gap.own) : false
    end

    # The numbers of the landmarks `gap` is between, `@named.size` for the end. nil when one of them is
    # none any more.
    private def stretch(gap : Gap) : {Int32, Int32}?
      from = rank_of(gap.from)
      to = gap.to == 0 ? @named.size : rank_of(gap.to)
      {from, to} if from < to && (from > 0 || gap.from == 0)
    end

    # Work out `@upto` and `@varied`.
    private def add_up : Nil
      @upto, @varied = [0_u64], [0]
      @held.each_with_index do |held, rank|
        @upto << @upto.last &+ (held || 0_u64) &+ Content.weight(@named.unsafe_fetch(rank))
        @varied << @varied.last + (held ? 0 : 1)
      end
    end

    # Whether landmark `rank` still is one.
    private def standing?(rank : Int32) : Bool
      return false if rank == 0
      at = @marks.unsafe_fetch(rank)
      @rank.unsafe_fetch(at) == rank && @wanted.unsafe_fetch(at) > 0
    end

    # The page fills these gaps by itself. False when that is known.
    private def vary(gaps : Array(Gap)) : Bool
      news = gaps.select { |gap| changed?(gap) }
      return false if news.empty?
      each_covered(news.compact_map { |gap| stretch(gap) }.map { |(from, to)| {from, to - 1} }) { |rank| @held[rank] = nil }
      add_up
      true
    end

    # Each number that one of `stretches`, from the first to the last, covers.
    private def each_covered(stretches : Array({Int32, Int32}), & : Int32 ->) : Nil
      # How many of them begin, less those that ended, at each number.
      edges = Array(Int32).new(@named.size + 1, 0)
      stretches.each do |(first, last)|
        edges[first] += 1
        edges[last + 1] -= 1
      end
      covered = 0
      edges.each_with_index { |edge, rank| yield rank if (covered += edge) > 0 }
    end

    # The page puts these in another order by itself: neither they nor the landmarks between them
    # are any. False when that is known.
    private def loosen(turned : Array({UInt64, UInt64})) : Bool
      news = turned.select { |(before, after)| stands_turned?(before, after) }
      return false if news.empty?
      each_covered(news.map { |(before, after)| {rank_of(after), rank_of(before)} }) { |rank| unmark(rank) }
      add_up
      true
    end

    # Landmark `rank` is none, and what is on either side of it varies.
    private def unmark(rank : Int32) : Nil
      at = @marks[rank]
      @rank[at] = 0 if @rank[at] == rank
      @held[rank - 1] = @held[rank] = nil
    end

    # The number of the landmark `key`, 0 when it is none.
    private def rank_of(key : UInt64) : Int32
      (at = find(key)) ? @rank[at] : 0
    end

    # Whether these landmarks still stand the other way round than `before` and `after` tell.
    private def stands_turned?(before : UInt64, after : UInt64) : Bool
      last, rank = rank_of(before), rank_of(after)
      rank < last && standing?(rank) && standing?(last)
    end

    # Count one calibration page's tokens in `@left`, adding the ones not seen before: every
    # one, or only the words. The number of them.
    private def survey(body : Bytes, only_words : Bool = false) : Int32
      runs = 0
      Fuzz::AnswerFacts.each_run(body, WINDOW + MARGIN) do |run, from, size, value|
        next @prints = true if Content.ours?(body[from, size])
        # As `read` counts them: it takes one that ends with its window for cut.
        runs += 1 if from + size < WINDOW || body.size <= WINDOW
        key = Content.token(run, value)
        at = slot(key)
        unless @keys.unsafe_fetch(at) == key
          long = !value && size >= @least
          next if (only_words && !(long && !Content.random?(body, from, size))) || @used > TOKENS_MAX
          at = add(key)
          @steady[at] = long && !only_words
        end
        @left[at] += 1 if from + size <= WINDOW - MARGIN
      end
      runs
    end

    # What a sample holds as many of as the first one, and a control no fewer of, is agreed on:
    # what the page drops because it was handed unknown parameters is not a candidate's doing.
    # True when the page said a word more often that all before it had said equally often.
    private def settle(control : Bool) : Bool
      repeats = false
      @wanted.each_with_index do |count, at|
        next if count == 0
        held = @left.unsafe_fetch(at)
        next if held == count
        repeats ||= held > count && @steady[at]
        @steady[at] = false
        @wanted[at] = 0 unless control && held > count
      end
      repeats
    end

    # Hold `body` against the calibration. `names` are the candidates it was sent, whose words
    # the page may print back.
    def read(body : Bytes, names : Array({String, String})) : Moved
      return NONE if @exact.try { |page| page == body }
      @left.copy_from(@wanted)
      @trail.clear
      @owned.clear
      own = own_words(names)
      usual = expect(own, true)
      sum = 0_u64
      short = @total
      runs = 0
      over = false
      fresh = Set(UInt64).new
      Fuzz::AnswerFacts.each_run(body, WINDOW) do |run, from, size, value|
        key = Content.token(run, value)
        at = slot(key)
        if @keys.unsafe_fetch(at) == key
          @owned << {@trail.size, at} if @own.unsafe_fetch(at)
          tick(at, sum) ? (short -= 1) : (over ||= @steady.unsafe_fetch(at))
        elsif Content.ours?(body[from, size])
          next
        elsif own.includes?(key)
          @owned << {@trail.size, nil}
        elsif !value && word?(body, run, from, size)
          fresh << key if fresh.size < FRESH_MAX
        end
        sum &+= Content.weight(key)
        runs += 1
      end
      turned, gaps = follow(sum)
      more = over ? repeated(own) : [] of UInt64
      expect(own, false)
      Moved.new(missing(short), fresh.to_a, !@exact.nil?,
        longer(runs, prints: own.size > names.size && @owned.size > usual), more, turned, gaps, !@owned.empty?)
    end

    # How many more words and values the page at hand has than always. A name of several words
    # (`user_id`) makes a page that prints it longer than one of a single word does: not counted then.
    private def longer(runs : Int32, prints : Bool) : Int32
      prints ? 0 : runs - (@runs || runs)
    end

    # Whether a run nobody has said before is a word at all, and not a token or a part of a date.
    private def word?(body : Bytes, run : UInt64, from : Int32, size : Int32) : Bool
      @reads_words && size >= @least && !Fuzz::AnswerFacts.clock_word?(run) && !Content.random?(body, from, size)
    end

    # Pieces longer than this are no words a page has said.
    PIECE_MAX = 32

    # Whether a page that cuts `name` short, at either end, would be left with a word that is not new
    # to it. One that `like` would leave it with as well does not count: both are asked about because
    # of what it says to that one.
    def said_piece?(name : String, like : String) : Bool
      bytes, other = name.to_slice, like.to_slice
      Fuzz::AnswerFacts.each_run(bytes, bytes.size) do |_, from, size, _|
        (1..{size, PIECE_MAX}.min).each do |length|
          return true if new_piece?(bytes, other, from, length, from) && said?(bytes[from, length])
          at = from + size - length
          return true if new_piece?(bytes, other, at, length, at + other.size - bytes.size) && said?(bytes[at, length])
        end
      end
      false
    end

    # Whether `other` has something else at `there` than `bytes` at `at`.
    private def new_piece?(bytes : Bytes, other : Bytes, at : Int32, length : Int32, there : Int32) : Bool
      there < 0 || there + length > other.size || bytes[at, length] != other[there, length]
    end

    # Whether `read` finds nothing new in this word.
    private def said?(word : Bytes) : Bool
      return false if word.size < @least
      Fuzz::AnswerFacts.each_run(word, word.size) do |run, _, _, value|
        return !value && (Fuzz::AnswerFacts.clock_word?(run) || !find(Content.token(run, false)).nil?)
      end
      false
    end

    # The words the page at hand says more often than every page did, but for the candidates' own.
    private def repeated(own : Set(UInt64)) : Array(UInt64)
      list = [] of UInt64
      @left.each_with_index { |left, at| list << @keys[at] if left < 0 && @steady[at] && !own.includes?(@keys[at]) }
      list
    end

    # The words the candidates' names come back as when the page prints them, however it joins their
    # parts or takes them apart ("user_id" as `userId`, "userId" as `User Id`).
    private def own_words(names : Array({String, String})) : Set(UInt64)
      own = Set(UInt64).new
      names.each do |(name, _)|
        add_words(own, name.to_slice)
        add_words(own, name.delete("-_.[]").to_slice)
        each_hump(name.to_slice) { |part| add_words(own, part) }
      end
      own
    end

    # …and how often every page says them without that.
    private def expect(own : Set(UInt64), here : Bool) : Int32
      own.sum do |key|
        next 0 unless at = find(key)
        @own[at] = here
        @wanted[at].to_i
      end
    end

    private def add_words(own : Set(UInt64), text : Bytes) : Nil
      Fuzz::AnswerFacts.each_run(text, text.size) { |run, _, _, value| own << Content.token(run, value) }
    end

    # The parts of a camelCase name.
    private def each_hump(name : Bytes, & : Bytes ->) : Nil
      from = 0
      (1...name.size).each do |i|
        next unless 0x41 <= name[i] <= 0x5a && !(0x41 <= name[i - 1] <= 0x5a)
        yield name[from, i - from]
        from = i
      end
      yield name[from..] if from > 0
    end

    # What the page at hand says less often than every page did, `short` words and values in all.
    private def missing(short : Int32) : Array(UInt64)
      list = [] of UInt64
      return list if short == 0
      @left.each_with_index { |left, at| list << @keys[at] if left > 0 }
      list
    end

    # Whether `moved` lacks something every page said.
    def lacks?(moved : Moved) : Bool
      moved.missing.any? { |key| (at = find(key)) && @wanted[at] > 0 }
    end

    # Whether `moved` still says anything, with what the run has learned since it was read.
    def moved?(moved : Moved) : Bool
      return true if (moved.bytes && @exact) || (moved.longer != 0 && @runs)
      lacks?(moved) ||
        moved.more.any? { |key| (at = find(key)) && @steady[at] } ||
        (@reads_words && moved.fresh.any? { |key| find(key).nil? }) ||
        moved.turned.any? { |(before, after)| stands_turned?(before, after) } ||
        moved.gaps.any? { |gap| changed?(gap) }
    end

    # Count on none of `values`: a page that prints the ones it was sent says each as often as it was
    # sent.
    def disregard(values : Array(String)) : Nil
      values.each do |text|
        Fuzz::AnswerFacts.each_run(text.to_slice, text.bytesize) { |run, _, _, value| forget([Content.token(run, value)]) }
      end
    end

    # How much of what the page always says `moved` was missing, 0 to 1.
    def loss(moved : Moved) : Float64
      @agreed == 0 ? 0.0 : moved.missing.count { |key| (at = find(key)) && @wanted[at] > 0 } / @agreed
    end

    # A control moved this way, so the page does it by itself. True when that was news.
    def learn(moved : Moved) : Bool
      @prints ||= moved.own
      news = learn_shape(moved)
      if forget(moved.missing) > 0
        news = true
        @lost_lessons += 1
        if @lost_lessons >= LESSONS_MAX
          @wanted.fill(0)
          @steady.fill(false)
          @agreed = @total = 0
        end
      end
      if moved.more.count { |key| unsteady(key) } > 0
        news = true
        @count_lessons += 1
        @steady.fill(false) if @count_lessons >= LESSONS_MAX
      end
      if moved.fresh.count { |key| find(key).nil? && add(key) } > 0
        news = true
        @word_lessons += 1
        @reads_words = false if @word_lessons >= LESSONS_MAX
      end
      learn_places(moved) || news
    end

    private def learn_places(moved : Moved) : Bool
      if varied = vary(moved.gaps)
        @gap_lessons += 1
        @reads_gaps = false if @gap_lessons >= LESSONS_MAX
      end
      if turned = loosen(moved.turned)
        @order_lessons += 1
        @rank.fill(0) if @order_lessons >= LESSONS_MAX
      end
      varied || turned
    end

    # Whether this counts on all that `before` does.
    def covers?(before : Content) : Bool
      before.@agreed > 0 && before.@keys.each_with_index.all? do |key, at|
        key == 0 || before.@wanted[at] == 0 || !(mine = find(key)).nil? && @wanted[mine] > 0
      end
    end

    # Take over what `before`, of the same page, has learned: each token it does not count on, and
    # each word it has seen.
    def recall(before : Content) : Nil
      @exact = nil if before.@exact.nil?
      @runs = nil if before.@runs.nil?
      @reads_words = false unless before.@reads_words
      @reads_gaps = false unless before.@reads_gaps
      @prints ||= before.@prints
      @lost_lessons, @word_lessons, @count_lessons = before.@lost_lessons, before.@word_lessons, before.@count_lessons
      @order_lessons, @gap_lessons = before.@order_lessons, before.@gap_lessons
      @held[0] = nil unless before.@held[0]
      before.@keys.each_with_index do |key, at|
        next if key == 0
        if find(key)
          forget([key]) if before.@wanted[at] == 0
          unsteady(key) unless before.@steady[at]
          recall_landmark(rank_of(key), before.@rank[at], before) if before.@wanted[at] > 0
        elsif @used <= TOKENS_MAX
          add(key)
        end
      end
      add_up
    end

    # The landmark that is `rank` now was number `was` before, or 0 when it had been found to move.
    private def recall_landmark(rank : Int32, was : Int32, before : Content) : Nil
      return if rank == 0
      return unmark(rank) if was == 0
      @held[rank] = nil unless before.@held[was]
    end

    # The page is not one of a kind, or not always as many words long.
    private def learn_shape(moved : Moved) : Bool
      varies = moved.bytes && !@exact.nil?
      grows = moved.longer != 0 && !@runs.nil?
      @exact = nil if varies
      @runs = nil if grows
      varies || grows
    end

    # Whether anything is left to hold a page against.
    def spent? : Bool
      @total == 0 && !@reads_words && !@reads_gaps && @exact.nil? && @runs.nil?
    end

    private def forget(tokens : Array(UInt64)) : Int32
      tokens.count do |key|
        next false unless (at = find(key)) && @wanted[at] > 0
        @agreed -= 1
        @total -= @wanted[at]
        @wanted[at] = 0
        @steady[at] = false
        true
      end
    end

    # The page says `key` more often now and then. False when that is known.
    private def unsteady(key : UInt64) : Bool
      return false unless (at = find(key)) && @steady[at]
      @steady[at] = false
      true
    end

    private def find(key : UInt64) : Int32?
      at = slot(key)
      @keys[at] == key ? at : nil
    end

    private def add(key : UInt64) : Int32
      grow if (@used + 1) * 2 > @keys.size
      at = slot(key)
      unless @keys[at] == key
        @keys[at] = key
        @used += 1
      end
      at
    end

    # Where `key` is, or the free slot it would take: at least half of them are free.
    private def slot(key : UInt64) : Int32
      at = ((key &* 0x9e3779b97f4a7c15_u64) >> 32).to_i64.to_i32! & @mask
      until (held = @keys.unsafe_fetch(at)) == 0 || held == key
        at = (at + 1) & @mask
      end
      at
    end

    private def grow : Nil
      keys, wanted, left, steady, rank = @keys, @wanted, @left, @steady, @rank
      size = keys.size * 2
      @keys = Slice(UInt64).new(size, 0_u64)
      @wanted = Slice(Int32).new(size, 0)
      @left = Slice(Int32).new(size, 0)
      @steady = Slice(Bool).new(size, false)
      @rank = Slice(Int32).new(size, 0)
      @own = Slice(Bool).new(size, false)
      @mask = size - 1
      keys.each_with_index do |key, i|
        next if key == 0
        at = slot(key)
        @keys[at] = key
        @wanted[at] = wanted[i]
        @left[at] = left[i]
        @steady[at] = steady[i]
        next if (number = rank[i]) == 0
        @rank[at] = number
        @marks[number] = at
      end
    end
  end
end
