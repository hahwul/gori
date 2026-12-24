require "../spec_helper"

private alias D = Gori::Discover
private alias R = Gori::Repeater::Result

# A backend that routes crafted responses by request target (path+query). Unknown paths —
# including the random bogus paths the soft-404 calibrator sends — fall through to `default`.
private class RouteBackend < D::Backend
  def initialize(@route : String -> R)
  end

  def fetch(scheme : String, host : String, port : Int32, target : String) : R
    @route.call(target)
  end
end

# Records the HOST of every fetch, not just the target — the only way to see what would have
# gone onto a CONNECT line (`Upstream.dial_via_proxy` builds it from this argument).
private class HostRecordingBackend < D::Backend
  def initialize(@hosts : Array(String), @route : String -> R)
  end

  def fetch(scheme : String, host : String, port : Int32, target : String) : R
    @hosts << host
    @route.call(target)
  end
end

# Records the request TARGET of every fetch, in order.
private class TargetRecordingBackend < D::Backend
  getter targets = [] of String

  def initialize(@route : String -> R)
  end

  def fetch(scheme : String, host : String, port : Int32, target : String) : R
    @targets << target
    @route.call(target)
  end
end

# The directories a run SWEPT (probed the word `admin` in), as `host/path/`. The seed page
# answers `page`, a `/profile` answers 200, and everything else is a 404.
private class SweepRecordingBackend < D::Backend
  getter swept = [] of String

  def initialize(@seed_path : String, @page : String)
  end

  def fetch(scheme : String, host : String, port : Int32, target : String) : R
    @swept << "#{host}#{target.rchop("admin")}" if target.ends_with?("/admin")
    return html(@page) if target == @seed_path
    target.ends_with?("/profile") ? html("a profile") : notfound
  end
end

private def swept_dirs(seed : String, page : String,
                       containment = D::Containment::ScopeAware) : Array(String)
  cfg = D::Config.new(spider: true, bruteforce: true, calibrate_probes: 2, concurrency: 2,
    retries: 0, containment: containment)
  backend = SweepRecordingBackend.new(URI.parse(seed).path, page)
  D::Engine.new(seed, ["admin"], backend, cfg, D::OpenScope.new).run { }
  backend.swept.uniq.sort!
end

# Drive an engine to completion and return {terminal event kinds, error messages}. The KINDS
# list is what distinguishes a terminal error from an error followed by a success Done.
private def terminal_of(engine : D::Engine) : {Array(Symbol), Array(String)}
  kinds = [] of Symbol
  messages = [] of String
  engine.run do |ev|
    case ev
    when D::ErrorEvent then kinds << :error; messages << ev.message
    when D::DoneEvent  then kinds << :done
    end
  end
  {kinds, messages}
end

private def make(status : Int32, body : String, ctype : String? = "text/html", location : String? = nil) : R
  head = String.build do |s|
    s << "HTTP/1.1 " << status << " X\r\n"
    s << "Content-Type: " << ctype << "\r\n" if ctype
    s << "Location: " << location << "\r\n" if location
    s << "Content-Length: " << body.bytesize << "\r\n\r\n"
  end.to_slice
  resp = Gori::Proxy::Codec::Http1.parse_response_head(head)
  R.new(head, body.to_slice, resp, 1000_i64)
end

# `make` with EXTRA response header lines. The header-borne link sources (`Link`,
# `Content-Location`, `Refresh`, `Set-Cookie`) are FIELDS, not body, so a spec has to be able
# to frame them.
private def make_h(status : Int32, body : String, headers : Array({String, String}),
                   ctype : String? = "text/html") : R
  head = String.build do |s|
    s << "HTTP/1.1 " << status << " X\r\n"
    s << "Content-Type: " << ctype << "\r\n" if ctype
    headers.each { |(n, v)| s << n << ": " << v << "\r\n" }
    s << "Content-Length: " << body.bytesize << "\r\n\r\n"
  end.to_slice
  resp = Gori::Proxy::Codec::Http1.parse_response_head(head)
  R.new(head, body.to_slice, resp, 1000_i64)
end

private def html(body : String) : R
  make(200, body)
end

# A backend whose every fetch raises — exercises the worker's rescue path (Bug A): a raise
# must become an error Outcome, never drop the task and hang the run.
private class RaisingBackend < D::Backend
  def fetch(scheme : String, host : String, port : Int32, target : String) : R
    raise "backend boom"
  end
end

# Raises out of the orchestrator's loop once a task is in flight — the shape of any unexpected
# raise in its bookkeeping, which `orchestrate`'s rescue exists for.
private class MidRunRaisingEngine < D::Engine
  getter? raised = false

  private def emit_progress : Nil
    return super unless @pending > 0
    @raised = true
    raise "orchestrator boom"
  end
end

private def notfound : R
  make(404, "not found here")
end

# A gzip response whose WIRE bytes differ per call (the compression level cycles, and with it
# the deflate stream and its length) while the decoded body stays `body`. Corrupt when `corrupt`: same Content-Encoding, bytes no inflater accepts.
private def gzipped(status : Int32, body : String, salt : Int32, corrupt : Bool = false) : R
  bytes =
    if corrupt
      ("\xFF" * (40 + body.bytesize % 7)).to_slice
    else
      io = IO::Memory.new
      w = Compress::Gzip::Writer.new(io, level: salt % 10)
      w.print body
      w.close
      io.to_slice
    end
  head = "HTTP/1.1 #{status} X\r\nContent-Type: text/html\r\nContent-Encoding: gzip\r\n" \
         "Content-Length: #{bytes.size}\r\n\r\n".to_slice
  R.new(head, bytes, Gori::Proxy::Codec::Http1.parse_response_head(head), 1000_i64)
end

# Allows every url but records the exact string each Layer-2 gate is asked about — so a spec
# can assert the seed and its derived paths are gated on the PORT-LESS form (#407).
private class RecordingScope < D::ScopePolicy
  def initialize(@asked : Array(String))
  end

  def allowed?(url : String, host : String, exclude_url : String?) : Bool
    @asked << url
    true
  end

  def boundary?(url : String, host : String) : Bool
    true
  end

  def configured? : Bool
    false
  end
end

# A ScopePolicy that denies an exact URL set — the shape `StoreScope#allowed?` takes for a
# regex EXCLUDE rule, or for Sandbox with the host off the allowlist. `configured?` is false
# so ScopeAware containment falls back to same-origin and only `allowed?` (Layer 2) is under
# test here.
private class DenyExact < D::ScopePolicy
  def initialize(@deny : Set(String))
  end

  def allowed?(url : String, host : String, exclude_url : String?) : Bool
    !@deny.includes?(url)
  end

  def boundary?(url : String, host : String) : Bool
    true
  end

  def configured? : Bool
    false
  end
end

# A ScopePolicy that allows ONLY an exact URL set — the shape a `regex` include anchored with
# `$` takes under Sandbox, and the one the issue-#391 table calls non-monotone: a directory can
# be allowlisted while every child under it is not.
private class AllowExact < D::ScopePolicy
  def initialize(@allow : Set(String))
  end

  def allowed?(url : String, host : String, exclude_url : String?) : Bool
    @allow.includes?(url)
  end

  def boundary?(url : String, host : String) : Bool
    true
  end

  def configured? : Bool
    false
  end
end

# Allows a URL the first time it is asked and denies it afterwards — the shape a live scope
# takes when the operator adds an EXCLUDE mid-run (the TUI shares the Scope object with the
# engine's policy). Every Crawl/Fetch URL is asked once at enqueue and once at send.
private class DenyAfterFirstAsk < D::ScopePolicy
  def initialize
    @asked = Set(String).new
  end

  def allowed?(url : String, host : String, exclude_url : String?) : Bool
    @asked.add?(url)
  end

  def boundary?(url : String, host : String) : Bool
    true
  end

  def configured? : Bool
    false
  end
end

# A scope that changes its mind MID-RUN — the shape `StoreScope#refresh` reaches when an
# operator runs `gori run project scope add exclude …` in a second terminal while the sweep is
# in flight (#396). The enqueue gates already said yes; `send_with_retries` is where the new
# answer lands, and every candidate behind it is dropped.
private class FlippableScope < Gori::Discover::ScopePolicy
  property? denying : Bool = false

  def allowed?(url : String, host : String, exclude_url : String?) : Bool
    !@denying
  end

  def boundary?(url : String, host : String) : Bool
    true
  end

  def configured? : Bool
    false
  end
end

# The three sources `Engine#well_known?` routes through the soft-404 baseline — a document the
# run GUESSED at a fixed origin path, as opposed to a link the target published.
private def well_known_source?(f : Gori::Discover::Finding) : Bool
  f.source.robots? || f.source.sitemap? || f.source.well_known?
end

# Every path `seed_frontier` queues by name at the origin, in order.
private WELL_KNOWN_PATHS = Gori::Discover::Engine::WELL_KNOWN.map { |path, _| path }.to_a

# The bogus soft-404 probes an origin-root calibration sends: one path segment directly under
# "/", minus the well-known paths seed_frontier queues by name. Derived from the constant, so
# adding a single-segment well-known document cannot silently turn it into a "calibration
# probe" here. A path-scoped run's own brute-force probes are deeper (/app/…), so they never
# land in here.
private def root_calibration_probes(targets : Array(String)) : Array(String)
  targets.select { |t| t.matches?(%r{\A/[^/]+\z}) && !WELL_KNOWN_PATHS.includes?(t) }
end

# An origin that changes its mind PARTWAY THROUGH a directory's sweep: an ordinary 404 origin
# for the first `until_drift` sends, then one uniform block answer for everything. The shape a
# stale baseline turns into 300 confidence-1.0 findings. A 503 with no `Retry-After`, because a
# 429 is retried and never scored (see "a rate-limited answer").
private def limiter_route(until_drift : Int32) : Proc(String, R)
  sent = 0
  ->(t : String) do
    sent += 1
    if sent <= until_drift
      t == "/admin" ? html("REAL ADMIN PANEL") : notfound
    else
      make(503, "<html>Service Unavailable. Slow down.</html>")
    end
  end
end

private def run_discover(seed : String, words : Array(String), cfg : D::Config,
                         scope : D::ScopePolicy = D::OpenScope.new,
                         &route : String -> R) : {Array(D::Finding), D::RunStats}
  backend = RouteBackend.new(route)
  engine = D::Engine.new(seed, words, backend, cfg, scope)
  findings = [] of D::Finding
  stats = nil.as(D::RunStats?)
  engine.run do |ev|
    case ev
    when D::FindingEvent then findings << ev.finding
    when D::DoneEvent    then stats = ev.stats
    end
  end
  {findings, stats.not_nil!}
end

describe Gori::Discover::Engine do
  it "crawls and records linked pages" do
    cfg = D::Config.new(spider: true, bruteforce: false, max_depth: 3, concurrency: 2, retries: 0)
    findings, _ = run_discover("http://t/", %w(), cfg) do |t|
      case t
      when "/"        then html(%(<a href="/about">a</a> <a href="/contact">c</a> <a href="/about">dup</a>))
      when "/about"   then html("the about page body")
      when "/contact" then html("the contact page body")
      else                 notfound
      end
    end
    urls = findings.map(&.url)
    urls.should contain("http://t/about")
    urls.should contain("http://t/contact")
    # crawled findings carry high confidence (they exist by construction)
    findings.select { |f| f.source.crawled? }.all? { |f| f.confidence >= 0.85 }.should be_true
  end

  it "brute-forces an unlinked path against a clean 404 baseline" do
    cfg = D::Config.new(spider: false, bruteforce: true, calibrate_probes: 2, concurrency: 1,
      retries: 0, confidence_floor: 0.4)
    findings, _ = run_discover("http://t/", ["admin", "nope"], cfg) do |t|
      t == "/admin" ? html("ADMIN CONTROL PANEL") : notfound
    end
    bf = findings.select(&.source.bruteforced?).map(&.url)
    bf.should contain("http://t/admin")
    bf.should_not contain("http://t/nope")
  end

  it "suppresses false positives on a 200-everything (wildcard) server" do
    cfg = D::Config.new(spider: false, bruteforce: true, calibrate_probes: 3, concurrency: 1, retries: 0)
    findings, stats = run_discover("http://t/", ["admin", "secret"], cfg) do |_t|
      html("THE SAME SOFT-404 PAGE FOR EVERY SINGLE PATH ON THIS SERVER")
    end
    findings.select(&.source.bruteforced?).should be_empty
    stats.calibrated_out.should be > 0
  end

  it "escapes a 302-everything login funnel and only keeps the diverging path" do
    cfg = D::Config.new(spider: false, bruteforce: true, calibrate_probes: 3, concurrency: 1,
      retries: 0, follow_redirects: false, confidence_floor: 0.3)
    findings, _ = run_discover("http://t/", ["admin", "other"], cfg) do |t|
      t == "/admin" ? html("REAL ADMIN CONTENT") : make(302, "", location: "/login")
    end
    bf = findings.select(&.source.bruteforced?).map(&.url)
    bf.should contain("http://t/admin")
    bf.should_not contain("http://t/other")
  end

  # A redirect `Location` is the ONE link source that reaches `Url.resolve` unscrubbed — the
  # other four all come out of `Extract`, which scrubs before anything meets PCRE2. `resolve`
  # tested the scheme with a Regex, and PCRE2 raises ArgumentError on invalid UTF-8, so a
  # Latin-1 relative Location unwound the ORCHESTRATOR fiber: the run ended on a terminal
  # "Regex match error" with no Done, discarding every outcome still in flight.
  it "finishes a run whose redirect Location is a relative, not-valid-UTF-8 path" do
    cfg = D::Config.new(spider: true, bruteforce: false, max_depth: 2, concurrency: 1, retries: 0)
    loc = String.new(Bytes[0x63, 0x61, 0x66, 0xe9, 0x2f, 0x78]) # "caf\xE9/x"
    backend = RouteBackend.new(->(t : String) do
      t == "/" ? make(302, "", location: loc) : html("an ordinary page")
    end)
    kinds, messages = terminal_of(D::Engine.new("http://t/", [] of String, backend, cfg))
    messages.should be_empty
    kinds.last.should eq(:done)
  end

  # The same raise from the other side: a wordlist line is kept bytes-faithful, so a Latin-1
  # `notes.caf\xE9` that the origin confirms reached `file_shaped?`'s version-suffix regex on
  # the orchestrator fiber, and the run ended with an ErrorEvent, dropping the queued sweep.
  it "finishes a brute-force run whose confirmed hit has a not-valid-UTF-8 extension" do
    cfg = D::Config.new(spider: false, bruteforce: true, calibrate_probes: 2, concurrency: 1,
      retries: 0, confidence_floor: 0.4)
    word = String.new("notes.caf".to_slice + Bytes[0xE9])
    backend = TargetRecordingBackend.new(->(t : String) do
      t.starts_with?("/notes.") || t == "/admin" ? make(200, "REAL FILE #{t.bytesize}") : make(404, "not found here")
    end)
    kinds, messages = terminal_of(D::Engine.new("http://t/", ["admin", word, "zzz-after"], backend, cfg, D::OpenScope.new))
    messages.should be_empty
    kinds.last.should eq(:done)
    # The /admin/ sweep queued before the hit still ran, and the hit itself was not swept.
    backend.targets.should contain("/admin/zzz-after")
    backend.targets.none?(&.starts_with?("/#{word}/")).should be_true
  end

  # A redirect `Location` is chosen by the target, so a SP/TAB/DEL/C0 in it is refused rather
  # than percent-encoded and fetched; a page-authored href with a space is still repaired.
  it "refuses a redirect Location carrying a request-line breaker, and still follows a clean one" do
    cfg = D::Config.new(spider: true, bruteforce: false, max_depth: 3, concurrency: 1, retries: 0)
    ["/zz a", "/zz\ty", "http://t/zz q", "/zz\u007Fe"].each do |loc|
      backend = TargetRecordingBackend.new(->(t : String) { t == "/" ? make(302, "", location: loc) : html("an ordinary page") })
      _, messages = terminal_of(D::Engine.new("http://t/", [] of String, backend, cfg))
      messages.should be_empty
      # Neither repaired (`%20`, `%09`, `%7F`) nor sent raw: only the seed and its well-known probes.
      backend.targets.select { |t| t.includes?('%') || !Gori::Proxy::Codec::Http1.request_token_safe?(t) }.should be_empty
      backend.targets.select(&.starts_with?("/zz")).should be_empty
    end
    backend = TargetRecordingBackend.new(->(t : String) do
      case t
      when "/"     then make(302, "", location: "/next")
      when "/next" then html(%(<a href="/my file.pdf">f</a>))
      else              html("an ordinary page")
      end
    end)
    terminal_of(D::Engine.new("http://t/", [] of String, backend, cfg))
    backend.targets.should contain("/next")
    backend.targets.should contain("/my%20file.pdf")
  end

  # A retry the request budget refuses sent nothing, so its answer is the failure it was
  # retrying. Returning the cap marker read as "the budget ran out": a dead origin finished as
  # a clean run, exit 0 and no error, where `--retries 0` reported the connect failure.
  it "reports the failure a budget-refused retry was retrying" do
    cfg = D::Config.new(spider: true, bruteforce: false, max_depth: 1, concurrency: 1,
      retries: 1, retry_pause: 1.millisecond, max_requests: 1_i64)
    dead = RouteBackend.new(->(_t : String) { R.new(Bytes.new(0), nil, nil, 0_i64, "connect failed") })
    kinds, messages = terminal_of(D::Engine.new("http://t/", [] of String, dead, cfg))
    kinds.should contain(:error)
    messages.join.should contain("connect failed")
  end

  it "stops a /user/{n} link farm via template folding" do
    cfg = D::Config.new(spider: true, bruteforce: false, max_depth: 5, max_pages: 1000,
      template_saturation: 20, concurrency: 2, retries: 0)
    links = (1..30).map { |i| %(<a href="/user/#{i}">u</a>) }.join(" ")
    _, stats = run_discover("http://t/", %w(), cfg) do |t|
      if t == "/"
        html(links)
      elsif t.starts_with?("/user/")
        html("user profile page for #{t}")
      else
        notfound
      end
    end
    stats.template_suppressed.should eq(10) # 30 links, first 20 pass, 10 frozen
  end

  # Five `/users/<n>/` directories are one route under five ids: two are swept, three are
  # counted and skipped. Literal siblings fold to themselves and are all swept.
  it "sweeps at most two directories per folded template" do
    cfg = D::Config.new(spider: true, bruteforce: true, calibrate_probes: 2, concurrency: 2,
      retries: 0, containment: D::Containment::SameOrigin)
    links = (1..5).map { |i| %(<a href="/users/#{i}/profile">u</a>) }.join +
            %w[a b c].map { |d| %(<a href="/#{d}/page">p</a>) }.join
    backend = TargetRecordingBackend.new(->(t : String) do
      t == "/" ? html(links) : (t.ends_with?("/profile") || t.ends_with?("/page") ? html("page #{t}") : notfound)
    end)
    engine = D::Engine.new("http://t/", ["admin"], backend, cfg, D::OpenScope.new)
    stats = nil.as(D::RunStats?)
    engine.run { |ev| stats = ev.stats if ev.is_a?(D::DoneEvent) }
    calibrated = backend.targets.compact_map { |t| t.match(/\A(.*\/)[0-9a-f]{16}\z/).try(&.[1]) }.uniq!
    calibrated.count(&.matches?(/\A\/users\/\d+\/\z/)).should eq(2)
    (calibrated & %w[/a/ /b/ /c/]).size.should eq(3)
    stats.try(&.template_dirs_skipped).should eq(3)
  end

  # A 2xx extension-less hit recurses only when its answer could be a directory: HTML, JSON,
  # XML or unlabelled. `.env` answering text/plain is a file.
  it "recurses into a 2xx hit only when its Content-Type could be a directory" do
    cfg = D::Config.new(spider: false, bruteforce: true, calibrate_probes: 2, concurrency: 2,
      retries: 0, confidence_floor: 0.4)
    types = {"/.env" => "text/plain", "/blob" => "application/octet-stream", "/admin" => "text/html",
             "/api" => "application/json", "/feed" => "application/rss+xml", "/raw" => nil}
    backend = TargetRecordingBackend.new(->(t : String) do
      types.has_key?(t) ? make(200, "the #{t} resource itself", types[t]) : notfound
    end)
    D::Engine.new("http://t/", types.keys.map(&.lchop('/')), backend, cfg, D::OpenScope.new).run { }
    calibrated = backend.targets.compact_map { |t| t.match(/\A(.*\/)[0-9a-f]{16}\z/).try(&.[1]) }.uniq!.sort!
    calibrated.should eq(%w[/ /admin/ /api/ /feed/ /raw/])
  end

  # A crawled link names its ancestor directories too, down to — never above — the seed's own
  # directory. On another origin only the link's own directory is swept.
  # A URL is kept three times over, and the page picks how long it is.
  it "does not follow a link too long to keep" do
    long = "/" + "a" * D::Engine::MAX_URL
    hits = [] of String
    page = %(<a href="#{long}">x</a><a href="/ok">y</a>)
    cfg = D::Config.new(spider: true, bruteforce: false, max_depth: 2, concurrency: 1, retries: 0)
    run_discover("http://h/", %w[], cfg) do |t|
      hits << t
      html(t == "/" ? page : "ok")
    end
    hits.should contain("/ok")
    hits.any?(&.bytesize.>(1000)).should be_false
  end

  describe "ancestor directories of a crawled link" do
    it "sweeps every directory between the seed's and the link's" do
      swept_dirs("http://t/", %(<a href="/app/users/5/profile">p</a>))
        .should eq(%w[t/ t/app/ t/app/users/ t/app/users/5/])
    end

    it "never climbs above the seed's own directory" do
      swept_dirs("http://t/app/v2/", %(<a href="/app/v2/users/5/profile">p</a>))
        .should eq(%w[t/app/v2/ t/app/v2/users/ t/app/v2/users/5/])
    end

    it "sweeps only the link's own directory on another origin" do
      swept_dirs("http://t/", %(<a href="http://a.t/x/y/profile">p</a>), D::Containment::HostAndSubdomains)
        .should eq(%w[a.t/x/y/ t/])
    end
  end

  it "stops a near-duplicate listing trap via content clustering" do
    cfg = D::Config.new(spider: true, bruteforce: false, max_depth: 5, max_pages: 1000,
      cluster_saturation: 15, template_saturation: 1000, concurrency: 1, retries: 0)
    # The distinguishing number sits in its OWN path segment (/list/N), which the fingerprint
    # correctly skips — so every listing page has an identical content fingerprint and they
    # collapse into one cluster (a real faceted-listing / pagination trap).
    plinks = (1..20).map { |i| %(<a href="/list/#{i}">row</a>) }.join(" ")
    _, stats = run_discover("http://t/", %w(), cfg) do |t|
      if t == "/"
        html("HOME PAGE " + plinks)
      elsif t.starts_with?("/list/")
        n = t.lchop("/list/")
        html(%(LISTING PAGE <a href="/item/#{n}">view item</a>)) # identical kept-token shape per page
      else
        notfound
      end
    end
    stats.cluster_suppressed.should eq(5) # /list/16../list/20 links frozen after the cluster saturates
  end

  # Discover asks for gzip by default, so calibration and probes must agree on what a
  # compressed 404 looks like: its DECODED bytes, never the per-response wire spelling. A body
  # that will not inflate is judged on its raw bytes, which are equally deterministic.
  it "judges gzip responses on their decoded bytes, and corrupt ones on their raw bytes" do
    cfg = D::Config.new(spider: false, bruteforce: true, calibrate_probes: 3, concurrency: 1,
      retries: 0, confidence_floor: 0.4)
    words = %w[admin nope1 nope2 nope3 nope4 nope5 nope6 nope7 nope8]
    miss = "<html><body><h1>Not Found</h1><p>#{"the page you asked for is not here " * 20}</p></body></html>"
    {false, true}.each do |corrupt|
      salt = 0
      findings, _ = run_discover("http://t/", words, cfg) do |t|
        salt += 9
        t == "/admin" ? gzipped(200, "ADMIN CONTROL PANEL", salt, corrupt) : gzipped(404, miss, salt, corrupt)
      end
      findings.select(&.source.bruteforced?).map(&.url).should eq(["http://t/admin"])
    end
  end

  it "hard-caps total sends at max_requests" do
    cfg = D::Config.new(spider: false, bruteforce: true, max_requests: 5_i64, calibrate_probes: 2,
      concurrency: 1, retries: 0)
    words = (1..50).map { |i| "path#{i}" }
    _, stats = run_discover("http://t/", words, cfg) { |_t| notfound }
    stats.sent.should be <= 5
  end

  # …and SAYS it stopped short. Fuzz and mine let a consumer derive this (`sent < total`,
  # `names_done < names_total`); discover's only denominator is `est_total`, a moving estimate
  # that RISES as the crawl proceeds, so nothing downstream could tell a capped run from a
  # complete one — `status:"done", job_complete:true, has_more:false` came back with 275 of
  # 283 wordlist tasks unsent, and both the CLI and an agent read that as a finished sweep.
  describe "budget_exhausted" do
    it "is set when the cap left queued work behind" do
      cfg = D::Config.new(spider: false, bruteforce: true, max_requests: 5_i64, calibrate_probes: 2,
        concurrency: 1, retries: 0)
      words = (1..50).map { |i| "path#{i}" }
      done = nil.as(D::DoneEvent?)
      D::Engine.new("http://t/", words, RouteBackend.new(->(_t : String) { notfound }), cfg)
        .run { |ev| done = ev if ev.is_a?(D::DoneEvent) }
      d = done.not_nil!
      d.budget_exhausted.should be_true
      d.progress.queued.should be > 0
    end

    # The complement, and the reason this is not just `cap_reached?`: a run with NO cap, and a
    # run whose cap was never binding, both finished — saying "budget exhausted" there would
    # send the operator after a flag that was not the reason for anything.
    it "is NOT set for an uncapped run, nor for a cap the run never reached" do
      words = ["admin", "login"]
      {nil.as(Int64?), 500_i64}.each do |cap|
        cfg = D::Config.new(spider: false, bruteforce: true, max_requests: cap, calibrate_probes: 1,
          concurrency: 1, retries: 0)
        done = nil.as(D::DoneEvent?)
        D::Engine.new("http://t/", words, RouteBackend.new(->(_t : String) { notfound }), cfg)
          .run { |ev| done = ev if ev.is_a?(D::DoneEvent) }
        done.not_nil!.budget_exhausted.should be_false
        done.not_nil!.progress.queued.should eq(0)
      end
    end
  end

  # The OTHER way a discover run stops short, and the one that had no number at all. #396 made
  # the Layer-2 gate re-read the scope mid-run, which correctly cuts the traffic off within a
  # second — but `StoreScope#allowed?` returning false makes `send_with_retries` return a
  # BENIGN error, so the candidate inflated neither `errors` nor `sent` and was counted
  # nowhere. A crawl entirely refused after its first probe reported
  # `done · 1 found · 105 sent · 0 errors`, exit 0, with ~1000 wordlist candidates dropped and
  # nothing saying the sweep had been cut short — while `budget_exhausted`, the precedent for
  # exactly this, sat two lines away in the same summary.
  describe "candidates refused by a mid-run scope change" do
    it "counts every one of them" do
      cfg = D::Config.new(spider: false, bruteforce: true, calibrate_probes: 1,
        concurrency: 1, retries: 0)
      words = (1..20).map { |i| "w#{i}" }
      scope = FlippableScope.new
      served = 0
      backend = RouteBackend.new(->(_t : String) do
        served += 1
        # After the calibration probe and the first real candidate: the exclude rule lands.
        scope.denying = true if served >= 2
        notfound
      end)
      engine = D::Engine.new("http://t/", words, backend, cfg, scope)
      done = nil.as(D::DoneEvent?)
      engine.run { |ev| done = ev if ev.is_a?(D::DoneEvent) }
      d = done.not_nil!
      # Every candidate but the one that got through, and each counted ONCE — the refusal
      # returns before the retry loop.
      engine.scope_refused.should eq(words.size - 1)
      d.stats.scope_refused.should eq(words.size - 1)
      # …and the reason the counter had to exist: nothing else in the report moves. Without it
      # this run is indistinguishable from a complete sweep of a target that held nothing.
      d.progress.errors.should eq(0)
      d.stats.sent.should eq(2)
      d.budget_exhausted.should be_false
    end

    # The control: a run nothing refuses reports zero, so the CLI's line stays silent on every
    # ordinary sweep.
    it "is zero when the scope refuses nothing" do
      cfg = D::Config.new(spider: false, bruteforce: true, calibrate_probes: 1,
        concurrency: 1, retries: 0)
      engine = D::Engine.new("http://t/", ["admin", "login"],
        RouteBackend.new(->(_t : String) { notfound }), cfg, FlippableScope.new)
      engine.run { |_ev| }
      engine.scope_refused.should eq(0)
    end
  end

  # Mine's `mine_all_refused?` backstop, brought over. A target that accepts TCP and then
  # answers nothing, under a budget small enough that only CALIBRATION probes ever ran,
  # reported `done · 0 found · 9 sent · 0 errors` and exit 0: nine requests went out, nine got
  # no response, and `handle_calibrate` — unlike `handle_probe`/`handle_crawl` — never recorded
  # a reason, so `wholly_refused_reason` had nothing to name.
  it "names the reason when the whole budget went on failing CALIBRATION probes" do
    cfg = D::Config.new(spider: false, bruteforce: true, max_requests: 3_i64, calibrate_probes: 3,
      concurrency: 1, retries: 2)
    dead = R.new(Bytes.new(0), nil, nil, 0_i64, "no response from t:80")
    engine = D::Engine.new("http://t/", ["admin", "login"], RouteBackend.new(->(_t : String) { dead }), cfg)
    kinds, messages = terminal_of(engine)
    kinds.should eq([:error]) # terminal — no Done for a consumer to settle "0 found" over
    messages.first.should contain("no response from t:80")
  end

  # The complement of `successful_sends == 0`: a target that ANSWERED is not a failed run even
  # when it held nothing, so a stray later error must not turn "found nothing" into an error.
  it "still ends Done when the target answered but nothing was found" do
    cfg = D::Config.new(spider: false, bruteforce: true, calibrate_probes: 1, concurrency: 1, retries: 0)
    seen = 0
    backend = RouteBackend.new(->(_t : String) do
      seen += 1
      seen > 3 ? R.new(Bytes.new(0), nil, nil, 0_i64, "no response from t:80") : notfound
    end)
    kinds, _ = terminal_of(D::Engine.new("http://t/", ["admin", "login"], backend, cfg))
    kinds.last.should eq(:done)
  end

  it "survives a backend that raises without hanging (worker rescue keeps @pending balanced)" do
    cfg = D::Config.new(spider: true, bruteforce: true, concurrency: 2, retries: 0, calibrate_probes: 1)
    engine = D::Engine.new("http://t/", ["admin"], RaisingBackend.new, cfg)
    terminal = [] of Symbol
    findings = [] of D::Finding
    engine.run do |ev|
      findings << ev.finding if ev.is_a?(D::FindingEvent)
      terminal << :done if ev.is_a?(D::DoneEvent)
      terminal << :error if ev.is_a?(D::ErrorEvent)
    end
    # Terminated cleanly instead of blocking forever — and, since #1385, as the terminal
    # ERROR a run in which no send ever succeeded is, naming the raise.
    terminal.should eq([:error])
    findings.should be_empty
  end

  it "sends none of the queued tasks once the orchestrator has raised" do
    # The rescue closed @jobs, but a closed channel still delivers its buffer: the workers went
    # on sending queued tasks for a run that had already ended in an ErrorEvent.
    engine = nil.as(MidRunRaisingEngine?)
    late = [] of String
    backend = RouteBackend.new(->(t : String) {
      late << t if engine.try(&.raised?)
      notfound
    })
    cfg = D::Config.new(spider: false, bruteforce: true, concurrency: 2, retries: 0, calibrate_probes: 1)
    engine = e = MidRunRaisingEngine.new("http://t/", (1..50).map { |i| "w#{i}" }, backend, cfg)
    kinds, messages = terminal_of(e)
    kinds.should eq([:error])
    messages.should eq(["orchestrator boom"])
    10.times { Fiber.yield } # give a worker still holding a queued task every chance to run it
    late.should be_empty
  end

  it "emits a single terminal ErrorEvent (no masking Done) on an invalid seed" do
    engine = D::Engine.new("not a url", [] of String, RouteBackend.new(->(_t : String) { notfound }), D::Config.new)
    kinds = [] of Symbol
    engine.run do |ev|
      kinds << :error if ev.is_a?(D::ErrorEvent)
      kinds << :done if ev.is_a?(D::DoneEvent)
    end
    kinds.should contain(:error)
    kinds.should_not contain(:done) # a trailing Done would let a consumer settle "0 found" over the error
  end

  it "follows a robots.txt Sitemap: URL at a non-standard path and extracts its <loc>s" do
    cfg = D::Config.new(spider: true, bruteforce: false, max_depth: 5, concurrency: 1, retries: 0)
    findings, _ = run_discover("http://t/", %w(), cfg) do |t|
      case t
      when "/"            then html("home, no links")
      when "/robots.txt"  then make(200, "User-agent: *\nSitemap: http://t/custom/sm.xml\n", "text/plain")
      when "/sitemap.xml" then notfound # the well-known path is absent; only robots knows the real one
      when "/custom/sm.xml"
        make(200, %(<?xml version="1.0"?><urlset><url><loc>http://t/only-in-sitemap</loc></url></urlset>), "application/xml")
      when "/only-in-sitemap" then html("the page only the sitemap knew about")
      else                         notfound
      end
    end
    # Under source-label parsing the custom sitemap was parsed as robots (no <loc>s) and this
    # URL was lost; content-aware parsing recovers it.
    findings.map(&.url).should contain("http://t/only-in-sitemap")
  end

  it "calibrates robots.txt/sitemap.xml against the origin's soft-404 baseline (no FP on a wildcard-200 server)" do
    cfg = D::Config.new(spider: true, bruteforce: true, calibrate_probes: 3, concurrency: 2, retries: 0)
    findings, stats = run_discover("http://t/", ["admin", "secret"], cfg) do |_t|
      html("THE SAME SOFT-404 PAGE FOR EVERY SINGLE PATH ON THIS SERVER")
    end
    # robots.txt/sitemap.xml are guessed well-known paths, exactly like a brute-forced wordlist
    # entry — a server that 200s everything must not get to report them as "findings".
    findings.select { |f| f.source.robots? || f.source.sitemap? }.should be_empty
    findings.select(&.source.bruteforced?).should be_empty
    stats.calibrated_out.should be > 0
  end

  # The same gate on a SPIDER-ONLY run. `--no-bruteforce` used to switch the calibration off
  # with it — `seed_frontier` set `@seed_calibration_dir` only when both techniques were on, so
  # a well-known outcome fell through to `record_page`'s raw-status trust. Measured on a
  # wildcard-200 origin: `--max-depth=1` reported `5 found · calibrated-out 485`, and the same
  # run with `--no-bruteforce` reported `16 found · calibrated-out 0` — eleven nonexistent
  # endpoints at confidence 0.9, written into the Sitemap as real without `--no-store`. The
  # GENTLER flag produced the WORSE data. The calibration is `calibrate_probes` bogus paths at
  # the origin and owes nothing to the wordlist, so there was never a reason to tie it to one.
  it "calibrates the well-known guesses on a spider-only run too (--no-bruteforce)" do
    cfg = D::Config.new(spider: true, bruteforce: false, calibrate_probes: 3, concurrency: 2, retries: 0)
    findings, stats = run_discover("http://t/", %w(), cfg) do |_t|
      html("THE SAME SOFT-404 PAGE FOR EVERY SINGLE PATH ON THIS SERVER")
    end
    findings.select { |f| well_known_source?(f) }.should be_empty
    stats.calibrated_out.should be > 0
  end

  # …and the control: turning brute-force off must not cost a spider-only run the well-known
  # documents that ARE there. A real 404 baseline means every one of these diverges.
  it "still records genuine well-known documents on a spider-only run" do
    cfg = D::Config.new(spider: true, bruteforce: false, calibrate_probes: 3, concurrency: 2, retries: 0)
    findings, _ = run_discover("http://t/", %w(), cfg) do |t|
      case t
      when "/robots.txt" then make(200, "User-agent: *\nDisallow: /admin\n", "text/plain")
      when "/"           then html("home")
      else                    notfound
      end
    end
    findings.map(&.url).should contain("http://t/robots.txt")
  end

  it "still records a genuine robots.txt/sitemap.xml on a server with a real 404 baseline" do
    cfg = D::Config.new(spider: true, bruteforce: true, calibrate_probes: 2, concurrency: 2, retries: 0)
    findings, _ = run_discover("http://t/", %w(), cfg) do |t|
      case t
      when "/robots.txt"  then make(200, "User-agent: *\nDisallow: /admin\n", "text/plain")
      when "/sitemap.xml" then make(200, %(<?xml version="1.0"?><urlset><url><loc>http://t/x</loc></url></urlset>), "application/xml")
      when "/"            then html("home")
      else                     notfound
      end
    end
    urls = findings.map(&.url)
    urls.should contain("http://t/robots.txt")
    urls.should contain("http://t/sitemap.xml")
  end

  # ── the `.well-known/` registry, and the bodies it hands back ───────────────────────────
  #
  # `.well-known` and `.well-known/security.txt` do ship in the built-in wordlist, but that
  # only probes them once per calibrated DIRECTORY (so never at the origin on a path-confined
  # run) and reads nothing they say. These are fetched at the origin like robots.txt, and
  # their bodies are parsed for further endpoints.
  it "fetches the whole well-known registry at the origin, not just robots/sitemap" do
    cfg = D::Config.new(spider: true, bruteforce: false, concurrency: 2, retries: 0)
    sent = [] of String
    run_discover("http://t/", [] of String, cfg) do |t|
      sent << t
      t == "/" ? html("home, no links") : notfound
    end
    sent.should contain("/.well-known/openid-configuration")
    sent.should contain("/.well-known/security.txt")
    sent.should contain("/sitemap_index.xml")
  end

  # The highest-yield document there is: one 200 hands over authorize/token/userinfo/jwks as
  # absolute URLs. It is JSON, so before `Extract.from_text` existed the response was fetched,
  # decoded, fingerprinted — and every endpoint in it dropped for not being html-like.
  it "crawls the endpoints an OIDC discovery document declares" do
    cfg = D::Config.new(spider: true, bruteforce: false, max_depth: 2, concurrency: 2, retries: 0)
    oidc = %({"issuer":"http://t","token_endpoint":"http://t/oauth2/token",\
"userinfo_endpoint":"http://t/oauth2/userinfo"})
    findings, _ = run_discover("http://t/", [] of String, cfg) do |t|
      case t
      when "/.well-known/openid-configuration" then make(200, oidc, "application/json")
      when "/oauth2/token"                     then make(200, "token endpoint", "application/json")
      when "/oauth2/userinfo"                  then make(200, "userinfo endpoint", "application/json")
      when "/"                                 then html("home, nothing linked")
      else                                          notfound
      end
    end
    urls = findings.map(&.url)
    urls.should contain("http://t/oauth2/token")
    urls.should contain("http://t/oauth2/userinfo")
    # A guessed document and everything it declares carry the well-known source, which is what
    # routes both through the soft-404 baseline instead of `record_page`'s raw-status trust.
    findings.find { |f| f.url == "http://t/oauth2/token" }.not_nil!.source.well_known?.should be_true
  end

  # …and it stops there. `WellKnown` inherits for ONE hop; a page an OIDC-named endpoint links
  # to is an ordinary `<a href>`, not a path gori guessed, so it must come back `Crawled`.
  it "does not inherit the well-known source past the document's own links" do
    cfg = D::Config.new(spider: true, bruteforce: false, max_depth: 4, concurrency: 2, retries: 0)
    oidc = %({"token_endpoint":"http://t/oauth2/token"})
    findings, _ = run_discover("http://t/", [] of String, cfg) do |t|
      case t
      when "/.well-known/openid-configuration" then make(200, oidc, "application/json")
      when "/oauth2/token"                     then html(%(<a href="/deep/page">deep</a>))
      when "/deep/page"                        then html("an ordinary page")
      when "/"                                 then html("home, nothing linked")
      else                                          notfound
      end
    end
    findings.find { |f| f.url == "http://t/oauth2/token" }.not_nil!.source.well_known?.should be_true
    findings.find { |f| f.url == "http://t/deep/page" }.not_nil!.source.crawled?.should be_true
  end

  # The harm the hop limit prevents, on the run shape that shows it: an origin answering 401 to
  # unknown paths. A crawled page's 401 is a FINDING (`record_page` keeps 401/403 — an
  # auth-protected endpoint is the point); judged against that origin's own soft-404 baseline it
  # diverges in nothing and is dropped. Reaching the SAME page by the SAME link from `/` is the
  # control: whatever the run does to it there, it must do here.
  it "keeps a 401 page linked from a well-known endpoint, as if linked from the root" do
    route = ->(t : String) do
      case t
      when "/.well-known/openid-configuration"
        make(200, %({"token_endpoint":"http://t/oauth2/token"}), "application/json")
      when "/oauth2/token" then html(%(<a href="/deep/page">deep</a>))
      when "/deep/page"    then make(401, "Unauthorized")
      when "/"             then html("home")
      else                      make(401, "Unauthorized")
      end
    end
    cfg = D::Config.new(spider: true, bruteforce: true, max_depth: 4, concurrency: 2,
      retries: 0, calibrate_probes: 3)
    findings, _ = run_discover("http://t/", [] of String, cfg) { |t| route.call(t) }
    deep = findings.find { |f| f.url == "http://t/deep/page" }
    deep.not_nil!.source.crawled?.should be_true
  end

  # A path-confined run still checks the origin's well-known documents — they only ever live
  # there — and the endpoints they declare are then bounded like any other derived URL.
  it "still fetches the well-known registry on a path-confined run" do
    cfg = D::Config.new(spider: true, bruteforce: false, concurrency: 2, retries: 0)
    sent = [] of String
    run_discover("http://t/app/", [] of String, cfg) do |t|
      sent << t
      t == "/app/" ? html("app root") : notfound
    end
    sent.should contain("/.well-known/security.txt")
  end

  # ── the script-bundle branch ────────────────────────────────────────────────────────────
  it "extracts API routes from a crawled script bundle" do
    cfg = D::Config.new(spider: true, bruteforce: false, max_depth: 3, concurrency: 2, retries: 0)
    bundle = %(var a=1;fetch("/api/v2/orders");axios.get("/api/v2/invoices");)
    findings, _ = run_discover("http://t/", [] of String, cfg) do |t|
      case t
      when "/"                then html(%(<script src="/app.js"></script>))
      when "/app.js"          then make(200, bundle, "application/javascript")
      when "/api/v2/orders"   then make(200, "[]", "application/json")
      when "/api/v2/invoices" then make(200, "[]", "application/json")
      else                         notfound
      end
    end
    urls = findings.map(&.url)
    # Nothing on the site LINKS to either — they exist only as string literals in the bundle.
    urls.should contain("http://t/api/v2/orders")
    urls.should contain("http://t/api/v2/invoices")
  end

  # The page under test: `/docs/index.html` declares `<base href="/">` (the stock Angular/Vue
  # shape) and carries one relative link. Per HTML 4.2.3 / RFC 3986 5.1.1 the document's own
  # base wins, so `user/list` is `http://t/user/list`, NOT `http://t/docs/user/list`.
  describe "a page that declares <base href>" do
    it "resolves a page's relative links against its declared <base href>" do
      cfg = D::Config.new(spider: true, bruteforce: false, max_depth: 4, concurrency: 1, retries: 0)
      findings, _ = run_discover("http://t/", %w(), cfg) do |t|
        case t
        when "/"                then html(%(<a href="/docs/index.html">docs</a>))
        when "/docs/index.html" then html(%(<base href="/"><a href="user/list">u</a>))
        when "/user/list"       then html("the real user list page")
        else                         notfound
        end
      end
      findings.map(&.url).should contain("http://t/user/list")
    end

    it "does not spend a request on the page-relative resolution a <base href> overrides" do
      cfg = D::Config.new(spider: true, bruteforce: false, max_depth: 4, concurrency: 1, retries: 0)
      sent = [] of String
      run_discover("http://t/", %w(), cfg) do |t|
        sent << t
        case t
        when "/"                then html(%(<a href="/docs/index.html">docs</a>))
        when "/docs/index.html" then html(%(<base href="/"><a href="user/list">u</a>))
        when "/user/list"       then html("the real user list page")
        else                         notfound
        end
      end
      sent.should_not contain("/docs/user/list")
    end
  end

  # ── what an INFERRED link may spend ─────────────────────────────────────────────────────
  # Seeding a directory sweep costs the whole wordlist. `consider_link` spends it on a link the
  # target DECLARED; a literal recovered from text has to be confirmed first. These three pin the
  # three outcomes that rule produces.
  describe "brute-force directories derived from links" do
    # The saving. A bundle of i18n/asset/vendor paths that resolve to nothing must not each buy a
    # sweep of their own directory: measured against a live origin, seeding on faith turned one
    # response into 38,929 requests for 2 findings.
    it "does not sweep a directory named only by a script literal that 404s" do
      cfg = D::Config.new(spider: true, bruteforce: true, max_depth: 3, concurrency: 2,
        retries: 0, calibrate_probes: 2)
      bundle = %(var T={"a":"/locales/ns7/messages.json","b":"/assets/chunk3/style.css"};)
      sent = [] of String
      run_discover("http://t/", %w[admin secret], cfg) do |t|
        sent << t
        case t
        when "/"       then html(%(<script src="/app.js"></script>))
        when "/app.js" then make(200, bundle, "application/javascript")
        else                notfound
        end
      end
      # The literals themselves are still FETCHED — that is how they get confirmed or not.
      sent.should contain("/locales/ns7/messages.json")
      # …but nothing in those directories is brute-forced, because nothing there answered.
      sent.should_not contain("/locales/ns7/admin")
      sent.should_not contain("/assets/chunk3/secret")
    end

    # The coverage that must survive it: a route the bundle names which DOES answer earns its
    # directory a sweep, one round-trip later than before.
    it "sweeps the directory of a script literal that turns out to be real" do
      cfg = D::Config.new(spider: true, bruteforce: true, max_depth: 3, concurrency: 2,
        retries: 0, calibrate_probes: 2)
      sent = [] of String
      run_discover("http://t/", %w[admin], cfg) do |t|
        sent << t
        case t
        when "/"              then html(%(<script src="/app.js"></script>))
        when "/app.js"        then make(200, %(fetch("/api/v2/orders")), "application/javascript")
        when "/api/v2/orders" then make(200, "[]", "application/json")
        else                       notfound
        end
      end
      sent.should contain("/api/v2/admin")
    end

    # And the case that separates this from "confirm everything": a DECLARED link is the target's
    # own statement, so its directory is swept even when the link itself is stale. A robots.txt
    # naming a file that is gone is a classic reason to look at what else is in that directory.
    it "still sweeps the directory of a declared link that 404s" do
      cfg = D::Config.new(spider: true, bruteforce: true, max_depth: 3, concurrency: 2,
        retries: 0, calibrate_probes: 2)
      sent = [] of String
      run_discover("http://t/", %w[admin], cfg) do |t|
        sent << t
        case t
        when "/" then html(%(<a href="/backup/db.sql.gz">old</a>))
        else          notfound
        end
      end
      sent.should contain("/backup/admin")
    end

    # The shell is served at the well-known paths too, so a link it declares can be seen FIRST
    # inside a well-known document, where it is a guess graded against the soft-404 baseline
    # and calibrated out. The seed page declaring the same link must still get it recorded.
    # The seed page is made slow (it yields before answering) so the well-known copies always
    # land first.
    it "keeps a declared link first seen inside a calibrated-out well-known document" do
      [false, true].each do |bruteforce|
        cfg = D::Config.new(spider: true, bruteforce: bruteforce, max_depth: 3, concurrency: 4,
          retries: 0, calibrate_probes: 3)
        shell = %(<!doctype html><html><body><div id=root></div><a href="/about">About</a></body></html>)
        findings, _ = run_discover("http://t/", [] of String, cfg) do |t|
          60.times { Fiber.yield } if t == "/"
          # Robots and sitemap links are ordinary crawl links; only a `.well-known/` document's
          # are guesses, so those are the copies that must arrive first.
          next notfound if t.in?("/robots.txt", "/sitemap.xml", "/sitemap_index.xml")
          html(shell)
        end
        {bruteforce, findings.map(&.url).includes?("http://t/about")}.should eq({bruteforce, true})
      end
    end

    # The same overlap, one directory deeper. The link is first a literal inside a well-known
    # document, so it is a guess and its directory is not swept; the seed then DECLARES it.
    # That second sighting is the only thing that may seed a sweep — the profile 404s, so
    # confirming the fetch cannot — and it owes the run every ancestor down to the seed, the
    # same chain a link declared on first sight gets. The profile is fetched twice only when
    # the guess really did land first.
    it "sweeps ancestor directories of a declared link first met as a guess" do
      cfg = D::Config.new(spider: true, bruteforce: true, max_depth: 3, concurrency: 4,
        retries: 0, calibrate_probes: 2)
      sent = [] of String
      run_discover("http://t/", %w[admin], cfg) do |t|
        sent << t
        60.times { Fiber.yield } if t == "/"
        case t
        when "/"
          html(%(<a href="/app/users/5/profile">p</a>))
        when "/.well-known/openid-configuration"
          make(200, %({"profile":"/app/users/5/profile"}), "application/json")
        else
          notfound
        end
      end
      sent.count("/app/users/5/profile").should eq(2)
      %w[/app/admin /app/users/admin /app/users/5/admin].each { |probe| sent.should contain(probe) }
    end

    # A SPA catch-all answers every path with its shell, so a script literal's 200 proves
    # nothing: it is a guess, graded against the origin's soft-404 baseline like a well-known
    # path, and only a literal that passes earns its directory a sweep.
    it "grades a script literal on a catch-all origin against the soft-404 baseline" do
      cfg = D::Config.new(spider: true, bruteforce: true, max_depth: 3, concurrency: 2,
        retries: 0, calibrate_probes: 3)
      shell = %(<!doctype html><html><head><script src="/static/app.js"></script></head><body><div id=root></div></body></html>)
      bundle = %(fetch("/api/users");const R={i18n:"/i18n/en.json",old:"/old/route/gone"};)
      sent = [] of String
      findings, _ = run_discover("http://t/", [] of String, cfg) do |t|
        sent << t
        case t
        when "/static/app.js" then make(200, bundle, "application/javascript")
        when "/api/users"     then make(200, %([{"id":1,"name":"a"}]), "application/json")
        else                       html(shell)
        end
      end
      urls = findings.map(&.url)
      urls.should contain("http://t/api/users")
      urls.should_not contain("http://t/i18n/en.json")
      urls.should_not contain("http://t/old/route/gone")
      sent.count(&.starts_with?("/old/route/")).should eq(1)
      sent.count(&.starts_with?("/i18n/")).should eq(1)
    end

    # The same catch-all, except the shell QUOTES the path it was asked for. Calibration then
    # records an echoing baseline and compares the excised page; an inferred literal graded on
    # the uncut body carries the path's own tokens and clears that baseline. The real endpoint
    # still has to come through — its body is not the shell.
    it "excises an echoed path before grading an inferred script literal" do
      cfg = D::Config.new(spider: true, bruteforce: true, max_depth: 3, concurrency: 2,
        retries: 0, calibrate_probes: 3)
      bundle = %(fetch("/api/users");const R={old:"/vendor/legacy/catalog/messages"};)
      sent = [] of String
      findings, _ = run_discover("http://t/", [] of String, cfg) do |t|
        sent << t
        case t
        when "/static/app.js" then make(200, bundle, "application/javascript")
        when "/api/users"     then make(200, %([{"id":1,"name":"ada"}]), "application/json")
        else
          html(%(<!doctype html><html><body><h1>Missing #{t}</h1><script src="/static/app.js"></script></body></html>))
        end
      end
      urls = findings.map(&.url)
      urls.should contain("http://t/api/users")
      urls.should_not contain("http://t/vendor/legacy/catalog/messages")
      sent.count(&.starts_with?("/vendor/legacy/catalog/")).should eq(1)
    end
  end

  # The other half of `text_like?`: with `crawl_assets` on, a crawl follows `<img src>` like any
  # other link, so binary responses are the common case here. Scanning one costs `Extract.text`
  # a full `String#scrub` (a second walk that rebuilds the whole body) to feed a regex no image
  # can match. (`crawl_assets` OFF is the default and skips the fetch entirely — its own cases
  # are below; this one has to turn it on to reach the body at all.)
  it "does not scan a binary response body for endpoints" do
    cfg = D::Config.new(spider: true, bruteforce: false, max_depth: 3, concurrency: 2, retries: 0,
      crawl_assets: true)
    findings, _ = run_discover("http://t/", [] of String, cfg) do |t|
      case t
      when "/"           then html(%(<img src="/logo.png">))
      when "/logo.png"   then make(200, %(PNG\u{0}\u{0}"/api/hidden"), "image/png")
      when "/api/hidden" then make(200, "should never be reached", "application/json")
      else                    notfound
      end
    end
    findings.map(&.url).should_not contain("http://t/api/hidden")
  end

  # ── drift: the baseline is a snapshot, and origins change their mind ────────────────────
  #
  # A `DirBaseline` is measured once, before a directory's ~315 probes, and never revisited.
  # An origin whose rate limiter trips (or WAF, or a 5xx meltdown) then answers every
  # remaining probe with one uniform response that diverges from the stale baseline in status
  # AND length AND content — so it is not merely reported, it is reported at confidence 1.0.
  describe "a baseline that goes stale mid-sweep" do
    it "stops reporting once the origin answers everything the same way" do
      cfg = D::Config.new(spider: false, bruteforce: true, calibrate_probes: 3, concurrency: 1,
        retries: 0, confidence_floor: 0.4)
      words = (1..80).map { |i| "w#{i}" }
      findings, stats = run_discover("http://t/", words, cfg, &limiter_route(6))
      limited = findings.select { |f| f.status == 503 }
      # The FIRST member of a uniform run is indistinguishable from a real finding at the
      # moment it arrives, so one gets through by design; every later one is held and then
      # dropped. Before the guard this was the whole rest of the wordlist, at confidence 1.0.
      limited.size.should be <= 1
      stats.drift_suppressed.should be > 0
    end

    # At concurrency the limiter trips while misses sent BEFORE it are still in flight. They come
    # back after the first limited answers, and a miss used to break the run and release
    # everything it held. The slow misses here are deterministic: each yields to the scheduler
    # before answering, so the limited answers sent after them overtake them.
    it "is not broken by misses sent before the run began" do
      cfg = D::Config.new(spider: false, bruteforce: true, calibrate_probes: 3, concurrency: 10,
        retries: 0, max_depth: 0)
      words = (1..80).map { |i| "w#{i}" }
      sent = 0
      route = ->(_t : String) do
        sent += 1
        n = sent
        if n <= 20
          40.times { Fiber.yield } if n > 10
          notfound
        else
          make(503, "<html>Service Unavailable. Slow down.</html>")
        end
      end
      findings, stats = run_discover("http://t/", words, cfg, &route)
      findings.count { |f| f.status == 503 }.should be <= 1
      stats.drift_suppressed.should be > 0
    end

    # A block page carrying a per-request incident id moves a short page's fingerprint past
    # `simhash_distance` on every answer, so no two of them looked alike — but they keep one
    # status and one length.
    it "recognises a block page whose incident id changes on every answer" do
      cfg = D::Config.new(spider: false, bruteforce: true, calibrate_probes: 3, concurrency: 1,
        retries: 0, max_depth: 0)
      words = (1..80).map { |i| "w#{i}" }
      sent = 0
      findings, stats = run_discover("http://t/", words, cfg) do |_|
        sent += 1
        next notfound if sent <= 6
        id = String.build { |io| 10.times { |k| io << "qwrtypsdgh"[(sent * 7 + k * 3) % 10] } }
        html("<h1>Request blocked</h1><p>Incident #{id}</p>")
      end
      findings.size.should be <= 1
      stats.drift_suppressed.should be > 0
    end

    it "re-measures the directory instead of only muting it" do
      cfg = D::Config.new(spider: false, bruteforce: true, calibrate_probes: 3, concurrency: 1,
        retries: 0, confidence_floor: 0.4)
      words = (1..80).map { |i| "w#{i}" }
      backend = RouteBackend.new(limiter_route(6))
      engine = D::Engine.new("http://t/", words, backend, cfg, D::OpenScope.new)
      kinds = [] of String
      engine.run { |ev| kinds << ev.kind if ev.is_a?(D::BaselineEvent) }
      # The first calibration, the drift declaration, and the re-calibration it queued — a
      # guard that only suppressed would show the first two and stop.
      kinds.should contain("drifted")
      kinds.size.should be >= 3
    end

    it "keeps a SHORT run of look-alike hits, which is an ordinary directory" do
      # Several endpoints answering identically is normal (one SPA shell behind several
      # routes); it only means drift when it does not stop. These are held while the run is
      # alive and released the moment a miss breaks it — DRIFT_RUN sits far above this.
      cfg = D::Config.new(spider: false, bruteforce: true, calibrate_probes: 3, concurrency: 1,
        retries: 0, confidence_floor: 0.4)
      alike = %w[alpha bravo charlie delta]
      findings, _ = run_discover("http://t/", alike + %w[zulu], cfg) do |t|
        alike.any? { |w| t == "/#{w}" } ? html("ONE SHELL FOR EVERY REAL ROUTE HERE") : notfound
      end
      findings.map(&.url).size.should eq(alike.size)
    end

    it "releases a run still open when the sweep ends" do
      # The wordlist ends on a run of look-alike hits, so nothing is coming to break it.
      # Without the drain-time release the second one would be held for the lifetime of the
      # process and never reported. The bogus calibration names must fall to `notfound` here —
      # routing them to the shell instead would make the shell the BASELINE and there would be
      # no hits at all, which is a green test measuring nothing.
      cfg = D::Config.new(spider: false, bruteforce: true, calibrate_probes: 3, concurrency: 1,
        retries: 0, confidence_floor: 0.4, max_depth: 0)
      findings, _ = run_discover("http://t/", %w[alpha bravo], cfg) do |t|
        t == "/alpha" || t == "/bravo" ? html("ONE SHELL FOR EVERY REAL ROUTE HERE") : notfound
      end
      findings.map(&.url).sort!.should eq(["http://t/alpha", "http://t/bravo"])
    end

    it "still recurses into a hit released when the sweep ends" do
      # /bravo is held behind /alpha and released only once the frontier runs dry; releasing
      # it after the dispatch loop had exited dropped its sub-directory sweep on the floor.
      cfg = D::Config.new(spider: false, bruteforce: true, calibrate_probes: 3, concurrency: 1,
        retries: 0, confidence_floor: 0.4, max_depth: 3)
      sent = [] of String
      run_discover("http://t/", %w[alpha bravo], cfg) do |t|
        sent << t
        t == "/alpha" || t == "/bravo" ? html("ONE SHELL FOR EVERY REAL ROUTE HERE") : notfound
      end
      sent.any?(&.starts_with?("/alpha/")).should be_true
      sent.any?(&.starts_with?("/bravo/")).should be_true
    end
  end

  # The echo test rides on the calibration probes themselves — each searches its own body for
  # its own name — so it costs no extra request. It has to be a byte search: `bogus_name` is
  # 16 hex characters and `Fingerprint.dynamic?` skips all-hex runs of 12 or more, which makes
  # the reflected name invisible to the very hash the reflection would show up in.
  describe "an origin that quotes the requested path back" do
    it "does not turn every wordlist entry into a finding" do
      cfg = D::Config.new(spider: false, bruteforce: true, calibrate_probes: 3, concurrency: 1,
        retries: 0, confidence_floor: 0.4)
      filler = "lorem ipsum dolor sit amet consectetur " * 12
      findings, _ = run_discover("http://t/", %w[admin api/v2/orders swagger/v1/swagger.json], cfg) do |t|
        if t == "/admin"
          html("<h1>the real admin panel</h1>#{filler}#{filler}")
        else
          html("<h1>Nothing found at #{t} on this server</h1>#{filler}")
        end
      end
      urls = findings.map(&.url)
      urls.should contain("http://t/admin")
      # These exist only as the echo of their own request.
      urls.should_not contain("http://t/api/v2/orders")
      urls.should_not contain("http://t/swagger/v1/swagger.json")
    end

    # An echo makes the page's LENGTH a function of the word: quoted twice in a short page,
    # every word 9 or more characters shorter than the 16-character bogus name left the length
    # band, and its echoed token was novel content, so both conjuncts held.
    it "ignores the echo whatever the word's length" do
      cfg = D::Config.new(spider: false, bruteforce: true, calibrate_probes: 3, concurrency: 2,
        retries: 0, max_depth: 0)
      admin = "<nav><a href=\"/admin\">admin</a></nav><h1>Admin console</h1> users roles audit billing"
      words = %w[admin api cfg manage console swagger/v1/swagger.json an-unusually-long-wordlist-entry-name]
      findings, _ = run_discover("http://t/", words, cfg) do |t|
        t == "/admin" ? html(admin) : html("<h1>Oops</h1><p>No page at #{t}</p><p>Search for #{t} instead?</p>")
      end
      findings.map(&.url).should eq(["http://t/admin"])
      findings.first.length.should eq(admin.bytesize)
    end

    it "grades a well-known path on an echoing origin by what is left of it" do
      cfg = D::Config.new(spider: true, bruteforce: false, calibrate_probes: 3, concurrency: 2,
        retries: 0, max_depth: 0)
      findings, _ = run_discover("http://t/", [] of String, cfg) do |t|
        html("<h1>Oops</h1><p>No page at #{t}</p><p>Search for #{t} instead?</p>")
      end
      findings.select { |f| well_known_source?(f) }.should be_empty
    end
  end

  # A 200 soft-404 whose bogus probes disagree. Two shapes: a per-request token in a fixed
  # shell (length still separates a real page), and a block of varying length (neither length
  # nor content separates anything, so the directory is uncalibratable).
  describe "a 200 soft-404 that differs between misses" do
    # Whether three bogus shells land within `simhash_distance` of each other is luck, so this
    # runs forty seeded origins rather than one.
    it "finds the real page behind a shell carrying a per-request token" do
      cfg = D::Config.new(spider: false, bruteforce: true, calibrate_probes: 3, concurrency: 2,
        retries: 0, max_depth: 0)
      words = (1..40).map { |i| "page#{i}" } + %w[admin]
      alnum = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
      (1..40).each do |seed|
        rng = Random.new(seed)
        findings, _ = run_discover("http://t/", words, cfg) do |t|
          next html("<h1>Admin console</h1> users roles audit billing reports export") if t == "/admin"
          token = String.build { |io| 64.times { io << alnum[rng.rand(62)] } }
          html(%(<meta name=csrf-token content=#{token}><div id=app>Loading</div><script src=/static/app.js></script>))
        end
        {seed, findings.map(&.url)}.should eq({seed, ["http://t/admin"]})
      end
    end

    it "reports nothing from a directory whose misses vary in length and content" do
      cfg = D::Config.new(spider: false, bruteforce: true, calibrate_probes: 3, concurrency: 2,
        retries: 0, max_depth: 0)
      words = (1..60).map { |i| "page#{i}" }
      (1..40).each do |seed|
        rng = Random.new(seed)
        findings, _ = run_discover("http://t/", words, cfg) do |_|
          extra = (0...rng.rand(13)).map { "Related article #{rng.hex(3)} about #{rng.hex(2)}g" }.join(" ")
          html("<h1>Not found</h1><p>Sorry nothing here. #{extra}</p>")
        end
        {seed, findings.size}.should eq({seed, 0})
      end
    end
  end

  # The plain baseline is measured with `<hex>` names only, so a dotfile, a `word.ext` or an
  # `api/x` candidate that the origin routes differently diverges in STATUS from it and reads
  # as a hit. Each such shape is measured on its first hit and the hit re-judged against it.
  describe "a directory whose URL shapes answer differently" do
    it "does not report every dotfile on an origin that denies them all" do
      cfg = D::Config.new(spider: false, bruteforce: true, calibrate_probes: 3, concurrency: 4,
        retries: 0, max_depth: 0)
      findings, _ = run_discover("http://t/", %w[admin .env .htaccess .git/config .git/HEAD], cfg) do |t|
        if t == "/admin"
          html("<h1>the real admin panel</h1>")
        elsif t.split('/').any?(&.starts_with?('.'))
          make(403, "<h1>403 Forbidden</h1>")
        else
          notfound
        end
      end
      findings.map(&.url).should eq(["http://t/admin"])
    end

    it "measures each shape once, whether its hits arrive together or one by one" do
      [1, 20].each do |conc|
        cfg = D::Config.new(spider: false, bruteforce: true, calibrate_probes: 3, concurrency: conc,
          retries: 0, max_depth: 0)
        sent = [] of String
        dots = (1..30).map { |i| ".secret#{i}" }
        run_discover("http://t/", dots, cfg) do |t|
          sent << t
          t.starts_with?("/.") ? make(403, "<h1>403 Forbidden</h1>") : notfound
        end
        sent.count(&.matches?(%r{\A/\.[0-9a-f]{16}\z})).should eq(2)
      end
    end

    it "keeps a real page when --extensions adds a 200-everything handler" do
      cfg = D::Config.new(spider: false, bruteforce: true, calibrate_probes: 3, concurrency: 2,
        retries: 0, max_depth: 0, extensions: ["php"])
      shop = "<h1>Shop</h1>" + "welcome browse categories featured deals newsletter " * 40
      findings, _ = run_discover("http://t/", %w[admin info], cfg) do |t|
        case t
        when "/admin"    then html("<h1>the real admin panel</h1> users roles audit settings")
        when "/info.php" then html("<h1>phpinfo</h1> PHP Version 8.2 System Linux Server API FPM")
        else                  t.ends_with?(".php") ? html(shop) : notfound
        end
      end
      findings.map(&.url).sort!.should eq(["http://t/admin", "http://t/info.php"])
    end

    it "judges a multi-segment word against its own subtree" do
      cfg = D::Config.new(spider: false, bruteforce: true, calibrate_probes: 3, concurrency: 2,
        retries: 0, max_depth: 0)
      findings, _ = run_discover("http://t/", %w[api/v1 api/admin], cfg) do |t|
        t.starts_with?("/api/") ? make(404, %({"error":"not found"}), "application/json") : html("<div id=root></div>")
      end
      findings.should be_empty
    end

    it "grades a well-known path against its own shape" do
      cfg = D::Config.new(spider: true, bruteforce: false, calibrate_probes: 3, concurrency: 2,
        retries: 0, max_depth: 0)
      findings, _ = run_discover("http://t/", [] of String, cfg) do |t|
        last = t.split('/').last
        last.includes?('.') || t == "/" ? notfound : make(301, "", location: "#{t}/")
      end
      findings.select { |f| well_known_source?(f) }.should be_empty
    end
  end

  it "does not sweep a file-shaped hit as a directory" do
    cfg = D::Config.new(spider: false, bruteforce: true, calibrate_probes: 3, concurrency: 1,
      retries: 0, confidence_floor: 0.4, max_depth: 3)
    sent = [] of String
    findings, _ = run_discover("http://t/", %w[x.php db.bak admin], cfg) do |t|
      sent << t
      case t
      when "/x.php"  then html("phpinfo output for this very server")
      when "/db.bak" then html("-- MySQL dump of the production database")
      when "/admin"  then html("<h1>the real admin panel</h1>")
      else                notfound
      end
    end
    findings.map(&.url).sort!.should eq(["http://t/admin", "http://t/db.bak", "http://t/x.php"])
    sent.any?(&.starts_with?("/x.php/")).should be_false
    sent.any?(&.starts_with?("/db.bak/")).should be_false
    sent.any?(&.starts_with?("/admin/")).should be_true
  end

  it "still sweeps a dotted directory that is not a file" do
    cfg = D::Config.new(spider: false, bruteforce: true, calibrate_probes: 3, concurrency: 1,
      retries: 0, confidence_floor: 0.4, max_depth: 3)
    sent = [] of String
    findings, _ = run_discover("http://t/", %w[v1.0 app.v2], cfg) do |t|
      sent << t
      case t
      when "/v1.0"   then html("<h1>api root, version one</h1>")
      when "/app.v2" then html("<h1>the second app generation</h1>")
      else                notfound
      end
    end
    findings.map(&.url).should contain("http://t/v1.0")
    sent.any?(&.starts_with?("/v1.0/")).should be_true
    sent.any?(&.starts_with?("/app.v2/")).should be_true
  end

  it "confines a path-scoped run to the seed subtree" do
    cfg = D::Config.new(spider: true, bruteforce: false, max_depth: 4, concurrency: 1, retries: 0)
    findings, _ = run_discover("http://t/app/", %w(), cfg) do |t|
      case t
      when "/app/"      then html(%(<a href="/app/inner">in</a> <a href="/outside">out</a>))
      when "/app/inner" then html("inner app page")
      when "/outside"   then html("outside the subtree")
      else                   notfound
      end
    end
    urls = findings.map(&.url)
    urls.should contain("http://t/app/inner")
    urls.should_not contain("http://t/outside")
  end

  it "confines on path-SEGMENT boundaries, not a raw string prefix (no sibling-prefix bypass)" do
    # Seed /api (no trailing slash). The old confine used p.path.starts_with?("/api"), so a
    # SIBLING like /api-internal (which merely shares the string prefix) leaked into scope. The
    # segment-boundary check keeps /api and /api/… in-subtree while excluding /api-internal/….
    cfg = D::Config.new(spider: true, bruteforce: false, max_depth: 4, concurrency: 1, retries: 0)
    findings, _ = run_discover("http://t/api", %w(), cfg) do |t|
      case t
      when "/api"                 then html(%(<a href="/api/inner">in</a> <a href="/api-internal/secret">sibling</a>))
      when "/api/inner"           then html("inside the api subtree")
      when "/api-internal/secret" then html("a sibling that only shares the string prefix")
      else                             notfound
      end
    end
    urls = findings.map(&.url)
    urls.should contain("http://t/api")                     # the seed path itself (== base) stays in-subtree
    urls.should contain("http://t/api/inner")               # a genuine child under base/
    urls.should_not contain("http://t/api-internal/secret") # sibling prefix — must be excluded
  end

  # Issue #395. The brute-force base came from `Url.dir_of(seed)` while the confine came from
  # the seed's full path, and for a file-shaped seed the two disagreed: `dir_of("http://t/api")`
  # is the origin root, which `@confine_path` of "/api" then refuses. The seed's own subtree
  # was never probed, and with --no-spider that was the entire run.
  describe "a file-shaped seed" do
    it "brute-forces its own subtree rather than nothing" do
      cfg = D::Config.new(spider: false, bruteforce: true, calibrate_probes: 2, concurrency: 1,
        retries: 0, confidence_floor: 0.4)
      sent = [] of String
      findings, _ = run_discover("http://t/api", ["admin"], cfg) do |t|
        sent << t
        t == "/api/admin" ? html("a real admin page under the api subtree") : notfound
      end
      # Calibration probes + the wordlist entry, all under /api/ — never at the origin root,
      # which is outside what the operator typed.
      sent.should_not be_empty
      sent.should contain("/api/admin")
      sent.all?(&.starts_with?("/api/")).should be_true
      findings.map(&.url).should contain("http://t/api/admin")
    end

    it "brute-forces a seed whose path ends in a bare dot" do
      # `/api/.` is the one dot-segment shape `Url.parse` used to leave alone, which made
      # `@confine_path` unsatisfiable — nothing derived can equal `/api/.`, so the run went
      # back to sending nothing. Normalizing it at parse is what keeps #395 true for this
      # shape too.
      cfg = D::Config.new(spider: false, bruteforce: true, calibrate_probes: 1, concurrency: 1, retries: 0)
      sent = [] of String
      run_discover("http://t/api/.", ["admin"], cfg) { |t| sent << t; notfound }
      sent.should contain("/api/admin")
    end

    it "drops a crawled link whose HOST carries a space, before it can reach a CONNECT line" do
      # The sweep's chain for the #394 class: `<a href="http://ac me.acme.test/x">` passes
      # `Headers.safe_url?` (a space is not CR/LF) and `same_or_subdomain?` containment, so on
      # the way to the wire it would have reached `Upstream.dial_via_proxy`, which writes
      # `CONNECT ac me.acme.test:80 HTTP/1.1` with no validation of its own. `Url.parse`
      # refusing the host is what makes that unreachable; the byte-level half is in
      # sender_spec's "with an upstream proxy configured".
      cfg = D::Config.new(spider: true, bruteforce: false, max_depth: 4, concurrency: 1,
        retries: 0, containment: D::Containment::HostAndSubdomains)
      hosts = [] of String
      backend = HostRecordingBackend.new(hosts, ->(t : String) {
        t == "/" ? html(%(<a href="http://ac me.acme.test/x">spaced host</a> <a href="http://ok.acme.test/y">ok</a>)) : html("an ordinary page")
      })
      D::Engine.new("http://acme.test/", [] of String, backend, cfg).run { |_ev| }
      # The control: a sibling subdomain link on the same page WAS crawled, so this is a
      # verdict about the host guard and not about a crawl that never happened.
      hosts.should contain("ok.acme.test")
      hosts.none?(&.includes?(' ')).should be_true
    end

    it "keeps the brute-force base inside the confine for a deeper path and a query seed" do
      cfg = D::Config.new(spider: false, bruteforce: true, calibrate_probes: 1, concurrency: 1, retries: 0)
      %w[http://t/a/b http://t/api?x=1 http://t:8080/api].each do |seed|
        sent = [] of String
        run_discover(seed, ["admin"], cfg) do |t|
          sent << t
          notfound
        end
        base = seed.includes?("/a/b") ? "/a/b/" : "/api/"
        sent.should_not be_empty
        sent.all?(&.starts_with?(base)).should be_true
      end
    end

    it "leaves a directory seed and an origin seed calibrating exactly where they did" do
      # The control: the two rows of the issue's matrix that already worked must not move.
      cfg = D::Config.new(spider: false, bruteforce: true, calibrate_probes: 1, concurrency: 1, retries: 0)
      {"http://t/api/" => "/api/", "http://t/" => "/"}.each do |seed, base|
        sent = [] of String
        run_discover(seed, ["admin"], cfg) { |t| sent << t; notfound }
        sent.should contain("#{base}admin")
        sent.all?(&.starts_with?(base)).should be_true
      end
    end
  end

  # Issue #395, the general half: a run that puts nothing on the wire must say so. The
  # condition is the SEND COUNTER, not an empty frontier — an empty frontier is only the
  # shape #395 found.
  describe "a run that sends nothing" do
    it "ends in a terminal ErrorEvent when seeding enqueued nothing" do
      # Brute-force only, with the seed's own subtree refused by Layer 2. The seed itself is
      # allowed, so SEED_BLOCKED does not fire — yet not one request would go out.
      cfg = D::Config.new(spider: false, bruteforce: true, calibrate_probes: 2, concurrency: 4, retries: 0)
      sent = [] of String
      backend = RouteBackend.new(->(t : String) { sent << t; notfound })
      engine = D::Engine.new("http://t/api", ["admin"], backend, cfg,
        DenyExact.new(Set{"http://t/api/"}))
      kinds, messages = terminal_of(engine)
      kinds.should eq([:error])
      messages.first.should eq(D::Engine::NOTHING_TO_SEND)
      sent.should be_empty
      # The terminal event is emitted AFTER the ordinary shutdown, never by returning early:
      # with `concurrency: 4` an early return would leave four worker fibers parked on
      # `@jobs.receive?` forever. `engine.run` would still return (it only waits on @events),
      # so the leak is invisible unless the closed channel is asserted directly.
      engine.@jobs.closed?.should be_true
    end

    it "ends in a terminal ErrorEvent when the frontier had work but every send was refused" do
      # The half an empty-frontier test cannot see, and the one that became ordinary with #396:
      # the seed IS enqueued (its Layer-2 check at construction passes, so SEED_BLOCKED does
      # not fire) and then every send is refused per-URL in `send_with_retries`. This is
      # exactly the shape a mid-run EXCLUDE now produces. `SCOPE_REFUSED` is a benign error, so
      # `errors` stays 0 too — without the send-counter condition the run is completely silent.
      # `calibrate_probes: 0` so the origin-root calibration every spider run queues sends
      # nothing: its bogus paths are a fresh URL each time, which `DenyAfterFirstAsk` allows
      # once by construction. What is under test is the per-URL refusal, not the measurement.
      cfg = D::Config.new(spider: true, bruteforce: false, concurrency: 1, retries: 0,
        calibrate_probes: 0)
      sent = [] of String
      backend = RouteBackend.new(->(t : String) { sent << t; notfound })
      engine = D::Engine.new("http://t/api", [] of String, backend, cfg, DenyAfterFirstAsk.new)
      kinds, messages = terminal_of(engine)
      kinds.should eq([:error])
      messages.first.should eq(D::Engine::NOTHING_TO_SEND)
      sent.should be_empty
    end

    # The send counter is a BUDGET counter — `CappedBackend#fetch` charges the attempt BEFORE
    # the inner fetch, so a send refused before a socket (an unbound `$NAME`, an unsafe URL)
    # still increments it. That made this run take the Done branch with the reason nowhere:
    # `handle_crawl`/`handle_probe` had the sentence and dropped it. Miner and Sequencer
    # already carry `first_error` for exactly this (#491).
    it "names the reason when every send was refused at the backend" do
      cfg = D::Config.new(spider: false, bruteforce: true, calibrate_probes: 0, concurrency: 1, retries: 0)
      refused = R.new(Bytes.new(0), nil, nil, 0_i64, "$SESSION is declared by an extract rule but not bound yet")
      engine = D::Engine.new("http://t/api", ["admin", "login"], RouteBackend.new(->(_t : String) { refused }), cfg)
      kinds, messages = terminal_of(engine)
      kinds.should eq([:error]) # terminal, so a consumer cannot settle a "0 found" success over it
      messages.first.should contain("not bound yet")
      engine.first_error.should_not be_nil
    end

    # #1385: a SPIDERING run against a dead port. Every crawl task completes — as a refused
    # connect — so the page counter the predicate used to require at zero was not, and the run
    # ended Done ("0 found · 656 sent · 325 errors", exit 0).
    it "ends in a terminal ErrorEvent when a spidering run reached nothing" do
      cfg = D::Config.new(spider: true, bruteforce: true, calibrate_probes: 1, concurrency: 2, retries: 0)
      dead = R.new(Bytes.new(0), nil, nil, 0_i64, "connect failed: t:80 — host unreachable (DNS/refused/timeout)")
      engine = D::Engine.new("http://t/", ["admin", "login"], RouteBackend.new(->(_t : String) { dead }), cfg)
      kinds, messages = terminal_of(engine)
      kinds.should eq([:error])
      messages.first.should contain("connect failed")
    end

    # …but a run that DID get an answer keeps its results, however many later sends were
    # refused. Turning that into a terminal error would hide what it found.
    it "still ends Done when a page was read, even with later refusals" do
      cfg = D::Config.new(spider: true, bruteforce: false, concurrency: 1, retries: 0)
      backend = RouteBackend.new(->(t : String) do
        # The seed answers with a link; everything it leads to is refused.
        t == "/api" ? make(200, %(<a href="/api/next">n</a>)) : R.new(Bytes.new(0), nil, nil, 0_i64, "refused")
      end)
      kinds, _ = terminal_of(D::Engine.new("http://t/api", [] of String, backend, cfg))
      kinds.last.should eq(:done)
    end

    it "still emits a normal Done as soon as ONE request goes out (the control)" do
      cfg = D::Config.new(spider: false, bruteforce: true, calibrate_probes: 1, concurrency: 1, retries: 0)
      sent = [] of String
      backend = RouteBackend.new(->(t : String) { sent << t; notfound })
      kinds, _ = terminal_of(D::Engine.new("http://t/api", ["admin"], backend, cfg))
      kinds.should eq([:done])
      sent.should_not be_empty
    end
  end

  # Issue #364 / DESIGN.md §7: the seed and its two derived well-known paths waive Layer 1,
  # the containment mode and the path confine — but never Layer 2 (Sandbox + EXCLUDE).
  describe "the Layer-2 gate on the seed trio" do
    it "refuses the whole run, terminally and without a single send, when Layer 2 blocks the seed" do
      sent = [] of String
      backend = RouteBackend.new(->(t : String) { sent << t; notfound })
      cfg = D::Config.new(spider: true, bruteforce: true, calibrate_probes: 2, concurrency: 1, retries: 0)
      engine = D::Engine.new("http://t/", ["admin"], backend, cfg, DenyExact.new(Set{"http://t/"}))
      kinds = [] of Symbol
      messages = [] of String
      engine.run do |ev|
        if ev.is_a?(D::ErrorEvent)
          kinds << :error
          messages << ev.message
        end
        kinds << :done if ev.is_a?(D::DoneEvent)
      end
      # A silent 0-finding Done would read as "there is nothing there" rather than "gori sent
      # nothing", which is the whole reason this is a setup error and not a skipped enqueue.
      kinds.should eq([:error])
      messages.first.should contain(D::Engine::SEED_BLOCKED)
      sent.should be_empty
    end

    it "drops every well-known path when Layer 2 excludes them, and keeps the seed" do
      cfg = D::Config.new(spider: true, bruteforce: false, concurrency: 1, retries: 0)
      denied = WELL_KNOWN_PATHS.map { |p| "http://t#{p}" }.to_set
      sent = [] of String
      run_discover("http://t/", [] of String, cfg, DenyExact.new(denied)) do |t|
        sent << t
        t == "/" ? html("home, no links") : notfound
      end
      # The deny set is the well-known paths and nothing else, so the origin-root soft-404
      # calibration every spider run queues still goes out — it is the gate that grades those
      # paths, not one of them. Apart from it, only the seed reached the wire.
      (sent - root_calibration_probes(sent)).should eq(["/"])
    end

    it "still fetches them all when nothing denies them (the control for the case above)" do
      cfg = D::Config.new(spider: true, bruteforce: false, concurrency: 1, retries: 0)
      sent = [] of String
      run_discover("http://t/", [] of String, cfg) do |t|
        sent << t
        t == "/" ? html("home, no links") : notfound
      end
      (sent - root_calibration_probes(sent)).sort.should eq((["/"] + WELL_KNOWN_PATHS).sort)
    end

    it "gates the origin calibration a path-scoped run queues to grade those paths" do
      # The seed-only calibration is the LARGEST part of the blast radius — one bogus
      # probe per calibrate_probes, at the origin root, on a run confined to /app/. Denying
      # the root dir alone leaves the seed and every well-known path allowed, so what this
      # asserts on is the calibration and nothing else.
      cfg = D::Config.new(spider: true, bruteforce: true, calibrate_probes: 3, max_depth: 1,
        concurrency: 1, retries: 0)
      route = ->(t : String) { t == "/app/" ? html("app root, no links") : notfound }

      gated = [] of String
      run_discover("http://t/app/", ["admin"], cfg, DenyExact.new(Set{"http://t/"})) do |t|
        gated << t
        route.call(t)
      end
      root_calibration_probes(gated).should be_empty
      gated.should contain("/robots.txt") # the deny was narrow: only the calibration is gone
      gated.should contain("/sitemap.xml")

      # Control run — without it, the assertion above would pass just as happily against an
      # engine that never calibrates the origin at all.
      open = [] of String
      run_discover("http://t/app/", ["admin"], cfg) do |t|
        open << t
        route.call(t)
      end
      # calibrate_probes, and no more: the echo test rides ON these probes (it searches each
      # body for that probe's own name) rather than costing a request of its own.
      root_calibration_probes(open).size.should eq(3)
    end

    it "does not downgrade robots.txt/sitemap.xml to raw-status trust when that calibration is gated" do
      # Gating the calibration must not also drop the routing that sends a robots/sitemap
      # outcome through the soft-404 baseline: with no baseline they have to go UNCOUNTED
      # ("no baseline, no claim"), not fall back to record_page — which on a 200-everything
      # server reports both as findings, the exact false positive the calibration exists to
      # stop. An earlier draft of this fix skipped the routing and did precisely that.
      cfg = D::Config.new(spider: true, bruteforce: true, calibrate_probes: 3, max_depth: 1,
        concurrency: 1, retries: 0)
      findings, _ = run_discover("http://t/app/", ["admin"], cfg, DenyExact.new(Set{"http://t/"})) do |_t|
        html("THE SAME SOFT-404 PAGE FOR EVERY SINGLE PATH ON THIS SERVER")
      end
      findings.select { |f| f.source.robots? || f.source.sitemap? }.should be_empty
    end
  end

  # Issue #390. `Extract::ATTR`'s `[^"]` matches CR and LF, `Url.resolve` strips only the ends,
  # and `URI.parse` keeps an interior CR/LF verbatim in host, path AND query — so a crawled
  # `<a href>` reached `Sender#build_get` intact and spliced a second, fully attacker-chosen
  # request onto the connection. The byte-level proof lives in sender_spec; this pins the
  # engine half: such a link is dropped before it is ever queued.
  describe "a crawled link carrying a raw CRLF" do
    it "is dropped silently and never reaches the backend" do
      cfg = D::Config.new(spider: true, bruteforce: false, max_depth: 4, concurrency: 1, retries: 0)
      poison = "/p\r\nX-Injected: 1\r\n\r\nGET http://evil.test/pwned HTTP/1.1\r\nHost: evil.test\r\n\r\n"
      sent = [] of String
      findings, _ = run_discover("http://t/", [] of String, cfg) do |t|
        sent << t
        case t
        when "/"      then html(%(<a href="#{poison}">poison</a> <a href="/clean">ok</a>))
        when "/clean" then html("an ordinary sibling link on the same page")
        else               notfound
        end
      end
      # The control: the page WAS crawled and its links WERE extracted, so "nothing poisoned
      # went out" is a verdict about the guard and not about a crawl that never happened.
      findings.map(&.url).should contain("http://t/clean")
      sent.should contain("/clean")

      sent.none?(&.includes?('\r')).should be_true
      sent.none?(&.includes?('\n')).should be_true
      sent.none?(&.includes?("evil.test")).should be_true
      findings.map(&.url).none?(&.includes?("evil.test")).should be_true
    end

    # Issue #394, the other half of the same octet class. A raw SPACE is NOT dropped: it is
    # what handwritten HTML actually contains, so dropping it would silently shrink coverage
    # and lose a real endpoint. It is percent-encoded at parse, which gives the URL one
    # spelling for the wire, the scope question, the finding and the Sitemap row alike.
    it "percent-encodes a crawled link carrying a raw space instead of dropping it" do
      cfg = D::Config.new(spider: true, bruteforce: false, max_depth: 4, concurrency: 1, retries: 0)
      sent = [] of String
      findings, _ = run_discover("http://t/", [] of String, cfg) do |t|
        sent << t
        t == "/" ? html(%(<a href="/my file.pdf">doc</a> <a href="/rep ort?q=a b">q</a>)) : html("a real document body")
      end
      sent.should contain("/my%20file.pdf")
      sent.should contain("/rep%20ort?q=a%20b")
      sent.none?(&.includes?(' ')).should be_true
      # The finding — and therefore the Sitemap row `Persist` writes from it — carries the
      # same encoded spelling, so a byte-exact Repeater re-send reproduces a valid request.
      findings.map(&.url).should contain("http://t/my%20file.pdf")
    end

    it "is dropped when the CRLF sits in the QUERY rather than the path" do
      # `URI.parse("http://t/a?q=1\r\nX: 1").query` keeps the CR/LF, and send_with_retries
      # rebuilds the target as "#{path}?#{query}" — so a path-only check would miss this.
      cfg = D::Config.new(spider: true, bruteforce: false, max_depth: 4, concurrency: 1, retries: 0)
      sent = [] of String
      run_discover("http://t/", [] of String, cfg) do |t|
        sent << t
        t == "/" ? html(%(<a href="/ok?q=1\r\nX-Injected: 1">q</a> <a href="/clean">ok</a>)) : notfound
      end
      sent.should contain("/clean")
      sent.should_not contain("/ok?q=1")
      sent.none? { |t| t.includes?('\r') || t.includes?('\n') }.should be_true
    end
  end

  # Issue #391 / DESIGN.md §7. Brute-force and calibration probes were authorised by their
  # DIRECTORY: one `allowed?` answer about the dir stood in for ~278 real requests under it,
  # and the path confine never applied to them at all.
  describe "probes are authorised per URL, not by their directory" do
    it "skips a wordlist entry an EXCLUDE denies while its directory is allowed" do
      # The issue's repro. `logout` is line 41 of the built-in wordlist, and an exclude on it
      # is the canonical "do not touch destructive endpoints" rule — silently ignored, because
      # the only question ever asked was about "http://t/".
      cfg = D::Config.new(spider: false, bruteforce: true, calibrate_probes: 2, concurrency: 1,
        retries: 0, confidence_floor: 0.4)
      sent = [] of String
      findings, _ = run_discover("http://t/", ["logout", "admin"], cfg,
        DenyExact.new(Set{"http://t/logout"})) do |t|
        sent << t
        t == "/logout" || t == "/admin" ? html("A REAL PAGE THAT WOULD BE REPORTED") : notfound
      end
      sent.should_not contain("/logout")
      # The control: the sibling probe under the very same directory DID go out, so this is a
      # verdict about the gate and not about a brute-forcer that never ran.
      sent.should contain("/admin")
      findings.map(&.url).should contain("http://t/admin")
      findings.map(&.url).should_not contain("http://t/logout")
    end

    it "skips the calibration probes when the scope allows the directory but not its children" do
      # process_calibrate builds "#{dir}#{bogus_name}" inside a WORKER at send time, so these
      # are the sends no enqueue-time gate can ever see — only the send chokepoint can.
      cfg = D::Config.new(spider: false, bruteforce: true, calibrate_probes: 3, concurrency: 1,
        retries: 0)
      gated = [] of String
      backend = RouteBackend.new(->(t : String) { gated << t; notfound })
      engine = D::Engine.new("http://t/", ["admin"], backend, cfg, AllowExact.new(Set{"http://t/"}))
      errors = 0_i64
      engine.run { |ev| errors = ev.progress.errors if ev.is_a?(D::DoneEvent) }
      gated.should be_empty
      # A refusal is a decision the operator asked for, not a failure — it must not inflate
      # the error count every surface renders.
      errors.should eq(0)

      open = [] of String
      run_discover("http://t/", ["admin"], cfg) do |t|
        open << t
        notfound
      end
      open.size.should eq(4) # control: 3 calibration probes + the one wordlist entry
    end

    it "keeps a traversal wordlist entry inside the seed's path confine" do
      # `bl.dir + cand` is re-parsed by Url.parse, whose normalize_path collapses "..", so
      # `../admin` under an /app/-confined run resolved to /admin. @confine_path lived only
      # inside bounded_url, which probes never reached.
      cfg = D::Config.new(spider: false, bruteforce: true, calibrate_probes: 2, concurrency: 1,
        retries: 0, confidence_floor: 0.4)
      sent = [] of String
      findings, _ = run_discover("http://t/app/", ["../admin", "inner"], cfg) do |t|
        sent << t
        t == "/admin" || t == "/app/inner" ? html("A REAL PAGE THAT WOULD BE REPORTED") : notfound
      end
      sent.should_not contain("/admin")
      sent.should contain("/app/inner") # control: an ordinary entry in the same list still probes
      findings.map(&.url).should_not contain("http://t/admin")
    end
  end

  # Issue #393. `enqueue_seed_only_calibration` used to be skipped whenever the origin root WAS
  # the seed's own brute-force directory, on the assumption that `enqueue_dir` had already
  # queued a Calibrate for it. But `enqueue_dir` goes through `bounded_url`, which applies the
  # path confine — and the confine refuses the origin root on a single-segment seed with no
  # trailing slash. So no baseline ever arrived, and robots.txt/sitemap.xml were fetched for
  # real and then parked forever.
  describe "the origin calibration that grades robots.txt/sitemap.xml" do
    # Every seed shape from the issue's table, including the three that already worked — the
    # bug was one shape out of four, so pinning only the broken one would not show that the fix
    # left the others alone.
    {"http://t/api", "http://t/api/", "http://t/", "http://t/a/b"}.each do |seed|
      it "records both well-known findings for a seed of #{seed}" do
        cfg = D::Config.new(spider: true, bruteforce: true, calibrate_probes: 2, concurrency: 2,
          retries: 0)
        fetched = [] of String
        findings, _ = run_discover(seed, [] of String, cfg) do |t|
          fetched << t
          case t
          when "/robots.txt"  then make(200, "User-agent: *\nDisallow: /admin\n", "text/plain")
          when "/sitemap.xml" then make(200, %(<?xml version="1.0"?><urlset><url><loc>http://t/x</loc></url></urlset>), "application/xml")
          else                     notfound
          end
        end
        # Both were always SENT; what the bug lost was the recording of their outcomes.
        fetched.count("/robots.txt").should eq(1)
        fetched.count("/sitemap.xml").should eq(1)
        urls = findings.map(&.url)
        urls.should contain("http://t/robots.txt")
        urls.should contain("http://t/sitemap.xml")
      end
    end

    it "still brute-forces the origin when it IS the seed's own directory" do
      # The regression guard for dropping the `unless root_dir == bf_dir` short-circuit: a
      # seed_only Calibrate never feeds enqueue_probes, so if it displaced the ordinary one
      # instead of deduping against it, brute-force would go silently dead at the origin.
      cfg = D::Config.new(spider: true, bruteforce: true, calibrate_probes: 2, concurrency: 1,
        retries: 0, confidence_floor: 0.4)
      findings, _ = run_discover("http://t/", ["admin"], cfg) do |t|
        t == "/admin" ? html("ADMIN CONTROL PANEL") : notfound
      end
      findings.select(&.source.bruteforced?).map(&.url).should contain("http://t/admin")
    end
  end

  # Review findings on the four fixes above.
  describe "the Layer-2 gate string" do
    it "asks the scope in the port-less form every other consumer uses" do
      # `Url.normalize` appends `:port` off the defaults, but gori's scope model has no port
      # dimension: `Scope.request_url` is "scheme://host/target" and the proxy splits the port
      # off before asking. So on :8080 discover asked about "http://t:8080/logout" while a rule
      # was written against "http://t/logout", and a host-qualified string/regex EXCLUDE — the
      # exact rule #391 is about — silently failed open.
      cfg = D::Config.new(spider: false, bruteforce: true, calibrate_probes: 2, concurrency: 1,
        retries: 0, confidence_floor: 0.4)
      sent = [] of String
      run_discover("http://t:8080/", ["logout", "admin"], cfg,
        DenyExact.new(Set{"http://t/logout"})) do |t|
        sent << t
        notfound
      end
      sent.should_not contain("/logout")
      sent.should contain("/admin") # control: the sibling probe on the same port still goes out
    end

    it "keeps the port on the crawled url and the finding" do
      # Only the gate question drops the port — the resource's own identity keeps it.
      cfg = D::Config.new(spider: true, bruteforce: false, concurrency: 1, retries: 0)
      findings, _ = run_discover("http://t:8080/", [] of String, cfg) do |t|
        t == "/" ? html(%(<a href="/kept">k</a>)) : html("an ordinary page body here")
      end
      findings.map(&.url).should contain("http://t:8080/kept")
    end
  end

  # A 429 (or a 503 naming `Retry-After`) is the origin talking about the CLIENT, not the
  # path: retried after the wait it asks for, run-wide, and never scored as an answer.
  describe "a rate-limited answer" do
    it "waits and re-sends instead of scoring it, so the words it hit are not lost" do
      cfg = D::Config.new(spider: false, bruteforce: true, calibrate_probes: 3, concurrency: 2,
        retries: 3, max_depth: 0, retry_pause: 1.millisecond)
      sent = 0
      backend = RouteBackend.new(->(t : String) do
        sent += 1
        if 8 <= sent <= 10
          make_h(429, "Too Many Requests", [{"Retry-After", "0"}])
        else
          t == "/admin" || t == "/backup" ? html("<h1>real #{t}</h1>") : notfound
        end
      end)
      engine = D::Engine.new("http://t/", %w[a b c admin d e backup f], backend, cfg)
      findings = [] of D::Finding
      errors = -1_i64
      engine.run do |ev|
        findings << ev.finding if ev.is_a?(D::FindingEvent)
        errors = ev.progress.errors if ev.is_a?(D::DoneEvent)
      end
      findings.map(&.url).sort!.should eq(["http://t/admin", "http://t/backup"])
      errors.should eq(0)
    end

    it "counts an answer still limited after the last retry as an error, never a finding" do
      cfg = D::Config.new(spider: false, bruteforce: true, calibrate_probes: 3, concurrency: 2,
        retries: 1, max_depth: 0, retry_pause: 1.millisecond)
      sent = 0
      backend = RouteBackend.new(->(_t : String) do
        sent += 1
        sent <= 3 ? notfound : make(429, "Too Many Requests")
      end)
      engine = D::Engine.new("http://t/", %w[a b c], backend, cfg)
      findings = [] of D::Finding
      errors = 0_i64
      engine.run do |ev|
        findings << ev.finding if ev.is_a?(D::FindingEvent)
        errors = ev.progress.errors if ev.is_a?(D::DoneEvent)
      end
      findings.should be_empty
      errors.should eq(3)
      engine.first_error.to_s.should contain("429")
    end

    it "ends a long Retry-After wait when the run is stopped" do
      cfg = D::Config.new(spider: false, bruteforce: true, calibrate_probes: 3, concurrency: 2,
        retries: 3, max_depth: 0)
      limited = Channel(Nil).new(1)
      backend = RouteBackend.new(->(_t : String) do
        select
        when limited.send(nil)
        else
        end
        make_h(429, "Too Many Requests", [{"Retry-After", "30"}])
      end)
      engine = D::Engine.new("http://t/", %w[a b c], backend, cfg)
      spawn do
        limited.receive
        engine.stop
      end
      t0 = Time.instant
      engine.run { }
      (Time.instant - t0).should be < 3.seconds
    end

    # A re-calibration that got NO answer (every bogus probe limited) describes nothing: adopted,
    # its empty status set made every later probe a miss, so the directory went silent for good.
    it "does not adopt a re-calibration that got no answer, and measures again" do
      cfg = D::Config.new(spider: false, bruteforce: true, calibrate_probes: 3, concurrency: 1,
        retries: 0, max_depth: 0, confidence_floor: 0.4)
      words = (1..30).map { |i| "w#{i}" } + %w[real]
      mode = :normal
      sent = 0
      recal_limited = 0
      findings, _ = run_discover("http://t/", words, cfg) do |t|
        sent += 1
        mode = :blocked if mode == :normal && sent > 6
        bogus = t.matches?(%r{\A/[0-9a-f]{16}\z})
        if mode == :blocked && bogus
          recal_limited += 1
          mode = :recovered if recal_limited == 3
          next make(429, "Too Many Requests")
        end
        next html("<h1>Request blocked</h1>") if mode == :blocked
        t == "/real" ? html("<h1>the real page</h1>") : notfound
      end
      findings.map(&.url).should contain("http://t/real")
    end
  end

  describe "the error count" do
    it "does not count the max-requests cap as an error on the crawl path" do
      # handle_probe already excluded CAP_ERROR; handle_crawl excluded nothing. With
      # max_requests set the orchestrator fills the @jobs buffer before any worker increments
      # @capped.sent, so every over-dispatched crawl came back CAP_ERROR and was counted —
      # `--max-requests 5` at default concurrency reported dozens of "errors" that were the
      # cap working as designed.
      # The frontier must hold more jobs than the cap at the moment of dispatch: `@jobs` is
      # buffered to `concurrency`, so the orchestrator pushes all three seed tasks (the seed
      # crawl + robots.txt + sitemap.xml) before any worker increments `@capped.sent`. The
      # third then comes back CAP_ERROR.
      cfg = D::Config.new(spider: true, bruteforce: false, max_requests: 2_i64,
        concurrency: 8, retries: 0)
      backend = RouteBackend.new(->(_t : String) { html("an ordinary page body here") })
      engine = D::Engine.new("http://t/", [] of String, backend, cfg)
      errors = 0_i64
      sent = 0_i64
      engine.run do |ev|
        if ev.is_a?(D::DoneEvent)
          errors = ev.progress.errors
          sent = ev.progress.sent
        end
      end
      sent.should eq(2)
      errors.should eq(0)
    end

    it "does not count a Layer-2 refusal as an error on the crawl path" do
      # Every Crawl/Fetch URL is asked twice — once at enqueue, once at send. In the TUI the
      # Scope object is shared live, so an EXCLUDE added mid-run turns queued crawls into
      # refusals at send; those are decisions the operator asked for, not failures.
      cfg = D::Config.new(spider: true, bruteforce: false, concurrency: 1, retries: 0)
      backend = RouteBackend.new(->(_t : String) { notfound })
      engine = D::Engine.new("http://t/", [] of String, backend, cfg, DenyAfterFirstAsk.new)
      errors = 0_i64
      engine.run { |ev| errors = ev.progress.errors if ev.is_a?(D::DoneEvent) }
      errors.should eq(0)
    end
  end

  it "refuses a probe candidate carrying an interior CR from a hostile wordlist" do
    # Wordlist.load strips only the ends of a line, so an interior lone CR survives into
    # `bl.dir + cand`. The wire seam would catch it, but only after the candidate had been
    # enqueued, retried and counted as an error — bounded_url refuses its equivalent, so the
    # probe gate does too.
    cfg = D::Config.new(spider: false, bruteforce: true, calibrate_probes: 1, concurrency: 1,
      retries: 0)
    sent = [] of String
    run_discover("http://t/", ["ad\rmin", "clean"], cfg) do |t|
      sent << t
      notfound
    end
    sent.should contain("/clean")
    sent.none?(&.includes?('\r')).should be_true
  end

  # #407: gori's scope model has no port dimension (Scope.request_url is "scheme://host/target"),
  # so every Layer-2 gate must ask the PORT-LESS url. The seed check, enqueue_well_known and
  # enqueue_seed_only_calibration used Url.normalize/origin, which append :port on a non-default
  # port — so a host-qualified string/regex include falsely denied the seed and an exclude failed
  # open. This records every url handed to the scope and proves none carries the port.
  it "asks the scope the port-less url for the seed and its derived paths (#407)" do
    asked = [] of String
    scope = RecordingScope.new(asked)
    cfg = D::Config.new(spider: true, bruteforce: false, retries: 0, max_depth: 1)
    # A non-default port on the seed — the exact case that regressed.
    engine = D::Engine.new("http://acme.test:8443/", [] of String, RouteBackend.new(->(_t : String) { notfound }), cfg, scope)
    engine.run { |_ev| }
    asked.should_not be_empty
    asked.select(&.includes?("8443")).should eq([] of String) # never the port-bearing form
    asked.all?(&.starts_with?("http://acme.test/")).should be_true
  end

  # Calibration is the only task that fans out into many sends, so `worker_loop`'s stop check
  # — which runs once per RECEIVED task — did not cover it: a worker already inside the batch
  # kept firing every remaining bogus probe after `stop`. At the shipped defaults that is
  # 20 workers x 3 probes x (1 + 1 retry) reaching a third party AFTER the operator stopped.
  it "stops firing calibration probes as soon as the run is stopped" do
    cfg = D::Config.new(spider: false, bruteforce: true, calibrate_probes: 8, concurrency: 1,
      retries: 0)
    bogus = 0
    engine = uninitialized D::Engine
    backend = RouteBackend.new(->(t : String) do
      # The calibrator's bogus paths are a 16-hex name at the directory root.
      if t.matches?(/\A\/[0-9a-f]{16}\z/)
        bogus += 1
        engine.stop # the operator presses stop during the first probe of the batch
      end
      notfound
    end)
    engine = D::Engine.new("http://t/", ["admin", "secret"], backend, cfg, D::OpenScope.new)
    engine.run { }

    # One probe was in flight when stop was requested; the remaining seven must not go out.
    bogus.should eq(1)
  end

  # A directory's bogus probes go out together, so its sweep waits one round trip for the
  # baseline rather than K — and through the worker pool, so never above `concurrency`.
  {3, 2}.each do |conc|
    it "sends a directory's calibration probes in parallel, never above concurrency #{conc}" do
      cfg = D::Config.new(spider: false, bruteforce: true, calibrate_probes: 3, concurrency: conc,
        retries: 0)
      inflight = 0
      peak = 0
      backend = RouteBackend.new(->(t : String) do
        if t.matches?(/\A\/[0-9a-f]{16}\z/)
          inflight += 1
          peak = {peak, inflight}.max
          sleep 5.milliseconds
          inflight -= 1
        end
        notfound
      end)
      D::Engine.new("http://t/", [] of String, backend, cfg, D::OpenScope.new).run { }
      peak.should eq(conc)
    end
  end

  # Stop is terminal. A pause (or resume) pressed after ^X but before the orchestrator saw the
  # stop used to overwrite the state: the run parked "paused" forever instead of ending.
  it "ends a stopped run even when pause and resume are pressed after the stop" do
    cfg = D::Config.new(spider: true, bruteforce: false, concurrency: 1, retries: 0)
    engine = uninitialized D::Engine
    backend = RouteBackend.new(->(t : String) do
      if t == "/"
        engine.stop
        engine.pause
        engine.resume
        engine.pause
      end
      html(%(<a href="/a">a</a><a href="/b">b</a>))
    end)
    engine = D::Engine.new("http://t/", [] of String, backend, cfg, D::OpenScope.new)
    done = Channel(Bool).new(1)
    spawn do
      stopped = false
      engine.run { |ev| stopped = ev.stopped if ev.is_a?(D::DoneEvent) }
      done.send(stopped)
    end
    select
    when stopped = done.receive then stopped.should be_true
    when timeout(5.seconds) then fail "a stop followed by pause/resume never ended the run"
    end
  end
  # ── what a brute-force HIT's body says ─────────────────────────────────────────────────
  #
  # Only Crawl/Fetch outcomes used to carry links, so a wordlist hit was a dead end: the sweep
  # could find `swagger.json`, report it, and learn nothing from the one document on the
  # target that enumerates every route it serves.
  describe "links a brute-force hit names" do
    it "follows the endpoints a discovered API document lists" do
      cfg = D::Config.new(spider: true, bruteforce: true, max_depth: 3, concurrency: 2,
        retries: 0, calibrate_probes: 2)
      sent = [] of String
      findings, _ = run_discover("http://t/", %w[swagger.json], cfg) do |t|
        sent << t
        case t
        when "/"               then html("<h1>hi</h1>")
        when "/swagger.json"   then make(200, %({"paths":{"/api/v2/orders":{},"/api/v2/refunds":{}}}), "application/json")
        when "/api/v2/orders"  then make(200, "[]", "application/json")
        when "/api/v2/refunds" then make(200, "[]", "application/json")
        else                        notfound
        end
      end
      sent.should contain("/api/v2/orders")
      sent.should contain("/api/v2/refunds")
      findings.map(&.url).should contain("http://t/api/v2/orders")
    end

    # An autoindex is the other high-yield hit: the directory's real contents, declared, which
    # no wordlist would have guessed.
    it "follows the entries an autoindex page lists" do
      cfg = D::Config.new(spider: true, bruteforce: true, max_depth: 3, concurrency: 2,
        retries: 0, calibrate_probes: 2)
      sent = [] of String
      run_discover("http://t/", %w[backup], cfg) do |t|
        sent << t
        case t
        when "/"       then html("<h1>hi</h1>")
        when "/backup" then html(%(<a href="/backup/2026-09-01.sql">dump</a>))
        else                notfound
        end
      end
      sent.should contain("/backup/2026-09-01.sql")
    end

    # The saving that makes reading a probe body affordable: the ~315 per directory that MISS
    # are never scanned at all, so a soft-404 page quoting a path costs nothing.
    it "does not read the body of a probe that missed its baseline" do
      cfg = D::Config.new(spider: false, bruteforce: true, concurrency: 1, retries: 0,
        calibrate_probes: 2)
      sent = [] of String
      run_discover("http://t/", %w[admin], cfg) do |t|
        sent << t
        # Every unknown path — the bogus calibration probes AND `/admin` — gets the SAME soft
        # 404, so `/admin` is a miss. The page quotes an endpoint; nothing may follow it.
        make(404, %(<a href="/api/hidden">not found</a>))
      end
      sent.should_not contain("/api/hidden")
    end
  end

  # ── links a response declares in its HEADERS ───────────────────────────────────────────
  describe "header-borne link sources" do
    it "follows an RFC 8288 Link target" do
      cfg = D::Config.new(spider: true, bruteforce: false, max_depth: 3, concurrency: 2, retries: 0)
      sent = [] of String
      findings, _ = run_discover("http://t/", [] of String, cfg) do |t|
        sent << t
        case t
        when "/"       then make_h(200, "no links in this body", [{"Link", %(</page/2>; rel="next")}])
        when "/page/2" then html("page two")
        else                notfound
        end
      end
      sent.should contain("/page/2")
      findings.map(&.url).should contain("http://t/page/2")
    end

    it "follows Content-Location and the Refresh header" do
      cfg = D::Config.new(spider: true, bruteforce: false, max_depth: 3, concurrency: 2, retries: 0)
      sent = [] of String
      run_discover("http://t/", [] of String, cfg) do |t|
        sent << t
        case t
        when "/" then make_h(200, "body", [{"Content-Location", "/canonical"}, {"Refresh", "5; url=/lobby"}])
        else          html("ok")
        end
      end
      sent.should contain("/canonical")
      sent.should contain("/lobby")
    end

    # A cookie scoped to a subtree is the application saying where it is mounted — a real
    # source of an UNLINKED directory, which is the whole point of this engine.
    it "crawls a subtree a Set-Cookie scopes itself to" do
      cfg = D::Config.new(spider: true, bruteforce: false, max_depth: 3, concurrency: 2, retries: 0)
      sent = [] of String
      run_discover("http://t/", [] of String, cfg) do |t|
        sent << t
        case t
        when "/"      then make_h(200, "body", [{"Set-Cookie", "sid=abc; Path=/admin; HttpOnly"}])
        when "/admin" then html("the admin app")
        else               notfound
        end
      end
      sent.should contain("/admin")
    end

    # …but it is a HINT, not a link: nothing said a document lives there, so it enters as
    # INFERRED and has to answer for itself before it earns a ~315-request sweep of its
    # directory. Same rule a script literal goes through.
    it "does not sweep a cookie-scoped subtree that answers nothing" do
      cfg = D::Config.new(spider: true, bruteforce: true, max_depth: 3, concurrency: 2,
        retries: 0, calibrate_probes: 2)
      sent = [] of String
      run_discover("http://t/", %w[secret], cfg) do |t|
        sent << t
        case t
        when "/" then make_h(200, "body", [{"Set-Cookie", "sid=abc; Path=/ghost"}])
        else          notfound
        end
      end
      sent.should contain("/ghost")
      sent.should_not contain("/ghost/secret")
    end
  end

  # 405 is a crawler's blind spot by construction: a form target, a JSON API that only takes
  # POST and a WebDAV collection are each reached by GET exactly once, answer 405, and used to
  # be dropped on the floor — while being the endpoints most worth testing.
  it "records a 405 as proof the path exists" do
    cfg = D::Config.new(spider: true, bruteforce: false, max_depth: 3, concurrency: 2, retries: 0)
    findings, _ = run_discover("http://t/", [] of String, cfg) do |t|
      case t
      when "/"           then html(%(<form action="/api/orders" method="post"></form>))
      when "/api/orders" then make(405, "method not allowed", "application/json")
      else                    notfound
      end
    end
    f = findings.find { |x| x.url == "http://t/api/orders" }
    f.should_not be_nil
    f.not_nil!.status.should eq(405)
  end

  # ── binary assets ──────────────────────────────────────────────────────────────────────
  #
  # A page names dozens of them; each costs a real request and a full body download for bytes
  # `text_like?` then refuses to scan, and each used to spend a `max_pages` slot too.
  describe "linked binary assets" do
    it "does not request them, and says how many it skipped" do
      cfg = D::Config.new(spider: true, bruteforce: false, max_depth: 3, concurrency: 2, retries: 0)
      sent = [] of String
      findings, stats = run_discover("http://t/", [] of String, cfg) do |t|
        sent << t
        case t
        when "/" then html(%(<img src="/img/a.jpg"><img src="/img/b.png">) \
                           %(<link href="/css/app.css"><a href="/about">a</a>))
        else html("ok")
        end
      end
      sent.should_not contain("/img/a.jpg")
      sent.should_not contain("/img/b.png")
      stats.assets_skipped.should eq(2)
      # Everything whose body can be read is still fetched — the predicate is narrow on purpose.
      sent.should contain("/css/app.css")
      sent.should contain("/about")
      findings.map(&.url).should_not contain("http://t/img/a.jpg")
    end

    it "requests them when the operator asks for them" do
      cfg = D::Config.new(spider: true, bruteforce: false, max_depth: 3, concurrency: 2, retries: 0,
        crawl_assets: true)
      sent = [] of String
      _, stats = run_discover("http://t/", [] of String, cfg) do |t|
        sent << t
        t == "/" ? html(%(<img src="/img/a.jpg">)) : make(200, "\u{89}PNG", "image/png")
      end
      sent.should contain("/img/a.jpg")
      stats.assets_skipped.should eq(0)
    end

    # What must NOT be lost: the asset's directory. `/uploads/` is swept because
    # `/uploads/photo.jpg` was linked, exactly as it was before the skip existed.
    it "still sweeps the directory an unfetched asset lives in" do
      cfg = D::Config.new(spider: true, bruteforce: true, max_depth: 3, concurrency: 2,
        retries: 0, calibrate_probes: 2)
      sent = [] of String
      run_discover("http://t/", %w[secret], cfg) do |t|
        sent << t
        t == "/" ? html(%(<img src="/uploads/photo.jpg">)) : notfound
      end
      sent.should_not contain("/uploads/photo.jpg")
      sent.should contain("/uploads/secret")
    end
  end

  # WELL_KNOWN and `wordlists/paths.txt` overlap on purpose, and without `@seen` registration
  # the origin's own directory sweep re-requested every overlapping document: a second GET,
  # judged against a soft-404 baseline, for a body the run had already fetched and read.
  it "does not re-probe a well-known document its own wordlist also names" do
    cfg = D::Config.new(spider: true, bruteforce: true, max_depth: 2, concurrency: 2,
      retries: 0, calibrate_probes: 2)
    sent = [] of String
    run_discover("http://t/", %w[robots.txt openapi.json admin], cfg) do |t|
      sent << t
      case t
      when "/" then html("<h1>hi</h1>")
      else          notfound
      end
    end
    sent.count("/robots.txt").should eq(1)
    sent.count("/openapi.json").should eq(1)
    # The wordlist itself still runs — only the duplicate is gone.
    sent.should contain("/admin")
  end

  # `admin.php` + `--extensions php` is `admin.php.php`, which no server routes: one wasted
  # request per such word per directory, and a third of the built-in list is dotted names.
  describe "extensions appended to an already-dotted word" do
    it "skips the extension the word already carries" do
      cfg = D::Config.new(spider: false, bruteforce: true, concurrency: 2, retries: 0,
        calibrate_probes: 2, extensions: ["php"])
      sent = [] of String
      run_discover("http://t/", %w[admin.php], cfg) do |t|
        sent << t
        notfound
      end
      sent.should contain("/admin.php")
      sent.should_not contain("/admin.php.php")
    end

    # …and only that one. `admin.php.bak` is the canonical editor/deploy backup and one of the
    # highest-yield candidates there is, so a rule phrased as "no extensions on dotted words"
    # would delete the reason extensions exist.
    it "still appends a DIFFERENT extension to a dotted word" do
      cfg = D::Config.new(spider: false, bruteforce: true, concurrency: 2, retries: 0,
        calibrate_probes: 2, extensions: ["bak"])
      sent = [] of String
      run_discover("http://t/", %w[admin.php], cfg) do |t|
        sent << t
        notfound
      end
      sent.should contain("/admin.php.bak")
    end

    it "matches the word's extension case-insensitively" do
      cfg = D::Config.new(spider: false, bruteforce: true, concurrency: 2, retries: 0,
        calibrate_probes: 2, extensions: ["PHP"])
      sent = [] of String
      run_discover("http://t/", %w[Admin.Php], cfg) do |t|
        sent << t
        notfound
      end
      sent.should_not contain("/Admin.Php.PHP")
    end
  end
end

# #1601 — the project request budget is asked once per wire send, after the run's own pacing,
# and a spent budget is permanent: never retried, and named as the run's error.
private class SpentBudgetScope < D::OpenScope
  getter asked = 0

  def admit : String?
    @asked += 1
    Gori::Outbound::BUDGET_SPENT_ERROR
  end
end

describe "Gori::Discover::Engine project budget" do
  it "sends nothing past a spent budget and does not retry it" do
    asked = [0, 3].map do |retries|
      cfg = D::Config.new(spider: true, bruteforce: false, max_depth: 1, concurrency: 1,
        retries: retries, retry_pause: 1.millisecond)
      fetched = 0
      backend = RouteBackend.new(->(_t : String) { fetched += 1; make(200, "page") })
      scope = SpentBudgetScope.new
      _, messages = terminal_of(D::Engine.new("http://t/", [] of String, backend, cfg, scope))
      fetched.should eq(0)
      messages.join.should contain(Gori::Outbound::BUDGET_SPENT_ERROR)
      scope.asked
    end
    asked[1].should eq(asked[0]) # no send was retried
  end
end

private class CountingBudgetScope < D::OpenScope
  getter asked = 0
  getter refunded = 0

  def initialize(@yields = false)
  end

  def admit : String?
    @asked += 1
    sleep 1.millisecond if @yields # a lease is a writer task: other workers run meanwhile
    nil
  end

  def refund(n : Int32) : Nil
    @refunded += n
  end
end

describe "Gori::Discover::Engine project budget under --max-requests" do
  it "takes no budget slot for a send its own cap refuses" do
    cfg = D::Config.new(spider: false, bruteforce: true, max_requests: 5_i64, calibrate_probes: 2,
      concurrency: 4, retries: 0)
    scope = CountingBudgetScope.new
    words = (1..50).map { |i| "path#{i}" }
    terminal_of(D::Engine.new("http://t/", words, RouteBackend.new(->(_t : String) { notfound }), cfg, scope))
    scope.asked.should eq(5)
  end

  it "hands back a slot whose send the cap refused while it waited" do
    cfg = D::Config.new(spider: false, bruteforce: true, max_requests: 5_i64, calibrate_probes: 2,
      concurrency: 4, retries: 0)
    scope = CountingBudgetScope.new(yields: true)
    words = (1..50).map { |i| "path#{i}" }
    terminal_of(D::Engine.new("http://t/", words, RouteBackend.new(->(_t : String) { notfound }), cfg, scope))
    (scope.asked - scope.refunded).should eq(5)
  end
end

describe "Discover::Engine — the seed's own answer" do
  it "reports the seed's status, and a sentence when it was not 2xx" do
    {404 => "no page to start from", 500 => "no page to start from",
     401 => "needs a session header", 403 => "needs a session header"}.each do |status, says|
      cfg = D::Config.new(spider: true, bruteforce: false, concurrency: 1, retries: 0)
      backend = RouteBackend.new(->(t : String) { t == "/app/" ? make(status, "x") : notfound })
      done = nil.as(D::DoneEvent?)
      D::Engine.new("http://t/app/", [] of String, backend, cfg).run { |ev| done = ev if ev.is_a?(D::DoneEvent) }
      stats = done.not_nil!.stats
      stats.seed_status.should eq(status)
      stats.seed_note.not_nil!.should contain(says)
    end
  end

  it "names where a redirecting seed went, and says nothing about a 200 seed" do
    cfg = D::Config.new(spider: true, bruteforce: false, concurrency: 1, retries: 0)
    backend = RouteBackend.new(->(t : String) do
      case t
      when "/app/"  then make(302, "", location: "/login")
      when "/login" then html("<html>login</html>")
      else               notfound
      end
    end)
    done = nil.as(D::DoneEvent?)
    D::Engine.new("http://t/app/", [] of String, backend, cfg).run { |ev| done = ev if ev.is_a?(D::DoneEvent) }
    done.not_nil!.stats.seed_note.not_nil!.should contain("302 → /login")

    ok = RouteBackend.new(->(t : String) { t == "/" ? html("<html>hi</html>") : notfound })
    done = nil
    D::Engine.new("http://t/", [] of String, ok, cfg).run { |ev| done = ev if ev.is_a?(D::DoneEvent) }
    done.not_nil!.stats.seed_status.should eq(200)
    done.not_nil!.stats.seed_note.should be_nil
  end
end
