require "./frame"
require "./hpack"
require "./head_codec"
require "./assembler"
require "../head_rewriter"
require "../page_hook"
require "../../alt_svc"
require "../../dictionary_transport"
require "../upstream"

module Gori::Proxy::H2
  # One direction's head-rewrite pipeline: buffer a header block, decode it, run the
  # Match&Replace rules over its h1-equivalent text, re-encode, re-frame (#492 step 2).
  #
  # ## Why the forward happens after the rewrite here, and only here
  #
  # `Relay#pump` forwards every frame BEFORE capturing it so a slow writer never delays the
  # peer (P6). Rewriting inverts that for header blocks: nothing can be written until
  # END_HEADERS, the decode, the rules and the re-encode have all happened. That inversion
  # costs nothing, for two reasons that hold only for header blocks:
  #
  #   1. RFC 9113 §6.2/§6.10 — a HEADERS without END_HEADERS may be followed ONLY by
  #      CONTINUATION frames for the same stream. Nothing else is queued behind the buffer,
  #      so there is no head-of-line blocking to create.
  #   2. An h2 receiver cannot act on a partial header block; END_HEADERS is when it could
  #      have started anyway. Holding fragments until then delays the peer by zero.
  #
  # DATA keeps the forward-first path untouched. A Match&Replace body rule is where that trade
  # actually gets made, per stream (`StreamGate`'s `body_rule.cr`, #1628).
  #
  # ## The one-way latch, and why "re-encode only the heads a rule changed" is unsound
  #
  # HPACK is stateful and per-direction (RFC 7541 §2.2). When the original encoder emits a
  # literal WITH incremental indexing (§6.2.1) it inserts that entry into its own table and
  # the peer's decoder inserts it too — the two stay equal because both act on the same
  # representation. `HPACK::Encoder` with `indexing: false` emits literals WITHOUT indexing,
  # so re-encoding a block drops those inserts on the peer's side while the original
  # encoder's table has already grown. Its next block indexes entry 62 and the peer resolves
  # a different header, silently, or one out of range and the connection dies.
  #
  # That breaks on the FIRST re-encoded head, with indexing off, without this encoder ever
  # emitting a dynamic index. So mixing is not a compression trade, it is a correctness bug,
  # and the invariant is:
  #
  #   once a direction re-encodes one header block, it re-encodes EVERY subsequent header
  #   block in that direction for the rest of the connection — trailers and PUSH_PROMISE
  #   included — and never goes back.
  #
  # The latch engages lazily, on the first head a rule actually changes, so a connection no
  # rule touches stays byte-exact and pays no compression loss. It is one-way for the mirror
  # of the reason above: while we re-encode, the original encoder keeps inserting on its own
  # table and we keep dropping those inserts, so returning to passthrough would forward
  # indices the peer never received.
  #
  # Dynamic-table insertion stays OFF (`Encoder`'s default). Turning it on needs more than
  # this latch — a direction that engaged mid-connection has an empty encoder table where
  # the peer's decoder holds entries from before the switch — and is not part of this step.
  class HeadRewrite
    # Split a re-encoded block at SETTINGS_MAX_FRAME_SIZE's initial value, which is also
    # the floor every endpoint must advertise at or above (RFC 9113 §6.5.2). Every
    # conformant peer accepts a frame this size, so the relay never has to read the peer's
    # SETTINGS to re-frame a head — and nothing in the relay parses SETTINGS today
    # (`Assembler#feed` returns at `stream_id == 0`).
    MAX_FRAME_PAYLOAD = 16384

    # Room left in the first frame of every block gori encodes for the size updates it may owe the
    # far decoder when the block is written (`lead`): two updates (`owe` keeps the smallest and the
    # last), each at most 4 bytes, since the decoder refuses a table over 1 MiB (`HPACK::Decoder`).
    LEAD_RESERVE = 8

    # Why a stream carrying an `unsendable` block was reset.
    OVERSIZED_REASON = "a header block on this stream decoded to more than " \
                       "#{Codec::Http1::MAX_HEAD_BYTES // 1024} KiB of header list, the h1 head limit, " \
                       "and this direction re-encodes every head, so gori would have had to write all of " \
                       "it out as literals; the stream was reset instead"

    # One complete header block, rules already applied, on its way out. `frames`/`pre` are
    # what the relay forwards when nothing holds it back.
    #
    # The rest exists for the intercept gate (#492 step 3), which needs more than the frames:
    # `head` is the h1 text a human edits, `fields` is what an edit is re-parsed against, and
    # `first`/`prefix` are what re-framing the result needs. `head` is nil for a block that is
    # not a message head — trailers, PUSH_PROMISE, or a block that could not be decoded — and
    # those are exactly the blocks that are never rule-applied and never held.
    #
    # `size_update` is the smallest and the last of the peer's leading §6.3 table size updates
    # (nil when there were none). It rides the peer's own frames, and is owed to the far decoder
    # once the block stops going out as it arrived (`owe`). `seq` is the block's place in this
    # direction's arrival order, which is the order owed updates apply in.
    #
    # `unsendable` marks a block on an ENGAGED direction whose decoded list is past the h1 head
    # limit — engaged when it arrived, or later by `engage`/`reencode`: it has no frames, and the
    # deferrer must refuse its stream (`StreamGate#defer?`, `StreamGate#unsendable_locked`).
    record Block,
      frames : Array(Frame::Header),
      pre : Assembler::HeadBlock,
      fields : Array(HPACK::Field),
      head : Bytes?,
      first : Frame::Header,
      prefix : Bytes,
      request : Bool,
      size_update : {Int32, Int32}? = nil,
      seq : Int64 = 0_i64,
      unsendable : Bool = false do
      def stream_id : UInt32
        first.stream_id
      end
    end

    # Consulted with every complete header block before it is forwarded. `defer?` returning
    # true means the callee has taken ownership of the block's frames — `HeadRewrite` then
    # yields nothing for it and the callee is responsible for writing them later. Only the
    # intercept gate implements this; with no deferrer wired in the pipeline is step 2's.
    module Deferrer
      abstract def defer?(block : Block) : Bool

      # Called instead of `defer?` for a block this direction could not read at all —
      # malformed padding (RFC 9113 §6.1) or a HPACK decoding failure (§4.3). Both are
      # CONNECTION errors by spec, so the peer's own error handling ends the connection
      # anyway; the frames are forwarded verbatim either way (P7 — the raw log is the truth).
      #
      # The hook exists because #492 step 4 put a BLOCKING gate on this pipeline, and a head
      # that cannot be decoded is a head whose URL cannot be scope-tested. Without it the
      # sandbox would fail OPEN on exactly the input most likely to be hostile.
      abstract def undecodable(stream_id : UInt32) : Nil

      # The DOM hooks' hold on the page request under `head`, the client's own, before anything
      # is built from it. nil when the hooks do not take it.
      def page(stream_id : UInt32, head : Bytes, authority : String?) : PageHook::Page?
      end

      # Whether `page` could take anything now. Asked of every request (P6).
      def pages? : Bool
        false
      end
    end

    # Set by `StreamGate` when intercept is wired in. Deliberately a property rather than a
    # constructor argument: the gate needs a live `HeadRewrite` to construct itself around.
    property deferrer : Deferrer?

    # `body_rules` says this connection runs the gates' rule path (`Relay#gates`), so a body or
    # short-circuit rule is no longer a seam it cannot reach.
    def initialize(@direction : String, @rewriter : Proxy::HeadRewriter?,
                   @assembler : Assembler, @host : String, @body_rules : Bool = false)
      @encoder = HPACK::Encoder.new
      @engaged = false
      @warned = false
      @warned_unfaithful = false
      @warned_alt_svc = false
      @warned_dictionary = false
      @warned_coalesced = false
      @warned_live_rule = false
      @buf = [] of Frame::Header
      @block_bytes = 0
      @block_stream = 0_u32
      # The rules that changed the head in hand (#1589), reused per block so a head no rule
      # changes allocates nothing.
      @hits = [] of Store::RuleRef
      # This direction's arrival counter (`Block#seq`), and the peer's table size updates owed to
      # the far decoder (`owe`, `lead`): the smallest, and the last with its block's seq. Nothing is
      # owed while `@owed_min` is nil. `@led_seq` is the newest block whose updates went out.
      @seq = 0_i64
      @owed_min = nil.as(Int32?)
      @owed_last = 0
      @owed_seq = 0_i64
      @led_seq = 0_i64
    end

    # Whether this direction has begun re-encoding (see the class comment).
    def engaged? : Bool
      @engaged
    end

    # Re-encode a block whose delivery is being DEFERRED, and latch the direction (#492 step 3,
    # D1 rule 5). Deferring means later blocks in this direction reach the peer AHEAD of this
    # one, and HPACK's context is one sequential per-direction state (RFC 7541 §2.2): a
    # passthrough block delivered out of order resolves its dynamic indices against a table
    # missing this block's insertions — the wrong header, silently, or out of range and the
    # connection dies. It is the same §6.2.1 asymmetry the class comment describes, reached by
    # reordering instead of by rewriting, and it breaks with zero rules enabled.
    #
    # A re-encoded block reads no dynamic index and inserts nothing, so its position in the
    # sequence stops mattering. That is what makes holding ONE stream without freezing the
    # others legal at all — so this is a correctness precondition of the hold, not a tidy-up.
    # A block produced while already engaged came out of `finish` re-encoded, so it is returned
    # untouched.
    #
    # A block whose decoded list is past the h1 head limit comes back `unsendable` instead, as
    # `finish` makes one on a direction already engaged: re-encoding it writes the whole list out
    # as literals, megabytes from a few KB of indexed references. The caller refuses its stream.
    def engage(block : Block) : Block
      return block if @engaged
      latch(block)
      return withheld(block) if HeadCodec.h1_head_too_large?(block.fields)
      block.copy_with(frames: reframe(block.first, block.prefix, @encoder.encode(block.fields)))
    end

    # `engage` for a block that will never be written AT ALL — #492 step 4's sandbox refusal
    # SUPPRESSES a header block rather than deferring it. Same §6.2.1 asymmetry as the class
    # comment describes, reached a third way: dropping a block leaves the far decoder short of
    # its insertions while the original encoder's table has already grown, so every later
    # passthrough block in this direction resolves its dynamic indices against the wrong table.
    # There is nothing to re-encode here, so this is `engage` minus the block — and that block's
    # table size updates are owed to the far decoder, since its frames will never carry them.
    def latch(block : Block? = nil) : Nil
      owe(block) if block
      @engaged = true
    end

    # Whether the far decoder is owed table size updates (`lead`). Only ever true once engaged.
    def owes? : Bool
      !@owed_min.nil?
    end

    # The first frame of a header block gori ENCODED, led by the peer's table size updates the far
    # decoder is still owed, which are then paid. The caller writes this frame next, so the far
    # decoder gets them at the start of the first block it receives after they arrived (RFC 7541
    # §4.2) — whichever block that is, not the one they arrived in, which may be held, refused or
    # never written. Called only for a block gori encoded: a peer block going out as it arrived
    # still reads the table as it stood before them. Owed updates are kept as the smallest and the
    # last, which leaves the same table and the same limit as the run they stand for, since no
    # gori-encoded block inserts in between; so this adds at most `LEAD_RESERVE` bytes, which
    # `reframe` left room for.
    #
    # The peer's values, not gori's own update to 0, though this encoder never reads or writes the
    # dynamic table: a head held verbatim still reads the far decoder's table, and a request
    # direction can hold one after it engaged (`StreamGate#lead_locked` waits for it).
    def lead(frame : Frame::Header) : Frame::Header
      min = @owed_min
      # A frame read off the wire is the peer's bytes (an abandoned or undecodable block forwarded
      # as it arrived): never spliced into (P7), and those updates wait for one gori built.
      return frame unless min && frame.raw.nil? && !frame.padded?
      at = frame.frame_type == Frame::Type::PushPromise ? 4 : (frame.priority? ? 5 : 0)
      return frame if frame.payload.size < at
      updates = IO::Memory.new(LEAD_RESERVE)
      HPACK::Encoder.size_update(updates, min)
      HPACK::Encoder.size_update(updates, @owed_last) unless @owed_last == min
      @owed_min = nil
      @led_seq = @owed_seq
      payload = Bytes.new(frame.payload.size + updates.size)
      frame.payload[0, at].copy_to(payload)
      updates.to_slice.copy_to(payload + at)
      frame.payload[at..].copy_to(payload + at + updates.size)
      Frame::Header.new(frame.type, frame.flags, frame.stream_id, payload)
    end

    # Re-encode a held head the operator EDITED (#492 step 3, D3). Same decoder (the block was
    # decoded on arrival), same encoder, same latch, same `HeadCodec` round trip a rule takes —
    # intercept is a stage inside this pipeline, not a second pipeline beside it. nil when the
    # edited bytes are no longer a head: the caller then forwards the block as it stood, which
    # is what an unparseable RULE result already does.
    #
    # `restore_length` is PROVENANCE, not policy (#513 / R3-F2). Reverting the operator's
    # `content-length` is right when the surface computed it FOR them — the TUI intercept
    # editor's `^L` recomputes it from the editor's body, and a HEAD-ONLY h2 hold carries no
    # body, so on a dirty edit that lands as `content-length: 0` beside DATA gori still relays.
    # (`StreamGate` passes false for a hold that buffered the body: there the edit's body IS
    # what gori sends, so the operator's value is simply true about it.) It is
    # wrong when the operator DECLARED it: a content-length that disagrees with the DATA is
    # RFC 9113 §8.1.1-malformed, and whether a given origin/CDN/WAF/gRPC gateway enforces that
    # is exactly the probe they opened the editor to run. h1 forwards the identical edit
    # byte-exact and says so (`client_conn.cr`); h2 reverted it and reported success.
    def encode_edited(block : Block, head : Bytes, restore_length : Bool = true) : Block?
      # The head shown to the operator is a lossy rendering of what the peer sent, so re-parsing
      # their edit would apply it to a DIFFERENT message (#517). Refuse the edit rather than
      # send that; the caller keeps the block as it stood.
      #
      # `StreamGate` now asks `HeadCodec.h1_unfaithful_reason` at HOLD time and refuses the edit
      # at the surface that asked for it, so this is the backstop rather than the only stop.
      if reason = HeadCodec.h1_unfaithful_reason(block.fields, block.request)
        warn_unfaithful(block.stream_id, block.request, reason)
        return nil
      end
      parsed = block.request ? HeadCodec.parse_request(head, block.fields) : HeadCodec.parse_response(head, block.fields)
      if parsed.nil?
        warn_unparseable(block.stream_id, "an intercept edit")
        return nil
      end
      fields = restore_length ? HeadCodec.restore_content_length(parsed, block.fields) : parsed
      if block.request && message_head?(fields, true)
        @assembler.remember_request_authority(block.stream_id, HeadCodec.pseudo_of(fields, ":authority"))
      end
      latch(block)
      Block.new(reframe(block.first, block.prefix, @encoder.encode(fields)),
        Assembler::HeadBlock.new(pairs(fields)), fields, head, block.first, block.prefix, block.request,
        block.size_update, block.seq)
    end

    # Re-encode a held block with `fields` in place of its own, and latch — `StreamGate` making a
    # held head's `content-length` describe the body a rule rewrote (#1628), or a head held
    # verbatim that has to stop being verbatim. `unsendable` past the h1 head limit, as `engage`.
    def reencode(block : Block, fields : Array(HPACK::Field)) : Block
      latch(block)
      return withheld(block) if HeadCodec.h1_head_too_large?(fields)
      head = block.head && head_text(fields, block.first, block.request)
      Block.new(reframe(block.first, block.prefix, @encoder.encode(fields)),
        Assembler::HeadBlock.new(pairs(fields)), fields, head, block.first, block.prefix, block.request,
        block.size_update, block.seq)
    end

    # The frames of a head gori AUTHORS on this direction — a short-circuit stub's answer
    # (#1635). No latch: the encoder never inserts into or reads the dynamic table, so the block
    # leaves the far decoder's table exactly as it found it and may go out between any two of
    # the peer's own blocks.
    def authored(stream_id : UInt32, fields : Array(HPACK::Field), end_stream : Bool) : Array(Frame::Header)
      first = Frame::Header.new(Frame::Type::Headers.value, end_stream ? Frame::END_STREAM : 0_u8, stream_id, Bytes.empty)
      reframe(first, Bytes.empty, @encoder.encode(fields))
    end

    # `block` as one that cannot go out at all (`Block#unsendable`): no frames, no head text.
    private def withheld(block : Block) : Block
      block.copy_with(frames: [] of Frame::Header, head: nil, unsendable: true)
    end

    # The bare host a rule's glob is matched against for this block's stream.
    def host_of(block : Block) : String
      block.request ? request_host(block.fields) : response_host(block.stream_id)
    end

    # Feed one frame; yields the frames to forward, in arrival order, each with the
    # decoded projection the assembler should use for it (nil = the assembler decodes).
    # Yields nothing while a header block is still being buffered.
    def accept(frame : Frame::Header, &) : Nil
      opens = block_opener?(frame)
      continues = pending? && frame.frame_type == Frame::Type::Continuation &&
                  frame.stream_id == @block_stream

      # An intruder — any frame that is neither the start of a block nor the legal
      # continuation of the one in flight, arriving while one is buffered. RFC 9113
      # §6.2/§6.10 make that a connection error, so there is nothing here worth rewriting:
      # release what we hold VERBATIM, in arrival order, and let the peer's own error
      # handling (and the assembler's #409 guard) take it from there. Order and P7 both
      # survive, and the assembler sees exactly the frames it would have seen.
      if pending? && !continues
        # The buffered block is abandoned here WITHOUT ever reaching `finish`, so it is never
        # decoded and never scope-tested — flushing it verbatim was a live sandbox bypass in
        # three frames: HEADERS(1) with END_HEADERS cleared for an out-of-scope path, ANY
        # intruder frame (a bare PRIORITY does it), then the CONTINUATION. Measured: the origin
        # received both halves of `/blocked` and ANSWERED it, while the control without the
        # intruder got `RST_STREAM code=8` and the origin got nothing. That every route in is
        # itself a §6.10 violation is not a mitigation gori may lean on — it is the reasoning
        # `undecodable`'s own comment rejects, and the out-of-scope bytes reach the origin
        # either way. So tell the deferrer, exactly as the ceiling and HPACK-failure branches
        # do: this IS "a head with no URL to scope-test". Sandbox ON ends the connection;
        # sandbox OFF keeps the verbatim forward the paragraph above describes (P7).
        frames, stream = @buf.dup, @block_stream
        reset
        @deferrer.try(&.undecodable(stream))
        frames.each { |f| yield f, nil }
      end

      unless opens || continues
        yield frame, nil
        return
      end

      @block_stream = frame.stream_id if @buf.empty?
      @buf << frame
      @block_bytes += frame.payload.size + Frame::HELD_OVERHEAD

      # Same 1 MiB ceiling the assembler enforces: a peer that never sends END_HEADERS must
      # not grow this buffer without bound. Past it the block goes out as it arrived — but
      # the `Deferrer` hears about it FIRST, exactly as `unreadable` does. This block is
      # never decoded either, so it is the same situation the hook was written for: a head
      # with no URL to scope-test, walking past a BLOCKING gate. Without it a client could
      # reach any host the sandbox excludes by sending HEADERS with no END_HEADERS followed
      # by 64 MiB of CONTINUATION. With the sandbox off `undecodable` is a no-op and this
      # stays the verbatim forward it has always been.
      if @block_bytes > Assembler::MAX_HEADER_BLOCK
        # Drain the buffer into a local and `reset` BEFORE the deferrer is told, because
        # `undecodable` RAISES to end the connection when the sandbox is on. The raise unwinds
        # through `pump_gated`'s `ensure gate.close`, and `close` drains this same buffer
        # straight to `@dst` (`stream_gate.cr`) — so leaving the frames here forwarded the very
        # block the gate had just refused to let past, unexamined, while the WARN said the
        # opposite. Empty buffer, nothing for `close` to write.
        frames, stream = @buf.dup, @block_stream
        reset
        @deferrer.try(&.undecodable(stream))
        frames.each { |f| yield f, nil }
        return
      end
      return unless frame.end_headers?

      frames, pre = finish # resets @buf itself
      last = frames.size - 1
      frames.each_with_index { |f, i| yield f, (i == last ? pre : nil) }
    end

    # Any frames still buffered when the connection ends: a block that never got END_HEADERS,
    # so it never reached `finish` and was never decoded or scope-tested.
    #
    # `discard` is the sandbox's answer to that. Verbatim release is P7's "nothing is silently
    # swallowed", and it stays that with the sandbox OFF (`discard: false`). But a block with no
    # END_HEADERS has no URL to scope-test, so with the sandbox ON writing it to the peer was the
    # fifth site of the buffered-block leak — reachable in one frame plus a hangup
    # (`HEADERS(no END_HEADERS)` for an out-of-scope path, then close). It is dropped instead: the
    # connection is ending regardless, and the raw h2 frame log already recorded what arrived, so
    # nothing is lost that P7 needs. Not routed through `undecodable`: `close` wraps only the
    # `write` in `rescue nil`, so a raise here would escape `@mutex.synchronize` and skip the rest
    # of `close` (slot cleanup, handing held items back to the Interceptor) — leaking queue rows.
    def drain(discard : Bool = false, &) : Nil
      if discard
        ::Log.warn { "h2: dropped a #{@buf.size}-frame header block with no END_HEADERS at connection close (sandbox on — no URL to scope-test)" } unless @buf.empty?
      else
        @buf.each { |f| yield f, nil }
      end
      reset
    end

    # A HEADERS/PUSH_PROMISE that opens a buffered block. `stream_id != 0` is load-bearing:
    # `StreamGate` now routes connection-level frames through `accept` (so one inside a buffered
    # block is caught as an intruder), and a HEADERS/PUSH_PROMISE on stream 0 is a §6.2
    # connection error. Without this guard such a frame would OPEN a block, `defer?` could mint a
    # Slot keyed 0, and every later SETTINGS/PING/WINDOW_UPDATE would park behind it — the freeze
    # D1 rule 1 forbids. With it, a stream-0 frame falls to the `unless opens || continues` yield
    # and is written at once, as before.
    private def block_opener?(frame : Frame::Header) : Bool
      (frame.frame_type == Frame::Type::Headers || frame.frame_type == Frame::Type::PushPromise) &&
        frame.stream_id != 0
    end

    private def pending? : Bool
      !@buf.empty?
    end

    private def reset : Nil
      @buf.clear
      @block_bytes = 0
      @block_stream = 0_u32
    end

    # One complete header block: decode it (advancing the SHARED per-direction decoder
    # exactly once), rewrite it, and choose between forwarding the frames as they arrived
    # and emitting re-encoded ones. Returns the frames to write plus the projection the
    # assembler must use — never letting the assembler decode the block a second time.
    #
    # An empty frame array means a `Deferrer` took the block: the gate owns those frames now
    # and will write them when the operator decides.
    private def finish : {Array(Frame::Header), Assembler::HeadBlock}
      first = @buf.first
      split = split_block(first) # reads every frame in @buf (assembles the CONTINUATIONs)
      # Snapshot the frames and `reset` HERE, the moment `split_block` has finished reading
      # `@buf`, rather than at the single `defer?` site below. Everything between this point
      # and the return — `decode_head_block`, `head_text`, `notice_unreachable`, `rewrite`
      # (which runs OPERATOR REGEXES over PEER BYTES), `@encoder.encode`, and `defer?` itself —
      # can raise, and a raise unwinds to `StreamGate#close`'s `drain`, which writes whatever
      # is still in `@buf` to the peer. Leaving `@buf` full through all of that is the residual
      # window each per-site fix closed one at a time; clearing it up front closes the class.
      # `snapshot` is what a passthrough block and `unreadable` forward — never `@buf` again.
      snapshot = @buf.dup
      reset
      # Malformed padding (RFC 7540 §6.1): we cannot locate the block, so forward exactly
      # what arrived and let the assembler drop the projection, as `validate_pad` does.
      return unreadable(first, snapshot) if split.nil?
      prefix, block = split

      fields = @assembler.decode_head_block(@direction, block)
      # Malformed/hostile HPACK. Same disposition, and the nil projection is what stops the
      # assembler from running a second (differently-positioned) decode over the same bytes.
      return unreadable(first, snapshot) if fields.nil?
      update = leading_size_update(block)
      seq = (@seq += 1)

      request = @direction == "out"
      # Judged on the PEER's list, before any strip, so no synth below (the rule record's
      # `synth(peer_fields)` included) ever sees a list past the h1 head limit. Such a block gets
      # no `head`: no rule, no hold, forwarded as a rules-less connection forwards it.
      oversized = HeadCodec.h1_head_too_large?(fields)
      # `first.stream_id`, NOT `@block_stream`: `reset` above zeroed it (deliberately — it
      # closes the buffered-block leak class), so every warning below `finish` named "stream 0",
      # a stream that cannot exist. `encode_edited` was never affected because it reads
      # `block.stream_id`, which is why the intercept-path warnings said the right thing while
      # the rule-path ones did not.
      stream_id = first.stream_id
      # The h3 `Alt-Svc` strip (settings `network.strip_alt_svc`), HTTP/2's half — and the half
      # that matters, because an origin advertising h3 answered THIS request over h2. Done on
      # the decoded fields rather than through `rewrite_response`'s h1 text: the text seam
      # refuses any head it cannot round-trip faithfully (`h1_unfaithful_reason`), which would
      # skip the strip on exactly the heads most worth stripping, and it would put the field
      # through a String round-trip for nothing. Before `head_text` too, so the projection, the
      # text an intercept editor shows and the bytes on the wire all say the same thing.
      # `final_response_head?` and not merely `!request`: a trailer block and a PUSH_PROMISE
      # both arrive on this direction, neither carries `:status`, and neither is a head a
      # client acts on an `Alt-Svc` in. Stripping one would spend the connection's HPACK
      # passthrough (the latch below is one-way) on a field nothing reads — and a hostile
      # origin could close that latch at will by putting `alt-svc` in a trailer.
      # Neither strip runs on an oversized list: a strip forces a re-encode, which is the cost
      # `oversized` exists to avoid.
      stripped = false
      peer_fields = fields # what the peer sent, for a rule's record (#1589), as h1 keeps it
      if !oversized && !request && final_response_head?(fields) && (pruned = strip_alt_svc(fields, stream_id))
        fields = pruned
        stripped = true
      end
      # The request direction's twin (settings `network.strip_available_dictionary`, #1898), placed
      # before `head_text` and `rewrite` for the same reasons, so a head rule runs after it. A
      # request head only: a trailer block carries no `:method`, and stripping one would spend the
      # latch on a field nothing reads. Production relays always build this pipeline: `Session`
      # wires an Interceptor, so `Relay#gates` runs every request block through here.
      dictionary_removed = nil.as(Array(String)?)
      if !oversized && request && message_head?(fields, request) && (dict = strip_dictionary(fields))
        fields, dictionary_removed = dict
        stripped = true
      end
      # `head_text` synthesizes the whole h1-equivalent head, and nothing reads it unless a rule
      # seam or the intercept gate will: `Block#head` is the text a human
      # edits. Gated because the response pipeline is now built even with no rewriter (see
      # `Relay#pump_plain`), and a rules-less connection must not pay a synthesis per response
      # for a value with no consumer.
      consumer = @rewriter || @deferrer
      head = if consumer && !oversized
               head_text(fields, first, request)
             end
      note_oversized(stream_id, request) if consumer && oversized && head_text_shape?(fields, first, request)
      # Before the rewrite, and NOT from inside it: what this announces is a seam the relay
      # cannot reach at all, which is true whether or not a head rule is live. Running it from
      # `rewrite` put it behind `rw.active?`, so an operator whose only rule is a body or stub rule
      # got nothing.
      notice_unreachable(fields) if request && head
      # Never an interim 1xx, as on HTTP/1.1 (`client_conn.cr#skip_interim_responses`: "no
      # rewrite on interim"): the flow keeps only the final head, so a rule's change to a 103 is
      # one nothing could show.
      rewritten = if head && (request || final_response_head?(fields))
                    rewrite(fields, head, request, stream_id, peer_fields)
                  end
      emit_fields = rewritten || fields
      if request && message_head?(emit_fields, request)
        @assembler.remember_request_authority(stream_id, HeadCodec.pseudo_of(emit_fields, ":authority"))
      end
      # The OFF half of the h3 `Alt-Svc` seam (#835), on the fields actually going out — see
      # `note_alt_svc_kept`. Gated exactly as the strip is: a trailer block, a PUSH_PROMISE and
      # an interim 1xx all arrive on this direction and none is a head a client acts on an
      # `Alt-Svc` in.
      if !request && !Settings.strip_alt_svc? && final_response_head?(emit_fields)
        note_alt_svc_kept(emit_fields, stream_id)
      end
      note_dictionary_strip(dictionary_removed, emit_fields, stream_id) if dictionary_removed
      if request && head && (asked = page_fields(emit_fields, head, stream_id))
        rewritten = emit_fields = asked
      end
      # `stripped` forces the re-encode branch: the passthrough one forwards `snapshot`, the
      # frames exactly as they ARRIVED, which still carry the field a strip just removed.
      built = if rewritten.nil? && !stripped && !@engaged
                # Unchanged, and this direction has never re-encoded: byte-exact passthrough,
                # which is also what keeps the peer's HPACK table driven by the original encoder.
                # `snapshot`, not `@buf` — `@buf` was cleared above.
                Block.new(snapshot, Assembler::HeadBlock.new(pairs(fields)), fields, head, first, prefix,
                  request, update, seq)
              elsif oversized
                # Engaged, so the far decoder follows gori's encoder and the peer's frames cannot
                # go out; re-encoding writes the whole decoded list out as literals (megabytes per
                # block, on the pump fiber). Nothing is encoded: the gate refuses the stream.
                withheld(Block.new([] of Frame::Header, Assembler::HeadBlock.new(pairs(fields)), fields, nil,
                  first, prefix, request, update, seq)).tap { |b| owe(b) }
              else
                @engaged = true
                # A rule changed the head, so the TEXT the gate would show a human is the
                # rewritten one — re-synthesized from the fields actually going out, so what the
                # operator edits is what would have been sent.
                shown = rewritten ? head_text(emit_fields, first, request) : head
                Block.new(reframe(first, prefix, @encoder.encode(emit_fields)),
                  Assembler::HeadBlock.new(pairs(emit_fields)), emit_fields, shown, first, prefix, request,
                  update, seq).tap { |b| owe(b) }
              end
      # `@buf` was already cleared at the top, so `defer?` raising here (StreamGate ends the
      # connection past MAX_REFUSED_STREAMS) leaves `close`'s drain nothing to write.
      return {[] of Frame::Header, built.pre} if @deferrer.try(&.defer?(built))
      # With no gate to reset one stream (a relay built without an Interceptor), the connection
      # ends instead; nothing of the block was written.
      raise Gori::Error.new("h2 #{@direction}: #{OVERSIZED_REASON}") if built.unsendable
      frames = built.frames
      # With no gate nothing is held, so the block goes out now and leads with what is owed.
      # Owing implies engaged, so `frames` are gori's.
      if @deferrer.nil? && owes?
        frames = frames.dup
        frames[0] = lead(frames[0])
      end
      {frames, built.pre}
    end

    # The request fields for a page the DOM hooks took, asking for a body gori can read, or nil to
    # leave `fields` alone. After the rules, as on h1.
    private def page_fields(fields : Array(HPACK::Field), head : Bytes, stream_id : UInt32) : Array(HPACK::Field)?
      deferrer = @deferrer
      return nil unless deferrer && deferrer.pages? && HeadCodec.h1_unfaithful_reason(fields, true).nil?
      page = deferrer.page(stream_id, head, HeadCodec.pseudo_of(fields, ":authority")) || return nil
      asked = HeadCodec.parse_request(page.request_head(synth(fields, true)), fields)
      asked == fields ? nil : asked
    end

    # A block this direction could not read. The frames go out exactly as they arrived (from the
    # snapshot `finish` took before clearing `@buf`), with a nil projection so the assembler does
    # not attempt its own decode. The `Deferrer` is told first: it may refuse a connection it has
    # gone blind on, which is the only honest answer for a blocking gate — and since `@buf` is
    # already empty, that raise reaches `close`'s drain with nothing to leak.
    private def unreadable(first : Frame::Header,
                           frames : Array(Frame::Header)) : {Array(Frame::Header), Assembler::HeadBlock}
      @deferrer.try(&.undecodable(first.stream_id))
      {frames, Assembler::HeadBlock.new(nil)}
    end

    # This block's h1-equivalent head text, or nil when the block is not a message head.
    #
    # PUSH_PROMISE carries a request the SERVER invented, not one the client sent; a TRAILER
    # block has no start line, and the header ops treat line 0 as one and skip it
    # (`rules.cr:246`, `rules.cr:264`), so running them over trailers would mangle the first
    # trailer rather than help. Both are re-encoded once engaged, never rule-applied and never
    # held — which also keeps h1 and h2 equivalent, since h1 sees neither.
    private def head_text(fields : Array(HPACK::Field), first : Frame::Header, request : Bool) : Bytes?
      return nil unless head_text_shape?(fields, first, request)
      synth(fields, request)
    end

    private def head_text_shape?(fields : Array(HPACK::Field), first : Frame::Header, request : Bool) : Bool
      first.frame_type != Frame::Type::PushPromise && message_head?(fields, request)
    end

    private def synth(fields : Array(HPACK::Field), request : Bool) : Bytes
      tuples = pairs(fields)
      # A request's synthetic Host comes from the stream's own `:authority`, so request-head
      # rules and intercepts stay scoped on a coalesced connection. This helper only builds the
      # synthetic request/response text; response-rule scope is recovered from the request
      # authority for this stream in `rewrite`.
      request ? HeadCodec.synth_request(tuples, HeadCodec.pseudo(tuples, ":authority") || @host) : HeadCodec.synth_response(tuples)
    end

    # Run the Match&Replace rules over this block's h1-equivalent head. nil = unchanged
    # (which is also what a block the rules do not apply to returns).
    private def rewrite(fields : Array(HPACK::Field), head : Bytes, request : Bool,
                        stream_id : UInt32, peer_fields : Array(HPACK::Field)) : Array(HPACK::Field)?
      rw = @rewriter
      return nil unless rw && rw.active?
      # The peer's own head has no faithful h1-text form, so the round trip that runs the
      # rules would hand the far side a DIFFERENT message — see `HeadCodec.h1_faithful?`.
      # `parse_*` refuses it anyway; checking here keeps the rules from running for nothing
      # and, more to the point, keeps the log from blaming a rule for the peer's bytes.
      if reason = HeadCodec.h1_unfaithful_reason(fields, request)
        note_skipped(stream_id, reason)
        return warn_unfaithful(stream_id, request, reason)
      end
      # The BARE host, because that is what a rule's host glob is written against and what
      # every other host-scoping site in this pipeline passes (`notice_unreachable` below,
      # `H2::Extract`, `StreamGate`'s three gates). `:authority` may carry a port, and
      # `Rules.host_matches?` compiles an anchored regex — so `api.example.com:8443` silently
      # matched no `*.example.com` glob. Both directions need the stream's bare authority: this
      # request reads it from its own fields, while a response recovers it from the request mapped
      # to this stream because coalesced h2 connections can carry a different host per stream.
      authority = request ? request_host(fields) : response_host(stream_id)
      @hits.clear
      rewritten_head = request ? rw.rewrite_request(head, authority, @hits) : rw.rewrite_response(head, authority, @hits)
      return nil if rewritten_head == head # `Rules` returns the same content when nothing matched

      parsed = request ? HeadCodec.parse_request(rewritten_head, fields) : HeadCodec.parse_response(rewritten_head, fields)
      if parsed.nil?
        warn_unparseable(stream_id, "a Match&Replace rule")
        return nil
      end
      restored = HeadCodec.restore_content_length(parsed, fields)
      # The head TEXT changed but no field did — a rule that rewrote the `HTTP/2` version
      # token, or a reason phrase, or the casing of a field name, all of which the h2 wire
      # format has no room for. Stay byte-exact and leave the latch alone rather than
      # re-encoding for a change that cannot reach the wire.
      return nil if restored == fields
      # A rule whose change `restore_content_length` undid, or a later rule cancelled, did not
      # reach the wire and is not recorded. `content-length` is left out of the comparison: it is
      # always the peer's, and only its position could differ.
      rw.settle_hits(@hits, 0, head, without_content_length(restored)) do |h|
        (request ? HeadCodec.parse_request(h, fields) : HeadCodec.parse_response(h, fields))
          .try { |p| without_content_length(p) }
      end
      original = peer_fields.same?(fields) ? head : synth(peer_fields, request)
      note_rewrite(stream_id, request, original)
      restored
    end

    private def without_content_length(fields : Array(HPACK::Field)) : Array(HPACK::Field)
      fields.reject { |f| f.name == "content-length" }
    end

    # The flow keeps which rules fired and the head they replaced (#1589) — in the h1-shaped form
    # the rules read, as Intercept keeps its held head. `head` is the peer's own, before the
    # `Alt-Svc` or dictionary strip, as `ClientConn` keeps the peer's.
    private def note_rewrite(stream_id : UInt32, request : Bool, head : Bytes) : Nil
      return if @hits.empty?
      @assembler.note_rewrite(stream_id, request, Store::Rewrite.new(@hits.dup, head))
    end

    # The response fields with every h3-advertising `Alt-Svc` removed, or nil when there was
    # nothing to remove — which is the common case and the one that has to stay free, so nil
    # means "forward as you would have".
    #
    # The ON half only. The OFF half — the advertisement got through and the flow has to say so
    # (#835) — is `note_alt_svc_kept`, which runs LATER, after the rules; see the comment there.
    #
    # THE COST IS THE LATCH, and it is the reason this is opt-in rather than a default. A
    # non-nil answer engages the re-encode (see the class comment): from this block on, every
    # header block in this direction is re-encoded for the life of the connection, and gori's
    # encoder does not index (`indexing: false`), so the origin's HPACK compression is given up
    # for every later response on that connection too. That is a bytes-on-the-wire cost the
    # operator is buying visibility with, not a hazard — mixing passthrough and re-encoded
    # blocks is the unsound configuration, and engaging on the first strip cannot produce one.
    #
    # The advisory is per MESSAGE, like `note_skipped`: "what happened to THIS response" is a
    # question the operator asks while reading History, and the flow is where they are.
    private def strip_alt_svc(fields : Array(HPACK::Field), stream_id : UInt32) : Array(HPACK::Field)?
      return nil unless Settings.strip_alt_svc?
      removed = nil.as(Array(String)?)
      kept = fields.reject do |f|
        # RFC 9113 §8.2.1 requires lowercase field names, but a peer's bytes are a peer's
        # bytes: matched case-insensitively so a non-conforming origin cannot opt itself out.
        next false unless f.name.compare(Gori::AltSvc::FIELD_NAME, case_insensitive: true) == 0
        ev = Gori::AltSvc.h3_evidence(f.value)
        next false unless ev
        (removed ||= [] of String) << ev
        true
      end
      return nil unless removed
      # Once per direction per connection, like `warn_unfaithful`: the per-message record is the
      # advisory below, and this line is for the operator debugging a client that stopped using
      # QUIC — who is reading `gori.log`, not one flow. It also says the latch closed, which is
      # a property of the CONNECTION and would be a lie repeated per stream.
      unless @warned_alt_svc
        @warned_alt_svc = true
        ::Log.info do
          "h2 #{@host}: removed an Alt-Svc HTTP/3 advertisement (#{removed.first}) from a response " \
          "(settings network.strip_alt_svc). Response heads on this connection are re-encoded " \
          "from here on"
        end
      end
      @assembler.note_advisory(stream_id,
        "#{Gori::AltSvc.removal_note(removed)} This connection re-encodes its response heads " \
        "from here on, so the raw frame log holds gori's HPACK, not the origin's.")
      kept
    end

    # The request fields without the client's Compression Dictionary Transport offer, and what
    # was removed, or nil when the switch is off or there was nothing to remove. The same cost
    # as `strip_alt_svc` above, in the request direction: a non-nil answer engages the latch.
    private def strip_dictionary(fields : Array(HPACK::Field)) : {Array(HPACK::Field), Array(String)}?
      return nil unless Settings.strip_available_dictionary?
      removed = nil.as(Array(String)?)
      kept = fields.reject do |f|
        next false unless Gori::DictionaryTransport.field?(f.name)
        (removed ||= [] of String) << Gori::DictionaryTransport.evidence(f.name, f.value)
        true
      end
      removed ? {kept, removed} : nil
    end

    # The advisory for that strip, decided from the fields going out, as the HTTP/1.1 half is
    # from the head it sent: a field a rule put back is on the wire again, and the flow must not
    # say it is gone. Logged once per connection, like `strip_alt_svc`.
    private def note_dictionary_strip(removed : Array(String), emit_fields : Array(HPACK::Field),
                                      stream_id : UInt32) : Nil
      present = emit_fields.compact_map { |f| f.name.downcase if Gori::DictionaryTransport.field?(f.name) }
      removed = Gori::DictionaryTransport.unrestored(removed, present)
      return if removed.empty?
      unless @warned_dictionary
        @warned_dictionary = true
        ::Log.info do
          "h2 #{@host}: removed a dictionary field (#{removed.first}) from a request " \
          "(settings network.strip_available_dictionary). Request heads on this connection are " \
          "re-encoded from here on"
        end
      end
      @assembler.note_advisory(stream_id,
        "#{Gori::DictionaryTransport.removal_note(removed)} This connection re-encodes its request " \
        "heads from here on, so the raw frame log holds gori's HPACK, not the client's.")
    end

    # The advisory for the switch's OTHER position: this response advertised h3, gori did not
    # remove it, and a client acting on it is about to leave for a transport gori cannot read
    # (#835). The h2 half of `ClientConn#note_alt_svc_kept`, emitting the IDENTICAL sentence —
    # an operator comparing an h1 flow with an h2 one is reading one fact, and two wordings
    # read as two events, which is why `AltSvc` owns the words.
    #
    # NOTHING is returned and nothing is touched: `finish` still takes the byte-exact
    # passthrough branch for these fields, the one-way latch stays open, and the origin's HPACK
    # block reaches the client as it arrived (P7). Observing is free — the block was already
    # decoded for the rules seam.
    #
    # Called with `emit_fields`, the fields the rules have finished with, for the reason the h1
    # half runs after Match&Replace: a rule that removes `Alt-Svc` for one host is the documented
    # per-host alternative to the global switch, and warning about a header that rule already
    # dropped is a false alarm on the host the operator had handled. An intercept edit lands
    # later still and is not reflected, the same as on h1.
    #
    # HPACK carries whole field values, so unlike h1 this can read the values directly: there is
    # no obs-fold in h2 (RFC 9113 §8.2.1), and therefore no second view of the head to disagree
    # with.
    private def note_alt_svc_kept(fields : Array(HPACK::Field), stream_id : UInt32) : Nil
      values = nil.as(Array(String)?)
      fields.each do |f|
        # Case-insensitive for the same reason the strip is: RFC 9113 §8.2.1 requires lowercase
        # field names, but a peer's bytes are a peer's bytes and a non-conforming origin must
        # not be able to opt itself out of being reported.
        next unless f.name.compare(Gori::AltSvc::FIELD_NAME, case_insensitive: true) == 0
        (values ||= [] of String) << f.value
      end
      return unless values
      kept = Gori::AltSvc.h3_evidence_all(values)
      return if kept.empty?
      note = Gori::AltSvc.kept_note(kept)
      # Once per host per SESSION, sharing the marker with the h1 half — this notice fires in
      # the DEFAULT configuration against origins that mostly advertise h3, so the strip's
      # per-connection latch beside it would be a log flood. `@host` is the CONNECT host, the
      # same thing every other log line in this file names: a response block carries no
      # `:authority` to read a coalesced stream's own host from, and gori's leaf carries a SAN
      # of exactly the requested host, so a conformant client cannot coalesce onto one.
      ::Log.info { "h2 #{@host}: #{note}" } if Settings.first_alt_svc_h3_notice?(@host)
      @assembler.note_advisory(stream_id, note)
    end

    # A message head carries `:method` (request) / `:status` (response). Trailers carry
    # neither, and this test — unlike "the first block on the stream" — still rewrites the
    # final response head when an interim 1xx preceded it.
    private def message_head?(fields : Array(HPACK::Field), request : Bool) : Bool
      want = request ? ":method" : ":status"
      fields.any? { |f| f.name == want }
    end

    # A response head a client acts on: `message_head?` minus the interim 1xx — the one head
    # `Assembler#finish_header_block` REPLACES rather than keeps. That replacement is what
    # made the `Alt-Svc` seam wrong on a 103 Early Hints: with the switch off the flow carried
    # "kept 1 Alt-Svc HTTP/3 advertisement … in this response" while the stored response head
    # was the 200's and contained no such field, so an operator was told about a header they
    # could not find anywhere in the flow; with the switch on, gori edited an interim head and
    # closed this connection's one-way re-encode latch for it. The HTTP/1.1 path forwards a 1xx
    # byte-exact and asks neither question (`client_conn.cr#skip_interim_responses`: "no rewrite
    # on interim"), and `Alt-Svc`'s sentences are one fact spelled once for both transports —
    # `H2::Extract#observe` already states that parity rule for its own gate.
    #
    # An UNPARSEABLE `:status` stays a final head, matching `Assembler#interim_status?`: h1
    # reads such a head as status 0, which is not interim either, and the two must agree.
    private def final_response_head?(fields : Array(HPACK::Field)) : Bool
      status = fields.find { |f| f.name == ":status" } || return false
      code = status.value.to_i?
      code.nil? || code >= 200
    end

    # A rewritten head that is no longer a head reaches this from a destructive `Replace` rule
    # (the header ops keep it well-formed by construction) or from a human editing a held head
    # into something that no longer parses. Either way the block is forwarded as it stood,
    # which must not be silent: say so once per direction per connection, naming the stream.
    private def warn_unparseable(stream_id : UInt32, source : String) : Nil
      return if @warned
      @warned = true
      ::Log.warn do
        "h2 #{@direction}: #{source} produced a head that is no longer parseable " \
        "(stream #{stream_id}) — forwarded the original head unchanged"
      end
    end

    # The same refusal as `warn_unfaithful`, recorded AGAINST THE FLOW instead of only in the
    # log — `Store::FlowRow#advisory`, the HTTP twin of the `[gori] …` rows a WebSocket flow
    # gets. The log line is once per direction per connection (a flood would be useless); this
    # is once per MESSAGE, because "did my rule run on THIS request?" is a per-message
    # question and the operator asking it is reading History, not tailing `gori.log`. Reached
    # only with a head rule live, which is what makes the skip a fact worth recording; with no
    # rules there is nothing that failed to fire.
    private def note_skipped(stream_id : UInt32, reason : String) : Nil
      @assembler.note_advisory(stream_id,
        "Match&Replace was NOT applied to this #{@direction == "out" ? "request" : "response"} " \
        "head: it has no HTTP/1.1 text form (#{reason}). The fields went out exactly as they " \
        "arrived, and an intercept edit to it would be refused for the same reason (#517)")
    end

    # The flow's record of a message head `finish` gave no h1 text form because its decoded list
    # is past the h1 head limit (`HeadCodec.h1_head_too_large?`). h1 refuses such a head outright;
    # here it is forwarded as a rules-less connection forwards it, and the flow says what did not
    # run on it.
    private def note_oversized(stream_id : UInt32, request : Bool) : Nil
      @assembler.note_advisory(stream_id,
        "A #{request ? "request" : "response"} header block on this stream decoded to more than " \
        "#{Codec::Http1::MAX_HEAD_BYTES // 1024} KiB of header list, the h1 head limit, so it has " \
        "no HTTP/1.1 text form: Match&Replace and intercept were not applied to it")
    end

    # The mirror of `warn_unparseable` for a head the PEER sent that the h1 text cannot carry
    # (#517). Not a rule's doing and not the operator's, so it gets its own line — and its own
    # flag, or whichever of the two happened first would silence the other. Always nil, so
    # `rewrite` can return it directly: nothing is rewritten and the original fields go out.
    #
    # `reason` names the offending field. "No HTTP/1.1 text form" is a class, not a cause, and
    # the operator who induced it — probe a CRLF sink, watch the origin reflect `%0d%0a` back —
    # needs to read the field name to connect the two.
    private def warn_unfaithful(stream_id : UInt32, request : Bool, reason : String) : Nil
      return if @warned_unfaithful
      @warned_unfaithful = true
      ::Log.warn do
        "h2 #{@direction}: the peer sent a #{request ? "request" : "response"} head that has no " \
        "HTTP/1.1 text form (stream #{stream_id}): #{reason}. Match&Replace and intercept edits " \
        "are not applied to it, the fields go out exactly as they arrived"
      end
    end

    # This stream's request host, port stripped, falling back to the CONNECT host when the
    # block carries no `:authority`. One spelling of "which host is this stream for", so the
    # rule gate and the notices below cannot drift on it.
    private def request_host(fields : Array(HPACK::Field)) : String
      bare_host(HeadCodec.pseudo_of(fields, ":authority"))
    end

    # The response has no `:authority`; use its stream's request when available, and fall back
    # to the CONNECT host for untracked or malformed streams.
    private def response_host(stream_id : UInt32) : String
      bare_host(@assembler.request_authority(stream_id))
    end

    # Strip an optional port from the authority using the same parser for requests and
    # responses. Rules match bare hosts, including for IPv6 literals.
    private def bare_host(authority : String?) : String
      return @host if authority.nil? || authority.empty?
      host, _ = Upstream.split_host_port(authority, 0)
      host.empty? ? @host : host
    end

    # A rule that matches a stream travelling on this connection and that this relay cannot
    # apply, said out loud. `unreachable_kinds` answers WHICH; this picks WHY, because there are
    # two disjoint ways to get here and they need different words, a different remedy and a
    # different latch:
    #
    #   - the stream's authority is NOT the CONNECT host (§9.1.1 coalescing, #526/#536) — the
    #     gate asked about a host that is not this stream's, so the fix is a separate connection;
    #   - the authority IS the CONNECT host (#730) — the gate asked the right host and got the
    #     right answer AT CONNECT TIME, and the rule went live afterwards.
    #
    # Enforcement is right in both — a rule this relay cannot run must not half-fire — so what
    # is wrong is only that it is SILENT: the operator sees a request they stubbed reach the
    # origin, or a body go out unrewritten, with nothing anywhere saying why.
    private def notice_unreachable(fields : Array(HPACK::Field)) : Nil
      host = request_host(fields)
      if host.compare(@host, case_insensitive: true) == 0
        notice_live_rule(host)
      else
        notice_coalesced(host)
      end
    end

    # The stated cost of #526, kept spoken instead of silent.
    #
    # Every gate that can cost a connection its protocol (`tls/tunnel.cr#h2_candidate?`) is per
    # CONNECT, so it can only ask about the CONNECT host. Since #526 it asks whether a rule the
    # h2 relay cannot run matches THAT host — which is right for every stream whose `:authority`
    # is that host, and every stream on a conformant connection is (gori's leaf carries a SAN of
    # exactly the requested host, `tls/cert_builder.cr`, so a conformant client cannot coalesce
    # onto one). A hand-rolled client can still coalesce, and then a rule scoped to the coalesced
    # authority goes unapplied where the pre-#526 blanket downgrade would have caught it.
    #
    # One line per connection, naming the authority, the connection host, and WHICH KIND of rule
    # was skipped — two kinds share this notice and they fail differently, so a line that did
    # not name them would send the operator to the wrong rule table (#536).
    private def notice_coalesced(host : String) : Nil
      return if @warned_coalesced
      kinds = unreachable_kinds(host)
      return if kinds.empty?
      @warned_coalesced = true
      ::Log.warn do
        "h2 #{@direction}: stream authority #{host.inspect} is not the CONNECT host " \
        "#{@host.inspect} (RFC 9113 §9.1.1 coalescing), and it is matched by rules this relay " \
        "cannot apply: #{kinds.join(", ")}. The connection does not run the rule path because no " \
        "such rule matches #{@host.inspect}, so they do not fire on this stream. Reach this host on " \
        "its own connection to have them apply."
      end
    end

    # The same unreachable kinds, on the ORDINARY stream — the one whose authority IS the
    # CONNECT host. The gate that would have taken this host down to h1 ran once, inside CONNECT,
    # but the rule tables are live-mutated in place, so a body or short-circuit rule enabled
    # afterwards reaches nothing on this connection until the client opens a
    # new one. Spoken once per connection; the relay is not downgraded or GOAWAYed (#730).
    #
    # DO NOT LATCH THE NEGATIVE. This is reached on every request head until it has something to
    # say, and that is the point — a rule can go live at any moment, so remembering "nothing
    # matched" re-opens the window this closes. The cost is bounded by the two predicates'
    # lock-free atomic counts: a connection with no such rule anywhere pays two atomic loads
    # per head. While one exists on some OTHER host the count is non-zero and each head takes the
    # lock, for the life of the connection. Only a line actually written is latched.
    private def notice_live_rule(host : String) : Nil
      return if @warned_live_rule
      kinds = unreachable_kinds(host)
      return if kinds.empty?
      @warned_live_rule = true
      ::Log.warn do
        "h2 #{@direction}: #{kinds.join(", ")} now matches #{host.inspect}, but this HTTP/2 " \
        "connection was already open when it went live. What lets such a rule run (the relay's " \
        "rule path) is decided once per CONNECT, so it fires on nothing " \
        "carried by this connection. Open a new connection to this host to have it apply. " \
        "(Match&Replace HEAD rules are not affected — they run on this relay from the next " \
        "request head.)"
      end
    end

    # Which of the per-CONNECT gates would have wanted this stream — i.e. which host-scoped
    # seams the h2 relay cannot reach have a live rule for this stream's host. Exactly the set
    # `h2_candidate?` tests, asked per stream instead of once per CONNECT, so the two cannot
    # drift apart in what they consider unreachable.
    private def unreachable_kinds(host : String) : Array(String)
      kinds = [] of String
      if rw = @rewriter
        kinds << "a Match&Replace BODY rule" if !@body_rules && rw.rewrites_body_for_host?(host)
        kinds << "a Match&Replace SHORT-CIRCUIT rule" if !@body_rules && rw.short_circuits_for_host?(host)
      end
      # Extraction is deliberately absent: `H2::Extract` reads the response head, and the body
      # it was delivered with (#1635), on every connection, scoped on the stream's own request.
      kinds
    end

    private def pairs(fields : Array(HPACK::Field)) : Array({String, String})
      fields.map(&.to_tuple)
    end

    # {prefix to carry over, the block's bytes across all buffered frames}. PADDED padding
    # is dropped (it carries no information and a re-encoded head is a different length
    # anyway); the PRIORITY prefix and PUSH_PROMISE's promised-stream-id are preserved
    # verbatim. nil when the padding is malformed — the caller then forwards untouched.
    private def split_block(first : Frame::Header) : {Bytes, Bytes}?
      payload = first.payload
      offset = 0
      pad = 0
      if first.padded?
        return nil if payload.empty?
        pad = payload[0].to_i
        offset = 1
      end
      prefix_len = if first.frame_type == Frame::Type::PushPromise
                     4 # R + promised stream id
                   elsif first.priority?
                     5 # exclusive + dependency (4) + weight (1)
                   else
                     0
                   end
      return nil if payload.size < offset + prefix_len
      prefix = prefix_len > 0 ? payload[offset, prefix_len] : Bytes.empty
      offset += prefix_len
      return nil if pad > payload.size - offset
      stop = payload.size - pad
      head = stop > offset ? payload[offset...stop] : Bytes.empty

      io = IO::Memory.new(head.size + 64)
      io.write(head)
      @buf.each_with_index { |f, i| io.write(f.payload) if i > 0 }
      {prefix, io.to_slice}
    end

    # The smallest and the last of the peer's §6.3 dynamic table size updates at the start of
    # `block`, or nil when there are none. The shared decoder has already applied them, so a block
    # that does not go out as it arrived leaves the far decoder without them, and a receiver that
    # lowered SETTINGS_HEADER_TABLE_SIZE may require one at the start of the first block after its
    # SETTINGS was acknowledged (RFC 7541 §4.2) and fail the connection with COMPRESSION_ERROR
    # without it. Only the leading run: §4.2 allows them nowhere else. The decode succeeded, so
    # every integer here is complete and within the decoder's 1 MiB table limit.
    private def leading_size_update(block : Bytes) : {Int32, Int32}?
      pos = 0
      min = nil.as(Int32?)
      last = 0
      while pos < block.size && block[pos] & 0xe0 == 0x20
        value = (block[pos] & 0x1f).to_i
        pos += 1
        if value == 0x1f
          shift = 0
          loop do
            byte = block[pos]
            pos += 1
            value += (byte & 0x7f).to_i << shift
            shift += 7
            break if byte & 0x80 == 0
          end
        end
        min = min ? Math.min(min, value) : value
        last = value
      end
      min ? {min, last} : nil
    end

    # `block`'s size updates are owed to the far decoder: its own frames will not go out. Safe to
    # call more than once for a block, and a no-op for one whose updates have already been led.
    private def owe(block : Block) : Nil
      min, last = block.size_update || return
      return if block.seq <= @led_seq
      owed = @owed_min
      @owed_min = owed ? Math.min(owed, min) : min
      return if block.seq < @owed_seq
      @owed_seq = block.seq
      @owed_last = last
    end

    # HEADERS/PUSH_PROMISE + CONTINUATION for a re-encoded block, split at
    # MAX_FRAME_PAYLOAD. END_STREAM and the PRIORITY prefix are preserved; PADDED is
    # cleared (the padding is gone); END_HEADERS lands on the last frame only. The first frame
    # keeps `LEAD_RESERVE` free for `lead`.
    private def reframe(first : Frame::Header, prefix : Bytes, block : Bytes) : Array(Frame::Header)
      frames = [] of Frame::Header
      head_len = {block.size, MAX_FRAME_PAYLOAD - prefix.size - LEAD_RESERVE}.min
      payload = Bytes.new(prefix.size + head_len)
      prefix.copy_to(payload) unless prefix.empty?
      block[0, head_len].copy_to(payload + prefix.size) if head_len > 0
      flags = first.flags & ~(Frame::PADDED | Frame::END_HEADERS)
      flags |= Frame::END_HEADERS if head_len >= block.size
      frames << Frame::Header.new(first.type, flags, first.stream_id, payload)

      pos = head_len
      while pos < block.size
        take = {block.size - pos, MAX_FRAME_PAYLOAD}.min
        pos += take
        frames << Frame::Header.new(Frame::Type::Continuation.value,
          pos >= block.size ? Frame::END_HEADERS : 0_u8,
          first.stream_id, block[pos - take, take])
      end
      frames
    end
  end
end
