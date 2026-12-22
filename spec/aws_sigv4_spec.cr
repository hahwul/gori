require "./spec_helper"

# AWS Signature Version 4 against expected values that do not come from this code.
#
# "published" vectors are AWS's own: the SigV4 test suite, the IAM ListUsers walk-through and the
# S3 "Authorization header" examples, with AWS's example credentials. "derived" vectors come from
# a separate Python implementation (hashlib/hmac/urllib) written from the specification, which
# reproduces all of the published ones.

private alias Sig = Gori::AwsSigv4

private SUITE_KEY = Sig::Credentials.new("AKIDEXAMPLE", "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY")
private S3_KEY    = Sig::Credentials.new("AKIAIOSFODNN7EXAMPLE", "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY")
private SUITE_AT  = Time.utc(2015, 8, 30, 12, 36, 0)
private S3_AT     = Time.utc(2013, 5, 24, 0, 0, 0)

private def sign(method, target, fields, body = "", *, key = SUITE_KEY, service = "service",
                 at = SUITE_AT, also = [] of String)
  Sig.sign(method, target, fields, body.to_slice, key, "us-east-1", service, at, also)
end

private def authorization(result) : String
  result.as(Array({String, String})).to_h["Authorization"]
end

private def signature(result) : String
  authorization(result).split("Signature=")[1]
end

private EXAMPLE = [{"host", "example.amazonaws.com"}]

describe Gori::AwsSigv4 do
  describe "published vectors" do
    it "writes the whole get-vanilla Authorization, dated" do
      added = sign("GET", "/", EXAMPLE).as(Array({String, String}))
      added.should eq([
        {"X-Amz-Date", "20150830T123600Z"},
        {"Authorization", "AWS4-HMAC-SHA256 Credential=AKIDEXAMPLE/20150830/us-east-1/service/aws4_request, " \
                          "SignedHeaders=host;x-amz-date, " \
                          "Signature=5fa00fa31553b73ebf1942676e86291e8372ff2a2260956d9b8aae1d763fbf31"},
      ])
    end

    it "sorts the query" do
      signature(sign("GET", "/?Param2=value2&Param1=value1", EXAMPLE))
        .should eq("b97d918cfa904a5beff61c982a1b6f458b799221646efd99d3219ec94cdf2500")
    end

    it "signs a form body and its content type" do
      signature(sign("POST", "/", EXAMPLE + [{"content-type", "application/x-www-form-urlencoded"}], "Param1=value1"))
        .should eq("ff11897932ad3f4e8b18135d722051e5ac45fc38421b1da7b9d196a0fe09473a")
    end

    it "signs IAM ListUsers" do
      signature(sign("GET", "/?Action=ListUsers&Version=2010-05-08",
        [{"host", "iam.amazonaws.com"}, {"content-type", "application/x-www-form-urlencoded; charset=utf-8"}],
        service: "iam")).should eq("5d672d79c15b13162d9279b0855cfba6789a8edb4c82c400e06b5924a6f2b5d7")
    end

    {
      {"GET", "/test.txt", [{"range", "bytes=0-9"}], "", ["range"],
       "f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41"},
      {"PUT", "/test%24file.text", [{"date", "Fri, 24 May 2013 00:00:00 GMT"}, {"x-amz-storage-class", "REDUCED_REDUNDANCY"}],
       "Welcome to Amazon S3.", ["date"], "98ad721746da40c64f1a55b78f14c238d841ea1380cd77a1b5971af0ece108bd"},
      {"GET", "/?lifecycle", [] of {String, String}, "", [] of String,
       "fea454ca298b7da1c68078a5d1bdbfbbe0d65c699e0f91ac7a200a0136783543"},
      {"GET", "/?max-keys=2&prefix=J", [] of {String, String}, "", [] of String,
       "34b48302e7b5fa45bde8084f4b7868a86f0a534bc59db6670ed5711ef69dc6f7"},
    }.each do |(method, target, fields, body, also, expected)|
      it "signs the S3 example #{method} #{target}" do
        signature(sign(method, target, [{"host", "examplebucket.s3.amazonaws.com"}] + fields, body,
          key: S3_KEY, service: "s3", at: S3_AT, also: also)).should eq(expected)
      end
    end
  end

  describe "derived vectors" do
    it "normalises the path and encodes it a second time for a service other than S3" do
      signature(sign("GET", "/a/./b//../c%20d/", EXAMPLE))
        .should eq("0199f7d0423fc4aaa8510c8d1a13325a375f02806f0459e47fa1d30b4884f786")
    end

    it "signs an S3 key as written, encoded once" do
      signature(sign("GET", "/a//b/../c%2Bd%20e?list-type=2&prefix=x/y", [{"host", "examplebucket.s3.amazonaws.com"}], service: "s3"))
        .should eq("23d4f20bfa999173928e0f7da38848a1e3bb1e51156dd6f6db47f5b0a50b0b1b")
    end

    # Derived with the path as it stands: botocore's S3 signer does not touch it.
    it "keeps an encoded slash in an S3 path apart from a separator" do
      signature(sign("GET", "/v20180820/accesspoint/arn%3Aaws%3As3%3Aus-east-1%3A123456789012%3Aaccesspoint%2Fname", EXAMPLE, service: "s3"))
        .should eq("79e506fcfab223f3ae9fa8d255579667ac0cfaac125d677744a26ac85353beba")
    end

    it "refuses a presigned URL, which AWS would reject for its two signatures" do
      ["/k?X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Signature=ab", "/k?a=1&x%2Damz-signature=ab"].each do |target|
        sign("GET", target, EXAMPLE, service: "s3").as(String).should contain("presigned URL")
      end
      sign("GET", "/k?q=X-Amz-Signature", EXAMPLE, service: "s3").should be_a(Array({String, String}))
    end

    it "encodes a raw space and raw UTF-8 in the path" do
      signature(sign("GET", "/example space/", EXAMPLE)).should eq("652487583200325589f1fba4c7e578f72c47cb61beeca81406b39ddec1366741")
      signature(sign("GET", "/ሴ", EXAMPLE)).should eq("8318018e0b0f223aa2bbf98705b62bb787dc9c0e678f255a891fd03141be5d85")
    end

    it "decodes and re-encodes the query, reading + as a space and a stray % as itself" do
      signature(sign("GET", "/?b=2&a=x+y&a=%2f~&c&A=%zz&=v", EXAMPLE))
        .should eq("bb4d709862aeddf766aa9695962155bf3041eb230dcf8ec62002c06ca3c7833e")
    end

    it "folds header whitespace and joins repeated fields in order" do
      signature(sign("GET", "/", EXAMPLE + [{"X-Amz-Meta-A", "  a   b "}, {"x-amz-meta-a", "c"}]))
        .should eq("8b28664dc6f14760cb136cf880e1ba659c9a3d307b7d6cabf9fc6c9cfcb9dc3e")
    end
  end

  it "signs an absolute-form target by its path alone" do
    path = signature(sign("GET", "/a?b=1", EXAMPLE))
    signature(sign("GET", "http://example.amazonaws.com/a?b=1", EXAMPLE)).should eq(path)
    signature(sign("GET", "http://example.amazonaws.com", EXAMPLE)).should eq(signature(sign("GET", "/", EXAMPLE)))
  end

  it "takes bytes that are not UTF-8" do
    target = String.new(Bytes['/'.ord, 0xff, 0xfe])
    signature(sign("GET", target, EXAMPLE + [{"x-amz-meta-a", String.new(Bytes[0xff, 0x20, 0x20, 0xfe])}])).size.should eq(64)
    signature(sign("GET", target, EXAMPLE)).should eq(signature(sign("GET", target, EXAMPLE)))
  end

  it "signs what the replaced signature covered, and never a header that may change on the way" do
    fields = EXAMPLE + [{"accept", "*/*"}, {"user-agent", "x"}, {"connection", "keep-alive"}, {"te", "trailers"},
                        {"transfer-encoding", "chunked"}, {"sec-websocket-key", "k"}, {"authorization", "old"}]
    result = sign("GET", "/", fields, also: ["accept", "connection", "te", "transfer-encoding", "sec-websocket-key", "authorization", "gone"])
    authorization(result).should contain("SignedHeaders=accept;host;x-amz-date,")
  end

  it "adds the payload hash for S3, refreshes one that is there, and leaves UNSIGNED-PAYLOAD alone" do
    hash = Sig.sha256("body".to_slice)
    sign("PUT", "/k", EXAMPLE, "body", service: "s3").as(Array).to_h["X-Amz-Content-Sha256"].should eq(hash)
    sign("POST", "/", EXAMPLE, "body").as(Array).to_h.has_key?("X-Amz-Content-Sha256").should be_false
    sign("POST", "/", EXAMPLE + [{"x-amz-content-sha256", "0" * 64}], "body").as(Array).to_h["X-Amz-Content-Sha256"].should eq(hash)
    sign("PUT", "/k", EXAMPLE + [{"x-amz-content-sha256", "UNSIGNED-PAYLOAD"}], "body", service: "s3")
      .as(Array).to_h["X-Amz-Content-Sha256"].should eq("UNSIGNED-PAYLOAD")
  end

  it "refuses a body signed chunk by chunk" do
    sign("PUT", "/k", EXAMPLE + [{"x-amz-content-sha256", "STREAMING-AWS4-HMAC-SHA256-PAYLOAD"}], "x", service: "s3")
      .as(String).should contain("chunk by chunk")
  end

  describe Gori::AwsSigv4::Signed do
    it "reads region, service and the signed names" do
      s = Sig::Signed.parse?("AWS4-HMAC-SHA256 Credential=A/20150830/eu-west-1/s3/aws4_request,SignedHeaders=host;X-Amz-Date, Signature=ab").not_nil!
      {s.region, s.service, s.headers}.should eq({"eu-west-1", "s3", ["host", "x-amz-date"]})
    end

    it "reads nothing out of any other shape" do
      ["Bearer abc", "", "AWS4-HMAC-SHA256", "AWS4-HMAC-SHA256 Credential=A/20150830/eu-west-1/s3",
       "AWS4-HMAC-SHA256 Credential=A/20150830/eu west/s3/aws4_request",
       "AWS4-HMAC-SHA256 Credential=A/20150830//s3/aws4_request",
       # SigV4a: its scope has no region, so its second field is the service.
       "AWS4-ECDSA-P256-SHA256 Credential=A/20150830/s3/aws4_request, SignedHeaders=host, Signature=ab",
       "AWS4-ECDSA-P256-SHA256 Credential=A/20150830/x/s3/aws4_request"].each do |value|
        Sig::Signed.parse?(value).should be_nil
      end
    end
  end
end
