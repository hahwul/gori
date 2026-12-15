require "./spec_helper"

describe Gori::ScopeUrl do
  it "resolves a path the way origins do: dot segments, encoded dots, empty segments, ;params, backslashes" do
    {
      "https://shop.test/app/../admin"         => "https://shop.test/admin",
      "https://shop.test/%2e%2e/admin"         => "https://shop.test/admin",
      "https://shop.test/x/%2E%2E/admin"       => "https://shop.test/admin",
      "https://shop.test//admin"               => "https://shop.test/admin",
      "https://shop.test/x/..;/admin"          => "https://shop.test/admin",
      "https://shop.test/admin;jsessionid=1/x" => "https://shop.test/admin/x",
      "https://shop.test/a\\..\\admin"         => "https://shop.test/admin",
      "https://shop.test/./a/./b/"             => "https://shop.test/a/b/",
      "https://shop.test/a/b/.."               => "https://shop.test/a/",
      "https://shop.test/%41dmin"              => "https://shop.test/Admin",
      "https://shop.test"                      => "https://shop.test/",
    }.each { |raw, want| Gori::ScopeUrl.normal(raw).should eq(want) }
  end

  it "folds the authority: scheme and host case, trailing dot, userinfo, default port, IDN" do
    Gori::ScopeUrl.normal("HTTPS://User:pw@Shop.Test.:443/admin?q=1#f").should eq("https://shop.test/admin?q=1")
    Gori::ScopeUrl.normal("http://shop.test:80/x").should eq("http://shop.test/x")
    Gori::ScopeUrl.normal("https://shop.test:8443/x").should be_nil
    Gori::ScopeUrl.normal("https://shöp.test/x").should eq("https://xn--shp-tna.test/x")
    Gori::ScopeUrl.normal("http://[::1]:8080/x").should be_nil
  end

  it "keeps a %2f and the query as they are, and answers nil when nothing changes" do
    Gori::ScopeUrl.normal("https://shop.test/a%2Fb?x=../y").should be_nil
    Gori::ScopeUrl.normal("https://shop.test/admin").should be_nil
    Gori::ScopeUrl.normal("/no/authority").should be_nil
  end
end

describe "Gori::ScopeUrl.judged" do
  it "names the literal resolution beside the folded one" do
    j = Gori::ScopeUrl.judged("https://shop.test/m;v=1/./x/../%7Euser").not_nil!
    j.folded.should eq("https://shop.test/m/~user")
    j.literal.should eq("https://shop.test/m;v=1/%7Euser")
    j.folded_kept.should be_nil
    j.decoded.should eq("https://shop.test/m/~user")
    j.decoded_exposes_dots.should be_false
  end

  it "decodes every escape, twice, for the decoded spelling and says when that exposes dot segments" do
    j = Gori::ScopeUrl.judged("https://shop.test/x/..%2Fadmin").not_nil!
    j.folded.should eq("https://shop.test/x/..%2Fadmin")
    j.decoded.should eq("https://shop.test/admin")
    j.decoded_exposes_dots.should be_true
    Gori::ScopeUrl.judged("https://shop.test/x/%252e%252e/admin").not_nil!.decoded.should eq("https://shop.test/admin")
    Gori::ScopeUrl.judged("https://shop.test/x/..%5Cadmin").not_nil!.decoded.should eq("https://shop.test/admin")
    plain = Gori::ScopeUrl.judged("https://shop.test/api/a%2Fb").not_nil!
    plain.decoded.should eq("https://shop.test/api/a/b")
    plain.decoded_exposes_dots.should be_false
    Gori::ScopeUrl.judged("https://shop.test/api").not_nil!.decoded.should be_nil
  end

  it "reads a # before the query as a path character in its kept spellings" do
    j = Gori::ScopeUrl.judged("https://shop.test/api/x#/../../admin").not_nil!
    j.folded.should eq("https://shop.test/api/x")
    j.folded_kept.should eq("https://shop.test/admin")
    j.all.should contain("https://shop.test/admin")
    Gori::ScopeUrl.judged("https://shop.test/api/x?q#/../admin").not_nil!.folded_kept.should be_nil
  end

  it "folds an IPv4 address in any spelling to its dotted quad" do
    Gori::ScopeUrl.normal("http://[::ffff:127.0.0.1]:8080/x").should eq("http://127.0.0.1:8080/x")
    Gori::ScopeUrl.normal("http://2130706433/x").should eq("http://127.0.0.1/x")
    Gori::ScopeUrl.host("[::1]").should eq("[::1]")
    Gori::ScopeUrl.host("[0:0:0:0:0:0:0:1]").should eq("[::1]")
  end
end
