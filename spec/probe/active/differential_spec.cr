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
