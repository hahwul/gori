require "json"
require "../../fuzz"
require "../../decoder"
require "../../env"
require "../../flow_mapper"
require "../../proxy/codec/http1"
require "../../repeater/flow_request"
require "../../scope"
require "../serialize"
require "../../store"

module Gori
  module MCP
    class Tools
      # --- fuzz tools (gated, async job model) --------------------------------

      @[Tool("fuzz_start", gated: true, agent_action: true, env_refresh: true,
        requires: ["fuzz_status", "fuzz_results", "fuzz_stop"], permission: "send", feature: "fuzzer")]
      private def fuzz_start(h) : Result
        # Refused before anything is built or sent, with the code a malformed argument gets.
        extractors = fuzz_extractors_arg(h)
        return err(extractors, "INVALID_ARGUMENT", field: "extractors") if extractors.is_a?(String)
        launch_fuzz(h, extractors)
      rescue ex : RequestMacro::Runner::ApprovalPending
        host_approval(ex.verdict)
      end

      @[Tool("create_fuzzer", gated: true, agent_action: true, env_refresh: true, permission: "write", feature: "fuzzer")]
      private def create_fuzzer(h) : Result
        if bad = %w[save_results record_history allow_unscoped].find { |key| h.has_key?(key) }
          return err("'#{bad}' is not accepted by create_fuzzer", "INVALID_ARGUMENT", field: bad)
        end
        extractors = fuzz_extractors_arg(h)
        return err(extractors, "INVALID_ARGUMENT", field: "extractors") if extractors.is_a?(String)
        options = fuzz_plan_options(h, true)
        prepared = Fuzz::PreparedSession.build(options, Outbound.interactive(Scope.load(store)))
        prepared.state.options.try { |saved| saved.include_sensitive = bool_arg(h, "include_sensitive", false) }
        name = str(h, "name").try { |v| Env.mask_secrets(v) }
        id = prepared.insert(store, name, optional_int_arg(h, "flow_id"))
        return err("Fuzzer tab was not saved", "STORE_ERROR") unless id > 0
        Result.new(mask_fuzzer_receipt(JSON.parse(create_fuzzer_echo(prepared, id, name, options.config.max_requests))).to_json)
      rescue ex : Fuzz::PlanError
        Result.new(fuzz_plan_error(ex, options.try(&.template)), is_error: true)
      rescue ex : RequestMacro::Runner::ApprovalPending
        host_approval(ex.verdict)
      rescue ex : FuzzArgError
        Result.new(ex.message || "invalid fuzz arguments", is_error: true)
      rescue ex : File::Error
        Result.new("wordlist error: #{ex.message}", is_error: true)
      rescue ex : Fuzz::CommandsRefused
        fuzz_commands_refused(ex, "create_fuzzer")
      end

      private def mask_fuzzer_receipt(value : JSON::Any) : JSON::Any
        case raw = value.raw
        when String                  then JSON::Any.new(Env.mask_secrets(raw))
        when Array(JSON::Any)        then JSON::Any.new(raw.map { |item| mask_fuzzer_receipt(item) })
        when Hash(String, JSON::Any) then JSON::Any.new(raw.transform_values { |item| mask_fuzzer_receipt(item) })
        else                              value
        end
      end

      private def create_fuzzer_echo(prepared : Fuzz::PreparedSession, id : Int64, name : String?, caller_cap : Int64?) : String
        JSON.build do |j|
          j.object do
            j.field "id", id
            j.field "name", name
            j.field "total", prepared.plan.total
            emit_request_macro_plan(j, prepared.plan.request_macro_info, prepared.plan.config.request_macro)
            emit_fuzz_grpc(j, prepared.plan.grpc_fields)
            if script = prepared.plan.ws_script
              j.field "websocket", true
              j.field "ws_frames_out", script.frames.size
            end
            ignored = prepared.plan.ws_ignored_knobs
            j.field("ignored_args", ignored.map(&.to_s)) unless ignored.empty?
            j.field "target", Serialize.text(Env.mask_secrets(prepared.target))
            emit_secrets_masked(j, prepared.template, Env.mask_secrets(prepared.template),
              prepared.target, Env.mask_secrets(prepared.target))
            if warning = fuzz_marks_warning(prepared.plan)
              j.field "marks_warning", Env.mask_secrets(warning)
            end
            j.field("payload_sets_warning", unused_sets_warning(prepared.plan)) if unused_sets_warning(prepared.plan)
            if warning = budget_warning(prepared.plan.total, caller_cap)
              j.field "budget_warning", warning
            end
            unless prepared.plan.payload_reports.empty?
              j.field("payload_sources") { payload_reports_json(j, prepared.plan.payload_reports) }
            end
          end
        end
      end

      private def launch_fuzz(h, extractors : Array(Fuzz::Extractor)) : Result
        ob = outbound(bool_arg(h, "allow_unscoped", false))
        save_results = bool_arg(h, "save_results", false)
        engine, origin, total, transport, marks_warn, ws_frames, ws_ignored, grpc, tls_preset, mode_label, effective_sni, effective_max_requests, sets_warn, payload_reports, request_target =
          build_fuzz_job(h, ob, save_results)
        http2, http3 = transport
        # Scope gate before launching any real send, on the template's real request-target —
        # the check `sequence_start` and `gori run fuzz` make. Asking about a bare `/` refused
        # an in-scope run under a path-scoped include and let a path EXCLUDE through Layer 1.
        sc = ob.check_request(origin.scheme, origin.host, request_target, origin.port)
        return scope_blocked(sc) if sc.blocked?
        # Judged on what the run can SEND: a caller `max_requests` is a hard cap, so a capped
        # draw from a set larger than the ceiling is as bounded as a small set (#1209), and
        # `budget_warning` below says it will not check every candidate. An unknown total is
        # still let through — the engine's own cap is never above FUZZ_MAX_REQUESTS.
        caller_cap = optional_int_arg(h, "max_requests")
        if (bound = Fuzz.request_bound(total, caller_cap, engine.macro_requests(total))) && bound > FUZZ_MAX_REQUESTS
          return err("too many requests (#{bound} > #{FUZZ_MAX_REQUESTS}); narrow positions/payloads " \
                     "or pass max_requests (at most #{FUZZ_MAX_REQUESTS})", "BUDGET_EXHAUSTED")
        end
        @job_seq += 1
        id = "fz_#{@job_seq}"
        audit = JobAudit.new("#{origin.scheme}://#{origin.host}:#{origin.port}",
          optional_float_arg(h, "rate"), clamp(optional_int_arg(h, "concurrency"), 20, FUZZ_MAX_CONCURRENCY),
          effective_max_requests, Time.utc.to_unix_ms)
        fjob = FuzzJob.new(id, total, engine, fuzz_record_policy(h), origin, http2, audit, @db_path, http3: http3)
        fjob.websocket = !ws_frames.nil?
        fjob.preserve_field_case = bool_arg(h, "verbatim", false)
        fjob.include_sensitive = bool_arg(h, "include_sensitive", false)
        # https only: a plaintext sweep sends no ClientHello, and naming a preset on one would
        # tell an agent its A/B happened when nothing about the handshake changed. Settled
        # BEFORE the saved-run row below reads it, so `get_fuzz_run` cannot report the preset
        # `fuzz_start`/`fuzz_status` withhold for the same run.
        fjob.tls_preset = tls_preset if origin.scheme == "https"
        if save_results
          fjob.persistence = Fuzz::Persistence.new(store,
            Fuzz::SavedRunMeta.new(nil, audit.target, mode_label, total,
              created_at: audit.started_at_ms * 1000_i64, http2: http2, http3: http3,
              sni: effective_sni, tls_preset: fjob.tls_preset, websocket: fjob.websocket?,
              surface: "mcp", source_ref: id, keep: fuzz_keep(h).label,
              extractors: Fuzz::Extractor.to_json(extractors), match_rules: engine.selective?))
        end
        # Re-read rather than plumbed back out of `build_fuzz_job`: it is a REPORTING input
        # (it words `grpc_stale_prefix_reason`), read off the same arg and the same default
        # `fuzz_config` applies, so a second accessor on the plan would only be a second place
        # for the two to disagree.
        fjob.reframe_grpc = bool_arg(h, "reframe_grpc", false)
        evict_finished_jobs(@jobs)
        @jobs[id] = fjob
        warn = budget_warning(total, caller_cap)
        # Audit on STDERR — never STDOUT (reserved for JSON-RPC).
        Log.info { "fuzz_start #{id} #{origin.scheme}://#{origin.host}:#{origin.port} scope=#{sc.decision} record=#{fjob.record_history} total=#{total || "?"}" }
        spawn(name: "mcp-fuzz-#{id}") { run_fuzz_job(fjob, engine) }
        Result.new(fuzz_start_echo(id, total, fjob, sc, ws_frames, ws_ignored, warn, marks_warn, sets_warn, grpc, payload_reports, request_macro_spec(h)))
      rescue ex : FuzzArgError
        Result.new(ex.message || "invalid fuzz arguments", is_error: true)
      rescue ex : Fuzz::CommandsRefused
        fuzz_commands_refused(ex, "fuzz_start")
      end

      # `exec` denied or still asking (`commands_allowed`, below) answers with the permission
      # refusal. An env value that supplied the command step is refused whatever `exec` says,
      # and in the builder's own words: approving `exec` would not make the template name it.
      private def fuzz_commands_refused(ex : Fuzz::CommandsRefused, tool : String) : Result
        return err(ex.message || Fuzz::Plan::ENV_COMMAND_REFUSAL, "INVALID_ARGUMENT") if ex.from_env?
        exec_refusal(ex.commands) || permission_denied(tool, "exec")
      end

      # `fuzz_start`'s reply object.
      #
      # Extracted from the call site rather than grown there: it was already a single
      # 400-column line, and the WebSocket fields need a conditional pair, which as an inline
      # `if` inside two nested curly blocks is unreadable and unformattable.
      #
      # `websocket` / `ws_frames_out` appear only when this IS a WebSocket sweep, and
      # `ignored_args` only when non-empty — the discipline `budget_warning` and
      # `marks_warning` already follow, so an HTTP job's echo is byte-identical to what it was.
      # `ignored_args` names the knobs a WS run cannot honour (see `Fuzz::Plan#ws_ignored_knobs`):
      # inert rather than wrong, so reported and not refused — but an agent that passed
      # `follow_redirects` and heard nothing would conclude the sweep followed them.
      private def fuzz_start_echo(id : String, total : Int64?, fjob : FuzzJob, sc,
                                  ws_frames : Int32?, ws_ignored : Array(Symbol),
                                  warn : String?, marks_warn : String?, sets_warn : String? = nil,
                                  grpc : Fuzz::GrpcFieldTemplate? = nil,
                                  payload_reports : Array(PayloadFrom::Report) = [] of PayloadFrom::Report,
                                  macro_spec : RequestMacro::Spec? = nil) : String
        JSON.build do |j|
          j.object do
            j.field "job_id", id
            j.field "total", total
            j.field "status", "running"
            j.field "record_history", fjob.record_history.to_s
            emit_fuzz_save_state(j, fjob)
            # WHICH HANDSHAKE this run's results came from — absent when no override was in
            # play. Named on the START echo and on every `fuzz_status` so a result set read
            # later still says which side of a fingerprint A/B it is.
            j.field("tls_preset", fjob.tls_preset) if fjob.tls_preset
            macro_info = fjob.engine.try { |e| e.request_macro.try(&.info(e.concurrency, e.race_count, e.grouped?)) }
            emit_request_macro_plan(j, macro_info, macro_spec)
            if wf = ws_frames
              j.field "websocket", true
              j.field "ws_frames_out", wf
            end
            j.field("ignored_args", ws_ignored.map(&.to_s)) unless ws_ignored.empty?
            j.field("budget_warning", warn) if warn
            j.field("marks_warning", marks_warn) if marks_warn
            # Payload sets the chosen `mode` will never draw from, or positions that have no set
            # of their own and reuse set 1 (#1704). Beside `marks_warning` and for the same
            # reason: the job runs either way, and an agent that passed two wordlists under the
            # default `sniper` and heard nothing concludes both were swept.
            j.field("payload_sets_warning", sets_warn) if sets_warn
            # What each `payload_from` set read (#1352): the source, flows and values counted,
            # the sensitive-value policy that applied, and what cut it short — never a value.
            # Present only when the run had one, so every other echo is byte-identical.
            unless payload_reports.empty?
              j.field "payload_sources" do
                payload_reports_json(j, payload_reports)
              end
            end
            # WHICH rpc and message the named `fields` resolved through, and what each one is
            # declared as. The same fact `gori run fuzz` prints once up front and for the same
            # reason: the caller passed a NAME and gori bound it to a declaration in a `.proto`
            # nobody here wrote, so an agent naming `3` or `tags[1]` — or working against a
            # descriptor set that has moved — can otherwise not tell WHICH field is being swept.
            emit_fuzz_grpc(j, grpc)
            emit_scope(j, sc)
          end
        end
      end

      private def emit_fuzz_grpc(j : JSON::Builder, grpc : Fuzz::GrpcFieldTemplate?) : Nil
        if g = grpc
          j.field "grpc" do
            j.object do
              j.field "method", g.method_path
              j.field "message", g.message_type
              # A compressed seed: inflated to resolve the fields, each changed message
              # re-compressed with this codec (#1629).
              j.field "encoding", g.encoding if g.encoding
              j.field("fields") do
                j.array do
                  g.fields.each do |f|
                    {
                      spec:   f.spec,
                      name:   f.defn.name,
                      number: f.defn.number.to_i64,
                      type:   f.defn.type_label,
                    }.to_json(j)
                  end
                end
              end
            end
          end
        end
      end

      # Background drain (runs during the stdio loop's blocking read). Stores results
      # under the two caps `store_fuzz_result` describes (matches, plus a bounded set of the
      # rows that FAILED — it is not matched-only), never touches STDOUT. Robustness: a per-event
      # rescue keeps the drain alive on a callback failure (so the engine's worker
      # fibers, parked on @events.send, still finish and exit instead of leaking),
      # and the ensure GUARANTEES a terminal state — a fiber that dies here must
      # never leave the job wedged at :running, which would hang a polling client
      # forever and keep jobs_busy refusing (blocking switch_project/delete_project).
      private def run_fuzz_job(fjob : FuzzJob, engine : Fuzz::Engine) : Nil
        history = Fuzz::HistoryRecord::Batch({Fuzz::Result, String}).new(store, ->(ex : Exception) do
          fjob.drain_errors += 1
          Log.warn(exception: ex) { "fuzz history record failed" } if fjob.drain_errors <= DRAIN_LOG_CAP
          nil
        end)
        fjob.history = history
        # CLI (`--ac`) and the TUI both call calibrate_baseline before the sweep.
        # fuzz_config already set Config/Matcher.auto_calibrate from the arg, but nothing
        # here ever sampled — so auto_calibrate:true was a documented silent no-op.
        engine.calibrate_baseline if engine.auto_calibrate?
        # When the next event is not queued yet, a due History chunk commits now rather than on
        # the next result, so `fuzz_results` shows a finished row while a slow one is in flight.
        idle = -> { flush_due_fuzz_history(fjob, history) }
        engine.run(idle) { |ev| drain_fuzz_event(fjob, ev, history) }
      rescue ex
        Log.error(exception: ex) { "fuzz job #{fjob.id} crashed" }
        fjob.error_msg ||= ex.message || "internal fuzz job error"
      ensure
        # Keep status :running until the final batch + summary commit. Project switching is
        # gated by that state, so this ordering prevents the writer from following @store to a
        # different project between the last event and the flush.
        # A crashed run still keeps what it queued for History; contained, so it cannot skip
        # the release below.
        history.try { |h| flush_fuzz_history(fjob, h) } rescue nil
        fjob.release_engine # it has returned, and a raise below must not skip this
        finish_fuzz_persistence(fjob, fjob.status == :running ? :error : fjob.status)
        finalize_job(fjob)
        trim_fuzz_rows
      end

      # Hold the finished jobs' rows to `FUZZ_MAX_RETAINED_BYTES`, the longest-finished first.
      # A live job is not counted: it ends here itself.
      private def trim_fuzz_rows(cap : Int64 = FUZZ_MAX_RETAINED_BYTES) : Nil
        finished = @jobs.values.reject { |job| job.live? || job.results.empty? }
        held = finished.sum(0_i64, &.retained_bytes)
        return if held <= cap
        finished.sort_by! { |job| job.ended_at_ms || 0_i64 }
        finished.each do |job|
          break if held <= cap
          held -= job.retained_bytes
          job.empty_results
        end
      end

      # Whether rows are missing here, and why when they were let go after the run.
      private def emit_rows_kept(j : JSON::Builder, fjob : FuzzJob) : Nil
        j.field "results_truncated", fjob.truncated? || fjob.results_emptied?
        j.field "results_emptied", fuzz_emptied_note(fjob) if fjob.results_emptied?
      end

      private def fuzz_emptied_note(fjob : FuzzJob) : String
        where = fjob.persistence.try { |p| "get_fuzz_run{run_id:#{p.run_id}} pages them" if p.run_id > 0 } ||
                "run it again with save_results:true to keep them"
        "this job's rows were let go to make room for later jobs' " \
        "(#{FUZZ_MAX_RETAINED_BYTES // (1024 * 1024)} MB together); its counters and clusters stay, and #{where}"
      end

      # Apply one fuzz event to the job, contained: a callback failure records the
      # error and marks the job but never unwinds out of engine.run (see above).
      private def drain_fuzz_event(fjob : FuzzJob, ev : Fuzz::Event,
                                   history : Fuzz::HistoryRecord::Batch({Fuzz::Result, String})) : Nil
        case ev
        when Fuzz::ProgressEvent then apply_fuzz_progress(fjob, ev.progress)
        when Fuzz::ResultEvent
          # Permanent storage is deliberately independent of the selective/capped live cache.
          # A write failure is absorbed by Persistence and never stops outbound traffic.
          fjob.persistence.try(&.append(ev.result))
          fjob.clusters.add(ev.result)
          # A recorded row is stored once its History chunk commits, so it carries its flow id.
          store_fuzz_result(fjob, ev.result, nil, nil) unless buffer_fuzz_flow(fjob, ev.result, history)
          flush_fuzz_history(fjob, history) if history.due?
        when Fuzz::DoneEvent
          flush_fuzz_history(fjob, history)
          apply_fuzz_progress(fjob, ev.progress)
          fjob.stop_reason = ev.stop_reason
          terminal = fuzz_terminal_status(fjob, ev.progress, ev.stopped, ev.stop_reason)
          # Only a `condition_met` ending has a stop row — the rule the saved run's terminal
          # update and the TUI apply, so a job that landed :error does not name one live while
          # its saved run says null.
          fjob.stop_index = terminal == :condition_met ? ev.stop_index : nil
          finish_fuzz_persistence(fjob, terminal)
          fjob.status = terminal
          fjob.ended_at_ms = Time.utc.to_unix_ms
        when Fuzz::ErrorEvent
          # Engine setup failures are followed by Done. Keep the job logically running until
          # that event supplies final counters and flushes persistence; then land :error.
          fjob.terminal_error = true
          fjob.error_msg = ev.message
        end
      rescue ex
        # Bounded logging — see `FuzzJob#drain_errors`. This rescue is on the per-EVENT
        # path, so a persistent failure would otherwise emit one stderr line per request
        # and can park the job fiber on a full pipe.
        fjob.drain_errors += 1
        if fjob.drain_errors <= DRAIN_LOG_CAP
          Log.error(exception: ex) { "fuzz job #{fjob.id} drain error" }
          Log.error { "fuzz job #{fjob.id}: further drain errors suppressed" } if fjob.drain_errors == DRAIN_LOG_CAP
        end
        fjob.terminal_error = true
        fjob.error_msg ||= ex.message || "internal fuzz drain error"
      end

      # Queue a fuzz result's rendered request + response as a History flow when
      # record_history asks (matched → matched results, all → every sent request), answering
      # whether it was queued. Bounded by FUZZ_HISTORY_MAX to cap DB growth for `all`, counting
      # the rows still queued. Recording must never break the run — a failure is counted
      # against this job's drain budget and the row is stored without a flow id.
      #
      # The projection itself lives in `Fuzz::HistoryRecord` and is shared with
      # `gori run fuzz --record-history` — it used to be a byte-identical second copy here, which
      # is how the two would have drifted on the next fix. What stays MCP's is the REPORTING:
      # recording runs per result, so a store that fails every insert must not log once per
      # request — the failure is counted against this job's drain budget instead.
      # Stored raw; get_flow redacts sensitive headers on read.
      private def buffer_fuzz_flow(fjob : FuzzJob, r : Fuzz::Result,
                                   history : Fuzz::HistoryRecord::Batch({Fuzz::Result, String})) : Bool
        return false if fjob.record_history == :none
        return false unless fjob.record_history == :all || r.matched?
        return false unless r.request
        if fjob.recorded_flows + history.size >= FUZZ_HISTORY_MAX
          fjob.history_truncated = true
          return false
        end
        flow_ref = fjob.next_history_source_ref
        origin = fjob.origin
        pair = begin
          Fuzz::HistoryRecord.pair(r,
            scheme: origin.scheme, host: origin.host, port: origin.port, http2: fjob.http2?, http3: fjob.http3?,
            source: Gori::FlowSource::Kind::Fuzzer, surface: Gori::FlowSource::Surface::Mcp,
            source_ref: flow_ref, websocket: fjob.websocket?,
            preserve_field_case: fjob.preserve_field_case?)
        rescue ex
          history.fail(ex)
          nil
        end
        return false unless pair
        history.add(pair, {r, flow_ref})
        true
      end

      # Commit the queued History rows and store each with the flow id it landed as.
      # `Engine#run`'s idle hook: the chunk commits once due, else how long until it is. Contained
      # like `drain_fuzz_event`, so a failure cannot unwind out of the drain.
      private def flush_due_fuzz_history(fjob : FuzzJob,
                                         history : Fuzz::HistoryRecord::Batch({Fuzz::Result, String})) : Time::Span?
        history.idle { flush_fuzz_history(fjob, history) }
      rescue ex
        fjob.drain_errors += 1
        Log.error(exception: ex) { "fuzz job #{fjob.id} history flush error" } if fjob.drain_errors <= DRAIN_LOG_CAP
        nil
      end

      private def flush_fuzz_history(fjob : FuzzJob,
                                     history : Fuzz::HistoryRecord::Batch({Fuzz::Result, String})) : Nil
        history.flush do |(r, flow_ref), fid|
          fjob.recorded_flows += 1 if fid
          store_fuzz_result(fjob, r, fid, fid ? flow_ref : nil)
        end
      end

      # Up-front warning when a caller's max_requests can't cover the known
      # candidate total, so the run will end :budget_exhausted rather than :done.
      private def budget_warning(total : Int64?, caller_cap : Int64?) : String?
        return nil unless total && caller_cap && caller_cap > 0 && caller_cap < total
        "max_requests (#{caller_cap}) is below the #{total} candidate total; " \
        "the run will stop at the budget before checking every candidate"
      end

      # MCP job state and its permanent row use the same engine-owned verdict as CLI/TUI.
      # Progress.requests (not payload count) is the max_requests budget unit, and a nil total
      # remains incomplete when that wire budget was reached.
      private def fuzz_terminal_status(fjob : FuzzJob, progress : Fuzz::Progress,
                                       stopped : Bool, stop_reason : String? = nil) : Symbol
        case Fuzz.terminal_status(progress, stopped, fjob.audit.max_requests,
          fjob.terminal_error?, stop_reason)
        when "done"             then :done
        when "budget_exhausted" then :budget_exhausted
        when "condition_met"    then :condition_met
        when "stopped"          then :stopped
        else                         :error
        end
      end

      private def finish_fuzz_persistence(fjob : FuzzJob, status : Symbol) : Nil
        return if fjob.persistence_finished?
        if persistence = fjob.persistence
          persistence.finish(fjob.sent, fjob.matched, fjob.errors, status.to_s,
            stop_idx: fjob.stop_index)
        end
        fjob.persistence_finished = true
      end

      # Optional fields: a default ephemeral job keeps its historical response shape.
      private def emit_fuzz_save_state(j : JSON::Builder, fjob : FuzzJob) : Nil
        persistence = fjob.persistence
        return unless persistence
        j.field "save_results", true
        j.field "run_id", persistence.run_id if persistence.run_id > 0
        j.field "save_status",
          if persistence.failed?
            "save_failed"
          elsif fjob.persistence_finished?
            fjob.status.to_s
          else
            "running"
          end
        j.field "saved_results", persistence.written
        j.field "save_error", Serialize.text(persistence.error) if persistence.error
      end

      private def apply_fuzz_progress(fjob : FuzzJob, p : Fuzz::Progress) : Nil
        fjob.sent = p.sent
        fjob.requests = p.requests
        fjob.matched = p.matched
        fjob.errors = p.errors
        fjob.failed = p.failed
        fjob.limited = p.limited
        fjob.backed_off = p.backed_off
        fjob.calibrated_out = p.calibrated_out
        fjob.raw_echoes = p.raw_echoes
        fjob.slowest = p.slowest
        fjob.blocked = p.blocked
        fjob.blocked_reason = p.blocked_reason
        fjob.grpc_stale = p.grpc_stale
        fjob.grpc_requests = p.grpc_requests
        fjob.grpc_stale_reason = p.grpc_stale_reason
        fjob.ws_notes = p.ws_notes
        fjob.ws_note_reason = p.ws_note_reason
      end

      private def store_fuzz_result(fjob : FuzzJob, r : Fuzz::Result, flow_id : Int64?, flow_ref : String?) : Nil
        # A RE-SENT row is stored even when it did not match: its request reached the origin
        # twice, and "stored results are matched-only" would put the duplicate back out of an
        # agent's reach entirely (the CLI at least printed a connections summary). `resent?` (a
        # `--retries` config re-send) and `incomplete?` (the captured response was truncated) join
        # for the same reason — each is a fact the run OBSERVED, and a matched-only gate would
        # drop the unmatched row that carries it, so an agent reads `stored_results` as clean.
        #
        # `chain_error` and `error` complete that list, by the same argument the four above
        # already make. Both were missing, and the first one was the sharper miss: a position's
        # `¦chain` that did not run means the payload went out UNTRANSFORMED — a different test
        # than the caller declared — and `Serialize.fuzz_result` has a field and a paragraph for
        # it, which no unmatched row could ever reach. `error` is the scope-refused / dead-target
        # / TLS-failure row: `fuzz_status` counts those in `errors` and `blocked`, but the count
        # names no PAYLOAD, so an agent could see `errors: 40` and have no way to ask which
        # forty. The CLI prints both (`emit_fuzz_result`) and the TUI renders every row; this
        # was the one surface where they vanished.
        fjob.done.note(r.index) # every completed row, kept or not
        return unless r.interesting?
        # TWO budgets, because one FIFO over `FUZZ_MAX_STORED` lets the exceptions EVICT the
        # findings. Rows arrive in send order and the cap is a hard stop, so a sweep against a
        # target that starts resetting — or one the Sandbox refuses outright, where every row
        # is errored — fills all 10,000 slots with failures, and every match that lands
        # afterwards is dropped. `fuzz_results{matched_only:true}` then returns ZERO findings
        # for a run that had them, with only `results_truncated` hinting at it: the exact
        # false-negative-that-reads-clean this whole gate exists to prevent, arriving from the
        # other side. The hazard predates `chain_error`/`error` (a 10,000-row `--retries` sweep
        # could already do it); widening the keep-list is what made it reachable in one run.
        #
        # So a MATCH is never displaced by a non-match: non-matched rows get their own
        # `FUZZ_MAX_STORED_UNMATCHED` sub-budget, which is generous for the job it has (naming
        # WHICH payloads failed — a thousand named examples is a diagnosis, not a sample), and
        # matches keep the full cap. `results_truncated` is set by either stop, honestly.
        # The stop row rides the match budget too: it arrives LAST, exactly when a failing
        # sweep has already spent the unmatched one, and it is the row the run ended on.
        if fjob.results.size >= FUZZ_MAX_STORED || fjob.stored_bytes >= FUZZ_MAX_STORED_BYTES
          fjob.truncated = true
          return
        end
        unless r.matched? || r.stop_hit?
          if fjob.unmatched_stored >= FUZZ_MAX_STORED_UNMATCHED
            fjob.truncated = true
            return
          end
          fjob.unmatched_stored += 1
        end
        # Metrics only: History and the saved run already took the bytes, and no page returns
        # them. Kept, they pinned +1 GB per finished 4,000-row job of 256 KB pages.
        row = r.without_bytes
        fjob.stored_bytes += row.held_bytes
        fjob.results << row
        fjob.result_flow_ids << flow_id
        fjob.result_flow_source_refs << flow_ref
      end

      private def emit_blocked(j : JSON::Builder, fjob : FuzzJob) : Nil
        # A refused send never reached the network, but it does produce an errored
        # Result — so a fully-refused run used to report `sent:N, matched:0, errors:N,
        # error:null` with an empty result list, which an agent reads as "the payloads
        # were tried and nothing matched". `blocked` + the verbatim reason are what
        # separate "no findings" from "no requests"; `all_blocked` says it outright so
        # a caller cannot miss it by only reading `matched`.
        j.field "blocked", fjob.blocked
        j.field "blocked_reason", fjob.blocked_reason
        j.field "all_blocked", (fjob.sent > 0 && fjob.blocked >= fjob.sent)
        if fjob.blocked > 0
          j.field "blocked_note", "refused before the socket: counted in `sent` (payloads tried), " \
                                  "not in `requests` or against max_requests"
        end
      end

      @[Tool("fuzz_status", gated: true, read_only: true, permission: "send", feature: "fuzzer")]
      private def fuzz_status(h) : Result
        fjob = lookup_job(h, @jobs, "fuzz", "status")
        return fjob if fjob.is_a?(Result)
        wait_for_job(fjob, h)
        Result.new(JSON.build do |j|
          j.object do
            j.field "job_id", fjob.id
            j.field "status", fjob.status.to_s
            j.field "total", fjob.total
            j.field "sent", fjob.sent
            # REQUESTS on the wire — retries and redirect hops each cost one here and none in
            # `sent` — and the unit `max_requests` is enforced against. It is what turns a
            # `budget_exhausted` verdict on `sent: 4` under `max_requests: 10` from a riddle
            # into arithmetic; the CLI prints it and the TUI reads it, and this was the one
            # surface that dropped it. See `Fuzz::Progress#requests`.
            j.field "requests", fjob.requests
            j.field "candidates_remaining", (t = fjob.total) ? {0_i64, t - fjob.sent}.max : nil
            j.field "matched", fjob.matched
            emit_match_note(j, fjob)
            emit_run_facts(j, fjob)
            j.field "errors", fjob.errors
            emit_limited_note(j, fjob)
            emit_blocked(j, fjob)
            emit_sent_as_text(j, fjob.facts.unresolved_bind)
            # The template was a cleanly-framed gRPC request and a payload of a different
            # length left its 5-byte length prefix declaring the OLD one — bytes a real gRPC
            # server rejects, sent under `errors: 0`. gori does NOT re-frame them (P7, the same
            # reason update_content_length:false exists); it says so. Only emitted for a run
            # where it happened, so a non-gRPC job's status object is unchanged.
            if fjob.grpc_stale > 0
              j.field "grpc_stale_prefix", fjob.grpc_stale
              j.field "grpc_requests_scanned", fjob.grpc_requests
              # Two sentences, because the remedy differs. Without `reframe_grpc` the prefix
              # was left alone by policy and naming the argument is the useful half; WITH it
              # these are the requests the reframe could not repair unambiguously (a
              # client-streaming body, a grpc-web-text body), and pointing the agent at an
              # argument it already passed would read as gori not having heard it.
              j.field "grpc_stale_prefix_reason",
                if fjob.reframe_grpc?
                  "#{Serialize.text(fjob.grpc_stale_reason)} — reframe_grpc could not recompute " \
                  "the gRPC length prefix unambiguously (a multi-message body, or grpc-web-text); " \
                  "#{fjob.grpc_stale} of #{fjob.grpc_requests} requests went out stale"
                else
                  "#{Serialize.text(fjob.grpc_stale_reason)} — the template's gRPC length prefix " \
                  "is not recomputed when a payload changes the message length; " \
                  "#{fjob.grpc_stale} of #{fjob.grpc_requests} requests left it stale " \
                  "(pass reframe_grpc:true to recompute it)"
                end
            end
            # A WebSocket session came back with a non-fatal advisory — an accept-header
            # mismatch, an unconfirmed delivery, a script the peer's CLOSE cut short, or a
            # transcript a capture cap truncated. NOT counted in `errors`: the session ran and
            # its response is real evidence, so folding these in would inflate the tally and
            # flip a clean job's verdict. Emitted only when it happened, so a non-WebSocket
            # job's status object is unchanged.
            if fjob.ws_notes > 0
              j.field "ws_notes", fjob.ws_notes
              j.field "ws_note_reason",
                "#{Serialize.text(fjob.ws_note_reason)} — #{fjob.ws_notes} " \
                "session#{fjob.ws_notes == 1 ? "" : "s"} reported it; the responses are real, " \
                "but the transcript may be short of what the origin sent"
            end
            j.field "stored_results", fjob.results.size
            emit_rows_kept(j, fjob)
            j.field "record_history", fjob.record_history.to_s
            emit_fuzz_save_state(j, fjob)
            j.field("tls_preset", fjob.tls_preset) if fjob.tls_preset
            emit_request_macro_status(j, fjob.facts.request_macro)
            j.field "recorded_flows", fjob.recorded_flows
            j.field "history_truncated", fjob.history_truncated?
            j.field "job_complete", fjob.status != :running
            j.field "incomplete_reason", fuzz_incomplete_reason(fjob)
            j.field("first_error_class", fjob.first_error_class) if fuzz_all_failed?(fjob)
            # Why the run's own `stop_on` ended it (issue #1240) — present only for a
            # :condition_met run, so a non-stop_on job's status object is unchanged.
            j.field("stop_reason", Serialize.text(fjob.stop_reason)) if fjob.stop_reason
            # And WHICH result it tripped on (issue #1270): the row's `index`, and the `stop_index`
            # a save_results run keeps for get_fuzz_run after the job is gone. The stop row rides
            # the match budget of the live cache, so fuzz_results lacks it only once
            # `results_truncated` — the saved run, which checks its archive, never points at nothing.
            j.field("stop_index", fjob.stop_index) if fjob.stop_index
            j.field "error", fjob.error_msg
            emit_audit(j, fjob.audit, fjob.ended_at_ms)
          end
        end)
      end

      FUZZ_RESULTS_LIMIT = PageLimit.new(100, 1000)

      @[Tool("fuzz_results", gated: true, read_only: true, requires: ["get_flow"], permission: "send", feature: "fuzzer")]
      private def fuzz_results(h) : Result
        fjob = lookup_job(h, @jobs, "fuzz", "results")
        return fjob if fjob.is_a?(Result)
        cluster_args = fuzz_cluster_args(h)
        return cluster_args if cluster_args.is_a?(Result)
        pg = page_args(h, FUZZ_RESULTS_LIMIT)
        wait_for_job(fjob, h)
        return fuzz_results_clusters(fjob, h, cluster_args) if cluster_args.requested?
        # `matched_only` FILTERS, and it has to: the stored set is not matched-only. Since
        # `store_fuzz_result` began keeping a row whose request was re-sent, retried or came
        # back truncated, `fuzz_results` has mixed matches with non-matches — and the row
        # carried no bit that told them apart, so an agent reading the page as its findings
        # counted requests the matcher had rejected. The argument declared itself a "no-op"
        # while that was true; it stopped being true and the sentence stayed.
        #
        # Selected by INDEX rather than by zipping the two arrays: `result_flow_ids` is
        # index-aligned with `results`, and a filtered page still has to point each row at the
        # History flow that IS its evidence.
        rows = fjob.results
        matched_only = bool_arg(h, "matched_only", false)
        picked, pending = fuzz_result_positions(fjob, matched_only)
        last = pg.offset < picked.size ? Math.min(pg.offset + pg.limit, picked.size) : pg.offset
        returned = last - pg.offset
        page = picked[pg.offset...last]? || [] of Int32
        page_flow_ids = validated_fuzz_flow_ids(fjob, page)
        parts = fit_rows(page) do |rj, pos, k|
          Serialize.fuzz_result(rj, rows[pos], page_flow_ids[k], fjob.include_sensitive?,
            payload_cap: Serialize::ROW_PAYLOAD_BYTES)
        end
        cut = parts.size < page.size
        if cut
          returned = parts.size
          last = pg.offset + returned
          page = page.first(returned)
        end
        Result.new(JSON.build do |j|
          j.object do
            j.field("results") { raw_rows(j, parts) }
            emit_page(j, pg, returned, cut: cut)
            j.field "total_available", picked.size
            j.field "matched_only", matched_only
            # What the filter is selecting FROM, so a caller that passed matched_only can see
            # how many non-matching rows the run kept rather than having to page twice to
            # find out.
            j.field "total_stored", rows.size if matched_only
            # `job_complete` = the JOB finished. `page_complete` is about THIS page:
            # whether it reached the end of the stored rows.
            j.field "job_complete", fjob.status != :running
            j.field "page_complete", last >= picked.size
            emit_more(j, last < picked.size, last, live: fjob.status == :running)
            # Completed rows held back behind a lower index still in flight; they join the
            # end of this ordering as it lands, so page on from `next_offset` (offset + returned).
            j.field "rows_pending", pending if pending > 0
            j.field "incomplete_reason", fuzz_incomplete_reason(fjob)
            emit_rows_kept(j, fjob)
            j.field "history_truncated", fjob.history_truncated?
            emit_fuzz_save_state(j, fjob)
            emit_match_note(j, fjob)
            emit_run_facts(j, fjob)
            emit_sent_as_text(j, fjob.facts.unresolved_bind)
            # A match with no way to its body. The default `record_history: "none"` records no
            # History flow and `save_results` keeps no run, so every row on this page lacks the
            # `flow_id` a follow-up `get_flow` would take — said here, where the missing field
            # is noticed, rather than only in the start echo read before any hit existed.
            if fjob.record_history == :none && fjob.persistence.nil? && page.any? { |pos| rows[pos].matched? }
              j.field "evidence_note", "this run recorded no History (record_history: \"none\", the default) " \
                                       "and saved no results, so matched rows carry no flow_id and their " \
                                       "response bodies are not retrievable. Re-run with record_history: " \
                                       "\"matched\" (a get_flow pointer per match) or save_results: true."
            end
          end
        end)
      end

      # A finished job every send of which failed: `done` over zero answers is a dead target.
      private def fuzz_all_failed?(fjob : FuzzJob) : Bool
        fjob.status == :done && Fuzz.all_failed?(fjob.sent, fjob.failed, fjob.matched)
      end

      private def fuzz_incomplete_reason(fjob : FuzzJob) : String?
        incomplete_reason(fjob.status) || (fuzz_all_failed?(fjob) ? "all_failed" : nil)
      end

      # Answered, but as a rate limit: those payloads were not tested, and nothing else in
      # `sent`/`errors` says so. Only emitted for a run where it happened.
      private def emit_limited_note(j : JSON::Builder, fjob : FuzzJob) : Nil
        return unless note = Fuzz.limited_note(fjob.limited, fjob.backed_off)
        j.field "rate_limited", fjob.limited
        j.field "rate_limit_waits", fjob.backed_off
        j.field "rate_limited_note", note
      end

      # What auto-calibration dropped and kept, and a row far slower than the rest: the page of
      # rows shows neither.
      private def emit_run_facts(j : JSON::Builder, fjob : FuzzJob) : Nil
        Fuzz.emit_run_facts(j, fjob.calibrated_out, fjob.raw_echoes, fjob.slowest, ->(t : String) { Serialize.text(t) })
      end

      # With no predicate every response passes, so a reflection sweep reads as all hits. Not
      # said when nothing answered: there was no response to count as matched.
      private def emit_match_note(j : JSON::Builder, fjob : FuzzJob) : Nil
        return if fjob.facts.selective
        return if fjob.sent > 0 && fjob.failed >= fjob.sent
        hint = fjob.facts.extracting ? "pass match:{regex:…}" : "pass match:{regex:…} or extract"
        j.field "match_note", "no match/filter rule, so every response counts as matched; " \
                              "#{hint} to find a reflection, or fuzz_results{clusters:true} to see the rare response shapes"
      end

      # The positions in `fjob.results` that `fuzz_results` pages, and how many it holds back.
      # A live run pages only the rows no later result can land below (`FuzzJob#done`),
      # so an offset names the same rows on the next call; the rest are `rows_pending`.
      private def fuzz_result_positions(fjob : FuzzJob, matched_only : Bool) : {Array(Int32), Int32}
        rows = fjob.results
        listed = matched_only ? (0...rows.size).select { |i| rows[i].matched? } : (0...rows.size).to_a
        picked = listed.select { |i| fjob.pageable?(rows[i]) }
        # Counted over THIS listing: a held-back row matched_only would hide is not pending here.
        pending = listed.size - picked.size
        # `results` holds a concurrent run's rows as they COMPLETED; page them in index order,
        # as the TUI lists them and a saved run is read back (`ORDER BY idx, id`), so an offset
        # names the same rows every surface does (#1432). Arrival breaks a resend's tie.
        picked.sort_by! { |i| {rows[i].index, i} }
        {picked, pending}
      end

      # The History flow id of each cached result at `positions` (indices into `fjob.results`),
      # aligned with them. A live MCP job can outlast a peer's History clear, so a saved bare id
      # is returned only while it still names THIS result's Fuzzer row; a later Import/capture
      # or another result from the same job may otherwise inherit the id.
      private def validated_fuzz_flow_ids(fjob : FuzzJob, positions : Array(Int32)) : Array(Int64?)
        flow_ids = fjob.result_flow_ids
        flow_refs = fjob.result_flow_source_refs
        wanted = positions.compact_map { |pos| flow_ids[pos]? }
        current_flow_refs = {} of Int64 => String
        store.flow_rows(wanted.uniq).each do |row|
          if row.source.try(&.fuzzer?) == true
            row.source_ref.try { |ref| current_flow_refs[row.id] = ref }
          end
        end
        positions.map do |pos|
          flow_id = flow_ids[pos]?
          if fid = flow_id
            expected_ref = flow_refs[pos]?
            flow_id = nil unless expected_ref && current_flow_refs[fid]? == expected_ref
          end
          flow_id
        end
      end

      @[Tool("fuzz_stop", gated: true, agent_action: true, permission: "send", feature: "fuzzer")]
      private def fuzz_stop(h) : Result
        fjob = lookup_job(h, @jobs, "fuzz", "stop")
        return fjob if fjob.is_a?(Result)
        stop_and_report(fjob)
      end

      # Build a ready-to-run engine + its origin + total + effective {http2, http3} + what the `marks`
      # did (`fuzz_marks_warning`, reported by `fuzz_start`) from the tool args. Raises FuzzArgError (clean message) on any malformed
      # input.
      private def build_fuzz_job(h, ob : Outbound, save_results : Bool = false) : {Fuzz::Engine, Fuzz::Origin, Int64?, {Bool, Bool}, String?, Int32?, Array(Symbol), Fuzz::GrpcFieldTemplate?, String?, String, String?, Int64?, String?, Array(PayloadFrom::Report), String}
        options = fuzz_plan_options(h, save_results)
        text = options.template
        config = options.config
        transport = {options.http2?, options.http3?}
        effective_sni = options.sni
        plan = Fuzz::Plan.build(options, ob)
        # `ws_frames` is nil for an HTTP sweep and the OUTBOUND frame count for a WebSocket one,
        # so `fuzz_start`'s echo can say which engine the job actually took. An agent that seeded
        # from a `repeater_id` cannot otherwise tell whether its frames were picked up.
        {plan.engine, plan.origin, plan.total, transport, fuzz_marks_warning(plan),
         plan.ws_script.try(&.frames.size), plan.ws_ignored_knobs, plan.grpc_fields,
         plan.tls_preset,
         plan.engine.label,
         effective_sni, config.max_requests, unused_sets_warning(plan), plan.payload_reports,
         plan.request_target}
      rescue ex : Fuzz::PlanError
        raise FuzzArgError.new(fuzz_plan_error(ex, text))
      rescue ex : File::Error
        raise FuzzArgError.new("wordlist error: #{ex.message}")
      rescue ex : RequestMacro::Runner::ApprovalPending
        raise ex # `fuzz_start` raises the card for it
      rescue ex : Fuzz::CommandsRefused
        raise ex # `launch_fuzz` answers it (`fuzz_commands_refused`)
      rescue ex : Gori::Error
        # A payload set's own clean error (a bad wordlist/preset path, an unknown preset
        # reached via size()) — surfaced as a clean arg error, not an internal crash.
        raise FuzzArgError.new(ex.message || "payload set error")
      end

      private def fuzz_plan_options(h, save_results : Bool = false) : Fuzz::PlanOptions
        text, default_target, src_transport, evidence, src_sni, src_tls_preset = fuzz_template_source(h)
        use_h2, use_h3 = transport_arg(h, *src_transport)
        mode = fuzz_mode(h)
        # The WebSocket decision, by the SEED rather than by a flag — the same rule
        # `gori run fuzz` follows: a template either declares an `Upgrade: websocket` handshake
        # or it does not, and a second source of truth could disagree with the bytes.
        # `ws_http_only` is the inverse escape hatch, and sweeping the handshake as an ordinary
        # request is a real test (an origin that answers 200 to an upgrade), not a fallback.
        ws_messages = fuzz_ws_messages(h, text)
        if ws_messages
          # Refused BEFORE the sweep dials. Each of these is a genuine incompatibility rather
          # than an inert flag — the inert ones are reported by `Plan#ws_ignored_knobs`.
          if optional_int_arg(h, "race_count")
            raise FuzzArgError.new("race_count is HTTP-only — a race releases the last bytes of N HTTP " \
                                   "requests together, and a framed exchange has no such form. Pass " \
                                   "ws_http_only:true to race the handshake itself")
          end
          # Only against an RFC 6455 UPGRADE handshake. An RFC 8441 extended CONNECT IS the h2
          # WebSocket (#733), so `http2` there is not a conflict — it is what the seed already
          # says. `Fuzz::Plan.build_ws_script` is the backstop and draws the line in the same
          # place; `gori run fuzz` says it in the same words.
          if bool_arg(h, "http2", false) && !Gori::Proxy::WS.extended_connect_request?(text)
            raise FuzzArgError.new("http2 and an `Upgrade: websocket` sweep cannot combine — HTTP/2 has " \
                                   "no upgrade mechanism (RFC 9113 §8.1), so a WebSocket over h2 is opened " \
                                   "by an RFC 8441 extended CONNECT instead, which this template is not. " \
                                   "Pass ws_http_only:true to sweep the handshake as an h2 request")
          end
          if use_h3
            raise FuzzArgError.new("http3 and a WebSocket sweep cannot combine — gori has no WebSocket " \
                                   "over HTTP/3 (RFC 9220). Pass ws_http_only:true to sweep the handshake " \
                                   "as an HTTP/3 request")
          end
          if fuzz_record_policy(h) != :none
            raise FuzzArgError.new("#{Fuzz::HistoryRecord::WS_UNSUPPORTED}. Pass ws_http_only:true to " \
                                   "sweep the handshake as an ordinary request, which does record")
          end
          # An RFC 8441 script IS h2, so `use_h2` follows the handshake rather than being
          # forced off: the echo/plan must not report h1 for a socket opened over h2.
          use_h2 = Gori::Proxy::WS.extended_connect_request?(text)
        end
        # `.presence`: a schema-filling client sends `""` for every declared property (see
        # `describes?`), and a bare `str` read it as an explicit override — winning over the
        # seed session's stored SNI AND reaching the dial as an empty name, which OpenSSL
        # treats as "send no SNI extension, check no hostname". `send_request`/`discover`
        # already read theirs this way.
        # A capture's SNI goes with the capture's origin, never onto a caller's `url` (as
        # `create_repeater{flow_id}` has it).
        src_sni = nil if optional_int_arg(h, "flow_id") && str(h, "url").presence
        effective_sni = str(h, "sni").presence || src_sni
        config = fuzz_config(h, mode, src_tls_preset)
        matcher = fuzz_matcher(h)
        # The `stop_on` condition (issue #1240): `after_matches` on the config, a separate
        # match/filter predicate on the matcher — evaluated on the one decode `build` pays for.
        # Set BEFORE spec_error so a bad stop term ("size: 1O00") is refused by the same
        # validator, and BEFORE `config.keep` below so both #1240 knobs land together.
        config.stop_after_matches, matcher.stop_condition = fuzz_stop_on(h)
        config.keep = fuzz_keep(h)
        # `keep` governs only the `save_results` archive; without one it did nothing. Refused,
        # as the CLI's `--keep` without `fuzz save` is.
        if config.keep.interesting? && !save_results
          raise FuzzArgError.new("'keep' applies to the save_results archive; pass save_results: true")
        end
        # A `match`/`filter` term that can never fire (`size: "1O00"`, `status: "2OO"`) used to
        # run the whole sweep and report `matched: 0` — the "nothing there" an agent acts on.
        # Also names a bad `stop_on` term ("stop match size spec …").
        if spec_err = matcher.spec_error
          raise FuzzArgError.new(spec_err)
        end
        if save_results
          config.keep_bodies = :all
          matcher.keep_bodies = :all
        end
        Fuzz::PlanOptions.new(text,
          # A `flow_id` template is CAPTURED evidence; a `template` string is the caller's
          # draft. See `Fuzz::PlanOptions#evidence?`.
          evidence: evidence,
          # `verbatim:true` — `send_request`'s word, with its meaning: see `Fuzz::PlanOptions#verbatim?`.
          verbatim: bool_arg(h, "verbatim", false),
          default_target: default_target, target: str(h, "url"),
          auto_mark: bool_arg(h, "auto", false), marks: fuzz_marks(h), params: fuzz_params(h),
          # The schema-known gRPC fields to sweep, as the caller NAMED them.
          grpc_fields: string_array_arg(h, "fields"), http2: use_h2, http3: use_h3,
          sources: fuzz_sources(h), processors: fuzz_processors(h),
          # A payload spliced into a query-string / form-body position is percent-encoded by
          # default (`Fuzz::AutoEncode`), on this surface for the same reason as on the other
          # two: `auto:true` finds the position, and an agent that then sends `<script>` was
          # producing a corrupt request line, not a test. `no_encode:true` is the way out.
          auto_encode: !bool_arg(h, "no_encode", false),
          config: config, matcher: matcher,
          # Defense-in-depth alongside the job-start Layer-1 check: that check only covers
          # the origin once, not a path a template mutates per-request. The Outbound re-reads
          # the scope periodically, so a mid-run EXCLUDE / Sandbox toggle stops the sweep.
          verify: !bool_arg(h, "insecure", false) && @verify_upstream,
          # SNI independent of the Host header is the vhost-confusion / domain-fronting test.
          # `Fuzz::PlanOptions` and the CLI have always carried it; MCP's only route to it was
          # create_repeater{sni} → send_request{repeater_id}, i.e. not a sweep at all.
          # An explicit `sni` wins; otherwise the source's own (a repeater session's stored SNI).
          sni: effective_sni,
          overrides: HostOverrides.load(store),
          ws_messages: ws_messages,
          # The bound project, for any `payload_from` set: the plan builder reads it there.
          project: store,
          # "Run local commands" off, or set to ask and not yet approved: see `exec_refusal`.
          commands_allowed: !@denied_permissions.includes?("exec") && !approval_asks.includes?("exec"))
      end

      # MCP's wording for payload sets the run will never draw from (see
      # `Fuzz::Plan#unused_payload_sets`), or for positions that reuse set 1 instead
      # (`Fuzz::Plan#reused_set_note`, the same sentence `gori run fuzz` prints). Worded here, from the plan, rather than passed as a
      # raw count: the remedy differs by mode, and `sniper` (the DEFAULT, so the common way to
      # arrive here) wants a different answer than `pitchfork` does.
      private def unused_sets_warning(plan : Fuzz::Plan) : String?
        # The two never coincide: fewer sets than positions leaves none unused (#1704).
        if note = plan.reused_set_note
          return note
        end
        n = plan.unused_payload_sets
        return nil if n.zero?
        remedy =
          if plan.config.mode.per_position?
            "#{plan.config.mode.label} draws set k for position k and this run marks " \
            "#{plan.position_count}; mark another position or drop the extra set"
          else
            "#{plan.config.mode.label} uses ONE shared payload set; pass mode " \
            "\"pitchfork\" (lockstep) or \"clusterbomb\" (every combination) to use them all"
          end
        "#{n} payload set#{n == 1 ? "" : "s"} will not be used: #{remedy}"
      end

      # `marks`, refusing an empty token, which every occurrence check would read as "not found".
      private def fuzz_marks(h) : Array(String)
        marks = string_array_arg(h, "marks")
        raise FuzzArgError.new("'marks' has an empty token — name the literal text to mark") if marks.any?(&.empty?)
        marks
      end

      private def fuzz_params(h) : Array(String)
        params = string_array_arg(h, "params")
        raise FuzzArgError.new("'params' has an empty name — name the parameter whose value to mark") if params.any?(&.empty?)
        params
      end

      # What the `marks` did that the run's count alone does not say, or nil — the CLI's
      # `warn_fuzz_marks` notes, in one field. A token that is not in the request at all used to
      # pass in silence, as did one that swept several spots (the HTTP version, the Host port).
      private def fuzz_marks_warning(plan : Fuzz::Plan) : String?
        notes = [] of String
        unless (missing = plan.missing_marks).empty?
          notes << "#{missing.map(&.inspect).join(", ")}: not found in the request, so added no position"
        end
        unless (shadowed = plan.shadowed_marks).empty?
          notes << "#{shadowed.map(&.inspect).join(", ")}: added no position — every occurrence is inside a " \
                   "§…§ that was already there (`auto`, an earlier mark, or the flow_id capture's own), or " \
                   "flush against one; those positions are swept, this token added none"
        end
        framing = plan.mark_framing_hits
        plan.mark_matches.each do |(tok, occ)|
          # Occurrences, not positions: two that touch fold into one (`Fuzz::Plan`).
          if where = framing[tok]?
            notes << "#{tok.inspect} occurs #{occ == 1 ? "once" : "#{occ} times"}, including #{where.join(" and ")}; " \
                     "to sweep one parameter's value, use params"
          elsif occ > 1
            notes << "#{tok.inspect} occurs #{occ} times (including any in the request line and headers)"
          end
        end
        plan.chunked_note.try { |note| notes << note }
        notes.empty? ? nil : notes.join("; ")
      end

      # The NoTarget sentence of `fuzz_start`, `mine_start` and `sequence_start`. An agent reads
      # a template's Host header as its target, and one evaluator lost a call to it: the plan
      # never takes it (a header names no scheme), so the refusal says why when there is one.
      # The echoed Host is the caller's text: scrubbed, one line, clipped.
      private def no_target_message(template : (String | Bytes)?) : String
        plain = "provide a 'url' target (scheme://host) or a flow_id that carries one"
        text = template.is_a?(Bytes) ? String.new(template) : template
        host = text.try { |t| Fuzz::Template.host_header(t) }.try { |h| Serialize.text(h) }
        return plain unless host
        %(#{plain} — a template's Host header does not choose the target (it carries no scheme), e.g. url:"http://#{host}" or url:"https://#{host}")
      end

      # MCP's wording for a plan the args can't produce — the builder reports the
      # machine-readable `reason`, the sentence (and the arg names it points at) is ours.
      # `template` is the seeded text, needed only to tell the two NoPositions cases apart.
      private def fuzz_plan_error(ex : Fuzz::PlanError, template : String? = nil) : String
        case ex.reason
        in Fuzz::PlanError::Reason::NoPositions
          # Every `§` present is LITERAL: an escaped `§§`, which is what the `flow_id` seed
          # makes of a capture's own `§`, or an unpaired one the caller typed. `Template
          # .auto_mark` is a documented no-op once ANY `§` is in the text, so "pass auto:true"
          # is advice that cannot work here — and telling an agent to retry with it would send
          # it round the same loop. `marks` still names a position, so that is what is offered.
          if names = ex.missing_params
            "no query, cookie or body parameter is named #{names.map(&.inspect).join(", ")} ('params' marks a " \
            "parameter's value; 'marks' marks literal text)"
          elsif (t = template) && Fuzz::Template.marker_bytes_in?(t.to_slice)
            "template has no §…§ positions — every § in it is literal (a flow_id capture's § " \
            "is escaped to §§ so the site's own text is not swept), and 'auto' adds nothing " \
            "while any § is present; name a position with 'marks'"
          else
            if missing = ex.detail
              "none of 'marks' occurs in the request (#{missing}), so the template has no §…§ positions"
            else
              "template has no §…§ positions (add markers, name a parameter with 'params' or a token with 'marks', or pass auto:true; " \
              "a {\"null\":N} set alone repeats the request as it is)"
            end
          end
        in Fuzz::PlanError::Reason::NoTarget
          no_target_message(template)
        in Fuzz::PlanError::Reason::BadTarget
          ex.message.to_s # names the host it could not parse, or the scheme it refused
        in Fuzz::PlanError::Reason::NoPayloads
          if empty = ex.detail
            "nothing to send: #{empty}"
          else
            "no payloads — pass 'payloads' as a JSON array of sets, e.g. #{PAYLOADS_EXAMPLE}"
          end
        in Fuzz::PlanError::Reason::UnresolvedEnv
          env_unresolved_error(ex.detail)
        in Fuzz::PlanError::Reason::BadRaceCount
          if needed = ex.detail
            "race_count exceeds max_requests: #{ex.message} — raise max_requests to #{needed} or lower race_count"
          else
            "race_count must be at least 2 (a race needs at least two connections in flight; 1 is just a send)"
          end
        in Fuzz::PlanError::Reason::TlsPreset
          ex.message || "unknown tls_preset"
        end
      end

      # The audit/evidence policy for a fuzz run: none (default) | matched | all.
      # `matched` records each MATCHED result's rendered request + response as a
      # History flow; `all` records every sent request (bounded by FUZZ_HISTORY_MAX).
      #
      # `true`/`false` are accepted as aliases for `all`/`none`: `send_request.record_history`
      # — the sibling tool an agent learns this argument name from — is a BOOLEAN defaulting to
      # true, and `true` here used to fall through to `:none`, i.e. the audit trail the caller
      # explicitly asked for was silently not kept. `true` means "record what this run sends",
      # which for a sweep is `all`.
      #
      # Anything else is REFUSED BY NAME rather than degraded to `:none`, the same contract
      # `optional_bool_arg` states for a boolean ("a lenient coercion is fine, a SILENT one is
      # not"): `record_history:"yes"` or `1` asked for evidence and got none, with a cheerful
      # `"record_history":"none"` in the echo.
      private def fuzz_record_policy(h) : Symbol
        return :none unless present?(h, "record_history")
        raw = h["record_history"]
        case bool_value(raw)
        when true  then return :all
        when false then return :none
        end
        spelled = raw.as_s?.try(&.strip.downcase)
        unless spelled && RECORD_HISTORY_MODES.includes?(spelled)
          raise FuzzArgError.new("invalid 'record_history' #{raw.to_json} " \
                                 "(expected #{RECORD_HISTORY_MODES.join(" | ")}; true = all, false = none)")
        end
        spelled.to_s == "matched" ? :matched : (spelled.to_s == "all" ? :all : :none)
      end

      # {template text, the seeding flow's target, {http2, http3}, EVIDENCE?}. The last element is the
      # provenance bit `Fuzz::PlanOptions#evidence?` documents: a `flow_id` template is a
      # CAPTURE, a `template` string is a draft the caller typed. `gori run fuzz` has carried
      # it at its own `--flow` seed since #556; MCP did not, so an agent seeding a sweep from
      # an OData capture (`$filter`, `$top`) had the run REFUSED for an unbound variable
      # nobody typed, and a captured bare-LF head was silently promoted to CRLF — the one
      # thing that makes every desync result from the sweep unreadable.
      # The last tuple element is the SEEDING SESSION's TLS fingerprint (#844), nil for every
      # other source. Carried for the same reason `sni` (the one before it) is: a sweep seeded
      # from a tab has to dial the handshake that tab dials, or every result is about a
      # ClientHello the tab never sends. An explicit `tls_preset` argument still wins.
      private def fuzz_template_source(h) : {String, String?, {Bool, Bool}, Bool, String?, String?}
        # One seed only. This used to return on the FIRST of template → flow_id → repeater_id,
        # so `{flow_id: 10, repeater_id: 3}` swept flow 10 and never said the repeater seed was
        # dropped. The CLI refuses every such pair for exactly that reason; so does this.
        given = [] of String
        given << "template" if str(h, "template").try(&.presence)
        given << "flow_id" if optional_int_arg(h, "flow_id")
        given << "repeater_id" if optional_int_arg(h, "repeater_id")
        if given.size > 1
          raise FuzzArgError.new("pass ONE template source, got #{given.join(" + ")} — they describe different requests and only one can be swept")
        end
        if t = str(h, "template")
          return {t, nil, {false, false}, false, nil, nil} unless t.strip.empty?
        end
        if id = optional_int_arg(h, "flow_id")
          detail = store.get_flow(id)
          raise FuzzArgError.new("no flow with id #{id}") unless detail
          built = Repeater::FlowRequest.build(detail)
          # The capture's `§` is escaped to the `§§` literal `Fuzz::Template.parse` defines,
          # and nothing is scrubbed — the same seed treatment `gori run fuzz --flow` and
          # `FuzzerView#load` apply, for the same two reasons. `§…§` is the position syntax
          # but `§` is also U+00A7, ordinary text: a captured `"mk":"§SEED§"` used to be swept
          # with every payload though the agent passed neither `auto` nor `marks`. And a
          # capture that is legitimately not valid UTF-8 had every such byte rewritten to
          # U+FFFD, with Content-Length resynced to the corruption, before the sweep ran.
          # `render` puts the single `§` back, so the request still replays byte-exact.
          return {String.new(Fuzz::Template.escape_literal_markers(built.bytes)), built.target, {built.http2, built.http3}, true,
                  Repeater::FlowRequest.seed_sni(detail), nil}
        end
        if rid = optional_int_arg(h, "repeater_id")
          rec = store.get_repeater(rid)
          raise FuzzArgError.new("no repeater session #{rid}") unless rec
          # Markers escaped like the flow_id seed (a stored `§` is literal text, not a position).
          # Evidence only while the session still holds its flow seed's bytes untouched
          # (`Repeater::DraftMarkers.evidence?`, #1670): otherwise it is the operator's draft and
          # its `$NAME` bindings expand, the same as send_request from a repeater.
          # `rec.sni` rides along: a session pinned to a specific SNI (vhost routing, a cert-pinned
          # origin) must be swept against THAT name, or this reaches a different vhost — or fails
          # the handshake — where `send_request{repeater_id}` succeeds. `rec.tls_preset` rides
          # along for the same reason one layer down the stack: an origin that answers a bare
          # OpenSSL hello with a challenge is exactly why the tab carries a preset, and a sweep
          # that dropped it would measure the challenge rather than the endpoint.
          return {String.new(Fuzz::Template.escape_literal_markers(rec.request)), rec.target, {rec.http2?, rec.http3?},
                  Repeater::DraftMarkers.evidence?(store, rec), rec.sni, rec.tls_preset}
        end
        raise FuzzArgError.new("provide a 'template' (raw request with §…§), a 'flow_id', or a 'repeater_id'")
      end

      # The caller's own `messages` array — a DRAFT they authored, so `evidence: false`: a `$KEY`
      # in it resolves and a `§` in it is theirs to mean.
      #
      # Entries go through `ws_out_message_item`, the ONE parser `send_websocket` and
      # `ws_out_messages` use, so a named opcode, a `fin:0`, an `rsv`, a `mask_key` and a
      # disagreeing `len` mean here exactly what they mean there. Re-reading the keys locally is
      # the defect that method's own comment records: `as_i?` returns nil for a NAMED opcode and
      # `as_bool?` for the `0`/`1` the schema advertises, so a PING went out as TEXT and `fin:0`
      # as FIN=1, with `isError:false`.
      private def fuzz_ws_override(raw : JSON::Any) : Array(Fuzz::WsMessageSource)
        # A string is a JSON-encoded array when it parses as one, and otherwise the
        # newline-separated TEXT-frame form the schema advertises — never a parse error, which
        # used to escape every rescue here as INTERNAL.
        text = raw.as_s?
        arr = raw.as_a? || text.try { |t| (JSON.parse(t).as_a? rescue nil) }
        msgs =
          if arr
            arr.map do |item|
              msg, err = ws_out_message_item(item)
              raise FuzzArgError.new(ws_entry_error("messages", item, err)) unless msg
              msg
            end
          elsif text
            ws_text_lines(text)
          else
            raise FuzzArgError.new("'messages' must be an array of frames or a newline-separated string")
          end
        msgs.map { |msg| Fuzz::WsMessageSource.new(msg.opcode, String.new(msg.payload), msg.shape, false) }
      end

      # The outbound WebSocket frame script for this sweep, or nil when it is not a WS run.
      #
      # nil means "sweep this as HTTP", and there are three ways to get it: the template
      # declares no `Upgrade: websocket` handshake, the caller passed `ws_http_only:true`, or
      # the seed is a WebSocket but carries no frames and the caller named none — which would be
      # a handshake-only script, i.e. exactly what an HTTP sweep of the same bytes already is.
      #
      # `messages` REPLACES the seed's stored frames, the same rule `gori run fuzz --message` and
      # `gori run repeater send --message` both apply. Entries go through
      # `ws_out_message_item` — the ONE parser `send_websocket` and `ws_out_messages` use — so a
      # named opcode, a `fin:0`, an `rsv`, a `mask_key` and a disagreeing `len` mean here exactly
      # what they mean there. Re-deriving them would reintroduce the defect that comment records
      # (a PING sent as TEXT, a CLOSE as BINARY, with `isError:false`).
      private def fuzz_ws_messages(h, text : String) : Array(Fuzz::WsMessageSource)?
        # A JSON `null`, `""` or `[]` is ABSENT (`describes_value?`): a `JSON::Any` wrapping nil
        # is truthy, and a schema-filling client's empty filler must not override the seed's
        # frames or refuse an HTTP template.
        given = h["messages"]?.try { |v| describes_value?(v) ? v : nil }
        # Either handshake (#733): an RFC 6455 `Upgrade:` head or an RFC 8441 extended CONNECT.
        upgrade = Repeater::WsEngine.replayable?(text)
        http_only = bool_arg(h, "ws_http_only", false)
        # An explicit `messages` that cannot be sent is REFUSED, never dropped. Returning nil
        # here — which is what this did — ran the sweep as plain HTTP with the agent's whole
        # frame script silently discarded, `websocket`/`ws_frames_out` absent from the echo and
        # no error anywhere. `gori run fuzz` aborts on both of these, and an agent has less
        # ability than a human to notice the omission, not more. `Plan.build`'s `WsError`
        # backstop cannot catch it either: the early return means it never sees the frames.
        if given
          unless upgrade
            raise FuzzArgError.new("'messages' describes a WebSocket exchange, but this template " \
                                   "declares no WebSocket handshake for the frames to ride — neither an " \
                                   "`Upgrade: websocket` request nor an RFC 8441 extended CONNECT. " \
                                   "Seed from a WebSocket flow_id/repeater_id, or drop 'messages' to " \
                                   "sweep it as HTTP")
          end
          if http_only
            raise FuzzArgError.new("'messages' and ws_http_only:true contradict each other — " \
                                   "ws_http_only sweeps the handshake as an ordinary HTTP request, " \
                                   "which sends no frames. Drop one of the two")
          end
          return fuzz_ws_override(given)
        end
        return nil if http_only || !upgrade
        fuzz_ws_seed(h)
      end

      # The frames a `flow_id` / `repeater_id` seed carries, or nil when it carries none.
      # Split from `fuzz_ws_messages` so neither half sits over the complexity limit; the
      # refusals above are about the CALLER's arguments, this is about the STORE's rows.
      private def fuzz_ws_seed(h) : Array(Fuzz::WsMessageSource)?
        flow_id = optional_int_arg(h, "flow_id")
        repeater_id = optional_int_arg(h, "repeater_id")
        rows =
          if flow_id
            store.ws_messages(flow_id)
          elsif repeater_id
            store.ws_messages_for_repeater(repeater_id)
          end
        return nil unless rows
        # `Run.ws_seed_rows` is the shared filter every seed reader goes through: `out` direction
        # only, minus gori's own `[gori]` advisory rows — those are diagnostics gori wrote ABOUT
        # the socket, and replaying one would put gori's sentence on the wire as a TEXT frame.
        kept, dropped = CLI::Run.ws_seed_rows(rows)
        # Said, not swallowed: a seed holding fewer frames than the capture is the same class of
        # problem as one holding an extra, which is why `ws_notice_dropped_note` exists as one
        # sentence for every surface. `send_websocket` puts it on its own result; here the only
        # channel a background job has is the log.
        Log.info { "fuzz_start: #{CLI::Run.ws_notice_dropped_note(dropped)}" } if dropped > 0
        # No frames left: a handshake-only script is exactly what an HTTP sweep of the same
        # bytes already is, and dialing a real socket per payload to send nothing would just
        # wait out the drain. `gori run fuzz` folds the same way.
        return nil if kept.empty?
        # Markers escaped per frame, exactly as the handshake seed escapes them and for the same
        # reason: `§` is U+00A7, ordinary text a captured frame carries for reasons unrelated to
        # gori, and an unescaped `§…§` pair would become a live position nobody marked.
        #
        # `evidence` mirrors the handshake's provenance on each path — a `flow_id` seed is a
        # CAPTURE, and a `repeater_id` seed is a capture only when the session was itself seeded
        # from a flow. Same rule as `send_websocket`.
        seeded =
          if flow_id
            true
          elsif repeater_id
            !!store.get_repeater(repeater_id).try(&.captured?)
          else
            false
          end
        kept.map do |m|
          # Normalize raw captures only; a saved Repeater may hold authored shape overrides.
          Fuzz::WsMessageSource.new(m.opcode,
            String.new(Fuzz::Template.escape_literal_markers(m.payload)),
            CLI::Run.seed_shape(m.shape, captured: !flow_id.nil?), seeded)
        end
      end

      private def fuzz_mode(h) : Fuzz::Mode
        s = str(h, "mode")
        return Fuzz::Mode::Sniper if s.nil? || s.strip.empty?
        Fuzz::Mode.parse?(s) || raise FuzzArgError.new("invalid mode '#{s}' (#{FUZZ_MODES.join("|")})")
      end

      # `marks` and `fields`: a bare array, or a JSON-encoded string of one (LLM clients vary).
      private def string_array_arg(h, key : String) : Array(String)
        arr = json_array_arg(h[key]?, key, " of strings") || return [] of String
        arr.map { |v| v.as_s? || raise FuzzArgError.new("each '#{key}' entry must be a string") }
      end

      # `raw` as a JSON array: a real one, or a JSON-encoded string of one (LLM clients vary in
      # which they send). nil when absent, null or a blank string; `of` names the element kind
      # in the refusals.
      private def json_array_arg(raw : JSON::Any?, key : String, of : String = "") : Array(JSON::Any)?
        return nil unless raw && !raw.raw.nil?
        if a = raw.as_a?
          a
        elsif s = raw.as_s?
          return nil if s.strip.empty?
          parsed = JSON.parse(s) rescue raise FuzzArgError.new("'#{key}' must be a JSON array#{of}")
          parsed.as_a? || raise FuzzArgError.new("'#{key}' must be a JSON array")
        else
          raise FuzzArgError.new("'#{key}' must be a JSON array#{of} (not a bare string/scalar)")
        end
      end

      # `raw` as a JSON object, read the same two ways as `json_array_arg`. `shape` follows
      # "must be a JSON object" in the refusal for a string that is not one.
      private def json_object_arg(raw : JSON::Any?, key : String, shape : String = "") : Hash(String, JSON::Any)?
        return nil unless raw && !raw.raw.nil?
        if o = raw.as_h?
          o
        elsif s = raw.as_s?
          return nil if s.strip.empty?
          (JSON.parse(s).as_h? rescue nil) || raise FuzzArgError.new("'#{key}' must be a JSON object#{shape}")
        else
          raise FuzzArgError.new("'#{key}' must be a JSON object (not a bare string/scalar)")
        end
      end

      # The payload SOURCES, in position order. `Fuzz::Plan.build` pairs each with the
      # shared `processors` pipeline — pairing them here too would build the sets twice.
      private def fuzz_sources(h) : Array(Fuzz::PayloadSource)
        arr = json_array_arg(h["payloads"]?, "payloads", " of sets") || return [] of Fuzz::PayloadSource
        arr.map do |spec|
          obj = spec.as_h? || raise FuzzArgError.new(payload_set_shape_error(arr))
          fuzz_source_from(obj, spec)
        end
      end

      # The examples the `payloads` / `processors` refusals show — one each, so the "absent"
      # and "wrong shape" messages cannot drift apart.
      PAYLOADS_EXAMPLE   = %([{"list":["a","b"]}])
      PROCESSORS_EXAMPLE = %([{"type":"prefix","text":"x"}])

      # A bare array of strings is almost always ONE list set written without its wrapper. Say
      # so with the caller's own values — never accept it as one: the shape is the contract.
      private def payload_set_shape_error(arr : Array(JSON::Any)) : String
        msg = "each payload set must be a JSON object, e.g. #{PAYLOADS_EXAMPLE}"
        return msg unless arr.all?(&.as_s?)
        values = arr.first(2).join(',', &.to_json) + (arr.size > 2 ? ",…" : "")
        %(#{msg} — did you mean one list set, [{"list":[#{values}]}]?)
      end

      # The processing pipeline applied to EVERY payload set (mirrors the CLI's
      # `--prefix`/`--suffix`/`--encode`/`--case`/`--hash`/`--regex-replace`, which all
      # feed one shared `processors` array applied to every source — see cli/run/fuzz.cr).
      # Mirrors string_array_arg's dual bare-array/JSON-encoded-string acceptance
      # (LLM clients vary in whether they send a real array or a JSON string).
      private def fuzz_processors(h) : Array(Fuzz::Processor)
        arr = json_array_arg(h["processors"]?, "processors") || return [] of Fuzz::Processor
        arr.map { |spec| fuzz_processor_from(spec) }
      end

      PROCESSOR_KEYS = {
        "prefix"        => %w[text],
        "suffix"        => %w[text],
        "encode"        => %w[kind],
        "case"          => %w[kind],
        "hash"          => %w[algo],
        "regex_replace" => %w[pattern replacement],
      }

      private def fuzz_processor_from(spec : JSON::Any) : Fuzz::Processor
        obj = spec.as_h? || raise FuzzArgError.new("each processor must be a JSON object, e.g. #{PROCESSORS_EXAMPLE}")
        type = obj["type"]?.try(&.as_s?).try(&.downcase)
        PROCESSOR_KEYS[type]?.try { |keys| refuse_unknown_keys(obj, ["type"] + keys, "#{type} processor") }
        case type
        when "prefix"        then Fuzz::Prefix.new(fuzz_processor_text(obj, "text", "prefix"))
        when "suffix"        then Fuzz::Suffix.new(fuzz_processor_text(obj, "text", "suffix"))
        when "encode"        then Fuzz::Encode.new(fuzz_encode_kind(jstr(obj, "kind")))
        when "case"          then Fuzz::Case.new(fuzz_case_kind(jstr(obj, "kind")))
        when "hash"          then Fuzz::Hasher.new(fuzz_hash_algo(jstr(obj, "algo")))
        when "regex_replace" then fuzz_regex_replace_processor(obj)
        else                      raise FuzzArgError.new(%(unknown processor #{spec} (use prefix/suffix/encode/case/hash/regex_replace)))
        end
      end

      private def fuzz_processor_text(obj : Hash(String, JSON::Any), key : String, type : String) : String
        strict_jstr(obj, key) || raise FuzzArgError.new(%(processor "#{type}" needs a '#{key}' string))
      end

      private def fuzz_regex_replace_processor(obj : Hash(String, JSON::Any)) : Fuzz::RegexReplace
        pattern = strict_jstr(obj, "pattern")
        raise FuzzArgError.new(%(processor "regex_replace" needs a non-empty 'pattern' string)) if pattern.nil? || pattern.empty?
        regex = Regex.new(pattern) rescue raise FuzzArgError.new("invalid processors.regex_replace pattern '#{pattern}'")
        Fuzz::RegexReplace.new(regex, demanded_jstr(obj, "replacement", %(processor "regex_replace")) || "")
      end

      # Like `jstr`, but WITHOUT its `v.to_s` fallback: a JSON null/array/object stays nil
      # instead of stringifying into a truthy-but-garbage value (`nil.to_s` => `""`, which is
      # truthy in Crystal and silently defeats a `jstr(...) || raise` guard; an array/object
      # stringifies into text that can itself pass as a non-empty regex pattern). Used for
      # values spliced directly onto the wire (`text`/`pattern`/`replacement`), where only a
      # genuine JSON string is ever a sane input.
      private def strict_jstr(obj : Hash(String, JSON::Any), key : String) : String?
        obj[key]?.try(&.as_s?)
      end

      private def fuzz_encode_kind(v : String?) : Symbol
        case v.try(&.downcase)
        when "url"    then :url
        when "urlall" then :url_all
        when "base64" then :base64
        when "hex"    then :hex
        else               raise FuzzArgError.new(%(processor "encode" needs 'kind' url|urlall|base64|hex, got #{v.inspect}))
        end
      end

      private def fuzz_case_kind(v : String?) : Symbol
        case v.try(&.downcase)
        when "upper" then :upper
        when "lower" then :lower
        else              raise FuzzArgError.new(%(processor "case" needs 'kind' upper|lower, got #{v.inspect}))
        end
      end

      private def fuzz_hash_algo(v : String?) : Symbol
        case v.try(&.downcase)
        when "md5"    then :md5
        when "sha1"   then :sha1
        when "sha256" then :sha256
        else               raise FuzzArgError.new(%(processor "hash" needs 'algo' md5|sha1|sha256, got #{v.inspect}))
        end
      end

      PAYLOAD_SOURCE_KEYS = %w[list list_base64 wordlist preset payload_from numbers null brute]

      # What a set may name beside its source. An encoding or a prefix is `processors`' job.
      PAYLOAD_SOURCE_OPTIONS = {
        "preset"       => %w[file],
        "payload_from" => %w[include_sensitive locations max_flows max_values],
      }

      private def fuzz_source_from(obj : Hash(String, JSON::Any), spec : JSON::Any) : Fuzz::PayloadSource
        # One source per set: the chain below takes the first key it knows, so a set naming two
        # dropped the second without a word.
        named = PAYLOAD_SOURCE_KEYS.select { |k| obj.has_key?(k) }
        raise FuzzArgError.new("payload set #{spec} names #{named.join(" and ")} — one source per set; add another set for the second") if named.size > 1
        named.first?.try { |k| refuse_unknown_keys(obj, [k] + PAYLOAD_SOURCE_OPTIONS.fetch(k, [] of String), "#{k} payload set") }
        if list = obj["list"]?.try(&.as_a?)
          # `x.as_s? || x.to_s` coerced a nested array/object too, and `JSON::Any#to_s`
          # renders those in CRYSTAL syntax (`{"a" => 1}`) — so a mistyped entry became a
          # payload nobody wrote and every request built from it was wasted. Scalars still
          # coerce (`list: [1,2]` means "1","2"); a container is refused by name.
          Fuzz::InlineList.new(list.map { |x| str_entry(x, "list") })
        elsif b64 = obj["list_base64"]?.try(&.as_a?)
          # The byte-exact payload list. `list` entries are JSON strings put on the wire as
          # their UTF-8 encoding, so `é` went out as 2 bytes and a byte-level set (0x00-0xFF,
          # overlong/invalid UTF-8, a raw binary blob) could not be expressed at all — the
          # only escape hatch was a `wordlist` FILE on the server's disk. Crystal Strings are
          # byte buffers, so the decoded octets survive the whole render path unchanged.
          Fuzz::InlineList.new(b64.map { |x| fuzz_payload_bytes(x) })
        elsif wl = obj["wordlist"]?.try(&.as_s?)
          wordlist_stream_refusal(wl).try { |why| raise FuzzArgError.new(why) }
          Fuzz::WordlistFile.new(wl)
        elsif preset = obj["preset"]?.try(&.as_s?)
          # A built-in preset set (see Fuzz::Presets), optionally merged with a user file
          # on the server's disk ("file": built-in first, de-duped). Reject a typo up front
          # with the list, rather than let it surface as an empty run.
          raise FuzzArgError.new("unknown preset #{preset.inspect} (available: #{Fuzz::Presets.names.join(", ")})") unless Fuzz::Presets.exists?(preset)
          file = demanded_jstr(obj, "file", "payload set").try(&.presence)
          file.try { |f| wordlist_stream_refusal(f.strip) }.try { |why| raise FuzzArgError.new(why) }
          Fuzz::PresetSource.new(preset, file)
        elsif desc = obj["payload_from"]?
          # Values the project already captured (#1352): `"payload_from":"host:api.example
          # param-names"`, with `include_sensitive` / `locations` / `max_flows` / `max_values` beside
          # it. Built with no project attached — `Fuzz::Plan.build` reads it, so the caps, the
          # sensitive-value policy and the request budget are the same as on every other surface.
          text = desc.as_s? || raise FuzzArgError.new("'payload_from' must be a string: \"<QL> <projection>\" (projection one of #{PayloadFrom::Projection.labels.join(", ")})")
          Fuzz::ProjectSource.new(payload_spec_arg(text, "payload_from").apply(payload_policy_arg(obj)))
        elsif nums = obj["numbers"]?
          fuzz_numbers(nums)
        elsif n = fuzz_null_count(obj)
          Fuzz::NullPayloads.new(n.clamp(0_i64, FUZZ_MAX_REQUESTS).to_i) # clamp before .to_i so a huge count can't OverflowError past the clean-error handler
        elsif br = obj["brute"]?
          fuzz_brute(br)
        else
          raise FuzzArgError.new("unknown payload set #{spec} (use #{PAYLOAD_SOURCE_KEYS.join("/")})")
        end
      end

      # `{"null": N}`'s N — an integer or a string of one — or nil when the set is not a null set.
      private def fuzz_null_count(obj : Hash(String, JSON::Any)) : Int64?
        nul = obj["null"]? || return nil
        nul.as_i64? || nul.as_s?.try(&.to_i64?)
      end

      # One base64 payload → its exact octets. Invalid base64 is a hard error, not a skip: a
      # caller using this set asked for specific bytes, and fuzzing with different ones is
      # worse than not fuzzing at all.
      private def fuzz_payload_bytes(x : JSON::Any) : String
        s = x.as_s? || raise FuzzArgError.new("each 'list_base64' entry must be a base64 string")
        begin
          String.new(Base64.decode(s))
        rescue
          raise FuzzArgError.new("invalid base64 in 'list_base64': #{x}")
        end
      end

      # An integer from a JSON scalar inside a payload-set object (`{"numbers":{…}}`,
      # `{"brute":{…}}`), or nil when the key is ABSENT.
      #
      # It reads the same three encodings `Tools#int` does — including an INTEGRAL FLOAT, which
      # it used to reject: `as_i64?` answers nil for `2.0`, so `{"numbers":{"from":1,"to":100,
      # "step":2.0}}` fell through to the `|| 1_i64` default and swept 100 candidates instead
      # of 50, and `{"brute":{"min":1,"max":3.0}}` collapsed to `max = 1` and tested length 1
      # alone — both with `isError:false`. The string spellings of the same mistakes
      # (`"1-100:two"`, `"ab:1-3.0"`) have always refused loudly, so this was the silent
      # default one nesting level below the top-level arguments.
      #
      # `name` is what makes a present-but-unreadable value a REFUSAL rather than a default,
      # which is the whole contract `optional_int_arg` states for the arguments above.
      private def fuzz_int(v : JSON::Any?, name : String? = nil) : Int64?
        return nil unless v
        return nil if v.raw.nil?
        if i = v.as_i64?
          return i
        end
        if f = v.as_f?
          if f.finite? && f == f.trunc && f < Int64::MAX.to_f64 && f >= Int64::MIN.to_f64
            return f.to_i64
          end
        elsif (s = v.as_s?) && (i = s.to_i64?)
          return i
        end
        raise FuzzArgError.new("invalid #{name} #{v.to_json} (expected an integer)") if name
        nil
      end

      # Clamp a brute-force length so an absurd value can't OverflowError past the
      # clean-error handler (the run is still capped by FUZZ_MAX_REQUESTS regardless).
      #
      # The ceiling is `Fuzz::BruteForce::MAX_LEN` — see there; the CLI refuses past it.
      BRUTE_MAX_LEN = Fuzz::BruteForce::MAX_LEN

      private def clamp_brute_len(n : Int64) : Int32
        n.clamp(0_i64, BRUTE_MAX_LEN.to_i64).to_i
      end

      # numbers set: the compact "FROM-TO[:STEP]" string OR a structured object
      # {"from":N,"to":N,"step":N}. Agents emit structured JSON more reliably than
      # partitioned strings, so both are accepted (#4).
      private def fuzz_numbers(v : JSON::Any) : Fuzz::NumberRange
        if obj = v.as_h?
          refuse_unknown_keys(obj, {"from", "to", "step"}, "numbers")
          from = fuzz_int(obj["from"]?, "numbers 'from'")
          to = fuzz_int(obj["to"]?, "numbers 'to'")
          raise FuzzArgError.new(%(numbers object needs integer 'from' and 'to', e.g. {"from":1,"to":100,"step":2})) unless from && to
          return Fuzz::NumberRange.new(from, to, fuzz_int(obj["step"]?, "numbers 'step'") || 1_i64)
        end
        s = v.as_s? || raise FuzzArgError.new(%('numbers' must be a string 'FROM-TO[:STEP]' or an object {from,to,step}))
        # `.scrub`: `s` is a JSON string argument, and the `match` below is a PCRE2 call that
        # raises `ArgumentError` on a non-UTF-8 subject — which escaped as an INTERNAL error
        # instead of the FuzzArgError ("invalid numbers ...") this method reports for every
        # other unusable spelling. Lossless for any spec that could actually parse.
        s = s.scrub
        range_part, _, step_part = s.partition(':')
        if md = range_part.match(/^(-?\d+)-(-?\d+)$/)
          from = md[1].to_i64?
          to = md[2].to_i64?
        else
          from = nil
          to = nil
        end
        raise FuzzArgError.new("invalid numbers '#{s}' (use FROM-TO[:STEP])") unless from && to
        step = step_part.empty? ? 1_i64 : (step_part.to_i64? || raise FuzzArgError.new("invalid numbers step '#{step_part}'"))
        Fuzz::NumberRange.new(from, to, step)
      end

      # brute set: the compact "CHARSET:MIN-MAX" string OR a structured object
      # {"charset":"abc","min":1,"max":3} (max defaults to min).
      private def fuzz_brute(v : JSON::Any) : Fuzz::BruteForce
        if obj = v.as_h?
          refuse_unknown_keys(obj, {"charset", "min", "max"}, "brute")
          charset = obj["charset"]?.try(&.as_s?)
          raise FuzzArgError.new(%(brute object needs a non-empty 'charset', e.g. {"charset":"abc","min":1,"max":3})) if charset.nil? || charset.empty?
          min = fuzz_int(obj["min"]?, "brute 'min'")
          raise FuzzArgError.new("brute object needs an integer 'min'") unless min
          max = fuzz_int(obj["max"]?, "brute 'max'") || min
          return Fuzz::BruteForce.new(charset, clamp_brute_len(min), clamp_brute_len(max))
        end
        s = v.as_s? || raise FuzzArgError.new(%('brute' must be a string 'CHARSET:MIN-MAX' or an object {charset,min,max}))
        charset, _, lens = s.rpartition(':')
        raise FuzzArgError.new("invalid brute '#{s}' (use CHARSET:MIN-MAX)") if charset.empty? || lens.empty?
        min_s, _, max_s = lens.partition('-')
        min = min_s.to_i64?
        max = max_s.empty? ? min : max_s.to_i64?
        raise FuzzArgError.new("invalid brute lengths '#{lens}'") unless min && max
        # Same clamp as the object form: the string form is the shape an agent reaches for
        # first ("a:1-100000000"), and it used to go into BruteForce raw.
        Fuzz::BruteForce.new(charset, clamp_brute_len(min), clamp_brute_len(max))
      end

      private def fuzz_matcher(h) : Fuzz::Matcher
        # keep_bodies drives whether each Result retains its rendered request +
        # response bytes — needed only when record_history asks us to persist them.
        m = Fuzz::Matcher.new(keep_bodies: fuzz_record_policy(h))
        if c = fuzz_conditions(h["match"]?, "match")
          m.match_status = c[:status]
          # `status` is 200 for every gRPC response; `grpc` is the dimension that can separate
          # a granted call from a denied one. Numeric spec (7, >0, 1-16) — see Matcher.
          m.match_grpc = c[:grpc]
          m.match_size = c[:size]
          m.match_words = c[:words]
          m.match_lines = c[:lines]
          # Round-trip time in MILLISECONDS. The one dimension a time-based blind injection
          # moves — status, size, words and body are identical whether the sleep fired or not
          # — and until this was wired an agent had no way to name it. See Fuzz::Matcher.
          m.match_time = c[:time]
          # A case-insensitive substring of the response HEAD. `regex` only ever sees the
          # BODY, so until this was wired an agent had no way to name `Set-Cookie`,
          # `X-Powered-By: PHP` or the `Location:` an open-redirect probe produces — the one
          # place a target that answers 200 to everything actually differs.
          m.match_header = c[:header]
          m.match_regex = fuzz_regex(c[:regex], "match")
        end
        if c = fuzz_conditions(h["filter"]?, "filter")
          m.filter_status = c[:status]
          m.filter_grpc = c[:grpc]
          m.filter_size = c[:size]
          m.filter_words = c[:words]
          m.filter_lines = c[:lines]
          m.filter_time = c[:time]
          m.filter_header = c[:header]
          m.filter_regex = fuzz_regex(c[:regex], "filter")
        end
        extractors = fuzz_extractors_arg(h)
        raise FuzzArgError.new(extractors) if extractors.is_a?(String)
        m.extractors = extractors
        m
      end

      # `extract` (the old single regex, extractor 0) plus `extractors` (#1592), through the
      # parser `gori run fuzz` and the TUI share.
      private def fuzz_extractors_arg(h) : Array(Fuzz::Extractor) | String
        Fuzz::Extractor.parse(str_list(h, "extractors"), str(h, "extract"))
      rescue ex : Gori::Error
        ex.message || "invalid extractors"
      end

      # The `stop_on` object (issue #1240): `{after_matches, match:{…}, filter:{…}}`. `match` and
      # `filter` reuse the EXACT `fuzz_conditions` shape the run's own matcher parses, so a stop
      # regex/status/time means here what it means there. Returns the match count for the config
      # and a SEPARATE condition matcher for `Matcher#stop_condition` — the run stops on either.
      #
      # `stop_on` present but empty (no count, no condition) is refused: an agent that passed the
      # key meant a stop, and a silent no-op is the "knob that did nothing" this codebase closes.
      private def fuzz_stop_on(h) : {Int32?, Fuzz::Matcher?}
        obj = json_object_arg(h["stop_on"]?, "stop_on", " {after_matches, match, filter}") || return {nil, nil}
        refuse_unknown_keys(obj, STOP_ON_KEYS, "stop_on")
        after = fuzz_after_matches(obj)
        cond = fuzz_stop_condition(obj["match"]?, obj["filter"]?)
        if after.nil? && cond.nil?
          raise FuzzArgError.new("'stop_on' names no condition — pass after_matches:N, a match:{…}, or a filter:{…}")
        end
        {after, cond}
      end

      # `after_matches` <= 0 is refused like the CLI's `--stop-after-matches` (not clamped to 1,
      # which silently turned "never" into "first hit").
      private def fuzz_after_matches(obj : Hash(String, JSON::Any)) : Int32?
        n = fuzz_int(obj["after_matches"]?, "stop_on.after_matches")
        return nil unless n
        raise FuzzArgError.new("invalid stop_on.after_matches #{n} (expected a positive integer)") if n <= 0
        n.clamp(1_i64, Int32::MAX.to_i64).to_i
      end

      # A matcher built from a `stop_on` `match`/`filter` pair, or nil when neither is given.
      # It never decodes: `Matcher#build` runs it through `decide` on the body it
      # already decoded for the run's own verdict.
      private def fuzz_stop_condition(match_raw : JSON::Any?, filter_raw : JSON::Any?) : Fuzz::Matcher?
        m = Fuzz::Matcher.new
        any = false
        if c = fuzz_conditions(match_raw, "stop_on.match")
          m.match_status = c[:status]
          m.match_grpc = c[:grpc]
          m.match_size = c[:size]
          m.match_words = c[:words]
          m.match_lines = c[:lines]
          m.match_time = c[:time]
          m.match_header = c[:header]
          m.match_regex = fuzz_regex(c[:regex], "stop_on.match")
          any = true
        end
        if c = fuzz_conditions(filter_raw, "stop_on.filter")
          m.filter_status = c[:status]
          m.filter_grpc = c[:grpc]
          m.filter_size = c[:size]
          m.filter_words = c[:words]
          m.filter_lines = c[:lines]
          m.filter_time = c[:time]
          m.filter_header = c[:header]
          m.filter_regex = fuzz_regex(c[:regex], "stop_on.filter")
          any = true
        end
        any ? m : nil
      end

      # `keep` (issue #1240): which rows a `save_results` archive stores. Refused by NAME on a
      # typo rather than degraded to a default — the contract every enum argument here holds.
      private def fuzz_keep(h) : Fuzz::Keep
        raw = str(h, "keep")
        return Fuzz::Keep::All if raw.nil? || raw.strip.empty?
        Fuzz::Keep.parse?(raw) || raise FuzzArgError.new("invalid 'keep' #{raw.inspect} (all | interesting)")
      end

      private alias FuzzConds = NamedTuple(status: String?, grpc: String?, size: String?, words: String?, lines: String?, time: String?, header: String?, regex: String?)

      STOP_ON_KEYS   = {"after_matches", "match", "filter"}
      CONDITION_KEYS = {"status", "grpc", "size", "words", "lines", "time", "header", "regex"}

      # An object argument's key that nothing reads, refused by name: the run would otherwise go
      # ahead without what it asked for.
      private def refuse_unknown_keys(obj : Hash(String, JSON::Any), known, which : String) : Nil
        bad = obj.keys.find { |k| !known.includes?(k) } || return
        raise FuzzArgError.new("unknown #{which} key #{bad.inspect} (expected #{known.join(", ")})")
      end

      # An unknown key used to be dropped silently — and under `stop_on` the condition still
      # counted as present, so `{"match":{"body":…}}` stopped the run on its first response.
      # A stop condition must also constrain something: an empty object or a blank value
      # compiles to "unconstrained", which is the same first-response stop.
      private def validate_condition_keys(obj : Hash(String, JSON::Any), which : String) : Nil
        refuse_unknown_keys(obj, CONDITION_KEYS, which)
        return unless which.starts_with?("stop_on.")
        raise FuzzArgError.new("'#{which}' names no condition") if obj.empty?
        obj.each do |k, v|
          raise FuzzArgError.new("#{which} '#{k}' cannot be empty") if v.raw.nil? || v.as_s?.try(&.blank?)
        end
      end

      private def fuzz_conditions(raw : JSON::Any?, which : String) : FuzzConds?
        obj = json_object_arg(raw, which) || return nil
        validate_condition_keys(obj, which)
        {status: jstr(obj, "status"), grpc: jstr(obj, "grpc"), size: jstr(obj, "size"),
         words: jstr(obj, "words"), lines: jstr(obj, "lines"),
         # Milliseconds, the unit `timeout_ms` on this same tool already uses.
         time: jstr(obj, "time"),
         # `jstr`, not `demanded_jstr`: `header` is a plain substring, so the same scalar
         # leniency `status: 500` gets is right here too (`header: 200` reads as "200").
         header: jstr(obj, "header"),
         regex: demanded_jstr(obj, "regex", which)}
      end

      # A matcher/filter condition as text. `status: 500` means "500" — that leniency is the
      # point of the `to_s` — but a CONTAINER used to stringify too, and `JSON::Any#to_s`
      # renders one in Crystal syntax (`{"a" => 1}`), which then failed the condition grammar
      # under a message naming a value the caller never wrote. `str_entry` is the one rule.
      private def jstr(obj : Hash(String, JSON::Any), key : String) : String?
        obj[key]?.try { |v| v.raw.nil? ? nil : str_entry(v, key) }
      end

      # `strict_jstr`, except that a PRESENT non-string raises instead of reading as absent —
      # `Tools#str`'s rule, for the three fuzz arguments that were still falling back
      # silently. Each one quietly changed the sweep the caller then read as complete: a
      # non-string `replacement` became `""` (so the processor DELETED every match instead of
      # replacing it), a non-string `file` dropped the user's merged wordlist from the run, and
      # a non-string `regex` dropped a whole MATCHER while the results were reported as
      # filtered.
      private def demanded_jstr(obj : Hash(String, JSON::Any), key : String, which : String) : String?
        v = obj[key]?
        return nil if v.nil? || v.raw.nil?
        v.as_s? || raise FuzzArgError.new("#{which} '#{key}' must be a string")
      end

      private def fuzz_regex(s : String?, which : String) : Regex?
        return nil if s.nil? || s.empty?
        Regex.new(s)
      rescue ex
        raise FuzzArgError.new("invalid #{which} regex '#{s}': #{ex.message}")
      end

      # `seed_tls_preset` is the fingerprint the SEEDING repeater session carries, if any —
      # threaded in rather than re-read here, because only `fuzz_template_source` knows which
      # of the three seed shapes was used.
      private def fuzz_config(h, mode : Fuzz::Mode, seed_tls_preset : String? = nil) : Fuzz::Config
        rate = optional_float_arg(h, "rate")
        # Ignore a non-positive caller cap (it would otherwise become a negative cap
        # that halts the dispatcher at request 0); fall back to the hard ceiling.
        caller_cap = optional_int_arg(h, "max_requests").try { |m| m > 0 ? m : nil }
        cap = [caller_cap, FUZZ_MAX_REQUESTS].compact.min
        cfg = Fuzz::Config.new(mode: mode,
          concurrency: clamp(optional_int_arg(h, "concurrency"), 20, FUZZ_MAX_CONCURRENCY),
          rps: (rate && rate > 0 ? rate : nil),
          retries: (optional_int_arg(h, "retries") || 0_i64).clamp(0_i64, 1000_i64).to_i,
          timeout: fuzz_timeout(h), sse: sse_bound(h, Repeater::StreamBound::SWEEP),
          keep_bodies: fuzz_record_policy(h),
          max_requests: cap,
          # Absent ⇒ the Config default (on); only an explicit `false` opts out.
          keep_alive: bool_arg(h, "keep_alive", true))
        cfg.limit_backoff = bool_arg(h, "backoff", true)
        # Knobs the Config and the CLI have both always had, and MCP could not reach. Set
        # after construction rather than added to the already-nine-argument ctor.
        #
        # `follow_redirects` is the one that changes RESULTS, not just cost: against an
        # endpoint that 302s, every status/size/words/lines/regex match runs against the
        # redirect stub, so an agent-driven run reported uniform "no differences" on exactly
        # the sweeps the CLI found hits in.
        cfg.follow_redirects = bool_arg(h, "follow_redirects", cfg.follow_redirects?)
        optional_int_arg(h, "max_redirects").try { |v| cfg.max_redirects = v.clamp(0_i64, 50_i64).to_i }
        cfg.auto_calibrate = bool_arg(h, "auto_calibrate", cfg.auto_calibrate?)
        # WebSocket pacing. Clamped to the same 100-60000 window `gori run fuzz --idle-ms` and
        # `gori run repeater send --idle-ms` use, so a session paces identically whichever
        # surface drives it. `timeout` is NOT its synonym — `WsEngine` takes no per-operation
        # bound — which is why a WS run reports `timeout` as ignored rather than folding it here.
        optional_int_arg(h, "idle_ms").try { |v| cfg.ws_idle = v.clamp(100_i64, 60_000_i64).milliseconds }
        cfg.ws_keep_key = bool_arg(h, "keep_sec_websocket_key", cfg.ws_keep_key?)
        cfg.ws_deflate = bool_arg(h, "ws_deflate", false)
        optional_int_arg(h, "throttle_ms").try { |v| cfg.throttle_ms = v.clamp(0_i64, 600_000_i64).to_i }
        # `gori run fuzz --verbatim` and `intercept_forward_edit{update_content_length:false}`
        # both reach this knob; fuzz_start could not, so the whole CL-desync probe class (a
        # Content-Length shorter or longer than the substituted body, or CL alongside
        # Transfer-Encoding) was unreachable for an agent — every payload was re-framed to fit
        # before it went out, which is precisely the observation such a sweep is looking for.
        cfg.update_content_length = bool_arg(h, "update_content_length", cfg.update_content_length?)
        # The same knob for the OTHER length declaration a gRPC request carries. Default
        # false, i.e. the P7 behaviour the `grpc_stale_prefix` field reports — see
        # `Fuzz::Config#reframe_grpc?`.
        cfg.reframe_grpc = bool_arg(h, "reframe_grpc", cfg.reframe_grpc?)
        # The run's TLS fingerprint override (#844). An explicit argument wins; otherwise the
        # SEEDING SESSION's, so `fuzz_start{repeater_id}` sweeps the handshake that tab sends.
        # `present?` rather than `.presence ||`, so an explicit `""` really is "no override for
        # this run" and can take the baseline half of an A/B against a tab that carries one.
        # An unknown NAME is not folded away — `Fuzz::Plan.build` refuses it, so the agent is
        # told rather than left with a sweep that silently used gori's bare hello.
        cfg.tls_preset = present?(h, "tls_preset") ? str(h, "tls_preset").try(&.strip.presence) : seed_tls_preset
        # The request-time macro (#1350): parsed here, wired by `Plan.build` like every other
        # config knob, so the same spec means the same run on all three surfaces.
        cfg.request_macro = request_macro_spec(h)
        # Race condition (last-byte-sync): bypasses `mode`/`payloads` entirely — see
        # `Fuzz::Config#race_count`. Clamped at the same deepest point the CLI and the engine
        # itself both clamp at (`Fuzz::Engine::MAX_RACE_SIZE`).
        optional_int_arg(h, "race_count").try { |v| cfg.race_count = v.clamp(1_i64, Fuzz::Engine::MAX_RACE_SIZE.to_i64).to_i }
        cfg.race_warmup = fuzz_race_warmup(h)
        # Read by `Engine#run_race` and by nothing else: without `race_count` the bytes were
        # accepted, echoed nowhere and never sent. Refused, as `gori run fuzz` refuses the
        # same pair, rather than left as a knob that silently did nothing.
        if cfg.race_warmup && cfg.race_count.nil?
          raise FuzzArgError.new("'race_warmup' applies to a race_count run — pass race_count, or drop the warm-up")
        end
        cfg
      end

      # Exact raw wire bytes, sent-then-fully-read on each race connection before it holds the
      # race request — the same "no template processing, no Env expansion" contract
      # `--race-warmup=FILE` has on the CLI (`read_input_file` is a bare `File.read`). nil when
      # absent, matching `Config#race_warmup`'s "no warm-up" default.
      #
      # `strict_str`, not `str`: these bytes go on the wire untouched, so the scalar coercion
      # `str` applies would put `"12345678"` on every race connection for a caller that sent a
      # number — the same "bytes the caller never named" failure closed for `send_request`'s
      # `body`/`body_base64` and `intercept_forward_edit`'s `raw`/`raw_base64`.
      private def fuzz_race_warmup(h) : Bytes?
        s = strict_str(h, "race_warmup", expected: "a JSON string of the exact warm-up bytes")
        return nil if s.nil? || s.empty?
        s.to_slice
      end

      # The tools/list schemas for the Fuzzer tools, kept beside the handlers that
      # implement them. `Tools#list` composes every one of these; the action gate is applied
      # here rather than around one long block, so a new write tool cannot be added on the
      # wrong side of it by landing in the wrong place in a 1,300-line method.
      private def fuzzer_create_props(s, name : Bool = true) : Nil
        s.field "template", strprop("raw HTTP request with §…§ positions; §value¦chain§ runs a Decoder chain per payload. An exec: step RUNS A LOCAL COMMAND, refused when the operator switched off \"Run local commands\"")
        s.field "flow_id", intprop("seed the template from a captured flow id")
        s.field "repeater_id", intprop("seed the template from a saved repeater id. A WebSocket session seeds its handshake AND outbound frames (see messages)")
        s.field "url", strprop("absolute URL (scheme+host) setting the origin only; does NOT define the request (unlike send_request)")
        s.requires_one_of "template", "flow_id", "repeater_id"
        s.field "auto", boolprop("auto-mark every query/cookie/body param when the template has no §…§")
        s.field "params", strarrprop("parameter names whose query/cookie/body value to mark (auto narrowed to them)")
        s.field "marks", strarrprop("literal tokens to mark as positions, every occurrence (one touching an existing position is skipped; a token that adds none, or sweeps several spots, is named in `marks_warning`)")
        s.field "fields", strarrprop("gRPC unary fields to sweep: name, path ('profile.age') or number, [i] for one repeated occurrence; append ¦chain for a Decoder chain run BEFORE encoding. Payloads are encoded by the DECLARED type, length prefix recomputed. Needs a descriptor set (grpc_schema / grpc_reflect). The field must be PRESENT in the capture (replaced, never added); an undeclared field, type mismatch or unholdable payload is refused up front. `bytes` payloads are HEX")
        s.field "mode", enumprop("how payload sets combine across marks (default sniper)", FUZZ_MODES)
        s.field "payloads", arrprop(%(payload sets, a JSON array (NOT a string): {"list":["a","b"]}, {"list_base64":["gA=="]} (byte-exact), {"wordlist":"/p.txt"} (path or saved name, see list_wordlists), {"preset":"sqli"} (#{Fuzz::Presets.names.join(", ")}; "file":"/x.txt" merges a file), {"numbers":"1-100"} (or {from,to,step}), {"brute":"abc:1-3"} (or {charset,min,max}; length max #{BRUTE_MAX_LEN}), {"null":5}. {"payload_from":"host:api.example param-names"} reads values the PROJECT captured (sends nothing): QL query + projection (param-names, response-names, param-values, path-segments, js-endpoints, extracted); options include_sensitive (default false; `extracted` needs it), locations, max_flows, max_values. payload_sources in the reply says what each read.))
        s.field "match", jsonprop(%(keep only responses matching, e.g. {"status":"200,500-599","size":">1000","regex":"err"}. "regex" sees only the BODY; "header" is a substring of the response HEAD; "time" is ms (">=5000"; a TIMED-OUT send matches only "time"). "grpc" matches grpc-status ("7", ">0"); "status" cannot tell gRPC grant from denial.))
        s.field "filter", jsonprop(%(drop responses matching; same shape as match))
        s.field "extract", strprop("regex; capture group 1 from each response, as `extracted`")
        s.field "extractors", strarrprop(%(named response values, at most #{Gori::DisplayColumns::MAX_COLUMNS}: [LABEL=]kind:selector, kind cookie|header|regex|position|jsonpath, e.g. "RID=header:x-request-id", "jsonpath:data.id". Rows gain extracts {label: value}; "" is a miss))
        s.field "concurrency", intprop("parallel requests (default 20, max #{FUZZ_MAX_CONCURRENCY})")
        s.field "rate", numprop("requests/sec cap, fractional ok (0 = unlimited)")
        s.field "timeout_ms", intprop("per-request connect + idle timeout, ms")
        s.field "retries", intprop("retries per request on a network error")
        s.field "follow_redirects", boolprop("follow 3xx (default false); without it, matchers read the redirect stub of an endpoint that always 302s")
        s.field "auto_calibrate", boolprop("drop responses identical to the baseline, so only what a payload CHANGED is reported (a payload's < or \" echoed unescaped in markup stays)")
        s.field "throttle_ms", intprop("fixed delay between requests, ms (for gap-based rate limits)")
        s.field "sni", strprop("TLS SNI override, independent of Host (vhost confusion / domain fronting)")
        s.field "tls_preset", strprop("ClientHello fingerprint for the run: #{Settings::TLS_PRESET_NAMES.join(" | ")}. Approximate, NOT byte-exact JA3; https only")
        s.field "keep_alive", boolprop("reuse connections (default true). false dials per request (connection-scoped rate limits, LB pinning)")
        s.field "backoff", boolprop("wait out a 429 (or a 503 with Retry-After) and re-send it while the origin still lets some requests through (default true). false keeps the rate-limited answer as the row, for a run that tests the limiter")
        s.field "http2", boolprop("use real HTTP/2 (default false; a run seeded from an h2 flow selects it)")
        s.field "http3", boolprop("use HTTP/3 (https only; an h3 seed selects it)")
        s.field "max_requests", intprop("caller cap on total requests")
        s.field "update_content_length", boolprop("recompute Content-Length after each splice, adding one if absent (default true). FALSE sends the template's framing verbatim (smuggling tests); a body with neither CL nor chunked then goes out UNFRAMED (read as empty)")
        s.field "reframe_grpc", boolprop("recompute the gRPC length prefix after each splice (default FALSE: a stale prefix is kept, counted as grpc_stale_prefix). TRUE for an ordinary unary sweep")
        s.field "processors", arrprop(%(ordered steps for EVERY payload, each {"type":T,...}: prefix/suffix {text}, encode {kind:url|urlall|base64|hex}, case {kind:upper|lower}, hash {algo:md5|sha1|sha256}, regex_replace {pattern,replacement}. Query/form positions are ALREADY percent-encoded (see no_encode), other positions raw; an encode step REPLACES that default.))
        s.field "no_encode", boolprop("send query/form payloads RAW, without default percent-encoding: for a raw byte (bare &, CRLF) or a ready escape (%00 would go out as %2500)")
        s.field "include_sensitive", boolprop("unmask cookie/credential-header extractor values (default false: [REDACTED])")
        sse_props(s, Repeater::StreamBound::SWEEP)
        s.field "max_redirects", intprop("hop limit with follow_redirects")
        s.field "insecure", boolprop("skip upstream TLS verification (default false)")
        s.field "stop_on", jsonprop(%(end early: {after_matches:N} stops after N hits; {match|filter} is a SEPARATE condition shaped like the top-level ones (filter stops once a response escapes it). Ends with status "condition_met", NOT "done". Ends a grouped race after the group that met it; refused for a race without payloads.))
        s.field "keep", enumprop("rows a save_results archive stores (default all). interesting: matched plus faulted rows (error, re-send, truncation, stop row); counts stay whole-run. fuzz_start requires save_results; create_fuzzer stores this policy for the operator's run", %w[all interesting])
        s.field "verbatim", boolprop("send the template exactly as written: no $VAR/$GEN/binding expansion, no CRLF promotion of a bare-LF head, no client hints, no HTTP/2 or HTTP/3 field-name lowercasing; implies update_content_length:false. Only the §…§ splice changes it")
        request_macro_props(s, "candidate", race: true)
        s.field "race_count", intprop("race (TOCTOU) mode: release this many requests together (h1 last-byte sync, h2/h3 single packet). With positions and payloads, the sweep goes out in groups of this size, one group after another (each row carries `group`); otherwise one group of identical copies. Set match:{status:...} so `matched` marks success. Max #{Fuzz::Engine::MAX_RACE_SIZE}")
        s.field "race_warmup", strprop("race_count over HTTP/1.1 only: a raw request sent EXACTLY as given on each connection first, to even out latency. Use a harmless GET, never the race request (its side effect would run per connection)")
        s.field "messages", ws_out_messages_prop("WebSocket only: the outbound frames with §…§ positions, REPLACING a seed's frames. Each variation is a full session, so concurrency N means N sockets. A WebSocket seed with no frames and no messages is swept as plain HTTP")
        s.field "idle_ms", intprop("WebSocket only: per-session server-silence timeout, ms, after the first inbound frame (100-60000, default 3000; replaces timeout_ms)")
        s.field "keep_sec_websocket_key", boolprop("WebSocket only: send the template's own Sec-WebSocket-Key on every session, not a fresh one (default false)")
        s.field "ws_deflate", boolprop("offer permessage-deflate without context takeover for WebSocket scripts; match inflated replies; explicit frame shapes stay verbatim")
        s.field "ws_http_only", boolprop("sweep a WebSocket template as plain HTTP (the handshake is the request, its 101/2xx the response). Needed for race_count / record_history on a WebSocket seed, and http2 on an `Upgrade:` one")
        s.field "name", strprop("optional Fuzzer sub-tab name") if name
      end

      private def list_fuzz_tools(j : JSON::Builder) : Nil
        return unless @allow_actions

        tool j, "create_fuzzer",
          "Prepare a Fuzzer tab for the operator; sends nothing. Editing project data permission, " \
          "usable with Send traffic off. Stores authored request bytes; the operator reviews and runs " \
          "the tab. All fuzz_start inputs except save_results, record_history and allow_unscoped." do |s|
          fuzzer_create_props(s)
        end

        tool j, "fuzz_start",
          "Start a fuzz run; returns a job_id at once (poll fuzz_status / fuzz_results; end with " \
          "fuzz_stop). ACTIVE: many real outbound requests. Positions: §…§ in `template`, " \
          "`marks`, or auto:true; payload sets in `payloads`. `race_count` sends in groups released together. Capped at " \
          "#{FUZZ_MAX_REQUESTS} requests / #{FUZZ_MAX_CONCURRENCY} concurrency." do |s|
          fuzzer_create_props(s, name: false)
          s.field "allow_unscoped", boolprop("REQUIRED to run against a target outside the project's scope, or when no scope is configured (refused by default)")
          s.field "record_history", enumprop("record requests+responses as History flows (default none; all is capped at #{FUZZ_HISTORY_MAX}); fuzz_results rows then carry flow_id (get_flow). true = all, false = none", RECORD_HISTORY_MODES)
          s.field "save_results", boolprop("persist EVERY result (request, wire, response) in the project. Replies carry run_id + save_status; read with get_fuzz_run")
        end

        tool j, "fuzz_status", "Counts + state of a fuzz job (running|done|budget_exhausted|condition_met|stopped|error). " \
                               "incomplete_reason all_failed: every send failed (see first_error_class). " \
                               "budget_exhausted (max_requests hit) and condition_met (stop_on fired; stop_reason, " \
                               "stop_index) are partial, NOT exhaustive: see incomplete_reason, candidates_remaining. The stop_index row is in " \
                               "fuzz_results unless results_truncated." do |s|
          s.field "job_id", strprop("id from fuzz_start"), required: true
          s.field "wait_ms", job_wait_prop
        end

        tool j, "fuzz_results",
          "Paged results of a fuzz job (metrics, extracted, flow_id if recorded). No bodies: " \
          "fetch a hit with get_flow(flow_id) or re-send with send_request. On a large run use " \
          "clusters:true first, then cluster:<id>." do |s|
          s.field "job_id", strprop("id from fuzz_start"), required: true
          s.field "wait_ms", job_wait_prop
          s.field "offset", intprop("start row (default 0)")
          # Prose, not `limitprop`: the numbers depend on the mode, and one `default`/`maximum`
          # pair would be wrong for the cluster listing (Copilot on #1398).
          s.field "limit", intprop("max rows (default #{FUZZ_RESULTS_LIMIT.default}, max #{FUZZ_RESULTS_LIMIT.max}; " \
                                   "a cluster listing: default #{FUZZ_CLUSTER_LIMIT.default}, max #{FUZZ_CLUSTER_LIMIT.max})")
          s.field "clusters", boolprop("one entry per RESPONSE SHAPE instead of rows (default false), over EVERY result: id, counts, status or error_class, metric ranges, sample_indices, a representative row. Rare clusters are usually the interesting ones")
          s.field "cluster", strprop("cluster id: its member ROWS + summary. members_retained can be below count; a save_results run pages all via get_fuzz_run{cluster}")
          s.field "cluster_order", enumprop("order of clusters:true (default rare = smallest first; common = largest first; first = by first appearance)", Fuzz::Clusters::Order.names)
          s.field "matched_only", boolprop("only matcher hits (default false; with clusters:true, clusters holding one). Unfiltered pages also hold failed rows (send error, re-send, truncation, `chain_error` = payload sent UNTRANSFORMED or a gRPC field kept its captured value, its text says which); check each row's `matched`")
        end

        tool j, "fuzz_stop", "Stop a running fuzz job (in-flight requests finish)." do |s|
          s.field "job_id", strprop("id from fuzz_start"), required: true
        end
      end
    end
  end
end
