require "../support/unit"
require "../../src/gori/fuzz/page_folds"

private alias S = Gori::Fuzz::Shape

private WORDS = (%w[user profile Settings href div class span token café 2024 item12 a x /assets/app.js
  /reset/ login csrfToken_ sha256- &amp; <li> </li> != -- 7 0x1f error not found]) + [%(id="nav"), "\n\n", "\t"]
private ALPHABET = ('a'..'z').to_a + ('A'..'Z').to_a + ('0'..'9').to_a + ['+', '/', '-', '_']

private def random_text(rng : Random, size : Int32) : String
  String.build { |io| size.times { io << ALPHABET.sample(rng) } }
end

private def page(rng : Random, size : Int32) : String
  String.build do |io|
    while io.bytesize < size
      io << (rng.rand(20) == 0 ? random_text(rng, rng.rand(1..60)) : WORDS.sample(rng))
      io << {" ", " ", "\n", "", "\"", ">", "="}.sample(rng)
    end
  end
end

# The page with a few stretches of it replaced, as a token, a clock or an echo does.
private def changed(rng : Random, text : Bytes, payload : String) : Bytes
  io = IO::Memory.new
  at = 0
  cuts = Array.new(rng.rand(0..4)) { rng.rand(0..text.size) }.sort!
  cuts.each do |cut|
    next if cut < at
    io.write(text[at...cut])
    case rng.rand(5)
    when 0 then io << payload
    when 1 then io << random_text(rng, rng.rand(1..40))
    when 2 then io << WORDS.sample(rng)
    when 3 then io.write_byte(rng.rand(256).to_u8)
    end
    at = Math.min(cut + (rng.rand(3) == 0 ? 0 : rng.rand(0..40)), text.size)
  end
  io.write(text[at..])
  io.to_slice
end

describe Gori::Fuzz::Shape::PageFolds do
  it "gives every page the keys a fold of its own does" do
    rng = Random.new(20270102)
    (ENV["GORI_FOLD_ROUNDS"]? || 40).to_i.times do |round|
      # Around LEAST, in the usual range, and past the unit cap and the raw one.
      size = {rng.rand(1_500..3_000), rng.rand(3_000..30_000), rng.rand(30_000..90_000)}.sample(rng)
      size = rng.rand(250_000..290_000) if round % 40 == 7
      bases = Array.new(rng.rand(1..3)) { page(rng, size + rng.rand(200)).to_slice }
      folds = S::PageFolds.new
      12.times do
        payload = rng.rand(3) == 0 ? WORDS.sample(rng) : random_text(rng, rng.rand(3..30))
        body = changed(rng, bases.sample(rng), payload)
        needles = {[] of Bytes, [payload.to_slice], [payload.to_slice, "user".to_slice, Bytes.empty]}.sample(rng)
        folds.keys(body, needles).should eq(S.body_keys(body, needles)), "round #{round}"
      end
    end
  end

  it "stops at the unit cap where a fold of its own does" do
    folds = S::PageFolds.new
    rows = "<li>an item</li>\n" * 4_000
    folds.plain(rows.to_slice)
    (0..400).step(7) do |more|
      body = ("! " * more + rows).to_slice
      folds.plain(body).should eq(S.body_key(body)), more.to_s
    end
  end

  # Whether a run is a value shows up to BLOB_MIN bytes ahead of its first word, where a mark may
  # stand: each of these heads moves the marks by a word.
  it "folds a run that a later byte makes a value" do
    tail = "\n<p>the end</p>" * 300
    (900..1_000).each do |words|
      head = "ab " * words
      folds = S::PageFolds.new
      folds.plain("#{head}x7-Kd3 #{tail}".to_slice)
      {"x7-Kd3vQ9mZt4LpR8wYb2NcXs", "x7-Kd3vQ9mZt4LpR8wYb2NcXs==", "x7-Kd3-vQ9", "x7-Kd3"}.each do |run|
        body = "#{head}#{run} #{tail}".to_slice
        folds.plain(body).should eq(S.body_key(body)), "#{words} #{run}"
      end
    end
  end

  it "tells two pages apart by one token" do
    page = ->(token : String) { ("<li class=\"row\">an item</li>\n" * 400 + token + "\n<p>the end of it</p>" * 400).to_slice }
    folds = S::PageFolds.new
    first = folds.plain(page.call("one"))
    folds.plain(page.call("one")).should eq(first)
    other = folds.plain(page.call("another"))
    other.should_not eq(first)
    other.should eq(S.body_key(page.call("another")))
  end

  it "keeps no page after clear" do
    folds = S::PageFolds.new
    body = ("word " * 2_000).to_slice
    key = folds.plain(body)
    folds.clear
    folds.plain(body).should eq(key)
  end
end
