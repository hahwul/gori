require "../../spec_helper"
require "../../support/probe_harness"

private alias P = Gori::Probe::Passive
private RULE = P::CardNumberExposed.new

private VISA = "4539526018159083"

private def scan(body : String, *, ct = "application/json", status = 200, req_body : String? = nil,
                 method = "GET", target = "/api/account", req_ct = "application/json") : Array(Gori::Probe::Detection)
  out = [] of Gori::Probe::Detection
  with_store do |store|
    flow = probe_capture_flow(store, "HTTP/1.1 #{status} OK\r\nContent-Type: #{ct}\r\n\r\n",
      target: target, status: status, content_type: ct, body: body, method: method,
      req_body: req_body, req_headers: req_body ? "Content-Type: #{req_ct}\r\n" : "")
    out = probe_check(RULE, flow)
  end
  out
end

# A Luhn-valid Visa number the rule accepts (not a published test number, no run of seven).
private def visa(rng : Random) : String
  loop do
    body = "4" + (1..14).map { rng.rand(10).to_s }.join
    check = (0..9).find { |d| P::CardNumberExposed.luhn?(body + d.to_s) }.not_nil!
    pan = body + check.to_s
    return pan if P::CardNumberExposed.brand_of(pan)
  end
end

private def fires?(body : String, **kw) : Bool
  !scan(body, **kw).empty?
end

describe P::CardNumberExposed do
  describe "fires on" do
    it "a card number under card_number, with brand and last four only" do
      dets = scan(%({"id":7,"card_number":"#{VISA}","exp":"12/29"}))
      dets.size.should eq(1)
      d = dets.first
      d.code.should eq("card_number_exposed")
      d.severity.should eq(Gori::Store::Severity::Medium)
      d.evidence.should eq(%(Visa ending 9083 in "card_number"))
      d.evidence.not_nil!.should_not contain("453952")
    end

    it "the card-number key spellings" do
      %w[cardNumber card_no CardNum creditCard credit_card_number pan PAN cc_number ccnum ccNo
        card_pan payment_card_number primaryAccountNumber card].each do |key|
        fires?(%({"#{key}":"#{VISA}"})).should be_true, key
      end
    end

    it "a JSON number, and digit groups split by spaces or dashes" do
      fires?(%({"cardNumber":#{VISA}})).should be_true
      fires?(%({"cardNumber":"4539 5260 1815 9083"})).should be_true
      fires?(%({"cardNumber":"4539-5260-1815-9083"})).should be_true
    end

    it "number nested in a card object" do
      dets = scan(%({"payment":{"card":{"brand":"visa","number":"#{VISA}","cvc_check":"pass"}}}))
      dets.map(&.evidence).should eq([%(Visa ending 9083 in "card.number")])
      fires?(%({"creditCard":{"holder":"A B","number":#{VISA}}})).should be_true
    end

    it "every brand at its own lengths" do
      {"4716301661317", "4917276842684656328", "5425603082462810", "2720948219935181",
       "371419093786575", "6011757491186259", "3530276018955590", "30567971147105",
       "6212497465075298"}.each do |pan|
        fires?(%({"pan":"#{pan}"})).should be_true, pan
      end
    end
  end

  describe "refuses" do
    it "a masked value" do
      fires?(%({"card_number":"************9083"})).should be_false
      fires?(%({"card_number":"4539 **** **** 9083"})).should be_false
      fires?(%({"card_number":"4539XXXXXXXX9083"})).should be_false
    end

    it "a Luhn-valid 16-digit number under a key that does not name a card" do
      {"order_id", "id", "company", "expand", "panel", "span", "cardholder", "card_type",
       "account_number", "tracking"}.each do |key|
        fires?(%({"#{key}":"#{VISA}"})).should be_false, key
        fires?(%({"#{key}":#{VISA}})).should be_false, key
      end
    end

    it "a card key holding a token or a UUID" do
      fires?(%({"card":"tok_1N3T00LkdIwHu7ixt44h1F8k"})).should be_false
      fires?(%({"cardNumber":"0b7e7dee-87ac-4d1b-a7c3-1d5c3b0b1c2e"})).should be_false
      fires?(%({"pan":"pm_card_visa"})).should be_false
    end

    it "a published test number" do
      {"4242424242424242", "4111111111111111", "5555555555554444", "378282246310005",
       "4000056655665556", "6011111111111117", "3566002020360505"}.each do |pan|
        fires?(%({"card_number":"#{pan}"})).should be_false, pan
      end
    end

    it "a synthetic run of seven identical digits" do
      P::CardNumberExposed.luhn?("4539000000015901").should be_true
      fires?(%({"card_number":"4539000000015901"})).should be_false
    end

    it "a number failing Luhn, a brand at the wrong length, an unknown prefix" do
      fires?(%({"card_number":"4539526018159084"})).should be_false
      fires?(%({"card_number":"453986091390999"})).should be_false
      fires?(%({"card_number":"3714975432319485"})).should be_false
      fires?(%({"card_number":"9876170342366716"})).should be_false
    end

    it "a number that is a decimal, a longer digit run, or loosely spaced" do
      fires?(%({"cardNumber":#{VISA}.0})).should be_false
      fires?(%({"cardNumber":#{VISA}1234})).should be_false
      fires?(%({"cardNumber":"4539  5260 1815 9083"})).should be_false
    end

    it "an HTML page, a non-2xx answer and a text body" do
      fires?(%(<pre>{"card_number":"#{VISA}"}</pre>), ct: "text/html").should be_false
      fires?(%({"card_number":"#{VISA}"}), status: 400).should be_false
      fires?(%(card_number=#{VISA}), ct: "text/plain").should be_false
    end

    it "the client's own number echoed from the request body" do
      fires?(%({"card_number":"#{VISA}","status":"saved"}), method: "POST",
        req_body: %({"card_number":"#{VISA}"})).should be_false
      fires?(%({"card_number":"4539 5260 1815 9083"}), method: "POST",
        req_body: %({"cardNumber":"#{VISA}"})).should be_false
      fires?(%({"card_number":"#{VISA}"}), method: "POST",
        req_body: %({"cardNumber":"4539 5260 1815 9083"})).should be_false
    end

    it "the client's own number echoed in another digit grouping" do
      grouped = "4539 5260 1815 9083"
      fires?(%({"card_number":"#{grouped}","status":"saved"}), method: "POST",
        req_body: %({"card_number":"4539-5260-1815-9083"})).should be_false
      fires?(%({"card_number":"#{grouped}","status":"saved"}), method: "POST",
        req_body: "card_number=4539+5260+1815+9083", req_ct: "application/x-www-form-urlencoded").should be_false
      fires?(%({"card_number":"#{VISA}"}), target: "/api/bin?pan=4539%205260%201815%209083").should be_false
    end

    it "the client's own number echoed from the request's query string" do
      fires?(%({"pan":"#{VISA}","bin":"453952","scheme":"visa"}), target: "/api/bin/lookup?pan=#{VISA}").should be_false
    end

    it "an example value in an OpenAPI or Swagger document" do
      example = %({"requestBody":{"content":{"application/json":{"example":{"card_number":"#{VISA}","exp":"12/29"}}}}})
      doc = %({"openapi":"3.0.3","info":{"title":"Payments API","version":"1"},"paths":{"/cards":{"post":#{example}}}})
      fires?(doc).should be_false
      fires?(%(\n  { "swagger" : "2.0", "paths":{"/cards":{"post":#{example}}}})).should be_false
    end

    it "a number inside an object nested in the card, or past the window" do
      fires?(%({"card":{"meta":{"number":"#{VISA}"}}})).should be_false
      fires?(%({"card":{"note":"#{"x" * 300}","number":"#{VISA}"}})).should be_false
    end
  end

  it "fires on a number the request did not carry, and on an API description that is not first" do
    fires?(%({"card_number":"#{VISA}"}), method: "POST", req_body: %({"card_number":"4716301661317"})).should be_true
    fires?(%({"card_number":"#{VISA}"}), target: "/api/bin?pan=4716301661317").should be_true
    fires?(%({"card_number":"#{VISA}","openapi":"3.0.3"})).should be_true
    fires?(%({"info":{"openapi":"3.0.3"},"card_number":"#{VISA}"})).should be_true
  end

  it "judges MAX_JUDGED numbers, then refuses the rest" do
    rng = Random.new(7)
    max = P::CardNumberExposed::MAX_JUDGED
    {max - 1 => true, max => false}.each do |echoed, fires|
      pans = (0...echoed).map { visa(rng) }
      body = %({"cards":[) + (pans + [VISA]).map { |p| %({"pan":"#{p}"}) }.join(",") + "]}"
      fires?(body, method: "POST", req_body: %({"pans":#{pans.to_json}})).should eq(fires), echoed.to_s
    end
  end

  it "refuses a number beside a closed card object, another key in a card object, or an object that is no member" do
    fires?(%({"card":{"brand":"visa"},"number":"#{VISA}"})).should be_false
    fires?(%({"card":{"token_id":"#{VISA}"}})).should be_false
    fires?(%({"types":["card",{"number":"#{VISA}"}]})).should be_false
    {"cardholder", "billing", "phone", "card_meta"}.each do |key|
      fires?(%({"#{key}":{"number":"#{VISA}"}})).should be_false, key
    end
  end

  # Millisecond timestamps are 13-digit integers on most JSON APIs, bare or quoted; none may be
  # materialised. A quoted run opening on 0, 7, 8 or 9 is no brand either, and with no candidate
  # the request is never read.
  it "reads a list of millisecond timestamps without allocating" do
    body = %({"items":[) + (0...400).map { |i| %({"id":#{i},"created_ms":#{1_765_000_000_000_i64 + i}}) }.join(",") + "]}"
    body += %({"quoted":[) + (0...400).map { |i| %({"created_ms":"#{"01789"[i % 5]}765000000#{1000 + i}"}) }.join(",") + "]}"
    with_store do |store|
      flow = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n",
        content_type: "application/json", body: body, method: "POST", req_body: %({"note":"#{"x" * 4096}"}),
        req_headers: "Content-Type: application/json\r\n")
      ctx = P::Context.new(flow)
      ctx.body_text
      ctx.request_body_text
      acc = [] of Gori::Probe::Detection
      RULE.check(ctx, acc)
      before = GC.stats.total_bytes
      RULE.check(ctx, acc)
      (GC.stats.total_bytes - before).should be < 1024
      acc.should be_empty
    end
  end

  it "judges a 64 KiB bulk echo of the client's own numbers in linear time" do
    rng = Random.new(42)
    pans = (0...2000).map { visa(rng) }
    resp = %({"cards":[) + pans.map { |p| %({"pan":"#{p[0, 4]} #{p[4, 4]} #{p[8, 4]} #{p[12, 4]}"}) }.join(",") + "]}"
    req = %({"pans":[) + pans.reverse.map { |p| %("#{p}") }.join(",") + "]}"
    resp.bytesize.should be < P::Context::BODY_CAP
    req.bytesize.should be < P::Context::BODY_CAP
    with_store do |store|
      flow = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n",
        method: "POST", content_type: "application/json", body: resp, req_body: req,
        req_headers: "Content-Type: application/json\r\n")
      probe_check(RULE, flow).should be_empty
      elapsed = Time.measure { probe_check(RULE, flow) }
      elapsed.total_milliseconds.should be < 100.0
    end
  end

  it "judges a 64 KiB hostile JSON body in linear time" do
    [%({"cardNumber":"#{"4" * 23}",) * 1600, %("card":{) * 9000, %({"pan":#{"4" * 20}}) * 2800,
     %({"card":{"number":"1234",) * 2400].each do |body|
      with_store do |store|
        flow = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n",
          content_type: "application/json", body: body[0, 65_000])
        probe_check(RULE, flow)
        elapsed = Time.measure { probe_check(RULE, flow) }
        elapsed.total_milliseconds.should be < 100.0
      end
    end
  end
end
