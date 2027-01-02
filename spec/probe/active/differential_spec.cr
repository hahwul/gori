require "../../spec_helper"

private alias D = Gori::Probe::Active::Differential

private def changed(text : String, base : String, margin = 3) : String
  String.new(D.changed(text.to_slice, base.to_slice, margin))
end

describe D do
  describe ".changed" do
    it "is what stands between the shared ends, with the margin" do
      changed("aaaaXbbbb", "aaaaYYbbbb").should eq("aaaXbbb")
      changed("same", "same").bytesize.should be <= 3
      changed("", "x").should eq("")
      changed("abc", "").should eq("abc")
    end

    # Repeats at the seam, and lengths on both sides of the block that is compared at once.
    it "holds every short word that the base lacks" do
      rng = Random.new(7)
      word = "ERROR"
      400.times do
        base = String.build { |io| rng.rand(0..200).times { io << "ab<"[rng.rand(3)] } }
        cut = rng.rand(0..base.size)
        drop = rng.rand(0..base.size - cut)
        text = base[0, cut] + word + base[(cut + drop)..]
        changed(text, base, word.size).should contain(word)
      end
    end
  end

  describe ".without_tokens" do
    it "takes out a generated value and leaves one made of words" do
      ["Zm9vYmFyMTIzNDU2Nzg5", "aB3-x_9kQpLm2ZtR4vWy", "550e8400-e29b-41d4-a716-446655440000", "3f2a9c1b7d8e4f60a1b2",
       "eyJ1c2VyIjoiYm9iIn0.Zm9v.c2lnbmF0dXJlLXZhbHVl", "/9j4AAQSkZJRgABAQAAAQ", "JBSWY3DPEHPK3PXPJBSWY3DP"].each do |token|
        D.without_tokens(%(<i a="#{token}">)).should eq("<i a=''>"), token
      end
      ["SUBSCRIPTION_NOT_FOUND", "/account/overview-v2", "/register/start-v2/", "transactionDeclined", "ERR_PAYMENT_REFUSED_402",
       "Order-Confirmation-2026-12", "all lower case words"].each do |words|
        D.without_tokens(%(<i a="#{words}">)).should eq(%(<i a="#{words}">)), words
      end
      # A minified page has no quotes around its nonce.
      D.without_tokens("<script nonce=aB3x9kQpLm2ZtR4v>a</script>").should eq(D.without_tokens("<script nonce=Zq8Rt2Lm5Xv9Kp3W>a</script>"))
      {"<a title=aB3x9kQpLm2ZtR4v>", "<script nonce=abc>"}.each { |text| D.without_tokens(text).should eq(text) }
      # A page of quotes and near misses stays cheap.
      hostile = %("Aa#{"bC" * 60_000}" ) + "\"AB_" * 40_000
      Time.measure { D.without_tokens(hostile) }.should be < 1.second
    end
  end

  describe ".without_path" do
    it "takes the path out in every spelling a page prints it in" do
      page = ->(path : String) {
        last = path.rpartition('/')[2]
        %(<a href="#{path}">x</a><a href="/login?next=#{URI.encode_www_form(path)}">y</a>) +
        %({"path":"#{path.gsub("/", "\\/")}","p2":"#{path.gsub("/", "\\u002F")}"}<i>#{path.gsub("/", "&#x2F;")}</i><b>#{last} was not found</b>)
      }
      a, b = D.without_path(page.call("/users/admin"), "/users/admin"), D.without_path(page.call("/users/gori-nx-7"), "/users/gori-nx-7")
      a.should eq(b)
      a.should_not contain("admin")
    end

    it "leaves a page that does not name it alone, and a name too short to tell" do
      page = "<p>nothing here</p>"
      D.without_path(page, "/admin").should be(page)
      D.without_path("<b>a</b>", "/a").should eq("<b>a</b>")
    end

    it "takes whole paths out before the last segment of one, which may end another" do
      D.without_paths(%({"self":"/orders/1234","by":"1234"}), ["/api/orders/x/1234", "/orders/1234"]).should eq(%({"self":"","by":""}))
    end

    it "puts another path in its place" do
      D.without_path(%(<a href="/login?next=%2Fadmin">), "/admin", "/").should eq(%(<a href="/login?next=%2F">))
    end
  end

  describe D::Baseline do
    list = "<ul>" + (1..12).map { |i| "<li>lamp number #{i} in steel" }.join
    page = ->(text : String, status : Int32) { D.answer(status, "HTTP/1.1 #{status} X\r\n\r\n".to_slice, text) }
    full = page.call(list, 200)
    empty = page.call("<p>nothing found", 200)

    it "is exact and steady for a page that does not change" do
      base = D.baseline(full, page.call(list, 200)).not_nil!
      {base.exact, base.steady, base.coarse}.should eq({true, true, false})
      base.oracle?(full, empty).should be_true
      base.oracle?(full, full).should be_false
      base.oracle?(empty, full).should be_false
    end

    it "knows a page that lost its mark from one that lost its rows" do
      filler = (1..60).map { |i| "<li class=nav>Section #{%w[alpine birch cedar dogwood elm fir][i % 6]} guide" }.join
      long = ->(mark : String, rows : Int32) { page.call("<ul>#{filler}</ul><b#{mark}>lighting</b><ul>#{"<li>a desk lamp in steel" * rows}</ul>", 200) }
      captured, like, unlike = long.call(" class=on", 9), long.call("", 9), long.call("", 0)
      base = D.baseline(captured, long.call(" class=on", 9)).not_nil!
      base.oracle?(like, unlike).should be_true
      {base.apart?(like, unlike), base.marked?(like, unlike)}.should eq({false, true})
      base.marked?(unlike, like).should be_false
      base.marked?(like, like).should be_false
      base.marked?(like, long.call("", 8)).should be_false # a row is not much more than the mark
      base.marked?(captured, unlike).should be_false       # nothing is lost
      # Nor are a few bytes of it, however small the mark: two other pages of about this size.
      base.marked?(long.call(" class=of", 9), long.call(" class=on title=tip", 9)).should be_false
      base.apart?(captured, unlike).should be_true
      D::Baseline.new(captured, exact: false).marked?(like, unlike).should be_false
    end

    it "is none for one that gets another status the second time" do
      D.baseline(full, page.call(list, 500)).should be_nil
    end

    # The shape is what holds on a short page with a token in it.
    it "tells by the shape alone on a page of one shape whose words jump" do
      base = D::Baseline.new(full, exact: true, steady: false)
      base.oracle?(full, empty).should be_true
      base.unlike?(full).should be_false
      base.coarse.should be_false
      base.oracle?(full, page.call("oops", 500)).should be_true
    end

    it "tells by the status alone on a page of which nothing holds" do
      base = D::Baseline.new(full, exact: false, steady: false)
      base.coarse.should be_true
      base.oracle?(full, empty).should be_false
      base.oracle?(empty, page.call(list, 500)).should be_true
    end
  end
end
