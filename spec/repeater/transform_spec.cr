require "../spec_helper"

private alias TF = Gori::Repeater::Transform

private def refused(&) : String
  ex = expect_raises(TF::Refused) { yield }
  ex.message.to_s
end

private def body_of(text : String) : String
  text.partition("\r\n\r\n")[2]
end

private def head_of(text : String) : String
  text.partition("\r\n\r\n")[0]
end

private def json_post(body : String, extra : String = "") : String
  "POST /api HTTP/1.1\r\nHost: a.test\r\n#{extra}Content-Type: application/json\r\nContent-Length: #{body.bytesize}\r\n\r\n#{body}"
end

private def form_post(body : String) : String
  "POST /api HTTP/1.1\r\nHost: a.test\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: #{body.bytesize}\r\n\r\n#{body}"
end

private def multipart_post(boundary : String, parts : String) : String
  "POST /up HTTP/1.1\r\nHost: a.test\r\nContent-Type: multipart/form-data; boundary=#{boundary}\r\n" \
  "Content-Length: #{parts.bytesize}\r\n\r\n#{parts}"
end

private def xml_post(body : String) : String
  "POST /x HTTP/1.1\r\nHost: a.test\r\nContent-Type: application/xml\r\nContent-Length: #{body.bytesize}\r\n\r\n#{body}"
end

private def with_tok_var(&)
  prev = Gori::Settings.env_vars
  Gori::Settings.env_vars = [{"TOK", "s3cr3t"}]
  Gori::Env.bump_highlight_rev
  begin
    yield
  ensure
    Gori::Settings.env_vars = prev || [] of {String, String}
    Gori::Env.bump_highlight_rev
  end
end

private def convert(text : String, to : TF::Encoding, sync_length : Bool = true, markers : Bool = false) : String
  TF.convert_body(text, to, sync_length, markers).text
end

describe Gori::Repeater::Transform do
  describe ".change_method" do
    it "moves a GET's raw query into a form body, verbatim, keeping every other line" do
      req = "GET /search?q=%zz+a&x=1 HTTP/1.1\r\nHost: a.test\r\nX-Trace: 1\r\nCookie: s=1\r\n\r\n"
      res = TF.change_method(req)
      res.text.should eq("POST /search HTTP/1.1\r\nHost: a.test\r\nX-Trace: 1\r\nCookie: s=1\r\n" \
                         "Content-Type: application/x-www-form-urlencoded\r\nContent-Length: 11\r\n\r\nq=%zz+a&x=1")
      res.notes.first.should contain("GET to POST")
    end

    it "gives a GET with no query an empty body and Content-Length: 0" do
      res = TF.change_method("HEAD /p HTTP/1.1\r\nHost: a.test\r\n\r\n").text
      res.should eq("POST /p HTTP/1.1\r\nHost: a.test\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: 0\r\n\r\n")
    end

    it "moves a form body into the query and drops Content-Type and Content-Length" do
      res = TF.change_method(form_post("a=%zz&b=2")).text
      res.should eq("GET /api?a=%zz&b=2 HTTP/1.1\r\nHost: a.test\r\n\r\n")
    end

    it "joins an existing query with & and keeps a fragment after it" do
      req = "PUT /api?k=1#f HTTP/1.1\r\nContent-Type: application/x-www-form-urlencoded\r\n\r\nb=2"
      TF.change_method(req).text.should eq("GET /api?k=1&b=2#f HTTP/1.1\r\n\r\n")
      req2 = "DELETE /api? HTTP/1.1\r\nContent-Type: application/x-www-form-urlencoded; charset=utf-8\r\n\r\nb=2"
      TF.change_method(req2).text.should eq("GET /api?b=2 HTTP/1.1\r\n\r\n")
    end

    it "turns a bodyless POST into a GET with nothing appended" do
      TF.change_method("POST /p HTTP/1.1\r\nHost: a.test\r\nContent-Length: 0\r\n\r\n").text
        .should eq("GET /p HTTP/1.1\r\nHost: a.test\r\n\r\n")
    end

    it "keeps each kept line's own terminator and writes new lines with the request line's" do
      req = "GET /p?a=1 HTTP/1.1\nHost: a.test\r\nX-A: 1\r\r\n\n"
      TF.change_method(req).text.should eq("POST /p HTTP/1.1\nHost: a.test\r\nX-A: 1\r\r\n" \
                                           "Content-Type: application/x-www-form-urlencoded\nContent-Length: 3\n\na=1")
    end

    it "refuses a body that is not form-urlencoded, a chunked request, and a body the request line cannot carry" do
      refused { TF.change_method(json_post(%({"a":1}))) }.should contain("not form-urlencoded; convert it first")
      chunked = "POST /p HTTP/1.1\r\nTransfer-Encoding: chunked\r\nContent-Type: application/x-www-form-urlencoded\r\n\r\n3\r\na=1\r\n0\r\n\r\n"
      refused { TF.change_method(chunked) }.should contain("chunked")
      refused { TF.change_method(form_post("a=1 2")) }.should contain("request line")
      refused { TF.change_method("GET /p?a=1 HTTP/1.1\r\n\r\nbody") }.should contain("already carries a body")
      refused { TF.change_method("GARBAGE\r\n\r\n") }.should contain("METHOD TARGET VERSION")
    end
  end

  describe ".convert_body" do
    it "form → JSON percent-decodes, turns a repeated name into an array and keeps brackets literal" do
      res = convert(form_post("a=1&b=x+y%26z&a=2&ids%5B%5D=7&e="), TF::Encoding::Json)
      body_of(res).should eq(%({"a":["1","2"],"b":"x y&z","ids[]":"7","e":""}))
      head_of(res).should contain("Content-Type: application/json\r\nContent-Length: #{body_of(res).bytesize}")
    end

    it "JSON → form flattens nesting to bracket names and keeps literals' spelling, big numbers included" do
      body = %({"user":{"name":"a b","age":30},"ids":[1,2],"items":[{"id":18446744073709551615}],"ok":true,"n":null,"f":1e+5})
      res = convert(json_post(body), TF::Encoding::Form)
      body_of(res).should eq("user[name]=a+b&user[age]=30&ids[]=1&ids[]=2&items[0][id]=18446744073709551615&ok=true&n=null&f=1e%2B5")
    end

    it "form → JSON → form round-trips +, % and an empty value" do
      src = "q=a+b%2Bc%25&e=&k=%E2%9C%93"
      back = convert(convert(form_post(src), TF::Encoding::Json), TF::Encoding::Form)
      body_of(back).should eq(src)
    end

    it "JSON → multipart writes one part per pair under a fresh boundary the Content-Type carries" do
      res = convert(json_post(%({"a":"1","b":{"c":"two"}})), TF::Encoding::Multipart)
      ct = head_of(res).lines.find!(&.starts_with?("Content-Type:"))
      boundary = ct.split("boundary=")[1]
      body_of(res).should eq("--#{boundary}\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\n1\r\n" \
                             "--#{boundary}\r\nContent-Disposition: form-data; name=\"b[c]\"\r\n\r\ntwo\r\n--#{boundary}--\r\n")
    end

    it "picks a boundary that occurs in no value" do
      tries = ["xx", "yy"]
      TF.fresh_boundary(["a xx b"], -> { tries.shift }).should eq("yy")
    end

    it "multipart → form and → JSON read text parts, a typed LF-only body included" do
      parts = "--B\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\n1 2\r\n" \
              "--B\r\nContent-Disposition: form-data; name=\"b\"\r\nContent-Type: text/plain\r\n\r\nx\r\n--B--\r\n"
      body_of(convert(multipart_post("B", parts), TF::Encoding::Form)).should eq("a=1+2&b=x")
      typed = parts.gsub("\r\n", "\n")
      body_of(convert(multipart_post("B", typed), TF::Encoding::Json)).should eq(%({"a":"1 2","b":"x"}))
    end

    it "refuses a file part and a non-UTF-8 part, naming it" do
      file = "--B\r\nContent-Disposition: form-data; name=\"f\"; filename=\"a.png\"\r\n\r\nPNG\r\n--B--\r\n"
      refused { convert(multipart_post("B", file), TF::Encoding::Json) }.should contain(%(part "f" is a file))
      binary = "--B\r\nContent-Disposition: form-data; name=\"bin\"\r\n\r\n\xFF\xFE\r\n--B--\r\n"
      refused { convert(multipart_post("B", binary), TF::Encoding::Form) }.should contain(%(part "bin" is not UTF-8))
    end

    it "→ XML escapes text, nests objects, repeats an array's element and declares UTF-8" do
      res = convert(json_post(%({"a":"<&>","b":{"c":"1"},"d":["x","y"]})), TF::Encoding::Xml)
      body_of(res).should eq(%(<?xml version="1.0" encoding="UTF-8"?><root><a>&lt;&amp;&gt;</a><b><c>1</c></b><d>x</d><d>y</d></root>))
      head_of(res).should contain("Content-Type: application/xml")
    end

    it "refuses a name that is not an XML element name, and an array inside an array" do
      refused { convert(form_post("1a=x"), TF::Encoding::Xml) }.should contain(%("1a" is not a valid XML element name))
      refused { convert(form_post("a%5B%5D=x"), TF::Encoding::Xml) }.should contain("not a valid XML element name")
      refused { convert(json_post(%({"a":[[1]]})), TF::Encoding::Xml) }.should contain("array inside an array")
    end

    it "XML → JSON reads a plain tree, repeated siblings as an array" do
      xml = %(<?xml version="1.0"?><req><user><name>a &amp; b</name></user><id>1</id><id>2</id><e/></req>)
      body_of(convert(xml_post(xml), TF::Encoding::Json)).should eq(%({"user":{"name":"a & b"},"id":["1","2"],"e":""}))
      body_of(convert(xml_post(xml), TF::Encoding::Form)).should eq("user[name]=a+%26+b&id=1&id=2&e=")
    end

    it "refuses XML attributes, namespaces, mixed content and comments rather than drop them" do
      refused { convert(xml_post(%(<r><a k="1">x</a></r>)), TF::Encoding::Json) }.should contain("<a> has attributes")
      refused { convert(xml_post(%(<r xmlns="urn:x"><a>x</a></r>)), TF::Encoding::Json) }.should contain("namespace")
      refused { convert(xml_post(%(<r><a>x<b>y</b></a></r>)), TF::Encoding::Json) }.should contain("mixes text and elements")
      refused { convert(xml_post(%(<r><!-- c --><a>x</a></r>)), TF::Encoding::Json) }.should contain("comment")
      refused { convert(xml_post(%(<r>text</r>)), TF::Encoding::Json) }.should contain("holds text, not elements")
    end

    it "is a no-op with a notice when the body already has the encoding" do
      req = json_post(%({"a":1}))
      res = TF.convert_body(req, TF::Encoding::Json)
      res.text.should eq(req)
      res.notes.should eq(["the body is already JSON — nothing to convert"])
    end

    it "refuses every body it cannot read faithfully" do
      refused { convert("GET / HTTP/1.1\r\nHost: a\r\n\r\n", TF::Encoding::Json) }.should contain("no body")
      refused { convert(json_post("[1,2]"), TF::Encoding::Form) }.should contain("not an object")
      refused { convert(json_post("{nope"), TF::Encoding::Form) }.should contain("not valid JSON")
      refused { convert(form_post("a=%zz"), TF::Encoding::Json) }.should contain("malformed %-escape")
      refused { convert(form_post("a=%FF"), TF::Encoding::Json) }.should contain("not valid UTF-8")
      refused { convert(form_post("a=%FF"), TF::Encoding::Xml) }.should contain("not valid UTF-8")
      refused { convert(json_post(%({"a":{}})), TF::Encoding::Form) }.should contain("empty object")
      refused { convert(json_post(%({"a":[]})), TF::Encoding::Multipart) }.should contain("empty array")
      refused { convert("POST / HTTP/1.1\r\nContent-Length: 1\r\n\r\nx", TF::Encoding::Json) }.should contain("no Content-Type")
      refused { convert("POST / HTTP/1.1\r\nContent-Type: text/plain\r\n\r\nx", TF::Encoding::Json) }.should contain(%("text/plain"))
      refused { convert(json_post("{}", "Content-Type: text/plain\r\n"), TF::Encoding::Form) }.should contain("2 Content-Type headers")
      refused { convert(json_post(%({"a":1}), "Content-Encoding: gzip\r\n"), TF::Encoding::Form) }.should contain("compressed")
      chunked = "POST / HTTP/1.1\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\n\r\n7\r\n{\"a\":1}\r\n0\r\n\r\n"
      refused { convert(chunked, TF::Encoding::Form) }.should contain("chunked")
    end

    it "replaces Content-Type and Content-Length in place, keeping their line, name spelling and terminator" do
      req = "POST /api HTTP/1.1\r\ncontent-type: application/json\r\nX-A: 1\r\nCONTENT-LENGTH: 7\r\nX-B: 2\r\n\r\n{\"a\":1}"
      convert(req, TF::Encoding::Form).should eq("POST /api HTTP/1.1\r\ncontent-type: application/x-www-form-urlencoded\r\n" \
                                                 "X-A: 1\r\nCONTENT-LENGTH: 3\r\nX-B: 2\r\n\r\na=1")
    end

    # Every value repeats the name that holds it: this 1 MB body would be 25 GB of names.
    it "refuses a JSON body whose names would multiply past the ceiling" do
      body = %({"#{"k" * 500_000}":[#{(["1"] * 50_000).join(',')}]})
      refused { convert(json_post(body), TF::Encoding::Form) }.should contain("a long name holds too many values")
    end

    it "sync_length false leaves Content-Length alone, and never adds one" do
      req = json_post(%({"a":1}))
      head_of(convert(req, TF::Encoding::Form, sync_length: false)).should contain("Content-Length: 7")
      bare = "POST /api HTTP/1.1\r\nContent-Type: application/json\r\n\r\n{\"a\":1}"
      convert(bare, TF::Encoding::Form, sync_length: false).should eq("POST /api HTTP/1.1\r\nContent-Type: application/x-www-form-urlencoded\r\n\r\na=1")
      convert(bare, TF::Encoding::Form).should eq("POST /api HTTP/1.1\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: 3\r\n\r\na=1")
    end

    it "leaves a duplicated or non-numeric Content-Length as written, and says so" do
      req = "POST /api HTTP/1.1\r\nContent-Type: application/json\r\nContent-Length: 7abc\r\n\r\n{\"a\":1}"
      res = TF.convert_body(req, TF::Encoding::Form)
      head_of(res.text).should contain("Content-Length: 7abc")
      res.notes.last.should contain("Content-Length left as written")
    end
  end

  describe "operator tokens" do
    it "carries a §marker§ and $ENV.X through every conversion unchanged" do
      marker = "§id§"
      token = "$ENV.X"
      json = json_post(%({"a":"#{marker}","b":"#{token}"}))
      Gori::Repeater::Transform::Encoding.values.each do |to|
        res = convert(json, to, markers: true)
        body_of(res).should contain(marker)
        body_of(res).should contain(token)
        back = convert(res, TF::Encoding::Json, markers: true)
        body_of(back).should eq(%({"a":"#{marker}","b":"#{token}"})) unless to.json?
      end
      form = form_post("a=#{marker}&b=#{token}")
      body_of(convert(form, TF::Encoding::Json, markers: true)).should eq(%({"a":"#{marker}","b":"#{token}"}))
      body_of(TF.change_method(form).text).should eq("")
      TF.change_method(form).text.should start_with("GET /api?a=#{marker}&b=#{token} HTTP/1.1")
    end
  end

  describe ".apply" do
    it "converts the body first, then changes the method" do
      res = TF.apply(json_post(%({"a":"1 2","b":3})), change_method: true, body_as: TF::Encoding::Form)
      res.text.should eq("GET /api?a=1+2&b=3 HTTP/1.1\r\nHost: a.test\r\n\r\n")
      res.notes.size.should eq(2)
    end
  end

  it "parses the --body-as / body_as spellings" do
    TF.parse_encoding("JSON").should eq(TF::Encoding::Json)
    TF.parse_encoding("multipart").should eq(TF::Encoding::Multipart)
    TF.parse_encoding("yaml").should be_nil
  end
end

# The review before #2041 merged: each example below failed on the first cut of the transform.
describe "Gori::Repeater::Transform after review" do
  namespaced = Gori::Env::Syntax::Namespaced

  # An escaped sigil is DATA in its source; decoded and written raw it would expand at send.
  it "refuses an escape that decodes into a token, and keeps a literal token live" do
    with_env_syntax(namespaced) do
      refused { convert(form_post("a=%24ENV.TOK"), TF::Encoding::Json) }.should contain("would read as a live token")
      refused { convert(form_post("a=$%45NV.TOK"), TF::Encoding::Json) }.should contain("would read as a live token")
      refused { convert(form_post("a=%C2%A7x%C2%A7"), TF::Encoding::Json, markers: true) }.should contain("§ marker")
      refused { convert(json_post(%({"a":"\\u0024ENV.TOK"})), TF::Encoding::Form) }.should contain("would read as a live token")
      refused { convert(json_post(%({"\\u0024ENV.K":"1"})), TF::Encoding::Form) }.should contain("would read as a live token")
      refused { convert(xml_post("<r><a>&#36;ENV.TOK</a></r>"), TF::Encoding::Json) }.should contain("entity")
      # Escapes that make no token are fine, and so is a token spelled literally.
      body_of(convert(json_post(%({"a":"x\\ny $ENV.TOK"})), TF::Encoding::Form)).should eq("a=x%0Ay+$ENV.TOK")
      body_of(convert(xml_post("<r><a>a &amp; $ENV.TOK</a></r>"), TF::Encoding::Json)).should eq(%({"a":"a & $ENV.TOK"}))
    end
    # The bare grammar the same way, for a `$TOK` that names a value.
    with_tok_var { refused { convert(form_post("a=%24TOK"), TF::Encoding::Json) }.should contain("would read as a live token") }
  end

  # A part name is structure inside a quoted string; a token's value could close the quote.
  it "refuses a token or marker in a multipart part name, and allows one in a value" do
    with_env_syntax(namespaced) do
      refused { convert(json_post(%({"$ENV.N":"1"})), TF::Encoding::Multipart) }.should contain("part's quoted name")
      refused { convert(form_post("§n§=1"), TF::Encoding::Multipart, markers: true) }.should contain("part's quoted name")
      body_of(convert(json_post(%({"n":"$ENV.V"})), TF::Encoding::Multipart)).should contain("\r\n\r\n$ENV.V\r\n")
    end
  end

  it "keeps a #fragment on the target when the query moves into the body" do
    TF.change_method("GET /a?x=1#frag HTTP/1.1\r\nHost: t\r\n\r\n").text
      .should eq("POST /a#frag HTTP/1.1\r\nHost: t\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: 3\r\n\r\nx=1")
  end

  it "dispatches on the media type's essence, not a substring of the whole value" do
    req = json_post(%({"a":1})).sub("Content-Type: application/json", "Content-Type: application/json; x=x-www-form-urlencoded")
    refused { TF.change_method(req) }.should contain("not form-urlencoded")
    plain = "POST /a HTTP/1.1\r\nContent-Type: text/plain; note=json\r\n\r\n{\"a\":1}"
    refused { convert(plain, TF::Encoding::Form) }.should contain(%("text/plain; note=json" is not form))
  end

  it "refuses a GET with two Content-Type headers rather than rewrite only the first" do
    req = "GET /a?x=1 HTTP/1.1\r\nContent-Type: text/plain\r\nContent-Type: application/json\r\n\r\n"
    refused { TF.change_method(req) }.should contain("2 Content-Type headers")
  end

  it "refuses a multipart preamble, an epilogue, an unclosed body and a doubled Content-Disposition" do
    part = "--b\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\n1\r\n"
    refused { convert(multipart_post("b", "pre\r\n#{part}--b--\r\n"), TF::Encoding::Json) }.should contain("preamble")
    refused { convert(multipart_post("b", "#{part}--b--\r\nEPILOGUE"), TF::Encoding::Json) }.should contain("epilogue")
    refused { convert(multipart_post("b", part), TF::Encoding::Json) }.should contain("no closing boundary")
    two = "--b\r\nContent-Disposition: form-data; name=\"a\"\r\nContent-Disposition: form-data; name=\"z\"\r\n\r\n1\r\n--b--\r\n"
    refused { convert(multipart_post("b", two), TF::Encoding::Json) }.should contain("part 1 has two Content-Disposition headers")
    # Blank lines around the parts are not content.
    body_of(convert(multipart_post("b", "\r\n#{part}--b--\r\n\r\n"), TF::Encoding::Json)).should eq(%({"a":"1"}))
  end

  # A marker is ONE payload position: opaque to the field splitter and the %-escape check.
  it "keeps a §…§ marker whole across & and =, and does not read its % as an escape" do
    body_of(convert(form_post("a=§50%§&b=§x&y=z§&c=1"), TF::Encoding::Json, markers: true))
      .should eq(%({"a":"§50%§","b":"§x&y=z§","c":"1"}))
  end

  it "leaves Content-Length as the operator has it when the method change runs without sync_length" do
    res = TF.change_method("GET /a?x=1 HTTP/1.1\r\nHost: t\r\n\r\n", sync_length: false)
    res.text.should eq("POST /a HTTP/1.1\r\nHost: t\r\nContent-Type: application/x-www-form-urlencoded\r\n\r\nx=1")
    res.notes.last.should contain("auto Content-Length is off")
    TF.change_method(form_post("x=1"), sync_length: false).text.should eq("GET /api?x=1 HTTP/1.1\r\nHost: a.test\r\nContent-Length: 3\r\n\r\n")
  end

  it "reports the text it moved into the target" do
    TF.change_method(form_post("x=1&y=2")).moved.should eq("x=1&y=2")
    TF.change_method("GET /a?x=1 HTTP/1.1\r\n\r\n").moved.should be_nil
  end

  # Through each ENCODER under the namespaced grammar: an env token, its `$$` escape, a binding
  # and a generator are copied as written, never percent- or entity-coded.
  it "copies $ENV.X, $$ENV.Y, $BIND.S and $GEN.UUID through every encoder" do
    with_env_syntax(namespaced) do
      tokens = ["$ENV.X", "$$ENV.Y", "$BIND.S", "$GEN.UUID"]
      json = json_post(%({"a":"$ENV.X","b":"$$ENV.Y","c":"$BIND.S","d":"x $GEN.UUID y"}))
      body_of(convert(json, TF::Encoding::Form)).should eq("a=$ENV.X&b=$$ENV.Y&c=$BIND.S&d=x+$GEN.UUID+y")
      xml = body_of(convert(json, TF::Encoding::Xml))
      xml.should contain("<a>$ENV.X</a><b>$$ENV.Y</b><c>$BIND.S</c><d>x $GEN.UUID y</d>")
      multipart = body_of(convert(json, TF::Encoding::Multipart))
      tokens.each { |t| multipart.should contain(t) }
      body_of(convert(form_post("a=$ENV.X&b=$$ENV.Y&c=$BIND.S&d=x+$GEN.UUID+y"), TF::Encoding::Json))
        .should eq(%({"a":"$ENV.X","b":"$$ENV.Y","c":"$BIND.S","d":"x $GEN.UUID y"}))
    end
  end
end

# The second review: each example below failed on the first fix.
describe "Gori::Repeater::Transform, literal bytes" do
  namespaced = Gori::Env::Syntax::Namespaced

  # A `$` that opens nothing is data, escaped or not: an ordinary captured form converts.
  it "converts a percent-encoded or entity-encoded `$` that spells no token" do
    [Gori::Env::Syntax::Bare, namespaced].each do |syntax|
      with_env_syntax(syntax) do
        body_of(convert(form_post("price=%245&pw=P%24ss"), TF::Encoding::Json)).should eq(%({"price":"$5","pw":"P$ss"}))
        body_of(convert(xml_post("<r><p>&#36;5</p></r>"), TF::Encoding::Json)).should eq(%({"p":"$5"}))
        body_of(convert(json_post(%({"p":"$5"})), TF::Encoding::Form)).should eq("p=%245")
      end
    end
    # …while the real cases still refuse.
    with_env_syntax(namespaced) do
      refused { convert(form_post("a=%24ENV.TOK"), TF::Encoding::Json) }.should contain("would read as a live token")
    end
  end

  # Where the send treats `§` as data (every headless send, an evidence tab with undeclared
  # markers), the transform must too: split, encoded, decoded, never refused.
  it "treats `§` as an ordinary byte unless markers are live" do
    json = json_post(%({"t":"§1 a&b=c §2","u":"x"}))
    body_of(convert(json, TF::Encoding::Form)).should eq("t=%C2%A71+a%26b%3Dc+%C2%A72&u=x")
    body_of(convert(form_post("a=§1&b=§2"), TF::Encoding::Json)).should eq(%({"a":"§1","b":"§2"}))
    body_of(convert(form_post("a=%C2%A7"), TF::Encoding::Json)).should eq(%({"a":"§"}))
    body_of(convert(form_post("§n§=1"), TF::Encoding::Multipart)).should contain(%(name="§n§"))
    # Live, the same span is one payload position.
    body_of(convert(form_post("a=§1&b=§2"), TF::Encoding::Json, markers: true)).should eq(%({"a":"§1&b=§2"}))
  end

  it "refuses a multipart Content-Disposition beyond form-data and one plain name, naming the part" do
    mp = ->(cd : String) { "--b\r\nContent-Disposition: #{cd}\r\n\r\n1\r\n--b--\r\n" }
    refused { convert(multipart_post("b", mp.call(%(form-data; name="f"; filename*=UTF-8''a.txt))), TF::Encoding::Json) }
      .should contain(%(part "f" is a file (filename*=…)))
    refused { convert(multipart_post("b", mp.call(%(form-data; name="a\\"b"))), TF::Encoding::Json) }.should contain("backslash escape")
    refused { convert(multipart_post("b", mp.call(%(form-data; name="a"; x=1))), TF::Encoding::Json) }
      .should contain(%(part "a" has a Content-Disposition parameter "x"))
    refused { convert(multipart_post("b", mp.call(%(attachment; name="a"))), TF::Encoding::Json) }.should contain("not form-data")
    body_of(convert(multipart_post("b", mp.call("form-data; name=a")), TF::Encoding::Json)).should eq(%({"a":"1"}))
  end

  it "refuses to move a body holding a raw `#` into the query" do
    refused { TF.change_method(form_post("a=b#c&d=1")) }.should contain("raw `#`")
    TF.change_method(form_post("a=b%23c&d=1")).text.should start_with("GET /api?a=b%23c&d=1 HTTP/1.1")
  end

  it "reads `<?` and `<!--` inside CDATA as text, and still refuses them in the markup" do
    xml = "<r><a><![CDATA[<?x a <!-- b]]></a></r>"
    body_of(convert(xml_post(xml), TF::Encoding::Json)).should eq(%({"a":"<?x a <!-- b"}))
    refused { convert(xml_post("<r><!-- c --><a>x</a></r>"), TF::Encoding::Json) }.should contain("comment")
  end

  # The cut was taken by character offset, which a body that is not all ASCII counts from its
  # start on every call: a document of this size held the UI fiber for minutes.
  it "cuts the CDATA out of a large non-ASCII document in one pass" do
    n = 20_000
    xml = String.build do |io|
      io << "<r>"
      n.times { |i| io << "<k" << i << "><![CDATA[한글 <!-- " << i << "]]></k" << i << '>' }
      io << "</r>"
    end
    took = Time.measure do
      body_of(convert(xml_post(xml), TF::Encoding::Json)).should contain(%("k19999":"한글 <!-- 19999"))
    end
    took.should be < 20.seconds
  end

  # With no body there is nothing to convert until the method change gives it one.
  it "changes a bodyless request's method first when both are asked" do
    res = TF.apply("GET /s?q=1&r=a+b HTTP/1.1\r\nHost: t\r\n\r\n", change_method: true, body_as: TF::Encoding::Json)
    res.text.should eq("POST /s HTTP/1.1\r\nHost: t\r\nContent-Type: application/json\r\nContent-Length: 19\r\n\r\n{\"q\":\"1\",\"r\":\"a b\"}")
    # A request WITH a body still converts first.
    TF.apply(json_post(%({"a":"1"})), change_method: true, body_as: TF::Encoding::Form).text.should start_with("GET /api?a=1 ")
  end

  it "removes only a single plain Content-Length on the way to GET, and says when it leaves one" do
    dup = "POST /a HTTP/1.1\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: 3\r\nContent-Length: 9\r\n\r\nx=1"
    res = TF.change_method(dup)
    res.text.should eq("GET /a?x=1 HTTP/1.1\r\nContent-Length: 3\r\nContent-Length: 9\r\n\r\n")
    res.notes.last.should contain("left as written")
    odd = TF.change_method("POST /a HTTP/1.1\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: 3x\r\n\r\nx=1")
    odd.text.should contain("Content-Length: 3x")
    TF.change_method(form_post("x=1")).text.should eq("GET /api?x=1 HTTP/1.1\r\nHost: a.test\r\n\r\n")
  end

  it "counts as a seam token only a binding or generator the send would resolve" do
    with_env_syntax(namespaced) do
      TF.seam_token?("a=$BIND.S&b=1").should be_true
      TF.seam_token?("id=$GEN.UUID").should be_true
      TF.seam_token?("p=$5&q=$ENV.X&r=$$BIND.S").should be_false
    end
    TF.seam_token?("price=$5&pw=P$ss").should be_false # bare: names nothing bound
  end
end

# The third review: each example failed on the previous fix.
describe "Gori::Repeater::Transform, byte-exact part names" do
  latin1 = String.new(Bytes[0x72, 0xE9, 0x73, 0x75, 0x6D, 0xE9]) # "résumé" in ISO-8859-1
  euc_kr = String.new(Bytes[0xC7, 0xD1])                         # "한" in EUC-KR
  backslash = 92.chr

  # A page in a legacy charset sends the field name in it; the name must survive byte for byte.
  it "keeps a non-UTF-8 multipart part name byte-exact, and JSON and XML refuse it" do
    {latin1 => "r%E9sum%E9", euc_kr => "%C7%D1"}.each do |name, encoded|
      req = multipart_post("b", "--b\r\nContent-Disposition: form-data; name=\"#{name}\"\r\n\r\n1\r\n--b--\r\n")
      body_of(convert(req, TF::Encoding::Form)).should eq("#{encoded}=1")
      refused { convert(req, TF::Encoding::Json) }.should contain("not valid UTF-8")
      refused { convert(req, TF::Encoding::Xml) }.should contain("not a valid XML element name")
    end
  end

  it "names a file part as a file even when its filename holds a backslash" do
    path = "C:#{backslash}fakepath#{backslash}a.txt"
    req = multipart_post("b", "--b\r\nContent-Disposition: form-data; name=\"f\"; filename=\"#{path}\"\r\n\r\nx\r\n--b--\r\n")
    refused { convert(req, TF::Encoding::Json) }.should contain(%(part "f" is a file (filename=…)))
    bad = multipart_post("b", "--b\r\nContent-Disposition: form-data; name=\"a#{backslash}#{backslash}b\"\r\n\r\nx\r\n--b--\r\n")
    refused { convert(bad, TF::Encoding::Json) }.should contain("name holds a backslash escape")
  end

  # Where the send expands nothing, a `$name` decoded out of an escape is only text.
  it "does not count a token live when tokens do not expand on the send" do
    with_tok_var do
      req = form_post("q=%24TOK")
      body_of(TF.convert_body(req, TF::Encoding::Json, tokens_live: false).text).should eq(%({"q":"$TOK"}))
      refused { convert(req, TF::Encoding::Json) }.should contain("would read as a live token")
    end
  end
end
