# The h2 sandbox: the BLOCKING gate in front of one direction's writer, and the refused-stream
# set that keeps a refusal in force for the rest of the connection — reopens
# `Gori::Proxy::H2::StreamGate` (see `proxy/h2/stream_gate.cr` for the class, its state, and the
# `*_locked` lock invariant every method here is bound by).
#
# Everything in this file FAILS CLOSED, which is what separates it from the intercept hold in the
# same class: where the hold gives up and forwards (`fail_open`, `release_all`, the #123 reaper,
# `MAX_DEFERRED_BYTES`), a gate that can no longer tell which streams must not reach the far end
# ends the connection instead of guessing. The class header's "Three things about it are NOT the
# intercept hold's shape" is the long version. Do not symmetrize the two.
class Gori::Proxy::H2::StreamGate
  # Ceiling on the refused-stream set (see `@refused`). The set is the only thing standing
  # between a refused request's later DATA and the origin, so past the ceiling the CONNECTION
  # goes — not the memory bound, and not the guarantee. Generous on purpose: it is per
  # connection and only refusals count, so reaching it means thousands of refused streams on
  # one connection, i.e. a client that has ignored thousands of RST_STREAMs.
  MAX_REFUSED_STREAMS           = 4096
  SANDBOX_PROTOCOL_ERROR_REASON = "h2 sandbox: malformed request headers (missing :method, duplicate pseudo-header or conflicting authority)"
  SANDBOX_OVERSIZED_REASON      = "h2 sandbox: the request's decoded header list is past the " \
                                  "#{Codec::Http1::MAX_HEAD_BYTES // 1024} KiB h1 head limit, so its URL cannot be judged"

  # The URL test both refusal gates below make, and the only place the stream's own
  # `:authority` and the connection's host are reconciled. Returns the blocked request's
  # `{scheme, host, target}` — the promise gate needs them for its log line — or nil when the
  # sandbox allows it.
  #
  # ## Why two URLs are tested, not one
  #
  # h1 inside a tunnel tests `scheme://<CONNECT host><target>`: `resolve_forward`
  # short-circuits on the pinned host, so the name in the request and the socket's
  # destination cannot disagree. On h2 they can. RFC 9113 §9.1.1 lets a client REUSE one
  # connection for any origin the certificate covers, so a single relay carries streams whose
  # `:authority` is not the CONNECT host — which is exactly why the head pipeline already
  # scopes rules and holds on the stream's own authority (`head_rewrite.cr`).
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
  private def sandbox_blocked_url(block : HeadRewrite::Block) : {String, String, String}?
    fields = block.fields
    scheme = @scheme # the transport's, never the peer's `:scheme` (see `StreamGate#initialize`)
    host_header = fields.find { |field| field.name.compare("host", case_insensitive: true) == 0 }.try(&.value)
    authority = HeadCodec.pseudo_of(fields, ":authority") || host_header || @host
    host, port = Upstream.split_host_port(authority, @port)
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
    target = Gori::Url.origin_path(HeadCodec.pseudo_of(fields, ":path") || "/")
    # Nothing rejects a `:path` with no leading slash either (`admin`, `?x`), and the URL the
    # scope tests is the host with the target appended, so `admin` read as the host
    # `api.example.comadmin`. Anchored for the gate URL only; the wire keeps the peer's bytes.
    target = "/#{target}" unless target.starts_with?('/') || target == "*"
    blocked = @interceptor.sandbox_blocks?(scheme, host, target, port) ||
              ((host != @host || port != @port) && @interceptor.sandbox_blocks?(scheme, @host, target, @port))
    blocked ? {scheme, host, target} : nil
  end

  # The hard containment gate, per stream (#492 step 4). True when this head was REFUSED —
  # its frames are then accounted for and nothing is ever written for the stream again. Which
  # URL(s) it tests, and why there are two, is `sandbox_blocked_url` above.
  #
  # `opener` is `defer?`'s answer to "does this block open the stream", from stream state. A
  # missing `:method` leaves `block.head` nil, the shape trailers have, so `head` alone let a
  # methodless opening HEADERS (and its DATA) through untested. Such a request is malformed
  # (RFC 9113 §8.3.1) and has no URL to test, so it is refused the way a malformed one is.
  private def sandbox_refuses_locked(block : HeadRewrite::Block, opener : Bool) : Bool
    return false unless @ordered             # a response exists only for a request already allowed
    return false unless block.head || opener # trailers carry no request URL to test
    return false unless @interceptor.sandbox_enabled?
    if reason = sandbox_unjudgeable_reason(block)
      refuse_locked(block, reason, PROTOCOL_ERROR)
      return true
    end
    return false unless sandbox_blocked_url(block)
    refuse_locked(block)
    true
  end

  # Why the sandbox refuses the request head a hold releases, or nil: the judgement
  # `sandbox_refuses_locked` made before the hold was about the head as it arrived, under the
  # scope as it was then.
  private def held_sandbox_refusal(block : HeadRewrite::Block) : String?
    return nil unless @ordered && @interceptor.sandbox_enabled?
    sandbox_unjudgeable_reason(block) || (sandbox_blocked_url(block) ? SANDBOX_REASON : nil)
  end

  # Why this request head has no URL the sandbox can judge, or nil when it has one. A head past
  # the h1 head limit is given no `head` (`HeadRewrite#finish`) for a different reason than a
  # methodless one, and the flow is told which.
  private def sandbox_unjudgeable_reason(block : HeadRewrite::Block) : String?
    if block.head.nil?
      HeadCodec.h1_head_too_large?(block.fields) ? SANDBOX_OVERSIZED_REASON : SANDBOX_PROTOCOL_ERROR_REASON
    elsif sandbox_request_malformed?(block.fields)
      SANDBOX_PROTOCOL_ERROR_REASON
    end
  end

  private def sandbox_request_malformed?(fields : Array(HPACK::Field)) : Bool
    authorities = sandbox_authorities(fields)
    return true unless authorities
    authority, host = authorities
    scheme = HeadCodec.pseudo_of(fields, ":scheme") || "https"
    authority_key = authority.try { |value| sandbox_authority_key(value, scheme) }
    host_key = host.try { |value| sandbox_authority_key(value, scheme) }
    return true if (authority && authority_key.nil?) || (host && host_key.nil?)
    !!(authority && host && authority_key != host_key)
  end

  private def sandbox_authorities(fields : Array(HPACK::Field)) : {String?, String?}?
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

  private def sandbox_authority_key(value : String, scheme : String) : {String, Int32}?
    authority = value.strip
    return nil if authority.empty?
    default_port = sandbox_default_port(scheme)
    parts = sandbox_authority_parts(authority, default_port)
    return nil unless parts
    host, port = parts
    return nil if host.empty?
    {host.downcase, port}
  end

  private def sandbox_default_port(scheme : String) : Int32
    if scheme.compare("http", case_insensitive: true) == 0
      80
    elsif scheme.compare("https", case_insensitive: true) == 0
      443
    else
      @port
    end
  end

  private def sandbox_authority_parts(authority : String, default_port : Int32) : {String, Int32}?
    if authority.starts_with?('[')
      closing = authority.index(']')
      return nil unless closing
      host = authority[1...closing]
      suffix = authority[(closing + 1)..]
      return {host, default_port} if suffix.empty?
      return nil unless suffix.starts_with?(':')
      port = sandbox_port(suffix[1..])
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
      port = sandbox_port(authority[(split + 1)..])
      return nil unless port
      {host, port}
    end
  end

  private def sandbox_port(value : String) : Int32?
    return nil if value.empty? || !value.each_char.all?(&.ascii_number?)
    port = value.to_i?
    port if port && port > 0 && port <= 65_535
  end

  # The same containment gate for a request the ORIGIN invented (RFC 9113 §8.4 server push).
  #
  # `sandbox_refuses_locked` cannot reach it: PUSH_PROMISE arrives on the RESPONSE leg, where
  # `@ordered` is false, and `HeadRewrite#head_text` returns nil for it (rules are correctly
  # never run over a promised head), so `block.head` is nil too. A promised request therefore
  # walked past a gate that refuses the identical authority on a real request, and
  # `Assembler#handle_push_promise` projected it into History as an ordinary row — a flow the
  # origin authored, indistinguishable from one the client made, inside the evidence the
  # operator came to read. "Hard containment" is what the sandbox advertises.
  #
  # Refusing a promise means three things, and they are the client's own §8.4 disposition:
  #   * the PUSH_PROMISE never reaches the client (suppressed, hence `@heads.latch` — the
  #     third route into the §6.2.1 HPACK asymmetry, exactly as `refuse_locked` describes);
  #   * RST_STREAM(CANCEL) goes to the ORIGIN on the PROMISED id, which is how a client
  #     declines a push, so the origin stops before it sends the pushed response;
  #   * the promised id joins `@refused` on THIS leg, so a pushed response already in flight
  #     is swallowed rather than written to a client that never learned the stream exists.
  #
  # Both URLs are tested for the reason `sandbox_blocked_url` gives: the promised
  # `:authority` may be any origin the certificate covers (§9.1.1), which is the whole point
  # of the finding — an origin that names `evil.test` in a promise.
  private def push_refuses_locked(block : HeadRewrite::Block) : Bool
    return false if @ordered # promises are server-initiated; the request leg never sees one
    return false unless block.first.frame_type == Frame::Type::PushPromise
    return false unless @interceptor.sandbox_enabled?
    promised = promised_stream_id(block)
    return false if promised == 0 || promised.odd? # §5.1.1 — the assembler rejects these too
    blocked = sandbox_blocked_url(block)
    return false unless blocked
    scheme, host, target = blocked
    ::Log.warn do
      "h2 in: refused a server PUSH_PROMISE for #{scheme}://#{host}#{target} (promised " \
      "stream #{promised}, promised on stream #{block.stream_id}) — the sandbox does not " \
      "allow that URL, and a promise is the origin's request, not the client's"
    end
    @heads.latch(block)
    project(block)
    @assembler.drop_stream(promised, SANDBOX_REASON)
    remember_refused(promised)
    @deferred_cross << {promised, CANCEL}
    true
  end

  # The promised stream id out of a PUSH_PROMISE's carried-over prefix (R + 31 bits), which
  # `HeadRewrite#split_block` preserved verbatim for exactly this frame type. 0 when the
  # prefix is not there — a malformed promise the caller then leaves alone.
  private def promised_stream_id(block : HeadRewrite::Block) : UInt32
    prefix = block.prefix
    return 0_u32 if prefix.size < 4
    IO::ByteFormat::BigEndian.decode(UInt32, prefix) & 0x7fffffff_u32
  end

  # Refuse one stream. The head never goes on the wire, so it is fed to the assembler for the
  # PROJECTION ONLY — `write` is what logs a frame, and P7 logs what gori actually wrote — and
  # the flow is finalized with h1's own sandbox reason, so a blocked attempt stays visible in
  # History exactly as `ClientConn#record_blocked_request` keeps it (P4/P7).
  #
  # Then RST_STREAM(CANCEL) to the CLIENT only. The origin never saw this stream open, and
  # RST_STREAM on an idle stream is itself a connection error (§6.4), so telling it would take
  # down every other stream on the connection — the same per-leg reasoning `drop_locked`
  # spells out. The client leg belongs to the peer gate, hence the cross list.
  #
  # h1 answers a blocked request with `403 + X-Gori-Sandbox: blocked`, and h2 deliberately
  # does not, for the reason step 3 rejected a synthesized 502: encoding a response head into
  # the client-bound direction makes gori a SECOND producer of HPACK-bearing frames there,
  # correct only while dynamic-table insertion stays off. A refusal is the last place to spend
  # that, since it would be spent on every out-of-scope subresource of every page.
  private def refuse_locked(block : HeadRewrite::Block, reason : String = SANDBOX_REASON,
                            reset_code : UInt32 = CANCEL) : Nil
    @heads.latch(block) # suppressing a block desyncs HPACK exactly as reordering one does
    project(block)
    @assembler.drop_stream(block.stream_id, reason)
    remember_refused(block.stream_id)
    @deferred_cross << {block.stream_id, reset_code}
  end

  # Past the ceiling the connection goes. Everywhere else in this file an overflow fails OPEN
  # (`fail_open`, `close`, the #123 reaper) because the thing being lost is a human's chance
  # to look at a message. Here it is the record of which streams must never reach the origin,
  # and a blocking gate that has forgotten what it blocked is not a gate.
  private def remember_refused(stream_id : UInt32) : Nil
    @refused << stream_id
    return if @refused.size <= MAX_REFUSED_STREAMS
    ::Log.warn do
      "h2 #{@direction}: over #{MAX_REFUSED_STREAMS} streams refused on one connection " \
      "(sandbox or intercept drop) — closing it, because gori can no longer keep track of " \
      "which streams must not reach the far end"
    end
    raise Gori::Error.new("h2: refused-stream ceiling reached")
  end

  # `HeadRewrite::Deferrer`. A header block this direction could not read.
  #
  # With the sandbox OFF this is a no-op and the frames go out verbatim — step 2's behaviour
  # and P7's, since the raw log is the truth and the peer is entitled to gori's honest relay
  # of what it received. With the sandbox ON the same forward is a hole: an unreadable head
  # has no URL to scope-test, so it would be the one request shape that walks past a blocking
  # gate, and it is the shape most likely to be hostile. Both causes (§6.1 padding, §4.3
  # HPACK) are CONNECTION errors by spec, so the far end would end the connection over this
  # block anyway — gori doing it first costs nothing and is the only answer that does not
  # guess. Response-direction blocks are left alone: they bypass no request gate.
  def undecodable(stream_id : UInt32) : Nil
    return unless @ordered && @interceptor.sandbox_enabled?
    ::Log.warn do
      "h2 out: stream #{stream_id} carries a header block gori cannot decode (RFC 9113 " \
      "§6.1/§4.3) — the sandbox is on and an unreadable head has no URL to scope-test, " \
      "so the connection is closed rather than forwarded unexamined"
    end
    raise Gori::Error.new("h2 sandbox: undecodable header block on stream #{stream_id}")
  end
end
