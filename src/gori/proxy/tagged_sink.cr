require "./sink"

module Gori::Proxy
  # A `FlowSink` that stamps one client tag (`Gori::ClientTag`) on every request it records and
  # passes everything else through untouched. `ClientConn` wraps its sink in one for a CONNECT
  # tunnel whose proxy credential named a tag, so the flows the tunnel's inner connections
  # record — whatever protocol they turn out to speak — carry it.
  class TaggedSink < FlowSink
    getter tag : String

    def initialize(@inner : FlowSink, @tag : String)
    end

    def capture_owner : FlowSink
      @inner.capture_owner
    end

    def on_request(req : Store::CapturedRequest) : Int64
      req.client_tag ||= @tag
      @inner.on_request(req)
    end

    def on_request_deferred(req : Store::CapturedRequest) : Channel(Int64)
      req.client_tag ||= @tag
      @inner.on_request_deferred(req)
    end

    def on_response(resp : Store::CapturedResponse) : Nil
      @inner.on_response(resp)
    end

    def on_response_deferred(resp : Store::CapturedResponse) : Nil
      @inner.on_response_deferred(resp)
    end

    def on_ws_message(flow_id : Int64, direction : String, opcode : Int32, payload : Bytes,
                      shape : Gori::Proxy::WS::Shape = Gori::Proxy::WS::Shape::DEFAULT) : Nil
      @inner.on_ws_message(flow_id, direction, opcode, payload, shape)
    end

    def on_ws_injected(flow_id : Int64, direction : String, opcode : Int32, payload : Bytes,
                       shape : Gori::Proxy::WS::Shape = Gori::Proxy::WS::Shape::DEFAULT) : Nil
      @inner.on_ws_injected(flow_id, direction, opcode, payload, shape)
    end

    def on_rule_hits(flow_id : Int64, side : Store::RuleTarget, hits : Array(Store::RuleRef)) : Nil
      @inner.on_rule_hits(flow_id, side, hits)
    end

    def on_live_body(flow_id : Int64, off : Int64, bytes : Bytes, head : Store::CapturedResponse?,
                     first : Int32, times : Bytes) : Bool
      @inner.on_live_body(flow_id, off, bytes, head, first, times)
    end

    def on_tunnel_complete(flow_id : Int64) : Nil
      @inner.on_tunnel_complete(flow_id)
    end

    def on_h2_open(host : String, port : Int32, alpn : String) : Int64
      @inner.on_h2_open(host, port, alpn)
    end

    def on_h2_frame(conn_id : Int64, direction : String, type : UInt8, flags : UInt8,
                    stream_id : UInt32, payload : Bytes) : Nil
      @inner.on_h2_frame(conn_id, direction, type, flags, stream_id, payload)
    end

    def on_h3_frame(conn_id : Int64, direction : String, type : UInt64, stream_id : Int64,
                    payload : Bytes) : Nil
      @inner.on_h3_frame(conn_id, direction, type, stream_id, payload)
    end
  end
end
