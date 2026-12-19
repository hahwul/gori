require "../h2/head_codec"

module Gori::Proxy::H3
  # HTTP/3 and HTTP/2 use the same request and response pseudo-header names.
  # Reuse the existing, line-safe field projection so History and rules see the
  # same representation. QPACK fields remain the source of truth for a live
  # exchange. Only the display version differs.
  module HeadCodec
    extend self

    # `protocol:` and `authority_line:` are `H2::HeadCodec.synth_request`'s, passed through:
    # the RFC 9220 extended CONNECT marker line, and a `Host:` line written even beside an
    # explicit `host` field (the projection of a request about to be SENT).
    def synth_request(fields : Array({String, String}), authority : String,
                      trailers : Array(String)? = nil, *, protocol : String? = nil,
                      authority_line : Bool = false) : Bytes
      head = H2::HeadCodec.synth_request(fields, authority, trailers, protocol: protocol,
        authority_line: authority_line)
      rewrite_version(head, request: true)
    end

    def synth_response(fields : Array({String, String}), trailers : Array(String)? = nil) : Bytes
      rewrite_version(H2::HeadCodec.synth_response(fields, trailers), request: false)
    end

    private def rewrite_version(head : Bytes, *, request : Bool) : Bytes
      text = String.new(head)
      cut = text.index("\r\n") || raise ArgumentError.new("missing head terminator")
      line = text[0, cut]
      if request
        raise ArgumentError.new("unexpected request version") unless line.ends_with?(" HTTP/2")
        line = line[0...-7] + " HTTP/3"
      else
        raise ArgumentError.new("unexpected response version") unless line.starts_with?("HTTP/2 ")
        line = "HTTP/3 " + line[7..]
      end
      (line + text[cut..]).to_slice
    end
  end
end
