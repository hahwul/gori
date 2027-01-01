require "../../spec_helper"

include Gori::Proxy::Codec

# A small buffered window, or a reader without peek when the window is zero.
private class ChunkReader < IO
  def initialize(@source : IO::Memory, @window : Int32)
  end

  def peek : Bytes?
    return nil if @window == 0
    data = @source.peek
    data[0, Math.min(data.size, @window)]
  end

  def read(slice : Bytes) : Int32
    @source.read(slice)
  end

  def skip(bytes_count : Int) : Nil
    @source.skip(bytes_count)
  end

  def write(slice : Bytes) : Nil
    raise NotImplementedError.new("write")
  end
end

describe Gori::Proxy::Codec::CaptureBuffer do
  it "stores everything and stays untruncated under the cap" do
    cap = CaptureBuffer.new(16)
    cap.write("hello".to_slice)
    cap.write(" world".to_slice)
    cap.truncated?.should be_false
    cap.total.should eq(11)
    String.new(cap.to_slice).should eq("hello world")
  end

  it "stores at most `limit` bytes, flags truncation, and counts the TRUE total" do
    cap = CaptureBuffer.new(8)
    cap.write("abcdef".to_slice) # 6 stored
    cap.write("ghijkl".to_slice) # only "gh" fits; the rest is dropped
    cap.write("mno".to_slice)    # all dropped
    cap.truncated?.should be_true
    cap.total.should eq(15)                        # true wire size preserved
    String.new(cap.to_slice).should eq("abcdefgh") # stored bytes capped at 8
  end

  it "tees through Body.stream while bounding the capture (forward stays complete)" do
    body = "X" * 5000
    src = IO::Memory.new(body)
    dst = IO::Memory.new
    cap = CaptureBuffer.new(1000)
    Body.stream(src, dst, BodyFraming::Length, body.bytesize.to_i64, cap).should be_true
    dst.to_slice.size.should eq(5000) # forwarded byte-exact, not capped
    cap.to_slice.size.should eq(1000) # capture bounded
    cap.truncated?.should be_true
    cap.total.should eq(5000)
  end

  it "captures nothing (no backing store) for a bodyless message" do
    cap = CaptureBuffer.new(16)
    cap.total.should eq(0)
    cap.truncated?.should be_false
    cap.to_slice.size.should eq(0) # empty, never allocated
  end

  it "counts bytes past a zero limit without allocating a backing store" do
    cap = CaptureBuffer.new(0, Int64::MAX)
    cap.write(Bytes.empty)
    cap.truncated?.should be_false
    cap.write("abc".to_slice)
    cap.total.should eq(3)
    cap.truncated?.should be_true
    cap.to_slice.should be_empty
    cap.@mem.should be_nil
  end

  it "sizes an unknown first write to the actual bytes and keeps a full snapshot" do
    cap = CaptureBuffer.new(5000)
    cap.write(Bytes.new(5000, 42_u8))
    published = cap.to_slice
    cap.@mem.not_nil!.@capacity.should eq(5000)
    cap.write("more".to_slice)
    cap.to_slice.to_unsafe.should eq(published.to_unsafe)
    cap.total.should eq(5004)
    cap.truncated?.should be_true
  end

  it "is byte-exact whether or not a length hint presizes the store" do
    body = Bytes.new(300 * 1024) { |i| (i % 251).to_u8 } # exceeds PRESIZE_CAP so growth still runs
    hinted = CaptureBuffer.new(Body::CAPTURE_MAX, body.size.to_i64)
    plain = CaptureBuffer.new(Body::CAPTURE_MAX)
    hinted.write(body)
    plain.write(body)
    hinted.to_slice.should eq(body)
    plain.to_slice.should eq(plain.to_slice) # stable
    hinted.to_slice.should eq(plain.to_slice)
    hinted.truncated?.should be_false
  end

  it "an over-large length hint does not force an over-large allocation, still correct" do
    cap = CaptureBuffer.new(Body::CAPTURE_MAX, 8_i64 * 1024 * 1024) # lies: 8 MiB claimed
    cap.write("tiny".to_slice)
    String.new(cap.to_slice).should eq("tiny")
    cap.total.should eq(4)
  end

  describe "growth past the presize" do
    presize = CaptureBuffer::PRESIZE_CAP
    pattern = ->(n : Int32) { Bytes.new(n) { |i| (i % 251).to_u8 } }
    # Streamed in 64 KiB reads, the way the proxy tees a Content-Length body.
    tee = ->(cap : CaptureBuffer, body : Bytes) {
      src = IO::Memory.new(body, writable: false)
      Body.stream(src, IO::Memory.new, BodyFraming::Length, body.size.to_i64, cap).should be_true
    }
    capacity = ->(cap : CaptureBuffer) { cap.@mem.not_nil!.@capacity }

    [100 * 1024, presize - 1, presize, presize + 1, 1_500_000, Body::CAPTURE_MAX].each do |n|
      it "captures a #{n}-byte body with a true length byte-exact, in one right-sized block" do
        body = pattern.call(n)
        cap = CaptureBuffer.new(Body::CAPTURE_MAX, n.to_i64)
        tee.call(cap, body)
        cap.to_slice.should eq(body)
        cap.truncated?.should be_false
        cap.total.should eq(n)
        capacity.call(cap).should eq(n) # sized to the declared length, never a doubling past it
      end
    end

    it "a length that lies HIGH forces at most the capture limit, and only once bytes past the presize arrived" do
      body = pattern.call(presize + 10)
      cap = CaptureBuffer.new(Body::CAPTURE_MAX, 1_i64 << 40)
      cap.write(body[0, presize])
      capacity.call(cap).should eq(presize) # nothing past the presize yet: no jump
      cap.write(body[presize, 10])
      capacity.call(cap).should eq(Body::CAPTURE_MAX)
      cap.to_slice.should eq(body)
      cap.truncated?.should be_false
    end

    # The operator can raise the limit to GiBs; a peer that claims 1 TB and stalls just past the
    # presize must not reserve all of it.
    it "does not jump to a raised limit on a claim far past the bytes that arrived" do
      body = pattern.call(presize + 10)
      cap = CaptureBuffer.new(256 * 1024 * 1024, 1_i64 << 40)
      cap.write(body[0, presize])
      cap.write(body[presize, 10])
      capacity.call(cap).should be <= 2 * (presize + 10)
      cap.to_slice.should eq(body)
    end

    it "a length that lies LOW falls back to ordinary growth, byte-exact" do
      body = pattern.call(1_000_000)
      cap = CaptureBuffer.new(Body::CAPTURE_MAX, (presize + 1).to_i64)
      off = 0
      while off < body.size
        k = Math.min(65536, body.size - off)
        cap.write(body[off, k])
        off += k
      end
      cap.to_slice.should eq(body)
      cap.truncated?.should be_false
      cap.total.should eq(body.size)
    end

    it "truncates at the capture limit when the declared length is past it" do
      limit = 1024 * 1024
      body = pattern.call(1_500_000)
      cap = CaptureBuffer.new(limit, body.size.to_i64)
      tee.call(cap, body)
      cap.to_slice.should eq(body[0, limit])
      cap.truncated?.should be_true
      cap.total.should eq(body.size)
      capacity.call(cap).should eq(limit)
    end
  end

  it "keeps an already-returned slice stable across a later write (copy-on-write)" do
    cap = CaptureBuffer.new(64)
    cap.write("first".to_slice)
    published = cap.to_slice
    String.new(published).should eq("first")
    cap.write("-more".to_slice)                      # write after the read
    String.new(published).should eq("first")         # the handed-out slice is untouched
    String.new(cap.to_slice).should eq("first-more") # the live capture kept growing
  end
end

describe "Gori::Proxy::Codec::Body.read_complete" do
  it "reports complete for a fully-delivered Content-Length body" do
    src = IO::Memory.new("hello")
    bytes, complete = Body.read_complete(src, BodyFraming::Length, 5_i64)
    complete.should be_true
    String.new(bytes.not_nil!).should eq("hello")
  end

  it "reports INCOMPLETE for a Content-Length body cut short" do
    src = IO::Memory.new("hi") # only 2 of the framed 10 bytes
    bytes, complete = Body.read_complete(src, BodyFraming::Length, 10_i64)
    complete.should be_false
    String.new(bytes.not_nil!).should eq("hi") # captured what arrived
  end

  it "reports INCOMPLETE for a chunked body missing its 0-terminator" do
    src = IO::Memory.new("5\r\nhello\r\n") # one chunk, no terminating 0-chunk
    _, complete = Body.read_complete(src, BodyFraming::Chunked, 0_i64)
    complete.should be_false
  end

  it "reports COMPLETE for a chunked body with a bare-LF chunk-data terminator" do
    # The capture path (Repeater/Fuzz/Miner) dispatches through copy_chunked too, so the
    # bare-LF terminator fix reaches it: a lone-LF terminator must not truncate the capture
    # or read as "upstream closed". The captured bytes are the wire form, framing included.
    src = IO::Memory.new("5\r\nhello\n0\r\n\r\n")
    bytes, complete = Body.read_complete(src, BodyFraming::Chunked, 0_i64)
    complete.should be_true
    String.new(bytes.not_nil!).should eq("5\r\nhello\n0\r\n\r\n")
  end

  it "reports complete for a close-delimited body (EOF is the framing)" do
    src = IO::Memory.new("whatever")
    _, complete = Body.read_complete(src, BodyFraming::CloseDelimited, 0_i64)
    complete.should be_true
  end

  # C1: the capture-only read (Repeater/Fuzz/Miner) bounds the body at max_bytes so a
  # streaming or oversized origin can't OOM/hang the single-threaded caller.
  it "caps a close-delimited body at max_bytes and reports it INCOMPLETE (not a false EOF)" do
    src = IO::Memory.new("x" * 100)
    bytes, complete = Body.read_complete(src, BodyFraming::CloseDelimited, 0_i64, max_bytes: 10_i64)
    bytes.not_nil!.size.should eq(10)
    complete.should be_false # the cap surfaces as an IO::Sized EOF — must NOT read as the real end
  end

  it "caps a Content-Length body at max_bytes and reports INCOMPLETE" do
    src = IO::Memory.new("y" * 100)
    bytes, complete = Body.read_complete(src, BodyFraming::Length, 100_i64, max_bytes: 10_i64)
    bytes.not_nil!.size.should eq(10)
    complete.should be_false
  end

  it "does not cap when max_bytes is unset (proxy forward path stays byte-exact/uncapped)" do
    src = IO::Memory.new("z" * 100)
    bytes, complete = Body.read_complete(src, BodyFraming::CloseDelimited, 0_i64)
    bytes.not_nil!.size.should eq(100)
    complete.should be_true
  end

  it "reports complete with a nil body for None framing" do
    bytes, complete = Body.read_complete(IO::Memory.new(""), BodyFraming::None, 0_i64)
    bytes.should be_nil
    complete.should be_true
  end
end

describe Gori::Proxy::Codec::Body do
  describe "framing detection" do
    it "detects Content-Length on a request" do
      req = Http1.parse_request_head("POST / HTTP/1.1\r\nContent-Length: 5\r\n\r\n".to_slice)
      Body.request_framing(req).should eq({BodyFraming::Length, 5_i64})
    end

    it "detects chunked on a request" do
      req = Http1.parse_request_head("POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n".to_slice)
      Body.request_framing(req).should eq({BodyFraming::Chunked, 0_i64})
    end

    it "treats a bare GET as having no body" do
      req = Http1.parse_request_head("GET / HTTP/1.1\r\nHost: a\r\n\r\n".to_slice)
      Body.request_framing(req).should eq({BodyFraming::None, 0_i64})
    end

    it "treats 204/304/HEAD responses as bodiless" do
      r204 = Http1.parse_response_head("HTTP/1.1 204 No Content\r\n\r\n".to_slice)
      Body.response_framing(r204, "GET").should eq({BodyFraming::None, 0_i64})

      ok = Http1.parse_response_head("HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\n".to_slice)
      Body.response_framing(ok, "HEAD").should eq({BodyFraming::None, 0_i64})
    end

    it "frames lowercase extension methods as ordinary responses" do
      ok = Http1.parse_response_head("HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\n".to_slice)
      Body.response_framing(ok, "head").should eq({BodyFraming::Length, 4_i64})
      Body.response_framing(ok, "connect").should eq({BodyFraming::Length, 4_i64})
    end

    it "uses explicit framing for a malformed status instead of assuming a bodyless status" do
      # A lenient client reads the leading digits, `2` here: a bodied status, so nobody disagrees.
      malformed = Http1.parse_response_head(
        "HTTP/1.1 2x04 Odd\r\nContent-Length: 4\r\n\r\n".to_slice)
      Body.response_framing(malformed, "GET").should eq({BodyFraming::Length, 4_i64})
      no_code = Http1.parse_response_head("HTTP/1.1 OK\r\nContent-Length: 4\r\n\r\n".to_slice)
      Body.response_framing(no_code, "GET").should eq({BodyFraming::Length, 4_i64})
    end

    it "frames a malformed status line a lenient client reads as a 204 or 304 as that client does" do
      # Each is a 204/304 to a browser (leading digits after any SP/HTAB run, version token in
      # any case) and a malformed, bodied response to the strict parse. Framed to the close, the
      # origin's later bytes would answer the client's next request, so it ends at its head and
      # `lenient_framing?` has the connections closed behind it.
      ["HTTP/1.1  204 No Content\r\n\r\n", "http/1.1 204 No Content\r\n\r\n",
       "HTTP/1.1 204\tNo Content\r\n\r\n", "HTTP/1.1 0204 No Content\r\n\r\n",
       "HTTP/1.1\t204 No Content\r\n\r\n", "HTTP/1.1 204x Odd\r\nContent-Length: 4\r\n\r\n",
       "HTTP/1.1  304 Not Modified\r\n\r\n", "\r\nHTTP/1.1 204 No Content\r\n\r\n"].each do |head|
        resp = Http1.parse_response_head(head.to_slice)
        resp.malformed?.should be_true
        Body.response_framing(resp, "GET").should eq({BodyFraming::None, 0_i64})
        Body.lenient_framing?(resp).should be_true
      end
    end

    it "refuses a malformed status line a lenient client reads as an interim 1xx" do
      # That client waits for another head on the same exchange; nothing ends at this one.
      ["HTTP/1.1  100 Continue\r\n\r\n", "http/1.1 103 Early Hints\r\n\r\n",
       "HTTP/1.1  101 Switching Protocols\r\n\r\n"].each do |head|
        resp = Http1.parse_response_head(head.to_slice)
        resp.malformed?.should be_true
        expect_raises(Gori::Error, /ambiguous status line/) { Body.response_framing(resp, "GET") }
      end
    end

    it "frames the junk-before-version spellings Chrome reads as a bodyless 204 as bodyless" do
      # Measured with headless Chrome: it reused the socket after each of these.
      [" HTTP/1.1 ", "\tHTTP/1.1 ", "X HTTP/1.1 ", "XXXXHTTP/1.1 ", "\r\nHTTP/1.1 "].each do |prefix|
        resp = Http1.parse_response_head("#{prefix}204 No Content\r\n\r\n".to_slice)
        resp.malformed?.should be_true
        Body.response_framing(resp, "GET").should eq({BodyFraming::None, 0_i64})
        Body.lenient_framing?(resp).should be_true
        # The same spelling with a bodied status is framed by its length, as Chrome frames it,
        # and nobody reads that one differently.
        bodied = Http1.parse_response_head("#{prefix}200 OK\r\nContent-Length: 4\r\n\r\n".to_slice)
        Body.response_framing(bodied, "GET").should eq({BodyFraming::Length, 4_i64})
        Body.lenient_framing?(bodied).should be_false
      end
      bodied = Http1.parse_response_head("HTTP/1.1 200x Odd\r\nContent-Length: 4\r\n\r\n".to_slice)
      Body.response_framing(bodied, "GET").should eq({BodyFraming::Length, 4_i64})
    end

    it "leaves a malformed bodyless-looking status alone where the method already ends the body" do
      resp = Http1.parse_response_head("HTTP/1.1  204 No Content\r\n\r\n".to_slice)
      Body.response_framing(resp, "HEAD").should eq({BodyFraming::None, 0_i64})
    end

    it "treats a 2xx CONNECT response as bodyless but frames a non-2xx CONNECT entity" do
      # RFC 7230 §3.3.3 / RFC 9112 §6.3: only a successful CONNECT is bodyless.
      ok = Http1.parse_response_head("HTTP/1.1 200 Connection Established\r\n\r\n".to_slice)
      Body.response_framing(ok, "CONNECT").should eq({BodyFraming::None, 0_i64})

      auth = Http1.parse_response_head(
        "HTTP/1.1 407 Proxy Authentication Required\r\nContent-Length: 12\r\n\r\n".to_slice)
      Body.response_framing(auth, "CONNECT").should eq({BodyFraming::Length, 12_i64})

      err = Http1.parse_response_head(
        "HTTP/1.1 502 Bad Gateway\r\nContent-Type: text/plain\r\n\r\n".to_slice)
      Body.response_framing(err, "CONNECT").should eq({BodyFraming::CloseDelimited, 0_i64})
    end

    it "falls back to close-delimited when a response has neither CL nor chunked" do
      resp = Http1.parse_response_head("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\n".to_slice)
      Body.response_framing(resp, "GET").should eq({BodyFraming::CloseDelimited, 0_i64})
    end

    it "rejects conflicting Content-Length values (request smuggling)" do
      req = Http1.parse_request_head("POST / HTTP/1.1\r\nContent-Length: 5\r\nContent-Length: 6\r\n\r\n".to_slice)
      expect_raises(Gori::Error) { Body.request_framing(req) }
    end

    it "collapses repeated identical Content-Length" do
      req = Http1.parse_request_head("POST / HTTP/1.1\r\nContent-Length: 5\r\nContent-Length: 5\r\n\r\n".to_slice)
      Body.request_framing(req).should eq({BodyFraming::Length, 5_i64})
    end

    it "rejects a negative Content-Length" do
      req = Http1.parse_request_head("POST / HTTP/1.1\r\nContent-Length: -5\r\n\r\n".to_slice)
      expect_raises(Gori::Error) { Body.request_framing(req) }
    end

    it "rejects a Content-Length with a leading + sign (CL desync)" do
      # RFC 7230 §3.3.3: Content-Length is 1*DIGIT. `+5` must be rejected (not framed as 5)
      # — a stricter downstream peer would interpret it differently, a smuggling primitive.
      req = Http1.parse_request_head("POST / HTTP/1.1\r\nContent-Length: +5\r\n\r\n".to_slice)
      expect_raises(Gori::Error) { Body.request_framing(req) }
    end

    # `content_length` answers the conformant single-digit-run header off the value's bytes and
    # defers every other spelling to the strict path (the original implementation). The split is
    # only safe while the two agree, and a disagreement here IS a CL desync — so the corpus
    # below walks the boundary: what the fast path answers, and what it must hand over.
    it "frames or refuses every Content-Length spelling the same way the strict parse does" do
      framed = {
        "0"                   => 0_i64,
        "5"                   => 5_i64,
        "007"                 => 7_i64,                   # leading zeros are still 1*DIGIT
        "999999999999999999"  => 999999999999999999_i64,  # 18 digits: the fast path's own ceiling
        "1000000000000000000" => 1000000000000000000_i64, # 19 digits, in range — strict parses it
        "5, 5"                => 5_i64,                   # a comma list of identical values collapses
      }
      framed.each do |value, expected|
        req = Http1.parse_request_head("POST / HTTP/1.1\r\nContent-Length: #{value}\r\n\r\n".to_slice)
        Body.request_framing(req).should eq({BodyFraming::Length, expected})
      end

      # Not a length at all: no token survives, so the message is body-less exactly as before.
      empty = Http1.parse_request_head("POST / HTTP/1.1\r\nContent-Length:\r\n\r\n".to_slice)
      Body.request_framing(empty).should eq({BodyFraming::None, 0_i64})

      ["5, 6",                   # conflicting values in one field line
       "9999999999999999999999", # 22 digits: past Int64, and the fast path must not wrap it
       "5x", "0x10", " 5 5",     # non-digits anywhere in the token
       "1_000"].each do |value|
        req = Http1.parse_request_head("POST / HTTP/1.1\r\nContent-Length: #{value}\r\n\r\n".to_slice)
        expect_raises(Gori::Error) { Body.request_framing(req) }
      end
    end

    it "tracks the last nonempty coding across lines, including Unicode whitespace" do
      lines = "Transfer-Encoding: gzip, ,\r\nTransfer-Encoding: \u00a0ChUnKeD,\r\nTransfer-Encoding: , \r\n"
      raw = "HTTP/1.1 200 OK\r\n#{lines}"
      response = Http1.parse_response_head((raw + "\r\n").to_slice)
      Body.response_framing(response, "GET").should eq({BodyFraming::Chunked, 0_i64})
      {"chunked", "identity"}.each do |coding|
        extra = Http1.parse_response_head((raw + "Transfer-Encoding: #{coding}\r\n\r\n").to_slice)
        expect_raises(Gori::Error, /not final/) { Body.response_framing(extra, "GET") }
      end
    end

    it "rejects Transfer-Encoding + Content-Length coexistence (CL.TE/TE.CL smuggling)" do
      req = Http1.parse_request_head("POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\nContent-Length: 5\r\n\r\n".to_slice)
      expect_raises(Gori::Error) { Body.request_framing(req) }
    end

    it "rejects a non-final chunked transfer-coding (TE obfuscation desync)" do
      req = Http1.parse_request_head("POST / HTTP/1.1\r\nTransfer-Encoding: chunked, gzip\r\n\r\n".to_slice)
      expect_raises(Gori::Error) { Body.request_framing(req) }
    end

    it "accepts chunked as the final transfer-coding after another" do
      req = Http1.parse_request_head("POST / HTTP/1.1\r\nTransfer-Encoding: gzip, chunked\r\n\r\n".to_slice)
      Body.request_framing(req).should eq({BodyFraming::Chunked, 0_i64})
    end

    it "rejects a request with a non-chunked Transfer-Encoding (unframeable → TE desync)" do
      # `Transfer-Encoding: gzip` (final coding not chunked) has no reliable body length.
      # A bare fall-through to None would strand the body as the next pipelined request.
      req = Http1.parse_request_head("POST / HTTP/1.1\r\nTransfer-Encoding: gzip\r\n\r\n".to_slice)
      expect_raises(Gori::Error) { Body.request_framing(req) }
    end

    it "rejects a non-chunked TE request even with a Content-Length (no CL fallback)" do
      # TE outranks CL (RFC 7230 §3.3.3); a non-chunked TE must not silently be framed by CL.
      req = Http1.parse_request_head("POST / HTTP/1.1\r\nTransfer-Encoding: gzip\r\nContent-Length: 5\r\n\r\n".to_slice)
      expect_raises(Gori::Error) { Body.request_framing(req) }
    end

    it "rejects a request with whitespace before a header colon (TE hidden from framing → smuggling)" do
      # `Transfer-Encoding : chunked` (space before colon) is invisible to the exact-match TE
      # lookup, so the proxy would frame by CL and forward the head to a lenient backend that
      # reads chunked — a CL.TE desync. Reject it like an explicit CL+TE conflict.
      req = Http1.parse_request_head(
        "POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\nTransfer-Encoding : chunked\r\n\r\n".to_slice)
      expect_raises(Gori::Error) { Body.request_framing(req) }
    end

    it "rejects a request using an obs-fold header continuation line" do
      # An obs-folded `Transfer-Encoding:\r\n chunked` hides the value from the framing lookup
      # while a lenient backend unfolds it — RFC 7230 §3.2.4 forbids obs-fold in requests.
      req = Http1.parse_request_head(
        "POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\nTransfer-Encoding:\r\n chunked\r\n\r\n".to_slice)
      expect_raises(Gori::Error) { Body.request_framing(req) }
    end

    it "accepts an ordinary request whose header value contains a colon or spaces" do
      # The rejection targets whitespace BEFORE the colon / obs-fold only — a normal header
      # (colon in the value, spaces after the colon) must still frame cleanly.
      req = Http1.parse_request_head(
        "GET / HTTP/1.1\r\nHost: example.com:443\r\nUser-Agent: Mozilla/5.0 (X)\r\n\r\n".to_slice)
      Body.request_framing(req).should eq({BodyFraming::None, 0_i64})
      Http1.obfuscated_header?("GET / HTTP/1.1\r\nHost: example.com:443\r\n\r\n".to_slice).should be_false
      Http1.obfuscated_header?("GET / HTTP/1.1\r\nX : y\r\n\r\n".to_slice).should be_true
    end

    it "rejects a bare LF used to hide a header from the CRLF-only framing scan" do
      # `Foo: bar\nTransfer-Encoding: chunked` folds into one header for the CRLF-only
      # parser, but an LF-lenient backend still reads the hidden TE — a smuggling vector.
      Http1.obfuscated_header?(
        "GET / HTTP/1.1\r\nHost: h\r\nFoo: bar\nTransfer-Encoding: chunked\r\n\r\n".to_slice).should be_true
      req = Http1.parse_request_head(
        "POST / HTTP/1.1\r\nHost: h\r\nFoo: bar\nTransfer-Encoding: chunked\r\n\r\n".to_slice)
      expect_raises(Gori::Error) { Body.request_framing(req) }
    end

    it "rejects a bare CR used to hide a header from the CRLF-only framing scan" do
      # The mirror of the bare-LF case: index_crlf/parse_headers only break on the 2-byte
      # CRLF, so a lone CR leaves the smuggled TE inside the previous field-value — while a
      # recipient that ends a line on a lone CR reads it. CL says 0, the hidden TE says
      # chunked: a CL.TE desync.
      Http1.obfuscated_header?(
        "GET / HTTP/1.1\r\nHost: h\r\nFoo: bar\rTransfer-Encoding: chunked\r\n\r\n".to_slice).should be_true
      req = Http1.parse_request_head(
        "POST / HTTP/1.1\r\nHost: h\r\nContent-Length: 0\r\nFoo: bar\rTransfer-Encoding: chunked\r\n\r\n".to_slice)
      expect_raises(Gori::Error) { Body.request_framing(req) }
    end

    it "treats a trailing bare CR as obfuscated (a real head always ends CRLFCRLF)" do
      Http1.obfuscated_header?("GET / HTTP/1.1\r\nHost: h\r".to_slice).should be_true
    end

    it "rejects a response whose framing header a bare LF/CR hides from the strict parse" do
      # gori would frame by Content-Length: 0 and read the next response off a reused
      # upstream, while an LF-lenient browser reads the hidden chunked body — so the bytes
      # gori calls "the next response" are the bytes the browser renders as this one.
      ["\n", "\r"].each do |sep| # %w[] would not process the escapes
        head = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nX-Foo: bar#{sep}Transfer-Encoding: chunked\r\n\r\n"
        resp = Http1.parse_response_head(head.to_slice)
        Http1.framing_ambiguous?(resp.raw_head, resp.headers).should be_true
        expect_raises(Gori::Error) { Body.response_framing(resp, "GET") }
      end
    end

    it "rejects an obs-folded response Content-Length (strict sees empty, a client sees the value)" do
      resp = Http1.parse_response_head("HTTP/1.1 200 OK\r\nContent-Length:\r\n 5\r\n\r\n".to_slice)
      expect_raises(Gori::Error) { Body.response_framing(resp, "GET") }
    end

    it "rejects a response with whitespace before the Transfer-Encoding colon" do
      # `Transfer-Encoding : chunked` misses the exact-match TE lookup, so gori frames by
      # CL while a whitespace-tolerant client reads chunked.
      resp = Http1.parse_response_head(
        "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nTransfer-Encoding : chunked\r\n\r\n".to_slice)
      expect_raises(Gori::Error) { Body.response_framing(resp, "GET") }
    end

    it "checks response framing ambiguity even on bodyless statuses and HEAD" do
      # The bodyless short-circuits (HEAD/CONNECT, 1xx/204/304) must not route around the
      # ambiguity check — the client, not gori, decides what it reads next.
      head = "HTTP/1.1 204 No Content\r\nContent-Length: 0\r\nX-Foo: bar\nTransfer-Encoding: chunked\r\n\r\n"
      resp = Http1.parse_response_head(head.to_slice)
      expect_raises(Gori::Error) { Body.response_framing(resp, "GET") }
      ok = Http1.parse_response_head("HTTP/1.1 200 OK\r\nContent-Length: 42\r\n\r\n".to_slice)
      Body.response_framing(ok, "HEAD").should eq({BodyFraming::None, 0_i64})
    end

    it "lets a sloppy-but-unambiguous response through (obfuscation off the framing headers)" do
      # An origin that bare-LFs or obs-folds a header which CANNOT move the body boundary is
      # sloppy, not dangerous — and embedded/legacy targets like this are exactly what a
      # pentester points gori at, so these must still load rather than 502. Both parses agree
      # on Content-Length, so there is nothing to desync.
      bare_lf = Http1.parse_response_head(
        "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nX-Foo: a\nX-Bar: b\r\n\r\n".to_slice)
      Http1.framing_ambiguous?(bare_lf.raw_head, bare_lf.headers).should be_false
      Body.response_framing(bare_lf, "GET").should eq({BodyFraming::Length, 5_i64})

      folded = Http1.parse_response_head(
        "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nX-Foo: bar\r\n continued\r\n\r\n".to_slice)
      Body.response_framing(folded, "GET").should eq({BodyFraming::Length, 5_i64})
    end

    # A head that ENDS on a bare-LF blank line is framed off its LF reading (RFC 9112 §2.2): a
    # CRLF-only recipient never ends it, so the parties that can disagree are LF-lenient ones.
    it "frames a clean bare-LF-terminated response by the headers its LF reading finds" do
      lf = Http1.parse_response_head("HTTP/1.1 200 OK\nContent-Length: 5\nContent-Type: text/plain\n\n".to_slice)
      Http1.framing_ambiguous?(lf.raw_head, lf.headers).should be_false
      Body.response_framing(lf, "GET").should eq({BodyFraming::Length, 5_i64})
      chunked = Http1.parse_response_head("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\n".to_slice)
      Body.response_framing(chunked, "GET").should eq({BodyFraming::Chunked, 0_i64})
      bare = Http1.parse_response_head("HTTP/1.1 200 OK\nContent-Type: text/plain\n\n".to_slice)
      Body.response_framing(bare, "GET").should eq({BodyFraming::CloseDelimited, 0_i64})
    end

    it "still refuses a bare-LF-terminated response whose framing two lenient readers split on" do
      # A lone CR hiding Transfer-Encoding, whitespace before the colon, and an obs-folded
      # Content-Length: the LF reading and a CR/fold/whitespace-lenient one disagree on CL/TE.
      ["HTTP/1.1 200 OK\nContent-Length: 0\nX-Foo: bar\rTransfer-Encoding: chunked\n\n",
       "HTTP/1.1 200 OK\nContent-Length: 0\nTransfer-Encoding : chunked\n\n",
       "HTTP/1.1 200 OK\nContent-Length:\n 5\n\n"].each do |head|
        resp = Http1.parse_response_head(head.to_slice)
        Http1.framing_ambiguous?(resp.raw_head, resp.headers).should be_true
        expect_raises(Gori::Error) { Body.response_framing(resp, "GET") }
      end
    end

    it "rejects a CRLFCRLF head a lenient recipient ends early, once it declares a body" do
      # Both views read Content-Length: 5, but a lenient client ends the head at `\n\r\n` and
      # frames five different bytes as the body.
      resp = Http1.parse_response_head("HTTP/1.1 200 OK\r\nContent-Length: 5\n\r\nX: y\r\n\r\n".to_slice)
      Http1.framing_ambiguous?(resp.raw_head, resp.headers).should be_true
      expect_raises(Gori::Error) { Body.response_framing(resp, "GET") }
      zero = Http1.parse_response_head("HTTP/1.1 200 OK\r\nContent-Length: 0\n\r\nX: y\r\n\r\n".to_slice)
      Http1.framing_ambiguous?(zero.raw_head, zero.headers).should be_false
    end

    it "leaves an ordinary clean response untouched by the ambiguity check" do
      resp = Http1.parse_response_head(
        "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nTransfer-Encoding: chunked\r\n\r\n".to_slice)
      Http1.framing_ambiguous?(resp.raw_head, resp.headers).should be_false
      Body.response_framing(resp, "GET").should eq({BodyFraming::Chunked, 0_i64})
    end

    it "leaves a response with a non-chunked Transfer-Encoding as close-delimited (not rejected)" do
      # Responses may legitimately be close-delimited under a non-chunked TE — only the
      # request path (which must know the body boundary to keep-alive) rejects.
      resp = Http1.parse_response_head("HTTP/1.1 200 OK\r\nTransfer-Encoding: gzip\r\n\r\n".to_slice)
      Body.response_framing(resp, "GET").should eq({BodyFraming::CloseDelimited, 0_i64})
    end

    it "frames a response with a non-chunked TE AND a Content-Length by the length" do
      # RFC 9112 §6.3 reads it to the close (TE outranks CL), while browsers and curl frame it
      # by the length and reuse the connection: read to the close, the bytes after it would
      # answer their next request. So it is framed as they frame it, and flagged so that both
      # connections close behind it.
      ["identity", "gzip", "gzip, deflate"].each do |coding|
        resp = Http1.parse_response_head(
          "HTTP/1.1 200 OK\r\nTransfer-Encoding: #{coding}\r\nContent-Length: 3\r\n\r\n".to_slice)
        Body.response_framing(resp, "GET").should eq({BodyFraming::Length, 3_i64})
        Body.lenient_framing?(resp).should be_true
      end
    end

    it "still refuses a non-chunked TE beside a Content-Length it cannot read" do
      resp = Http1.parse_response_head(
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: gzip\r\nContent-Length: 3\r\nContent-Length: 4\r\n\r\n".to_slice)
      expect_raises(Gori::Error) { Body.response_framing(resp, "GET") }
    end
  end

  describe ".lenient_framing?" do
    it "is false for every head both readings frame alike" do
      ["HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\n",
       "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n",
       "HTTP/1.1 200 OK\r\nTransfer-Encoding: gzip\r\n\r\n",
       "HTTP/1.1 200 OK\r\nTransfer-Encoding: gzip, chunked\r\nContent-Length: 3\r\n\r\n",
       "HTTP/1.1 200 OK\r\nTransfer-Encoding: \r\nContent-Length: 3\r\n\r\n",
       "HTTP/1.1 204 No Content\r\n\r\n",
       "HTTP/1.1  200 OK\r\nContent-Length: 3\r\n\r\n",
       "HTTP/1.1 OK\r\nContent-Length: 3\r\n\r\n"].each do |head|
        Body.lenient_framing?(Http1.parse_response_head(head.to_slice)).should be_false
      end
    end

    it "is true for a malformed status line beside a non-chunked TE and a Content-Length" do
      # The length frames this one too, so the connections have to close behind it as well.
      resp = Http1.parse_response_head(
        "HTTP/1.1  200 OK\r\nTransfer-Encoding: gzip\r\nContent-Length: 5\r\n\r\n".to_slice)
      resp.malformed?.should be_true
      Body.response_framing(resp, "GET").should eq({BodyFraming::Length, 5_i64})
      Body.lenient_framing?(resp).should be_true
    end

    it "is false, not a raise, for a chunked coding that is not final" do
      resp = Http1.parse_response_head(
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked, gzip\r\nContent-Length: 3\r\n\r\n".to_slice)
      Body.lenient_framing?(resp).should be_false
    end
  end

  describe ".stream" do
    it "copies split lines and trailers with or without peek, stopping exactly at the final LF" do
      body = "1;flag\r\na\r\n2\nbc\n0\r\nX: end\r\n\r\n"
      (0..body.bytesize).each do |window|
        src = IO::Memory.new(body + "NEXT")
        dst = IO::Memory.new
        tee = IO::Memory.new
        Body.stream(ChunkReader.new(src, window), dst, BodyFraming::Chunked, 0_i64, tee).should be_true
        {dst.to_s, tee.to_s, src.gets_to_end}.should eq({body, body, "NEXT"})
      end
    end

    it "keeps chunk lines within a sized reader and leaves the next message untouched" do
      body = "2;ext=yes\r\nab\r\n0\r\nX: hi\r\n\r\n"
      (0..body.bytesize).each do |limit|
        src = IO::Memory.new(body + "NEXT")
        wire, _ = Body.read_complete(src, BodyFraming::Chunked, 0_i64, limit.to_i64)
        src.pos.should eq(limit)
        wire.should eq(body.to_slice) if limit == body.bytesize
      end
    end

    it "does not touch the source for an empty fixed-length body" do
      src = IO::Memory.new("NEXT")
      dst = IO::Memory.new
      Body.stream(src, dst, BodyFraming::Length, 0_i64, DiscardIO.new).should be_true
      src.pos.should eq(0)
      dst.bytesize.should eq(0)
    end

    it "aborts a chunked body on a malformed chunk size (no fabricated terminator → desync)" do
      src = IO::Memory.new("zz\r\ndata") # "zz" is not valid hex
      dst = IO::Memory.new
      Body.stream(src, dst, BodyFraming::Chunked, 0_i64, IO::Memory.new).should be_false
    end

    it "aborts a chunked body whose size line overruns the cap without an LF (desync)" do
      # A chunk-size line of >MAX_LINE_BYTES hex digits and no terminating LF: read_crlf_line
      # caps at 64 KiB and used to hand the partial to parse_chunk_size, which read an all-'0'
      # prefix as a 0-length terminating chunk — completing the body while the line remainder
      # stayed on the wire to misframe the next keep-alive message. An unterminated size line
      # must abort (→ close) instead.
      src = IO::Memory.new("#{"0" * (65 * 1024)}\r\n\r\nNEXT")
      dst = IO::Memory.new
      Body.stream(src, dst, BodyFraming::Chunked, 0_i64, IO::Memory.new).should be_false
    end

    it "copies a Content-Length body byte-exact to both dst and tee" do
      src = IO::Memory.new("hello world!!") # 13 bytes, but only 5 are the body
      dst = IO::Memory.new
      tee = IO::Memory.new

      Body.stream(src, dst, BodyFraming::Length, 5_i64, tee)

      dst.to_s.should eq("hello")
      tee.to_s.should eq("hello")
      src.gets_to_end.should eq(" world!!") # remainder left for the next read
    end

    it "passes chunked bodies through preserving wire framing (P7), and stops at terminator" do
      wire = "4\r\nWiki\r\n5\r\npedia\r\n0\r\n\r\nNEXT"
      src = IO::Memory.new(wire)
      dst = IO::Memory.new
      tee = IO::Memory.new

      Body.stream(src, dst, BodyFraming::Chunked, 0_i64, tee)

      expected = "4\r\nWiki\r\n5\r\npedia\r\n0\r\n\r\n"
      dst.to_s.should eq(expected) # exact chunk framing preserved
      tee.to_s.should eq(expected)
      src.gets_to_end.should eq("NEXT") # next request not consumed
    end

    it "forwards a real chunked trailer and stops at the blank line" do
      wire = "0\r\nX-Checksum: abc\r\n\r\nNEXT"
      src = IO::Memory.new(wire)
      dst = IO::Memory.new
      Body.stream(src, dst, BodyFraming::Chunked, 0_i64, IO::Memory.new).should be_true
      dst.to_s.should eq("0\r\nX-Checksum: abc\r\n\r\n") # trailer preserved, blank line ends it
      src.gets_to_end.should eq("NEXT")
    end

    it "does NOT mistake a 1-char bare-LF trailer line for the terminating blank line (keep-alive desync)" do
      # "A\n" is 2 bytes like "\r\n" but is NOT blank — a size-only blank check used
      # to stop here, leaving the REAL blank line on the wire to desync the next
      # keep-alive request. Must consume through the real blank line instead.
      wire = "0\r\nA\n\r\nNEXT"
      src = IO::Memory.new(wire)
      dst = IO::Memory.new
      Body.stream(src, dst, BodyFraming::Chunked, 0_i64, IO::Memory.new).should be_true
      dst.to_s.should eq("0\r\nA\n\r\n") # forwarded through the genuine blank line
      src.gets_to_end.should eq("NEXT")  # next message starts clean — no orphaned CRLF
    end

    it "reads a bare-LF chunk-data terminator without eating the next size line (no desync)" do
      # Non-conformant lone-LF terminators after the chunk DATA. The old blind read_exact(src, 2)
      # assumed a 2-byte CRLF, so on a bare LF it swallowed the LF PLUS the first byte of the
      # NEXT chunk-size line ("\n6" here) → the next read parsed "\n" as a size line, failed, and
      # returned false: a truncated forward + a false "upstream closed". CRLF size lines isolate
      # the fix to the data terminator (:441). The body must forward byte-exact and complete.
      wire = "5\r\nHELLO\n6\r\n WORLD\n0\r\n\r\nNEXT"
      src = IO::Memory.new(wire)
      dst = IO::Memory.new
      tee = IO::Memory.new
      Body.stream(src, dst, BodyFraming::Chunked, 0_i64, tee).should be_true
      expected = "5\r\nHELLO\n6\r\n WORLD\n0\r\n\r\n"
      dst.to_s.should eq(expected) # forwarded byte-exact through the bare-LF terminators
      tee.to_s.should eq(expected)
      src.gets_to_end.should eq("NEXT") # next keep-alive message left intact — the desync proof
    end

    it "forwards a fully bare-LF chunked body byte-exact and complete" do
      # Every delimiter is a lone LF (both size lines and data terminators). parse_chunk_size
      # strips the size line's LF and read_crlf_line reads each 1-byte data terminator, so the
      # whole body streams through unchanged and completes — matching the random-access
      # de-chunker's bare-LF case (content_decode.cr scan_chunks).
      wire = "5\nHELLO\n6\n WORLD\n0\n\nNEXT"
      src = IO::Memory.new(wire)
      dst = IO::Memory.new
      Body.stream(src, dst, BodyFraming::Chunked, 0_i64, IO::Memory.new).should be_true
      dst.to_s.should eq("5\nHELLO\n6\n WORLD\n0\n\n")
      src.gets_to_end.should eq("NEXT")
    end

    it "aborts a chunked body whose trailer section overruns the cap (memory/CPU DoS guard)" do
      # terminating 0-chunk, then an unbounded trailer that never sends the blank line
      src = IO::Memory.new("0\r\n#{"a" * (300 * 1024)}")
      dst = IO::Memory.new
      Body.stream(src, dst, BodyFraming::Chunked, 0_i64, IO::Memory.new).should be_false
    end

    it "copies a close-delimited body until EOF" do
      src = IO::Memory.new("streamed-to-the-end")
      dst = IO::Memory.new
      tee = IO::Memory.new

      Body.stream(src, dst, BodyFraming::CloseDelimited, 0_i64, tee)

      dst.to_s.should eq("streamed-to-the-end")
      tee.to_s.should eq("streamed-to-the-end")
    end

    it "tolerates premature EOF on a Content-Length body (captures what arrived)" do
      src = IO::Memory.new("abc") # claims 10 but only 3 arrive
      dst = IO::Memory.new
      tee = IO::Memory.new

      Body.stream(src, dst, BodyFraming::Length, 10_i64, tee)

      tee.to_s.should eq("abc")
    end
  end
end

describe "Body.stream reused buffers (perf: per-connection copy buffer + chunked size-line scratch)" do
  it "streams two sequential bodies through ONE shared copy buffer byte-exactly" do
    # The connection-lifetime buffer ClientConn threads in is reused across the request body
    # then the response body; they run sequentially, so reuse must not corrupt either.
    buf = Bytes.new(Body::BUFSIZE)
    a = "A" * 200_000 # larger than BUFSIZE → multiple copy iterations
    src_a, dst_a, tee_a = IO::Memory.new(a), IO::Memory.new, IO::Memory.new
    Body.stream(src_a, dst_a, BodyFraming::Length, a.bytesize.to_i64, tee_a, buf).should be_true
    b = "B" * 130_000
    src_b, dst_b, tee_b = IO::Memory.new(b), IO::Memory.new, IO::Memory.new
    Body.stream(src_b, dst_b, BodyFraming::Length, b.bytesize.to_i64, tee_b, buf).should be_true
    dst_a.to_s.should eq(a); tee_a.to_s.should eq(a)
    dst_b.to_s.should eq(b); tee_b.to_s.should eq(b)
  end

  it "forwards a MANY-chunk body byte-exactly with the reused size-line scratch + copy buffer" do
    wire = String.build do |s|
      500.times { s << "5\r\nhello\r\n" } # 500 size-line reads share one scratch IO::Memory
      s << "0\r\nX-Sum: z\r\n\r\nNEXT"
    end
    src, dst, tee = IO::Memory.new(wire), IO::Memory.new, IO::Memory.new
    Body.stream(src, dst, BodyFraming::Chunked, 0_i64, tee, Bytes.new(Body::BUFSIZE)).should be_true
    expected = wire[0, wire.size - "NEXT".size]
    dst.to_s.should eq(expected) # wire form forwarded byte-exact (framing + trailer intact)
    tee.to_s.should eq(expected)
    src.gets_to_end.should eq("NEXT") # next keep-alive message not consumed
  end
end

# `parse_chunk_size` answers a bare hex size + CRLF/LF from the bytes and hands every other
# line to the strict reader. It must never disagree with that reader: a line the strict one
# refuses stays refused, and nothing it would parse one way is parsed another (P7).
describe "Body.parse_chunk_size byte fast path" do
  it "agrees with the strict reader on a hostile corpus" do
    corpus = [
      "0\r\n", "5\r\n", "5\n", "5", "5\r", "a\r\n", "A\r\n", "1f40\r\n", "1F40\n", "00005\r\n",
      "fffffffffffffff\r\n", "FFFFFFFFFFFFFFF\n", "0000000000000005\r\n", "7fffffffffffffff\r\n",
      "8000000000000000\r\n", "ffffffffffffffff\r\n", "000000000000000000000001\r\n",
      "5;ext\r\n", "5;name=value\r\n", "5 ;ext\r\n", "5; ext\r\n", ";ext\r\n", "5;\r\n",
      " 5\r\n", "5 \r\n", "\t5\r\n", "5\t\r\n", "5 5\r\n", "+5\r\n", "-5\r\n", "-0\r\n",
      "0x5\r\n", "0X5\r\n", "5_0\r\n", "g\r\n", "5g\r\n", "", "\r\n", "\n", "\r", "\r\r\n",
      "5\r\r\n", "5\n\n", "5\n\r", "\r5\r\n", "5\u00a0\r\n", "\u00a05\r\n", "5\u000b\r\n",
      "5\u000c\r\n", "5\u0000\r\n", "\u00005\r\n",
    ].map(&.to_slice)
    corpus << Bytes[0x35, 0xff, 0x0d, 0x0a] << Bytes[0xef, 0xbb, 0xbf, 0x35, 0x0a]
    corpus.each do |line|
      Body.parse_chunk_size(line).should eq(Body.parse_chunk_size_strict(line)),
        "diverged on #{String.new(line).inspect}"
    end
  end

  it "reads the plain sizes the fast path answers" do
    Body.parse_chunk_size("1f40\r\n".to_slice).should eq(0x1f40)
    Body.parse_chunk_size("1F40\n".to_slice).should eq(0x1f40)
    Body.parse_chunk_size("0\r\n".to_slice).should eq(0)
    Body.parse_chunk_size("fffffffffffffff\r\n".to_slice).should eq(0xfffffffffffffff_i64)
    Body.parse_chunk_size("+5\r\n".to_slice).should be_nil
    Body.parse_chunk_size("\r\n".to_slice).should be_nil
  end

  it "agrees with the strict reader over random short lines" do
    alphabet = "0123456789abcdefABCDEFgxX+-_; =\t\r\n".bytes + [0x00_u8, 0x0b_u8, 0xa0_u8, 0xff_u8]
    rng = Random.new(0xc4c5)
    hex = "0123456789abcdefABCDEF".bytes
    ends = ["", "\n", "\r\n", "\r", "\r\r\n", "\n\n", " \r\n", ";x\r\n"]
    5000.times do
      line = Bytes.new(rng.rand(0..20)) { alphabet.sample(rng) }
      Body.parse_chunk_size(line).should eq(Body.parse_chunk_size_strict(line)),
        "diverged on #{String.new(line).inspect}"
      # ...and lines shaped like the fast path's own, 0-17 hex digits around its 15 limit.
      shaped = String.new(Bytes.new(rng.rand(0..17)) { hex.sample(rng) }) + ends.sample(rng)
      Body.parse_chunk_size(shaped.to_slice).should eq(Body.parse_chunk_size_strict(shaped.to_slice)),
        "diverged on #{shaped.inspect}"
    end
  end
end

describe Gori::Proxy::Codec::ContentDecode do
  head = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n".to_slice

  it "de-chunks a conformant CRLF chunked body" do
    body = "5\r\nHELLO\r\n6\r\n WORLD\r\n0\r\n\r\n".to_slice
    decoded, _ = ContentDecode.decode(head, body)
    String.new(decoded.not_nil!).should eq("HELLO WORLD")
  end

  it "de-chunks a bare-LF chunked body without misaligning later chunks" do
    # Non-conformant lone-LF delimiters: the old blind 2-byte skip ate the first byte
    # of the next chunk-size line, dropping/garbling every chunk after the first.
    body = "5\nHELLO\n6\n WORLD\n0\n\n".to_slice
    decoded, _ = ContentDecode.decode(head, body)
    String.new(decoded.not_nil!).should eq("HELLO WORLD")
  end

  # A decoder that stopped early must SAY so: probing a truncated or bomb-shaped encoded body
  # exists precisely to see that it did not finish, and `read_all` swallowed the exception and
  # returned the partial, so `inflate` still handed back the success note `decoded: gzip`.
  # The decoded BYTES are unchanged either way — only the report is new — so nothing on the
  # live proxy path forwards differently.
  describe "a stream that did not finish" do
    gz_head = "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\n\r\n".to_slice

    it "names a mid-stream cut in the note, and reports it as incomplete" do
      full = IO::Memory.new
      Compress::Gzip::Writer.open(full) { |w| w.print("HELLO-GZIP-BODY-" * 4) }
      cut = full.to_slice[0, 20]
      decoded, note, complete = ContentDecode.decode_full(gz_head, cut)
      complete.should be_false
      note.should eq("decoded: gzip (stream truncated)")
      String.new(decoded.not_nil!).should start_with("HELLO-GZI") # the partial is still shown
    end

    it "reports a COMPLETE gzip stream as complete, with the plain note" do
      full = IO::Memory.new
      Compress::Gzip::Writer.open(full) { |w| w.print("HELLO-GZIP-BODY") }
      decoded, note, complete = ContentDecode.decode_full(gz_head, full.to_slice)
      complete.should be_true
      note.should eq("decoded: gzip")
      String.new(decoded.not_nil!).should eq("HELLO-GZIP-BODY")
    end

    it "reports a chunked body cut before its 0-chunk" do
      _, note, complete = ContentDecode.decode_full(head, "5\r\nHEL".to_slice)
      complete.should be_false
      note.should eq("de-chunked (stream truncated)")
      ContentDecode.chunked_complete?("5\r\nHELLO\r\n0\r\n\r\n".to_slice).should be_true
      ContentDecode.chunked_complete?("5\r\nHEL".to_slice).should be_false
    end

    it "keeps `decode`'s two-tuple contract for the many callers that want only bytes+note" do
      decoded, note = ContentDecode.decode(head, "5\r\nHELLO\r\n0\r\n\r\n".to_slice)
      String.new(decoded.not_nil!).should eq("HELLO")
      note.should eq("de-chunked")
    end
  end
end

private class ForwardingWrites < IO::Memory
  getter calls = 0

  def write(slice : Bytes) : Nil
    @calls += 1
    super
  end
end

describe "Body forwarding with buffered data" do
  it "uses one write for a buffered fixed message and one per complete chunk" do
    fixed = ForwardingWrites.new
    Body.stream_prefixed(IO::Memory.new("data"), fixed, "head".to_slice, 4_i64,
      CaptureBuffer.new(128), Bytes.new(32)).should be_true
    fixed.calls.should eq(1)
    fixed.to_s.should eq("headdata")

    chunks = ForwardingWrites.new
    wire = "3\r\nabc\r\n2\r\nde\r\n0\r\n\r\n"
    capture = CaptureBuffer.new(128)
    Body.stream(IO::Memory.new(wire), chunks, BodyFraming::Chunked, 0_i64, capture, join_chunks: true).should be_true
    chunks.calls.should eq(3)
    chunks.to_s.should eq(wire)
    capture.to_slice.should eq(wire.to_slice)
  end

  it "counts and captures only body bytes across the first combined write and the remainder" do
    src = IO::Memory.new("abcdefNEXT")
    dst = IO::Memory.new
    capture = CaptureBuffer.new(4)
    before = Body.streamed
    Body.stream_prefixed(src, dst, "head".to_slice, 6_i64, capture, Bytes.new(6)).should be_true
    (Body.streamed - before).should eq(6)
    dst.to_s.should eq("headabcdef")
    capture.to_slice.should eq("abcd".to_slice)
    capture.total.should eq(6)
    capture.truncated?.should be_true
    src.gets_to_end.should eq("NEXT")
  end

  it "reports a truncated fixed body and keeps the bytes that were delivered" do
    dst = IO::Memory.new
    capture = CaptureBuffer.new(64)
    Body.stream_prefixed(IO::Memory.new("ab"), dst, "head".to_slice, 3_i64, capture, Bytes.new(16)).should be_false
    dst.to_s.should eq("headab")
    capture.to_slice.should eq("ab".to_slice)
  end

  it "delivers the same chunk data and trailers at every window boundary" do
    ["3\r\nabc\r\n0\r\n\r\n", "2;x=1\r\nhi\r\n3\nx\ny\n0\r\nX-End: ok\r\n\r\n", "0\n\n"].each do |wire|
      (0..(wire.bytesize + 4)).each do |width|
        src = IO::Memory.new(wire + "NEXT")
        dst = IO::Memory.new
        capture = CaptureBuffer.new(256)
        Body.stream(ChunkReader.new(src, width), dst, BodyFraming::Chunked, 0_i64, capture,
          Bytes.new(2), join_chunks: true).should be_true
        dst.to_s.should eq(wire)
        capture.to_slice.should eq(wire.to_slice)
        src.gets_to_end.should eq("NEXT")
      end
    end
  end

  it "leaves incomplete chunked transfers incomplete with the same delivered bytes" do
    ["4\r\nab", "2\r\nhi", "2\r\nhi\r", "0\r\nX-End: torn", "3"].each do |wire|
      results = [false, true].map do |join|
        src = IO::Memory.new(wire)
        dst = IO::Memory.new
        tee = CaptureBuffer.new(8)
        Body.stream(src, dst, BodyFraming::Chunked, 0_i64, tee, join_chunks: join).should be_false
        {src.pos, dst.to_s, tee.to_slice, tee.total}
      end
      results.first.should eq(results.last)
    end
  end
end
