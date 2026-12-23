# Match&Replace BODY rules on HTTP/2 (#1628) — reopens `Gori::Proxy::H2::StreamGate` (see
# `proxy/h2/stream_gate.cr` for the class, its state and the `*_locked` lock invariant every
# method here is bound by).
#
# ## Why a body rewrite is a flow-control problem, and how this answers it
#
# The relay is transparent: DATA goes forward as it arrived and both flow-control windows stay
# end to end, the receiver's WINDOW_UPDATEs crediting the sender for bytes it actually sent.
# Buffering a body and sending a different one breaks that both ways. A shrunk body leaves the
# sender charged for bytes nobody will ever credit, so its window drains for good; a grown one
# overruns what the receiver advertised, which is FLOW_CONTROL_ERROR.
#
# So for a stream a body rule could apply to, gori stops relaying its DATA and becomes the
# sender itself:
#
#   * **Stream level, the stream is terminated at gori.** Every DATA byte that arrives is
#     credited back to the sender by a WINDOW_UPDATE gori writes (on arrival while the body is
#     buffering, once forwarded after it spilled). Toward the receiver gori spends that
#     stream's own window, opened at the receiver's SETTINGS_INITIAL_WINDOW_SIZE and topped up
#     by the receiver's WINDOW_UPDATEs, which stop here instead of reaching the sender.
#   * **Connection level, the window is shared** with every passthrough stream, so it cannot be
#     terminated. It is kept as a DEBT instead: every byte gori writes on an owned stream is a
#     byte the receiver will credit, and that credit is gori's, not the sender's. The receiver's
#     connection WINDOW_UPDATEs pay the debt first (`credit_locked`) and only the rest is
#     forwarded. Until it is paid the sender believes it has `debt` more window than the
#     receiver gave, so passthrough DATA that would overrun the receiver waits here (`deliver`)
#     instead of earning a FLOW_CONTROL_ERROR. gori never writes past the receiver's window, so
#     the debt is bounded by that window, and the queue by the window the sender believes in.
#
# Nothing here exists unless a body or stub rule (`stub.cr`) matched the CONNECT host when the
# relay was built (`Relay#gates`, the same once-per-connection question the old HTTP/1.1
# downgrade asked), so a connection no such rule can touch keeps exactly the frame path it had: no buffer, no
# window arithmetic, no WINDOW_UPDATE detour through the opposite gate.
#
# ## The head, and content-length
#
# A head that declares `content-length` is held (a Slot, the hold machinery's own) until the
# body is in and the rules have run, then goes out with the length the body actually has. In
# the request direction that holds later stream OPENS behind it (rule 1 in the class comment);
# streams already open keep moving, and a body that STALLS for `HOLD_WAIT_DEADLINE`, or that is
# still arriving that long after its head became the one a later open waits on, gives the wait
# up (#1658). A held response head blocks no other stream, so it waits however long its body
# takes. A response with no declared length goes out at once and only the DATA waits. Either way a body no rule changed goes out as the peer's own DATA frames.
#
# A REQUEST with no declared length is never buffered. Nothing on the wire tells a finite
# upload from a full-duplex stream (Connect, ndjson, a hand-rolled RPC) whose client waits for
# the reply before it ends the request, and buffering that one to END_STREAM deadlocks it.
#
# ## Unary gRPC (#1637)
#
# Native gRPC is the exception, because its body says where a message ends: a 5-byte prefix
# (flag, big-endian length) in front of each. Either direction is owned for ONE message: the
# stream is given up (`spill_locked`) the moment it is anything else — compressed, a second
# message, or a whole message whose end (END_STREAM, or a response's trailers) has not come
# `GRPC_END_GRACE` after it. A streaming call that waits for the reply to its first message
# costs that grace once per direction, never a deadlock. A unary one has the rules run over
# its payload and the prefix re-framed around what they made (`run_grpc_rule`).
class Gori::Proxy::H2::StreamGate
  # RFC 9113 §6.9.2: what a receiver allows before any SETTINGS or WINDOW_UPDATE of its own,
  # connection and stream alike.
  DEFAULT_WINDOW = 65_535_i64

  # The body-rule buffering ceiling, shared with HTTP/1.1 so one rule costs the same on both
  # transports. A declared length over it is never buffered; an undeclared body that grows past
  # it spills and goes through unmodified (`spill_locked`).
  MAX_RULE_BODY = Proxy::ClientConn::MAX_REWRITE_BODY

  # What one direction may hold in rule buffers at once, across its streams. Each stream is
  # credited on arrival so it can finish, which means the per-stream ceiling alone would let a
  # hundred concurrent streams hold a hundred times it (P6). The stream whose DATA would cross
  # this spills instead.
  MAX_RULE_BUFFERED = MAX_RULE_BODY
  # What keeping one empty DATA frame is charged against it (`Flow.cost`).
  EMPTY_DATA_COST = 1024

  # One leg's receiver, as gori the sender sees it — plus the receiver frames that arrived on
  # THIS gate's pump for the PEER to account (`heard`). Built only on a body-rule connection.
  private class Flow
    # The receiver's connection window as this leg has spent it: every DATA `write` puts on
    # the wire comes off it, every connection WINDOW_UPDATE from the receiver goes on.
    property window = DEFAULT_WINDOW
    # The receiver's SETTINGS_INITIAL_WINDOW_SIZE, which each owned stream's window opens at.
    property initial = DEFAULT_WINDOW
    # Connection credit the receiver owes GORI for bytes it wrote on owned streams.
    property debt = 0_i64
    # Passthrough frames waiting for the connection window, in order, and how many each stream
    # has in there (a later frame on the same stream must not overtake one).
    getter waiting = [] of {Frame::Header, Assembler::HeadBlock?}
    getter waiting_on = Hash(UInt32, Int32).new(0)
    getter owned = {} of UInt32 => Owned
    # Stream-level credit owed to the sender, flushed beside `@swallowed`.
    getter refunds = Hash(UInt32, Int32).new(0)
    getter heard = [] of Frame::Header
    # Stream credit the receiver granted before gori owned the stream — a client widening its
    # window right after the request, before any response — forwarded at the time, and owed to
    # the stream's window once gori becomes its sender. Response direction only; taken by the
    # response head, dropped at RST_STREAM (either side's) and at the end of the response, and
    # capped at `Assembler::MAX_LIVE_STREAMS` entries by evicting the lowest stream id: an entry
    # a late WINDOW_UPDATE leaves behind is never read again, and ids only grow, so the lowest
    # is the stalest — refusing new entries instead would bring back the stall it exists for.
    getter pre_credit = Hash(UInt32, Int64).new(0_i64)
    # Streams whose response head has passed and whose response has not ended: credit for them
    # is not "before ownership", so it is not recorded.
    getter headed = Set(UInt32).new
    # Bytes held in rule buffers across this direction's streams (`MAX_RULE_BUFFERED`): every
    # byte its sender was credited for before gori wrote it, arriving or waiting in `sends`.
    property buffered = 0_i64
    # DATA bytes in `waiting`, and the credit every owned stream still owes the sender for DATA
    # waiting in its `sends` (`Owned#owed`, summed): the sender's bytes that are charged to its
    # connection window and not yet written. `check_overrun_locked` bounds the two together.
    property waiting_bytes = 0_i64
    property owed = 0_i64
    # What the frames this direction keeps cost beside the DATA bytes counted above, as
    # `check_kept_locked` last measured it plus every frame kept since.
    property kept = 0_i64

    # Nothing is subtracted as frames leave: `check_kept_locked` measures again before it acts.
    def keep(f : Frame::Header) : Nil
      @kept += Flow.cost(f)
    end

    # A DATA frame that carries nothing and ends nothing is a flood long before small ones are a
    # chatty body, so it costs more than the memory it takes.
    def self.cost(f : Frame::Header) : Int64
      return Frame::HELD_OVERHEAD.to_i64 + f.payload.size unless f.frame_type == Frame::Type::Data
      (f.payload.empty? && !f.end_stream? ? EMPTY_DATA_COST : Frame::HELD_OVERHEAD).to_i64
    end

    # Frames still buffering for a rule, and frames parked behind a window or a body.
    def measure : {Int64, Int64}
      buffering = 0_i64
      parked = waiting.sum(0_i64) { |(f, _)| Flow.cost(f) }
      owned.each_value do |own|
        buffering += own.arrived.sum(0_i64) { |f| Flow.cost(f) }
        parked += own.sends.sum(0_i64) { |(f, _)| Flow.cost(f) }
        parked += own.after.sum(0_i64) { |(f, _)| Flow.cost(f) }
      end
      {buffering, parked}
    end
  end

  # What a sender may have parked here beyond what the receiver let it send, before it is taken
  # to have ignored flow control. The accounting is exact for a conformant sender; this only
  # keeps a model gap from ending a connection that did nothing wrong.
  OVERRUN_SLACK = DEFAULT_WINDOW

  # One stream whose DATA this gate sends itself.
  private class Owned
    getter stream_id : UInt32
    getter host : String
    getter? request : Bool
    # The head as the rules read it, kept for the rule's record (#1589).
    getter head : Bytes?
    getter? declares_length : Bool
    property window : Int64
    # The sender's window on this stream as it sees it: what it may still send gori. It opens
    # where `window` does, drops as DATA arrives and grows with each refund.
    property sender : Int64
    # The held head, while one is held. nil once it went out, or when it was never held.
    property slot : Slot?
    # DATA as it arrived, while the body is buffering.
    getter arrived = [] of Frame::Header
    property size = 0
    property? spilled = false
    property? complete = false
    property? head_out = false
    # Native gRPC, owned for one unary message (see the file comment).
    getter? grpc : Bool
    # When a gRPC body became one whole message whose end has not arrived (`GRPC_END_GRACE`).
    property whole_since : Time::Instant?
    # Its message's prefix once all five bytes are in (`grpc_prefix`), read from `arrived` once.
    property grpc_head : {UInt8, Int64}?
    # When a held head started waiting for its body (`expire_owned_heads_locked`).
    property held_since : Time::Instant?
    # When that held head became the one a later stream open waits on (`start_wall_locked`).
    property blocked_since : Time::Instant?
    # DATA to send, each with the credit its sending returns to the sender (0 when that credit
    # was already returned on arrival, which keeps it in `Flow#buffered` until written).
    getter sends = [] of {Frame::Header, Int32}
    # The credits in `sends`: what gori will still return the sender as it writes them.
    property owed = 0_i64
    # Trailers, written once `sends` has drained.
    getter after = [] of {Frame::Header, Assembler::HeadBlock?}
    # The DOM hooks' hold on this response, and whether a body rule wants it too (`page_hook.cr`).
    getter page : PageHook::Page?
    getter? rule : Bool
    # The page as the client would have got it without the hooks, for the projection. nil unless
    # `sends` carries a hooked one in its place. `ends` is whether its DATA ended the stream.
    property record : Array({Frame::Header, Assembler::HeadBlock?})?
    property? ends = false

    def initialize(@stream_id, @host, @request, @head, @declares_length, @window, @grpc, *,
                   @page = nil, @rule = true)
      @sender = @window
    end

    # Whether its head waits for its body: a length to keep true, or a page's head to edit.
    def waits? : Bool
      declares_length? || !page.nil?
    end

    # What its body is buffered for, as a flow that ends early says it.
    def purpose : String
      page ? "the DOM hooks" : "a Match&Replace body rule"
    end
  end

  # The stream this head opens, as one this gate will send itself, or nil to relay it as ever:
  # a body rule could apply to it, or it is a page the DOM hooks took (`page_hook.cr`).
  private def plan_body(block : HeadRewrite::Block, pre_credit : Int64, held : Bool) : Owned?
    fc = @flow
    head = block.head
    return nil unless fc && head && block.first.frame_type == Frame::Type::Headers
    page = response_page(block, head, held)
    return nil if block.first.end_stream?
    host = @heads.host_of(block)
    grpc = grpc?(block.fields)
    rule = rule_owns?(block, head, host, grpc)
    return nil unless rule || page
    Owned.new(block.stream_id, host, @ordered, head, !declared_body_length(block.fields).nil?,
      fc.initial + pre_credit, grpc, page: page, rule: rule)
  end

  # Whether a body rule could apply to this body. Same questions h1 asks before buffering
  # (`ClientConn#rewrite_request_body?`, `#buffer_response_body?`), on the stream's own host.
  private def rule_owns?(block : HeadRewrite::Block, head : Bytes, host : String, grpc : Bool) : Bool
    rw = @body_rewriter
    return false unless rw && body_rule_for?(rw, block.fields, host, block.stream_id)
    return false if (!grpc && left_streaming?(block)) || unbufferable?(block, head)
    !(@ordered && unholdable_request?(block, declared_body_length(block.fields), grpc))
  end

  # A request whose head this gate cannot hold for its body. With no declared length it may be
  # full duplex (see the file comment) — unless it is gRPC, which is owned for one message only;
  # with `expect: 100-continue` the client sends no body until the origin answers a head gori
  # would be holding, so it waits out its own timeout.
  private def unholdable_request?(block : HeadRewrite::Block, len : Int32?, grpc : Bool) : Bool
    if len.nil?
      return false if grpc
      skip_body(block.stream_id, "it declares no content-length, so it may be a stream whose " \
                                 "client waits for the reply before ending it")
      return true
    end
    expect = HeadCodec.pseudo_of(block.fields, "expect").try(&.downcase)
    return false unless expect == "100-continue"
    skip_body(block.stream_id, "it asks for 100-continue, which the origin can only answer once it has the head")
    true
  end

  private def body_rule_for?(rw : Proxy::HeadRewriter, fields : Array(HPACK::Field), host : String,
                             stream_id : UInt32) : Bool
    if @ordered
      # An extended CONNECT (RFC 8441) carries a tunnel, not an entity.
      HeadCodec.pseudo_of(fields, ":method") != "CONNECT" && rw.rewrites_request_body_for_host?(host)
    else
      status = HeadCodec.pseudo_of(fields, ":status").try(&.to_i?)
      # An interim 1xx is not the message, and the answer to a CONNECT opens the tunnel: its
      # 200 declares no length and never ends while the socket lives. A request the assembler
      # is not tracking (past `Assembler::MAX_LIVE_STREAMS`) may be that CONNECT, so it is
      # not owned either.
      !(status && status < 200) && rw.rewrites_response_body_for_host?(host) &&
        !@assembler.request_ref(stream_id).try(&.method).in?(nil, "CONNECT")
    end
  end

  # A body h1 would not buffer for a rule either: compressed, or a declared length over the
  # ceiling — or one gori cannot read.
  private def unbufferable?(block : HeadRewrite::Block, head : Bytes) : Bool
    if Codec::ContentDecode.content_encoded?(head)
      skip_body(block.stream_id, "it arrived compressed and gori never decompresses on the wire path")
      return true
    end
    len = declared_body_length(block.fields)
    # Two lengths, or one that is not a number: malformed (RFC 9113 §8.1.1), and gori does not
    # get to pick the one it believes. It goes out as it arrived (P7).
    return block.fields.any? { |f| f.name == "content-length" } if len.nil?
    return false unless len > MAX_RULE_BODY
    skip_body(block.stream_id, "it declares #{len} bytes, over the #{MAX_RULE_BODY}-byte ceiling gori buffers a body to rewrite")
    true
  end

  # Whether a body rule's head waits for its body: it declares the length the rewrite must keep
  # true, and no intercept hold owns the stream (that one runs the rule itself).
  private def waits_for_body?(own : Owned?, held : Held?) : Bool
    !held && !!own.try(&.waits?)
  end

  # A held stream's body, once the hold has buffered it whole, with the body rule run over it
  # first — h1's order (`ClientConn#handle_held_request`), so the operator sees and forwards
  # the rewrite. The hold sends it as an edit's body (`write_rebuilt`), within the windows the
  # SENDER was given, so a rewrite that grows past what the receiver is sure to allow is not
  # applied: the receiver's stream window is the request's initial one, and for a response
  # only what the sender itself was granted is known.
  private def rule_held_body_locked(slot : Slot) : Bytes
    body = body_of(slot)
    own = slot.rule
    rw = @body_rewriter
    return body unless own && rw && !body.empty?
    rewritten, hits = run_body_rule(rw, own, body)
    return body if rewritten == body
    room = own.request? ? @flow.try(&.initial) || DEFAULT_WINDOW : body.size.to_i64
    if rewritten.size > body.size && rewritten.size > room
      skip_body(own.stream_id, "it was held at intercept, and the rewrite would have grown it past the #{room}-byte window its receiver is known to allow")
      return body
    end
    note_rewrite(own, slot, hits, body, rewritten)
    slot.rebuilt = rewritten
  end

  # The body rules over one owned body, their hits settled. An empty body runs no rule, as on
  # h1 (`ClientConn#apply_body_rewrite`): a `^` pattern would otherwise invent one for every
  # bodiless message.
  private def run_body_rule(rw : Proxy::HeadRewriter, own : Owned, body : Bytes) : {Bytes, Array(Store::RuleRef)}
    return run_grpc_rule(rw, own, body) if own.grpc?
    apply_body_rules(rw, own, body)
  end

  private def apply_body_rules(rw : Proxy::HeadRewriter, own : Owned, body : Bytes) : {Bytes, Array(Store::RuleRef)}
    hits = [] of Store::RuleRef
    rewritten = if body.empty?
                  body
                elsif own.request?
                  rw.rewrite_request_body(body, own.host, hits)
                else
                  rw.rewrite_response_body(body, own.host, hits)
                end
    rw.settle_hits(hits, 0, body, rewritten) { |b| b }
    {rewritten, hits}
  end

  # A rewrite the rules made: recorded on the flow, and a held head's `content-length` made
  # to describe the new body.
  private def note_rewrite(own : Owned, slot : Slot?, hits : Array(Store::RuleRef), body : Bytes,
                           rewritten : Bytes) : Nil
    @assembler.note_body_rewrite(own.stream_id, own.request?, hits, own.head, body)
    if slot && (pending = slot.pending)
      slot.decided = @heads.reencode(pending, with_length(pending.fields, rewritten.size))
      unverbatim_after_locked(slot)
    end
  end

  # One unary gRPC body: the rules run over its message's payload, never the prefix, and the
  # prefix is re-framed around what they made. Anything but one whole plain message goes out as
  # it arrived, and the flow says why.
  private def run_grpc_rule(rw : Proxy::HeadRewriter, own : Owned, body : Bytes) : {Bytes, Array(Store::RuleRef)}
    return {body, [] of Store::RuleRef} if body.empty?
    prefix = grpc_prefix(body)
    why = grpc_breach(prefix, body.size)
    why ||= "it ended partway through its gRPC message" unless prefix.try(&.[1]) == body.size
    if why
      skip_body(own.stream_id, why)
      return {body, [] of Store::RuleRef}
    end
    payload = body[5..]
    rewritten, hits = apply_body_rules(rw, own, payload)
    {rewritten == payload ? body : Grpc.frame(false, rewritten), hits}
  end

  # How long a whole gRPC message waits for the end of its stream before the stream is taken
  # for a streaming call and given up. A unary peer sends the end with the message — the same
  # frame, or the trailers right behind it — so this is only ever spent by a call that streams.
  GRPC_END_GRACE = 100.milliseconds

  # A gRPC message's 5-byte prefix: {flag, bytes the message spans with it}, or nil before all
  # five are in.
  private def grpc_prefix(bytes : Bytes) : {UInt8, Int64}?
    return nil if bytes.size < 5
    {bytes[0], 5_i64 + IO::ByteFormat::BigEndian.decode(UInt32, bytes[1, 4])}
  end

  # Why a gRPC body `size` bytes long so far cannot be one unary message, or nil while it can.
  private def grpc_breach(prefix : {UInt8, Int64}?, size : Int32) : String?
    flag, span = prefix || return nil
    return "its gRPC message arrived compressed and gori never decompresses on the wire path" if flag & 0x01 != 0
    return "its gRPC frame flag is 0x#{flag.to_s(16)}, not a plain message" if flag != 0
    "it carries more than one gRPC message, so it is a streaming call" if size > span
  end

  # Native gRPC — not gRPC-Web, whose outcome rides in the body as a frame of its own.
  private def grpc?(fields : Array(HPACK::Field)) : Bool
    type = HeadCodec.pseudo_of(fields, "content-type")
    Grpc.grpc?(type) && !Grpc.web?(type)
  end

  # SSE and streaming gRPC never end on a schedule gori can wait for: a body rule leaves them
  # streaming, as h1 leaves SSE, and the flow says the rule did not run. A bidirectional gRPC
  # call would wait forever for an END_STREAM its client only sends after reading the reply, so
  # native gRPC is owned one message at a time instead (`grpc_progress_locked`).
  #
  # NDJSON and a mixed-replace push can say they end (#1901): with a declared length either is a
  # document, owned and rewritten like any other body, which is what h1 does with one that is
  # not chunked. gRPC-Web and Connect stay here whatever they declare, because each message
  # carries a length prefix and nothing on this path re-frames it the way `run_grpc_rule` does
  # for native gRPC. SSE stays too, as it does on h1 under any framing.
  private def left_streaming?(block : HeadRewrite::Block) : Bool
    type = HeadCodec.pseudo_of(block.fields, "content-type")
    return false unless MediaType.message_stream?(type)
    plain = MediaType.ndjson?(type) || MediaType.mixed_replace?(type)
    return false if plain && declared_body_length(block.fields)
    skip_body(block.stream_id, "it is a message stream (#{MediaType.essence(type)}), which gori leaves streaming")
    true
  end

  private def skip_body(stream_id : UInt32, why : String) : Nil
    @assembler.note_advisory(stream_id,
      "Match&Replace was NOT applied to this #{@ordered ? "request" : "response"} body: #{why}. " \
      "It went through unmodified")
  end

  # The response head ends the window in which a stream's credit is "before ownership", owned
  # or not — which is also what keeps `pre_credit` from growing past the streams in flight.
  private def take_pre_credit(block : HeadRewrite::Block) : Int64
    fc = @flow
    return 0_i64 unless fc && !@ordered && block.head
    status = HeadCodec.pseudo_of(block.fields, ":status").try(&.to_i?)
    return 0_i64 if status && status < 200
    fc.headed << block.stream_id unless block.first.end_stream?
    fc.pre_credit.delete(block.stream_id) || 0_i64
  end

  # `write`'s bookkeeping on a body-rule connection: the receiver's connection window, and the
  # end of a response — END_STREAM or a reset, whoever sent it — for `pre_credit`.
  private def note_written(fc : Flow, frame : Frame::Header) : Nil
    data = frame.frame_type == Frame::Type::Data
    fc.window -= frame.payload.size if data
    return if @ordered
    reset = frame.frame_type == Frame::Type::RstStream
    return unless reset || (frame.end_stream? && (data || frame.frame_type == Frame::Type::Headers))
    forget_response(fc, frame.stream_id)
  end

  private def forget_response(fc : Flow, stream_id : UInt32) : Nil
    fc.pre_credit.delete(stream_id) unless fc.pre_credit.empty?
    fc.headed.delete(stream_id) unless fc.headed.empty?
  end

  # Take a stream on, after `defer?` has decided whether its head waits. A REQUEST head that
  # waits for a declared length gets `HOLD_WAIT_DEADLINE` as a stall bound (`held_since`), and
  # as a wall once a later open waits on it (`start_wall_locked`). A held response head blocks
  # no other stream, so it waits for its body however slowly the body comes, as on h1. Only a
  # page held for the DOM hooks with no declared length is bounded, since it may never end.
  private def adopt_locked(own : Owned?, slot : Slot?) : Nil
    fc = @flow
    return unless own && fc
    own.slot = slot
    own.head_out = slot.nil?
    fc.owned[own.stream_id] = own
    return unless slot && (@ordered ? own.declares_length? : !own.declares_length?)
    own.held_since = Time.instant
    arm_stall_timer
  end

  # Whether this gate's stall timer is running (`arm_stall_timer`).
  @stall_timer = false

  # One timer per gate, not per held head: it sleeps until the earliest held head could have
  # stalled, or a whole gRPC message's grace runs out, checks, and stops once neither is left.
  # Only a body-rule connection with a request head held for its declared length, or a gRPC
  # message waiting for its end, ever starts it (P6).
  private def arm_stall_timer : Nil
    return if @stall_timer
    @stall_timer = true
    spawn do
      while wait = @mutex.synchronize { next_stall_check }
        sleep wait
        begin
          run_cross(@mutex.synchronize { @closed ? NO_CROSS : (expire_owned_heads_locked; take_deferred_cross(NO_CROSS)) })
        rescue
          # A release that writes to a leg already dead raises here, on a spawned fiber with no
          # caller to unwind to; `arm_wait_deadline` guards its own the same way.
        end
        refund_swallowed
      end
    end
  end

  # How long until the earliest held request head could be late, or nil (stopping the timer)
  # when none is held.
  private def next_stall_check : Time::Span?
    fc = @flow
    earliest = nil.as(Time::Instant?)
    unless @closed || fc.nil?
      fc.owned.each_value do |own|
        due = due_at(own)
        earliest = due if due && (earliest.nil? || due < earliest)
      end
    end
    unless earliest
      @stall_timer = false
      return nil
    end
    {earliest - Time.instant, 1.millisecond}.max
  end

  # When a held request head is next late: its stall deadline, or its wall while a later open
  # waits on it. Both are `hold_wait_deadline`, the buffering intercept hold's own wall, so one
  # slow upload costs the streams behind it what a held one does — and a wall, started after
  # the timer last slept, is never due before the stall deadline it slept to.
  private def due_at(own : Owned) : Time::Instant?
    ended = own.whole_since.try { |t| t + GRPC_END_GRACE }
    since = own.held_since
    return ended unless since && own.slot
    blocked = own.blocked_since
    due = {since, blocked && blocking?(own) ? blocked : since}.min + hold_wait_deadline
    ended ? {due, ended}.min : due
  end

  # `@opens` changed: the head first in line starts its wall if a later open now waits on it, and
  # forgets it if none does. Only the first can be the one they wait on — a wall run behind
  # another hold would spill a body without moving anything.
  private def start_wall_locked : Nil
    fc = @flow
    return unless fc && (id = @opens.first?) && (own = fc.owned[id]?) && own.held_since
    own.blocked_since = blocking?(own) ? (own.blocked_since || Time.instant) : nil
  end

  # Whether this held head is first in line with a later stream open waiting on it.
  private def blocking?(own : Owned) : Bool
    @opens.size > 1 && @opens.first? == own.stream_id
  end

  # A held request head whose body has STALLED — no DATA for the deadline — or has kept a later
  # open waiting on it that long goes out as it arrived and its body follows unmodified: a
  # declared length says how big the body is, not when it will be in. Run on every frame and by
  # the stall timer, beside `check_waiting_locked`'s identical question.
  private def expire_owned_heads_locked : Nil
    fc = @flow
    return unless fc && !fc.owned.empty?
    now = Time.instant
    return unless fc.owned.each_value.any? { |own| due?(own, now) }
    secs = hold_wait_deadline.total_seconds.round(1)
    fc.owned.values.each do |own|
      next unless due?(own, now)
      if (whole = own.whole_since) && now - whole >= GRPC_END_GRACE
        spill_locked(fc, own, "its stream had not ended #{GRPC_END_GRACE.total_milliseconds.to_i} ms after one whole gRPC message, so it may be a streaming call")
        next
      end
      if own.page
        spill_locked(fc, own, "it had not ended after #{secs} s")
        next
      end
      why = late?(own, now) ? "stopped arriving for #{secs} s while later requests waited behind it" : "was still arriving #{secs} s after a later request began waiting on it"
      spill_locked(fc, own, "its body #{why}, so its head went out with the length it declared")
    end
  end

  private def due?(own : Owned, now : Time::Instant) : Bool
    due = due_at(own)
    !due.nil? && now >= due
  end

  # A header block on a stream this gate has frames waiting for: trailers behind an owned body,
  # or behind passthrough DATA still waiting for the window. It waits with them, re-encoded —
  # later blocks will reach the peer ahead of it, which is the reordering `HeadRewrite#engage`
  # exists for.
  private def follow_body_locked(block : HeadRewrite::Block) : Bool
    fc = @flow
    return false unless fc
    if own = fc.owned[block.stream_id]?
      block = @heads.engage(block)
      return unsendable_locked(block, false) if block.unsendable
      last = block.frames.size - 1
      block.frames.each_with_index do |f, i|
        fc.keep(f)
        own.after << {f, i == last ? block.pre : nil}
      end
      if block.first.end_stream?
        own.spilled? ? (own.complete = true) : finish_owned_locked(fc, own)
        pump_owned_locked(fc, own)
      end
      return true
    end
    return false unless fc.waiting_on.has_key?(block.stream_id)
    block = @heads.engage(block)
    return unsendable_locked(block, false) if block.unsendable
    last = block.frames.size - 1
    block.frames.each_with_index { |f, i| queue_waiting(fc, f, i == last ? block.pre : nil) }
    true
  end

  # DATA and RST_STREAM on an owned stream, and RST_STREAM on one with DATA waiting. true when
  # handled here.
  private def own_frame_locked(f : Frame::Header, *, project_reset : Bool = true) : Bool
    fc = @flow
    return false unless fc
    if own = fc.owned[f.stream_id]?
      if f.frame_type == Frame::Type::Data
        own_data_locked(fc, own, f)
        return true
      elsif f.frame_type == Frame::Type::RstStream
        @deferred_cross.concat(abandon_owned_locked(fc, own, f, project_reset: project_reset))
        return true
      end
    elsif f.frame_type == Frame::Type::RstStream && drop_waiting_locked(fc, f.stream_id)
      write(f, nil, project: project_reset)
      return true
    end
    false
  end

  # The stream is gone; its DATA waiting for the connection window would only spend the
  # receiver's window on a closed stream. The sender was charged for it all the same, so it is
  # owed back. false when nothing of the stream was waiting.
  private def drop_waiting_locked(fc : Flow, stream_id : UInt32) : Bool
    return false unless fc.waiting_on.delete(stream_id)
    fc.waiting.reject! do |(w, _)|
      next false unless w.stream_id == stream_id
      if w.frame_type == Frame::Type::Data
        @swallowed += w.payload.size
        fc.waiting_bytes -= w.payload.size
      end
      true
    end
    true
  end

  private def own_data_locked(fc : Flow, own : Owned, f : Frame::Header) : Nil
    own.sender -= f.payload.size
    fc.keep(f)
    if own.spilled?
      own.sends << {f, f.payload.size}
      own.owed += f.payload.size
      fc.owed += f.payload.size
      own.complete = true if f.end_stream?
      pump_owned_locked(fc, own)
      return
    end
    own.arrived << f
    own.size += f.payload.size
    fc.buffered += f.payload.size
    # A body still arriving has not stalled, but a page of no declared length may arrive for ever.
    own.held_since = Time.instant if own.held_since && own.declares_length?
    refund_locked(fc, own, f.payload.size, f.end_stream?)
    # A PADDED frame carries bytes only `Assembler#data_block` knows how to strip, so the body
    # is one gori will not rewrite — the same call `note_body_frame` makes for a hold.
    # An empty frame adds no pressure even while a spill is queued above the budget (#1906).
    if f.padded?
      spill_locked(fc, own, "a DATA frame arrived padded")
    elsif own.size > MAX_RULE_BODY
      spill_locked(fc, own, "it ran past the #{MAX_RULE_BODY}-byte ceiling gori buffers a body to rewrite")
    elsif f.payload.size > 0 && fc.buffered > MAX_RULE_BUFFERED
      spill_locked(fc, own, "the bodies buffered on this connection passed #{MAX_RULE_BUFFERED} bytes")
    elsif f.end_stream?
      finish_owned_locked(fc, own)
      pump_owned_locked(fc, own)
    elsif own.grpc?
      grpc_progress_locked(fc, own)
    end
  end

  # A gRPC body still arriving: given up the moment it cannot be one unary message, and given
  # `GRPC_END_GRACE` to end once it is one whole message.
  private def grpc_progress_locked(fc : Flow, own : Owned) : Nil
    prefix = own.grpc_head ||= arrived_prefix(own)
    if why = grpc_breach(prefix, own.size)
      spill_locked(fc, own, why)
    elsif prefix.try(&.[1]) == own.size && own.whole_since.nil?
      own.whole_since = Time.instant
      arm_grace_check
    end
  end

  # The first five bytes of the body, gathered across however many frames carried them.
  private def arrived_prefix(own : Owned) : {UInt8, Int64}?
    return nil if own.size < 5
    head = Bytes.new(5)
    at = 0
    own.arrived.each do |f|
      n = Math.min(f.payload.size, 5 - at)
      f.payload[0, n].copy_to(head + at)
      break if (at += n) == 5
    end
    grpc_prefix(head)
  end

  # The stall timer re-reads its deadline only when it wakes, and it may be asleep until a held
  # upload's `hold_wait_deadline`, so a grace started under it gets a check of its own.
  private def arm_grace_check : Nil
    return arm_stall_timer unless @stall_timer
    spawn do
      sleep GRPC_END_GRACE
      begin
        run_cross(@mutex.synchronize { @closed ? NO_CROSS : (expire_owned_heads_locked; take_deferred_cross(NO_CROSS)) })
      rescue
        # a release that writes to a leg already dead; see `arm_stall_timer`
      end
      refund_swallowed
    end
  end

  # Give the buffer up: what arrived goes out as it arrived, and the rest follows as it comes.
  private def spill_locked(fc : Flow, own : Owned, why : String) : Nil
    own.held_since = nil
    own.whole_since = nil
    own.blocked_since = nil
    own.page.try(&.give_up(why))
    skip_body(own.stream_id, why) if own.rule?
    own.spilled = true
    own.complete = true if own.arrived.last?.try(&.end_stream?)
    own.arrived.each { |f| own.sends << {f, 0} }
    own.arrived.clear
    if slot = own.slot
      # The held head goes as it arrived, with the length it declared, which is now true.
      slot.ready = true
      @deferred_cross.concat(drain_locked)
    else
      pump_owned_locked(fc, own)
    end
  end

  # The body is in: run the rules, and queue what goes out — the peer's own frames when nothing
  # changed (P7), re-framed DATA when something did, with the held head's length made true.
  private def finish_owned_locked(fc : Flow, own : Owned) : Nil
    own.complete = true
    # Done arriving: it may still wait behind a lower stream, but it has not stalled.
    own.held_since = nil
    own.whole_since = nil
    entity = entity_of(own)
    rw = @body_rewriter
    rewritten, hits = rw && own.rule? ? run_body_rule(rw, own, entity) : {entity, [] of Store::RuleRef}
    if rewritten == entity
      own.arrived.each { |f| own.sends << {f, 0} }
    else
      # False when trailers end the message: the flag stays on whatever ended it.
      ends = own.arrived.last?.try(&.end_stream?) || false
      data_frames(own.stream_id, rewritten, ends).each { |f| own.sends << {f, 0} }
      fc.buffered += rewritten.size - entity.size
      note_rewrite(own, own.slot, hits, entity, rewritten)
    end
    hook_page_locked(fc, own, rewritten)
    own.arrived.clear
    if slot = own.slot
      slot.ready = true
      @deferred_cross.concat(drain_locked)
    end
  end

  # The body as it arrived so far, in one piece.
  private def entity_of(own : Owned) : Bytes
    entity = Bytes.new(own.size)
    at = 0
    own.arrived.each do |f|
      f.payload.copy_to(entity + at)
      at += f.payload.size
    end
    entity
  end

  private def late?(own : Owned, now : Time::Instant) : Bool
    since = own.held_since
    !own.slot.nil? && !since.nil? && now - since >= hold_wait_deadline
  end

  private def with_length(fields : Array(HPACK::Field), size : Int32) : Array(HPACK::Field)
    fields.map { |f| f.name == "content-length" ? HPACK::Field.new(f.name, size.to_s) : f }
  end

  # `release_locked` just wrote an owned stream's held head. A head that left before its body
  # was in — the slot failed open behind another stream's overflow — declared a length a rewrite
  # could no longer keep true, so that body goes through unmodified.
  private def release_owned_locked(slot : Slot) : Nil
    fc = @flow
    return unless fc
    own = fc.owned[slot.stream_id]?
    return unless own && own.slot.same?(slot)
    own.slot = nil
    own.head_out = true
    feed_record_locked(own)
    if !own.complete? && !own.spilled? && own.waits?
      spill_locked(fc, own, "its head had to go out before the body was in, so the length it declared could not change")
    else
      pump_owned_locked(fc, own)
    end
  end

  # Send what the windows allow of one owned stream. Re-framed DATA splits to fit; the peer's
  # own frames do too unless padded, since a padded frame cannot be cut.
  private def pump_owned_locked(fc : Flow, own : Owned) : Nil
    # A release inside the caller can already have finished this stream.
    return unless own.head_out? && fc.owned[own.stream_id]?.same?(own)
    while entry = own.sends.first?
      f, credit = entry
      size = f.payload.size
      room = Math.min(fc.window, own.window)
      if size > 0 && size > room
        break if f.padded? || room <= 0
        piece = room.to_i32
        # A credit owed is the frame's size, so each piece returns its own share of it.
        own.sends[0] = {Frame::Header.new(f.type, f.flags, f.stream_id, f.payload[piece..]), Math.max(credit - piece, 0)}
        f = Frame::Header.new(f.type, 0_u8, f.stream_id, f.payload[0, piece])
        credit = Math.min(credit, piece)
      else
        own.sends.shift
      end
      # A hooked page's record already fed the projection and the extract rules (`feed_record_locked`).
      write(f, nil, observe: own.record.nil?, project: own.record.nil?)
      own.window -= f.payload.size
      fc.debt += f.payload.size
      fc.buffered -= f.payload.size if credit == 0
      own.owed -= credit
      fc.owed -= credit
      refund_locked(fc, own, credit, f.end_stream?) if credit > 0
    end
    return unless own.sends.empty? && own.complete?
    end_record_locked(own)
    own.after.each { |(f, pre)| write(f, pre) }
    fc.owned.delete(own.stream_id)
  end

  # Credit the sender for `n` bytes this gate took off it. Not on the stream for the frame that
  # ended it: the sender is done with that window.
  private def refund_locked(fc : Flow, own : Owned, n : Int32, last : Bool) : Nil
    @swallowed += n
    return if last || n <= 0
    fc.refunds[own.stream_id] += n
    own.sender += n
  end

  # The sender reset an owned stream. Its unsent credit is owed back; the RST reaches the far
  # end only if the far end has the stream open.
  private def abandon_owned_locked(fc : Flow, own : Owned, rst : Frame::Header, *, project_reset : Bool) : Array(CrossRst)
    if slot = own.slot
      remove(slot)
      if slot.pending
        project_held(slot)
        @assembler.drop_stream(own.stream_id, "stream reset by the peer while its body was buffered for #{own.purpose}")
      end
      forget_owned(fc, own)
      write(rst, nil, project: project_reset) unless @ordered
      return drain_locked
    end
    forget_owned(fc, own)
    write(rst, nil, project: project_reset)
    NO_CROSS
  end

  private def forget_owned(fc : Flow, own : Owned) : Nil
    own.sends.each do |(f, credit)|
      credit > 0 ? (@swallowed += credit) : (fc.buffered -= f.payload.size)
    end
    fc.buffered -= own.arrived.sum(&.payload.size)
    fc.owed -= own.owed
    own.arrived.clear
    fc.owned.delete(own.stream_id)
  end

  # Forward one frame, or queue it behind the connection window. Only DATA waits: a body-rule
  # connection's sender may believe it has the receiver's debt to gori as window too.
  private def deliver(f : Frame::Header, pre : Assembler::HeadBlock?) : Nil
    fc = @flow
    if fc && f.frame_type == Frame::Type::Data &&
       (fc.waiting_on.has_key?(f.stream_id) || !fc.waiting.empty? || f.payload.size > fc.window)
      queue_waiting(fc, f, pre)
    else
      write(f, pre)
    end
  end

  private def queue_waiting(fc : Flow, f : Frame::Header, pre : Assembler::HeadBlock?) : Nil
    fc.keep(f)
    fc.waiting << {f, pre}
    fc.waiting_on[f.stream_id] += 1
    fc.waiting_bytes += f.payload.size if f.frame_type == Frame::Type::Data
  end

  # A sender that ignores flow control would have every DATA frame parked here, since nothing on
  # this path blocks the way TCP backpressure blocks the plain relay. Asked once per arriving
  # DATA frame, after it was delivered, owned or parked. The sender's connection window, as gori
  # keeps it, is the receiver's window plus the receiver's debt to gori less what is parked
  # (`Flow`), and a conformant sender never takes it below zero. Past that (and `OVERRUN_SLACK`)
  # it is the sender's FLOW_CONTROL_ERROR (RFC 9113 §6.9.1), and the connection ends the way
  # `remember_refused` ends it: raised to `pump_gated`, which closes the gate. Nothing parked is
  # written.
  private def check_overrun_locked(frame : Frame::Header) : Nil
    fc = @flow
    return unless fc && frame.frame_type == Frame::Type::Data
    parked = fc.waiting_bytes + fc.owed
    allowed = fc.window + fc.debt + OVERRUN_SLACK
    return if parked <= allowed
    ::Log.warn do
      "h2 #{@direction}: the sender has #{parked} bytes of DATA parked past the #{allowed - OVERRUN_SLACK} " \
      "its receiver allowed (RFC 9113 §6.9.1 FLOW_CONTROL_ERROR) — closing the connection"
    end
    raise Gori::Error.new("h2: flow-control window exceeded by the sender")
  end

  # Every ceiling above counts DATA octets, so empty DATA frames and repeated trailer blocks
  # cost a sender nothing. Their own cost has the same ceiling: past it the arriving body is
  # given up like one that grew too long. A queue no window update is draining ends the
  # connection, even though the sender may have kept to its windows: a receiver that stopped
  # reading leaves nothing else to bound it, and that takes 262,144 parked frames, or 16,384 empty
  # ones.
  private def check_kept_locked(frame : Frame::Header) : Nil
    fc = @flow
    return unless fc && fc.kept > MAX_RULE_BUFFERED
    buffering, parked = fc.measure
    if parked > MAX_RULE_BUFFERED
      ::Log.warn { "h2 #{@direction}: the frames parked on this connection passed #{MAX_RULE_BUFFERED} bytes — closing the connection" }
      raise Gori::Error.new("h2: too many frames parked on one connection")
    end
    # Measured again only after another sixteenth has arrived, so a full buffer is not walked
    # once per frame.
    fc.kept = Math.min(buffering + parked, (MAX_RULE_BUFFERED - MAX_RULE_BUFFERED // 16).to_i64)
    return unless buffering + parked > MAX_RULE_BUFFERED
    own = fc.owned[frame.stream_id]?
    return unless own && !own.spilled? && !own.complete?
    spill_locked(fc, own, "the DATA frames buffered on this connection passed the number gori keeps")
  end

  private def pump_all_locked(fc : Flow) : Nil
    while entry = fc.waiting.first?
      f, pre = entry
      break if f.frame_type == Frame::Type::Data && f.payload.size > fc.window
      fc.waiting.shift
      fc.waiting_bytes -= f.payload.size if f.frame_type == Frame::Type::Data
      left = fc.waiting_on[f.stream_id] - 1
      left > 0 ? (fc.waiting_on[f.stream_id] = left) : fc.waiting_on.delete(f.stream_id)
      write(f, pre)
    end
    fc.owned.values.each { |own| pump_owned_locked(fc, own) }
  end

  # A frame from the far end that the PEER gate's accounting needs: every WINDOW_UPDATE (held
  # back here — the peer decides what of it the sender gets), and SETTINGS and RST_STREAM
  # (forwarded as ever, and told). true = withheld.
  private def heard_locked(fc : Flow, f : Frame::Header) : Bool
    case f.frame_type
    when Frame::Type::WindowUpdate
      fc.heard << f
      true
    when Frame::Type::Settings
      fc.heard << f unless f.ack?
      false
    when Frame::Type::RstStream
      fc.heard << f
      false
    else
      false
    end
  end

  # Hand what `heard_locked` collected to the peer, outside this gate's lock, and forward what
  # the peer gives back. Paired with `accept` like `run_cross` and `refund_swallowed`.
  private def run_flow : Nil
    fc = @flow
    return unless fc
    heard = @mutex.synchronize do
      next nil if fc.heard.empty?
      taken = fc.heard.dup
      fc.heard.clear
      taken
    end
    return unless heard
    peer = @peer
    heard.each do |f|
      fwd = f.frame_type == Frame::Type::WindowUpdate ? f : nil
      if peer
        fwd = peer.account(f)
        peer.refund_swallowed
      end
      forward_heard(fwd) if fwd
    end
  end

  # A WINDOW_UPDATE for a stream this gate holds the head of is parked behind it only in the
  # REQUEST direction, where the far end has not seen the stream open (RFC 9113 §5.1: idle).
  # In the response direction the stream is open on both legs, the update widens the OTHER
  # direction's sending, and parking it behind a response head held for its body would
  # deadlock a full-duplex exchange whose origin finishes the response only after the request.
  private def forward_heard(f : Frame::Header) : Nil
    @mutex.synchronize do
      next if @closed || @refused.includes?(f.stream_id) || @stubbed.includes?(f.stream_id)
      if @ordered && f.stream_id != 0 && (slot = @slots[f.stream_id]?)
        park(slot, f, nil)
      else
        write(f, nil)
      end
    end
  rescue
    # this leg is gone; nobody is left to credit
  end

  # One receiver frame the opposite gate heard, against this gate's sends. Returns the
  # WINDOW_UPDATE to forward to the sender, or nil.
  protected def account(f : Frame::Header) : Frame::Header?
    @mutex.synchronize do
      fc = @flow
      next (f.frame_type == Frame::Type::WindowUpdate ? f : nil) unless fc && !@closed
      case f.frame_type
      when Frame::Type::WindowUpdate then credit_locked(fc, f)
      when Frame::Type::Settings     then settings_locked(fc, f)
      when Frame::Type::RstStream
        forget_response(fc, f.stream_id) unless @ordered
        fc.owned[f.stream_id]?.try { |own| reset_owned_locked(fc, own) }
      end
    end
  rescue
    # A send this credit released hit this gate's dead leg. Nothing is forwarded for it: the
    # leg that would have used the credit is gone. Raising here would end the CALLER's pump.
    nil
  end

  private def credit_locked(fc : Flow, f : Frame::Header) : Frame::Header?
    # A malformed or zero increment is the sender's to raise a PROTOCOL_ERROR about.
    return f unless f.payload.size == 4
    n = (IO::ByteFormat::BigEndian.decode(UInt32, f.payload) & 0x7fff_ffff_u32).to_i64
    return f if n == 0
    if f.stream_id == 0
      fc.window += n
      kept = Math.min(n, fc.debt)
      fc.debt -= kept
      pump_all_locked(fc)
      return f if kept == 0
      return nil if kept == n
      window_update(0_u32, (n - kept).to_i32)
    elsif own = fc.owned[f.stream_id]?
      own.window += n
      pump_owned_locked(fc, own)
      # Refunds keep a sender going only once it has a window to send in. One opened at zero
      # (SETTINGS_INITIAL_WINDOW_SIZE 0, credit granted only after the head) gets this credit —
      # but not while frames it sent wait in `sends`: their refunds are its window already.
      return nil if own.sender + own.owed > 0
      own.sender += n
      f
    else
      note_pre_credit(fc, f.stream_id, n) unless @ordered
      f
    end
  end

  private def note_pre_credit(fc : Flow, stream_id : UInt32, n : Int64) : Nil
    return if fc.headed.includes?(stream_id)
    if fc.pre_credit.size >= Assembler::MAX_LIVE_STREAMS && !fc.pre_credit.has_key?(stream_id)
      fc.pre_credit.delete(fc.pre_credit.keys.min)
    end
    fc.pre_credit[stream_id] += n
  end

  # SETTINGS_INITIAL_WINDOW_SIZE (0x4) moves every open stream's window by the change
  # (RFC 9113 §6.9.2), owned ones included. Nil: the frame was already forwarded.
  private def settings_locked(fc : Flow, f : Frame::Header) : Frame::Header?
    at = 0
    while at + 6 <= f.payload.size
      id = IO::ByteFormat::BigEndian.decode(UInt16, f.payload[at, 2])
      if id == 0x4
        value = IO::ByteFormat::BigEndian.decode(UInt32, f.payload[at + 2, 4]).to_i64
        delta = value - fc.initial
        fc.initial = value
        fc.owned.each_value do |own|
          own.window += delta
          own.sender += delta
        end
      end
      at += 6
    end
    pump_all_locked(fc)
    nil
  end

  # The receiver reset an owned stream: stop sending on it.
  private def reset_owned_locked(fc : Flow, own : Owned) : Frame::Header?
    forget_owned(fc, own)
    if slot = own.slot
      remove(slot)
      slot.pending.try { |b| project(b) }
      @assembler.drop_stream(own.stream_id, "stream reset by the peer while its body was buffered for #{own.purpose}")
    end
    nil
  end

  private def window_update(stream_id : UInt32, increment : Int32) : Frame::Header
    payload = Bytes.new(4)
    IO::ByteFormat::BigEndian.encode(increment.to_u32 & 0x7fff_ffff_u32, payload)
    Frame::Header.new(Frame::Type::WindowUpdate.value, 0_u8, stream_id, payload)
  end
end
