require "../ascii_bytes"
require "../media_type"
require "./shape"
require "./response_page"

module Gori::Fuzz
  # What a response says beside its size: the parts of a head and a body that name the answer.
  # Auto-calibration compares status, length, words and lines, and "Invalid password" is as long
  # as "Invalid username". `SampleAgreement` holds a row against these too.
  module AnswerFacts
    # The response head: the headers and the cookies it sets, by name, its media type, and where
    # it redirects to.
    struct Head
      getter names = [] of UInt64
      getter cookies = [] of UInt64
      getter type : UInt64? = nil
      getter location : Array(Unit)? = nil

      private SET_COOKIE   = Shape.name_hash("set-cookie".to_slice)
      private LOCATION     = Shape.name_hash("location".to_slice)
      private CONTENT_TYPE = Shape.name_hash("content-type".to_slice)

      def initialize(head : Bytes)
        first = (head.index(0x0a_u8) || head.size)
        AsciiBytes.each_head_field(head) do |na, nz, va, vz|
          next if na < first # the status line: a colon in its reason phrase names no header
          name = Shape.name_hash(head[na, nz - na])
          next if Shape.volatile_header?(name)
          value = head[va, vz - va]
          name == SET_COOKIE ? add(@cookies, cookie(value)) : add(@names, name)
          case name
          when CONTENT_TYPE then @type = Shape.name_hash(value[0, value.index(';'.ord.to_u8) || value.size])
          when LOCATION     then @location = AnswerFacts.units(value)
          end
        end
      end

      # A cookie by its name, with a number or an id in it folded (`csrf_5f3a91c2`).
      private def cookie(value : Bytes) : UInt64
        Shape.body_key(value[0, value.index('='.ord.to_u8) || value.size]).value
      end

      private def add(list : Array(UInt64), name : UInt64) : Nil
        list << name unless list.includes?(name)
      end
    end

    # One unit of a `Location`: `key` is what two of them share when only a value differs, `raw`
    # the bytes themselves.
    record Unit, key : UInt64, raw : UInt64

    # A number this short is a code (`?error=2`), a longer one a value (a timestamp, an id).
    CODE_DIGITS = 3

    def self.units(bytes : Bytes) : Array(Unit)
      list = [] of Unit
      at = 0
      while at < bytes.size
        stop = at + 1
        while token?(bytes[at]) && stop < bytes.size && token?(bytes[stop])
          stop += 1
        end
        part = bytes[at, stop - at]
        raw = text_hash(part)
        code = part.size <= CODE_DIGITS && part.all? { |b| digit?(b) }
        list << Unit.new(!code && Shape.value?(part) ? 0_u64 : raw, raw)
        at = stop
      end
      list
    end

    # How often each word of a page occurs. A word is a run of letters, any byte above ASCII
    # included; one with a digit in it is a value and is left out. Case does not count.
    # `least` is the shortest run that counts.
    def self.words(body : Bytes, window : Int32, least : Int32) : Hash(UInt64, Int32)
      counts = {} of UInt64 => Int32
      each_word(body, window, least) do |word|
        if seen = counts[word]?
          counts[word] = seen + 1
        elsif counts.size < WORDS_MAX
          counts[word] = 1
        end
      end
      counts
    end

    # Distinct words counted per page. A word past it is a word the samples do not agree on.
    WORDS_MAX = 4096
    # A run of one or two letters is a word only in a body this small (`{"s":"ok"}`): a larger
    # one may hold random bytes, where such runs turn up in every sample by chance.
    SMALL_BODY = 1024
    WORD_MIN   =    3

    def self.each_word(body : Bytes, window : Int32, least : Int32, & : UInt64 ->) : Nil
      each_run(body, window) do |run, _, size, value|
        yield run unless value || size < least || CLOCK_WORDS.includes?(run)
      end
    end

    # Every run of letters and digits: its hash, where it starts, its size, and whether it holds
    # a digit (a value and not a word).
    def self.each_run(body : Bytes, window : Int32, & : UInt64, Int32, Int32, Bool ->) : Nil
      kinds = KIND.to_unsafe
      bytes = body.to_unsafe
      stop = Math.min(body.size, window)
      at = 0
      while at < stop
        if kinds[bytes[at]] == GAP
          at += 1
          next
        end
        from = at
        run = 0x9ae16a3b2f90404f_u64
        held = GAP
        while at < stop && (kind = kinds[bytes[at]]) != GAP
          held |= kind
          run = run &* 31 &+ (kind == LETTER ? bytes[at] | 0x20 : bytes[at])
          at += 1
        end
        break if at == stop && stop < body.size # cut by the window
        yield run, from, at - from, held.bits_set?(DIGIT)
      end
    end

    # Whether a clock writes this word, by its hash.
    def self.clock_word?(word : UInt64) : Bool
      CLOCK_WORDS.includes?(word)
    end

    private GAP    = 0_u8
    private DIGIT  = 1_u8
    private LETTER = 2_u8
    private HIGH   = 4_u8 # a byte above ASCII, part of a letter

    private KIND = begin
      t = Bytes.new(256, GAP)
      ('0'.ord..'9'.ord).each { |b| t[b] = DIGIT }
      ('a'.ord..'z'.ord).each { |b| t[b] = LETTER }
      ('A'.ord..'Z'.ord).each { |b| t[b] = LETTER }
      (0x80..0xff).each { |b| t[b] = HIGH }
      t
    end

    # Words a clock writes. Calibration takes under a second, and the sweep may pass noon or
    # midnight.
    private CLOCK_WORDS = %w[
      am pm mon tue wed thu fri sat sun monday tuesday wednesday thursday friday saturday sunday
      jan feb mar apr may jun jul aug sep oct nov dec january february march april june july
      august september october november december
    ].map { |w| word_hash(w) }.to_set

    # :nodoc:
    def self.word_hash(word : String) : UInt64
      word.to_slice.reduce(0x9ae16a3b2f90404f_u64) { |h, b| h &* 31 &+ (b | 0x20) }
    end

    private def self.text_hash(bytes : Bytes) : UInt64
      bytes.reduce(0xcbf29ce484222325_u64) { |h, b| (h ^ b) &* 0x100000001b3_u64 }
    end

    private def self.token?(b : UInt8) : Bool
      KIND[b] != GAP
    end

    private def self.digit?(b : UInt8) : Bool
      KIND[b] == DIGIT
    end
  end

  # One calibration sample as `SampleAgreement` reads it.
  class SampleFacts
    # A sample is read this far and a row all the way to `Shape::BODY_RAW_MAX`, so an echo longer
    # than the sample's cannot push a word both pages hold out of the row's window.
    WINDOW = Shape::BODY_RAW_MAX - 64 * 1024
    # Folded values recorded per page; a page with more has none recorded.
    VALUES_MAX = 4096

    getter head : AnswerFacts::Head
    getter words : Hash(UInt64, Int32)
    getter keys : {Shape::BodyKey, Shape::BodyKey}
    # {length, words} with the echo masked, as `BaselineSample#masked`.
    getter masked : {Int64, Int32}
    # {hash, size} of each number and id-like token, in page order.
    getter values : Array({UInt64, Int32})?

    # `echoed` are the payload bytes this sample sent. The words in them are the payload's: a
    # position no nonce can fill (a typed gRPC field) sends its template value in every sample.
    def initialize(head : Bytes, page : ResponsePage, needles : Array(Bytes), @keys, @masked,
                   echoed : Array(Bytes))
      @head = AnswerFacts::Head.new(head)
      # By the page without its echo, or the longest nonce could move one sample past the limit.
      least = @masked[0] <= AnswerFacts::SMALL_BODY ? 1 : AnswerFacts::WORD_MIN
      @words = AnswerFacts.words(page.body, WINDOW, least)
      echoed.each { |sent| AnswerFacts.each_word(sent, sent.size, least) { |word| @words.delete(word) } }
      @values = @keys[0].whole ? SampleFacts.values(page.body, needles) : nil
    end

    def self.values(body : Bytes, needles : Array(Bytes)) : Array({UInt64, Int32})?
      list = [] of {UInt64, Int32}
      Shape.each_value(body, needles) do |at, size|
        return nil if list.size >= VALUES_MAX
        list << {Shape.name_hash(body[at, size]), size}
      end
      list
    end
  end

  # What the samples of one status agree on. A row that would be called noise is held against it:
  # one that lacks a word every sample has, carries a header none had, or redirects elsewhere is
  # another answer of the same size.
  #
  # Six samples say little about what comes next, so a part they do not agree on is not judged.
  # A word or header that all but one of them share shows the target varies it, and one more row
  # may be the next to differ: that check is then off for the run, and the sizes decide alone.
  class SampleAgreement
    # Fewer samples than this agree by chance.
    LEAST = 3

    def self.of(samples : Array(SampleFacts), pool : Pool) : SampleAgreement?
      new(samples, pool) if samples.size >= LEAST
    end

    # What a run's sets of samples said together, for one status. A wide sniper run has three
    # samples per position, which often enough happen to show the same one of two banners, or no
    # sign of a header one server in ten adds. The other positions' samples show it.
    class Pool
      getter headers : Names
      # Words that some set does not agree on.
      getter unsteady = Set(UInt64).new

      def initialize(sets : Array(Array(SampleFacts)))
        @headers = Names.new(sets.flatten.map(&.head.names), HEADER_ROWS)
        return if sets.size == 1 # `WordTable` compares the pages of its own set
        sets.each do |pages|
          pages.each do |page|
            page.words.each { |word, count| @unsteady << word unless pages.all? { |other| other.words[word]? == count } }
          end
          Fiber.yield # a hundred large pages take long enough to hold up the proxy (P6)
        end
      end
    end

    @headers : Names
    @cookies : Names
    @type : UInt64?
    @location : Location?
    @words : WordTable?
    @read : Array(Shape::BodyKey)
    @drifts : Array(Drift)

    private def initialize(samples : Array(SampleFacts), pool : Pool)
      @headers = pool.headers
      @cookies = Names.new(samples.map(&.head.cookies))
      types = samples.map(&.head.type).uniq!
      @type = types.size == 1 ? types.first : nil
      @location = Location.of(samples.map(&.head.location))
      @words = WordTable.of(samples.map(&.words), pool.unsteady)
      @read = samples.flat_map(&.keys.to_a).uniq!
      @drifts = samples.group_by(&.keys.[0].value).values.compact_map { |alike| Drift.of(alike) }
    end

    # Whether the row says something the samples did not.
    def differs?(head : Bytes, page : ResponsePage, keys : {Shape::BodyKey, Shape::BodyKey}) : Bool
      head_differs?(AnswerFacts::Head.new(head)) || wording_differs?(page, keys)
    end

    private def head_differs?(head : AnswerFacts::Head) : Bool
      return true if @cookies.differ?(head.cookies) || @headers.differ?(head.names)
      return true if (type = @type) && type != head.type
      (at = @location) && (to = head.location) ? !at.leads?(to) : false
    end

    private def wording_differs?(page : ResponsePage, keys : {Shape::BodyKey, Shape::BodyKey}) : Bool
      return false unless words = @words
      # The same text as a sample's, values and echo aside: every word is there.
      return false if @read.any? { |k| k.same_text?(keys[0]) || k.same_text?(keys[1]) }
      page.answer(self) { !words.in?(page.body) } || false
    end

    # Whether the row is a sample's page with other values in the places the samples showed to
    # vary, and nothing else longer or shorter. The band around a sampled length only covers the
    # lengths a handful of samples happened to show.
    def drifted?(page : ResponsePage, needles : Array(Bytes), key : Shape::BodyKey,
                 masked : {Int64, Int32}) : Bool
      return false unless key.whole
      @drifts.any?(&.covers?(page, needles, key, masked))
    end

    # Rows one header, there or missing, may set apart. One server of ten behind a balancer adds
    # a header six samples never saw, and a sweep of 10,000 then reports 1,000 rows for it. By
    # this many the header has been shown, and `--mh` lists the rest. A cookie has no such limit:
    # a session is what a login sweep is looking for.
    HEADER_ROWS = 5

    # The names every sample carries, and those any did.
    class Names
      @every : Array(UInt64)
      @some : Set(UInt64)
      @every_holds : Bool
      @some_holds : Bool

      def initialize(lists : Array(Array(UInt64)), @limit : Int32 = Int32::MAX)
        seen = lists.flatten.tally
        @every = seen.select { |_, count| count == lists.size }.keys
        @some = seen.keys.to_set
        # One sample more, and a name all but one have would be missing again, or one that
        # only one had would be new.
        @every_holds = !seen.has_value?(lists.size - 1)
        @some_holds = !seen.has_value?(1)
        @rows = {} of UInt64 => Int32
      end

      def differ?(names : Array(UInt64)) : Bool
        gone = @every_holds ? @every.find { |name| !names.includes?(name) && room?(name) } : nil
        name = gone || (@some_holds ? names.find { |n| !@some.includes?(n) && room?(n) } : nil)
        return false unless name
        @rows[name] = (@rows[name]? || 0) + 1 unless @limit == Int32::MAX
        true
      end

      private def room?(name : UInt64) : Bool
        (@rows[name]? || 0) < @limit
      end
    end

    # The part of a `Location` the samples share: what they start with and what they end with.
    # Between the two is what varied, the echoed payload most of all.
    private class Location
      def self.of(all : Array(Array(AnswerFacts::Unit)?)) : Location?
        list = all.compact
        new(list) if list.size == all.size
      end

      @head : Array(UInt64)
      @tail : Array(UInt64)
      @varies : Bool

      def initialize(list : Array(Array(AnswerFacts::Unit)))
        first = list.first
        least = list.min_of(&.size)
        head = (0...least).index { |i| list.any? { |to| to[i].raw != first[i].raw } } || least
        @varies = !list.all? { |to| to.size == head }
        room = least - head
        tail = (0...room).index { |i| list.any? { |to| to[-1 - i].raw != first[-1 - i].raw } } || room
        @head = first.first(head).map(&.key)
        @tail = first.last(tail).map(&.key)
      end

      def leads?(to : Array(AnswerFacts::Unit)) : Bool
        fixed = @head.size + @tail.size
        return false if @varies ? to.size < fixed : to.size != fixed
        @head.each_with_index.all? { |key, i| to[i].key == key } &&
          @tail.each_with_index.all? { |key, i| to[to.size - @tail.size + i].key == key }
      end
    end

    # The words every sample has, each as many times: open addressing over their hashes, so a
    # word of a row costs a probe.
    private class WordTable
      def self.of(pages : Array(Hash(UInt64, Int32)), unsteady : Set(UInt64)) : WordTable?
        shared = {} of UInt64 => Int32
        # A word all samples but one have is in one of any two of them.
        {pages[0], pages[1]}.each_with_index do |page, i|
          page.each_key do |word|
            next if i == 1 && pages[0].has_key?(word)
            counts = pages.map(&.fetch(word, 0))
            usual = counts[0] == counts[1] ? counts[0] : counts[2]
            case counts.count(usual)
            when pages.size     then shared[word] = usual unless unsteady.includes?(word)
            when pages.size - 1 then return nil if usual > 0
            end
          end
        end
        new(shared) unless shared.empty?
      end

      def initialize(words : Hash(UInt64, Int32))
        @slots = Slice(UInt64).new(Math.pw2ceil(words.size * 2), 0_u64)
        @mask = @slots.size - 1
        @wanted = Slice(Int32).new(@slots.size, 0)
        @left = Slice(Int32).new(@slots.size, 0)
        @total = 0
        words.each do |word, count|
          at = slot(word)
          @slots[at] = word
          @wanted[at] = count
          @total += count
        end
      end

      def in?(body : Bytes) : Bool
        @left.copy_from(@wanted)
        missing = @total
        # Every run, however short: the samples chose which of them are words. They chose no
        # clock word either, so a row's own needs no check (a set lookup per word of the page).
        AnswerFacts.each_run(body, Shape::BODY_RAW_MAX) do |word, _, _, value|
          next if value
          at = slot(word)
          next unless @slots.unsafe_fetch(at) == word && @left.unsafe_fetch(at) > 0
          @left[at] -= 1
          return true if (missing -= 1) == 0
        end
        false
      end

      # Where `word` is, or the free slot it would take. Half the slots are free.
      private def slot(word : UInt64) : Int32
        at = ((word &* 0x9e3779b97f4a7c15_u64) >> 32).to_i64.to_i32! & @mask
        until (held = @slots.unsafe_fetch(at)) == 0 || held == word
          at = (at + 1) & @mask
        end
        at
      end
    end

    # Samples of one text whose values differ: which values, and the size of everything else.
    private class Drift
      def self.of(alike : Array(SampleFacts)) : Drift?
        return nil if alike.size < 2
        lists = alike.compact_map(&.values)
        return nil unless lists.size == alike.size && lists.all? { |v| v.size == lists[0].size }
        varied = (0...lists[0].size).select { |i| lists.any? { |v| v[i][0] != lists[0][i][0] } }
        return nil if varied.empty?
        rest = alike.map_with_index { |s, i| s.masked[0] - varied.sum { |k| lists[i][k][1].to_i64 } }
        new(alike, varied, rest[0]) if rest.uniq.size == 1
      end

      @key : Shape::BodyKey
      @words : Array(Int32)
      @lengths : Array(Int64)

      def initialize(alike : Array(SampleFacts), @varied : Array(Int32), @rest : Int64)
        @key = alike[0].keys[0]
        @words = alike.map(&.masked[1]).uniq!
        @lengths = alike.map(&.masked[0])
      end

      def covers?(page : ResponsePage, needles : Array(Bytes), key : Shape::BodyKey,
                  masked : {Int64, Int32}) : Bool
        return false unless @key.same_text?(key) && @words.includes?(masked[1])
        return false unless @lengths.any? { |l| (l - masked[0]).abs <= Matcher::LEN_JITTER_FLOOR }
        values = SampleFacts.values(page.body, needles)
        return false unless values && values.size > @varied.last
        masked[0] - @varied.sum { |i| values[i][1].to_i64 } == @rest
      end
    end
  end
end
