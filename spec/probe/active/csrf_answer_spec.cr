require "../../spec_helper"

private def failed?(body : String, empty = false) : Bool
  Gori::Probe::Active::CsrfAnswer.new(200, "HTTP/1.1 200 OK\r\n\r\n".to_slice, body).failed?(empty)
end

describe Gori::Probe::Active::CsrfAnswer do
  it "reads an answer that says it failed, whatever an error comes with" do
    [%({"success":false}), %({"code":403,"message":"no access"}), %({"error":"forbidden","path":"/admin","timestamp":"2026-12-30T10:00:00Z"}),
     %({"ok":false,"data":null,"request_id":"a1"}), %({"status":"error","errors":["denied"]}), %({"statusCode":"401"}),
     %({"success":false,"type":"danger","message":"no access"}), %({"success":false,"level":"warning","userMessage":"sign in"}),
     %({"errors":[{"type":"field","path":"id","value":"x","msg":"Invalid value"}]}),
     %({"success":false,"errors":[{"code":"invalid_type","expected":"string","received":"undefined","path":["id"],"message":"Required"}]}),
     %({"errors":[{"status":403,"code":"FORBIDDEN","message":"Access denied","timestamp":"2026-12-30T10:00:00Z"}]}),
     %({"errors":[{"date":"is required"}]}), %({"errors":[{"id":"a1","title":"Forbidden","timestamp":null}]}),
     %({"errors":[{"id":"a1b2c3","status":"403","title":"Forbidden","timestamp":"2026-12-30T10:00:00Z"}]}),
     %({"success":false,"errors":[{"type":"AuthError","message":"Not allowed","time":1790000000}]}),
     %({"type":"https://acme.test/errors/denied","title":"Forbidden","status":403}),
     %({"errors":[{"message":"denied","path":["user"],"extensions":{"code":"FORBIDDEN"}}],"data":null})].each do |body|
      failed?(body).should be_true, body
    end
  end

  it "takes what has a member of such a name besides others for served" do
    [%({"requests":912,"errors":3}), %({"id":7,"status":"failed","total":12}), %({"name":"cert","valid":false}),
     %({"page":"/x","status":404,"hits":3}), %({"users":["alice"]}), "<h1>errors: 3</h1>",
     %({"errors":[{"host":"db-1","seen":12},{"host":"db-2","seen":3}]}), %({"type":"invoice","status":"failed"}),
     %({"errors":[{"id":1,"level":"error","message":"DB timeout","timestamp":"2026-12-30T10:00:00Z"}]}),
     %({"errors":[{"id":1,"message":"DB timeout","time":1790000000},{"id":2,"message":"DB timeout","time":1790000060}]}),
     %({"valid":false,"type":"enterprise","message":"expired 2026-01-01"})].each do |body|
      failed?(body).should be_false, body
    end
  end

  it "takes an empty answer for none where it is asked to" do
    ["null", " [] ", "{}"].each { |body| {failed?(body), failed?(body, empty: true)}.should eq({false, true}), body }
  end

  it "takes a code that says there was no error for none" do
    [%({"errorCode":"0000","data":{"id":7}}), %({"errcode":200}), %({"errorCode":"S200"}), %({"error":{"code":0,"message":"success"}}), %({"error":"NO_ERROR"})].each do |body|
      failed?(body).should be_false, body
    end
    [%({"errorCode":"4001"}), %({"error":{"code":17,"message":"denied"}}), %({"error":{"code":0,"message":"Unknown error"}}), %({"errcode":201}), %({"errors":200})].each { |body| failed?(body).should be_true, body }
  end

  it "takes numbers that went up a little for the same answer, unless they say how it went" do
    alike = ->(a : String, b : String) { Gori::Probe::Active::CsrfAnswer.alike?(a, b) }
    { { %({"likes":12}), %({"likes":13}) }, {"/orders/ORD-1043", "/orders/ORD-1044"}, {"/done?order=71", "/done?order=72"}, { %({"message":"saved 3 items"}), %({"message":"saved 4 items"}) } }
      .each { |a, b| alike.call(a, b).should be_true, b }
    { { %({"code":1000}), %({"code":1001}) }, { %({"likes":12}), %({"likes":900}) }, {"/done?status=1", "/done?status=2"}, {"12", "13"}, { %({"a":1,"b":9}), %({"a":2,"b":8}) },
     { %({"likes":12}), %({"votes":13}) }, { %({"resultCode":1}), %({"resultCode":2}) } }.each { |a, b| alike.call(a, b).should be_false, "#{a} #{b}" }
  end

  it "tells a count from a record, and a step from both" do
    moved = ->(a : String, b : String) { Gori::Probe::Active::CsrfAnswer.moved(a, b).try(&.to_a.map(&.to_s)) }
    { { %({"unread":3}), %({"unread":4}), ["Seen"] }, { %({"likeCount":3}), %({"likeCount":4}), ["Count"] }, { %({"orderNo":"A-17"}), %({"orderNo":"A-18"}), ["Record"] },
     {"Order #1040 saved", "Order #1041 saved", ["Record"]}, { %({"stock":9}), %({"stock":8}), ["Count"] },
     { %({"views":9}), %({"views":8}), nil }, {"/signup/step2", "/signup/step3", nil}, {"Error 1001", "Error 1002", nil}, {"/a", "/a", [] of String},
     # The number of a screen or of a message, whatever the language, is no record.
     {"/mbr/MBR0101.do", "/mbr/MBR0109.do", nil}, {"/web/w110.jsp", "/web/w119.jsp", nil}, { %({"screen":"SCR110"}), %({"screen":"SCR112"}), nil },
     {"/a?alertNo=11", "/a?alertNo=12", nil}, { %({"data":"RC-01"}), %({"data":"RC-03"}), nil }, {"/list/1", "/list/2", nil},
     {"/posts/hello-2", "/posts/hello-3", ["Record"]}, { %({"url":"/posts/7.json"}), %({"url":"/posts/8.json"}), ["Record"] }, { %({"reference":"INV-2027-00012"}), %({"reference":"INV-2027-00013"}), ["Record"] }, { %({"messageNo":11}), %({"messageNo":12}), nil }, { %({"no":1}), %({"no":2}), nil },
     {"처리결과 11", "처리결과 12", nil}, { %({"message":"返回码 200"}), %({"message":"返回码 203"}), nil }, {"Response 200", "Response 203", nil},
     {"1번 메시지", "2번 메시지", nil}, {"주문번호 1043", "주문번호 1044", ["Record"]}, {"12건 등록", "13건 등록", ["Record"]} }
      .each { |a, b, kinds| {b, moved.call(a, b)}.should eq({b, kinds}) }
  end

  it "takes the numbers of two orders for the same, however far apart" do
    answer = ->(text : String) { Gori::Probe::Active::CsrfAnswer.new(200, "HTTP/1.1 200 OK\r\n\r\n".to_slice, text) }
    { {"OK|270102091502", "OK|270102160733"}, { %({"data":{"orderNo":"3829104756"}}), %({"data":{"orderNo":"7710293845"}}) }, { %({"regDt":"202701021234"}), %({"regDt":"202701021607"}) } }
      .each { |a, b| answer.call(b).as_captured?(answer.call(a)).should be_true, b }
    answer.call(%({"code":100000403})).as_captured?(answer.call(%({"code":100000200}))).should be_false
  end

  it "compares a long list of numbers in linear time" do
    list = ->(n : Int32) { "[#{(1..40_000).join(',')},#{n}]" }
    Time.measure { Gori::Probe::Active::CsrfAnswer.alike?(list.call(7), list.call(900)).should be_false }.should be < 1.second
  end

  # A page that has the words for later is no refusal, and one that is nothing else but its script is.
  it "reads the script of a page that has nothing else" do
    refusal = ->(text : String) { Gori::Probe::Active::CsrfAnswer.new(200, "HTTP/1.1 200 OK\r\n\r\n".to_slice, text).refusal? }
    refusal.call(%(<script>alert("Invalid security token. Please reload.");history.back();</script>)).should be_true
    refusal.call(%(<html><title>Error</title><script>alert("CSRF token mismatch");location.href="/";</script></html>)).should be_true
    refusal.call(%(<h1>Saved</h1><script>var texts = {expired: "Your session has expired"}</script>)).should be_false
    refusal.call(%(<h1>Saved</h1><script>$(document).ajaxError(function(e, x) { if (x.status == 419) alert("Your session has expired") })</script>)).should be_false
    refusal.call(%(<h1>Saved</h1><script>$("#f").on("x", function() { if (bad) { log(1); toastr.error("Invalid token") } else alert("Invalid token") })</script>)).should be_false
    refusal.call("<p>Invalid token</p>").should be_true
    # Or beside what a page has all the same, and where the script shows it.
    alert = %(<script>alert("Invalid security token. Please reload.");history.back();</script>)
    {"<html><head><style>body{margin:0}</style></head>#{alert}", "<!-- a > b -->#{alert}", "#{alert}&nbsp;<noscript>Please enable it</noscript>", "#{alert}<a href=/>Back</a>",
     %(<h1>Shop</h1><script>$(function(){ if (typeof toastr !== "undefined") { toastr.error("Your session has expired"); } });</script>),
     %(<h1>Shop</h1><script>M.toast({html: "Invalid CSRF token"})</script>), %(<h1>Shop</h1><script>window.flash = {"type":"error","text":"Invalid CSRF token"};</script>),
     %(<h1>Shop</h1><script>document.getElementById("m").innerHTML = "Invalid CSRF token";</script>),
     %(<h1>Shop</h1><script>function init() { if (a) { b(); } } if (top != self) top.location = location; toastr.error("CSRF token mismatch")</script>),
     %(<h1>Shop</h1><script>toastr.error("CSRF token mismatch")</script>), %(<h1>Shop</h1><script>Swal.fire("Error", "Your session has expired")</script>)}
      .each { |text| refusal.call(text).should be_true, text }
  end

  it "reads the message that a cookie holds as JSON in base64" do
    told = ->(text : String) {
      head = "HTTP/1.1 302 Found\r\nLocation: /a\r\nSet-Cookie: flash=#{Base64.urlsafe_encode(text)}--c2lnbmF0dXJlc2ln; Path=/\r\n\r\n"
      Gori::Probe::Active::CsrfAnswer.new(302, head.to_slice, "")
    }
    told.call(%({"success":"Your address was saved"})).as_captured?(told.call(%({"success":"Your address was saved"}))).should be_true
    told.call(%({"error":"Invalid token, try it again"})).as_captured?(told.call(%({"success":"Your address was saved"}))).should be_false
  end
end
