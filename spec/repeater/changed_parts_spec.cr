require "../spec_helper"

private def changed(before : String, after : String) : Array(String)
  Gori::Repeater::ChangedParts.of(before, after)
end

private BASE = "GET /me?a=1 HTTP/1.1\nHost: h.test\nCookie: s=alice\n\n"

describe Gori::Repeater::ChangedParts do
  it "names the part of the request that differs" do
    changed(BASE, BASE).should be_empty
    changed(BASE, BASE.sub("s=alice", "s=bob")).should eq(["Cookie"])
    changed(BASE, BASE.sub("GET /me?a=1", "PUT /me?a=2")).should eq(["method", "path"])
    changed(BASE, BASE.sub("1.1", "1.0")).should eq(["version"])
    changed(BASE, BASE.sub("Host", "X-Role: admin\nHost")).should eq(["X-Role"])
    changed(BASE.sub("Host", "X-Role: admin\nHost"), BASE).should eq(["X-Role"])
  end

  it "says a new body once, not also as the length it carries" do
    a = "POST / HTTP/1.1\r\nContent-Length: 1\r\n\r\na"
    changed(a, "POST / HTTP/1.1\r\nContent-Length: 2\r\n\r\nab").should eq(["body"])
    # A length that moved by itself is the change.
    changed(a, a.sub("Length: 1", "Length: 9")).should eq(["Content-Length"])
  end

  it "calls a change in the spelling of the headers just that" do
    changed(BASE, BASE.sub("Cookie: s=alice", "cookie:  s=alice")).should eq(["header lines"])
    changed("GET / HTTP/1.1\nA: 1\nB: 2\n\n", "GET / HTTP/1.1\nB: 2\nA: 1\n\n").should eq(["header lines"])
  end

  it "sees a repeated header, and a field list's pseudo-headers" do
    changed("GET / HTTP/1.1\nA: 1\n\n", "GET / HTTP/1.1\nA: 1\nA: 2\n\n").should eq(["A"])
    changed(":method: GET\n:path: /a\nx: 1", ":method: GET\n:path: /b\nx: 1").should eq([":path"])
  end

  it "reads bytes that are not UTF-8, and a request with no blank line" do
    bad = String.new(Bytes[0x47, 0x20, 0x2f, 0xff, 0x0a, 0x41, 0x3a, 0xfe, 0x0a, 0x0a, 0xc0])
    changed(bad, bad + "x").should eq(["body"])
    changed("GET /a", "GET /b\r\n").should eq(["path"])
    changed("", "GET / HTTP/1.1").should eq(["method", "path", "version"])
  end
end
