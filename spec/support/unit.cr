require "spec"
require "file_utils"

# Spec reads CRYSTAL_WORKERS and can run fibers in parallel even without
# -Dpreview_mt. Match the application's single scheduler in each test
# process, including when a developer runs a cached spec binary directly.
{% if Fiber.has_constant?(:ExecutionContext) %}
  Fiber::ExecutionContext.default.resize(1)
{% end %}

# Isolate the whole suite from the developer's real ~/.gori. Paths.home_dir falls
# back to ~/.gori unless GORI_HOME is set, and Settings is a process-wide singleton;
# without this, a spec that calls Settings.load / Paths.* would read and write the
# real home, and two parallel `crystal spec` runs (e.g. AI agents in sibling
# worktrees) could stomp each other. Set once, before src/gori is required, so any
# load-time path resolution already sees the temp home. Individual specs that still
# save/restore ENV["GORI_HOME"] per-example keep working (redundant but harmless).
GORI_TEST_HOME = File.tempname("gori-spec-home")
Dir.mkdir_p(GORI_TEST_HOME)
ENV["GORI_HOME"] = GORI_TEST_HOME

# Keep the suite deterministic now that an empty gori upstream intentionally adopts the
# conventional process proxy variables. Individual examples that exercise that fallback set
# them explicitly and restore the caller's environment around the example.
["HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY",
 "http_proxy", "https_proxy", "all_proxy", "no_proxy"].each { |key| ENV.delete(key) }
# …and the markers a `gori run shell` exports (#1238), so a suite started inside one reads the
# same environment as anywhere else. `GORI_PROJECT` too: a script's pin exported in the
# developer's shell would re-aim every `gori run` default and `--request` run a spec drives.
ENV.keys.each { |key| ENV.delete(key) if key == "GORI_SHELL" || key == "GORI_PROXY" || key == "GORI_PROJECT" || key.starts_with?("GORI_SHELL_ORIG_") }

require "../../src/gori/linux_link"

Spec.after_suite { FileUtils.rm_rf(GORI_TEST_HOME) }

# A hung example is not a failure, it is a suite that never ends: a bare `channel.receive`
# waiting on a server that was never reached parks the one fiber the runner has, the process
# sits at 0% CPU, and the dots are buffered so the log says nothing. Such processes outlived
# their `crystal spec` parent by days on a developer machine. The watchdog turns that into a
# loud exit naming the example. What it covers is an EXAMPLE that parks: a hang in a
# `before_all`/`after_suite` hook is outside it, and an example spinning without yielding
# starves this fiber too. `GORI_SPEC_EXAMPLE_TIMEOUT` (seconds, 0 = off) is generous by
# default: no example should take minutes, and a false trip costs a rerun where a missed hang
# costs the machine.
#
# Counted in watchdog ticks rather than read off a clock: Darwin's monotonic clock keeps running
# while the machine sleeps, so closing a laptop lid mid-suite would otherwise read as a hang.
# The one-second timer does not fire during sleep, so ticks only count time the suite had.
SPEC_EXAMPLE_TIMEOUT = ENV["GORI_SPEC_EXAMPLE_TIMEOUT"]?.try(&.to_i?) || 300

# A native crash on Windows ends the process without flushing a buffered STDOUT, which would
# take the name of the example that crashed with it.
{% if flag?(:win32) %}
  STDOUT.sync = true
{% end %}

# Marks the running example pending on Windows, where *reason* (a POSIX-only mechanism the
# example depends on) does not exist. Everywhere else it is a no-op.
def posix_only!(reason : String, file = __FILE__, line = __LINE__) : Nil
  {% if flag?(:win32) %}
    pending!("POSIX only: #{reason}", file, line)
  {% end %}
end

module SpecWatchdog
  class_property ticks = 0_i64
  class_property running : {Spec::Example, Int64}? = nil
end

if SPEC_EXAMPLE_TIMEOUT > 0
  Spec.around_each do |example|
    SpecWatchdog.running = {example.example, SpecWatchdog.ticks}
    begin
      example.run
    ensure
      SpecWatchdog.running = nil
    end
  end

  Spec.before_suite do
    spawn(name: "spec-watchdog") do
      loop do
        sleep 1.second
        SpecWatchdog.ticks += 1
        next unless running = SpecWatchdog.running
        example, started = running
        next if SpecWatchdog.ticks - started < SPEC_EXAMPLE_TIMEOUT
        STDOUT.flush
        STDERR.puts "\nspec watchdog: example still running after #{SPEC_EXAMPLE_TIMEOUT}s " \
                    "(GORI_SPEC_EXAMPLE_TIMEOUT), aborting the suite:\n" \
                    "crystal spec #{example.file}:#{example.line} # #{example.description}"
        STDERR.flush
        # `_exit`, not `exit`: the runner itself lives in an at_exit handler, and this fiber
        # may be the only thing still able to run. That skips `after_suite`, so the suite's
        # own temp home is removed here; per-file hooks' temp dirs are left behind.
        FileUtils.rm_rf(GORI_TEST_HOME) rescue nil
        LibC._exit(124)
      end
    end
  end
end

# `Dir.glob` over path parts joined like `File.join`. A glob pattern takes `/` on every
# platform (`\` escapes), so on Windows the joined parts are turned POSIX first.
def glob_files(*parts : String) : Array(String)
  Dir.glob(Path.new(*parts).to_posix.to_s)
end

# NEVER a bare `Channel#receive` in a spec driven by real sockets — use this instead.
#
# PR #555 hung CI for 24 minutes on exactly that. The suite was green on macOS; on Linux a
# client close was observed before the proxy had recorded its response, so nothing was ever
# sent on the channel and the receive blocked forever. `crystal spec` block-buffers its dots
# under Actions, so the hang left no output at all — not even how far it got.
#
# A timeout turns "it never arrived" into ONE failing example that says so, which is the
# difference between a five-second diagnosis and a rerun. The default is deliberately long:
# this is a deadlock guard, not a latency assertion, and a slow CI runner must not fail an
# example that would have passed. Pass `what` to name what was expected.
def receive_within(chan : Channel(T), seconds : Int32 = 20, what : String = "a value") : T forall T
  select
  when got = chan.receive
    got
  when timeout(seconds.seconds)
    raise "nothing arrived on the channel within #{seconds}s (expected #{what})"
  end
end
