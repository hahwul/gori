require "../../spec_helper"
require "../../support/probe_harness"

private LOW  = Gori::Store::Severity::Low
private INFO = Gori::Store::Severity::Info

private def decided(store, target : String, body : String, *, type = "application/json", status = 200, method = "POST", host = "acme.test", headers = "")
  detail = probe_capture_flow(store, "HTTP/1.1 #{status} OK\r\nContent-Type: application/json\r\n\r\n", status: status, host: host,
    content_type: "application/json", body: "{}", target: target, method: method, req_body: body,
    req_headers: "Content-Type: #{type}\r\n#{headers}")
  probe_check(Gori::Probe::Passive::ClientDecides.new, detail).map { |d| {d.severity, d.evidence} }
end

describe Gori::Probe::Passive::ClientDecides do
  it "flags the result of a check or a payment" do
    with_store do |store|
      {
        %({"phone":"010","otp_verified":true})           => "otp_verified=true (JSON)",
        %({"user":{"isEmailVerified":"true"}})           => "isEmailVerified=true (JSON)",
        %({"kycApproved":1})                             => "kycApproved=1 (JSON)",
        %({"skipOtp":true})                              => "skipOtp=true (JSON)",
        %({"orderId":7,"payment_status":"PAID"})         => "payment_status=PAID (JSON)",
        %({"orderId":7,"isPaid":true})                   => "isPaid=true (JSON)",
        %({"captcha-verified":"yes","otpVerified":true}) => "captcha-verified=yes (JSON), otpVerified=true (JSON)",
      }.each { |body, evidence| decided(store, "/api/signup/complete", body).should eq([{LOW, evidence}]), body }
      decided(store, "/pay/return", "order_id=7&transactionStatus=success", type: "application/x-www-form-urlencoded").should eq([{LOW, "transactionStatus=success (form)"}])
    end
  end

  it "flags the price of an order as information" do
    with_store do |store|
      decided(store, "/api/checkout", %({"items":[{"sku":"A-1","qty":2,"unit_price":19.9}],"total":39.8,"discount":0}))
        .should eq([{INFO, "unit_price (JSON), total (JSON)"}])
      decided(store, "/orders", "product_id=7&price=100", type: "application/x-www-form-urlencoded").should eq([{INFO, "price (form)"}])
    end
  end

  it "says nothing about a question, a result that is no, or a refusal" do
    with_store do |store|
      [%({"filter":{"emailVerified":true}}), %({"otp_verified":false}), %({"payment_status":"pending"}), %({"where":{"isPaid":true}}), %({"email":"verified@a.test"}),
       %({"verified_at":"2026-01-01"}), %({"termsApproved":true}), %({"approved":true})].each do |body|
        decided(store, "/api/users/search", body).should be_empty, body
      end
      decided(store, "/api/x", %({"otpVerified":true}), status: 400).should be_empty
      decided(store, "/api/x", %({"otpVerified":true}), method: "GET").should be_empty
    end
  end

  it "leaves out administrators, analytics, signed answers and another site's checkout" do
    with_store do |store|
      flag = %({"emailVerified":true,"unit_price":5,"sku":"a"})
      decided(store, "/admin/users/7", flag).should be_empty
      decided(store, "/api/track", flag).should be_empty
      decided(store, "/v1/batch", %({"writeKey":"k","emailVerified":true})).should be_empty
      decided(store, "/pay/return", %({"payment_status":"paid","signature":"8f7e6d5c4b3a29188f7e6d5c4b3a2918"})).should be_empty
      decided(store, "/v1/payment", %({"sku":"a","price":5}), host: "pay.test", headers: "Origin: https://acme.test\r\n").should be_empty
    end
  end

  it "does not take an amount to send, or a price in a search, for one" do
    with_store do |store|
      decided(store, "/api/payments/transfer", %({"to":"bob","total":50})).should be_empty
      decided(store, "/api/search", %({"item":"a","price":50})).should be_empty
      decided(store, "/api/checkout", %({"sku":"a","price":0})).should be_empty
    end
  end

  it "says nothing about a list asked for with a POST" do
    with_store do |store|
      {
        "/api/my/orders"     => %({"orderStatus":"COMPLETED","pageNo":1,"pageSize":10}),
        "/api/orders/list"   => %({"paymentStatus":"PAID"}),
        "/api/orders/table"  => %({"draw":1,"invoiceStatus":"PAID"}),
        "/api/order/history" => %({"isPaid":true,"sort":"createdAt","productId":7,"price":10}),
        "/graphql"           => %({"query":"query Orders($s:S!){ orders(s:$s){id} }","variables":{"orderStatus":"COMPLETED"}}),
      }.each { |target, body| decided(store, target, body).should be_empty, target }
    end
  end

  it "says nothing about settings, an exchange's order or a count" do
    with_store do |store|
      {
        "/api/me/notifications" => %({"disableEmail":true,"disableSms":true}),
        "/api/members"          => %({"email":"b@b.test","skipEmail":true}),
        "/api/leave/7"          => %({"isApproved":true,"comment":"ok"}),
        "/api/v1/order"         => %({"symbol":"BTCUSDT","side":"BUY","quantity":"0.01","price":"42000"}),
        "/api/tasks/reorder"    => %({"itemId":7,"total":12}),
        "/api/order/save"       => %({"total":153,"productId":""}),
      }.each { |target, body| decided(store, target, body).should be_empty, target }
    end
  end

  it "flags what payment services name otherwise" do
    with_store do |store|
      {
        "/payments/complete"  => %({"success":true,"imp_uid":"imp_1","merchant_uid":"ORD-7","status":"paid"}),
        "/api/orders/7/pay"   => %({"id":"5O19","status":"COMPLETED"}),
        "/api/payment/notify" => %({"transaction_status":"settlement"}),
        "/api/kyc/finish"     => %({"kycStatus":"approved"}),
      }.each { |target, body| decided(store, target, body).map(&.[0]).should eq([LOW]), target }
      decided(store, "/api/orders/7", %({"status":"paid"})).should be_empty
      decided(store, "/create-payment-intent", %({"items":[{"id":"xl-tshirt","amount":1000}]})).should eq([{INFO, "amount (JSON)"}])
      order = %({"query":"mutation CreateOrder($i:I!){ createOrder(i:$i){id} }","variables":{"productId":7,"unitPrice":19.9}})
      decided(store, "/graphql", order).should eq([{INFO, "unitPrice (JSON)"}])
    end
  end

  it "leaves out exports, preferences, administrators' hosts and an order at a broker" do
    with_store do |store|
      {
        "/api/orders/export"    => %({"orderStatus":"COMPLETED"}),
        "/api/reports/sales"    => %({"orderStatus":"COMPLETED"}),
        "/api/me/view"          => %({"columns":{"orderStatus":true}}),
        "/api/me/notifications" => %({"email":{"invoicePaid":true}}),
        "/api/forms/7"          => %({"disableCaptcha":true}),
        "/api/orders/place"     => %({"productId":7,"transaction_type":"BUY","quantity":1,"price":1500}),
        "/api/recorder"         => %({"itemId":7,"price":5}),
        "/graphql"              => %([{"operationName":"Orders","variables":{"orderStatus":"COMPLETED"},"query":"query Orders { orders { id } }"}]),
        "/gql"                  => %({"operationName":"GetOrders","variables":{"orderStatus":"COMPLETED"},"extensions":{"persistedQuery":{"version":1}}}),
      }.each { |target, body| decided(store, target, body).should be_empty, target }
      paid = %({"paymentStatus":"paid"})
      decided(store, "/api/orders/7", paid, host: "admin.acme.test").should be_empty
      decided(store, "/api/orders/7", paid).size.should eq(1)
      decided(store, "/api/billing/checkout", %({"planId":7,"price":5}), host: "dashboard.acme.test").should eq([{INFO, "price (JSON)"}])
    end
  end

  it "reads a status in every form it is sent in" do
    with_store do |store|
      form = "application/x-www-form-urlencoded"
      {"response[status]=successful&response[tx_ref]=A7", "response%5Bstatus%5D=successful&response%5Btx_ref%5D=A7", "data=%7B%22status%22%3A%22paid%22%2C%22tx_ref%22%3A%22A7%22%7D",
       "data=%7B%22status%22%3A+%22paid%22%2C+%22tx_ref%22%3A+%22A7%22%7D"}.each do |body|
        decided(store, "/payment/verify", body, type: form).size.should eq(1), body
      end
      parts = %(--x\r\nContent-Disposition: form-data; name="status"\r\n\r\npaid\r\n--x\r\nContent-Disposition: form-data; name="tx_ref"\r\n\r\nA7\r\n--x--\r\n)
      decided(store, "/payment/verify", parts, type: "multipart/form-data; boundary=x").size.should eq(1)
    end
  end

  it "is not silenced by an event, a limit or a mac that belongs to the order" do
    with_store do |store|
      order = %("ticketId":7,"quantity":2,"price":50)
      [%({"eventName":"Rock Night",#{order}}), %({"items":[{"sku":"a","limit":5,"price":50}]}), %({"mac":"AA:BB:CC:DD:EE:FF",#{order}})].each do |body|
        decided(store, "/api/checkout", body).size.should eq(1), body
      end
    end
  end

  it "takes a null for no value, and reads the JSON of a form" do
    with_store do |store|
      decided(store, "/api/order", %({"productId":null,"price":5})).should be_empty
      decided(store, "/api/order", %({"status":"completed","transactionId":null})).should be_empty
      form = %(--x\r\nContent-Disposition: form-data; name="request"; filename="blob"\r\nContent-Type: application/json\r\n\r\n{"otpVerified":true}\r\n--x--\r\n)
      decided(store, "/api/x", form, type: "multipart/form-data; boundary=x").should eq([{LOW, "otpVerified=true (multipart)"}])
    end
  end

  it "does not read the host of a plain HTTP request as its path" do
    with_store do |store|
      recorder = %({"itemId":7,"price":5})
      decided(store, "http://orders.acme.test/api/recorder", recorder, host: "orders.acme.test").should be_empty
      decided(store, "http://shop.acme.test/api/checkout", recorder, host: "shop.acme.test").size.should eq(1)
    end
  end

  it "judges a rewritten request by the path and the method it had" do
    with_store do |store|
      sent = "HTTP/1.1\r\nHost: acme.test\r\nContent-Type: application/json\r\n\r\n"
      { {"POST /api/orders/7/pay2", "POST /api/orders/7/pay", 1}, {"POST /api/orders/7/pay", "POST /api/orders/7/save", 0},
       {"GET /api/orders/7/pay", "POST /api/orders/7/pay", 1} }.each do |now, before, count|
        method, _, target = now.partition(' ')
        request = Gori::Store::CapturedRequest.new(created_at: 1_000_i64, scheme: "https", host: "acme.test", port: 443, method: method, target: target,
          http_version: "HTTP/1.1", head: "#{now} #{sent}".to_slice, body: %({"id":"5","status":"COMPLETED"}).to_slice, source: Gori::FlowSource::Kind::Proxy)
        request.rewrite = Gori::Store::Rewrite.new([Gori::Store::RuleRef.new(Gori::Store::RuleScope::Project, 1_i64)], "#{before} #{sent}".to_slice, nil)
        id = store.insert_flow(request)
        store.update_response(Gori::Store::CapturedResponse.new(flow_id: id, status: 200, head: "HTTP/1.1 200 OK\r\n\r\n".to_slice, body: "{}".to_slice,
          reason: "OK", content_type: nil, duration_us: 1_i64))
        probe_check(Gori::Probe::Passive::ClientDecides.new, store.get_flow_for_scan(id, 65_536).not_nil!).size.should eq(count), "#{before} -> #{now}"
      end
    end
  end

  it "leaves somebody else's badge, a kind of leave and what a feature service is told alone" do
    with_store do |store|
      {
        %({"postId":1,"text":"hi","replyTo":{"id":2,"user":{"id":3,"isVerified":true}}}), %({"productId":3,"seller":{"id":4,"isVerified":true}}),
        %({"name":"Annual","isPaid":true,"days":15}), %({"user_id":"48213","user_properties":{"emailVerified":true}}),
        %({"attributes":{"id":"48213","emailVerified":true},"forcedVariations":{}}), %({"user":{"custom":{"isVerified":true}},"statsigMetadata":{"sdkType":"js"}}),
      }.each { |body| decided(store, "/api/things", body).should be_empty, body }
      decided(store, "/api/things", %({"user":{"id":3,"isVerified":true}})).should eq([{LOW, "isVerified=true (JSON)"}])
      decided(store, "/api/things", %({"data":{"attributes":{"emailVerified":true}}})).should eq([{LOW, "emailVerified=true (JSON)"}])
    end
  end

  it "reads the state of a step, an order that says it is paid, and an amount however it is written" do
    with_store do |store|
      decided(store, "/api/auth/register", %({"phone":"010","otpStatus":"verified"})).should eq([{LOW, "otpStatus=verified (JSON)"}])
      decided(store, "/api/orders/12", %({"orderId":12,"paid":true})).should eq([{LOW, "paid=true (JSON)"}])
      {
        %({"amount":{"value":1999,"currency":"EUR"},"items":[{"id":"a","quantity":1}]}) => "value (JSON)",
        %({"items":[{"id":"a","quantity":1,"price":"$19.99"}]})                         => "price (JSON)",
        %({"items":[{"id":"a","quantity":1,"price":"19.99 USD"}]})                      => "price (JSON)",
        %({"items":[{"id":"a","quantity":1}],"amountInCents":1999})                     => "amountInCents (JSON)",
        %({"itemId":1,"qty":1,"orderAmt":15000})                                        => "orderAmt (JSON)",
      }.each { |body, evidence| decided(store, "/api/checkout", body).should eq([{INFO, evidence}]), body }
      decided(store, "/api/checkout", %({"items":[{"id":"a","quantity":1,"price":"$0.00"}]})).should be_empty
    end
  end

  it "knows what is paid for by its price, and payroll for none" do
    with_store do |store|
      decided(store, "/api/fines/7", %({"isPaid":true,"amount":50})).should eq([{LOW, "isPaid=true (JSON)"}])
      decided(store, "/api/tickets", %({"isPaid":true,"price":20})).should eq([{LOW, "isPaid=true (JSON)"}])
      {"/api/payroll/leave" => %({"paid":true,"days":2}), "/api/time-off" => %({"paid":true,"payPeriod":"2026-12"}), "/api/leave" => %({"isPaid":true,"days":2}), "/api/absence" => %({"paid":true,"total":3}), "/api/shifts" => %({"break":{"paid":true},"cost":3}),
       "/api/checkout" => %({"productId":"7","total":"0,00 €"})}.each { |path, body| {path, decided(store, path, body)}.should eq({path, [] of {Gori::Store::Severity, String}}) }
    end
  end

  it "does not take an order's progress for its payment" do
    with_store do |store|
      [%({"orderStatus":"completed"}), %({"order_status":"approved"}), %({"orderState":"COMPLETE"}), %({"orderCompleted":true})].each { |body| decided(store, "/api/orders/7", body, method: "PATCH").should be_empty, body }
      [%({"orderStatus":"paid"}), %({"orderStatus":"COMPLETED","transactionId":"T-1"}), %({"paymentStatus":"completed"}), %({"orderPaid":true})].each { |body| decided(store, "/api/orders/7", body, method: "PATCH").size.should eq(1), body }
    end
  end

  it "reads the flags and prices of Korean shops" do
    with_store do |store|
      form = "application/x-www-form-urlencoded"
      %w[smsAuthYn hpCertYn emailVerifyYn phoneVerifiedYn].each { |name| decided(store, "/member/joinProc.do", "userId=ann&#{name}=Y", type: form).should eq([{LOW, "#{name}=Y (form)"}]) }
      {"authYn=Y", "smsYn=Y", "emailYn=Y", "useYn=Y", "smsAuthYn=N"}.each { |pair| decided(store, "/member/joinProc.do", "userId=ann&#{pair}", type: form).should be_empty, pair }
      decided(store, "/order/orderProc.do", "prdCd=P100&ordAmt=12000", type: form).should eq([{INFO, "ordAmt (form)"}])
      decided(store, "/api/order", %({"items":[{"productId":1,"salePrc":12000}]})).should eq([{INFO, "salePrc (JSON)"}])
    end
  end

  it "tells a wish to be asked for a code, a share and a kitchen from the result of a check or a payment" do
    with_store do |store|
      form = "application/x-www-form-urlencoded"
      { {"/mypage/security/update.do", "smsAuthYn=Y"} => 0, {"/api/vote/create", "phoneAuthYn=Y"} => 0, {"/api/sms/request", "smsAuthYn=Y"} => 0, {"/member/memberSearch.do", "selfCertYn=Y"} => 0, {"/trade/order.do", "isuCd=005930&prdCd=A1&ordPrc=71000&qty=10"} => 0, {"/member/join.do", "smsAuthYn=Y"} => 1, {"/api/order/update", "orderStatus=completed"} => 0,
       {"/api/checkout/complete", "orderStatus=COMPLETED"} => 1, {"/api/order", "orderStatus=APPROVED&payerID=X1"} => 1, {"/api/order", "prdCd=005930&ordPrc=71000&ordQty=10&bnsTp=2"} => 0,
       {"/api/checkout", "amount=5000&currency=usd&prod=true"} => 0, {"/api/order", "prodCd=A1&ordAmt=71000"} => 1 }.each { |(path, body), count| decided(store, path, body, type: form).size.should eq(count), "#{path} #{body}" }
    end
  end

  it "reads the result of a payment where the page comes back from the payment window" do
    with_store do |store|
      paid = %({"imp_uid":"imp_448280090638","status":"paid"})
      {"/pay/complete", "/api/payComplete.do", "/pay/result"}.each { |path| {path, decided(store, path, paid)}.should eq({path, [{LOW, "status=paid (JSON)"}]}) }
      # The number alone is how it should be done.
      decided(store, "/pay/complete", %({"imp_uid":"imp_448280090638","merchant_uid":"A1"})).should be_empty
      decided(store, "/pay/complete", %({"imp_uid":"imp_448280090638","status":"cancelled"})).should be_empty
      {"/payroll/confirm", "/pay/approve", "/pay/bills/12", "/replay/result", "/display/complete"}
        .each { |path| {path, decided(store, path, %({"transactionId":"T1","status":"success"}))}.should eq({path, [] of {Gori::Store::Severity, String?}}) }
    end
  end
end
