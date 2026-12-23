require "../flow_source"
require "../fuzz/history_record"
require "../repeater/h3_engine"
require "../store"
require "./engine"

module Gori::Authorize
  # Files Authorize results as History flows (`source: authorize`). A run itself records
  # nothing: its results are the tab's, and most are thrown away. An issue needs evidence that
  # outlives the session, so the exchanges it is about are written when it is filed.
  module HistoryRecord
    # Commit `trials` of a replay of `detail`, in order, and return their flow ids. Empty when
    # the write did not commit: one transaction, so it is all of them or none.
    #
    # A trial that never reached the socket (`Trial#sent?`) is no exchange and is left out.
    def self.record(store : Store, detail : Store::FlowDetail, trials : Array(Trial),
                    surface : FlowSource::Surface) : Array(Int64)
      row = detail.row
      http2, http3 = Repeater::H3Engine.replay_transport(detail.http_version, row.scheme, row.host, row.port)
      pairs = [] of {Store::CapturedRequest, Store::CapturedResponse?}
      trials.each do |trial|
        next unless trial.sent?
        pair = Fuzz::HistoryRecord.pair(result(trial), scheme: row.scheme, host: row.host, port: row.port,
          http2: http2, http3: http3, source: FlowSource::Kind::Authorize,
          surface: surface, source_ref: trial.identity,
          sent_at: trial.exchange.try(&.sent_at) || Time.utc)
        pairs << pair if pair
      end
      pairs.empty? ? [] of Int64 : store.insert_import_batch_ids(pairs)
    end

    private def self.result(trial : Trial) : Fuzz::Result
      Fuzz::Result.new(0_i64, [trial.identity], nil, trial.meta.status, trial.meta.size || 0_i64, 0, 0,
        trial.meta.duration_us || 0_i64, trial.summary.error, false,
        trial.exchange.try(&.incomplete) || false, nil,
        head: trial.response_head, body: trial.response_body, request: trial.request)
    end
  end
end
