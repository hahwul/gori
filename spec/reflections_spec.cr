require "./support/unit"
require "../src/gori/reflections"
require "compress/gzip"

private def request(query : String, *, headers = "", body : String? = nil) : {Bytes, Bytes?}
  {"GET /p?#{query} HTTP/1.1\r\nHost: h\r\n#{headers}\r\n".to_slice, body.try(&.to_slice)}
end

private HTML      = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n"
private JSON_HEAD = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n"

private def reflect(query : String, body : String, head : String = HTML) : Gori::Reflections::Report
  req, req_body = request(query)
  Gori::Reflections.of(req, req_body, head.to_slice, body.to_slice)
end

# Each hit as the surfaces word it.
private def words(report : Gori::Reflections::Report) : Array(String)
  report.hits.map { |h| "#{report.values[h.value].name} #{Gori::Reflections.describe(h).join(' ')}" }
end

private def q(value : String) : String
  "q=#{URI.encode_www_form(value)}"
end

describe Gori::Reflections do
  describe ".values" do
    it "reads every input a request carries, one entry per distinct value" do
      head = "POST /p?q=abcd&next=%2Fhome HTTP/1.1\r\nHost: h\r\nX-Tenant: acme-co\r\n" \
             "Content-Type: application/x-www-form-urlencoded\r\nCookie: sid=abcd\r\n\r\n"
      values = Gori::Reflections.values(head.to_slice, "note=hello+you&n=1".to_slice)
      values.map { |v| {v.label, v.location.label, v.text} }.should eq([
        {"q +1", "query", "abcd"}, {"next", "query", "/home"}, {"note", "form", "hello you"},
        {"x-tenant", "headers", "acme-co"},
      ])
    end

    it "leaves out values too short to mean anything and JSON literals" do
      head = "POST /p HTTP/1.1\r\nHost: h\r\nContent-Type: application/json\r\n\r\n"
      values = Gori::Reflections.values(head.to_slice, %({"id":123456,"ok":true,"a":"abc","name":"abcd"}).to_slice)
      values.map(&.name).should eq(["name"])
    end
  end

  describe ".of" do
    it "names what each occurrence landed in and what survived there" do
      body = <<-'HTML'
        <title>7x"&gt;y</title>
        <!-- 7x">y -->
        <input value="7x&quot;&gt;y">
        <a href='/s?q=7x%22%3Ey'>7x&quot;>y</a>
        <style>.a{content:"7x\22 "}</style>
        <script>var q = "7x\">y"; var r = '7x\u0022\x3ey';</script>
        HTML
      words(reflect(q(%(7x">y)), body)).should eq([
        %(q text raw "),
        %(q comment raw " >),
        "q attribute HTML-encoded",
        "q attribute URL-encoded",
        "q text raw >",
        %(q script raw >),
        "q script JS-escaped",
      ])
    end

    it "reads response headers, where a line break is what matters" do
      head = "HTTP/1.1 302 Found\r\nLocation: /home\r\nX-A: aaaa\r\nX-B: bbbb\r\n\r\n"
      report = reflect("next=/home&#{URI.encode_www_form("v")}=aaaa%0D%0AX-B:%20bbbb", "", head)
      words(report).should eq(["next header as sent", "v header raw CR LF"])
      report.hits.map { |h| String.new(head.to_slice[h.at, h.size]) }.should eq(["/home", "aaaa\r\nX-B: bbbb"])
    end

    it "does not call a line break in a page raw" do
      words(reflect("v=line%0D%0Anext", "<p>line\r\nnext line\nnext</p>")).should eq(["v text as sent"] * 2)
    end

    it "tells an escaped quote from one behind an escaped backslash" do
      words(reflect(q(%("abcd)), %(<script>a="\\"abcd";b="\\\\"abcd";</script>))).should eq([
        "q script JS-escaped", %(q script raw "),
      ])
    end

    it "calls a backslashed quote raw in HTML, where a backslash escapes nothing" do
      words(reflect(q(%(ab"cd)), %(<input value="ab\\"cd">))).should eq([%(q attribute raw ")])
    end

    it "reads JSON escapes, and a bare angle bracket beside them" do
      words(reflect(q(%(ab"<cd)), %({"q":"ab\\"<cd","r":"ab\\u0022\\u003Ccd"}), JSON_HEAD)).should eq([
        "q json raw <", "q json JSON-escaped",
      ])
    end

    it "finds a value with no plain word in it" do
      words(reflect(q(%("><')), %(<b>"><'</b><b>&quot;&gt;&lt;&#39;</b>))).should eq([%(q text raw " > < '), "q text HTML-encoded"])
      words(reflect(q("한국어"), "<p>한국어 &#54620;&#xAD6D;&#50612; %ED%95%9C%EA%B5%AD%EC%96%B4</p>")).should eq([
        "q text as sent", "q text HTML-encoded", "q text URL-encoded",
      ])
      words(reflect(q("한국😀"), %({"a":"\\ud55c\\uad6d\\ud83d\\ude00"}), JSON_HEAD)).should eq(["q json JSON-escaped"])
    end

    it "finds a value that holds an escape's own text" do
      words(reflect(q(%(a&amp;b"c)), %(<p>a&amp;b"c a&amp;amp;b&quot;c a&amp;b&quot;c</p>))).should eq([
        %(q text raw "), "q text HTML-encoded", "q text HTML-encoded",
      ])
    end

    it "keeps the longer of two values that overlap" do
      report = reflect("a=/home&b=home", %(<a href="/home">home</a>))
      words(report).should eq(["a attribute as sent", "b text as sent"])
      report.counts.should eq([1, 1])
    end

    it "does not take quotes outside an attribute value for one" do
      words(reflect("q=abcd", %(<p title=it's>abcd</p><p title="a>b">abcd</p>))).should eq(["q text as sent"] * 2)
    end

    it "reads a decoded body" do
      io = IO::Memory.new
      Compress::Gzip::Writer.open(io) { |gz| gz << "<p>abcd</p>" }
      req, _ = request("q=abcd")
      head = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Encoding: gzip\r\n\r\n"
      report = Gori::Reflections.of(req, nil, head.to_slice, io.to_slice)
      report.hits.map { |h| {h.at, h.size} }.should eq([{3, 4}])
    end

    it "says when the search stopped short" do
      reflect("q=abcd", "x" * Gori::Reflections::WINDOW + "abcd").cut.should be_true
      many = reflect("q=abcd", "abcd " * 1000)
      many.cut.should be_true
      many.hits.size.should eq(Gori::Reflections::PER_VALUE_MAX)
      reflect("q=abcd", "abcd").cut.should be_false
    end

    it "takes bytes that are not text without raising" do
      req = "GET /p?q=ab%FF%22cd HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
      body = Bytes[0xff, 0x61, 0x62, 0xff, 0x22, 0x63, 0x64, 0x5c, 0x26, 0x25]
      words(Gori::Reflections.of(req, nil, HTML.to_slice, body)).should eq([%(q text raw ")])
    end

    # The origin chooses the response, and this runs on the scheduler the proxy shares (P6).
    it "stays bounded on a response built to make it compare" do
      {"a" * 2000 + "!", %("><) * 600 + "abcd", "\\" * 500 + "abcd", "&" * 800}.each do |value|
        body = (value[0, value.size - 1] * 400)[0, Gori::Reflections::WINDOW]
        elapsed = Time.measure { reflect(q(value), body) }
        elapsed.should be < 5.seconds # a debug build; under 100 ms in release
      end
    end
  end

  describe ".project" do
    it "answers from the response when the view decoded an escape" do
      req, _ = request(q(%(ab"cd)))
      body = %({"q":"ab\\u0022cd"})
      report = Gori::Reflections.of(req, nil, JSON_HEAD.to_slice, body.to_slice)
      shown = %({\n  "q": "ab"cd"\n})
      placed = Gori::Reflections.project(report, shown.to_slice)
      placed.map { |(h, at, size)| {h.fate.encoded?, shown[at, size]} }.should eq([{true, %(ab"cd)}])
    end

    it "follows a value the reflow broke over lines" do
      req, _ = request(q("<b>hey</b><i>you</i>"))
      report = Gori::Reflections.of(req, nil, HTML.to_slice, "<p><b>hey</b><i>you</i></p>".to_slice)
      shown = "<p>\n  <b>hey</b>\n  <i>you</i>\n</p>"
      placed = Gori::Reflections.project(report, shown.to_slice)
      placed.map { |(h, at, size)| {h.kept, shown[at, size]} }.should eq([{"<>", "<b>hey</b>\n  <i>you</i>"}])
    end

    it "leaves out what only the view spells" do
      req, _ = request("q=abcd")
      report = Gori::Reflections.of(req, nil, HTML.to_slice, "<p>x</p>".to_slice)
      Gori::Reflections.project(report, "abcd".to_slice).should be_empty
    end
  end

  it "prints names and positions, never a value" do
    head = "GET /p?q=ab%22cd HTTP/1.1\r\nHost: h\r\nCookie: sid=s3cr3t-value\r\n\r\n"
    report = Gori::Reflections.of(head.to_slice, nil, HTML.to_slice, %(<p>ab"cd s3cr3t-value</p>).to_slice)
    json = JSON.build { |j| j.object { Gori::Reflections.emit_json(j, report) } }
    json.should_not contain("s3cr3t")
    parsed = JSON.parse(json)["reflected"]
    parsed["values"].as_a.map { |v| {v["name"], v["location"], v["count"]} }.should eq([{"q", "query", 1}, {"sid", "cookies", 1}])
    parsed["hits"][0].should eq(JSON.parse(%({"name":"q","location":"query","part":"body","offset":3,"length":5,"context":"text","state":"raw","kept":["\\""]})))
  end
end
