require "../env"
require "../evidence"
require "../fuzz/history_record"
require "../fuzz/engine"
require "../outbound"
require "../repeater/flow_request"
require "../request_macro/spec"
require "../store"
require "./fuzzer_view"

module Gori::Tui
  # One Fuzzer result as the exchange it was, for an issue or a note to hold.
  #
  # A result lives in its run, not in History, so there is no flow to link until something
  # asks for one. `record` writes it then, and once: linking the same row again reuses the flow.
  class FuzzExchange
    PAYLOAD_MAX = 200

    getter index : Int64

    # The selected `r` of the run on `view`, or the sentence that says why its bytes cannot be
    # filed. A request gori rebuilt from the template, or never sent, is no evidence.
    def self.of(view : FuzzerView, r : Fuzz::Result, session_id : Int64?) : FuzzExchange | String
      return "a WebSocket session has no single exchange" if view.result_websocket?
      return "the bytes of result ##{r.index} are not loaded here" if view.result_display_truncated?(r)
      return "result ##{r.index} was never sent" if unsent?(r.error)
      return "this run did not keep the request of result ##{r.index}" unless r.request
      scheme, host, port = Repeater::FlowRequest.parse_target(view.result_target_origin)
      return "this run was saved without a target that can be read" if host.empty?
      pair = Fuzz::HistoryRecord.pair(r, scheme: scheme, host: host, port: port,
        http2: view.result_http2?, http3: view.result_http3?, preserve_field_case: view.result_verbatim?,
        source: FlowSource::Kind::Fuzzer, surface: FlowSource::Surface::Tui,
        source_ref: session_id ? "session #{session_id} result #{r.index}" : "result #{r.index}",
        sent_at: view.result_sent_at(r))
      pair ? new(r, pair, view.filed_flows) : "result ##{r.index} has no exchange to keep"
    end

    # A row whose request gori itself held back: its scope gate, a request budget or the macro.
    private def self.unsent?(error : String?) : Bool
      Outbound.permanent_refusal?(error) || error == Fuzz::CappedBackend::CAP_ERROR || RequestMacro.failed?(error)
    end

    protected def initialize(result : Fuzz::Result, @pair : {Store::CapturedRequest, Store::CapturedResponse?},
                             @filed : Hash(Int64, Int64))
      @index = result.index
      @payloads = result.payloads
      @redirect_note = Fuzz::HistoryRecord.redirect_note(result).as(String?)
    end

    def title : String
      "#{@pair[0].method} #{@pair[0].target}".scrub
    end

    def host : String
      @pair[0].host
    end

    # What the bytes alone do not say: which row of the run this is, what it tried, and whose
    # response it holds. Masked before the cut and the quoting, since a secret is found by its
    # exact text and either one changes it.
    def notes : String
      text = @payloads.map do |payload|
        p = Env.mask_secrets(payload)
        (p.size > PAYLOAD_MAX ? "#{p[0, PAYLOAD_MAX]}…" : p).inspect
      end
      line = text.empty? ? "Fuzzer result ##{@index}." : "Fuzzer result ##{@index}, payload #{text.join(", ")}."
      (note = @redirect_note) ? "#{line}\nNote: #{note}." : line
    end

    # The copy as it will be frozen, for the byte-cost question asked before anything is written.
    def snapshot : Evidence::Snapshot
      req, res = @pair
      Evidence::Snapshot.new(source_kind: Store::LinkRefKind::Flow, source_id: 0_i64,
        method: req.method, url: req.target, protocol: req.http_version,
        status: res.try(&.status), duration_us: res.try(&.duration_us), error: res.try(&.error),
        request_head: req.head, request_body: req.body,
        response_head: res.try(&.head), response_body: res.try(&.body))
    end

    # The History flow of this result, written on the first call. nil when it did not commit.
    def record(store : Store) : Int64?
      filed = @filed[@index]?
      return filed if filed && store.flow_row(filed)
      return unless id = store.insert_import_batch_ids([@pair]).first?
      @filed[@index] = id
    end
  end
end
