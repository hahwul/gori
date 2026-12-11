require "../spec_helper"

private alias C = Gori::Discover::Calibrate

private def fetched(status : Int32?, len : Int32, sh : UInt64 = 0_u64,
                    loc : String? = nil, ct : String? = "text/html", err : String? = nil) : C::Fetched
  C::Fetched.new(status, len.to_i64, ct, sh, loc, err)
end

describe Gori::Discover::Calibrate do
  it "classifies a clean 404 directory as Normal and flags a divergent status as a hit" do
    base = C.build("http://h/", [fetched(404, 20), fetched(404, 22)], 3)
    base.kind.should eq(C::BaselineKind::Normal)
    hit, conf = C.hit?(base, fetched(200, 500))
    hit.should be_true
    conf.should be > 0.4
  end

  it "classifies 200-everything as WildcardOk and rejects a same-length same-fingerprint probe" do
    fp = Gori::Discover::Fingerprint.simhash("the soft 404 body that comes back for everything".to_slice)
    base = C.build("http://h/", [fetched(200, 100, fp), fetched(200, 101, fp)], 3)
    base.kind.should eq(C::BaselineKind::WildcardOk)
    C.hit?(base, fetched(200, 100, fp))[0].should be_false
  end

  it "classifies 302-to-one-place as WildcardRedirect and only keeps a probe that diverges" do
    base = C.build("http://h/", [fetched(302, 0, loc: "/login"), fetched(302, 0, loc: "/login")], 3)
    base.kind.should eq(C::BaselineKind::WildcardRedirect)
    C.hit?(base, fetched(302, 0, loc: "/login"))[0].should be_false
    C.hit?(base, fetched(200, 300))[0].should be_true
  end

  # The soft-404 FN this exists to close: on a 200-everything origin, a real page that shares
  # the error page's template differs in CONTENT but lands inside the proportional length band
  # (`delta = max(16, max // 20)` — 5% of the page). The old `fp_novel && length_div`
  # conjunction dropped it no matter how different the content was.
  describe "WildcardOk that does not echo the path" do
    soft = Gori::Discover::Fingerprint.simhash("the soft 404 body that comes back for everything".to_slice)
    real = Gori::Discover::Fingerprint.simhash("a completely different real page about accounts".to_slice)
    base = C.build("http://h/", [fetched(200, 1000, soft), fetched(200, 1000, soft)], 3)

    it "reports a content-divergent page that sits INSIDE the length band" do
      base.kind.should eq(C::BaselineKind::WildcardOk)
      base.echoes.should be_false
      hit, conf = C.hit?(base, fetched(200, 1010, real)) # 10 bytes, band is +/-50
      hit.should be_true
      # Content alone, at the weight `status_div` carries — status says nothing on a
      # 200-everything origin. Above the default 0.5 floor with margin, deliberately: the old
      # 0.85 penalty was reverse-engineered to land a two-signal hit at exactly 0.51.
      conf.should be_close(0.55, 0.001)
    end

    it "scores content plus length higher than content alone" do
      C.hit?(base, fetched(200, 5000, real))[1].should be_close(0.80, 0.001)
    end

    it "still rejects a probe whose content is inside the baseline cluster" do
      C.hit?(base, fetched(200, 5000, soft))[0].should be_false
    end
  end

  # An origin that QUOTES the requested path back gives every wordlist entry a distinct page.
  # The engine cuts the echo out of every body it judges against such a baseline
  # (`Engine#excised`), so what reaches `hit?` is judged exactly as on a non-echoing one.
  describe "WildcardOk that echoes the path" do
    soft = Gori::Discover::Fingerprint.simhash("nothing found at that path on this server".to_slice)
    real = Gori::Discover::Fingerprint.simhash("a completely different real page about accounts".to_slice)
    base = C.build("http://h/", [fetched(200, 1000, soft), fetched(200, 1000, soft)], 3, echoes: true)

    it "reports a content-only divergence at the non-echo weight" do
      base.kind.should eq(C::BaselineKind::WildcardOk)
      hit, conf = C.hit?(base, fetched(200, 1010, real))
      hit.should be_true
      conf.should be_close(0.55, 0.001)
    end

    it "does not report the miss page itself" do
      C.hit?(base, fetched(200, 1000, soft))[0].should be_false
    end

    it "names the echo in the label, since two wildcard-200 dirs behave nothing alike" do
      base.label.should eq("wildcard-200 (echoes path)")
      C.build("http://h/", [fetched(200, 1000, soft), fetched(200, 1000, soft)], 3)
        .label.should eq("wildcard-200")
    end
  end

  # The same storm as the `echoes` case above, arriving by the other door: `calibrate_probes`
  # is 3, and two of them flaking (a timeout, a reset) used to leave ONE response deciding the
  # kind — `cohesive?` and `uniform_redirect` are both unanimous with a single sample, so a
  # lone 200 was promoted to WildcardOk and every wordlist entry against a dynamic miss page
  # came back a finding at 0.55, over the default 0.5 floor. An errored probe shrinks the
  # sample; it must not shorten the calibration.
  describe "a directory where only ONE calibration probe came back" do
    soft = Gori::Discover::Fingerprint.simhash("the soft 404 body that comes back for everything".to_slice)
    real = Gori::Discover::Fingerprint.simhash("a completely different real page about accounts".to_slice)

    it "is Uncalibratable rather than WildcardOk, and reports nothing on a 200-everything dir" do
      base = C.build("http://h/",
        [fetched(200, 1000, soft), fetched(nil, 0, err: "timeout"), fetched(nil, 0, err: "reset")], 3)
      base.kind.should eq(C::BaselineKind::Uncalibratable)
      # Content divergence is all a 200-everything origin can offer, and on one sample it is
      # not evidence — `Uncalibratable` trusts status only, so this whole sweep stays quiet.
      C.hit?(base, fetched(200, 1010, real))[0].should be_false
    end

    it "is Uncalibratable rather than WildcardRedirect, and claims no funnel target" do
      base = C.build("http://h/",
        [fetched(302, 0, loc: "/login"), fetched(nil, 0, err: "timeout"), fetched(nil, 0, err: "reset")], 3)
      base.kind.should eq(C::BaselineKind::Uncalibratable)
      base.redirect_target.should be_nil # one probe is unanimous with itself; that is not a funnel
    end

    it "still calibrates normally once two probes survive (the control)" do
      base = C.build("http://h/",
        [fetched(200, 1000, soft), fetched(200, 1000, soft), fetched(nil, 0, err: "reset")], 3)
      base.kind.should eq(C::BaselineKind::WildcardOk)
      C.hit?(base, fetched(200, 1010, real))[0].should be_true
    end
  end

  it "is uncalibratable when every bogus probe errored, and never fabricates a hit from no signal" do
    base = C.build("http://h/", [fetched(nil, 0, err: "connect failed")], 3)
    base.kind.should eq(C::BaselineKind::Uncalibratable)
    base.statuses.empty?.should be_true
    # With no baseline signal, a real response must NOT be reported as a hit (Bug C).
    C.hit?(base, fetched(200, 500))[0].should be_false
  end

  describe "a 2xx directory whose misses disagree on content" do
    a = Gori::Discover::Fingerprint.simhash("sorry nothing here related article one two three".to_slice)
    b = Gori::Discover::Fingerprint.simhash("completely other words appear in this miss page now".to_slice)

    it "is Uncalibratable when the lengths spread past the band too" do
      C.build("http://h/", [fetched(200, 300, a), fetched(200, 650, b)], 3).kind.should eq(C::BaselineKind::Uncalibratable)
    end

    it "stays Normal when the lengths agree, so length still separates a real page" do
      C.build("http://h/", [fetched(200, 300, a), fetched(200, 301, b)], 3).kind.should eq(C::BaselineKind::Normal)
    end
  end

  describe ".shape" do
    it "is nil for a plain name and keys every other shape by its bogus head and tail" do
      C.shape("admin").should be_nil
      C.shape(".env").should eq({".", ""})
      C.shape("admin.php").should eq({"", ".php"})
      C.shape(".env.php").should eq({".", ".php"})
      C.shape("api/v1").should eq({"api/", ""})
      C.shape(".git/config").should eq({".git/", ""})
      C.shape("swagger/v1/swagger.json?x=1").should eq({"swagger/v1/", ".json"})
    end
  end
end

# The verdict and confidence `hit?` computed before its fingerprint became lazy: every term
# evaluated, the content term from `p.simhash`. An independent oracle on purpose — the eager
# `hit?(b, p)` now delegates to the lazy one, so comparing the two would compare the gate
# with itself.
private def eager_hit?(b : C::DirBaseline, p : C::Fetched) : {Bool, Float64}
  return {false, 0.0} unless p.error.nil?
  status_div = (s = p.status) && !b.statuses.empty? ? !b.statuses.includes?(s) : false
  length_div = p.length < b.length_lo || p.length > b.length_hi
  fp_novel = b.fingerprints.all? { |f| Gori::Discover::Fingerprint.hamming(p.simhash, f) > b.distance }
  loc = p.redirect_to.try { |l| l.strip.partition('?')[0].partition('#')[0].presence }
  redir_div = (rt = b.redirect_target) ? loc != rt : false
  conf = 0.0
  conf += 0.50 if status_div
  conf += 0.25 if length_div
  conf += (b.kind.wildcard_ok? ? 0.55 : 0.35) if fp_novel
  conf += 0.30 if redir_div
  {eager_verdict(b.kind, status_div, length_div, fp_novel, redir_div || p.redirect_to.nil?),
   (conf * eager_penalty(b.kind)).clamp(0.0, 1.0)}
end

private def eager_verdict(kind : C::BaselineKind, status_div : Bool, length_div : Bool,
                          fp_novel : Bool, escaped : Bool) : Bool
  case kind
  in C::BaselineKind::WildcardRedirect then escaped
  in C::BaselineKind::WildcardOk       then fp_novel
  in C::BaselineKind::Uncalibratable   then status_div
  in C::BaselineKind::Normal           then status_div || (length_div && fp_novel)
  end
end

private def eager_penalty(kind : C::BaselineKind) : Float64
  case kind
  in C::BaselineKind::WildcardRedirect                    then 0.8
  in C::BaselineKind::Uncalibratable                      then 0.6
  in C::BaselineKind::Normal, C::BaselineKind::WildcardOk then 1.0
  end
end

# `hit?` with a lazy fingerprint must reach the eager verdict everywhere, and the eager
# confidence wherever that verdict is a hit — while leaving the fingerprint unread on a miss
# that status and length already decide.
describe "Gori::Discover::Calibrate.hit? with a lazy fingerprint" do
  soft = 0x0F0F_0F0F_0F0F_0F0F_u64
  near = soft ^ 0b11_u64 # inside the default distance of 3
  far = ~soft
  baselines = {
    C::DirBaseline.new("http://h/", Set{404}, 90_i64, 110_i64, [soft, soft], nil, C::BaselineKind::Normal, 3),
    C::DirBaseline.new("http://h/", Set{200}, 90_i64, 110_i64, [soft, soft], nil, C::BaselineKind::WildcardOk, 3),
    C::DirBaseline.new("http://h/", Set{302}, 0_i64, 16_i64, [soft, soft], "/login", C::BaselineKind::WildcardRedirect, 3),
    C::DirBaseline.new("http://h/", Set{200, 404}, 90_i64, 110_i64, [soft], nil, C::BaselineKind::Uncalibratable, 3),
    C::DirBaseline.new("http://h/", Set(Int32).new, 0_i64, 0_i64, [] of UInt64, nil, C::BaselineKind::Uncalibratable, 3),
  }

  baselines.each do |b|
    it "matches the eager verdict on a #{b.kind.label} baseline (statuses #{b.statuses.to_a})" do
      [200, 302, 404, 500, nil].each do |status|
        [0, 100, 500].each do |len|
          [soft, near, far].each do |fp|
            [nil, "/login", "/elsewhere?x=1"].each do |loc|
              [nil, "connect failed"].each do |err|
                probe = fetched(status, len, fp, loc: loc, err: err)
                eager = eager_hit?(b, probe)
                asked = false
                lazy = C.hit?(b, fetched(status, len, 0_u64, loc: loc, err: err)) { asked = true; fp }
                case_name = "status=#{status} len=#{len} fp=#{fp} loc=#{loc} err=#{err}"
                {case_name, lazy[0]}.should eq({case_name, eager[0]})
                {case_name, lazy[1]}.should eq({case_name, eager[1]}) if eager[0]
                {case_name, asked}.should eq({case_name, true}) if eager[0]
              end
            end
          end
        end
      end
    end
  end

  it "leaves the fingerprint unread on a Normal miss that status and length decide" do
    asked = false
    hit, _ = C.hit?(baselines[0], fetched(404, 100)) { asked = true; far }
    hit.should be_false
    asked.should be_false
  end
end
