require "../support/unit"
require "../../src/gori/error"
require "../../src/gori/miner/page_names"

private alias PageNames = Gori::Miner::PageNames

private def names(body : String, hosts = ["shop.test"]) : Array(String)
  PageNames.of(body.to_slice, hosts)
end

describe Gori::Miner::PageNames do
  it "reads the fields of the page's forms, hidden and commented-out ones too" do
    names(<<-HTML).should eq(["shipTo", "order[ref]", "couponBox", "note", "previewAs"])
      <html><form>
      <input type="hidden" value="a > b name=x" name="shipTo">
      <SELECT NAME='order[ref]'></SELECT>
      <input id=couponBox>
      <textarea class="name" name = note></textarea>
      <!-- <input name="previewAs"> -->
      </form>
      HTML
  end

  it "reads the queries of its links, and of no other site's" do
    names(<<-HTML).should eq(["view", "sortKey", "filter[state]", "exportAs", "ref_id"])
      <html><a href="/list?view=all&amp;sortKey=age&#38;filter%5Bstate%5D=open">
      <a href="https://shop.test:8443/report?exportAs=csv">
      <a href="https://social.test/share?share_text=x&via=y"><img src="//cdn.test/a.png?imgver=3">
      <script>load("https://shop.test.evil.test/?stolen=1"); go('/item?ref_id=' + id)</script>
      HTML
  end

  it "knows the target by its address and by its name" do
    page = %(<html><a href="https://shop.test/a?byName=1"><a href="https://[::1]:8443/a?byAddress=1"><a href="https://1/a?other=1">)
    names(page, ["::1", "shop.test"]).should eq(["byName", "byAddress"])
  end

  it "reads what its scripts ask for and send, and nothing of what they say in text" do
    names(<<-HTML).should eq(["previewMode", "tenantKey", "shipTo", "bulk_qty", "dryRunId"])
      <html><p>{ prose: like, this: one }</p><style>a{color:red}</style>
      <script type="module">
        const mode = new URLSearchParams(location.search).get("previewMode") || form.get('tenantKey');
        $.post("/order", {shipTo: to, "bulk_qty": 3, 'dryRunId' : 1, a: 2});
      </script>
      HTML
    names(%(export const f=q=>q.get("sinceRev");send({batchKey:1}))).should eq(["sinceRev", "batchKey"])
  end

  it "reads the page's own scripts before a library written into it" do
    library = "var lib={" + (1..300).map { |i| "k#{(96 + i % 26 + 1).unsafe_chr}#{(97 + i // 26).unsafe_chr}: 1" }.join(',') + "}"
    names("<html><script>#{library}</script><script>state={tenantKey:1,__proto__:2,constructor:3}</script>").first(2).should eq(["tenantKey", "kba"])
  end

  it "does not take a minified script's code for a query" do
    names(%(<html><script>a&&s.rel=1;b?t.top=2:0;c=="x"?d.left=1:0;e=""?f[y]=1:0;u="/find?area="+a+"&floorNo="+b</script>)).should eq(["area", "floorNo"])
  end

  it "reads a JSON answer's fields and the links in it" do
    names(%({"items":[{"unitPrice":3,"8f14":1}],"next":"/items?afterKey=9\\u0026pageLen=20","self":"https:\\/\\/shop.test\\/i?embedAll=1"}))
      .should eq(["unitPrice", "next", "self", "afterKey", "pageLen", "embedAll"])
  end

  it "takes only what is shaped like a name" do
    names(%(<html><input name="a b"><input name="x\r\ny"><input name="7up"><input name=""><input name="q"><input name="d41d8cd98f00b204e9800998ecf8427e">) +
          %(<input name="#{"n" * 65}"><input name="caf\u00e9"><input name="ok_name">)).should eq(["ok_name"])
    PageNames.of("<html><input name=\"ab\xff\"><input name=fine>".to_slice, ["h"]).should eq(["fine"])
  end

  # `$ENV.API_KEY` is how the operator writes a secret, with whatever prefix they set.
  it "takes no name that would read as one of the operator's variables" do
    names(%(<html><input name="x$ENV.API_KEY"><a href="?a$TOKEN=1&b%24TOKEN=2&fine=3"><input name="ctl00$user">)).should eq(["fine"])
    Gori::Settings.env_prefix = "__"
    names("<html><input name=x__ENV.API_KEY><input name=x_y>").should eq(["x_y"])
  ensure
    Gori::Settings.env_prefix = Gori::Settings::DEFAULT_ENV_PREFIX
  end

  it "reads nothing in an image" do
    PageNames.of("GIF89a\0\0?width=1&height=2 {alpha: 1}".to_slice, ["h"]).should be_empty
  end

  # `?delete=1` on a guess is a record less.
  it "leaves out a name that says it takes something away" do
    names("<html>" + %w[delete deleteUser DELETEUser deleteid item[remove] LOGOUT logOut log_out sign-out signOutAll logoutall cancel_order isdelete resetAll clear_cart undeleted is_deleted cancelled cancellable dropdown preset_id dropoffDate clearanceLevel catalogOffset].map { |n| "<input name=#{n}>" }.join)
      .should eq(%w[undeleted is_deleted cancelled cancellable dropdown preset_id dropoffDate clearanceLevel catalogOffset])
  end

  it "leaves out what would reach into a JavaScript server's objects" do
    names(%(<html><a href="?__proto__%5Badmin%5D=1&a=2&fine=3"><input name="constructor[prototype][x]"><input name="a.__proto__.b"><input name="proto">)).should eq(["fine", "proto"].reverse)
  end

  it "takes a few of a numbered family, and #{Gori::Miner::PageNames::MAX} in all" do
    names("<html>" + (1..50).map { |i| "<input name=row[#{i}][qty]>" }.join + "<input name=total2>").should eq(["row[1][qty]", "row[2][qty]", "total2"])
    letters = ('a'..'z').to_a
    many = letters.each_cartesian(letters, letters).first(500).map { |(a, b, c)| "f_#{a}#{b}#{c}" }.to_a
    names("<html>" + many.map { |n| "<input name=#{n}>" }.join).should eq(many.first(PageNames::MAX))
  end

  it "is through with a hostile page at once" do
    ["<input " * 150_000, "<script" * 150_000, "<script>" * 130_000, "?a" * 500_000, "{ " * 500_000, "//" * 500_000,
     "<input name " + " " * 1_000_000, "href=/" * 170_000, "<input " + "a=\"" * 300_000, "[" * 1_000_000, ".get(" * 200_000, "{#{"a" * 1_000_000}",
    ].each do |page|
      took = Time.measure { names(page) }
      fail "#{page[0, 12].inspect}…: #{took}" if took > 1.second
    end
  end

  it "reads nothing in an empty page" do
    names("").should be_empty
  end
end
