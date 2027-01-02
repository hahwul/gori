require "json"
require "../../fuzz"
require "../serialize"

module Gori
  module MCP
    class Tools
      # Response-shape clusters (issue #1351) for `fuzz_results` (a live job) and
      # `get_fuzz_run` (a saved run). Both group through `Fuzz::Clusters` — the aggregator the
      # TUI and `gori run fuzz show --clusters` use — and emit it with `Fuzz::Clusters.emit`,
      # so the three surfaces cannot come to disagree about what a cluster is.
      #
      # Two opt-in modes on each tool, beside the unchanged row mode:
      #   * `clusters: true`  — one entry per shape, paged with the same offset/limit contract;
      #   * `cluster: "<id>"` — that shape's member ROWS, in the tool's existing row shape.

      # A cluster request, parsed and validated once for both tools.
      private record FuzzClusterArgs, summary : Bool, id : Int64?, order : Fuzz::Clusters::Order do
        def requested? : Bool
          summary || !id.nil?
        end
      end

      private def fuzz_cluster_args(h) : FuzzClusterArgs | Result
        summary = bool_arg(h, "clusters", false)
        raw_id = str(h, "cluster").try(&.presence)
        order = closed_filter(h, "cluster_order", Fuzz::Clusters::Order.names)
        return order if order.is_a?(Result)
        id = nil.as(Int64?)
        if text = raw_id
          id = Fuzz::Shape.parse_hex?(text)
          return err("invalid \"cluster\" #{text.inspect} (expected a 16-hex-digit cluster id from clusters:true)",
            "INVALID_ARGUMENT", field: "cluster") unless id
        end
        if summary && id
          return err("pass clusters:true for the summary or cluster:\"<id>\" for one cluster's members, not both",
            "INVALID_ARGUMENT", field: "cluster")
        end
        FuzzClusterArgs.new(summary, id,
          Fuzz::Clusters::Order.parse?(order) || Fuzz::Clusters::Order::Rare)
      end

      # A cluster listing's page: fewer and larger rows than a result page, so its own numbers.
      FUZZ_CLUSTER_LIMIT = PageLimit.new(50, 500)

      # One page of a cluster list, and the size of the whole list. `matched_only` keeps the
      # clusters holding at least one matcher hit.
      private def fuzz_cluster_page(clusters : Fuzz::Clusters, args : FuzzClusterArgs,
                                    matched_only : Bool, pg : Page) : {Array(Fuzz::Clusters::Cluster), Int32}
        list = clusters.sorted(args.order, matched_only)
        {list[pg.offset, pg.limit]? || [] of Fuzz::Clusters::Cluster, list.size}
      end

      private def emit_fuzz_cluster_page(j : JSON::Builder, clusters : Fuzz::Clusters,
                                         page : Array(Fuzz::Clusters::Cluster), total : Int32, pg : Page,
                                         args : FuzzClusterArgs, matched_only : Bool,
                                         &row : JSON::Builder, Fuzz::Result ->) : Nil
        parts = fit_rows(page) do |rj, c, _|
          Fuzz::Clusters.emit(rj, c, ->(t : String) { Serialize.payload_text(t, Serialize::ROW_PAYLOAD_BYTES) }, matched_only) { |rep| row.call(rj, rep) }
        end
        j.field("clusters") { raw_rows(j, parts) }
        j.field "cluster_order", args.order.label
        emit_page(j, pg, parts.size, total, "total_available", cut: parts.size < page.size)
        j.field "page_complete", pg.offset + parts.size >= total
        j.field "matched_only", matched_only
        Fuzz::Clusters.emit_summary(j, clusters)
      end

      # `fuzz_results{clusters|cluster}` on a live job. The job's aggregator saw EVERY result;
      # the row cache behind `fuzz_results` keeps only `interesting?` rows, so a cluster of
      # ordinary answers may have no member rows here at all — the page says so, and points at
      # the saved run that does keep them.
      private def fuzz_results_clusters(fjob : FuzzJob, h, args : FuzzClusterArgs) : Result
        matched_only = bool_arg(h, "matched_only", false)
        rows = fjob.results
        if id = args.id
          pg = page_args(h, FUZZ_RESULTS_LIMIT)
          cluster = fjob.clusters[id]?
          return not_found("no cluster #{Fuzz::Shape.hex(id)} in fuzz job #{fjob.id}") unless cluster
          # Only what a live run can no longer reorder (`FuzzJob#done`), as `fuzz_results`.
          picked = (0...rows.size).select { |i| fjob.pageable?(rows[i]) && Fuzz::Clusters.key(rows[i])[0] == id }
          picked.select! { |i| rows[i].matched? } if matched_only
          picked.sort_by! { |i| {rows[i].index, i} } # index order, as `fuzz_results` pages (#1432)
          page = picked[pg.offset, pg.limit]? || [] of Int32
          flow_ids = validated_fuzz_flow_ids(fjob, page)
          # Under REPLY_ROWS_BUDGET (#1649), like the saved run's member page.
          parts = fit_rows(page) do |rj, pos, k|
            Serialize.fuzz_result(rj, rows[pos], flow_ids[k], fjob.include_sensitive?,
              payload_cap: Serialize::ROW_PAYLOAD_BYTES)
          end
          return Result.new(JSON.build do |j|
            j.object do
              j.field("cluster") do
                Fuzz::Clusters.emit(j, cluster, ->(t : String) { Serialize.payload_text(t, Serialize::ROW_PAYLOAD_BYTES) }, matched_only) do |rep|
                  Serialize.fuzz_result(j, rep, nil, fjob.include_sensitive?, payload_cap: Serialize::ROW_PAYLOAD_BYTES)
                end
              end
              j.field("results") { raw_rows(j, parts) }
              # `live` as `fuzz_results`: done-prefix rows join the end, so the next poll goes on.
              emit_page(j, pg, parts.size, picked.size, "total_available", cut: parts.size < page.size,
                live: fjob.status == :running)
              j.field "matched_only", matched_only
              # Members this job's row cache holds, against the cluster's whole count.
              j.field "members_retained", rows.count { |r| Fuzz::Clusters.key(r)[0] == id }
              if fjob.results_emptied? ? (matched_only ? cluster.matched : cluster.count) > 0 : cluster.count > picked.size && !matched_only
                j.field "members_note", fuzz_members_note(fjob)
              end
              j.field "job_complete", fjob.status != :running
              j.field "incomplete_reason", fuzz_incomplete_reason(fjob)
              emit_fuzz_save_state(j, fjob)
              emit_sent_as_text(j, fjob.facts.unresolved_bind)
            end
          end)
        end

        # The representative's row from the cache when it is there, so its flow_id (the
        # History evidence) rides along; the cluster's metrics-only copy otherwise. The page's
        # flow ids are validated in one Store read, not one per cluster.
        pg = page_args(h, FUZZ_CLUSTER_LIMIT)
        page, total = fuzz_cluster_page(fjob.clusters, args, matched_only, pg)
        cached = {} of Int64 => Int32
        rows.each_with_index { |r, i| cached[r.index] = i }
        positions = page.compact_map { |c| cached[c.representative.index]? }
        flow_of = positions.zip(validated_fuzz_flow_ids(fjob, positions)).to_h
        Result.new(JSON.build do |j|
          j.object do
            emit_fuzz_cluster_page(j, fjob.clusters, page, total, pg, args, matched_only) do |rj, rep|
              if pos = cached[rep.index]?
                Serialize.fuzz_result(rj, rows[pos], flow_of[pos]?, fjob.include_sensitive?,
                  payload_cap: Serialize::ROW_PAYLOAD_BYTES)
              else
                Serialize.fuzz_result(rj, rep, nil, fjob.include_sensitive?, payload_cap: Serialize::ROW_PAYLOAD_BYTES)
              end
            end
            j.field "job_complete", fjob.status != :running
            j.field "incomplete_reason", fuzz_incomplete_reason(fjob)
            emit_rows_kept(j, fjob)
            emit_fuzz_save_state(j, fjob)
            emit_sent_as_text(j, fjob.facts.unresolved_bind)
          end
        end)
      end

      private def fuzz_members_note(fjob : FuzzJob) : String
        return fuzz_emptied_note(fjob) if fjob.results_emptied?
        where = fjob.persistence.try { |p| "get_fuzz_run{run_id:#{p.run_id}, cluster} pages every member" } ||
                "start the job with save_results:true to keep every member row"
        "this live job keeps only interesting rows (matched, errored, re-sent, truncated); " \
        "sample_indices names the lowest members, and #{where}"
      end

      # The content knobs `get_fuzz_run` already parsed, handed on whole.
      private record SavedFuzzCaps, include_content : Bool, include_sensitive : Bool,
        body_cap : Int32, head_cap : Int32, message_source_cap : Int32,
        extractors : Array(Fuzz::Extractor), group_size : Int32? = nil

      # `get_fuzz_run{clusters|cluster}`. One keyset-paged scalar stream of the run's rows
      # feeds the aggregator (and, for `cluster`, picks the page's members in the same pass),
      # so neither mode holds more than one entry per shape plus one page of rows. nil when the
      # call asked for neither, so `get_fuzz_run` goes on to its row modes.
      private def get_fuzz_run_clusters(run : Store::FuzzRunRecord, h, caps : SavedFuzzCaps) : Result?
        args = fuzz_cluster_args(h)
        return args if args.is_a?(Result)
        return nil unless args.requested?
        if present?(h, "result_index")
          return err("result_index names one row; drop it to page clusters or a cluster's members",
            "INVALID_ARGUMENT", field: "result_index")
        end
        if id = args.id
          return saved_fuzz_cluster_members(run, h, id, caps)
        end
        clusters = Fuzz::Persistence.clusters(store, run.id, caps.extractors, caps.group_size)
        Result.new(JSON.build do |j|
          j.object do
            j.field("run") { Serialize.saved_fuzz_run(j, run, store.fuzz_result_count(run.id)) }
            matched_only = bool_arg(h, "matched_only", false)
            pg = page_args(h, FUZZ_CLUSTER_LIMIT)
            page, total = fuzz_cluster_page(clusters, args, matched_only, pg)
            emit_fuzz_cluster_page(j, clusters, page, total, pg, args, matched_only) do |rj, rep|
              Serialize.fuzz_result(rj, rep, nil, caps.include_sensitive, payload_cap: Serialize::ROW_PAYLOAD_BYTES)
            end
          end
        end)
      end

      # One cluster's members in index order. The same stream aggregates the cluster (for its
      # summary) and picks this page's rows, so nothing past one page is held.
      private def saved_fuzz_cluster_members(run : Store::FuzzRunRecord, h, id : Int64,
                                             caps : SavedFuzzCaps) : Result
        matched_only = bool_arg(h, "matched_only", false)
        pg = page_args(h, caps.include_content ? FUZZ_RUN_CONTENT_ROWS_LIMIT : FUZZ_RUN_ROWS_LIMIT)
        clusters, page, seen = Fuzz::Persistence.cluster_members(store, run.id, id, matched_only,
          pg.offset, pg.limit, caps.extractors, caps.group_size, below: saved_fuzz_prefix(run))
        cluster = clusters[id]?
        return not_found("no cluster #{Fuzz::Shape.hex(id)} in saved fuzz run #{run.id}") unless cluster
        parts = fit_rows(page) { |rj, rec, _| emit_saved_fuzz_member(rj, run, rec, caps) }
        Result.new(JSON.build do |j|
          j.object do
            j.field("run") { Serialize.saved_fuzz_run(j, run, store.fuzz_result_count(run.id)) }
            j.field("cluster") do
              Fuzz::Clusters.emit(j, cluster, ->(t : String) { Serialize.payload_text(t, Serialize::ROW_PAYLOAD_BYTES) }, matched_only) do |rep|
                Serialize.fuzz_result(j, rep, nil, caps.include_sensitive, payload_cap: Serialize::ROW_PAYLOAD_BYTES)
              end
            end
            j.field("results") { raw_rows(j, parts) }
            emit_saved_fuzz_paging(j, run, pg, parts.size, seen, parts.size < page.size)
            j.field "matched_only", matched_only
          end
        end)
      end

      # A member row in `get_fuzz_run`'s own row shape: scalar, or the bounded content preview.
      private def emit_saved_fuzz_member(j : JSON::Builder, run : Store::FuzzRunRecord,
                                         rec : Store::FuzzResultRecord, caps : SavedFuzzCaps) : Nil
        preview = if caps.include_content
                    store.get_fuzz_result_preview(run.id, rec.idx, caps.message_source_cap,
                      caps.head_cap + 1, Serialize::SAVED_SOURCE_BYTES, caps.message_source_cap)
                  end
        if preview
          Serialize.saved_fuzz_result(j, preview, caps.include_sensitive, caps.body_cap, caps.head_cap,
            caps.extractors, caps.group_size, payload_cap: Serialize::ROW_PAYLOAD_BYTES)
        else
          Serialize.saved_fuzz_result(j, rec, caps.extractors, caps.include_sensitive, caps.group_size,
            payload_cap: Serialize::ROW_PAYLOAD_BYTES)
        end
      end
    end
  end
end
