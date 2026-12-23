require "../env"
require "../flow_mapper"
require "../flow_source"
require "../repeater/engine"
require "../repeater/h2_engine"
require "../repeater/h3_engine"
require "../store"
require "./issue"

module Gori
  module Probe
    # The exchange that proved an active finding: the request a rule sent and what came back.
    #
    # A finding used to keep only `sample_flow_id`, the ordinary captured flow the probe was
    # built FROM, so opening one showed a harmless request and the operator had to rebuild the
    # payload by hand. A detection now carries its proof, and `Proof.record` files it as a
    # History flow (`source: probe`) when the finding is persisted. A report-only scan writes
    # nothing, as before.
    #
    # Such a flow is never scanned again (`Active.refused_flow?`): its request already holds a
    # payload, so a probe built from it would measure gori's own bytes.
    class Proof
      getter request : Bytes
      getter result : Repeater::Result
      getter scheme : String
      getter host : String
      getter port : Int32
      getter transport : {Bool, Bool} # {http2, http3}

      def initialize(@request, @result, row : Store::FlowRow, @transport)
        @scheme, @host, @port = row.scheme, row.host, row.port
      end

      def initialize(@request, @result, @scheme, @host, @port, @transport)
      end

      # File the proof of each detection that needs one and stamp the new flow id on it. A
      # finding row keeps one proof, so a detection whose row already has one at this severity
      # writes nothing: a rescan must not add a flow per finding per run.
      #
      # Never raises and never drops a detection. A proof that could not be written costs the
      # pointer, not the finding.
      def self.record(store : Store, dets : Array(Detection)) : Array(Detection)
        best = {} of {String, String} => Int32
        dets.each_with_index do |d, i|
          next unless d.proof
          key = {d.code, d.host}
          prev = best[key]?
          best[key] = i if prev.nil? || d.severity.value > dets[prev].severity.value
        end
        picks = best.values.select { |i| store.probe_proof_wanted?(dets[i].code, dets[i].host, dets[i].severity, dets[i].url) }
        return dets if picks.empty?
        pairs = [] of {Store::CapturedRequest, Store::CapturedResponse?}
        picks.each { |i| dets[i].proof.try { |p| pairs << p.pair(dets[i].code) } }
        ids = store.insert_import_batch_ids(pairs)
        return dets unless ids.size == picks.size
        out = dets.dup
        picks.each_with_index { |at, n| out[at] = out[at].copy_with(proof_flow_id: ids[n]) }
        out
      rescue ex
        ::Log.warn { "probe: the proving request was not recorded: #{ex.message}" }
        dets
      end

      # The flow this exchange is filed as. `source_ref` names the finding's code, so a History
      # row says which check sent it.
      def pair(code : String) : {Store::CapturedRequest, Store::CapturedResponse?}
        http2, http3 = @transport
        head, body = Env.split_head_body(recorded_request)
        method, target, version = FlowMapper.authored_request(head, http2: http2 || http3)
        req = Store::CapturedRequest.new(
          created_at: Time.utc.to_unix_ms * 1000_i64,
          scheme: @scheme, host: @host, port: @port, method: method, target: target,
          http_version: http3 ? "HTTP/3" : (http2 ? "HTTP/2" : version),
          head: head, body: body, body_size: body.try(&.size.to_i64),
          source: FlowSource::Kind::Probe, source_surface: FlowSource.surface, source_ref: code)
        {req, response}
      end

      private def response : Store::CapturedResponse
        r = @result
        resp = r.head.empty? ? nil : (Proxy::Codec::Http1.parse_response_head(r.head) rescue nil)
        unless resp
          return FlowMapper.error_response(0_i64, r.error || (r.timed_out? ? "timed out" : "no response recorded"),
            duration_us: r.duration_us, head: r.head)
        end
        error = r.error
        error ||= "upstream response body was incomplete" if r.incomplete? && !r.bounded
        FlowMapper.response(resp, flow_id: 0_i64, body: r.body, duration_us: r.duration_us,
          state: error ? Store::FlowState::Error : Store::FlowState::Complete,
          error: error, body_size: r.body.try(&.size.to_i64))
      end

      # Over h2/h3 the fields the engine encoded from the text, as every other recorder files
      # them (`Fuzz::HistoryRecord`); the source text when that encoding raises, as the send did.
      private def recorded_request : Bytes
        http2, http3 = @transport
        if http3
          Repeater::H3Engine.encoded_request(@request, scheme: @scheme, host: @host, port: @port, preserve_field_case: false)
        elsif http2
          Repeater::H2Engine.encoded_request(@request, scheme: @scheme, host: @host, port: @port, preserve_field_case: false)
        else
          @request
        end
      rescue Gori::Error
        @request
      end
    end
  end
end
