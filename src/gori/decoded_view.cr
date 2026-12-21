require "json"
require "./saml"
require "./jwt"
require "./graphql"
require "./graphql_ws"
require "./ws_proto"
require "./json_rpc"
require "./llm_call"
require "./form_data"
require "./media_type"
require "./binary_document"
require "./msgpack"
require "./decoder/serialized"
require "./cbor"
require "./dns_message"

module Gori
  # The single JSON projection of a flow's decoded protocols (SAML / JWT / GraphQL /
  # form params), shared by `gori run show --format json` and MCP `get_flow` so the two
  # surfaces never diverge. The caller passes the heads/bodies to scan (nil-ing a side
  # it wants excluded — e.g. `--request-only`) and an optional `clip` cap (nil = no cap
  # for the CLI; a byte ceiling for an LLM client). Each field is emitted only when the
  # flow carries that protocol.
  module DecodedView
    extend self

    # `ws_messages` is the 101 flow's transcript. A subscription's GraphQL document never
    # touches a request body — it travels inside a frame — so a caller that has the transcript
    # must hand it over or the `graphql` key is absent for every WebSocket flow, which reads as
    # "this socket carries no GraphQL". nil (an HTTP flow, or a caller with no transcript to
    # give) simply contributes nothing.
    #
    # `paired: false` (a side excluded) skips `json_rpc` / `llm`: they pair a request with its
    # reply, and half a flow would read as an unanswered call.
    def emit_json(j : JSON::Builder, *, target : String,
                  req_head : Bytes?, req_body : Bytes?,
                  resp_head : Bytes?, resp_body : Bytes?, clip : Int32? = nil,
                  ws_messages : Array(Store::WsMessage)? = nil, paired : Bool = true) : Nil
      if doc = Saml.from_flow(target, req_head, req_body, resp_head, resp_body)
        j.field "saml" do
          j.object do
            j.field "param", doc.param
            j.field "binding", doc.binding.to_s
            j.field "location", doc.location.to_s
            j.field "relay_state", doc.relay_state.try(&.scrub)
            emit_text(j, "xml", Saml.pretty_xml(doc.xml).scrub, clip)
          end
        end
      end
      jwts = Jwt.from_flow(target, req_head, req_body, resp_head, resp_body)
      unless jwts.empty?
        j.field "jwt" do
          j.array do
            jwts.each do |f|
              j.object do
                j.field "location", f.location.scrub
                j.field "token", f.token
                j.field "brief", f.brief.try(&.scrub)
                emit_text(j, "decoded", f.decoded.scrub, clip)
              end
            end
          end
        end
      end
      emit_binary_documents(j, req_head: req_head, req_body: req_body,
        resp_head: resp_head, resp_body: resp_body, clip: clip)
      ws_ops = ws_messages ? GraphqlWs.from_messages(ws_messages) : [] of GraphqlWs::Frame
      ws_frames = ws_messages ? WsProto.from_messages(ws_messages,
        WsProto.subprotocols(req_head, resp_head)) : [] of WsProto::Frame
      if op = Graphql.from_flow(target, req_head, req_body)
        j.field "graphql" do
          j.object do
            j.field "operation", op.operation.try(&.scrub)
            # WHICH GraphQL request shape this is (json/query/batch/persisted/multipart/
            # document). A batch's `query` is a rendering of several operations and a
            # persisted query has no document at all, so a reader that assumed one document
            # per request would misread both; `editable` says whether the rendering is a
            # faithful inverse of the bytes (see Graphql::Op#editable?).
            j.field "form", op.form.to_s.downcase
            j.field "editable", op.editable?
            emit_text(j, "query", op.query.scrub, clip)
            j.field "variables", op.variables.try(&.scrub)
            # `form:"invalid"` + why. A GraphQL-carrying request that did not parse used to
            # emit no `graphql` key at all — byte-identical to "this flow is not GraphQL",
            # for the one request most worth looking at.
            j.field "parse_error", op.note if op.note
            # A body op is never a projection of a decoded entity AND editable at once — the
            # flag says which, so a client does not offer an edit gori cannot write back.
            j.field "projected", true if op.projected
          end
        end
      end
      emit_ws_graphql(j, ws_ops, clip)
      emit_ws_proto(j, ws_frames, clip)
      if paired
        JsonRpc.from_flow(req_head, req_body, resp_head, resp_body).try { |ex| emit_json_rpc(j, ex, clip) }
        LlmCall.from_flow(req_head, req_body, resp_head, resp_body).try { |call| emit_llm(j, call, clip) }
      end
      if fields = FormData.from_flow(target, req_head, req_body)
        j.field "form_params" do
          j.array do
            fields.each do |f|
              j.object do
                j.field "name", f.name.scrub
                emit_text(j, "value", f.note ? nil : f.value.scrub, clip)
                j.field "source", f.source.to_s
                j.field "note", f.note
              end
            end
          end
        end
      end
    end

    # The operations a WebSocket transcript carries, as `graphql_ws`. A separate key from
    # `graphql` on purpose: that one is ONE operation the request body holds, this is an
    # ordered list of frames, and collapsing them would make a reader guess which it had.
    private def emit_ws_graphql(j : JSON::Builder, frames : Array(GraphqlWs::Frame), clip : Int32?) : Nil
      return if frames.empty?
      j.field "graphql_ws" do
        j.array do
          frames.each do |f|
            j.object do
              j.field "frame", f.index
              j.field "direction", f.direction
              j.field "type", f.type.try(&.scrub)
              j.field "id", f.id.try(&.scrub)
              j.field "operation", f.op.operation.try(&.scrub)
              j.field "form", f.op.form.to_s.downcase
              emit_text(j, "query", f.op.query.scrub, clip)
              j.field "variables", f.op.variables.try(&.scrub)
            end
          end
        end
      end
    end

    # A JSON-RPC / MCP exchange as `json_rpc`: the request's calls, each with its paired reply
    # (`reply_kind` result/error, null while unanswered), and the response's unpaired messages.
    # `id` is the id as the request spelled it, so `1` and `"1"` stay apart. The engines parse
    # scrubbed text, so every string here is already valid UTF-8.
    #
    # A clipped (LLM-bound) caller also gets at most `MAX_RPC_ITEMS` of each list, and the
    # totals when that cut: MCP's legacy transport streams EVERY reply down one GET.
    MAX_RPC_ITEMS = 500

    private def emit_json_rpc(j : JSON::Builder, ex : JsonRpc::Exchange, clip : Int32?) : Nil
      cap = clip ? MAX_RPC_ITEMS : Int32::MAX
      j.field "json_rpc" do
        j.object do
          j.field "mcp", JsonRpc.mcp?(ex)
          j.field "a2a", JsonRpc.a2a?(ex)
          j.field "calls_total", ex.calls.size if ex.calls.size > cap
          j.field "calls" do
            j.array do
              ex.calls.first(cap).each do |c|
                j.object do
                  j.field "method", c.method
                  j.field("id") { (i = c.id) ? j.raw(i) : j.null }
                  j.field "label", c.label
                  emit_text(j, "params", c.params, clip, "client")
                  j.field "reply_kind", c.reply ? (c.error ? "error" : "result") : nil
                  emit_text(j, "reply", c.reply, clip, "target")
                end
              end
            end
          end
          j.field "stream_total", ex.stream.size if ex.stream.size > cap
          j.field "stream" do
            j.array do
              ex.stream.first(cap).each do |m|
                j.object do
                  j.field "method", m.method
                  j.field("id") { (i = m.id) ? j.raw(i) : j.null }
                  emit_text(j, "message", m.body, clip, "target")
                end
              end
            end
          end
        end
      end
    end

    # An LLM API call as `llm`: the request's shape and the reply, a streamed one reassembled.
    private def emit_llm(j : JSON::Builder, c : LlmCall::Call, clip : Int32?) : Nil
      j.field "llm" do
        j.object do
          j.field "dialect", c.dialect
          j.field "model", c.model
          j.field "messages", c.roles
          j.field "tools", c.tools
          j.field "streamed", c.streamed
          emit_text(j, "text", c.text, clip, "target")
          j.field "tool_calls" do
            j.array do
              c.tool_calls.each do |t|
                j.object do
                  j.field "name", t.name
                  emit_text(j, "arguments", t.arguments, clip, "target")
                end
              end
            end
          end
          j.field "stop_reason", c.stop
          j.field("usage") { (u = c.usage) ? j.raw(u) : j.null }
        end
      end
    end

    # The non-GraphQL real-time framings the transcript carries — Socket.IO, SignalR, STOMP,
    # SockJS, Action Cable, MQTT — as `ws_proto`.
    #
    # ONE key with a `protocol` discriminator rather than a key per subprotocol, unlike
    # `graphql_ws`: SockJS WRAPS another framing, so a single transcript legitimately decodes
    # under two protocols at once, and a reader that had to union five optional keys to find
    # out what a socket speaks would answer "which framing is this?" by enumerating gori's
    # module list. `protocols` names the set; every frame names its own.
    private def emit_ws_proto(j : JSON::Builder, frames : Array(WsProto::Frame), clip : Int32?) : Nil
      return if frames.empty?
      j.field "ws_proto" do
        j.object do
          j.field "protocols" do
            j.array { WsProto.protocols(frames).each { |p| j.string p } }
          end
          j.field "frames" do
            j.array do
              frames.each do |f|
                j.object do
                  j.field "frame", f.index
                  j.field "direction", f.direction
                  j.field "protocol", f.protocol
                  # Only for a frame that arrived inside a wrapper — absent means "not wrapped",
                  # which is the ordinary case and does not deserve a null on every row.
                  j.field "via", f.via if f.via
                  j.field "kind", f.kind.scrub
                  j.field "name", f.name.try(&.scrub)
                  j.field "id", f.id.try(&.scrub)
                  j.field "note", f.note.try(&.scrub)
                  emit_text(j, "payload", f.payload.try(&.scrub), clip)
                end
              end
            end
          end
        end
      end
    end

    # A body somebody SERIALIZED rather than wrote — MessagePack or CBOR by content type, or a
    # Java / ViewState / PHP / pickle graph by its own marker — as the JSON projection its
    # reader produces. Headless surfaces get the same rendering the detail pane shows, which is
    # the whole reason this module exists: `gori run show --format json` and MCP `get_flow`
    # must not each grow their own idea of what a body says.
    #
    # `json` is the projection as TEXT, not a nested object: it can hold a value JSON has no
    # literal for (a `$bin` wrapper, a decimal string for a wide integer) and a DUPLICATE member
    # (the same map key twice, which is a fact about the body), and the reader that receives it
    # is entitled to see exactly what the pane shows. `complete` is false when the document
    # ended mid-value — a body cut short by the capture cap is the ordinary case, and
    # `BinaryDocument.render` is what tells that apart from a header that simply lied.
    private def emit_binary_documents(j : JSON::Builder, *, req_head : Bytes?, req_body : Bytes?,
                                      resp_head : Bytes?, resp_body : Bytes?, clip : Int32?) : Nil
      found = [] of {String, String, BinaryDocument::Rendering}
      { {"request", req_head, req_body}, {"response", resp_head, resp_body} }.each do |(side, head, wire)|
        # The ENTITY, not the stored wire body — the pane renders after `ContentDecode` too, so
        # a gzip or chunked document would otherwise be shown there and absent here.
        body = Entity.bytes(head, wire)
        format, r = BinaryDocument.render(body, MediaType.of(head)) || sniff_serialized(body) || next
        found << {side, format, r}
      end
      return if found.empty?
      j.field "binary_documents" do
        j.array do
          found.each do |(side, format, r)|
            j.object do
              j.field "side", side
              j.field "format", format
              j.field "complete", r.complete
              emit_text(j, "json", r.json, clip)
            end
          end
        end
      end
    end

    # The marker-driven half, for the four formats that have no content type of their own
    # (`Decoder::Serialized.sniff`). Bounded by size where the content-type readers are not,
    # and the two facts are the same fact: those run only on a body whose header ASKED for
    # them, while this one is offered every body there is. `MAX_SNIFF` is `Pretty::MAX_PRETTY`,
    # the ceiling the detail pane already declines above — so the two surfaces agree about
    # which bodies get a projection, which is the property this method exists to hold.
    MAX_SNIFF = 1024 * 1024

    private def sniff_serialized(body : Bytes?) : {String, BinaryDocument::Rendering}?
      return nil unless body && body.size <= MAX_SNIFF
      Decoder::Serialized.sniff(body)
    end

    # Emit a (possibly nil) text field, clipped to `clip` bytes when set; a clip flags
    # `<name>_truncated` so the value isn't read as whole. `origin` labels who wrote a present
    # value as `<name>_origin` (`target` or `client`, as MCP's body objects do, #1586).
    private def emit_text(j : JSON::Builder, name : String, text : String?, clip : Int32?, origin : String? = nil) : Nil
      j.field "#{name}_origin", origin if origin && text
      if text.nil?
        j.field name, nil
      elsif clip && text.bytesize > clip
        # clip is a BYTE budget (Serialize::DECODE_TEXT_MAX); compare/cut by bytes and scrub
        # so a cut through a multi-byte UTF-8 sequence can't emit invalid JSON to the client.
        j.field name, text.byte_slice(0, clip).scrub
        j.field "#{name}_truncated", true
      else
        j.field name, text
      end
    end
  end
end
