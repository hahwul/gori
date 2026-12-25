require "../support/unit"
require "../../src/gori/authorize/content"

private alias Content = Gori::Authorize::Content
private alias Overlap = Gori::Authorize::Overlap

private def values(body : String) : Array(String)
  Content.values(body.to_slice).map { |v| String.new(v) }.sort!
end

private def overlap(base : String, other : String) : Overlap
  Overlap.of(Content.values(base.to_slice), Content.values(other.to_slice))
end

describe Gori::Authorize::Content do
  it "takes the text of a page and leaves its tags, scripts and comments" do
    values(%(<!doctype html><HTML><head><TITLE>Orders</TITLE><style>a{b:c}</style></head><!-- <b>v1</b> --><body class=x>) +
           %(<p title="t">order 17</p><SCRIPT>var k=5</SCRIPT><noscript>js</noscript>서울</body>)).should eq(["17", "Orders", "order", "서울"])
    values("<p>a<p").should eq(["a"])
    values("<p>a</p><script>b").should eq(["a"])
    values("<p>a</p><!-- b").should eq(["a"])
  end

  it "takes what a form is filled in with" do
    values(%(<form><input name=ssn value="880101-1234567"><input value='Kim Minsu' type=text><option value=77 selected>Oslo<INPUT VALUE=x9></form>))
      .should eq(["1234567", "77", "880101", "Kim", "Minsu", "Oslo", "x9"])
    values(%(<input name=q><input value="open)).should be_empty
  end

  it "takes the attributes of an XML record" do
    values(%(<orders><order id="1001" customer="Kim"/></orders>)).should contain("1001")
    values(%(<div id="1001">Kim</div>)).should eq(["Kim"])
    values(%(<list><person id="1001">Kim</person><price won="5"/></list>)).should contain("1001")
    values(%(<?xml version="1.0"?><s:Body xmlns:s="http://schemas.test/x"><n>Kim</n><![CDATA[Lee]]></s:Body>)).should eq(%w[CDATA Kim Lee])
    values(%(<p:order p:no="7" note='a "b"'/>)).should eq(%w[7 a b])
    values(%(<list><price/><p id="1001">Kim</p></list>)).should eq(["Kim"])
  end

  it "takes what only a script gets" do
    body = %(<p>Kim</p><div data-user="alice"></div><script>var n=5512</script>).to_slice
    Content.unseen(body).map { |v| String.new(v) }.should contain("5512")
    Content.unseen(body).map { |v| String.new(v) }.should contain("alice")
    Content.unseen(%({"a":1}).to_slice).should be_empty
  end

  it "takes the strings and numbers of a JSON document and leaves its keys" do
    values(%({"id" : 71,"name":"Kim \\"J\\" 이","tags":["a","b"],"ok":true,"rate":-1.5e3,"none":null,"esc":"q\\\\"}))
      .should eq(["1.5e3", "71", "J", "Kim", "a", "b", "q", "이"])
    values(%({"a":"open)).should eq(["ope"])
    values(%(["\\)).should eq([] of String)
  end

  it "takes the words of any other text, and nothing from a binary body" do
    values("a,1\nb,2").should eq(%w[1 2 a b])
    values("\x89PNG\r\n\x00\x00IHDR").should be_empty
  end

  it "reads the text of a page for the sentences in it" do
    Content.text("<html><title>T</title>\n <p>You do not\n have access</p></html>".to_slice).should eq("T\nYou do not\n have access\n")
    Content.text("plain".to_slice).should eq("plain")
    Content.text("a\x00b".to_slice).should eq("")
  end

  it "spells a JSON document with its keys in order" do
    String.new(Content.sorted_json(%({ "b": [1, {"d":2,"c":"x"}], "a": null }).to_slice).not_nil!).should eq(%({"a":null,"b":[1,{"c":"x","d":2}]}))
    Content.sorted_json("{".to_slice).should be_nil
  end
end

describe Gori::Authorize::Overlap do
  frame = "<nav>home orders account help contact</nav><footer>call 1588 or 120-81-47521</footer>"
  rows = (1..20).join { |i| "<li>#{31000 + i} lamp #{700 + i}</li>" }

  it "is little when the numbers are gone and only the frame is left" do
    overlap("#{frame}<ul>#{rows}</ul>", "#{frame}<p>Nothing for you</p>").little?.should be_true
    overlap("#{frame}<ul>#{rows}</ul>", "#{frame}<ul>#{rows}</ul>").little?.should be_false
    overlap("#{frame}<ul>#{rows}</ul>", "#{frame}<ul>#{rows[0, rows.size // 2]}</ul>").little?.should be_false
  end

  it "is not when only the counters of an article moved" do
    text = (1..120).join(' ') { |i| "word#{('a'.ord + i % 26).chr}#{('a'.ord + i // 26).chr}" }
    overlap("<p>#{text}</p><i>5011 5012 5013 5014</i>", "<p>#{text}</p><i>6011 6012 6013 6014</i>").little?.should be_false
  end

  it "is not when a few of the rows are there, or one of few numbers" do
    overlap("#{frame}<ul>#{rows}</ul>", "#{frame}<ul>#{rows[0, rows.size // 5]}</ul>").little?.should be_false
    overlap("<p>Kim Minsu, Oslo, card 4111</p>", "<p>Sign in to see card 4111</p>").little?.should be_false
  end

  it "asks more of two JSON documents, which have no frame" do
    record = %({"name":"Alice Stone","city":"Oslo","phone":"010-2345-6789","iban":"NO93-8601-1117"})
    overlap(record, %({"name":"Alice Stone","city":"Oslo","phone":null,"notice":"Sign in"})).next_to_none?.should be_false
    overlap(record, %({"success":false,"message":"Sign in"})).next_to_none?.should be_true
  end

  it "needs numbers to call a page nearly all of another" do
    overlap("#{frame}<ul>#{rows}</ul><i>alice</i>", "#{frame}<ul>#{rows}</ul><i>Sign in</i>").nearly_all?.should be_true
    overlap(frame.gsub(/\d+/, "x"), frame.gsub(/\d+/, "x")).nearly_all?.should be_false
  end

  it "takes no year for a telling number" do
    overlap("[2026,1999,12]", "[2026,1999,12]").numbers_total.should eq(0)
    overlap("[1,2]", "[1]").percent.should eq(50)
    overlap("[]", "[1]").percent.should eq(0)
  end
end
