require "../support/unit"
require "uri"
require "../../src/gori/error"
require "../../src/gori/miner/types"

private alias Likely = Gori::Miner::LikelyValues

private def links(values : Hash(String, String)) : Likely::Given
  values.transform_values { |value| {value => 1} }
end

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

  it "takes the value that the page's own links have for a name of what it shows" do
    given = links({"tab" => "reviews", "sort" => "price", "add-to-cart" => "12", "section" => "s" * 40})
    likely = Likely.new(%w[tab sort add-to-cart section panel], nil, given)
    {likely.of("tab"), likely.of("sort"), likely.of("add-to-cart"), likely.of("section"), likely.of("panel")}
      .should eq({"reviews", "price", nil, nil, nil})
    # What a link to the page as it is has, and what no link has.
    given = links({"page" => "1", "order" => "asc", "mode" => "list", "format" => "pdf"})
    given.keys.map { |name| Likely.new([name], nil, given).of(name) }.should eq(["2", "desc", "debug", "pdf"])
  end

  # A page links to itself as it is too, and what that sends does nothing.
  it "takes no value that is what the page shows already" do
    page = "<html lang=en><body>"
    pick = ->(name : String, values : Hash(String, Int32), body : String) { Likely.new([name], body.to_slice, {name => values}).of(name) }
    # The usual one stands when the page has it.
    {"lang" => %w[fr en], "theme" => %w[dark light], "view" => %w[full list], "format" => %w[json html], "currency" => %w[EUR USD]}.each do |name, values|
      pick.call(name, values.to_h { |value| {value, 1} }, page).should eq(values[0])
    end
    pick.call("lang", {"de" => 1, "en" => 1}, page).should eq("de")
    pick.call("lang", {"en" => 1}, page).should eq("fr")
    pick.call("lang", {"fr" => 1, "de" => 1}, "<html lang=de>").should eq("fr")
    pick.call("lang", {"de" => 1}, "<html lang=de>").should eq("en")
    pick.call("format", {"pdf" => 1, "html" => 1}, page).should eq("pdf")
    pick.call("format", {"csv" => 1, "json" => 1}, %({"items":[]})).should eq("csv")
    # Every link to another page of the list carries on the view it is in.
    pick.call("view", {"grid" => 1, "list" => 5}, page).should eq("grid")
    pick.call("status", {"open" => 2}, page).should eq("all")
    pick.call("status", {"shipped" => 1}, page).should eq("shipped")
    pick.call("tab", {"info" => 1, "reviews" => 1}, page).should eq("reviews")
  end

  it "knows which names it has a value for" do
    given = links({"tab" => "info", "section" => "s" * 40, "kind" => "x"})
    %w[tab section kind format panel].select { |name| Likely.any?(name, given) }.should eq(%w[tab format])
  end

  it "sorts a list by a field that it is not in the order of" do
    sorted_by = ->(page : String) { Likely.new(["sort"], page.to_slice).of("sort") }
    sorted_by.call(%({"items":[{"id":1,"name":"Lamp","price":3},{"id":2,"name":"Desk","price":4}]})).should eq("name")
    sorted_by.call(%([{"id":1,"name":"Desk","price":4},{"id":2,"name":"Lamp","price":3}])).should eq("price")
    sorted_by.call(%({"data":{"rows":[{"id":2,"name":"b"},{"id":1,"name":"a"}]}})).should eq("id")
    # The key goes out as a value, wherever the operator mines: it is a name, or it is not used.
    ["a\\r\\nX-Role: y", "$API_KEY", "$ENV.API_KEY", "a b", "n" * 17].each do |key|
      sorted_by.call(%([{"#{key}":"b","id":1},{"#{key}":"a","id":2}])).should eq("id")
    end
    [%({"items":[]}), %({"id":1}), %([1,2]), %([{"id":1},{"id":2}]), %({"items":[), %([{"id":99999999999999999999999}]), "{\xff"].each do |page|
      sorted_by.call(page).should eq("id")
    end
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
