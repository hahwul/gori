require "json"
require "../../store"
require "../serialize"

module Gori
  module MCP
    class Tools
      # Permanent saved-run readers remain available in --read-only mode. Only deletion is an
      # action; live fuzz_start/status/results keep their existing action gate.
      FUZZ_RUNS_LIMIT = PageLimit.new(50, 200)

      @[Tool("list_fuzz_runs", feature: "fuzzer")]
      private def list_fuzz_runs(h) : Result
        pg = page_args(h, FUZZ_RUNS_LIMIT)
        session_id = optional_int_arg(h, "session_id")
        return err("session_id must be positive", "INVALID_ARGUMENT", field: "session_id") if session_id && session_id <= 0

        runs = store.fuzz_runs(session_id, pg.limit, pg.offset)
        counts = store.fuzz_result_counts(runs.map(&.id))
        total = store.fuzz_run_count(session_id)
        parts = fit_rows(runs) { |rj, run, _| Serialize.saved_fuzz_run(rj, run, counts[run.id]? || 0_i64) }
        Result.new(JSON.build do |j|
          j.object do
            j.field("runs") { raw_rows(j, parts) }
            emit_page(j, pg, parts.size, total, "total_available", cut: parts.size < runs.size)
          end
        end)
      end

      # Metrics rows, and the smaller page a row carrying its request/response BLOBs gets.
      FUZZ_RUN_ROWS_LIMIT         = PageLimit.new(100, 1000)
      FUZZ_RUN_CONTENT_ROWS_LIMIT = PageLimit.new(25, 25)

      @[Tool("get_fuzz_run", feature: "fuzzer")]
      private def get_fuzz_run(h) : Result
        run_id = optional_int_arg(h, "run_id")
        return err("missing required 'run_id'", "INVALID_ARGUMENT", field: "run_id") unless run_id
        return err("run_id must be positive", "INVALID_ARGUMENT", field: "run_id") if run_id <= 0
        run = store.get_fuzz_run(run_id)
        return not_found("no saved fuzz run #{run_id}") unless run

        include_content = bool_arg(h, "include_content", false)
        include_sensitive = bool_arg(h, "include_sensitive", false)
        body_cap = clamp(optional_int_arg(h, "max_body_bytes"), BODY_PREVIEW_BYTES, Serialize::MAX_TEXT)
        head_cap = clamp(optional_int_arg(h, "max_head_bytes"),
          Serialize::SAVED_HEAD_PREVIEW_BYTES, Serialize::MAX_TEXT)
        message_source_cap = head_cap + Serialize::SAVED_SOURCE_BYTES + 4
        extractors = Fuzz::Extractor.of_run(run.extractors)
        caps = SavedFuzzCaps.new(include_content, include_sensitive, body_cap, head_cap,
          message_source_cap, extractors, Fuzz.group_size(run.mode))
        # `clusters` / `cluster` (#1351): a cluster page, or that cluster's members.
        get_fuzz_run_clusters(run, h, caps).try { |clustered| return clustered }
        if idx = optional_int_arg(h, "result_index")
          return err("result_index must be non-negative", "INVALID_ARGUMENT", field: "result_index") if idx < 0
          if include_content
            preview = store.get_fuzz_result_preview(run_id, idx, message_source_cap,
              head_cap + 1, Serialize::SAVED_SOURCE_BYTES, message_source_cap)
            return not_found("no result #{idx} in saved fuzz run #{run_id}") unless preview
            return saved_fuzz_result_detail(run) { |j| Serialize.saved_fuzz_result(j, preview, include_sensitive, body_cap, head_cap, extractors, caps.group_size) }
          end
          row = store.get_fuzz_result_summary(run_id, idx)
          return not_found("no result #{idx} in saved fuzz run #{run_id}") unless row
          return saved_fuzz_result_detail(run) { |j| Serialize.saved_fuzz_result(j, row, extractors, include_sensitive, caps.group_size) }
        end

        # Content rows retain multiple request/response BLOBs and are deliberately capped at
        # 25 per response. Metrics can page farther, but still use the scalar Store projection.
        pg = page_args(h, include_content ? FUZZ_RUN_CONTENT_ROWS_LIMIT : FUZZ_RUN_ROWS_LIMIT)
        matched_only = bool_arg(h, "matched_only", false)
        below = saved_fuzz_prefix(run)
        total = store.fuzz_result_count(run_id, matched_only, below: below)
        page = saved_fuzz_page(run_id, pg, matched_only, caps, below)
        Result.new(JSON.build do |j|
          j.object do
            j.field("run") { Serialize.saved_fuzz_run(j, run, store.fuzz_result_count(run_id)) }
            j.field("results") { raw_rows(j, page.parts) }
            emit_saved_fuzz_paging(j, run, pg, page.parts.size, total, page.cut?)
            j.field "matched_only", matched_only
          end
        end)
      end

      # Of a run this server is still writing, how far its stored rows are final: a row that lands
      # below one already paged would shift every later offset. Nil for any other run.
      private def saved_fuzz_prefix(run : Store::FuzzRunRecord) : Int64?
        return unless fuzz_run_live?(run)
        @jobs.each_value do |job|
          next unless job.is_a?(FuzzJob) && job.status == :running
          job.persistence.try { |saved| return saved.stored_prefix if saved.run_id == run.id }
        end
        nil
      end

      private def fuzz_run_live?(run : Store::FuzzRunRecord) : Bool
        run.status.in?("running", "saving")
      end

      private def emit_saved_fuzz_paging(j : JSON::Builder, run : Store::FuzzRunRecord, pg : Page,
                                         returned : Int32, total : Int, cut : Bool) : Nil
        live = fuzz_run_live?(run)
        emit_page(j, pg, returned, total, "total_available", cut: cut, live: live)
        return unless live && saved_fuzz_prefix(run).nil?
        j.field "paging_note", "another gori is writing this run (or stopped without ending it), and its rows land " \
                               "out of order: a page read now can repeat or miss rows of the one before"
      end

      # One page of a saved run's rows, streamed from the store and collected under
      # REPLY_ROWS_BUDGET (#1649): once a row does not fit, the rest of the page is read and
      # skipped.
      private def saved_fuzz_page(run_id : Int64, pg : Page, matched_only : Bool, caps : SavedFuzzCaps,
                                  below : Int64?) : RowBudget
        budget = RowBudget.new
        if caps.include_content
          store.each_fuzz_result_preview_page(run_id, pg.limit, pg.offset,
            caps.message_source_cap, caps.head_cap + 1, Serialize::SAVED_SOURCE_BYTES,
            caps.message_source_cap, matched_only, below: below) do |preview|
            next if budget.cut?
            budget.add(JSON.build do |rj|
              Serialize.saved_fuzz_result(rj, preview, caps.include_sensitive, caps.body_cap, caps.head_cap,
                caps.extractors, caps.group_size, payload_cap: Serialize::ROW_PAYLOAD_BYTES)
            end)
          end
        else
          store.each_fuzz_result_summary_page(run_id, pg.limit, pg.offset, matched_only, below: below) do |row|
            next if budget.cut?
            budget.add(JSON.build do |rj|
              Serialize.saved_fuzz_result(rj, row, caps.extractors, caps.include_sensitive, caps.group_size,
                payload_cap: Serialize::ROW_PAYLOAD_BYTES)
            end)
          end
        end
        budget
      end

      # One saved result beside its run; the block writes the result.
      private def saved_fuzz_result_detail(run : Store::FuzzRunRecord, &) : Result
        Result.new(JSON.build do |j|
          j.object do
            j.field("run") { Serialize.saved_fuzz_run(j, run, store.fuzz_result_count(run.id)) }
            j.field("result") { yield j }
          end
        end)
      end

      @[Tool("delete_fuzz_run", gated: true, agent_action: true, permission: "write", open_world: false, feature: "fuzzer")]
      private def delete_fuzz_run(h) : Result
        run_id = optional_int_arg(h, "run_id")
        return err("missing required 'run_id'", "INVALID_ARGUMENT", field: "run_id") unless run_id
        return err("run_id must be positive", "INVALID_ARGUMENT", field: "run_id") if run_id <= 0
        run = store.get_fuzz_run(run_id)
        return not_found("no saved fuzz run #{run_id}") unless run
        force_stale = bool_arg(h, "force_stale", false)
        if @jobs.each_value.any? { |job| job.status == :running && job.persistence.try(&.run_id) == run_id }
          return busy("saved fuzz run #{run_id} is still being written by this server; stop/wait for its job first")
        end
        deleted = store.delete_fuzz_run_result(run_id, allow_active: force_stale)
        case deleted.status
        in Store::FuzzRunDeleteStatus::Deleted
          Result.new({deleted: true, run_id: run_id,
                      deleted_results: deleted.deleted_results}.to_json)
        in Store::FuzzRunDeleteStatus::NotFound
          not_found("no saved fuzz run #{run_id}")
        in Store::FuzzRunDeleteStatus::Active
          busy("saved fuzz run #{run_id} is still #{run.status}; if its writer crashed, retry " \
               "with force_stale:true (never use it while another gori is saving)")
        in Store::FuzzRunDeleteStatus::WriteFailed
          busy("saved fuzz run #{run_id} was not deleted (project busy)")
        end
      end

      private def list_fuzz_run_tools(j : JSON::Builder) : Nil
        tool j, "list_fuzz_runs",
          "List saved fuzz runs, newest first (they outlive jobs and restarts)." do |s|
          s.field "session_id", intprop("optional TUI fuzz-session id filter")
          s.field "offset", intprop("runs to skip (default 0)")
          s.field "limit", limitprop("runs to return", FUZZ_RUNS_LIMIT)
        end

        tool j, "get_fuzz_run",
          "Get one saved fuzz run and page its stored results. run.stop_index is the result stop_on tripped on (fetch with result_index). include_content:true returns at most 25 rows, capped by max_head_bytes / max_body_bytes even with include_sensitive (which returns exact unredacted prefix bytes); stop_index is null when not recorded." do |s|
          s.field "run_id", intprop("permanent run id"), required: true
          s.field "result_index", intprop("optional exact result index (zero-based)")
          s.field "offset", intprop("result rows to skip (default 0)")
          # Prose, not `limitprop`: three modes, three sets of numbers (see fuzz_results).
          s.field "limit", intprop("rows to return (default #{FUZZ_RUN_ROWS_LIMIT.default}, max #{FUZZ_RUN_ROWS_LIMIT.max}; " \
                                   "with include_content: default and max #{FUZZ_RUN_CONTENT_ROWS_LIMIT.max}; " \
                                   "a cluster listing: default #{FUZZ_CLUSTER_LIMIT.default}, max #{FUZZ_CLUSTER_LIMIT.max})")
          s.field "matched_only", boolprop("only matcher hits (default false; with clusters:true, only clusters holding a match)")
          s.field "clusters", boolprop("one entry per RESPONSE SHAPE over stored rows, as fuzz_results{clusters} (default false). Older runs cluster approximately (approximate:true); a keep:interesting run only its kept rows")
          s.field "cluster", strprop("a cluster id from clusters:true: page its member rows (include_content applies)")
          s.field "cluster_order", enumprop("order of clusters:true (default rare = smallest first; common; first)", Fuzz::Clusters::Order.names)
          s.field "include_content", boolprop("include request/wire/response content summaries (default false)")
          s.field "include_sensitive", boolprop("with include_content: unredacted raw base64; also unmasks credential extractor values (default false)")
          s.field "max_body_bytes", intprop("decoded body/raw inline cap (default 2048, max #{Serialize::MAX_TEXT})")
          s.field "max_head_bytes", intprop("request/response head inline cap (default #{Serialize::SAVED_HEAD_PREVIEW_BYTES}, max #{Serialize::MAX_TEXT})")
        end

        return unless @allow_actions
        tool j, "delete_fuzz_run",
          "Delete one finished saved fuzz run and its results (irreversible). Refuses a live writer." do |s|
          s.field "run_id", intprop("permanent run id"), required: true
          s.field "force_stale", boolprop("delete a running/saving row a crashed process left (default false); never while another gori is saving")
        end
      end
    end
  end
end
