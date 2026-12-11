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
end
