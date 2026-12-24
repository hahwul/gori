require "../request_builder"
require "../../repeater/request_edit"

module Gori
  module MCP
    class Tools
      # `send_request{flow_id}` with per-send edits: the same merge as `gori run repeater
      # <flow-id>` (`Repeater::RequestEdit`, `FlowRequest.replace_*`). The capture's bytes stay as
      # stored except where an argument names them, and only the caller's values expand.

      # The request to send, the token names to leave literal at the send seam (nil: all of
      # them), and whether a length changed by a token there is reframed.
      private record EditedFlow, bytes : Bytes, literals : Set(String)?, resync_cl : Bool

      # The edit arguments this call carries, in `SEND_FLOW_EDIT_ARGS` order; empty without a flow.
      private def flow_edits(h) : Array(String)
        return [] of String unless present?(h, "flow_id")
        SEND_FLOW_EDIT_ARGS.select { |f| describes?(h, f) || (f == "body" && empty_body_named?(h)) }
      end

      # Whether an empty `body` in this call means "no body". A client that fills a whole schema
      # sends the other request arguments empty beside it, and there it is absent (`describes?`).
      # With no other blank it is what the caller asked for: dropping it re-sent the stored body,
      # and the reply looked like a clean send of an empty one.
      private def empty_body_named?(h) : Bool
        return false if describes?(h, "body") || describes?(h, "body_base64")
        blank = (SEND_SHAPING_ARGS | SEND_FLOW_EDIT_ARGS).select { |f| present?(h, f) && !describes?(h, f) }
        !blank.empty? && (blank - %w[body body_base64]).empty?
      end

      private def edited_flow_request(h, id : Int64, stored : Bytes, verbatim : Bool) : EditedFlow
        return EditedFlow.new(stored, nil, false) if flow_edits(h).empty?
        boundary = Env.head_body_boundary(stored)
        body = flow_edit_body(h)
        # A capture with no body has none to take out, and keeps its head as it is.
        body ||= "" if boundary < stored.size && empty_body_named?(h)
        wire, pinned = Repeater::RequestEdit.apply(stored[0, boundary], stored[boundary..],
          flow_edit_headers(h, verbatim), body, nil, str_list(h, "remove_headers"),
          expand: !verbatim)
        if path = strict_str(h, "path").presence
          wire = Repeater::FlowRequest.replace_request_target(wire, flow_edit_path(path, verbatim)) ||
                 raise Gori::Error.new("flow #{id} has no request target to replace with 'path'. NOTHING was sent.")
        end
        if method = strict_str(h, "method").presence
          # Upper-cased unless verbatim, as on the `url` path (`UrlRequest.structured`).
          method = Repeater::UrlRequest.expand(method).upcase unless verbatim
          Repeater::UrlRequest.check_method(method)
          wire = Repeater::FlowRequest.replace_method(wire, method) ||
                 raise Gori::Error.new("flow #{id} has no request line to put 'method' on. NOTHING was sent.")
        end
        EditedFlow.new(wire, verbatim ? nil : Env.literal_keys(String.new(stored)), !pinned)
      end

      # As the `url` path writes them: one space after the colon, a CR/LF or a non-token name refused.
      private def flow_edit_headers(h, verbatim : Bool) : Array({String, String})
        RequestBuilder.header_pairs(h["headers"]?).map do |(name, value)|
          Repeater::UrlRequest.validate_header(name, verbatim ? value : Repeater::UrlRequest.expand(value))
          {name, " #{value}"}
        end
      end

      # nil for an empty `body`: whether that is an edit or a blank a client filled in is the
      # caller's question (`empty_body_named?`, `blank_edits_only`).
      private def flow_edit_body(h) : (Bytes | String)?
        body = RequestBuilder.body_arg(h)
        body.nil? || body.empty? ? nil : body
      end

      # `verbatim:true` waives the check: a space or a control byte in the target is then the probe.
      private def flow_edit_path(path : String, verbatim : Bool) : String
        return path if verbatim
        path = Repeater::UrlRequest.expand(path)
        return path if Proxy::Codec::Http1.request_token_safe?(path)
        raise Gori::Error.new("illegal whitespace/control character in 'path' — percent-encode it, or pass " \
                              "verbatim:true to send it as written. NOTHING was sent.")
      end
    end
  end
end
