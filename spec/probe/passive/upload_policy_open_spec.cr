require "../../spec_helper"
require "../../support/probe_harness"
require "base64"

private HIGH = Gori::Store::Severity::High
private LOW  = Gori::Store::Severity::Low

private def policy(*conditions : String, expiration = "2049-12-30T12:00:00.000Z") : String
  %({"expiration":"#{expiration}","conditions":[#{conditions.join(',')}]})
end

private def encoded(*conditions : String, **options) : String
  Base64.strict_encode(policy(*conditions, **options))
end

private def found(store, body : String, ct = "application/json", status = 200) : Array({Gori::Store::Severity, String?})
  detail = probe_capture_flow(store, "HTTP/1.1 #{status} OK\r\nContent-Type: #{ct}\r\n\r\n", status: status, content_type: ct, body: body)
  probe_check(Gori::Probe::Passive::UploadPolicyOpen.new, detail).map { |d| {d.severity, d.evidence} }
end

private BUCKET  = %({"bucket":"acme-files"})
private ANY_KEY = %(["starts-with","$key",""])
private OWN_KEY = %({"key":"u/7/avatar.png"})

describe Gori::Probe::Passive::UploadPolicyOpen do
  it "flags a policy that takes any key" do
    with_store do |store|
      blob = encoded(BUCKET, ANY_KEY, %({"acl":"private"}))
      found(store, %({"url":"https://acme-files.s3.amazonaws.com/","fields":{"policy":"#{blob}","x-amz-signature":"00ff"}}))
        .should eq([{HIGH, "bucket acme-files: any key"}])
      found(store, %(<form action="https://acme-files.s3.amazonaws.com/"><input type="hidden" name="policy" value="#{blob}"></form>), "text/html")
        .should eq([{HIGH, "bucket acme-files: any key"}])
      found(store, %(<div data-form="{&quot;policy&quot;:&quot;#{blob}&quot;}"></div>), "text/html")
        .should eq([{HIGH, "bucket acme-files: any key"}])
      found(store, %(var policyBase64 = '#{blob}';), "application/javascript").size.should eq(1)
    end
  end

  it "reads a policy with spaces, line breaks and escaped Base64" do
    with_store do |store|
      {"{ \"expiration\": \"2049-12-30T12:00:00Z\", \"conditions\": [ {\"bucket\": \"b\"}, [\"starts-with\", \"$key\", \"\"], [\"eq\", \"$x-note\", \"???>>>\"] ] }",
       "{\n  \"expiration\": \"2049-12-30T12:00:00Z\",\n  \"conditions\": [\n    {\"bucket\": \"b\"},\n    [\"starts-with\", \"$key\", \"\"]\n  ]\n}",
       "{\r\n\"expiration\": \"2049-12-30T12:00:00Z\",\"conditions\":[{\"bucket\":\"b\"},[\"starts-with\",\"$key\",\"\"]]}"}.each do |text|
        blob = Base64.strict_encode(text)
        {blob, blob.gsub("/", "\\/").gsub("+", "\\u002b").gsub("=", "\\u003d"), Base64.encode(text).gsub("\n", "\\n")}.each do |spelled|
          found(store, %({"Policy":"#{spelled}"})).should eq([{HIGH, "bucket b: any key"}]), spelled
        end
      end
    end
  end

  it "reads the policy of a form whose fields have the value first" do
    with_store do |store|
      field = ->(name : String) { %(<form><input type="hidden" value="#{encoded(BUCKET, ANY_KEY)}" name="#{name}"></form>) }
      found(store, field.call("policy"), ct: "text/html").size.should eq(1)
      found(store, field.call("state"), ct: "text/html").should be_empty
    end
  end

  it "is Low where the key is bound and a public object may be HTML" do
    with_store do |store|
      [%(["starts-with","$Content-Type",""]), %(["starts-with","$Content-Type","text/"]), %({"Content-Type":"text/html"})].each do |type|
        found(store, %({"policy":"#{encoded(BUCKET, OWN_KEY, type, %({"acl":"public-read"}))}"}))
          .should eq([{LOW, "bucket acme-files: HTML (public-read)"}]), type
      end
      found(store, %({"policy":"#{encoded(BUCKET, %(["starts-with","$key","u/7/"]), %(["starts-with","$content-type",""]), %(["starts-with","$acl",""]))}"}))
        .should eq([{LOW, "bucket acme-files: HTML (public-read)"}])
    end
  end

  it "leaves a policy that says what it takes" do
    with_store do |store|
      type, acl = %(["starts-with","$Content-Type",""]), %({"acl":"public-read"})
      {
        encoded(BUCKET, OWN_KEY, type, %({"acl":"private"})),
        encoded(BUCKET, OWN_KEY, type),
        encoded(BUCKET, OWN_KEY, %({"Content-Type":"image/png"}), acl),
        encoded(BUCKET, OWN_KEY, %(["starts-with","$Content-Type","image/png"]), acl),
        encoded(BUCKET, OWN_KEY, %(["starts-with","$Content-Type","image/"]), acl),
        encoded(BUCKET, OWN_KEY, acl, %(["content-length-range",0,1048576])),
        encoded(BUCKET, %(["starts-with","$key","uploads/"]), acl),
        encoded(BUCKET, ANY_KEY, OWN_KEY),
        encoded(BUCKET, acl, %({"success_action_status":"201"})),
        encoded(BUCKET, ANY_KEY, expiration: "1969-12-30T12:00:00Z"),
        encoded(BUCKET, ANY_KEY, expiration: "2015-12-30T12:00:00"),
        encoded(BUCKET, ANY_KEY, expiration: "20151230T120000Z"),
        encoded(BUCKET, ANY_KEY, expiration: "2049-02-30T12:00:00Z"),
        encoded(BUCKET, ANY_KEY, expiration: "2049-12-30T12:00:00+99:99"),
      }.each { |blob| found(store, %({"policy":"#{blob}"})).should be_empty, Base64.decode_string(blob) }
    end
  end

  it "reads a policy behind one with an impossible date" do
    with_store do |store|
      bad, good = encoded(BUCKET, ANY_KEY, expiration: "2049-13-40T99:99:99Z"), encoded(BUCKET, ANY_KEY)
      found(store, %([{"policy":"#{bad}"},{"policy":"#{good}"}])).should eq([{HIGH, "bucket acme-files: any key"}])
    end
  end

  it "flags an OSS policy that does not name the key" do
    with_store do |store|
      size = %(["content-length-range",0,1048576000])
      blob = encoded(size)
      found(store, %({"accessid":"LTAI0","host":"https://acme.oss-cn-hangzhou.aliyuncs.com","policy":"#{blob}","signature":"00ff"})).should eq([{HIGH, "any key"}])
      found(store, %({"policy":"#{encoded(size, %({"x-oss-object-acl":"public-read"}))}","OSSAccessKeyId":"LTAI0"})).should eq([{HIGH, "any key (public-read)"}])
      found(store, %({"policy":"#{encoded(size, %(["starts-with","$key","u/7/"]))}","accessid":"LTAI0"})).should be_empty
      found(store, %({"policy":"#{encoded(size, %(["in","$key",["u/7/a.png"]]))}","accessid":"LTAI0"})).should be_empty
      found(store, %({"policy":"#{blob}","AWSAccessKeyId":"AKIA0"})).should be_empty
      found(store, %({"policy":"#{blob}","GoogleAccessId":"a@b.iam"})).should be_empty
    end
  end

  it "leaves other Base64 behind a policy, a cut one and a page about privacy" do
    with_store do |store|
      blob = encoded(BUCKET, ANY_KEY)
      found(store, %({"policy":"#{Base64.strict_encode(%({"Statement":[{"Resource":"https://d1.cloudfront.net/*","Condition":{"DateLessThan":{"AWS:EpochTime":2524608000}}}]}))}"})).should be_empty
      found(store, %({"policy":"#{PROBE_JWT}"})).should be_empty
      found(store, %({"policy":"#{blob[0, 90]}"})).should be_empty
      found(store, %({"policy":"#{Base64.strict_encode(%({"expiration":5,"conditions":[1,[2],["starts-with",3,4],null],"pad":"#{"x" * 60}"}))}"})).should be_empty
      found(store, %(<a href="/privacy-policy">Privacy policy</a><img src="data:image/png;base64,#{blob}">), "text/html").should be_empty
      found(store, %({"policy":"#{Base64.strict_encode("[" * 6000)}"})).should be_empty
    end
  end

  it "reports a policy once" do
    with_store do |store|
      blob = encoded(BUCKET, ANY_KEY)
      found(store, %([{"policy":"#{blob}"},{"policy":"#{blob}"}])).size.should eq(1)
    end
  end
end
