require "../spec_helper"

private DS = "http://www.w3.org/2000/09/xmldsig#"

private def signature(id : String, prefix = "ds:", transform = "http://www.w3.org/2001/10/xml-exc-c14n#") : String
  decl = prefix.empty? ? "xmlns" : "xmlns:#{prefix.rchop(':')}"
  %(<#{prefix}Signature #{decl}="#{DS}"><#{prefix}SignedInfo><#{prefix}Reference URI="##{id}">) +
    %(<#{prefix}Transforms><#{prefix}Transform Algorithm="#{transform}"/></#{prefix}Transforms>) +
    %(</#{prefix}Reference></#{prefix}SignedInfo><#{prefix}SignatureValue>QUJD</#{prefix}SignatureValue></#{prefix}Signature>)
end

# Odd spacing and quoting on purpose: the signed bytes have to survive as they are.
private def response(assertion_sig = "", response_sig = "", name = "alice@corp.test.evil.test", body : String? = nil) : String
  assertion = body || %(<saml:Assertion  ID='_a1'  Version="2.0"><saml:Issuer>idp</saml:Issuer>#{assertion_sig}) +
                      %(<saml:Subject><saml:NameID Format="x">#{name}</saml:NameID></saml:Subject></saml:Assertion>)
  %(<samlp:Response xmlns:samlp="urn:oasis:names:tc:SAML:2.0:protocol" xmlns:saml="urn:oasis:names:tc:SAML:2.0:assertion" ID="_r1">) +
    %(<saml:Issuer>idp</saml:Issuer>#{response_sig}<samlp:Status/>\n #{assertion}</samlp:Response>)
end

private def built(xml : String, name_id : String? = nil) : Hash(String, String?)
  Gori::Saml.attacks(xml, name_id).to_h { |a| {a.name, a.xml} }
end

private def note(xml : String, attack : String, name_id : String? = nil) : String
  Gori::Saml.attacks(xml, name_id).find!(&.name.==(attack)).note
end

private def name_ids(xml : String) : Array(String)
  xml.scan(/<saml:NameID[^>]*>(.*?)<\/saml:NameID>/).map(&.[1])
end

describe "Gori::Saml.attacks" do
  it "names every variant once, in the published order" do
    Gori::Saml.attacks(response(signature("_a1"))).map(&.name).should eq(Gori::Saml::ATTACK_NAMES)
  end

  it "keeps the signed assertion's bytes in every wrapping variant" do
    sig = signature("_a1")
    xml = response(sig)
    signed = xml[/<saml:Assertion .*<\/saml:Assertion>/]
    unsigned = signed.sub(sig, "")
    all = built(xml, "admin")
    {"forged-first" => signed, "forged-last" => signed, "original-in-forged" => signed,
     "original-in-extensions" => signed, "original-in-signature" => unsigned}.each do |name, bytes|
      doc = all[name].not_nil!
      doc.scan(bytes).size.should eq(1), name
      doc.scan("ID='_a1'").size.should eq(1), name
      doc.scan(sig[0, sig.size - "</ds:Signature>".size]).size.should eq(1), name
      name_ids(doc).sort.should eq(["admin", "alice@corp.test.evil.test"]), name
      Gori::Import::XmlMini.parse(doc)
    end
    name_ids(all["forged-first"].not_nil!).first.should eq("admin")
    name_ids(all["forged-last"].not_nil!).last.should eq("admin")
  end

  it "wraps the whole Response when that is what is signed" do
    sig = signature("_r1")
    xml = response(response_sig: sig)
    all = built(xml, "admin")
    all["response-in-signature"].not_nil!.should contain("<ds:Object>#{xml.sub(sig, "")}</ds:Object></ds:Signature>")
    note(xml, "response-in-signature").should contain("does not leave out")
    all["response-in-extensions"].not_nil!.should contain("<samlp:Extensions>#{xml}</samlp:Extensions>")
    %w[response-in-signature response-in-extensions].each do |name|
      doc = all[name].not_nil!
      doc.scan(%(ID="_r1")).size.should eq(1), name
      doc.scan("<ds:SignatureValue>").size.should eq(1), name
      name_ids(doc).sort.should eq(["admin", "alice@corp.test.evil.test"]), name
      Gori::Import::XmlMini.parse(doc)
    end
    all["forged-first"].should be_nil
    note(xml, "forged-first").should contain("not signed")
  end

  it "drops the Response signature when it moves an assertion that has its own" do
    outer = signature("_r1")
    xml = response(signature("_a1"), outer)
    note(xml, "forged-first").should contain("Response signature is dropped")
    doc = built(xml)["forged-first"].not_nil!
    doc.should_not contain(outer)
    doc.should contain(signature("_a1"))
    Gori::Saml.attacks(xml).all?(&.xml).should be_true
  end

  it "leads each note with what the variant is, short enough for the TUI's row" do
    both = Gori::Saml.attacks(response(signature("_a1"), signature("_r1")))
    both.each do |a|
      next if a.name == "nameid-comment" # as long as the user's name
      a.note.partition("; ")[0].size.should be <= 43, a.name
    end
  end

  it "shows where the comment goes and the name it leaves" do
    note(response(signature("_a1")), "nameid-comment")
      .should eq(%("alice@corp.test.evil<!---->.test"; the signed value is unchanged; accepted as "alice@corp.test.evil" if the server stops reading at the comment))
  end

  it "takes a response that declares namespaces on every attribute value" do
    values = (1..100).map { |i| %(<saml:AttributeValue xmlns:xs="http://www.w3.org/2001/XMLSchema" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xsi:type="xs:string">g#{i}</saml:AttributeValue>) }
    xml = response(signature("_a1")).sub("<saml:Subject>", "<saml:Attribute>#{values.join}</saml:Attribute><saml:Subject>")
    built(xml)["forged-first"].should_not be_nil
  end

  it "removes both signatures" do
    doc = built(response(signature("_a1"), signature("_r1")), "admin")["signature-removed"].not_nil!
    doc.should_not contain("Signature")
    name_ids(doc).should eq(["admin"])
  end

  it "puts a comment into the NameID without changing its value" do
    xml = response(signature("_a1"))
    doc = built(xml, "alice@corp.test")["nameid-comment"].not_nil!
    doc.should contain("alice@corp.test<!---->.evil.test")
    doc.sub("<!---->", "").should eq(xml)
    built(xml)["nameid-comment"].not_nil!.sub("<!---->", "").should eq(xml)
    note(xml, "nameid-comment", "admin").should contain("does not begin with")
    note(response(signature("_a1", transform: "http://www.w3.org/2001/10/xml-exc-c14n#WithComments")), "nameid-comment")
      .should contain("covers comments")
  end

  it "does not move an element where another default namespace would change it" do
    # `saml:` elements are indifferent to a default namespace; an unprefixed one is not.
    built(response(signature("_a1", prefix: "")))["original-in-signature"].should_not be_nil
    bare = response(signature("_a1", prefix: ""), name: "a</saml:NameID></saml:Subject><plain/><saml:Subject><saml:NameID>b")
    built(bare)["original-in-signature"].should be_nil
    built(bare)["forged-first"].should_not be_nil
    # Inclusive canonicalization also signs the prefixes that are only in scope.
    inclusive = response(signature("_a1", transform: "http://www.w3.org/TR/2001/REC-xml-c14n-20010315"))
    built(inclusive)["original-in-signature"].should be_nil
  end

  it "gives a copy an ID nothing in the document has" do
    xml = response(signature("_a1")).sub("<samlp:Status/>", %(<samlp:Status ID="_a10"/>))
    built(xml)["forged-first"].not_nil!.should contain("ID='_a100'")
  end

  it "says why a document gives no variants" do
    {
      response                                                                             => /no signature to bypass/,
      "<a/>"                                                                               => /not a SAML 2.0 Response/,
      response(body: "<saml:EncryptedAssertion/>")                                         => /encrypted/,
      response(signature("_a1")).sub(/<saml:Subject>.*<\/saml:Subject>/, "")               => /no NameID/,
      "<!DOCTYPE x><samlp:Response xmlns:samlp=\"urn:oasis:names:tc:SAML:2.0:protocol\"/>" => /DOCTYPE/,
      String.new(Bytes[0x3c, 0x61, 0xff, 0x2f, 0x3e])                                      => /UTF-8/,
    }.each do |xml, why|
      expect_raises(Gori::Error, why) { Gori::Saml.attacks(xml, "admin") }
    end
  end

  it "does not move an element its signature names differently" do
    note(response(signature("_other")), "forged-first").should contain("does not name the Assertion")
  end

  it "finds the response in a value, a form body and a raw request" do
    xml = response(signature("_a1"))
    value = Gori::Saml.encode_value(xml, :post)
    [xml, value, Base64.strict_encode(xml), "a=1&SAMLResponse=#{value}&RelayState=x",
     "POST /acs HTTP/1.1\r\nHost: sp.test\r\n\r\nSAMLResponse=#{value}\r\n"].each do |input|
      Gori::Saml.locate_response(input).should eq(xml)
    end
    noisy = String.new("POST /acs HTTP/1.1\r\nX: ".to_slice + Bytes[0xff] + "\r\n\r\nSAMLResponse=#{value}".to_slice)
    Gori::Saml.locate_response(noisy).should eq(xml)
    Gori::Saml.locate_response("SAMLResponse=#{Gori::Saml.encode_value(xml, :redirect)}").should be_nil
    Gori::Saml.locate_response("hello").should be_nil
  end
end
