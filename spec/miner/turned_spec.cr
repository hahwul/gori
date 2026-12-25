require "../spec_helper"

private alias M = Gori::Miner
private alias F = Gori::Fuzz

# Answers as a target does whose session ends, or that goes down, at request `from`.
#
#   turned  what it answers from then on: {status, body}
#   back    the request it answers as before from again
#   hidden  a parameter that adds a line to the page while it answers normally
private class TurningBackend < F::Backend
  getter origin : F::Origin
  getter sent : Int32 = 0
  getter untouched : Int32 = 0

  PAGE = "<h1>Orders</h1> <p>Sorted by date, newest first.</p> " + "<li>row</li>" * 20

  def initialize(@origin : F::Origin, @from : Int32, @turned : {Int32, String},
                 @back : Int32 = Int32::MAX, @hidden : String? = nil, @echo : Bool = false)
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    @sent += 1
    line = String.new(bytes).lines.first
    @untouched += 1 if line.includes?("?q=1 ")
    status, body = 200, PAGE
    body += "\nDebug mode is on\n" * 30 if (name = @hidden) && line.includes?("&#{name}=")
    status, body = @turned if @from <= @sent < @back
    body += line if @echo && @from <= @sent < @back
    head = "HTTP/1.1 #{status} X\r\nContent-Length: #{body.bytesize}\r\n\r\n".to_slice
    Gori::Repeater::Result.new(head, body.to_slice, Gori::Proxy::Codec::Http1.parse_response_head(head), 1000_i64)
  end
end

private record Mined, findings : Array(M::Finding), done : M::Progress, stopped : Bool,
  notes : String, errors : Array(String)

private def mine(backend : F::Backend, names : Array(String)) : Mined
  config = M::Config.new(concurrency: 4, stability_rounds: 3)
  config.values = [] of String
  config.retry_pause = 1.millisecond
  engine = M::Engine.new("GET /orders?q=1 HTTP/1.1\r\nHost: h\r\n\r\n".to_slice, http2: false,
    names: names, backend: backend, config: config)
  findings = [] of M::Finding
  notes = [] of String?
  errors = [] of String
  done = nil.as(M::DoneEvent?)
  engine.run do |ev|
    case ev
    when M::FindingEvent  then findings << ev.finding
    when M::BaselineEvent then notes << ev.note
    when M::ErrorEvent    then errors << ev.message
    when M::DoneEvent     then done = ev
    end
  end
  Mined.new(findings, done.not_nil!.progress, done.not_nil!.stopped, notes.compact.join('\n'), errors)
end

describe "Gori::Miner::Engine: a target that changes during the run" do
  origin = F::Origin.new("http", "h", 80)
  names = (1..600).map { |i| "p#{i}" }

  it "reports nothing and stops when the session ends in a 403" do
    backend = TurningBackend.new(origin, 8, {403, "<h1>Forbidden</h1>"})
    run = mine(backend, names)
    run.findings.should be_empty
    run.stopped.should be_true
    run.errors.join.should contain("HTTP 403")
    run.done.names_done.should be < names.size # what was not asked is not called clean
    backend.sent.should be < 40
  end

  it "reports nothing when the session ends in a login page that quotes the URL" do
    run = mine(TurningBackend.new(origin, 8, {302, "Moved to /login?next="}, echo: true), names)
    run.findings.should be_empty
  end

  it "asks again what an outage answered, and finds the parameter behind it" do
    backend = TurningBackend.new(origin, 7, {503, "busy"}, back: 14, hidden: "p450")
    run = mine(backend, names)
    run.findings.map(&.name).should eq(["p450"])
    run.stopped.should be_false
    run.notes.should contain("HTTP 503")
    run.done.names_done.should eq(names.size)
    run.done.names_untested.should eq(0)
  end

  it "calibrates again when the same status starts to carry another page" do
    login = "<h1>Please sign in</h1> <form>Email Password Remember</form>"
    run = mine(TurningBackend.new(origin, 8, {200, login}), names)
    run.findings.should be_empty
    run.notes.should contain("another page")
    run.done.names_done.should eq(names.size)
  end

  it "still reports a parameter that turns the request away by itself" do
    backend = GuardedBackend.new(origin, "admin")
    run = mine(backend, names + ["admin"])
    run.findings.map { |f| {f.name, f.evidence, f.confidence} }
      .should eq([{"admin", M::Evidence::Status, M::Confidence::Confirmed}])
    run.stopped.should be_false
    run.done.names_untested.should eq(0)
  end
end

# A 403 for one parameter, whenever it is sent.
private class GuardedBackend < F::Backend
  getter origin : F::Origin

  def initialize(@origin : F::Origin, @name : String)
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    denied = String.new(bytes).lines.first.includes?("&#{@name}=")
    body = denied ? "no" : TurningBackend::PAGE
    head = "HTTP/1.1 #{denied ? 403 : 200} X\r\nContent-Length: #{body.bytesize}\r\n\r\n".to_slice
    Gori::Repeater::Result.new(head, body.to_slice, Gori::Proxy::Codec::Http1.parse_response_head(head), 1000_i64)
  end
end
