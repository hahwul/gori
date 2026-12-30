require "../spec_helper"

include Gori::Repeater

describe Gori::Repeater::MessageLines do
  it "joins head + a blank separator + body" do
    head = "GET / HTTP/1.1\r\nHost: x".to_slice
    body = "hello\nworld".to_slice
    MessageLines.of(head, body, decode: false).should eq(
      ["GET / HTTP/1.1", "Host: x", "", "hello", "world"])
  end

  # A head captured off the wire ends WITH its blank line, and `split` leaves an empty
  # trailing field for that final newline. Stating the separator once — instead of blank
  # line + split artifact + an appended third — is what makes the two shapes of one message
  # agree below.
  it "states the head/body separator once for a head that carries its own terminator" do
    head = "POST /a HTTP/1.1\r\nHost: x\r\n\r\n".to_slice
    MessageLines.of(head, "x=1".to_slice, decode: false).should eq(
      ["POST /a HTTP/1.1", "Host: x", "", "x=1"])
    MessageLines.of(head, nil, decode: false).should eq(["POST /a HTTP/1.1", "Host: x", ""])
  end

  # The Comparer's headline pair: a CAPTURED request (head and body held apart) against the
  # Repeater/fuzz re-send of it (one wire blob handed over as `head`, `body` nil). Byte-
  # identical requests used to differ by two lines — both of them blank — purely because of
  # which side of the split the bytes arrived on.
  it "gives the same lines whether the message arrives split or as one blob" do
    head = "POST /a HTTP/1.1\r\nHost: x\r\nContent-Length: 3\r\n\r\n".to_slice
    split = MessageLines.of(head, "x=1".to_slice, decode: false)
    blob = MessageLines.of("POST /a HTTP/1.1\r\nHost: x\r\nContent-Length: 3\r\n\r\nx=1".to_slice,
      nil, decode: false)
    split.should eq(blob)
  end

  it "still separates a head that does NOT carry its own blank line" do
    MessageLines.of("GET / HTTP/1.1\r\nHost: x".to_slice, "hi".to_slice, decode: false).should eq(
      ["GET / HTTP/1.1", "Host: x", "", "hi"])
  end

  it "omits the separator + body when the body is empty or nil" do
    head = "GET / HTTP/1.1".to_slice
    MessageLines.of(head, nil, decode: false).should eq(["GET / HTTP/1.1"])
    MessageLines.of(head, Bytes.empty, decode: false).should eq(["GET / HTTP/1.1"])
  end

  it "returns no lines for a nil head and body" do
    MessageLines.of(nil, nil, decode: false).should be_empty
  end

  it "passes an unencoded body through even when decode is requested" do
    head = "HTTP/1.1 200 OK".to_slice
    body = "plain".to_slice
    MessageLines.of(head, body, decode: true).should eq(["HTTP/1.1 200 OK", "", "plain"])
  end

  it "shows a placeholder for a binary body instead of rendering raw bytes" do
    head = "HTTP/1.1 200 OK".to_slice
    body = Bytes[0x89, 0x50, 0x4e, 0x47, 0x00, 0xff, 0x01] # PNG-ish, contains NUL → binary
    lines = MessageLines.of(head, body, decode: false)
    lines[0].should eq("HTTP/1.1 200 OK")
    lines[1].should eq("")
    lines[2].should contain("binary body") # never the raw bytes (which desync the terminal)
    lines[2].should_not contain("press")   # shared by Comparer/CLI/MCP, which have no hex view
  end

  it "scrubs stray non-UTF-8 bytes in an otherwise-text body (no wide-grapheme desync)" do
    head = "HTTP/1.1 200 OK".to_slice
    body = Bytes[0x68, 0x69, 0x80, 0x0a, 0x62, 0x79, 0x65] # "hi<0x80>\nbye" — invalid byte, no NUL
    lines = MessageLines.of(head, body, decode: false)
    lines[0, 4].should eq(["HTTP/1.1 200 OK", "", "hi�", "bye"]) # invalid byte → U+FFFD (width 1)
    lines[4].should contain("not valid UTF-8")                   # …and the bytes' identity after
    lines.size.should eq(5)
  end

  # #1162: the placeholder was the whole projection of a binary body, so two different bodies of
  # one size produced identical lines and every compare surface reported "no differences".
  it "tells two same-size binary bodies apart by digest" do
    head = "HTTP/1.1 200 OK\r\n\r\n".to_slice
    a = MessageLines.of(head, "\0ROLE=user\0\1\2".to_slice, decode: false)
    b = MessageLines.of(head, "\0ROLE=admn\0\1\2".to_slice, decode: false)
    a.last.should contain("13 bytes")
    a.last.should_not eq(b.last)
    a.should eq(MessageLines.of(head, "\0ROLE=user\0\1\2".to_slice, decode: false)) # stable
    Gori::Repeater::Diff.change_count(Gori::Repeater::Diff.lines(a, b)).should be > 0
  end

  it "tells two bodies apart that differ only in bytes the scrub maps to U+FFFD" do
    head = "HTTP/1.1 200 OK\r\n\r\n".to_slice
    a = MessageLines.of(head, Bytes[0x63, 0x61, 0x66, 0xe9], decode: false)
    b = MessageLines.of(head, Bytes[0x63, 0x61, 0x66, 0xe8], decode: false)
    a.should_not eq(b)
    MessageLines.of(head, "café".to_slice, decode: false).none?(&.includes?("UTF-8")).should be_true
  end

  it "tells two heads apart that differ only in bytes the scrub maps to U+FFFD" do
    a = MessageLines.of("GET /x HTTP/1.1\r\nX-Name: caf\xE9\r\n\r\n".to_slice, nil, decode: false)
    b = MessageLines.of("GET /x HTTP/1.1\r\nX-Name: caf\xE8\r\n\r\n".to_slice, nil, decode: false)
    Gori::Repeater::Diff.change_count(Gori::Repeater::Diff.lines(a, b)).should be > 0
    MessageLines.of("GET /x HTTP/1.1\r\nX-Name: café\r\n\r\n".to_slice, nil, decode: false)
      .none?(&.includes?("UTF-8")).should be_true
  end

  # A Repeater send / fuzz row holds the request as one wire blob; `Env.split_head_body` gives its
  # body the same binary handling as a split source's, where the blob side printed raw NUL-laden
  # text.
  it "projects a binary body inside a split whole-wire blob the same as a split source" do
    head = "POST /u HTTP/1.1\r\nHost: x\r\n\r\n"
    body = "\0\1\2bin"
    split = MessageLines.of(head.to_slice, body.to_slice, decode: false)
    h, b = Gori::Env.split_head_body("#{head}#{body}".to_slice)
    MessageLines.of(h, b, decode: false).should eq(split)
    split.last.should contain("binary body")
  end

  # A captured head ends only at CRLFCRLF, so a bodiless one can hold a bare-LF blank line inside
  # it — a desync payload kept byte-exact (P7). `of` must not split there on its own.
  it "keeps every line of a bodiless captured head that holds an inner bare-LF blank line" do
    head = "GET / HTTP/1.1\r\nX-A: 1\n\nX-B: \0\r\n\r\n".to_slice
    lines = MessageLines.of(head, nil, decode: false)
    lines.should contain("X-B: \0")
    lines.none?(&.includes?("binary body")).should be_true
  end

  # #1674: the CRs ending a line are dropped from the lines, so CRLF vs LF and a CR moved to the
  # next line split alike; the line-ending note is what tells them apart.
  it "tells two messages apart that differ only in their line endings" do
    changed = ->(a : Array(String), b : Array(String)) { Gori::Repeater::Diff.change_count(Gori::Repeater::Diff.lines(a, b)) }
    head = "POST /same HTTP/1.1\r\nHost: x\r\n\r\n".to_slice
    a = MessageLines.of(head, "a\r\n\nb".to_slice, decode: false)
    b = MessageLines.of(head, "a\n\r\nb".to_slice, decode: false)
    changed.call(a, b).should be > 0
    crlf = MessageLines.of("GET /eol HTTP/1.1\r\nHost: x\r\n\r\n".to_slice, nil, decode: false)
    lf = MessageLines.of("GET /eol HTTP/1.1\nHost: x\n\n".to_slice, nil, decode: false)
    changed.call(crlf, lf).should be > 0
    changed.call(MessageLines.of(head, "x\r\n".to_slice, decode: false),
      MessageLines.of(head, "x\r\r\n".to_slice, decode: false)).should be > 0
  end

  # The mixed-endings digest is of the CR/LF bytes alone, so a content edit between two
  # mixed-ending messages is that one line's change, not that plus the note's.
  it "counts only the content line when two mixed-ending bodies differ in a token" do
    head = "HTTP/1.1 200 OK\r\n\r\n".to_slice
    a = MessageLines.of(head, "tok=A\r\nx\ny".to_slice, decode: false)
    b = MessageLines.of(head, "tok=B\r\nx\ny".to_slice, decode: false)
    a.last.should contain("mixed line endings")
    Gori::Repeater::Diff.change_count(Gori::Repeater::Diff.lines(a, b)).should eq(2)
  end

  it "says nothing about a section's ordinary or uniform line endings beyond their convention" do
    MessageLines.of("GET / HTTP/1.1\r\nHost: x\r\n\r\n".to_slice, "a\nb".to_slice, decode: false)
      .should eq(["GET / HTTP/1.1", "Host: x", "", "a", "b"])
    a = MessageLines.of("POST / HTTP/1.1\r\nHost: x\r\n\r\n".to_slice, "--b\r\nk: 1\r\n".to_slice, decode: false)
    b = MessageLines.of("POST / HTTP/1.1\r\nHost: y\r\n\r\n".to_slice, "--b\r\nk: 2\r\n".to_slice, decode: false)
    a.last.should eq("— body line endings are CRLF —")
    Gori::Repeater::Diff.change_count(Gori::Repeater::Diff.lines(a, b)).should eq(4)
  end

  it "splits as String#split does, whatever the bytes" do
    rng = Random.new(11)
    parts = ["a", "\n", "\r", "\r\n", "\xff", "\xe2\x82", "é", "\u{1F600}", "\0", " "]
    500.times do
      text = String.build { |io| rng.rand(12).times { io << parts.sample(rng) } }
      Gori::Repeater::MessageLines.bytes_to_lines(text.to_slice)
        .should eq text.scrub.split('\n').map(&.rstrip('\r'))
    end
  end

  it "stops at `limit` with a plain prefix, and carries the notes when the message fits" do
    head = "HTTP/1.1 200 OK\r\n\r\n".to_slice
    body = "a\r\nb\r\nc".to_slice
    all = Gori::Repeater::MessageLines.of(head, body, decode: false)
    all.last.should contain "line endings are CRLF"
    (1..4).each do |n|
      Gori::Repeater::MessageLines.of(head, body, decode: false, limit: n).should eq all.first(n)
    end
    Gori::Repeater::MessageLines.of(head, body, decode: false, limit: 5).should eq all
  end
end

describe "Message line boundaries" do
  it "checks for NUL exactly up to the binary sniff limit" do
    cap = MessageLines::BINARY_SNIFF_LIMIT
    within = ("x" * (cap - 1) + "\0").to_slice
    beyond = "x" * cap + "\0"
    MessageLines.of(nil, within, decode: false).last.should contain("binary body")
    MessageLines.of(nil, beyond.to_slice, decode: false).last.should eq(beyond)
  end

  it "keeps LF-only bodies quiet while retaining the head convention" do
    body = "α\n한글\n📝\n".to_slice
    rows = MessageLines.of("heading\n".to_slice, body, decode: false)
    rows.should eq(["heading", "", "α", "한글", "📝", "", "— head line endings are bare LF —"])
    rows[2, 3].map(&.size).should eq([1, 2, 1])
    MessageLines.of(nil, "x\ny\r".to_slice, decode: false).last.should contain("mixed line endings")
  end

  it "reports repaired source bytes even with a valid display substitute" do
    original = Bytes[0x61, 0xff, 0x0a]
    lines = MessageLines.of(nil, original, decode: false, body_text: "ok")
    lines.last.should contain("body is not valid UTF-8")
    lines = MessageLines.of(nil, "ok".to_slice, decode: false, body_text: String.new(original))
    lines.should eq(["", "a�", ""])
  end

  it "drops the repair and tail notes on a line limit" do
    rows = MessageLines.of("heading\r\n".to_slice, "a\xff\nlast".to_slice, decode: false, limit: 3, tail_note: "tail")
    rows.should eq(["heading", "", "a�"])
  end
end
