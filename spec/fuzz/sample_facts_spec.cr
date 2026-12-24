require "../spec_helper"

private alias F = Gori::Fuzz

private PAD = "lorem ipsum dolor sit amet " * 20

private def answer(body : String, headers : String = "", status : Int32 = 200) : Gori::Repeater::Result
  head = "HTTP/1.1 #{status} X\r\n#{headers}Content-Length: #{body.bytesize}\r\n\r\n".to_slice
  Gori::Repeater::Result.new(head, body.to_slice, Gori::Proxy::Codec::Http1.parse_response_head(head), 300_i64)
end

private def job(payload : String, position : Int32? = nil) : F::Job
  F::Job.new(0_i64, [payload], position, "GET / HTTP/1.1\r\n\r\n".to_slice)
end

private def nonce(i : Int32) : String
  "zq#{"kxvjwqzy"[i % 8]}" + "x" * (3 + 5 * i)
end

# An `--ac` matcher whose samples are `page` over six nonces of staggered lengths, as
# `Engine#calibrate_baseline` takes them. The block also gets the sample's number.
private def calibrated(samples : Int32 = 6, &page : String, Int32 -> Gori::Repeater::Result) : F::Matcher
  m = F::Matcher.new(auto_calibrate: true)
  m.baseline = (0...samples).map do |i|
    sent = nonce(i)
    m.sample(page.call(sent, i), sent.bytesize, nil, F::Shape.needles(job(sent)), [sent.to_slice])
  end
  m
end

private def kept?(m : F::Matcher, raw : Gori::Repeater::Result, payload : String = "p") : Bool
  m.build(job(payload), raw).matched?
end

describe "Fuzz::Matcher --ac, an answer the size of the samples" do
  it "keeps other words, and drops the same words with other values in them" do
    m = calibrated { |_, i| answer("<p>Invalid password, request #{1000 + i}</p>") }
    kept?(m, answer("<p>Invalid username, request 1009</p>")).should be_true
    kept?(m, answer("<p>Invalid password, request 7341</p>")).should be_false
  end

  it "keeps a one-word JSON answer that says something else" do
    m = calibrated { |_, _| answer(%({"ok":false,"role":"guest"})) }
    kept?(m, answer(%({"ok":true, "role":"admin"}))).should be_true
    kept?(m, answer(%({"ok":false,"role":"guest"}))).should be_false
  end

  it "keeps a cookie, a header or a media type no sample had" do
    m = calibrated { |_, _| answer("ok", "Content-Type: text/html\r\nServer: a\r\nSet-Cookie: seen=1\r\n") }
    base = "Content-Type: text/html\r\nServer: b\r\nSet-Cookie: seen=2\r\n"
    kept?(m, answer("ok", base)).should be_false
    kept?(m, answer("ok", base + "Set-Cookie: session=1\r\n")).should be_true
    kept?(m, answer("ok", base + "X-Debug: 1\r\n")).should be_true
    kept?(m, answer("ok", base.sub("html", "json"))).should be_true
    kept?(m, answer("ok", base.sub("Set-Cookie: seen=2\r\n", ""))).should be_true
    kept?(m, answer("ok", base + "Date: now\r\nX-Request-Id: 5\r\n")).should be_false # says nothing (`Shape`)
  end

  it "keeps a redirect that leads elsewhere, not one that only echoes the payload" do
    m = calibrated { |sent, _| answer("", "Location: /login?next=#{sent}&error=2\r\n", 302) }
    kept?(m, answer("", "Location: /login?next=p&error=2\r\n", 302)).should be_false
    kept?(m, answer("", "Location: /login?next=p&error=3\r\n", 302)).should be_true
    kept?(m, answer("", "Location: /account\r\n", 302)).should be_true
  end

  it "keeps a gRPC call that ended another way" do
    m = calibrated { |_, _| answer("", "Content-Type: application/grpc\r\ngrpc-status: 3\r\n") }
    kept?(m, answer("", "Content-Type: application/grpc\r\ngrpc-status: 3\r\n")).should be_false
    kept?(m, answer("", "Content-Type: application/grpc\r\ngrpc-status: 7\r\n")).should be_true
  end

  # One sample more could have been the next to differ, so the check says nothing.
  it "judges no part that one sample already varied" do
    m = calibrated { |_, i| answer("<p>#{i == 2 ? "Monkey" : "Donkey"} of the day</p>", i == 4 ? "X-Node: 1\r\n" : "") }
    kept?(m, answer("<p>Turkey of the day</p>")).should be_false
    kept?(m, answer("<p>Donkey of the day</p>", "X-Other: 1\r\n")).should be_false
  end

  it "says nothing about words the payload brought or a clock writes" do
    m = calibrated { |sent, i| answer("<p>#{sent}: none found, Mon #{10 + i}:00 AM</p>") }
    kept?(m, answer("<p>orange: none found, Tue 14:00 PM</p>"), "orange").should be_false
  end

  # One server of ten adds a header six samples never saw.
  it "stops at HEADER_ROWS rows for one header, and never for a cookie" do
    m = calibrated { |_, _| answer("ok") }
    rows = F::SampleAgreement::HEADER_ROWS
    Array.new(rows + 3) { kept?(m, answer("ok", "X-Node: 7\r\n")) }.count(true).should eq(rows)
    kept?(m, answer("ok", "X-Other: 1\r\n")).should be_true
    Array.new(rows + 3) { kept?(m, answer("ok", "Set-Cookie: sid=1\r\n")) }.all?.should be_true
  end

  it "takes what varies from every position's samples, and three at least for one of its own" do
    m = F::Matcher.new(auto_calibrate: true)
    m.baseline = (0...6).map do |i|
      position = i % 2
      banner = position == 1 && i > 1 ? "Donkey" : "Monkey"
      m.sample(answer("<p>#{banner} of the day</p>"), 6, position)
    end
    m.build(job("p", 0), answer("<p>Turkey of the day</p>")).matched?.should be_false
    m.build(job("p", 0), answer("<p>Turkey of the war</p>")).matched?.should be_true

    two = calibrated(2) { |_, _| answer("<p>Monkey</p>") }
    kept?(two, answer("<p>Donkey</p>")).should be_false
  end

  it "forgets what the samples said when the run is over" do
    m = calibrated { |_, _| answer("<p>Monkey</p>") }
    m.release_samples
    m.baseline.compact_map(&.facts).should be_empty
    m.baseline.size.should eq(6)
  end
end

describe "Fuzz::Matcher --ac, the length an echo accounts for" do
  it "counts how often a page gives the payload back" do
    [0, 1, 2, 3].each do |times|
      m = calibrated { |sent, _| answer("<p>#{PAD}</p>" + "<i>#{sent}</i>" * times) }
      F::Matcher.echoes(m.baseline).should eq(times)
    end
    # Bytes of jitter do not change the count.
    m = calibrated { |sent, i| answer("<p>#{PAD}</p>#{sent}" + "." * (i % 3)) }
    F::Matcher.echoes(m.baseline).should eq(1)
  end

  it "drops any spelling of the echo, on a page that has it once or twice" do
    [1, 2].each do |times|
      page = ->(echo : String) { answer("<p>#{PAD}</p>" + "<i>#{echo}</i>" * times) }
      m = calibrated { |sent, _| page.call(sent) }
      kept?(m, page.call("a longer payload of five words"), "a longer payload of five words").should be_false
      kept?(m, page.call("ADMIN"), "admin").should be_false                        # upper-cased
      kept?(m, page.call("alert(1)"), "<script>alert(1)</script>").should be_false # stripped
      kept?(m, page.call("&amp;quot;1&amp;quot;"), %("1")).should be_false         # escaped twice
      kept?(m, page.call(""), "").should be_false                                  # nothing sent
      kept?(m, page.call("orange"), "orange").should be_false
    end
  end

  it "drops a tag the page strips to nothing" do
    page = ->(echo : String) { answer("<p>#{PAD}</p><p>for #{echo} none</p>") }
    m = calibrated { |sent, _| page.call(sent) }
    kept?(m, page.call(""), "<img src=x>").should be_false
  end

  # The samples are small enough for `is` to be a word; the row is not.
  it "finds a small page's short words in a row the echo made large" do
    page = ->(echo : String) { answer("<p>#{"it is of no use to us " * 40}</p><p>#{echo}</p>") }
    m = calibrated { |sent, _| page.call(sent) }
    long = "Some Words " * 30
    kept?(m, page.call(long.downcase), long).should be_false
    kept?(m, answer("<p>#{"it as of no use to us " * 40}</p><p>#{long.downcase}</p>"), long).should be_true
  end

  it "keeps a page that has more to say than the payload" do
    [1, 2].each do |times|
      page = ->(echo : String, more : String) { answer(%({"q":"#{echo}"#{more}}) + echo * (times - 1)) }
      m = calibrated { |sent, _| page.call(sent, "") }
      kept?(m, page.call("orange", ""), "orange").should be_false
      kept?(m, page.call("orange", %(,"role":"admin","token":"x")), "orange").should be_true
    end
  end
end

describe "Fuzz::Matcher --ac, values that vary in length" do
  it "drops a page whose only change is a value the samples showed to vary" do
    page = ->(ms : Int32, text : String) { answer("<p>#{PAD}</p><p>#{text} 200</p><!-- took #{ms} us -->") }
    took = [12, 9120, 85, 731, 40, 66]
    m = calibrated { |_, i| page.call(took[i], "Order") }
    kept?(m, page.call(104_233, "Order")).should be_false
    # As long as the one above, and not from that value.
    kept?(m, answer("<p>#{PAD}</p><p>Order 200#{"0" * 12}</p><!-- took 1 us -->")).should be_true
  end
end
