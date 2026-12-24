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

    it "puts another path in its place" do
      D.without_path(%(<a href="/login?next=%2Fadmin">), "/admin", "/").should eq(%(<a href="/login?next=%2F">))
    end
  end
end
