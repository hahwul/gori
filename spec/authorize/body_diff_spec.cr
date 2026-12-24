require "../support/unit"
require "../../src/gori/authorize/body_diff"

private def diff(base : String, other : String, again : String? = nil)
  Gori::Authorize::BodyDiff.compare(base.to_slice, other.to_slice, again.try(&.to_slice))
end

private def page(token : String, name : String = "shared", link : String = "/u/5/a1") : String
  %(<html><head><meta name="csrf" content="#{token}"></head><body><h1>Orders</h1><p>Signed in as #{name}</p>) +
    %(<a href="#{link}">export every order of this account</a><p>one order shipped to the warehouse</p></body></html>)
end

describe Gori::Authorize::BodyDiff do
  it "tells what changes on every request from what differs by who asked" do
    fresh = diff(page("kY+3/a=="), page("Zz/19+w="), page("Qm8+x/0=")).not_nil!
    {fresh.moving, fresh.fixed, fresh.mostly_stable?}.should eq({1, 0, true})

    own = diff(page("kY+3/a==", "alice"), page("Zz/19+w=", "bobby"), page("Qm8+x/0=", "alice")).not_nil!
    {own.moving, own.fixed}.should eq({1, 1})
  end

  # The value moves, and still holds something that does not: whose it is.
  it "does not let a moving value hide the part of it that stands still" do
    diff(page("t", link: "/u/5/a1"), page("t", link: "/u/5/c3"), page("t", link: "/u/5/b2")).not_nil!.fixed.should eq(0)
    diff(page("t", link: "/u/5/a1"), page("t", link: "/u/9/c3"), page("t", link: "/u/5/b2")).not_nil!.fixed.should eq(1)
  end

  it "does not take a missing or a much longer value for one more fresh one" do
    diff(page("8f3a11c04e27bb90aa12"), page("null"), page("c04e27bb90aa128f3a11")).not_nil!.fixed.should eq(1)
    diff(page("8f3a11"), page("c04e27bb90aa128f3a11"), page("c04e27")).not_nil!.fixed.should eq(1)
  end

  it "takes a number that keeps growing for a fresh one" do
    diff("took 0.9871 s", "took 1.0024 s", "took 1.2 s").not_nil!.fixed.should eq(0)
  end

  it "answers nothing for bodies of two shapes" do
    diff("a b c", "a b").should be_nil
    diff("a, b", "a; b").should be_nil
    diff("a b", "a c", "a b d").should be_nil
    diff("", "a").should be_nil
  end

  it "is not mostly stable when little but the fresh value came back" do
    diff(%({"token":"8f3a11c04e27bb90"}), %({"token":"c04e27bb908f3a11"})).not_nil!.mostly_stable?.should be_false
  end

  it "leaves a body past the cap alone" do
    big = "a " * (Gori::Authorize::BodyDiff::MAX_BODY // 2 + 1)
    diff(big, big).should be_nil
  end
end
