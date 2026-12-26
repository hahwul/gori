require "../spec_helper"

private alias M = Gori::Miner
private alias F = Gori::Fuzz

# `GET /orders`, whose page has a form for another endpoint. `answer` gets each request's
# parameters beside `q` and may add to the page.
private class ShopBackend < F::Backend
  getter origin : F::Origin
  getter sent : Int32 = 0
  getter carried = [] of Array(String)
  getter longest = 0

  def initialize(@page : String = PAGE, &@answer : Array(String) -> String)
    @origin = F::Origin.new("http", "shop.test", 80)
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    @sent += 1
    @longest = {@longest, String.new(bytes).lines.first.bytesize}.max
    names = String.new(bytes).lines.first.split(' ')[1].partition('?')[2].split('&').map(&.partition('=')[0]) - ["q"]
    @carried << names
    body = "<html>#{@page}#{@answer.call(names)}</html>"
    head = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: #{body.bytesize}\r\n\r\n".to_slice
    Gori::Repeater::Result.new(head, body.to_slice, Gori::Proxy::Codec::Http1.parse_response_head(head), 1000_i64)
  end
end

private PAGE = %(<form action="/ship"><input name="shipTo"><input name="q"><input name="field7"></form>)

private def mine(backend : ShopBackend, names : Array(String), seeds = [] of String, max_requests : Int64? = nil,
                 values = [] of String, bucket = 8, target = "/orders?q=1", asked : Int32? = nil,
                 host = "shop.test", location = M::Location::Query) : {Array(String), M::DoneEvent, Array(String), M::Engine}
  config = M::Config.new(locations: [location], concurrency: 1, max_requests: max_requests)
  config.values = values
  config.seed_names = seeds
  config.bucket_size[M::Location::Query] = bucket
  engine = M::Engine.new("GET #{target} HTTP/1.1\r\nHost: #{host}\r\n\r\n".to_slice, http2: false,
    names: seeds + names, backend: backend, config: config)
  asked.try { |count| engine.asked = count }
  found, notes, done = [] of String, [] of String, nil.as(M::DoneEvent?)
  engine.run do |ev|
    case ev
    when M::FindingEvent  then found << ev.finding.label
    when M::BaselineEvent then ev.note.try { |note| notes << note }
    when M::DoneEvent     then done = ev
    end
  end
  {found, done.not_nil!, notes, engine}
end

describe "Gori::Miner::Engine: the names the page itself uses" do
  names = (1..40).map { |i| "field#{i}" }

  it "finds a parameter that no list has" do
    backend = ShopBackend.new { |sent| sent.includes?("shipTo") ? "<p>Delivery to another address is on for you</p>" : "" }
    found, done, notes, engine = mine(backend, names)
    found.should eq(["shipTo"])
    notes.first.should contain("1 name the page uses added to the list (shipTo)")
    # `field7` was in the list already.
    done.progress.names_total.should eq(41)
    done.progress.names_done.should eq(41)
    engine.candidate_names.should eq(41)
  end

  it "leaves the run's own cache buster out" do
    page = %(#{PAGE}<script>window.query = {"q": "1", "#{M::CachebusterBackend::PARAM}": "0123456789abcdef"}</script>)
    found, done, _, engine = mine(ShopBackend.new(page) { "" }, names)
    found.should be_empty
    done.progress.names_total.should eq(41)
    engine.candidate_names.should eq(41)
  end

  it "sends them right behind the operator's own guesses" do
    backend = ShopBackend.new { "" }
    mine(backend, names, seeds: ["mine1", "mine2"])
    first = backend.carried.find!(&.includes?("mine1"))
    first.first(4).should eq(["mine1", "mine2", "shipTo", "field7"])
  end

  it "sends them behind the names read from the project as well" do
    backend = ShopBackend.new { "" }
    mine(backend, ["captured"] + names, seeds: ["mine1"], asked: 2)
    backend.carried.find!(&.includes?("mine1")).first(4).should eq(["mine1", "captured", "shipTo", "field7"])
  end

  # The page says each of its names once itself, which is not the list of what it ignores.
  it "finds one that the page leaves out of the names it ignores" do
    backend = ShopBackend.new { |sent| "<p>ignored: #{(sent - ["shipTo"]).join(", ")}</p>" }
    mine(backend, names)[0].should eq(["shipTo"])
  end

  it "says nothing of a name that the request has already" do
    backend = ShopBackend.new { "" }
    _, done, notes, engine = mine(backend, names, target: "/orders?q=1&shipTo=2")
    notes.should be_empty
    done.progress.names_total.should eq(40)
    engine.candidate_names.should eq(40)
  end

  it "counts a header in another spelling as the one in the list" do
    backend = ShopBackend.new(%(<input name="Field1"><input name="Shipto">)) { "" }
    _, done, notes, _ = mine(backend, names, location: M::Location::Headers)
    notes.first.should contain("1 name the page uses added to the list (Shipto)")
    done.progress.names_total.should eq(41)
  end

  # A malformed Host is a payload too.
  it "reads the page whatever bytes the request has for a host" do
    ["shop\xff.test", "[::1", "", "shop.test|(", "shop.test:80:80"].each do |host|
      _, done, _, _ = mine(ShopBackend.new { "" }, names, host: host)
      done.progress.names_done.should eq(41)
    end
  end

  it "sends them with each value too" do
    backend = ShopBackend.new { "" }
    _, done, _, _ = mine(backend, names, values: ["1", "true"])
    backend.carried.count(&.includes?("shipTo")).should eq(3)
    done.progress.names_total.should eq(3 * 41)
    done.progress.names_done.should eq(3 * 41)
  end

  # The width was settled with the list alone, and a short probe is padded up to it.
  it "leaves out a name too long for as many as go out at once" do
    long = "n" * 60
    backend = ShopBackend.new(%(<input name="#{long}"><input name="shipTo">)) { "" }
    mine(backend, (1..900).map { |i| "f#{i}" }, bucket: 400)
    backend.carried.any?(&.includes?(long)).should be_false
    backend.carried.any?(&.includes?("shipTo")).should be_true
    backend.longest.should be <= M::Inject::MAX_URL_BYTES + 100
    mine(backend, (1..900).map { |i| "f#{i}" })
    backend.carried.any?(&.includes?(long)).should be_true
  end

  it "says nothing where the page has none, and keeps no page" do
    backend = ShopBackend.new("<p>Nothing to see</p>") { "" }
    _, done, notes, engine = mine(backend, names)
    notes.should be_empty
    done.progress.names_total.should eq(40)
    engine.@report.not_nil!.samples.should be_empty
  end
end
