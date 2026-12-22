require "./spec_helper"
require "./support/sigv4_origin"

private alias Signer = Gori::SlotSigner
private AT = Time.utc(2015, 8, 30, 12, 36, 0)

private def signed(signer : Signer, wire : String, **opts) : String
  result = signer.sign(wire.to_slice, "http", "example.amazonaws.com", 80, **opts, at: AT)
  result.is_a?(Bytes) ? String.new(result) : fail(result)
end

private def refusal(signer : Signer, wire = "GET / HTTP/1.1\r\nHost: h\r\n\r\n") : String
  signer.sign(wire.to_slice, "http", "h", 80, at: AT).as(String)
end

private def header(wire : String, name : String) : Array(String)
  wire.split("\r\n\r\n")[0].lines.select(&.downcase.starts_with?("#{name}:")).map(&.partition(':')[2].strip)
end

private VANILLA = "GET / HTTP/1.1\r\nHost: example.amazonaws.com\r\n\r\n"

describe Gori::SlotSigner do
  describe ".parse" do
    it "reads back what it prints" do
      ["aws-sigv4 access=A secret=B", "aws-sigv4 access=A secret=B token=C region=us-east-1 service=s3"].each do |line|
        Signer.parse(line).to_s.should eq(line)
      end
      Signer.parse("  AWS-SigV4 service=s3  secret=$B access=$ENV.A ").to_s.should eq("aws-sigv4 access=A secret=B service=s3")
    end

    it "reads off and a blank line as no signer" do
      ["", "  ", "off", "OFF"].each { |line| Signer.parse(line).should be_nil }
    end

    # The input is what an operator pasted, and a pasted secret is the likeliest wrong value.
    it "refuses anything else without repeating it" do
      secret = "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"
      plain = "wJalrXUtnFEMIK7MDENGbPxRfiCYEXAMPLEKEYab" # 40 characters and a well-formed name
      plain.size.should eq(40)
      ["aws-sigv4a access=A secret=B", secret, "aws-sigv4 access=A", "aws-sigv4 secret=B", "aws-sigv4 access=A secret=",
       "aws-sigv4 access=A secret=#{secret}", "aws-sigv4 access=A secret=#{plain}", "aws-sigv4 access=A secret=B #{plain}",
       "aws-sigv4 access=A secret=B #{plain}=1", "aws-sigv4 access=A access=A secret=B", "aws-sigv4 access=$BIND.A secret=B",
       "aws-sigv4 access=A secret=B region=#{secret}", "aws-sigv4 access=A secret=B service=a/b", "aws-sigv4 access=A secret=B region="].each do |line|
        why = Signer.parse(line).as(String)
        why.should_not contain(secret)
        why.should_not contain(plain)
      end
    end
  end

  describe "in a stored slot" do
    it "round-trips, and writes no key for a slot without one" do
      slot = Gori::SessionSlot.new("a", signer: aws_signer)
      raw = Gori::SessionSlot.serialize([slot])
      Gori::SessionSlot.parse_json(raw).first.signer.should eq(slot.signer)
      Gori::SessionSlot.serialize([Gori::SessionSlot.new("a", [{"X", "1"}])])
        .should eq(%([{"name":"a","baseline":false,"set":[{"name":"X","value":"1"}],"remove":[]}]))
      raw.should_not contain(SigV4Origin::KEYS["AKIDEXAMPLE"])
    end

    it "keeps and refuses a signer this build cannot read" do
      [%({"type":"aws-sigv4"}), %("hawk id=A key=B"), %(7)].each do |node|
        raw = %([{"name":"a","baseline":false,"set":[],"remove":[],"signer":#{node}}])
        slot = Gori::SessionSlot.parse_json(raw).first
        Gori::SessionSlot.serialize([slot]).should eq(raw)
        slot.passthrough?.should be_false
        slot.summary.should eq("signs unreadable")
        refusal(slot.signer.not_nil!).should contain("cannot be read")
      end
      Gori::SessionSlot.parse_json(%([{"name":"a","signer":null},{"name":"b","signer":"off"}])).map(&.signer).should eq([nil, nil])
    end

    it "is part of the slot's identity and survives every rebuild" do
      slot = Gori::SessionSlot.new("a", signer: aws_signer)
      slot.with_baseline(true).with_rules(["R"]).resolve_values { |v| v }.signer.should eq(slot.signer)
      slot.same_identity?(slot.copy_with(signer: aws_signer("access=AWS_KEY2 secret=AWS_SECRET"))).should be_false
      slot.same_identity?(slot.copy_with(signer: aws_signer)).should be_true
      {slot.passthrough?, slot.overlays?}.should eq({false, false})
      slot.summary.should start_with("signs aws-sigv4 access=AWS_KEY")
    end
  end

  describe "#sign" do
    it "adds the headers after the operator's own and touches nothing else" do
      with_aws_env do
        sent = signed(aws_signer("access=AWS_KEY secret=AWS_SECRET region=us-east-1 service=service"), VANILLA)
        sent.should eq("GET / HTTP/1.1\r\nHost: example.amazonaws.com\r\nX-Amz-Date: 20150830T123600Z\r\n" \
                       "Authorization: AWS4-HMAC-SHA256 Credential=AKIDEXAMPLE/20150830/us-east-1/service/aws4_request, " \
                       "SignedHeaders=host;x-amz-date, Signature=5fa00fa31553b73ebf1942676e86291e8372ff2a2260956d9b8aae1d763fbf31\r\n\r\n")
      end
    end

    it "takes region, service and the covered headers from the signature it replaces, in its place" do
      with_aws_env do
        captured = "POST /x HTTP/1.1\r\nHost: h\r\nauthorization: AWS4-HMAC-SHA256 Credential=OLD/20200101/eu-west-1/sqs/aws4_request, " \
                   "SignedHeaders=accept;host, Signature=00\r\nAccept: */*\r\nX-Other: 1\r\nX-Amz-Date: 20200101T000000Z\r\n\r\nbody"
        sent = signed(aws_signer("access=AWS_KEY secret=AWS_SECRET"), captured)
        sent.should match(/\APOST \/x HTTP\/1.1\r\nHost: h\r\nauthorization: AWS4[^\r]+\r\nAccept: \*\/\*\r\nX-Other: 1\r\nX-Amz-Date: 20150830T123600Z\r\n\r\nbody\z/)
        header(sent, "authorization")[0].should start_with("AWS4-HMAC-SHA256 Credential=AKIDEXAMPLE/20150830/eu-west-1/sqs/aws4_request, SignedHeaders=accept;host;x-amz-date,")
        # The slot's own region and service win.
        sent = signed(aws_signer, captured)
        header(sent, "authorization")[0].should contain("/us-east-1/execute-api/")
      end
    end

    # The token belongs to the credential being replaced: kept, it fails the new one.
    it "sets the session token, or drops a captured one when the signer names none" do
      with_aws_env([{"AWS_TOKEN", "TOKEN=="}]) do
        captured = "GET / HTTP/1.1\r\nHost: h\r\nX-Amz-Security-Token: STALE\r\n\r\n"
        header(signed(aws_signer, captured), "x-amz-security-token").should be_empty
        with_token = signed(aws_signer("access=AWS_KEY secret=AWS_SECRET token=AWS_TOKEN region=r service=s"), captured)
        header(with_token, "x-amz-security-token").should eq(["TOKEN=="])
        header(with_token, "authorization")[0].should contain("host;x-amz-date;x-amz-security-token")
      end
    end

    it "leaves one of each header when the request repeats them" do
      with_aws_env do
        sent = signed(aws_signer, "GET / HTTP/1.1\r\nHost: h\r\nAuthorization: a\r\nAuthorization: b\r\nX-Amz-Date: 1\r\nx-amz-date: 2\r\n\r\n")
        header(sent, "authorization").size.should eq(1)
        header(sent, "x-amz-date").should eq(["20150830T123600Z"])
      end
    end

    it "writes lower-case names for HTTP/2, replacing one typed in another case" do
      with_aws_env do
        sent = signed(aws_signer, "GET / HTTP/2\r\nHost: h\r\nAuthorization: x\r\n\r\n", binary: true)
        sent.should_not match(/^(Authorization|X-Amz-Date):/m)
        sent.should match(/^authorization: AWS4/m)
      end
    end

    it "hashes the payload an origin reads: dechunked on HTTP/1.1" do
      with_aws_env do
        signer = aws_signer("access=AWS_KEY secret=AWS_SECRET region=us-east-1 service=s3")
        sent = signed(signer, "PUT /k HTTP/1.1\r\nHost: h\r\nTransfer-Encoding: chunked\r\n\r\n4\r\nbody\r\n0\r\n\r\n")
        header(sent, "x-amz-content-sha256").should eq([Gori::AwsSigv4.sha256("body".to_slice)])
        sent.should end_with("\r\n\r\n4\r\nbody\r\n0\r\n\r\n")
      end
    end

    it "keeps bare-LF framing" do
      with_aws_env do
        signed(aws_signer, "GET / HTTP/1.1\nHost: h\n\n").should match(/\AGET \/ HTTP\/1.1\nHost: h\nX-Amz-Date: [^\r\n]+\nAuthorization: [^\r\n]+\n\n\z/)
      end
    end

    it "reads a folded header as one field" do
      with_aws_env do
        sent = signed(aws_signer, "GET / HTTP/1.1\r\nHost: h\r\nX-Amz-Meta-A: a\r\n  b\r\n\r\n")
        one = signed(aws_signer, "GET / HTTP/1.1\r\nHost: h\r\nX-Amz-Meta-A: a b\r\n\r\n")
        header(sent, "authorization").should eq(header(one, "authorization"))
      end
    end
  end

  describe "a refusal" do
    it "names the variable that is unset, empty or unusable, never its value" do
      with_aws_env([{"EMPTY", ""}, {"SPACED", "abc def"}, {"SPLIT", "abc\r\nX: 1"}, {"SLASH", "AK/ID"}]) do
        {"access=NOPE secret=AWS_SECRET"                => "$NOPE is not set",
         "access=AWS_KEY secret=EMPTY"                  => "$EMPTY is not set",
         "access=AWS_KEY secret=AWS_SECRET token=NOPE"  => "$NOPE is not set",
         "access=AWS_KEY secret=SPACED"                 => "$SPACED holds",
         "access=AWS_KEY secret=AWS_SECRET token=SPLIT" => "$SPLIT holds",
         "access=SLASH secret=AWS_SECRET"               => "$SLASH is not an access key ID"}.each do |spec, why|
          got = refusal(aws_signer("#{spec} region=r service=s"))
          got.should contain(why)
          got.should_not contain("abc")
          got.should_not contain(SigV4Origin::KEYS["AKIDEXAMPLE"])
          Gori::Outbound.unsigned?(got).should be_true
          Gori::Outbound.permanent_refusal?(got).should be_true
        end
      end
    end

    it "says which half of the scope is missing" do
      with_aws_env do
        refusal(aws_signer("access=AWS_KEY secret=AWS_SECRET")).should contain("add region=")
        refusal(aws_signer("access=AWS_KEY secret=AWS_SECRET region=r")).should contain("add service=")
      end
    end

    it "carries its own code on every surface" do
      why = "#{Gori::SlotSigner::REFUSAL_PREFIX}a chunk: http/2 timed sent"
      Gori::Repeater::SendError.kind(why).should eq("signer")
      Gori::Repeater::SendError.code("signer").should eq("SIGNER_REFUSED")
      Gori::Repeater::SendError.retryable?("SIGNER_REFUSED", false).should be_false
      Gori::Outbound.refusal_decision(why).should eq("signer")
      JSON.parse(Gori::CLI::Run.scope_blocked_json(why))["error_code"].as_s.should eq("SIGNER_REFUSED")
    end
  end
end
