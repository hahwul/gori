require "../spec_helper"

private alias M = Gori::Miner
private alias F = Gori::Fuzz

# A JSON endpoint. Asked for each request: its number (from 1) and the fields it carries beside
# `q`. Answers {status, body}.
private class SchemaBackend < F::Backend
  getter origin : F::Origin
  getter sent : Int32 = 0
  getter widths = [] of Int32

  def initialize(&@answer : Int32, Hash(String, String) -> {Int32, String})
    @origin = F::Origin.new("http", "h", 80)
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    @sent += 1
    body = String.new(bytes).partition("\r\n\r\n")[2]
    fields = body.empty? ? {} of String => String : JSON.parse(body).as_h.transform_values(&.to_s)
    fields.delete("q")
    @widths << fields.size
    Fiber.yield
    status, answer = @answer.call(@sent, fields)
    head = "HTTP/1.1 #{status} X\r\nContent-Type: application/json\r\nContent-Length: #{answer.bytesize}\r\n\r\n".to_slice
    Gori::Repeater::Result.new(head, answer.to_slice, Gori::Proxy::Codec::Http1.parse_response_head(head), 1000_i64)
  end
end

private record Mined, found : Array(String), findings : Array(M::Finding), progress : M::Progress, notes : String

private def mine(backend : F::Backend, names : Array(String), concurrency = 4) : Mined
  config = M::Config.new(locations: [M::Location::Json], concurrency: concurrency, stability_rounds: 3)
  config.retry_pause = 1.millisecond
  found = [] of M::Finding
  notes = [] of String?
  done = nil.as(M::DoneEvent?)
  body = %({"q":"1"})
  request = "POST /orders HTTP/1.1\r\nHost: h\r\nContent-Type: application/json\r\nContent-Length: #{body.bytesize}\r\n\r\n#{body}"
  M::Engine.new(request.to_slice, http2: false, names: names, backend: backend, config: config).run do |ev|
    case ev
    when M::FindingEvent  then found << ev.finding
    when M::BaselineEvent then notes << ev.warning << ev.note
    when M::DoneEvent     then done = ev
    end
  end
  Mined.new(found.map(&.name).sort!, found, done.not_nil!.progress, notes.compact.join('\n'))
end

private OK = %({"orders":[{"id":17,"state":"open"},{"id":18,"state":"paid"}]})

private def refusal(messages : Array(String)) : {Int32, String}
  {400, {statusCode: 400, message: messages, error: "Bad Request"}.to_json}
end

describe "Gori::Miner::Engine: an endpoint that refuses names it does not know" do
  names = (1..300).map { |i| "field#{i}" }
  known = %w[role isAdmin]

  it "finds the ones it does not complain about, many at a time" do
    backend = SchemaBackend.new do |_, sent|
      unknown = sent.keys - known
      unknown.empty? ? {200, OK} : refusal(unknown.map { |name| "property #{name} should not exist" })
    end
    run = mine(backend, names + known)
    run.found.should eq(["isAdmin", "role"])
    run.findings.all?(&.confidence.confirmed?).should be_true
    run.progress.names_done.should eq(304) # `id` and `state`, which the page uses, as well
    run.progress.names_untested.should eq(0)
    run.notes.should contain("json refuses a name it does not know with HTTP 400")
    backend.sent.should be < 40
  end

  it "finds a field that is refused for its value" do
    backend = SchemaBackend.new do |_, sent|
      wrong = sent.keys & known
      messages = wrong.map { |name| "#{name} must be a boolean value" } + (sent.keys - known).map { |name| "property #{name} should not exist" }
      messages.empty? ? {200, OK} : refusal(messages)
    end
    mine(backend, names + known).found.should eq(["isAdmin", "role"])
  end

  # One name of many says nothing about the others, so each is asked by itself.
  {
    "names the first one only" => ->(unknown : Array(String)) { {400, %({"error":"json: unknown field \\"#{unknown.first}\\""})} },
    "does not say which"       => ->(_unknown : Array(String)) { {422, %({"error":"Unprocessable request"})} },
  }.each do |what, answer|
    it "asks each name by itself when the refusal #{what}" do
      backend = SchemaBackend.new do |_, sent|
        unknown = sent.keys - known
        unknown.empty? ? {200, OK} : answer.call(unknown)
      end
      run = mine(backend, names + known)
      run.found.should eq(["isAdmin", "role"])
      run.findings.map(&.evidence).uniq!.should eq([M::Evidence::Status])
      run.progress.names_untested.should eq(0)
      run.notes.should contain("each name is asked by itself")
      backend.sent.should be < 340
    end
  end

  it "says so, and finds nothing, when it refuses for another reason" do
    backend = SchemaBackend.new { |_, sent| sent.empty? ? {200, OK} : {403, "no"} }
    run = mine(backend, names)
    run.found.should be_empty
    run.notes.should contain("refuses every bucket width")
    backend.sent.should be < 20
  end

  it "does not take the end of the refusals for a parameter" do
    backend = SchemaBackend.new do |n, sent|
      sent.empty? || n > 40 ? {200, OK} : {400, %({"error":"unknown field"})}
    end
    run = mine(backend, names)
    run.found.should be_empty
    run.progress.names_untested.should be > 200
  end

  it "finds a field whose refusal comes before the list, or names nobody" do
    backend = SchemaBackend.new do |_, sent|
      if sent.has_key?("limit")
        refusal(["expected a number"])
      elsif !(wrong = sent.keys & known).empty?
        refusal(wrong.map { |name| "#{name} must be a boolean value" })
      else
        sent.empty? ? {200, OK} : refusal(sent.keys.map { |name| "property #{name} should not exist" })
      end
    end
    mine(backend, names + known + ["limit"]).found.should eq(["isAdmin", "limit", "role"])
    backend.sent.should be < 80
  end

  it "does not take what else a refusal says for a known name" do
    backend = SchemaBackend.new do |_, sent|
      unknown = sent.keys - ["sort"]
      next {200, OK} if unknown.empty?
      refusal(unknown.map { |name| "unrecognized parameter [#{name}]#{" -> did you mean [sort]?" if name.starts_with?("sor")}" })
    end
    mine(backend, names + %w[sort sorts sorting sorted]).found.should eq(["sort"])
  end

  # Its own words come once per name, so at a width of 128 it says `field` 128 times.
  it "does not report the words the refusal is made of" do
    backend = SchemaBackend.new do |_, sent|
      unknown = sent.keys - ["role"]
      next {200, OK} if unknown.empty?
      {422, {errors: unknown.map { |name| {field: name, message: "unknown"} }}.to_json}
    end
    mine(backend, names + %w[errors field message unknown role]).found.should eq(["role"])
  end

  it "does not report names that are refused for how they are written, or let in for it" do
    digits = SchemaBackend.new { |_, sent| sent.keys.any?(&.matches?(/[0-9]/)) ? {406, "Not Acceptable"} : {200, OK} }
    mine(digits, ("aa".."zz").map { |word| "p#{word}" }.first(300)).found.should be_empty

    prefix = SchemaBackend.new { |_, sent| sent.keys.all?(&.starts_with?("x-")) ? {200, OK} : {400, %({"error":"additional properties not allowed"})} }
    mine(prefix, names + %w[x-real-ip x-debug x-user]).found.should be_empty
  end

  it "tells names apart that differ in case only" do
    backend = SchemaBackend.new do |_, sent|
      unknown = sent.keys - ["userId"]
      unknown.empty? ? {200, OK} : {400, {keys: unknown}.to_json}
    end
    mine(backend, names + %w[userid userId]).found.should eq(["userId"])
  end

  it "finds a name of one letter, and one of several words, every time" do
    40.times do
      backend = SchemaBackend.new do |_, sent|
        unknown = sent.keys - ["s", "user.role"]
        unknown.empty? ? {200, OK} : {400, {keys: unknown}.to_json}
      end
      mine(backend, names.first(20) + ["s", "user.role"]).found.should eq(["s", "user.role"])
    end
  end

  it "keeps a known field when the clock in the refusal has moved on" do
    backend = SchemaBackend.new do |n, sent|
      next {200, OK} if (sent.keys - ["role"]).empty?
      {400, %({"timestamp":"2026-12-25T10:#{n < 30 ? 14 : 15}:07.#{100 + n}+00:00","error":"Bad Request","message":"Unknown property"})}
    end
    mine(backend, names.first(60) + ["role"]).found.should eq(["role"])
  end

  it "is not confused by names that are refused in other words" do
    typed = %w[limit offset]
    backend = SchemaBackend.new do |_, sent|
      next refusal(["Invalid key: keys must not contain dots"]) if sent.keys.any?(&.includes?('.'))
      wrong = (sent.keys & typed).map { |name| "#{name} must be a number" }
      sent.empty? ? {200, OK} : refusal(wrong + (sent.keys - typed).map { |name| "unknown property #{name}" })
    end
    dotted = %w[user.role user.id filter.name]
    10.times do |i|
      mine(backend, dotted + names.first(60) + typed, concurrency: i.even? ? 1 : 10).found.should eq(typed)
    end
  end

  it "does not lose a known field to a server error now and then" do
    lost = (1..60).count do |seed|
      random = Random.new(seed)
      backend = SchemaBackend.new do |n, sent|
        next {502, "bad gateway"} if n > 14 && random.rand < 0.1
        unknown = sent.keys - ["role"]
        unknown.empty? ? {200, OK} : refusal(unknown.map { |name| "property #{name} should not exist" })
      end
      run = mine(backend, names + ["role"])
      run.found.empty? && run.progress.names_untested == 0
    end
    lost.should be < 4
  end

  it "finds a field whose refusal says more than the others" do
    backend = SchemaBackend.new do |_, sent|
      next {200, OK} if sent.empty?
      {400, sent.has_key?("limit") ? %({"error":"invalid request","field":"limit","expected":"number"}) : %({"error":"invalid request"})}
    end
    mine(backend, names.first(60) + ["limit"]).found.should eq(["limit"])
  end

  it "tests no more names when the refusals stop naming them" do
    backend = SchemaBackend.new do |n, sent|
      next {200, OK} if sent.empty?
      refusal(n > 14 ? ["bad request"] : sent.keys.map { |name| "property #{name} should not exist" })
    end
    run = mine(backend, (1..1500).map { |i| "field#{i}" }, concurrency: 1)
    run.found.should be_empty
    run.progress.names_untested.should be > 500
    run.notes.should contain("no longer says which names it refuses")
  end
end

describe "Gori::Miner::Engine: a page that names what it ignored" do
  names = (1..300).map { |i| "field#{i}" }

  it "finds the parameter it does not mention" do
    backend = SchemaBackend.new { |_, sent| {200, "#{OK} ignored: #{(sent.keys - ["verbose"]).join(", ")}"} }
    run = mine(backend, names + ["verbose"])
    run.findings.map { |f| {f.name, f.evidence, f.confidence} }.should eq([{"verbose", M::Evidence::Content, M::Confidence::Confirmed}])
  end

  it "does not report a name it writes in its own way" do
    backend = SchemaBackend.new do |_, sent|
      {200, "#{OK} ignored: #{sent.keys.map(&.gsub(/[-_.]/, " ")).join(", ")}"}
    end
    mine(backend, names + %w[page_size sort-by user.id]).found.should be_empty
  end

  # "title" is one of the page's own words too, in some answers and not in others.
  it "does not report a name that its own text also uses now and then" do
    random = Random.new(7)
    backend = SchemaBackend.new do |_, sent|
      story = random.rand(2) == 0 ? "title of the day: a good title" : "something else for a change"
      {200, "#{OK} #{story} ignored: #{sent.keys.join(", ")}"}
    end
    10.times { mine(backend, names + ["title", "day", "good"]).found.should be_empty }
  end

  it "finds a parameter that replaces the page, list and all" do
    ["id,state\n17,open\n", "field1 field2, no list #{"x " * 60}"].each do |other|
      backend = SchemaBackend.new do |_, sent|
        {200, sent.has_key?("format") ? other : "#{OK * 20} ignored: #{sent.keys.join(", ")}"}
      end
      mine(backend, names + ["format"]).found.should eq(["format"])
      backend.sent.should be < 60
    end
  end

  it "asks once whether a large page writes such names in its own way" do
    page = "row of the list " * 20_000
    backend = SchemaBackend.new { |_, sent| {200, "#{page} ignored: #{sent.keys.map(&.tr("_", " ")).join(", ")}"} }
    run = mine(backend, ("aa".."zz").map { |word| "page_#{word}" }.first(300))
    run.found.should be_empty
    run.progress.names_done.should eq(300)
    backend.sent.should be < 20
  end

  it "does not report a name for the piece of it that the page prints" do
    backend = SchemaBackend.new { |_, sent| {200, "#{OK} ignored: #{sent.keys.map(&.[0, 12]).join(", ")}"} }
    mine(backend, names + %w[authorization client_assertion_type code_challenge_method]).found.should be_empty
  end

  # Two made-up names are asked about each. Cut off, they can be one and the same, or a word the page
  # says anyway: then the second one seems to change nothing, and the real name to be a parameter.
  it "does not report one wherever the page cuts it, whatever made-up names are drawn" do
    long = %w[authorization client_assertion_type code_challenge_method]
    [12, 13, 15].each do |cut|
      backend = SchemaBackend.new { |_, sent| {200, "#{OK} ignored: #{sent.keys.map(&.[0, cut]).join(", ")}"} }
      6.times { mine(backend, names + long).found.should be_empty }
    end
  end
end
