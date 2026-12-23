require "../support/unit"
require "../../src/gori/dom/stack"

private alias Stack = Gori::Dom::Stack

private def one(line : String) : {String, String, Int32, Int32}
  f = Stack.frames(line).first
  {f.function, f.url, f.line, f.column}
end

describe Gori::Dom::Stack do
  it "reads a frame as each browser and the store spell it" do
    one("    at render (https://a.test/app.js:4:58)").should eq({"render", "https://a.test/app.js", 4, 58})
    one("    at https://a.test/app.js:4:58").should eq({"", "https://a.test/app.js", 4, 58})
    one("    at new A.b [as c] (http://a.test:8080/x (1).js:1:2)").should eq({"new A.b [as c]", "http://a.test:8080/x (1).js", 1, 2})
    one("render@https://a.test/app.js:4:58").should eq({"render", "https://a.test/app.js", 4, 58})
    one("render\thttps://a.test/app.js:4:58").should eq({"render", "https://a.test/app.js", 4, 58})
    Stack.frames("Error: x\n    at Array.map (<anonymous>)\n    at native\n    at http:1:1").should be_empty
  end

  # A page writes these lines, up to 400 of 4096 characters in one report.
  it "reads a line of repeated URL openings in time that follows its length" do
    slow = "at " + " (http:" * 100_000
    started = Time.instant
    Stack.frames(slow).should be_empty
    Stack.frames("#{slow}:1:1").size.should eq(1)
    (Time.instant - started).should be < 1.second
  end
end
