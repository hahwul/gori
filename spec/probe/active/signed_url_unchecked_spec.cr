require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/probe_sim_origin"

private alias A = Gori::Probe::Active
private ID = "signed_url_unchecked"

private SIG    = "9f8e7d6c5b4a39281706f5e4d3c2b1a0"
private SIGNED = "/download?file=invoice-7.pdf&expires=1893456000&sig=#{SIG}"
private PDF    = "%PDF-1.7 " + "invoice seven, twelve desk lamps " * 12

private def file_flow(store, target = SIGNED, type = "application/pdf", body = PDF, req_headers = "")
  probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: #{type}\r\n\r\n", target: target, content_type: type,
    body: body, req_headers: req_headers)
end

private def file(body = PDF, type = "application/pdf")
  {"200 OK", "Content-Type: #{type}\r\n", body}
end

private NO = {"403 Forbidden", "Content-Type: text/plain\r\n", "bad signature"}

describe A::SignedUrlUnchecked do
  rule = A::SignedUrlUnchecked.new

  it "flags a file that comes whatever the signature is" do
    with_store do |store|
      origin = ProbeSimOrigin.new(->(req : String) { req.includes?("file=invoice-7.pdf") ? file : NO })
      dets = probe_run_only(ID, file_flow(store), origin)
      dets.map(&.code).should eq([ID])
      dets.first.severity.should eq(Gori::Store::Severity::Medium)
      dets.first.evidence.should eq("sig changed, same content")
      origin.wire.size.should eq(3) # nothing to leave out for the anonymous request
      origin.wire[0].should_not contain(SIG)
      origin.wire[0].should match(/sig=[0-9a-f]{32} /)
      origin.wire[1].should contain(SIG)
    end
  end

  it "costs one request where the signature is checked" do
    with_store do |store|
      origin = ProbeSimOrigin.new(->(req : String) { req.includes?(SIG) ? file : NO })
      probe_run_only(ID, file_flow(store), origin).should be_empty
      origin.wire.size.should eq(1)
    end
  end

  it "is Low when the session is needed as well" do
    with_store do |store|
      origin = ProbeSimOrigin.new(->(req : String) { req.includes?("Cookie: s=1") ? file : NO })
      dets = probe_run_only(ID, file_flow(store, req_headers: "Cookie: s=1\r\n"), origin)
      dets.map(&.severity).should eq([Gori::Store::Severity::Low])
      dets.first.evidence.not_nil!.should contain("the session is needed too")
      origin.wire.size.should eq(4)
      open = ProbeSimOrigin.new(->(_req : String) { file })
      probe_run_only(ID, file_flow(store, req_headers: "Cookie: s=1\r\n"), open).map(&.severity).should eq([Gori::Store::Severity::Medium])
    end
  end

  it "does not flag a page or an answer that is the same without any parameter" do
    with_store do |store|
      { {"text/html", "<h1>Your file</h1>" + "<p>loading the viewer</p>" * 20}, {"application/json", %({"ok":true,"log":"#{"accepted " * 40}"})} }.each do |type, body|
        origin = ProbeSimOrigin.new(->(_req : String) { file(body, type) })
        probe_run_only(ID, file_flow(store, type: type, body: body), origin).should be_empty
        origin.wire.size.should eq(3)
      end
    end
  end

  it "does not flag JSON that the session opens, whatever the query is" do
    with_store do |store|
      body = %({"invoice":7,"lines":["#{"desk lamp " * 30}"]})
      origin = ProbeSimOrigin.new(->(req : String) { req.includes?("Cookie:") ? file(body, "application/json") : NO })
      probe_run_only(ID, file_flow(store, "/api/invoices/7.json?expires=1893456000&sig=#{SIG}", "application/json", body), origin).should be_empty
      probe_run_only(ID, file_flow(store, "/api/inv\xFF/7.json?expires=1893456000&sig=#{SIG}", "application/json", body), origin).should be_empty
    end
  end

  it "flags the JSON of a record in the path that comes without the signature too" do
    with_store do |store|
      body = %({"invoice":7,"lines":["#{"desk lamp " * 30}"]})
      target = "/api/invoices/7.json?expires=1893456000&sig=#{SIG}"
      origin = ProbeSimOrigin.new(->(req : String) { req.includes?("/api/invoices/7.json") ? file(body, "application/json") : NO })
      probe_run_only(ID, file_flow(store, target, "application/json", body), origin).map(&.code).should eq([ID])
      # A name that may mean anything, and a path that names no record.
      { {target.sub("sig=", "token="), origin}, {target.sub("/invoices/7.json", "/invoices"), ProbeSimOrigin.new(->(_req : String) { file(body, "application/json") })} }.each do |other, server|
        probe_run_only(ID, file_flow(store, other, "application/json", body), server).should be_empty, other
      end
    end
  end

  it "does not flag a link that expired since, whatever its notice looks like" do
    with_store do |store|
      notice = "<h1>This link has expired</h1>" + "<p>Ask the owner for a new one.</p>" * 12
      { {"text/html", "<h1>Report</h1>" + "<p>figures of the quarter</p>" * 20, notice},
       {"application/json", %({"invoice":7,"lines":["#{"desk lamp " * 30}"]}), %({"code":1003,"message":"the request has expired, #{"ask again " * 30}"})},
       {"image/png", "\x89PNG" + "abc def ghi " * 40, "\x89PNG" + "placeholder " * 22} }.each do |type, body, now|
        origin = ProbeSimOrigin.new(->(req : String) { req.includes?("sig=") ? file(now, type) : NO })
        probe_run_only(ID, file_flow(store, type: type, body: body), origin).should be_empty
        origin.wire.size.should eq(2)
      end
    end
  end

  it "is Low for a page, and nothing for one that prints its query or asks for a new password" do
    with_store do |store|
      share = "<h1>Report</h1>" + "<p>figures of the quarter</p>" * 20
      page = ProbeSimOrigin.new(->(req : String) { req.includes?("file=invoice-7.pdf") ? file(share, "text/html") : NO })
      probe_run_only(ID, file_flow(store, type: "text/html", body: share), page).map(&.severity).should eq([Gori::Store::Severity::Low])
      shell = ->(query : String) { "<div id=__next>#{"<p>loading the viewer</p>" * 20}</div><script id=__NEXT_DATA__ type=application/json>{\"query\":{#{query}}}</script>" }
      next_js = ProbeSimOrigin.new(->(req : String) { file(shell.call(req.includes?("sig=") ? "\"file\":\"invoice-7.pdf\"" : ""), "text/html") })
      probe_run_only(ID, file_flow(store, type: "text/html", body: shell.call("\"file\":\"invoice-7.pdf\"")), next_js).should be_empty
      reset = "<form><input type=password name=new></form>" + "<p>choose a new password</p>" * 20
      rule.dedup_key(file_flow(store, "/reset?token=#{SIG}&expires=1893456000", "text/html", reset)).should be_nil
    end
  end

  it "is Low when a cache answered" do
    with_store do |store|
      origin = ProbeSimOrigin.new(->(req : String) { req.includes?("file=invoice-7.pdf") ? {"200 OK", "Content-Type: application/pdf\r\nX-Cache: Hit from cloudfront\r\n", PDF} : NO })
      dets = probe_run_only(ID, file_flow(store), origin)
      dets.map(&.severity).should eq([Gori::Store::Severity::Low])
      dets.first.evidence.not_nil!.should contain("from a cache")
    end
  end

  it "knows a cache by the headers of any of them, and `Cache-Control` for none" do
    with_store do |store|
      severity = ->(header : String) {
        origin = ProbeSimOrigin.new(->(req : String) { req.includes?("file=invoice-7.pdf") ? {"200 OK", "Content-Type: application/pdf\r\n#{header}\r\n", PDF} : NO })
        probe_run_only(ID, file_flow(store), origin).first.severity
      }
      ["x-vercel-cache: HIT", "CDN-Cache: HIT", "X-Varnish: 11 9", "X-Cache: TCP_MEM_HIT from a", "X-Cache-Hits: 3", "Server-Timing: cdn-cache; desc=HIT", "CF-Cache-Status: REVALIDATED"]
        .each { |header| severity.call(header).should eq(Gori::Store::Severity::Low), header }
      ["Cache-Control: max-age=60, stale-while-revalidate=30", "X-Cache: MISS", "X-Varnish: 11", "X-Cache-Hits: 0", "CF-Cache-Status: DYNAMIC"]
        .each { |header| severity.call(header).should eq(Gori::Store::Severity::Medium), header }
    end
  end

  it "is Low for a file that a header of the application's own opens, and for a public one with a token in its link" do
    with_store do |store|
      flow = file_flow(store, req_headers: "X-Auth-Token: abc\r\nSec-Fetch-Mode: navigate\r\n")
      origin = ProbeSimOrigin.new(->(req : String) { req.includes?("X-Auth-Token") && req.includes?("file=") ? file : NO })
      probe_run_only(ID, flow, origin).map(&.severity).should eq([Gori::Store::Severity::Low])
      origin.wire.size.should eq(4)
      open = ProbeSimOrigin.new(->(_req : String) { file })
      probe_run_only(ID, file_flow(store, "/brochure.pdf?token=#{SIG}&expires=1893456000"), open).map(&.severity).should eq([Gori::Store::Severity::Low])
      probe_run_only(ID, file_flow(store, "/brochure.pdf?sig=#{SIG}&expires=1893456000"), open).map(&.severity).should eq([Gori::Store::Severity::Medium])
    end
  end

  it "does not ask about a capture that is a notice itself" do
    with_store do |store|
      # An error in the words of the application, captured after the link was over.
      soft = %({"code":"L-17","text":"#{"this one cannot be opened any more " * 8}"})
      { {1_900_000_000_i64, "expires", "application/json", soft, false}, {1_800_000_000_i64, "expires", "application/json", soft, true},
       {1_900_000_000_i64, "expires", "application/pdf", PDF, true}, {1_900_000_000_i64, "wsTime", "application/json", soft, true},
      }.each do |captured, name, type, body, asked|
        target = "/download?file=invoice-7.pdf&#{name}=1893456000&sig=#{SIG}"
        id = store.insert_flow(Gori::Store::CapturedRequest.new(created_at: captured * 1_000_000, scheme: "https", host: "acme.test", port: 443,
          method: "GET", target: target, http_version: "HTTP/1.1", head: "GET #{target} HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice,
          body: nil, source: Gori::FlowSource::Kind::Proxy))
        store.update_response(Gori::Store::CapturedResponse.new(flow_id: id, status: 200, body: body.to_slice, reason: "OK",
          head: "HTTP/1.1 200 OK\r\nContent-Type: #{type}\r\n\r\n".to_slice, content_type: type, duration_us: 1_i64))
        rule.dedup_key(store.get_flow(id).not_nil!).nil?.should eq(!asked) # over when it was captured
      end
      ["<h1>This link has expired</h1>", "<p>유효하지 않은 링크입니다</p>"].each do |notice|
        rule.dedup_key(file_flow(store, type: "text/html", body: notice + "<p>Ask the owner for a new one.</p>" * 12)).should be_nil, notice
      end
      rule.dedup_key(file_flow(store, "/\xC0\xDA\xB7\xE1/a.pdf?sig=#{SIG}")).should eq(rule.plan(file_flow(store, "/\xC0\xDA\xB7\xE1/a.pdf?sig=#{SIG}")).try(&.dedup_key))
    end
  end

  it "asks without the session as the page did, which a check of the referrer lets pass" do
    with_store do |store|
      origin = ProbeSimOrigin.new(->(req : String) { req.includes?("Referer: https://acme.test/") && req.includes?("file=") ? file : NO })
      flow = file_flow(store, req_headers: "Cookie: s=1\r\nReferer: https://acme.test/orders\r\n")
      probe_run_only(ID, flow, origin).map(&.severity).should eq([Gori::Store::Severity::Medium])
      origin.wire[3].should_not contain("Cookie")
      plain = file_flow(store, "/f?file=2.pdf&sig=#{SIG}", req_headers: "Save-Data: on\r\n")
      probe_run_only(ID, plain, origin).size.should be <= 1
    end
  end

  it "changes the signature of a CDN's token and nothing else of it" do
    with_store do |store|
      sent = ->(query : String) { URI.decode(String.new(rule.plan(file_flow(store, "/f?#{query}", "video/mp4")).not_nil!.request).lines.first) }
      sent.call("hdnts=exp=1893456000~acl=/*~hmac=#{SIG}").should match(/hdnts=exp=1893456000~acl=\/\*~hmac=(?!#{SIG})[0-9a-f]{32} /)
      sent.call("auth_key=1893456000-0-0-#{SIG}").should match(/auth_key=1893456000-0-0-(?!#{SIG})[0-9a-f]{32} /)
    end
  end

  it "asks once about files whose names are generated" do
    with_store do |store|
      key = ->(name : String) { rule.dedup_key(file_flow(store, "/dl/#{name}?sig=#{SIG}")).not_nil! }
      key.call("Xk29aQpw77").should eq(key.call("Cxabc5defg"))
      key.call("report17").should eq(key.call("report18"))
      key.call("invoice2pdf").should_not eq(key.call("report2pdf"))
      key.call("invoices").should_not eq(key.call("receipts"))
      key.call("get-signed-file/77").should_not eq(key.call("get-user-avatar/77"))
      %w[a b c].flat_map { |x| (1..40).map { |i| key.call("the-#{x * i}-post/a.pdf") } }.uniq!.size.should be <= 8
    end
  end

  it "asks for the same part of a video" do
    with_store do |store|
      flow = probe_capture_flow(store, "HTTP/1.1 206 Partial Content\r\nContent-Type: video/mp4\r\nContent-Range: bytes 0-399/9000\r\n\r\n",
        target: SIGNED, status: 206, content_type: "video/mp4", body: PDF, req_headers: "Range: bytes=0-399\r\nCookie: s=1\r\n")
      origin = ProbeSimOrigin.new(->(req : String) { req.includes?("Range: bytes=0-399") ? {"206 Partial Content", "Content-Type: video/mp4\r\n", PDF} : file(PDF * 9, "video/mp4") })
      probe_run_only(ID, flow, origin).map(&.severity).should eq([Gori::Store::Severity::Medium])
    end
  end

  it "does not flag an error with a 200, or a changed answer" do
    with_store do |store|
      error = ProbeSimOrigin.new(->(req : String) { req.includes?(SIG) ? file : file("<p>Link expired</p>", "text/html") })
      probe_run_only(ID, file_flow(store), error).should be_empty
      page = "<h1>Report</h1>" + "<p>figures of the quarter</p>" * 20
      other = ProbeSimOrigin.new(->(req : String) { file(req.includes?(SIG) ? page : "<h1>Sorry</h1>" + "<p>this link is not valid</p>" * 20, "text/html") })
      probe_run_only(ID, file_flow(store, type: "text/html", body: page), other).should be_empty
    end
  end

  it "takes a parameter for a signature by its name, its value and the expiry beside it" do
    with_store do |store|
      asked = ->(target : String, type : String) {
        flow = file_flow(store, target, type)
        rule.dedup_key(flow).should eq(rule.plan(flow).try(&.dedup_key))
        !rule.dedup_key(flow).nil?
      }
      asked.call("/f?signature=#{SIG}", "application/pdf").should be_true
      asked.call("/f?X-Amz-Expires=300&X-Amz-Signature=#{SIG}#{SIG}", "video/mp4").should be_true
      asked.call("/f?token=#{SIG}&expires=1893456000", "application/pdf").should be_true
      asked.call("/a.png?token=#{SIG}&expires=1893456000", "image/png").should be_true
      asked.call("/f?token=#{SIG}", "application/pdf").should be_false # may be a session
      asked.call("/f?auth_key=1893456000-0-0-#{SIG}", "video/mp4").should be_true
      asked.call("/f?verify=1893456000-#{SIG}", "video/mp4").should be_true
      asked.call("/f?hdnts=exp=1893456000~acl=/*~hmac=#{SIG}", "video/mp4").should be_true
      asked.call("/f?wsSecret=#{SIG}&wsTime=70dbd880", "video/mp4").should be_true
      asked.call("/f?token=#{SIG}&wsTime=70DBD880", "video/mp4").should be_true
      asked.call("/products?category=lamps&exp=214&token=#{SIG}", "text/html").should be_false # an experiment
      asked.call("/news/view?c=88&e=48213&hash=#{SIG}", "text/html").should be_false           # a mail
      asked.call("/f?e=1893456000&token=#{SIG}", "application/pdf").should be_true
      asked.call("/f?sig=yes", "application/pdf").should be_false
      asked.call("/f?sign=scorpio-and-more-words", "text/html").should be_false
      asked.call("/app.js?sig=#{SIG}&expires=1893456000", "text/javascript").should be_false
      asked.call("/a.png?sig=#{SIG}", "image/png").should be_false
      asked.call("/f?signature=#{PROBE_JWT}", "application/pdf").should be_false # jwt_signature_not_verified's
      rule.dedup_key(file_flow(store, body: "ok")).should be_nil
      name = ->(target : String) { rule.plan(file_flow(store, target)).not_nil!.params[0].name }
      name.call("/f?key=reports/q3.pdf&expires=1893456000&token=#{SIG}").should eq("token")
      name.call("/f?hash=#{SIG}&expires=1893456000&token=#{SIG.reverse}").should eq("token")
      %w[/media/3f/a1/7.jpg:/media/9c/b2/8.jpg /p/Xk29aQ/thumb.jpg:/p/Zz81bR/thumb.jpg /img/Xk29aQpw77:/img/Zz81bRty66].each do |pair|
        one, two = pair.split(':').map { |path| rule.dedup_key(file_flow(store, "#{path}?sig=#{SIG}&expires=1893456000")) }
        one.should_not be_nil
        one.should eq(two)
      end
      rule.dedup_key(file_flow(store, "/f/preview?sig=#{SIG}")).should_not eq(rule.dedup_key(file_flow(store, "/f/download?sig=#{SIG}")))
      rule.dedup_key(file_flow(store, "/d/a.pdf?sig=#{SIG}")).should eq(rule.dedup_key(file_flow(store, "/d/b.pdf?sig=#{SIG}")))
    end
  end
end
