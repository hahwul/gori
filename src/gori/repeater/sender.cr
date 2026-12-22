require "log"
require "../outbound"
require "../bindings"
require "../env"
require "../intercept_filter"
require "../host_overrides"
require "../session_refresh/hook"
require "./engine"
require "./h2_engine"
require "./h2_race"
require "./ws_engine"
require "./ws_session"

module Gori
  module Repeater
    # The dial seam for a single HAND-AUTHORED send: Repeater's ^R / send-group / WebSocket
    # replay in the TUI, `gori run repeater send|flow`, and MCP send_request/send_websocket.
    #
    # These paths dial `Engine`/`H2Engine`/`WsEngine` straight from the UI, bypassing the
    # proxy's per-request gate, and each surface used to re-implement the Sandbox check
    # beside its own send call. Repeater dialed with NO gate at all on several of them
    # before that was noticed, and MCP's `send_request` still let allow_unscoped:true walk
    # straight past Sandbox. Requiring a `Gori::Outbound` in the constructor makes that
    # class of omission a compile error.
    #
    # Callers ask `#refusal` first so they can report the block in their own idiom (a TUI
    # status line, a CLI abort, an MCP SCOPE_BLOCKED error) BEFORE anything is printed;
    # `#send` re-checks anyway, so a caller that forgets still cannot put bytes on the wire.
    class Sender
      SCOPE_REFUSAL_PREFIX = "blocked by scope"

      getter scheme : String
      # The gate every send here goes through; a run arms its `halt` so a stop ends a budget wait.
      getter outbound : Gori::Outbound
      getter host : String
      getter port : Int32
      getter? http2 : Bool
      # Dial over HTTP/3 (QUIC). Wins over `http2?` when both are set: the surfaces refuse the
      # pair, and a stored row that somehow carries both must not send as something else.
      getter? http3 : Bool

      # PROVENANCE, carried from `PlanOptions#evidence?`. `Plan` stopped expanding `$KEY`
      # into captured bytes, and `plan.cr` names the one exception it deliberately left
      # open: "except a DECLARED session binding, which `Env.expand` deliberately leaves
      # for `Env.expand_bindings` at the send seam." THIS is that seam, and it ran
      # unconditionally — so an extract rule declaring an ordinary name (`filter`, `top`,
      # `token`, `user`, `where`) rewrote a captured `GET /api?$filter=…` exactly the way
      # the project env var used to, one seam past the one that was closed. Reproduced from
      # MCP over one process: a `send_request` that binds `$TOKEN`, then a replay of a
      # stored `GET /api?$TOKEN=1` — the origin logged `GET /api?SECRETTOKEN123=1` while
      # the tool result still reported the stored target.
      #
      # The cost is the mirror of the engine tabs' (`FuzzerView#evidence_template`): an
      # operator's own `$TOKEN` merged into evidence — `gori run repeater -H`, a TUI edit
      # over a seeded capture — now ships literally rather than resolving. That is the
      # direction that can only be READ WRONG, never SENT wrong, and a surface that wants
      # both can expand at its own merge seam, where it still knows whose bytes are whose —
      # or hands the names over here (`evidence_literals`), which is what a surface must do
      # for the two SEND-TIME namespaces, because they have no merge seam to expand at.
      getter? evidence : Bool

      # The names an EVIDENCE buffer ARRIVED with, when the surface knows them — `$BIND`/`$GEN`
      # provenance per NAME instead of per buffer. nil (every headless caller) keeps the blanket
      # skip `evidence?` describes; a set turns the pass back on for every OTHER name.
      #
      # The env-var pass has had this since the namespaces landed — `RepeaterView#operator_env_vars`
      # subtracts the capture's names from the table and expands the rest, and `Fuzz::PlanOptions#env_vars`
      # is the same knob one tree over — so a ^R-from-History tab already resolved an operator's
      # `$ENV.API` while leaving the capture's `$filter` alone. The send pass could not follow it,
      # and the two send-time namespaces are exactly the ones that cannot be expanded anywhere
      # else: a binding resolves at the socket, and a `$GEN.RANDOM_HEX` MUST mint here (one
      # `Generation` shared with the slot overlay, a fresh value per send). So a seeded tab
      # autocompleted `$GEN.RANDOM_HEX`, peeked its format hint, and put those 15 bytes in the
      # request line — recorded faithfully by History, because faithfully is the one thing the
      # recorder does (`HistoryRecord#record`). Display promising a substitution the wire does
      # not make is the failure `operator_env_vars` names in full; this is its other half.
      #
      # A capture cannot carry a name this seam did not read out of the capture, so the set is
      # derived from the SEED bytes and re-derived when the grammar moves under it — the editor's
      # own literal set, `Env.literal_keys`, which is what it paints and what its completer
      # withholds. One derivation, so what the pane calls literal is what the socket gets.
      getter evidence_literals : Set(String)?

      # LITERALNESS, carried from `PlanOptions#expand_bindings?` — and NOT a second spelling of
      # `evidence?` one field up. `evidence?` answers WHO WROTE these bytes; this answers
      # whether the operator asked for them to go out as they are. Both switch the same `$NAME`
      # pass off, and they stay two words because a `--verbatim` send is the operator's OWN
      # draft: provenance says expand it, the flag says do not, and folding the flag into
      # `evidence` would make `verbatim` claim a capture's provenance for a request the
      # operator just typed. (`Fuzz::Sender` spells the same thing `evidence` on purpose, and
      # that is not drift: there it is defined as the MAXIMAL verbatim span, so the two words
      # already mean one thing on that side of the tree.)
      #
      # It exists because `verbatim` never reached this seam. `--verbatim` / `verbatim:true`
      # promise "no `$VAR` expansion" and delivered it for project env vars by switching off
      # `PlanOptions#expand_request?` — a BUILDER flag — while the binding pass down here ran
      # regardless. A session whose stored request is `GET /api?$TOKEN=1` therefore left for the
      # origin as `GET /api?SECRETTOKEN123=1` under the flag that says it would not: a request
      # nobody wrote, carrying a live credential in the position the operator chose as a
      # PAYLOAD, into the target's access log. `Env.expand_bindings` already takes a `verbatim`
      # span list for that exact reason — `Fuzz::Generator` excludes a payload's span with it —
      # so this is the whole-buffer answer at a seam that has no spans to compute.
      #
      # The SESSION SLOT overlay is deliberately NOT switched off with it; `wire` says why.
      getter? expand_bindings : Bool

      # See `PlanOptions#reframe_grpc?`. h2 ONLY, and carried down to `H2Engine.parse_request`
      # rather than applied to `bytes` here, so the reframe rides the same fields/body split
      # `encoded_request` reports the wire through.
      getter? reframe_grpc : Bool

      # The TLS fingerprint this tab/send was told to present, or nil for "whatever the
      # destination policy says" (#844). PER-SEND, not per destination: two tabs against one
      # host with different values dial two different SSL contexts, which is the A/B the
      # override exists for. It reaches only the https dial — `Settings.outbound_tls_for`
      # narrows the destination rule with it, so there is no second TLS policy path (P1).
      #
      # NEVER inferred (P4): every surface either takes it from the operator or leaves it nil.
      # It is an APPROXIMATION of the named client's hello, exactly as #822 documents the
      # presets — reporting it does not claim a byte-exact JA3 match.
      getter tls_preset : String?

      # The session slot this send RE-AUTHENTICATES, when it is one of that slot's refresh steps
      # (#1233) — nil for every other send. Three things change, and each is the reason the mode
      # exists rather than an `activate` around the send (which is process-global and would
      # hand every other tab's in-flight send this slot's identity):
      #
      #   * `$BIND.*` resolves out of THIS slot's table (`Env.expand_bindings(as_slot:)`), so a
      #     step-1 CSRF reaches step 2 whichever slot is the send context;
      #   * the response rebinds THIS slot's claimed rules (`Bindings#observe(as_slot:)`);
      #   * NO slot overlay is written — neither this slot's (the login must not carry the stale
      #     credential it is replacing) nor the active one's (a different identity).
      #
      # And the before-send refresh check is skipped, which is what makes a refresh unable to
      # trigger itself.
      getter refresh_slot : String?

      # The table a refresh step reads and rebinds — its runner's, never whichever project
      # `Env.layer` holds by the time a slow login answers. nil falls back to `Env.layer`.
      @refresh_layer : Gori::Bindings?

      # Whether `wire` writes the active session slot's overlay (and runs its before-send
      # refresh). Off ONLY for a redirect hop that left the site (`Plan#for_redirect`): a slot's
      # headers are the identity the operator chose for the origin they named, and a `Location`
      # the remote chose is not that origin — the credential rule a hop follows for the
      # request's own `Cookie`/`Authorization` (`Redirect::CREDENTIAL_HEADERS`).
      getter? slot_overlay : Bool

      def initialize(@outbound : Gori::Outbound, *, @scheme : String, @host : String, @port : Int32,
                     @verify : Bool, @http2 : Bool = false, @http3 : Bool = false,
                     @sni : String? = nil,
                     @timeout : Time::Span? = nil, @overrides : Gori::HostOverrides? = nil,
                     @preserve_field_case : Bool = false, @evidence : Bool = false,
                     @expand_bindings : Bool = true, @evidence_literals : Set(String)? = nil,
                     @reframe_grpc : Bool = false, tls_preset : String? = nil,
                     @refresh_slot : String? = nil, @refresh_layer : Gori::Bindings? = nil,
                     @sse : StreamBound? = nil, @slot_overlay : Bool = true,
                     @field_native : Bool = false)
        @tls_preset = Settings.tls_preset_normalize(tls_preset)
      end

      # This sender's every setting — transport, verification, timeout, host overrides, TLS
      # preset, the seam's flags — dialling another origin through `outbound`, for a redirect
      # hop. Called by `Plan#for_redirect` alone, so `Plan` stays where every sender comes from.
      # `sni` is the hop's, already decided there; the slot overlay only ever goes OFF here,
      # never back on.
      def retarget(outbound : Gori::Outbound, *, scheme : String, host : String, port : Int32,
                   sni : String?, slot_overlay : Bool) : Sender
        Sender.new(outbound, scheme: scheme, host: host, port: port, verify: @verify, http2: @http2,
          http3: @http3, sni: sni, timeout: @timeout, overrides: @overrides, preserve_field_case: @preserve_field_case,
          evidence: @evidence, expand_bindings: @expand_bindings, evidence_literals: @evidence_literals,
          reframe_grpc: @reframe_grpc, tls_preset: @tls_preset, refresh_slot: @refresh_slot,
          refresh_layer: @refresh_layer, sse: @sse, slot_overlay: @slot_overlay && slot_overlay)
      end

      # The reason this request may not go out, or nil to proceed. ONE rule stops a deliberate
      # single send: Sandbox mode (see `Outbound#send_block`).
      #
      # There used to be a second — a `$NAME` an extract rule declares but nothing has bound
      # yet (#501) — and it is gone. `$NAME` without a value is a literal string on the wire
      # now, at every seam that interprets it, because the token grammar is byte-identical to
      # GraphQL's `$id`, Mongo's `$ne` and JSON Schema's `$ref`: declaring an extract rule
      # named `id` made every captured GraphQL body in the project unsendable. See
      # `Env.unbound`. `$$id` is the escape when the name DOES resolve and the operator wants
      # the literal anyway.
      #
      # Still off for EVIDENCE (see `evidence?`): a `$filter` in a stored request line is not
      # a reference to resolve — it is a byte the origin saw. And off for LITERAL bytes
      # (`expand_bindings?`) for the reason that matters more here than anywhere: this gate
      # must read the REQUEST LINE THAT WILL GO OUT. Expanding for the verdict and sending the
      # token would ask the scope about `/api?SECRETTOKEN123=1` and then put `/api?$TOKEN=1` on
      # the wire — one path-scoped include or exclude rule away from a decision taken about a
      # URL that never existed. Whichever way the pass is switched, both halves move together.
      #
      # Layer 1 reads the same prediction (`Plan#scope_requests`). It used to read `Plan#bytes`,
      # the pre-seam draft, so a `$BIND.*` path could pass a path-scoped include as authored
      # and go out somewhere else; `wire_refusal` re-checks the real wire.
      #
      # (There was a `String` overload beside this one and it had no callers: `send_fields`
      # passes `H2Engine.field_scope_line`, which returns `Bytes`. It was a second copy of the
      # predicate this seam exists to have one of, so it is gone.)
      def refusal(bytes : Bytes) : String?
        wired = predict(bytes)
        refusal_wired(wired) || unsignable(wired)
      end

      # `refusal` without the signer: may this request's target still be reached? What an open
      # WebSocket asks before each frame, which no signature covers.
      def reach_refusal(bytes : Bytes) : String?
        refusal_wired(predict(bytes))
      end

      # Why the slot's signer cannot sign these bytes, asked before anything goes out. Never for
      # a field-native plan, whose one request here is only a scope line (`send_fields`).
      private def unsignable(wired : Bytes) : String?
        return nil if @field_native || !overlay? || Gori::Env.layer.try(&.active_signer).nil?
        identify(wired, generation).as?(String)
      end

      # The request line `wire` will produce, predicted without its side effects (the session
      # refresh): the binding pass only, since the overlay and client hints touch headers. What
      # every up-front gate reads, so a refused send fires no login chain first.
      def predict(bytes : Bytes) : Bytes
        resolve_bindings? ? expand_send(bytes, generation, @refresh_slot) : bytes
      end

      # FINAL bytes: the rule itself, asked about the slice the socket gets.
      #
      # THE ONLY implementation of "may these bytes go out" — `refusal` above is this plus a
      # prediction of the seam, and `send_wire` asks it directly because its argument is
      # already through `wire`. Re-running `expand_bindings` on an already-expanded buffer is
      # NOT a no-op, which is what `send_wire` used to assert: the pass also CONSUMES `$$`
      # (`Env::Escape`), so a second run turns the `$TOKEN` a first run produced from `$$TOKEN`
      # into the bound value. Measured — `GET /api?$$TOKEN=1` puts `/api?$TOKEN=1` on the wire
      # while the gate was asked about `/api?SECRETTOKEN123=1`: one path-scoped rule away from
      # a verdict taken on a URL the socket never gets, which is the divergence the whole seam
      # is arranged to prevent. A binding whose own value carries a `$NAME` is the same shape.
      private def refusal_wired(wire : Bytes) : String?
        @outbound.send_block(@scheme, @host, Gori::Outbound.request_target(wire), @port)
      end

      # Layer 1 at the final send seam. Surface preflights still provide their own structured
      # refusal before recording or reporting a send, but this check closes paths that expand
      # between preflight and the socket (bindings, WebSocket handshake shaping, and repeated
      # race/timing sends). Never include the request-target in the error: it may contain a
      # live binding value.
      #
      # `admitted`: the slot was taken before `wire` (`admit`), and a refusal here hands it back.
      private def wire_refusal(wire : Bytes, cancel : Proc(Bool)? = nil, admitted : Bool = false) : String?
        # Every send seam ends here once per request, so this is where it counts against the
        # project budget (#1601): a hand-authored send waits for the rate, and only a spent
        # total refuses it.
        return scope_refusal(wire) || admit(cancel: cancel) unless admitted
        scope_refusal(wire).tap { |r| @outbound.refund(1) if r }
      end

      # `wire_refusal` without the budget.
      private def scope_refusal(wire : Bytes) : String?
        target = Gori::Outbound.request_target(wire)
        verdict = @outbound.check_wire_request(@scheme, @host, target, @port)
        return "#{SCOPE_REFUSAL_PREFIX} — #{@outbound.remedy(verdict, send: true)}" if verdict.blocked?
        refusal_wired(wire) || @unsigned
      end

      # A group is one unit: one blocked member refuses it, and hands back the slots it took.
      private def group_wire_refusal(requests : Array(Bytes)) : String?
        reason = requests.each.compact_map { |b| scope_refusal(b) }.first?
        @outbound.refund(requests.size) if reason
        reason
      end

      # The project budget's slot(s) BEFORE `wire` (#1601): a wait for the rate happens before
      # the session refresh and the `$GEN` mint, never between them and the socket, so a queued
      # send does not carry a TOTP minted seconds ago. A gate that then refuses refunds them.
      def admit(count : Int32 = 1, cancel : Proc(Bool)? = nil) : String?
        @outbound.admit(count, halt: cancel || @outbound.halt)
      end

      # Does the `$NAME` binding pass run at this seam? The two independent reasons it does not
      # — the bytes are somebody else's (`evidence?`) or the operator said they are the message
      # (`expand_bindings?`) — read as one question everywhere the pass is reached, so they are
      # ANDed once here rather than at each site. `wire` is the only pass that reads it, and
      # every gate now reads `wire`'s OUTPUT (`refusal_wired`) rather than re-deciding — which
      # is what keeps the gate's URL and the socket's URL equal by construction instead of by
      # two answers agreeing.
      private def resolve_bindings? : Bool
        @expand_bindings && (!@evidence || !@evidence_literals.nil?)
      end

      # A fresh mint context for one request (or frame) on this sender's dial, so a plain
      # `$GEN.USER_AGENT` agrees with the TLS preset the handshake presents (#1153).
      private def generation : Gori::Env::Generation
        Gori::Env::Generation.for_dial(@host, @scheme, @tls_preset)
      end

      # THE send pass, so the gate's prediction (`refusal`) and the bytes the socket gets
      # (`wire`) can only be the same expansion — the invariant #1074 was written to keep
      # once a generated request line made this pass non-idempotent.
      #
      # `unescape: Owns::None` rides with the narrowing and not with `evidence?` alone: under
      # the namespaced grammar `Escape::Consume` is ignored and the pass consumes its OWN
      # namespaces' escapes, so a narrowed pass over captured bytes would turn the capture's
      # `$$BIND.x` into `$BIND.x` — a byte the origin sent, edited. The narrowing is about
      # which NAMES resolve; `Fuzz::Plan`'s evidence branch spells the same rule for the
      # env-var pass. The cost lands on the operator's own escape in a seeded tab (`$$GEN.UUID`
      # ships as it reads), which is the direction that can be read wrong but not sent wrong.
      private def expand_send(bytes : Bytes, generation : Gori::Env::Generation? = nil,
                              as_slot : String? = nil) : Bytes
        layer = as_slot ? @refresh_layer : nil
        if literal = @evidence_literals
          Gori::Env.expand_bindings(bytes, generation: generation, literal: literal,
            unescape: Gori::Env::Owns::None, as_slot: as_slot, layer: layer)
        else
          Gori::Env.expand_bindings(bytes, generation: generation, as_slot: as_slot, layer: layer)
        end
      end

      # The first `$GEN` token in `requests` this seam would resolve but cannot mint
      # (`Env.unmintable`), or nil. Asked by `Plan.build`, because this seam never raises: here
      # such a token goes out as its literal text.
      def unmintable(requests : Array(Bytes)) : String?
        return nil unless resolve_bindings?
        requests.each { |b| (r = Gori::Env.unmintable(b, @evidence_literals)) && (return r) }
        nil
      end

      # The first refusal across a whole send-group, or nil when every request may proceed.
      # A group is ONE connection carrying a deliberate sequence (smuggling / keep-alive
      # desync probes), so one blocked member refuses the whole batch rather than sending a
      # partial, misleading sequence.
      def group_refusal(requests : Array(Bytes)) : String?
        requests.each { |b| (r = refusal(b)) && (return r) }
        nil
      end

      # The SEND SEAM's own transform: the assembled request as the SOCKET will get it.
      #
      # Four passes, in this order, the slot's signature last (see the end of this comment):
      #
      #   * the `$NAME` binding pass, skipped when `resolve_bindings?` says so — for
      #     `evidence?` (somebody else wrote these bytes) or for `expand_bindings?` (the
      #     operator said these bytes ARE the message). See both.
      #   * the SESSION SLOT overlay, after the `$NAME` pass and regardless of EITHER of them.
      #     AFTER, because the slot's own header values may name a binding
      #     (`Authorization: Bearer $SESSION`) and the layer resolves those as it applies
      #     them, against the ACTIVE slot's table — so the order is "resolve the message,
      #     then write this identity over it", never the reverse. REGARDLESS, because a slot
      #     is not a resolution of somebody's tokens; it is the operator answering "send this
      #     AS WHOM" (P4), and replaying a capture under another identity is the single most
      #     common reason to ask. The no-overlay answer has a name and it is `as-captured` —
      #     select it, or select no slot at all, and this is the identity function.
      #
      #     `verbatim` does not change that answer, and the answer is STATED rather than
      #     inherited because the two flags arrived one round apart. `--verbatim` says which
      #     BYTES; a slot says WHOSE identity. They are different questions asked by the same
      #     operator in the same command (`gori run repeater send --slot admin --verbatim`),
      #     and letting the byte answer veto the identity one would send that command as the
      #     STORED identity while the operator named another — a silent substitution in the
      #     one direction P4 refuses. The `$NAME` in a slot header is also the one `$NAME` in
      #     gori that is guaranteed to be a reference and never a payload (`slot_literals`
      #     argues it), so resolving it takes nothing literal away from the operator's bytes:
      #     the overlay writes the slot's own line, and every byte the operator typed that
      #     survives it is untouched.
      #
      #   * the `chrome` TLS preset's client hints (#1174, `Env.client_hints`), last, read off
      #     the User-Agent the first two passes left — so they agree with the UA the socket
      #     gets, whoever wrote it. NOT under `verbatim`, unlike the slot: a slot is named in
      #     the same command, while the preset is often a standing destination policy, and
      #     `--verbatim` / `verbatim:true` promise the bytes the operator typed, EXACTLY — three
      #     headers nobody typed broke that on every Chrome-UA request. A request that already
      #     names any `sec-ch-ua*` header is the operator's own set and gets nothing added.
      #
      # Header-only passes, the signature included, so Content-Length cannot move and the body
      # stays byte-exact (P7).
      #
      # PUBLIC, and that is the point. The first two passes ran INSIDE `send`, where no caller
      # could see their output — so every surface that RECORDS or REPORTS "the outbound
      # request" described the pre-seam draft: `gori run repeater send --record-history` and
      # MCP `send_request{record_history}` wrote a History flow with the slot's
      # `Authorization` line missing (and `$SESSION` still literal in it) while the socket
      # got both, and MCP's `effective_request` — documented as "the request actually put on
      # the wire" — was derived from the same pre-seam bytes. A flow recorded that way is not
      # the request that was sent: replay it, fuzz from it, or scan it and the identity gori
      # actually used is nowhere in the evidence. A caller now takes these bytes once, hands
      # them to `send_wire`, and records exactly what went out.
      #
      # The Fuzzer reaches the same seam through `Fuzz::Sender#send`, which runs the two passes
      # itself; its answer travels back on `Repeater::Result#wire` because a fuzz ROW must keep
      # showing the template (see `Fuzz::Result#wire`). Two shapes, one rule: what is recorded
      # is what was written.
      # ONE generation across both passes: the request's own `$GEN.UUID` and the active slot's
      # header overlay are two expansions of ONE outbound request, and a context per pass would
      # put two different ids on the same socket write.
      #
      # The session slot's before-send refresh (#1233) runs FIRST, before either pass: a slot
      # whose token is about to expire is re-authenticated here, so the `$NAME` pass below
      # already reads the rebound value. Here and not in `send_wire`, because every recording
      # surface takes `wire` first and hands its answer to `send_wire`. Not for a refresh step
      # itself (`refresh_slot`), which resolves as its own slot and writes no overlay.
      #
      # The slot's SIGNER (#2298) runs LAST, over what the other passes left, and under `verbatim`
      # as the overlay does: it is part of the slot. A request it cannot sign comes back unsigned
      # and closes this sender, so `scope_refusal` refuses it and everything grouped with it.
      def wire(bytes : Bytes) : Bytes
        gen = generation
        Gori::SessionRefresh.before_send(Gori::Env.active_slot_name) if overlay?
        bytes = expand_send(bytes, gen, @refresh_slot) if resolve_bindings?
        signed = identify(bytes, gen)
        return signed if signed.is_a?(Bytes)
        @unsigned ||= signed
        bytes
      end

      # Set once a request this sender was given could not be signed. Never cleared: a sender
      # lives for one send, or one group of them.
      @unsigned : String? = nil

      private def overlay? : Bool
        @refresh_slot.nil? && @slot_overlay
      end

      # The passes that follow the `$NAME` one: slot overlay, client hints, signature.
      private def identify(bytes : Bytes, gen : Gori::Env::Generation) : Bytes | String
        lower = @preserve_field_case && (@http2 || @http3)
        bytes = Gori::Env.overlay_slot(bytes, generation: gen, lower_names: lower) if overlay?
        bytes = Gori::Env.client_hints(bytes, gen) if @expand_bindings
        return bytes unless overlay?
        Gori::Env.sign_slot(bytes, @scheme, @host, @port, binary: @http2 || @http3, reframe_grpc: @reframe_grpc)
      end

      def send(bytes : Bytes) : Result
        if reason = admit
          return Result.new(Bytes.new(0), nil, nil, 0_i64, reason)
        end
        send_wire(wire(bytes), admitted: true)
      end

      # Send bytes that are ALREADY through `wire` — for a surface that has to hold the exact
      # slice the socket gets (to record it as a flow, or to report it back).
      #
      # Still through the shared gate, not a hand-rolled `send_block` beside it: this is the
      # door `gori run repeater send` and MCP `send_request` now use, and "may these bytes go
      # out" has to keep ONE implementation — `refusal` used to carry a second rule (see its
      # comment), and a copy here would walk past the next one added.
      #
      # `refusal_wired` and not `refusal`: the argument is already through `wire`, and
      # `refusal` would run the binding pass over it a SECOND time. That is not the no-op this
      # comment used to claim — see `refusal_wired`.
      #
      # `admitted`: the caller already took this send's budget slot (`admit`) before `wire`.
      def send_wire(wire : Bytes, cancel : Proc(Bool)? = nil, admitted : Bool = false) : Result
        if reason = wire_refusal(wire, cancel, admitted)
          return Result.new(Bytes.new(0), nil, nil, 0_i64, reason)
        end
        result =
          if @http3
            H3Engine.send(wire, scheme: @scheme, host: @host, port: @port,
              verify_upstream: @verify, sni: @sni, timeout: @timeout, overrides: @overrides,
              preserve_field_case: @preserve_field_case, reframe_grpc: @reframe_grpc,
              tls_preset: @tls_preset, cancel: cancel, sse: @sse)
          elsif @http2
            H2Engine.send(wire, scheme: @scheme, host: @host, port: @port,
              verify_upstream: @verify, sni: @sni, timeout: @timeout, overrides: @overrides,
              preserve_field_case: @preserve_field_case, reframe_grpc: @reframe_grpc,
              tls_preset: @tls_preset, cancel: cancel, sse: @sse)
          else
            Engine.send(wire, scheme: @scheme, host: @host, port: @port,
              verify_upstream: @verify, sni: @sni, timeout: @timeout, overrides: @overrides,
              tls_preset: @tls_preset, cancel: cancel, sse: @sse)
          end
        extract(wire, result)
        result
      end

      # Send a field-native h2 request: the operator's exact HPACK field list plus body, with
      # no h1-text carrier in between (see `H2Engine.send_fields`). Gated identically to `send`
      # on a request line synthesized from `:method`/`:path`, so a field-native send can no
      # more reach an out-of-scope target than a byte-authored one.
      #
      # Nothing on this path expands: the fields ARE the message and go to the encoder as
      # given. The synthetic line is built from `:method`/`:path`, which ARE operator-typed and
      # can hold a `$NAME` like any other path — so `Plan.build_field_native` constructs this
      # Sender with `expand_bindings: false`, or the gate would have decided about
      # `/api?SECRETTOKEN123=1` while `/api?$TOKEN=1` went on the wire.
      def send_fields(fields : Array({String, String}), body : Bytes?,
                      cancel : Proc(Bool)? = nil, admitted : Bool = false) : Result
        scope = @http3 ? H3Engine.field_scope_line(fields) : H2Engine.field_scope_line(fields)
        if reason = wire_refusal(scope, cancel, admitted)
          return Result.new(Bytes.new(0), nil, nil, 0_i64, reason)
        end
        # No SESSION SLOT overlay here, and this is a limit rather than an omission: a slot's
        # overlay is defined over HEADER LINES in an h1 text head (`SessionSlot.overlay_head`),
        # and a field-native send has no such carrier — that is the entire point of the path.
        # Applying it would mean a second implementation of the upsert/strip semantics over an
        # HPACK field list, which is the "two copies of one rule" this file's own history warns
        # about. An operator who wants an identity on these bytes writes the field. The slot's
        # signer does not run here either, for the same reason.
        # The same field list over either binary transport: QPACK and HPACK compress one model.
        result =
          if @http3
            H3Engine.send_fields(fields, body, scheme: @scheme, host: @host, port: @port,
              verify_upstream: @verify, sni: @sni, timeout: @timeout, overrides: @overrides,
              tls_preset: @tls_preset, cancel: cancel, sse: @sse)
          else
            H2Engine.send_fields(fields, body, scheme: @scheme, host: @host, port: @port,
              verify_upstream: @verify, sni: @sni, timeout: @timeout, overrides: @overrides,
              tls_preset: @tls_preset, cancel: cancel, sse: @sse)
          end
        extract(scope, result)
        result
      end

      def send_group(requests : Array(Bytes)) : Array(Result)
        # Per member, through the SAME seam `send` uses — a group is ONE connection carrying a
        # deliberate sequence, and every member of it goes out as the same identity.
        #
        # WIRED FIRST, then gated. The gate ran over the drafts and the seam then ran again per
        # member, so an N-request pipeline made 2N full-message passes and the two disagreed
        # wherever `expand_bindings` is not idempotent (`refusal_wired` names the case). One
        # pass each, and the verdict is taken on the bytes the pipeline will write.
        # `Plan#refusal` still predicts from the drafts, which is what lets a caller report the
        # block before printing anything.
        if reason = admit(requests.size)
          return requests.map { Result.new(Bytes.new(0), nil, nil, 0_i64, reason) }
        end
        requests = requests.map { |b| wire(b) }
        if reason = group_wire_refusal(requests)
          return requests.map { Result.new(Bytes.new(0), nil, nil, 0_i64, reason) }
        end
        results = Engine.send_pipeline(requests, scheme: @scheme, host: @host, port: @port,
          verify_upstream: @verify, sni: @sni, timeout: @timeout, overrides: @overrides,
          tls_preset: @tls_preset)
        # A member skipped after the connection died never went out: its slot comes back.
        refund_unsent(results, &.== Engine::PIPELINE_SKIPPED)
        # A group is ONE connection carrying a deliberate sequence, so every member is as
        # hand-authored as a lone `send` and every response is an equally legitimate source.
        # Later members win on a name both write, which is the wire order.
        requests.each_with_index { |b, i| results[i]?.try { |r| extract(b, r) } }
        results
      end

      # Fire N DISTINCT hand-authored requests as close to simultaneously as one process can —
      # the multi-endpoint race (#1236). Unlike `send_group` (one connection, a SEQUENTIAL
      # pipeline — smuggling / keep-alive desync), this puts every member on the wire in the
      # same narrow window: last-byte-sync over N dedicated connections on h1, the single-packet
      # attack over one connection on h2.
      #
      # Same seam discipline as `send_group`: WIRE each member once (binding + slot overlay,
      # never sanitized — P7), THEN gate the wired bytes, one blocked member refusing the whole
      # group (a race is one unit). The transport lives in `Engine.race_h1` / `H2Engine
      # .single_packet`; the caller has already resolved these members to ONE origin (this
      # Sender's), which the surface enforces before building the plan.
      def send_race(requests : Array(Bytes)) : Array(Result)
        if reason = admit(requests.size)
          return requests.map { Result.new(Bytes.new(0), nil, nil, 0_i64, reason) }
        end
        requests = requests.map { |b| wire(b) }
        if reason = group_wire_refusal(requests)
          return requests.map { Result.new(Bytes.new(0), nil, nil, 0_i64, reason) }
        end
        results =
          if @http3
            H3Engine.single_packet(requests, scheme: @scheme, host: @host, port: @port,
              verify_upstream: @verify, sni: @sni, timeout: @timeout, overrides: @overrides,
              preserve_field_case: @preserve_field_case, reframe_grpc: @reframe_grpc,
              tls_preset: @tls_preset)
          elsif @http2
            H2Engine.single_packet(requests, scheme: @scheme, host: @host, port: @port,
              verify_upstream: @verify, sni: @sni, timeout: @timeout, overrides: @overrides,
              preserve_field_case: @preserve_field_case, reframe_grpc: @reframe_grpc,
              tls_preset: @tls_preset)
          else
            Engine.race_h1(requests, scheme: @scheme, host: @host, port: @port,
              verify_upstream: @verify, sni: @sni, timeout: @timeout, overrides: @overrides,
              tls_preset: @tls_preset)
          end
        # A race refused for too few live connections withdrew every member before its last byte.
        refund_unsent(results, &.starts_with?(Engine::RACE_UNDERFILLED))
        # Every member is as hand-authored as a lone `send`, so each response is a legitimate
        # source for session-binding extraction — later members win on a name both write.
        requests.each_with_index { |b, i| results[i]?.try { |r| extract(b, r) } }
        results
      end

      # Hand back the budget slots of the group members whose error says they never went out.
      private def refund_unsent(results : Array(Result), & : String -> Bool) : Nil
        n = results.count { |r| (e = r.error) && yield e }
        @outbound.refund(n) if n > 0
      end

      def send_ws(upgrade : Bytes, messages : Array(WsEngine::OutMsg),
                  idle : Time::Span = WsEngine::DEFAULT_IDLE,
                  keep_key : Bool = false,
                  cancel : Proc(Bool)? = nil, deflate : Bool = false) : WsEngine::Result
        # Wired once, then gated on that slice — the HTTP path's discipline (see `send_group`).
        # This used to gate the draft and wire separately, so the handshake was passed through
        # the seam twice and the verdict could be taken on a URL the socket never got.
        if reason = admit(cancel: cancel)
          return WsEngine::Result.new(Bytes.new(0), [] of WsEngine::Message, 0_i64, reason)
        end
        wired = wire(upgrade)
        if reason = wire_refusal(wired, cancel, admitted: true)
          return WsEngine::Result.new(Bytes.new(0), [] of WsEngine::Message, 0_i64, reason)
        end
        # EXTRACTION is handshake-only — a WS frame is not an HTTP response and `TokenExtract`'s
        # five descriptors are all defined over one. INJECTION is not: the messages carry
        # `$NAME` as readily as the handshake does, the proxy's own WS path already resolves it
        # (`Rules` `RulePart::Ws`), and every surface that builds these frames runs `Env.expand`
        # over them — which by design covers env vars and NOT bindings. So a `$SESSION` in a
        # frame went out as those seven characters with the name bound; `expand_messages` below
        # is what fixed that. Unbound it stays literal, the same rule `refusal` now follows.
        # The HANDSHAKE takes the slot overlay (it is an HTTP request head, and the session a
        # WebSocket rides is chosen there); the message FRAMES do not, because a frame has no
        # header lines for a header overlay to write.
        #
        # Through `wire`, not a second copy of its two lines — which is what this was, and the
        # copy had already fallen behind: it expanded `$NAME` UNCONDITIONALLY, so everything
        # `evidence?` turns off for an HTTP send was still on for the handshake of a WS tab
        # seeded from the same capture, and `--verbatim` could not reach it either. The
        # refusal above reads the same slice, so the gate's URL and the socket's stay equal.
        WsEngine.send(wired, expand_messages(messages),
          scheme: @scheme, host: @host, port: @port, verify_upstream: @verify, sni: @sni,
          idle: idle, overrides: @overrides, keep_key: keep_key, tls_preset: @tls_preset,
          cancel: cancel, deflate: deflate)
      end

      # A persistent session (#1630) through the same refusal/admit sequence as `send_ws`, taken
      # ONCE, at connect: the session's later messages ride the socket this verdict admitted.
      # The h2 refusal reads the WIRED bytes (what the session would dial) and hands the budget
      # slot back like the scope refusal does. Operator messages get `expand_messages` per
      # send, as `send_ws` gives a script, and one budget slot each (`WsSession#send`).
      def open_ws(upgrade : Bytes, keep_key : Bool = false,
                  auto_replies : Array(WsSession::AutoReply) = [] of WsSession::AutoReply,
                  cancel : Proc(Bool)? = nil, gate : Proc(String?)? = nil) : WsSession::Opened
        if reason = admit(cancel: cancel)
          return WsSession::Opened.refused(reason)
        end
        wired = wire(upgrade)
        if reason = wire_refusal(wired, cancel, admitted: true)
          return WsSession::Opened.refused(reason)
        end
        if reason = WsSession.refusal(wired)
          @outbound.refund(1)
          return WsSession::Opened.refused(reason)
        end
        WsSession.open(wired, scheme: @scheme, host: @host, port: @port, verify_upstream: @verify,
          sni: @sni, overrides: @overrides, keep_key: keep_key, tls_preset: @tls_preset,
          cancel: cancel, auto_replies: auto_replies,
          expand: ->(m : WsEngine::OutMsg) { expand_messages([m]).first }, gate: gate,
          outbound: @outbound)
      end

      # Whole payload, not `expand_bindings`' head/body split: a WS frame has no head to take,
      # so nothing here is a message boundary and the value goes in as it was observed.
      #
      # LITERALNESS is per-SEND here and provenance is per-FRAME, which is why this reads
      # `expand_bindings?` and not `resolve_bindings?`: `--verbatim` / `verbatim:true` is the
      # operator saying every byte of this exchange is the message, while the two populations
      # a WS send mixes — seeded rows and a `--message` draft beside them — carry `evidence`
      # one frame at a time. The surfaces already stop their own `Env.expand` pass under the
      # flag (`ws_out_messages`, MCP's `out_messages`); this is the binding half they could
      # not reach, and without it a `$TOKEN` frame authored as a payload went out as the live
      # session token under the flag promising it would not.
      private def expand_messages(messages : Array(WsEngine::OutMsg)) : Array(WsEngine::OutMsg)
        return messages unless @expand_bindings
        messages.map do |m|
          next m if m.evidence # captured bytes: see `ws_message_refusal`
          expanded = Gori::Env.expand_bindings(String.new(m.payload), guard_boundary: false,
            generation: generation).to_slice
          # `m.shape` rides along. Rebuilding without it silently reset every frame a binding
          # touched back to FIN=1/RSV=0/fresh-mask — the exact shape this round exists to stop
          # being the only one.
          expanded == m.payload ? m : WsEngine::OutMsg.new(m.opcode, expanded, m.shape, m.evidence)
        end
      end

      # Offer this response to the binding table's extract rules.
      #
      # THIS class is the extraction source, and `Fuzz::Sender` deliberately is not. Not a
      # scope trim — a security argument: a sweep sends attacker-shaped payloads, and a
      # response echoing one back could rebind the operator's session to a payload-derived
      # value that is then injected into every subsequent request. The line between "a
      # deliberate send" and "an automated sweep" is one this codebase had already drawn,
      # exactly here, and reusing it beats inventing a second one.
      #
      # Best-effort: an extract rule must never be able to fail a send the operator made.
      private def extract(request : Bytes, result : Result) : Nil
        bindings = (@refresh_slot && @refresh_layer) || Gori::Env.layer.as?(Gori::Bindings)
        return unless bindings
        return if result.error
        # First line only (NOT `request_target_line`, which deliberately scans past blank
        # lines — this is evidence for an extract rule, not the scope gate's verdict). Read
        # off the slice so a large body is not copied into a String to look at its head.
        nl = request.index(0x0a_u8)
        parts = String.new(request[0, nl || request.size]).split
        subject = Gori::InterceptFilter::Subject.new(
          method: parts[0]? || "GET", host: @host, target: parts[1]? || "/",
          scheme: @scheme, status: result.response.try(&.status), port: @port)
        bindings.observe(result, subject, as_slot: @refresh_slot)
      rescue ex
        ::Log.warn { "extract rules skipped: #{ex.message}" }
      end
    end
  end
end
