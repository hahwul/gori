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
    # How `read` found a response to differ: agreed tokens it holds too few of, words nobody had
    # used, whether its bytes differ at all on a page that had not varied by one, by how many
    # words and values it is longer on a page that always had as many, and words it says more
    # often than every page did.
    record Moved, missing : Array(UInt64), fresh : Array(UInt64), bytes : Bool, longer : Int32,
      more : Array(UInt64) = [] of UInt64 do
      # Whether `other` is the same difference, as a parameter's is each time it is sent.
      def like?(other : Moved) : Bool
        (bytes && other.bytes) || (longer != 0 && longer == other.longer) ||
          share?(missing, other.missing) || share?(fresh, other.fresh) || share?(more, other.more)
      end

      private def share?(some : Array(UInt64), others : Array(UInt64)) : Bool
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
          steady = false if survey(body, only_words: true) != @runs
          restless = false if @used == known
          settle(control: kind == 1)
          Fiber.yield # several large pages take long enough to hold up the proxy (P6)
        end
      end
      @runs = nil unless steady
      @reads_words = false if restless
      @exact = first.dup if static && first.size <= EXACT_MAX
      @agreed = @wanted.count { |count| count > 0 }
      @total = @wanted.sum
      # Past the margin a sample is not counted as `read` counts a probe.
      @steady.fill(false) if {samples, controls}.any?(&.any? { |page| page.size > WINDOW - MARGIN })
      @oversized = @used > TOKENS_MAX
    end

    # Count one calibration page's tokens in `@left`, adding the ones not seen before: every
    # one, or only the words. The number of them.
    private def survey(body : Bytes, only_words : Bool = false) : Int32
      runs = 0
      Fuzz::AnswerFacts.each_run(body, WINDOW + MARGIN) do |run, from, size, value|
        next if Content.ours?(body[from, size])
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
    private def settle(control : Bool) : Nil
      @wanted.each_with_index do |count, at|
        next if count == 0
        held = @left.unsafe_fetch(at)
        next if held == count
        @steady[at] = false
        @wanted[at] = 0 unless control && held > count
      end
    end

    # Hold `body` against the calibration. `names` are the candidates it was sent, whose words
    # the page may print back.
    def read(body : Bytes, names : Array({String, String})) : Moved
      return NONE if @exact.try { |page| page == body }
      @left.copy_from(@wanted)
      short = @total
      runs = 0
      over = false
      fresh = nil.as(Set(UInt64)?)
      Fuzz::AnswerFacts.each_run(body, WINDOW) do |run, from, size, value|
        key = Content.token(run, value)
        at = slot(key)
        if @keys.unsafe_fetch(at) == key
          if (left = @left.unsafe_fetch(at)) > 0
            @left.unsafe_put(at, left - 1)
            short -= 1
          elsif @steady.unsafe_fetch(at)
            @left.unsafe_put(at, -1)
            over = true
          end
        elsif Content.ours?(body[from, size])
          next
        elsif !value && word?(body, run, from, size)
          fresh ||= Set(UInt64).new
          fresh << key if fresh.size < FRESH_MAX
        end
        runs += 1
      end
      fresh, more = unasked(names, fresh, over ? repeated : nil)
      Moved.new(short > 0 ? missing : [] of UInt64, fresh, !@exact.nil?, runs - (@runs || runs), more)
    end

    # Whether a run nobody has said before is a word at all, and not a token or a part of a date.
    private def word?(body : Bytes, run : UInt64, from : Int32, size : Int32) : Bool
      @reads_words && size >= @least && !Fuzz::AnswerFacts.clock_word?(run) && !Content.random?(body, from, size)
    end

    # The words the page at hand says more often than every page did, nil when there are none.
    private def repeated : Set(UInt64)?
      list = nil
      @left.each_with_index { |left, at| (list ||= Set(UInt64).new) << @keys[at] if left < 0 && @steady[at] }
      list
    end

    # The words of both that the candidates' own names do not account for, however the page joins
    # their parts or takes them apart ("user_id" as `userId`, "userId" as `User Id`).
    private def unasked(names : Array({String, String}), fresh : Set(UInt64)?,
                        more : Set(UInt64)?) : {Array(UInt64), Array(UInt64)}
      return {[] of UInt64, [] of UInt64} unless fresh || more
      names.each do |(name, _)|
        forget_words(fresh, more, name.to_slice)
        forget_words(fresh, more, name.delete("-_.[]").to_slice)
        each_hump(name.to_slice) { |part| forget_words(fresh, more, part) }
      end
      {fresh.try(&.to_a) || [] of UInt64, more.try(&.to_a) || [] of UInt64}
    end

    private def forget_words(fresh : Set(UInt64)?, more : Set(UInt64)?, text : Bytes) : Nil
      Fuzz::AnswerFacts.each_run(text, text.size) do |run, _, _, value|
        key = Content.token(run, value)
        fresh.try(&.delete(key))
        more.try(&.delete(key))
      end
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

    private def missing : Array(UInt64)
      list = [] of UInt64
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
        (@reads_words && moved.fresh.any? { |key| find(key).nil? })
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
      news
    end

    # Take over what `before`, of the same page, has learned: each token it does not count on, and
    # each word it has seen.
    def recall(before : Content) : Nil
      @exact = nil if before.@exact.nil?
      @runs = nil if before.@runs.nil?
      @reads_words = false unless before.@reads_words
      @lost_lessons, @word_lessons, @count_lessons = before.@lost_lessons, before.@word_lessons, before.@count_lessons
      before.@keys.each_with_index do |key, at|
        next if key == 0
        if find(key)
          forget([key]) if before.@wanted[at] == 0
          unsteady(key) unless before.@steady[at]
        elsif @used <= TOKENS_MAX
          add(key)
        end
      end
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
      @total == 0 && !@reads_words && @exact.nil? && @runs.nil?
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
      keys, wanted, left, steady = @keys, @wanted, @left, @steady
      size = keys.size * 2
      @keys = Slice(UInt64).new(size, 0_u64)
      @wanted = Slice(Int32).new(size, 0)
      @left = Slice(Int32).new(size, 0)
      @steady = Slice(Bool).new(size, false)
      @mask = size - 1
      keys.each_with_index do |key, i|
        next if key == 0
        at = slot(key)
        @keys[at] = key
        @wanted[at] = wanted[i]
        @left[at] = left[i]
        @steady[at] = steady[i]
      end
    end
  end
end
