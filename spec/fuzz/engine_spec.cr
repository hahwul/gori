require "../spec_helper"

private alias F = Gori::Fuzz

# Answers 200 after `delay`, so the drain has nothing queued while a send is in flight.
private class SlowBackend < F::Backend
  def initialize(@origin : F::Origin, @delay : Time::Span)
  end

  def origin : F::Origin
    @origin
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    sleep @delay
    head = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n".to_slice
    Gori::Repeater::Result.new(head, Bytes.new(0), Gori::Proxy::Codec::Http1.parse_response_head(head), 1_i64)
  end
end

# The CLI flushed a buffered row only when the next event arrived; `idle` runs when the drain
# is about to block, and again after the wait it answers.
describe "Fuzz::Engine#run idle" do
  it "runs idle while no event is queued, again after its wait, and still drains every event" do
    cfg = F::Config.new(concurrency: 1)
    gen = F::Generator.new(F::Template.parse("GET /?q=§a§ HTTP/1.1\r\nHost: h\r\n\r\n"),
      [F::PayloadSet.new(F::InlineList.new(["1", "2"]))], cfg)
    engine = F::Engine.new(gen, F::Matcher.new, SlowBackend.new(F::Origin.new("http", "h", 80), 60.milliseconds), cfg)
    idles = 0
    results = 0
    engine.run(-> { idles += 1; 5.milliseconds.as(Time::Span?) }) do |ev|
      results += 1 if ev.is_a?(F::ResultEvent)
    end
    results.should eq(2)
    idles.should be > 4 # several 5 ms waits inside each 60 ms send
  end

  it "stamps each row with the time its own request went out" do
    cfg = F::Config.new(concurrency: 1)
    gen = F::Generator.new(F::Template.parse("GET /?q=§a§ HTTP/1.1\r\nHost: h\r\n\r\n"),
      [F::PayloadSet.new(F::InlineList.new(["1", "2"]))], cfg)
    engine = F::Engine.new(gen, F::Matcher.new, SlowBackend.new(F::Origin.new("http", "h", 80), 60.milliseconds), cfg)
    before = Time.utc.to_unix_ms * 1000
    sent = [] of Int64
    engine.run { |ev| ev.as?(F::ResultEvent).try { |e| sent << e.result.sent_at_us.not_nil! } }
    sent.size.should eq(2)
    sent[0].should be >= before
    (sent[1] - sent[0]).should be >= 50_000
    sent[1].should be <= Time.utc.to_unix_ms * 1000
  end
end

# Progress used to share the event queue and was dropped while that was full, so a consumer
# slower than the sweep saw the first snapshot until the end.
describe "Fuzz::Engine#run progress" do
  it "keeps reporting the current counters to a consumer slower than the sweep" do
    cfg = F::Config.new(concurrency: 4)
    gen = F::Generator.new(F::Template.parse("GET /?q=§a§ HTTP/1.1\r\nHost: h\r\n\r\n"),
      [F::PayloadSet.new(F::InlineList.new((1..1200).map(&.to_s)))], cfg)
    engine = F::Engine.new(gen, F::Matcher.new, SlowBackend.new(F::Origin.new("http", "h", 80), Time::Span.zero), cfg)
    results = 0
    seen = [] of {Int32, Int64}
    last = nil.as(F::Event?)
    engine.run do |ev|
      last = ev
      case ev
      when F::ResultEvent
        results += 1
        sleep 2.milliseconds if results % 5 == 0
      when F::ProgressEvent
        seen << {results, ev.progress.sent}
      end
    end
    results.should eq(1200)
    seen.count { |rows, _| 600 < rows < 1100 }.should be >= 2
    seen.each { |rows, sent| sent.should be >= rows }
    seen.map(&.[1]).should eq(seen.map(&.[1]).sort!)
    last.should be_a(F::DoneEvent)
  end
end

# One 8 MB body, answered at once.
private class LargeBodyBackend < F::Backend
  getter calls = 0
  HEAD = "HTTP/1.1 200 OK\r\nContent-Length: 8388608\r\n\r\n".to_slice
  BODY = Bytes.new(8 * 1024 * 1024, 0x61_u8)

  def origin : F::Origin
    F::Origin.new("http", "h", 80)
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    @calls += 1
    Gori::Repeater::Result.new(HEAD, BODY, Gori::Proxy::Codec::Http1.parse_response_head(HEAD), 1_i64).with_wire(bytes)
  end
end

describe "Fuzz::Engine#run with large bodies" do
  # The queue counted rows, so a slow consumer let 256 responses of any size pile up.
  it "stops sending once the queued rows hold EVENT_BYTES" do
    cfg = F::Config.new(concurrency: 2)
    gen = F::Generator.new(F::Template.parse("GET /?q=§a§ HTTP/1.1\r\nHost: h\r\n\r\n"),
      [F::PayloadSet.new(F::InlineList.new((1..24).map(&.to_s)))], cfg)
    backend = LargeBodyBackend.new
    engine = F::Engine.new(gen, F::Matcher.new, backend, cfg)
    most = 0
    rows = 0
    wires = [] of Bytes?
    engine.run do |ev|
      next unless ev.is_a?(F::ResultEvent)
      5.times { Fiber.yield } # let the workers go as far as they can
      rows += 1
      wires << ev.result.wire
      most = {most, backend.calls - rows}.max
    end
    rows.should eq(24)
    most.should be <= F::Engine::EVENT_BYTES // LargeBodyBackend::BODY.size + cfg.concurrency
    wires.compact.should be_empty # the template went out unchanged, so there is no second copy
  end
end

# Answers by call number: a transport error string, a status line, or a status line whose
# body then failed (a head arrived, so the origin is there).
private alias Answer = String | Int32 | {Int32, String}

private class ScriptedBackend < F::Backend
  getter calls = 0

  def initialize(@answer : Int32 -> Answer)
  end

  def origin : F::Origin
    F::Origin.new("http", "h", 80)
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    n = @calls
    @calls += 1
    case a = @answer.call(n)
    in String then Gori::Repeater::Result.new(Bytes.new(0), nil, nil, 0_i64, a)
    in Int32
      head = "HTTP/1.1 #{a} X\r\nContent-Length: 0\r\n\r\n".to_slice
      Gori::Repeater::Result.new(head, Bytes.new(0), Gori::Proxy::Codec::Http1.parse_response_head(head), 1_i64)
    in Tuple(Int32, String)
      head = "HTTP/1.1 #{a[0]} X\r\nContent-Length: 9\r\n\r\n".to_slice
      Gori::Repeater::Result.new(head, Bytes.new(0), Gori::Proxy::Codec::Http1.parse_response_head(head), 1_i64, a[1])
    end
  end
end

private def unanswered_run(concurrency : Int32, answer : Int32 -> Answer) : {Int32, String?}
  cfg = F::Config.new(concurrency: concurrency, retries: 0)
  words = (1..100).map(&.to_s)
  gen = F::Generator.new(F::Template.parse("GET /?q=§a§ HTTP/1.1\r\nHost: h\r\n\r\n"),
    [F::PayloadSet.new(F::InlineList.new(words))], cfg)
  results = 0
  error = nil.as(String?)
  F::Engine.new(gen, F::Matcher.new, ScriptedBackend.new(answer), cfg).run do |ev|
    results += 1 if ev.is_a?(F::ResultEvent)
    error = ev.message if ev.is_a?(F::ErrorEvent)
  end
  {results, error}
end

# Fails every payload and answers the template's own request: a WAF that drops what it
# dislikes without a reply, or a payload that sleeps past the timeout.
private class PayloadDroppingBackend < F::Backend
  getter probes = 0

  def origin : F::Origin
    F::Origin.new("http", "h", 80)
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    target = String.new(bytes).split(' ')[1]
    @probes += 1 if target == "/?q=a"
    if target == "/?q=a" || target == "/?q=1"
      head = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n".to_slice
      return Gori::Repeater::Result.new(head, Bytes.new(0), Gori::Proxy::Codec::Http1.parse_response_head(head), 1_i64)
    end
    Gori::Repeater::Result.new(Bytes.new(0), nil, nil, 1_i64, "read timed out", timed_out: true)
  end
end

describe "Fuzz::Engine — failing payloads against a live target" do
  it "asks the template's own request before stopping mid-run, and goes on when it answers" do
    cfg = F::Config.new(concurrency: 1, retries: 0)
    gen = F::Generator.new(F::Template.parse("GET /?q=§a§ HTTP/1.1\r\nHost: h\r\n\r\n"),
      [F::PayloadSet.new(F::InlineList.new((1..100).map(&.to_s)))], cfg)
    backend = PayloadDroppingBackend.new
    results = 0
    error = nil.as(String?)
    F::Engine.new(gen, F::Matcher.new, backend, cfg).run do |ev|
      results += 1 if ev.is_a?(F::ResultEvent)
      error = ev.message if ev.is_a?(F::ErrorEvent)
    end
    {results, error, backend.probes}.should eq({100, nil, 3})
  end
end

describe "Fuzz::Engine — a target that never answers, in a race" do
  it "never stops a race group, which is sent whole" do
    cfg = F::Config.new(race_count: 12, concurrency: 1, retries: 0)
    gen = F::Generator.new(F::Template.parse("GET / HTTP/1.1\r\nHost: h\r\n\r\n"), [] of F::PayloadSet, cfg)
    backend = ScriptedBackend.new(->(_n : Int32) { "connect failed: 127.0.0.1:9 — host unreachable (refused/timeout)".as(Answer) })
    results = 0
    error = nil.as(String?)
    F::Engine.new(gen, F::Matcher.new, backend, cfg).run do |ev|
      results += 1 if ev.is_a?(F::ResultEvent)
      error = ev.message if ev.is_a?(F::ErrorEvent)
    end
    {results, error}.should eq({12, nil})
  end
end

describe "Fuzz::Engine — a target that never answers" do
  refused = "connect failed: 127.0.0.1:9 — host unreachable (refused/timeout)"

  it "stops after max(concurrency, 10) transport failures and says why" do
    results, error = unanswered_run(1, ->(_n : Int32) { refused.as(Answer) })
    results.should eq(10)
    error.not_nil!.should start_with("target not answering: the first 10 sends all failed")
    results, error = unanswered_run(20, ->(_n : Int32) { refused.as(Answer) })
    results.should be < 100
    error.not_nil!.should contain("the first 20 sends")
  end

  # A target that died at request 300 of 5,000 reported the other 4,700 as rows.
  it "stops mid-run after three waves of transport failures in a row" do
    results, error = unanswered_run(1, ->(n : Int32) { (n < 5 ? 200 : refused).as(Answer) })
    results.should eq(35) # 5 answers, then 3 × max(concurrency, 10)
    error.not_nil!.should start_with("target stopped answering: the last 30 sends all failed")
  end

  it "starts the count again at every answer, and never stops on an HTTP status" do
    results, error = unanswered_run(1, ->(n : Int32) { (n % 25 == 0 ? 200 : refused).as(Answer) })
    {results, error}.should eq({100, nil})
    results, error = unanswered_run(1, ->(_n : Int32) { 500.as(Answer) })
    {results, error}.should eq({100, nil})
    results, error = unanswered_run(1, ->(_n : Int32) { {200, "body read timed out"}.as(Answer) })
    {results, error}.should eq({100, nil})
  end
end

# Answers by request target, yielding first so concurrent workers interleave as on a socket.
private class RouteBackend < F::Backend
  getter sent = 0

  def origin : F::Origin
    F::Origin.new("http", "h", 80)
  end

  def initialize(&@route : String -> {Int32, String?})
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    @sent += 1
    sleep 1.millisecond
    status, location = @route.call(String.new(bytes).split(' ')[1])
    head = "HTTP/1.1 #{status} X\r\n#{location ? "Location: #{location}\r\n" : ""}Content-Length: 2\r\n\r\n".to_slice
    Gori::Repeater::Result.new(head, "ok".to_slice, Gori::Proxy::Codec::Http1.parse_response_head(head), 1_i64)
  end
end

# Counts the values the generator pulled: each one is a rendered job (and an `exec:` chain run).
private class CountingList < F::PayloadSource
  class Iter < F::SetIterator
    def initialize(@list : CountingList)
    end

    def next_value : String?
      @list.pulled += 1
      @list.pulled <= 20 ? @list.pulled.to_s : nil
    end
  end

  property pulled = 0

  def open_iterator : F::SetIterator
    Iter.new(self)
  end

  def size : Int64?
    20_i64
  end
end

private def drain_run(engine : F::Engine) : {Array(F::Result), F::Progress}
  rows = [] of F::Result
  progress = nil.as(F::Progress?)
  engine.run do |ev|
    case ev
    when F::ResultEvent then rows << ev.result
    when F::DoneEvent   then progress = ev.progress
    end
  end
  {rows, progress.not_nil!}
end

# A payload the cap refused before the socket was never sent: it is not a row, not `sent`
# and not an error, so `sent` and the untried count agree with the wire.
describe "Fuzz::Engine max_requests accounting" do
  it "does not queue past the budget calibration already spent" do
    cfg = F::Config.new(concurrency: 8, max_requests: 10_i64, auto_calibrate: true)
    list = CountingList.new
    gen = F::Generator.new(F::Template.parse("GET /?q=§a§ HTTP/1.1\r\nHost: h\r\n\r\n"),
      [F::PayloadSet.new(list)], cfg)
    backend = RouteBackend.new { {200, nil} }
    engine = F::Engine.new(gen, F::Matcher.new(auto_calibrate: true), backend, cfg)
    engine.calibrate_baseline
    rows, progress = drain_run(engine)
    backend.sent.should eq(10)
    rows.compact_map(&.error).should eq([] of String)
    rows.size.should eq(4)
    progress.sent.should eq(4)
    progress.errors.should eq(0)
    progress.requests.should eq(10)
    list.pulled.should be <= 5 # the 4 the budget allows, plus the one that found it spent
  end

  it "makes no row for a payload whose first send the cap refused (redirect hops spent it)" do
    cfg = F::Config.new(concurrency: 8, max_requests: 12_i64, follow_redirects: true, max_redirects: 2)
    gen = F::Generator.new(F::Template.parse("GET /?q=§a§ HTTP/1.1\r\nHost: h\r\n\r\n"),
      [F::PayloadSet.new(F::InlineList.new((1..20).map(&.to_s)))], cfg)
    backend = RouteBackend.new { |target| target.starts_with?("/?") ? {302, "/next"} : {200, nil} }
    rows, progress = drain_run(F::Engine.new(gen, F::Matcher.new, backend, cfg))
    rows.count(&.error.== F::CappedBackend::CAP_ERROR).should eq(0)
    progress.sent.should eq(rows.size)
    progress.requests.should eq(12)
    F.terminal_status(progress, false, 12_i64).should eq("budget_exhausted")
  end
end

# A backend whose answer is built by the example: a timed-out send, a rate-limited one.
private class RawBackend < F::Backend
  getter calls = 0

  def initialize(&@answer : Int32 -> Gori::Repeater::Result)
  end

  def origin : F::Origin
    F::Origin.new("http", "h", 80)
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    n = @calls
    @calls += 1
    @answer.call(n)
  end
end

private def raw_status(status : Int32, extra : String = "") : Gori::Repeater::Result
  head = "HTTP/1.1 #{status} X\r\n#{extra}Content-Length: 0\r\n\r\n".to_slice
  Gori::Repeater::Result.new(head, Bytes.new(0), Gori::Proxy::Codec::Http1.parse_response_head(head), 1_i64)
end

private def raw_run(cfg : F::Config, matcher : F::Matcher, words : Int32, &answer : Int32 -> Gori::Repeater::Result) : {Int32, String?, F::Progress?}
  gen = F::Generator.new(F::Template.parse("GET /?q=§a§ HTTP/1.1\r\nHost: h\r\n\r\n"),
    [F::PayloadSet.new(F::InlineList.new((1..words).map(&.to_s)))], cfg)
  results = 0
  error = nil.as(String?)
  done = nil.as(F::Progress?)
  F::Engine.new(gen, matcher, RawBackend.new(&answer), cfg).run do |ev|
    results += 1 if ev.is_a?(F::ResultEvent)
    error = ev.message if ev.is_a?(F::ErrorEvent)
    done = ev.progress if ev.is_a?(F::DoneEvent)
  end
  {results, error, done}
end

# Under `--mt` a timeout is the finding. A sleep-payload sweep whose first sends all slept past
# the timeout ended "target not answering", an error verdict over rows the run had matched.
describe "Fuzz::Engine — a time-based hit is an answer" do
  timeout = ->(_n : Int32) { Gori::Repeater::Result.new(Bytes.new(0), nil, nil, 3_000_000_i64, "read timed out", timed_out: true) }

  it "does not end a run whose timeouts its own matcher calls hits" do
    matcher = F::Matcher.new
    matcher.match_time = ">=1000"
    results, error, done = raw_run(F::Config.new(concurrency: 1, retries: 0), matcher, 30, &timeout)
    {results, error}.should eq({30, nil})
    done.not_nil!.matched.should eq(30)
  end

  it "still ends one whose timeouts match nothing" do
    results, error, _ = raw_run(F::Config.new(concurrency: 1, retries: 0), F::Matcher.new, 30, &timeout)
    results.should eq(10)
    error.not_nil!.should start_with("target not answering")
  end
end

# `errors` counts every superseded retry attempt, so it is not the number to hold against
# `sent`: a run whose first attempts all failed and whose retries all answered was "all failed".
describe "Fuzz::Progress#failed" do
  it "counts rows, not attempts" do
    cfg = F::Config.new(concurrency: 1, retries: 1, retry_pause: 0.seconds)
    _, _, done = raw_run(cfg, F::Matcher.new, 4) do |n|
      n.even? ? Gori::Repeater::Result.new(Bytes.new(0), nil, nil, 0_i64, "connection reset by peer") : raw_status(404)
    end
    p = done.not_nil!
    {p.sent, p.errors, p.failed}.should eq({4_i64, 4_i64, 0_i64})
    F.all_failed?(p.sent, p.failed).should be_false
    F.all_failed?(p.sent, p.errors).should be_true # the unit mix this field replaces
  end
end

# A 429 is a real response, so it was neither an error nor a note: a sweep the origin stopped
# listening to ended `N sent · 0 errors`.
describe "Fuzz::Progress#limited" do
  it "counts a 429 and a 503 that names Retry-After, and leaves the rows as answers" do
    cfg = F::Config.new(concurrency: 1, retries: 0)
    cfg.limit_backoff = false
    _, _, done = raw_run(cfg, F::Matcher.new, 5) do |n|
      case n
      when 0 then raw_status(200)
      when 1 then raw_status(429)
      when 2 then raw_status(503, "Retry-After: 5\r\n")
      when 3 then raw_status(503)
      else        raw_status(429)
      end
    end
    p = done.not_nil!
    {p.sent, p.limited, p.errors, p.matched}.should eq({5_i64, 3_i64, 0_i64, 5_i64})
  end

  # `--mc 429` looks for the limiter, and the run then said those payloads were not tested.
  it "leaves out an answer the match rule names by its own code, and only that" do
    limited = ->(rule : F::Matcher -> Nil) do
      cfg = F::Config.new(concurrency: 1, retries: 0)
      cfg.limit_backoff = false
      matcher = F::Matcher.new
      rule.call(matcher)
      _, _, done = raw_run(cfg, matcher, 2) { |n| n == 0 ? raw_status(200) : raw_status(429) }
      done.not_nil!.limited
    end
    limited.call(->(m : F::Matcher) { m.match_status = "302,429"; nil }).should eq(0_i64)
    limited.call(->(m : F::Matcher) { m.match_status = "=429"; nil }).should eq(0_i64)
    # A range or a class only covers it, and a filter hides the row that went untested.
    limited.call(->(m : F::Matcher) { m.match_status = "200-499"; nil }).should eq(1_i64)
    limited.call(->(m : F::Matcher) { m.match_status = "4xx"; nil }).should eq(1_i64)
    limited.call(->(m : F::Matcher) { m.filter_status = "429"; nil }).should eq(1_i64)
  end

  it "has a sentence only when something was limited" do
    F.limited_note(0_i64).should be_nil
    F.limited_note(3_i64).not_nil!.should contain("3 answered as rate-limited")
    F.limited_note(0_i64, 2_i64).not_nil!.should contain("every payload was tested")
  end
end

private def limited_config(concurrency : Int32 = 1) : F::Config
  cfg = F::Config.new(concurrency: concurrency, retries: 0)
  cfg.limit_pause = 1.millisecond
  cfg
end

# Lets `burst` requests through in every `window`, and answers the rest 429.
private class WindowBackend < F::Backend
  getter sent = 0
  # The path that is limited, nil for every one; any other path is redirected to it.
  property limited_path : String? = nil
  # What a request the limiter never lets through holds.
  property refused : String? = nil

  def initialize(@burst : Int32, @window : Time::Span)
    @opened = Time.instant
    @taken = 0
  end

  def origin : F::Origin
    F::Origin.new("http", "h", 80)
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    @sent += 1
    sleep 100.microseconds # the answer takes a moment, so every worker has one out
    if (path = @limited_path) && !String.new(bytes).starts_with?("GET #{path} ")
      return raw_status(302, "Location: #{path}\r\n")
    end
    return raw_status(429) if @refused.try { |text| String.new(bytes).includes?(text) }
    if Time.instant - @opened > @window
      @opened = Time.instant
      @taken = 0
    end
    @taken += 1
    raw_status(@taken > @burst ? 429 : 200)
  end
end

private def sweep(backend : F::Backend, cfg : F::Config, words : Int32) : {Array(Int32?), F::Progress}
  gen = F::Generator.new(F::Template.parse("GET /?q=§a§ HTTP/1.1\r\nHost: h\r\n\r\n"),
    [F::PayloadSet.new(F::InlineList.new((1..words).map(&.to_s)))], cfg)
  statuses = [] of Int32?
  done = nil.as(F::Progress?)
  F::Engine.new(gen, F::Matcher.new, backend, cfg).run do |ev|
    statuses << ev.result.status if ev.is_a?(F::ResultEvent)
    done = ev.progress if ev.is_a?(F::DoneEvent)
  end
  {statuses, done.not_nil!}
end

# A 429 was a row like any other: the payload behind it was never tested, and the sweep went on
# at the rate that had tripped the limiter.
describe "Fuzz::Engine — a rate-limited answer is waited out and re-sent" do
  it "re-sends after the wait the origin names, and the row is the real answer" do
    calls = 0
    results, _, done = raw_run(limited_config, F::Matcher.new, 3) do |n|
      calls = n + 1
      n == 1 ? raw_status(429, "Retry-After: 0\r\n") : raw_status(200)
    end
    p = done.not_nil!
    {results, calls}.should eq({3, 4})
    {p.sent, p.limited, p.backed_off, p.errors}.should eq({3_i64, 0_i64, 1_i64, 0_i64})
  end

  # Two re-sends a payload and three such payloads in a row ended the waiting: of 300 payloads
  # behind a limiter that takes ten a second, 50 were tested.
  it "tests every payload behind a limiter that keeps letting some through" do
    statuses, done = sweep(WindowBackend.new(2, 5.milliseconds), limited_config(10), 100)
    statuses.should eq([200] * 100)
    {done.limited, done.errors}.should eq({0_i64, 0_i64})
    done.backed_off.should be > 0
  end

  # One failed send was `errors: 0` when the run ended in the wait after it.
  it "keeps the failed attempts of a payload whose last answer was a refusal" do
    cfg = F::Config.new(concurrency: 1, retries: 1, retry_pause: 0.seconds, max_requests: 2_i64)
    cfg.limit_pause = 1.millisecond
    gen = F::Generator.new(F::Template.parse("GET /?q=§a§ HTTP/1.1\r\nHost: h\r\n\r\n"),
      [F::PayloadSet.new(F::InlineList.new(["a"]))], cfg)
    rows = [] of F::Result
    done = nil.as(F::Progress?)
    backend = RawBackend.new do |n|
      n == 0 ? Gori::Repeater::Result.new(Bytes.new(0), nil, nil, 0_i64, "connection reset by peer") : raw_status(429, "Retry-After: 0\r\n")
    end
    F::Engine.new(gen, F::Matcher.new, backend, cfg).run do |ev|
      rows << ev.result if ev.is_a?(F::ResultEvent)
      done = ev.progress if ev.is_a?(F::DoneEvent)
    end
    rows.map { |r| {r.status, r.resent_count} }.should eq([{429, 1}])
    done.not_nil!.errors.should eq(1)
  end

  # A locked-out client is not let back in by waiting.
  it "stops waiting once a run of back-offs brought no answer" do
    calls = 0
    _, _, done = raw_run(limited_config, F::Matcher.new, 5) do |n|
      calls = n + 1
      raw_status(429, "Retry-After: 0\r\n")
    end
    p = done.not_nil!
    p.limited.should eq(5)
    calls.should eq(5 + p.backed_off)
    p.backed_off.should be_close(7, 2) # 1, 2, 4 … 64 ms is 120 times the first
  end

  it "keeps the answer of the one payload that is always turned away, and tests the rest" do
    backend = WindowBackend.new(Int32::MAX, 1.hour)
    backend.refused = "q=4 "
    statuses, done = sweep(backend, limited_config(3), 200)
    statuses.count(200).should eq(199)
    done.limited.should eq(1)
    done.backed_off.should be < 100 # eight, and those of moments when nobody else was answered
  end

  # Every refusal halved the rate of the whole run: with one payload in twenty refused for what it
  # says, one request a second was left.
  it "does not slow down for payloads that are refused for what they say" do
    backend = WindowBackend.new(Int32::MAX, 1.hour)
    backend.refused = "0 "
    began = Time.instant
    statuses, done = sweep(backend, limited_config(20), 1000)
    (Time.instant - began).should be < 5.seconds
    {statuses.count(200), done.limited}.should eq({900, 100_i64})
    done.backed_off.should be < 100 * Gori::LimitGate::REFUSALS
  end

  # `--mc 429` finds what trips a limiter and `--stop-on status:429` is a safety stop: the
  # re-send answered 200, so the run matched nothing and never stopped.
  it "keeps the answer as the row when the run's own rule or stop condition names it" do
    answer = ->(n : Int32) { n == 1 ? raw_status(429, "Retry-After: 0\r\n") : raw_status(200) }
    matcher = F::Matcher.new
    matcher.match_status = "429"
    _, _, done = raw_run(limited_config, matcher, 3, &answer)
    {done.not_nil!.matched, done.not_nil!.backed_off}.should eq({1_i64, 0_i64})
    stop = F::Matcher.new
    stop.match_status = "429"
    matcher = F::Matcher.new
    matcher.stop_condition = stop
    results, _, done = raw_run(limited_config, matcher, 3, &answer)
    {results, done.not_nil!.backed_off}.should eq({2, 0_i64})
  end

  # The hop's 429 replaced the payload's own answer, and nothing waited.
  it "waits out a limit on a redirect hop, and sends only the hop again" do
    backend = WindowBackend.new(2, 5.milliseconds)
    backend.limited_path = "/next"
    cfg = limited_config(5)
    cfg.follow_redirects = true
    statuses, done = sweep(backend, cfg, 40)
    statuses.should eq([200] * 40)
    backend.sent.should eq(80 + done.backed_off)
    done.limited.should eq(0)
  end

  it "waits for nothing when the run keeps the limiter's answers" do
    cfg = limited_config
    cfg.limit_backoff = false
    _, _, done = raw_run(cfg, F::Matcher.new, 5) { raw_status(429) }
    {done.not_nil!.limited, done.not_nil!.backed_off}.should eq({5_i64, 0_i64})
  end
end

# Counts the sends in flight, and answers the first `limited` of them with a 429.
private class LaneBackend < F::Backend
  getter sent = 0
  getter widest = 0
  @open = 0

  def initialize(@limited : Int32 = 0)
  end

  def origin : F::Origin
    F::Origin.new("http", "h", 80)
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    @sent += 1
    limited = @sent <= @limited
    @open += 1
    @widest = Math.max(@widest, @open)
    sleep 2.milliseconds
    @open -= 1
    head = (limited ? "HTTP/1.1 429 X\r\nRetry-After: 0\r\n\r\n" : "HTTP/1.1 200 OK\r\n\r\n").to_slice
    Gori::Repeater::Result.new(head, (limited ? "slow down" : "ok").to_slice,
      Gori::Proxy::Codec::Http1.parse_response_head(head), 1_i64)
  end
end

private def calibrated_statuses(backend : F::Backend, cfg : F::Config, positions : Int32 = 1) : Array(Int32?)
  query = Array.new(positions) { |i| "p#{i}=§a§" }.join('&')
  gen = F::Generator.new(F::Template.parse("GET /?#{query} HTTP/1.1\r\nHost: h\r\n\r\n"),
    [F::PayloadSet.new(F::InlineList.new(["1"]))], cfg)
  matcher = F::Matcher.new(auto_calibrate: true)
  F::Engine.new(gen, matcher, backend, cfg).calibrate_baseline
  matcher.baseline.map(&.metrics.status)
end

describe "Fuzz::Engine#calibrate_baseline lanes" do
  it "sends up to `concurrency` samples at once, and one at a time when asked to" do
    [1, 4].each do |concurrency|
      backend = LaneBackend.new
      cfg = F::Config.new(concurrency: concurrency, auto_calibrate: true)
      statuses = calibrated_statuses(backend, cfg, positions: 10)
      statuses.size.should eq(backend.sent)
      backend.widest.should eq(concurrency)
    end
  end

  # Six 429s for a baseline made a hit of every answer that came once the limiter let go.
  it "re-sends a sample the origin rate-limited, within what the budget can spare" do
    backend = LaneBackend.new(limited: 2)
    cfg = F::Config.new(concurrency: 1, auto_calibrate: true)
    cfg.limit_pause = 1.millisecond
    calibrated_statuses(backend, cfg).should eq([200] * 6)
    backend.sent.should eq(8)

    backend = LaneBackend.new(limited: 2)
    cfg = F::Config.new(concurrency: 1, auto_calibrate: true, max_requests: 7_i64)
    cfg.limit_pause = 1.millisecond
    statuses = calibrated_statuses(backend, cfg)
    backend.sent.should eq(6)
    statuses.count(429).should eq(2)
  end

  it "keeps the limiter's own answer when the run does not wait it out" do
    backend = LaneBackend.new(limited: 6)
    cfg = F::Config.new(concurrency: 3, auto_calibrate: true)
    cfg.limit_backoff = false
    calibrated_statuses(backend, cfg).should eq([429] * 6)
  end
end
