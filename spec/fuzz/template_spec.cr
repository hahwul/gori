require "../spec_helper"

private alias T = Gori::Fuzz::Template

describe "Gori::Fuzz::Template.auto_mark with named parameters" do
  it "marks only the named query, cookie and form values" do
    req = "POST /u?id=1&page=2 HTTP/1.1\r\nHost: h\r\nCookie: sid=abc; theme=dark\r\n" \
          "Content-Type: application/x-www-form-urlencoded\r\n\r\nname=bob&role=user"
    T.auto_mark(req, Set{"id", "theme", "role"}).should eq(
      "POST /u?id=§1§&page=2 HTTP/1.1\r\nHost: h\r\nCookie: sid=abc; theme=§dark§\r\n" \
      "Content-Type: application/x-www-form-urlencoded\r\n\r\nname=bob&role=§user§")
  end

  it "marks only the named JSON keys, strings, numbers and booleans alike" do
    req = "POST / HTTP/1.1\r\nHost: h\r\nContent-Type: application/json\r\n\r\n" +
          %({"id":"7","n":3,"admin":false,"keep":"x","k2":4})
    T.auto_mark(req, Set{"id", "n", "admin"}).should end_with(%({"id":"§7§","n":§3§,"admin":§false§,"keep":"x","k2":4}))
  end

  it "marks every value with no names, as before" do
    T.auto_mark("GET /?a=1&b=2 HTTP/1.1\r\nHost: h\r\n\r\n").should start_with("GET /?a=§1§&b=§2§ ")
  end
end

describe "Gori::Fuzz::Template.framing_hits" do
  it "says when a literal lands on the HTTP version or the Host header" do
    req = "GET /api/v1/users?id=1 HTTP/1.1\r\nHost: 127.0.0.1:19501\r\n\r\n"
    T.framing_hits(req, "1").should eq(["the HTTP version", "the Host header"])
    T.framing_hits(req, "users").should be_empty
  end

  # Every one-line document has an `=` in it. Read as a form, an XXE template sent its payload
  # percent-encoded and `--auto` marked half the document as one value.
  it "reads a body as a form by its declared type, and by its shape only without one" do
    xml = %(<?xml version="1.0"?><!DOCTYPE r [<!ENTITY x SYSTEM "§file:///etc/passwd§">]><r>&x;</r>)
    encodes = ->(type : String?, body : String) do
      !T.parse("POST / HTTP/1.1\r\nHost: h\r\n#{type ? "Content-Type: #{type}\r\n" : ""}\r\n#{body}").urlencoded_positions.empty?
    end
    encodes.call("application/xml", xml).should be_false
    encodes.call(nil, xml).should be_false
    encodes.call("text/plain", xml).should be_false
    encodes.call("application/octet-stream", "a=§1§").should be_false
    encodes.call(nil, "[1,\"a=§b§\"]").should be_false
    encodes.call(nil, " {\"q\":\"a=§b§\"}").should be_false

    encodes.call(nil, "a=§1§&b=2").should be_true
    encodes.call("text/plain", "a=§1§").should be_true
    encodes.call("application/x-www-form-urlencoded; charset=utf-8", "<x>=§1§").should be_true
    # The name decides, so a value may hold what a document opens with.
    encodes.call(nil, "q=§<x \"y\">§").should be_true
  end

  it "marks no value of an XML body" do
    raw = "POST / HTTP/1.1\r\nContent-Type: text/xml\r\n\r\n<r a=\"1\" b=\"2\"/>"
    T.auto_mark(raw).should eq(raw)
  end

  it "marks the values of a JSON body past what a regex gets wrong" do
    mark = ->(json : String) { T.auto_mark_payload(json) }
    # A quote escaped inside a value opens no key.
    mark.call(%({"a":"{\\"n\\":1,\\"s\\":\\"x\\"}","b":2})).should eq(%({"a":"§{\\"n\\":1,\\"s\\":\\"x\\"}§","b":§2§}))
    mark.call(%({"a" :\n "x" , "b"\t:\ttrue})).should eq(%({"a" :\n "§x§" , "b"\t:\t§true§}))
    mark.call(%({"a":nullable,"b":1x,"c":-,"d":.5,"e":"cut)).should eq(%({"a":nullable,"b":1x,"c":-,"d":.5,"e":"cut))
    mark.call(%({"a":["x",1],"b":{"c":"d"}})).should eq(%({"a":["x",1],"b":{"c":"§d§"}}))
  end

  it "marks a JSON body that is not valid UTF-8, its other bytes as they were" do
    body = String.new(%({"n":").to_slice + Bytes[0xE9, 0x80] + %(","m":3}).to_slice)
    raw = "POST / HTTP/1.1\r\nContent-Type: application/json\r\n\r\n#{body}"
    marked = T.auto_mark(raw)
    T.parse(marked).position_count.should eq(2)
    T.clear_markers(marked).to_slice.should eq(raw.to_slice)
  end

  # Each of its quotes made a regex read to the end again: 94 KB of this took 1.8 s.
  it "marks a large value of escaped quotes in one pass" do
    value = %(\\"a\\":1,) * 60_000
    took = Time.measure do
      T.auto_mark_payload(%({"html":"#{value}","n":1})).should eq(%({"html":"§#{value}§","n":§1§}))
    end
    took.should be < 2.seconds
  end
end
