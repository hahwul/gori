require "../spec_helper"

private alias F = Gori::Fuzz

# One row built the way the engine builds every row: `Matcher#build` over a Repeater result.
private def row(body : String, payload : String = "p", *,
                head : String = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n",
                error : String? = nil, incomplete : Bool = false, timed_out : Bool = false,
                index : Int64 = 0_i64) : F::Result
  response = head.empty? ? nil : Gori::Proxy::Codec::Http1.parse_response_head(head.to_slice)
  raw = Gori::Repeater::Result.new(head.to_slice, body.to_slice, response, 1000_i64, error,
    incomplete, timed_out: timed_out)
  request = "GET /?q=#{payload} HTTP/1.1\r\nHost: t\r\n\r\n"
  spans = [{"GET /?q=".bytesize, "GET /?q=".bytesize + payload.bytesize}]
  job = F::Job.new(index, [payload], 0, request.to_slice, spans)
  F::Matcher.new(keep_bodies: :none).build(job, raw)
end

private def shape(body : String, payload : String = "p", **opts) : Int64
  row(body, payload, **opts).shape.not_nil!
end

private def failed(error : String) : Int64
  shape("", head: "", error: error)
end

describe Gori::Fuzz::Shape do
  it "is recorded on every built row" do
    row("hello").shape.should_not be_nil
  end

  it "separates two bodies with the same status and the same length" do
    a = row("<p>Invalid password</p>")
    b = row("<p>Invalid username</p>")
    a.length.should eq(b.length)
    a.shape.should_not eq(b.shape)
  end

  it "keeps reflected payloads of different lengths in one shape" do
    a = row("<p>No results for 'apple'</p>", "apple")
    b = row("<p>No results for 'a-much-longer-query'</p>", "a-much-longer-query")
    a.length.should_not eq(b.length)
    a.shape.should eq(b.shape)
  end

  it "masks the HTML-escaped and percent-encoded echo of a payload" do
    raw = shape("<p>You searched &lt;svg&gt;</p>", "<svg>")
    other = shape("<p>You searched &lt;img src=x&gt;</p>", "<img src=x>")
    raw.should eq(other)
    shape("<a href=\"/s?q=a%20b%20c\">", "a b c").should eq(shape("<a href=\"/s?q=x%20y%20zz\">", "x y zz"))
  end

  it "masks the quote spellings of PHP, Python, Go and XML escapers, not only its own" do
    {"&#039;", "&#x27;", "&#39;", "&apos;"}.each do |q|
      a = shape("<p>No results for 1#{q} OR 1=1--</p>", %(1' OR 1=1--))
      b = shape("<p>No results for admin#{q}--</p>", %(admin'--))
      a.should eq(b), q
    end
    go1 = shape("<p>No results for &#34;a&#34;</p>", %("a"))
    go2 = shape("<p>No results for &#34;bcd&#34;</p>", %("bcd"))
    go1.should eq(go2)
  end

  it "collapses timestamps, uuids, hex tokens and csrf nonces" do
    a = shape(%({"ts":1727600000,"id":"550e8400-e29b-41d4-a716-446655440000","csrf":"f3a9c1d2e4b5a6f7"}))
    b = shape(%({"ts":1727600999,"id":"123e4567-e89b-12d3-a456-426614174000","csrf":"0b1c2d3e4f5a6b7c"}))
    a.should eq(b)
  end

  it "folds a random hex id that happens to be all digits like any other id" do
    shape("<!-- req 5397ae9c4b977308 -->").should eq(shape("<!-- req 1201083555725435 -->"))
  end

  # A base64 value holds `+ / - _`, and each piece between them was judged alone: a login page
  # with a fresh nonce was a new answer in every second row.
  it "folds a base64, base64url or JWT value as one, whatever pieces it falls into" do
    [
      ["9zYdf2GNFTLnDiDipmaN5/R+", "pX0Rnm+2XQCrwyrzjmZ/Ai6H", "wIqtH/+OuEBuL4p/xMzk3Z8L"],
      ["nonce-BZrrjqF883h-DtKdHAtj_9cp", "nonce-NvPuxYDc_EP-XQSbTXino-u5"],
      ["eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOjF9.dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk",
       "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOjJ9.voKFZeB-X314TpBgpyHKgH12M-0SNALzduW_FJZ3PRk"],
      ["1a2b3c4d-dead-beef-cafe-0123456789ab", "9f8e7d6c-1234-4abc-9def-fedcba987654"],
    ].each do |values|
      values.map { |v| shape(%(<input name="t" value="#{v}">)) }.uniq!.size.should eq(1), values.first
    end
  end

  it "keeps the words beside such a value, and the names of a path that holds none" do
    token = "hGTyuPLm-QwErTyUiOpA_sdFgH4"
    different = [
      {"/reset/#{token}", "/login/#{token}"}, {"/u/#{token}/edit", "/u/#{token}/delete"},
      {"session-#{token}", "account-#{token}"}, {"/assets/app/main/index", "/assets/app/admin/index"},
      {"Content-Security-Policy-Report-Only", "Content-Security-Policy-Report-Many"},
      {"user_profile_settings_form_edit", "user_profile_settings_form_view"},
    ]
    different.each { |(a, b)| shape(a).should_not eq(shape(b)) }
    shape("/reset/#{token}").should eq(shape("/reset/#{token.reverse}"))
    # Past the longest a token gets it is content.
    long = "aB3-" * 600
    shape(long).should_not eq(shape(long.sub("aB3-aB3", "aB3-aC3")))
  end

  it "ignores volatile headers and their values, but not a cookie being set" do
    plain = "HTTP/1.1 200 OK\r\nDate: Mon, 01 Jan 2024 00:00:00 GMT\r\nX-Request-Id: abc\r\n\r\n"
    later = "HTTP/1.1 200 OK\r\nDate: Tue, 02 Jan 2024 09:09:09 GMT\r\nContent-Length: 2\r\n\r\n"
    shape("ok", head: plain).should eq(shape("ok", head: later))
    cookie = "HTTP/1.1 200 OK\r\nSet-Cookie: s=1\r\n\r\n"
    shape("ok", head: cookie).should_not eq(shape("ok", head: plain))
  end

  it "keys a redirect on its Location, with the payload masked out of it" do
    a = shape("", head: "HTTP/1.1 302 Found\r\nLocation: /login\r\n\r\n")
    b = shape("", head: "HTTP/1.1 302 Found\r\nLocation: /dashboard\r\n\r\n")
    a.should_not eq(b)
    open1 = shape("", "evil.example", head: "HTTP/1.1 302 Found\r\nLocation: https://evil.example/\r\n\r\n")
    open2 = shape("", "attacker.test", head: "HTTP/1.1 302 Found\r\nLocation: https://attacker.test/\r\n\r\n")
    open1.should eq(open2)
  end

  it "gives each error class its own shape, none of them an empty 200" do
    empty_ok = shape("")
    errors = [
      failed("connect: Connection refused"),
      failed("Read timed out"),
      failed("TLS handshake failed: certificate verify failed"),
      failed("Connection reset by peer"),
      failed(Gori::Outbound::SANDBOX_SWEEP_ERROR),
      failed(F::CappedBackend::CAP_ERROR),
    ]
    errors.uniq.size.should eq(errors.size)
    errors.should_not contain(empty_ok)
    # The host/port/timing in the text is not part of the key.
    failed("connect to 10.0.0.1:8080: Connection refused").should eq(failed("connect to 10.0.0.2:443: Connection refused"))
  end

  it "pins the gate and budget refusals to their classes" do
    F::Shape.error_class(Gori::Outbound::SANDBOX_SWEEP_ERROR).should eq(F::Shape::ErrorClass::Blocked)
    F::Shape.error_class(Gori::Outbound::EXCLUDE_SWEEP_ERROR).should eq(F::Shape::ErrorClass::Blocked)
    F::Shape.error_class(F::CappedBackend::CAP_ERROR).should eq(F::Shape::ErrorClass::Budget)
    [Gori::Outbound::BUDGET_SPENT_ERROR, Gori::Outbound::BUDGET_STOPPED_ERROR, Gori::Outbound::BUDGET_UNAVAILABLE_ERROR].each do |err|
      F::Shape.error_class(err).should eq(F::Shape::ErrorClass::Budget)
    end
    F::Shape.error_class("#{F::REDIRECT_HOP_REFUSED}boom").should eq(F::Shape::ErrorClass::RedirectRefused)
    # An unsent macro row embeds the step's own failure. That wording must not file it under
    # a network class. The prefix is matched as text so `shape.cr` need not require the macro.
    Gori::RequestMacro::ERROR_PREFIX.should start_with("macro:")
    refused = "#{Gori::RequestMacro::ERROR_PREFIX}failed at step 1 (login → connection refused) — the candidate was not sent"
    F::Shape.error_class(refused).should eq(F::Shape::ErrorClass::Other)
    F::Shape.error_class("#{Gori::RequestMacro::ERROR_PREFIX}failed at step 1 (login → timed out)").should eq(F::Shape::ErrorClass::Other)
  end

  # Spans are `{start, end}` (`Template#render_spans`). Each example puts on the wire bytes the
  # generated payload is not, the way a `¦chain` does, so the span is the only needle that
  # masks them (#1422).
  it "masks exactly the spliced bytes of a position in the front half of the request" do
    raw, spans = F::Template.parse("GET /?q=§x§&tail=1 HTTP/1.1\r\nHost: t\r\n\r\n").render_spans(["WIRE"])
    needles = F::Shape.needles(F::Job.new(0_i64, ["generated"], 0, raw, spans))
    needles.should contain("WIRE".to_slice)
    needles.none? { |n| String.new(n).includes?("&tail") }.should be_true
  end

  it "masks the spliced bytes of a position in the back half of the request" do
    raw, spans = F::Template.parse("POST / HTTP/1.1\r\nHost: t\r\n\r\nq=§x§").render_spans(["WIRE"])
    F::Shape.needles(F::Job.new(0_i64, ["generated"], 0, raw, spans)).should contain("WIRE".to_slice)
  end

  it "masks the spliced bytes of a WebSocket frame position" do
    template = F::Template.parse("hello §x§ world")
    payload, spans = template.render_spans(["WIRE"])
    frame = F::WsFrame.new(1, payload, Gori::Proxy::WS::Shape::DEFAULT, payload_spans: spans)
    job = F::Job.new(0_i64, ["generated"], 0, "GET / HTTP/1.1\r\nHost: t\r\n\r\n".to_slice, ws_frames: [frame])
    needles = F::Shape.needles(job)
    needles.should contain("WIRE".to_slice)
    needles.none? { |n| String.new(n).includes?("world") }.should be_true
  end

  it "keeps echoes of a late, transformed payload in one shape" do
    head = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n"
    template = F::Template.parse("POST / HTTP/1.1\r\nHost: t\r\n\r\nq=§x§")
    shapes = {"B" => "QQ==", "9" => "OQ==", "long" => "bG9uZ3Bhc3N3b3Jk"}.map do |payload, wire|
      raw, spans = template.render_spans([wire])
      job = F::Job.new(0_i64, [payload], 0, raw, spans)
      result = Gori::Repeater::Result.new(head.to_slice, "<p>You sent #{wire}</p>".to_slice,
        Gori::Proxy::Codec::Http1.parse_response_head(head.to_slice), 1000_i64, nil, false)
      F::Matcher.new(keep_bodies: :none).build(job, result).shape
    end
    shapes.uniq.size.should eq(1)
  end

  it "ignores empty needles without crashing or changing the shape" do
    head = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\n".to_slice
    body = "needle appears here".to_slice
    no_needles = F::Shape.compute(200_i32, nil, nil, false, false, head, body)
    empty_only = F::Shape.compute(200_i32, nil, nil, false, false, head, body, [Bytes.empty])
    mixed = F::Shape.compute(200_i32, nil, nil, false, false, head, body,
      [Bytes.empty, "needle".to_slice])
    empty_only.should eq(no_needles)
    mixed.should_not eq(no_needles)
  end

  it "separates a truncated body from a complete one" do
    shape("<p>partial").should_not eq(shape("<p>partial", incomplete: true))
    shape("<p>partial", incomplete: true).should_not eq(shape("<p>partial", incomplete: true, timed_out: true))
  end

  it "separates gRPC outcomes that share :status 200" do
    ok = "HTTP/2 200\r\ncontent-type: application/grpc\r\ngrpc-status: 0\r\n\r\n"
    denied = "HTTP/2 200\r\ncontent-type: application/grpc\r\ngrpc-status: 7\r\n\r\n"
    a = row("", head: ok)
    b = row("", head: denied)
    a.grpc_status.should eq(0)
    b.grpc_status.should eq(7)
    a.shape.should_not eq(b.shape)
  end

  it "separates WebSocket close codes that share the 101 handshake" do
    base = row("hi", head: "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n\r\n")
    normal = base.with_ws(F::WsOutcome.new(1000, 1, nil, nil))
    policy = base.with_ws(F::WsOutcome.new(1008, 1, nil, nil))
    normal.shape.should_not eq(policy.shape)
    base.with_ws(F::WsOutcome.failed).shape.should eq(base.shape)
  end

  it "reads a long body's first BODY_UNITS units, and whether it went on" do
    filler = "<p>row</p>\n" * 10_000 # ~90k units, well past the window
    base = shape("<h1>Welcome</h1>#{filler}")
    shape("<h1>Denied!!</h1>#{filler}").should_not eq(base)
    # Past the window only "the body went on" is kept: a short page with the same start differs,
    shape("<h1>Welcome</h1><p>row</p>\n").should_not eq(base)
    # but a difference far below the window does not split the answer.
    shape("<h1>Welcome</h1>#{filler}<footer>no</footer>").should eq(base)
  end

  # `compute` grew an optional `unit_cap` for callers that compare a whole capped body (the probe
  # traversal rule). A fuzz caller passes none and must keep the id.
  it "keeps a long body's id when the unit cap is left at its default" do
    body = ("<h1>Welcome</h1>" + "<p>row 7</p>\n" * 10_000).to_slice
    head = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n".to_slice
    F::Shape.hex(F::Shape.compute(200, nil, nil, false, false, head, body)).should eq("52f9d53a29b051b5")
    F::Shape.hex(F::Shape.compute(200, nil, nil, false, false, head, body, ["row 7".to_slice])).should eq("a57db6872c3c57a5")
  end

  it "keeps a long page that echoes the payload near its top in one shape" do
    # Search and result pages are the big ones, and they echo the query first.
    filler = "<p>row</p>\n" * 10_000
    shape("<h1>You searched apple</h1>#{filler}", "apple")
      .should eq(shape("<h1>You searched banana-split-sundae</h1>#{filler}", "banana-split-sundae"))
  end

  it "masks a payload echoed JSON-escaped" do
    a = shape(%({"error":"no such user: \\"o'hara\\""}), %(o'hara"))
    b = shape(%({"error":"no such user: \\"x\\" OR 1=1--\\""}), %(x" OR 1=1--"))
    a.should eq(b)
    go1 = shape(%({"q":"\\u003cscript\\u003e"}), "<script>")
    go2 = shape(%({"q":"\\u003cimg src=x\\u003e"}), "<img src=x>")
    go1.should eq(go2)
  end

  it "does not mask a payload too short to be told from the page's own text" do
    # `a` and `b` masked everywhere would make two identical bodies hash differently.
    shape("banana", "a").should eq(shape("banana", "b"))
  end

  it "masks a payload only as a whole word, and an echoed number like any other value" do
    # `admin` inside `administrator` and `100` inside `1000` are the page's own text.
    page = "<p>Welcome, administrator</p>"
    shape(page, "admin").should eq(shape(page, "guest"))
    shape("<p>Total: 1000 items</p>", "100").should eq(shape("<p>Total: 1000 items</p>", "200"))
    # `42` is too short to mask and `420` is not: both still read as one answer.
    shape("<p>Item 42 not found</p>", "42").should eq(shape("<p>Item 420 not found</p>", "420"))
  end

  # The id changes as often as chance on some draws, and the label beside it then made it random
  # text as a whole on one page and a word and a value on the next.
  it "keeps a page in one shape whatever its labelled id" do
    r = Random.new(7)
    {"requestId-%s", "csrfToken_%s", "userFiles_20261226_%s"}.each do |label|
      Array.new(400) { shape("<footer>#{label % r.random_bytes(8).hexstring}</footer>") }.uniq!.size.should eq(1), label
    end
  end

  it "tells codes made of names apart" do
    [{"Auth2-Errors-UserNotFound", "Auth2-Errors-BadPassword1"}, {"Role_L9_SuperAdmin_v2", "Role_L9_PowerGuest_v2"},
     {"AccessLevel5-ReadWrite", "AccessLevel1-ReadOnly2"}].each do |(one, other)|
      shape(%({"message":"#{one}"})).should_not eq(shape(%({"message":"#{other}"})))
    end
  end

  it "tells names apart that change case as often as a token, or stand beside a long one" do
    [{"AuthenticationServiceException_UserNotFound", "AuthenticationServiceException_WrongPassword"},
     {"ctl00_ContentPlaceHolderMainContent_lblInvalidUser", "ctl00_ContentPlaceHolderMainContent_lblWelcomeAdmin"},
     {"/Error/Err_No_Usr_Id_For_Key", "/Error/Err_Bad_Pwd_For_Usr1"}, {"IdP_SSO_No_Such_User_v2", "IdP_SSO_Bad_Pwd_For_Usr"},
     {"/Error/NotFound-404-Page-En", "/Error/BadLogin-401-Page-En"},
     {"/blog/The-Top-10-Dog-Toys-Of-2024", "/blog/The-Top-10-Cat-Toys-Of-2023"}].each do |(one, other)|
      shape("<p>#{one}</p>").should_not eq(shape("<p>#{other}</p>")), one
    end
  end

  # Longer than a token, and made of names: two exceptions read as one answer.
  it "tells long names made of words apart" do
    [{"org.springframework.security.BadCredentialsException", "org.springframework.security.AccountExpiredException"},
     {"UsernameNotFoundForThisTenantException", "PasswordDoesNotMatchForThisTenantException"},
     {"NoSuchAlgorithmOrKeyForThisIdException", "InvalidUserOrPasswordForThisApp"}].each do |(one, other)|
      shape("<p>#{one}</p>").should_not eq(shape("<p>#{other}</p>")), one
    end
    r = Random.new(7)
    ids = Array.new(400) { shape("<p>#{Array.new(32) { (r.next_bool ? 'a' : 'A') + r.rand(26) }.join}</p>") }
    ids.tally.values.max.should be >= 385 # letters alone, and no name
  end

  it "folds a long token whatever label it has" do
    r = Random.new(7)
    letters = [('a'..'z'), ('A'..'Z'), ('0'..'9')].flat_map(&.to_a)
    {"csrf_%s", "csrfToken_%s", "/reset/%s/edit"}.each do |label|
      {24, 32, 40}.each do |size|
        ids = Array.new(400) { shape("<p>#{label % Array.new(size) { letters.sample(r) }.join}</p>") }
        ids.tally.values.max.should be >= 392 # a random text may read as names now and then
      end
    end
  end

  it "is stable across processes: a fixed input has a fixed id" do
    # FNV-1a over a versioned normalization, never the per-process seeded `#hash`. A change
    # here is a change to every persisted id — bump `Shape::VERSION` with it.
    F::Shape.hex(shape("<p>hello</p>")).should eq(F::Shape.hex(shape("<p>hello</p>")))
    F::Shape.hex(shape("<p>hello</p>")).should eq("3ac6ca8a5bbd5572")
  end

  it "round-trips its printed id" do
    id = shape("x")
    F::Shape.parse_hex?(F::Shape.hex(id)).should eq(id)
    F::Shape.parse_hex?("nope").should be_nil
    F::Shape.parse_hex?(F::Shape.hex(id).upcase).should eq(id)
  end
end

describe "Fuzz::Shape.needles" do
  # A sniper row's other positions hold the template's values, the same in every row.
  it "keeps the varied position's payload, in every spelling, past MAX_NEEDLES positions" do
    count = F::Shape::MAX_NEEDLES + 8
    payloads = Array.new(count) { |i| "value#{i}" }
    varied = count - 1
    payloads[varied] = "a<b"
    needles = F::Shape.needles(F::Job.new(0_i64, payloads, varied, "GET / HTTP/1.1\r\n\r\n".to_slice))
    needles.size.should eq(F::Shape::MAX_NEEDLES)
    ["a<b", "a&lt;b", "a%3Cb"].each { |spelling| needles.should contain(spelling.to_slice) }
  end
end

describe "Fuzz::Shape.body_keys" do
  it "agrees with the fingerprint computed from the bytes" do
    head = "HTTP/1.1 200 OK\r\n\r\n".to_slice
    ["", "plain", "<p>find me 12345 times</p>", "find me " * 40_000].each do |text|
      body = text.to_slice
      needles = ["find me".to_slice]
      keys = F::Shape.keys(200, nil, nil, false, false, head, F::Shape.body_keys(body, needles), needles)
      keys.should eq(F::Shape.keys(200, nil, nil, false, false, head, body, needles))
      keys[0].should eq(F::Shape.compute(200, nil, nil, false, false, head, body, needles))
    end
  end

  it "says two pages read the same only when both were read to the end" do
    a, b = ["id 1001 ok", "id 98765 ok"].map { |t| F::Shape.body_key(t.to_slice) }
    a.same_text?(b).should be_true
    a.same_text?(F::Shape.body_key("id 1001 no".to_slice)).should be_false
    long = F::Shape.body_key(("word " * F::Shape::BODY_UNITS).to_slice)
    long.same_text?(long).should be_false
  end

  it "yields the numbers and ids it folds, and no echo of the payload" do
    page = "user 1042, key 5f3a91c27be04d18, q=2024"
    found = [] of String
    F::Shape.each_value(page.to_slice, ["2024".to_slice]) { |at, size| found << page[at, size] }
    found.should eq(["1042", "5f3a91c27be04d18"])
  end
end

private def masked(body : Bytes, list : Array(String)) : {Int64, Int32, Int32}
  needles = list.map(&.to_slice).sort! { |a, b| b.size <=> a.size }
  words, lines = Gori::Fuzz::Matcher.count_metrics(body)
  Gori::Fuzz::Shape.masked_metrics(body, needles, words, lines)
end

describe "Fuzz::Shape.masked_metrics" do
  it "counts each needle occurrence as one non-space byte and leaves the rest as count_metrics does" do
    body = "for 1 OR 1=1 and 1 OR 1=1x\nend".to_slice
    # The second occurrence runs on into `x`, so it is page text.
    masked(body, ["1 OR 1=1"]).should eq({23_i64, 7, 1})
    masked("a b\nc".to_slice, [] of String).should eq({5_i64, 3, 1})
  end

  # Against the definition: replace each occurrence with one byte, then count.
  it "agrees with counting the body rewritten, at the edges and between adjacent occurrences" do
    {
      {"ab ab", ["ab"]}, {" ab\nab ", ["ab"]}, {"x ab cd", ["ab cd", "ab"]}, {"ab\nabab ", ["ab"]},
      {"ab x\n ab", ["b x\n a"]}, {"q= 1 OR 1=1 ;", [" 1 OR"]}, {"aab", ["ab"]},
      {"a '' ''b c", ["'' "]}, {"x ' '' y", ["' "]}, {"''''", ["''"]}, {"'' x", ["''"]},
      {"a ''''b c", ["''"]}, {"x ''\n''", ["''"]}, {"x ' ' y", ["' "]}, {"' ' ", ["' "]},
    }.each do |(text, list)|
      # A needle with a letter/digit edge never runs on into a letter or digit (`needle_at`).
      pattern = list.sort_by(&.size).reverse!.map do |n|
        "#{n[0].alphanumeric? ? "(?<![A-Za-z0-9])" : ""}#{Regex.escape(n)}#{n[-1].alphanumeric? ? "(?![A-Za-z0-9])" : ""}"
      end
      rewritten = text.gsub(Regex.new(pattern.join('|')), "\u0001")
      words, lines = Gori::Fuzz::Matcher.count_metrics(rewritten.to_slice)
      masked(text.to_slice, list).should eq({rewritten.bytesize.to_i64, words, lines})
    end
  end
end

# `[{payload, body}]` through ONE matcher, as a run builds its rows.
private def run_shapes(rows : Array({String, String})) : Array(Int64)
  head = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n"
  m = F::Matcher.new(keep_bodies: :none)
  rows.map_with_index do |(payload, body), i|
    raw = Gori::Repeater::Result.new(head.to_slice, body.to_slice,
      Gori::Proxy::Codec::Http1.parse_response_head(head.to_slice), 1000_i64, nil)
    m.build(F::Job.new(i.to_i64, [payload], 0, "GET / HTTP/1.1\r\n\r\n".to_slice), raw).shape.not_nil!
  end
end

# Masking rewrites a payload's word wherever it is, so on a page that echoes nothing the payload
# `admin` alone changed the static "admin" and headed the rarest-first list.
describe Gori::Fuzz::Shape::Ids do
  static = "<a href=/admin>admin</a><p>guest area: no such user</p>"

  it "keeps identical responses in one shape when a payload is a word of the page" do
    words = ["foo", "admin", "guest", "bar", "user"]
    words.permutations.each do |order|
      run_shapes(order.map { |w| {w, static} }).uniq.size.should eq(1), order.join(",")
    end
  end

  it "still clusters a page that echoes, and keeps its rare answer apart" do
    page = ->(w : String) { {w, "<p>No results for #{w}</p>"} }
    ids = run_shapes([page.call("foo"), page.call("a longer one"), {"root", "<p>Welcome back root</p>"}, page.call("bar")])
    [ids[0], ids[1], ids[3]].uniq.size.should eq(1)
    ids[2].should_not eq(ids[0])
  end

  # "Welcome admin" is the same response for `foo` and `admin`, and the same echo for `admin`
  # and `guest`. Passing the id along both ways would file `foo` and `guest` together.
  it "never joins two different answers through a row that resembles both" do
    rows = [{"foo", "<p>Welcome admin</p>"}, {"admin", "<p>Welcome admin</p>"}, {"guest", "<p>Welcome guest</p>"}]
    rows.permutations.each do |order|
      by_payload = order.map(&.[0]).zip(run_shapes(order)).to_h
      by_payload["foo"].should_not eq(by_payload["guest"]), order.map(&.[0]).join(",")
      [by_payload["foo"], by_payload["guest"]].should contain(by_payload["admin"])
    end
  end

  it "gives a shape the id it always had, and falls back to it past the cap" do
    ids = F::Shape::Ids.new(1)
    ids.id(10_i64, 1_i64).should eq(10_i64)
    ids.id(10_i64, 2_i64).should eq(10_i64)
    ids.id(20_i64, 3_i64).should eq(20_i64)
    ids.id(21_i64, 3_i64).should eq(21_i64) # untracked: the masked key, as before
  end

  it "starts over in a run's own copy of the matcher" do
    m = F::Matcher.new
    raw = Gori::Repeater::Result.new("HTTP/1.1 200 OK\r\n\r\n".to_slice, static.to_slice,
      Gori::Proxy::Codec::Http1.parse_response_head("HTTP/1.1 200 OK\r\n\r\n".to_slice), 1_i64, nil)
    build = ->(on : F::Matcher, p : String) { on.build(F::Job.new(0_i64, [p], 0, Bytes.empty), raw).shape }
    first = build.call(m, "admin")
    build.call(m, "foo").should eq(first)
    build.call(m.snapshot, "foo").should_not eq(first)
  end
end
