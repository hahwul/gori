require "../support/unit"
require "uri"
require "../../src/gori/error"
require "../../src/gori/miner/types"

private alias Likely = Gori::Miner::LikelyValues

describe Gori::Miner::LikelyValues do
  it "goes by all the words of a name, or by its last one" do
    {
      "format" => "json", "exportFormat" => "json", "output_type" => nil, "content_type" => "json",
      "role" => "admin", "user_type" => "admin", "X-User-Role" => "admin", "user_id" => nil,
      "user_level" => "admin", "log_level" => "debug",
      "lang" => "fr", "APIVersion" => "2", "page_size" => nil, "csrf" => "false", "csrf_token" => nil,
      "redirect_url" => "/gq", "x-forwarded-for" => "127.0.0.1", "x-forwarded-host" => nil,
      "field1" => nil, "_method" => nil, "__proto__" => nil, "action" => nil, "1" => nil, "" => nil,
    }.each { |name, value| {name, Likely.of(name)}.should eq({name, value}) }
  end

  it "suggests nothing for a name that takes its last word back" do
    %w[no_cache skip_validation skipValidation bypass-check disable_ssl as_user deleteUser impersonate].each { |name| Likely.of(name).should be_nil }
  end

  it "leaves a name alone that is not valid text" do
    Likely.of("fi\xe9ld_format").should be_nil
  end

  # `Engine#value_bytes` makes room for a canary, and no more.
  it "has no value longer than a canary once it is encoded, and no word twice" do
    Likely::WORDS.keys.max_of { |value| URI.encode_www_form(value).bytesize }.should be <= Gori::Miner::Canary::LEN
    words = Likely::WORDS.values.flatten
    words.uniq.size.should eq(words.size)
  end

  it "gives a made-up name the values in turn, or the one it stands in for" do
    likely = Likely.new(%w[role format other])
    likely.for("role", 7).should eq("admin")
    (0..likely.pool.size).map { |i| likely.for("kqzx#{i}", i) }.should eq(likely.pool + [likely.pool[0]])
    likely.for("other", 2).should eq(likely.pool[2])
    # Only what is tested: a made-up name may spell a word.
    likely.for("lang", 0).should eq(likely.pool[0])
    likely.lend("kqzx", "role")
    likely.for("kqzx", 7).should eq("admin")
  end

  it "asks for another format and language than the page comes in" do
    names = %w[format lang]
    asked = ->(page : String?) { Likely.new(names, page.try(&.to_slice)).try { |likely| names.map { |name| likely.of(name) } } }
    asked.call(nil).should eq(["json", "fr"])
    asked.call("<html lang=\"en-GB\"><body>").should eq(["json", "fr"])
    asked.call("<!doctype html>\n<html class=no-js lang=ko>").should eq(["json", "en"])
    asked.call(%( {"items":[]})).should eq(["xml", "fr"])
    asked.call("").should eq(["json", "fr"])
    Likely.new(names, "<html lang=\"\xff".to_slice).of("lang").should eq("fr")
  end
end
