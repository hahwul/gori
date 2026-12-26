require "../spec_helper"

private alias F = Gori::Fuzz

private def raw(body : Bytes, headers : String = "") : Gori::Repeater::Result
  head = "HTTP/1.1 200 OK\r\n#{headers}\r\n".to_slice
  Gori::Repeater::Result.new(head, body, Gori::Proxy::Codec::Http1.parse_response_head(head), 1_i64)
end

private def raw(body : String, headers : String = "") : Gori::Repeater::Result
  raw(body.to_slice.dup, headers)
end

private def gzip(text : String) : Bytes
  io = IO::Memory.new
  Compress::Gzip::Writer.open(io, &.print(text))
  io.to_slice
end

private def job(payload : String) : F::Job
  F::Job.new(0_i64, [payload], 0, "GET / HTTP/1.1\r\n\r\n".to_slice)
end

describe Gori::Fuzz::ResponsePages do
  it "reads a body once, however many responses hold it" do
    pages = F::ResponsePages.new
    page = pages.of(raw("one two\n"))
    {page.length, page.words, page.lines}.should eq({8_i64, 2, 1})
    pages.of(raw("one two\n", "X-Id: 7\r\n")).should be(page)
    pages.of(raw("one two!")).should_not be(page)
  end

  it "reads the same bytes again under headers that decode them another way" do
    pages = F::ResponsePages.new
    zipped = gzip("hello world")
    coded = pages.of(raw(zipped, "Content-Encoding: gzip\r\n"))
    String.new(coded.body).should eq("hello world")
    plain = pages.of(raw(zipped))
    plain.should_not be(coded)
    plain.body.should eq(zipped)
    pages.of(raw(zipped, "content-encoding: gzip\r\n")).body.should eq("hello world".to_slice)
    pages.of(raw("data: x\n\n", "Content-Type: text/plain\r\n"))
      .should_not be(pages.of(raw("data: x\n\n", "Content-Type: text/event-stream\r\n")))
  end

  it "keeps the last few pages, and none past PAGE_MAX" do
    pages = F::ResponsePages.new
    first = pages.of(raw("page 0"))
    (1...F::ResponsePages::KEEP).each { |i| pages.of(raw("page #{i}")) }
    pages.of(raw("page 0")).should be(first)
    (F::ResponsePages::KEEP..2 * F::ResponsePages::KEEP).each { |i| pages.of(raw("page #{i}")) }
    pages.of(raw("page 0")).should_not be(first)

    large = "x" * (F::ResponsePages::PAGE_MAX + 1)
    pages.of(raw(large)).should_not be(pages.of(raw(large)))

    last = pages.of(raw("page 0"))
    pages.clear
    pages.of(raw("page 0")).should_not be(last)
  end
end

describe Gori::Fuzz::ResponsePage do
  it "asks a pattern once per page, and again when it ran out of its budget" do
    page = F::ResponsePage.new(raw("body"))
    asked = 0
    one, other = /one/, /other/
    2.times { page.answer(one) { asked += 1; false }.should be_false }
    asked.should eq(1)
    page.answer(other) { true }.should be_true
    2.times { page.answer(/slow/) { asked += 1; nil }.should be_nil }
    asked.should eq(3)
  end

  it "reads each extractor once per page, a miss as well, and again after one that raised" do
    page = F::ResponsePage.new(raw("body"))
    asked = 0
    2.times { page.extracted(0) { asked += 1; nil }.should be_nil }
    2.times { page.extracted(1) { asked += 1; "v" }.should eq("v") }
    asked.should eq(2)
    expect_raises(Regex::Error) { page.extracted(2) { raise Regex::Error.new("budget") } }
    page.extracted(2) { "late" }.should eq("late")
  end

  # The shortcut for a page seen before must give the keys a full read gives.
  it "keys a repeated page as it would a new one" do
    text = "<p>admin area, no results for 1 OR 1=1 and &lt;b&gt;</p>"
    pages = F::ResponsePages.new
    3.times do
      ["zzz", "admin", "1 OR 1=1", "<b>", "area", "min"].each do |payload|
        needles = F::Shape.needles(job(payload))
        pages.of(raw(text)).keys(needles).should eq(F::Shape.body_keys(text.to_slice, needles)), payload
      end
    end
  end
end

describe "Fuzz::Matcher over repeated pages" do
  it "gives each row what it would get from a matcher of its own" do
    login = "<p>Invalid user</p>"
    bodies = [login, login, "<p>Welcome admin</p>", login, "data: {}\n", login]
    configure = ->(m : F::Matcher) { m.filter_regex = /Invalid/; m }
    shared = configure.call(F::Matcher.new(keep_bodies: :all))
    bodies.each_with_index do |body, i|
      response = raw(gzip(body), "Content-Encoding: gzip\r\n")
      row = shared.build(job("p#{i}"), response)
      alone = configure.call(F::Matcher.new(keep_bodies: :all)).build(job("p#{i}"), response)
      {row.length, row.words, row.lines, row.matched?, row.shape, row.body}
        .should eq({alone.length, alone.words, alone.lines, alone.matched?, alone.shape, alone.body})
    end
  end

  it "keeps one copy of a body its rows share" do
    m = F::Matcher.new(keep_bodies: :all)
    a, b = Array.new(2) { m.build(job("p"), raw("the same page")).body.not_nil! }
    a.to_unsafe.should eq(b.to_unsafe)
  end
end
