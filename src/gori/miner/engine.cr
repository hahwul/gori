require "uri"
require "./types"
require "./assist"
require "./inject"
require "./fingerprint"
require "./baseline"
require "./limit_backend"
require "./page_names"
require "./cachebuster_backend"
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
    record Task, location : Location, names : Array(String), requeued : Bool = false, bet : Bet? = nil,
      # How often the target turned while these names were out (`Engine#ask_again`).
      turns : Int32 = 0

    # One name whose bucket differed, to be confirmed on its own: on what evidence, the canary
    # that came back or the status that did, and the turns its task had seen.
    record Nominee, name : String, location : Location, evidence : Evidence,
      canary : String? = nil, status : Int32? = nil, turns : Int32 = 0, requeued : Bool = false

    # What `confirm` learned: the finding if there is one, and how its rounds went. `again`: the
    # target turned meanwhile, so nothing was learned and the name goes back on the queue. `error`:
    # why its rounds failed.
    record Confirmation, finding : Finding?, answered : Int32, failed : Int32, again : Bool = false,
      error : String? = nil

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
    @valid : Hash({Location, Int32}, Array(String))
    # Where the names go in the pass that is out: 0 is beside the parameters of the request, and n into
    # the nth of its containers (`Inject.containers`).
    @depth = 0
    @containers : Hash(Location, Array(Inject::Container))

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

    # The values each name is sent with after the random one, and the one that is out now.
    getter values : Array(String)
    @value : (String | LikelyValues)? = nil
    # Where those are still worth sending (`try_values`): every location until then.
    @open : Array(Location)
    # The ones that went out, and the locations none of them went to.
    getter values_sent = [] of String
    getter values_skipped = [] of Location

    # The values worth mining with after a run that found nothing. nil where the target refuses any
    # name, whatever comes with it.
    def values_to_try : Array(String)?
      Miner.values_after(@values_sent) unless refuses_any_name?
    end

    # What this run could not see (`Miner.nothing_found_note`).
    def nothing_found_note : String
      Miner.nothing_found_note(@values_sent, @values_skipped, refused: refuses_any_name?)
    end

    private def refuses_any_name? : Bool
      !@refusing.empty? && @refusing.each_value.all?
    end

    # Where, and how deep, a made-up name with a random value was refused whatever gori did.
    @refusing = {} of {Location, Int32} => Bool

    # Names that turned the target each time they were sent. No other value is tried on them.
    @turners = Set({Location, String}).new

    # What the builder of this run did to the request, for the baseline's note.
    property note : String?

    # The method this run writes with, or nil — see `Miner.write_method`.
    def write_method : String?
      Miner.write_method(@base)
    end

    # The read-back's outcome, once the run is over — see `ReadBack#note`.
    def read_back_note : String?
      return unless note = @read_back.try(&.note)
      @values_sent.empty? ? note : "#{note}; #{Miner.spell_values(@values_sent)} went out after that, so an accepted field may hold one of them now"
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
      @values = @config.values_for(@base)
      @open = @config.locations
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
      @valid = Hash({Location, Int32}, Array(String)).new
      @containers = @config.locations.to_h { |loc| {loc, Inject.containers(@base, loc)} }
      @asking = Location.values.to_h { |loc| {loc, Mutex.new} }
      @backend.resend_slot = -> { pace(pace_interval) }
      # The macro's steps are this run's traffic: charged to its budget (the same
      # `CappedBackend` every probe goes through), held to its rate, and stopped with it.
      @limiter.gate.stopped = -> { @stopped }
      @limiter.gate.slot = -> { pace(pace_interval) }
      @request_macro.try(&.attach(@backend, @limiter.gate, -> { @stopped }))
      # A gRPC method answers nothing to a GET, so there is no read-back to make there.
      @read_back = ReadBack.new if Miner.write_method(@base) &&
                                   !Proxy::H2::Grpc.grpc?(Inject.header_value(@base, "content-type"))
    end

    # The worker count the engine actually runs at, after the deepest-point clamp — what a
    # macro's `Info#concurrency` is bounded by.
    def concurrency : Int32
      @concurrency
    end

    # The number of distinct (name × location × value) tests this run will perform — the
    # progress denominator. Computed up front (also surfaces an empty wordlist early), and once more
    # when the page has added its own names (`take_page_names`).
    def total_names : Int64
      depths.sum(random_tests) do |depth|
        locations_at(depth).sum(0_i64) { |loc| values.sum(0_i64) { |value| names_for(loc, value, depth).size.to_i64 } }
      end
    end

    # Those of them with a random value, which every name goes out with.
    def random_tests : Int64
      depths.sum(0_i64) { |depth| locations_at(depth).sum(0_i64) { |loc| valid_names_for(loc, depth).size.to_i64 } }
    end

    private def depths : Range(Int32, Int32)
      0..(@containers.values.max_of?(&.size) || 0)
    end

    # The locations that have a container that deep.
    private def locations_at(depth : Int32) : Array(Location)
      depth == 0 ? @config.locations : @config.locations.select { |loc| container(loc, depth) }
    end

    private def container(location : Location, depth : Int32) : Inject::Container?
      @containers[location]?.try(&.[depth - 1]?) if depth > 0
    end

    # Where the names of this pass go, for a sentence: `query`, `query filter[…]`.
    private def place(location : Location) : String
      container(location, @depth).try { |inside| "#{location.label} #{inside.field("…")}" } || location.label
    end

    # `name` as the request spells it in the pass that is out: `user[role]`.
    private def spelled(location : Location, name : String) : String
      container(location, @depth).try(&.field(name)) || name
    end

    # How often a name that is not found goes out, at most: with a random value, and with each of
    # `values`.
    def passes : Int32
      values.size + 1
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
      report = calibrate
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
      report = take_page_names(report)
      judge_by(report)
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
        # The gate's refusals are in `refused`, not in `sent`.
        @errors += @backend.sent + @backend.refused
        @events.send(ErrorEvent.new(report.warning || "baseline unreachable"))
        @events.send(DoneEvent.new(snapshot, @stopped))
        return
      end

      depths.each { |depth| try_random(depth) }
      read_back # before `try_values` writes over what these probes left
      depths.each { |depth| try_values(depth) }
      @events.send(DoneEvent.new(snapshot, @stopped))
    rescue ex
      @events.send(ErrorEvent.new(ex.message || "miner error"))
      @events.send(DoneEvent.new(snapshot, @stopped))
    ensure
      # Every worker has left `drain` by here, so no fiber can be holding a checked-out
      # socket: release the keep-alive pool's parked ones instead of waiting for GC to
      # finalize them (a stopped 40-worker run would otherwise sit on 40 fds). Same close
      # `Fuzz::Engine#coordinate` performs, at the miner's equivalent seam.
      # The surfaces keep the engine for its report, which has no more use for the pages in it.
      @report = @report.try(&.copy_with(samples: [] of Probe))
      @learned.clear
      # `rescue nil` so a raising close cannot skip the `@events.close` on the next line —
      # that close is what ends the consumer's blocking `receive?`, and without it an MCP
      # job fiber never reaches `finalize_job` and stays pinned at `:running`.
      @backend.close rescue nil
      @events.close
    end

    # The width the run will actually mine each location at is derived BEFORE calibration so
    # the control bucket can be sent at that width (see `Baseline#calibrate`) — a control
    # eight names wide answers a question about eight names, and the run then sends 128.
    private def calibrate(side_by_side : Bool = true, samples : Array(Probe) = [] of Probe) : Baseline::Report
      widths = Hash(Location, Int32).new
      @open.each do |loc|
        widths[loc] = {bucket_width(loc), width_taken(loc)}.min
      end
      Baseline.new(@backend, @base, @config, -> { @stopped },
        -> { pace(pace_interval) }, on_control: ledger.try { |sent| ->sent.record_control(Array({String, String})) },
        seed: @seed, limiter: @limiter, reader: @reader, side_by_side: side_by_side).calibrate(@open, widths, samples)
        .tap do |found|
          next if @value.is_a?(LikelyValues) # one of those may be what the target did not take
          widths.each do |loc, asked|
            took = found.width_for(loc)
            @taken[{loc, @depth}] = {took, value_bytes(loc)} if took && took < asked
          end
        end
    end

    # Judge by `report` from here on. A listing keeps only the words that are candidates' names, so it
    # is told of them now that the list is complete (`take_page_names`).
    private def judge_by(report : Baseline::Report) : Nil
      report.listings.each { |loc, listing| listing.watch(valid_names_for(loc)) }
      @open.each { |loc| @refusing[{loc, @depth}] = report.reflection_only[loc]? || false } if @value.nil?
      # The pages in it are for the calibrations of the values.
      @report = @values.empty? && depths.size == 1 ? report.copy_with(samples: [] of Probe) : report
      @judged = @depth
    end

    # How many of the names, from the first, somebody asked for: with `Config#seed_names`, or out of
    # the project (`PlanOptions#project_names`).
    property asked : Int32 { (@config.seed_names & @names).size }

    # Put the names the untouched page uses itself behind the ones that were asked for and in front of
    # the rest, and note which are new. They cost no request to learn, and no list has them.
    private def take_page_names(report : Baseline::Report) : Baseline::Report
      @remarks = [@note]
      containers_note.try { |inside| @remarks << "names are tried inside #{inside} as well" }
      return noting(report) unless page = usual_page(report)
      read = PageNames.read(page.body, own_hosts)
      @page_values = read.values
      known = @names.to_set
      spelled = @names.map(&.downcase).to_set # a header's name is the same in any case
      given = read.names.select do |name|
        # A page that writes its query down has the run's own parameter in it.
        next false if name == CachebusterBackend::PARAM
        fits?(name, report) && (known.includes?(name) || @config.locations.any? do |loc|
          untried?(name, loc) && !(loc.headers? && spelled.includes?(name.downcase))
        end)
      end
      return noting(report) if given.empty?
      @names = (@names.first(asked) + given + @names).uniq!
      [@valid, @carriable, @suggesting, @present_count].each(&.clear)
      @names_total = total_names
      fresh = given.reject { |name| known.includes?(name) }
      return noting(report) if fresh.empty?
      some = fresh.first(3).join(", ") + (fresh.size > 3 ? ", …" : "")
      @remarks << "#{Gori.plural(fresh.size, "name")} the page uses added to the list (#{some})"
      noting(report)
    end

    # `user[…]`, for each container the names go into.
    private def containers_note : String?
      @containers.values.flatten.uniq!.join(" and ", &.field("…")).presence
    end

    # The values the page's own links give to names.
    @page_values = LikelyValues::Given.new

    # The untouched request's answer, as it most often came.
    private def usual_page(report : Baseline::Report) : Fuzz::ResponsePage?
      report.samples.find { |sample| sample.metrics.status == report.status }.try(&.page)
    end

    @remarks = [] of String?

    private def noting(report : Baseline::Report) : Baseline::Report
      report.copy_with(note: [report.note, *@remarks].compact.join("; ").presence)
    end

    # Whose links are the target's own: the address that is dialled, and the name it is asked for.
    private def own_hosts : Array(String)
      # Scrubbed, because the operator may send any byte there and a pattern refuses some.
      named = Inject.header_value(@base, "host").try(&.scrub.sub(/:\d+\z/, ""))
      [@backend.origin.host, named].compact.map(&.delete("[]").downcase).reject(&.empty?).uniq!
    end

    # Whether `loc` can carry `name` and the request does not already.
    private def untried?(name : String, loc : Location) : Bool
      carriable?(name, loc) && !present_at(loc).includes?(as_present(name, loc))
    end

    # Whether every location can carry as many names of this length as its probes are wide. The width
    # was settled with the list alone, and a short bucket is padded up to it, whatever that weighs.
    private def fits?(name : String, report : Baseline::Report) : Bool
      @open.all? do |loc|
        name_cost(name, loc).to_i64 * (report.width_for(loc) || bucket_width(loc)) <= byte_budget(loc)
      end
    end

    # Where the target took fewer names than it was asked with: how many, and the size of their value.
    @taken = Hash({Location, Int32}, {Int32, Int32}).new

    # The most names worth asking `location` with in a later pass: finding out again what the target
    # takes costs a walk down. A shorter value may fit where a longer one did not.
    private def width_taken(location : Location) : Int32
      return Int32::MAX unless @value && (taken = @taken[{location, @depth}]?)
      value_bytes(location) < taken[1] ? Int32::MAX : taken[0]
    end

    # Where the values sent are written down: only a random one tells which name it was sent under.
    private def ledger : ReadBack?
      @read_back unless @value
    end

    # ── the values a parameter may be waiting for ───────────────────────────────────

    # Send every name with a random value, `depth` deep in the request.
    private def try_random(depth : Int32) : Nil
      return if @stopped || @backend.cap_reached?
      go_to(depth)
      if depth == 0 # the run was calibrated for it when it began
        @open.each { |loc| initial_buckets(loc, valid_names_for(loc)).each { |task| @work << task } }
        drain
      else
        try_value(nil)
      end
      return if @values.empty? || @stopped || @backend.cap_reached?
      useless = @open.select { |loc| report.reflection_only[loc]? || left_to_the_operator?(loc) }
      @values_skipped = useless if depth == 0
      @prospects << {useless, unanswered}
    end

    # Of each depth, where the names are not worth sending with a value, and where nothing would come back.
    @prospects = [] of {Array(Location), Array(Location)}

    # The locations that turn made-up names down, or that nothing could be injected at.
    private def unanswered : Array(Location)
      @open.select { |loc| @turned_down[loc] >= TURNED_DOWN_MAX || @uninjectable.includes?(loc) }
    end

    private def go_to(depth : Int32) : Nil
      if depth != @depth
        @turned_down.clear
        @learned[@judged] = {report, @jitter}
        @learned[depth]?.try { |(known, jitter)| @report, @jitter, @judged = known, jitter, depth }
      end
      @depth = depth
      @open = locations_at(depth)
      @seed = @seed.within(@open.compact_map { |loc| container(loc, depth).try { |found| {loc, found} } }.to_h)
    end

    # What was learned of the page at each depth: with an unknown field inside a container it can be
    # another page than with one beside it, and one says nothing about the other.
    @learned = {} of Int32 => {Baseline::Report, {Int64, Int32, Int32}}
    # The depth that `report` is of.
    @judged = 0

    # Send the names that were not found once more with each of `values`: a switch that acts only on
    # its own (`debug=1`) answers a random value like the untouched page. The made-up names of the
    # controls carry the value too, so a page that reacts to a `1` wherever it stands does it in
    # both.
    private def try_values(depth : Int32) : Nil
      return if @values.empty? || @stopped || @backend.cap_reached?
      return unless prospect = @prospects[depth]?
      go_to(depth)
      useless, given_up = prospect
      @open -= useless
      @values.each do |value|
        break if @stopped || @backend.cap_reached?
        @open -= given_up
        locations_at(depth).each do |loc|
          next if @open.includes?(loc)
          names = names_left(loc, value).size
          given_up.includes?(loc) ? mark_untested(names) : mark_done(names)
        end
        try_value(value)
        given_up = given_up | unanswered
      end
    end

    # Whether each name takes a request of its own at `location`, and nobody chose the values: that
    # many requests more for each value are the operator's to ask for. A refusal that lists the names
    # it refuses is read a bucket at a time, like any page.
    private def left_to_the_operator?(location : Location) : Bool
      return false unless @config.values.nil? && report.gates.includes?(location)
      return false if report.listings.has_key?(location)
      announce("#{Miner.spell_values(@values)} were not tried at #{place(location)}, where each name takes a request of its own — " \
               "choose the values yourself to try them there")
      true
    end

    # Send the names with `value`, nil for a random one.
    private def try_value(value : String?) : Nil
      left = @open.to_h { |loc| {loc, names_left(loc, value)} }
      return if left.all? { |(_, names)| names.empty? }
      likely = LikelyValues.new(left.values.flatten, usual_page(report).try(&.body), @page_values) if value == LikelyValues::TOKEN
      @value = now = likely || value
      @seed = @seed.carrying(now)
      if err = calibrate_for_value
        return if uncounted?(err)
        return lost(left.values.sum(&.size), err)
      end
      @values_sent << value if value && !@values_sent.includes?(value)
      left.each do |loc, names|
        next if names.empty?
        next lost(names.size, "#{place(loc)} refuses any name sent with #{Miner.spell_values([value])}") if value && report.reflection_only[loc]?
        initial_buckets(loc, names).each { |task| @work << task }
      end
      drain
    end

    # The names `value` is tried on; the others are accounted for.
    private def names_left(location : Location, value : String?) : Array(String)
      names = names_for(location, value, @depth)
      turned, left = names.partition { |name| @turners.includes?({location, spelled(location, name)}) }
      left.reject! { |name| @seen.includes?({location, spelled(location, name)}) }
      turners = turned.size
      mark_done(names.size - left.size - turners)
      mark_untested(turners) if turners > 0
      left
    end

    # The names `value` is for: all of them, but only some suggest one of their own.
    private def names_for(location : Location, value : String?, depth : Int32) : Array(String)
      return valid_names_for(location, depth) unless value == LikelyValues::TOKEN
      @suggesting[{location, depth}] ||= valid_names_for(location, depth).select { |name| LikelyValues.any?(name, @page_values) }
    end

    @suggesting = Hash({Location, Int32}, Array(String)).new

    # A made-up name in the place of `name`, sent with the value that `name` is sent with.
    private def like(name : String) : String
      lent(Canary.like(name), name)
    end

    private def lent(made_up : String, name : String) : String
      @value.as?(LikelyValues).try(&.lend(made_up, name))
      made_up
    end

    # Calibrate for the value the seed carries now, or say why that failed. The page was sampled
    # when the run began: when the untouched request is still answered with it, only the controls
    # go out.
    private def calibrate_for_value : String?
      location = @open[0]
      failed = "the target did not answer as it did when the run began"
      TURN_TRIES.times do
        asked = moment
        answer = ask_untouched(location)
        if answer.is_a?(String)
          return answer unless network_failure?(answer)
          failed = answer
          gone?(answer, location, asked) # waits when it is; otherwise one request was dropped
        elsif answered_as_usual?(answer) || recovered?(answer.metrics.status)
          return calibrate_again_for_value(same: answered_as_usual?(answer) && !strayed?(answer, location))
        else
          wait_for_target(location, "began to answer its own request with HTTP #{answer.metrics.status}")
        end
        return LimitBackend::STOPPED_ERROR if @stopped
      end
      failed
    end

    private def calibrate_again_for_value(same : Bool) : String?
      fresh = calibrate(samples: same ? report.samples : [] of Probe)
      return LimitBackend::STOPPED_ERROR if @stopped
      return fresh.error || "the target could not be calibrated again" unless fresh.reachable?
      alike = same && answers_alike?(fresh)
      same ? same_page(fresh, alike) : @learned.clear
      jitter = @jitter if alike
      # The surfaces keep the latest of these, and the findings so far were made under the first.
      adopt(fresh.copy_with(stable: report.stable && fresh.stable, warning: report.warning, note: report.note))
      @jitter = jitter if jitter
      announce_inside(fresh) if @depth > 0 && @value.nil?
      nil
    end

    # What the target does with the made-up fields of a container is not what it does beside them.
    private def announce_inside(fresh : Baseline::Report) : Nil
      warning = fresh.warning unless fresh.warning == report.warning
      return unless found = [warning, fresh.note].compact.join("; ").presence
      inside = @open.compact_map { |loc| container(loc, @depth) }.uniq!
      announce("inside #{inside.join(" and ", &.field("…"))}: #{found}")
    end

    # Whether a made-up name gets the page here that it gets at the depth `report` is of, for all that
    # can be seen: what moves there by itself then moves here too.
    private def answers_alike?(fresh : Baseline::Report) : Bool
      return true if @judged == @depth
      @open.all? do |loc|
        before, now = report.reference_for(loc), fresh.reference_for(loc)
        next false unless (known = report.contents[loc]?) && fresh.contents[loc]?.try(&.covers?(known))
        # No reference of its own: it gets the untouched page.
        next before.nil? && now.nil? unless before && now
        was, is = before.probe.metrics, now.probe.metrics
        was.status == is.status && (was.length - is.length).abs <= {before.length_tol, now.length_tol}.max + @jitter[0] &&
          (was.words - is.words).abs <= {before.words_tol, now.words_tol}.max + @jitter[1]
      end
    end

    # What the run has learned of the page's own movement holds for the next value as well, and at
    # another depth when the page is `alike`.
    private def same_page(fresh : Baseline::Report, alike : Bool) : Nil
      report.loose.each { |loc, statuses| (fresh.loose[loc] ||= Set(Int32).new).concat(statuses) }
      report.header_seen.try { |seen| fresh.header_seen.try(&.concat(seen)) }
      return unless alike
      fresh.header_always.select! { |name| report.header_always.includes?(name) }
      fresh.header_muted.concat(report.header_muted)
      fresh.contents.each { |loc, content| report.contents[loc]?.try { |before| content.recall(before) } }
    end

    # Judge what is asked from here on against `fresh`.
    private def adopt(fresh : Baseline::Report) : Nil
      judge_by(fresh)
      @jitter = {0_i64, 0, 0}
      @header_churn.clear
      @controls.clear
      @control_count.clear
      @doubted.clear
      @turned_down.clear
      @epoch += 1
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
    # tasks, each still decided against the calibrated baseline, and a bisection child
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
              in Task   then process(job).each { |child| enqueue(child) } unless @stopped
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
      return nil if @wary || remaining.size < 2 || decision.kind.none? || !decision.reflected.empty?
      # What the page writes of a clock agrees while it is calibrated and changes right after.
      return nil if decision.kind.quiet? && !@controls.has_key?(task.location)
      return nil unless eager?
      bet = Bet.new
      split(remaining).each { |slice| @work << Task.new(task.location, slice, bet: bet, turns: task.turns) }
      offer(@idle, nil)
      bet
    end

    # ── the bucketing + bisection core ──────────────────────────────────────────────

    # Suspects go first: with two names that each turn the target, a queue that narrows both of
    # them side by side has spent its turns before it has found either.
    private def enqueue(task : Task) : Nil
      task.turns > 0 ? @work.unshift(task) : @work.push(task)
    end

    # Names the target turned on before go out one task at a time: when it turns again, it is
    # this task's doing and not that of a bucket which was merely out at the same moment.
    private def process(task : Task) : Array(Task)
      return process_bucket(task) if task.turns < SUSPECT_TURNS
      @suspects.synchronize { @stopped ? [] of Task : process_bucket(task) }
    end

    # Reentrant: a suspect's own confirmation comes here again.
    @suspects = Mutex.new(:reentrant)

    # A status that comes and goes at the location is confirmed one name at a time too. Two such
    # confirmations take turns, and the 403 that one name (`signout`) brings on for a moment was
    # then the answer to every round of the other.
    private def confirm_apart(nominee : Nominee) : Confirmation
      loose = report.loose[nominee.location]?
      return confirm(nominee) unless loose && nominee.status.try { |status| loose.includes?(status) }
      @suspects.synchronize { confirm(nominee) }
    end

    # Test one bucket; emit any findings; return the bisection children to test next.
    private def process_bucket(task : Task) : Array(Task)
      if instead = not_as_it_is(task)
        return instead
      end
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
          @first_error ||= "#{place(task.location)}: nothing could be injected into this request"
        end
        mark_untested(task.names.size)
        return [] of Task
      end
      asked = moment
      raw = send_probe(bytes, spans, task.location)
      # Its bucket's control comes first, whatever this answer is: a lost bet means these names
      # were already accounted for with the bucket.
      return [] of Task if task.bet.try { |bet| !bet.stands? }
      return ask_again(task) if turned_since?(asked)
      return failed_bucket(task, raw, asked) if raw.error
      return ask_again(task) unless probe = read(raw, task.location, pairs, asked)

      decision = redecide(probe, pairs, task.location, ref)
      return reflected_bucket(task, probe, pairs, ref, asked) unless decision.reflected.empty?
      if instead = unlisted_bucket(task, probe, decision.kind, asked)
        return instead
      end
      bet = bet_on(task, decision, task.names)
      decision = judge(probe, decision, pairs, task.location, ref, asked)
      bet.try(&.settle(decision.unjudged.nil? && !decision.kind.none?))
      resolve_judged(task, decision, probe, bet)
    ensure
      bet.try(&.settle(false)) # a raise on the way here: the bucket is written off, pieces and all
    end

    # What to do with a task that cannot be asked as it was queued, nil for one that can.
    private def not_as_it_is(task : Task) : Array(Task)?
      given_up = @turned_down[task.location] >= TURNED_DOWN_MAX
      return by_itself(task) unless given_up || too_wide?(task)
      # A piece of a lost bet has been accounted for, or asked again, with its bucket already.
      return [] of Task if task.bet.try { |bet| !bet.stands? }
      return slices_of(task.location, task.names, task.turns) unless given_up
      lost(task.names.size, "#{place(task.location)} answers even a made-up name with an error")
      [] of Task
    end

    # A bucket some of whose names came back in the response. Reflection is self-identifying, so
    # those names are settled with no bisection, and the others are asked again without them when
    # the response differed in any other way as well: printing a value is a difference too.
    private def reflected_bucket(task : Task, probe : Probe, pairs : Array({String, String}),
                                 ref : Baseline::Reference?, asked : Moment) : Array(Task)
      location = task.location
      return ask_again(task) if elsewhere?(probe, location, asked)
      # Every one of them came back. Two parameters side by side in the list, or a page that has
      # started to print whatever it is sent: a made-up name tells.
      if task.names.size > 1 && redecide(probe, pairs, location, ref).reflected.size == task.names.size
        control = control_after(location, asked)
        return unjudged_rest(task, task.names, control) if control.is_a?(String)
      end
      decision = redecide(probe, pairs, location, ref)
      # Still all of them, and a made-up name does not come back: one of them (`debug`) makes the
      # page print the request. Finding it takes a few pieces, where asking for each name took
      # two requests apiece.
      if decision.reflected.size == task.names.size > SIDE_BY_SIDE
        return split(task.names).map { |slice| task.copy_with(names: slice) }
      end
      remaining = task.names - decision.reflected.values
      # `reflected` maps canary → name, so the confirming canary is in hand.
      # The names are independent of each other, so they are confirmed side by side: one after
      # another, a page that reflects 40 of them cost 80 round trips on one worker.
      reflected = decision.reflected.to_a
      # Those that do not come back when sent alone: another name made the page print them.
      silent = [] of String
      together(reflected.size) do |i|
        # The widest amplifier in the miner: one bucket can carry `bucket_size` reflected names
        # and each one calls `confirm`, which is itself up to `confirm_rounds × (1 + retries)`
        # requests. Entry to `process_bucket` is gated on the stop flag but nothing below it
        # was, so a stop landed while ten workers were inside this loop still let hundreds of
        # requests out per worker. The progress bar is left short on purpose — a stopped run
        # did not finish these names, and saying it did would be a lie.
        next if @stopped
        canary, name = reflected[i]
        nominee = Nominee.new(name, location, Evidence::Reflection, canary, turns: task.turns, requeued: task.requeued)
        outcome = confirm(nominee)
        next silent << name if outcome.answered > 0 && outcome.finding.nil?
        account(nominee, outcome)
      end
      kind = (probe.unlisted - decision.reflected.values).empty? ? decision.kind : DiffKind::Content
      after_reflections(task, remaining, silent, reflected.size, kind)
    end

    # Names that all come back and are still taken for parameters of their own.
    SIDE_BY_SIDE = 4

    # A bucket some of whose names the page does not mention, where it mentions every one it does
    # not know. Like a reflection that names its parameter: nothing to bisect. nil when the list
    # says nothing about them.
    private def unlisted_bucket(task : Task, probe : Probe, kind : DiffKind, asked : Moment) : Array(Task)?
      location, names = task.location, probe.unlisted
      return nil if names.empty? || !(listing = report.listings[location]?)
      # It names next to none of them: one of them may have replaced the page, list and all, by one
      # that has a word or two in common with them.
      return none_listed(task, names[0]) if names.size * 2 > task.names.count { |name| listing.readable?(name) }
      if names.size > SIDE_BY_SIDE
        names = vouched(names, location, listing)
        return unjudged_rest(task, task.names, names) if names.is_a?(String)
        return [task] unless report.listings.has_key?(location)
      end
      silent = probe.unlisted - names + unsettled(task, names, listing)
      settled = probe.unlisted.size - silent.size
      unless report.gates.includes?(location)
        return after_reflections(task, task.names - probe.unlisted, silent, probe.unlisted.size, kind)
      end
      # Those it writes in its own way go out one by one from here on (`by_itself`).
      rest = kind.none? ? silent : task.names - (probe.unlisted - silent)
      mark_done(task.names.size - settled - rest.size)
      rest.empty? || @stopped ? [] of Task : [task.copy_with(names: rest)]
    end

    # Confirm `names`, which the page does not mention: those it turns out to write in its own way.
    private def unsettled(task : Task, names : Array(String), listing : Listing) : Array(String)
      gate = report.gates.includes?(task.location)
      odd = [] of String
      together(names.size) do |i|
        next if @stopped
        nominee = Nominee.new(names[i], task.location, Evidence::Content, turns: task.turns, requeued: task.requeued)
        outcome = gate ? confirm_known(nominee) : confirm_unlisted(nominee)
        next account(nominee, outcome) if gate || outcome.answered == 0 || outcome.finding
        listing.ignore(names[i])
        odd << names[i]
      end
      odd
    end

    # A bucket of which the page names next to nothing. nil when that has to be judged as any difference is.
    private def none_listed(task : Task, name : String) : Array(Task)?
      return nil if task.names.size > 1
      nominee = Nominee.new(name, task.location, Evidence::Content, turns: task.turns, requeued: task.requeued)
      gate = report.gates.includes?(task.location)
      outcome = gate ? confirm_known(nominee) : confirm_unlisted(nominee)
      return nil if !gate && outcome.answered > 0 && outcome.finding.nil?
      account(nominee, outcome)
      [] of Task
    end

    private def resolve_judged(task : Task, decision : Decision, probe : Probe, bet : Bet?) : Array(Task)
      # It names next to none of them, and differs in no other way.
      if decision.unjudged.nil? && decision.kind.none? && task.names.size > 1 && !probe.unlisted.empty?
        return unnamed(task, probe.unlisted)
      end
      resolve_rest(task, decision, probe.metrics.status, bet)
    end

    # A bucket of which the page names next to nothing and which changes nothing else. The page may write
    # names like these in its own way, all of them; if it does not, one of them did away with the
    # list.
    private def unnamed(task : Task, names : Array(String)) : Array(Task)
      return [task.copy_with(bet: nil)] unless listing = report.listings[task.location]?
      vouched = vouched(names, task.location, listing)
      return unjudged_rest(task, task.names, vouched) if vouched.is_a?(String)
      return split(task.names).map { |slice| task.copy_with(names: slice, bet: nil) } unless vouched.empty?
      # Where unknown names are refused they are asked one by one now (`by_itself`).
      return [task.copy_with(bet: nil)] if report.gates.includes?(task.location)
      mark_done(task.names.size)
      [] of Task
    end

    # Those of `names` whose like the page does mention: it may leave out long names, or write
    # `page_size` in its own way. One request for all of them, where confirming each took two.
    private def vouched(names : Array(String), location : Location, listing : Listing) : Array(String) | String
      asked = moment
      likes = names.map { |name| {like(name), Canary.fresh} }
      answer = send_control(location, likes)
      return answer if answer.is_a?(String)
      unless report.ordinary?(answer.metrics.status, location)
        return turned_away(location, asked) || "the control answered HTTP #{answer.metrics.status}"
      end
      left_out = answer.unlisted.to_set
      names, odd = names.zip(likes).partition { |(_, like)| !left_out.includes?(like[0]) }
      # None of them: it may have stopped naming names at all.
      if names.empty?
        control = control_after(location, asked)
        return control if control.is_a?(String)
      end
      odd.each { |(name, _)| listing.ignore(name) }
      names.map(&.[0])
    end

    # Where refusals are read for the names in them, one they cannot be read for (`user.role`) is
    # asked by itself. nil when there is none.
    private def by_itself(task : Task) : Array(Task)?
      location = task.location
      return nil unless report.gates.includes?(location) && (listing = report.listings[location]?)
      rest, odd = task.names.partition { |name| listing.readable?(name) }
      return nil if odd.empty?
      return [] of Task if task.bet.try { |bet| !bet.stands? }
      if task.names.size == 1
        nominee = Nominee.new(odd[0], location, Evidence::Content, turns: task.turns, requeued: task.requeued)
        account(nominee, confirm_known(nominee))
        return [] of Task
      end
      children = odd.map { |name| task.copy_with(names: [name], bet: nil) }
      children << task.copy_with(names: rest, bet: nil) unless rest.empty?
      children
    end

    # What is left of a bucket once its `reflected` names are confirmed: those that never came
    # back, and those that did only in company. If the response differed in any other way too,
    # one of them may be why.
    private def after_reflections(task : Task, remaining : Array(String), silent : Array(String),
                                  reflected : Int32, kind : DiffKind) : Array(Task)
      rest = remaining + silent
      return [] of Task if rest.empty? || @stopped
      if kind.none? || rest.size == 1 && silent.size == 1
        mark_done(rest.size)
        return [] of Task
      end
      # Smaller each time: without the names that were settled, or in pieces when none was.
      return [task.copy_with(names: rest)] if silent.size < reflected
      split(rest).map { |slice| task.copy_with(names: slice) }
    end

    # What a bucket with nothing reflected comes to: clean, one candidate to confirm, or pieces
    # to bisect.
    private def resolve_rest(task : Task, decision : Decision, status : Int32?, bet : Bet? = nil) : Array(Task)
      if err = decision.unjudged
        return unjudged_rest(task, task.names, err)
      end
      children = [] of Task
      location = task.location
      if decision.kind.none?
        mark_done(task.names.size)
      elsif task.names.size == 1
        nominee = Nominee.new(task.names[0], location, evidence_of(decision.kind), status: status, turns: task.turns, requeued: task.requeued)
        account(nominee, confirmed(nominee, decision.kind))
      elsif bet.nil? # the pieces of a bet are already out
        split(task.names).each { |slice| children << Task.new(location, slice, turns: task.turns) }
      end
      children
    end

    private def confirmed(nominee : Nominee, kind : DiffKind) : Confirmation
      return confirm_known(nominee) if report.gates.includes?(nominee.location)
      named(nominee, kind.quiet? ? confirm_quiet(nominee) : confirm_apart(nominee))
    end

    # `outcome`, unless two made-up names do the same with the value this one was sent with: then the
    # page reacts to the value wherever it stands. The passes that send one value throughout have it
    # in their controls.
    private def named(nominee : Nominee, outcome : Confirmation) : Confirmation
      return outcome unless (finding = outcome.finding) && @value.is_a?(LikelyValues)
      location = nominee.location
      2.times do
        twin = confirm_round(like(nominee.name), location, report.reference_for(location), Evidence::Content)
        case twin
        in Round
          return outcome if twin.decision.kind.none?
        in String, Nil
          return Confirmation.new(nil, 0, 0, again: true) if twin == TURNED_ERROR
          return outcome.copy_with(finding: finding.copy_with(confidence: Confidence::Tentative))
        end
      end
      outcome.copy_with(finding: nil)
    end

    # Queued before a second calibration settled on a smaller width.
    private def too_wide?(task : Task) : Bool
      (report.width_for(task.location) || Int32::MAX) < task.names.size
    end

    # The target was not answering as it did when these names were asked, so they are asked again.
    # A run puts up with a bounded number of turns (`TURNS_MAX`), so this ends.
    #
    # One of them may be what turned it: `logout`, or a name the WAF in front does not like.
    # Asked again as they were, they turned it every time until the run gave up. From the second
    # time on they go out in pieces, and a name that is left alone with it is left out.
    #
    # In more pieces than a bisection: each level costs another turn, and a turn is a wait and
    # everything that was out with it.
    private def ask_again(task : Task) : Array(Task)
      return [] of Task if @stopped
      return slices_of(task.location, task.names, 1) if task.turns == 0
      if task.names.size == 1 && task.turns >= TURNS_ALONE
        name = task.names[0]
        name = spelled(task.location, name)
        @turners << {task.location, name}
        lost(1, "the target turned each time #{name} was sent")
        announce("#{name} at #{place(task.location)} was left out: the target stopped answering as usual each time it was sent")
        # Accounted for. With so many of them it is the target, and no name.
        @turns = @swaps = 0 if (@left_out += 1) <= TURNS_MAX
        return [] of Task
      end
      split(task.names, TURNED_WAYS).flat_map { |slice| slices_of(task.location, slice, task.turns + 1) }
    end

    # Turns a task has to have seen before it is asked on its own (`process`), and before a name
    # that is alone in it is left out.
    SUSPECT_TURNS = 2
    TURNS_ALONE   = 3
    TURNED_WAYS   = 8

    # `names` as tasks no wider than the target accepts now.
    private def slices_of(location : Location, names : Array(String), turns : Int32) : Array(Task)
      names.each_slice(report.width_for(location) || names.size).map { |slice| Task.new(location, slice, turns: turns) }.to_a
    end

    # The bucket's probe was answered but its control was not, so its names go back on the queue:
    # one bad request is no reason to write a whole bucket off. Once — the second time it is.
    private def unjudged_rest(task : Task, names : Array(String), err : String) : Array(Task)
      if err == TURNED_ERROR || gone?(err, task.location, moment)
        return ask_again(task.copy_with(names: names, bet: nil))
      elsif !task.requeued && !@stopped && network_failure?(err)
        return [task.copy_with(names: names, requeued: true, bet: nil)]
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
    private def isolate_error(task : Task, err : String, asked : Moment) : Array(Task)
      answered = [] of Task
      @isolation.synchronize do
        if turned_since?(asked)
          answered.concat(ask_again(task))
        elsif @isolation_off || @stopped
          lost(task.names.size, err) unless @stopped
        elsif (again = second_failure(task)).nil?
          answered << task.copy_with(requeued: true) # a blip: judged as an ordinary bucket
        elsif network_failure?(again)
          named = @isolation_named
          isolate_names(task.location, task.names, err, answered, asked)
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
                              answered : Array(Task), asked : Moment) : Bool
      names = answerable(loc, names)
      return true if names.empty?
      return isolate_one(loc, names[0], answered, asked) if names.size == 1
      slices = split(names)
      return false unless failing = failing_pieces(loc, slices, answered)
      # Every piece fails. Two names that each do it, or a target that stopped answering: a
      # bogus name tells them apart for one request.
      if failing.size == slices.size && (e = control_error(loc))
        not_the_names(loc, names, err, e, answered, asked)
        return false
      end
      failing.each_with_index do |piece, i|
        next if isolate_names(loc, piece, err, answered, asked)
        not_reached(loc, failing[(i + 1)..].flatten, err, answered, asked)
        return false
      end
      true
    end

    # Every piece of `names` failed, and a made-up name did as well, with `refused`.
    private def not_the_names(loc : Location, names : Array(String), err : String, refused : String,
                              answered : Array(Task), asked : Moment) : Nil
      return if uncounted?(refused) # the cap or a stop: the bar is left short
      return answered.concat(ask_again(Task.new(loc, names, turns: 1))) if gone?(refused, loc, asked)
      dead = network_failure?(refused)
      @isolation_off = true if dead
      lost(names.size, dead ? err : refused)
    end

    # The names an isolation that had to end did not get to.
    private def not_reached(loc : Location, names : Array(String), err : String,
                            answered : Array(Task), asked : Moment) : Nil
      return if names.empty?
      if turned_since?(asked)
        answered.concat(ask_again(Task.new(loc, names, turns: 1)))
      elsif !@stopped && !@backend.cap_reached?
        lost(names.size, err)
      end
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
    private def isolate_one(loc : Location, name : String, answered : Array(Task), asked : Moment) : Bool
      outcome = confirm_error(name, loc)
      return answerable(loc, [name]).empty? if outcome == UNANSWERED_VALUE
      case outcome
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
        if gone?(outcome, loc, asked)
          answered.concat(ask_again(Task.new(loc, [name], turns: 1)))
        else
          lost(1, outcome) unless uncounted?(outcome)
        end
        false
      end
    end

    UNANSWERED_VALUE = "the target gives no answer to the value this name suggests, whatever name it comes with"
    # Those values, once one of their names has shown it.
    @unanswered = Set({Location, String?}).new

    # `names` without those whose value is one of them, which are accounted for.
    private def answerable(loc : Location, names : Array(String)) : Array(String)
      return names unless likely = @value.as?(LikelyValues)
      silent, rest = names.partition { |name| @unanswered.includes?({loc, likely.of(name)}) }
      return names if silent.empty?
      @isolation_named += 1 # it is known what failed
      lost(silent.size, UNANSWERED_VALUE)
      rest
    end

    # Whether made-up names get no answer either with the value `name` suggests, two in a row, and one
    # with another value still does.
    private def unanswered_value?(name : String, location : Location) : Bool
      return false unless value = @value.as?(LikelyValues).try(&.of(name))
      2.times do
        err = control_error(location, like(name))
        return false unless err && network_failure?(err)
      end
      return false if control_error(location)
      @unanswered << {location, value}
      true
    end

    # The error a probe carrying only a name nobody has heard of comes back with, or nil when
    # the target answers it. A stop during the wait for its rate slot reads as a stop.
    private def control_error(loc : Location, twin : String? = nil) : String?
      return LimitBackend::STOPPED_ERROR unless pace(pace_interval)
      probe_names(loc, twin ? [twin] : Canary.bogus_batch(1, Baseline::CONTROL_NAME_LEN), control: true).error
    end

    @isolation_off = false

    # A bucket whose probe errored: isolate the failure when that can name a parameter, else
    # account for the names as `bucket_untested?` does.
    private def failed_bucket(task : Task, raw : Repeater::Result, asked : Moment) : Array(Task)
      err = raw.error
      return ask_again(task) if err && gone?(err, task.location, asked)
      return isolate_error(task, err, asked) if err && isolable?(err, task)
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
      second_try(loc, names)
    end

    # The bucket has failed once already; with retries off, that is all it has done.
    private def second_failure(task : Task) : String?
      return "failed twice" if @config.retries > 0 # `send_with_retries` saw to it
      second_try(task.location, task.names)
    end

    private def second_try(location : Location, names : Array(String)) : String?
      return LimitBackend::STOPPED_ERROR unless pace(pace_interval)
      error = probe_names(location, names).error
      @drops ||= error.nil?
      error
    end

    # Whether a request that got no answer got one when it was sent again: this target drops some.
    @drops = false

    # One padded probe carrying `names`, as `process_bucket` sends it.
    private def probe_names(location : Location, names : Array(String), control : Bool = false) : Repeater::Result
      pairs = names.zip(Canary.fresh_batch(names.size))
      bytes, spans = inject(location, pairs, report.reference_for(location), control)
      send_with_retries(bytes, spans)
    end

    # Every round, the name alone gets no answer and a bogus name sent right after it does —
    # interleaved, so a target that is merely flaking has to fail and recover in step with the
    # name `rounds` times over, and `MORE_ROUNDS` more once it has been seen to flake. A Finding
    # when that holds; nil when the name alone was answered; otherwise the error that ended the
    # confirmation (a control that failed too, the cap, a stop, a rate limit).
    private def confirm_error(name : String, location : Location) : Finding | String?
      interval = pace_interval
      rounds = {@config.effective_confirm_rounds, 1}.max
      held = 0
      error = nil
      ((rounds + MORE_ROUNDS) * 2).times do
        return LimitBackend::STOPPED_ERROR unless pace(interval)
        return nil unless error = probe_names(location, [name]).error
        return error unless network_failure?(error)
        if control = control_error(location)
          # Dropped as well, on a target that does that: a round that says nothing, and no reason
          # to give up a name that failed.
          return control unless @drops && network_failure?(control)
          control_error(location).try { |again| return again }
        elsif (held += 1) >= rounds + (@drops ? MORE_ROUNDS : 0)
          return unanswered_name(name, location)
        end
      end
      error
    end

    # `name` gets no answer each time, and other names do: a finding, unless its value is why.
    private def unanswered_name(name : String, location : Location) : Finding | String
      return UNANSWERED_VALUE if unanswered_value?(name, location)
      # Cut short, a run may not have got to asking that.
      cut = @value.is_a?(LikelyValues) && (@stopped || @backend.cap_reached?)
      confidence = report.stable && !cut ? Confidence::Confirmed : Confidence::Tentative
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
    private def split(names : Array(String), ways = @concurrency.clamp(2, BISECT_MAX_WAYS)) : Array(Array(String))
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

    # Account for a name that was confirmed or not: a finding, a clean name — or, when no
    # confirm round was answered at all (the limiter tripped, the target went away), a name
    # that showed signal and was never judged. That last one is NOT tested: counting it done
    # let the run print "nothing found" over the one candidate it had.
    private def account(nominee : Nominee, outcome : Confirmation) : Nil
      return if put_back?(nominee, outcome)
      if finding = outcome.finding
        if in_other_letters?(nominee)
          @seen << {nominee.location, spelled(nominee.location, nominee.name)}
        else
          record_finding(finding)
        end
      end
      if outcome.answered > 0
        mark_done(1)
      elsif outcome.failed > 0
        mark_untested(1)
      end # else no round was sent (the cap, a stop): the bar is left short
    end

    # Whether the target takes `nominee` for a parameter that the request has, or that was found: `id`
    # for the `Id` of a request, where names are read in any case. Then it takes a third spelling too.
    private def in_other_letters?(nominee : Nominee) : Bool
      name, location = nominee.name, nominee.location
      return false if location.headers? # one name in any case, and filtered as one
      written = spelled(location, name).downcase
      return true if @any_case.includes?({location, written})
      return false unless folded_at(location).includes?(written) ||
                          @seen.any? { |(loc, found)| loc == location && found.downcase == written }
      small = name.downcase
      return false unless twin = {name.upcase, small, name.capitalize, small.rchop + small[-1..].upcase}.find do |other|
                            known = spelled(location, other)
                            other != name && !present_at(location).includes?(known) && !@seen.includes?({location, known})
                          end
      lent(twin, name)
      return false unless 2.times.all? { taken?(twin, location) }
      @any_case << {location, written}
      true
    end

    # The names, in small letters, that the target reads in any case.
    @any_case = Set({Location, String}).new

    # The names the request carries at `loc`, in small letters.
    private def folded_at(loc : Location) : Set(String)
      @folded[loc] ||= present_at(loc).map(&.downcase).to_set
    end

    @folded = Hash(Location, Set(String)).new

    # Whether the target does anything about `name`.
    private def taken?(name : String, location : Location) : Bool
      if report.gates.includes?(location)
        return known_round(name, location, [] of Probe, strays = [] of Int32?) == true && strays.empty?
      end
      round = confirm_round(name, location, report.reference_for(location), Evidence::Content)
      return false unless round.is_a?(Round)
      !round.decision.kind.none? || !round.decision.reflected.empty? || !round.probe.unlisted.empty?
    end

    # Whether a nominee goes back on the queue: the target turned while it was being confirmed, or
    # the connection failed. It showed a signal, so it is the last name to write off for that.
    private def put_back?(nominee : Nominee, outcome : Confirmation) : Bool
      location, names = nominee.location, [nominee.name]
      failed = outcome.answered == 0 ? outcome.error : nil
      failed = nil unless failed && network_failure?(failed)
      if outcome.again || (failed && gone?(failed, location, moment))
        # It was answered as usual when it was nominated: a turn since then is not held against it
        # as one of its own would be.
        ask_again(Task.new(location, names, turns: {nominee.turns, SUSPECT_TURNS}.min)).each { |task| enqueue(task) }
      elsif failed && !nominee.requeued && !@stopped
        enqueue(Task.new(location, names, requeued: true, turns: nominee.turns))
      else
        return false
      end
      offer(@idle, nil)
      true
    end

    # Re-test an isolated name alone with fresh canaries; Confirmed only if it
    # reproduces a majority of rounds AND the baseline is stable AND the location isn't
    # reflection-only. Drops a name that no longer reproduces (bucket-interaction FP).
    private def confirm(nominee : Nominee) : Confirmation
      name, location, evidence = nominee.name, nominee.location, nominee.evidence
      epoch = @epoch
      r = report
      rounds = @config.effective_confirm_rounds
      if rounds <= 0
        return Confirmation.new(Finding.new(name, location, evidence, confidence_for(true, location), nominee.canary, nil, 0_i64), 1, 0)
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
      trial = Trial.of(rounds, nominee)
      ref = r.reference_for(location)
      early = first_rounds(trial.majority) { confirm_round(name, location, ref, evidence) }
      i = 0
      while i < trial.rounds
        # A confirm round is a REQUEST, so the stop flag has to be read here and not only at
        # the top of the bucket: `process_bucket` checks it once on entry, and everything below
        # that check keeps sending. `Discover::Engine#process_calibrate` re-checks inside its
        # own fan-out for exactly this reason, and its comment quantifies the bug that fixed at
        # ~120 requests to a third party AFTER the operator pressed stop. A trial cut short
        # says so (`Trial#undecided?`).
        #
        # The round reads it itself (`pace`) and answers nil once stopped.
        round = i < early.size ? early[i] : confirm_round(name, location, ref, trial.evidence)
        i += 1
        # The rounds before were held against a page the target no longer serves.
        return Confirmation.new(nil, 0, 0, again: true) if round == TURNED_ERROR || @epoch != epoch
        case round
        in Nil then break
        in String
          trial.error = round
          trial.failed += count_confirm_error(round)
        in Round
          # Alone, and with the bands as they now stand, the name differs only in its headers or
          # its text. That evidence has its own confirmation, but only while no metric round has
          # hit: a later quiet round must not throw away a hit already in hand.
          return confirm_quiet(nominee) if quiet_takeover?(round.decision, trial.evidence, trial.hits.size)
          break if count_round(trial, round, name, ref)
          learn_loose(location, nominee.status) if evidence.status? && round.decision.kind.none?
        end
        trial.extend if i == trial.rounds
      end
      outcome_of(trial, nominee)
    end

    private def outcome_of(trial : Trial, nominee : Nominee) : Confirmation
      return Confirmation.new(nil, 0, trial.failed, error: trial.error) if trial.undecided?
      Confirmation.new(finding_of(trial, nominee), trial.answered, trial.failed, error: trial.error)
    end

    # The length a finding's delta is measured from: whatever it was compared against. Off a
    # width-matched control that is the control's own: the confirm round carried `width - 1`
    # padding names, so against the untouched baseline the number the TUI, the CLI row and MCP
    # all print as "observed length delta" would be the padding's bulk — kilobytes on a page
    # that answers a row per parameter — and not what the parameter did.
    private def anchor_at(location : Location) : Int64
      report.reference_for(location).try(&.probe.metrics.length) || report.base_length
    end

    private def finding_of(trial : Trial, nominee : Nominee) : Finding?
      return nil unless hit = trial.verdict
      metrics = hit.probe.metrics
      anchor = anchor_at(nominee.location)
      Finding.new(nominee.name, nominee.location, trial.evidence,
        confidence_for(trial.settled? && !trial.extended?, nominee.location),
        trial.evidence.reflection? ? hit.canary : nominee.canary, metrics.status, metrics.length - anchor, *hit.grpc)
    end

    # Count an answered round. True when no further one can change the verdict.
    private def count_round(trial : Trial, round : Round, name : String, ref : Baseline::Reference?) : Bool
      trial.answered += 1
      return false unless round_hit?(round.decision, trial.evidence, name)
      trial.hit(round, evidence_of(round.decision.kind))
      trial.settled? && (trial.extended? || !trial.size? || same_size?(trial.hits, ref))
    end

    # The rounds of one confirmation, and what they add up to.
    private class Trial
      getter rounds : Int32
      getter majority : Int32
      getter evidence : Evidence
      # The rounds that reproduced the signal. A finding quotes the last of them: a Confirmed
      # finding's evidence can't come from a non-matching (flaky) round.
      getter hits = [] of Round
      getter? extended = false
      property answered = 0
      property failed = 0
      property error : String? = nil

      # A server that fails now and then does it twice in a row as well.
      def self.of(rounds : Int32, nominee : Nominee) : Trial
        return new(rounds, nominee.evidence) unless (nominee.status || 0) >= 500
        new({rounds, SERVER_ERROR_ROUNDS}.max, nominee.evidence, all: true)
      end

      def initialize(@rounds : Int32, @evidence : Evidence, all : Bool = false)
        @majority = all ? @rounds : @rounds // 2 + 1
      end

      # The isolated round is the better measurement of WHAT this parameter does: the bucket's
      # kind was decided with up to `bucket_size` other names in the request, and a name whose
      # effect is a status change can easily read as Length inside one. Report what the name did
      # alone.
      def hit(round : Round, alone : Evidence) : Nil
        @hits << round
        @evidence = alone unless @evidence.reflection?
      end

      def settled? : Bool
        @hits.size >= @majority
      end

      def size? : Bool
        @evidence.length? || @evidence.words? || @evidence.lines?
      end

      # A page that grows by itself now and then does it in one round and not in the other, or by
      # another amount, and a server that fails now and then does the same with its status. A
      # parameter does it every time from here on.
      def extend : Nil
        return if @extended || @hits.empty? || @evidence.reflection?
        @extended = true
        @rounds += MORE_ROUNDS
        @majority = @hits.size + MORE_ROUNDS
      end

      # The round a finding quotes, nil when there is none to report. A hit whose other rounds
      # were never answered is one: nothing speaks against it.
      def verdict : Round?
        contradicted? ? nil : @hits.last?
      end

      # Rounds that would have decided it were never answered: neither a finding nor clean.
      def undecided? : Bool
        contradicted? && !@hits.empty? && @answered < @rounds
      end

      private def contradicted? : Bool
        !@evidence.reflection? && !settled? && @answered > @hits.size
      end
    end

    # More rounds for a difference that was not the same in each of the first ones.
    MORE_ROUNDS = 2
    # Rounds a name has to be answered with a 5xx in.
    SERVER_ERROR_ROUNDS = 3

    # Whether every round moved the size by about as much: within the page's own band, or a
    # quarter of the move.
    private def same_size?(hits : Array(Round), ref : Baseline::Reference?) : Bool
      least, most = hits.minmax_of(&.probe.metrics.length)
      fewest, highest = hits.minmax_of(&.probe.metrics.words)
      r = report
      length, words = ref ? {ref.probe.metrics.length, ref.probe.metrics.words} : {r.base_length, r.base_words}
      moved = {(least - length).abs, (most - length).abs}.max
      added = {(fewest - words).abs, (highest - words).abs}.max
      most - least <= {r.length_tol, moved // 4}.max && highest - fewest <= {r.words_tol, added // 4}.max
    end

    # The rounds a confirmation always needs, side by side; none when evidence is gathered one
    # step at a time. Each still sends its control after its own probe: that order is what shows
    # the control any lasting change the probe saw.
    private def first_rounds(count : Int32, &round : -> T) : Array(T?) forall T
      early = Array(T?).new(@wary || !eager? ? 0 : count, nil)
      together(early.size) { |i| early[i] = round.call }
      early
    end

    # A bucket's verdict. No difference is believed before the target has been asked something
    # nobody has heard of: the control shows whether the target still answers as it did when it
    # was calibrated, and what the page does by itself. Drift found only at the last name had
    # already cost the whole tree — measured, 355 requests for a 300-name list with nothing
    # hidden, and a session that ended mid-run confirmed most of the wordlist.
    # `decision` is what `probe` looked like before any control was asked.
    private def judge(probe : Probe, decision : Decision, pairs : Array({String, String}),
                      location : Location, ref : Baseline::Reference?, asked : Moment) : Decision
      return decision if decision.kind.none?
      if decision.kind.status?
        err = turned_away(location, asked)
        return err ? Decision.new(decision.reflected, DiffKind::None, err) : decision
      end
      # What the control shows of the page's own movement is learned, and the probe is then judged
      # AGAIN — it may be calm now, or differ only in its headers or its text.
      control = control_after(location, asked)
      # Without one the metric half has no verdict: untested, not clean. A reflection needs no
      # control and is kept.
      return Decision.new(decision.reflected, DiffKind::None, control) if control.is_a?(String)
      kind = redecide(probe, pairs, location, ref).kind
      # A size the control has as well is the page's, however far both are from the calibrated
      # one: the bands were widened to where the CONTROL was, and a name two bytes longer than
      # the control's put every candidate of the run just past that.
      if metric?(kind) && !Miner.sizes_apart?(report, probe, control, ref, byte_delta(pairs, ref, location), seams_of(pairs))
        kind = Miner.quiet_kind(report, probe, location)
      end
      return Decision.new(decision.reflected, kind) unless kind.quiet?
      stands = believed?(probe, location, control)
      return Decision.new(decision.reflected, DiffKind::None, stands) if stands.is_a?(String)
      Decision.new(decision.reflected, stands ? kind : DiffKind::None)
    end

    # Whether a quiet difference stands against `control`, and against a second one when it is
    # the location's first: something on every other response is in the probe and not in the
    # control right after it, and only the next one shows it.
    private def believed?(probe : Probe, location : Location, control : Probe) : Bool | String
      control = settled([probe], location, control)
      return control if control.is_a?(String)
      return false unless stands?(probe, location, control)
      return true if @control_count[location] >= QUIET_CONTROLS
      second = control_after(location, moment)
      second.is_a?(String) ? second : stands?(probe, location, second)
    end

    # `control`, or another one when it moved by itself what these answers did: on a page where
    # something comes and goes now and then, that says little of them, and the next is likely calm.
    private def settled(probes : Array(Probe), location : Location, control : Probe) : Probe | String
      return control if probes.all? { |probe| stands?(probe, location, control) }
      return control unless probes.all? { |probe| Miner.quietly_moved?(report, probe, location) }
      return control if @doubted[location] >= DOUBTS_MAX
      @doubted[location] += 1
      control_after(location, moment)
    end

    # Such controls a location is asked for in one pass before something is found there: on a page
    # that moves often, each may let the page's own doing through to be bisected.
    DOUBTS_MAX = 2
    @doubted = Hash(Location, Int32).new(0)

    private def metric?(kind : DiffKind) : Bool
      kind.length? || kind.words? || kind.lines?
    end

    private def quiet?(evidence : Evidence) : Bool
      evidence.response_headers? || evidence.content?
    end

    private def redecide(probe : Probe, pairs : Array({String, String}),
                         location : Location, ref : Baseline::Reference?) : Decision
      Miner.decide(report, probe, pairs, location, ref, byte_delta(pairs, ref, location), @jitter, seams_of(pairs))
    end

    # Extra room on the {length, words, lines} bands, learned from controls that moved by
    # themselves. Run-wide: it is the page's own jitter, whatever was injected where.
    @jitter : {Int64, Int32, Int32} = {0_i64, 0, 0}

    # A request's answer as it is judged: what of the location's text it moved is read here, and
    # the page itself is not kept. nil when the target has turned since: it says nothing then.
    private def read(raw : Repeater::Result, location : Location, pairs : Array({String, String}),
                     asked : Moment) : Probe?
      # Answers land together, one per worker, and nothing in reading them waits: large pages
      # give the proxy a turn between two (P6).
      Fiber.yield if (body = raw.body) && body.size > LARGE_PAGE
      return nil if turned_since?(asked)
      probe = @reader.probe(raw)
      moved = Content::NONE
      unlisted = nil
      status = probe.metrics.status
      if report.expects?(status, location)
        @usual_at = asked.at if asked.at > @usual_at
        # A target that answers 503 now and then is expected to, but that page is another one.
        if report.ordinary?(status, location) && (page = probe.page)
          moved = report.contents[location]?.try(&.read(page.body, pairs)) || moved
          unlisted = report.listings[location]?.try(&.unlisted(page.body, pairs))
        end
      end
      probe.copy_with(page: nil, moved: moved, unlisted: unlisted || [] of String)
    end

    @reader = Reader.new
    LARGE_PAGE = 256 * 1024

    # ── controls: what the page does by itself ──────────────────────────────────────

    # The answer to a made-up name sent at `location` after `asked`, with everything it shows of
    # what the page does by itself learned; or why there was none to learn from. One serves
    # every probe that was out when it was sent: buckets that differ because the page changed
    # do it together, and asking for each of them cost a dozen requests to learn one thing.
    private def control_after(location : Location, asked : Moment) : Probe | String
      @asking[location].synchronize do
        return TURNED_ERROR if turned_since?(asked)
        if (last = @controls[location]?) && last[0].epoch == asked.epoch && last[0].at > asked.at
          return last[1]
        end
        control = ask_control(location)
        turned_since?(asked) ? TURNED_ERROR : control
      end
    end

    @asking : Hash(Location, Mutex)
    # The latest control at each location, and when it was sent; and how many were answered.
    @controls = Hash(Location, {Moment, Probe}).new
    @control_count = Hash(Location, Int32).new(0)
    # Controls a location has to have answered before a difference in its headers or its text
    # alone is believed there.
    QUIET_CONTROLS = 2

    private def ask_control(location : Location) : Probe | String
      asked = moment
      ref = report.reference_for(location)
      bogus = made_up
      control = send_control(location, bogus)
      return control if control.is_a?(String)
      if err = no_control(control, location, asked)
        return err
      end
      @turned_down[location] = 0
      learn(control, bogus[0], location, ref, asked)
      return TURNED_ERROR if turned_since?(asked)
      @controls[location] = {asked, control}
      @control_count[location] += 1
      control
    end

    # Letters only, unlike the padding: a page that writes a part of each name it is sent, or its
    # own form of it, says a new WORD for each, and the control has to show that.
    private def made_up : Array({String, String})
      Canary.bogus_batch(1, Baseline::CONTROL_NAME_LEN).map { |name| Canary.lettered(name) }.zip(Canary.fresh_batch(1))
    end

    # The answer to a made-up name, or why there was none.
    private def send_control(location : Location, bogus : Array({String, String})) : Probe | String
      return LimitBackend::STOPPED_ERROR unless pace(pace_interval)
      asked = moment
      bytes, spans = inject(location, bogus, report.reference_for(location), control: true)
      raw = send_probe(bytes, spans, location)
      raw.error || read(raw, location, bogus, asked) || TURNED_ERROR
    end

    # Why an answer to a made-up name is no control, nil when it is one. An error page is not:
    # learning from one would strike the baseline's constant headers from `header_always` for
    # the rest of the run. Except at a location that turned every width away when it was
    # calibrated, where that is the answer.
    private def no_control(control : Probe, location : Location, asked : Moment) : String?
      return nil if report.reflection_only[location]?
      status = control.metrics.status
      usual = report.expects?(status, location)
      if !usual || strayed?(control, location)
        turned = turned?(asked, location, usual)
        return turned if turned.is_a?(String)
        return TURNED_ERROR if turned
        learn_loose(location, status) unless usual
      end
      report.ordinary?(status, location) ? nil : turned_down(location, status)
    end

    # Controls in a row that got an error at a location, while the untouched request did not.
    # After `TURNED_DOWN_MAX` of them the location is given up: something in front of the target
    # has started to refuse whatever carries an unknown name, and every bucket left would be a
    # dozen requests more for no answer.
    TURNED_DOWN_MAX = 3
    @turned_down = Hash(Location, Int32).new(0)

    private def turned_down(location : Location, status : Int32?) : String
      if (@turned_down[location] += 1) == TURNED_DOWN_MAX
        @run_notes.delete(loose_note(location, status)) # it came to stay
        announce("#{place(location)} answers even a made-up name with HTTP #{status} now — the rest of its names were not tested")
      end
      "the control answered HTTP #{status}"
    end

    # Each step can wait for a surface to take its note, and the target can turn meanwhile.
    private def learn(control : Probe, bogus : {String, String}, location : Location,
                      ref : Baseline::Reference?, asked : Moment) : Nil
      learn_echo(location, control.times(bogus[1]))
      return if turned_since?(asked) || report.reflection_only[location]?
      learn_listing(location) unless control.unlisted.empty?
      # The control's own made-up name came back as a header NAME: every candidate would too.
      if control.headers.includes?(bogus[0].downcase)
        mute_headers(location, "parameter names come back as response header names")
      end
      return if turned_since?(asked)
      learn_jitter(location, control, ref)
      return if turned_since?(asked)
      widen_headers(location, control.headers)
      return if turned_since?(asked)
      return unless (content = report.contents[location]?) && content.learn(control.moved)
      @wary = true
      announce("the text at #{place(location)} keeps changing by itself — content findings disabled there") if content.spent?
    end

    # A made-up name's value came back `times` times, more than it did when calibrated: this
    # location prints whatever it is sent, and only coming back more often than that is a sign.
    private def learn_echo(location : Location, times : Int32) : Nil
      r = report
      return unless times > (r.echoes[location]? || 0)
      r.echoes[location] = times
      return if r.reflects_all[location]?
      r.reflects_all[location] = true
      announce("#{place(location)} started to print back whatever it is sent — only a value that comes back more often counts there")
    end

    # The page did not mention a made-up name, so what it leaves out says nothing any more. At a
    # location that refuses unknown names that was all there was to go by.
    private def learn_listing(location : Location) : Nil
      return unless report.listings.delete(location) && report.gates.includes?(location)
      @turned_down[location] = TURNED_DOWN_MAX
      announce("#{place(location)} no longer says which names it refuses — the rest of its names were not tested")
    end

    # `status` came and went for one and the same request, or answered a made-up name while the
    # untouched request was fine: this location fails by itself, and one such answer is no sign.
    private def learn_loose(location : Location, status : Int32?) : Nil
      return if status.nil? || report.expects?(status, location)
      return unless (report.loose[location] ||= Set(Int32).new).add?(status)
      announce(loose_note(location, status))
    end

    private def loose_note(location : Location, status : Int32?) : String
      "HTTP #{status} comes and goes at #{place(location)} — such an answer is asked again before it counts"
    end

    # How often a probe that was answered with a status that comes and goes is sent again.
    LOOSE_TRIES = 3

    # Send a probe, again when the answer is one the location gives by itself now and then. One
    # that keeps coming is an answer like any other.
    private def send_probe(bytes : Bytes, spans : Array({Int32, Int32})?, location : Location) : Repeater::Result
      raw = send_with_retries(bytes, spans)
      LOOSE_TRIES.times do
        break if raw.error || !loose?(raw, location) || !pace(pace_interval)
        raw = send_with_retries(bytes, spans)
      end
      raw
    end

    private def loose?(raw : Repeater::Result, location : Location) : Bool
      return false unless (loose = report.loose[location]?) && (status = raw.response.try(&.status))
      loose.includes?(status)
    end

    # Learn the page's own movement from a control. The bands come from a handful of calibration
    # samples, and on a page whose size wanders (an ad slot, a rotating block) four samples
    # routinely land close together: the band is then far too tight, every bucket bisects and
    # names confirm.
    # Measured on a body that varies by up to 300 bytes: 5-7% of runs reported dozens of
    # parameters that do not exist. A control that leaves its band too is the page moving, and
    # the bands grow by how far it left (`Miner.excess`: the excess, on the metrics that moved).
    # A wider band can hide a smaller real effect, so the first time it happens the run says
    # so, with the size.
    private def learn_jitter(location : Location, control : Probe, ref : Baseline::Reference?) : Nil
      more = Miner.excess(report, control, ref, @jitter)
      return if more == {0_i64, 0, 0} || report.size_muted.includes?(location)
      @wary = true
      first = @jitter == {0_i64, 0, 0}
      # Assigned BEFORE the announcement, whose send can park: a second worker's control must
      # be measured against this slack, not add its own on top of it.
      @jitter = {@jitter[0] + more[0], @jitter[1] + more[1], @jitter[2] + more[2]}
      return unless first
      announce("the page's size varies by itself (a control left its band by #{more[0]} bytes, " \
               "#{more[1]} words, #{more[2]} lines) — bands widened, smaller effects may not show")
    end

    # Is `probe`'s quiet difference the candidate's doing, with what `control` taught the run? It
    # was judged against sets frozen at calibration, so a header the origin starts (or stops)
    # sending mid-run — a rate-limit warning, a cookie it no longer sets — or a story that joins
    # the page would nominate every later probe and confirm each one. A made-up name settles it:
    # whatever moved in the CONTROL is the target's doing, and the sets are widened by exactly
    # that (never by the rest of the control, which would undo the per-location scoping).
    private def stands?(probe : Probe, location : Location, control : Probe) : Bool
      Miner.quietly_moved?(report, probe.copy_with(moved: probe.moved.beside(control.moved)), location)
    end

    # ── the target itself changing under the run ────────────────────────────────────

    # When a request was made, and in which of the run's epochs.
    record Moment, epoch : Int32, at : Time::Instant

    # A question that has to be asked again: the target was not itself when it was answered.
    TURNED_ERROR = "the target was not answering as it did when the run began"

    # How often a run puts up with the target turning, for no name it could find: into another page
    # (`@swaps`), before that is taken for the page's own movement, or away, with no name accounted
    # for in between (`@turns`), before the run ends.
    TURNS_MAX = 8
    # How often a target that turned is asked again, with twice the pause each time.
    TURN_TRIES = 6
    # The share of what a page always says that a response has to lack to be another page.
    TURN_LOSS = 0.4

    @epoch = 0
    @turns = 0
    @swaps = 0
    # Names that were left out for turning the target.
    @left_out = 0
    # The names accounted for when the target last went away.
    @accounted = 0
    @turning = Mutex.new
    # When the latest request that was answered as usual was made.
    @usual_at : Time::Instant = Time.instant

    private def moment : Moment
      Moment.new(@epoch, Time.instant)
    end

    private def turned_since?(asked : Moment) : Bool
      asked.epoch != @epoch
    end

    # A probe was answered with a status the target did not use when it was calibrated. nil when
    # that is the probe's doing: something asked AFTER it was answered as usual.
    private def turned_away(location : Location, asked : Moment) : String?
      return TURNED_ERROR if turned_since?(asked)
      return nil if @usual_at > asked.at
      control_after(location, asked).as?(String)
    end

    # Whether a value came back in a page that has nothing to do with the name it was sent under:
    # a login redirect that quotes the URL, since the session ended. Not a question at a location
    # that turns every unknown parameter away, where no answer is the calibrated one.
    private def elsewhere?(probe : Probe, location : Location, asked : Moment) : Bool
      return false if report.reflection_only[location]? || report.expects?(probe.metrics.status, location)
      turned_away(location, asked) == TURNED_ERROR
    end

    # Whether an answer is missing so much of what the page always says that it is another page
    # (a login form behind the same 200).
    private def strayed?(answer : Probe, location : Location) : Bool
      (report.contents[location]?.try(&.loss(answer.moved)) || 0.0) > TURN_LOSS
    end

    # A control was not answered as calibration was. Ask the untouched request whether that is
    # the target's doing: a session that ended, a WAF that has seen enough, a deploy. Everything
    # asked since then has to be asked again — before this, a 403 in the middle of a run made a
    # confirmed parameter of every name behind it.
    # The error when the untouched request got no answer: then nobody knows.
    private def turned?(asked : Moment, location : Location, usual : Bool) : Bool | String
      @turning.synchronize do
        return true if turned_since?(asked) # another worker's check has already found it
        answer = ask_untouched(location)
        return answer if answer.is_a?(String)
        status = answer.metrics.status
        if answered_as_usual?(answer)
          usual && (strayed?(answer, location) ? replaced_page?(location) : passed?(location))
        elsif recovered?(status) && @swaps < TURNS_MAX
          calibrate_again(location)
        else
          wait_for_target(location, "began to answer its own request with HTTP #{status}")
          true
        end
      end
    end

    # A request got no answer. Whether nothing else gets one either: the connection is refused, a
    # deploy, a crash. That is waited out like a target that answers with an error, and what was
    # asked meanwhile is asked again.
    private def gone?(err : String, location : Location, asked : Moment) : Bool
      return false if @stopped || !network_failure?(err)
      @turning.synchronize do
        return true if turned_since?(asked)
        return false if @usual_at > asked.at # somebody has been answered since
        # Twice, as `failure_of` does: one dropped connection is not an outage.
        answer = ask_untouched(location)
        answer = ask_untouched(location) if @config.retries <= 0 && answer.is_a?(String) && network_failure?(answer)
        return false unless answer.is_a?(String) && network_failure?(answer)
        wait_for_target(location, "stopped answering (#{answer})")
        true
      end
    end

    # The run was calibrated against an error page, and the target works now.
    private def recovered?(status : Int32?) : Bool
      !status.nil? && status < 400 && (report.status || 0) >= 400
    end

    private def answered_as_usual?(answer : Probe) : Bool
      status = answer.metrics.status
      status == report.status || (!status.nil? && report.statuses.includes?(status))
    end

    # The answer to the operator's own request, or why there was none.
    private def ask_untouched(location : Location) : Probe | String
      return LimitBackend::STOPPED_ERROR unless pace(pace_interval)
      asked = moment
      raw = send_with_retries(@base, nil)
      raw.error || read(raw, location, [] of {String, String}, asked) || TURNED_ERROR
    end

    # Give a target that does not serve its own request any more time to come back, and end the
    # run when it does not: from here on every answer would be about that, not about a name.
    private def wait_for_target(location : Location, what : String) : Nil
      announce_once("the target #{what} during the run — what it was asked then is asked again")
      pause = {@config.retry_pause, 1.millisecond}.max
      # It drops its requests now and then, and the run gets on between.
      @turns = 0 if @names_done > @accounted
      @accounted = @names_done
      if @turns < TURNS_MAX
        TURN_TRIES.times do
          break if @backend.cap_reached?
          nap(pause)
          break if @stopped
          pause *= 2
          answer = ask_untouched(location)
          next if answer.is_a?(String) || !answered_as_usual?(answer)
          @turns += 1
          @epoch += 1
          return
        end
      end
      @epoch += 1
      return if @stopped || @backend.cap_reached? # the budget ends the run, not the target
      stop
      @events.send(ErrorEvent.new("the target #{what}, and answered with HTTP #{report.status} when the run began — " \
                                  "the rest of the names were not tested"))
    end

    # The same status with another page behind it, twice in a row or only for a moment. False when
    # that happens too often to follow. The error when it could not be found out: the page must
    # not be learned as this one's own movement then.
    private def replaced_page?(location : Location) : Bool | String
      return false if @swaps >= TURNS_MAX
      again = ask_untouched(location)
      return again if again.is_a?(String)
      return calibrate_again(location) if strayed?(again, location)
      answered_as_usual?(again) && it_passed
    end

    # A made-up name was answered with another page and the untouched request was not. The
    # location does that when a second one is too; otherwise it was only for a moment (the login
    # page, until the session was there again), and what was asked in it is asked again.
    private def passed?(location : Location) : Bool | String
      return false if @swaps >= TURNS_MAX
      second = send_control(location, made_up)
      return second if second.is_a?(String)
      return false if !answered_as_usual?(second) || strayed?(second, location)
      it_passed
    end

    private def it_passed : Bool
      announce_once("the target served another page for a moment — what it was asked then is asked again")
      @swaps += 1
      @epoch += 1
      true
    end

    # Go on against what the target serves now. One request at a time, since the other workers
    # still have theirs out.
    private def calibrate_again(location : Location) : Bool | String
      fresh = calibrate(side_by_side: false)
      return LimitBackend::STOPPED_ERROR if @stopped
      return fresh.error || "the target could not be calibrated again" unless fresh.reachable?
      unless report.statuses.includes?(fresh.status) || recovered?(fresh.status)
        wait_for_target(location, "began to answer its own request with HTTP #{fresh.status}")
        return true
      end
      # The page the run began with is back: some of the samples were of one page and some of the
      # other.
      now = ask_untouched(location)
      return now if now.is_a?(String)
      return it_passed if answered_as_usual?(now) && !strayed?(now, location) && !recovered?(now.metrics.status)
      @learned.clear
      adopt(noting(fresh))
      @swaps += 1
      announce_once("the target serves another page than when the run began, so the run was calibrated again")
      true
    end

    private def announce_once(note : String) : Nil
      announce(note) unless @run_notes.includes?(note)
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
        fresh = control.count { |n| !Fingerprint.value_fact?(n) && !own.try(&.includes?(n)) && seen.add?(n) }
        @wary = true if fresh > 0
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
    # so far goes out each time, because they keep only the latest baseline note. The newest goes
    # first: the TUI has one row for it.
    private def announce(sentence : String) : Nil
      r = report
      @run_notes << sentence
      @events.send(BaselineEvent.new(r.stable, r.warning, (@run_notes.reverse + [r.note]).compact.join("; ")))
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
      announce("#{why} at #{place(location)} — response-header findings disabled there")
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

    # Fewest rounds a quiet finding has to reproduce in, all of them.
    QUIET_CONFIRM_ROUNDS = 3

    # Confirm a name nominated ONLY by its response headers or by what the page says. Stricter
    # than `confirm`, because one sample cannot tell a header the name causes from one the origin
    # attaches now and then (a cache hit marker, a tracing header on a sampled request): every
    # round has to show the difference while its own control does not, at least
    # `QUIET_CONFIRM_ROUNDS` times, and there is no Tentative. Measured against a header on 30%
    # of responses, the majority rule reported one name per run or so.
    #
    # A name that does NOT hold up teaches the run something: the headers it was nominated on
    # come and go by themselves, so they join `header_seen` and stop nominating buckets.
    private def confirm_quiet(nominee : Nominee) : Confirmation
      name, location = nominee.name, nominee.location
      epoch = @epoch
      rounds = @config.effective_confirm_rounds
      if rounds <= 0 # confirmation is switched off, as in `confirm`
        return Confirmation.new(Finding.new(name, location, nominee.evidence,
          confidence_for(true, location), nil, nil, 0_i64), 1, 0)
      end
      rounds = {rounds, QUIET_CONFIRM_ROUNDS}.max
      seen = [] of QuietRound
      early = first_rounds(rounds) { quiet_round(name, location) }
      rounds.times do |i|
        round = i < early.size ? early[i] : quiet_round(name, location)
        return unconfirmed(round || LimitBackend::STOPPED_ERROR) unless round.is_a?(QuietRound)
        seen << round
        break unless Miner.quietly_moved?(report, round.probe, location)
      end
      # After the last of them, so it shows whatever changed in the meantime.
      control = control_after(location, seen.last.asked)
      return unconfirmed(TURNED_ERROR) if @epoch != epoch
      control = settled(seen.map(&.probe), location, control) if control.is_a?(Probe)
      return unconfirmed(TURNED_ERROR) if @epoch != epoch
      return unconfirmed(control) if control.is_a?(String)
      return Confirmation.new(nil, 1, 0) unless same_each_time?(seen, control, location)
      quiet_finding(name, seen.last.probe, location, epoch)
    end

    # What a quiet difference that was there each time, and in no control, comes to.
    private def quiet_finding(name : String, probe : Probe, location : Location, epoch : Int32) : Confirmation
      finding = Finding.new(name, location, Evidence::ResponseHeaders, confidence_for(true, location), nil,
        probe.metrics.status, 0_i64)
      return Confirmation.new(finding, 1, 0) if Miner.headers_moved?(report, probe, location)
      alike = moved_by_any?(name, probe, location)
      return unconfirmed(alike) if alike.is_a?(String)
      return unconfirmed(TURNED_ERROR) if @epoch != epoch
      return Confirmation.new(nil, 1, 0) if alike || !Miner.quietly_moved?(report, probe, location)
      @doubted.delete(location)
      Confirmation.new(finding.copy_with(evidence: Evidence::Content, delta: probe.metrics.length - anchor_at(location)), 1, 0)
    end

    # Whether made-up names of the shape of `name` move the page as well, two in a row, and where
    # `probe` did: one that cuts long names, or writes them in its own way, says something new for
    # each. What moved with the first only is the page's own doing, and learned.
    private def moved_by_any?(name : String, probe : Probe, location : Location) : Bool | String
      twin = nil
      2.times do
        twin = twin_of(name, location, twin)
        answer = send_control(location, [{twin, Canary.fresh}])
        return answer if answer.is_a?(String)
        alike = Miner.content_moved?(report, answer, location) && probe.moved.beside?(answer.moved)
        # Also when it did not move: that the page printed this name tells what to make of the other.
        report.contents[location]?.try(&.learn(answer.moved))
        return false unless alike
      end
      true
    end

    # How many made-up names are looked at for one the page has said no piece of.
    TWIN_TRIES = 16

    # A made-up name for `name`, another one than `before`. What the page said of that one is known by
    # now, so this has to give a page that cuts names something new to say wherever it cuts:
    # `authorizatimq` and `authorizatimx` are one name to a page that prints twelve letters.
    private def twin_of(name : String, location : Location, before : String?) : String
      content = report.contents[location]?
      tries = 0
      loop do
        twin = Canary.near(name)
        next if twin == before
        tries += 1
        return lent(twin, name) if tries == TWIN_TRIES || !content.try(&.said_piece?(twin, name))
      end
    end

    # Fewest rounds in which the page has to leave a name out.
    UNLISTED_ROUNDS = 2

    # Confirm a name the page does not mention. Each round carries a made-up one of the same shape
    # beside it, which the page has to mention: one that drops long names, or writes `page_size`
    # in its own way, treats both alike.
    private def confirm_unlisted(nominee : Nominee) : Confirmation
      name, location = nominee.name, nominee.location
      epoch = @epoch
      rounds = @config.effective_confirm_rounds
      status = report.reference_for(location).try(&.probe.metrics.status) || report.status
      finding = Finding.new(name, location, Evidence::Content, confidence_for(true, location), nil, status, 0_i64)
      return Confirmation.new(finding, 1, 0) if rounds <= 0 # switched off, as in `confirm`
      rounds = {rounds, UNLISTED_ROUNDS}.max
      early = first_rounds(rounds) { unlisted_round(name, location) }
      rounds.times do |i|
        left_out = i < early.size ? early[i] : unlisted_round(name, location)
        return unconfirmed(left_out || LimitBackend::STOPPED_ERROR) unless left_out.is_a?(Bool)
        return Confirmation.new(nil, 1, 0) unless left_out
      end
      # A word the page also uses itself: whether it did in these answers, one without the name shows.
      if (usual = report.listings[location]?.try(&.usual(name))) && usual > 0
        control = control_after(location, moment)
        return unconfirmed(control) if control.is_a?(String)
        return Confirmation.new(nil, 1, 0) if report.listings[location]?.try(&.usual(name)) != usual
      end
      @epoch == epoch ? Confirmation.new(finding, 1, 0) : unconfirmed(TURNED_ERROR)
    end

    # Rounds a name has to get past a location that refuses unknown ones in.
    KNOWN_ROUNDS = 3

    # Rounds more for those in which the made-up name was not refused.
    KNOWN_SPARE = 2

    # Confirm a name at a location that refuses the ones it does not know. Each round sends it by
    # itself and then a made-up one of the same shape, and compares the two answers with each
    # other: what the refusal has changed since it was calibrated (its clock), and what it says to
    # any name like this one, is in both.
    private def confirm_known(nominee : Nominee) : Confirmation
      name, location = nominee.name, nominee.location
      epoch = @epoch
      rounds = @config.effective_confirm_rounds <= 0 ? 1 : {@config.effective_confirm_rounds, KNOWN_ROUNDS}.max
      answers = [] of Probe
      strays = [] of Int32?
      while answers.size < rounds
        apart = known_round(name, location, answers, strays)
        return unconfirmed(apart) if apart.is_a?(String)
        return unconfirmed(TURNED_ERROR) if @epoch != epoch
        unless apart
          learn_loose(location, nominee.status)
          return Confirmation.new(nil, 1, 0)
        end
        return let_in(location, strays.last) if strays.size >= KNOWN_SPARE
      end
      answer = answers.find { |probe| !failing?(probe, location) } || answers.last
      status = answer.metrics.status
      evidence = report.ordinary?(status, location) ? Evidence::Content : Evidence::Status
      Confirmation.new(Finding.new(name, location, evidence, confidence_for(true, location), nil, status, 0_i64), 1, 0)
    end

    # False when `name` was refused as the made-up one was. Otherwise its answer joins `answers`,
    # or `strays` the status of a made-up one that was not refused.
    private def known_round(name : String, location : Location, answers : Array(Probe), strays : Array(Int32?)) : Bool | String
      answer = alone(name, location)
      return answer if answer.is_a?(String)
      return false if refused_as_calibrated?(answer, name, location)
      twin = like(name)
      other = alone(twin, location, control: true)
      return other if other.is_a?(String)
      if !report.ordinary?(other.metrics.status, location)
        strays << other.metrics.status
      elsif apart?(name, answer, twin, other, location)
        answers << answer
      else
        return false
      end
      true
    end

    # Made-up names of the same shape are let in as well, or the location no longer refuses any (or
    # answers with an error now), which a control shows.
    private def let_in(location : Location, status : Int32?) : Confirmation
      control = control_after(location, moment)
      return unconfirmed(control) if control.is_a?(String)
      return Confirmation.new(nil, 1, 0) if status && status < 500
      unconfirmed("a made-up name was answered with HTTP #{status}")
    end

    private def failing?(answer : Probe, location : Location) : Bool
      status = answer.metrics.status
      !report.ordinary?(status, location) && (status.nil? || status >= 500)
    end

    # Whether an answer to one name by itself is, for all calibration knows, the refusal of an
    # unknown one: then no made-up name has to be asked.
    private def refused_as_calibrated?(answer : Probe, name : String, location : Location) : Bool
      return false unless report.ordinary?(answer.metrics.status, location) && answer.unlisted.empty?
      lone = report.lone[location]?
      return false if lone.try(&.content.try(&.lacks?(answer.moved)))
      # Refusals that print names print this one too.
      lone.try(&.listing) ? true : printed(answer, name) == 0
    end

    # Whether the answers to two names, each by itself, tell them apart, `like` being a refusal: by
    # the status, by a name that is missing where the other one is printed or printed where the
    # other one is missing, or by something the refusal says and this answer does not.
    private def apart?(name : String, answer : Probe, twin : String, like : Probe, location : Location) : Bool
      return true if answer.metrics.status != like.metrics.status
      return true if !answer.unlisted.empty? && like.unlisted.empty?
      return true if printed(answer, name) > printed(like, name) && printed(like, twin) == 0
      return false unless content = report.lone[location]?.try(&.content)
      content.lacks?(answer.moved.copy_with(missing: answer.moved.missing - like.moved.missing))
    end

    private def printed(answer : Probe, name : String) : Int32
      answer.page.try { |page| Listing.counts(page.body, [name])[0] } || 0
    end

    # What a location that refuses unknown names says to `name` with nothing beside it.
    private def alone(name : String, location : Location, control : Bool = false) : Probe | String
      return LimitBackend::STOPPED_ERROR unless pace(pace_interval)
      asked = moment
      pair = [{name, Canary.fresh}]
      bytes, spans = inject(location, pair, nil, control: control)
      raw = send_probe(bytes, spans, location)
      if err = raw.error
        return err
      end
      return TURNED_ERROR if turned_since?(asked)
      probe = @reader.probe(raw)
      return probe unless (page = probe.page) && report.ordinary?(probe.metrics.status, location)
      @usual_at = asked.at if asked.at > @usual_at
      return probe unless lone = report.lone[location]?
      probe.copy_with(moved: lone.content.try(&.read(page.body, pair)) || Content::NONE,
        unlisted: lone.listing.try(&.unlisted(page.body, pair)) || [] of String)
    end

    # Whether the page leaves `name` out and mentions the made-up one, or the error when it has no
    # answer to that.
    private def unlisted_round(name : String, location : Location) : Bool | String
      return LimitBackend::STOPPED_ERROR unless pace(pace_interval)
      asked = moment
      twin = like(name)
      pair, beside = [{name, Canary.fresh}], [{twin, Canary.fresh}]
      bytes, spans = inject(location, pair, report.reference_for(location), beside: beside)
      raw = send_probe(bytes, spans, location)
      if err = raw.error
        return err
      end
      return TURNED_ERROR unless probe = read(raw, location, pair + beside, asked)
      status = probe.metrics.status
      unless report.ordinary?(status, location)
        return turned_away(location, asked) || "the response changed during confirmation (HTTP #{status})"
      end
      probe.unlisted.includes?(name) && !probe.unlisted.includes?(twin)
    end

    # Whether every round differs in the same way, with what the control taught the run.
    private def same_each_time?(seen : Array(QuietRound), control : Probe, location : Location) : Bool
      # A round answered like the baseline: the headers the others were nominated on and this
      # response does not carry came and went with the name in the request, so they are noise,
      # and learned as such. One it still carries is left alone.
      if calm = seen.find { |round| !stands?(round.probe, location, control) }
        nominated = seen.flat_map { |round| unexplained_headers(round.probe, location) }
        report.header_seen.try(&.concat(nominated.reject { |n| calm.probe.headers.includes?(n) }))
        return false
      end
      # A parameter does the same thing each time it is sent. Text that differs in one way now
      # and in another then is the page's.
      seen.all? { |round| Miner.headers_moved?(report, round.probe, location) } ||
        seen.all?(&.probe.moved.like?(seen.first.probe.moved))
    end

    # One answered confirm round of quiet evidence.
    record QuietRound, probe : Probe, asked : Moment

    # One confirm round of quiet evidence, or the error when it has no answer to judge.
    #
    # The question is asked of the HEADERS and the TEXT, not of `decide`'s kind, which names them
    # only when every metric is calm: a round carrying the header plus a length blip is still a
    # hit. But a round that answered with a different page altogether (a one-off 502) says
    # nothing about the name either way — it is asked once more, and is then an error, never a
    # miss, or one bad response would teach the whole run that a real parameter's header is
    # noise.
    private def quiet_round(name : String, location : Location) : QuietRound | String
      failed = LimitBackend::STOPPED_ERROR
      2.times do
        return failed unless pace(pace_interval)
        asked = moment
        ref = report.reference_for(location)
        pair = [{name, Canary.fresh}]
        bytes, spans = inject(location, pair, ref)
        raw = send_probe(bytes, spans, location)
        if err = raw.error
          return err
        end
        return TURNED_ERROR unless probe = read(raw, location, pair, asked)
        # The slack already learned this run. Without it a body inside that slack is still
        # Length, and a miss is reported as a different page.
        kind = redecide(probe, pair, location, ref).kind
        # A different STATUS is a different page, and it is asked first: an error page lacks the
        # baseline's constant headers, so its headers always "moved" and it would otherwise pass
        # for a confirming round.
        if kind.status?
          turned_away(location, asked).try { |turned| return turned }
        elsif kind.none? || kind.quiet? || Miner.quietly_moved?(report, probe, location)
          return QuietRound.new(probe, asked)
        end
        failed = "the response changed during confirmation (HTTP #{probe.metrics.status})"
      end
      failed
    end

    # A confirmation that could not be carried out: untested when the failure counts, unmarked
    # when it was the cap or a stop. Never "tested and clean", and nothing is learned from it.
    private def unconfirmed(err : String) : Confirmation
      return Confirmation.new(nil, 0, 0, again: true) if err == TURNED_ERROR
      Confirmation.new(nil, 0, count_confirm_error(err), error: err)
    end

    # The header names `probe` carries that neither the baseline nor this location's control did.
    private def unexplained_headers(probe : Probe, location : Location) : Array(String)
      return [] of String unless seen = report.header_seen
      own = report.header_controls[location]?
      probe.headers.reject { |n| Fingerprint.value_fact?(n) || seen.includes?(n) || own.try(&.includes?(n)) }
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
                              evidence : Evidence, witnessed : Bool = true) : Round | String?
      return nil unless pace(pace_interval)
      canary = Canary.fresh
      pair = [{name, canary}]
      witness = evidence.reflection? && witnessed ? witness_at(location, ref) : [] of {String, String}
      asked = moment
      # Same span-protection as the main loop — the confirm re-send injects the same name.
      bytes, spans = inject(location, pair, ref, beside: witness)
      raw = send_probe(bytes, spans, location)
      if err = raw.error
        # The name was answered with others beside it, so the made-up one may be what failed.
        return err if witness.empty? || uncounted?(err)
        return confirm_round(name, location, ref, evidence, witnessed: false)
      end
      return TURNED_ERROR unless probe = read(raw, location, pair + witness, asked)
      grpc = Fuzz::GrpcVerdict.response_wire(raw.head, raw.body)
      if evidence.reflection?
        if err = echo_error(probe, witness, location, asked)
          return err
        end
        return Round.new(canary, probe, redecide(probe, pair, location, ref), grpc)
      end
      decision = judge(probe, redecide(probe, pair, location, ref), pair, location, ref, asked)
      decision.unjudged || Round.new(canary, probe, decision, grpc)
    end

    # Why a round of a reflection says nothing, if so. It is judged by its canary, with no control
    # that could fail and take the round with it, except for two pages that print it back
    # whatever the name is: a redirect to the login form, which quotes the whole URL, and one the
    # made-up `witness` came back in as well. That one either prints everything it is sent now,
    # or the name makes it (`debug`): a control, which is without it, tells and is learned from.
    private def echo_error(probe : Probe, witness : Array({String, String}), location : Location,
                           asked : Moment) : String?
      return TURNED_ERROR if elsewhere?(probe, location, asked)
      usual = report.echoes[location]? || 0
      return nil unless witness.any? { |(_, value)| probe.times(value) > usual }
      control_after(location, asked).as?(String)
    end

    # A made-up parameter to send beside a name whose value came back: a page that has started to
    # print everything it is sent returns both. None where the target turns made-up names away,
    # or accepts one parameter at a time.
    private def witness_at(location : Location, ref : Baseline::Reference?) : Array({String, String})
      width = ref ? ref.width : report.width_for(location) || 1
      return [] of {String, String} if width < 2 || report.reflection_only[location]?
      Canary.bogus_batch(1, Baseline::CONTROL_NAME_LEN).zip(Canary.fresh_batch(1))
    end

    private def quiet_takeover?(decision : Decision, evidence : Evidence, hits : Int32) : Bool
      hits == 0 && decision.kind.quiet? && !evidence.reflection?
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
    private def round_hit?(decision : Decision, evidence : Evidence, name : String) : Bool
      # A round that differs only in its headers or its text is not a hit here: that evidence
      # has a stricter confirmation of its own (`confirm_quiet`), and one such round must not
      # relabel a name nominated on something else. A reflection is judged by its canary, which
      # a new header can perfectly well carry (`Set-Cookie: lang=<canary>`).
      return false if decision.kind.quiet? && !evidence.reflection?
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
      in DiffKind::Content then Evidence::Content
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
      (encoded_name_bytes(spelled(loc, n), loc) + value_bytes(loc) + 2) * (loc.json? ? json_nodes : 1)
    end

    private def value_bytes(loc : Location) : Int32
      value = @value
      value.is_a?(String) ? {encoded_name_bytes(value, loc), Canary::LEN}.max : Canary::LEN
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
    # `beside` goes out with them and is nobody's candidate.
    private def inject(location : Location, pairs : Array({String, String}), ref : Baseline::Reference?,
                       control : Bool = false, beside : Array({String, String}) = [] of {String, String}) : {Bytes, Array({Int32, Int32})}
      padded = pad_pairs(pairs + beside, ref)
      if sent = ledger
        control ? sent.record_control(pairs) : sent.record(location, pairs.map { |(name, value)| {spelled(location, name), value} }, @depth)
        sent.record_control(padded[pairs.size..])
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
        record_finding(Finding.new(hit.name, hit.location, Evidence::Stored, confidence, hit.canary, status, 0_i64), hit.name)
      end
      ledger.note = "restore #{hits.map(&.name).join(", ")}: the target stored gori's value there"
    end

    # What the target holds after one more write that carries only a made-up name. An endpoint
    # that replaces the object on every write no longer holds the calibration's control, so
    # without this every name of the last bucket read as stored. nil when it could not be asked.
    private def read_back_control(request : Bytes, hits : Array(ReadBack::Hit)) : Set(String)?
      hits.map { |hit| {hit.depth, hit.location} }.uniq!.each do |(depth, location)|
        go_to(depth)
        return nil if control_error(location)
      end
      seen = read_back_canaries(request)
      seen.is_a?(String) ? nil : seen[1]
    end

    # The read-back's status and the canaries in it, or why it cannot be judged. No verbatim
    # span, like the baseline: a draft's `$SESSION` has to resolve here as it did in the probes.
    private def read_back_canaries(request : Bytes) : {Int32, Set(String)} | String
      raw = pace(pace_interval) ? send_with_retries(request, nil) : nil
      return "failed (#{raw.try(&.error) || LimitBackend::STOPPED_ERROR})" if raw.nil? || raw.error
      probe = @reader.probe(raw)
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
      (mine + pad - ref.name_bytes + value_delta(pairs, loc)) * (loc.json? ? json_nodes : 1)
    end

    # The same of the values, where each name has its own. The control has the pool's in turn, and so
    # does the padding behind the pairs.
    private def value_delta(pairs : Array({String, String}), loc : Location) : Int32
      return 0 unless likely = @value.as?(LikelyValues)
      delta = 0
      pairs.each_with_index do |(name, _), i|
        delta += encoded_name_bytes(likely.for(name, i), loc) - encoded_name_bytes(likely.pool[i % likely.pool.size], loc)
      end
      delta
    end

    private def seams_of(pairs : Array({String, String})) : Int32
      pairs.sum(0) { |(name, _)| Miner.seams(name) }
    end

    # Only query/form encode at all; everywhere else the name's own `bytesize` is the answer.
    private def encoded_name_bytes(n : String, loc : Location) : Int32
      loc.query? || loc.form? ? Inject.encoded_size(n) : n.bytesize
    end

    # Another spelling of what the request has (`id` for its `Id`) makes a difference wherever names are
    # read in any case. Those go out by themselves, so that no other name is suspected for them.
    private def initial_buckets(loc : Location, names : Array(String)) : Array(Task)
      again, others = names.partition { |name| folded_at(loc).includes?(spelled(loc, name).downcase) }
      buckets_of(loc, again) + buckets_of(loc, others)
    end

    private def buckets_of(loc : Location, names : Array(String)) : Array(Task)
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
    private def valid_names_for(loc : Location, depth : Int32 = @depth) : Array(String)
      @valid[{loc, depth}] ||= compute_valid_names(loc, container(loc, depth))
    end

    # Memoized: `@base` is fixed for the run and `@names` once the page was read
    # (`take_page_names`), so this answer cannot change — and it was recomputed over the WHOLE
    # wordlist on every call, including the two coverage accessors (`skipped_names`,
    # `present_names`) that a live surface polls while the run is going (MCP `mine_status`, the
    # TUI tab). A 100k-name user wordlist made each poll a full re-filter of the list, per
    # location, for a number that never moves.
    private def compute_valid_names(loc : Location, container : Inject::Container?) : Array(String)
      present, inside = present_at(loc), @containers[loc]? || [] of Inject::Container
      if container
        names = carriable_names_for(loc).compact_map do |n|
          container.name_of(n) || (n unless n.includes?('[') || inside.any?(&.name_of(n)))
        end
        return names.uniq!.reject! { |n| present.includes?(container.field(n)) }
      end
      return carriable_names_for(loc) if present.empty?
      # One that says itself which container it belongs in goes there, with the names like it: beside
      # them, an answer that is about the others would hide it.
      carriable_names_for(loc).reject { |n| present.includes?(as_present(n, loc)) || inside.any?(&.name_of(n)) }
    end

    # Header field names are case-insensitive, so `X-Api-Key` in the request rules out a
    # wordlist's `x-api-key`; every other location's namespace is byte-exact.
    private def as_present(name : String, loc : Location) : String
      loc.headers? ? name.downcase : name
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
      when Location::Headers                      then @names.select { |n| carriable?(n, loc) }.uniq!(&.downcase)
      when Location::Cookies, Location::Multipart then @names.select { |n| carriable?(n, loc) }
      else                                             @names
      end
    end

    private def carriable?(name : String, loc : Location) : Bool
      case loc
      when Location::Headers   then Inject.valid_header_name?(name)
      when Location::Cookies   then Inject.valid_cookie_name?(name)
      when Location::Multipart then Inject.valid_multipart_name?(name)
      else                          true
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
        n = @present_count[loc] ||= carriable_names_for(loc).count { |name| present_at(loc).includes?(as_present(name, loc)) }
        n > 0 ? {loc, n} : nil
      end
    end

    @present_count = {} of Location => Int32

    # The wordlist size BEFORE any per-location filtering — the denominator a `skipped`
    # count is only meaningful against.
    def candidate_names : Int32
      @names.size
    end

    # ── counters / events ───────────────────────────────────────────────────────────

    private def report : Baseline::Report
      @report || raise("baseline not calibrated")
    end

    private def record_finding(finding : Finding, name : String = spelled(finding.location, finding.name)) : Nil
      key = {finding.location, name}
      return if @seen.includes?(key)
      @seen << key
      @found += 1
      case value = @value # no canary went out with it
      in String       then finding = finding.copy_with(value: value, canary: nil)
      in LikelyValues then finding = finding.copy_with(value: value.of(finding.name), canary: nil)
      in Nil
      end
      @events.send(FindingEvent.new(finding.copy_with(name: name))) # blocking — never drop a finding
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
        @request_macro.try(&.tally), @names_untested, passes)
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
          @drops ||= attempts > 0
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
        # between the two calls.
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
