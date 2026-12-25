require "../spec_helper"

private alias M = Gori::Miner
private alias F = Gori::Fuzz

# Asked for each request: its number (from 1) and its request line. Answers {status, body}, or
# nil for a connection that breaks.
private class ScriptedBackend < F::Backend
  getter origin : F::Origin
  getter sent : Int32 = 0
  getter widest : Int32 = 0 # most requests in flight at once
  @flying = 0

  def initialize(@latency : Proc(String, Time::Span)? = nil, &@answer : Int32, String -> {Int32, String}?)
    @origin = F::Origin.new("http", "h", 80)
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    @sent += 1
    @flying += 1
    @widest = {@widest, @flying}.max
    line = String.new(bytes).lines.first
    answer = @answer.call(@sent, line)
    @latency.try { |pause| sleep pause.call(line) }
    @flying -= 1
    return Gori::Repeater::Result.new(Bytes.empty, nil, nil, 0_i64, error: "connection reset") unless answer
    status, body = answer
    head = "HTTP/1.1 #{status} X\r\nContent-Length: #{body.bytesize}\r\n\r\n".to_slice
    Gori::Repeater::Result.new(head, body.to_slice, Gori::Proxy::Codec::Http1.parse_response_head(head), 1000_i64)
  end
end

private record Mined, found : Array({String, M::Evidence, M::Confidence}), progress : M::Progress,
  stopped : Bool, notes : String, errors : Array(String)

private def mine(backend : F::Backend, names : Array(String), concurrency = 4, retries = 0,
                 max_requests : Int64? = nil, retry_pause = 1.millisecond, buckets = 128) : Mined
  config = M::Config.new(concurrency: concurrency, stability_rounds: 3, retries: retries, max_requests: max_requests)
  config.values = [] of String
  config.bucket_size[M::Location::Query] = buckets
  config.retry_pause = retry_pause
  found = [] of {String, M::Evidence, M::Confidence}
  notes = [] of String?
  errors = [] of String
  done = nil.as(M::DoneEvent?)
  M::Engine.new("GET /orders?q=1 HTTP/1.1\r\nHost: h\r\n\r\n".to_slice, http2: false, names: names,
    backend: backend, config: config).run do |ev|
    case ev
    when M::FindingEvent  then found << {ev.finding.name, ev.finding.evidence, ev.finding.confidence}
    when M::BaselineEvent then notes << ev.warning << ev.note
    when M::ErrorEvent    then errors << ev.message
    when M::DoneEvent     then done = ev
    end
  end
  Mined.new(found, done.not_nil!.progress, done.not_nil!.stopped, notes.compact.join('\n'), errors)
end

private PAGE = "<h1>Orders</h1> <p>Sorted by date, newest first.</p> " + "<li>row</li>" * 20
private BIG  = PAGE + "\nanother line of the report" * 80

private def carries?(line : String, name : String) : Bool
  line.includes?("&#{name}=")
end

describe "Gori::Miner::Engine: what it does not take for granted" do
  names = (1..600).map { |i| "p#{i}" }
  confirmed = M::Confidence::Confirmed

  describe "a parameter that makes the page print the request" do
    dump = ->(line : String) { carries?(line, "debug") ? "#{PAGE}<pre>#{line}</pre>" : PAGE }

    it "is found, and does not hide a value that comes back elsewhere" do
      backend = ScriptedBackend.new do |_, line|
        body = dump.call(line)
        body += "<b>#{line.split("&cb=")[1].split(/[& ]/)[0]}</b>" if carries?(line, "cb")
        {200, body}
      end
      run = mine(backend, ["debug"] + names + ["cb"])
      run.found.sort_by(&.[0]).should eq([
        {"cb", M::Evidence::Reflection, confirmed}, {"debug", M::Evidence::Reflection, confirmed},
      ])
      run.progress.names_done.should eq(602)
      backend.sent.should be < 60 # not two for each name that came back
    end

    it "does not hide the names that were in its bucket" do
      backend = ScriptedBackend.new do |_, line|
        {200, carries?(line, "secret") ? "#{dump.call(line)}#{BIG}" : dump.call(line)}
      end
      run = mine(backend, names[0, 50] + ["debug", "secret"])
      run.found.map(&.[0]).sort!.should eq(["debug", "secret"])
      run.progress.names_done.should eq(52)
    end
  end

  # The control of its first round, of its second, and so on.
  {"a 502" => {502, "bad gateway"}, "no answer at all" => nil}.each do |label, failure|
    it "does not call a name clean when a control of its confirmation gets #{label}" do
      (1..4).each do |at|
        alone = 0
        broken = false
        backend = ScriptedBackend.new do |_, line|
          hidden = carries?(line, "p77")
          alone += 1 if hidden && !carries?(line, "p76") && !carries?(line, "p78")
          if !hidden && alone == at && !broken
            broken = true
            next failure
          end
          {200, hidden ? BIG : PAGE}
        end
        run = mine(backend, names[0, 100], concurrency: 1)
        run.found.map(&.[0]).should eq(["p77"])
      end
    end
  end

  it "does not call a name clean when the budget ends its confirmation" do
    full = ScriptedBackend.new { |_, line| {200, carries?(line, "p77") ? BIG : PAGE} }
    mine(full, names[0, 100], concurrency: 1).found.size.should eq(1)
    (1..full.sent).each do |cap|
      backend = ScriptedBackend.new { |_, line| {200, carries?(line, "p77") ? BIG : PAGE} }
      run = mine(backend, names[0, 100], concurrency: 1, max_requests: cap.to_i64)
      next unless run.found.empty?
      (run.progress.names_done - run.progress.names_untested).should be < 100
    end
  end

  it "leaves out a name that turns the target each time, and no other" do
    {1, 2, 3, 4, 10}.each do |concurrency|
      out = 0
      backend = ScriptedBackend.new(->(_line : String) { 50.microseconds }) do |_, line|
        out = 4 if carries?(line, "logout") || carries?(line, "signout")
        out -= 1 if out > 0
        next {403, "no"} if out > 0
        {200, carries?(line, "hidden") ? BIG : PAGE}
      end
      run = mine(backend, names[0, 300] + ["logout", "hidden"] + names[300..] + ["signout"], concurrency: concurrency)
      run.stopped.should be_false
      found = run.found.map(&.[0])
      found.should contain("hidden")
      # With other requests on the way the target can be back before the control: then the name
      # is one that is answered with a 403, and is reported as that.
      left_out = ["logout", "signout"].select { |name| run.notes.includes?("#{name} at query was left out") }
      (found + left_out).sort!.should eq(["hidden", "logout", "signout"])
      run.progress.names_untested.should eq(left_out.size)
      left_out.size.should eq(2) if concurrency == 1
      run.progress.names_done.should eq(603)
      backend.sent.should be < 400
    end
  end

  it "counts each name once when the second calibration settles on fewer names per request" do
    login = "<h1>Please sign in</h1> <form>Email Password Remember</form>"
    (2..8).each do |concurrency|
      backend = ScriptedBackend.new do |n, line|
        next {200, carries?(line, "p450") ? BIG : PAGE} if n < 9
        next {414, "too long"} if line.count('&') > 40
        {200, login}
      end
      run = mine(backend, names, concurrency: concurrency)
      run.progress.names_done.should be <= names.size
    end
  end

  it "does not go on against an error page that followed the login page" do
    login = "<h1>Please sign in</h1> <form>Email Password Remember</form>"
    backend = ScriptedBackend.new { |n, _| n < 9 ? {200, PAGE} : n < 13 ? {200, login} : {403, "no"} }
    run = mine(backend, names)
    run.stopped.should be_true
    run.errors.join.should contain("HTTP 403")
    run.progress.names_done.should be < names.size
  end

  it "still sees the login page after a number of controls that failed by themselves" do
    login = "<h1>Please sign in</h1> <form>Email Password Remember</form>"
    failures = 0
    mining = false
    backend = ScriptedBackend.new do |n, line|
      next {200, login} if n > 400
      named = line.matches?(/&p\d+=/)
      mining ||= named
      if failures < 8 && mining && !named && line.count('&') > 0
        failures += 1
        next {502, "bad gateway"}
      end
      {200, line.matches?(/&p\d*7=/) && line.matches?(/&p\d?77=/) ? BIG : PAGE}
    end
    run = mine(backend, (1..20_000).map { |i| "p#{i}" }, buckets: 32)
    failures.should be > 5
    run.notes.should contain("another page")
  end

  it "does not take the login page for this one's own movement when it cannot calibrate again" do
    login = "<h1>Please sign in</h1> <form>Email Password Remember</form>"
    checks = 0
    backend = ScriptedBackend.new do |n, line|
      next {200, PAGE} if n < 9
      # Gone for the second calibration: from the third time the untouched request is asked.
      if line.includes?("?q=1 ")
        checks += 1
        next nil if 3 <= checks < 12
      end
      {200, login}
    end
    run = mine(backend, names, concurrency: 1, buckets: 16)
    run.notes.should_not contain("varies by itself")
    run.notes.should contain("another page")
  end

  it "keeps to its concurrency while it calibrates again" do
    login = "<h1>Please sign in</h1> <form>Email Password Remember</form>"
    # Buckets take their time, so those of the other workers are out while it does.
    backend = ScriptedBackend.new(->(line : String) { line.includes?("&p") ? 5.milliseconds : 100.microseconds }) do |n, _|
      {200, n < 12 ? PAGE : login}
    end
    mine(backend, names, concurrency: 5, buckets: 16)
    backend.widest.should be <= 5
  end

  it "does not wait for the target once the budget is spent" do
    backend = ScriptedBackend.new { |n, _| n < 9 ? {200, PAGE} : {403, "no"} }
    took = Time.measure { mine(backend, names, max_requests: 12_i64, retry_pause: 100.milliseconds) }
    took.should be < 2.seconds
  end

  it "says nothing about a location that fails by itself now and then" do
    random = Random.new(7)
    false_findings = (1..40).count do
      backend = ScriptedBackend.new do |_, line|
        line.count('&') > 0 && random.rand < 0.2 ? {502, "bad gateway"} : {200, PAGE}
      end
      !mine(backend, names[0, 300]).found.empty?
    end
    false_findings.should be <= 1
  end

  it "finds a parameter behind a location that fails by itself now and then" do
    random = Random.new(11)
    found = (1..20).count do
      backend = ScriptedBackend.new do |_, line|
        next {502, "bad gateway"} if line.count('&') > 0 && random.rand < 0.2
        {200, carries?(line, "p77") ? BIG : PAGE}
      end
      mine(backend, names[0, 200]).found.any? { |f| f[0] == "p77" }
    end
    found.should be >= 18
  end

  # The control's names are one word each, so a list full of `pageSize` adds words it does not.
  it "does not search a page that spells every name out" do
    spelled = (1..256).map { |i| {"pageSize#{i}", "order_by_#{i}", "X-Trace-#{i}", "plain#{i}"}[i % 4] }
    backend = ScriptedBackend.new do |_, line|
      sent = line.split(' ')[1].split('?')[1].split('&').map(&.split('=')[0])
      text = sent.map { |name| "<p>Unknown field: #{name.gsub(/(?<=[a-z0-9])(?=[A-Z])|[-_]/, " ").capitalize}</p>\n" }.join
      {200, "#{PAGE}\n#{text}#{"<p>Sorted by price, dearest first</p>" if carries?(line, "order_by_101")}"}
    end
    run = mine(backend, spelled)
    run.found.map(&.[0]).should eq(["order_by_101"])
    backend.sent.should be < 40
  end

  it "reads the page of a target that failed while it was calibrated" do
    # 503 for one of the stability rounds, so that status is an expected one. Then every page
    # read must still be held against the ordinary one.
    backend = ScriptedBackend.new do |n, line|
      next {503, "Service Unavailable, try again"} if n == 2 || n % 11 == 0
      {200, carries?(line, "p77") ? PAGE.sub("newest", "oldest") : PAGE}
    end
    run = mine(backend, names[0, 200])
    run.found.map(&.[0]).should eq(["p77"])
    run.progress.names_done.should eq(200)
  end

  it "finds a parameter that swaps one long word" do
    backend = ScriptedBackend.new do |_, line|
      {200, PAGE.sub("newest", carries?(line, "p77") ? "extraordinarily" : "notwithstanding")}
    end
    mine(backend, names[0, 200]).found.map(&.[0]).should eq(["p77"])
  end

  # The first answer is the error page, and one in five after it.
  it "is judged against the ordinary page of a target that fails now and then" do
    random = Random.new(3)
    found = (1..20).sum do
      backend = ScriptedBackend.new do |n, line|
        next {500, "Something went wrong"} if n == 1 || random.rand < 0.2
        {200, carries?(line, "p77") ? PAGE.sub("newest", "oldest") : carries?(line, "p150") ? BIG : PAGE}
      end
      run = mine(backend, names[0, 200])
      (run.found.map(&.[0]) - ["p77", "p150"]).should be_empty
      run.found.size
    end
    found.should be >= 38 # of 40
  end

  it "gives a location up once whatever carries an unknown name is refused" do
    backend = ScriptedBackend.new do |n, line|
      n > 30 && line.count('&') > 0 ? {403, "blocked"} : {200, PAGE}
    end
    run = mine(backend, (1..20_000).map { |i| "p#{i}" }, buckets: 32)
    run.found.should be_empty
    run.stopped.should be_false
    run.notes.should contain("query answers even a made-up name with HTTP 403 now")
    run.progress.names_done.should eq(20_000)
    run.progress.names_untested.should be > 18_000
    backend.sent.should be < 160
  end

  it "keeps looking for reflections where every unknown name is refused" do
    backend = ScriptedBackend.new do |_, line|
      next {200, PAGE} if line.count('&') == 0
      {400, carries?(line, "p77") ? "bad request #{line.split("&p77=")[1].split(/[& ]/)[0]}" : "bad request"}
    end
    run = mine(backend, names)
    run.found.map { |f| {f[0], f[1]} }.should eq([{"p77", M::Evidence::Reflection}])
    run.progress.names_untested.should eq(0)
  end

  it "calibrates again when the target was down as the run began" do
    backend = ScriptedBackend.new do |n, line|
      {n < 8 ? 502 : 200, n < 8 ? "bad gateway" : carries?(line, "p450") ? BIG : PAGE}
    end
    run = mine(backend, names)
    run.found.map(&.[0]).should eq(["p450"])
    run.stopped.should be_false
    run.progress.names_done.should eq(names.size)
  end

  # The page is known to react to unknown names, and what it does with them was never measured.
  it "says nothing about sizes when an outage took the calibration of a page that names what it got" do
    backend = ScriptedBackend.new do |n, line|
      next {503, "busy"} if 5 <= n <= 7 # each try at the second control
      sent = line.split(' ')[1].split('?')[1].split('&').map(&.split('=')[0])
      {200, PAGE + sent.map { |name| "<p>Unknown parameter: #{name}</p>\n" }.join}
    end
    run = mine(backend, M::Wordlist.builtin)
    run.found.should be_empty
    backend.sent.should be < 60
  end

  # Pagination and canonical links print names as they are, which adds no word.
  it "keeps its sight for a few words on a page that prints names as they are" do
    backend = ScriptedBackend.new do |_, line|
      rows = carries?(line, "more_rows") ? " <li>row</li>" * 12 : ""
      {200, "#{PAGE}#{rows}#{"<a href=\"/orders?#{line.split(' ')[1].split('?')[1]}\">row</a>" * 3}"}
    end
    run = mine(backend, M::Wordlist.builtin + ["more_rows"])
    run.found.map(&.[0]).should eq(["more_rows"])
  end

  it "leaves out each of several names that turn the target" do
    (2..4).each do |count|
      out = 0
      turning = (1..count).map { |i| "logout#{i}" }
      backend = ScriptedBackend.new do |_, line|
        out = 4 if turning.any? { |name| carries?(line, name) }
        out -= 1 if out > 0
        next {403, "no"} if out > 0
        {200, carries?(line, "hidden") ? BIG : PAGE}
      end
      list = names.dup
      turning.each_with_index { |name, i| list.insert(40 + 128 * i, name) } # one in each full bucket
      run = mine(backend, list + ["hidden"], concurrency: 1)
      run.stopped.should be_false
      run.found.map(&.[0]).should eq(["hidden"])
      run.progress.names_done.should eq(list.size + 1)
      run.progress.names_untested.should eq(count)
    end
  end

  it "does not hold against a name what happens while it is confirmed" do
    left_out = 0
    found = (1..40).count do |seed|
      random = Random.new(seed)
      # Three requests refused after every 8 to 12.
      blocked = 0
      free = 8 + random.rand(5)
      backend = ScriptedBackend.new do |_, line|
        if blocked == 0 && (free -= 1) < 0
          blocked, free = 3, 8 + random.rand(5)
        end
        next {403, "no"} if blocked > 0 && (blocked -= 1) >= 0
        {200, carries?(line, "hidden") ? BIG : PAGE}
      end
      run = mine(backend, names[0, 300] + ["hidden"] + names[300..], concurrency: 2)
      left_out += 1 if run.notes.includes?("hidden at query was left out")
      run.found.any? { |f| f[0] == "hidden" }
    end
    left_out.should be <= 2
    found.should be >= 38
  end

  describe "a target that stops answering for a while" do
    # Nothing gets an answer from request 6 on. The pauses of a run add up to 63 ms here.
    {1, 5, 20}.each do |long|
      it "finds what it was asked meanwhile, #{long} ms later" do
        down = [] of Time::Instant
        backend = ScriptedBackend.new do |n, line|
          down << Time.instant if n == 6
          next nil if n > 5 && Time.instant - down[0] < long.milliseconds
          {200, carries?(line, "p77") ? BIG : PAGE}
        end
        run = mine(backend, names)
        run.found.should eq([{"p77", M::Evidence::Length, confirmed}])
        run.progress.names_done.should eq(600)
        run.progress.names_untested.should eq(0)
        run.stopped.should be_false
      end
    end

    it "asks a name again whose confirmation was cut off" do
      alone = 0
      backend = ScriptedBackend.new do |_, line|
        only = line.scan(/[&?](\w+)=/).map(&.[1]) == ["q", "p77"]
        alone += 1 if only
        next nil if only && {2, 3}.includes?(alone) # the first one is what nominated it
        {200, carries?(line, "p77") ? BIG : PAGE}
      end
      mine(backend, names, concurrency: 1).found.should eq([{"p77", M::Evidence::Length, confirmed}])
    end

    it "leaves out the name that takes it down each time, and no other" do
      down = 0
      backend = ScriptedBackend.new do |_, line|
        down = 4 if carries?(line, "p300")
        next nil if (down -= 1) >= 0
        {200, carries?(line, "p77") ? BIG : PAGE}
      end
      run = mine(backend, names)
      run.found.map(&.[0]).should contain("p77")
      run.found.map(&.[0]).should_not contain("p301")
      run.progress.names_done.should eq(600)
      run.progress.names_untested.should be <= 1
      run.stopped.should be_false
    end

    it "ends, and says so, when it does not come back" do
      backend = ScriptedBackend.new { |n, _| n < 6 ? {200, PAGE} : nil }
      run = mine(backend, names)
      run.found.should be_empty
      run.stopped.should be_true
      run.errors.join.should contain("stopped answering")
      run.progress.names_done.should be < 300
      backend.sent.should be < 30
    end

    # Three connections in ten break, whatever they carry.
    it "does not take a broken connection for a name's doing" do
      random = Random.new(11)
      8.times do
        backend = ScriptedBackend.new { |n, _| n > 5 && random.rand < 0.3 ? nil : {200, PAGE} }
        mine(backend, names, retries: 1).found.should be_empty
      end
    end
  end

  # One request in ten fails on the server, so two in a row are no proof.
  it "finishes on a target that only drops some of its requests" do
    backend = ScriptedBackend.new { |i, _| i > 12 && i % 60 < 3 ? nil : {200, PAGE} }
    run = mine(backend, names, concurrency: 1, buckets: 1)
    run.stopped.should be_false
    run.progress.names_done.should eq(600)
    run.progress.names_untested.should be < 6
  end

  it "waits for the target however often its page changed before" do
    login = "<h1>Please sign in</h1> <form>Email Password Remember</form>"
    backend = ScriptedBackend.new do |i, _|
      next {503, "down"} if 700 <= i < 703
      {200, i > 40 && i < 700 && i % 60 < 2 ? login : PAGE}
    end
    run = mine(backend, (1..6000).map { |i| "p#{i}" }, concurrency: 1, buckets: 8)
    run.stopped.should be_false
    run.progress.names_done.should eq(6000)
  end

  it "keeps a name that breaks the connection where others do now and then" do
    found = (1..60).count do |seed|
      random = Random.new(seed)
      backend = ScriptedBackend.new { |i, line| carries?(line, "p77") || i > 12 && random.rand < 0.3 ? nil : {200, PAGE} }
      mine(backend, names.first(128), retries: 1).found.any?(&.[0].==("p77"))
    end
    found.should be > 48
  end

  it "does not take dropped requests for a name's doing when each name is asked by itself" do
    wrong = (1..30).sum do |seed|
      random = Random.new(seed)
      backend = ScriptedBackend.new { |i, _| i > 14 && random.rand < 0.3 ? nil : {200, PAGE} }
      mine(backend, names.first(300), concurrency: 10, buckets: 1).found.size
    end
    wrong.should be < 4
  end

  describe "a page that prints its own URL" do
    permalink = ->(line : String) { "#{PAGE}<a href='#{line.split(' ')[1]}'>permalink</a>" }
    other = "<h1>Trace</h1> <form>Email Password Remember</form>"

    it "is searched when a parameter replaces it" do
      backend = ScriptedBackend.new { |_, line| {200, carries?(line, "p77") ? other : permalink.call(line)} }
      mine(backend, names).found.map(&.[0]).should eq(["p77"])
      backend.sent.should be < 60
    end

    it "does not cost a request for each name when another one comes once" do
      odd = true
      backend = ScriptedBackend.new do |_, line|
        next {200, permalink.call(line)} unless odd && carries?(line, "p1")
        odd = false
        {200, other}
      end
      mine(backend, names).found.should be_empty
      backend.sent.should be < 40
    end
  end

  it "wants a server error three times" do
    alone = 0
    backend = ScriptedBackend.new do |_, line|
      only = line.scan(/[&?](\w+)=/).map(&.[1]) == ["q", "p1"]
      {only && (alone += 1) <= 3 ? 500 : 200, PAGE}
    end
    mine(backend, ["p1"], concurrency: 1).found.should be_empty
    alone.should be > 3
  end

  # Whatever carries `logout` ends the session, and the next requests get the login page behind
  # the same 200 until it is there again.
  describe "a name that shows the login page for a moment" do
    login = "<h1>Please sign in</h1> <form>Email Password Remember</form>"

    {1, 2, 3, 6}.each do |long|
      it "does not hide the others, #{long} requests long" do
        out = 0
        backend = ScriptedBackend.new do |_, line|
          out = long if carries?(line, "logout")
          next {200, login} if (out -= 1) >= 0
          {200, carries?(line, "p77") ? BIG : PAGE}
        end
        run = mine(backend, names[0, 300] + ["logout"], concurrency: 1)
        run.found.map(&.[0]).should contain("p77")
        (run.found.map(&.[0]) - ["p77", "logout"]).should be_empty
        run.notes.should_not contain("varies by itself")
      end
    end
  end
end
