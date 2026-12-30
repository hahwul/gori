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
end
