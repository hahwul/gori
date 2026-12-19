require "./h2/head_codec"
require "./upstream"
require "../interceptor"
require "../url"

# The Sandbox's judgement of one request given as a FIELD SECTION — HTTP/2's HPACK fields
# and HTTP/3's QPACK fields are the same type, and the same question. One home, so the two
# transports cannot come to disagree about which URL a stream names (`H2::StreamGate`'s
# sandbox slice and `H3::Exchange` are the callers; HTTP/1's twin is
# `ClientConn#sandbox_refused?`, which judges a request LINE).
module Gori::Proxy::FieldSandbox
  extend self

  # The URL test a field-section sandbox gate makes, and the only place a stream's own
  # `:authority` and the connection's host are reconciled. Returns the blocked request's
  # `{scheme, host, target}` — a caller's log line names them — or nil when the
  # sandbox allows it.
  #
  # ## Why two URLs are tested, not one
  #
  # h1 inside a tunnel tests `scheme://<CONNECT host><target>`: `resolve_forward`
  # short-circuits on the pinned host, so the name in the request and the socket's
  # destination cannot disagree. On h2 they can. RFC 9113 §9.1.1 lets a client REUSE one
  # connection for any origin the certificate covers, so a single relay carries streams whose
  # `:authority` is not the CONNECT host — which is exactly why the head pipeline already
  # scopes rules and holds on the stream's own authority (`h2/head_rewrite.cr`). HTTP/3 has
  # the same rule (RFC 9114 §3.3) and the same two names.
  #
  # For a blocking gate, choosing one of the two names is choosing which half to leak. Take a
  # scope of `https://acme.test/*` — a URL rule, so `sandbox_blocks_host?` lets EVERY host
  # past the CONNECT gate and every per-request decision is this one:
  #
  #   * authority only would pass a stream claiming `:authority: acme.test` on a connection
  #     to `evil.test`, i.e. the request goes to a host the scope never allowed.
  #   * connection host only would pass a coalesced stream to `evil.test` riding an
  #     `acme.test` connection, because the URL it tested was the connection's, not the
  #     request's.
  #
  # So both are tested and either refusal is a refusal. "The two differ" is host OR port: a
  # stream claiming `:authority: acme.test:443` on a tunnel CONNECTed to `acme.test:8443` still
  # goes to 8443, and a port-scoped exclude on 8443 has to see that. On an ordinary connection
  # the two are equal and the second test is skipped, so the common path costs one evaluation.
  def blocked_url(interceptor : Gori::Interceptor, fields : Array(H2::HPACK::Field), scheme : String,
                  conn_host : String, conn_port : Int32) : {String, String, String}?
    # `scheme` is the transport's, never the peer's `:scheme` (see `H2::StreamGate#initialize`).
    host_header = fields.find { |field| field.name.compare("host", case_insensitive: true) == 0 }.try(&.value)
    authority = H2::HeadCodec.pseudo_of(fields, ":authority") || host_header || conn_host
    host, port = Upstream.split_host_port(authority, conn_port)
    # `:path` reduced to its origin form BEFORE either test, because `Url.request_url` returns
    # an ABSOLUTE-form target VERBATIM — so a peer that spells `:path` as a full URL picks the
    # string this gate evaluates, and both tests below then read the authority IT chose instead
    # of either name gori knows. A stream on a connection to `evil.test` carrying
    # `:path: https://acme.test/x` was allowed through by an `include string "https://acme.test/"`
    # (and an `exclude` naming a port stopped matching, since `Interceptor#port_excluded?` skips
    # an absolute-form target as already-authoritative). §8.3.1 wants a path-absolute here, but
    # nothing rejects the other spelling and gori relays the head untouched, so the GATE is what
    # has to be anchored. h1 cannot reach this: `resolve_forward`/`pinned_origin_head` rewrite an
    # absolute-form request line to origin-form before `gate_target` is taken — see the second
    # bullet of `pinned_origin_head`, which is this same finding on the other protocol. The wire
    # bytes are untouched (P7); only the url the decision is made on changes.
    target = Gori::Url.origin_path(H2::HeadCodec.pseudo_of(fields, ":path") || "/")
    # Nothing rejects a `:path` with no leading slash either (`admin`, `?x`), and the URL the
    # scope tests is the host with the target appended, so `admin` read as the host
    # `api.example.comadmin`. Anchored for the gate URL only; the wire keeps the peer's bytes.
    target = "/#{target}" unless target.starts_with?('/') || target == "*"
    blocked = interceptor.sandbox_blocks?(scheme, host, target, port) ||
              ((host != conn_host || port != conn_port) && interceptor.sandbox_blocks?(scheme, conn_host, target, conn_port))
    blocked ? {scheme, host, target} : nil
  end

  # Whether a request's fields name no single authority the gate can judge: a duplicate
  # pseudo-header, a duplicate `host`, or an `:authority` and a `host` that disagree.
  def malformed?(fields : Array(H2::HPACK::Field), conn_port : Int32) : Bool
    named = authorities(fields)
    return true unless named
    authority, host = named
    scheme = H2::HeadCodec.pseudo_of(fields, ":scheme") || "https"
    authority_key = authority.try { |value| authority_key(value, scheme, conn_port) }
    host_key = host.try { |value| authority_key(value, scheme, conn_port) }
    return true if (authority && authority_key.nil?) || (host && host_key.nil?)
    !!(authority && host && authority_key != host_key)
  end

  private def authorities(fields : Array(H2::HPACK::Field)) : {String?, String?}?
    pseudo_names = Set(String).new
    authority = nil.as(String?)
    host = nil.as(String?)
    fields.each do |field|
      if field.name.starts_with?(':')
        return nil if pseudo_names.includes?(field.name)
        pseudo_names << field.name
        authority = field.value if field.name == ":authority"
      elsif field.name.compare("host", case_insensitive: true) == 0
        return nil if host
        host = field.value
      end
    end
    {authority, host}
  end

  private def authority_key(value : String, scheme : String, conn_port : Int32) : {String, Int32}?
    authority = value.strip
    return nil if authority.empty?
    parts = authority_parts(authority, default_port(scheme, conn_port))
    return nil unless parts
    host, port = parts
    return nil if host.empty?
    {host.downcase, port}
  end

  private def default_port(scheme : String, conn_port : Int32) : Int32
    if scheme.compare("http", case_insensitive: true) == 0
      80
    elsif scheme.compare("https", case_insensitive: true) == 0
      443
    else
      conn_port
    end
  end

  private def authority_parts(authority : String, default_port : Int32) : {String, Int32}?
    if authority.starts_with?('[')
      closing = authority.index(']')
      return nil unless closing
      host = authority[1...closing]
      suffix = authority[(closing + 1)..]
      return {host, default_port} if suffix.empty?
      return nil unless suffix.starts_with?(':')
      port = port_of(suffix[1..])
      return nil unless port
      {host, port}
    else
      colon_count = authority.count(':')
      return {authority, default_port} if colon_count == 0
      # URI authorities must bracket IPv6 literals; an unbracketed colon run cannot
      # unambiguously say whether its tail is an address or an explicit port.
      return nil if colon_count != 1
      split = authority.index!(':')
      host = authority[0...split]
      port = port_of(authority[(split + 1)..])
      return nil unless port
      {host, port}
    end
  end

  private def port_of(value : String) : Int32?
    return nil if value.empty? || !value.each_char.all?(&.ascii_number?)
    port = value.to_i?
    port if port && port > 0 && port <= 65_535
  end
end
