require "../store"
require "../ql"
require "../outbound"
require "../scope"
require "../host_overrides"
require "../settings"
require "./issue"
require "./passive"
require "./active"
require "./out_of_band"
require "./planted"
require "./from_repeater"
require "./group"
# For `Analyzer::WS_MSG_CAP`: the headless WS read pages in the SAME batch size as the live
# analyzer, so the two readers cannot drift into different coverage (see `scan_ws_frames`).
require "./analyzer"
require "../plural"

module Gori
  module Probe
    # Presentation-free scan orchestrator shared by `gori run probe` (CLI) and the MCP
    # probe_scan tool: scan captured History flows + Repeater tabs for Detections, passively
    # by default and — when `active` — also running the light-touch active checks. `scan_all`
    # returns findings grouped as it scans (`Probe::Grouper`); rendering lives in the callers.
    #
    # Active scope gating goes through the ONE seam every surface shares (Gori::Outbound),
    # in its usual two layers: Layer-1 (`outbound.allows?`) only SENDS to a flow the project
    # scope INCLUDES, bypassable with allow_unscoped; Layer-2 ALWAYS hands the same Outbound
    # to Active.analyze, whose sender hard-blocks a Sandbox/exclude even under allow_unscoped.
    # `scope`/`allow_unscoped` stay the public arguments (the CLI and MCP both pass them as
    # loaded); the decision object is built once here so neither caller can build a different one.
    module Scan
      extend self

      # One ACTIVE-send budget for a whole scan. `scan_repeaters` had none at all, so an MCP
      # `probe_scan active:true` could send far past its own `PROBE_ACTIVE_MAX_FLOWS`: repeater
      # tabs are unbounded (`store.repeaters` is an uncapped SELECT and `create_repeater` can
      # mint them) and the 14 rules cost 33 requests per tab, 47 under `aggressive`. Shared
      # rather than per-half so the cap means what its name says.
      class Budget
        def initialize(@remaining : Int32?)
        end

        # Consumes one unit, or false when none is left.
        def take? : Bool
          n = @remaining || return true
          return false if n <= 0
          @remaining = n - 1
          true
        end

        # A unit that was taken for a flow nobody was asked about after all.
        def give_back : Nil
          @remaining.try { |n| @remaining = n + 1 }
        end

        # A flow went without its probes for want of a unit.
        def refuse : Nil
          @exhausted = true
        end

        # Whether the cap actually STOPPED a send. `ids.size > limit` is not the same question:
        # the ids are counted before the scope allowlist and the has-a-response filter, so a
        # project with 600 captured flows of which 5 are in scope reported truncated coverage
        # for a scan that covered everything.
        def exhausted? : Bool
          @exhausted
        end

        @exhausted = false
      end

      # Opt-in write-back of a scan's findings into `probe_issues` (#1392) — the table the live
      # Analyzer fills and triage (`probe_issues` / dismiss / promote) reads. A headless scan
      # only REPORTS by default, so a project nobody opened in the TUI had findings in every
      # scan and none to triage. Passed in by the caller and read back afterwards, the way
      # `Budget` is, so `scan_all` keeps its return shape.
      #
      # The rows merge exactly as the Analyzer's do (`Store#upsert_probe_issues`): keyed by
      # (code, host), `affected` deduplicated, severity raised to the max, a hard-deleted pair's
      # suppression honoured, and a dismissed row left dismissed. `hit_count` counts
      # OBSERVATIONS, so rescanning flows that were already persisted adds to it — the same
      # thing a TUI restart's catch-up sweep does.
      class Persist
        # Detections handed to the store, and whether that write committed.
        getter detections = 0
        # Proving requests filed as History flows (`Probe::Proof`).
        getter proofs = 0
        getter? committed = false
        # False until `write` ran — a stopped scan never writes, and says so by this.
        getter? attempted = false

        def write(store : Store, dets : Array(Detection)) : Nil
          @attempted = true
          @detections = dets.size
          # `with_source` normalises a synthetic flow id 0 to nil, as `Analyzer#persist` does.
          # Each active finding's proving request goes into History first, so its row can name it.
          sourced = Proof.record(store, dets.map { |d| Probe.with_source(d) })
          @proofs = sourced.count(&.proof_flow_id)
          @committed = store.upsert_probe_issues(sourced)
        end
      end

      # The operator's Rules sub-tab config: built-ins turned off (by RuleInfo#id) + the merged
      # global+project custom match rules. A headless scan MUST honour both or it diverges from
      # what the same project shows in the TUI — a disabled built-in would come back, and a
      # custom rule would never fire at all. The Analyzer reads its config through this too,
      # so both share the "a broken/locked DB degrades to the built-in defaults" rescue.
      # `degraded` is true when the disabled-rule set could NOT be read. It matters because
      # that set is the only thing standing between an ACTIVE rule the operator switched off
      # and a real request going out: the rescue below returns an EMPTY set, which reads as
      # "nothing is disabled" — a fail-OPEN on the one half of this config that authorises
      # traffic. Passive analysis is request-free and degrades harmlessly (it just applies the
      # built-in defaults, which is what the comment above always described); ACTIVE does not,
      # so `Scan` skips it and says so rather than sending probes the operator turned off.
      record RuleConfig, disabled : Set(String), custom : Array(CustomRule), degraded : Bool = false do
        def self.load(store : Store) : RuleConfig
          disabled, ok = load_disabled(store)
          new(disabled, load_custom(store), degraded: !ok)
        end

        # {the set, whether it was actually read}. The pair is the whole point — an empty set
        # from a broken store and an empty set from a project with nothing disabled are the
        # same value and must not mean the same thing.
        private def self.load_disabled(store : Store) : {Set(String), Bool}
          {store.probe_disabled_rules_strict, true}
        rescue DB::Error | SQLite3::Exception | JSON::ParseException
          # `probe_disabled_rules` now RAISES a parse failure too (it used to swallow it into an
          # empty set, which made this rescue — and the whole `degraded` flag — dead code).
          {Set(String).new, false}
        end

        private def self.load_custom(store : Store) : Array(CustomRule)
          Probe.custom_rules(store)
        rescue DB::Error | SQLite3::Exception
          [] of CustomRule
        end
      end

      # The active half of a scan: the gate an item has to pass, and its probes. One home for both
      # the flows and the Repeater tabs, which had been spelling the gate out twice. The order
      # inside it is load-bearing: `Budget#take?` CHARGES, so it comes last. Asking it for an
      # item the scope would have refused, or that sends nothing new, spends the cap on a send
      # that never happens and makes `exhausted?` report a truncation that truncated nothing
      # (see `Budget#exhausted?`).
      #
      # The scan reads the items in order and offers each here; `concurrency` workers probe them,
      # one host each (`Active::HostQueue`). What a host is sent, and in which order, does not
      # depend on that number, nor does the report: see `deliver` for the findings and `admit`
      # for the cap.
      private class ActiveHalf
        # One item to probe: a captured flow, read again when its turn comes, or a Repeater tab.
        # `again` in the second pass, and `cut_short` when the first one had begun with it.
        private record Job, site : Active::Breaker::Site, flow_id : Int64?,
          repeater_id : Int64? = nil, tab : Store::FlowDetail? = nil, keys : Array(UInt64) = [] of UInt64,
          again : Bool = false, cut_short : Bool = false

        # Surfaces the queued flows will probe, and those that were probed (`Plan#dedup_key`s).
        # Without them a project holding 200 captures of `GET /api/items?page=` sent every rule's
        # probes 200 times, and — worse — spent 200 units of `active_limit` on one surface, so the
        # distinct endpoints after it were never probed at all while the scan reported itself
        # complete.
        @claimed = Set(UInt64).new
        @seen = Set(String).new
        # The flows that only repeat surfaces of others, by their surfaces, for `take_over`.
        @repeats = {} of Array(UInt64) => Array(Int64)
        # Surfaces of the flows that were given up for good.
        @silent = Set(UInt64).new
        # Flows waiting for a unit of the budget, in capture order.
        @parked = Deque(Job).new
        # Flows the breaker cut short or skipped, for `revisit`.
        @unanswered = [] of Job
        @early : Array(Detection)? = [] of Detection
        @proved = {} of {String, String} => Store::Severity
        @failure : Exception? = nil
        @workers = 0

        # `sink` takes the findings, and `done` hears of every item that was probed.
        def initialize(@store : Store, @active : Bool, @cfg : RuleConfig, @outbound : Outbound,
                       @verify_upstream : Bool, @overrides : Gori::HostOverrides?,
                       @opts : Active::Options, @budget : Budget, @breaker : Active::Breaker,
                       @coverage : Active::Coverage?, @on_error : Proc(String, Exception, Nil)?,
                       @concurrency : Int32, @stop : Proc(Bool), @sink : Proc(Array(Detection), Nil),
                       @done : Proc(Nil))
          @wire = Active::Wire.new
          @jobs = Active::HostQueue(Job).new { @concurrency }
        end

        # Queue a captured flow. False when there is nothing to send for it, as for one that only
        # repeats surfaces of the flows before it.
        def flow(detail : Store::FlowDetail) : Bool
          return false unless allowed?(detail)
          keys, fresh = Active.claim(detail, @opts, @cfg.disabled, @claimed)
          if fresh
            admit(Job.new(Active::Breaker.site(detail.row), detail.row.id, keys: keys))
          elsif !keys.empty?
            (@repeats[keys] ||= [] of Int64) << detail.row.id
          end
          fresh
        end

        # Queue a Repeater tab. Each is an operator-authored request, probed on its own terms
        # rather than deduped against the flows.
        def repeater(detail : Store::FlowDetail, repeater_id : Int64, flow_id : Int64?) : Bool
          return false unless allowed?(detail)
          admit(Job.new(Active::Breaker.site(detail.row), flow_id, repeater_id, detail))
          true
        end

        # The store failed under a worker, so the items to come would fail too.
        def failed? : Bool
          !@failure.nil?
        end

        # Every item was offered: wait for the probes, and raise what a worker could not handle.
        def finish : Nil
          if early = @early
            @early = nil
            @sink.call(early)
          end
          @jobs.drain
          revisit
          @jobs.drain
          take_over
          @jobs.drain
          leave_parked unless @stop.call
          @failure.try { |ex| raise ex }
        end

        # Send the workers home. Waits for the ones in the middle of an item, since the caller is
        # about to close the store they write to.
        def close : Nil
          @jobs.close
          @jobs.drain
        end

        # The cap is charged in this order, whichever host is faster, so that two runs of one scan
        # probe the same flows.
        private def admit(job : Job) : Nil
          @parked.empty? && @budget.take? ? enqueue(job) : (@parked << job)
        end

        private def enqueue(job : Job) : Nil
          if @workers < @concurrency
            @workers += 1
            spawn(name: "probe-scan-worker") { work }
          end
          @jobs.push(Active::HostQueue.host(job.site[1], @overrides), job)
        end

        private def work : Nil
          while taken = @jobs.take
            host, job = taken
            begin
              @stop.call ? @jobs.close : attempt(job)
            ensure
              @jobs.release(host)
            end
          end
        end

        private def attempt(job : Job) : Nil
          held?(job) ? put_off(job) : run(job)
          @done.call unless job.again
        rescue ex : DB::Error | SQLite3::Exception
          # The store is the substrate, not one flow's data: see the reader's twin of this.
          @failure ||= ex
          @jobs.close
        rescue ex
          @on_error.try &.call(job.repeater_id.try { |id| "repeater #{id}" } || "flow #{job.flow_id}", ex)
          @done.call unless job.again
        end

        private def held?(job : Job) : Bool
          @breaker.held?(Active::Breaker.origin(job.site, @overrides))
        end

        private def run(job : Job) : Nil
          detail = job.tab || job.flow_id.try { |id| @store.get_flow_for_scan(id, Passive::Context::BODY_CAP) }
          return spare(job) if detail.nil? || (job.again && !Active.fresh?(detail, @opts, @cfg.disabled, @seen))
          gave_up = false
          deliver(probe(detail, job, -> { gave_up = true; nil }))
          return unless gave_up
          if job.again || job.tab
            @silent.concat(job.keys)
            @coverage.try(&.gave_up(detail.row))
          else
            @unanswered << job.copy_with(cut_short: true)
          end
        end

        # An origin on hold is asked nothing.
        private def put_off(job : Job) : Nil
          job.again || job.tab ? skipped(job) : (@unanswered << job)
          spare(job)
        end

        # Nothing was sent for it, so its unit goes to the next flow that waits for one.
        private def spare(job : Job) : Nil
          return if job.cut_short # spent the first time
          (waiting = @parked.shift?) ? enqueue(waiting) : @budget.give_back
        end

        private def skipped(job : Job) : Nil
          @silent.concat(job.keys)
          row = job.tab.try(&.row) || job.flow_id.try { |id| @store.flow_row(id) }
          @coverage.try &.gave_up(row) if row
        end

        # Once more at the end of the flows, for an origin that was only away for a while: `@seen`
        # keeps the checks already made. One that is still silent costs a request to find out. The
        # flows nobody asked go first: those that were cut short may be endpoints that hold every
        # request open, on an origin that answers all the others.
        private def revisit : Nil
          return if @unanswered.empty? || @stop.call
          @breaker.end_holds
          @unanswered.sort_by! { |job| {job.cut_short ? 1 : 0, job.flow_id || 0_i64} }
          @unanswered.each do |job|
            job = job.copy_with(again: true)
            job.cut_short ? enqueue(job) : admit(job)
          end
        end

        # A flow takes its surfaces when it is queued, and may then probe fewer: it was deleted
        # meanwhile, or a rule found nothing to send for it (`SourcemapActive` and an inline map).
        # The flows passed over for it get their turn then. Those of a silent endpoint do not.
        private def take_over : Nil
          return if @repeats.empty? || failed? || @stop.call
          @seen.each { |key| @claimed.delete(key.hash) }
          @silent.each { |key| @claimed.delete(key) }
          return if @claimed.empty?
          ids = [] of Int64
          @repeats.each { |keys, flows| ids.concat(flows) if keys.any? { |key| @claimed.includes?(key) } }
          ids.sort!.each do |id|
            row = @store.flow_row(id) || next
            admit(Job.new(Active::Breaker.site(row), id, again: true))
          end
        end

        # The flows no unit was left for. One whose origin is on hold would not have used it.
        private def leave_parked : Nil
          @parked.each do |job|
            held?(job) ? skipped(job) : @budget.refuse
            @done.call unless job.again
          end
        end

        # A host's findings arrive in the order of its flows, and a group of the report belongs to
        # one host, so the workers may interleave. The passive half is another matter: a few codes
        # come from both halves, and the first finding of a group gives it its evidence. So the
        # probes' findings wait until the reader is done, without the proofs nobody will file.
        private def deliver(found : Array(Detection)) : Nil
          return if found.empty?
          return @sink.call(found) unless early = @early
          found.each { |d| early << Scan.lean(d, @proved) }
        end

        # `!@cfg.degraded`: the disabled-rule set could not be read, so gori does not know which
        # ACTIVE rules the operator switched off — see `RuleConfig`. What will not be tested on
        # an item is noted before asking whether it is `fresh?`: one that is not is exactly one
        # whose unrun checks have to be reported.
        private def allowed?(detail : Store::FlowDetail) : Bool
          return false unless @active && !@cfg.degraded
          unless in_scope?(detail.row)
            @coverage.try &.outside(detail.row)
            return false
          end
          @coverage.try &.consider(detail, @opts, @cfg.disabled)
          true
        end

        # Gate on the port-less scope URL Layer 2 / History / SQL already share — `FlowRow#url`
        # embeds a non-default port, so a string/regex include of `https://acme.test/` would miss
        # `https://acme.test:8443/…` and silently skip every active probe on that origin while the
        # lens still shows it in-scope.
        private def in_scope?(row : Store::FlowRow) : Bool
          !@outbound.check_request(row.scheme, row.host, row.target, row.port).blocked?
        end

        private def probe(detail : Store::FlowDetail, job : Job, on_give_up : Proc(Nil)) : Array(Detection)
          found = Active.analyze(detail, @verify_upstream, Analyzer::ACTIVE_TIMEOUT, outbound: @outbound,
            overrides: @overrides, opts: @opts, disabled: @cfg.disabled, on_error: @on_error,
            on_oob: oob_sink(detail.row, job.flow_id), on_plant: plant_sink(detail.row, job.flow_id),
            seen: job.tab ? nil : @seen, coverage: @coverage, breaker: @breaker, on_give_up: on_give_up, wire: @wire)
          return found unless rid = job.repeater_id
          found.map { |d| Probe.with_source(d, flow_id: job.flow_id, repeater_id: rid) }
        end

        # The sink that turns a planted payload into a durable row. Closes over the flow being
        # probed, so the promoted finding points back at the request that carried the payload.
        private def oob_sink(row : Store::FlowRow, flow_id : Int64?) : Proc(String, OutOfBand::Candidate, Nil)
          store = @store
          ->(rule_id : String, c : OutOfBand::Candidate) { OutOfBand.record(store, rule_id, c, row, flow_id) }
        end

        # The in-band twin of `oob_sink`: records the canaries a sent plan carried.
        private def plant_sink(row : Store::FlowRow, flow_id : Int64?) : Proc(String, Array(Active::Param), Nil)
          store = @store
          ->(rule_id : String, params : Array(Active::Param)) { Planted.record(store, rule_id, params, row.host, flow_id) }
        end
      end

      # Flow IDs to scan, oldest-first (ascending id) — a stable, deterministic grouping order.
      #
      # Raises `Gori::Error` when a `body:` filter's index could not be drained. Refusing is the
      # only honest answer — a scan is the surface where a short input set reads as "clean" —
      # and both callers already land somewhere that reports it: `cli/run/probe.cr` rescues this
      # call directly, `mcp/tools/probe.cr` rides `Tools#call`'s `Gori::Error` arm.
      def flow_ids(store : Store, filter : QL::Filter?) : Array(Int64)
        # A scan that silently skipped flows because their trigram entries hadn't been written
        # yet (indexing is off-commit — Store V4) would under-report FINDINGS, so drain the
        # backlog before selecting the set to scan — and then check that the drain WORKED.
        # `drain_fts!` rather than `index_pending!`: that one reports a batch that lost SQLite's
        # single writer slot to a capturing peer as "0 indexed" and returns with the rows still
        # dirty, so its return says nothing, and a collision it gave up on is usually over
        # milliseconds later. Scanning the short set anyway produced a report with FEWER findings
        # and no marker distinguishing it from a clean one — which is the whole failure the drain
        # above was added to prevent.
        if filter.try(&.uses_fts?)
          if (pending = store.drain_fts!) > 0
            raise Gori::Error.new("#{Gori.plural(pending, "flow")} could not be indexed " \
                                  "for free-text search (this project's writer is busy — another " \
                                  "gori is capturing it), so a body:/free-text scan would silently " \
                                  "skip them and under-report findings. Nothing was scanned; retry " \
                                  "in a moment.")
          end
        end
        store.flow_ids(filter)
      end

      # Analyze History flows + Repeater tabs. Returns {grouped findings, repeater_count_scanned}.
      #
      # Findings are folded into their (code, host) groups as each item is scanned rather than
      # collected first: a passive scan finds a few per flow, and holding every one of them until
      # the end peaked an MCP server at 340 MB on 200k flows (27 MB idle), which the GC then
      # kept. The raw list is still kept under `persist`, whose upsert counts every observation.
      # `progress.call(i, total)` is invoked per flow so a CLI can draw a meter; MCP passes nil.
      # `active_budget` caps how many flows receive an ACTIVE probe (network volume) WITHOUT
      # limiting the request-free PASSIVE scan — nil means no active cap (the CLI).
      # `on_error` (optional) is called once per SKIPPED item — "flow <id>" / "repeater <id>" /
      # a rule id — with the exception that caused it. A scan that hits one keeps going and
      # returns everything else, so the caller must report the count or a partial result reads
      # as a clean one.
      #
      # `stop` (optional — a caller with no way to cancel passes nothing) is polled between
      # items, so a scan the caller abandoned stops reaching the target instead of riding
      # the active budget out. Same spelling and same stance as `Retest.execute`'s own `stop:`
      # and `Repeater::Minimize::Stop`: cooperative, read-only here, and NEVER a surface type
      # — `Probe` does not know an MCP server exists (DESIGN.md §2.1). See `stopped?`.
      def scan_all(store : Store, ids : Array(Int64), *, active : Bool,
                   verify_upstream : Bool = true, scope : Scope? = nil, allow_unscoped : Bool = false,
                   opts : Active::Options = Active::Options::DEFAULT,
                   rules : RuleConfig? = nil,
                   progress : Proc(Int32, Int32, Nil)? = nil,
                   active_budget : Budget? = nil,
                   stop : Proc(Bool)? = nil,
                   on_error : Proc(String, Exception, Nil)? = nil,
                   persist : Persist? = nil,
                   coverage : Active::Coverage? = nil,
                   concurrency : Int32 = Settings.probe_concurrency) : {Array(Group), Int32}
        # Read the Rules config ONCE per scan (not per flow) — same as the Analyzer, which
        # loads it at construction and only re-reads on an explicit rules reload.
        cfg = rules || RuleConfig.load(store)
        # …and the host overrides once too, here rather than in each half, so the two cannot
        # answer "where does this host live" differently within one scan.
        ov = overrides_for(store, active, nil)
        # ONE budget across both halves — see `Budget`. Built here rather than passed down as a
        # number so the repeater half cannot spend the flow half's allowance again.
        budget = active_budget || Budget.new(nil)
        breaker = Active::Breaker.new(Analyzer::ACTIVE_TIMEOUT)
        if active && cfg.degraded
          on_error.try &.call("probe rules", Gori::Error.new(
            "the disabled-rule list could not be read (store busy or unwritable), so gori does " \
            "not know which ACTIVE checks you switched off — active probing was skipped and " \
            "only passive analysis ran"))
        end
        grouper = Grouper.new
        kept = persist ? [] of Detection : nil
        proved = {} of {String, String} => Store::Severity
        sink = ->(found : Array(Detection)) {
          grouper.add(found)
          kept.try { |all| found.each { |d| all << lean(d, proved) } }
          nil
        }
        scan_flows(store, ids, active: active, verify_upstream: verify_upstream,
          scope: scope, allow_unscoped: allow_unscoped, opts: opts,
          rules: cfg, progress: progress, active_budget: budget, overrides: ov,
          stop: stop, on_error: on_error, sink: sink, coverage: coverage, breaker: breaker,
          concurrency: concurrency)
        _, repeater_n = scan_repeaters(store, active: active, verify_upstream: verify_upstream,
          scope: scope, allow_unscoped: allow_unscoped, opts: opts, rules: cfg,
          active_budget: budget, overrides: ov, stop: stop, on_error: on_error, sink: sink,
          coverage: coverage, breaker: breaker, concurrency: concurrency)
        # BEFORE the out-of-band sweep below joins the list: the sweep writes its promotions
        # itself, so persisting them here again would count every one twice. A stopped scan
        # writes nothing, for the reason the sweep is skipped — its caller has walked away.
        if (w = persist) && (all = kept) && !stopped?(stop)
          w.write(store, all)
        end
        # Promote any OUT-OF-BAND probe whose callback has landed since it was planted. This is
        # a headless surface, so it cannot wait for one: the probes this run plants are picked
        # up by whatever sweeps next (the TUI's timer, or the NEXT `gori run probe`), and what
        # this pass reports are the ones an earlier run planted. Unconditional — the promotion
        # is a read of already-collected evidence, so it costs nothing on a project with no OAST
        # probes and must not be gated on `active`, which authorises SENDING.
        #
        # A STOPPED run skips it, which is the one thing this pass is conditional on. The
        # promotion exists to put those findings in this run's report, and a stopped run has
        # no report to put them in — the MCP caller that cancels is owed no response at all —
        # while whatever sweeps next picks up exactly the same evidence, because the sweep
        # holds no watermark. It also keeps a cancelled scan from writing `probe_issues` rows
        # behind a caller that has walked away.
        grouper.add(sweep_out_of_band(store)) unless stopped?(stop)
        {grouper.groups, repeater_n}
      end

      # `d` without its proof when a kept detection of the same row already has one as severe.
      # `Proof.record` files one per row, and each holds a whole response until the scan ends.
      def lean(d : Detection, proved : Hash({String, String}, Store::Severity)) : Detection
        return d unless d.proof
        key = {d.code, d.host}
        best = proved[key]?
        return d.copy_with(proof: nil) if best && best.value >= d.severity.value
        proved[key] = d.severity
        d
      end

      # --- out-of-band (OAST) --------------------------------------------------------------

      # Every callback ever received, matched against everything still outstanding. A headless
      # scan holds no watermark across runs (there is no process to hold it), so it sweeps from
      # 0; `promote_probe_oast` is the conditional UPDATE that keeps a promotion single,
      # including against a TUI sweeping the same project at the same time.
      private def sweep_out_of_band(store : Store) : Array(Detection)
        # Already written: the sweep claims and upserts in one transaction, and returns only
        # what committed.
        OutOfBand.sweep(store, 0_i64)[0]
      rescue DB::Error | SQLite3::Exception
        [] of Detection
      end

      # The project's HOST OVERRIDES table for this scan's active probes — the operator's
      # /etc/hosts-style routing, which every active probe has to dial through or it is
      # measuring a host the operator did not point gori at.
      #
      # A per-call SNAPSHOT, and that is the right object here rather than a live one: both
      # callers of this module (`gori run probe`, the MCP `probe_scan` tool) are one-shot
      # headless runs, so there is no window in which the table could be edited under them —
      # exactly the split `HostOverrides`' constructor documents, and the same shape
      # `mcp/tools/minimize.cr` and `cli/run/repeater_minimize.cr` already use. The TUI's
      # long-lived `Probe::Analyzer` is the case that needs the live instance, and it gets one
      # from the session instead of coming through here.
      #
      # Resolved ONCE per scan (the twin of `with_oob` right below, for the same reason: it is
      # a store read, and nothing a probe would want to follow can change mid-scan), skipped
      # entirely on a passive-only run because nothing there opens a socket, and honoured when
      # the caller supplies its own (a spec).
      #
      # A failed read degrades to nil rather than aborting, matching `CLI::Run
      # .cli_host_overrides`. Overrides may fail OPEN — the worst case is the pre-existing
      # behaviour, a probe sent to the name as resolved — where a failed SCOPE read must fail
      # CLOSED, because that one decides whether to send at all.
      private def overrides_for(store : Store, active : Bool,
                                given : Gori::HostOverrides?) : Gori::HostOverrides?
        return given if given || !active
        HostOverrides.load(store)
      rescue DB::Error | SQLite3::Exception
        nil
      end

      # Give a scan its OAST minter, unless this is a passive-only run (never reaches
      # Active.analyze, so building one is pure waste) or the caller already chose one (a spec).
      # Resolved ONCE per scan half rather than per flow: it is a store read, and the session it
      # binds cannot change under a running scan in any way a rule would want to follow.
      private def with_oob(store : Store, opts : Active::Options, active : Bool) : Active::Options
        return opts if !active || opts.oob
        Active::Options.new(allow_unsafe: opts.allow_unsafe, aggressive: opts.aggressive,
          oob: OutOfBand::StoreMinter.build(store))
      end

      def scan_flows(store : Store, ids : Array(Int64), *, active : Bool,
                     verify_upstream : Bool = true, scope : Scope? = nil, allow_unscoped : Bool = false,
                     active_limit : Int32? = nil, opts : Active::Options = Active::Options::DEFAULT,
                     rules : RuleConfig? = nil,
                     progress : Proc(Int32, Int32, Nil)? = nil,
                     active_budget : Budget? = nil,
                     overrides : Gori::HostOverrides? = nil,
                     stop : Proc(Bool)? = nil,
                     on_error : Proc(String, Exception, Nil)? = nil,
                     sink : Proc(Array(Detection), Nil)? = nil,
                     coverage : Active::Coverage? = nil,
                     breaker : Active::Breaker = Active::Breaker.new(Analyzer::ACTIVE_TIMEOUT),
                     concurrency : Int32 = Settings.probe_concurrency) : Array(Detection)
        cfg = rules || RuleConfig.load(store)
        outbound = outbound_for(scope, allow_unscoped)
        ov = overrides_for(store, active, overrides)
        detections = [] of Detection
        budget = active_budget || Budget.new(active_limit)
        opts = with_oob(store, opts, active)
        halt = -> { stopped?(stop) }
        done = 0
        tick = -> { progress.try &.call(done, ids.size); done += 1; nil }
        half = ActiveHalf.new(store, active, cfg, outbound, verify_upstream, ov, opts, budget, breaker, coverage, on_error,
          concurrency.clamp(1, Settings::PROBE_CONCURRENCY_MAX), halt, ->(found : Array(Detection)) { emit(found, detections, sink) }, tick)
        planted = Planted.lookup(store)
        ids.each_with_index do |id, i|
          # Before the flow is READ, not merely before its active probes: a stop is the caller
          # saying the whole scan is over, so it must cost the store nothing further either.
          # The granularity is one flow — a probe already on the socket owns its own timeout,
          # exactly as `Minimize::Stop` documents — so the guarantee is "at most one more
          # flow's probes" per host at work, not `PROBE_ACTIVE_MAX_FLOWS` of them.
          break if halt.call || half.failed?
          found = [] of Detection
          queued = false
          begin
            detail = store.get_flow_for_scan(id, Passive::Context::BODY_CAP)
            if detail && detail.response_head
              # passive is request-free — NEVER capped
              found.concat(Passive.analyze(detail, disabled: cfg.disabled, custom: cfg.custom, planted: planted))
              # WS frames come from `scan_ws_frames`, a page at a time, rather than as one array
              # handed to `Passive.analyze` above (the only rule that reads them is the WS one).
              found.concat(scan_ws_frames(store, detail, id, cfg)) if Probe.ws_transcript_possible?(detail)
              queued = half.flow(detail)
            end
          rescue ex : DB::Error | SQLite3::Exception
            # The store is the substrate, not one flow's data: if it is closing or broken every
            # remaining flow fails too, so surface it rather than looping over thousands of
            # doomed reads. Same stance as Analyzer#scan_detail, which re-raises these too.
            raise ex
          rescue ex
            # Anything else is THIS flow's problem — skip it and keep the batch (and everything
            # already collected) alive. See the per-rule rescue in Active.analyze.
            on_error.try &.call("flow #{id}", ex)
          end
          emit(found, detections, sink)
          tick.call unless queued # else the worker's to report
          pause(i, active)
        end
        half.finish
        detections
      ensure
        half.try &.close
      end

      # How many items a scan covers between yields. A request-free scan never waits on I/O, so
      # without one it held the fiber for the whole capture: an MCP server's reader could not
      # answer `ping` or read the `notifications/cancelled` that `stop` is waiting for — 1–4 s
      # on 200k flows. A yield with nothing else runnable costs microseconds. An active scan yields
      # at every item: its probes are answered meanwhile, and the time a rule measures must not
      # include 32 items of somebody else's analysis.
      YIELD_EVERY = 32

      private def pause(i : Int32, active : Bool) : Nil
        Fiber.yield if active || i % YIELD_EVERY == YIELD_EVERY - 1
      end

      # One item's findings, to the caller's `sink` when it streams them, else into the list
      # this half returns.
      private def emit(found : Array(Detection), into : Array(Detection),
                       sink : Proc(Array(Detection), Nil)?) : Nil
        return if found.empty?
        sink ? sink.call(found) : into.concat(found)
      end

      # EVERY captured frame of one socket, a PAGE at a time — the shape `Analyzer#rescan_ws`
      # already uses, and the only one of the three that is neither wrong bound. `ws_messages(id,
      # 200)` returns the NEWEST 200 (that limit exists to bound the detail VIEW), so a secret in
      # frame 20 of 5,000 was reported by the live analyzer and missed here; `ws_messages(id)`
      # reads the whole log into memory INSIDE the per-flow loop, so one long-lived socket's
      # million frames all land at once — and then again for the next flow. Paging forward from
      # the oldest unscanned id covers every frame exactly once at a bounded cost.
      private def scan_ws_frames(store : Store, detail : Store::FlowDetail, flow_id : Int64,
                                 cfg : RuleConfig) : Array(Detection)
        scan_ws_pages(detail, cfg) { |after, limit| store.ws_messages_after(flow_id, after, limit, payload_max: Passive::WsPayloads::MSG_CAP) }
      end

      # The same pass over a REPEATER tab's frames. It used to be one
      # `ws_messages_for_repeater(rec.id, 200)` read handed straight to `Passive.analyze` — the
      # NEWEST 200 rows, which is the wrong end for a scan for the reason spelled out above, so
      # an early frame of a longer tab went unread. Pages forward from the oldest frame instead.
      #
      # What that reaches is the operator's authored SEND script and only that: see
      # `Store#ws_messages_for_repeater_after` for why a repeater tab never holds the origin's
      # answering frames at all. This half is therefore narrower than its flow twin by
      # construction, not by this read.
      private def scan_repeater_ws_frames(store : Store, detail : Store::FlowDetail,
                                          repeater_id : Int64, cfg : RuleConfig) : Array(Detection)
        scan_ws_pages(detail, cfg) { |after, limit| store.ws_messages_for_repeater_after(repeater_id, after, limit, payload_max: Passive::WsPayloads::MSG_CAP) }
      end

      # Page a socket's frames oldest-first and run the WS rules over each page. `fetch` is the
      # only difference between a History flow and a Repeater tab, so both get identical
      # coverage and identical folding from one body.
      private def scan_ws_pages(detail : Store::FlowDetail, cfg : RuleConfig,
                                &fetch : Int64, Int32 -> Array(Store::WsMessage)) : Array(Detection)
        dets = [] of Detection
        after = 0_i64
        loop do
          msgs = fetch.call(after, Analyzer::WS_MSG_CAP)
          break if msgs.empty?
          after = msgs.last.id # ordered asc ⇒ the last id is the newest scanned; page past it
          dets.concat(Passive.analyze_ws(detail, msgs, disabled: cfg.disabled))
          break if msgs.size < Analyzer::WS_MSG_CAP # a partial page ⇒ the log is drained
          Fiber.yield
        end
        # `WsPayloads` dedups its type labels per Context, which is now per PAGE rather than per
        # socket, and this array goes to `Probe::Grouper` — which counts every observation into
        # hit_count. Fold here so paging changed coverage and memory only, not what an operator
        # reads: one finding per (code, label), exactly as the one-shot read gave.
        dets.uniq! { |d| {d.code, d.evidence} }
        dets
      end

      # Scan Repeater tabs. Stamps sample_repeater_id.
      def scan_repeaters(store : Store, *, active : Bool, verify_upstream : Bool = true,
                         scope : Scope? = nil, allow_unscoped : Bool = false,
                         opts : Active::Options = Active::Options::DEFAULT,
                         rules : RuleConfig? = nil, active_budget : Budget? = nil,
                         overrides : Gori::HostOverrides? = nil,
                         stop : Proc(Bool)? = nil,
                         on_error : Proc(String, Exception, Nil)? = nil,
                         sink : Proc(Array(Detection), Nil)? = nil,
                         coverage : Active::Coverage? = nil,
                         breaker : Active::Breaker = Active::Breaker.new(Analyzer::ACTIVE_TIMEOUT),
                         concurrency : Int32 = Settings.probe_concurrency) : {Array(Detection), Int32}
        cfg = rules || RuleConfig.load(store)
        outbound = outbound_for(scope, allow_unscoped)
        ov = overrides_for(store, active, overrides)
        detections = [] of Detection
        budget = active_budget || Budget.new(nil)
        opts = with_oob(store, opts, active)
        halt = -> { stopped?(stop) }
        half = ActiveHalf.new(store, active, cfg, outbound, verify_upstream, ov, opts, budget, breaker, coverage, on_error,
          concurrency.clamp(1, Settings::PROBE_CONCURRENCY_MAX), halt, ->(found : Array(Detection)) { emit(found, detections, sink) }, -> { })
        n = 0
        planted = Planted.lookup(store)
        store.repeaters.each do |rec|
          # The flow half's twin, and the reason `scan_all` threads ONE `stop` into both: the
          # budget is shared across the halves, so a stop that bound only one of them would
          # let the second half spend what the first had left.
          break if halt.call || half.failed?
          next unless detail = Probe.detail_from_repeater(rec)
          n += 1
          found = [] of Detection
          # Isolated per repeater tab, exactly like scan_flows isolates per flow.
          begin
            Passive.analyze(detail, disabled: cfg.disabled, custom: cfg.custom, planted: planted).each do |d|
              found << Probe.with_source(d, flow_id: rec.flow_id, repeater_id: rec.id)
            end
            # WS frames come from `scan_repeater_ws_frames`, a page at a time, for the same
            # reason the flow half pages (the only rule that reads them is the WS one).
            scan_repeater_ws_frames(store, detail, rec.id, cfg).each do |d|
              found << Probe.with_source(d, flow_id: rec.flow_id, repeater_id: rec.id)
            end
            half.repeater(detail, rec.id, rec.flow_id)
          rescue ex : DB::Error | SQLite3::Exception
            raise ex
          rescue ex
            on_error.try &.call("repeater #{rec.id}", ex)
          end
          emit(found, detections, sink)
          pause(n - 1, active)
        end
        half.finish
        {detections, n}
      ensure
        half.try &.close
      end

      # Has the caller asked this scan to stop? ONE home, read from three loops, so a later
      # call site cannot spell it `stop.try(&.call) == true` (a different answer once a
      # predicate returns nil) or forget the nil case.
      #
      # WHAT IT CANNOT DO: interrupt a fiber. gori runs on the single-threaded cooperative
      # scheduler, so whoever arms the predicate only runs when this loop YIELDS — which an
      # active scan does on every send and a request-free one every `YIELD_EVERY` items (see
      # `pause`), so a stop lands within that many flows either way.
      private def stopped?(stop : Proc(Bool)?) : Bool
        !!stop.try(&.call)
      end

      # The scan's scope decision. Layer 1 is the strict ALLOWLIST (an active probe only ever
      # goes to a flow the scope INCLUDES — nobody eyeballed these targets), waived as a
      # NAMED Operator opt-out under allow_unscoped. A nil scope has no rules to allowlist
      # against, so it probes nothing unless allow_unscoped — same as before, but explicit.
      private def outbound_for(scope : Scope?, allow_unscoped : Bool) : Outbound
        allow_unscoped ? Outbound.waived(scope, Outbound::Reason::Operator) : Outbound.allowlist(scope)
      end
    end
  end
end
