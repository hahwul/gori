require "../../spec_helper"
require "../../support/plist_vectors"

private alias Plist = Gori::Decoder::Serialized::Plist

describe Plist::Xml do
  it "recognizes standard XML property lists without requiring a media type" do
    Plist::Xml.claims?(PlistVectors::XML).should be_true
    Plist::Xml.claims?("<html><plist>example</plist></html>".to_slice).should be_false
    Plist::Xml.claims?("{\"plist\":true}".to_slice).should be_false
    # A sniff window may end inside a perfectly valid multi-byte character in the body.
    data = ("<plist><string>" + "x" * 4081 + "😃</string></plist>").to_slice
    Plist::Xml.claims?(data).should be_true
    Plist.render(data).complete.should be_true
  end

  it "keeps CDATA, predefined entities, whitespace, and CF$UID dictionaries as captured" do
    data = %(<plist><dict><key>data</key><data> AP8= </data><key>raw</key><string><![CDATA[ &amp; ]]></string><key>ref</key><dict><key>CF$UID</key><integer>1</integer></dict></dict></plist>)
    result = JSON.parse(Plist.render(data.to_slice).json)
    result["raw"].as_s.should eq(" &amp; ")
    result["data"]["$bin"].as_s.should eq("AP8=")
    result["ref"]["CF$UID"].as_i.should eq(1)
  end

  it "declines other declared encodings instead of treating their bytes as UTF-8" do
    data = %(<?xml version="1.0" encoding="ISO-8859-1"?><plist><string>é</string></plist>).to_slice
    Plist.render(data).stop.should eq("unsupported_encoding")
    Gori::Decoder::Serialized.sniff(data).should be_nil
    utf8 = %(<?xml version="1.0" encoding='utf-8'?><plist><string>é</string></plist>).to_slice
    result = Plist.render(utf8)
    result.complete.should be_true
    JSON.parse(result.json).as_s.should eq("é")
  end

  it "refuses incomplete or unsupported XML values without presenting a complete document" do
    {"<plist/>", "<plist><string>x</string><integer>2</integer></plist>",
     "<plist><dict><key>x</key></dict></plist>", "<plist><integer>not an int</integer></plist>",
     "<plist><data>!!!!</data></plist>", "<plist><string attr='x'>value</string></plist>",
     "<plist><real>not a real</real></plist>", "<plist><false>value</false></plist>"}.each do |data|
      result = Plist.render(data.to_slice)
      result.complete.should be_false
      Gori::Decoder::Serialized.sniff(data.to_slice).should be_nil
      JSON.parse(result.json)
    end
  end
end
