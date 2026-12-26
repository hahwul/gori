require "../spec_helper"

private alias M = Gori::Miner
private alias F = Gori::Fuzz

# A `PUT /me` that answers `{"ok":true}` whatever it is sent and MERGES the fields it accepts
# into an object only `GET /me` shows: mass assignment with no signal in the probe's own answer.
private class StoringBackend < F::Backend
  getter origin : F::Origin
  getter reads = [] of String
  getter read_spans = [] of Array({Int32, Int32})?
  getter sent = 0
  property on_send : Proc(Int32, Nil)?

  def initialize(@accepts : Array(String)?, @read_status : Int32 = 200, @replace : Bool = false)
    @origin = F::Origin.new("http", "h", 80)
    @object = {"email" => "a@h"} of String => String
  end

  def send(bytes : Bytes, verbatim : Array({Int32, Int32})? = nil) : Gori::Repeater::Result
    @sent += 1
    @on_send.try &.call(@sent)
    @read_spans << verbatim if bytes.size > 3 && bytes[0, 4] == "GET ".to_slice
    text = String.new(bytes)
    if text.starts_with?("GET ")
      @reads << text
      return answer(@read_status, @object.to_json)
    end
    @object = {} of String => String if @replace
    JSON.parse(text.partition("\r\n\r\n")[2]).as_h.each do |k, v|
      @object[k] = v.as_s? || v.to_json if @accepts.nil? || @accepts.try(&.includes?(k))
    end
    answer(200, %({"ok":true}))
  end

  private def answer(status : Int32, body : String) : Gori::Repeater::Result
    head = "HTTP/1.1 #{status} X\r\nContent-Type: application/json\r\nContent-Length: #{body.bytesize}\r\n\r\n".to_slice
    Gori::Repeater::Result.new(head, body.to_slice, Gori::Proxy::Codec::Http1.parse_response_head(head), 1000_i64)
  end
end

# A form with `me[mail]` and `team[name]`, which keeps `me[role]` and answers the same whatever it is sent.
private class FormBackend < F::Backend
  getter origin : F::Origin
  getter last_write = ""

  def initialize
    @origin = F::Origin.new("http", "h", 80)
    @role = "member"
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    text = String.new(bytes)
    body = %({"role":"#{@role}"})
    unless text.starts_with?("GET ")
      @last_write = text.partition("\r\n\r\n")[2]
      URI::Params.parse(@last_write)["me[role]"]?.try { |role| @role = role }
      body = %({"ok":true})
    end
    head = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: #{body.bytesize}\r\n\r\n".to_slice
    Gori::Repeater::Result.new(head, body.to_slice, Gori::Proxy::Codec::Http1.parse_response_head(head), 1000_i64)
  end
end

private def request(method = "PUT") : Bytes
  body = %({"email":"a@h"})
  ("#{method} /me HTTP/1.1\r\nHost: h\r\nCookie: s=1\r\nContent-Type: application/json\r\n" \
   "Content-Length: #{body.bytesize}\r\n\r\n#{body}").to_slice
end

private def run(backend : StoringBackend, base : Bytes = request) : {Array(M::Finding), M::Engine}
  config = M::Config.new
  config.locations = [M::Location::Json]
  engine = M::Engine.new(base, http2: false, names: ["role", "credit", "nick"], backend: backend, config: config)
  found = [] of M::Finding
  engine.run { |ev| found << ev.finding if ev.is_a?(M::FindingEvent) }
  {found, engine}
end

describe Gori::Miner::ReadBack do
  it "reports a field the target stored without echoing it" do
    backend = StoringBackend.new(["role"])
    found, engine = run(backend)
    found.map { |f| {f.name, f.evidence} }.should eq([{"role", M::Evidence::Stored}])
    engine.read_back_note.not_nil!.should contain("role")
    # Nothing is held literal, so a draft's `$SESSION` resolves here as it did in the probes.
    backend.read_spans.should eq([nil, nil])
    # A GET, and one more after a control write; as the same session, with nothing left that
    # describes a body.
    backend.reads.size.should eq(2)
    backend.reads[0].should start_with("GET /me HTTP/1.1\r\n")
    backend.reads[0].should contain("Cookie: s=1")
    backend.reads[0].downcase.should_not contain("content-")
  end

  it "reports no parameter on an endpoint that keeps every field it is sent" do
    found, engine = run(StoringBackend.new(nil))
    found.should be_empty
    engine.read_back_note.not_nil!.should contain("made-up names")
  end

  # Each write replaces the object, so the calibration's made-up names are gone from it by the
  # end and only the last bucket's candidates are left.
  it "tells an endpoint that replaces the object with anything from one that takes one field" do
    found, engine = run(StoringBackend.new(nil, replace: true))
    found.should be_empty
    engine.read_back_note.not_nil!.should contain("made-up names")
    found, _ = run(StoringBackend.new(["role"], replace: true))
    found.map(&.name).should eq(["role"])
  end

  it "says the read-back decided nothing when the GET is refused" do
    found, engine = run(StoringBackend.new(["role"], read_status: 404))
    found.should be_empty
    engine.read_back_note.not_nil!.should contain("404")
  end

  # The first sends are the calibration, and they are writes too.
  it "says a value may be left behind when the run is stopped, during calibration as well" do
    {1, 12}.each do |at|
      backend = StoringBackend.new(["role"])
      config = M::Config.new
      config.locations = [M::Location::Json]
      engine = M::Engine.new(request, http2: false, names: (1..2000).map { |i| "n#{i}" }, backend: backend, config: config)
      backend.on_send = ->(n : Int32) { engine.stop if n == at }
      engine.run { }
      backend.reads.should be_empty
      engine.read_back_note.not_nil!.should start_with("accepted fields may still hold a gori value")
    end
    engine = M::Engine.new(request, http2: false, names: ["role"], backend: StoringBackend.new(nil), config: M::Config.new)
    engine.stop
    engine.run { }
    engine.read_back_note.should be_nil
  end

  # The made-up field is written where the stored one is: beside it a target may keep anything.
  it "reports a field stored inside another, by its whole name" do
    backend = FormBackend.new
    body = "me[mail]=a%40h&team[name]=x"
    base = ("PUT /me HTTP/1.1\r\nHost: h\r\nContent-Type: application/x-www-form-urlencoded\r\n" \
            "Content-Length: #{body.bytesize}\r\n\r\n#{body}").to_slice
    config = M::Config.new
    config.locations = [M::Location::Form]
    engine = M::Engine.new(base, http2: false, names: ["role", "credit", "nick"], backend: backend, config: config)
    found = [] of M::Finding
    engine.run { |ev| found << ev.finding if ev.is_a?(M::FindingEvent) }
    found.map { |f| {f.name, f.evidence, f.confidence} }.should eq([{"me[role]", M::Evidence::Stored, M::Confidence::Confirmed}])
    engine.read_back_note.not_nil!.should contain("restore me[role]")
    backend.last_write.should contain("me%5B")
    backend.last_write.should_not contain("team%5B")
  end

  it "sends no read-back and no note for a request that writes nothing" do
    M.write_note(request("GET")).should be_nil
    M.write_note(request).not_nil!.should contain("PUT")
    backend = StoringBackend.new(["role"])
    engine = M::Engine.new("GET /me HTTP/1.1\r\nHost: h\r\n\r\n".to_slice, http2: false,
      names: ["role"], backend: backend, config: M::Config.new)
    engine.write_method.should be_nil
    engine.run { }
    engine.read_back_note.should be_nil
  end
end
