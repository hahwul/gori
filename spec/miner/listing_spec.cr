require "../support/unit"
require "../../src/gori/miner/listing"

private alias L = Gori::Miner::Listing

private def pairs(*names : String) : Array({String, String})
  names.to_a.map { |name| {name, "gq00000000"} }
end

private def listing?(body : String, *names : String) : L?
  L.of([{body.to_slice, names.to_a}])
end

private def listing(body : String, *names : String) : L
  listing?(body, *names).should_not be_nil
  L.of([{body.to_slice, names.to_a}]) || raise "no listing"
end

describe Gori::Miner::Listing do
  it "needs every name on the page" do
    listing?("unknown: zz1, zz2", "zz1", "zz2").should_not be_nil
    listing?("unknown: zz1 and 1 more", "zz1", "zz2").should be_nil
    L.counts("unknown: zz1 and 1 more".to_slice, %w[zz1 zz2]).should eq([1, 0])
  end

  it "tells which names the page left out, whatever it did to their case" do
    page = listing("unknown: zz1, zz2", "zz1", "zz2")
    page.unlisted("unknown: X-Role, id".to_slice, pairs("x-role", "id", "debug")).should eq(["debug"])
  end

  it "does not take a part of a longer word for the name" do
    page = listing("unknown: zz1", "zz1")
    page.unlisted("unknown: user_id, invalid".to_slice, pairs("user_id", "id")).should eq(["id"])
  end

  it "counts a name the page also says by itself, and learns when it does not" do
    page = listing("the title. unknown: zz1", "zz1")
    page.usual("title").should eq(1)
    page.unlisted("the title. unknown: title".to_slice, pairs("title")).should be_empty
    page.unlisted("the title. unknown: ".to_slice, pairs("title")).should eq(["title"])
    page.unlisted("another page. unknown: other".to_slice, pairs("other"))
    page.usual("title").should eq(0)
    page.unlisted("another page. unknown: title".to_slice, pairs("title")).should be_empty
  end

  it "cannot tell a name of several words missing" do
    page = listing("unknown: zz1", "zz1")
    page.unlisted("unknown: ".to_slice, pairs("user.id", "a[b]")).should be_empty
  end

  it "wants names it may write alike as often as there are of them" do
    page = listing("unknown: zz1", "zz1")
    page.unlisted("unknown: userid".to_slice, pairs("userid", "userId", "id")).should eq(["userid", "userId", "id"])
    page.unlisted("unknown: userid, userId, id".to_slice, pairs("userid", "userId", "id")).should be_empty
  end

  it "wants a name as often as the page prints the ones it does not know" do
    page = listing("q: zz1 unknown. user: zz1 unknown.", "zz1")
    page.times.should eq(2)
    page.unlisted("q: role unknown.".to_slice, pairs("role")).should eq(["role"])
  end

  it "says nothing of a name it was told to ignore" do
    page = listing("unknown: zz1", "zz1")
    page.ignore("page_size")
    page.unlisted("unknown: page size, ".to_slice, pairs("page_size", "role")).should eq(["role"])
  end
end
