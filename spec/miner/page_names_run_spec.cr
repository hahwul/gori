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

# `GET /people` of a server that reads `filter[state]=open` into an object, as PHP and Rails do.
private class NestingBackend < F::Backend
  getter origin : F::Origin
  getter lines = [] of String

  def initialize(&@answer : Hash(String, String) -> {Int32, String})
    @origin = F::Origin.new("http", "shop.test", 80)
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    @lines << (line = String.new(bytes).lines.first)
    given = URI::Params.parse(line.split(' ')[1].partition('?')[2]).to_h
    status, body = @answer.call(given)
    head = "HTTP/1.1 #{status} X\r\nContent-Type: text/html\r\nContent-Length: #{body.bytesize}\r\n\r\n".to_slice
    Gori::Repeater::Result.new(head, body.to_slice, Gori::Proxy::Codec::Http1.parse_response_head(head), 1000_i64)
  end
end

private record Mined, found : Array(String), done : M::DoneEvent, notes : Array(String), engine : M::Engine

private def mine_names(backend : NestingBackend, target : String, names : Array(String), values = [] of String) : Mined
  config = M::Config.new(locations: [M::Location::Query], concurrency: 1)
  config.values = values
  config.bucket_size[M::Location::Query] = 8
  engine = M::Engine.new("GET #{target} HTTP/1.1\r\nHost: shop.test\r\n\r\n".to_slice, http2: false,
    names: names, backend: backend, config: config)
  found, notes, done = [] of String, [] of String, nil.as(M::DoneEvent?)
  engine.run do |ev|
    case ev
    when M::FindingEvent  then found << ev.finding.label
    when M::BaselineEvent then ev.note.try { |note| notes << note }
    when M::DoneEvent     then done = ev
    end
  end
  Mined.new(found, done.not_nil!, notes, engine)
end

private PEOPLE = "<html><ul><li>Ann from Oslo</li><li>Ben from Rome</li><li>Cem from Lima</li></ul>"

describe "Gori::Miner::Engine: names inside the request's own fields" do
  names = (1..30).map { |i| "field#{i}" } + ["filter", "state", "debug"]

  it "finds a field beside the ones an object of the request has" do
    backend = NestingBackend.new do |given|
      # `filter=x` beside `filter[city]=…` takes the place of the object.
      city = given.has_key?("filter") ? nil : given["filter[city]"]?
      {200, city.nil? ? "<html><p>Everybody we know, in no order</p>" : PEOPLE + (given["filter[state]"]? ? "<p>Those that are away only</p>" : "")}
    end
    run = mine_names(backend, "/people?filter[city]=o", names)
    run.found.should eq(["filter[state]"])
    run.notes.first.should contain("names are tried inside filter[…] as well")
    run.done.progress.names_total.should eq(run.engine.random_tests)
    run.done.progress.names_done.should eq(run.engine.random_tests)
    run.engine.random_tests.should eq(32 + 33) # `filter` is there already
  end

  it "sends a name that is in the list with its place only there, and once" do
    # Whatever is added beside `filter` is all this answers to.
    backend = NestingBackend.new do |given|
      next {403, "<h1>Forbidden</h1>"} unless given.keys.all?(&.starts_with?("filter["))
      {200, PEOPLE + (given["filter[shift]"]? ? "<p>Those that work at night</p>" : "")}
    end
    run = mine_names(backend, "/people?filter[city]=o", names + ["filter[state]", "filter[shift]", "filter[city]", "page[size]"])
    run.found.should eq(["filter[shift]"])
    backend.lines.count(&.includes?("filter%5Bstate%5D=")).should eq(1)
    run.done.progress.names_done.should eq(run.done.progress.names_total)
    # `filter` and `filter[city]`, and not the two that were tried in their own place.
    run.engine.present_names.should eq([{M::Location::Query, 2}])
  end

  it "tries each value inside it too, and nothing twice" do
    backend = NestingBackend.new { |given| {200, PEOPLE + (given["filter[debug]"]? == "1" ? "<p>SELECT name FROM people</p>" : "")} }
    run = mine_names(backend, "/people?filter[city]=o", names, ["1", "true"])
    run.found.should eq(["filter[debug]=1"])
    run.done.progress.names_done.should eq(3 * (32 + 33))
    run.done.progress.names_total.should eq(3 * (32 + 33))
    backend.lines.count(&.includes?("filter%5Bdebug%5D=true")).should eq(0)
    backend.lines.count(&.includes?("&debug=true")).should eq(1)
  end

  # JSON:API servers refuse a filter they do not know, one at a time.
  it "reads the refusals inside one as those of that place alone" do
    unknown = ->(name : String) { !name.in?("filter[city]", "filter[state]") && name.starts_with?("filter[") }
    backend = NestingBackend.new do |given|
      bad = given.keys.find(&unknown)
      bad ? {400, %({"errors":[{"title":"Invalid filter field","detail":"#{bad[7...-1]} is not allowed."}]})} : {200, %({"people":[1,2,3]})}
    end
    listed = names + ["page_size", "sort_by", "user_id", "perPage"]
    run = mine_names(backend, "/people?filter[city]=o", listed, ["1", "true"])
    run.found.should eq(["filter[state]"])
    # By itself each of them, once for each value: `sort_by` is no other refusal for being two words.
    alone = backend.lines.compact_map(&.match(/&filter%5B(\w+)%5D=\w+ HTTP/)).map(&.[1])
    listed.reject("state").each { |name| {name, alone.count(name)}.should eq({name, 3}) }
    # The other places go on as before.
    backend.lines.count(&.includes?("&field1=1&field2=1")).should eq(1)
    # It costs a request for each name, and the operator is told while there is time to stop it.
    run.notes.last.should match(/inside filter\[…\]: query refuses a name it does not know with HTTP 400.*each name is asked by itself/)
  end

  it "does not say that every name is refused where only those inside are" do
    backend = NestingBackend.new { |given| given.keys.any? { |name| name != "filter[city]" && name.starts_with?("filter[") } ? {403, "<h1>Forbidden</h1>"} : {200, PEOPLE} }
    run = mine_names(backend, "/people?filter[city]=o", names)
    run.found.should be_empty
    run.engine.nothing_found_note.should_not contain("refuses any name")
    run.engine.values_to_try.should_not be_nil
  end

  # The values go out after the random ones have been to both places.
  it "keeps what it knows of the page apart from what it knows of one inside" do
    rows = [%({"id":1,"name":"Lamp","price":3}), %({"id":2,"name":"Desk","price":4}), %({"id":3,"name":"Iron","price":5})]
    [{400, %({"errors":[{"title":"Invalid filter field","detail":"That one is not allowed."}]})}, {200, %({"items":[],"hint":"nothing matches"})}].each do |refusal|
      backend = NestingBackend.new do |given|
        if given.keys.any? { |name| name != "filter[city]" && name.starts_with?("filter[") }
          refusal
        else
          {200, %({"items":[#{(given["sort"]? == "name" ? rows.rotate(1) : rows).join(',')}]})}
        end
      end
      run = mine_names(backend, "/items?filter[city]=o", names + ["sort"], ["1", "true", "@likely"])
      {refusal[0], run.found}.should eq({refusal[0], ["sort=name"]})
    end
  end

  it "asks nothing more of a request without one" do
    run = mine_names(NestingBackend.new { {200, PEOPLE} }, "/people?city=o&ids[]=1", names)
    run.notes.should be_empty
    run.done.progress.names_total.should eq(33)
  end
end

describe "Gori::Miner::Engine: another spelling of a name" do
  names = (1..30).map { |i| "field#{i}" } + ["id", "view", "View"]

  it "is no parameter of its own where names are read in any case" do
    backend = NestingBackend.new do |given|
      ids = given.select { |name, _| name.downcase == "id" }.values
      view = given.any? { |name, _| name.downcase == "view" }
      {200, ids == ["3"] ? PEOPLE + (view ? "<p>Phone numbers and addresses</p>" : "") : "<html><p>There is nobody of that number</p>"}
    end
    run = mine_names(backend, "/people?Id=3", names, ["1"])
    run.found.should eq(["view"])
    run.done.progress.names_done.should eq(run.done.progress.names_total)
    # Settled once, and not for each value.
    backend.lines.count(&.matches?(/[?&]id=1&/)).should eq(0)
  end

  it "is dropped when the list has all of them" do
    backend = NestingBackend.new { |given| {200, given.count { |name, _| name.downcase == "id" } == 1 ? PEOPLE : "<html><p>There is nobody of that number</p>"} }
    fields = (1..30).map { |i| "field#{i}" }
    mine_names(backend, "/people?Id=3", fields + ["id", "ID"]).found.should be_empty
    mine_names(backend, "/people?id=3", fields + ["Id", "ID"]).found.should be_empty
  end

  it "is dropped where only its last letter can be written in a third way" do
    backend = NestingBackend.new { |given| {200, given.count { |name, _| name.downcase == "_id" } == 1 ? PEOPLE : "<html><p>There is nobody of that number</p>"} }
    mine_names(backend, "/people?_id=3", (1..30).map { |i| "field#{i}" } + ["_ID"]).found.should be_empty
  end

  # The refusal has the word itself, whatever it refuses.
  it "is one where a third spelling is refused as any name is" do
    backend = NestingBackend.new do |given|
      given.keys.all?(&.in?("Id", "id")) ? {200, PEOPLE} : {400, %({"id":"err-1","error":"unknown param"})}
    end
    mine_names(backend, "/people?Id=3", names).found.should eq(["id"])
  end

  it "is one where they are not" do
    backend = NestingBackend.new { |given| {200, PEOPLE + (given["id"]? ? "<p>Only the one you asked for</p>" : "")} }
    mine_names(backend, "/people?Id=3", names).found.should eq(["id"])
  end
end

describe "Gori::Miner::Engine: the parameter a refusal asks for" do
  it "is tried first" do
    backend = NestingBackend.new { |given| given.has_key?("reportKind") ? {200, PEOPLE} : {400, %({"error":"Missing required parameter: reportKind"})} }
    run = mine_names(backend, "/people", (1..30).map { |i| "field#{i}" })
    run.found.should eq(["reportKind"])
    backend.lines.find!(&.includes?("field1=")).should contain("?reportKind=")
  end
end
