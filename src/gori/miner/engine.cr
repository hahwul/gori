require "uri"
require "./types"
require "./assist"
require "./inject"
require "./fingerprint"
require "./baseline"
require "./limit_backend"
require "./read_back"
require "../proxy/h2/grpc"
require "../fuzz/engine"
require "../fuzz/matcher"
require "../request_macro/lane"
require "../pacing"
require "wait_group"

module Gori::Miner
  # Refusals no retry can change: the request budget is spent, or Layer 2 says no. Both are
  # decided from state that does not move between two calls a `retry_pause` apart, and the
  # Layer-2 half is `Outbound.permanent_refusal?` — ONE home for the rule, because an exclude
  # was once omitted from a private copy and an EXCLUDE_SWEEP_ERROR was then retried `retries`
  # times, burning the request cap and stalling the run for nothing.
  #
  # Module-level, and in THIS file, because the miner has TWO retry loops that must not drift —
  # `Engine#send_with_retries` and `Baseline#send_with_retries` (calibration) — and because
  # `spec/outbound_spec.cr`'s executable one-home guard reads `src/gori/<tool>/engine.cr` for
  # the call. Both loops ask this; neither names a refusal constant of its own.
  def self.permanent_refusal?(err : String?) : Bool
    return true if err.try(&.starts_with?(HookBackend::HOOK_ERROR_PREFIX))
    # A failed request-time macro (#1350): the probe was never sent, and a retry would only run
    # the same failing steps against the endpoint that just refused them.
    return true if Gori::RequestMacro.failed?(err)
    err == Fuzz::CappedBackend::CAP_ERROR || Gori::Outbound.permanent_refusal?(err)
  end

  # The hard-cap wrapper (baseline calibration + bucket probes + confirmation rounds all
  # count against `--max-requests`) lives with the send seam it wraps: Fuzz::CappedBackend.

  # Drives a parameter-mining run: calibrate a baseline, then for each location stuff
  # candidate names into buckets, diff vs baseline, and BISECT each interesting bucket
  # (into up to `BISECT_MAX_WAYS` sub-buckets, not just two — see `split`) to isolate the
  # responsible name. Concurrency = ONE work queue for the whole run, drained by a bounded
  # worker pool: every location's buckets go in together and a bisection's children are
  # pushed straight back, so nothing waits on a round barrier or on another location
  # finishing. See `drain`.
  #
  # Single-threaded fiber scheduler (no -Dpreview_mt): plain ivar increments and array
  # appends never yield mid-op, so the counters and per-round outcome array need no locks.
  class Engine
    # Outbound rate limiting (rps / throttle_ms) over `@last_dispatch`.
    include Gori::Pacing

    MAX_CONCURRENCY = 100

    # Upper bound on the bisection branch factor — how many sub-buckets a positive bucket is
    # split into to isolate the responsible name (see `split`). 4 halves the tree DEPTH vs a
    # binary bisection and never costs more probes (measured: equal when a bucket holds ≤1
    # positive, −6%…−11% as it fills, because the pruning tree over K names has K·b/(b−1)
    # nodes — fewer as b grows). Higher than 4 keeps shrinking the count but the depth returns
    # flatten, so 4 is the knee. The effective factor is `min(this, concurrency)`, so a run
    # with fewer workers than this never splits wider than it can fill.
    BISECT_MAX_WAYS = 4

    # Per-request growth ceiling for the Json location. A JSON candidate is injected into EVERY
    # object node, so a deeply-nested body could otherwise balloon one request to megabytes; this
    # shrinks Json buckets (in initial_buckets) instead. A single-object body (node count 1) is
    # unaffected and buckets exactly as before.
    MAX_JSON_INJECT_BYTES = 128 * 1024

    # One unit of work: test these names at this location (a bucket, or a bisection half).
    # `requeued`: a piece that answered while a failed bucket was being isolated, back on the
    # queue to be judged. It gets no second isolation — see `isolable?`.
    # `bet`: the piece went out before its bucket's control was in — see `Bet`.
    record Task, location : Location, names : Array(String), requeued : Bool = false, bet : Bet? = nil

    # What `confirm` learned: the finding if there is one, and how its rounds went.
    record Confirmation, finding : Finding?, answered : Int32, failed : Int32

    getter events : Channel(Event)

    @concurrency : Int32
    @stopped = false
    @backend : Fuzz::CappedBackend
    @report : Baseline::Report?
    @seen : Set({Location, String})
    # Locations whose injector returned no spans at all — see `process_bucket`. One entry per
    # location, so the "nothing could be injected" verdict is reported once and not per bucket.
    @uninjectable : Set(Location)
    @found : Int32
    @errors : Int64
    @names_done : Int64
    @names_untested = 0_i64
    @names_total : Int64
    @last_dispatch : Time::Instant
    # Buckets dispatched to a worker and not yet accounted for, and the 1-slot channel a
    # worker pokes when one lands. Together they are the mine's "is there still work?"
    # answer — see `drain` / `wait_for_worker`.
    @inflight : Int32
    @idle : Channel(Nil)
    # The run's one work queue. An ivar because a worker adds to it in the middle of a job
    # (`together`, `bet_on`), not only when it hands its children back.
    @work = Deque(Task | Assist).new
    # The page has been seen moving by itself, so evidence is gathered one step at a time from
    # here on: each control may teach the next judgement something, and a bet is likely lost.
    @wary = false
    # Per-location cache of the names the base request already carries — see `present_at`.
    @present : Hash(Location, Set(String))
    # Per-location caches of the name filtering, which is pure over `@names` + `@base`.
    @carriable : Hash(Location, Array(String))
    @valid : Hash(Location, Array(String))

    # The first per-send failure reason of the run. `@errors` counts refusals and drops the
    # string, which is how a scope-blocked run could report "0 found" and exit 0 with the
    # reason nowhere on screen. Kept as ONE string rather than a list: every send in a
    # wholly-blocked run fails for the same reason, and the point is to name it, not to
    # tally it. The engine stays surface-free — consumers read it and decide (DESIGN.md §2.1).
    #
    # Falls back to the BACKEND's first refusal, and has to: baseline calibration dials the
    # same backend, but its probe failures never pass through `process_bucket` and so never
    # reach `@first_error`. A run whose whole budget was spent — and refused — inside
    # calibration therefore had a reason that existed and was unreachable, `mine_all_refused?`
    # could not fire, and the CLI printed "0 found" and exited 0. Which is the answer a
    # security tool must never give for a run that sent nothing.
    @first_error : String? = nil

    def first_error : String?
      @first_error || @backend.blocked_reason
    end

    # Attempts the gate refused before the socket, across the WHOLE run (calibration
    # included) — the count that goes with the reason above.
    def blocked : Int64
      @backend.blocked
    end

    # The `$BIND` references this run's requests carried as text (`Fuzz::Backend#unresolved_bind`).
    def unresolved_bind : Array(String)
      @backend.unresolved_bind
    end

    # Did the run end on its request budget (`max_requests`, or the project's)? What a surface
    # asks before it says "budget exhausted": names left untested with a cap SET is not that —
    # an unreachable baseline leaves every name untested with the cap barely touched.
    def budget_exhausted? : Bool
      @backend.cap_reached?
    end

    # Mining sends that came back WITHOUT an error. `Progress#sent` counts attempts (and
    # includes Baseline's probes, whose failures never reach `@errors`), so `errors >= sent`
    # is not the same question as "did anything get through". Zero here with `first_error`
    # set means the run produced no verdict at all — it was refused, not answered.
    getter successful_sends : Int64 = 0_i64

    # Named locations this request cannot carry, which `Plan.build` dropped from
    # `config.locations` — held here only so a live surface polling the engine can report them
    # beside `skipped_names` (MCP's `not-applicable` rows).
    getter inapplicable : Array(Location)

    # The run's request-time macro (#1350), or nil. The engine does not gate sends with it —
    # `MacroBackend` is in the backend chain for that — it only binds it to this run's budget,
    # rate and stop flag, and ends the run when the macro has.
    getter request_macro : Gori::RequestMacro::Lane?
    @macro_abort_sent = false

    # The values a state-changing run sends, and what a read of the target found of them; nil
    # for a request that writes nothing.
    @read_back : ReadBack?

    # The method this run writes with, or nil — see `Miner.write_method`.
    def write_method : String?
      Miner.write_method(@base)
    end

    # The read-back's outcome, once the run is over — see `ReadBack#note`.
    def read_back_note : String?
      @read_back.try(&.note)
    end

    def initialize(@base : Bytes, @http2 : Bool, @names : Array(String),
                   backend : Fuzz::Backend, @config : Config,
                   @inapplicable : Array(Location) = [] of Location,
                   @request_macro : Gori::RequestMacro::Lane? = nil)
      # Wrap the backend so max_requests is enforced at every real send (baseline,
      # bucket, and confirm), not just as a racy pre-dispatch check.
      # …and inside the cap, a rate-limited answer becomes a retried error (`LimitBackend`).
      @limiter = LimitBackend.new(backend, @config)
      @backend = Fuzz::CappedBackend.new(@limiter, @config.max_requests)
      @seed = Inject::Seed.new(@base)
      @concurrency = @config.concurrency.clamp(1, MAX_CONCURRENCY)
      @events = Channel(Event).new(256)
      @report = nil
      @seen = Set({Location, String}).new
      @uninjectable = Set(Location).new
      @found = 0
      @errors = 0_i64
      @names_done = 0_i64
      @names_total = 0_i64
      @last_dispatch = Time.instant
      @inflight = 0
      @idle = Channel(Nil).new(1)
      @present = Hash(Location, Set(String)).new
      @carriable = Hash(Location, Array(String)).new
      @valid = Hash(Location, Array(String)).new
      # The macro's steps are this run's traffic: charged to its budget (the same
      # `CappedBackend` every probe goes through), held to its rate, and stopped with it.
      @request_macro.try(&.attach(@backend, -> { pace(pace_interval) }, -> { @stopped }))
      @limiter.stopped = -> { @stopped }
      @limiter.pace = -> { pace(pace_interval) }
      # A gRPC method answers nothing to a GET, so there is no read-back to make there.
      @read_back = ReadBack.new if Miner.write_method(@base) &&
                                   !Proxy::H2::Grpc.grpc?(Inject.header_value(@base, "content-type"))
    end

    # The worker count the engine actually runs at, after the deepest-point clamp — what a
    # macro's `Info#concurrency` is bounded by.
    def concurrency : Int32
      @concurrency
    end

    # The number of distinct (name × location) tests this run will perform — the stable
    # progress denominator. Computed up front (also surfaces an empty wordlist early).
    def total_names : Int64
      @config.locations.sum(0_i64) { |loc| valid_names_for(loc).size.to_i64 }
    end

    def start : Nil
      spawn(name: "miner") { orchestrate }
    end

    # Blocking drain — for synchronous consumers (CLI, the MCP background fiber).
    def run(& : Event ->) : Nil
      start
      while ev = @events.receive?
        yield ev
      end
    end

    def stop : Nil
      @stopped = true
      # The dispatcher parks in `wait_for_worker` on @idle. A stop arriving while it is parked
      # there was therefore invisible until a worker finished an in-flight bucket — which
      # against a dead origin is `retries × retry_pause` long. Releasing @idle is safe by
      # construction: `wait_for_worker`'s own comment says a wake means "look again", never
      # "one task finished", and the loop re-reads @stopped on the next iteration.
      offer(@idle, nil)
    end

    def stopped? : Bool
      @stopped
    end

    # ── orchestration ───────────────────────────────────────────────────────────────

    private def orchestrate : Nil
      @names_total = total_names
      # `stop` can land before this fiber's first tick (`start` spawns, the caller keeps the
      # engine and the TUI's ^X reaches it immediately) — and calibration is real requests at
      # the target, so opening with the stability wave would be a burst dispatched entirely
      # after the operator asked to stop. `drain` re-reads the flag for the same reason.
      if @stopped
        @events.send(DoneEvent.new(snapshot, true))
        return
      end
      # The width the run will actually mine each location at, derived BEFORE calibration so
      # the control bucket can be sent at that width (see `Baseline#calibrate`) — a control
      # eight names wide answers a question about eight names, and the run then sends 128.
      widths = Hash(Location, Int32).new
      @config.locations.each { |loc| widths[loc] = bucket_width(loc) }
      report = Baseline.new(@backend, @base, @config, -> { @stopped },
        -> { pace(pace_interval) }, on_control: @read_back.try { |ledger| ->ledger.record_control(Array({String, String})) },
        seed: @seed, limiter: @limiter).calibrate(@config.locations, widths)
      # A stop that landed DURING calibration, which the check above cannot catch: the predicate
      # handed to `Baseline` kept the remaining probes off the wire, so `report` describes a wave
      # that never finished. Publishing it would claim a baseline was established.
      #
      # …or the macro ended the run in there (#1350): a baseline whose probes never carried a
      # fresh value describes nothing, and the macro's own sentence is the reason.
      note_macro_abort
      if @stopped
        read_back
        @events.send(DoneEvent.new(snapshot, true))
        return
      end
      @report = report
      @events.send(BaselineEvent.new(report.stable, report.warning, report.note))
      # A baseline that never answered is not a baseline. Its `Report` carries placeholders —
      # `status: nil`, every tolerance 0 — and `decide` reads them literally, so mining on one
      # made EVERY candidate a Status finding (nil != 200) and every bucket bisect down to its
      # names: a target where nothing is hidden came back as one finding per name, `errors: 0`,
      # exit 0. Measured: 20 names → 20 "findings" over 64 requests. Refuse instead, and name
      # the reason the calibration wave already collected (`report.warning`).
      #
      # `cap_reached?` first: when `--max-requests` is what refused those probes, the run is
      # BUDGET-exhausted, not blind — the surfaces already say so off `Progress` (and
      # `mine_all_refused?` deliberately exempts a cap), so it must not be reported as a failure.
      if !report.reachable? && !@backend.cap_reached?
        # The RAW send reason, not the wrapped sentence: `first_error` is what
        # `mine_all_refused?` prints, and "every request failed — baseline unreachable —
        # blocked by sandbox" says the same thing three times.
        @first_error ||= report.error
        # …and COUNTED. Calibration sends never reach `@errors` (a failed stability round only
        # thins the baseline), so a run refused here ended on `10 sent · 0 errors` — on every
        # surface, since `snapshot` is what `gori run mine`, MCP `mine_status` and the TUI all
        # print (#1385). Nothing but calibration has gone out yet, and no stability round
        # answered, so every attempt so far is a failure (a control that answered while every
        # round did not would be the one over-count, and is not a shape a live target has).
        @errors += @backend.sent
        @events.send(ErrorEvent.new(report.warning || "baseline unreachable"))
        @events.send(DoneEvent.new(snapshot, @stopped))
        return
      end

      @config.locations.each { |loc| initial_buckets(loc, valid_names_for(loc)).each { |t| @work << t } }
      drain
      read_back
      @events.send(DoneEvent.new(snapshot, @stopped))
    rescue ex
      @events.send(ErrorEvent.new(ex.message || "miner error"))
      @events.send(DoneEvent.new(snapshot, @stopped))
    ensure
      # Every worker has left `drain` by here, so no fiber can be holding a checked-out
      # socket: release the keep-alive pool's parked ones instead of waiting for GC to
      # finalize them (a stopped 40-worker run would otherwise sit on 40 fds). Same close
      # `Fuzz::Engine#coordinate` performs, at the miner's equivalent seam.
      # `rescue nil` so a raising close cannot skip the `@events.close` on the next line —
      # that close is what ends the consumer's blocking `receive?`, and without it an MCP
      # job fiber never reaches `finalize_job` and stays pinned at `:running`.
      @backend.close rescue nil
      @events.close
    end

    # Run every bucket of the whole mine through ONE bounded worker pool, feeding each
    # task's bisection children straight back into the queue.
    #
    # It used to be a level-synchronised BFS per location: `locations.each` ran the locations
    # one after another, and inside each, a round dispatched the frontier, waited for ALL of
    # it, then dispatched the children. Both halves of that idled the pool, and a mine is
    # LATENCY-bound — its request count is small (bucket + bisect + confirm) and almost all of
    # its wall clock is time-of-flight — so an idle worker is time nobody gets back:
    #
    #   * the tail of a bisection is 1-2 tasks wide (that is what isolating one name MEANS),
    #     so the last log₂(bucket) rounds ran at a concurrency of 1-2 no matter what the
    #     operator set. Meanwhile the OTHER buckets' subtrees, which are entirely independent,
    #     sat in a later round waiting on the barrier;
    #   * a three-location mine took three times as long as its slowest location, for no
    #     reason at all: query/headers/cookies share nothing but the baseline report.
    #
    # A queue removes both without changing what is sent: the tasks are exactly the same
    # tasks, each still decided against the same calibrated baseline, and a bisection child
    # still cannot run before its parent — it does not EXIST before its parent. Only the
    # order of independent work changes, so findings can now interleave across locations.
    #
    # Concurrency: single-threaded fiber scheduler (no `-Dpreview_mt`). `Deque#push`/`#shift?`
    # never yield mid-op, so workers and this fiber can share the queue with no lock, the same
    # reasoning the counters already rely on.
    private def drain : Nil
      return if @work.empty?
      # The pool is spawned ONCE for the run, so an idle worker is a fiber parked on a receive
      # rather than the per-round spawn/exit churn the old code capped against — and the cap
      # it used (`min(concurrency, frontier.size)`) cannot be computed here anyway: the queue
      # grows as buckets bisect, and sizing the pool to the first frontier would pin a
      # 40-worker run to its 4 initial buckets for the whole mine.
      workers = @concurrency
      # UNBUFFERED on purpose: a send parks until a worker actually TAKES the task, which is
      # what keeps `@inflight` bounded by the pool size instead of by the queue's length.
      jobs = Channel(Task | Assist).new
      finished = WaitGroup.new(workers)
      @inflight = 0

      workers.times do |i|
        spawn(name: "miner-worker-#{i}") do
          while job = jobs.receive?
            begin
              # Children are queued BEFORE the task is counted out, so the "queue empty and
              # nothing in flight" test below is a true end-of-work and never races a child in.
              case job
              in Assist then job.run
              in Task   then process_bucket(job).each { |child| @work << child } unless @stopped
              end
            rescue ex
              # Every received task MUST count itself out, or the mine hangs — the same
              # invariant `Discover::Engine#worker_loop` states for its Outcome. Without this
              # rescue a raise out of process_bucket skips BOTH the decrement and the poke
              # below, so the dispatcher parks in `wait_for_worker` on an @inflight that can
              # never reach 0, never reaches `jobs.close`, and every other worker then parks
              # forever on `jobs.receive?` — a mine that is wedged, not merely wrong. Count the
              # bucket as an error and keep the pool alive instead.
              @errors += 1
              @first_error ||= ex.message || ex.class.name
            ensure
              @inflight -= 1
              # Non-blocking: a worker must never park reporting completion (the dispatcher
              # only listens while it is idle). Dropping a poke is safe — see `wait_for_worker`.
              offer(@idle, nil)
            end
          end
        ensure
          finished.done
        end
      end

      dispatch(jobs)
      jobs.close
      finished.wait
    end

    # Hand the queue to the workers until it is empty with nothing outstanding, or the run ends.
    private def dispatch(jobs : Channel(Task | Assist)) : Nil
      interval = pace_interval
      until @stopped
        if job = @work.shift?
          next if moot?(job)
          # Early-out once the hard cap is hit — the CappedBackend also refuses any
          # send that slips past this racy check, so the network count never exceeds it.
          break if @backend.cap_reached?
          # An `Assist` takes a slot for each request it makes, as its owner would have.
          break unless job.is_a?(Assist) || pace(interval)
          @inflight += 1
          jobs.send(job)
        elsif @inflight > 0
          wait_for_worker # a bucket is still out; its children may refill the queue
        else
          break # queue drained and nothing outstanding — the mine is complete
        end
      end
    end

    # Park until a worker reports a finished bucket.
    #
    # A DROPPED poke cannot lose a wake-up, because the only place this is called from tests
    # `@inflight > 0` and then parks with no yield point in between: the fiber scheduler is
    # single-threaded and cooperative, so a worker that is still out at the moment of the test
    # can only run — and only poke — once this receive is already parked, and a parked receiver
    # is handed the value directly rather than through the buffer. The 1-slot buffer is there
    # for the reverse case (a poke that lands while the dispatcher is busy dispatching), where
    # collapsing several into one is exactly right: the dispatcher re-reads the queue and the
    # counter after every wake, so a wake means "look again", never "one task finished".
    private def wait_for_worker : Nil
      @idle.receive
    end

    # Queued work nobody needs any more: a piece its owner took back, or one of a lost bet.
    private def moot?(job : Task | Assist) : Bool
      case job
      in Assist then job.taken?
      in Task   then job.bet.try(&.lost?) || false
      end
    end

    # A run with idle workers to use and requests to spare. A paced run gains nothing from
    # sending things side by side, and one near its cap spends what it has left in order: a
    # name fully confirmed is worth more than several half confirmed.
    EAGER_ROOM = 8

    private def eager? : Bool
      return false if pace_interval
      (room = @backend.room).nil? || room > EAGER_ROOM * @concurrency
    end

    # Call the block for `0...count`, side by side as far as idle workers allow, and return once
    # every call has. The pieces go to the FRONT of the queue: they finish a job that is already
    # under way, and a run that ends early should end with that one done.
    private def together(count : Int32, &job : Int32 ->) : Nil
      return count.times { |i| job.call(i) } if count <= 1 || !eager?
      pieces = Array(Assist).new(count) { |i| Assist.new { job.call(i) } }
      (count - 1).downto(1) { |i| @work.unshift(pieces[i]) }
      offer(@idle, nil) # the dispatcher may be parked on an empty queue
      # Every one is finished before any failure is raised: a piece left behind would still
      # run, on behalf of a job that had already been given up.
      pieces.each(&.finish)
      pieces.each { |piece| piece.failure.try { |ex| raise ex } }
    end

    # Queue the pieces of a bucket whose signal its control has yet to confirm. nil when there is
    # no control to wait for, nothing to split, or no reason to expect the control to agree.
    private def bet_on(task : Task, decision : Decision, remaining : Array(String)) : Bet?
      return nil if @wary || remaining.size < 2 || !(metric?(decision.kind) || decision.kind.headers?)
      return nil unless eager?
      bet = Bet.new
      split(remaining).each { |slice| @work << Task.new(task.location, slice, bet: bet) }
      offer(@idle, nil)
      bet
    end

    # ── the bucketing + bisection core ──────────────────────────────────────────────

    # Test one bucket; emit any findings; return the bisection children to test next.
    private def process_bucket(task : Task) : Array(Task)
      # One {name, canary} pair per candidate — the SAME array feeds the injector and the
      # detector (decide), so no per-bucket name→canary / canary→name hashes are built.
      canaries = Canary.fresh_batch(task.names.size) # one CSPRNG draw for the whole bucket
      pairs = task.names.map_with_index { |n, i| {n, canaries[i]} }
      # `apply_with_spans` (not `apply`): the spans mark the INJECTED candidate names/values
      # so the send seam protects them from session-binding expansion. Without this a `$NAME`
      # a param wordlist carries — or an injected byte colliding with a bound name — expands
      # to the live credential and leaves gori for the target, the run reporting `0 errors`.
      # Resolved ONCE for the send: the padding, the byte delta and the decision all need it.
      ref = report.reference_for(task.location)
      bytes, spans = inject(task.location, pairs, ref)
      # Nothing was injected, so this location cannot carry candidates in THIS request — e.g.
      # a request line that is not METHOD SP TARGET SP VERSION, which `inject_query` bails on
      # unmodified rather than rewrite the operator's bytes (P7, and it is right to). Sending
      # anyway would put the baseline request back on the wire, see no residual signal, and
      # fall into the `kind.none?` branch below, which calls every untested name clean: the
      # worst possible failure mode, a false negative that looks like a clean bill of health
      # (`Fuzz::Backend#blocked` names it, and `skipped_names` was added for the same class of
      # invisible coverage loss). `valid_names_for` already pre-filters per location, so an
      # empty span list never means "these particular names were rejected".
      if spans.empty? && !task.names.empty?
        # Counted ONCE per location, not once per bucket. The fact is a property of the
        # location and this request — every one of that location's buckets bails identically —
        # so incrementing per bucket would report a 4000-name wordlist as thousands of errors
        # and let a reader (and the CLI's exit-code logic) read one malformed request line as
        # that many failed sends.
        if @uninjectable.add?(task.location)
          @errors += 1
          @first_error ||= "#{task.location.label}: nothing could be injected into this request"
        end
        mark_untested(task.names.size)
        return [] of Task
      end
      raw = send_with_retries(bytes, spans)
      # Its bucket's control comes first, whatever this answer is: a lost bet means these names
      # were already accounted for with the bucket.
      return [] of Task if task.bet.try { |bet| !bet.stands? }
      return failed_bucket(task, raw) if raw.error

      probe = Fingerprint.probe(raw)
      first = redecide(probe, pairs, task.location, ref)
      remaining = task.names - first.reflected.values
      bet = bet_on(task, first, remaining)
      decision = judge(probe, first, pairs, task.location, ref)
      # Settled here and not after the reflections below: workers are holding its pieces.
      bet.try(&.settle(decision.unjudged.nil? && !decision.kind.none?))

      # Reflection is self-identifying — resolve those names with no bisection. `reflected`
      # maps canary → name, so the confirming canary is in hand without a name→canary lookup.
      # The names are independent of each other, so they are confirmed side by side: one after
      # another, a page that reflects 40 of them cost 80 round trips on one worker.
      reflected = decision.reflected.to_a
      together(reflected.size) do |i|
        # The widest amplifier in the miner: one bucket can carry `bucket_size` reflected names
        # and each one calls `confirm`, which is itself up to `confirm_rounds × (1 + retries)`
        # requests. Entry to `process_bucket` is gated on the stop flag but nothing below it
        # was, so a stop landed while ten workers were inside this loop still let hundreds of
        # requests out per worker. The progress bar is left short on purpose — a stopped run
        # did not finish these names, and saying it did would be a lie.
        next if @stopped
        canary, name = reflected[i]
        settle(name, task.location, Evidence::Reflection, canary)
      end
      resolve_rest(task, decision, remaining, bet)
    ensure
      bet.try(&.settle(false)) # a raise on the way here: the bucket is written off, pieces and all
    end

    # What is left of a bucket once its reflected names are settled: clean, one candidate to
    # confirm, or pieces to bisect.
    private def resolve_rest(task : Task, decision : Decision, remaining : Array(String),
                             bet : Bet? = nil) : Array(Task)
      if err = decision.unjudged
        return unjudged_rest(task, remaining, err)
      end
      children = [] of Task
      location = task.location
      if decision.kind.none? || remaining.empty?
        mark_done(remaining.size) # no residual signal → these names are clean
      elsif remaining.size == 1
        settle(remaining[0], location, evidence_of(decision.kind), nil)
      elsif bet.nil? # the pieces of a bet are already out
        split(remaining).each { |slice| children << Task.new(location, slice) }
      end
      children
    end

    # The bucket's probe was answered but its control was not, so its names go back on the queue:
    # one bad request is no reason to write a whole bucket off. Once — the second time it is.
    private def unjudged_rest(task : Task, names : Array(String), err : String) : Array(Task)
      if names.empty?
        count_confirm_error(err) # every name reflected, and the control is still a failed send
      elsif !task.requeued && !@stopped && network_failure?(err)
        return [Task.new(task.location, names, requeued: true)]
      elsif !uncounted?(err)
        lost(names.size, err)
      end
      [] of Task
    end

    # A bucket's probe got no answer. Usually that is the target (down, slow) and the names are
    # simply untested — but a parameter that hangs the handler or drops the connection fails
    # exactly this way, and writing the bucket off lost the most interesting name in it.
    # So bisect the FAILURE: a piece that answers goes back on the queue as an ordinary bucket,
    # and the search follows the one piece that still fails down to a single name.
    #
    # Bounded against a dead target: when every piece fails and a bogus name fails too, that is
    # not a name — the names are counted untested and no later bucket of the run is isolated
    # (`@isolation_off`). ONE isolation runs at a time (`@isolation`), so a target that dies
    # under N workers costs one split and one control, not N of them: the others wait, find the
    # flag set, and write their bucket off.
    private def isolate_error(task : Task, err : String) : Array(Task)
      answered = [] of Task
      @isolation.synchronize do
        if @isolation_off || @stopped
          lost(task.names.size, err) unless @stopped
        elsif (again = second_failure(task)).nil?
          answered << task.copy_with(requeued: true) # a blip: judged as an ordinary bucket
        elsif network_failure?(again)
          named = @isolation_named
          isolate_names(task.location, task.names, err, answered)
          note_isolation(named)
        else
          lost(task.names.size, again) unless uncounted?(again)
        end
      end
      answered
    end

    @isolation = Mutex.new

    # Isolations in a row that named nothing before the run stops trying.
    ISOLATION_MISSES = 3
    @isolation_misses = 0
    # Findings isolations have produced. Its own counter, not `@found`: another worker's
    # finding during the same window is not this isolation naming anything.
    @isolation_named = 0

    # An isolation is worth its requests when it ends on a name. A target that fails EVERY wide
    # request (a WAF dropping anything over N parameters) answers the control, so it never
    # looks dead — and each bucket then walked its whole failure tree, about 175 requests where
    # the bucket used to cost 2. After `ISOLATION_MISSES` isolations in a row that found
    # nothing, the rest of the run writes a failed bucket off as untested again.
    private def note_isolation(named_before : Int32) : Nil
      @isolation_misses = @isolation_named > named_before ? 0 : @isolation_misses + 1
      @isolation_off = true if @isolation_misses >= ISOLATION_MISSES
    end

    # One level of the search over `names`, all of which failed together. False once the
    # isolation has to end: a stop, the cap, a refusal, or a target that no longer answers.
    private def isolate_names(loc : Location, names : Array(String), err : String,
                              answered : Array(Task)) : Bool
      return isolate_one(loc, names[0], answered) if names.size == 1
      slices = split(names)
      return false unless failing = failing_pieces(loc, slices, answered)
      # Every piece fails. Two names that each do it, or a target that stopped answering: a
      # bogus name tells them apart for one request.
      if failing.size == slices.size && (e = control_error(loc))
        return false if uncounted?(e) # the cap or a stop: the bar is left short
        dead = network_failure?(e)
        @isolation_off = true if dead
        lost(names.size, dead ? err : e)
        return false
      end
      failing.each_with_index do |piece, i|
        next if isolate_names(loc, piece, err, answered)
        rest = failing[(i + 1)..].sum(&.size)
        lost(rest, err) if rest > 0 && !@stopped && !@backend.cap_reached?
        return false
      end
      true
    end

    # Probe each piece: the ones that answer go to `answered`, the ones that fail come back.
    # nil when the isolation has to end here.
    private def failing_pieces(loc : Location, slices : Array(Array(String)),
                               answered : Array(Task)) : Array(Array(String))?
      failing = [] of Array(String)
      interval = pace_interval
      slices.each_with_index do |slice, i|
        return nil unless pace(interval) # stopped: the bar is left short on purpose
        e = failure_of(loc, slice)
        # The cap or a stop: nothing more can be learned, and the bar is left short as it is
        # for any budget-ended run.
        return nil if e && uncounted?(e)
        if e.nil?
          answered << Task.new(loc, slice, requeued: true)
        elsif network_failure?(e)
          failing << slice
        else
          # A rate limit or a refusal is about the run, not a name: stop isolating here.
          lost(failing.sum(&.size) + slices[i..].sum(&.size), e)
          return nil
        end
      end
      failing
    end

    # The last step: one name. A finding when it reproduces; back on the queue as an ordinary
    # one-name bucket when the name alone is answered (it was a blip, and it still has to be
    # judged); untested when the confirmation itself could not be carried out.
    private def isolate_one(loc : Location, name : String, answered : Array(Task)) : Bool
      case outcome = confirm_error(name, loc)
      in Finding
        @isolation_named += 1
        record_finding(outcome)
        mark_done(1)
        true
      in Nil
        answered << Task.new(loc, [name], requeued: true)
        true
      in String
        # The cap or a stop leaves the bar short; anything else (the control failed too, a
        # rate limit) means this is no longer a moment to tell a name from the target.
        lost(1, outcome) unless uncounted?(outcome)
        false
      end
    end

    # The error a probe carrying only a name nobody has heard of comes back with, or nil when
    # the target answers it. A stop during the wait for its rate slot reads as a stop.
    private def control_error(loc : Location) : String?
      return LimitBackend::STOPPED_ERROR unless pace(pace_interval)
      probe_names(loc, Canary.bogus_batch(1, Baseline::CONTROL_NAME_LEN), control: true).error
    end

    @isolation_off = false

    # A bucket whose probe errored: isolate the failure when that can name a parameter, else
    # account for the names as `bucket_untested?` does.
    private def failed_bucket(task : Task, raw : Repeater::Result) : Array(Task)
      err = raw.error
      return isolate_error(task, err) if err && isolable?(err, task)
      bucket_untested?(raw, task)
      [] of Task
    end

    # Worth isolating: a network failure of a bucket that has not been through here already. Not a refusal no split can
    # change (the cap, the scope, a hook), not a rate limit, not a stop.
    private def isolable?(err : String, task : Task) : Bool
      # Not a requeued piece: one that fails again after answering is a target failing in a
      # pattern (every other request, say), and isolating it again would never end.
      # A one-name bucket too (the tail of a wordlist, or a location mined one name at a time):
      # it goes straight to `isolate_one`, which is the only place this evidence is confirmed.
      return false if @isolation_off || @stopped || task.requeued
      network_failure?(err)
    end

    private def network_failure?(err : String) : Bool
      !uncounted?(err) && !Miner.permanent_refusal?(err) && !err.starts_with?(LimitBackend::ERROR_PREFIX)
    end

    private def lost(names : Int32, err : String) : Nil
      @errors += 1
      @first_error ||= err
      mark_untested(names)
    end

    # The error a probe carrying `names` fails with, or nil when it is answered — and a
    # network failure has to happen TWICE to count. A name that hangs the handler does it every
    # time; a target that drops one connection in three does not, and chasing each drop down
    # the tree cost up to 151 requests where 9 were needed (measured at `--retries 0`). With
    # retries on, `send_with_retries` has already sent it twice.
    private def failure_of(loc : Location, names : Array(String)) : String?
      e = probe_names(loc, names).error
      return e unless e && network_failure?(e) && @config.retries <= 0
      return LimitBackend::STOPPED_ERROR unless pace(pace_interval)
      probe_names(loc, names).error
    end

    # The bucket has failed once already; with retries off, that is all it has done.
    private def second_failure(task : Task) : String?
      return "failed twice" if @config.retries > 0 # `send_with_retries` saw to it
      return LimitBackend::STOPPED_ERROR unless pace(pace_interval)
      probe_names(task.location, task.names).error
    end

    # One padded probe carrying `names`, as `process_bucket` sends it.
    private def probe_names(location : Location, names : Array(String), control : Bool = false) : Repeater::Result
      pairs = names.zip(Canary.fresh_batch(names.size))
      bytes, spans = inject(location, pairs, report.reference_for(location), control)
      send_with_retries(bytes, spans)
    end

    # Every round, the name alone gets no answer and a bogus name sent right after it does —
    # interleaved, so a target that is merely flaking has to fail and recover in step with the
    # name `rounds` times over. A Finding when that holds; nil when the name alone was
    # answered; otherwise the error that ended the confirmation (a control that failed too, the
    # cap, a stop, a rate limit).
    private def confirm_error(name : String, location : Location) : Finding | String?
      interval = pace_interval
      rounds = {@config.effective_confirm_rounds, 1}.max
      rounds.times do
        return LimitBackend::STOPPED_ERROR unless pace(interval)
        return nil unless e = probe_names(location, [name]).error
        return e unless network_failure?(e)
        if control = control_error(location)
          return control
        end
      end
      confidence = report.stable ? Confidence::Confirmed : Confidence::Tentative
      Finding.new(name, location, Evidence::Error, confidence, nil, nil, 0_i64)
    end

    # Partition a positive bucket into `bisect_ways` roughly-equal contiguous sub-buckets to
    # search next, instead of the two halves a strict binary bisection would.
    #
    # A mine is LATENCY-bound and its critical path is this tree's DEPTH: isolating one name
    # in a K-bucket takes ~log_b(K) sequential round trips at branch factor b, and — since the
    # tail of a bisection is only 1-2 tasks wide — that chain is a floor no amount of
    # concurrency can lower (see `drain`: at concurrency 40 the pool sat ~half idle waiting on
    # it). Widening the split lowers the floor: log₄ is half of log₂.
    #
    # It buys the depth WITHOUT costing requests. To isolate a lone positive, a b-way split
    # sends `b` probes at each of `log_b(K)` levels = `b·log_b(K)` = `2·log₂(K)` for b∈{2,4} —
    # the same count a binary search sends, in wider, shallower waves. When a bucket holds
    # SEVERAL positives it recurses into several children, but the total still falls, not
    # rises: the pruning tree over K names has ~K·b/(b−1) nodes (2K binary, ~1.33K at b=4), so
    # a dense bucket costs FEWER probes under 4-ary (measured −6%…−11% at ≥8 positives per
    # 128). Under `--max-requests` that means 4-ary reaches full coverage inside the same
    # budget a binary run would — it never finds fewer. That is why `BISECT_MAX_WAYS` caps b
    # for DEPTH returns, not to bound a request cost that only shrinks.
    #
    # Tied to `@concurrency` on purpose, floored at 2: widening past the worker count cannot
    # help — the extra pieces just queue — so a serial/paced run (concurrency 1-2) keeps the
    # exact binary tree it had, request-for-request, and only a run with idle workers to fill
    # splits wider. That also keeps the split neutral for a SATURATED pool, whose wall clock is
    # its request count over its worker count regardless of how the tree branches.
    private def split(names : Array(String)) : Array(Array(String))
      ways = @concurrency.clamp(2, BISECT_MAX_WAYS)
      k = {names.size, ways}.min
      base = names.size // k
      extra = names.size % k
      slices = Array(Array(String)).new(k)
      start = 0
      k.times do |i|
        len = base + (i < extra ? 1 : 0)
        slices << names[start, len]
        start += len
      end
      slices
    end

    # Confirm a nominated name and account for it: a finding, a clean name — or, when no
    # confirm round was answered at all (the limiter tripped, the target went away), a name
    # that showed signal and was never judged. That last one is NOT tested: counting it done
    # let the run print "nothing found" over the one candidate it had.
    private def settle(name : String, location : Location, evidence : Evidence, canary : String?) : Nil
      outcome = evidence.response_headers? ? confirm_headers(name, location) : confirm(name, location, evidence, canary)
      if finding = outcome.finding
        record_finding(finding)
      end
      if outcome.answered > 0
        mark_done(1)
      elsif outcome.failed > 0
        mark_untested(1)
      end # else no round was sent (the cap, a stop): the bar is left short
    end

    # Re-test an isolated name alone with fresh canaries; Confirmed only if it
    # reproduces a majority of rounds AND the baseline is stable AND the location isn't
    # reflection-only. Drops a name that no longer reproduces (bucket-interaction FP).
    private def confirm(name : String, location : Location,
                        evidence : Evidence, canary : String?) : Confirmation
      r = report
      rounds = @config.effective_confirm_rounds
      if rounds <= 0
        return Confirmation.new(Finding.new(name, location, evidence, confidence_for(true, location), canary, nil, 0_i64), 1, 0)
      end

      # Once `majority` matching rounds land, `reproduced` is locked true and no further round
      # can change the verdict — so stop re-sending. Saves the tail confirm requests for every
      # finding whose signal reproduces early; the classification is identical, and a run that
      # never reaches majority still runs them all.
      #
      # A REAL majority — `(rounds + 1) // 2` made the default `confirm_rounds: 2` mean "one of
      # two rounds is enough", which was already thin and became unsafe once the isolated
      # re-test stopped having to reproduce the same METRIC (`matches_evidence?`): one 429 or
      # 503 from a rate limiter during confirmation is a Status diff, and a single such round
      # would confirm any name a jittery bucket had nominated, relabelled as Status with the
      # rate limiter's own code as its evidence. Two rounds have to agree now, at a cost of one
      # request per finding.
      majority = rounds // 2 + 1
      hits = failed = answered = 0
      # The last round that reproduced the signal, and the only one a finding quotes: a
      # Confirmed finding's evidence can't come from a non-matching (flaky) round.
      hit = nil.as(Round?)
      ref = r.reference_for(location)
      # The delta a finding REPORTS is measured from whatever it was compared against. Off a
      # width-matched control that is the control's own length: the confirm round carried
      # `width - 1` padding names, so against the untouched baseline the number the TUI, the
      # CLI row and MCP all print as "observed length delta" would be the padding's bulk —
      # kilobytes on a page that answers a row per parameter — and not what the parameter did.
      anchor = ref ? ref.probe.metrics.length : r.base_length
      early = first_rounds(majority) { confirm_round(name, location, ref, evidence) }
      rounds.times do |i|
        # A confirm round is a REQUEST, so the stop flag has to be read here and not only at
        # the top of the bucket: `process_bucket` checks it once on entry, and everything below
        # that check keeps sending. `Discover::Engine#process_calibrate` re-checks inside its
        # own fan-out for exactly this reason, and its comment quantifies the bug that fixed at
        # ~120 requests to a third party AFTER the operator pressed stop. Breaking with
        # `hits == 0` returns nil — no finding — which is the honest answer for a candidate
        # whose confirmation never ran.
        #
        # The round reads it itself (`pace`) and answers nil once stopped.
        round = i < early.size ? early[i] : confirm_round(name, location, ref, evidence)
        break unless round
        if round.is_a?(String)
          failed += count_confirm_error(round)
          next
        end
        decision = round.decision
        # Alone, and with the bands as they now stand, the name differs only in its headers.
        # That evidence has its own confirmation, but only while no metric round has hit:
        # a later header-only round must not throw away a hit already in hand.
        return confirm_headers(name, location) if header_takeover?(decision, evidence, hits)
        answered += 1
        if round_hit?(decision, evidence, name)
          hits += 1
          # The isolated round is the better measurement of WHAT this parameter does: the
          # bucket's kind was decided with up to `bucket_size` other names in the request, and
          # a name whose effect is a status change can easily read as Length inside one. Report
          # what the name did alone.
          evidence = evidence_of(decision.kind) unless evidence.reflection?
          hit = round
          break if hits >= majority
        end
      end
      return Confirmation.new(nil, answered, failed) unless hit
      metrics = hit.probe.metrics
      finding = Finding.new(name, location, evidence, confidence_for(hits >= majority, location),
        evidence.reflection? ? hit.canary : canary, metrics.status, metrics.length - anchor, *hit.grpc)
      Confirmation.new(finding, answered, failed)
    end

    # The rounds a confirmation always needs, side by side; none when evidence is gathered one
    # step at a time. Each still sends its control after its own probe: that order is what shows
    # the control any lasting change the probe saw.
    private def first_rounds(count : Int32, &round : -> Round | String?) : Array(Round | String?)
      early = Array(Round | String?).new(@wary || !eager? ? 0 : count, nil)
      together(early.size) { |i| early[i] = round.call }
      early
    end

    # A bucket's verdict. A header-only one is checked against a fresh
    # control BEFORE the bucket bisects (`header_signal`): drift found only at the last name had already cost
    # the whole tree — measured, 355 requests for a 300-name list with nothing hidden.
    # `decision` is what `probe` looked like before any control was asked.
    private def judge(probe : Probe, decision : Decision, pairs : Array({String, String}),
                      location : Location, ref : Baseline::Reference?) : Decision
      if metric?(decision.kind)
        # A control first: what it shows of the page's own movement is learned, and the probe
        # is then judged AGAIN — it may be calm now, or differ only in its headers.
        if err = learn_jitter(location, ref)
          return Decision.new(decision.reflected, DiffKind::None, err)
        end
        decision = redecide(probe, pairs, location, ref)
      end
      return decision unless decision.kind.headers?
      case verdict = header_signal(location, probe)
      in true  then decision
      in false then Decision.new(decision.reflected, DiffKind::None)
      in String
        # The control could not be had, so the metric half has no verdict: untested, not
        # clean. A reflection needs no control and is kept.
        Decision.new(decision.reflected, DiffKind::None, verdict)
      end
    end

    private def metric?(kind : DiffKind) : Bool
      kind.length? || kind.words? || kind.lines?
    end

    private def redecide(probe : Probe, pairs : Array({String, String}),
                         location : Location, ref : Baseline::Reference?) : Decision
      Miner.decide(report, probe, pairs, location, ref, byte_delta(pairs, ref, location), @jitter)
    end

    # Extra room on the {length, words, lines} bands, learned from controls that moved by
    # themselves. Run-wide: it is the page's own jitter, whatever was injected where.
    @jitter : {Int64, Int32, Int32} = {0_i64, 0, 0}

    # Learn the page's own movement from one bogus-name control, before a length/words/lines
    # difference is believed. The bands come from a handful of calibration samples, and on a
    # page whose size wanders (an ad slot, a rotating block) four samples routinely land close
    # together: the band is then far too tight, every bucket bisects and names confirm.
    # Measured on a body that varies by up to 300 bytes: 5-7% of runs reported dozens of
    # parameters that do not exist. A control that leaves its band too is the page moving, and
    # the bands grow by how far it left (`Miner.excess`: the excess, on the metrics that moved).
    # A wider band can hide a smaller real effect, so the first time it happens the run says
    # so, with the size. The control's error when there was none to learn from.
    private def learn_jitter(location : Location, ref : Baseline::Reference?) : String?
      return LimitBackend::STOPPED_ERROR unless pace(pace_interval)
      bogus = Canary.bogus_batch(1, Baseline::CONTROL_NAME_LEN).zip(Canary.fresh_batch(1))
      bytes, spans = inject(location, bogus, ref, control: true)
      raw = send_with_retries(bytes, spans)
      if err = raw.error
        return err
      end
      control = Fingerprint.probe(raw)
      kind = redecide(control, bogus, location, ref).kind
      return "the control answered HTTP #{control.metrics.status}" if kind.status?
      return nil unless metric?(kind)
      @wary = true
      more = Miner.excess(report, control, ref, @jitter)
      first = @jitter == {0_i64, 0, 0}
      # Assigned BEFORE the announcement, whose send can park: a second worker's control must
      # be measured against this slack, not add its own on top of it.
      @jitter = {@jitter[0] + more[0], @jitter[1] + more[1], @jitter[2] + more[2]}
      if first
        announce("the page's size varies by itself (a control left its band by #{more[0]} bytes, " \
                 "#{more[1]} words, #{more[2]} lines) — bands widened, smaller effects may not show")
      end
      nil
    end

    # Is `probe`'s header-only difference the candidate's doing? It was judged against header
    # sets frozen at calibration, so a header the origin starts (or stops) sending mid-run — a
    # rate-limit warning, a cookie it no longer sets — would nominate every later probe and
    # confirm each one. One bogus-name control settles it: whatever moved in the CONTROL is the
    # target's doing, and the sets are widened by exactly those names (never by the rest of the
    # control, which would undo the per-location scoping). The probe is then judged again: true
    # when it still differs, false when the drift explained it, and the control's error when
    # there was no control to ask — a signal nobody could check is not accepted.
    private def header_signal(location : Location, probe : Probe) : Bool | String
      # Two controls, not one: a header on every other response is in the probe and absent
      # from the control sent right after it, and only the next one shows it. The second is
      # sent only while the first left the signal standing — or beside it while the page has
      # shown nothing that comes and goes by itself, when both are needed almost every time.
      return header_signal_at_once(location, probe) if !@wary && eager?
      2.times do
        if err = learn_from_control(location)
          return err
        end
        unless Miner.headers_moved?(report, probe, location)
          @wary = true # headers that come and go by themselves
          return false
        end
      end
      true
    end

    # Both controls side by side. What either of them explains is explained, so an error counts
    # only against a signal that still stands.
    private def header_signal_at_once(location : Location, probe : Probe) : Bool | String
      errors = Array(String?).new(2, nil)
      together(2) { |i| errors[i] = learn_from_control(location) }
      unless Miner.headers_moved?(report, probe, location)
        @wary = true
        return false
      end
      errors.find(&.itself) || true
    end

    # Widen the run's header expectations by what moved in a control at `location`: names it
    # carries that nobody had seen join `header_seen`, constants it lacks leave `header_always`.
    # Never by what this location's own control always provokes (the per-location scoping).
    private def widen_headers(location : Location, control : Set(String)) : Nil
      r = report
      # A location whose calibration control failed has no record of what its own control
      # provokes; the first one that answers is that record, not news for the whole run.
      own = r.header_controls[location]? || (r.header_controls[location] = control.dup)
      if seen = r.header_seen
        fresh = control.count { |n| !own.try(&.includes?(n)) && seen.add?(n) }
        @header_churn[location] += 1 if fresh > 0
        if @header_churn[location] >= HEADER_CHURN_LIMIT
          mute_headers(location, "response header names keep changing by themselves")
        end
      end
      r.header_always.select! { |n| control.includes?(n) || own.try(&.includes?(n)) == false }
    end

    # Controls at one location that each brought a header name nobody had seen, before the
    # location's header names stop being read at all. A normal origin has a handful of headers
    # that come and go (a cookie, a cache marker), each learned once; one that mints a header
    # NAME per response never runs out, and every candidate there would "add a header".
    HEADER_CHURN_LIMIT = 4
    @header_churn = Hash(Location, Int32).new(0)
    @run_notes = [] of String

    # Tell the surfaces something about how the run is being judged changed mid-run. Every note
    # so far goes out each time, because they keep only the latest baseline note.
    private def announce(sentence : String) : Nil
      r = report
      @run_notes << sentence
      @events.send(BaselineEvent.new(r.stable, r.warning, ([r.note] + @run_notes).compact.join("; ")))
    end

    # Say once that the target is limiting the run: from here on it is as slow as the target
    # allows, and nothing else on screen says why.
    private def announce_limit : Nil
      return if @limit_announced || @report.nil?
      @limit_announced = true
      announce("the target rate-limits this run, so it waits and sends again")
    end

    @limit_announced = false

    # Stop reading header names at `location`, and say so: every surface shows the baseline's
    # note, and a signal that was switched off mid-run is not something to learn from a count.
    private def mute_headers(location : Location, why : String) : Nil
      r = report
      return unless r.header_muted.add?(location)
      announce("#{why} at #{location.label} — response-header findings disabled there")
    end

    # Send one bogus-name control and widen the header sets by what moved in it. The error
    # when there was no control to learn from.
    private def learn_from_control(location : Location) : String?
      return LimitBackend::STOPPED_ERROR unless pace(pace_interval)
      bogus = Canary.bogus_batch(1, Baseline::CONTROL_NAME_LEN)
      raw = probe_names(location, bogus, control: true)
      if err = raw.error
        return err
      end
      r = report
      answer = Fingerprint.probe(raw)
      # The control's own made-up name came back as a header NAME: every candidate would too.
      if answer.headers.includes?(bogus[0].downcase)
        mute_headers(location, "parameter names come back as response header names")
      end
      # An error page is no control: learning from one would strike the baseline's constant
      # headers from `header_always` for the rest of the run.
      status = answer.metrics.status
      # Against the status `decide` expects here: the location's reference when it has one.
      expected = r.reference_for(location).try(&.probe.metrics.status) || r.status
      unless status == expected || (status && r.statuses.includes?(status))
        return "the header control answered HTTP #{status}"
      end
      widen_headers(location, answer.headers)
      nil
    end

    # 1 when a failed confirm round counts as an error, 0 for a cap refusal or a stop.
    private def count_confirm_error(err : String) : Int32
      return 0 if uncounted?(err)
      @errors += 1
      @first_error ||= err
      1
    end

    private def confidence_for(reproduced : Bool, location : Location) : Confidence
      r = report
      (reproduced && r.stable && !r.reflection_only[location]?) ? Confidence::Confirmed : Confidence::Tentative
    end

    # Did the isolated re-test reproduce the signal the bucket nominated this name for?
    #
    # For a metric nomination this asks "does this name still move the response", NOT "does it
    # move the SAME metric". Demanding the identical kind conflated the two and dropped real
    # parameters: the bucket's kind is measured with up to `bucket_size` other names in the
    # request, so a name that returns 500 alone can read as Length inside a bucket whose
    # status was already 200 — evidence Status vs kind Length, no match, no finding, and
    # nothing anywhere saying a candidate had been seen and thrown away. A name that moves
    # the response ALONE, reproducibly, is the thing the miner exists to report; which of the
    # four metrics carried it is a label, and `confirm` now relabels it from the isolated
    # round. False positives are still held off by the same two gates as before — the name
    # has to clear the calibrated band on a MAJORITY of rounds.
    # Fewest rounds a header-only finding has to reproduce in, all of them.
    HEADER_CONFIRM_ROUNDS = 3

    # Confirm a name nominated ONLY by its response headers. Stricter than `confirm`, because
    # one sample cannot tell a header the name causes from one the origin attaches now and then
    # (a cache hit marker, a tracing header on a sampled request): every round has to show the
    # difference while its own control does not, at least `HEADER_CONFIRM_ROUNDS` times, and
    # there is no Tentative. Measured against a header on 30% of responses, the majority rule
    # reported one name per run or so.
    #
    # A name that does NOT hold up teaches the run something: the headers it was nominated on
    # come and go by themselves, so they join `header_seen` and stop nominating buckets.
    private def confirm_headers(name : String, location : Location) : Confirmation
      r = report
      rounds = @config.effective_confirm_rounds
      if rounds <= 0 # confirmation is switched off, as in `confirm`
        return Confirmation.new(Finding.new(name, location, Evidence::ResponseHeaders,
          confidence_for(true, location), nil, nil, 0_i64), 1, 0)
      end
      rounds = {rounds, HEADER_CONFIRM_ROUNDS}.max
      nominated = Set(String).new
      status = nil.as(Int32?)
      rounds.times do |i|
        # Every other round the control goes FIRST, so a header that simply alternates between
        # requests cannot line up with the probe each time.
        if i.odd? && (err = learn_from_control(location))
          return unconfirmed(err)
        end
        case seen = header_round(name, location)
        in String then return unconfirmed(seen)
        in HeaderMiss
          # Answered, the same response as the baseline in every metric, and without a header
          # difference that stands. The headers earlier rounds were nominated on and this
          # response does not carry came and went with the name in the request: noise, and
          # learned as such. One it still carries is left alone.
          r.header_seen.try(&.concat(nominated.reject { |n| seen.probe.headers.includes?(n) }))
          return Confirmation.new(nil, 1, 0)
        in HeaderHit
          nominated.concat(unexplained_headers(seen.probe, location))
          status = seen.probe.metrics.status
        end
      end
      Confirmation.new(Finding.new(name, location, Evidence::ResponseHeaders,
        confidence_for(true, location), nil, status, 0_i64), 1, 0)
    end

    # A confirm round whose header difference stood up to its controls.
    record HeaderHit, probe : Probe
    # A confirm round that was answered like the baseline, with no header difference that stands.
    record HeaderMiss, probe : Probe

    # One header confirm round: the error when the probe or its control could not be had, a
    # `HeaderHit` when its headers differ and the controls agree it is the name's doing, a
    # `HeaderMiss` when they do not differ (or the controls explain it).
    #
    # The header question is asked of the HEADERS, not of `decide`'s kind, which is `Headers`
    # only when every metric is calm: a round carrying the header plus a length blip is still a
    # hit. And a round that answered with a different page altogether (a one-off 502) says
    # nothing about the header either way — it is an error, never a miss, or one bad response
    # would teach the whole run that a real parameter's header is noise.
    private def header_round(name : String, location : Location) : String | HeaderMiss | HeaderHit
      return LimitBackend::STOPPED_ERROR unless pace(pace_interval)
      r = report
      ref = r.reference_for(location)
      pair = [{name, Canary.fresh}]
      bytes, spans = inject(location, pair, ref)
      raw = send_with_retries(bytes, spans)
      if err = raw.error
        return err
      end
      probe = Fingerprint.probe(raw)
      # The slack already learned this run. Without it a body inside that slack is still
      # Length, and a header miss is reported as a different page.
      kind = Miner.decide(r, probe, pair, location, ref, byte_delta(pair, ref, location), @jitter).kind
      # A different STATUS is a different page, and it is asked first: an error page lacks the
      # baseline's constant headers, so its headers always "moved" and it would otherwise pass
      # for a confirming round.
      return other_page(probe) if kind.status?
      unless Miner.headers_moved?(r, probe, location)
        return kind.none? ? HeaderMiss.new(probe) : other_page(probe)
      end
      case verdict = header_signal(location, probe)
      in String then verdict
      in true   then HeaderHit.new(probe)
      in false  then HeaderMiss.new(probe)
      end
    end

    private def other_page(probe : Probe) : String
      "the response changed during header confirmation (HTTP #{probe.metrics.status})"
    end

    # A confirmation that could not be carried out: untested when the failure counts, unmarked
    # when it was the cap or a stop. Never "tested and clean", and nothing is learned from it.
    private def unconfirmed(err : String) : Confirmation
      Confirmation.new(nil, 0, count_confirm_error(err))
    end

    # The header names `probe` carries that neither the baseline nor this location's control did.
    private def unexplained_headers(probe : Probe, location : Location) : Array(String)
      return [] of String unless seen = report.header_seen
      own = report.header_controls[location]?
      probe.headers.reject { |n| seen.includes?(n) || own.try(&.includes?(n)) }
    end

    # What one confirm round showed. `grpc` is the projection the Fuzzer uses
    # (`Fuzz::GrpcVerdict`): the h2 `:status` is 200 for every gRPC call, so for a gRPC target
    # this is the isolated candidate's real outcome; nil/nil for any other response.
    record Round, canary : String, probe : Probe, decision : Decision, grpc : {Int32?, String?}

    # One confirm round: the name alone with a fresh canary, judged as a bucket is — a metric
    # difference has to survive its control here too. nil when the run was stopped before it;
    # the error when the round has no verdict:
    #
    # It takes its own rate slot: only the bucket send that produced this candidate was paced by
    # the dispatch loop, so these ran on top of the operator's rate, up to `confirm_rounds`
    # extra unpaced requests for every candidate that shows signal.
    #
    # A confirm round is a REQUEST like any other, and this was the one send path that swallowed
    # its failure whole: a candidate whose confirmation never reached the origin was dropped
    # with no finding, no error counted and no reason retained, so a target that died right
    # after the bucket probes ended "0 found · 0 errors". A round whose CONTROL could not be had
    # is the same: no verdict, never "clean".
    private def confirm_round(name : String, location : Location, ref : Baseline::Reference?,
                              evidence : Evidence) : Round | String?
      return nil unless pace(pace_interval)
      canary = Canary.fresh
      pair = [{name, canary}]
      # Same span-protection as the main loop — the confirm re-send injects the same name.
      bytes, spans = inject(location, pair, ref)
      raw = send_with_retries(bytes, spans)
      if err = raw.error
        return err
      end
      probe = Fingerprint.probe(raw)
      # A reflection is judged by its canary alone: no control is sent for it, so none can
      # fail and take the round — and the canary that came back — with it.
      grpc = Fuzz::GrpcVerdict.response_wire(raw.head, raw.body)
      decision = redecide(probe, pair, location, ref)
      return Round.new(canary, probe, decision, grpc) if evidence.reflection?
      decision = judge(probe, decision, pair, location, ref)
      decision.unjudged || Round.new(canary, probe, decision, grpc)
    end

    private def header_takeover?(decision : Decision, evidence : Evidence, hits : Int32) : Bool
      hits == 0 && decision.kind.headers? && !evidence.reflection?
    end

    # Did this confirm round reproduce the nomination?
    private def round_hit?(decision : Decision, evidence : Evidence, name : String) : Bool
      # A round whose only METRIC difference is its headers is not a hit here: that evidence
      # has a stricter confirmation of its own (`confirm_headers`), and one such round must not
      # relabel a name nominated on something else. A reflection is judged by its canary, which
      # a new header can perfectly well carry (`Set-Cookie: lang=<canary>`).
      return false if decision.kind.headers? && !evidence.reflection?
      matches_evidence?(decision, evidence, name)
    end

    private def matches_evidence?(decision : Decision, evidence : Evidence, name : String) : Bool
      if evidence.reflection?
        decision.reflected.has_value?(name)
      else
        !decision.kind.none?
      end
    end

    private def evidence_of(kind : DiffKind) : Evidence
      case kind
      in DiffKind::Status  then Evidence::Status
      in DiffKind::Length  then Evidence::Length
      in DiffKind::Words   then Evidence::Words
      in DiffKind::Lines   then Evidence::Lines
      in DiffKind::Headers then Evidence::ResponseHeaders
      in DiffKind::None    then Evidence::Length
      end
    end

    # ── buckets + name filtering ────────────────────────────────────────────────────

    # The number of candidate names one probe carries at `loc`: the configured bucket size,
    # lowered only if that many of THIS wordlist's names could not fit the location's byte
    # budget. Derived from the widest name, so it is a single number for the whole location —
    # which is what a width-matched control needs (`Baseline#calibrate`): every probe of the
    # run carries exactly this many parameters, so the control's reaction cancels against the
    # probe's and only the candidate's own effect is left.
    private def bucket_width(loc : Location) : Int32
      cap = @config.bucket_for(loc)
      names = valid_names_for(loc)
      return cap if names.empty?
      budget = byte_budget(loc)
      return cap if budget == Int32::MAX
      worst = names.max_of { |n| name_cost(n, loc) }
      return cap if worst <= 0
      {cap, {budget // worst, 1}.max}.min
    end

    # Per-request byte ceiling for the location, or Int32::MAX where there is none.
    private def byte_budget(loc : Location) : Int32
      if loc.query? || loc.form?
        Inject::MAX_URL_BYTES
      elsif loc.json?
        MAX_JSON_INJECT_BYTES
      else
        Int32::MAX
      end
    end

    # What one name costs on the wire at `loc`: the ENCODED name (a name with reserved chars
    # expands under URI.encode_www_form, so the raw bytesize would under-budget the URL and a
    # bucket could overflow MAX_URL_BYTES → 414), its canary, the separators — times the JSON
    # node count, since a JSON candidate is injected into EVERY object node.
    private def name_cost(n : String, loc : Location) : Int32
      (encoded_name_bytes(n, loc) + Canary::LEN + 2) * (loc.json? ? json_nodes : 1)
    end

    # Object nodes in the BASE body — fixed for the run (the node set never varies with bucket
    # size, so bisection and confirmation stay valid).
    private def json_nodes : Int32
      {@seed.json_slots.size, 1}.max
    end

    # Extend a probe's candidate list with bogus names to the location's calibrated width, so
    # every request of the run — initial bucket, bisection child, confirmation round — carries
    # the SAME number of parameters as the control it is compared against. Without this the
    # comparison changes shape as the bisection narrows, and on a page that reacts to unknown
    # parameters (a "3 filters applied" counter, an error page that lists what it received)
    # the reaction itself is what the reference cancels.
    #
    # The padding is NOT in the candidate list handed to `decide`, so a bogus name can never
    # become a finding, and its canary is never looked up.
    private def pad_pairs(pairs : Array({String, String}),
                          ref : Baseline::Reference?) : Array({String, String})
      return pairs unless ref && pairs.size < ref.width
      extra = ref.width - pairs.size
      values = Canary.fresh_batch(extra)
      # Padding names carry the CONTROL's own length, so the only byte difference left between
      # a probe and its reference is the candidate names themselves — which is exactly what
      # `byte_delta` measures and the length band is widened by. One draw for the whole batch,
      # and DISTINCT by construction: see `Canary.bogus_batch`.
      names = Canary.bogus_batch(extra, ref.name_len)
      padded = Array({String, String}).new(ref.width)
      padded.concat(pairs)
      extra.times { |i| padded << {names[i], values[i]} }
      padded
    end

    # `@base` carrying `pairs`, padded to `ref`'s width — every candidate probe is built here,
    # so a run that writes knows which value it sent under which name (`ReadBack`).
    private def inject(location : Location, pairs : Array({String, String}), ref : Baseline::Reference?,
                       control : Bool = false) : {Bytes, Array({Int32, Int32})}
      padded = pad_pairs(pairs, ref)
      if ledger = @read_back
        control ? ledger.record_control(pairs) : ledger.record(location, pairs)
        ledger.record_control(padded[pairs.size..])
      end
      Inject.apply_with_spans(@seed, location, padded)
    end

    # What this run left in the target, asked once after the last probe — see `ReadBack`. A
    # stopped run sends nothing more, and says so.
    private def read_back : Nil
      return unless ledger = @read_back
      if @stopped
        return if @backend.sent == 0
        ledger.note = "accepted fields may still hold a gori value: the run was stopped before the target was read back"
        return
      end
      return unless @successful_sends > 0 && (request = ReadBack.request(@base))
      seen = read_back_canaries(request)
      if seen.is_a?(String)
        ledger.note = "fields stored without an echo were not looked for: the GET that reads the target back #{seen}"
        return
      end
      judge_read_back(ledger, request, *seen)
    end

    private def judge_read_back(ledger : ReadBack, request : Bytes, status : Int32, canaries : Set(String)) : Nil
      hits = ledger.hits(canaries)
      if hits.empty? && !ledger.stores_anything?(canaries)
        ledger.note = "none of gori's values are in a GET of the same URL"
        return
      end
      after = ledger.stores_anything?(canaries) ? canaries : read_back_control(request, hits)
      if after && ledger.stores_anything?(after)
        ledger.note = "restore the object: the target keeps any field it is sent, made-up names included"
        return
      end
      confidence = after ? Confidence::Confirmed : Confidence::Tentative
      hits.each do |hit|
        record_finding(Finding.new(hit.name, hit.location, Evidence::Stored, confidence, hit.canary, status, 0_i64))
      end
      ledger.note = "restore #{hits.map(&.name).join(", ")}: the target stored gori's value there"
    end

    # What the target holds after one more write that carries only a made-up name. An endpoint
    # that replaces the object on every write no longer holds the calibration's control, so
    # without this every name of the last bucket read as stored. nil when it could not be asked.
    private def read_back_control(request : Bytes, hits : Array(ReadBack::Hit)) : Set(String)?
      hits.map(&.location).uniq!.each { |loc| return nil if control_error(loc) }
      seen = read_back_canaries(request)
      seen.is_a?(String) ? nil : seen[1]
    end

    # The read-back's status and the canaries in it, or why it cannot be judged. No verbatim
    # span, like the baseline: a draft's `$SESSION` has to resolve here as it did in the probes.
    private def read_back_canaries(request : Bytes) : {Int32, Set(String)} | String
      raw = pace(pace_interval) ? send_with_retries(request, nil) : nil
      return "failed (#{raw.try(&.error) || LimitBackend::STOPPED_ERROR})" if raw.nil? || raw.error
      probe = Fingerprint.probe(raw)
      status = probe.metrics.status
      return "failed (no status line)" unless status
      200 <= status < 300 ? {status, probe.canaries} : "answered HTTP #{status}"
    end

    # How many more (or fewer) bytes of parameter NAME this probe carries than the location's
    # control did. A page that prints back what it received returns that difference in its own
    # byte count — and the difference is gori's own doing, so `decide` widens the length band
    # by `echo x this` instead of reading it as a finding.
    private def byte_delta(pairs : Array({String, String}),
                           ref : Baseline::Reference?, loc : Location) : Int32
      return 0 unless ref
      mine = pairs.sum(0) { |(n, _)| encoded_name_bytes(n, loc) }
      pad = {ref.width - pairs.size, 0}.max * ref.name_len
      (mine + pad - ref.name_bytes) * (loc.json? ? json_nodes : 1)
    end

    # Only query/form encode at all; everywhere else the name's own `bytesize` is the answer.
    private def encoded_name_bytes(n : String, loc : Location) : Int32
      loc.query? || loc.form? ? Inject.encoded_size(n) : n.bytesize
    end

    private def initial_buckets(loc : Location, names : Array(String)) : Array(Task)
      # The CALIBRATED width, not the configured one: the target may have refused the width the
      # config asked for (`Baseline#settle`), and at a location with a width-matched control
      # the comparison is only valid while every probe carries the same number of parameters —
      # `pad_pairs` can pad a short bucket UP but nothing can shrink an over-wide one.
      cap = @report.try(&.width_for(loc)) || @config.bucket_for(loc)
      budget = byte_budget(loc)
      buckets = [] of Task
      cur = [] of String
      cur_bytes = 0
      names.each do |n|
        # `name_cost` counts the ENCODED size for query/form — a name with reserved chars
        # (e.g. "v2/x") expands under URI.encode_www_form, so the raw bytesize would
        # under-budget the URL and a bucket could overflow MAX_URL_BYTES → 414 — and multiplies
        # by the JSON node count, since a JSON candidate is injected into every object node.
        nb = name_cost(n, loc)
        if !cur.empty? && (cur.size >= cap || cur_bytes + nb > budget)
          buckets << Task.new(loc, cur)
          cur = [] of String
          cur_bytes = 0
        end
        cur << n
        cur_bytes += nb
      end
      buckets << Task.new(loc, cur) unless cur.empty?
      buckets
    end

    # The names this run actually tests at `loc`: the wordlist, minus what the location cannot
    # carry, minus what the request ALREADY carries there (see `Inject.existing_names` for why
    # the second filter is a correctness fix and not a saving — at Json the injector OVERWRITES
    # the operator's own value, so testing a visible name corrupted the request AND reported it
    # back as a hidden parameter).
    private def valid_names_for(loc : Location) : Array(String)
      @valid[loc] ||= compute_valid_names(loc)
    end

    # Memoized: `@names` and `@base` are both fixed for the run, so this answer cannot change
    # — and it was recomputed over the WHOLE wordlist on every call, including the two
    # coverage accessors (`skipped_names`, `present_names`) that a live surface polls while
    # the run is going (MCP `mine_status`, the TUI tab). A 100k-name user wordlist made each
    # poll a full re-filter of the list, per location, for a number that never moves.
    private def compute_valid_names(loc : Location) : Array(String)
      present = present_at(loc)
      return carriable_names_for(loc) if present.empty?
      # Header field names are case-insensitive, so `X-Api-Key` in the request rules out a
      # wordlist's `x-api-key`; every other location's namespace is byte-exact.
      cased = loc.headers?
      carriable_names_for(loc).reject { |n| present.includes?(cased ? n.downcase : n) }
    end

    # Wordlist names the location can carry at all (a header/cookie name must be an RFC 7230
    # token; a framing header is never injected).
    private def carriable_names_for(loc : Location) : Array(String)
      @carriable[loc] ||= compute_carriable_names(loc)
    end

    private def compute_carriable_names(loc : Location) : Array(String)
      case loc
      # Field names are case-insensitive: `Dir` and `dir` are ONE header, and sending both
      # reported the same parameter once per spelling.
      when Location::Headers   then @names.select { |n| Inject.valid_header_name?(n) }.uniq!(&.downcase)
      when Location::Cookies   then @names.select { |n| Inject.valid_cookie_name?(n) }
      when Location::Multipart then @names.select { |n| Inject.valid_multipart_name?(n) }
      else                          @names
      end
    end

    # Memoized per location — derived from `@base`, which never changes during a run, and read
    # once per name by the filter above. The memo write is safe from the surfaces' reporting
    # fibers (MCP `mine_status` calls `present_names` while the run is live): the whole
    # derivation is pure computation over bytes with no yield point in it, which is the same
    # single-threaded-scheduler reasoning the counters rely on.
    private def present_at(loc : Location) : Set(String)
      @present[loc] ||= Inject.existing_names(@base, loc)
    end

    # {location, how many wordlist names it cannot carry}, for the locations this run
    # actually mines and only where something WAS dropped.
    #
    # The rejection itself is right — a header/cookie name must be an RFC 7230 token, and
    # `Content-Length`/`Host` would break framing — but it was invisible: `total_names` sums
    # the FILTERED sizes, so the operator's only signal was that the same wordlist produced
    # "444 names" against the query and "435 names" against headers, and only if they ran
    # both and compared. Coverage was incomplete and the run reported clean. `probe` already
    # publishes a `skipped` count for exactly this reason; this is the same fact.
    def skipped_names : Array({Location, Int32})
      @config.locations.compact_map do |loc|
        n = @names.size - carriable_names_for(loc).size
        n > 0 ? {loc, n} : nil
      end
    end

    # {location, how many wordlist names the REQUEST ALREADY CARRIES there}, for the locations
    # this run mines and only where something was dropped — the second half of the same
    # coverage fact `skipped_names` reports, kept apart because the two have different answers:
    # a name skipped here is one the operator can see in their own request, not one gori
    # refused to encode. `names_total` excludes both, so without this the count comes up short
    # with nothing anywhere to say why.
    def present_names : Array({Location, Int32})
      @config.locations.compact_map do |loc|
        n = carriable_names_for(loc).size - valid_names_for(loc).size
        n > 0 ? {loc, n} : nil
      end
    end

    # The wordlist size BEFORE any per-location filtering — the denominator a `skipped`
    # count is only meaningful against.
    def candidate_names : Int32
      @names.size
    end

    # ── counters / events ───────────────────────────────────────────────────────────

    private def report : Baseline::Report
      @report || raise("baseline not calibrated")
    end

    private def record_finding(finding : Finding) : Nil
      key = {finding.location, finding.name}
      return if @seen.includes?(key)
      @seen << key
      @found += 1
      @events.send(FindingEvent.new(finding)) # blocking — never drop a finding
    end

    private def mark_done(n : Int32) : Nil
      @names_done += n
      emit_progress
    end

    # An inconclusive bucket: done for the bar (monotonic), and counted as not tested.
    private def mark_untested(n : Int32) : Nil
      @names_untested += n
      mark_done(n)
    end

    private def emit_progress : Nil
      offer(@events, ProgressEvent.new(snapshot))
    end

    private def snapshot : Progress
      # `+ extra_requests`, as Fuzz and the Sequencer report it: a pool's stale re-send left the
      # machine inside one `sent` call (`Fuzz::Backend#extra_requests`).
      Progress.new(@names_total, @names_done, @backend.sent + @backend.extra_requests, @found, @errors,
        @request_macro.try(&.tally), @names_untested)
    end

    # ── sending / pacing ────────────────────────────────────────────────────────────

    # An errored probe ends the bucket. One the cap refused, or a stop ended waiting for, sent
    # nothing: the names stay untested and uncounted, and the bar is left short on purpose — a
    # cap-refused bucket used to be marked done, so a budget-ended run under-reported what it
    # never tested. Anything else is counted, and its names marked untested.
    private def bucket_untested?(raw : Repeater::Result, task : Task) : Bool
      return false unless err = raw.error
      lost(task.names.size, err) unless uncounted?(err)
      true
    end

    # The run's stop ended a wait — at the macro gate, for the project budget, or for a rate
    # limit's back-off — before the probe left gori.
    private def stopped_unsent?(err : String?) : Bool
      Gori::RequestMacro.stopped_unsent?(err) || err == Gori::Outbound::BUDGET_STOPPED_ERROR ||
        err == LimitBackend::STOPPED_ERROR
    end

    # Not a network failure: the cap refused it, or a stop ended its wait before it was sent.
    private def uncounted?(err : String?) : Bool
      err == Fuzz::CappedBackend::CAP_ERROR || stopped_unsent?(err)
    end

    private def send_with_retries(bytes : Bytes, verbatim : Array({Int32, Int32})?) : Repeater::Result
      attempts = limited = 0
      failed = nil.as(Repeater::Result?)
      loop do
        raw = @backend.send(bytes, verbatim)
        # A retry the budget refused, or a stop ended waiting for, sent nothing: answer with the
        # failure it was retrying (see `Sequencer::Engine#send_with_retries`).
        return failed if failed && uncounted?(raw.error)
        if raw.error.nil?
          @successful_sends += 1
          return raw
        end
        note_macro_abort if Gori::RequestMacro.failed?(raw.error)
        if @limiter.patient?(raw.error, limited) && !@stopped
          limited += 1
          failed = raw
          announce_limit
          next # the send itself waits the back-off out
        end
        # A PERMANENT refusal is not worth a retry. All three siblings exempt the cap
        # explicitly (`Fuzz::Engine#run_one`, `Discover`'s `send_with_retries`,
        # `Sequencer`'s), and miner had no exemption at all — so once `--max-requests` tripped,
        # every remaining bucket slept `retry_pause` and called a backend whose answer cannot
        # change. A Layer-2 refusal is permanent for the same reason: the scope did not move
        # between the two calls, and each attempt is charged to the cap a second time
        # (`CappedBackend#send` increments AFTER the cap check but BEFORE the gate's).
        return raw if Miner.permanent_refusal?(raw.error) || attempts >= @config.retries
        failed = raw
        # A STOP ends the retry chain. It was honoured everywhere else in the run — the
        # dispatcher breaks, a worker skips the bucket it just took — and invisible only here,
        # where a retry is a NEW request: measured, a `stop` on the first errored bucket put
        # `retries` more requests on the wire per in-flight worker after `mine_stop` returned,
        # and MCP's ceilings (`retries` up to 1000, `retry_pause` 500 ms by default) scale that
        # to 1000 requests and ~8 minutes EACH. Checked on BOTH sides of the pause, so neither a
        # stop that arrived during the send nor one during the pause costs another. Same shape,
        # same reason, as `Sequencer::Engine#send_with_retries` and `Fuzz::Engine#run_one`.
        return raw if @stopped
        attempts += 1
        nap(@config.retry_pause)
        # A retry is a request like any other, so it takes a rate slot like any other.
        return raw unless pace(pace_interval)
      end
    end

    # End the run when the macro has ended it: a failure under `stop`, or too many in a row. The
    # ErrorEvent is what turns the run's verdict into `error` on every surface, so a mine the
    # macro killed can never finish as a clean one; `stop` lets what is in flight complete.
    private def note_macro_abort : Nil
      return if @macro_abort_sent
      return unless (lane = @request_macro) && (reason = lane.abort_reason)
      @macro_abort_sent = true
      stop
      @events.send(ErrorEvent.new(reason))
    end
  end
end
