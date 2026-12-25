require "../support/unit"
require "../../src/gori/authorize/told"

private alias Told = Gori::Authorize::Told

private def told(body : String) : Told
  Told.new(body.to_slice)
end

private def list(values : Set(Bytes)) : Array(String)
  values.map { |v| String.new(v) }.sort!
end

private def gives(base : String, other : String, asked : String = "") : Int32
  told(other).gives(told(base), Gori::Authorize.values(asked.to_slice))
end

describe Gori::Authorize::Told do
  it "leaves out a page's own footer, which is the last, and what stands in its head" do
    page = %(<html><meta name="verify" content="998877"><title>T1</title><article>Kim<footer>Lee 5512</footer></article>) +
           %(<input value="71"><div class="card-footer">Park</div><footer>Call 02-555-7890</footer><p>Choi</p></html>)
    list(told(page).values).should eq(%w[5512 71 Choi Kim Lee Park T1])
    [%(<div id="footer_wrap">), %(<div class='footer'>), %(<div role="contentinfo">)].each do |tag|
      list(told("<p>Kim</p>#{tag}Call 02-555-7890</div>").values).should eq(%w[Kim])
    end
    list(told("<script src='footer.js'></script><p>Kim</p>").values).should eq(%w[Kim])
    list(told("<article>Kim<footer>5512</footer></article>").values).should eq(%w[5512 Kim])
  end

  it "tells the text of links from the rest" do
    page = told("<nav><a href=/a>Orders</a> <a href=/b>Help</a></nav><p>Kim</p>")
    list(page.plain).should eq(%w[Kim])
    list(page.values).should eq(%w[Help Kim Orders])
  end

  it "leaves out the code, the time and the paging of a JSON envelope" do
    doc = told(%({"timestamp":"2026-12-25T10:31:02Z","code":200,"message":"success","page":1,"total":40,"data":{"name":"Kim","tags":["a1"],"rate":1.5}}))
    list(doc.values).should eq(%w[1.5 Kim a1])
    doc.data.should eq(Set{"Kim", "a1", "1.5"})
    doc.envelope?.should be_false
    # A record's state and a sentence are news. Neither stands under a name of the data.
    state = told(%({"status":"SHIPPED","message":"Order 77 left Oslo"}))
    list(state.values).should eq(%w[77 Order Oslo SHIPPED left])
    state.envelope?.should be_true
    told(%([{"name":"Kim"}])).data.should eq(Set{"Kim"})
    told(%({"jsonrpc":"2.0","id":18,"result":{"name":"Kim"}})).data.should eq(Set{"Kim"})
  end

  it "takes everything of what it cannot read" do
    list(told(%({"a":"Kim")).values).should eq(%w[Kim])
    list(told(%({"code":200})).values).should eq(%w[200])
    list(told("Kim,5\nLee,6").values).should eq(%w[5 6 Kim Lee])
    told("").values.should be_empty
    told("\xff\xfe<p>\xb1\xe8</p>").values.size.should be > 0
  end

  describe "#gives" do
    it "counts a value of the data in two JSON documents, however long the baseline's is" do
      rows = (1..60).join(',') { |i| %({"no":"A#{88000 + i}","item":"lamp"}) }
      whole = %({"data":{"customer":{"name":"Kim Minsu","phone":"010-1234-5678","locale":"ko_KR","orders":[#{rows}]}}})
      part = %({"data":{"customer":{"name":"Kim Minsu","phone":"010-1234-5678","orders":null}},"errors":[{"message":"Not authorized"}]})
      gives(whole, part).should eq(2)
      gives(whole, %({"data":{"customer":{"name":"Lee","locale":"ko_KR"}},"errors":[{"message":"Not authorized"}]})).should eq(0)
      gives(whole, %({"error":"order A88001 belongs to 010-1234-5678"})).should eq(3)
      gives(whole, %({"error":"A88001 is not yours"}), asked: "/orders/A88001").should eq(0)
    end

    it "counts a text of an XML document" do
      whole = "<list><person id='7'><name>Kim Minsu</name><use>Y</use></person><person id='8'><name>Lee</name></person></list>"
      gives(whole, "<list><error>Access denied</error><name> Kim Minsu </name><use>Y</use></list>").should eq(1)
      gives(whole, "<list><error>Access denied</error></list>").should eq(0)
    end

    it "is not misled by what a problem document always says" do
      whole = %({"id":5,"link":"https://docs.acme.test/orders/5","type":"about:blank"})
      { %({"type":"about:blank","title":"Forbidden","status":403,"traceId":"00-1"}), %({"message":"Forbidden","documentation_url":"https://docs.acme.test/rest"}),
       %({"timestamp":"2026-12-25T10:31:02Z","status":403,"error":"Forbidden","path":"/orders/5"}) }.each do |body|
        gives(whole, body).should eq(0), body
      end
    end

    it "counts a mail address, one long number or two short ones in anything else" do
      whole = "<h1>Customer</h1><p>minsu.kim77@corp.test 010-1234-5678</p><p>Order 88001, 12,000 won, 2026-01-10</p>"
      gives(whole, "<p>Minsu.Kim77@corp.test.</p><p>Access denied</p>").should eq(1)
      gives(whole, "<p>010-1234-5678</p><p>Access denied</p>").should eq(2)
      gives(whole, "<p>88001</p><p>Access denied</p>").should eq(1)
      gives(whole, "<p>1234</p><p>Access denied on 2026-01-10</p>").should eq(0)
      gives("#{whole}<p>Help: 1588-1234</p>", "<p>Access denied. Help: 1588-1234</p>").should eq(0)
      gives("a@,@b,@@ 2026-12-25T10:31", "a@,@b,@@ 2026-12-25T10:31").should eq(0)
    end
  end
end
