require "../spec_helper"

private alias C = Gori::Miner::Content

private def of(samples : Array(String), controls : Array(String) = [] of String) : C?
  C.of(samples.map(&.to_slice), controls.map(&.to_slice))
end

private def read(content : C, body : String, names = [] of {String, String}) : C::Moved
  content.read(body.to_slice, names)
end

private PAGE = "<h1>Orders</h1> <p>Sorted by date, newest first.</p> <i>Total 48210</i>"

describe Gori::Miner::Content do
  it "needs two pages to know what the location always says" do
    of([PAGE]).should be_nil
    of([PAGE, PAGE]).should_not be_nil
  end

  it "says nothing about a page it has calibrated" do
    content = of([PAGE, PAGE], [PAGE]).not_nil!
    content.moved?(read(content, PAGE)).should be_false
  end

  it "takes over what the calibration before it learned, and nothing else" do
    before = of([PAGE, PAGE + " a"], [PAGE]).not_nil!
    before.learn(read(before, PAGE.sub("newest", "oldest"))).should be_true

    after = of([PAGE, PAGE + " a"], [PAGE]).not_nil!
    after.moved?(read(after, PAGE.sub("newest", "oldest"))).should be_true
    after.recall(before)
    after.moved?(read(after, PAGE.sub("newest", "oldest"))).should be_false
    after.moved?(read(after, PAGE.sub("Orders", "Invoices"))).should be_true

    exact = of([PAGE, PAGE], [PAGE]).not_nil!
    exact.recall(before)
    exact.moved?(read(exact, PAGE + " 1")).should be_false
  end

  it "sees a word swapped for another at the same size" do
    content = of([PAGE, PAGE], [PAGE]).not_nil!
    moved = read(content, PAGE.sub("newest", "oldest"))
    content.moved?(moved).should be_true
    moved.missing.size.should eq(1)
    moved.fresh.size.should eq(1)
    moved.longer.should eq(0)
  end

  it "sees a number swapped for another only where every calibration page had it" do
    steady = of([PAGE, PAGE + " a"], [PAGE]).not_nil!
    steady.moved?(read(steady, PAGE.sub("48210", "48211"))).should be_true

    counting = of([PAGE, PAGE.sub("48210", "48211")], [PAGE.sub("48210", "48212")]).not_nil!
    counting.moved?(read(counting, PAGE.sub("48210", "48213"))).should be_false
  end

  it "takes what the control lost for the location's own answer to unknown names" do
    content = of([PAGE, PAGE + " a"], [PAGE.sub("newest first", "")]).not_nil!
    content.moved?(read(content, PAGE.sub("newest first", ""))).should be_false
  end

  it "does not count the candidate's own name or value, printed back, as new words" do
    content = of([PAGE, PAGE + " a"], [PAGE]).not_nil!
    names = [{"sort_order", "gq12ab34cd"}]
    read(content, PAGE + " unknown sort order", names).fresh.size.should eq(1) # "unknown"
    read(content, PAGE + " sortOrder", names).fresh.should be_empty
    read(content, PAGE + " Redirect Url, redirect_url", [{"redirectUrl", "gq12ab34cd"}]).fresh.should be_empty
    read(content, PAGE + " gq12ab34cd GQ12AB34CD", names).fresh.should be_empty
  end

  it "stops reading words on a page that writes new ones each time" do
    pages = %w[alpine burgundy cobalt].map { |word| "#{PAGE} #{word}" }
    content = of(pages.first(2), [pages.last]).not_nil!
    content.moved?(read(content, "#{PAGE} dandelion")).should be_false
  end

  it "sees a word however long it is" do
    content = of([PAGE, PAGE + " a"], [PAGE]).not_nil!
    %w[admin administrator unauthorized AUTHENTICATION internationalization].each do |word|
      read(content, "#{PAGE} #{word}").fresh.size.should eq(1)
    end
    read(content, "#{PAGE} /api/v2/exports/invoices").fresh.size.should eq(3)
  end

  # The letters between a `+` and a `/` are a run of their own, with no digit to say that they
  # are not a word.
  it "reads no word in a random token" do
    content = of([PAGE, PAGE + " a"], [PAGE]).not_nil!
    read(content, "#{PAGE} \"Zw4k+MbHrEuVt/XgNi6S==\"").fresh.should be_empty
    read(content, "#{PAGE} c0ffee12-beef-4bad-face-deadbeefcafe").fresh.should be_empty
    read(content, "#{PAGE} QwErTzUiOpAsDf").fresh.should be_empty
  end

  it "tells two lists of different words apart in no time" do
    words = ->(seed : Int32) { Random.new(seed).random_bytes(400_000).map { |b| (b % 27 == 26) ? 0x20_u8 : 0x61_u8 + b % 27 } }
    content = of([PAGE, PAGE + " a"], [PAGE]).not_nil!
    one, two = content.read(words.call(1), [] of {String, String}), content.read(words.call(2), [] of {String, String})
    one.fresh.size.should eq(C::FRESH_MAX)
    Time.measure { one.like?(two) }.should be < 100.milliseconds
  end

  it "learns what a control moved, and judges an earlier probe by it" do
    content = of([PAGE, PAGE], [PAGE]).not_nil!
    probe = read(content, PAGE + " maintenance tonight")
    content.moved?(probe).should be_true
    content.learn(read(content, PAGE + " maintenance tonight")).should be_true
    content.moved?(probe).should be_false
    content.learn(read(content, PAGE + " maintenance tonight")).should be_false
  end

  it "tells how much of the page is gone" do
    content = of([PAGE, PAGE], [PAGE]).not_nil!
    content.loss(read(content, PAGE)).should eq(0.0)
    content.loss(read(content, "<h1>Please log in</h1>")).should be > 0.8
    content.loss(read(content, PAGE + " and more")).should eq(0.0)
  end

  it "counts a page past the window as it was calibrated" do
    # A word that ends exactly where the window does.
    huge = ("abcdefg " * (C::WINDOW // 8)).rchop + "h" + " tail" * 2000
    content = of([huge, huge.sub("tail", "tale")], [huge]).not_nil!
    read(content, huge).longer.should eq(0)
  end

  it "gives a page with too many distinct tokens up to its counts" do
    huge = String.build { |io| 70_000.times { |i| io << "tok" << i << ' ' } }
    of([huge, huge + "a"]).nil?.should be_true
  end

  describe "a word the page says more often" do
    page = "status open, status paid, total due. order #{"row " * 5}"
    rows = ->(n : Int32) { "#{page} visits #{n}" }
    calibrated = -> { C.of([rows.call(1), rows.call(2)].map(&.to_slice), [rows.call(3).to_slice]).not_nil! }

    it "is seen, when every page said it equally often" do
      content = calibrated.call
      moved = content.read("#{rows.call(4)} paid paid".to_slice, [] of {String, String})
      moved.more.size.should eq(1)
      content.moved?(moved).should be_true
      content.read(rows.call(5).to_slice, [] of {String, String}).more.should be_empty
    end

    it "is not, when the number of times varies" do
      content = C.of([page, "#{page} paid"].map(&.to_slice), ["#{page} paid paid".to_slice]).not_nil!
      content.read("#{page} paid paid paid".to_slice, [] of {String, String}).more.should be_empty
    end

    it "is not, when a candidate's name accounts for it" do
      calibrated.call.read("#{rows.call(4)} status".to_slice, [{"order_status", "gq00000000"}]).more.should be_empty
    end

    it "is learned from a control" do
      content = calibrated.call
      moved = content.read("#{rows.call(4)} paid".to_slice, [] of {String, String})
      content.learn(moved).should be_true
      content.moved?(moved.copy_with(longer: 0)).should be_false
      content.read("#{rows.call(4)} paid".to_slice, [] of {String, String}).more.should be_empty
    end
  end
end
