require "../spec_helper"
require "file_utils"
require "../support/memory_backend"

include Gori::Tui

# The status strip's spinner / ✓ / ✗ rides the KIND a producer passed to `status(message, kind)`,
# not a prefix of the message text (see `Runner#format_status_message`). `Runner.new` owns a
# terminal, so the rule is pinned through the pure class method the instance defers to.
describe "Runner.decorate_status" do
  spinner = "⣾"

  it "decorates the message the kind was set with" do
    Runner.decorate_status("fuzzer error: boom", {"fuzzer error: boom", :error}, spinner).should eq("✗ fuzzer error: boom")
    Runner.decorate_status("sent → 200 in 12ms", {"sent → 200 in 12ms", :done}, spinner).should eq("✓ sent → 200 in 12ms")
    Runner.decorate_status("stopping…", {"stopping…", :busy}, spinner).should eq("⣾ stopping…")
  end

  it "leaves a toast that never named a kind plain, even after a kinded one" do
    # 239 sites write `@toast = …` directly. The kind is keyed to its own message, so the
    # next plain toast does not inherit the previous glyph.
    kinded = {"fuzzer error: boom", :error}
    Runner.decorate_status("screen refreshed", kinded, spinner).should eq("screen refreshed")
    Runner.decorate_status("screen refreshed", nil, spinner).should eq("screen refreshed")
  end

  it "does not depend on the wording — a translated error still earns its mark" do
    Runner.decorate_status("퍼저 오류: boom", {"퍼저 오류: boom", :error}, spinner).should eq("✗ 퍼저 오류: boom")
  end

  it "treats an unknown kind as plain rather than raising on the render path" do
    Runner.decorate_status("x", {"x", :sparkly}, spinner).should eq("x")
  end
end

# A request Intercept holds while another tab is up makes the client look hung; the first one
# is toasted once, and not again until the operator has opened Intercept or turned it off —
# a queue an agent empties and refills must not toast on every refill.
describe "Runner.first_hold?" do
  it "fires once for a hold, off the Intercept tab only" do
    Runner.first_hold?(false, 1, :history).should be_true
    Runner.first_hold?(false, 2, :fuzzer).should be_true  # two in one tick: still one toast
    Runner.first_hold?(true, 1, :history).should be_false # already said; a refill is not news
    Runner.first_hold?(false, 1, :intercept).should be_false
    Runner.first_hold?(false, 0, :history).should be_false
    src = File.read("src/gori/tui/runner.cr")
    src.should contain("@hold_announced = false if @active_tab == :intercept || !@session.interceptor.enabled?")
  end

  it "names the first held message and fits 80×24's 59 columns" do
    Runner.first_hold_toast(Gori::Interceptor::Kind::Request)
      .should eq("intercept holding a request (go to Intercept to forward)")
    Gori::Interceptor::Kind.values.each do |kind|
      Runner.first_hold_toast(kind).size.should be <= 59
    end
  end
end

# A bare `@toast =` never stamped `@toast_at`, so the greeting bubble hid it for 8 s (L#1).
# `status_line` now stamps a toast it has not drawn before.
describe "Runner.toast_stamp" do
  t0 = Time.instant
  t1 = t0 + 1.second

  it "stamps a toast the row has not seen" do
    Runner.toast_stamp("port 8070 in use", nil, nil, t1).should eq(t1)
    Runner.toast_stamp("new", "old", t0, t1).should eq(t1)
  end

  it "keeps the stamp of a toast it already drew, or one `status` stamped" do
    msg = "imported 3 flows"
    Runner.toast_stamp(msg, msg, t0, t1).should eq(t0)
  end

  it "leaves the stamp alone when there is no toast" do
    Runner.toast_stamp(nil, "old", t0, t1).should eq(t0)
  end
end

# A capture that did not start names its cause; the lock FILE failing is not another window (W#9).
describe "Runner.bind_error_line" do
  it "blames permissions, not a phantom instance, when the lock file could not be created" do
    line = Runner.bind_error_line("Permission denied", false, true, "/p/demo")
    line.should start_with("capture OFF — cannot create the capture lock")
    line.should contain("/p/demo")
    line.should_not contain("take over")
    # A long project path is the detail 80×24 drops, never the outcome.
    long = Runner.bind_error_line("Permission denied", false, true, "/Users/someone/Projects/#{"x" * 40}")
    Chrome.fit_hints(long, 59).should eq("capture OFF — cannot create the capture lock …")
  end

  it "names the file to remove when something else sits in the lock file's place" do
    line = Runner.bind_error_line("cannot use /p/x.db.capture.lock: not a regular file (symlink)",
      false, true, "/p", "remove /p/x.db.capture.lock")
    line.should contain("· remove /p/x.db.capture.lock")
    line.should_not contain("write permission")
  end

  it "keeps the view-only and port wording for the other two causes" do
    Runner.bind_error_line("another gori instance already holds this database's capture lock", false, false, "/p")
      .should start_with("view-only — ")
    Runner.bind_error_line("Address in use", true, false, "/p").should contain("set a free port")
  end
end

# A toast that points a client at the proxy says when nothing answers there, and offers `c`
# only for a proxy this window can start.
describe "Runner.capture_off_note" do
  endpoint = ->(listening : Bool, peer : Bool) do
    Gori::Session::CaptureEndpoint.new("127.0.0.1", 8070, listening, "/ca/root.crt.pem", peer: peer)
  end

  it "adds nothing while the proxy is listening" do
    Runner.capture_off_note(endpoint.call(true, false)).should eq("")
    Runner.capture_off_note(endpoint.call(true, true)).should eq("")
  end

  it "offers c for this window's own capture, and not for another instance's" do
    Runner.capture_off_note(endpoint.call(false, false)).should contain("start it with c")
    Runner.capture_off_note(endpoint.call(false, false).copy_with(foreign: true)).should contain("another user's")
    peer = Runner.capture_off_note(endpoint.call(false, true))
    peer.should contain("the gori that holds this project")
    peer.should_not contain("with c")
  end
end

describe "Runner.check_browser_target" do
  it "rejects a stopped or moved peer and a replacement CA even at the same path" do
    root = File.tempname("gori-browser-check")
    begin
      own = Gori::Proxy::Tls::CertAuthority.load_or_create(File.join(root, "own"))
      other = Gori::Proxy::Tls::CertAuthority.load_or_create(File.join(root, "other"))
      peer = Gori::Session::CaptureEndpoint.new("127.0.0.1", 8071, true, other.ca_cert_path, peer: true)
      pin = other.spki_sha256_base64
      Runner.check_browser_target(peer, peer, pin, own)
      expect_raises(Gori::Error, /proxy stopped/) do
        Runner.check_browser_target(peer, peer.copy_with(listening: false), pin, own)
      end
      [peer.copy_with(port: 8072), peer.copy_with(host: "::1"), peer.copy_with(peer: false)].each do |changed|
        expect_raises(Gori::Error, /changed/) { Runner.check_browser_target(peer, changed, pin, own) }
      end
      File.copy(own.ca_cert_path, peer.ca_cert_path)
      expect_raises(Gori::Error, /changed/) { Runner.check_browser_target(peer, peer, pin, own) }
    ensure
      FileUtils.rm_rf(root)
    end
  end
end

describe "Runner.browser_proxy_problem" do
  it "only offers a local restart for a local listener and accepts either live proxy" do
    own = Gori::Session::CaptureEndpoint.new("127.0.0.1", 8070, false, "/ca/root.crt.pem", peer: false)
    peer = own.copy_with(peer: true)
    Runner.browser_proxy_problem(own).not_nil!.should contain("start capture with c")
    Runner.browser_proxy_problem(peer).not_nil!.should contain("other gori")
    Runner.browser_proxy_problem(own.copy_with(foreign: true)).not_nil!.should contain("another user's")
    Runner.browser_proxy_problem(own.copy_with(listening: true)).should be_nil
    Runner.browser_proxy_problem(peer.copy_with(listening: true)).should be_nil
  end
end

# The top bar's address. A view-only window is told apart by the word: its chip would otherwise
# read exactly like the holder's, with a click it refuses.
describe "Runner.listen_label" do
  it "marks a proxy another gori holds, and only that one" do
    own = Gori::Session::CaptureEndpoint.new("127.0.0.1", 8070, true, "/ca/root.crt.pem", peer: false)
    peer = Gori::Session::CaptureEndpoint.new("127.0.0.1", 60_100, true, "/ca/root.crt.pem", peer: true)
    Runner.listen_label(own).should eq("localhost:8070")
    Runner.listen_label(peer).should eq("localhost:60100 · view")
  end
end

# `--ca-dir` is per process, so the capture a view-only window points a browser at may sign
# with a CA this window never loaded. Pinning this window's CA there fails every handshake.
describe "Runner.ca_spki" do
  it "pins the certificate another instance published, and this session's own otherwise" do
    root = File.tempname("gori-ca-spki")
    begin
      own = Gori::Proxy::Tls::CertAuthority.load_or_create(File.join(root, "own"))
      other = Gori::Proxy::Tls::CertAuthority.load_or_create(File.join(root, "other"))
      other.spki_sha256_base64.should_not eq(own.spki_sha256_base64)
      mine = Gori::Session::CaptureEndpoint.new("127.0.0.1", 8070, true, own.ca_cert_path, peer: false)
      theirs = Gori::Session::CaptureEndpoint.new("127.0.0.1", 8071, true, other.ca_cert_path, peer: true)
      Runner.ca_spki(mine, own).should eq(own.spki_sha256_base64)
      Runner.ca_spki(theirs, own).should eq(other.spki_sha256_base64)
    ensure
      FileUtils.rm_rf(root)
    end
  end
end

describe "Runner.orphaned_line" do
  it "says how many in-flight flows the last session left, cause first" do
    Runner.orphaned_line(5).should start_with("5 flows left incomplete by the last session")
    Runner.orphaned_line(1).should start_with("1 flow left incomplete by the last session")
    # 80×24's 59 toast columns keep the outcome; the cause is the segment that drops.
    Chrome.fit_hints(Runner.orphaned_line(9999), 59).should eq("9999 flows left incomplete by the last session …")
  end
end

describe "Runner.over_retention_line" do
  it "says how many flows the sweep will take, outcome first, and how to keep them" do
    line = Runner.over_retention_line(402_000_i64, 100_000)
    line.should start_with("402000 old flows will be deleted as capture runs")
    line.should contain("newest 100000")
    line.should contain("reopen") # the cap is read at open only
    Runner.over_retention_line(1_i64, 3).should start_with("1 old flow will be deleted")
    # 80×24's 59 toast columns keep the outcome even at seven digits.
    Chrome.fit_hints(Runner.over_retention_line(9_999_999_i64, 100_000), 59)
      .should eq("9999999 old flows will be deleted as capture runs …")
  end
end

# The import's warning rode AFTER ` · path`, so `fit_hints` dropped it with the path and a
# duplicate import read exactly like the first (W#1).
describe "Runner.import_done_line" do
  dup = "50 flows are already in this project from an earlier import of a file named \"s.har\""

  it "keeps a warning ahead of the path, so the row's segment cut leaves it" do
    msg, warned = Runner.import_done_line(Gori::Import::Result.new(50, notes: [dup]), "HAR", "/tmp/s.har", false)
    warned.should be_true
    msg.should eq("imported 50 flows from HAR — #{dup} · /tmp/s.har")
    Chrome.fit_hints(msg, 59).should start_with("imported 50 flows from HAR — 50 flows are already")
  end

  it "names a partial write first too" do
    msg, warned = Runner.import_done_line(Gori::Import::Result.new(8, attempted: 10), "HAR", "/tmp/s.har", false)
    warned.should be_true
    msg.should start_with("imported 8 flows from HAR — 2 of 10 did NOT commit")
  end

  it "is a plain success line, with no ring push, when there is nothing to warn about" do
    Runner.import_done_line(Gori::Import::Result.new(3), "HAR", "/tmp/s.har", false)
      .should eq({"imported 3 flows from HAR · /tmp/s.har", false})
  end

  # The strip puts "✓ " ahead of the message, so the budget is two cells short of the row's.
  it "says the flows are hidden inside an 80-column row, and by which view where there is room" do
    note = Runner.hidden_import_segments("v:history+repeater", "v")
    note.should eq(" · hidden in History · by v:history+repeater · v there picks All")
    msg, _ = Runner.import_done_line(Gori::Import::Result.new(500), "OpenAPI", "/tmp/s.yaml", false, note)
    msg.should eq("imported 500 flows from OpenAPI#{note} · /tmp/s.yaml")
    Chrome.fit_hints("✓ #{msg}", 59).should eq("✓ imported 500 flows from OpenAPI · hidden in History …")
    Chrome.fit_hints("✓ #{msg}", 110).should contain("v there picks All")
  end
end

# While the strip's `/` bar takes keys its letters type, so the footer must not keep
# advertising `e rename · t mark · f find` (L#6). runner_spec exercises the transition.
describe "the sub-tab strip footer while its filter is being typed" do
  it "fits the 80×24 row and names only what the bar answers" do
    row = NavigationHints.filter
    row.width.should be <= 59
    backend = MemoryBackend.new(59, 1)
    row.draw(Screen.new(backend), 0, 0, 59)
    backend.row(0).strip.should eq("Tab:Complete  Enter:Apply  Esc:Clear")
  end
end

# A dead upstream proxy is said once (`Runner#drain_unreachable_upstreams`): the status row
# keeps the address, the notification names the setting that chose it.
describe "Runner.upstream_down_toast" do
  it "puts the verdict inside 80×24's 59 columns with its ✗, so a clip cuts the host" do
    toast = Runner.upstream_down_toast("upstream HTTPS proxy proxy.corp.example.com:8080")
    toast.should eq("unreachable: upstream HTTPS proxy proxy.corp.example.com:8080")
    # A long host overflows the row; Screen#text clips the end to 58 columns plus `…`.
    Screen.display_width("✗ " + toast).should be > 59
    ("✗ " + toast)[0, 58].should contain("unreachable")
    Runner.upstream_down_note("upstream HTTP proxy 127.0.0.1:3128 (network.upstream_proxy)")
      .should start_with("upstream HTTP proxy 127.0.0.1:3128 (network.upstream_proxy) is unreachable")
  end
end

# A proxy that alternates answering and failing is named at most once per
# UPSTREAM_RESAY_AFTER, and one that stays down is named once.
describe "Runner.upstream_news" do
  label = "upstream HTTP proxy 127.0.0.1:3128"
  down_at = ->(t : Time::Instant) { Gori::Proxy::Upstream::Unreachable.new("via", t) }

  it "names a flaky proxy again only after the interval" do
    t0 = Time.instant
    down = {label => down_at.call(t0)}
    said = {} of String => Time::Instant
    Runner.upstream_news(down, said, t0).keys.should eq([label])
    # It answers, then fails again a second later: not news.
    down.clear
    Runner.upstream_news(down, said, t0 + 1.second).should be_empty
    down[label] = down_at.call(t0 + 2.seconds)
    Runner.upstream_news(down, said, t0 + 2.seconds).should be_empty
    # Still failing past the interval: still quiet.
    down[label] = down_at.call(t0 + 6.minutes)
    Runner.upstream_news(down, said, t0 + 6.minutes).should be_empty
    # It answers, and fails again after the interval: news.
    down.clear
    Runner.upstream_news(down, said, t0 + 7.minutes).should be_empty
    down[label] = down_at.call(t0 + 8.minutes)
    Runner.upstream_news(down, said, t0 + 8.minutes).keys.should eq([label])
  end

  # A proxy since removed from the settings is never dialled again, so nothing takes its entry
  # out; left there it keeps the dial path's empty short-circuit off for good.
  it "drops a said entry nothing has failed on for the interval" do
    t0 = Time.instant
    down = {label => down_at.call(t0)}
    said = {} of String => Time::Instant
    Runner.upstream_news(down, said, t0)
    Runner.upstream_news(down, said, t0 + 1.minute)
    down.has_key?(label).should be_true
    Runner.upstream_news(down, said, t0 + Runner::UPSTREAM_RESAY_AFTER)
    down.should be_empty
  end
end
