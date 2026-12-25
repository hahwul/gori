require "../spec_helper"

private alias M = Gori::Miner
private alias F = Gori::Fuzz

# `GET /s` and `POST /s` with switches: each name in `switches` adds its own line, and only when it
# is sent one of the values listed for it. `answer` may decide the whole reply instead.
private class SwitchBackend < F::Backend
  getter origin : F::Origin
  getter sent = 0
  getter lines = [] of String
  getter bodies = [] of String
  @on_send : Proc(Hash(String, String), String, Gori::Repeater::Result?)?

  def on_send(&@on_send : Hash(String, String), String -> Gori::Repeater::Result?)
  end

  def initialize(@switches : Hash(String, Array(String)), @echo_value : Bool = false)
    @origin = F::Origin.new("http", "h", 80)
  end

  def send(bytes : Bytes, verbatim : Array({Int32, Int32})? = nil) : Gori::Repeater::Result
    @sent += 1
    head, _, body = String.new(bytes).partition("\r\n\r\n")
    @lines << (line = head.lines.first)
    @bodies << body unless body.empty?
    params = given(line, body)
    if whole = @on_send.try &.call(params, line)
      return whole
    end
    hits = params.select { |name, value| @switches[name]?.try(&.includes?(value)) }
    SwitchBackend.answer(200, String.build do |io|
      io << "<html><body><p>Welcome to the catalogue of everything on sale</p>"
      hits.each_key { |name| io << "<p>The " << name << " panel has been opened for administrators</p>" }
      io << "<p>flags on: " << params.values.count("1") << "</p>" if @echo_value
      io << "</body></html>"
    end)
  end

  private def given(line : String, body : String) : Hash(String, String)
    return JSON.parse(body).as_h.transform_values(&.to_json) unless body.empty?
    pairs = line.split(' ')[1].partition('?')[2].split('&').map(&.partition('='))
    pairs.to_h { |(name, _, value)| {name, value} }
  end

  def self.answer(status : Int32, body : String) : Gori::Repeater::Result
    head = "HTTP/1.1 #{status} X\r\nContent-Type: text/html\r\nContent-Length: #{body.bytesize}\r\n\r\n".to_slice
    Gori::Repeater::Result.new(head, body.to_slice, Gori::Proxy::Codec::Http1.parse_response_head(head), 1000_i64)
  end
end

private record Run, found : Array(M::Finding), done : M::Progress, stopped : Bool, warnings : Array(String), engine : M::Engine do
  def labels
    found.map(&.label).sort!
  end
end

private NAMES = (1..200).map { |i| "field#{i}" } + ["debug", "admin", "verbose", "role"]
private GET   = "GET /s?q=1 HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
private BODY  = %({"q":"1"})
private POST  = "POST /s HTTP/1.1\r\nHost: h\r\nContent-Type: application/json\r\nContent-Length: #{BODY.bytesize}\r\n\r\n#{BODY}".to_slice

private def mine(backend : SwitchBackend, base : Bytes = GET, values : Array(String)? = nil,
                 location : M::Location = M::Location::Query, max_requests : Int64? = nil,
                 names : Array(String) = NAMES, bucket : Int32? = nil, &on_event : M::Event ->) : Run
  config = M::Config.new(locations: [location], concurrency: 4, max_requests: max_requests)
  bucket.try { |width| config.bucket_size[location] = width }
  config.values = values
  config.retry_pause = 1.millisecond
  config.retries = 0
  engine = M::Engine.new(base, http2: false, names: names, backend: backend, config: config)
  found, warnings, done, stopped = [] of M::Finding, [] of String, nil, false
  engine.run do |ev|
    on_event.call(ev)
    case ev
    when M::FindingEvent  then found << ev.finding
    when M::BaselineEvent then ev.warning.try { |text| warnings << text }
    when M::DoneEvent     then done, stopped = ev.progress, ev.stopped
    end
  end
  Run.new(found, done.not_nil!, stopped, warnings, engine)
end

private def mine(backend : SwitchBackend, *args, **options) : Run
  mine(backend, *args, **options) { |_| }
end

describe "Gori::Miner::Engine: values a parameter waits for" do
  it "finds a switch by the value it reacts to, and says which" do
    backend = SwitchBackend.new({"debug" => ["1"], "admin" => ["true"], "role" => ["admin"], "tab" => ["billing"]})
    run = mine(backend, names: NAMES + ["tab"])
    run.labels.should eq(["admin=true", "debug=1", "role=admin"])
    run.found.each(&.canary.should(be_nil))
    # Every name once per value it could go out with, found or not; `role` is the one that suggests
    # a value of its own.
    run.done.names_total.should eq(3 * (NAMES.size + 1) + 1)
    run.done.names_done.should eq(run.done.names_total)
    run.done.names_untested.should eq(0)
    run.done.unit.should eq("checks")
  end

  it "reports a name once, under a random value when that is enough" do
    any = SwitchBackend.new({} of String => Array(String))
    any.on_send do |params, _line|
      params.has_key?("debug") ? SwitchBackend.answer(302, "") : nil
    end
    run = mine(any)
    run.labels.should eq(["debug"])
    any.lines.count(&.includes?("debug=1")).should eq(0)

    run = mine(SwitchBackend.new({"debug" => ["1", "true"]}))
    run.labels.should eq(["debug=1"])
  end

  it "sends whatever values it is given, and only those" do
    backend = SwitchBackend.new({"role" => ["admin"], "debug" => ["1"]})
    mine(backend, values: ["admin"]).labels.should eq(["role=admin"])
    backend.lines.any?(&.includes?("debug=1")).should be_false
  end

  it "makes one pass when there are no values" do
    backend = SwitchBackend.new({"debug" => ["1"]})
    run = mine(backend, values: [] of String)
    run.found.should be_empty
    run.done.names_total.should eq(NAMES.size)
    run.done.unit.should eq("names")
  end

  describe "the value a name suggests" do
    names = NAMES + ["format", "lang", "next", "exportFormat"]

    it "goes out with that name, and only with those that suggest one" do
      backend = SwitchBackend.new({"format" => ["json"], "lang" => ["fr"], "exportFormat" => ["csv"]})
      run = mine(backend, values: ["@likely"], names: names)
      run.labels.should eq(["format=json", "lang=fr"])
      run.done.names_total.should eq(names.size + 5) # and `role`, which NAMES has
      run.done.names_done.should eq(run.done.names_total)
      # Every bucket with a random value first; a tested name never goes out with another's.
      backend.lines.flat_map(&.scan(/[?&]role=([^& ]*)/).map(&.[1])).reject(&.starts_with?("gq")).uniq!.should eq(["admin"])
      backend.lines.none?(&.includes?("@likely")).should be_true
    end

    it "costs nothing where no name suggests one" do
      plain = (1..50).map { |i| "field#{i}" }
      sent = [["@likely"], [] of String].map do |values|
        mine(SwitchBackend.new({} of String => Array(String)), values: values, names: plain).done.sent
      end
      sent[0].should eq(sent[1])
    end

    it "is JSON's own number or boolean in a body that has others beside it" do
      backend = SwitchBackend.new({} of String => Array(String))
      mine(backend, base: POST, location: M::Location::Json, values: ["@likely"], names: ["page", "cache", "role"])
      last = backend.bodies.map { |body| JSON.parse(body) }.reverse_each.find!(&.["role"]?.== "admin")
      last["page"].raw.should eq(2_i64)
      last["cache"].raw.should be_false
    end

    # Its control has the values in turn, so another one stands beside each made-up name.
    it "is not taken for a parameter where the page reacts to the value under any name" do
      backend = SwitchBackend.new({"lang" => ["fr"]})
      backend.on_send do |params, _line|
        SwitchBackend.answer(403, "blocked") if params.count { |_, value| value == "admin" } > 5
      end
      mine(backend, values: ["@likely"], names: names).labels.should eq(["lang=fr"])

      backend = SwitchBackend.new({} of String => Array(String))
      backend.on_send do |params, _line|
        next SwitchBackend.answer(414, "too many") if params.size > 6 # so its control has five of them
        SwitchBackend.answer(302, "") if params.values.includes?("%2Fgq")
      end
      run = mine(backend, values: ["@likely"], names: names)
      run.found.should be_empty
      backend.lines.any?(&.includes?("next=%2Fgq")).should be_true
    end

    it "is kept when only one of its two controls was answered in another way" do
      twins = 0
      backend = SwitchBackend.new({"role" => ["admin"]})
      backend.on_send do |params, _line|
        next if params.has_key?("role") || params.size != 6 || !params.values.includes?("admin")
        twins += 1
        SwitchBackend.answer(200, "<html><body><p>Down for a moment</p></body></html>") if twins == 1
      end
      run = mine(backend, values: ["@likely"], names: ["role", "other"], bucket: 5)
      run.labels.should eq(["role=admin"])
      twins.should eq(2)
    end

    # A page of a strict API quotes every value it was sent, so all of its refusals say `json`.
    it "costs few requests where the refusal of a name quotes its value" do
      sent = [["1"], ["@likely"]].map do |values|
        backend = SwitchBackend.new({"format" => ["json"]})
        backend.on_send do |params, _line|
          bad = params.reject { |name, value| name == "q" || (name == "format" && value == "json") }
          SwitchBackend.answer(422, bad.map { |name, value| {loc: ["query", name], msg: "not permitted", input: value} }.to_json) unless bad.empty?
        end
        run = mine(backend, values: values, names: M::Wordlist.builtin)
        run.labels.should eq(values == ["1"] ? [] of String : ["format=json"])
        run.done.sent
      end
      (sent[1] - sent[0]).should be < 40
    end

    # One value a filter drops the connection on must not take the names with it that came along.
    it "tests the other names where the target gives no answer to one of the values" do
      dropped = 0
      backend = SwitchBackend.new({"lang" => ["fr"], "format" => ["json"]})
      backend.on_send do |params, _line|
        next unless params.values.includes?("%2Fgq")
        dropped += 1
        Gori::Repeater::Result.new(Bytes.empty, nil, nil, 0_i64, error: "connection reset")
      end
      names = M::Wordlist.builtin
      [128, 32].each do |bucket|
        dropped = 0
        run = mine(backend, values: ["@likely"], names: names, bucket: bucket)
        run.labels.should eq(["format=json", "lang=fr"])
        run.done.names_untested.should eq(names.count { |name| M::LikelyValues.of(name) == "/gq" })
        run.done.names_done.should eq(run.done.names_total)
        dropped.should be < 45 # one of the names has shown it
      end
    end

    it "is read apart from what the refusal of a single name says itself" do
      backend = SwitchBackend.new({} of String => Array(String))
      backend.on_send do |params, _line|
        next if params.size < 2
        SwitchBackend.answer(400, %({"error":"invalid request","code":#{params["role"]? == "admin" ? 2 : 1}}))
      end
      mine(backend, values: ["@likely"], names: ["role"] + (1..32).map { |i| "field#{i}" }).labels.should eq(["role=admin"])
    end

    it "leaves the width alone that the next value goes out with" do
      plain, likely, both = [["0", "false"], ["@likely"], ["@likely", "0", "false"]].map do |values|
        backend = SwitchBackend.new({} of String => Array(String))
        backend.on_send { |params, _line| SwitchBackend.answer(403, "blocked") if params.values.includes?("admin") }
        mine(backend, values: values, names: M::Wordlist.builtin).done.sent
      end
      (both - likely).should be <= plain
    end

    it "is not looked for in a name that is not valid text" do
      run = mine(SwitchBackend.new({"role" => ["admin"]}), names: ["fi\xe9ld", "role"])
      run.labels.should eq(["role=admin"])
      run.done.names_done.should eq(run.done.names_total)
    end
  end

  # The made-up names of the control carry the value as well.
  it "does not take a page that counts the value itself for a parameter" do
    run = mine(SwitchBackend.new({"debug" => ["1"]}, echo_value: true))
    run.labels.should eq(["debug=1"])
  end

  it "samples the untouched page once more for each value, and not all over" do
    backend = SwitchBackend.new({} of String => Array(String))
    once = mine(backend, values: [] of String).done.sent
    twice = mine(SwitchBackend.new({} of String => Array(String)), values: ["1"]).done.sent
    (twice - once).should be < once
  end

  describe "a request that writes" do
    it "is sent the values only when they are asked for" do
      backend = SwitchBackend.new({"debug" => ["1"], "admin" => ["true"]})
      run = mine(backend, base: POST, location: M::Location::Json)
      run.found.should be_empty
      run.engine.values.should be_empty

      run = mine(backend, base: POST, location: M::Location::Json, values: ["1", "true"])
      run.labels.should eq(["admin=true", "debug=1"])
    end

    it "is sent JSON's own numbers and booleans, and a word as a string" do
      backend = SwitchBackend.new({} of String => Array(String))
      mine(backend, base: POST, location: M::Location::Json, values: ["1", "true", "admin"])
      sent = backend.bodies.compact_map { |body| JSON.parse(body)["debug"]?.try(&.raw) }
      sent.should contain(1_i64)
      sent.should contain(true)
      sent.should contain("admin")
    end
  end

  # `{"error":"invalid request"}` for an unknown name and for a known one with a bad value alike.
  describe "a location that refuses unknown names without naming them" do
    names = ["debug", "limit"] + (1..40).map { |i| "field#{i}" }
    schema = ->(params : Hash(String, String), _line : String) do
      bad = params.any? { |name, value| name != "q" && !(name == "debug" && value == "true") }
      bad ? SwitchBackend.answer(400, %({"error":"invalid request"})) : nil.as(Gori::Repeater::Result?)
    end

    it "is asked again with the values that were chosen for the run" do
      backend = SwitchBackend.new({"debug" => ["true"]})
      backend.on_send(&schema)
      run = mine(backend, base: POST, location: M::Location::Json, values: ["1", "true"], names: names)
      run.labels.should eq(["debug=true"])
      run.done.names_done.should eq(run.done.names_total)
    end

    it "is not by default, and the run says so" do
      backend = SwitchBackend.new({"debug" => ["true"]})
      backend.on_send(&schema)
      notes = [] of String
      run = mine(backend, names: names) { |ev| ev.note.try { |note| notes << note } if ev.is_a?(M::BaselineEvent) }
      run.found.should be_empty
      notes.last.should start_with("1, true and one its name suggests (format=json) were not tried at query") # the TUI has one row
      run.engine.values_sent.should be_empty
      run.engine.values_skipped.should eq([M::Location::Query])
      run.engine.nothing_found_note.should_not contain("then with")
      run.engine.values_to_try.should eq(["1", "true", "@likely"])
      run.done.names_done.should eq(run.done.names_total)
    end
  end

  # Read a bucket at a time, so the passes cost what they do elsewhere. The list may hold a known
  # name with a bad value as well as the unknown ones.
  it "asks a location again that lists the names it refuses" do
    backend = SwitchBackend.new({"debug" => ["1"]})
    backend.on_send do |params, _line|
      failing = params.compact_map { |name, value| name unless name == "q" || (name == "debug" && value == "1") }
      failing.empty? ? nil : SwitchBackend.answer(400, %({"error":"invalid fields: #{failing.join(", ")}"}))
    end
    run = mine(backend)
    run.labels.should eq(["debug=1"])
    run.engine.values_sent.should eq(["1", "true", "@likely"])
    run.done.sent.should be < NAMES.size
    run.done.names_done.should eq(run.done.names_total)
    run.done.names_untested.should eq(0)
  end

  it "suggests no value where any name is refused" do
    backend = SwitchBackend.new({} of String => Array(String))
    backend.on_send { |params, _line| SwitchBackend.answer(403, "no") if params.size > 1 }
    run = mine(backend, values: ["1", "true"])
    run.found.should be_empty
    run.engine.values_sent.should be_empty
    run.engine.values_to_try.should be_nil
    run.engine.nothing_found_note.should_not contain("mine again")
  end

  # The room a long value took says nothing about a short one.
  it "goes back to wide buckets after a long value" do
    long = "a" * 1500
    names = (1..200).map { |i| "field#{i}" }
    sent = [["1", long], [long, "1"]].map { |values| mine(SwitchBackend.new({} of String => Array(String)), values: values, names: names).done.sent }
    (sent[1] - sent[0]).abs.should be <= 3
  end

  it "stops in the middle of a pass, and at the budget" do
    backend = SwitchBackend.new({"admin" => ["true"]})
    engine = nil.as(M::Engine?)
    config = M::Config.new(locations: [M::Location::Query], concurrency: 4)
    engine = M::Engine.new(GET, http2: false, names: NAMES, backend: backend, config: config)
    backend.on_send do |_params, line|
      engine.try(&.stop) if line.includes?("=1&")
      nil.as(Gori::Repeater::Result?)
    end
    done = nil.as(M::DoneEvent?)
    engine.run { |ev| done = ev if ev.is_a?(M::DoneEvent) }
    done.not_nil!.stopped.should be_true
    done.not_nil!.progress.names_done.should be < 3 * NAMES.size

    first = mine(SwitchBackend.new({} of String => Array(String)), values: [] of String).done.sent
    run = mine(SwitchBackend.new({"admin" => ["true"]}), max_requests: first + 2)
    run.done.sent.should be <= first + 2
    run.done.names_done.should be < run.done.names_total
    run.engine.budget_exhausted?.should be_true
  end

  it "ends the run when the target is gone by the second pass, and claims nothing about it" do
    backend = SwitchBackend.new({} of String => Array(String))
    first = mine(backend, values: [] of String).done.sent
    backend = SwitchBackend.new({} of String => Array(String))
    backend.on_send do |_params, _line|
      Gori::Repeater::Result.new(Bytes.empty, nil, nil, 0_i64, error: "connection refused") if backend.sent > first
    end
    run = mine(backend, values: ["1"])
    run.stopped.should be_true
    run.done.names_done.should eq(NAMES.size)
    run.engine.values_sent.should be_empty
  end

  it "asks again when only the first request of a pass was dropped" do
    first = mine(SwitchBackend.new({} of String => Array(String)), values: [] of String).done.sent
    backend = SwitchBackend.new({"debug" => ["1"]})
    backend.on_send do |_params, _line|
      Gori::Repeater::Result.new(Bytes.empty, nil, nil, 0_i64, error: "connection reset") if backend.sent == first + 1
    end
    run = mine(backend, values: ["1"])
    run.labels.should eq(["debug=1"])
    run.done.names_untested.should eq(0)
  end

  it "keeps no page once the run is over" do
    run = mine(SwitchBackend.new({} of String => Array(String)))
    run.engine.@report.not_nil!.samples.should be_empty
  end

  # `ReadBack` looks at what the run stored before a second value is written over it.
  it "reads back what a write left before the next value goes out" do
    stored = {} of String => String
    order = [] of String
    backend = SwitchBackend.new({} of String => Array(String))
    backend.on_send do |params, line|
      if line.starts_with?("GET ")
        order << "read"
      else
        order << "one" if params["field1"]? == "1"
        params["role"]?.try { |value| stored["role"] = value }
      end
      SwitchBackend.answer(200, line.starts_with?("GET ") ? stored.to_json : "ok")
    end
    run = mine(backend, base: POST, location: M::Location::Json, values: ["1"])
    run.found.map { |f| {f.label, f.evidence} }.should eq([{"role", M::Evidence::Stored}])
    order.index("read").not_nil!.should be < order.index("one").not_nil!
    order[order.index("one").not_nil!..].should_not contain("read")
    run.engine.read_back_note.not_nil!.should end_with("1 went out after that, so an accepted field may hold one of them now")
  end
end

describe "Gori::Miner::Config#values_for" do
  it "tries the usual values unless the request writes, and any that were asked for" do
    config = M::Config.new
    config.values_for(GET).should eq(["1", "true", "@likely"])
    config.values_for(POST).should be_empty
    config.values = [" admin ", "1", "", "1"]
    config.values_for(POST).should eq([" admin ", "1"])
    config.values = [] of String
    config.values_for(GET).should be_empty
  end

  it "suggests the usual values that did not go out, and then the others" do
    M.values_after([] of String).should eq(["1", "true", "@likely"])
    M.values_after(["@likely"]).should eq(["1", "true"])
    M.values_after(["1", "true", "@likely"]).should eq(["0", "false"])
    M.values_after(["1", "true", "@likely", "0", "false"]).should eq(["admin"])
  end

  it "reads a surface's list" do
    M.parse_values(" 1, true ,,1").should eq(["1", "true"])
    M.parse_values(["1", " true ", "", "1"]).should eq(["1", " true "]) # an array's entries as they are
    M.parse_values(["None"]).should be_empty
    M.parse_values(["none", "1"]).should eq(["none", "1"])
  end
end
