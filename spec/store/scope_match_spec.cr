require "../support/store"

# `gori_ci_contains` answers an all-ASCII haystack without copying or folding it, so that answer
# has to be the one `String#downcase` + `includes?` gives.
describe Gori::ScopeMatch do
  it "finds what a Unicode downcase of both sides would" do
    hays = ["", "a", "GET /Admin HTTP", "GET /관리자?q=Über", "\u{212A}elvin", "kelvin", "100%_off", "caf\u{e9}\xff ADMIN"]
    needles = ["", "admin", "ADMIN", "관리자", "über", "ÜBER", "\u{212A}elvin", "kelvin", "%", "_o", "\u{fffd}", "é", "nosuch"]
    with_store do |store|
      hays.each do |hay|
        needles.each do |needle|
          got = store.@db.scalar("SELECT gori_ci_contains(?, ?)", hay, needle).as(Int64) == 1
          got.should eq(hay.scrub.downcase.includes?(needle.downcase)), "#{needle.inspect} in #{hay.inspect}"
        end
      end
      store.@db.scalar("SELECT gori_ci_contains(NULL, 'a')").should eq(0)
      store.@db.scalar("SELECT gori_ci_contains('a' || char(0) || 'Bc', 'bc')").should eq(1)
    end
  end
end
