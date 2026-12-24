require "log"
require "./env"
require "./scope"
require "./intercept_filter"
require "./url"
require "./ascii_bytes"
require "./proxy/h2/head_codec"

module Gori
  # The Intercept lens (P4 — the human decides): when enabled, an in-flight HTTP
  # message is HELD and a person chooses to Forward (possibly edited) or Drop it.
  # The proxy fiber blocks at the hold point until the TUI sends a decision —
  # exactly the `Store#insert_flow` "block on a reply channel" pattern.
  #
  # One shared instance (Mutex-guarded, like `Rules`): proxy fibers call `hold_*` (h1) or
  # `enqueue_*` (the h2 relay, which cannot block its pump fiber — see `enqueue_request`), and
  # the TUI calls `pending`/`forward`/`drop`/`toggle`. Gating reuses the Scope lens via
  # `intercepts_host?`. Held items are ephemeral (never persisted).
  class Interceptor
    # What a queue row IS. The two WebSocket members (#500 step 2) carry their direction in
    # the member rather than reusing `Request`/`Response`, because a WS message is neither:
    # it has no start line, no headers and no status, and every render site that treats
    # "not a request" as "a response" would otherwise paint it as one.
    #
    # Adding a member here is NOT free — the seven `kind.request?` ternaries this enum used
    # to be branched on all compiled clean and rendered a new member as `RES`. They are
    # exhaustive `case ... in` now (the shape #533 gave `RulePart#badge`), so a member added
    # later fails the build at each site that has to decide what it looks like.
    enum Kind
      Request
      Response
      WsOut # a WebSocket message travelling client → server
      WsIn  # a WebSocket message travelling server → client

      def ws? : Bool
        ws_out? || ws_in?
      end
    end

    enum Action
      Forward # send `bytes` onward (edited or original)
      Drop    # discard; the proxy answers the client with a canned 502
    end

    # Which leg of a flow to hold: both, requests only, or responses only. RequestOnly is the
    # default: outgoing requests are the common case, and holding both made every forwarded
    # request's response wait for a second decision while the client hung.
    enum Direction
      Both
      RequestOnly
      ResponseOnly

      # The one reader of a `set_direction` argument, shared by `gori run intercept direction`,
      # MCP `intercept_set_direction` and the bridge that applies them. `request` / `response`
      # are the documented spellings; `requestonly` / `responseonly` are what every READER
      # publishes (the bridge blob, `intercept list`, the statusline row — a documented machine
      # contract, so it stays), and refusing them meant a value could not be read back in
      # (#1433). Nil for anything else: the bridge refuses it rather than falling back to Both.
      def self.from_arg?(s : String) : Direction?
        case s.strip.downcase
        when "both"                     then Both
        when "request", "requestonly"   then RequestOnly
        when "response", "responseonly" then ResponseOnly
        end
      end

      # The documented spelling `from_arg?` reads, for a surface to enqueue.
      def arg : String
        case self
        in .both?          then "both"
        in .request_only?  then "request"
        in .response_only? then "response"
        end
      end
    end

    # The Subject struct the conditional-intercept filter matches against.
    alias Subject = InterceptFilter::Subject

    # The decision the TUI hands back over an Item's reply channel.
    record Decision, action : Action, bytes : Bytes

    # The `flows.error` a DROP records, on h1 and h2 alike. Spelled once so a surface can tell
    # the operator's own decision from an upstream failure (`dropped?`, #1378): both are an
    # Aborted flow with an error string, and only the string says whose outcome it was.
    DROP_REQUEST_REASON  = "dropped by intercept (request)"
    DROP_RESPONSE_REASON = "dropped by intercept"

    def self.dropped?(error : String?) : Bool
      error == DROP_REQUEST_REASON || error == DROP_RESPONSE_REASON
    end

    # One held message awaiting a human decision. `raw` is the full head(+body)
    # that would otherwise go on the wire (truth, P7). `reply` is buffered(1) so
    # a release never blocks even if the held fiber already died (client gone).
    class Item
      getter id : Int64
      getter kind : Kind
      getter method : String
      getter host : String
      getter target : String
      getter port : Int32
      getter scheme : String
      getter flow_id : Int64?
      getter raw : Bytes
      getter held_at : Time::Instant
      # Wall-clock (unix ms) captured ONCE at hold time. `held_at` is a monotonic Instant
      # (meaningless across processes); the #123 store snapshot needs a stable wall-clock so
      # the MCP process can render a correct age that does NOT reset on every republish.
      getter held_at_ms : Int64
      getter reply : Channel(Decision)
      # A WebSocket BINARY message (opcode 2). Which EDITOR a surface opens on it, and whether
      # a text-only edit channel may carry it at all: the TextArea round trip is
      # `String.new(raw)` → char ops → `.to_slice`, which is lossy on non-UTF-8 — a pre-existing
      # sharp edge on an HTTP body that WS makes the DEFAULT case, since opcode 2 is
      # protobuf/msgpack/CBOR. The TUI answers it with a hex editor over the bytes; MCP `raw`
      # and CLI `--raw` refuse by name and point at `raw_base64` / `--raw-file`.
      getter? binary : Bool
      # Why an EDIT to this message cannot be applied, or nil when it can.
      #
      # Known at hold time and not a moment later: on HTTP/2 the answer is
      # `HeadCodec.h1_unfaithful_reason`, a pure function of the block's decoded fields, and
      # the refusal it describes used to run on the gate's wait fiber — AFTER the surface had
      # already acked the edit as applied. A CR/LF reflected into one header value (the shape
      # a CRLF-injection probe INDUCES) made gori accept every subsequent edit to that message
      # and apply none. Reading it here lets the surface refuse before the operator writes one.
      # nil on h1, where the decision bytes are forwarded byte-exact.
      getter edit_refusal : String?
      # This hold covers the HEAD only, so a body typed into an edit has nowhere to go: the h2
      # relay is streaming this message's DATA past the gate untouched.
      #
      # NOT every h2 hold, since PR #6: when the message declares a `content-length` the gate
      # can buffer (`H2::StreamGate::MAX_HOLD_BODY`), or ends at its own head, the hold covers
      # head+body and this stays false — the operator's body is re-framed into DATA on forward.
      # It is true for the shapes gori will not buffer: no declared length (a streaming upload,
      # SSE, a gRPC stream), a length over the ceiling, or a padded body. h1 holds head+body
      # always and leaves this false.
      getter? head_only : Bool
      # A response's own `target` is its status line, so the request target it answers rides
      # here for the label; nil for every other kind.
      getter request_target : String?
      # Held by the HTTP/2 gate, whose `raw` is the h1 TEXT FORM of an h2 head. Provenance and
      # not the version token in `raw`: an h1 client can send `HTTP/2` on its request line, and a
      # tool the hold is sent to (Send flow to… → Repeater) must pick the transport the message
      # arrived on, not the one a byte claims.
      getter? http2 : Bool
      # Held by the HTTP/3 relay: the same h1 text form of a field section, off a QUIC
      # connection. Never set together with `http2`.
      getter? http3 : Bool
      # The client left while this message was held: it closed its HTTP/1.1 connection, or
      # cancelled its HTTP/3 request. The hold stays, as the operator may be part-way through an
      # edit: a forwarded request still reaches the origin, and only the answer has nobody to read
      # it. HTTP/2 never sets it, since its gate drops a stream's hold when the client leaves, and
      # neither does a WebSocket message, which settles with its socket.
      property? client_gone : Bool = false

      def initialize(@id, @kind, @method, @host, @target, @port, @scheme, @raw, @held_at,
                     @flow_id = nil, @binary = false, @edit_refusal = nil, @head_only = false,
                     @request_target = nil, @http2 = false, @http3 = false)
        @reply = Channel(Decision).new(1)
        @held_at_ms = Time.utc.to_unix_ms
      end

      # Why gori will not apply THESE edited bytes to this message, or nil when it will.
      #
      # Asked by every surface that offers an edit, BEFORE it decides — because the settle side
      # can only discard, and discarding after an ack is how "edited: GET 127.0.0.1/unf3" came
      # to mean "the original request went on the wire byte for byte". Every fact is already
      # known: `edit_refusal` was computed when the message was held, the head/body split is
      # `Interceptor.split_edit`, the same one the h2 gate encodes against, and whether the
      # edited head still reads as one is the parser that gate runs.
      #
      # A refusal leaves the message HELD. Nothing was decided, so the operator can still
      # forward it, drop it, or write a different edit.
      def refuse_edit(bytes : Bytes) : String?
        if reason = @edit_refusal
          return reason
        end
        # h1 forwards the operator's bytes as they are, and a WebSocket message has no head.
        return nil unless head_only? || http2? || http3?
        head, has_body = Interceptor.split_edit(bytes)
        return head_only_refusal if head_only? && has_body
        reason = Proxy::H2::HeadCodec.unreadable_head_reason(head, kind.request?) || return nil
        "gori cannot send this edit over #{http3? ? "HTTP/3" : "HTTP/2"}: #{reason}. Fix it, or " \
        "forward the message unedited"
      end

      private def head_only_refusal : String
        "this HTTP/2 hold covers the HEAD only, so the body in this edit has nowhere to go — " \
        "gori buffers a held h2 body only when the message declares a content-length it can " \
        "hold, and this one does not (a streaming body, or one over the ceiling), so its DATA " \
        "frames stream past the intercept gate untouched and gori will not report having sent " \
        "bytes it dropped. Edit the head, or replay the whole message from the Repeater"
      end

      # How this queue row is NAMED to a human or an agent — the ack for an irreversible
      # forward/drop/edit, and the only record either gets of which message it just acted on.
      #
      # `target` is deliberately overloaded per kind (an h1 request's is the ABSOLUTE-form
      # proxy request line, a response's is its status line, a WS message's is the handshake's),
      # so the one expression `"#{method} #{host}#{target}"` produced
      # `POST 127.0.0.1http://127.0.0.1:19201/held` for a proxied h1 request and
      # `POST 127.0.0.1200 OK` for a held response — which reads as HTTP status 1200. Composing
      # per kind is what `Tui::InterceptView#row_label` and `InterceptController` render, so
      # they call THIS with the values they display and the composition lives once.
      # (One exception: the TUI queue row for a held RESPONSE leads with the status so a narrow
      # pane cuts the path, not the triage field. It composes that order itself.)
      #
      # `m`/`t` default to the Item's own immutable metadata. A surface settling an EDIT
      # passes the edited values instead (`#edited_method_target`, or `#edited_label` for the
      # whole receipt), so a queue row and a forward ack name the message actually being sent
      # — the one reason a surface ever needs different values here.
      #
      # `size` defaults to the HELD byte count, but a caller settling a `forward_edit` must
      # pass the size of the bytes it is ACTUALLY about to put on the wire: an edit that
      # legitimately changes a WS message's length (or used to, silently, before the CRLF
      # normalization bug this size param was added alongside) made the ack lie about what it
      # had just sent — "client->server 17B" for a message that left as 19 bytes. The ack is
      # the caller's only receipt for an irreversible action, so it has to describe the ACT.
      #
      # `Gori::Url.origin_path` is the shared spelling of the absolute-form rule; it used to
      # be copied into this file because `Interceptor` is core and the only other copy was
      # `Tui::Url`'s.
      def label(m : String = method, t : String = target, size : Int32 = raw.size) : String
        case kind
        in .request?  then "#{m} #{authority}#{Gori::Url.origin_path(t)}"
        in .response? then "#{m} #{authority}#{request_target.try { |r| Gori::Url.origin_path(r) }} -> #{t}"
        in .ws_out?   then "#{authority}#{Gori::Url.origin_path(t)} client->server #{size}B"
        in .ws_in?    then "#{authority}#{Gori::Url.origin_path(t)} server->client #{size}B"
        end
      end

      # The host as a label names it: with its port unless that is the scheme's default, so
      # two services on one host do not read as one.
      def authority : String
        Gori::Url.authority(scheme, host, port)
      end

      # The method + target an EDIT of this message names on its start line, for the label of
      # a forward that sends `bytes` instead of the held ones (#1430: the CLI/MCP receipt
      # named the ORIGINAL `GET /bf2` while the origin received `DELETE /changed?x=1`). One
      # parse for both settle paths: the TUI editor (`InterceptView#effective_method_target`)
      # and the agent bridge (`Runner#apply_intercept_command`).
      #
      # For a response `target` is the "status reason" (see `#label`), so only the status
      # line's tail is read. A WebSocket message re-reads NOTHING: its first line is a
      # payload, not a start line, and its method/target are the handshake's, immutable.
      #
      # Tokens are split on whitespace RUNS: a malformed start line is a payload operators
      # send on purpose (P7), and `GET  /changed` or a tab-separated line still names
      # `/changed` to most origins — a single-space split read it as an empty target. A token
      # the start line does not carry at all (an empty first line, a bare `POST`) keeps the
      # held value: the label still has to name a method and a place, and the bytes that go
      # out are the edit's either way — this is a projection, never a rewrite.
      def edited_method_target(bytes : Bytes) : {String, String}
        case kind
        in .ws_out?, .ws_in? then {method, target}
        in .request?
          parts = start_line(bytes).split
          {parts[0]? || method, parts[1]? || target}
        in .response?
          # "HTTP/1.1 201 CREATED" → "201 CREATED": everything after the version token.
          line = start_line(bytes).lstrip
          version = line.split.first? || return {method, target}
          {method, line[version.size..].lstrip.presence || target}
        end
      end

      # `#label` for a forward that sends `bytes`: the edited method/target AND their size,
      # since the ack is the caller's only receipt for an irreversible action.
      def edited_label(bytes : Bytes) : String
        m, t = edited_method_target(bytes)
        label(m, t, size: bytes.size)
      end

      # The first line of `bytes`, in any line-ending spelling (CRLF, LF, or bare CR).
      # Stopping at `\r` as well as `\n` keeps a CR-only edited response/request from
      # promoting the following header (e.g. Set-Cookie / Authorization) into the label
      # when the start line carries only a version or method token. Decodes only that line:
      # a held head may run to 256 KiB and its body further.
      private def start_line(bytes : Bytes) : String
        stop = bytes.index { |b| b == '\n'.ord.to_u8 || b == '\r'.ord.to_u8 } || bytes.size
        String.new(bytes[0, stop])
      end
    end

    # Where the HEAD of a held message ends, and whether anything followed it.
    #
    # The EARLIEST blank line, in any of the three spellings — `Env.head_body_separator`, the
    # split the h1 edit path takes over the same bytes. `||` preferred the CRLF form wherever it
    # appeared, so an operator whose edited head is LF-joined (the intercept editor's
    # `TextArea#text` is) and whose BODY carries a CRLFCRLF got the boundary taken inside the
    # body. A local two-spelling scan then missed the mixed `\n\r\n` (a bare-LF last header,
    # a CRLF blank line): the h2 gate encoded the body as header lines and sent empty DATA,
    # and `Item#refuse_edit` acked a body added to a head-only hold.
    #
    # Lives here rather than in `H2::StreamGate` because two callers need the same answer: the
    # gate splits the bytes it is about to encode, and the settle surface has to know whether an
    # edit added a body to a head-only hold BEFORE it acks the edit as applied.
    #
    # The scan runs over the BYTES. `String#index` counts CHARACTERS, and the number it returns
    # is used here as an offset INTO `bytes` — so one non-ASCII character in an edited head
    # (`x-test: café`, a UTF-8 cookie) put the boundary a byte short of the real blank line, and
    # a head-only edit with no body at all came back reporting one: `Item#refuse_edit` then
    # refused an edit the operator could not fix except by deleting the character. Held bytes
    # are not guaranteed to be valid UTF-8 either, which is why `Gori::AsciiBytes` stays
    # byte-level for the same kind of question.
    def self.split_edit(bytes : Bytes) : {Bytes, Bool}
      at, width = Env.head_body_separator(bytes) || return {bytes, false}
      idx = at + width
      {bytes[0, idx], idx < bytes.size}
    end

    # One side of a flow as it was before anything changed it: the client's request or the
    # origin's response before an Intercept edit (V44/V54, kept whole) or a Match&Replace rule
    # (#1589). A body the rules left alone is the stored one. nil when nothing changed it.
    # History's ORIGINAL panes, `gori run show --original` and `get_flow` all read it.
    def self.original(store : Store, d : Store::FlowDetail, side : Store::RuleTarget) : {Bytes, Bytes?}?
      if d.row.intercept_edited?(side) && (raw = store.intercept_original(d.row.id, side))
        head, has_body = split_edit(raw)
        return {head, has_body ? raw[head.size..] : nil}
      end
      return unless d.row.rewritten?
      head, body = store.rewrite_original(d.row.id, side) || return
      {head, body || (side.request? ? d.request_body : d.response_body)}
    end

    @direction : Direction
    @filter : InterceptFilter

    # Why `source` may hold nothing under `dir`, or nil: it names a response-only field
    # (`status:`) while catch holds requests only. A NOTE, never a refusal — the direction can
    # change after the condition is set. `remedy` is the surface's own way to change it.
    def self.direction_note(source : String, dir : Direction, remedy : String) : String?
      return nil unless dir.request_only?
      return nil unless field = InterceptFilter.response_fields(source).first?
      "`#{field}:` only matches responses, and catch holds requests only — #{remedy}"
    end

    def initialize(@scope : Scope)
      @mutex = Mutex.new
      @enabled = false
      @items = {} of Int64 => Item
      @next_id = 0_i64
      @shutting_down = false
      # Which leg(s) to hold + an optional in-memory condition that NARROWS holding
      # (vs Scope, the global lens). Requests only by default, and an empty condition (hold
      # every in-scope request). Mutated by the TUI fiber, read on the proxy hot path → @mutex.
      @direction = Direction::RequestOnly
      @filter = InterceptFilter::EMPTY
      # Monotonic counter bumped on every queue/enabled change (incl. async holds
      # from proxy fibers). The TUI compares it to know when to re-render, since
      # the queue mutates without any flow event. Atomic → lock-free read.
      @revision = Atomic(Int32).new(0)
      # Messages a gate declined to hold while catch was on, and a lock-free count of them so
      # the shell's per-tick drain costs one atomic read when there is nothing — see
      # `note_unheld`.
      @notices = [] of String
      @notice_count = Atomic(Int32).new(0)
    end

    # Lock-free snapshot of the change counter (see @revision).
    def revision : Int32
      @revision.get
    end

    # How long a message has been HELD, as the narrowest string that still reads.
    #
    # One definition, because three surfaces show it and they must not drift: the TUI queue's
    # own column (`InterceptView#render_held_age`, from the monotonic `Item#held_at`) and
    # `gori run intercept list` (from the bridge row's wall-clock `held_at_ms`). It lives here
    # rather than in either because neither owns the other, and it is pure so a spec can pin
    # the thresholds without a queue.
    #
    # Floors at zero: the CLI reads a stamp written by the PUBLISHING instance's clock, and a
    # reader whose own clock is behind it must not print "held -3s".
    def self.age_label(seconds : Int) : String
      secs = {seconds, 0}.max
      return "#{secs}s" if secs < 60
      return "#{secs // 60}m#{(secs % 60).to_s.rjust(2, '0')}s" if secs < 3600
      "#{secs // 3600}h#{(secs % 3600 // 60).to_s.rjust(2, '0')}m"
    end

    # --- what intercept could NOT hold ---------------------------------------
    #
    # A gate can decline to hold a message that catch was armed for: an h1 body whose declared
    # length is over `ClientConn::MAX_REWRITE_BODY`, or an h2 stream released past
    # `H2::StreamGate::MAX_DEFERRED_BYTES`. Both fail OPEN, which is the right disposition —
    # capping the read would truncate the very upload the operator wanted to edit — but both
    # recorded it with `::Log.warn` alone, and under `gori tui` a `Log` line reaches neither
    # the notification centre nor stderr. It lands in `~/.gori/gori.log`, which is precisely
    # the silence the WebSocket gate refuses in `WS::MessageGate#note` ("a `gori.log` only an
    # operator who knew to tail it ever reads"). So with catch ON a message went to the origin
    # unheld and the only thing on screen was a queue row that never appeared.
    #
    # They collect HERE because the Interceptor is the object both gates already hold and the
    # shell already reads every tick, and because "what the catch missed" is the catch's own
    # accounting. Each site latches its warning once per connection, and the buffer is capped
    # anyway: a proxy fiber must not grow it without bound when nobody is draining (a
    # lock-holding TUI parked on another tab drains on its tick, but a `Session` used headless
    # never does).
    NOTICE_CAP = 16

    # Record one, from a PROXY fiber. Deliberately not a revision bump: this is not queue
    # state, and a notice must not make the TUI re-snapshot a queue that did not change.
    def note_unheld(text : String) : Nil
      @mutex.synchronize do
        return if @notices.size >= NOTICE_CAP
        @notices << text
        # Set UNDER the lock: the count is the drain's lock-free "is there anything" test, and
        # reading `@notices.size` outside it races the very fiber this method serialises.
        @notice_count.set(@notices.size)
      end
    end

    # Take everything recorded since the last call. Lock-free when there is nothing, which is
    # every tick of a proxy that is holding what it was asked to.
    # A FRESH empty array on the fast path, never a shared constant: the return type is a
    # mutable `Array(String)`, and a caller that appended to a shared one would leave every
    # later drain reporting notices nobody recorded.
    def drain_notices : Array(String)
      return Array(String).new(0) if @notice_count.get == 0
      @mutex.synchronize do
        out = @notices
        @notices = [] of String
        @notice_count.set(0)
        out
      end
    end

    def enabled? : Bool
      @mutex.synchronize { @enabled }
    end

    # Whether a hold offered right now would actually be QUEUED — the condition `enqueue` tests,
    # and the one `gate_snapshot` reads for the same reason. Distinct from `enabled?` because
    # shutdown latches `@shutting_down` without flipping `@enabled`, and a caller asking "is
    # there any point holding this?" needs both. `H2::StreamGate` asks: a hold of its still
    # buffering a body has no queue row for `toggle`/`release_all` to hand back, so it has to
    # notice the gate closing on its own.
    def holding? : Bool
      @mutex.synchronize { @enabled && !@shutting_down }
    end

    # Which leg(s) are currently held (TUI reads it to render the catch chip).
    def direction : Direction
      @mutex.synchronize { @direction }
    end

    # The raw condition source (TUI reads it to render the filter bar). The query
    # itself lives in the TUI's edit buffer; this is the committed copy.
    def filter_source : String
      @mutex.synchronize { @filter.source }
    end

    # Cycle the catch direction RequestOnly (the default) → ResponseOnly → Both → RequestOnly.
    # Returns the new value; bumps revision so the TUI redraws the chip.
    def cycle_direction : Direction
      now = @mutex.synchronize do
        @direction = case @direction
                     when .request_only?  then Direction::ResponseOnly
                     when .response_only? then Direction::Both
                     else                      Direction::RequestOnly
                     end
      end
      @revision.add(1)
      now
    end

    # Set the catch direction to an explicit value (idempotent — no-op if already there).
    # Unlike cycle_direction, this lets a remote MCP agent request a DESIRED state without
    # blind-cycling; the #123 drain applies it exactly once via the command watermark.
    def set_direction(dir : Direction) : Nil
      changed = @mutex.synchronize do
        if @direction != dir
          @direction = dir
          true
        else
          false
        end
      end
      @revision.add(1) if changed
    end

    # Replace the conditional-intercept filter (parsed from a QL-like query). Cheap
    # to rebuild, so the TUI can call it live on every keystroke. Bumps revision.
    def set_filter(query : String) : Nil
      @mutex.synchronize { @filter = InterceptFilter.new(query) }
      @revision.add(1)
    end

    # What a `toggle` DID: the state it left intercept in, and how many held messages the
    # flip put on the wire on its way out.
    #
    # The count is not decoration. Turning catch off is an operator gesture that forwards
    # every message in the queue irreversibly, exactly as `forward_all` does — and
    # `forward_all` returns its count for a reason it states: "this toast is the operator's
    # only record of how many irreversible decisions just went out". A bare `Bool` left every
    # surface saying "intercept off" for a flip that had just released four held requests.
    #
    # A preceding `pending_count` is NOT the same answer, which is why this rides on the
    # release itself: a proxy fiber holding a message between the count and the flip has it
    # forwarded too.
    record ToggleResult, enabled : Bool, released : Int32 do
      def enabled? : Bool
        enabled
      end
    end

    # Toggle on/off. Turning OFF auto-forwards everything currently held (so traffic never
    # wedges) with NO SURFACE'S IN-PROGRESS EDIT — the fail-open disposition every involuntary
    # release in this file takes, and the one thing that separates this from `forward_all`,
    # which carries the editor's bytes. The bytes are not "untouched", though: the active
    # session slot's overlay applies below, exactly as it does on `forward`. Returns what
    # happened (see `ToggleResult`).
    def toggle : ToggleResult
      released = [] of Item
      now_on = @mutex.synchronize do
        @enabled = !@enabled
        unless @enabled
          released = @items.values
          @items.clear
        end
        @enabled
      end
      @revision.add(1) # enabled flipped (and possibly the queue cleared)
      # `overlay_slot`, not `it.raw`: these requests are going ON THE WIRE, and the active
      # session slot is the same operator instruction `forward`/`forward_all` obey two
      # methods down. Turning catch off is a bulk forward — a request that escaped the
      # overlay here reached the origin as a different identity than every other request in
      # the same session, silently.
      released.each { |it| it.reply.send(Decision.new(Action::Forward, overlay_slot(it, it.raw))) }
      ToggleResult.new(now_on, released.size)
    end

    # Conservative HOST-level gate: is holding even possible for this host? Scope rules that
    # match on path/URL can't be evaluated without a request, so this is permissive — true if
    # the host COULD be in scope — and the precise per-message call is `intercepts_request?` /
    # `intercepts_response?`, which do NOT consult this. Direction-agnostic on purpose.
    #
    # It used to also drive the h2→h1 ALPN downgrade (`tls/tunnel.cr`), forcing held hosts onto
    # the h1 path because that was the only interceptable one. #492 step 3 made the hold work
    # per stream on h2 and removed that gate, so this now has one caller: the `enqueue` below.
    def intercepts_host?(host : String) : Bool
      active = @mutex.synchronize { @enabled && !@shutting_down }
      return false unless active
      @scope.active? ? @scope.may_match_host?(host) : true
    end

    # --- Sandbox (proxy containment gate) ------------------------------------
    # Delegates to the shared Scope (which the Interceptor already owns for hold-gating), so
    # the proxy path reaches the sandbox policy through the object it already threads. FULLY
    # INDEPENDENT of the interceptor's own `@enabled`: the sandbox blocks whether or not
    # intercept is on.

    # Is the sandbox on? Asked only where there is no URL to test against `sandbox_blocks?` —
    # inside `H2::StreamGate`, for a header block it cannot decode, one that never got
    # END_HEADERS, or a promised (§8.4) request. Each of those fails CLOSED, but only while the
    # sandbox is on, which is what this answers. A caller that HAS a URL wants
    # `sandbox_blocks?`/`sandbox_blocks_host?` instead; this one cannot tell scope from policy.
    def sandbox_enabled? : Bool
      @scope.sandbox?
    end

    # Precise per-request block (ClientConn). Builds the scope URL only when the sandbox is on
    # — an off sandbox never inspects the URL — mirroring scope_allows?.
    #
    # `port` is REQUIRED, not defaulted: without it the EXCLUDE side read the two transports
    # differently (#884). A plaintext forward-proxy request arrives ABSOLUTE-form, so its
    # `target` carries `host:port` and an exclude rule naming a port matched it; a
    # CONNECT-tunnelled request arrives origin-form and built a port-FREE URL, so the same rule
    # silently skipped it and the excluded TLS port was FORWARDED — permissively. A default
    # here would let the next caller re-open that hole without the compiler saying so.
    def sandbox_blocks?(scheme : String, host : String, target : String, port : Int32) : Bool
      return false unless @scope.sandbox?
      target = gate_target(scheme, host, target, port)
      @scope.sandbox_blocks_request?(gate_spellings(scheme, host, target, port), host, port) ||
        port_excluded?(scheme, host, target, port)
    end

    # The spellings the allowlist may see one request under. The port-free URL first, the one a
    # url-level include has always been written in (see `port_excluded?`). On a non-default port
    # also the URL WITH it, so an include that names a port (`^https://shop\.test:8443/`) admits
    # that port and only that port; it can never match a port-free spelling. An absolute-form
    # target already carries its port, so for it the port-free spelling is the one added.
    private def gate_spellings(scheme : String, host : String, target : String, port : Int32) : Array(String)
      base = Gori::Url.gate_url(scheme, host, target)
      other =
        if Gori::Url.absolute_form?(target)
          Gori::Url.gate_url(scheme, host, Gori::Url.origin_path(target))
        elsif port != (scheme == "https" ? 443 : 80)
          Gori::Url.gate_url(scheme, host, target, port)
        end
      other.nil? || other == base ? [base] : [base, other]
    end

    # See `Scope#bypass?`.
    def bypass_host?(host : String, port : Int32) : Bool
      @scope.bypass?(host, port)
    end

    # See `Scope#blind_relay_allowed?`.
    def blind_relay_allowed?(host : String, port : Int32) : Bool
      @scope.blind_relay_allowed?(host, port)
    end

    # See `Scope#connect_verdict`.
    def sandbox_host_undecided?(host : String, port : Int32) : Bool
      @scope.sandbox_host_undecided?(host, port)
    end

    # The CONNECT gate: nothing on `host`:`port` could be in scope (`Scope#connect_verdict`).
    def sandbox_blocks_connect?(host : String, port : Int32) : Bool
      @scope.connect_verdict(host, port) == :blocked
    end

    # The target the gates judge, given the scheme/host/port gori resolved for this request:
    # `target` itself, unless it is absolute-form AND names a different origin — then its
    # path+query (`Url.origin_path`), so `Url.gate_url` builds it under the resolved one, as
    # `Outbound.scope_url` does for the active tools.
    #
    # An absolute target is not always the destination. On a CONNECT, SOCKS5 or reverse
    # listener gori dials the PINNED host and cuts the head to origin form, and on a forward
    # request line the strict parse cannot frame (`GET  http://ok.test/x`, a leading space or
    # blank line) the dial follows `Host` while `Codec::Http1.gate_target` still recovers the
    # absolute target. Judged verbatim, its authority stood in for the host gori actually
    # contacted: an include naming that authority admitted an out-of-scope origin, and an
    # exclude on the dialled one missed. When the authority IS the resolved one — every
    # ordinary plaintext forward-proxy request — the verbatim spelling stays, so an include that
    # names a port on such traffic (#884) keeps matching.
    private def gate_target(scheme : String, host : String, target : String, port : Int32) : String
      return target unless Gori::Url.absolute_form?(target)
      Interceptor.same_origin?(target, scheme, host, port) ? target : Gori::Url.origin_path(target)
    end

    # Does absolute-form `url` name `scheme`://`host`:`port`? Lexical (`Url.authority_span`):
    # the scheme compared case-insensitively, a userinfo ignored, the port defaulted by the
    # url's own scheme, and both hosts folded the way `HostPattern.normalize` folds them. A port
    # that is not a number is no match.
    def self.same_origin?(url : String, scheme : String, host : String, port : Int32) : Bool
      return false unless span = Gori::Url.authority_span(url)
      bytes = url.to_slice
      return false unless AsciiBytes.range_eq_ci?(bytes, 0, span.scheme_end, HostPattern.down(scheme).to_slice)
      return false unless Gori::Url.effective_port(url, span) == port
      named = String.new(bytes[span.host_start, span.host_end - span.host_start])
      HostPattern.normalize(named) == HostPattern.normalize(host)
    end

    # Does an EXCLUDE rule match this request once the URL carries its port? The second half of
    # every scope answer here, and the reason it is a separate question: the allowlist above is
    # asked about the PORT-FREE url (`Url.gate_url`, no port) because that is the only spelling
    # a url-level include has ever been written in — Discover strips the port before asking
    # (#407), `Outbound.scope_url` does the same for the active tools, and adding one would put
    # every origin on :8443 outside an include that names the host and path. An exclude is the
    # opposite shape: it is the operator's carve-out, it has no port dimension to lose, and
    # widening it only ever blocks more. `QL::URL_EXPR` / `URL_EXPR_NO_PORT` split the SQL lens
    # the same way, so History still describes exactly what this gate did.
    #
    # Skipped on a default port, where the two urls are the SAME string and the allowlist test
    # above already covered it. An absolute-form target is the mirror case: both builders
    # return it verbatim, port included, so the spelling the test above has NOT seen is the
    # port-free one, and an exclude written without a port (`acme.test/admin`) has to hold
    # against `http://acme.test:8080/admin` as it does against the same request in origin
    # form. Only the resolved origin's own absolute target reaches here: `gate_target` has
    # reduced any other one to origin form.
    private def port_excluded?(scheme : String, host : String, target : String, port : Int32) : Bool
      return false if port == (scheme == "https" ? 443 : 80)
      if Gori::Url.absolute_form?(target)
        return @scope.excluded?(Gori::Url.gate_url(scheme, host, Gori::Url.origin_path(target)), host)
      end
      @scope.excluded?(Gori::Url.gate_url(scheme, host, target, port), host)
    end

    # Coarse HOST-level block for the CONNECT gate, made before any request exists.
    def sandbox_blocks_host?(host : String) : Bool
      @scope.sandbox_blocks_host?(host)
    end

    # Precise per-REQUEST gate, used by ClientConn (which has the full request): hold
    # this exact request? The scope URL (`scheme://host/target` — the same value the
    # Scope SQL filter builds, so a held request is exactly an in-scope History row) is
    # built LAZILY here, only after the enabled/direction gates pass AND only when Scope
    # is active, so the common capture-only (intercept-off) path never allocates it.
    # Folds in the catch direction (skip when responses-only) and the conditional filter.
    # `head` is the request head as it will go on the wire, for a `header:`/`header~` term. The
    # BODY is deliberately absent and always will be: this gate is what decides whether the body
    # gets buffered at all (see `ClientConn`), so a condition asking about the body would have to
    # be answered before there is anything to answer it with.
    def intercepts_request?(*, method : String, host : String,
                            target : String, scheme : String, port : Int32, head : Bytes? = nil) : Bool
      enabled, dir, filter = gate_snapshot
      return false unless enabled
      return false if dir.response_only?
      return false unless scope_allows?(scheme, host, target, port)
      filter.matches?(Subject.new(method: method, host: host, target: target, scheme: scheme,
        head: head, port: port))
    end

    # Precise per-RESPONSE gate (same shape as the request gate). Skips when
    # requests-only; the condition can also test `status:` here (a response has one).
    def intercepts_response?(*, method : String, host : String, target : String,
                             scheme : String, port : Int32, status : Int32, head : Bytes? = nil) : Bool
      enabled, dir, filter = gate_snapshot
      return false unless enabled
      return false if dir.request_only?
      return false unless scope_allows?(scheme, host, target, port)
      filter.matches?(Subject.new(method: method, host: host, target: target, scheme: scheme,
        status: status, head: head, port: port))
    end

    # Precise per-MESSAGE gate for a reassembled WebSocket message (#500 step 2). `out` is
    # client→server, matching `Direction::RequestOnly`, exactly as `in` matches responses —
    # `Direction` already means "which leg", so no enum member was added there.
    #
    # Three things differ from the two HTTP gates above:
    #
    #   1. **`mentions_ws?` is a hard precondition.** Without an explicit `proto:ws` term
    #      nothing is held, whatever else the condition says and however permissive the
    #      direction is — the inverse of the HTTP default, and the reason is in
    #      `InterceptFilter`'s header: a socket frozen whole is not a recoverable state.
    #   2. **Scope is the HANDSHAKE's.** A WS message has no authority, scheme or path of its
    #      own; scoping it on the 101's is the same answer #492 step 3 gave a held h2 response
    #      ("inventing one is how a hold escapes scope").
    #   3. **The payload is in hand**, so `body:` can match — the one place it can.
    def intercepts_ws?(*, to_server : Bool, method : String, host : String, target : String,
                       scheme : String, port : Int32, payload : Bytes) : Bool
      enabled, dir, filter = gate_snapshot
      return false unless enabled
      return false if to_server ? dir.response_only? : dir.request_only?
      return false unless filter.mentions_ws?
      return false unless scope_allows?(scheme, host, target, port)
      filter.matches?(Subject.new(method: method, host: host, target: target, scheme: scheme,
        proto: Proto::Kind::Ws, payload: payload, port: port))
    end

    # Coarse per-SOCKET arming, asked once right after the 101 (`WS::Relay.run`), the way
    # step 1 asks the rewriter once: a "no" runs the pre-existing byte-exact pump and pays
    # nothing per message. A "yes" only means messages will be OFFERED to `intercepts_ws?`.
    #
    # Consequence, and it is in the docs: enabling catch on an ALREADY-OPEN socket does
    # nothing — it applies to the next handshake. The condition itself stays live, because
    # the per-message gate re-reads it; only the arming is one-shot.
    def arms_ws_hold?(host : String, *, to_server : Bool) : Bool
      enabled, dir, filter = gate_snapshot
      return false unless enabled
      return false if to_server ? dir.response_only? : dir.request_only?
      return false unless filter.mentions_ws?
      @scope.active? ? @scope.may_match_host?(host) : true
    end

    # One locked read of the enabled/direction/filter trio, so a single hot-path
    # call takes @mutex once. Scope has its OWN mutex, so scope_allows? runs after.
    private def gate_snapshot : {Bool, Direction, InterceptFilter}
      @mutex.synchronize { {@enabled && !@shutting_down, @direction, @filter} }
    end

    # Build the scope URL only when Scope is active (an inactive scope allows everything
    # without inspecting the URL), so a passing gate on an intercept-enabled/scope-off
    # setup still skips the interpolation.
    private def scope_allows?(scheme : String, host : String, target : String, port : Int32) : Bool
      return true unless @scope.active?
      target = gate_target(scheme, host, target, port)
      @scope.in_scope_url?(Gori::Url.gate_url(scheme, host, target), host) &&
        !port_excluded?(scheme, host, target, port)
    end

    # --- proxy fiber side (BLOCKS until a decision) --------------------------

    def hold_request(raw : Bytes, *, method : String, target : String,
                     host : String, port : Int32, scheme : String) : Decision
      item = enqueue_request(raw, method: method, target: target, host: host, port: port, scheme: scheme)
      item ? item.reply.receive : Decision.new(Action::Forward, raw)
    end

    # `flow_id` is nilable for the h2 path only: the h2 assembler emits the request flow when
    # the request half-closes, so an origin that answers a still-streaming upload has no flow
    # row yet. `Item#flow_id` was already `Int64?` and the TUI already falls back to the
    # intercept tab when it is nil, so nothing else moves. h1 keeps passing an Int64.
    def hold_response(raw : Bytes, *, flow_id : Int64?, method : String, target : String,
                      host : String, port : Int32, scheme : String,
                      request_target : String? = nil) : Decision
      item = enqueue_response(raw, flow_id: flow_id, method: method, target: target,
        host: host, port: port, scheme: scheme, request_target: request_target)
      item ? item.reply.receive : Decision.new(Action::Forward, raw)
    end

    # Queue a message WITHOUT waiting for the decision, handing back the Item to wait on (nil
    # = not held, forward as-is). The h1 connection waits for the decision or listener stop;
    # blocking there costs exactly the one request it is holding. The h2 relay runs ONE pump
    # fiber per direction for every stream on the connection, so the fiber that waits for a
    # human cannot be the one reading frames (#492 step 3, D1) — it enqueues here and blocks
    # on `Item#reply` elsewhere. `hold_request`/`hold_response` are this plus the receive, so
    # the two paths cannot drift.
    # `edit_refusal` / `head_only` are the h2 gate's — see `Item`. h1 leaves both at their
    # defaults, which is what "an h1 decision is forwarded byte-exact" means.
    def enqueue_request(raw : Bytes, *, method : String, target : String,
                        host : String, port : Int32, scheme : String,
                        edit_refusal : String? = nil, head_only : Bool = false,
                        http2 : Bool = false, http3 : Bool = false) : Item?
      enqueue(Kind::Request, raw, method, target, host, port, scheme, nil,
        edit_refusal: edit_refusal, head_only: head_only, http2: http2, http3: http3)
    end

    def enqueue_response(raw : Bytes, *, flow_id : Int64?, method : String, target : String,
                         host : String, port : Int32, scheme : String,
                         edit_refusal : String? = nil, head_only : Bool = false,
                         request_target : String? = nil, http2 : Bool = false,
                         http3 : Bool = false) : Item?
      enqueue(Kind::Response, raw, method, target, host, port, scheme, flow_id,
        edit_refusal: edit_refusal, head_only: head_only, request_target: request_target,
        http2: http2, http3: http3)
    end

    # Queue one reassembled WebSocket message (#500 step 2). `raw` is the payload as it would
    # go on the wire — post-Match&Replace, since the hold is a stage INSIDE step 1's rewrite
    # path rather than a second pipeline beside it — and `method`/`target`/`host`/`scheme`
    # are the HANDSHAKE's, so the queue row identifies the socket the message rides on.
    #
    # Like the h2 gate this never waits: `WS::MessageGate` owns the release order and blocks
    # a fiber of its own, because a blocked pump stops relaying PING/PONG and a server's
    # 20-30 s ping timer would close the socket out from under the operator.
    def enqueue_ws(raw : Bytes, *, to_server : Bool, method : String, target : String,
                   host : String, port : Int32, scheme : String, flow_id : Int64?,
                   binary : Bool) : Item?
      enqueue(to_server ? Kind::WsOut : Kind::WsIn, raw, method, target, host, port, scheme,
        flow_id, binary)
    end

    private def enqueue(kind, raw, method, target, host, port, scheme, flow_id,
                        binary = false, edit_refusal : String? = nil,
                        head_only : Bool = false, request_target : String? = nil,
                        http2 : Bool = false, http3 : Bool = false) : Item?
      return nil unless intercepts_host?(host)
      item = @mutex.synchronize do
        return nil if @shutting_down || !@enabled
        id = (@next_id += 1)
        it = Item.new(id, kind, method, host, target, port, scheme, raw, Time.instant, flow_id,
          binary, edit_refusal, head_only, request_target, http2, http3)
        @items[id] = it
        it
      end
      @revision.add(1) # a request/response/message was held (async, from a proxy fiber)
      item
    end

    # --- TUI side ------------------------------------------------------------

    def pending : Array(Item)
      @mutex.synchronize { @items.values }
    end

    # One held item by id (nil if already forwarded/dropped). Used by the #123 apply-loop to
    # describe an agent action + touch recency before forwarding/dropping cross-process.
    def get(id : Int64) : Item?
      @mutex.synchronize { @items[id]? }
    end

    # Record that the client waiting on `id` has gone (see `Item#client_gone?`). Bumps the
    # revision, so the queue redraws and the bridge republishes.
    def client_gone(id : Int64) : Nil
      item = @mutex.synchronize { @items[id]? }
      return if item.nil? || item.client_gone?
      item.client_gone = true
      @revision.add(1)
    end

    def pending_count : Int32
      @mutex.synchronize { @items.size }
    end

    # True when THIS call is the one that settled the item. False means somebody else got
    # there first — the operator's own forward or drop, `forward_all`, the #123 reaper — and
    # their Decision is the one on the channel.
    #
    # The answer matters to the involuntary releases (`H2::StreamGate#fail_one_open`,
    # `WS::MessageGate#fail_open_locked`). Those probe `get(id)` first to avoid overruling a
    # decision already in flight, but a probe is not a claim: an operator DROP landing in the
    # window between the probe and this call left the gate believing it had forwarded, so it
    # marked the slot ready with no item, and the wait fiber's `slot.item == item` guard then
    # rejected the real Drop — a request the operator explicitly dropped reached the origin.
    # Returning the outcome makes the claim atomic without a second Interceptor entry point.
    def forward(id : Int64, bytes : Bytes? = nil) : Bool
      item = @mutex.synchronize { @items.delete(id) }
      return false unless item
      @revision.add(1)
      item.reply.send(Decision.new(Action::Forward, overlay_slot(item, bytes || item.raw)))
      true
    end

    # The ACTIVE SESSION SLOT's header overlay, applied to a REQUEST on its way back out.
    # This is the third send seam (with `Repeater::Sender` and `Fuzz::Sender`): a held request
    # is one gori is about to put on the wire, and "browse the rest of this flow as the admin
    # slot" is the same operator instruction those two obey.
    #
    # Three gates, and each one is a case that must not be touched:
    #
    #   * REQUESTS only. A held RESPONSE is travelling to the operator's own browser and a WS
    #     frame has no header lines; writing an identity onto either would be gori inventing
    #     traffic in a direction nobody asked about.
    #   * `refuse_edit` must accept the result. That predicate is already the one definition
    #     of "may these bytes replace the held ones" — it refuses an h2 hold whose head has no
    #     faithful HTTP/1.1 text form, and a body where a head-only hold has nowhere to put
    #     one. An overlay is an edit; it earns no exemption.
    #   * Byte-identical output forwards the ORIGINAL slice, so a project with no slot active
    #     (the default) allocates nothing and P7's "these are the bytes" stays literally true.
    #
    # Best-effort: an overlay must never be able to strand a message the client is waiting on,
    # so a failure forwards what the operator decided on.
    private def overlay_slot(item : Item, bytes : Bytes) : Bytes
      return bytes unless item.kind.request?
      # The slot's `$GEN` values are minted for this item's destination, whose TLS rule the
      # proxy's upstream dial applies (#1153).
      overlaid = Gori::Env.overlay_slot(bytes, Gori::Env::Generation.for_dial(item.host, item.scheme))
      # Pointer identity, not `==`: `Env.overlay_slot` returns the ARGUMENT when no slot is
      # active, and a content compare would walk every byte of every forwarded message to
      # learn what the pointer already says (P6).
      return bytes if overlaid.to_unsafe == bytes.to_unsafe && overlaid.size == bytes.size
      item.refuse_edit(overlaid) ? bytes : overlaid
    rescue ex
      ::Log.warn { "session slot overlay skipped for a forwarded request: #{ex.message}" }
      bytes
    end

    # True when THIS call is the one that settled the item — the same claim `forward` makes,
    # and for the same reason. A drop is not a private decision: it tells the operator (and an
    # agent's ack) that the message never reached its destination. The involuntary releases run
    # on PROXY fibers (`H2::StreamGate#fail_open` past the buffer ceiling, `#close`,
    # `#abandon_locked`, `WS::MessageGate#fail_open_locked`) concurrently with the TUI fiber, so
    # a `forward` landing first leaves this a no-op — and reporting "dropped" for it claims gori
    # blocked bytes the gate had already put on the wire.
    def drop(id : Int64) : Bool
      item = @mutex.synchronize { @items.delete(id) }
      return false unless item
      @revision.add(1)
      item.reply.send(Decision.new(Action::Drop, Bytes.empty))
      true
    end

    # `overrides` lets the caller supply edited bytes for specific held items (keyed by
    # id) — e.g. an in-progress editor edit that would otherwise be lost when the whole
    # queue is released at once. Items without an override forward their original bytes.
    #
    # Returns how many were actually released. The caller cannot get that from a preceding
    # `pending_count`: proxy fibers enqueue holds concurrently, so a message held between the
    # count and this call goes out under a toast reporting the older number — the same
    # "the ack must describe the act" rule `forward`'s return value exists for.
    def forward_all(overrides : Hash(Int64, Bytes)? = nil) : Int32
      items = @mutex.synchronize { vals = @items.values; @items.clear; vals }
      @revision.add(1) unless items.empty?
      items.each do |it|
        bytes = overrides.try(&.[it.id]?) || it.raw
        it.reply.send(Decision.new(Action::Forward, overlay_slot(it, bytes)))
      end
      items.size
    end

    # Shutdown: latch so nothing re-enqueues, then auto-forward every held item
    # (original bytes) so no proxy fiber stays blocked when the Session closes.
    def release_all : Nil
      items = @mutex.synchronize do
        @shutting_down = true
        vals = @items.values
        @items.clear
        vals
      end
      # `it.raw`, and deliberately NOT `overlay_slot` the way `toggle` and `forward` do.
      # `Session#close` DROPS the binding layer immediately before calling this ("a `$SESSION`
      # resolved against a closed project's table would be the worst kind of cross-project
      # leak"), so an overlay here is a no-op in the normal case — and in the case where the
      # guard does not fire, because another `Session.open` or MCP's `bind_binding_layer` has
      # rebound `Env.layer` in the meantime, it would stamp THIS project's held requests with
      # ANOTHER project's slot headers. That is precisely the leak the drop exists to prevent,
      # reached from the one caller that runs after it.
      items.each { |it| it.reply.send(Decision.new(Action::Forward, it.raw)) }
    end
  end
end
