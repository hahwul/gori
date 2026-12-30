require "../../spec_helper"

private alias Served = Gori::Probe::Active::ServedData

describe Served do
  it "takes a refusal for none, in the words of many an API" do
    [
      %({"error_code":110,"error_msg":"Access token invalid or no longer valid"}), %({"status_code":8,"status_msg":"用户未登录"}),
      %({"code":-101,"message":"账号未登录","ttl":1}), %({"resultCode":"E401","resultMsg":"로그인이 필요합니다."}),
      %({"rtnCd":"401","rtnMsg":"no session"}), %({"respCode":"9001","respMsg":"login"}), %({"rt_cd":"1","msg_cd":"EGW00121","msg1":"기간이 만료된 token 입니다."}),
      %({"response":{"header":{"resultCode":"22","resultMsg":"LIMITED"}}}), %({"resultCode":"E0001","errorMessage":"ログインしてください"}),
      %({"OpenAPI_ServiceResponse":{"cmmMsgHeader":{"errMsg":"SERVICE ERROR","returnAuthMsg":"KEY","returnReasonCode":"30"}}}),
      %({"stat":"fail","code":99,"message":"Insufficient permissions"}), %({"status":"fail","data":{"token":"Token is missing"}}),
      %({"result":null,"targetUrl":null,"success":false,"error":{"code":0,"message":"Current user did not login"},"unAuthorizedRequest":true,"__abp":true}),
      %({"kind":"Status","apiVersion":"v1","metadata":{},"status":"Failure","message":"users is forbidden","reason":"Forbidden","code":403}),
      %({"errors":[{"message":"Not authenticated","path":["users"],"extensions":{"code":"UNAUTHENTICATED"}}],"data":{"users":null}}),
      %({"code":16,"message":"no","details":[{"@type":"type.googleapis.com/google.rpc.ErrorInfo","reason":"X","domain":"acme"}]}),
      %({"detail":"Given token not valid","code":"token_not_valid","messages":[{"token_class":"AccessToken","message":"expired"}]}),
      %({"api":"mtop.x","data":{},"ret":["FAIL_SYS_SESSION_EXPIRED::Session"],"v":"1.0"}), %({"code":401,"redirect":"/login"}),
      %({"errors":[{"message":"no","locations":[{"line":1,"column":2}],"path":["users"],"extensions":{"code":"FORBIDDEN"}}],"data":{"users":null}}), %({"success":false,"loginUrl":"/login"}), %({"needLogin":true}), %({"result":"NOT_LOGIN"}),
      "false", "0", %(""), "-1", %("fail"), "null", "\uFEFF" + %({"code":401,"message":"no"}), ")]}',\n" + %({"code":401,"message":"no"}),
      "<script>location.href='/login'</script>", "<script>location.href='/console/start'</script>",
      "<html><script>alert('세션이 종료되었습니다.');history.back();</script></html>",
      "<response><header><resultCode>30</resultCode><resultMsg>NO KEY</resultMsg></header></response>",
      "ERROR\nUnauthorized: token expired\n", "code=401\nmessage=Unauthorized\n", "callback({\n  \"code\": 401,\n  \"message\": \"Unauthorized\"\n});",
      "Notice: Undefined index: uid in /srv/a.php on line 7\n{\"code\":401,\"message\":\"Unauthorized\"}",
      %({"code":"E401","url":"/index.do"}), %({"code":"NEED_LOGIN","url":"https://acme.test/main"}), %({"status":"AUTH","path":"/api/v1/admin/x"}),
      %({"result":"N","url":"/main.do"}), %({"needLogin":true,"url":"/"}), %({"status":"fail","message":"no","server":"web01"}), %(<meta http-equiv="refresh" content="0;url=/login">), "로그인이 필요합니다.",
      "<error><message>인증이 필요합니다</message></error>",
      "<r><errMsg>SERVICE ERROR</errMsg><returnReasonCode>30</returnReasonCode></r>", %({"code":401,"message":"\xC0\xDA"}), "Please log in to continue", "", "  ",
    ].each { |page| Served.held?(page).should be_false, page }
  end

  it "takes a page of a list with nothing on it for none" do
    [
      %({"data":[],"links":{"first":"/x?page=1","last":"/x?page=1"},"meta":{"current_page":1,"path":"https://acme.test/x"}}),
      %({"current_page":1,"data":[],"first_page_url":"/x?page=1","last_page":1,"links":[{"url":null,"label":"Previous","active":false}]}),
      %({"content":[],"pageable":{"sort":{"sorted":false},"pageSize":20},"last":true,"totalElements":0,"size":20,"first":true}),
      %({"links":{"self":"https://acme.test/x"},"data":[]}), %({"_embedded":{"users":[]},"_links":{"self":{"href":"/x"}},"page":{"size":20,"number":0}}),
      %({"@odata.context":"https://acme.test/$metadata#Users","value":[]}), %({"object":"list","data":[],"has_more":false,"url":"/v1/x"}),
      %({"took":3,"timed_out":false,"_shards":{"total":1,"successful":1},"hits":{"total":{"value":0,"relation":"eq"},"max_score":null,"hits":[]}}),
      %({"code":"0000","message":"ok","data":{"list":[],"totalCount":0,"pageNo":1}}), %({"records":[],"total":0,"size":10,"current":1,"orders":[]}),
      %({"resultCode":"0000","resultMsg":"SUCCESS","data":[]}), "[]", "{}", "[{}]",
    ].each { |page| Served.held?(page).should be_false, page }
  end

  it "takes data for data, whatever stands around it" do
    [
      %({"users":[{"id":1,"email":"alice@acme.test"}]}), %({"id":7,"name":"Alice","tags":[]}), %({"id":7,"status":"open","items":[]}),
      %({"warning":"v1 is deprecated","users":[{"id":1}]}), %({"code":0,"message":"ok","data":{"name":"Alice"}}), %({"status":200,"info":{"db":"prod-1"}}),
      %({"message":"ok","result":5}), %({"count":5120}), %({"total":5120}), %({"code":0,"data":{"total":5120}}),
      %({"url":"https://files.acme.test/users.csv?sig=abc"}), %({"success":true,"url":"https://files.acme.test/users.csv"}),
      %({"id":7,"status":"failed","host":"db-1"}), %({"errors":[{"message":"x"}],"data":{"users":[{"id":1}]}}), %(["alice","bob"]), "[1,2]",
      %({"data":[{"id":1}],"links":{},"meta":{}}), %({"zipCode":"04524"}), "id,email\n7,alice@acme.test,address not found\n", "<user><name>alice</name></user>",
      "<r><errorMessage></errorMessage><name>alice</name></r>", %({"name":"\xC0\xDA"}),
      "<rsp><resultCode>00</resultCode><user>kim</user></rsp>", "x" * 3000,
      "<list><item><name>김철수</name><grade>관리 권한이 있음, 인증이 완료됨</grade></item></list>", %({"errors":[{"id":1,"user":"kim","stack":"NullPointerException"}]}),
      "<table><tr><td>kim</td></tr></table><script>function out(){location.href='/login?out=1'}</script>",
      # A record with an empty list or a text that is not there.
      %({"_id":"64f1","email":"kim@acme.test","role":"admin","items":[]}), %({"userId":7,"email":"kim@acme.test","records":[]}),
      %({"postId":7,"author":"kim","email":"kim@acme.test","content":null}), %({"key":"smtp.host","owner":"kim","value":null}),
      %({"orderNo":"A-1001","customer":"kim","items":[]}), %({"items":[],"users":[{"email":"kim@acme.test"}]}),
      # What a list of errors is called as well.
      %({"messages":[{"from":"kim","text":"the door code is 4471"}]}), %({"detail":{"orderId":7,"customer":"kim"}}), %({"details":[{"sku":"A1","buyer":"kim"}]}),
      %({"resultCode":"0000","resultMsg":"정상","detail":{"memberName":"kim"}}), %({"message":"ok","metadata":{"owner":"kim"}}),
      # Something that failed, and is on record.
      %({"id":12,"status":"failed","error":"timeout","createdBy":"kim@acme.test"}), %({"id":17,"applicant":"kim","status":"denied","reason":"no budget"}),
      %({"sent":120,"success":0,"bounced":120}), %({"code":0,"data":{"id":17,"user":"kim","status":"failed","message":"card declined"}}),
      %({"message":"ok","url":"https://files.acme.test/x/7.pdf?sig=1"}),
    ].each { |page| Served.held?(page).should be_true, page }
  end

  it "reads what is nested deep in linear time" do
    ["{\"items\":[{\"error\":" * 200 + "7" + "}]}" * 200, "{\"error\":" * 280 + "{}" + ",\"details\":[1]}" * 280,
     "{\"errors\":[" * 180 + "1" + "],\"messages\":[1],\"url\":\"/a/b\"}" * 180, "{\"data\":" * 400 + "[]" + ",\"userId\":7}" * 400].each do |page|
      page.bytesize.should be <= Served::SHORT
      Time.measure { Served.held?(page) }.should be < 200.milliseconds
    end
  end

  it "reads any member names in linear time" do
    page = %({"#{"resp" * 1500}x":1,"#{"a" * 1500}":"#{"http-equiv=refresh" * 20}"})
    Time.measure { Served.held?(page) }.should be < 200.milliseconds
  end
end
