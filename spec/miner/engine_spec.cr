require "../spec_helper"

private alias M = Gori::Miner
private alias F = Gori::Fuzz

# A backend that simulates a server with hidden parameters. It parses the query string
# of each request; if a "magic" param is present it changes the response accordingly:
#   - REFLECT params echo their (canary) value in the body.
#   - GROW params append extra bytes to the body (a metric/length signal, no reflection).
#   - ECHO mode reflects EVERY param value back (an echo API like httpbin/get), the
#     reflect-all false-positive trap the miner must recognise and suppress.
# Everything else returns a stable baseline body.
private class HiddenParamBackend < F::Backend
  getter origin : F::Origin
  getter sent : Int32 = 0

  def initialize(@origin : F::Origin, @reflect : Array(String) = [] of String,
                 @grow : Array(String) = [] of String, @echo : Bool = false)
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    @sent += 1
    params = query_params(bytes)
    body = "BASELINE BODY CONTENT"
    if @echo
      params.each { |k, v| body += " #{k}=#{v}" } # echo API: reflects ANY input value
    else
      @reflect.each { |name| (v = params[name]?) && (body += " reflected=#{v}") }
      @grow.each { |name| params.has_key?(name) && (body += " XXXXXXXXXXXXXXXXXXXXXXXXXXXXXX") }
    end
    ok(body)
  end

  private def query_params(bytes : Bytes) : Hash(String, String)
    pairs = Hash(String, String).new
    line = String.new(bytes).lines.first? || ""
    target = line.split(' ')[1]? || ""
    qi = target.index('?')
    return pairs unless qi
    target[(qi + 1)..].split('&').each do |pair|
      k, _, v = pair.partition('=')
      pairs[k] = v unless k.empty?
    end
    pairs
  end

  private def ok(body : String) : Gori::Repeater::Result
    head = "HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\n\r\n".to_slice
    resp = Gori::Proxy::Codec::Http1.parse_response_head(head)
    Gori::Repeater::Result.new(head, body.to_slice, resp, 1000_i64)
  end
end

# A page that reacts to HOW MANY parameters it was handed — a "N filters applied" counter, a
# canonical link that lists what was received, an error page quoting the query. It is the
# ordinary case on the web, and against the untouched baseline it moves on EVERY probe, which
# is why the location used to be written off wholesale and found nothing at all.
#
# `max_params` records the widest request it ever saw, so a spec can assert what the run
# actually put on the wire.
private class ParamCountBackend < F::Backend
  getter origin : F::Origin
  getter sent : Int32 = 0
  getter max_params : Int32 = 0

  # `refuse_over` stands in for a max_input_vars ceiling / an oversized-header refusal: past
  # that many parameters the request itself is rejected, whatever is in it.
  def initialize(@origin : F::Origin, @secret : String, @refuse_over : Int32 = 1024)
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    @sent += 1
    params = query_params(bytes)
    @max_params = params.size if params.size > @max_params
    return refused if params.size > @refuse_over
    body = String.build do |io|
      io << "BASELINE BODY CONTENT\n"
      # One row per parameter: the reaction a control of the same width cancels.
      params.size.times { |i| io << "filter row " << i << "\n" }
      io << "secret parameter accepted\nvalue applied to the request\nsee the audit log\n" if params.has_key?(@secret)
    end
    ok(body)
  end

  private def refused : Gori::Repeater::Result
    body = "too many parameters"
    head = "HTTP/1.1 400 Bad Request\r\nContent-Length: #{body.bytesize}\r\n\r\n".to_slice
    resp = Gori::Proxy::Codec::Http1.parse_response_head(head)
    Gori::Repeater::Result.new(head, body.to_slice, resp, 1000_i64)
  end

  private def query_params(bytes : Bytes) : Hash(String, String)
    pairs = Hash(String, String).new
    line = String.new(bytes).lines.first? || ""
    target = line.split(' ')[1]? || ""
    qi = target.index('?')
    return pairs unless qi
    target[(qi + 1)..].split('&').each do |pair|
      k, _, v = pair.partition('=')
      pairs[k] = v unless k.empty?
    end
    pairs
  end

  private def ok(body : String) : Gori::Repeater::Result
    head = "HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\n\r\n".to_slice
    resp = Gori::Proxy::Codec::Http1.parse_response_head(head)
    Gori::Repeater::Result.new(head, body.to_slice, resp, 1000_i64)
  end
end

# The secret changes the response in DIFFERENT ways depending on how much company it has: it
# always grows the body, and it additionally returns 500 when it arrives alone. A bucket
# therefore nominates it on Length and the isolating re-test answers Status.
private class KindFlipBackend < F::Backend
  getter origin : F::Origin

  def initialize(@origin : F::Origin, @secret : String)
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    params = query_params(bytes)
    hit = params.has_key?(@secret)
    body = "BASELINE BODY CONTENT"
    body += " XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX" if hit
    code = (hit && params.size <= 2) ? 500 : 200
    head = "HTTP/1.1 #{code} X\r\nContent-Length: #{body.bytesize}\r\n\r\n".to_slice
    resp = Gori::Proxy::Codec::Http1.parse_response_head(head)
    Gori::Repeater::Result.new(head, body.to_slice, resp, 1000_i64)
  end

  private def query_params(bytes : Bytes) : Hash(String, String)
    pairs = Hash(String, String).new
    line = String.new(bytes).lines.first? || ""
    target = line.split(' ')[1]? || ""
    qi = target.index('?')
    return pairs unless qi
    target[(qi + 1)..].split('&').each do |pair|
      k, _, v = pair.partition('=')
      pairs[k] = v unless k.empty?
    end
    pairs
  end
end

# Answers every request normally EXCEPT the `nth` one, which comes back 503 — a rate limiter
# tripping mid-run. Nothing in the request means anything to it: no name is hidden.
private class OneTransientBackend < F::Backend
  getter origin : F::Origin
  getter sent : Int32 = 0

  def initialize(@origin : F::Origin, @nth : Int32, @grow_after : Int32 = 0)
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    @sent += 1
    if @sent == @nth
      return result(503, "slow down")
    end
    # A body that drifts once, so a bucket has something to nominate a name on.
    body = "BASELINE BODY CONTENT"
    body += " XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX" if @grow_after > 0 && @sent > @grow_after
    result(200, body)
  end

  private def result(code : Int32, body : String) : Gori::Repeater::Result
    head = "HTTP/1.1 #{code} X\r\nContent-Length: #{body.bytesize}\r\n\r\n".to_slice
    resp = Gori::Proxy::Codec::Http1.parse_response_head(head)
    Gori::Repeater::Result.new(head, body.to_slice, resp, 1000_i64)
  end
end

# Returns one fixed (large) body regardless of input — for exercising the baseline
# tolerance floors on a big page.
private class FixedBodyBackend < F::Backend
  getter origin : F::Origin

  def initialize(@origin : F::Origin, @body : String)
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    head = "HTTP/1.1 200 OK\r\nContent-Length: #{@body.bytesize}\r\n\r\n".to_slice
    resp = Gori::Proxy::Codec::Http1.parse_response_head(head)
    Gori::Repeater::Result.new(head, @body.to_slice, resp, 1000_i64)
  end
end

# Answers its first `ok` sends, then hands back the request cap's own refusal for every one.
private class CapAfterBackend < F::Backend
  getter origin : F::Origin
  getter sent : Int32 = 0

  def initialize(@origin : F::Origin, @ok : Int32)
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    @sent += 1
    if @sent > @ok
      return Gori::Repeater::Result.new(Bytes.new(0), nil, nil, 0_i64, F::CappedBackend::CAP_ERROR)
    end
    body = "BASELINE BODY CONTENT"
    head = "HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\n\r\n".to_slice
    Gori::Repeater::Result.new(head, body.to_slice, Gori::Proxy::Codec::Http1.parse_response_head(head), 1000_i64)
  end
end

private class BlockedBackend < F::Backend
  getter origin : F::Origin
  getter sent : Int32 = 0

  def initialize(@origin : F::Origin, @reason : String)
  end

  # The shape Outbound-gated senders return: no head, no response, the reason in `error`.
  def send(bytes : Bytes) : Gori::Repeater::Result
    @sent += 1
    Gori::Repeater::Result.new(Bytes.new(0), nil, nil, 0_i64, @reason)
  end
end

# Reacts to a magic name at the QUERY *and* at the HEADER location, and yields inside every
# send so the scheduler can interleave — which is what makes the in-flight measurements below
# real rather than always 1.
#
#   max_in_flight     — the most sends outstanding at one moment.
#   mixed_in_flight   — a QUERY bucket and a HEADER bucket were outstanding TOGETHER, which
#                       a per-location schedule can never produce.
#   closed            — the end-of-run release of the send backend (the pool's sockets).
private class MultiLocationBackend < F::Backend
  getter origin : F::Origin
  getter sent : Int32 = 0
  getter closed : Bool = false
  getter max_in_flight : Int32 = 0
  getter mixed_in_flight : Bool = false

  def initialize(@origin : F::Origin, @magic : String)
    @in_flight = 0
    @query_in_flight = 0
    @header_in_flight = 0
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    text = String.new(bytes)
    line = text.lines.first? || ""
    # A canary is "gq" + 8 hex, injected as `name=gqXXXXXXXX` in the query and as
    # `name: gqXXXXXXXX` in a header — so the request itself says which bucket this is.
    query = line.includes?("=gq")
    header = text.includes?(": gq")
    @sent += 1
    @in_flight += 1
    @query_in_flight += 1 if query
    @header_in_flight += 1 if header
    @max_in_flight = @in_flight if @in_flight > @max_in_flight
    @mixed_in_flight = true if @query_in_flight > 0 && @header_in_flight > 0
    Fiber.yield
    @in_flight -= 1
    @query_in_flight -= 1 if query
    @header_in_flight -= 1 if header
    hit = line.includes?("#{@magic}=gq") || text.includes?("\r\n#{@magic}: gq")
    body = "BASELINE BODY CONTENT"
    body += " XXXXXXXXXXXXXXXXXXXXXXXXXXXXXX" if hit
    head = "HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\n\r\n".to_slice
    resp = Gori::Proxy::Codec::Http1.parse_response_head(head)
    Gori::Repeater::Result.new(head, body.to_slice, resp, 1000_i64)
  end

  def close : Nil
    @closed = true
  end
end

# Records, per send, how many of the run's CANDIDATE names the query carried — the size of
# the bucket that request tested. Baseline's raw probe carries none and its control probe
# carries only bogus `zz…` names, so neither pollutes the count. Grows the body for `magic`,
# so exactly one name is positive and the bisection follows a single, deterministic path
# whose bucket sizes reveal the branch factor. Used to pin `Engine#split`.
private class RecordingBucketBackend < F::Backend
  getter origin : F::Origin
  getter counts = [] of Int32

  def initialize(@origin : F::Origin, @candidates : Set(String), @magic : String)
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    params = query_params(bytes)
    @counts << params.keys.count { |k| @candidates.includes?(k) }
    body = "BASELINE BODY CONTENT"
    body += " XXXXXXXXXXXXXXXXXXXXXXXXXXXXXX" if params.has_key?(@magic)
    head = "HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\n\r\n".to_slice
    resp = Gori::Proxy::Codec::Http1.parse_response_head(head)
    Gori::Repeater::Result.new(head, body.to_slice, resp, 1000_i64)
  end

  private def query_params(bytes : Bytes) : Hash(String, String)
    pairs = Hash(String, String).new
    line = String.new(bytes).lines.first? || ""
    target = line.split(' ')[1]? || ""
    qi = target.index('?')
    return pairs unless qi
    target[(qi + 1)..].split('&').each do |pair|
      k, _, v = pair.partition('=')
      pairs[k] = v unless k.empty?
    end
    pairs
  end

  # The largest bucket tested AFTER the initial full bucket — i.e. the widest second-generation
  # sub-bucket the split produced. Smaller means a wider (shallower) split.
  def widest_split : Int32
    initial = @counts.max
    @counts.reject { |c| c == initial || c.zero? }.max? || 0
  end
end

# Raises out of `send` instead of answering — an unexpected INTERNAL failure, not a network
# error (those come back as `Result#error` and the engine already handles them).
#
# It raises only once a REAL candidate name is on the wire, which is precisely a bucket send
# from `process_bucket`. Selecting on the canary (`=gq…`) instead does NOT work: Baseline's
# control probe carries canary values too, so the raise landed in calibration, came out as an
# `ErrorEvent`, and never exercised the worker path at all — the run still "finished", which is
# exactly the false green this spec exists to avoid. Baseline's probes carry no candidate name
# (raw carries none, control carries bogus `zz…`), so this cannot fire before the workers run.
private class RaisingBackend < F::Backend
  getter origin : F::Origin
  getter sent : Int32 = 0

  def initialize(@origin : F::Origin, @candidates : Array(String))
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    @sent += 1
    line = String.new(bytes).lines.first? || ""
    raise "injected worker failure" if @candidates.any? { |n| line.includes?("#{n}=") }
    body = "BASELINE BODY CONTENT"
    head = "HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\n\r\n".to_slice
    resp = Gori::Proxy::Codec::Http1.parse_response_head(head)
    Gori::Repeater::Result.new(head, body.to_slice, resp, 1000_i64)
  end
end

# Counts sends, and trips `stop` on the Nth one so an example can cut a run at a chosen point.
# `reflect` makes every candidate name self-identify, which is what drives `process_bucket`'s
# widest fan-out: one `confirm` per reflected name, each up to `confirm_rounds` requests.
private class StopAtBackend < F::Backend
  getter origin : F::Origin
  getter sent : Int32 = 0
  property engine : M::Engine? = nil

  def initialize(@origin : F::Origin, @reflect : Array(String), @stop_at : Int32? = nil)
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    @sent += 1
    if (n = @stop_at) && @sent == n
      @engine.try(&.stop)
    end
    params = query_params(bytes)
    body = "BASELINE BODY CONTENT"
    @reflect.each { |name| (v = params[name]?) && (body += " reflected=#{v}") }
    head = "HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\n\r\n".to_slice
    resp = Gori::Proxy::Codec::Http1.parse_response_head(head)
    Gori::Repeater::Result.new(head, body.to_slice, resp, 1000_i64)
  end

  private def query_params(bytes : Bytes) : Hash(String, String)
    pairs = Hash(String, String).new
    line = String.new(bytes).lines.first? || ""
    target = line.split(' ')[1]? || ""
    qi = target.index('?')
    return pairs unless qi
    target[(qi + 1)..].split('&').each do |pair|
      k, _, v = pair.partition('=')
      pairs[k] = v unless k.empty?
    end
    pairs
  end
end

# Records every request it is handed, and answers a fixed baseline — for asserting what the
# miner actually put on the wire.
private class EchoRequestBackend < F::Backend
  getter origin : F::Origin
  getter wire = [] of String

  def initialize(@origin : F::Origin)
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    @wire << String.new(bytes)
    body = "BASELINE BODY CONTENT"
    head = "HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\n\r\n".to_slice
    resp = Gori::Proxy::Codec::Http1.parse_response_head(head)
    Gori::Repeater::Result.new(head, body.to_slice, resp, 1000_i64)
  end
end

# Answers a stable baseline until a probe carries `name`; then the run is stopped while that
# probe waits for the project budget, and it comes back the way `Outbound#admit` answers it.
private class BudgetStopBackend < F::Backend
  getter origin : F::Origin
  getter stopped_sends : Int32 = 0
  property engine : M::Engine?

  def initialize(@origin : F::Origin, @name : String)
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    if String.new(bytes).includes?(@name)
      @stopped_sends += 1
      @engine.try(&.stop)
      return Gori::Repeater::Result.new(Bytes.new(0), nil, nil, 0_i64, Gori::Outbound::BUDGET_STOPPED_ERROR)
    end
    body = "BASELINE BODY CONTENT"
    head = "HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\n\r\n".to_slice
    Gori::Repeater::Result.new(head, body.to_slice, Gori::Proxy::Codec::Http1.parse_response_head(head), 1000_i64)
  end
end

describe "a miner stop during a wait for the project budget" do
  it "counts no error for the probe that was never sent" do
    backend = BudgetStopBackend.new(F::Origin.new("http", "h", 80), "zzhidden")
    engine = M::Engine.new("GET /api HTTP/1.1\r\nHost: h\r\n\r\n".to_slice, http2: false,
      names: ["zzhidden"], backend: backend, config: cfg)
    backend.engine = engine
    done = nil.as(M::DoneEvent?)
    engine.run { |ev| done = ev if ev.is_a?(M::DoneEvent) }
    backend.stopped_sends.should be > 0
    done.should_not be_nil
    done.try(&.progress.errors).should eq(0)
    engine.first_error.should be_nil
  end
end

# Every send went out twice, as a keep-alive pool's stale re-send does below the caller's count
# (`Fuzz::Backend#extra_requests`).
private class ResentBackend < F::Backend
  getter origin : F::Origin
  getter calls : Int64 = 0_i64

  def initialize(@origin : F::Origin)
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    @calls += 1
    body = "BASELINE BODY CONTENT"
    head = "HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\n\r\n".to_slice
    Gori::Repeater::Result.new(head, body.to_slice, Gori::Proxy::Codec::Http1.parse_response_head(head), 1000_i64)
  end

  def extra_requests : Int64
    @calls
  end
end

describe "a miner run's reported requests" do
  it "counts a pool's re-sends, as Fuzz and the Sequencer do" do
    backend = ResentBackend.new(F::Origin.new("http", "h", 80))
    engine = M::Engine.new("GET /api HTTP/1.1\r\nHost: h\r\n\r\n".to_slice, http2: false,
      names: ["a", "b"], backend: backend, config: cfg)
    done = nil.as(M::DoneEvent?)
    engine.run { |ev| done = ev if ev.is_a?(M::DoneEvent) }
    backend.calls.should be > 0
    done.should_not(be_nil).progress.sent.should eq(backend.calls * 2)
  end
end

# Errors the first `fail_first` sends, then answers a stable baseline — a target that was
# unreachable for the calibration wave and healthy by the time the buckets went out.
private class DeadThenAliveBackend < F::Backend
  getter origin : F::Origin
  getter sent : Int32 = 0

  def initialize(@origin : F::Origin, @fail_first : Int32, @reason : String = "connection refused")
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    @sent += 1
    return Gori::Repeater::Result.new(Bytes.new(0), nil, nil, 0_i64, @reason) if @sent <= @fail_first
    body = "BASELINE BODY CONTENT"
    head = "HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\n\r\n".to_slice
    resp = Gori::Proxy::Codec::Http1.parse_response_head(head)
    Gori::Repeater::Result.new(head, body.to_slice, resp, 1000_i64)
  end
end

private def mine(backend : F::Backend, names : Array(String), config : M::Config) : Array(M::Finding)
  base = "GET /api HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
  engine = M::Engine.new(base, http2: false, names: names, backend: backend, config: config)
  findings = [] of M::Finding
  engine.run do |ev|
    findings << ev.finding if ev.is_a?(M::FindingEvent)
  end
  findings
end

private def cfg : M::Config
  c = M::Config.new
  c.values = [] of String
  c.locations = [M::Location::Query]
  c.bucket_size = M::Config::DEFAULT_BUCKETS.dup
  c.bucket_size[M::Location::Query] = 4 # small → forces bisection
  c.concurrency = 2
  c.stability_rounds = 2
  c.confirm_rounds = 1
  c.retries = 0
  c
end

describe Gori::Miner::Engine do
  it "isolates a reflected hidden parameter via bisection" do
    backend = HiddenParamBackend.new(F::Origin.new("http", "h", 80), reflect: ["secret"])
    names = ["alpha", "beta", "gamma", "secret", "delta", "epsilon", "zeta", "eta"]
    findings = mine(backend, names, cfg)

    secret = findings.find { |f| f.name == "secret" }
    raise "expected a finding for 'secret'" unless secret
    secret.location.should eq(M::Location::Query)
    secret.evidence.should eq(M::Evidence::Reflection)
    secret.confidence.should eq(M::Confidence::Confirmed)
    findings.map(&.name).should_not contain("alpha")
  end

  it "isolates a length-only (non-reflected) hidden parameter" do
    backend = HiddenParamBackend.new(F::Origin.new("http", "h", 80), grow: ["debug"])
    names = ["alpha", "beta", "gamma", "debug", "delta", "epsilon", "zeta", "eta"]
    findings = mine(backend, names, cfg)

    debug = findings.find { |f| f.name == "debug" }
    raise "expected a finding for 'debug'" unless debug
    debug.evidence.should eq(M::Evidence::Length)
    findings.size.should eq(1)
  end

  it "isolates EVERY hidden parameter when a whole bucket is positive, for no more requests" do
    # Two guarantees for the densest case (every name positive → the bucket fully expands to
    # singletons):
    #   1. correctness — an off-by-one in the slice arithmetic would drop or double a name and
    #      silently miss it, so assert not one of the ten is lost.
    #   2. budget — a wider split must never send MORE probes than binary would, or a run under
    #      `--max-requests` would exhaust its cap sooner and find fewer (a false negative). The
    #      pruning tree has ~K·b/(b−1) nodes, so 4-ary sends FEWER here, never more.
    names = (1..10).map { |i| "grow#{i}" }
    build = ->(conc : Int32) do
      c = cfg
      c.bucket_size[M::Location::Query] = 16 # one initial bucket holds all 10
      c.concurrency = conc
      backend = HiddenParamBackend.new(F::Origin.new("http", "h", 80), grow: names)
      findings = mine(backend, names, c)
      {findings.map(&.name).sort, backend.sent}
    end
    binary_names, binary_sent = build.call(2)
    wide_names, wide_sent = build.call(4) # split ≠ binary
    wide_names.should eq(names.sort)      # every one still isolated…
    binary_names.should eq(names.sort)
    wide_sent.should be <= binary_sent # …and the wider split never costs more requests
  end

  it "splits a positive bucket wider as concurrency rises (shallower bisection tree)" do
    # The mine's critical path is the bisection DEPTH, so a positive bucket is split into
    # `min(concurrency, BISECT_MAX_WAYS)` sub-buckets, not always two — filling idle workers to
    # trade the run's spare throughput for a shorter path. A serial/paced run keeps the binary
    # tree it had. Observe it through the widest second-generation bucket: wider split → smaller.
    names = ["a", "b", "c", "d", "e", "f", "g", "h"]
    cands = names.to_set
    build = ->(conc : Int32) do
      c = cfg
      c.bucket_size[M::Location::Query] = 8 # all eight in one initial bucket
      c.concurrency = conc
      backend = RecordingBucketBackend.new(F::Origin.new("http", "h", 80), cands, "d")
      mine(backend, names, c)
      backend.widest_split
    end
    # concurrency 2 bisects [8]→[4,4]; concurrency 4 splits [8]→[2,2,2,2].
    binary = build.call(2)
    wide = build.call(4)
    binary.should eq(4)
    wide.should be < binary
  end

  it "finds nothing when no parameter influences the response" do
    backend = HiddenParamBackend.new(F::Origin.new("http", "h", 80))
    names = ["alpha", "beta", "gamma", "delta", "epsilon"]
    findings = mine(backend, names, cfg)
    findings.should be_empty
  end

  it "suppresses reflection false positives on an echo endpoint (reflects any input)" do
    # An echo API reflects EVERY param, so naive reflection detection would report all
    # candidates. The reflect-all control must recognise this and yield no findings.
    backend = HiddenParamBackend.new(F::Origin.new("http", "h", 80), echo: true)
    names = ["alpha", "beta", "gamma", "secret", "delta", "epsilon", "zeta", "eta"]
    findings = mine(backend, names, cfg)
    findings.should be_empty
  end

  it "warns via the baseline event when the endpoint echoes any input" do
    backend = HiddenParamBackend.new(F::Origin.new("http", "h", 80), echo: true)
    base = "GET /api HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
    engine = M::Engine.new(base, http2: false, names: ["a", "b"], backend: backend, config: cfg)
    warning = nil.as(String?)
    engine.run { |ev| warning = ev.warning if ev.is_a?(M::BaselineEvent) }
    warning.should_not be_nil
    warning.not_nil!.should contain("echoes")
  end

  it "emits a Done event and a baseline event" do
    backend = HiddenParamBackend.new(F::Origin.new("http", "h", 80))
    base = "GET /api HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
    engine = M::Engine.new(base, http2: false, names: ["a", "b"], backend: backend, config: cfg)
    saw_baseline = false
    saw_done = false
    engine.run do |ev|
      saw_baseline = true if ev.is_a?(M::BaselineEvent)
      saw_done = true if ev.is_a?(M::DoneEvent)
    end
    saw_baseline.should be_true
    saw_done.should be_true
  end

  it "mines every configured location in ONE pass, not one location after another" do
    # The scheduler runs all locations through a single work queue, so the mine is not
    # serialised per location and the tail of one bisection no longer idles the pool while
    # another location's untouched buckets wait behind a barrier. What must NOT change is
    # the verdict: the same name is still isolated at each location it applies to.
    backend = MultiLocationBackend.new(F::Origin.new("http", "h", 80), "secret")
    c = cfg
    c.locations = [M::Location::Query, M::Location::Headers]
    c.concurrency = 8
    names = ["alpha", "beta", "gamma", "secret", "delta", "epsilon", "zeta", "eta"]
    findings = mine(backend, names, c)
    findings.map(&.name).uniq.should eq(["secret"])
    findings.map(&.location).sort_by(&.value).should eq([M::Location::Query, M::Location::Headers])
    # Buckets from BOTH locations were in flight together — under the old per-location
    # loop the second location could not start until the first had finished entirely.
    backend.mixed_in_flight.should be_true
  end

  it "tests a header name once, whatever its case" do
    backend = MultiLocationBackend.new(F::Origin.new("http", "h", 80), "secret")
    c = cfg
    c.locations = [M::Location::Headers]
    engine = M::Engine.new("GET /api HTTP/1.1\r\nHost: h\r\n\r\n".to_slice, http2: false,
      names: ["Secret", "alpha", "secret", "SECRET"], backend: backend, config: c)
    engine.total_names.should eq(2)
    engine.skipped_names.should eq([{M::Location::Headers, 2}])
  end

  it "releases the send backend (the keep-alive pool's sockets) when the run ends" do
    backend = MultiLocationBackend.new(F::Origin.new("http", "h", 80), "secret")
    mine(backend, ["alpha", "secret"], cfg)
    backend.closed.should be_true
  end

  it "calibrates the baseline concurrently, and one at a time when the run is paced" do
    # Calibration is `stability_rounds + locations` round trips of dead air at the head of
    # every mine, and the probes do not depend on each other.
    c = cfg
    c.stability_rounds = 4
    c.concurrency = 4
    base = "GET /api HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
    backend = MultiLocationBackend.new(F::Origin.new("http", "h", 80), "secret")
    M::Baseline.new(backend, base, c).calibrate([M::Location::Query])
    backend.max_in_flight.should be > 1

    # …but a paced run asked for one request per interval, and the FIRST thing the target
    # sees from a mine must not be a burst of them.
    c.throttle_ms = 50
    paced = MultiLocationBackend.new(F::Origin.new("http", "h", 80), "secret")
    M::Baseline.new(paced, base, c).calibrate([M::Location::Query])
    paced.max_in_flight.should eq(1)
  end

  it "holds calibration to the run's rate" do
    # 2 stability rounds + 1 control, each after its own 30 ms slot. They used to leave in one
    # burst, so `--rate` did not hold for the first requests the target saw.
    c = cfg
    c.throttle_ms = 30
    backend = HiddenParamBackend.new(F::Origin.new("http", "h", 80))
    started = Time.instant
    mine(backend, ["alpha"], c)
    backend.sent.should eq(4) # the wave, then alpha's one bucket
    (Time.instant - started).should be >= 90.milliseconds
  end

  it "enforces max_requests as a hard cap that counts baseline calibration too" do
    backend = HiddenParamBackend.new(F::Origin.new("http", "h", 80), reflect: ["secret"])
    c = cfg
    c.max_requests = 2_i64 # < the 2 stability rounds + 1 control + mining a naive run would send
    names = (1..30).map { |i| "p#{i}" } + ["secret"]
    findings = mine(backend, names, c)
    # The 2 baseline stability rounds use up the whole cap; control-signal + all mining
    # sends are refused by the CappedBackend. Previously baseline bypassed the cap
    # entirely and mining overshot it by ~2x concurrency.
    backend.sent.should eq(2)
    findings.should be_empty
  end

  it "says the budget ended the run only when it did" do
    base = "GET /search?q=1 HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
    c = cfg
    c.max_requests = 100_i64
    # Every send refused: the baseline is unreachable, every name is untested — and the cap,
    # though set, was not what ended it.
    dead = M::Engine.new(base, http2: false, names: ["a", "b"],
      backend: BlockedBackend.new(F::Origin.new("http", "h", 80), "connection refused"), config: c)
    dead.run { }
    dead.budget_exhausted?.should be_false

    c2 = cfg
    c2.max_requests = 2_i64
    capped = M::Engine.new(base, http2: false, names: ["a", "b"],
      backend: HiddenParamBackend.new(F::Origin.new("http", "h", 80)), config: c2)
    capped.run { }
    capped.budget_exhausted?.should be_true
  end

  it "does not count a bucket the cap refused as tested" do
    # The refusal reaches a bucket only when the cap is spent between its dispatch and its send,
    # which is a race; this backend hands back the cap's own refusal instead, after the
    # 2 stability rounds, the control and the first bucket have been answered.
    names = (1..300).map { |i| "p#{i}" }
    c = cfg
    c.bucket_size[M::Location::Query] = 128
    backend = CapAfterBackend.new(F::Origin.new("http", "h", 80), 4)
    base = "GET /search?q=1 HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
    engine = M::Engine.new(base, http2: false, names: names, backend: backend, config: c)
    done = nil.as(M::Progress?)
    engine.run { |ev| done = ev.progress if ev.is_a?(M::DoneEvent) }
    # One bucket answered (128 names); the two refused ones are neither done nor an error.
    done.not_nil!.names_done.should eq(128)
    done.not_nil!.names_untested.should eq(0)
    done.not_nil!.errors.should eq(0)
  end

  it "floors word/line tolerance proportionally to page size (not a fixed 3/2)" do
    # A large, perfectly stable page: calibration jitter is 0, so each tolerance is
    # its FLOOR. The floor must scale with page size, or a big page's natural word/line
    # churn during mining trips a false Words/Lines finding that the length band absorbs.
    body = (["word"] * 600).join("\n") # 600 words across 600 lines
    backend = FixedBodyBackend.new(F::Origin.new("http", "h", 80), body)
    base = "GET /api HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
    report = M::Baseline.new(backend, base, cfg).calibrate([M::Location::Query])
    report.words_tol.should be > 3 # was fixed 3; now max(3, 600//100) = 6
    report.lines_tol.should be > 2 # was fixed 2; now max(2, ~600//100)
  end

  it "does not overshoot max_requests under concurrency" do
    backend = HiddenParamBackend.new(F::Origin.new("http", "h", 80), reflect: ["secret"])
    c = cfg
    c.concurrency = 8
    c.max_requests = 12_i64
    names = (1..60).map { |i| "p#{i}" } + ["secret"]
    mine(backend, names, c)
    backend.sent.should be <= 12 # was ~cap + 2*concurrency
  end

  it "does not count max-requests cap refusals as errors (fix #19)" do
    # Regression: process_bucket used to count EVERY raw.error as @errors, including
    # CappedBackend's post-cap refusal — buckets already dispatched into the buffered
    # worker channel before the cap check fired. Under concurrency, that inflated
    # "errors" with pure cap-refusals rather than real network failures.
    backend = HiddenParamBackend.new(F::Origin.new("http", "h", 80), reflect: ["secret"])
    c = cfg
    c.concurrency = 8
    c.max_requests = 5_i64 # far below what baseline + mining 80 names would need
    names = (1..80).map { |i| "p#{i}" } + ["secret"]
    base = "GET /api HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
    engine = M::Engine.new(base, http2: false, names: names, backend: backend, config: c)
    done_progress = nil.as(M::Progress?)
    engine.run { |ev| done_progress = ev.progress if ev.is_a?(M::DoneEvent) }
    done_progress.should_not be_nil
    done_progress.not_nil!.errors.should eq(0)
  end

  describe "a wholly-refused run" do
    # `@errors` used to count refusals and throw the STRING away, so a scope-blocked sweep
    # ended "0 found · N sent · N errors" with the reason nowhere and `gori run mine` exiting
    # 0 — CI read that as "no hidden parameters". The engine stays surface-free; it just
    # retains the two facts a consumer needs to tell a verdict from a failure.
    it "retains the first reason and reports that nothing got through" do
      backend = BlockedBackend.new(F::Origin.new("http", "h", 80), "blocked by sandbox (out of scope)")
      base = "GET /api?a=1 HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
      engine = M::Engine.new(base, http2: false, names: ["alpha", "beta"], backend: backend, config: cfg)
      engine.run { }
      engine.first_error.should eq("blocked by sandbox (out of scope)")
      engine.successful_sends.should eq(0)
    end

    it "counts its refused calibration as errors, and not as requests" do
      backend = BlockedBackend.new(F::Origin.new("http", "h", 80), Gori::Outbound::EXCLUDE_SWEEP_ERROR)
      c = cfg
      c.max_requests = 50_i64
      base = "GET /api?a=1 HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
      done = nil.as(M::Progress?)
      M::Engine.new(base, http2: false, names: ["alpha"], backend: backend, config: c).run do |ev|
        done = ev.progress if ev.is_a?(M::DoneEvent)
      end
      progress = done.not_nil!
      progress.sent.should eq(0)
      progress.errors.should eq(backend.sent)
      backend.sent.should be > 0
    end

    it "counts successes, so a run that got answers is not mistaken for a refused one" do
      backend = HiddenParamBackend.new(F::Origin.new("http", "h", 80), reflect: ["secret"])
      base = "GET /api?a=1 HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
      engine = M::Engine.new(base, http2: false, names: ["alpha", "secret"], backend: backend, config: cfg)
      engine.run { }
      engine.first_error.should be_nil
      engine.successful_sends.should be > 0
    end

    it "does not retry an exclude-rule refusal (Layer 2 is permanent)" do
      # permanent_refusal? used to list only CAP and SANDBOX — exclude burned retries and
      # the request cap for a refusal that cannot change between attempts.
      reason = Gori::Outbound::EXCLUDE_SWEEP_ERROR
      backend = BlockedBackend.new(F::Origin.new("http", "h", 80), reason)
      c = cfg
      c.retries = 5
      c.retry_pause = 0.milliseconds
      c.concurrency = 1
      c.stability_rounds = 1
      c.confirm_rounds = 1
      base = "GET /api?a=1 HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
      engine = M::Engine.new(base, http2: false, names: ["alpha"], backend: backend, config: c)
      engine.run { }
      # One send per planned attempt — never (1 + retries) per attempt.
      backend.sent.should be <= 4 # baseline + a few buckets, all single-shot
      # If exclude were retried, retries=5 would multiply every send by 6.
      backend.sent.should be < 12
      engine.first_error.should eq(reason)
    end
  end

  # Names the wordlist supplied that a location cannot carry. Dropping them is CORRECT — a
  # header/cookie name must be an RFC 7230 token, and `Content-Length`/`Host` would break
  # framing — but `total_names` sums the FILTERED sizes, so the drop surfaced nowhere: the
  # operator's only signal was that one wordlist produced "444 names" against the query and
  # "435 names" against headers, and only if they ran both and compared. `probe` publishes a
  # `skipped` count for exactly this reason.
  # A `Report` whose every field is a placeholder is not a baseline. `status` is nil and each
  # tolerance is 0, and `decide` reads them literally — so a run that mined on one called EVERY
  # candidate a Status finding (nil != 200) and bisected every bucket down to its names.
  # Measured before the guard: 20 names on a target where NOTHING is hidden came back as 20
  # findings over 64 requests, with `errors: 0` and exit 0 behind them.
  describe "a baseline that never answered" do
    it "refuses the run instead of mining against placeholders" do
      c = cfg
      c.stability_rounds = 4
      backend = DeadThenAliveBackend.new(F::Origin.new("http", "h", 80), fail_first: 5)
      base = "GET /api HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
      names = (1..20).map { |i| "p#{i}" }
      engine = M::Engine.new(base, http2: false, names: names, backend: backend, config: c)
      findings = [] of M::Finding
      errors = [] of String
      done = nil.as(M::DoneEvent?)
      baseline = nil.as(M::BaselineEvent?)
      engine.run do |ev|
        case ev
        when M::FindingEvent  then findings << ev.finding
        when M::ErrorEvent    then errors << ev.message
        when M::BaselineEvent then baseline = ev
        when M::DoneEvent     then done = ev
        end
      end
      findings.should be_empty
      # …and it stopped there rather than spending the wordlist on it. Five sends, not four:
      # calibration is ONE wave — `stability_rounds` copies of the base request plus one
      # control bucket per location — so the location's control goes out alongside the
      # stability rounds rather than in a second round trip after them.
      backend.sent.should eq(5)
      errors.size.should eq(1)
      errors[0].should eq("baseline unreachable — connection refused")
      # The baseline event still goes out first (a surface renders it), and the run still ends
      # with exactly one Done, so no consumer is left waiting on a job that will never finish.
      baseline.try(&.stable).should be_false
      done.should_not be_nil
      done.not_nil!.stopped.should be_false
      # …and the Done's summary counts those five failures: it used to read `5 sent · 0 errors`
      # on every surface (#1385).
      done.not_nil!.progress.errors.should eq(5)
      # The reason a consumer re-reports is the RAW send failure, not the wrapped sentence.
      engine.first_error.should eq("connection refused")
    end
  end

  # A name the request already carries is a VISIBLE parameter, so testing it can only produce a
  # false finding — and at Json it also CORRUPTS the request: `inject_json_text` assigns into
  # the node, replacing the operator's own value. Measured on `{"user":"alice"}` with `user` in
  # the wordlist: gori sent `{"user":"gq28707e5e"}`, the page changed because a required
  # parameter had been overwritten, and `user` came back CONFIRMED as a hidden parameter.
  describe "names the request already carries" do
    it "never overwrites an existing json key, and never reports it as hidden" do
      c = cfg
      c.locations = [M::Location::Json]
      backend = EchoRequestBackend.new(F::Origin.new("http", "h", 80))
      body = %({"user":"alice","q":"hi"})
      base = "POST /api HTTP/1.1\r\nHost: h\r\nContent-Type: application/json\r\n" \
             "Content-Length: #{body.bytesize}\r\n\r\n#{body}".to_slice
      engine = M::Engine.new(base, http2: false, names: ["user", "zzhidden"], backend: backend, config: c)
      engine.run { }
      engine.total_names.should eq(1_i64)
      engine.present_names.should eq([{M::Location::Json, 1}])
      # Every probe of the run kept the operator's own value. The one GET is the read-back.
      reads, probes = backend.wire.partition(&.starts_with?("GET "))
      reads.size.should eq(1)
      probes.each(&.should(contain(%("user":"alice"))))
    end

    it "matches a header name case-insensitively, and a query/cookie name exactly" do
      c = cfg
      c.locations = [M::Location::Headers, M::Location::Cookies, M::Location::Query]
      base = "GET /api?q=hi&Page=2 HTTP/1.1\r\nHost: h\r\nX-Api-Key: k\r\n" \
             "Cookie: sid=1; theme=dark\r\n\r\n".to_slice
      names = ["x-api-key", "sid", "q", "Page", "page", "zzhidden"]
      engine = M::Engine.new(base, http2: false, names: names,
        backend: HiddenParamBackend.new(F::Origin.new("http", "h", 80)), config: c)
      # headers: x-api-key (the request spells it X-Api-Key) · cookies: sid · query: q and Page
      # — but NOT `page`, whose spelling the query does not carry.
      engine.present_names.should eq([{M::Location::Headers, 1}, {M::Location::Cookies, 1}, {M::Location::Query, 2}])
      # At headers `Page` and `page` are one name, so one of them is not tested there.
      engine.total_names.should eq((6 - 1 - 1) + (6 - 1) + (6 - 2))
    end
  end

  describe "#skipped_names" do
    wl_names = ["normalname", "my param", "x=y", "arr[]", "Content-Length", "semi;colon"]

    it "reports how many names each location cannot carry, and the pre-filter denominator" do
      c = cfg
      c.locations = [M::Location::Headers]
      base = "GET /api?a=1 HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
      engine = M::Engine.new(base, http2: false, names: wl_names,
        backend: HiddenParamBackend.new(F::Origin.new("http", "h", 80), reflect: [] of String),
        config: c)
      engine.candidate_names.should eq(6)
      engine.skipped_names.should eq([{M::Location::Headers, 5}])
      engine.total_names.should eq(1_i64) # and the headline count agrees with the difference
    end

    # The complement: the query location accepts every one of those names (Inject
    # percent-encodes what needs it), so there is nothing to report and nothing is printed.
    it "reports nothing for a location that can carry every name" do
      c = cfg
      c.locations = [M::Location::Query]
      base = "GET /api?a=1 HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
      engine = M::Engine.new(base, http2: false, names: wl_names,
        backend: HiddenParamBackend.new(F::Origin.new("http", "h", 80), reflect: [] of String),
        config: c)
      engine.skipped_names.should be_empty
      engine.total_names.should eq(6_i64)
    end
  end
  # A raise out of `process_bucket` used to WEDGE the whole mine, not merely lose the bucket.
  # The worker decremented `@inflight` and poked `@idle` only on the normal path, so an
  # exception skipped BOTH: the dispatcher then sat in `wait_for_worker` on an `@inflight`
  # that could never reach 0, never reached `jobs.close`, and every other worker parked
  # forever on `jobs.receive?`. Nothing times a mine out, so this surfaced as `gori run mine`
  # hanging with no output, MCP `mine_stop` answering "stopping" forever, and a TUI tab that
  # could not be closed.
  #
  # `Discover::Engine#worker_loop` already spells out the invariant this restores ("every
  # received task MUST yield exactly one Outcome, or the orchestrator hangs"). The miner was
  # the sibling that lacked it.
  describe "a worker that raises" do
    it "finishes the mine instead of wedging it, and reports the failure" do
      c = cfg
      names = %w(alpha beta gamma delta epsilon zeta)
      engine = M::Engine.new("GET /api HTTP/1.1\r\nHost: h\r\n\r\n".to_slice, http2: false,
        names: names,
        backend: RaisingBackend.new(F::Origin.new("http", "h", 80), names),
        config: c)

      # Driven from its own fiber: the bug under test is a HANG, and a spec that hangs takes
      # the whole suite down and reports nothing. Time it out into an ordinary failure.
      done = Channel(Nil).new(1)
      spawn do
        engine.run { |_ev| }
        done.send(nil)
      end

      finished = false
      select
      when done.receive
        finished = true
      when timeout(10.seconds)
      end

      finished.should be_true # false ⇒ the dispatcher is parked in wait_for_worker again
      engine.first_error.should eq("injected worker failure")
    end
  end
  # `process_bucket` reads the stop flag ONCE, on entry. Everything below that check kept
  # sending: the reflected fan-out calls `confirm` per name, and `confirm` fires up to
  # `confirm_rounds × (1 + retries)` requests each — so a stop landing while workers were inside
  # a wide bucket still let hundreds of requests out per worker. For a tool whose contract is
  # that the operator decides what leaves the machine (P4), that is a correctness bug.
  # `Discover::Engine#process_calibrate` re-checks inside its own fan-out for the same reason.
  #
  # Measured against an UNSTOPPED run of the identical setup rather than a hardcoded count, so
  # the example says "stopping cuts the run short" and cannot be satisfied by tuning.
  describe "stop during a bucket's fan-out" do
    it "stops sending instead of confirming the rest of the bucket" do
      names = %w(alpha beta gamma delta epsilon zeta)
      run = ->(stop_at : Int32?) do
        c = cfg
        c.bucket_size[M::Location::Query] = 8 # one bucket, every name in it
        c.confirm_rounds = 3                  # make each confirm visibly expensive
        backend = StopAtBackend.new(F::Origin.new("http", "h", 80), names, stop_at)
        engine = M::Engine.new("GET /api HTTP/1.1\r\nHost: h\r\n\r\n".to_slice, http2: false,
          names: names, backend: backend, config: c)
        backend.engine = engine
        engine.run { |_ev| }
        backend.sent
      end

      full = run.call(nil)
      full.should be > 10 # the fan-out really is wide, or the comparison below proves nothing

      # Cut it just after the bucket send that produced the reflections.
      stopped = run.call(4)
      stopped.should be < full
    end

    it "does not open with calibration when the stop landed before the run fiber started" do
      # `start` spawns; the caller (the TUI publishes the engine before the fiber ticks) can
      # stop it in between. Calibration is real requests at the target, so the mine must not
      # open with the stability wave nobody is waiting for any more.
      backend = StopAtBackend.new(F::Origin.new("http", "h", 80), %w(alpha))
      engine = M::Engine.new("GET /api HTTP/1.1\r\nHost: h\r\n\r\n".to_slice, http2: false,
        names: %w(alpha beta), backend: backend, config: cfg)
      stopped = nil.as(Bool?)
      engine.stop
      engine.run { |ev| stopped = ev.stopped if ev.is_a?(M::DoneEvent) }
      backend.sent.should eq(0)
      stopped.should be_true
    end
  end

  # `Inject.inject_query` bails UNMODIFIED on a request line that is not METHOD SP TARGET SP
  # VERSION — rebuilding it from the split would collapse `GET  /a HTTP/1.1` into a single
  # space, rewriting bytes the operator handed gori (P7), so the bail is right. What was wrong
  # was downstream: the engine sent whatever came back — here, the BASELINE request — saw no
  # residual signal, and took the `kind.none?` branch that calls the whole bucket clean. 100%
  # progress, found 0, errors 0, exit 0: a false negative dressed as a clean bill of health.
  describe "a location that can inject nothing" do
    it "reports the bucket inconclusive instead of calling its names clean" do
      names = %w(alpha beta gamma delta)
      backend = HiddenParamBackend.new(F::Origin.new("http", "h", 80), reflect: ["alpha"])
      # A raw space in the target: `Codec::Http1` flags the line malformed? and keeps the
      # octets, so a captured flow — or a hand-written `--request` file — carries it verbatim.
      base = "GET /search?q=hello world HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
      engine = M::Engine.new(base, http2: false, names: names, backend: backend, config: cfg)
      progress = nil.as(M::Progress?)
      findings = [] of M::Finding
      engine.run do |ev|
        findings << ev.finding if ev.is_a?(M::FindingEvent)
        progress = ev.progress if ev.is_a?(M::DoneEvent)
      end

      findings.should be_empty
      progress.not_nil!.errors.should be > 0
      engine.first_error.to_s.should contain("nothing could be injected")
      # The 2 stability rounds + 1 control probe of calibration, and not one bucket send:
      # re-sending the baseline as if it were a probe is exactly what produced the false
      # clean verdict.
      backend.sent.should eq(3)
    end
  end

  # The single largest false-negative class the miner had: an application that reacts to
  # unknown parameters AT ALL — a "N filters applied" counter, a page that lists what it
  # received — moves on every probe, so the calibration marked the location `reflection_only`
  # and every metric finding there was suppressed for the rest of the run. Measured against a
  # 441-name wordlist and 5 hidden parameters: 0 of 5 found, 9 requests, exit 0.
  describe "a page that reacts to unknown parameters" do
    it "mines it against a same-width control instead of writing the location off" do
      names = %w(alpha beta gamma delta epsilon zeta eta theta)
      backend = ParamCountBackend.new(F::Origin.new("http", "h", 80), "gamma")
      base = "GET /search?q=1 HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
      engine = M::Engine.new(base, http2: false, names: names, backend: backend, config: cfg)
      findings = [] of M::Finding
      engine.run { |ev| findings << ev.finding if ev.is_a?(M::FindingEvent) }

      findings.map(&.name).should eq(["gamma"])
      # …and only that one: every other name is padded into requests of the same width, so the
      # page's own reaction is on both sides of the diff and cancels.
      findings.size.should eq(1)
    end

    it "mines at a width the target ACCEPTS rather than bisecting its own refusal" do
      # A max_input_vars ceiling: past 4 parameters the request is rejected outright. The
      # configured bucket is 4 names (plus the request's own `q`), so the control is refused
      # and the width has to come down before a single candidate is worth sending.
      names = %w(alpha beta gamma delta epsilon zeta eta theta)
      backend = ParamCountBackend.new(F::Origin.new("http", "h", 80), "gamma", refuse_over: 3)
      base = "GET /search?q=1 HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
      c = cfg
      c.bucket_size[M::Location::Query] = 8
      engine = M::Engine.new(base, http2: false, names: names, backend: backend, config: c)
      findings = [] of M::Finding
      engine.run { |ev| findings << ev.finding if ev.is_a?(M::FindingEvent) }

      findings.map(&.name).should eq(["gamma"])
    end
  end

  # `confirm` used to demand that the isolated re-test reproduce the SAME metric the bucket
  # was nominated on. A name's effect inside a bucket of 128 is not always the effect it has
  # alone, so a parameter the miner had already isolated was thrown away with nothing anywhere
  # saying it had been seen.
  describe "a signal that changes kind when the name is isolated" do
    it "confirms it, and reports what the name did ALONE" do
      names = %w(alpha beta gamma delta)
      backend = KindFlipBackend.new(F::Origin.new("http", "h", 80), "gamma")
      base = "GET /search?q=1 HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
      engine = M::Engine.new(base, http2: false, names: names, backend: backend, config: cfg)
      findings = [] of M::Finding
      engine.run { |ev| findings << ev.finding if ev.is_a?(M::FindingEvent) }

      findings.map(&.name).should eq(["gamma"])
      findings[0].evidence.should eq(M::Evidence::Status)
      findings[0].status.should eq(500)
    end
  end

  # `matches_evidence?` no longer demands that the isolated re-test reproduce the same METRIC,
  # which means a single odd response during confirmation now "reproduces" anything. The
  # majority is what has to hold the line: with the default `confirm_rounds: 2` that is two
  # agreeing rounds, not one.
  describe "a transient response during confirmation" do
    it "does not confirm a name on its own" do
      names = %w(alpha beta gamma delta)
      # Every send after the calibration wave grows the body, so bucket probes nominate names
      # on Length; one send then comes back 503. Neither is a parameter doing anything.
      backend = OneTransientBackend.new(F::Origin.new("http", "h", 80), nth: 8, grow_after: 3)
      base = "GET /search?q=1 HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
      c = cfg
      c.confirm_rounds = 2
      engine = M::Engine.new(base, http2: false, names: names, backend: backend, config: c)
      findings = [] of M::Finding
      engine.run { |ev| findings << ev.finding if ev.is_a?(M::FindingEvent) }
      # The 503 round cannot carry a finding by itself, and no round after it disagrees with
      # the baseline, so nothing is Confirmed off it.
      findings.any? { |f| f.status == 503 }.should be_false
    end
  end

  # A finding's reported delta is measured from whatever it was COMPARED against. At a
  # width-matched location the confirm round carries `width - 1` padding names, so measuring
  # from the untouched baseline reports the padding's bulk as the parameter's effect.
  describe "the length delta a finding reports" do
    it "is measured from the reference, not from the untouched baseline" do
      # A wide bucket on purpose: the padding is what makes the two anchors disagree, and at
      # the 4-name bucket the rest of this file uses there is barely any.
      names = (1..64).map { |i| "p#{i}" } + ["gamma"]
      backend = ParamCountBackend.new(F::Origin.new("http", "h", 80), "gamma")
      base = "GET /search?q=1 HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
      c = cfg
      c.bucket_size[M::Location::Query] = 64
      engine = M::Engine.new(base, http2: false, names: names, backend: backend, config: c)
      findings = [] of M::Finding
      engine.run { |ev| findings << ev.finding if ev.is_a?(M::FindingEvent) }

      findings.size.should eq(1)
      # The hit marker is ~70 bytes; the padding at this width is several times that. Against
      # the baseline this number came out far larger than anything the parameter did.
      findings[0].delta.abs.should be < 200
    end
  end
end
