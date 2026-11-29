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
