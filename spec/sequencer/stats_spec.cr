require "../spec_helper"

private alias S = Gori::Sequencer::Stats

# Deterministic hex tokens of `len` nibbles from a seeded PRNG (reproducible specs).
private def random_hex(count : Int32, len : Int32, seed : UInt64 = 1234_u64) : Array(String)
  rng = Random.new(seed)
  Array(String).new(count) { String.build { |io| len.times { io << "0123456789abcdef"[rng.rand(16)] } } }
end

# Deterministic RFC 9562 UUIDv4s: version nibble 4, variant bits 10 (8/9/a/b).
private def random_uuid4(count : Int32, seed : UInt64, hyphens : Bool) : Array(String)
  rng = Random.new(seed)
  Array(String).new(count) do
    b = Bytes.new(16) { rng.rand(256).to_u8 }
    b[6] = (b[6] & 0x0f_u8) | 0x40_u8
    b[8] = (b[8] & 0x3f_u8) | 0x80_u8
    h = b.hexstring
    hyphens ? "#{h[0, 8]}-#{h[8, 4]}-#{h[12, 4]}-#{h[16, 4]}-#{h[20, 12]}" : h
  end
end

# The `detail` string of the Sequential test row for a given token set — the human-readable
# classification ("constant step N", "monotonic up/down", "non-monotonic", "corr=…", "n/a").
private def seq_detail(tokens : Array(String)) : String
  S.analyze(tokens).tests.find { |t| t.name == "Sequential" }.not_nil!.detail
end

describe Gori::Sequencer::Stats do
  it "rates a large high-entropy hex corpus as strong with no duplicates" do
    report = S.analyze(random_hex(300, 32))
    report.usable_count.should eq(300)
    report.duplicate_count.should eq(0)
    report.sequential.should be_false
    report.charset_label.should eq("lower-hex")
    report.effective_entropy.should be > 110.0                               # ~32 positions × 4 bits
    report.rating.in?(S::Rating::Moderate, S::Rating::Secure).should be_true # Inconclusive is off the ordinal scale
    report.tests.find { |t| t.name == "Uniqueness" }.not_nil!.verdict.should eq(S::Verdict::Pass)
  end

  it "flags an incrementing counter as sequential and Critical" do
    report = S.analyze((100000..100199).map(&.to_s))
    report.sequential.should be_true
    report.rating.should eq(S::Rating::Critical)
    report.tests.find { |t| t.name == "Sequential" }.not_nil!.verdict.should eq(S::Verdict::Fail)
  end

  it "fails uniqueness and rates Critical when a token repeats" do
    tokens = random_hex(80, 32) + [random_hex(1, 32).first]
    tokens << tokens[0] # force a duplicate
    report = S.analyze(tokens)
    report.duplicate_count.should be >= 1
    report.rating.should eq(S::Rating::Critical)
    report.tests.find { |t| t.name == "Uniqueness" }.not_nil!.verdict.should eq(S::Verdict::Fail)
  end

  it "rates an all-identical corpus Critical with zero per-position entropy" do
    report = S.analyze(Array.new(50, "SAMESAMESAME1234"))
    report.duplicate_count.should eq(49)
    report.rating.should eq(S::Rating::Critical)
    report.per_pos_entropy.all? { |e| e == 0.0 }.should be_true
  end

  it "grades a short-token corpus as weak (low effective entropy)" do
    report = S.analyze(random_hex(120, 8)) # 8 hex → ~32 bits
    report.effective_entropy.should be < 40.0
    report.rating.value.should be <= S::Rating::Weak.value
  end

  it "grades nothing for a tiny sample: the per-column cap, not the token, would decide" do
    report = S.analyze(random_hex(6, 32))
    report.usable_count.should eq(6)
    report.rating.should eq(S::Rating::Inconclusive)
    report.rationale.should eq("only 6 usable tokens — need ≥ 20")
  end

  # `gori run sequence --tokens one.txt` printed `CRITICAL (effective entropy 0.0b · all tests
  # passed)`: one token has no column that can vary. Three random 16-hex tokens cap ~25 bits.
  it "does not rate one token, or three, CRITICAL" do
    one = S.analyze(["deadbeefcafef00d1234"])
    one.rating.should eq(S::Rating::Inconclusive)
    one.rationale.should eq("only 1 usable token — need ≥ 20")
    S.analyze(random_hex(3, 16)).rating.should eq(S::Rating::Inconclusive)
  end

  it "still condemns a duplicate in a small sample: a repeat is observed at any size" do
    S.analyze(["deadbeef", "deadbeef", "cafef00d"]).rating.should eq(S::Rating::Critical)
  end

  it "returns an empty report for no usable tokens" do
    report = S.analyze(["", "", ""])
    report.usable_count.should eq(0)
    report.rating.should eq(S::Rating::Inconclusive)
  end

  it "detects a variable-length corpus" do
    report = S.analyze(["abcd", "abcde", "abcdef"])
    report.variable_length.should be_true
    report.min_len.should eq(4)
    report.max_len.should eq(6)
  end

  # ── classify: byte-set → charset label ──────────────────────────────────────────

  it "labels each ASCII byte-set family via the classify precedence chain" do
    # digits only → digits (before hex check)
    S.analyze(Array.new(5, "1234567890")).charset_label.should eq("digits")
    # digits + uppercase A–F only → upper-hex (lower-hex requires a..f, so 'A' skips it)
    S.analyze(Array.new(5, "A1B2C3")).charset_label.should eq("upper-hex")
    # both cases of hex present → neither lower- nor upper-hex, but still hex
    S.analyze(Array.new(5, "aF3bC9")).charset_label.should eq("hex")
    # base64url-only markers ('-' / '_') plus alnum → base64url (a '-' is not hex)
    S.analyze(Array.new(5, "gZ-_09")).charset_label.should eq("base64url")
    # base64-only markers ('+' / '/') → base64 (a '+' is not allowed in base64url)
    S.analyze(Array.new(5, "ab+/CD09")).charset_label.should eq("base64")
    # printable ASCII with punctuation outside the base64 set → ascii
    S.analyze(Array.new(5, "hi! .#")).charset_label.should eq("ascii")
  end

  it "classifies any multibyte / control / invalid-UTF-8 token as binary (byte-based)" do
    S.analyze(Array.new(5, "안녕세계")).charset_label.should eq("binary")
    S.analyze(Array.new(5, "😀🎉")).charset_label.should eq("binary")
    S.analyze(Array.new(5, "a\u0001b")).charset_label.should eq("binary") # 0x01 control byte
    S.analyze(Array.new(5, String.new(Bytes[0xff_u8, 0xfe_u8, 0x80_u8]))).charset_label.should eq("binary")
  end

  # ── detect_sequential: numeric fast path ────────────────────────────────────────

  it "labels a constant-step numeric counter with its step" do
    report = S.analyze(["100", "102", "104"])
    report.sequential.should be_true
    seq_detail(["100", "102", "104"]).should eq("constant step 2")
  end

  it "labels a variable-step decreasing run 'monotonic down'" do
    report = S.analyze(["100", "98", "95"])
    report.sequential.should be_true
    seq_detail(["100", "98", "95"]).should eq("monotonic down")
  end

  it "labels a variable-step increasing run 'monotonic up'" do
    report = S.analyze(["1", "3", "6"])
    report.sequential.should be_true
    seq_detail(["1", "3", "6"]).should eq("monotonic up")
  end

  it "reports 'non-monotonic' and not-sequential for an up-then-down numeric run" do
    report = S.analyze(["1", "5", "3"])
    report.sequential.should be_false
    seq_detail(["1", "5", "3"]).should eq("non-monotonic")
  end

  # A counter behind a constant >=8-char prefix: the general (non-numeric) path reads only the
  # first 8 bytes as a magnitude, so a fixed prefix made every leading value constant → variance
  # 0 → correlation 0 → mislabeled "none". A tester reading WHY a set is weak was told the
  # obviously-sequential suffix looked random. Dropping the shared prefix puts the varying region
  # under the window.
  it "detects a counter hidden behind a constant prefix (general path)" do
    tokens = (1..220).map { |i| "PREFIXAB%06d" % i }
    report = S.analyze(tokens)
    report.sequential.should be_true
  end

  it "still does not flag genuinely random tokens behind a shared prefix" do
    rng = Random.new(7_u64)
    tokens = Array.new(220) { "PREFIXAB" + Array.new(8) { rng.rand(16).to_s(16) }.join }
    S.analyze(tokens).sequential.should be_false
  end

  # ── detect_sequential: order-independent (concurrency-reordering) detection ─────

  it "detects a shuffled-order sequential counter once the sample is large enough" do
    # sequence_start allows concurrency up to 20 — same-cause responses routinely
    # complete out of issuance order, so a real incrementing counter can be COLLECTED
    # in shuffled order. Regression for a bug where this made "Sequential" report
    # "non-monotonic"/PASS on a token set that was, in fact, a step-1 counter.
    ordered = (100000..100199).map(&.to_s)
    shuffled = ordered.shuffle(Random.new(42_u64))
    report = S.analyze(shuffled)
    report.sequential.should be_true
    seq_detail(shuffled).should eq("constant step 1 (sorted — arrival order was shuffled)")
  end

  it "detects a jittered decimal counter that arrived with one pair swapped, as its hex spelling is" do
    rng = Random.new(7_u64)
    vals = (0...300).map { |i| 10_i64**17 + i.to_i64 * 10_i64**12 + rng.rand(10_i64**12) }
    vals.swap(10, 11)
    S.analyze(vals.map(&.to_s)).sequential.should be_true
    S.analyze(vals.map { |v| "%015x" % v }).sequential.should be_true
  end

  it "does not flag a shuffled sample of genuinely random numeric tokens as sequential" do
    rng = Random.new(99_u64)
    random_ints = Array.new(200) { rng.rand(1_000_000).to_s }
    S.analyze(random_ints).sequential.should be_false
  end

  # The same fix, on the HEX path — the encoding session ids are actually spelled in, and the
  # one the decimal path's shuffle guard did not cover. Correlation with ARRIVAL order is 1.00
  # when a `%08x` counter is collected serially and ~0.02 once concurrency lets two replays
  # complete swapped, so the row read "Sequential: none" for a textbook counter.
  it "detects a shuffled-order hex counter, which arrival-order correlation cannot see" do
    ordered = (2..301).map { |i| "%08x" % i }
    shuffled = ordered.shuffle(Random.new(42_u64))
    S.analyze(shuffled).sequential.should be_true
    seq_detail(shuffled).should eq("constant step 1 (sorted — arrival order was shuffled)")
    # …and the in-order sample still reports the correlation it actually measured.
    seq_detail(ordered).should start_with("corr=")
  end

  it "detects a shuffled hex counter behind a zero-padded constant head, and uppercase" do
    # 32 hex digits: everything but the last three is a shared prefix, so the varying span the
    # exact-value check reads is narrow — which is what makes a zero-padded counter tractable
    # where a 32-digit-wide magnitude would not be.
    wide = (1000..1299).map { |i| "%032x" % i }.shuffle!(Random.new(7_u64))
    S.analyze(wide).sequential.should be_true
    upper = (2..301).map { |i| "%08X" % i }.shuffle!(Random.new(7_u64))
    S.analyze(upper).sequential.should be_true
  end

  it "does not flag a shuffled sample of genuinely random hex tokens as sequential" do
    # The control the check has to survive: same path, same shuffle, no counter.
    S.analyze(random_hex(300, 8, 555_u64)).sequential.should be_false
    S.analyze(random_hex(300, 32, 556_u64)).sequential.should be_false
  end

  it "leaves a small shuffled hex sample alone, where an even sort is coincidence" do
    # Below SMALL_SAMPLE the sorted-step trick is noise — the same gate the numeric path uses.
    tiny = ["00000002", "0000000a", "00000006"] # sorts to an even step 4; arrival order is not
    S.analyze(tiny).sequential.should be_false
  end

  it "still condemns a counter under SMALL_SAMPLE, as it condemns a duplicate" do
    # Nineteen ids in arrival order are a counter, not a sample too small to judge. The
    # small-sample rule must not get ahead of it.
    counter = (1000..1018).map(&.to_s)
    report = S.analyze(counter)
    report.sequential.should be_true
    report.rating.should eq(S::Rating::Critical)
  end

  it "does not claim shuffling for a large sample that truly arrived in ascending order" do
    # Regression: the sorted-order check must only run once the arrival-order (inc/dec)
    # check has already failed, or it falsely claims "arrival order was shuffled" for a
    # counter that was, in fact, observed directly in sequence (n=200 >= SMALL_SAMPLE).
    ordered = (100000..100199).map(&.to_s)
    seq_detail(ordered).should eq("constant step 1")
  end

  it "keeps the correct (negative) step and label for a large descending run, unshuffled" do
    # Regression: sorting-first would flip a genuine descending run's reported sign
    # (ascending "constant step 1" instead of "constant step -1") and falsely claim
    # shuffling. The arrival-order check must win here since dec is true.
    descending = (100000..100199).to_a.reverse.map(&.to_s)
    report = S.analyze(descending)
    report.sequential.should be_true
    seq_detail(descending).should eq("constant step -1")
  end

  # ── detect_sequential: 18-digit boundary guard against Int64 overflow ────────────

  it "keeps exactly-18-digit tokens on the numeric fast path" do
    eighteen = ["100000000000000000", "100000000000000001", "100000000000000002"]
    eighteen.each(&.size.should(eq(18)))
    report = S.analyze(eighteen)
    report.sequential.should be_true
    seq_detail(eighteen).should eq("constant step 1")
  end

  it "sends 19-digit numeric tokens down the general path without an Int64 overflow raise" do
    # Each value exceeds Int64::MAX (9_223_372_036_854_775_807); a to_i64 attempt would raise.
    big = ["9999999999999999999", "9999999999999999998", "9999999999999999997"]
    big.each(&.size.should(eq(19)))
    report = S.analyze(big)                    # must not raise (each exceeds Int64::MAX)
    seq_detail(big).should start_with("corr=") # general (correlation) path, not the numeric one
    # These ARE a descending counter in the last digit. Dropping the shared 18-char prefix now
    # surfaces that — before, only the identical first 8 bytes were weighed, so it read r=0 and
    # the general path MISSED an obviously-sequential set (the same defect as the prefix case).
    report.sequential.should be_true
  end

  it "never reports a NaN correlation for a constant leading-byte series (fix #16)" do
    # Regression: pearson's den = Math.sqrt((m*sx2-sx*sx)*(m*sy2-sy*sy)) can see
    # floating-point cancellation drive the y-variance factor slightly NEGATIVE for a
    # constant/near-constant series, making the radicand negative and Math.sqrt return
    # NaN — which used to leak into the detail text as "corr=NaN" even though ys here is
    # exactly constant (identical leading 8 bytes) and the correlation should read 0.
    big = ["9999999999999999999", "9999999999999999998", "9999999999999999997"]
    seq_detail(big).should_not contain("NaN")
  end

  # ── detect_sequential: general (leading-byte correlation) path ───────────────────

  it "flags non-numeric tokens whose leading byte increases monotonically as sequential" do
    inc = ('a'..'j').map { |c| "#{c}zzzzzzzz" } # first byte a<b<…<j, tail constant
    report = S.analyze(inc)
    report.sequential.should be_true
    seq_detail(inc).should start_with("corr=")
  end

  it "does not flag non-numeric tokens with a randomized leading byte" do
    rng = Random.new(2024_u64)
    letters = "ghijklmnopqrstuvwxyz"
    shuffled = Array(String).new(30) { "#{letters[rng.rand(letters.size)]}zzzzzzzz" }
    S.analyze(shuffled).sequential.should be_false
  end

  it "returns 'n/a' sequential detail for fewer than three tokens" do
    S.analyze(["abcd", "efgh"]).sequential.should be_false
    seq_detail(["abcd", "efgh"]).should eq("n/a")
    seq_detail(["solo"]).should eq("n/a")
  end

  # ── gate_bits: power-of-two alphabet gating ──────────────────────────────────────

  it "downgrades failing bit tests to INFO for a non-power-of-2 alphabet and spares the rating" do
    rng = Random.new(42_u64)
    dec = Array(String).new(60) { String.build { |io| 20.times { io << "0123456789"[rng.rand(10)] } } }
    report = S.analyze(dec)
    report.charset_size.should eq(10) # decimal, non-power-of-2

    gated = ["Monobit", "Poker", "Runs", "Long run", "Bit bias"]
    # A would-be FAIL is downgraded — no gated bit test may carry a FAIL verdict.
    report.tests.select { |t| gated.includes?(t.name) }.none?(&.verdict.fail?).should be_true
    # …and at least one carries the not-applicable note as INFO.
    downgraded = report.tests.select { |t| gated.includes?(t.name) && t.verdict.info? }
    downgraded.any? { |t| t.detail.includes?("n/a for non-power-of-2 alphabet") }.should be_true
    # A gated INFO never counts as a fail, so it cannot pull the rating down to Critical.
    report.rating.should_not eq(S::Rating::Critical)
  end

  it "keeps bit tests active for a power-of-2 (hex) alphabet — no gating note" do
    report = S.analyze(random_hex(60, 32))
    report.charset_size.should eq(16)
    report.tests.none? { |t| t.detail.includes?("n/a for non-power-of-2 alphabet") }.should be_true
  end

  # ── Report#rationale ─────────────────────────────────────────────────────────────

  it "renders singular vs plural duplicate-token rationale" do
    base = random_hex(60, 32)

    one = base.dup
    one << base[0]
    r1 = S.analyze(one)
    r1.duplicate_count.should eq(1)
    r1.rationale.should contain("1 duplicate token ")
    r1.rationale.includes?("duplicate tokens").should be_false

    two = base.dup
    two << base[0]
    two << base[1]
    r2 = S.analyze(two)
    r2.duplicate_count.should eq(2)
    r2.rationale.should contain("2 duplicate tokens")
  end

  it "renders sequential-pattern rationale for a counter" do
    report = S.analyze((100000..100050).map(&.to_s))
    report.sequential.should be_true
    report.rationale.should contain("sequential pattern")
  end

  it "renders 'all tests passed' rationale for a clean high-entropy corpus" do
    report = S.analyze(random_hex(300, 32))
    report.duplicate_count.should eq(0)
    report.sequential.should be_false
    report.tests.count(&.verdict.fail?).should eq(0)
    report.rationale.should contain("all tests passed")
  end

  it "renders plural 'N tests failed' rationale when several tests fail without dup/seq" do
    # A corpus whose bias switches halfway through: distinct, non-sequential, and genuinely
    # broken in more than one way (drift and periodicity).
    rng = Random.new(7_u64)
    drift = Array.new(200) do |i|
      String.build { |io| 32.times { io << "0123456789abcdef"[(i < 100 ? 0 : 8) + rng.rand(8)] } }
    end
    report = S.analyze(drift)
    report.duplicate_count.should eq(0)
    report.sequential.should be_false
    fails = report.tests.count(&.verdict.fail?)
    fails.should be > 1
    report.rationale.should contain("#{fails} tests failed")
  end

  it "renders 'no usable tokens' rationale for an empty report" do
    S.analyze([] of String).rationale.should eq("no usable tokens")
    S.analyze(["", "", ""]).rationale.should eq("no usable tokens")
  end

  # ── rate: tier / FAIL demotion and small-sample clamp ────────────────────────────

  it "demotes a Secure-tier corpus one step per FAIL (and renders singular 'test failed')" do
    # Skewed decimal: Secure-tier entropy, non-power-of-2 → the bit tests gate to INFO,
    # leaving chi-square as the lone active failure. Secure(3) − 1 fail = Moderate.
    rng = Random.new(7_u64)
    dec = Array(String).new(60) do
      String.build { |io| 30.times { io << (rng.rand < 0.25 ? '0' : "0123456789"[rng.rand(10)]) } }
    end
    report = S.analyze(dec)
    report.charset_size.should eq(10)
    report.effective_entropy.should be >= 88.0 # tier == Secure
    report.sequential.should be_false
    report.duplicate_count.should eq(0)
    report.tests.count(&.verdict.fail?).should eq(1)
    report.tests.find { |t| t.name == "Chi-square" }.not_nil!.verdict.should eq(S::Verdict::Fail)
    report.rating.should eq(S::Rating::Moderate)
    report.rationale.should contain("1 test failed")
    report.rationale.includes?("tests failed").should be_false
  end

  it "grades from the small-sample threshold up — n==20 vs n==19 boundary" do
    at_threshold = S.analyze(random_hex(20, 32)) # n == SMALL_SAMPLE (20): not small
    at_threshold.effective_entropy.should be >= 88.0
    at_threshold.tests.count(&.verdict.fail?).should eq(0)
    at_threshold.rating.should eq(S::Rating::Secure)

    below = S.analyze(random_hex(19, 32)) # n == 19: small
    below.rating.should eq(S::Rating::Inconclusive)
  end

  # ── single-distinct-byte corpus (charset_size 1) ─────────────────────────────────

  it "fails chi-square with 'no byte variation' for a single-distinct-byte corpus" do
    report = S.analyze(Array.new(50, "aaaaaaaaaaaaaaaa"))
    report.charset_size.should eq(1)
    chi = report.tests.find { |t| t.name == "Chi-square" }.not_nil!
    chi.value.should eq("1 value")
    chi.detail.should eq("no byte variation")
    chi.verdict.should eq(S::Verdict::Fail)
  end

  it "analyzes a single-distinct-byte, variable-length corpus without raising" do
    report = S.analyze((1..40).map { |n| "a" * n }) # charset 1, bps 0, distinct lengths
    report.charset_size.should eq(1)
    report.usable_count.should eq(40)
    report.bits_per_char.should eq(0.0)
  end

  # ── length histogram binning ─────────────────────────────────────────────────────

  it "clamps the length histogram to 24 bins for a wide length span" do
    rng = Random.new(9_u64)
    spanning = (1..40).map do |len|
      String.build { |io| len.times { io << "0123456789abcdef"[rng.rand(16)] } }
    end
    report = S.analyze(spanning)
    report.len_min.should eq(1)
    report.len_max.should eq(40)
    report.len_hist.size.should eq(24) # (40 - 1 + 1) clamped to 24
    report.len_hist.sum.should eq(40)  # every token bucketed exactly once
  end

  it "collapses a fixed-length corpus into a single histogram bin" do
    report = S.analyze(random_hex(50, 16))
    report.len_min.should eq(16)
    report.len_max.should eq(16)
    report.len_hist.size.should eq(1) # span 0 → bins clamped to 1
    report.len_hist[0].should eq(50)
  end

  # ── sample vs usable accounting + adversarial robustness ─────────────────────────

  it "separates sample_count from usable_count when empty tokens are present" do
    report = S.analyze(["", "abcd", "", "efgh", "ijkl"])
    report.sample_count.should eq(5)
    report.usable_count.should eq(3)
  end

  # ── NIST-style bitstream tests: each must fire on the defect it exists for ─────────

  # Nibbles drawn only from the low or high half of the hex alphabet, switching halfway
  # through the corpus. Every symbol's HIGH BIT is 0 for the first half and 1 for the second,
  # so the ones total over the whole stream is balanced (Monobit sees nothing) while the
  # random walk drifts thousands of steps off zero.
  private_hex = "0123456789abcdef"
  drifting = begin
    rng = Random.new(7_u64)
    Array.new(200) do |i|
      String.build { |io| 32.times { io << private_hex[(i < 100 ? 0 : 8) + rng.rand(8)] } }
    end
  end

  # Each nibble emitted twice: an 8-bit period, with per-position entropy, charset and
  # single-bit frequencies all untouched.
  doubled = begin
    rng = Random.new(11_u64)
    Array.new(200) do
      String.build { |io| 16.times { c = private_hex[rng.rand(16)]; io << c << c } }
    end
  end

  it "catches a mid-stream bias with Cusum that Monobit cannot see" do
    report = S.analyze(drifting)
    # The premise: the defect is invisible to the existing frequency test.
    report.tests.find { |t| t.name == "Monobit" }.not_nil!.verdict.should eq(S::Verdict::Pass)
    cusum = report.tests.find { |t| t.name == "Cusum" }.not_nil!
    cusum.verdict.should eq(S::Verdict::Fail)
    cusum.detail.should contain("max excursion")
  end

  it "passes Cusum, Approx entropy and Spectral on a clean high-entropy corpus" do
    report = S.analyze(random_hex(300, 32))
    %w[Cusum Approx\ entropy Spectral].each do |name|
      report.tests.find { |t| t.name == name }.not_nil!.verdict.should eq(S::Verdict::Pass)
    end
  end

  it "sizes the Approx entropy block to the sample so a repeat wider than 2 bits is seen" do
    # Regression for a FIXED m=2: an 8-bit repeat has perfectly uniform 2- and 3-bit block
    # statistics, and the test scored the ideal ApEn (0.693) on this corpus. m is now derived
    # from the bit count — 200×32 hex chars = 25600 bits → floor(log2 n) - 6 = 8.
    apen = S.analyze(doubled).tests.find { |t| t.name == "Approx entropy" }.not_nil!
    apen.detail.should contain("m=8")
    apen.verdict.should eq(S::Verdict::Fail)
  end

  it "flags a periodic bitstream with the spectral test" do
    S.analyze(doubled).tests.find { |t| t.name == "Spectral" }.not_nil!.verdict.should eq(S::Verdict::Fail)
  end

  it "reports insufficient rather than grading when a corpus is too small for a bit test" do
    # 5 tokens × 4 hex chars = 80 bits: under every floor these three carry.
    report = S.analyze(random_hex(5, 4))
    %w[Cusum Approx\ entropy Spectral].each do |name|
      row = report.tests.find { |t| t.name == name }.not_nil!
      row.verdict.should eq(S::Verdict::Info)
      row.detail.should eq("insufficient sample")
    end
  end

  # ── Bonferroni family ────────────────────────────────────────────────────────────

  it "splits the p-value thresholds across exactly the tests that use them" do
    # If a p-value test is added without bumping P_VALUE_TESTS, the family-wise correction is
    # silently wrong — every test in the family becomes more likely to raise a false FAIL.
    # This pins the roster against the constant the split is computed from.
    p_value_rows = ["Monobit", "Poker", "Runs", "Chi-square", "Cusum", "Approx entropy", "Spectral"]
    p_value_rows.size.should eq(S::P_VALUE_TESTS)
    names = S.analyze(random_hex(300, 32)).tests.map(&.name)
    p_value_rows.each { |n| names.should contain(n) }
    S::ALPHA_FAIL.should be_close(0.01 / S::P_VALUE_TESTS, 1e-12)
    S::ALPHA_WARN.should be_close(0.05 / S::P_VALUE_TESTS, 1e-12)
  end

  # ── window alignment + structure ─────────────────────────────────────────────────

  it "anchors the per-position window to the token END when that is where the entropy is" do
    # A variable-length structural head in front of a random tail: aligned to the START, the
    # columns mix bytes from different logical fields and the strong tail reads far weaker
    # than it is.
    rng = Random.new(3_u64)
    tokens = Array.new(200) { |i| "u#{i}-" + String.build { |io| 32.times { io << "0123456789abcdef"[rng.rand(16)] } } }
    report = S.analyze(tokens)
    report.variable_length.should be_true
    report.aligned_from_end.should be_true
    # 32 random hex chars ≈ 128 bits, which only the end-anchored window can account for.
    report.effective_entropy.should be > 120.0
  end

  it "keeps the start anchor for a fixed-length corpus (both windows are the same bytes)" do
    report = S.analyze(random_hex(60, 32))
    report.variable_length.should be_false
    report.aligned_from_end.should be_false
  end

  # ── the variable region: structural bytes must not be measured as if they were secret ──

  it "measures the byte-level tests over the varying columns only" do
    # Regression, measured: the 8-byte `sess_v1_` prefix dragged 5 extra characters into the
    # alphabet, so charset read 19 — not a power of two, which gated EVERY bit test off as
    # "n/a" — while chi-square and compression failed on a distribution skewed purely by that
    # prefix. The verdict was WEAK on 96 bits of perfectly good hex, from tests that had never
    # looked at it.
    rng = Random.new(5_u64)
    tokens = Array.new(300) { "sess_v1_" + String.build { |io| 24.times { io << "0123456789abcdef"[rng.rand(16)] } } }
    report = S.analyze(tokens)

    report.charset_size.should eq(16) # the prefix's s/e/_/v/1 are excluded
    report.charset_label.should eq("lower-hex")
    report.constant_positions.should eq(8)
    # A power-of-two alphabet, so nothing is gated: the full battery actually ran…
    report.tests.none? { |t| t.detail.includes?("n/a for non-power-of-2 alphabet") }.should be_true
    # …and it passes, because the varying region genuinely is 24 random hex characters.
    report.tests.count(&.verdict.fail?).should eq(0)
    report.effective_entropy.should be_close(96.0, 0.001)
  end

  it "falls back to every byte when no column varies at all" do
    # An all-identical corpus has no varying column; excluding the constant ones would leave
    # nothing to measure, so the unfiltered bytes are the honest answer.
    report = S.analyze(Array.new(50, "aaaaaaaaaaaaaaaa"))
    report.charset_size.should eq(1)
    report.constant_positions.should eq(16)
    report.bits_per_char.should eq(0.0)
    report.rating.should eq(S::Rating::Critical) # 50 duplicates — still the right verdict
  end

  it "does not count a constant column's bits as bit bias" do
    # A constant column's ones-count is 0 or n by definition, so each of its bits scores
    # |z| = √n: unfiltered, a corpus with a fixed prefix reported 85 of 160 positions biased
    # while its varying region was flawless.
    rng = Random.new(13_u64)
    tokens = Array.new(200) { "0000" + String.build { |io| 28.times { io << "0123456789abcdef"[rng.rand(16)] } } }
    row = S.analyze(tokens).tests.find { |t| t.name == "Bit bias" }.not_nil!
    row.verdict.should eq(S::Verdict::Pass)
    row.value.should eq("0/112") # 28 varying chars × 4 bits — the 4 fixed chars contribute none
  end

  it "counts never-varying positions and reports them as INFO, never as a failure" do
    # A constant 8-char prefix in front of a random 24-char tail, fixed length throughout.
    rng = Random.new(5_u64)
    tokens = Array.new(200) { "sess_v1_" + String.build { |io| 24.times { io << "0123456789abcdef"[rng.rand(16)] } } }
    report = S.analyze(tokens)
    report.constant_positions.should eq(8)
    row = report.tests.find { |t| t.name == "Structure" }.not_nil!
    row.value.should eq("8/32 fixed")
    row.verdict.should eq(S::Verdict::Info)               # already priced into effective_entropy — never charged twice
    report.effective_entropy.should be_close(96.0, 0.001) # 24 hex chars × 4 bits; the prefix adds 0
  end

  # ── partially fixed columns (#1198) ─────────────────────────────────────────────────

  it "rates random UUIDv4s Secure: the variant nibble is structure, not a randomness failure" do
    # The RFC 9562 variant nibble only reads 8/9/a/b. Pooled with the random columns it failed
    # chi-square and poker and dragged a 122-bit token to WEAK or CRITICAL — a headline that
    # contradicted its own effective-entropy line.
    {true, false}.each do |hyphens|
      report = S.analyze(random_uuid4(500, 21_u64, hyphens))
      report.partial_positions.should eq(1)
      report.constant_positions.should eq(hyphens ? 5 : 1) # the version nibble (+ 4 hyphens)
      report.charset_size.should eq(16)
      report.tests.count(&.verdict.fail?).should eq(0)
      report.tests.find { |t| t.name == "Bit bias" }.not_nil!.verdict.should eq(S::Verdict::Pass)
      report.rating.should eq(S::Rating::Secure)
      report.effective_entropy.should be_close(122.0, 0.05) # 30 × 4 bits + the variant's 2
      report.tests.find { |t| t.name == "Structure" }.not_nil!.detail.should contain("1 partially fixed")
    end
  end

  it "does not mistake a small sample of a large alphabet for a partially fixed column" do
    # 20 draws from base64 reveal ~17 of 64 values per column; the bar scales with the sample.
    rng = Random.new(8_u64)
    alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
    tokens = Array.new(20) { String.build { |io| 32.times { io << alphabet[rng.rand(64)] } } }
    S.analyze(tokens).partial_positions.should eq(0)
  end

  it "keeps a token whose varying columns are mostly two-valued Weak" do
    # 8 random hex chars (32 bits) + 24 columns that each flip between two values (24 bits).
    rng = Random.new(9_u64)
    tokens = Array.new(300) do
      String.build { |io| 8.times { io << "0123456789abcdef"[rng.rand(16)] }; 24.times { io << "8a"[rng.rand(2)] } }
    end
    report = S.analyze(tokens)
    report.partial_positions.should eq(24)
    report.effective_entropy.should be < 60.0
    report.rating.should eq(S::Rating::Weak)
  end

  it "credits a skewed partially fixed column its measured entropy, not log2(distinct)" do
    # Excluded from the tests, a partial column's skew would go unseen if it were still worth
    # log2(4) = 2 bits: 32 + 24 × 2 = 80 would read MODERATE for a token worth ~37.
    rng = Random.new(10_u64)
    tokens = Array.new(300) do
      String.build do |io|
        8.times { io << "0123456789abcdef"[rng.rand(16)] }
        24.times { io << (rng.rand < 0.97 ? '8' : "9ab"[rng.rand(3)]) }
      end
    end
    report = S.analyze(tokens)
    report.partial_positions.should eq(24)
    report.effective_entropy.should be < 45.0
    report.rating.should eq(S::Rating::Weak)
  end

  it "credits dependent partially fixed columns once, not once per column" do
    # 16 random hex + 12 columns that all repeat ONE value from a-d: 64 + 2 bits, not 64 + 24.
    # No test reads partial columns, so the joint entropy is what catches the dependence.
    rng = Random.new(12_u64)
    tokens = Array.new(300) do
      c = "abcd"[rng.rand(4)]
      String.build { |io| 16.times { io << "0123456789abcdef"[rng.rand(16)] }; 12.times { io << c } }
    end
    report = S.analyze(tokens)
    report.partial_positions.should eq(12)
    report.effective_entropy.should be < 70.0
    report.rating.value.should be < S::Rating::Secure.value
  end

  it "still flags a millisecond-timestamp token as sequential and Critical" do
    rng = Random.new(11_u64)
    t0 = 1_758_600_000_000_i64
    tokens = Array.new(300) { |i| (t0 + i * 37).to_s(16) + String.build { |io| 8.times { io << "0123456789abcdef"[rng.rand(16)] } } }
    report = S.analyze(tokens)
    report.sequential.should be_true
    report.rating.should eq(S::Rating::Critical)
  end

  # A time-ordered id with a large random tail (UUIDv7, ULID) is sequential by design, but its
  # 80 random bits are not guessable: the Sequential FAIL demotes it, it does not make it Critical.
  it "demotes rather than condemns a timestamp-prefixed token with a large random tail" do
    rng = Random.new(7_u64)
    t0 = 1_760_000_000_000_i64
    tokens = Array.new(200) { |i| (t0 + i * 20).to_s(16).rjust(12, '0') + String.build { |io| 20.times { io << "0123456789abcdef"[rng.rand(16)] } } }
    report = S.analyze(tokens)
    report.sequential.should be_true
    report.effective_entropy.should be >= 60.0
    report.rating.should_not eq(S::Rating::Critical)
    report.rating.should_not eq(S::Rating::Secure)
  end

  # `symbol_bit_ones` counts per COLUMN above `charset + 1` tokens and asks each token
  # directly below that, because under the threshold the expansion costs more than the direct
  # walk (and the tally would be the report's largest allocation on a corpus of few but very
  # long tokens). Both branches answer the same question, so both are pinned here against a
  # bias that can be written down: a two-symbol alphabet is bps = 1, so column p's bit IS its
  # character and its bias is |ones(p) / n - 0.5|.
  it "reports the same per-bit bias whether the sample is tallied per column or per token" do
    wide = Array.new(16) { |i| "%04b" % i } # 16 tokens ≥ charset+1 → the per-column tally
    S.analyze(wide).bit_bias.should eq([0.0, 0.0, 0.0, 0.0])

    narrow = ["0011", "0101"] # 2 tokens < charset+1 → the direct walk
    S.analyze(narrow).bit_bias.should eq([0.5, 0.0, 0.0, 0.5])
  end

  # Monobit, Runs, Long run and Cusum all read ONE walk of the symbol bitstream (`BitScan`).
  # A two-symbol alphabet makes that bitstream the token TEXT itself — bps = 1, and the
  # alphabet indices of '0' and '1' are 0 and 1 — so each row can be checked against a count
  # taken here rather than against one of the others. A fused scan that miscounted a run
  # boundary, reset the longest-run tracker on the wrong byte or dropped the sign of the
  # cusum walk would move exactly one of these four and nothing else.
  it "reads Monobit, Runs, Long run and Cusum off one and the same bitstream" do
    rng = Random.new(99_u64)
    tokens = Array.new(300) { String.build { |io| 64.times { io << (rng.rand(2) == 1 ? '1' : '0') } } }
    report = S.analyze(tokens)

    bits = tokens.join.to_slice.map { |b| b == '1'.ord.to_u8 ? 1 : 0 }
    ones = bits.count(1)
    runs = 1 + (1...bits.size).count { |i| bits[i] != bits[i - 1] }
    longest = 0
    cur = 0
    prev = -1
    bits.each do |b|
      cur = b == prev ? cur + 1 : 1
      prev = b
      longest = cur if cur > longest
    end
    walk = 0
    excursion = 0
    bits.each do |b|
      walk += b == 1 ? 1 : -1
      excursion = walk.abs if walk.abs > excursion
    end

    row = ->(name : String) { report.tests.find { |t| t.name == name }.not_nil! }
    row.call("Monobit").detail.should eq("ones #{((ones.to_f / bits.size) * 100).round(1)}%")
    row.call("Runs").value.should eq(runs.to_s)
    row.call("Long run").value.should eq(longest.to_s)
    row.call("Cusum").value.should eq("z=#{excursion}")
  end

  it "handles a large single-byte corpus and invalid-UTF-8 bytes without raising" do
    large = S.analyze(Array.new(5000, "x" * 40)) # bps 0 → no symbol-bit allocation
    large.charset_size.should eq(1)
    large.usable_count.should eq(5000)

    bad = Array(String).new(30) { |i| String.new(Bytes[0xff_u8, (i % 250 + 1).to_u8, 0x00_u8, 0x80_u8]) }
    report = S.analyze(bad)
    report.charset_label.should eq("binary")
    report.usable_count.should eq(30)
  end

  # The bit tests walk a table of per-symbol facts instead of a bitstream. Alphabets that are
  # exactly 2, 4 … 64 symbols wide, over lengths that do not line up with a 4-bit group.
  it "reads the bit tests' figures as a walk over the plain bits does" do
    rng = Random.new(5)
    {2, 4, 8, 16, 32, 64}.each do |width|
      alphabet = Array.new(width) { |i| (48 + i).chr }
      len = 7 + rng.rand(6)
      tokens = Array.new(120) { String.build { |io| len.times { io << alphabet.sample(rng) } } }
      used = tokens.join.chars.uniq!.sort!
      next unless used.size == width
      bps = Math.log2(width).to_i
      bits = tokens.join.chars.flat_map { |c| v = used.index!(c); Array.new(bps) { |k| (v >> (bps - 1 - k)) & 1 } }

      walk = high = 0
      bits.each { |b| high = {high, (walk += b == 1 ? 1 : -1).abs}.max }
      groups = Array.new(16, 0)
      bits.each_slice(4) { |g| groups[g.reduce(0) { |v, b| v * 2 + b }] += 1 if g.size == 4 }
      total = groups.sum
      poker = 16.0 / total * groups.sum { |c| c.to_f * c } - total

      rows = S.analyze(tokens).tests.to_h { |t| {t.name, t.value} }
      rows["Long run"].should eq bits.chunk_while { |x, y| x == y }.max_of(&.size).to_s
      rows["Runs"].should eq (1 + bits.each_cons_pair.count { |x, y| x != y }).to_s
      rows["Cusum"].should eq "z=#{high}"
      rows["Poker"].lchop("X=").to_f.should be_close(poker, 0.06)
    end
  end

  # A large analysis lets other fibers run between its passes, and one of them may be the
  # collector that owns the list.
  it "reports the tokens it was handed when the list grows meanwhile" do
    rng = Random.new(9)
    tokens = Array.new(400) { rng.hex(512) }
    ran = false
    spawn { ran = true; tokens << "late" }
    report = S.analyze(tokens)
    ran.should be_true
    {report.sample_count, report.usable_count}.should eq({400, 400})
  end
end
