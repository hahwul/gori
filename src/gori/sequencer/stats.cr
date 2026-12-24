require "compress/deflate"
require "./types"
require "../plural"

module Gori::Sequencer
  # The randomness math — pure, byte-level, stdlib-only, spec-testable in isolation
  # (no Repeater/Store/TUI dependency). "char" means "byte" throughout, so non-ASCII /
  # binary tokens are analyzed safely. `analyze` takes the successfully-extracted
  # tokens and returns a Report: entropy figures, a per-test verdict table, an overall
  # rating, and raw arrays for the DIST-style charts (no baked color — the view resolves
  # theme at draw time). p-values come from Math.erfc (normal tail) and a Wilson–Hilferty
  # chi-square approximation, so the whole module is closed-form and deterministic.
  module Stats
    # Below this usable-sample count the statistical bands are unreliable, so a would-be
    # FAIL softens to WARN and the rating is Inconclusive (a duplicate still condemns it).
    #
    # The grade itself is the reason it is this number. A column credits at most log2(n) bits,
    # so a small sample caps effective entropy below the tiers no matter what the token is:
    # one token is 0 bits, three random 16-hex tokens ~25 — both CRITICAL. At 20 a column can
    # credit log2(20) ≈ 4.3 bits, a whole hex digit, so any token of 7+ positions can show the
    # 30 bits that part CRITICAL from WEAK; below it the cap decides, not the token.
    SMALL_SAMPLE = 20

    # Bytes of concatenated token text fed to the compression test. The deflate ratio settles
    # well before a full sample, and analyze is re-run on a UI throttle, so this bounds the
    # single largest allocation in the report.
    COMPRESS_SCAN_CAP = 256 * 1024

    # How many rows in one report take their verdict from a p-value: Monobit, Poker, Runs,
    # Chi-square, Cusum, Approx entropy, Spectral. Their thresholds below are Bonferroni-split
    # by this count.
    #
    # Without the split, adding a test makes a GENUINELY RANDOM token more likely to be
    # demoted: `rate` costs a tier per FAIL, so at a flat α=0.01 each, seven independent tests
    # give a clean token a 1-0.99^7 ≈ 6.8% chance of one spurious FAIL — and every future test
    # would push that higher. Splitting α across the family holds the family-wise false-alarm
    # rate at the ~1% a single test carried, which is what makes the family safe to grow.
    # Real weakness is unaffected: a broken generator's p-values are ~0, orders below either
    # threshold. The four rows judged on a hand-set effect size instead (Long run, Serial corr,
    # Compression, Bit bias) are not part of this family and keep their own bands.
    P_VALUE_TESTS = 7
    ALPHA_FAIL    = 0.01 / P_VALUE_TESTS
    ALPHA_WARN    = 0.05 / P_VALUE_TESTS

    # Approximate-entropy block length, chosen per corpus as floor(log2 n) - 6 within these
    # bounds (NIST wants m < log2(n) - 5; one further bit of headroom keeps ~64 observations per
    # pattern, so the chi-square is not read off a sparse table).
    #
    # A FIXED small m is the trap here: at m=2 the test only sees 2- and 3-bit blocks, and a
    # stream built by repeating each nibble — an 8-bit period — has perfectly uniform statistics
    # at that width. Measured, it scored ApEn=0.693, the ideal, on a corpus three other rows
    # flagged. The block has to be wide enough to contain the repeat before this test can see it.
    APEN_M_MIN    =    2
    APEN_M_MAX    =    8
    APEN_MIN_BITS = 1000

    # The spectral test needs a power-of-two length for the radix-2 FFT, so the bitstream is
    # truncated to the largest one it covers. The cap bounds an O(n log n) pass that the TUI
    # re-runs on a throttle: 2^16 bits is ~1M butterfly ops, and the peak-count statistic is
    # settled long before a full multi-megabit sample.
    DFT_MIN_BITS = 1024
    DFT_MAX_BITS = 1 << 16

    # Above this the Cusum p-value series would run more terms than the answer is worth. A
    # max excursion that small over that many bits is not a near-miss — see `cusum_p`.
    CUSUM_MAX_TERMS = 10_000

    # Window columns `positional` tallies per pass over the tokens: a 64 KB table.
    POSITION_BLOCK = 64

    # Int32 entries (1 MiB) the per-symbol-bit bias pass may use as scratch before it stops
    # tallying per column and asks each token directly instead. The band this bounds is the
    # one that shape is FOR — many short tokens, where the table is a few kilobytes — and a
    # corpus of few but very long tokens falls out of it on the `min_len` side. See
    # `symbol_bit_ones`.
    BIAS_TALLY_MAX = 1 << 18

    enum Verdict
      Pass
      Warn
      Fail
      Info

      def label : String
        case self
        in Pass then "PASS"
        in Warn then "WARN"
        in Fail then "FAIL"
        in Info then "INFO"
        end
      end
    end

    # Overall grade. Ordinal (Critical=0 … Secure=3) so demotion is arithmetic; Inconclusive
    # is off that scale (too few tokens to grade, see SMALL_SAMPLE), so test it by name.
    enum Rating
      Critical
      Weak
      Moderate
      Secure
      Inconclusive

      def label : String
        case self
        in Critical     then "CRITICAL"
        in Weak         then "WEAK"
        in Moderate     then "MODERATE"
        in Secure       then "SECURE"
        in Inconclusive then "INCONCLUSIVE"
        end
      end
    end

    # One row of the analysis table.
    record TestRow, name : String, value : String, detail : String, verdict : Verdict

    # Which bytes of a token the byte-level tests may read — see the variable region in
    # `analyze`. Every structural column of the aligned window (one that never varies, or
    # varies over a small slice of the alphabet) is skipped; every byte outside the window is
    # kept (a corpus of mixed lengths has no column evidence out there, so nothing is known to
    # be constant). `full` keeps everything.
    struct Region
      def initialize(@min_len : Int32, @constant : Array(Bool), @from_end : Bool, @all : Bool = false)
      end

      def self.full : Region
        new(0, [] of Bool, false, all: true)
      end

      # The corpus flattened to the bytes the tests may read, in token order. Built ONCE and
      # shared by the frequency table, the symbol bitstream, the symbol sequence and the
      # compression input, all of which used to re-walk `usable` themselves.
      def bytes(usable : Array(String)) : Bytes
        dropped = @constant.count(true)
        return flatten(usable) if @all || @min_len <= 0 || dropped == 0
        # `min_len` IS the shortest token's length, so the window fits inside every token and
        # each one loses exactly `dropped` bytes — the size is known without a counting pass.
        buf = Bytes.new(usable.sum(&.bytesize) - usable.size * dropped)
        off = 0
        usable.each do |t|
          sl = t.to_slice
          w0 = @from_end ? sl.size - @min_len : 0
          i = 0
          while i < sl.size
            unless i >= w0 && i - w0 < @min_len && @constant.unsafe_fetch(i - w0)
              buf.unsafe_put(off, sl.unsafe_fetch(i))
              off += 1
            end
            i += 1
          end
        end
        buf
      end

      private def flatten(usable : Array(String)) : Bytes
        buf = Bytes.new(usable.sum(&.bytesize))
        off = 0
        usable.each do |t|
          sl = t.to_slice
          sl.copy_to(buf.to_unsafe + off, sl.size)
          off += sl.size
        end
        buf
      end
    end

    record Report,
      sample_count : Int32,
      usable_count : Int32,
      min_len : Int32,
      max_len : Int32,
      variable_length : Bool,
      charset_size : Int32,
      charset_label : String,
      bits_per_char : Float64,
      shannon_total : Float64,
      effective_entropy : Float64,
      length_entropy : Float64,
      uniqueness : Float64,
      duplicate_count : Int32,
      sequential : Bool,
      rating : Rating,
      tests : Array(TestRow),
      char_counts : Array({UInt8, Int32}),
      len_hist : Array(Int32),
      len_min : Int32,
      len_max : Int32,
      per_pos_entropy : Array(Float64),
      bit_bias : Array(Float64),
      # Positions in the aligned window that NEVER vary — a token's structural skeleton (a
      # `sess_` prefix, a version byte, base64 padding). They contribute exactly 0 to
      # `effective_entropy` already; naming the count is what tells an operator that a
      # 40-character token is really a 24-character one.
      constant_positions : Int32 = 0,
      # Positions that DO vary, but over a small slice of the alphabet (a UUID's variant
      # nibble) — see `partial_columns`. Skipped by the byte-level tests like the constant ones,
      # and credited only the entropy the sample shows them to carry (`partial_credit`).
      partial_positions : Int32 = 0,
      # Whether the per-position window was anchored to the END of each token rather than its
      # start — see `analyze`. Always false for a fixed-length corpus, where the two agree.
      aligned_from_end : Bool = false do
      # A one-line rationale for the rating banner.
      def rationale : String
        return "no usable tokens" if usable_count == 0
        if rating.inconclusive?
          "only #{Gori.plural(usable_count, "usable token")} — need ≥ #{SMALL_SAMPLE}"
        elsif duplicate_count > 0
          "#{duplicate_count} duplicate token#{duplicate_count == 1 ? "" : "s"} · effective entropy #{effective_entropy.round(1)}b"
        elsif sequential
          "sequential pattern · effective entropy #{effective_entropy.round(1)}b"
        else
          fails = tests.count(&.verdict.fail?)
          "effective entropy #{effective_entropy.round(1)}b · #{fails == 0 ? "all tests passed" : "#{Gori.plural(fails, "test")} failed"}"
        end
      end
    end

    # Region bytes from which `analyze` lets other fibers run between its passes (P6). Under it
    # the whole report takes a few ms; 60 MB of tokens take a second.
    YIELD_BYTES = 256 * 1024

    private def self.breathe(bytes : Int) : Nil
      Fiber.yield if bytes >= YIELD_BYTES
    end

    def self.analyze(tokens : Array(String)) : Report
      # Read once: a caller's live list may grow while `breathe` lets its collector run.
      sample_count = tokens.size
      usable = tokens.reject(&.empty?)
      n = usable.size
      return empty_report(sample_count) if n == 0
      small = n < SMALL_SAMPLE

      lengths = usable.map(&.bytesize)
      len_min = lengths.min
      len_max = lengths.max
      min_len = len_min

      # Per-position entropy + the headline effective-entropy budget
      # (Σ log2(distinct bytes seen at each position over a fixed window of min_len positions).
      #
      # It runs BEFORE the byte-frequency pass because its output decides which bytes that pass
      # is allowed to look at — see the variable region below.
      per_pos, effective, const_mask, distinct_at, aligned_from_end =
        aligned_positions(usable, min_len, n, variable_length: len_min != len_max)
      shannon_total = per_pos.sum
      constant_positions = const_mask.count(true)

      region_bytes = variable_region(usable, min_len, const_mask, aligned_from_end)
      gcounts = byte_counts(region_bytes)
      # Columns that vary over a small slice of the alphabet (a UUID's variant nibble) are
      # structure too — see `partial_columns`. `structural` is every column the byte-level tests
      # skip: the constant ones, plus these when excluding them still leaves bytes to measure.
      structural = const_mask
      partial = partial_columns(distinct_at, gcounts.count(&.positive?), n)
      partial_positions = partial.count(true)
      if partial_positions > 0
        mask = const_mask.map_with_index { |c, i| c || partial.unsafe_fetch(i) }
        narrowed = Region.new(min_len, mask, aligned_from_end).bytes(usable)
        if narrowed.empty?
          partial_positions = 0
        else
          region_bytes = narrowed
          gcounts = byte_counts(region_bytes)
          structural = mask
          effective += partial_credit(usable, min_len, partial, distinct_at, per_pos, aligned_from_end)
        end
      end
      total_bytes = region_bytes.size.to_i64
      breathe(total_bytes)

      present = [] of UInt8
      gcounts.each_with_index { |c, i| present << i.to_u8 if c > 0 }
      charset_size = present.size
      charset_label = classify(present)
      bits_per_char = shannon(gcounts, total_bytes)

      lcounts = Hash(Int32, Int32).new(0)
      lengths.each { |l| lcounts[l] += 1 }
      length_entropy = shannon_hash(lcounts, n)

      # to_set.size, not uniq.size: Array#uniq is `to_set.to_a` for a sample this size, so it
      # built an n-element Array purely to read .size off it.
      unique = usable.to_set.size
      duplicate_count = n - unique
      uniqueness = unique.to_f / n

      char_counts = present.map { |b| {b, gcounts[b]} }.sort_by! { |(_, c)| -c }
      len_bins = (len_max - len_min + 1).clamp(1, 24)
      len_hist = histogram(lengths, len_bins, len_min, len_max)

      # The bit-level tests run over a SYMBOL bitstream, not the raw ASCII bytes: each
      # character maps to its index in the observed alphabet and contributes
      # ceil(log2(charset)) bits. This measures the token's real entropy rather than its
      # encoding — a hex token's ASCII bytes are structurally non-uniform (0x30-0x66) and
      # would fail every bit test even when the underlying value is perfectly random.
      # Byte → alphabet index as a flat 256-entry LUT rather than a Hash. This is probed once
      # per sample byte by each loop below that reads symbols (the bit-bias scan, scan_bits,
      # serial_test and spectral_test), and the sample reaches millions of bytes, so a direct index beats hashing
      # every one of them. -1 marks a byte absent from the alphabet (never hit: the table is
      # built from the bytes actually present).
      idx_of = Array(Int32).new(256, -1)
      present.each_with_index { |b, i| idx_of[b] = i }
      bps = charset_size <= 1 ? 0 : Math.log2(charset_size.to_f).ceil.to_i
      # The fixed-width symbol-bit encoding is only unbiased when the alphabet size is a
      # power of two (hex=16, base64=64). For a non-power-of-2 alphabet (decimal=10,
      # base62, …) the unused high index bits are structurally starved of 1s, so the raw
      # bit tests would FAIL a genuinely-random token. Gate their FAIL contribution below.
      pow2 = charset_size > 0 && (charset_size & (charset_size - 1)) == 0

      # Per-symbol-bit bias over the fixed window (feeds the chart + a test). Anchored to the
      # same end as the per-position pass above — a suffix-aligned corpus measured from the
      # start would score every column's bias against bytes from different logical fields.
      ones_at = symbol_bit_ones(usable, min_len, bps, idx_of, charset_size, aligned_from_end)
      bit_bias = ones_at.map { |ones| (ones.to_f / n - 0.5).abs }
      breathe(total_bytes)

      # Every bit test but Spectral reads this ONE walk of the bitstream — see `BitScan`.
      bit_scan = scan_bits(region_bytes, idx_of, bps)
      breathe(total_bytes)
      # Over the WHOLE tokens, not the region: whether one value follows another is a property
      # of the value an operator was issued, and a counter hidden behind a constant prefix is
      # exactly what `detect_sequential` already goes out of its way to find.
      seq, seq_detail = detect_sequential(usable)

      tests = [] of TestRow
      tests << uniqueness_test(unique, n, duplicate_count)
      tests << TestRow.new("Sequential", seq ? "detected" : "none", seq_detail,
        seq ? Verdict::Fail : Verdict::Pass)
      tests << structure_test(constant_positions, partial_positions, min_len, aligned_from_end)
      tests << gate_bits(monobit_test(bit_scan, small), pow2)
      tests << gate_bits(poker_test(bit_scan, small), pow2)
      tests << gate_bits(runs_test(bit_scan, small), pow2)
      tests << gate_bits(longrun_test(bit_scan, small), pow2)
      tests << chi_square_test(gcounts, present, total_bytes, small)
      tests << serial_test(region_bytes, gcounts, idx_of, small)
      breathe(total_bytes)
      tests << compression_test(region_bytes, total_bytes, charset_size, small)
      tests << gate_bits(bit_bias_test(ones_at, n, small, structural, bps), pow2)
      # The three NIST-style additions. Each reads the SAME symbol bitstream the four classic
      # bit tests do, so each is gated on a power-of-two alphabet for the same reason, and each
      # catches a failure the existing table cannot: Cusum a drift that shows up only partway
      # through the stream (the monobit total stays balanced), Approx entropy a repeating block
      # structure (frequencies stay uniform), Spectral a periodicity — the signature of an LCG
      # or a time-seeded counter, which passes every frequency-and-runs test there is.
      tests << gate_bits(cusum_test(bit_scan, small), pow2)
      tests << gate_bits(approx_entropy_test(bit_scan, small), pow2)
      tests << gate_bits(spectral_test(region_bytes, idx_of, bps, bit_scan.size, small), pow2)

      rating = rate(effective, duplicate_count, seq, tests, small)

      Report.new(
        sample_count: sample_count, usable_count: n,
        min_len: min_len, max_len: len_max, variable_length: len_min != len_max,
        charset_size: charset_size, charset_label: charset_label,
        bits_per_char: bits_per_char, shannon_total: shannon_total,
        effective_entropy: effective, length_entropy: length_entropy,
        uniqueness: uniqueness, duplicate_count: duplicate_count,
        sequential: seq, rating: rating, tests: tests,
        char_counts: char_counts, len_hist: len_hist, len_min: len_min, len_max: len_max,
        per_pos_entropy: per_pos, bit_bias: bit_bias,
        constant_positions: constant_positions, partial_positions: partial_positions,
        aligned_from_end: aligned_from_end)
    end

    # The per-position pass, anchored to whichever END of the token carries more entropy.
    #
    # Anchoring to the START unconditionally — which is all this did — silently under-reports
    # every token whose random part is a SUFFIX behind a variable-length structural head
    # (`v2.<random>` / `<user-id>-<random>`): the columns then mix bytes from different logical
    # fields, distinct counts collapse toward the shared structure, and a strong token reads
    # Weak. Both alignments are the same measurement of the same corpus, so taking the larger
    # keeps the figure conservative (still capped by min(N, alphabet) per column) without letting
    # an arbitrary anchor choice decide the grade. A fixed-length corpus yields identical
    # windows, so it never pays for the second pass.
    private def self.aligned_positions(usable : Array(String), min_len : Int32, n : Int32,
                                       variable_length : Bool) : {Array(Float64), Float64, Array(Bool), Array(Int32), Bool}
      per_pos, effective, mask, distinct = positional(usable, min_len, n, from_end: false)
      return {per_pos, effective, mask, distinct, false} unless variable_length
      s_pos, s_eff, s_mask, s_distinct = positional(usable, min_len, n, from_end: true)
      s_eff > effective ? {s_pos, s_eff, s_mask, s_distinct, true} : {per_pos, effective, mask, distinct, false}
    end

    # THE VARIABLE REGION: every byte except those sitting at a window column that never varies.
    # Everything byte-level in `analyze` — the alphabet, Shannon, the char chart, chi-square, the
    # symbol bitstream all eight bit tests read, and compression — is measured over these bytes
    # and no others.
    #
    # Reading the structural bytes too does not merely add noise, it disables the analysis.
    # Measured on 300 tokens of `sess_v1_` + 24 random hex chars: the eight prefix bytes drag
    # five extra characters into the alphabet, so charset reads 19 instead of 16 — NOT a power of
    # two, which gates every bit test off as "n/a"; chi-square then fails on a byte distribution
    # skewed purely by the constant prefix, compression fails because the repeated prefix
    # deflates, and what is left is a WEAK grade on 96 bits of perfectly good hex, produced by
    # tests that never looked at it. Excluded, the same corpus is what it actually is: a
    # lower-hex alphabet with the full bit-test battery active and every row passing.
    #
    # A constant column carries exactly zero information — `effective_entropy` already scores it
    # 0 — so dropping it removes nothing a test could have used. The `Region.full` fallback is
    # for a corpus with NO varying column (an all-identical sample): there the exclusion would
    # leave nothing to measure at all, and the honest answer is the one the unfiltered bytes give.
    private def self.variable_region(usable : Array(String), min_len : Int32,
                                     const_mask : Array(Bool), from_end : Bool) : Bytes
      bytes = Region.new(min_len, const_mask, from_end).bytes(usable)
      bytes.empty? ? Region.full.bytes(usable) : bytes
    end

    # Per-position byte entropy over a fixed window of `min_len` positions, with the
    # effective-entropy budget (Σ log2 distinct), a mask marking the columns that never vary,
    # and each column's distinct-byte count.
    # `from_end` reads position p as the p-th byte from the END of each token; both returned
    # arrays are in token order (left to right within the window), so a caller charting them
    # never has to know which anchor won.
    #
    # Tallied `POSITION_BLOCK` columns at a time. One column at a time touches every token once
    # per POSITION, a cache miss each on a corpus of long tokens (55% of the report over 2,000
    # tokens of 4 KB); a block reads that many consecutive bytes of a token per visit, and its
    # table stays small however long the tokens are.
    private def self.positional(usable : Array(String), min_len : Int32, n : Int32,
                                from_end : Bool) : {Array(Float64), Float64, Array(Bool), Array(Int32)}
      per_pos = Array(Float64).new(min_len, 0.0)
      constant = Array(Bool).new(min_len, false)
      distinct_at = Array(Int32).new(min_len, 0)
      effective = 0.0
      cols = Slice(Int32).new({min_len, POSITION_BLOCK}.min * 256, 0)
      start = 0
      while start < min_len
        width = {POSITION_BLOCK, min_len - start}.min
        cols.fill(0)
        cp = cols.to_unsafe
        usable.each do |t|
          tp = t.to_unsafe + (from_end ? t.bytesize - min_len + start : start)
          k = 0
          while k < width
            cp[(k << 8) + tp[k]] += 1
            k += 1
          end
        end
        width.times do |i|
          col = cols[i * 256, 256]
          p = start + i
          distinct = col.count(&.positive?)
          per_pos[p] = shannon(col, n.to_i64)
          effective += Math.log2(distinct.to_f) if distinct > 0
          constant[p] = distinct == 1
          distinct_at[p] = distinct
        end
        start += width
      end
      {per_pos, effective, constant, distinct_at}
    end

    # PARTIALLY FIXED columns: ones that vary, but over far fewer byte values than the rest of
    # the token draws from. A UUIDv4's RFC 9562 variant nibble is the case that matters — 2
    # fixed bits, so it only ever reads 8/9/a/b in a hex alphabet of 16. Left in the variable
    # region it is the constant-prefix problem one step further: those four bytes are
    # over-represented in the pooled byte frequencies, its two fixed bits land in the symbol
    # bitstream every 124 bits, and chi-square, poker and bit bias fail on 122 bits of CSPRNG
    # output — a WEAK or CRITICAL headline beside an effective-entropy line reading 122.
    #
    # Those tests assume every byte they read is drawn from ONE distribution over the pooled
    # alphabet. A column confined to a small subset of that alphabet is a different field, not
    # a biased draw from the same one, so it is structure and is judged by what it holds — its
    # own entropy, credited in `analyze` — rather than pooled with the columns it does not
    # resemble.
    #
    # "Far fewer" is measured against what uniform draws would show: n draws from a k-symbol
    # alphabet reveal k(1 - (1 - 1/k)^n) distinct values on average, and a column showing at
    # most half of that is flagged. Chance does not get there: the distinct count of a truly
    # uniform column sits within a couple of values of its mean (its variance never exceeds the
    # mean — at n=20, k=64 the mean is 17.3 with a standard deviation of 1.5), so a random column
    # misses the bar by many deviations at every sample size the tests run at, and the count
    # scales with n, so a small sample is not mistaken for a small alphabet. A column that is
    # skewed but still reaches most of the alphabet — a biased generator — stays in the region,
    # where chi-square and the bit tests are there to catch it.
    private def self.partial_columns(distinct : Array(Int32), k : Int32, n : Int32) : Array(Bool)
      return Array(Bool).new(distinct.size, false) if k <= 1
      expected = k * (1.0 - (1.0 - 1.0 / k) ** n)
      distinct.map { |d| d > 1 && d <= expected / 2 }
    end

    # The change to `effective_entropy` for the partial columns: out goes their Σ log2(distinct),
    # in comes what the sample can vouch for. No test reads a partial column any more, so
    # nothing would catch a skew inside one or a dependence between them — twelve columns that
    # always repeat one value from a-d are 2 bits, not 24. So the credit is their measured
    # Shannon entropy, per column (a skew) and capped by the JOINT entropy of the columns taken
    # together (a dependence). For a UUID's lone variant nibble used evenly, all three agree at
    # 2 bits; neither measure can exceed log2(distinct).
    private def self.partial_credit(usable : Array(String), min_len : Int32, partial : Array(Bool),
                                    distinct_at : Array(Int32), per_pos : Array(Float64),
                                    from_end : Bool) : Float64
      cols = (0...min_len).select { |i| partial.unsafe_fetch(i) }
      capacity = cols.sum { |i| Math.log2(distinct_at.unsafe_fetch(i).to_f) }
      marginal = cols.sum { |i| per_pos.unsafe_fetch(i) }
      tuples = Hash(String, Int32).new(0)
      usable.each do |t|
        sl = t.to_slice
        w0 = from_end ? sl.size - min_len : 0
        key = String.build(cols.size) { |io| cols.each { |i| io.write_byte(sl.unsafe_fetch(w0 + i)) } }
        tuples[key] += 1
      end
      joint = shannon_hash(tuples, usable.size)
      Math.min(marginal, joint) - capacity
    end

    private def self.byte_counts(bytes : Bytes) : Array(Int32)
      counts = Array(Int32).new(256, 0)
      bytes.each { |b| counts[b] += 1 }
      counts
    end

    # A raw fixed-width bit test (monobit/poker/runs/long-run/bit-bias) only measures true
    # randomness for a power-of-two alphabet. For any other alphabet a genuinely-random token
    # fails spuriously, so a FAIL is downgraded to INFO — it no longer penalizes the rating
    # (rate counts only .fail?) and is labelled as not applicable. The encoding-neutral tests
    # (chi-square on byte frequencies, serial on symbol indices, compression vs the log2(charset)
    # floor) stay active, so real weakness is still caught.
    private def self.gate_bits(row : TestRow, pow2 : Bool) : TestRow
      return row if pow2 || !row.verdict.fail?
      TestRow.new(row.name, row.value, "#{row.detail} · n/a for non-power-of-2 alphabet", Verdict::Info)
    end

    # ── rating ────────────────────────────────────────────────────────────────────

    private def self.rate(effective : Float64, duplicate_count : Int32, seq : Bool,
                          tests : Array(TestRow), small : Bool) : Rating
      return Rating::Critical if duplicate_count > 0
      # Sequential is predictability only when little varies BESIDE the order: a counter or a
      # bare timestamp. A time-ordered id with a large random tail (UUIDv7, ULID) still carries
      # its entropy, so there the Sequential FAIL demotes once like any other failed test.
      # Ahead of the small-sample rule, as a duplicate is: nineteen ids in arrival order are a
      # counter, not a sample too small to judge (`detect_sequential` gates its only
      # coincidence-prone test, the sorted step, behind SMALL_SAMPLE itself).
      return Rating::Critical if seq && effective < 60.0
      return Rating::Inconclusive if small
      base = tier(effective)
      fails = tests.count(&.verdict.fail?)
      Rating.from_value((base.value - fails).clamp(0, 3))
    end

    private def self.tier(bits : Float64) : Rating
      if bits >= 88.0
        Rating::Secure
      elsif bits >= 60.0
        Rating::Moderate
      elsif bits >= 30.0
        Rating::Weak
      else
        Rating::Critical
      end
    end

    # ── individual tests ────────────────────────────────────────────────────────────

    private def self.uniqueness_test(unique : Int32, n : Int32, dups : Int32) : TestRow
      TestRow.new("Uniqueness", "#{unique}/#{n}",
        dups > 0 ? Gori.plural(dups, "duplicate") : "all distinct",
        dups > 0 ? Verdict::Fail : Verdict::Pass)
    end

    # Everything the bit tests read off the symbol bitstream, collected in ONE pass.
    #
    # Monobit, Runs, Long run and Cusum are each a single linear walk of the same bits, and they
    # were four of them; Poker and the two block lengths of Approx entropy were three more, all
    # over an array holding the stream at one BYTE per bit — 6.4 MB for 50,000 hex tokens, 240 MB
    # for 300 tokens of 200 KB. On a report re-run on every TUI throttle tick and MCP poll (P6)
    # that array and its walks were most of the cost, and no test needs it: the bits come straight
    # off the region's bytes, and each test keeps its own guards, thresholds and wording over the
    # numbers it already used (`bench/sequencer_stats_bench.cr`).
    record BitScan,
      size : Int64,
      ones : Int64,
      runs : Int64,
      longest : Int64,
      excursion : Int64,
      # Occurrences of each 4-bit value over the stream cut into non-overlapping groups.
      nibbles : Array(Int64),
      # Occurrences of each (`apen_m` + 1)-bit pattern over the circularly extended stream.
      windows : Array(Int64),
      apen_m : Int32

    # Each region byte is its alphabet index written MSB-first in `bps` bits; `bps` 0 (an
    # alphabet of one symbol) is an empty stream. `runs` counts TRANSITIONS + 1.
    #
    # A whole symbol at a time: what its bits do to each figure is worked out once per symbol
    # value (`SymbolBits`), so the walk costs one step per token byte instead of one per bit.
    private def self.scan_bits(region : Bytes, idx_of : Array(Int32), bps : Int32) : BitScan
      n = region.size.to_i64 * bps
      m = n > 0 ? (Math.log2(n.to_f).floor.to_i - 6).clamp(APEN_M_MIN, APEN_M_MAX) : APEN_M_MIN
      nibbles = Array(Int64).new(16, 0_i64)
      windows = Array(Int64).new(1 << (m + 1), 0_i64)
      return BitScan.new(n, 0_i64, 0_i64, 0_i64, 0_i64, nibbles, windows, m) if n == 0

      table = Array(SymbolBits).new(1 << bps) { |v| SymbolBits.of(v, bps) }
      # The stream's `m + bps`-bit patterns ending on each symbol: between them they hold every
      # (m+1)-bit window, `bps` to a pattern.
      patterns = Array(Int64).new(1 << (m + bps), 0_i64)
      tp = table.to_unsafe
      np = nibbles.to_unsafe
      pp = patterns.to_unsafe
      ix = idx_of.to_unsafe
      mask = (1 << (m + bps)) - 1
      # The last bits read, newest lowest. It starts out holding the END of the stream, which is
      # the circular extension the windows are counted over.
      acc = 0
      region[{region.size - 16, 0}.max..].each { |byte| acc = ((acc << bps) | ix[byte]) & 0xffff }
      walk = excursion = runs = longest = cur = 0_i64
      prev = -1 # never a bit value: the first bit opens a run
      loose = 0 # bits read past the last whole 4-bit group
      region.each do |byte|
        v = ix[byte]
        bits = tp + v
        acc = ((acc << bps) | v) & 0xffff
        pp[acc & mask] &+= 1
        loose &+= bps
        while loose >= 4
          loose &-= 4
          np[(acc >> loose) & 15] &+= 1
        end

        high = walk &+ bits.value.highest
        low = 0_i64 &- (walk &+ bits.value.lowest)
        excursion = high if high > excursion
        excursion = low if low > excursion
        walk &+= bits.value.sum

        same = prev == bits.value.first
        cur = (same ? cur : 0_i64) &+ bits.value.leading
        runs &+= bits.value.changes &+ (same ? 0 : 1)
        longest = cur if cur > longest
        longest = bits.value.longest.to_i64 if bits.value.longest > longest
        cur = bits.value.trailing.to_i64 if bits.value.changes > 0
        prev = v & 1
      end
      patterns.each_with_index do |count, pattern|
        next if count == 0
        bps.times { |k| windows[(pattern >> k) & ((1 << (m + 1)) - 1)] += count }
      end
      BitScan.new(n, (n + walk) // 2, runs, longest, excursion, nibbles, windows, m)
    end

    # What one symbol's bits, read MSB-first, add to `BitScan`. The walk steps +1 on a 1 and -1
    # on a 0: `sum` is where it ends, `highest`/`lowest` the extremes on the way. The rest is
    # about runs of equal bits: `first` bit, `changes` between neighbours, and the lengths of the
    # `leading`, `trailing` and `longest` run.
    private record SymbolBits, sum : Int32, highest : Int32, lowest : Int32,
      first : Int32, changes : Int32, leading : Int32, trailing : Int32, longest : Int32 do
      def self.of(v : Int32, bps : Int32) : self
        sum = changes = leading = longest = run = 0
        highest = Int32::MIN
        lowest = Int32::MAX
        prev = -1
        (bps - 1).downto(0) do |k|
          b = (v >> k) & 1
          sum += b == 1 ? 1 : -1
          highest = {highest, sum}.max
          lowest = {lowest, sum}.min
          if prev >= 0 && b != prev
            changes += 1
            run = 0
          end
          run += 1
          leading = run if changes == 0
          longest = {longest, run}.max
          prev = b
        end
        new(sum, highest, lowest, (v >> (bps - 1)) & 1, changes, leading, run, longest)
      end
    end

    private def self.monobit_test(scan : BitScan, small : Bool) : TestRow
      n = scan.size
      return insufficient("Monobit", "#{n} bits") if n < 100
      ones = scan.ones
      z = (2.0 * ones - n) / Math.sqrt(n.to_f)
      p = two_sided(z)
      TestRow.new("Monobit", "z=#{fmt(z)}", "ones #{pct(ones.to_f / n)}", grade(p, small))
    end

    private def self.poker_test(scan : BitScan, small : Bool) : TestRow
      m = scan.size // 4
      return insufficient("Poker", "#{m} groups") if m < 80
      sumsq = scan.nibbles.sum { |f| f.to_f * f.to_f }
      x = (16.0 / m) * sumsq - m
      p = chi2_sf(x, 15)
      TestRow.new("Poker", "X=#{fmt(x)}", "df 15", grade(p, small))
    end

    private def self.runs_test(scan : BitScan, small : Bool) : TestRow
      n = scan.size
      return insufficient("Runs", "#{n} bits") if n < 100
      ones = scan.ones
      zeros = n - ones
      return TestRow.new("Runs", "constant", "all bits identical", Verdict::Fail) if ones == 0 || zeros == 0
      runs = scan.runs
      mu = 2.0 * ones * zeros / n + 1.0
      variance = 2.0 * ones * zeros * (2.0 * ones * zeros - n) / (n.to_f * n * (n - 1))
      return insufficient("Runs", "#{runs} runs") if variance <= 0
      z = (runs - mu) / Math.sqrt(variance)
      p = two_sided(z)
      TestRow.new("Runs", "#{runs}", "expected #{mu.round(0).to_i}", grade(p, small))
    end

    private def self.longrun_test(scan : BitScan, small : Bool) : TestRow
      n = scan.size
      return insufficient("Long run", "#{n} bits") if n < 100
      longest = scan.longest
      exp = Math.log2(n.to_f)
      verdict = if longest >= 2.5 * exp
                  small ? Verdict::Warn : Verdict::Fail
                elsif longest >= 2.0 * exp
                  Verdict::Warn
                else
                  Verdict::Pass
                end
      TestRow.new("Long run", "#{longest}", "expected ~#{exp.round(0).to_i}", verdict)
    end

    private def self.chi_square_test(gcounts : Array(Int32), present : Array(UInt8),
                                     total : Int64, small : Bool) : TestRow
      k = present.size
      return TestRow.new("Chi-square", "1 value", "no byte variation", Verdict::Fail) if k < 2
      e = total.to_f / k
      return insufficient("Chi-square", "E=#{fmt(e)}") if e < 5.0
      x = 0.0
      present.each do |b|
        d = gcounts[b] - e
        x += d * d / e
      end
      p = chi2_sf(x, k - 1)
      TestRow.new("Chi-square", "p=#{fmt(p)}", "df #{k - 1}", grade(p, small))
    end

    # Lag-1 serial correlation over the concatenated SYMBOL stream (detects structure /
    # transitions a uniform frequency table would miss), using the alphabet indices so a
    # hex/base64 encoding doesn't inject spurious correlation.
    #
    # Only the lag-1 products need a walk of the region: the plain sums come from the byte
    # counts, less the one symbol each side of the pairing lacks. Whole numbers far below 2^53,
    # so the figures are exact.
    private def self.serial_test(region : Bytes, gcounts : Array(Int32), idx_of : Array(Int32), small : Bool) : TestRow
      m = region.size
      return insufficient("Serial corr", "#{m} symbols") if m < 100
      pairs = m - 1
      sum = sum2 = 0_i64
      gcounts.each_with_index do |c, b|
        next if c == 0
        v = idx_of.unsafe_fetch(b).to_i64
        sum += v * c
        sum2 += v * v * c
      end
      ix = idx_of.to_unsafe
      first = x = ix[region.unsafe_fetch(0)]
      products = 0_i64
      i = 1
      while i < m
        y = ix[region.unsafe_fetch(i)]
        products &+= x &* y
        x = y
        i += 1
      end
      sx = (sum - x).to_f
      sy = (sum - first).to_f
      sx2 = (sum2 - x * x).to_f
      sy2 = (sum2 - first * first).to_f
      sxy = products.to_f
      den = Math.sqrt((pairs * sx2 - sx * sx) * (pairs * sy2 - sy * sy))
      r = den == 0 ? 0.0 : (pairs * sxy - sx * sy) / den
      verdict = if r.abs > 0.1
                  small ? Verdict::Warn : Verdict::Fail
                elsif r.abs > 0.05
                  Verdict::Warn
                else
                  Verdict::Pass
                end
      TestRow.new("Serial corr", "r=#{fmt(r)}", "lag-1 symbol", verdict)
    end

    # Deflate ratio vs the token alphabet's own entropy floor (log2(charset)/8). A random
    # token compresses to ~its floor; a ratio well below it means real structure. Judging
    # against a flat 1.0 would wrongly fail every hex/base64 token for its encoding.
    private def self.compression_test(region : Bytes, bytes : Int64,
                                      charset_size : Int32, small : Bool) : TestRow
      return insufficient("Compression", "#{bytes} bytes") if bytes < 64
      # Cap the deflate input. The ratio is a stable statistic long before the whole sample is
      # consumed, but a full 50k-token sample is multiple megabytes to deflate — on a path the
      # TUI re-runs on a throttle and an MCP poll re-runs for new tokens. A prefix of the
      # region buffer, so the constant columns a structural prefix contributes (which deflate to
      # nothing and would drag the ratio under any floor) are already out of it.
      raw = region[0, {region.size, COMPRESS_SCAN_CAP}.min]
      io = IO::Memory.new(raw.size // 2)
      Compress::Deflate::Writer.open(io, &.write(raw))
      ratio = io.size.to_f / raw.size
      floor = charset_size <= 1 ? 0.0 : Math.log2(charset_size.to_f) / 8.0
      verdict = if ratio < floor * 0.85
                  small ? Verdict::Warn : Verdict::Fail
                elsif ratio < floor * 0.95
                  Verdict::Warn
                else
                  Verdict::Pass
                end
      # Say so when the ratio came from a prefix rather than the whole sample, so the number is
      # never silently a different measurement from the one the sample size implies.
      detail = raw.size < bytes ? "floor #{fmt(floor)} · first #{raw.size // 1024} KB" : "floor #{fmt(floor)}"
      TestRow.new("Compression", fmt(ratio), detail, verdict)
    end

    # How much of the token is skeleton rather than secret. INFO, never a FAIL: these columns
    # already contribute 0 to `effective_entropy`, so grading them again would charge the same
    # weakness twice — this row exists to explain a low headline figure, not to lower it.
    private def self.structure_test(constant : Int32, partial : Int32, min_len : Int32, from_end : Bool) : TestRow
      return TestRow.new("Structure", "—", "no fixed window", Verdict::Info) if min_len <= 0
      anchor = from_end ? "aligned to token end" : "aligned to token start"
      varying = min_len - constant - partial
      detail = if constant + partial == 0
                 "every position varies · #{anchor}"
               elsif partial == 0
                 "#{varying} varying · #{anchor}"
               else
                 "#{varying} varying · #{partial} partially fixed · #{anchor}"
               end
      TestRow.new("Structure", "#{constant}/#{min_len} fixed", detail, Verdict::Info)
    end

    # NIST SP 800-22 §2.13 (forward cumulative sums). The bits walk ±1 and the statistic is the
    # largest absolute excursion. A generator whose bias appears only partway through the stream
    # — a counter that rolls over, a pool that degrades once it drains — keeps a balanced ONES
    # TOTAL and sails through Monobit while walking far off zero here.
    private def self.cusum_test(scan : BitScan, small : Bool) : TestRow
      n = scan.size
      return insufficient("Cusum", "#{n} bits") if n < 100
      z = scan.excursion
      # A walk that never leaves zero is not a near-miss — it is a perfectly alternating stream.
      return TestRow.new("Cusum", "z=0", "walk never leaves 0", small ? Verdict::Warn : Verdict::Fail) if z == 0
      p = cusum_p(z, n)
      TestRow.new("Cusum", "z=#{z}", "max excursion · expected ~#{Math.sqrt(n.to_f).round.to_i}", grade(p, small))
    end

    # The forward-cusum p-value: 1 - Σ[Φ((4k+1)z/√n) - Φ((4k-1)z/√n)] + Σ[Φ((4k+3)z/√n) -
    # Φ((4k+1)z/√n)], both series over k ≈ ±n/(4z). For a random walk z ≈ √n, so the term count
    # is ≈ √n/2 — a few hundred terms even on a multi-megabit stream. A z small enough to blow
    # that budget (n/z past CUSUM_MAX_TERMS·4) means an excursion orders of magnitude under the
    # random expectation, which is itself decisive: report 0 rather than spend the series
    # confirming it.
    private def self.cusum_p(z : Int64, n : Int64) : Float64
      return 0.0 if n.to_f / z > 4.0 * CUSUM_MAX_TERMS
      sq = Math.sqrt(n.to_f)
      zf = z.to_f
      kmax = ((n.to_f / zf - 1.0) / 4.0).floor.to_i
      sum1 = 0.0
      k = ((-n.to_f / zf + 1.0) / 4.0).ceil.to_i
      while k <= kmax
        sum1 += phi(((4 * k + 1) * zf) / sq) - phi(((4 * k - 1) * zf) / sq)
        k += 1
      end
      sum2 = 0.0
      k = ((-n.to_f / zf - 3.0) / 4.0).ceil.to_i
      while k <= kmax
        sum2 += phi(((4 * k + 3) * zf) / sq) - phi(((4 * k + 1) * zf) / sq)
        k += 1
      end
      (1.0 - sum1 + sum2).clamp(0.0, 1.0)
    end

    # NIST SP 800-22 §2.12. Compares the pattern-frequency entropy of m-bit blocks with that of
    # (m+1)-bit blocks: for a random stream the extra bit buys a full ln2 of surprise. A stream
    # built from a repeating block — a nonce reused across a chunk of the token, a PRNG with a
    # short cycle — keeps every SINGLE-bit frequency uniform (so Monobit/Poker pass) while the
    # transition structure gives it away here.
    private def self.approx_entropy_test(scan : BitScan, small : Bool) : TestRow
      n = scan.size
      return insufficient("Approx entropy", "#{n} bits") if n < APEN_MIN_BITS
      m = scan.apen_m
      # Every (m+1)-bit window opens with the m-bit window that starts on the same bit, so the
      # shorter counts are the longer ones summed in pairs.
      wide = scan.windows
      narrow = Array(Int64).new(1 << m) { |v| wide[2 * v] + wide[2 * v + 1] }
      apen = block_phi(narrow, n) - block_phi(wide, n)
      chi = 2.0 * n * (Math.log(2.0) - apen)
      p = chi2_sf(chi, 1 << m)
      TestRow.new("Approx entropy", "ApEn=#{fmt(apen)}", "m=#{m} · ideal #{fmt(Math.log(2.0))}", grade(p, small))
    end

    # φ^(m): Σ π ln π over the block patterns of the CIRCULARLY extended bitstream (the last
    # bits wrap onto the first), so all n windows exist and the two φ values are comparable.
    private def self.block_phi(counts : Array(Int64), n : Int64) : Float64
      total = n.to_f
      s = 0.0
      counts.each do |c|
        next if c == 0
        pr = c / total
        s += pr * Math.log(pr)
      end
      s
    end

    # NIST SP 800-22 §2.6 (discrete Fourier transform). Counts how many spectral peaks fall
    # under the 95% height threshold; a periodic component pushes peaks above it. This is the
    # test that catches a linear-congruential or time-seeded generator — such a stream has
    # uniform bit frequencies, well-behaved runs and near-ideal compression, and every other
    # row in this table passes it.
    private def self.spectral_test(region : Bytes, idx_of : Array(Int32), bps : Int32,
                                   size : Int64, small : Bool) : TestRow
      avail = {size, DFT_MAX_BITS}.min
      return insufficient("Spectral", "#{size} bits") if avail < DFT_MIN_BITS
      n = 1 << Math.log2(avail.to_f).floor.to_i # radix-2 FFT wants a power-of-two length
      re = Array(Float64).new(n) do |i|
        v = idx_of.unsafe_fetch(region.unsafe_fetch(i // bps))
        (v >> (bps - 1 - i % bps)) & 1 == 1 ? 1.0 : -1.0
      end
      im = Array(Float64).new(n, 0.0)
      fft(re, im)
      threshold = Math.sqrt(Math.log(1.0 / 0.05) * n)
      half = n // 2
      below = 0
      half.times { |i| below += 1 if Math.sqrt(re[i] * re[i] + im[i] * im[i]) < threshold }
      expected = 0.95 * half
      d = (below - expected) / Math.sqrt(n * 0.95 * 0.05 / 4.0)
      # Say so when the spectrum came from a prefix, so the number is never silently a different
      # measurement from the one the sample size implies (same rule as the compression row).
      scope = n < size ? " · first #{n} bits" : ""
      TestRow.new("Spectral", "d=#{fmt(d)}", "#{below}/#{half} peaks under T#{scope}", grade(two_sided(d), small))
    end

    # In-place iterative radix-2 Cooley-Tukey FFT. `re`/`im` must share a power-of-two length.
    # The twiddle factor is advanced by recurrence rather than recomputed per butterfly: the
    # accumulated drift over the 2^16-bit cap is far below the resolution of a peak COUNT
    # against a fixed threshold, and per-step trig would cost a million calls.
    private def self.fft(re : Array(Float64), im : Array(Float64)) : Nil
      n = re.size
      j = 0
      (1...n).each do |i|
        bit = n >> 1
        while j & bit != 0
          j ^= bit
          bit >>= 1
        end
        j |= bit
        if i < j
          re.swap(i, j)
          im.swap(i, j)
        end
      end
      len = 2
      while len <= n
        ang = -2.0 * Math::PI / len
        wr = Math.cos(ang)
        wi = Math.sin(ang)
        half = len // 2
        i = 0
        while i < n
          cr = 1.0
          ci = 0.0
          half.times do |k|
            ur = re.unsafe_fetch(i + k)
            ui = im.unsafe_fetch(i + k)
            xr = re.unsafe_fetch(i + k + half)
            xi = im.unsafe_fetch(i + k + half)
            vr = xr * cr - xi * ci
            vi = xr * ci + xi * cr
            re.unsafe_put(i + k, ur + vr)
            im.unsafe_put(i + k, ui + vi)
            re.unsafe_put(i + k + half, ur - vr)
            im.unsafe_put(i + k + half, ui - vi)
            ncr = cr * wr - ci * wi
            ci = cr * wi + ci * wr
            cr = ncr
          end
          i += len
        end
        len <<= 1
      end
    end

    # Standard normal CDF, for the cusum series.
    private def self.phi(x : Float64) : Float64
      0.5 * Math.erfc(-x / Math.sqrt(2.0))
    end

    # `constant`/`bps` locate the structural window columns, whose bits are skipped. A
    # constant column's ones-count is 0 or n by definition, so every one of its bits scores
    # |z| = √n and counted as "biased" — a token behind an 8-character prefix reported 85 of 160
    # positions biased on a corpus whose varying region was flawless, and a UUIDv4's variant
    # nibble has two such bits of its own (`partial_columns`). Structure is reported by
    # its own INFO row; this row is about the bits that were supposed to be random.
    private def self.bit_bias_test(ones_at : Array(Int32), n : Int32, small : Bool,
                                   constant : Array(Bool), bps : Int32) : TestRow
      return insufficient("Bit bias", "no fixed window") if ones_at.empty? || n < SMALL_SAMPLE
      total = 0
      biased = 0
      ones_at.each_with_index do |c, i|
        next if bps > 0 && constant[i // bps]? == true
        total += 1
        z = (2.0 * c - n) / Math.sqrt(n.to_f)
        biased += 1 if z.abs > 2.58
      end
      return insufficient("Bit bias", "no varying column") if total == 0
      frac = biased.to_f / total
      verdict = if frac > 0.05
                  small ? Verdict::Warn : Verdict::Fail
                elsif frac > 0.02
                  Verdict::Warn
                else
                  Verdict::Pass
                end
      TestRow.new("Bit bias", "#{biased}/#{total}", "biased positions", verdict)
    end

    # ── sequential detection ────────────────────────────────────────────────────────

    # The shape guards (`decimal_byte?` below, `Char#hex?` per byte for hex) run over BYTES
    # rather than characters. `each_char` on a String allocates an iterator per token and
    # decodes UTF-8 to answer a question about ASCII, and this runs once per token on a sample
    # that reaches 50,000. The answers are the same: a multi-byte character has no byte in
    # either ASCII range, so a token carrying one is rejected by the byte test exactly where
    # the char test rejected it.
    private def self.decimal_byte?(b : UInt8) : Bool
      b >= 0x30_u8 && b <= 0x39_u8
    end

    private def self.detect_sequential(tokens : Array(String)) : {Bool, String}
      n = tokens.size
      return {false, "n/a"} if n < 3
      # Numeric fast path — incrementing/decrementing counters.
      if tokens.all? { |t| !t.empty? && t.bytesize <= 18 && t.to_slice.all? { |b| decimal_byte?(b) } }
        vals = tokens.map(&.to_i64)
        inc = (1...vals.size).all? { |i| vals[i] > vals[i - 1] }
        dec = (1...vals.size).all? { |i| vals[i] < vals[i - 1] }
        if inc || dec
          step = constant_step(vals)
          return {true, step ? "constant step #{step}" : (inc ? "monotonic up" : "monotonic down")}
        end
        # Reached only when arrival order is NEITHER ascending nor descending — so
        # "shuffled" below is an earned claim, not a guess. Collection order isn't
        # issuance order once concurrency > 1 (sequence_start allows up to 20 in
        # flight): two in-flight replays can complete swapped, so a textbook
        # incrementing counter can arrive shuffled and the inc/dec check above misses
        # it. Check the SORTED values for an even step — order-independent, so
        # concurrent collection can't hide it. Gated behind SMALL_SAMPLE because a tiny
        # sample "sorts evenly" by pure coincidence often enough to be noise (e.g.
        # [1, 5, 3] sorts to a constant step of 2 despite being a genuinely
        # non-monotonic 3-token run — see the up-then-down spec); at real sample sizes
        # that coincidence is negligible.
        if n >= SMALL_SAMPLE && (step = constant_step(vals.sort))
          return {true, "constant step #{step} (sorted — arrival order was shuffled)"}
        end
        # A counter with jitter (a time-based id, a step plus noise) collected with two
        # replays swapped is neither monotonic nor evenly stepped, yet tracks arrival order
        # as closely as the hex path's correlation test asks — the same values spelled in hex
        # were flagged. Gated like the sorted check: three random values correlate by chance.
        # Offset by the minimum first: a 1.7e15 time-based id with small jitter loses its whole
        # spread to the sum-of-squares in raw magnitude.
        lo = vals.min
        if n >= SMALL_SAMPLE && (r = pearson(Array(Float64).new(n, &.to_f), vals.map { |v| (v - lo).to_f })).abs > 0.9
          return {true, "corr=#{fmt(r)}"}
        end
        return {false, "non-monotonic"}
      end
      # Hex path — same correlation idea as the general path below, but decodes each
      # token's hex DIGITS to their numeric value first instead of reading raw ASCII
      # bytes. `leading_value` (the general path) treats the string's own bytes as the
      # magnitude, which silently distorts hex text: ASCII '9' (0x39) to 'a' (0x61) is a
      # 40-point jump for what is logically a +1 step, so a straightforward incrementing
      # hex counter can land well under the 0.9 threshold and be missed entirely —
      # confirmed: `2..301` formatted as zero-padded `%08x` scores corr=0.774 under the
      # general path despite being a textbook sequential counter. Decoding nibbles first
      # keeps the magnitude linear in the counter's real value, matching the numeric fast
      # path's precision for decimal tokens above.
      if tokens.all? { |t| !t.empty? && t.to_slice.all?(&.unsafe_chr.hex?) }
        skip = common_prefix_len(tokens)
        xs = Array(Float64).new(n, &.to_f)
        ys = tokens.map { |t| hex_leading_value(t, skip) }
        r = pearson(xs, ys)
        return {true, "corr=#{fmt(r)}"} if r.abs > 0.9
        # Order-independent second look, the SAME one the decimal fast path above already
        # takes and for the same reason: collection order is not issuance order once
        # concurrency > 1, so two in-flight replays can complete swapped and a textbook
        # incrementing counter arrives shuffled. Correlation with arrival order then falls to
        # ~0 and the row reads "none" — a clean bill of health for the exact token shape this
        # test exists to catch. Measured on `2..301` as `%08x`: corr 1.00 in order, 0.02
        # shuffled. Hex is where this matters most, because it is what session ids are
        # actually spelled in; decimal got the fix and hex did not.
        #
        # The general path below cannot reuse it — see its own comment — but this one can,
        # because a hex token's varying region IS a number, so the sorted values either form
        # an even arithmetic progression or they do not.
        if n >= SMALL_SAMPLE && (vals = hex_span_values(tokens, skip)) && (step = constant_step(vals.sort!))
          return {true, "constant step #{step} (sorted — arrival order was shuffled)"}
        end
        return {false, "corr=#{fmt(r)}"}
      end
      # General path — correlation of arrival order with a leading-byte magnitude. Shares
      # the same order-dependency the numeric fast path had above (arrival order can be
      # shuffled by concurrency), but isn't fixed here — a coordinate-only fix couldn't
      # reuse the sort-then-diff trick since this path also weighs HOW closely order
      # tracks magnitude, not just whether the values are evenly spaced.
      # Skip the constant prefix every token shares before reading the leading magnitude. A
      # counter behind an >=8-char fixed prefix (`PREFIXAB000001`, `PREFIXAB000002`, …) has a
      # CONSTANT leading value in the first 8 bytes → variance 0 → correlation 0 → mislabeled
      # "none/random", exactly the token shape a tester is trying to catch. Dropping the shared
      # prefix puts the varying region under the 8-byte window.
      skip = common_prefix_len(tokens)
      xs = Array(Float64).new(n, &.to_f)
      ys = tokens.map { |t| leading_value(t, skip) }
      r = pearson(xs, ys)
      {r.abs > 0.9, "corr=#{fmt(r)}"}
    end

    # Length of the longest prefix every token shares, byte-wise. Bounded by the shortest
    # token. Zero when the tokens diverge at the first byte (the common case).
    private def self.common_prefix_len(tokens : Array(String)) : Int32
      return 0 if tokens.size < 2
      first = tokens[0].to_slice
      len = first.size
      # A token at a time, not a byte position at a time: see `positional`.
      tokens.each do |t|
        sl = t.to_slice
        len = sl.size if sl.size < len
        i = 0
        while i < len && sl.unsafe_fetch(i) == first.unsafe_fetch(i)
          i += 1
        end
        len = i
        break if len == 0
      end
      len
    end

    # The constant gap between every consecutive pair in `values`, or nil if the gaps
    # vary (or all values are identical). Short-circuits on the first mismatching pair
    # rather than building a full delta array + `.uniq` just to read its size. Shared by
    # detect_sequential's arrival-order and sorted-order checks so both express "is this
    # an even arithmetic progression" the same way.
    private def self.constant_step(values : Array(Int64)) : Int64?
      return nil if values.size < 2
      step = values[1] - values[0]
      return nil if step == 0
      (2...values.size).all? { |i| values[i] - values[i - 1] == step } ? step : nil
    end

    private def self.leading_value(t : String, skip : Int32 = 0) : Float64
      v = 0.0
      slice = t.to_slice
      start = {skip, slice.size}.min
      slice[start, {8, slice.size - start}.min].each { |b| v = v * 256.0 + b }
      v
    end

    # The exact integer value of each token's VARYING hex region (everything past the shared
    # prefix), or nil when one of them is too wide to hold — the sorted-step check needs exact
    # arithmetic, where `hex_leading_value`'s Float64 magnitude would round.
    #
    # 15 digits = 60 bits, so the product always fits an Int64. A wider varying region is
    # declined rather than truncated: the high digits of a counter are not themselves an even
    # progression once the low ones are dropped, so a truncated read could only ever turn a
    # real answer into a wrong one. A counter is normally zero-padded, which puts its constant
    # head into `skip` and leaves a narrow tail here.
    # Over the token's own bytes rather than a `byte_slice` per token: `analyze` runs on a UI
    # throttle over a sample that reaches 50,000, and the width guard below then declines on
    # the FIRST token of a wide corpus — so a full random-hex sample pays one bounds check
    # here, not 50,000 String allocations.
    private def self.hex_span_values(tokens : Array(String), skip : Int32) : Array(Int64)?
      vals = Array(Int64).new(tokens.size)
      tokens.each do |t|
        sl = t.to_slice
        start = skip.clamp(0, sl.size)
        return nil if sl.size - start <= 0 || sl.size - start > 15
        v = 0_i64
        i = start
        while i < sl.size
          b = sl.unsafe_fetch(i)
          nibble = case b
                   when 0x30_u8..0x39_u8 then (b - 0x30_u8).to_i32
                   when 0x61_u8..0x66_u8 then (b - 0x61_u8).to_i32 + 10
                   when 0x41_u8..0x46_u8 then (b - 0x41_u8).to_i32 + 10
                   else                       return nil
                   end
          v = v * 16 + nibble
          i += 1
        end
        vals << v
      end
      vals
    end

    # Like `leading_value`, but for hex text: decodes each character to its NIBBLE value
    # (0-15) instead of using the character's raw ASCII byte — see the hex path in
    # `detect_sequential` for why the distinction matters. Window widened to 16 chars (64
    # bits of hex) to match `leading_value`'s 8-BYTE window at one hex digit per nibble.
    #
    # Over the token's own BYTES, the same reason `hex_span_values` gives one method up: this
    # is called once per token on a sample that reaches 50,000, and `t.chars` allocated a
    # full Array(Char) — then `chars[start, 16]` a second one — per token, ~13 MB of garbage
    # on a 50k×32 hex corpus for a 16-byte read. Only tokens the hex guard in
    # `detect_sequential` already accepted reach here, so every byte is an ASCII hex digit and
    # the byte window and the char window are the same window.
    private def self.hex_leading_value(t : String, skip : Int32 = 0) : Float64
      v = 0.0
      sl = t.to_slice
      i = {skip, sl.size}.min
      stop = {i + 16, sl.size}.min
      while i < stop
        b = sl.unsafe_fetch(i)
        v = v * 16.0 + (b <= 0x39_u8 ? (b - 0x30_u8).to_i32 : ((b | 0x20_u8) - 0x61_u8).to_i32 + 10)
        i += 1
      end
      v
    end

    private def self.pearson(xs : Array(Float64), ys : Array(Float64)) : Float64
      m = xs.size
      return 0.0 if m < 2
      sx = xs.sum; sy = ys.sum
      sxy = 0.0; sx2 = 0.0; sy2 = 0.0
      m.times do |i|
        sxy += xs[i] * ys[i]
        sx2 += xs[i] * xs[i]
        sy2 += ys[i] * ys[i]
      end
      # Each factor is a variance (scaled by m) and mathematically can't be negative, but
      # floating-point cancellation can land it just below 0 for a constant/near-constant
      # series — clamp before the product so sqrt never sees a negative radicand and
      # returns NaN. A clamped-to-0 factor means (near-)zero variance, so den == 0 below
      # still catches it and correlation falls back to the intended 0.0.
      vx = {0.0, m * sx2 - sx * sx}.max
      vy = {0.0, m * sy2 - sy * sy}.max
      den = Math.sqrt(vx * vy)
      den == 0 ? 0.0 : (m * sxy - sx * sy) / den
    end

    # ── shared numeric helpers ──────────────────────────────────────────────────────

    # How many tokens carry a 1 in each bit of the fixed `min_len × bps` symbol-bit window —
    # the per-symbol-bit bias that feeds the chart and `bit_bias_test`. Anchored to whichever
    # end `aligned_positions` chose: a suffix-aligned corpus measured from the start would
    # score every column's bias against bytes from different logical fields.
    #
    # Counted per (COLUMN, SYMBOL) first, then expanded to per-bit once. Asking the question a
    # bit at a time walked `min_len × bps` of them per token — 6.4M bounds-checked increments
    # on a 50,000-token hex sample, 23 ms of a 153 ms report — when the answer depends only on
    # WHICH SYMBOL stands in each column. The tally costs one increment per column per token (a
    # quarter of that at hex's bps 4, a sixth at base64's 6) and the expansion is
    # `min_len × (charset + 1) × bps`, thousands of ops rather than millions.
    #
    # Keyed on the ALPHABET INDEX rather than the raw byte, so the table is
    # `min_len × (charset + 1)` — 17 slots per column for hex, 65 for base64 — instead of
    # `min_len × 256`. The window is read over whole tokens, so a corpus of long tokens (a
    # multi-KB JWT) would otherwise pay a kilobyte of scratch per token BYTE on a report the
    # TUI re-runs on a throttle. `BIAS_TALLY_MAX` is the far end of the same worry.
    #
    # The extra slot is for a byte with NO alphabet index. `idx_of` is -1 for a byte that
    # appears only in a structural column — those bytes are cut from the variable region the
    # alphabet was built from — and -1 shifts to all-ones, so such a byte counts toward every
    # bit, exactly as the per-bit form did. A constant column contributes the same count to all
    # of its bits either way, which `bit_bias_test` then skips by its structural mask.
    private def self.symbol_bit_ones(usable : Array(String), min_len : Int32, bps : Int32,
                                     idx_of : Array(Int32), charset_size : Int32,
                                     from_end : Bool) : Array(Int32)
      ones_at = Array(Int32).new(min_len * bps, 0)
      return ones_at if bps <= 0
      slots = charset_size + 1 # …+ the "absent from the alphabet" bucket
      # The tally only pays where its two terms are the small ones, and BOTH can stop being
      # so. Its table and its expansion are `min_len × slots`, independent of the sample size:
      # with fewer tokens than slots the expansion alone already costs more than asking every
      # token directly, and with very long tokens `min_len` carries the table past everything
      # else the report allocates (measured on 300 × 200 KB byte-soup tokens: a 205 MB scratch
      # array for no gain in time). Outside the band, ask directly — the same increments, in
      # the shape the count-per-column form is an optimization OF.
      if usable.size < slots || min_len.to_i64 * slots > BIAS_TALLY_MAX
        return bit_ones_per_token(usable, ones_at, min_len, bps, idx_of, from_end)
      end
      col_counts = Array(Int32).new(min_len * slots, 0)
      cc = col_counts.to_unsafe
      ix = idx_of.to_unsafe
      usable.each do |t|
        sl = t.to_slice
        sp = sl.to_unsafe + (from_end ? sl.size - min_len : 0)
        p = 0
        while p < min_len
          v = ix[sp[p]]
          cc[p * slots + (v < 0 ? charset_size : v)] += 1
          p += 1
        end
      end
      oa = ones_at.to_unsafe
      p = 0
      while p < min_len
        row = p * slots
        s = 0
        while s < slots
          count = cc[row + s]
          expand_bit_ones(oa, p * bps, s == charset_size ? -1 : s, bps, count) if count > 0
          s += 1
        end
        p += 1
      end
      ones_at
    end

    # `symbol_bit_ones` asked one token at a time — the form the per-column tally is an
    # optimization OF, and the one that stays right where the tally's own two terms stop being
    # the small ones. Fills and returns `ones_at`.
    private def self.bit_ones_per_token(usable : Array(String), ones_at : Array(Int32),
                                        min_len : Int32, bps : Int32, idx_of : Array(Int32),
                                        from_end : Bool) : Array(Int32)
      oa = ones_at.to_unsafe
      usable.each do |t|
        sl = t.to_slice
        sp = sl.to_unsafe + (from_end ? sl.size - min_len : 0)
        p = 0
        while p < min_len
          expand_bit_ones(oa, p * bps, idx_of.unsafe_fetch(sp[p]), bps, 1)
          p += 1
        end
      end
      ones_at
    end

    # Add `count` to each of the `bps` bit slots of one column whose symbol index is `v`,
    # MSB-first — the same bit order `scan_bits` reads the bitstream in.
    private def self.expand_bit_ones(oa : Pointer(Int32), at : Int32, v : Int32,
                                     bps : Int32, count : Int32) : Nil
      k = 0
      while k < bps
        oa[at + k] += count if (v >> (bps - 1 - k)) & 1 == 1
        k += 1
      end
    end

    private def self.shannon(counts : Indexable(Int32), n : Int64) : Float64
      return 0.0 if n <= 0
      h = 0.0
      counts.each do |c|
        next if c == 0
        pr = c.to_f / n
        h -= pr * Math.log2(pr)
      end
      h
    end

    private def self.shannon_hash(counts : Hash(K, Int32), n : Int32) : Float64 forall K
      return 0.0 if n <= 0
      h = 0.0
      counts.each_value do |c|
        next if c == 0
        pr = c.to_f / n
        h -= pr * Math.log2(pr)
      end
      h
    end

    private def self.classify(present : Array(UInt8)) : String
      return "—" if present.empty?
      chars = present.map(&.chr)
      return "digits" if chars.all?(&.ascii_number?)
      return "lower-hex" if chars.all? { |c| c.ascii_number? || ('a'..'f').includes?(c) }
      return "upper-hex" if chars.all? { |c| c.ascii_number? || ('A'..'F').includes?(c) }
      return "hex" if chars.all? { |c| c.ascii_number? || ('a'..'f').includes?(c) || ('A'..'F').includes?(c) }
      return "base64url" if chars.all? { |c| c.ascii_alphanumeric? || c == '-' || c == '_' || c == '=' }
      return "base64" if chars.all? { |c| c.ascii_alphanumeric? || c == '+' || c == '/' || c == '=' }
      return "ascii" if chars.all? { |c| c.ord >= 0x20 && c.ord <= 0x7e }
      "binary"
    end

    private def self.histogram(values : Array(Int32), bins : Int32, min : Int32, max : Int32) : Array(Int32)
      acc = Array(Int32).new(bins, 0)
      return acc if bins <= 0
      span = (max - min).to_f
      values.each do |v|
        idx = span <= 0 ? 0 : ((v - min).to_f / span * (bins - 1)).round.to_i
        acc[idx.clamp(0, bins - 1)] += 1
      end
      acc
    end

    # Two-sided normal p-value for a z-score (P(|Z| > |z|)).
    private def self.two_sided(z : Float64) : Float64
      Math.erfc(z.abs / Math.sqrt(2.0))
    end

    # Upper-tail chi-square p-value via the Wilson–Hilferty normal approximation.
    private def self.chi2_sf(x : Float64, df : Int32) : Float64
      return 1.0 if x <= 0 || df <= 0
      k = df.to_f
      t = 2.0 / (9.0 * k)
      z = ((x / k) ** (1.0 / 3.0) - (1.0 - t)) / Math.sqrt(t)
      0.5 * Math.erfc(z / Math.sqrt(2.0))
    end

    # Verdict for a p-value test. The bands are Bonferroni-split across the family — see
    # `P_VALUE_TESTS` for why a per-test α would make every added test cost accuracy.
    private def self.grade(p : Float64, small : Bool) : Verdict
      if p < ALPHA_FAIL
        small ? Verdict::Warn : Verdict::Fail
      elsif p < ALPHA_WARN
        Verdict::Warn
      else
        Verdict::Pass
      end
    end

    private def self.insufficient(name : String, value : String) : TestRow
      TestRow.new(name, value, "insufficient sample", Verdict::Info)
    end

    private def self.fmt(v : Float64) : String
      v.abs < 0.0005 ? "0.00" : v.round(v.abs < 10 ? 3 : 1).to_s
    end

    private def self.pct(frac : Float64) : String
      "#{(frac * 100).round(1)}%"
    end

    private def self.empty_report(sample_count : Int32) : Report
      Report.new(
        sample_count: sample_count, usable_count: 0,
        min_len: 0, max_len: 0, variable_length: false,
        charset_size: 0, charset_label: "—",
        bits_per_char: 0.0, shannon_total: 0.0, effective_entropy: 0.0, length_entropy: 0.0,
        uniqueness: 0.0, duplicate_count: 0, sequential: false, rating: Rating::Inconclusive,
        tests: [TestRow.new("Samples", "0", "no usable tokens", Verdict::Info)],
        char_counts: [] of {UInt8, Int32}, len_hist: [] of Int32, len_min: 0, len_max: 0,
        per_pos_entropy: [] of Float64, bit_bias: [] of Float64)
    end
  end
end
