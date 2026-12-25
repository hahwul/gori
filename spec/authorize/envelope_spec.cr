require "../support/unit"
require "../../src/gori/authorize/envelope"

private alias Envelope = Gori::Authorize::Envelope

private def read(body : String) : Envelope
  Envelope.read(body.to_slice).not_nil!
end

describe Gori::Authorize::Envelope do
  it "is blank when there is a place for data and none in it" do
    ["[]", "null", "{}", "[null]", %({"items":[],"total":0,"page":1,"hasNext":false}), %({"code":0,"message":"ok","data":null}),
     %({"data":{"list":[],"totalCount":0}}), %({"content":[],"pageable":{"offset":0},"sort":{"sorted":false},"empty":true})].each do |body|
      read(body).blank?.should be_true, body
      read(body).failed?.should be_false, body
    end
  end

  it "is not when any value is unaccounted for, or there is no place for one" do
    [%({"owner":"alice","orders":[]}), %({"items":[{"id":1}]}), %({"balance":0}), %({"active":false}), %({"messages":["hi"]}),
     %({"messages":[],"unread":3}), %({"success":true}), %({"status":"UP"}), %({"count":3}), %({"data":{"id":7}}), "0", %("x")].each do |body|
      Envelope.read(body.to_slice).try(&.blank?).should_not be_true, body
    end
  end

  it "takes no record for a list's own fields" do
    [%({"total":129900,"count":3,"coupon":null}), %({"first":"Alice","last":"Kim","middle":null}), %({"number":"INV-91","total":0,"memo":null}),
     %({"page":{"title":"Layoffs","body":"x"},"user":null}), %({"links":[{"url":"/salary","title":"Salaries"}],"tags":[]}),
     %({"message":"The vault code is 7741","attachments":[]}), %({"status":"SHIPPED","courier":null}), %({"data":{"title":"x","message":"y"},"next":null}),
     %({"success":true,"data":null,"redirectUrl":"https://s3.test/x?sig=1"})].each do |body|
      read(body).blank?.should be_false, body
    end
    [%({"items":[],"next":"/orders?page=2","sort":"id,desc","links":[{"rel":"self","href":"/orders"}]}), %({"code":"E200","message":"ok","data":[]}),
     %({"items":[],"_links":{"self":{"href":"/orders"}},"page":{"size":20,"totalElements":0}})].each do |body|
      read(body).blank?.should be_true, body
    end
  end

  it "knows a failure that holds no data" do
    [%({"success":false,"message":"no such order"}), %({"error":"boom"}), %({"error":{"message":"x","type":"y"}}),
     %({"errors":[{"message":"x"}],"data":{"me":null}}), %({"status":"error","message":"x"}), %({"result":"FAIL"}),
     %({"code":404,"message":"x"}), %({"header":{"resultCode":"500","resultMsg":"x"},"body":null}), %({"success":false,"redirect":"/home"}),
     %({"timestamp":1,"status":500,"error":"Internal","path":"/a"})].each do |body|
      read(body).failed?.should be_true, body
      read(body).refusal.should be_nil, body
    end
  end

  it "takes no record for one" do
    [%({"status":"error","job":"nightly","finished":true}), %({"code":403,"name":"Room 403"}), %({"error":0,"message":"ok"}),
     %({"error":null,"errors":[],"data":[1]}), %({"code":403}), %({"code":403,"success":true,"message":"found"}),
     %({"errorCode":"0","message":"no error"}), %({"errCode":"0000","errMsg":"정상 처리"}), %({"errcode":0,"errmsg":"request:ok"}),
     %({"status":"rejected","reason":"income below 40000"}), %({"status":"failed","time":"2026-01-04"}),
     %({"errors":[{"row":7,"email":"kim@acme.test"}],"total":1}), %({"data":{"me":{"id":1},"other":null},"errors":[{"message":"x"}]})].each do |body|
      read(body).failed?.should be_false, body
    end
  end

  it "says when the failure is about the requester, by its code or in words" do
    read(%({"code":401,"msg":"x"})).refusal.should eq("with error code 401")
    read(%({"success":false,"message":"You do not have permission"})).refusal.should eq("with a denial")
    read(%({"errcode":48001,"errmsg":"api unauthorized"})).failed?.should be_true
    read(%({"header":{"isSuccessful":false,"resultCode":-1,"resultMessage":"권한이 없습니다"}})).refusal.should eq("with a denial")
    read(%({"jsonrpc":"2.0","id":18,"error":{"code":-32001,"message":"Not authorized"}})).refusal.should eq("with a denial")
    read(%({"code":4030,"message":"권한이 없습니다.","data":null})).refusal.should eq("with a denial")
    read(%({"data":{"order":null},"errors":[{"message":"Not allowed"}]})).refusal.should eq("with a denial")
    read(%({"note":"access denied for bob","id":4})).refusal.should be_nil
  end

  it "takes no request to sign in again after a success for a refusal" do
    read(%({"success":true,"message":"Password changed. Please log in again."})).refusal.should be_nil
    read(%({"code":0,"message":"비밀번호가 변경되었습니다. 다시 로그인해 주세요. 로그인이 필요합니다."})).refusal.should be_nil
    read(%({"code":12,"message":"저장 권한이 없습니다."})).refusal.should eq("with a denial")
  end

  it "says when it is a load limit's" do
    read(%({"code":429,"message":"slow down"})).busy?.should be_true
    read(%({"success":false,"error":"RATE_LIMITED"})).busy?.should be_true
    read(%({"success":false,"message":"Too many requests, please try again later"})).busy?.should be_true
    read(%({"success":false,"message":"no such order"})).busy?.should be_false
  end

  it "reads nothing but a short JSON document" do
    ["", "<html></html>", %({"code":401,"message"), %({"code":401,"message":"#{"x" * Gori::Authorize::Refusal::ENVELOPE_MAX}"})].each do |body|
      Envelope.read(body.to_slice).should be_nil
    end
    read(%({"success":false,"message":"\xff\xfe"})).failed?.should be_true
  end
end
