require "../request_builder"
require "../../redact/headers"
require "../../repeater/request_edit"
require "../../repeater/minimize"

module Gori
  module MCP
    class Tools
      # `update_repeater`'s partial edits: the arguments and the merge `send_request{flow_id}`
      # uses (`send_flow_edits.cr`), over a STORED draft. Without them the only edit was the
      # whole request, which an agent wrote back from a read that had masked its credentials.
      #
      # A draft keeps its `$NAME` tokens for the send to resolve, so nothing expands here.

      # The request the call leaves in the row: the whole one it passes, the stored one with its
      # edits merged in, or the stored one.
      private def updated_repeater_request(h, id : Int64, stored : String, auto_cl : Bool) : String | Result
        edits = SEND_FLOW_EDIT_ARGS.select { |f| describes?(h, f) }
        whole = %w[request request_base64].select { |f| describes?(h, f) }
        if edits.empty?
          if whole.empty? && (blank = blank_edits_only(h))
            return err("#{blank.join(", ")} #{blank.size == 1 ? "is" : "are"} empty, which leaves that part as it " \
                       "is — to store a request without a body, pass the whole text as 'request'. Nothing was saved.",
              "INVALID_ARGUMENT", field: blank.first)
          end
          request = base64_str(h, "request_base64") || str(h, "request") || stored
        elsif whole.empty?
          request = merged_repeater_request(h, id, stored, auto_cl)
          return request if request.is_a?(Result)
        else
          return err("'#{whole.first}' is the whole request and #{edits.join(", ")} edit#{"s" if edits.size == 1} " \
                     "the stored one — pass one or the other. Nothing was saved.",
            "INVALID_ARGUMENT", field: whole.first)
        end
        # The byte-exact argument is taken at its word: it is how to store that text on purpose.
        return request if describes?(h, "request_base64")
        lost_credential_refusal(id, stored, request) || request
      end

      # The edit arguments of a call that names nothing else, all of them empty, or nil. A client
      # that fills a whole schema sends them beside the field it means, so there they are absent
      # (`describes?`). On their own they are a request to clear something, and "ok" would say
      # that it happened.
      private def blank_edits_only(h) : Array(String)?
        rest = h.keys.reject { |k| k == "id" || k.starts_with?('_') }
        rest if !rest.empty? && rest.all?(&.in?(SEND_FLOW_EDIT_ARGS))
      end

      private def merged_repeater_request(h, id : Int64, stored : String, auto_cl : Bool) : String | Result
        if Repeater::Minimize.group_document?(stored)
          return err("repeater #{id} holds a %%% separator, so it is several requests and an edit cannot say " \
                     "which one it means — pass the whole text as 'request'. Nothing was saved.",
            "INVALID_ARGUMENT", field: "id")
        end
        bytes = stored.to_slice
        boundary = Env.head_body_boundary(bytes)
        body = flow_edit_body(h)
        # With auto Content-Length off the length is the author's own, so a new body goes in
        # behind it untouched.
        head = body ? Repeater::RequestEdit.terminated_head(bytes[0, boundary]) : bytes[0, boundary]
        wire, _ = Repeater::RequestEdit.apply(head,
          body && !auto_cl ? body.to_slice : bytes[boundary..],
          flow_edit_headers(h, true), auto_cl ? body : nil, nil, str_list(h, "remove_headers"), expand: false)
        if path = strict_str(h, "path", "a string").presence
          unless Proxy::Codec::Http1.request_token_safe?(path)
            return err("illegal whitespace/control character in 'path' — percent-encode it, or pass the whole " \
                       "text as 'request' to store it as written. Nothing was saved.", "INVALID_ARGUMENT", field: "path")
          end
          wire = Repeater::FlowRequest.replace_request_target(wire, path) || return no_request_line(id, "path")
        end
        if method = strict_str(h, "method", "a string").presence
          method = method.upcase
          Repeater::UrlRequest.check_method(method)
          wire = Repeater::FlowRequest.replace_method(wire, method) || return no_request_line(id, "method")
        end
        String.new(wire)
      end

      private def no_request_line(id : Int64, field : String) : Result
        err("repeater #{id} has no request line to put '#{field}' on — pass the whole text as 'request'. " \
            "Nothing was saved.", "INVALID_ARGUMENT", field: field)
      end

      # A write that would put gori's own `[REDACTED]` where the row holds a real value. The
      # agent never saw the value, so it cannot have meant to replace it, and the next send
      # would go out unauthenticated and read as "access denied".
      private def lost_credential_refusal(id : Int64, stored : String, request : String) : Result?
        return nil if request == stored
        held = Redact.placeholder_headers(stored).tally
        # More masks than the row already holds: one of its own is not this call's doing.
        masked = Redact.placeholder_headers(request).tally.select { |name, count| count > (held[name]? || 0) }
        lost = masked.keys & Redact.valued_headers(stored)
        return nil if lost.empty?
        err("#{lost.join(", ")} would be saved as the text #{Redact::PLACEHOLDER}, which is gori's mask and not a " \
            "value: repeater #{id} holds the real one. Pass only what changes (method, path, headers, " \
            "remove_headers, body) and every other header stays, or read the request with " \
            "include_sensitive:true first. To store that text on purpose, use request_base64. Nothing was saved.",
          "INVALID_ARGUMENT", field: "request")
      end

      # Beside a request the caller wrote, on a create or a send: there is no stored value to
      # protect there, and the bytes are the caller's (P7), so it is said and not refused.
      private def emit_placeholder_warning(j : JSON::Builder, request : Bytes | String) : Nil
        names = Redact.placeholder_headers(request.is_a?(String) ? request : String.new(request)).uniq!
        return if names.empty?
        j.field "redacted_value_warning",
          "#{names.join(", ")} holds the text #{Redact::PLACEHOLDER}, gori's mask for a credential it did not " \
          "show you, so this request is not authenticated by it. To keep the captured value, name the " \
          "stored request (flow_id or repeater_id) and edit it, or read it with include_sensitive:true."
      end
    end
  end
end
