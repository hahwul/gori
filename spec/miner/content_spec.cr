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

  it "tells a name that would come back as a word it knows, cut short at either end" do
    content = of([PAGE, PAGE + " a"], [PAGE]).not_nil!
    content.said_piece?("sort_order", "sort_filter").should be_false
    content.said_piece?("sort_bylaw", "sort_filter").should be_true # "by", which the page says
    content.said_piece?("sort_oldest", "sort_filter").should be_false
    content.said_piece?("sort_xdate", "sort_filter").should be_true # "date", from behind
    content.said_piece?("sort_maybe", "sort_filter").should be_true # "may", as a clock writes it
    # What the other name would come back as too, and a number, which is no word.
    content.said_piece?("by_orderx", "by_filter").should be_false
    content.said_piece?("sort_48210x", "sort_filter").should be_false
    # One letter is a word as well on a page as short as this, and one sample says "a".
    content.said_piece?("sort_akqz", "sort_filter").should be_true
    content.learn(read(content, PAGE + " authorizatim"))
    content.said_piece?("authorizatimx", "authorization").should be_true
    content.said_piece?("authorizatipx", "authorization").should be_false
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

  describe "a word the page says more often" do
    more = ->(word : String) { PAGE.sub(word, "#{word} #{word}") }

    it "is seen when one calibration page did that with another" do
      content = of([PAGE, PAGE + " 1", more.call("Orders")], [PAGE + " 2"]).not_nil!
      content.moved?(read(content, more.call("newest"))).should be_true
      content.moved?(read(content, more.call("Orders"))).should be_false
    end

    it "says nothing where every other calibration page did that, each with another" do
      content = of([PAGE, more.call("Orders"), PAGE + " 1"], [more.call("Sorted")]).not_nil!
      content.moved?(read(content, more.call("newest"))).should be_false
      content.moved?(read(content, PAGE.sub("newest", ""))).should be_true
    end

    it "is nothing to go by beside a control that says another one more often" do
      content = of([PAGE, PAGE + " 1"], [PAGE + " 2"]).not_nil!
      moved = read(content, more.call("newest")).copy_with(gaps: [] of C::Gap)
      content.moved?(moved.beside(read(content, more.call("first")))).should be_false
      content.moved?(moved.beside(read(content, PAGE + " 3"))).should be_true
    end
  end

  # What a made-up name in the place of another one did, and whether that explains the other.
  it "tells an answer that moved the page in the same place from one that did not" do
    content = of([PAGE, PAGE + " 1"], [PAGE + " 2"]).not_nil!
    said = ->(from : String, to : String) { read(content, PAGE.sub(from, to)) }
    said.call("newest", "newest kqzxr").beside?(said.call("Total", "Total wvtpl")).should be_true
    said.call("newest", "newest 7").beside?(said.call("newest", "newest 8")).should be_true
    said.call("newest", "newest 7").beside?(said.call("Total", "Total 8")).should be_false
    said.call("newest", "").beside?(said.call("Total", "Total wvtpl")).should be_false
  end

  # A list under a heading with an advertisement in it, and what is new on every page.
  describe "what is between two landmarks" do
    rows = %w[amber basket candle dolphin engine forest garden harbor]
    # `ad` is put in front of row `at`, once or twice, and `tail` after the list.
    page = ->(ad : String, at : Int32, list : Array(String), tail : String) do
      lines = list.map { |row| "<li>#{row} pie</li>" }
      lines.insert(at, "<div>#{ad}</div>")
      "<h1>Orders</h1> #{lines.join(' ')} <p>Total 48210</p>#{tail}"
    end
    ads = ["alpine", "burgundy burgundy", "cobalt", "dandelion", "emerald", "fuchsia"]
    calibrated = -> { of([page.call(ads[0], 3, rows, ""), page.call(ads[1], 3, rows, "")], [page.call(ads[2], 3, rows, "")]).not_nil! }

    it "is seen beside an advertisement that is another one each time" do
      content = calibrated.call
      content.moved?(read(content, page.call(ads[3], 3, rows, ""))).should be_false
      added = read(content, page.call(ads[3], 3, rows, " no rows left out"))
      added.fresh.should be_empty # this page writes new words each time
      added.gaps.size.should eq(1)
      content.moved?(added).should be_true
    end

    it "is seen when it is a number, or a word the page says elsewhere" do
      content = calibrated.call
      [" 7", " pie"].each do |tail|
        content.moved?(read(content, page.call(ads[3], 3, rows, tail))).should be_true
      end
    end

    it "is seen when a landmark went with it" do
      content = calibrated.call
      moved = read(content, page.call(ads[3], 3, rows - ["harbor"], ""))
      moved.gaps.size.should eq(1)
      content.moved?(moved.copy_with(missing: [] of UInt64)).should be_true
    end

    it "is learned from a control" do
      content = calibrated.call
      probe = read(content, page.call(ads[3], 3, rows, " 7"))
      content.learn(read(content, page.call(ads[4], 3, rows, " 8"))).should be_true
      content.moved?(probe).should be_false
      content.moved?(read(content, page.call(ads[4], 3, rows, " 9"))).should be_false
      content.moved?(read(content, page.call(ads[4], 3, rows, "").sub("amber", "amber 9"))).should be_true
    end

    it "is not read on a page that puts something new anywhere" do
      pages = [0, 3, 5, 7].map_with_index { |at, i| page.call(ads[i], at, rows, "") }
      content = of(pages.first(3), [pages.last]).not_nil!
      content.moved?(read(content, page.call(ads[4], 6, rows, ""))).should be_false
      content.moved?(read(content, page.call(ads[4], 6, rows - ["candle"], ""))).should be_true
    end

    it "is not read any more when each control moves another gap" do
      content = calibrated.call
      moved = ->(row : String) { read(content, page.call(ads[3], 3, rows, "").sub(row, "#{row} 7")) }
      content.moved?(moved.call("harbor")).should be_true
      rows.first(6).each { |row| content.learn(moved.call(row)).should be_true }
      content.moved?(moved.call("harbor")).should be_false
    end

    it "is not a name the page prints, wherever it puts it" do
      content = calibrated.call
      names = [{"order_total", "gq12ab34cd"}]
      last = read(content, page.call(ads[3], 3, rows, " <i>order total</i>"), names)
      # `total` is on the page as well, and here the printed one is the first.
      first = read(content, "<i>total</i> " + page.call(ads[3], 3, rows, ""), names)
      elsewhere = read(content, page.call(ads[3], 3, rows, " <i>order total</i>").sub("amber", "amber 7"), names)
      # Nothing says yet that the page does it for any name.
      [last, first, elsewhere].each { |moved| content.moved?(moved).should be_true }

      content.learn(read(content, page.call(ads[3], 3, rows, "").sub("basket", "basket <i>kqzx</i>"), [{"kqzx", "gq12ab34cd"}]))
      [last, first].each { |moved| content.moved?(moved).should be_false }
      content.moved?(elsewhere).should be_true
    end

    it "is not a name the page printed when it was calibrated" do
      content = of([page.call(ads[0], 3, rows, ""), page.call(ads[1], 3, rows, "")],
        [page.call(ads[2], 3, ["gq12ab34cd"] + rows, "")]).not_nil!
      content.moved?(read(content, page.call(ads[3], 3, rows, " <i>debug</i>"), [{"debug", "gq12ab34cd"}])).should be_false
      content.moved?(read(content, page.call(ads[3], 3, rows, " <i>7</i>"), [{"debug", "gq12ab34cd"}])).should be_true
    end

    it "is held against its landmarks, also when another page has been calibrated since" do
      content = calibrated.call
      moved = read(content, page.call(ads[3], 3, rows, " 7"))
      row = read(content, page.call(ads[3], 3, rows, "").sub("garden", "garden 7"))
      small = of(["<h1>Orders</h1>", "<h1>Orders</h1> 1"], ["<h1>Orders</h1> 2"]).not_nil!
      [moved, row].each do |stale|
        small.moved?(stale).should be_false
        small.learn(stale).should be_false
      end
      again = calibrated.call
      [moved, row].each { |stale| again.moved?(stale).should be_true }
      again.learn(row)
      again.moved?(row).should be_false
      again.moved?(moved).should be_true
    end

    it "is nothing to go by beside a control that moved one too" do
      content = calibrated.call
      probe = read(content, page.call(ads[3], 3, rows, " 7"))
      control = read(content, page.call(ads[3], 3, ["8"] + rows, ""))
      content.moved?(probe.beside(control)).should be_false
      content.moved?(probe.beside(read(content, page.call(ads[4], 3, rows, "")))).should be_true
    end
  end

  describe "the order of what the page says" do
    rows = %w[amber basket candle dolphin engine forest garden harbor]
    page = ->(list : Array(String), visits : Int32) { "<h1>Orders</h1> #{list.join(' ')} <p>visits #{visits}</p>" }
    calibrated = -> { of([page.call(rows, 1), page.call(rows, 2)], [page.call(rows, 3)]).not_nil! }

    it "is seen to change" do
      content = calibrated.call
      moved = read(content, page.call(rows.reverse, 4))
      {moved.missing, moved.fresh, moved.more, moved.longer}.should eq({[] of UInt64, [] of UInt64, [] of UInt64, 0})
      moved.turned.size.should eq(rows.size - 1)
      content.moved?(moved).should be_true
      moved.like?(read(content, page.call(rows.reverse, 5))).should be_true
      content.moved?(read(content, page.call(rows, 6))).should be_false
    end

    it "is nothing to go by beside a control in another order" do
      content = calibrated.call
      moved = read(content, page.call(rows.reverse, 4))
      content.moved?(moved.beside(read(content, page.call(rows.rotate(3), 5)))).should be_false
      content.moved?(moved.beside(read(content, page.call(rows, 5)))).should be_true
    end

    it "is seen where the rows say the same words around it" do
      priced = rows.map { |row| "#{row} price 5" }
      content = of([page.call(priced, 1), page.call(priced, 2)], [page.call(priced, 3)]).not_nil!
      content.moved?(read(content, page.call(priced.reverse, 4))).should be_true
    end

    it "is the page's own where the calibration pages differ in it" do
      content = of([page.call(rows, 1), page.call(rows.rotate(3), 2)], [page.call(rows, 3)]).not_nil!
      content.moved?(read(content, page.call(rows.reverse, 4))).should be_false
      content.moved?(read(content, page.call(rows - ["candle"], 4))).should be_true
    end

    it "is learned from a control, for the stretch that moved" do
      content = calibrated.call
      swapped = ->(at : Int32) { rows.dup.tap(&.swap(at, at + 1)) }
      probe = read(content, page.call(swapped.call(1), 4))
      content.learn(probe).should be_true
      content.moved?(probe).should be_false
      content.learn(probe).should be_false
      content.moved?(read(content, page.call(swapped.call(5), 5))).should be_true
    end

    it "is taken over from the calibration before" do
      before = calibrated.call
      before.learn(read(before, page.call(rows.reverse, 4)))
      after = calibrated.call
      after.moved?(read(after, page.call(rows.rotate(2), 4))).should be_true
      after.recall(before)
      after.moved?(read(after, page.call(rows.rotate(2), 4))).should be_false
      after.moved?(read(after, page.call(rows + ["7"], 4).sub("<h1>", "<h1>7 "))).should be_true
    end

    it "costs no more on a long page in another order each time" do
      long = Array.new(30_000) { |i| "row#{i}" }
      text = ->(seed : Int32) { long.shuffle(Random.new(seed)).join(' ') }
      content = of([text.call(0), text.call(0) + " a"], [text.call(0)]).not_nil!
      names = Array.new(128) { |i| {"row#{i}", "gq00000000"} }
      moved = C::NONE
      Time.measure { moved = read(content, text.call(1), names) }.should be < 100.milliseconds
      Time.measure { content.learn(moved) }.should be < 100.milliseconds
      content.moved?(moved).should be_false
    end

    it "is left alone on a page as long as what is read of one" do
      huge = Array.new(100_000) { |i| "row#{i % 30_000}" }.join(' ') + " tail" * 80_000
      content = of([huge, huge.sub("row7 ", "row8 ")], [huge]).not_nil!
      read(content, huge).turned.should be_empty
      content.recall(calibrated.call)
      calibrated.call.recall(content)
    end
  end

  # A refusal that prints the name: `user_id` is two words where `kqzx` was one.
  it "does not count the words of a name that the page prints" do
    page = ->(name : String, rest : String) { %({"title":"Invalid field","detail":"#{name} is not allowed.#{rest}"}) }
    content = of([page.call("kqzxkq", ""), page.call("vwzkjx", "")]).not_nil!
    read(content, page.call("user_id", ""), [{"user_id", "gq0ba4b8ff"}]).longer.should eq(0)
    read(content, page.call("other", " 7 8"), [{"other", "gq0ba4b8ff"}]).longer.should eq(2)
    # Not printed, so it is not the name.
    read(content, page.call("kqzxkq", " 7 8"), [{"user_id", "gq0ba4b8ff"}]).longer.should eq(2)
    # A word of the name that the page has anyway does not make it one that is printed.
    usual = of([PAGE, PAGE + " a", PAGE.sub("48210", "48211")], [PAGE.sub("48210", "48212")]).not_nil!
    names = [{"orders_id", "gq0ba4b8ff"}]
    read(usual, PAGE + " 7 8", names).longer.should eq(read(usual, PAGE + " 7 8", [{"kqzx", "gq0ba4b8ff"}]).longer)
  end

  it "covers a page that it counts on all of" do
    page, other = of([PAGE, PAGE + " a"], [PAGE]).not_nil!, of([PAGE, PAGE + " a"], [PAGE.sub("newest first", "")]).not_nil!
    page.covers?(page).should be_true
    page.covers?(other).should be_true
    other.covers?(page).should be_false
  end
end
