require "../spec_helper"

private alias M = Gori::Miner
private alias F = Gori::Fuzz

# A page of about 40 KB whose size moves by a few hundred bytes on its own, so a small effect is
# far inside the length band. The block is given the request line, the head to add to and the
# page to change.
private class PageBackend < F::Backend
  getter origin : F::Origin
  getter sent : Int32 = 0

  ROWS = (1..700).map { |i| "<li class=\"row\">Order #{i} shipped to the customer</li>" }.join('\n')

  def initialize(@origin : F::Origin, @wander : Bool = true, &@effect : String, String -> {String, String})
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    @sent += 1
    line = String.new(bytes).lines.first
    page = "<h1>Orders</h1> Sorted by date, newest first.\n#{ROWS}"
    page += "<!-- #{"#{@sent * 7919 % 97} " * (@sent * 37 % 80)} -->" if @wander
    extra, page = @effect.call(line, page)
    head = "HTTP/1.1 200 OK\r\nServer: t\r\n#{extra}Content-Length: #{page.bytesize}\r\n\r\n".to_slice
    Gori::Repeater::Result.new(head, page.to_slice, Gori::Proxy::Codec::Http1.parse_response_head(head), 1000_i64)
  end
end

private def value_of(line : String, name : String) : String?
  return nil unless at = line.index("&#{name}=")
  line[(at + name.size + 2)..].split(/[& ]/).first
end

private def mine(backend : F::Backend, names : Array(String)) : Array({String, M::Evidence, M::Confidence})
  found = [] of {String, M::Evidence, M::Confidence}
  M::Engine.new("GET /orders?q=1 HTTP/1.1\r\nHost: h\r\n\r\n".to_slice, http2: false, names: names,
    backend: backend, config: M::Config.new(concurrency: 4, stability_rounds: 3)).run do |ev|
    found << {ev.finding.name, ev.finding.evidence, ev.finding.confidence} if ev.is_a?(M::FindingEvent)
  end
  found
end

describe "Gori::Miner::Engine: an effect no count shows" do
  origin = F::Origin.new("http", "h", 80)
  names = (1..200).map { |i| "p#{i}" }
  confirmed = M::Confidence::Confirmed

  it "finds a parameter that swaps one word on a page whose size wanders" do
    backend = PageBackend.new(origin) do |line, page|
      {"", value_of(line, "p77") ? page.sub("newest", "oldest") : page}
    end
    mine(backend, names).should eq([{"p77", M::Evidence::Content, confirmed}])
  end

  it "finds a parameter that changes the value of a constant header" do
    backend = PageBackend.new(origin) do |line, page|
      {"Cache-Control: #{value_of(line, "p77") ? "no-store" : "public"}\r\n", page}
    end
    mine(backend, names).should eq([{"p77", M::Evidence::ResponseHeaders, confirmed}])
  end

  it "finds a parameter that sets another cookie" do
    backend = PageBackend.new(origin) do |line, page|
      {"Set-Cookie: sid=#{Random.rand(1_000_000)}\r\n#{"Set-Cookie: debug=1\r\n" if value_of(line, "p77")}", page}
    end
    mine(backend, names).should eq([{"p77", M::Evidence::ResponseHeaders, confirmed}])
  end

  it "says nothing about a cookie or a header whose value is another one each time" do
    backend = PageBackend.new(origin) do |_, page|
      {"X-Request-Id: #{Random::Secure.hex(8)}\r\nSet-Cookie: csrf_#{Random::Secure.hex(4)}=1\r\n", page}
    end
    mine(backend, names).should be_empty
  end

  it "finds a value that comes back in another case" do
    backend = PageBackend.new(origin) do |line, page|
      value = value_of(line, "p77")
      {"", value ? "#{page}<b>#{value.upcase}</b>" : page}
    end
    mine(backend, names).should eq([{"p77", M::Evidence::Reflection, confirmed}])
  end

  # The page prints its own URL once, so every value comes back, and one parameter's twice.
  it "finds the one value a page that quotes its URL prints once more" do
    backend = PageBackend.new(origin, wander: false) do |line, page|
      {"", "#{page}<link href=\"#{line.split(' ')[1]}\">#{value_of(line, "p77")}"}
    end
    mine(backend, names).map { |f| {f[0], f[1]} }.should eq([{"p77", M::Evidence::Reflection}])
  end

  it "finds a parameter that sorts the list the other way round" do
    backend = PageBackend.new(origin) do |line, page|
      {"", value_of(line, "p77") ? page.sub(PageBackend::ROWS, PageBackend::ROWS.lines.reverse!.join('\n')) : page}
    end
    mine(backend, names).should eq([{"p77", M::Evidence::Content, confirmed}])
  end

  # Another row in front each time: no two pages say the same words in the same places.
  it "asks little of a page that puts an advertisement anywhere, and still finds what goes missing" do
    ads = %w[alpine burgundy cobalt dandelion emerald fuchsia]
    served = 0
    advertise = ->(page : String) do
      served += 1
      page.sub("Order #{served * 211 % 700 + 1} ", "Order #{served * 211 % 700 + 1} #{ads[served % 6]} #{ads[served * 5 % 6]} ")
    end
    calm = PageBackend.new(origin, wander: false) { |_, page| {"", advertise.call(page)} }
    mine(calm, names).should be_empty
    calm.sent.should be < 60

    backend = PageBackend.new(origin, wander: false) do |line, page|
      {"", advertise.call(value_of(line, "p77") ? page.sub("newest first", "") : page)}
    end
    mine(backend, names).map(&.first).should eq(["p77"])
  end

  # A label that comes and goes, in another row each time: the made-up name that is asked to vouch for
  # `p77` meets it as often as not.
  it "finds a parameter also when made-up names move the page elsewhere" do
    served = 0
    backend = PageBackend.new(origin, wander: false) do |line, page|
      served += 1
      page = page.sub("Order #{served * 211 % 700 + 1} ", "Order #{served * 211 % 700 + 1} new ") if served.even?
      {"", value_of(line, "p77") ? page.sub("newest first", "") : page}
    end
    mine(backend, names).map(&.first).should eq(["p77"])
  end

  # A header list in alphabetical order: each name stands in another place.
  it "does not take the names a page lists for what they do" do
    backend = PageBackend.new(origin, wander: false) do |line, page|
      keys = line.scan(/[?&]([^=& ]+)=/).map(&.[1])
      {"", page.sub("</h1>", "</h1> #{(%w[accept host m7 q99 user] + keys).sort!.join("</i> <i>")}")}
    end
    mine(backend, names.map_with_index { |name, i| "#{(97 + i * 7 % 26).unsafe_chr}#{name}" }).should be_empty
    backend.sent.should be < 40
  end

  # As a proxy takes `x-forwarded-…`: a made-up name that begins like that does the same.
  it "finds each name of a family the target takes by its first words" do
    backend = PageBackend.new(origin) do |line, page|
      {"", line.includes?("x-shown-") ? page.sub("newest first", "") : page}
    end
    family = %w[x-shown-for x-shown-by x-shown-host]
    mine(backend, names + family).map(&.first).sort!.should eq(family.sort)
  end

  it "asks little of a page that says something more every other time, with nothing hidden" do
    served = 0
    backend = PageBackend.new(origin, wander: false) do |_, page|
      served += 1
      at = "Order #{served * 211 % 700 + 1} "
      {"", served.even? ? page.sub(at, "#{at}7 ") : page}
    end
    mine(backend, names).should be_empty
    backend.sent.should be < 60
  end

  it "does not take the row a name moves down for what the name does" do
    backend = PageBackend.new(origin, wander: false) do |line, page|
      keys = line.scan(/[?&]([^=& ]+)=/).map(&.[1])
      rows = (%w[accept host m7 q99 user] + keys).sort!.map_with_index(1) { |key, i| "<tr><td>#{i}</td><td>#{key}</td></tr>" }
      {"", page.sub("</h1>", "</h1> #{rows.join}")}
    end
    mine(backend, names.map_with_index { |name, i| "#{(97 + i * 7 % 26).unsafe_chr}#{name}" }).should be_empty
    backend.sent.should be < 40
  end
end
