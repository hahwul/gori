require "../spec_helper"
require "../support/memory_backend"

include Gori::Tui

private RESP_HEAD = "HTTP/1.1 200 OK\r\nX-Back: /account\r\n\r\n"

private def marks(query : String, body : String, shown : String = body, head : String = RESP_HEAD, body_at : Int32 = 3) : ReflectMarks
  source = body.to_slice
  lines = Highlight::BodyLines.from_bytes(shown == body ? source : shown.to_slice)
  ReflectMarks.for({"GET /?#{query} HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice, nil}, head.to_slice, 0, lines, body_at, source)
end

private def readout(m : ReflectMarks, width : Int32, caret : {Int32, Int32}? = nil) : String
  b = MemoryBackend.new(width, 1)
  m.draw_readout(Screen.new(b), 0, 0, width, caret)
  b.row(0).strip
end

describe ReflectMarks do
  it "places a head hit on its line and a body hit after the head" do
    m = marks("back=/account&q=needle", "one\ntwo needle\nneedle")
    m.positions.should eq([{1, 8}, {4, 4}, {5, 0}])
    m.at(4, 4).should eq(1)
    m.at(4, 9).should eq(1)
    m.at(4, 10).should be_nil
    m.on?(3).should be_false
  end

  it "counts columns in characters, on text the pane scrubs too" do
    m = marks("q=needle", "한글 needle")
    m.positions.should eq([{3, 3}])
    raw = Bytes[0xff, 0x20] + "needle needle".to_slice
    lines = Highlight::BodyLines.from_bytes(raw)
    m = ReflectMarks.for({"GET /?q=needle HTTP/1.1\r\n\r\n".to_slice, nil}, RESP_HEAD.to_slice, 0, lines, 3, raw)
    m.positions.should eq([{3, 2}, {3, 9}])
  end

  it "draws a value that spans lines on each of them, as one stop" do
    m = marks("q=alpha%0D%0Abeta", "x alpha\r\nbeta y")
    m.hits.size.should eq(1)
    m.positions.should eq([{3, 2}])
    {m.at(3, 6), m.at(3, 7), m.at(4, 0), m.at(4, 4)}.should eq({0, nil, 0, nil})
  end

  it "places the original's verdict in a reflowed body" do
    m = marks("q=%3Cb%3E1", "<p><b>1</p>", "<p>\n  <b>1\n</p>")
    m.positions.should eq([{4, 2}])
    m.hits[0].fate.raw?.should be_true
  end

  it "names the mark under the caret, and gives up its middle words on a narrow border" do
    m = marks("q=a%22b%3Ec", %(<script>x = "a"b>c"</script>))
    caret = m.positions[0]
    readout(m, 60, caret).should eq(%(1/1 q · script · raw " >))
    readout(m, 20, caret).should eq(%(1/1 q · raw " >))
    readout(m, 13, caret).should eq(%(1/1 raw " >))
    readout(m, 60).should eq("q 1")
  end

  it "summarizes what came back first, then what did not" do
    readout(marks("none=missing&q=needle", "needle needle"), 60).should eq("q 2 · none 0")
    readout(marks("none=missing&q=needle", "needle needle"), 10).should eq("q 2 · …")
    readout(marks("a=1", "1 1 1"), 60).should eq("nothing sent to look for")
  end

  it "bands what came back as sent apart from what came back escaped" do
    m = marks("q=a%22b%3Ec", %(a&quot;b&gt;c a"b>c))
    b = MemoryBackend.new(40, 1)
    text = %(a&quot;b&gt;c a"b>c)
    line = [Highlight::Span.new(text, Theme.green)]
    m.paint(Screen.new(b), 0, 0, line, 3, 0, text.size, 40) { text }
    {b.bg_at(0, 0), b.fg_at(0, 0)}.should eq({ReflectMarks.band, Theme.green})
    {b.bg_at(14, 0), b.fg_at(14, 0)}.should eq({ReflectMarks.raw_band, Theme.text_bright})
    b.bg_at(13, 0).should_not eq(ReflectMarks.band)
  end

  it "keeps a band on its text when the row is wrapped or panned" do
    text = "한한 needle tail"
    m = marks("q=needle", text)
    line = [Highlight::Span.new(text, Theme.text)]
    # The second visual row of a wrap that broke inside the value.
    b = MemoryBackend.new(20, 1)
    m.paint(Screen.new(b), 0, 0, Highlight.slice_chars(line, 6, text.size), 3, 6, text.size, 20) { text }
    b.row(0).rstrip.should eq("dle")
    b.bg_at(0, 0).should eq(ReflectMarks.band)
    # Panned two columns past where the value starts (column 5).
    b = MemoryBackend.new(20, 1)
    m.paint(Screen.new(b), 0, 0, line, 3, 0, text.size, 20, 7) { text }
    b.row(0).rstrip.should eq("edle")
  end
end
