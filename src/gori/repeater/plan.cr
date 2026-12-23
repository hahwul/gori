require "../env"
require "../host_overrides"
require "../outbound"
require "./engine"
require "./field_list"
require "./flow_request"
require "./grpc_fields"
require "./sender"
require "./transform"
require "./ws_engine"

module Gori::Repeater
  # The ceiling on a multi-endpoint race group (#1236). A race is sent WHOLE — never split —
  # so every surface refuses a group over this before any dial, the same rule the Fuzzer race
  # follows (`Fuzz::MAX_RACE_SIZE`). Set to the marked-sub-tab batch cap (`BATCH_SUBTAB_CAP`),
  # the TUI gesture that forms a race, since that is where the largest group comes from.
  MAX_RACE_MEMBERS = 20

  # One race member's dial signature: scheme, host, port, effective auto-Content-Length, SNI and
  # TLS preset. The group rides ONE Sender built from the anchor, so every member must share it.
  alias RaceSignature = {String, String, Int32, Bool, String?, String?}

  private RACE_SIGNATURE_FIELDS = {"origin", "origin", "origin", "Content-Length policy", "SNI", "TLS preset"}

  # A member's signature with the SNI as `Plan` reads it (`sni.presence`): a stored `""` dials
  # exactly like an unset SNI, so it must not split a group.
  def self.race_signature(scheme : String, host : String, port : Int32, auto_cl : Bool,
                          sni : String?, tls_preset : String?) : RaceSignature
    {scheme, host, port, auto_cl, sni.presence, tls_preset}
  end

  # The fields the members disagree on (`"SNI"`, `"origin and TLS preset"`), or nil when they
  # all share the first member's signature — so the refusal names what actually differs.
  def self.race_signature_difference(sigs : Array(RaceSignature)) : String?
    first = sigs.first
    differing = RACE_SIGNATURE_FIELDS.each_with_index.compact_map do |(name, i)|
      name if sigs.any? { |s| s[i] != first[i] }
    end.to_a.uniq!
    differing.empty? ? nil : differing.join(" and ")
  end

  # Why one option set cannot become a runnable send.
  #
  # The builder never writes the user-facing sentence: every surface phrases these in its
  # own idiom (`gori run repeater: could not determine a target host` vs the TUI's
  # `repeater: invalid target — use scheme://host[:port]/path`), and those strings are part
  # of each surface's contract. So `reason` is the machine-readable fact and the `message`
  # here is only a fallback for a caller that has nothing better to say.
  class PlanError < Exception
    enum Reason
      # No request wire at all (an empty group).
      NoRequest
      # Neither an explicit target, nor one carried by the seeding flow / saved session.
      NoTarget
      # A target was given but no usable host/port came out of it (`detail` = the
      # Env-expanded string that failed, for surfaces that quote it back).
      BadTarget
      # The target's scheme is one the repeater engines cannot dial (`detail` = the scheme).
      UnsupportedScheme
      # The request, the target or the SNI still names an env var that resolves to
      # nothing, so the send would put the token's own characters on the wire (`detail` =
      # the unresolved tokens, prefixed and comma-joined, for surfaces that quote back).
      UnresolvedEnv
      # The per-send TLS fingerprint override names a preset gori does not have (`detail` =
      # the name as typed). Refused rather than ignored: an unknown name applies NOTHING, so
      # the send would go out with gori's bare OpenSSL hello while the operator believed a
      # browser's was — the same reasoning `Settings.parse_tls_preset` gives for keeping an
      # unknown destination-rule preset verbatim, except that a per-send override has no
      # startup warning to catch it.
      TlsPreset
      # The requested method change or body conversion (`PlanOptions#transform`) cannot be done
      # faithfully. `message` is `Transform::Refused`'s reason, written to be shown as it is.
      Transform
    end

    getter reason : Reason
    getter detail : String?

    def initialize(@reason : Reason, message : String, @detail : String? = nil)
      super(message)
    end

    # The sentence when `Plan.build` refused HTTP/3 for this target (#825), or nil: the
    # scheme is cleartext, or this binary has no QUIC. Told apart by the message rather than
    # a new `Reason` (every surface `case`s the enum exhaustively), as `mint_refusal` is. A
    # surface that words `reason` itself asks this first: "invalid target" or "use http://
    # or https://" would send the operator to fix a target that is not what is wrong.
    def http3_refusal : String?
      message if Repeater::H3Engine.plan_refusal?(message)
    end

    # The sentence when `Plan.build` refused a `$GEN` token that cannot mint (#1591), or nil.
    # Told apart from a dial value's unresolved `$GEN` by the message rather than a new
    # `Reason`, which every surface `case`s exhaustively: a token in a target or SNI is refused
    # by position, and "set TOTP_SECRET" would not fix it.
    def mint_refusal : String?
      return nil unless reason.unresolved_env?
      sentence = Env.mint_refusal(detail)
      sentence == message ? sentence : nil
    end
  end

  # A pre-resolved dial origin, for a surface that already parsed and validated one.
  #
  # MCP's `url`/`raw` path is the only such caller, and the reason is expansion, not
  # validation: `MCP::RequestBuilder` has already run `Env.expand` over the url, so rebuilding
  # a target string from its parts and feeding it back through `resolve_origin` — which
  # expands again — would DOUBLE-expand a host whose value came from a `$KEY`. That is the
  # same failure `Fuzz::Plan` was written to end (DESIGN.md §7). Skipping the round-trip also
  # keeps `RequestBuilder`'s stricter checks (port range, CR/LF in the authority) as the only
  # ones that ran, rather than layering a second, looser parse on top.
  record Origin, scheme : String, host : String, port : Int32

  # A normalized, surface-independent description of ONE hand-authored send.
  #
  # Each surface's remaining job is to parse ITS OWN input format into this — `OptionParser`
  # plus a flow/session row for `gori run repeater`, the JSON args hash for MCP, editor state
  # for the TUI tab — and nothing else. Everything downstream (env expansion, the
  # Content-Length policy, WebSocket detection, target parsing, SNI, host overrides, and the
  # `Sender` construction that used to drift between the three copies) belongs to `Plan.build`.
  struct PlanOptions
    # The request wire(s). More than one ONLY for a group of marked sub-tabs, which rides a
    # single connection and is therefore one plan, not several.
    property requests : Array(Bytes)
    # Run `Env.expand_wire` over each request. False when the surface already produced final
    # bytes and a second pass would DOUBLE-expand (a `$KEY` whose value itself looks like a
    # token): the TUI editor's hex / gRPC / decode / §…§ modes each own their byte semantics,
    # and MCP's `RequestBuilder` expands while it builds.
    property? expand_request : Bool
    # Resolve a DECLARED session binding (`$NAME` → the value an extract rule observed) at the
    # SEND seam, `Repeater::Sender#wire`. Default ON, because that seam is where `Plan` says a
    # declared binding belongs: `expand_requests` below deliberately leaves one for it so that
    # a Repeater tab carrying `Authorization: Bearer $SESSION` picks up the LIVE identity on
    # every send rather than freezing whichever value was held when the tab was built.
    #
    # A surface sets it OFF for `--verbatim` / `verbatim:true`, and that flag is the reason
    # this field exists. `verbatim` promises "no `$VAR` expansion"; it delivered that for
    # project env vars — `expand_request: false` above switches the BUILDER pass off — and the
    # send seam substituted a declared binding anyway, so a stored `GET /api?$TOKEN=1` reached
    # the origin as `GET /api?SECRETTOKEN123=1` under the flag that says it will not. The two
    # intentions genuinely collide (a tab's `$SESSION` wants the live value; verbatim says
    # these bytes are the message) and the collision was being resolved silently in favour of
    # the binding, in the direction that puts a real credential in a position the operator
    # chose as a PAYLOAD, and in the target's access log.
    #
    # A SEPARATE field rather than `evidence: verbatim`, which reaches the same seam and would
    # have worked: `evidence?` is PROVENANCE, and a `--verbatim` send is the operator's own
    # draft — using the provenance word for literalness would make every later reader of
    # `evidence?` wrong about who wrote the bytes. `Sender` ANDs the two (`resolve_bindings?`);
    # nothing else has to know there are two.
    #
    # It does NOT switch off the session-slot overlay, which answers a different question —
    # see `Sender#wire`. It is also INERT on the field-native h2 path, which forces it false
    # whatever a surface passes (`build_field_native` says why), the way that path already
    # drops `preserve_field_case`, `evidence` and `reframe_grpc`: a field list is the message
    # and nothing there expands.
    property? expand_bindings : Bool
    # Recompute Content-Length over the (possibly expanded) body. Off keeps a deliberately
    # hand-set CL — `repeater create --no-auto-cl`, and `gori run repeater -H "Content-Length: N"`,
    # both of which exist for CL-mismatch / request-smuggling testing.
    property? auto_content_length : Bool
    # A pre-resolved origin, which wins over `target` / `default_target` when set.
    property origin : Origin?
    # An explicit target, which wins over `default_target` when non-blank.
    property target : String?
    # The origin the seeding flow or saved session implies, when there is one.
    property default_target : String?
    # Offer the independent-message permessage-deflate profile for scripted WebSocket sends.
    property? ws_deflate : Bool
    # Dial over HTTP/2. Ignored on the WebSocket path: `WsEngine` reads the transport off the
    # handshake bytes themselves (an `Upgrade:` head is h1, an extended CONNECT is h2), because
    # a flag beside the bytes could disagree with them.
    property? http2 : Bool
    # Dial over HTTP/3 (QUIC). Wins over `http2?`; a surface refuses the pair before it gets
    # here. Ignored on the WebSocket path for `http2?`'s reason, and because gori has no
    # RFC 9220 (WebSocket over HTTP/3) client: a handshake always rides TCP.
    property? http3 : Bool
    # TLS SNI override, BEFORE `Env.expand` — the builder owns the expansion so it happens
    # on every surface (MCP's flow path and the TUI both used to skip it).
    property sni : String?
    # Verify the upstream TLS certificate.
    property? verify : Bool
    # Per-operation connect/read/write timeout, or nil for the engine defaults.
    property timeout : Time::Span?
    # When to stop reading an event-stream response (#1631), or nil to read it to the capture
    # ceiling or the idle timeout. A single send (`send_wire` / `send_fields`) honours it; a
    # group or a race does not. The surface picks the default (`StreamBound.resolve`).
    property sse : StreamBound?
    # The project's hostname overrides, or nil when the surface has no project to load them
    # from. Only a surface can reach a Store (or the live `Session#host_overrides`), so this
    # is passed in rather than loaded.
    property overrides : Gori::HostOverrides?

    # PER-SEND TLS fingerprint override (#844): the name of a `Settings::TLS_PRESETS` entry
    # this send should present, or nil to use whatever the destination policy already says.
    # `build` refuses an unknown name before anything dials — see `PlanError::Reason::Tls`.
    property tls_preset : String?

    # Replay of a CAPTURED flow: keep the stored Content-Length byte-exact, and recompute it
    # ONLY where env expansion changed the body's length. Distinct from `auto_content_length`,
    # which is the repeater's explicit operator toggle ("keep CL matching the body I typed")
    # and must keep recomputing unconditionally. A flow's bytes are evidence, not a draft.
    property? resync_cl_after_expansion : Bool

    # PROVENANCE: these request bytes are stored EVIDENCE (a captured flow, or a flow gori
    # recorded from a direct send), not a request the operator is DRAFTING in an editor.
    #
    # One signal rather than several, because every draft-time policy on this path is off for
    # the same reason and they had already drifted apart across the surfaces:
    #
    #   * the unresolved-`$KEY` refusal. A stored head is full of `$` that no one typed —
    #     OData `$filter`/`$top`, MongoDB `$where`, `$IFS` shell probes, `$user.name` SSTI,
    #     a PHP/JS cookie — and refusing them made those captures unreplayable, while the
    #     refusal's own remedy ("set the variable") would have SUBSTITUTED a value and sent a
    #     different request. A surface still checks its OPERATOR-TYPED parts itself.
    #   * the head's CRLF normalization. It exists because the TUI/Miner editors hold a
    #     request as a line buffer whose fresh lines end in LF; a captured head is already
    #     exact wire bytes, so normalizing can only CHANGE them — promoting a bare-LF
    #     terminator (a front-end/back-end desync primitive gori stores byte-exact) into an
    #     ordinary conformant request.
    #   * `$KEY` SUBSTITUTION ITSELF. This one was left running, and it is the same argument
    #     one step further: a project that happens to define `filter` (or `top`, `where`,
    #     `token`, `user` — ordinary names) rewrote `GET /api?$filter=…` into
    #     `GET /api?PWNED=…` on the wire and then re-framed Content-Length so the corrupted
    #     request looked self-consistent, while MCP's flow path — which reaches the same
    #     end state through `expand_request: false` — sent the stored bytes. Two surfaces,
    #     one flow id, different requests. A capture is replayed as recorded or not at all.
    #
    # A surface that merges OPERATOR-TYPED overrides into evidence bytes (`gori run
    # repeater <flow-id>`'s `-H`/`-b`) must therefore expand those at ITS OWN merge seam,
    # where it still knows which bytes are the operator's. `expand_request: false` remains
    # the separate "already final, do not expand" knob for a surface whose bytes are a
    # DRAFT it expanded itself (MCP's `RequestBuilder`, the TUI editor's byte modes).
    property? evidence : Bool

    # The names the EVIDENCE bytes ARRIVED with, for a surface that knows them — provenance per
    # NAME at the SEND seam, where `$BIND`/`$GEN` resolve. nil keeps `evidence?`'s blanket skip.
    #
    # The sibling for the env-var pass is not a field here but a narrowed TABLE the surface
    # hands over already subtracted (`RepeaterView#operator_env_vars`, and `Fuzz::PlanOptions#env_vars`
    # one tree over). The send pass cannot be served that way — GEN resolves from a fixed
    # catalog with no table to subtract from, and it must mint AT the socket — so the names
    # travel instead. See `Sender#evidence_literals` for what went out without them.
    #
    # INERT on the field-native h2 path for the same reason `expand_bindings` is: nothing there
    # expands (`build_field_native`).
    property evidence_literals : Set(String)?

    # h2 ONLY: put field names on the wire with the case the operator typed. Off by default
    # because the h1 head text is both a wire format and the paste buffer — a request copied
    # from Burp or curl is conventionally title-cased and h2 requires lowercase (RFC 9113
    # §8.2.1), so verbatim case would kill the stream of every ordinary `--http2` send. A
    # surface turns it on under `--verbatim` / MCP `verbatim:true`, where the bytes ARE the
    # message and an uppercase name is the §8.2.1 conformance probe rather than a paste
    # artifact.
    # Ignored on the h1 path, which has always been byte-exact.
    property? preserve_field_case : Bool

    # h2 ONLY: recompute the body's 5-byte gRPC length prefix over the body actually being
    # sent (`Proxy::H2::Grpc.reframe_body`). DEFAULT FALSE, and that default is the point:
    # P7 says a prefix an edit left stale is the operator's bytes — a deliberately-wrong
    # length prefix is one of the standard gRPC parser tests — so gori REPORTS it
    # (`Fuzz::Progress#grpc_stale`, the Repeater transcript's framing note) and does not
    # repair it. The opt-in is for the other operator: the one who hex-edited a message body
    # and wants the declaration to follow it rather than having the origin reject the call.
    #
    # h2 only, because the h1 path is byte-exact by construction — `Engine.send` never parses
    # the request it is handed, so there is no head/body split there to hang this off, and
    # inventing one would put a fourth wire-request parser in the tree. gRPC-Web over h1 keeps
    # the byte-exact behaviour it has always had. Reframing is size-preserving either way, so
    # a Content-Length is never invalidated by it.
    #
    # Applied at the SEND seam (`H2Engine.parse_request`), not here, so it also covers a body
    # that `Env.expand_bindings` changed on the way out — the one thing that can re-stale a
    # prefix after this builder has run.
    property? reframe_grpc : Bool

    # h2 ONLY: the EXACT HPACK field list to encode, bypassing the h1-text carrier entirely.
    # When set it WINS over `requests` and forces http2 — the operator supplies :method,
    # :path, :scheme, :authority and every regular field verbatim, so the shapes h1 head text
    # cannot hold (a duplicate pseudo-header, a pseudo AFTER a regular field, a :scheme that
    # disagrees with the connection, :protocol per RFC 8441, an unknown pseudo, a leading-space
    # value — `HeadCodec.h1_faithful?` is the loss set) become sendable. The body rides in
    # `h2_body`. None of the byte-path normalization (env expansion, Content-Length resync,
    # version-line downgrade, field-case fold) applies: the fields are the message.
    property h2_fields : Array({String, String})?
    property h2_body : Bytes?

    # A session slot's REFRESH step (#1233): the request goes out AS this slot without the slot
    # being active — its `$BIND.*` resolve out of this slot's table, its response rebinds this
    # slot's claimed rules, and the slot's header overlay is NOT written (the login request
    # must not carry the stale credential it is replacing). nil everywhere else. See
    # `Sender#refresh_slot`.
    property refresh_slot : String?
    # The binding table to send with instead of the open project's (`Sender`'s `@layer`): the
    # refreshing project's own for `refresh_slot`, which a project switch would replace under
    # `Env.layer`, or a Steps run's own copy.
    property layer : Gori::Bindings?

    # Write the active session slot's overlay at the send seam (`Sender#slot_overlay?`). Off only
    # for the Repeater tab's redirect hop that left the site, which the TUI sends through its
    # ordinary `^R` path rather than `Plan#for_redirect` (DESIGN.md §7, 2026-11-29).
    property? slot_overlay : Bool

    # An operator-requested rewrite of the request before anything else runs (`Transform`,
    # DESIGN.md §7, 2026-11-29): change its method and/or convert its body. nil sends the
    # request as built. Applied ONCE, in `build`, ahead of the env pass `build` runs and of the
    # send seam's binding pass, so a token in a moved or converted value still expands (a
    # surface that expanded its bytes itself — `gori run send`, MCP's `url`/`raw` — hands over
    # expanded text). Refused on a send group, a WebSocket handshake and the field-native path,
    # which have no single request text to rewrite.
    property transform : Transform::Spec?

    def initialize(@requests : Array(Bytes) = [] of Bytes,
                   *,
                   @expand_request : Bool = true,
                   @expand_bindings : Bool = true,
                   @auto_content_length : Bool = true,
                   @resync_cl_after_expansion : Bool = false,
                   @evidence : Bool = false,
                   @evidence_literals : Set(String)? = nil,
                   @preserve_field_case : Bool = false,
                   @reframe_grpc : Bool = false,
                   @h2_fields : Array({String, String})? = nil,
                   @h2_body : Bytes? = nil,
                   @origin : Origin? = nil,
                   @target : String? = nil,
                   @default_target : String? = nil,
                   @http2 : Bool = false,
                   @http3 : Bool = false,
                   @sni : String? = nil,
                   @verify : Bool = true,
                   @timeout : Time::Span? = nil,
                   @overrides : Gori::HostOverrides? = nil,
                   @tls_preset : String? = nil,
                   @refresh_slot : String? = nil,
                   @layer : Gori::Bindings? = nil,
                   @sse : StreamBound? = nil,
                   @ws_deflate : Bool = false,
                   @slot_overlay : Bool = true,
                   @transform : Transform::Spec? = nil)
    end
  end

  # A ready-to-send repeater job: THE only place a `Repeater::Sender` is constructed.
  #
  # The sequence *expand → Content-Length policy → WebSocket detection → target parse →
  # SNI → host overrides → sender* used to exist five times over (`gori run repeater` for a
  # flow and for a saved session, MCP `send_request` and `send_websocket`, and the TUI's
  # ^R / group / WS paths), and the copies had drifted:
  #
  #   * MCP's flow path never ran `Env.expand` over the captured SNI, so a `$SNI_HOST` var
  #     reached the TLS handshake literally there while `gori run repeater` expanded it.
  #   * The TUI never applied the project's host overrides at all (#367) — the same run
  #     through `gori run repeater` was pinned to the operator's IP and the TUI's was not.
  #   * `port <= 0` was rejected only by MCP `send_websocket`; the other four dialed it.
  #
  # One builder makes those answers the same by construction.
  #
  # `outbound` is an ARGUMENT, never built here: Layer-1 strictness differs per surface on
  # purpose (`Outbound.agent` / `.cli` / `.interactive`, DESIGN.md §7), and constructing one
  # in here would silently collapse that distinction into whichever policy was hard-coded.
  struct Plan
    getter sender : Sender
    # The final wire bytes, in send order. Size > 1 only for a group (one connection, a race or a timing pair).
    getter requests : Array(Bytes)
    getter scheme : String
    getter host : String
    getter port : Int32
    getter? ws_deflate : Bool
    getter? http2 : Bool
    getter? http3 : Bool
    # The request is a WebSocket handshake — an RFC 6455 upgrade or an RFC 8441 extended
    # CONNECT — so it must go out through `send_ws` (a plain one-shot would re-issue the
    # handshake and report its 101/2xx having exchanged no frames).
    getter? websocket : Bool
    # The expanded SNI host, or nil to present the dialed host.
    getter sni : String?
    # See `PlanOptions#preserve_field_case?`. Carried on the plan (not only inside the
    # `Sender`) so a surface that REPORTS the wire request can encode the same fields the
    # send will — MCP's `effective_request` is derived that way.
    getter? preserve_field_case : Bool
    # See `PlanOptions#reframe_grpc?`. Carried on the plan (not only inside the `Sender`) so
    # `with_requests` can hand the same policy to a post-assembly rewrite, and so a surface
    # that REPORTS the wire can ask `H2Engine.encoded_request` for the bytes the send will
    # actually put on it.
    getter? reframe_grpc : Bool

    # The field-native request (see `PlanOptions#h2_fields`), or nil for the ordinary byte
    # path. When present, `send` encodes THESE fields rather than `bytes`, and the surfaces
    # that REPORT the wire render the faithful `H2Engine.field_dump` off them rather than the
    # lossy h1 projection. `requests` still holds one synthetic scope line so `refusal` and
    # the scope gate work unchanged.
    getter h2_fields : Array({String, String})?
    getter h2_body : Bytes?

    # The validated per-send TLS fingerprint override (#844), or nil. Carried on the plan
    # and not only inside the `Sender` for the same reason `preserve_field_case?` is: a
    # surface that REPORTS what this send did has to be able to name the handshake that
    # produced it, and deriving it a second time from the options would be a second answer.
    # It is only meaningful on an https target — a plaintext leg has no ClientHello.
    getter tls_preset : String?

    # What `PlanOptions#transform` did to the request, one sentence each (or why it changed
    # nothing), so a surface can say the request that went out is not the one it named. nil when
    # no transform was asked for.
    getter transformed : Array(String)?

    # What `apply_rules` changed (`RequestRules.apply`), for the History row's rule provenance.
    property rewrite : Store::Rewrite? = nil
    # The rules `apply_rules` did not apply to this request, each with why (`RequestRules.apply`).
    property skipped_rules : Array(SkippedRule) = [] of SkippedRule

    # `rule` names the SCOPE ("project rule #3 · …"): the two stores number rules apart.
    record SkippedRule, rule_id : Int64, rule : String, reason : String

    # What this plan's sends bound or missed, and the `$BIND` tokens that went out as text.
    delegate extracted, unresolved_bind, to: @sender

    def initialize(@sender : Sender, @requests : Array(Bytes), @scheme : String,
                   @host : String, @port : Int32, @http2 : Bool,
                   @websocket : Bool, @sni : String?, @preserve_field_case : Bool = false,
                   @h2_fields : Array({String, String})? = nil, @h2_body : Bytes? = nil,
                   @reframe_grpc : Bool = false, @tls_preset : String? = nil,
                   @ws_deflate : Bool = false, @transformed : Array(String)? = nil,
                   @http3 : Bool = false)
    end

    # The message goes out as a FIELD LIST — HTTP/2 or HTTP/3 — and not as the request text.
    # Everything that depends on the message model rather than on the transport asks this:
    # what a recorder files, whether the version line is corrected for an h1 socket.
    def field_framed? : Bool
      @http2 || @http3
    end

    # The version token this plan's request is recorded under, or nil for "whatever the
    # request line says" (an HTTP/1.x send records its own line).
    def http_version : String?
      @http3 ? "HTTP/3" : (@http2 ? "HTTP/2" : nil)
    end

    # The single request's wire bytes (the first, for a group).
    def bytes : Bytes
      @requests.first
    end

    # The reason this send may not go out, or nil to proceed. Covers EVERY request in the
    # plan: a group rides one connection, so one blocked member refuses the whole batch
    # rather than sending a partial, misleading sequence.
    def refusal : String?
      @sender.group_refusal(@requests)
    end

    def send : Result
      if fields = @h2_fields
        @sender.send_fields(fields, @h2_body)
      else
        @sender.send(bytes)
      end
    end

    # This plan's single request AS THE SOCKET WILL GET IT — `bytes` plus the send seam's own
    # two passes (`Sender#wire`: the `$NAME` binding pass, then the active session slot's
    # header overlay). `bytes` is the assembled DRAFT; this is the message.
    #
    # A surface that RECORDS the send as a History flow, or REPORTS what went out, must read
    # THIS and not `bytes` — see `Sender#wire` for the flows that were written without the
    # identity gori sent them under. Take it once and hand it to `send_wire`, so the recorded
    # bytes and the sent bytes are the same slice rather than two runs of a seam whose binding
    # values can rotate between them.
    #
    # FIELD-NATIVE (`h2_fields`) has no h1 carrier and takes no overlay (`Sender#send_fields`
    # says why), so this is the synthetic scope line — of no use to a recorder, which reads
    # `h2_fields` directly for that case.
    def wire_bytes : Bytes
      @h2_fields ? bytes : @sender.wire(bytes)
    end

    # `wire` (from `wire_bytes`) as the request TEXT a recorder files. On h1 it is the wire. On
    # an h2 byte-path send the text is only the encoder's input — it resolves `:path`, folds
    # `Host:` into `:authority` and lowercases names — so this is `H2Engine.encoded_request`,
    # the fields that go out. Falls back to `wire` when the encoding raises: the send hits the
    # same refusal and reports it. Field-native has no text here at all (see `wire_bytes`).
    def recorded_request(wire : Bytes) : Bytes
      return wire unless field_framed? && @h2_fields.nil?
      if @http3
        H3Engine.encoded_request(wire, scheme: @scheme, host: @host, port: @port,
          preserve_field_case: @preserve_field_case, reframe_grpc: @reframe_grpc)
      else
        H2Engine.encoded_request(wire, scheme: @scheme, host: @host, port: @port,
          preserve_field_case: @preserve_field_case, reframe_grpc: @reframe_grpc)
      end
    rescue Gori::Error
      wire
    end

    # The request a one-shot send saves as a Repeater session, given its `wire_bytes`. With a
    # session slot active that is the WIRE: the overlay (and the slot's own `$BIND` table) chose
    # who the send was, and `bytes` still names the captured identity, so the row would hold one
    # user's cookie beside another user's response. With none active it stays `bytes`, whose
    # `$BIND.*` references a later resend resolves afresh.
    def replay_request(wire : Bytes) : Bytes
      Env.active_slot_name ? wire : bytes
    end

    # Send bytes already taken from `wire_bytes`. Field-native ignores them, for the reason
    # `wire_bytes` states. `admitted`: the caller took the budget slot first (`admit`).
    def send_wire(wire : Bytes, cancel : Proc(Bool)? = nil, admitted : Bool = false) : Result
      if fields = @h2_fields
        @sender.send_fields(fields, @h2_body, cancel, admitted)
      else
        @sender.send_wire(wire, cancel, admitted)
      end
    end

    # This send's project-budget slot, taken BEFORE `wire_bytes` so a wait for the rate cannot
    # age what the wire pass mints (`Sender#admit`). Then `send_wire(…, admitted: true)`.
    def admit(cancel : Proc(Bool)? = nil) : String?
      @sender.admit(cancel: cancel)
    end

    def send_group : Array(Result)
      @sender.send_group(@requests)
    end

    # Fire every request in the plan as a synchronized RACE — distinct requests on the wire in
    # one narrow window (h1 last-byte-sync, h2 single-packet), the multi-endpoint TOCTOU
    # primitive (#1236). The members share this plan's ONE origin (the surface resolved them to
    # it); `refusal` above already covers the whole group.
    # Each member as Layer 1 must judge it: through the seam's binding pass, so a `$BIND.*`
    # path is asked about where it goes, not as authored (`Sender#predict`). Field-native h2
    # does not expand. The sender re-checks the real wire, which a refresh may still move.
    def scope_requests : Array(Bytes)
      @h2_fields ? @requests : @requests.map { |r| @sender.predict(r) }
    end

    def send_race : Array(Result)
      @sender.send_race(@requests)
    end

    # `keep_key` sends the operator's own `Sec-WebSocket-Key` header instead of a fresh one.
    # A send-time argument rather than a `PlanOptions` field: it changes nothing about the
    # target, the scope verdict or the assembled bytes — only which of the head's own lines
    # survives — so it has no business in the builder the scope gate reads.
    def send_ws(messages : Array(WsEngine::OutMsg),
                idle : Time::Span = WsEngine::DEFAULT_IDLE,
                keep_key : Bool = false,
                cancel : Proc(Bool)? = nil) : WsEngine::Result
      @sender.send_ws(bytes, messages, idle, keep_key, cancel, deflate: @ws_deflate)
    end

    # The persistent counterpart of `send_ws` (#1630): one gated connect, then a `WsSession`
    # the surface sends on and closes. `keep_key` is send-time for the reason above.
    # `gate` is the per-send Layer-2 re-check the session runs before every operator message
    # (#1630). A surface passes `-> { refusal }` so a Sandbox turned on mid-session closes
    # the socket; the throttled scope reload lives in `Outbound#send_block`, which `refusal`
    # reaches. An exclude alone passes it, as it passes any hand-authored send. Omit it and the session is gated only at the open, as `send_ws` is per exchange.
    def open_ws(keep_key : Bool = false,
                auto_replies : Array(WsSession::AutoReply) = [] of WsSession::AutoReply,
                cancel : Proc(Bool)? = nil, gate : Proc(String?)? = nil) : WsSession::Opened
      @sender.open_ws(bytes, keep_key, auto_replies, cancel, gate)
    end

    # The same target and gated dialer carrying different wire bytes — for a surface that
    # rewrites the request AFTER assembly: MCP's opt-in Match&Replace parity, whose rules key off
    # the dialed host (not known until the plan resolved it, so the rewrite cannot happen before
    # `build`), and `Timing.run`, which swaps a race pair's release order every other pair.
    #
    # Reusing the SAME `Sender` is the point: the scope verdict was taken against this
    # origin, and a rewrite must not be able to move the dial target out from under it.
    # `websocket?` IS re-derived, because a rule that adds or strips `Upgrade: websocket` (or
    # the `X-Gori-Protocol` marker an RFC 8441 handshake carries) would otherwise leave the
    # plan classified against bytes it no longer carries.
    #
    # EVERY OTHER FIELD IS COPIED, and that is a rule rather than a list: this is a
    # copy-with-new-bytes, so a field the copy forgets is one the SEND still applies (it
    # lives on the reused `Sender`) while the plan REPORTS it gone. `tls_preset` was
    # forgotten for exactly that reason — the send presented the chrome hello it was told
    # to, and `send_request`'s `tls_preset` field and the repeater row it saves both came
    # back empty, so a later `repeater send` on that saved session dialed a different
    # handshake from the one that produced the answer it was saved with. Reproduced against
    # a raw-socket origin: `apply_rules:true` + `tls_preset:"chrome"` + `save_as_repeater`
    # wrote `tls_preset = NULL`, while the identical call whose rules did not fire wrote
    # `chrome`. `h2_fields`/`h2_body` ride along for the same reason: dropping them would
    # turn a field-native plan into a byte plan whose `requests` is only the synthetic scope
    # line — the rewrite would be sent INSTEAD of the operator's field list. (MCP declines
    # to offer Match&Replace on a field-native plan at all, so nothing exercises that today;
    # carrying them is what keeps the next caller from having to know.)
    def with_requests(requests : Array(Bytes)) : Plan
      raise PlanError.new(PlanError::Reason::NoRequest, "no request to send") if requests.empty?
      Plan.new(sender: @sender, requests: requests, scheme: @scheme, host: @host,
        port: @port, http2: @http2, http3: @http3,
        websocket: WsEngine.replayable?(String.new(requests.first)), sni: @sni,
        preserve_field_case: @preserve_field_case, h2_fields: @h2_fields, h2_body: @h2_body,
        reframe_grpc: @reframe_grpc, tls_preset: @tls_preset, ws_deflate: @ws_deflate,
        transformed: @transformed)
    end

    # The plan for a redirect hop off this one (`Redirect.follow`): the hop's bytes and dial
    # origin, through `outbound` (a scope waiver covers only the origin the caller named, so the
    # chain hands a gate without it for any other), with every other setting this plan's sender
    # had. Two things do not cross: an SNI override when the hop changes HOST — it named the
    # certificate of the host the operator dialled — and, when the hop leaves the site, the
    # active session slot's overlay (`Sender#slot_overlay?`).
    #
    # Built here and not through `build`: the hop's bytes are this plan's, already through every
    # draft-time pass `build` would run (env expansion, Content-Length policy, the version line),
    # and running them again would re-expand text the first pass produced.
    def for_redirect(hop : Redirect::Hop, outbound : Gori::Outbound) : Plan
      sni = hop.host.compare(@host, case_insensitive: true) == 0 ? @sni : nil
      sender = @sender.retarget(outbound, scheme: hop.scheme, host: hop.host, port: hop.port,
        sni: sni, slot_overlay: hop.credentials_kept)
      Plan.new(sender: sender, requests: [hop.request], scheme: hop.scheme, host: hop.host,
        port: hop.port, http2: @http2, http3: @http3, websocket: false, sni: sni,
        preserve_field_case: @preserve_field_case, reframe_grpc: @reframe_grpc,
        tls_preset: @tls_preset)
    end

    # The active session slot this plan's send will NOT write (a hop that left the site), or nil.
    def withheld_slot : String?
      @sender.slot_overlay? ? nil : Env.active_slot_name
    end

    def self.build(options : PlanOptions, outbound : Gori::Outbound) : Plan
      # Field-native is a separate assembly with no bytes to expand, re-frame or version-fix —
      # kept fully off the byte path below so an ordinary `--http2` send is byte-for-byte what
      # it was, and a field list never accidentally acquires a normalization it opted out of.
      if fields = options.h2_fields
        return build_field_native(options, outbound, fields)
      end

      scheme, host, port = resolve_origin(options)

      raise PlanError.new(PlanError::Reason::NoRequest, "no request to send") if options.requests.empty?
      options, transformed = transform_requests(options)
      # The DRAFT-TIME policies — head CRLF normalization and `$KEY` substitution itself —
      # are off for evidence. See `PlanOptions#evidence?`.
      #
      # A third used to live here: a refusal when a `$KEY` in the HEAD resolved to nothing
      # (#519). It is gone, and with it `PlanOptions#refuse_unresolved_env?`, which existed
      # only to switch it off for `--verbatim`. A `$NAME` with no value is a literal string
      # on the wire at every seam now (see `Env::Escape`) — which is what `verbatim` always
      # wanted, and what a GraphQL `?query=…$id…`, a Mongo `$where` header and a JSON Schema
      # `$ref` need in order to be sendable at all. The one exception is the namespaced
      # `$ENV.X`, which is never such text and is refused in a draft (#1666, `expand_requests`).
      draft = !options.evidence?
      wires = expand_requests(options, draft)

      # Detect the handshake on the FINAL wire, not the stored text: the bytes that decide
      # which engine runs must be the bytes that go out, or a `$KEY` expanding into the
      # `Upgrade: websocket` header would pick the h1 engine and silently exchange nothing.
      #
      # `replayable?` and not `upgrade_request?`: an RFC 8441 extended CONNECT (#733) is the
      # OTHER handshake for the same protocol, and `WsEngine.send` reads the transport off
      # these same bytes. So this stays one question — "must this go out through `send_ws`?" —
      # and the engine, not the plan, decides how the socket is opened.
      websocket = WsEngine.replayable?(String.new(wires.first))
      # A handshake carries no body, and all three surfaces have always sent it verbatim —
      # `resync_content_length` never touches a bodyless request either way (no ADD, and an
      # existing header still gets rewritten), but a captured upgrade that happened to carry
      # a Content-Length would still be resynced, so skip the pass rather than rely on that.
      if !websocket
        if options.auto_content_length?
          wires = wires.map { |b| FlowRequest.resync_content_length(b) }
        elsif options.resync_cl_after_expansion?
          # Byte-exact unless expansion just changed the body's length. A no-op whenever
          # nothing expanded (`evidence?`, or `expand_request: false`), which is now every
          # flow-replay caller — it stays wired because the flag means "the CL is not pinned",
          # and a surface that DOES expand a merged draft body still needs it.
          # See `FlowRequest.resync_content_length_if_body_changed`.
          wires = wires.map_with_index { |b, i| FlowRequest.resync_content_length_if_body_changed(options.requests[i], b) }
        end
      end
      # `HTTP/2` on the version line of a request going down an h1 socket is never anything
      # but a mistake (a Burp-pasted h2 view, or a captured h2 flow replayed as h1), and
      # `FlowRequest.downgrade_version_line` exists to correct it. Its comment says it "runs
      # unasked on every send", but the TUI was its only caller — so the SAME session sent
      # different bytes from the TUI than from `gori run repeater send` / MCP
      # `send_request{repeater_id}`. Doing it here puts it on the one path all three surfaces
      # share. It is deliberately narrow (only the h2/h3 spellings; `HTTP/1.0` and a probe's
      # `HTTP/9.9` are left alone), and it cannot touch an h2 send, which never builds a
      # version line from this text.
      # Gated on `expand_request?` as well: that flag is what a surface sets to mean "these
      # bytes are the message, do not help" — the TUI's hex/byte modes, MCP's pre-expanded
      # `raw`, and `gori run repeater send --verbatim`. Every other normalization on this path
      # is already behind it, and a version line is the operator's to get wrong when they asked
      # for verbatim.
      # …and NOT on a WebSocket handshake, whichever transport it belongs to. `downgrade_version_line`
      # exists to correct an `HTTP/2` line about to ride an h1 socket, and a handshake never
      # does: an RFC 8441 extended CONNECT reads `CONNECT /chat HTTP/2` and IS sent over h2, so
      # rewriting its version token would edit the capture's own request line on the way to a
      # send that never looks at it. A no-op for an RFC 6455 upgrade head either way (only the
      # h2/h3 spellings are touched), which is why the clause can be added without changing it.
      wires = wires.map { |b| FlowRequest.downgrade_request_line(b) } if downgrade_h1_version?(options, websocket)

      unless scheme.in?("http", "https")
        raise PlanError.new(PlanError::Reason::UnsupportedScheme,
          "unsupported target scheme #{scheme.inspect}", scheme)
      end

      refuse_http3_on_wire(options, scheme, websocket)

      # A dial value cannot defer a binding — see `FlowRequest.refuse_unresolved_dial`.
      options.sni.try { |s| refuse_unresolved(s) }
      sni = options.sni.try { |s| Env.expand(s).presence }
      # `evidence` reaches the SENDER, not just this builder. The comment on
      # `expand_requests` says a declared session binding is deliberately left for
      # `Env.expand_bindings` at the send seam — and that seam ran unconditionally, so
      # everything `evidence?` turns off here was turned back on one layer down for any
      # extract rule whose name collides with a token in the capture. See `Sender#evidence?`.
      #
      # `expand_bindings` rides down for the same reason with a different word on it: a
      # `--verbatim` send is a DRAFT (so `evidence?` is rightly false) whose operator said the
      # bytes are the message, and the seam substituted into it anyway. Both are `PlanOptions`
      # fields and both are read HERE rather than at each surface, because that is the drift
      # this builder exists to end — the layering note on `expand_requests` records the two
      # headless surfaces disagreeing about exactly this flag once already.
      tls_preset = resolve_tls_preset(options)
      sender = Sender.new(outbound, scheme: scheme, host: host, port: port,
        verify: options.verify?, http2: wire_http2?(options),
        http3: options.http3?, sni: sni,
        timeout: options.timeout, overrides: options.overrides,
        preserve_field_case: options.preserve_field_case?, evidence: options.evidence?,
        expand_bindings: options.expand_bindings?,
        evidence_literals: options.evidence_literals,
        reframe_grpc: options.reframe_grpc?, tls_preset: tls_preset,
        refresh_slot: options.refresh_slot, layer: options.layer,
        sse: options.sse, slot_overlay: options.slot_overlay?)
      # Unlike an unset `$NAME`, a registered `$GEN` token is unambiguously a reference, so one
      # that cannot mint (`$GEN.TOTP` with no secret, #1591) is refused here rather than sent
      # as text the origin would only answer with a failed login.
      if (token = sender.unmintable(wires)) && (why = Env.mint_refusal(token))
        raise PlanError.new(PlanError::Reason::UnresolvedEnv, why, token)
      end
      new(sender: sender, requests: wires, scheme: scheme, host: host, port: port,
        http2: wire_http2?(options), http3: options.http3?,
        websocket: websocket, sni: sni, ws_deflate: options.ws_deflate?,
        preserve_field_case: options.preserve_field_case?,
        reframe_grpc: options.reframe_grpc?, tls_preset: tls_preset, transformed: transformed)
    end

    # `options` with its one request rewritten by `PlanOptions#transform`, and what was done;
    # `options` itself and nil when no transform was asked for. A refusal is a
    # `PlanError::Reason::Transform` carrying `Transform::Refused`'s reason as written.
    private def self.transform_requests(options : PlanOptions) : {PlanOptions, Array(String)?}
      spec = options.transform
      return {options, nil} unless spec && spec.requested?
      if options.requests.size != 1
        raise PlanError.new(PlanError::Reason::Transform,
          "a send group holds several requests — change the method or body of one at a time")
      end
      text = String.new(options.requests.first)
      if WsEngine.replayable?(text)
        raise PlanError.new(PlanError::Reason::Transform,
          "a WebSocket handshake has no method or body to change")
      end
      outcome = Transform.apply(text, spec.copy_with(tokens_live: tokens_expand?(options)))
      outcome.moved.try { |moved| refuse_moved_into_target(moved, options) }
      rewritten = options
      rewritten.requests = [outcome.text.to_slice]
      # The transform framed the body it wrote BEFORE this builder's env pass, so a token in it
      # changes the length after. Resync where expansion changed it (the captured-flow policy,
      # `FlowRequest.resync_content_length_if_body_changed`), even with auto-Content-Length off:
      # the transform, not the operator, wrote that length. Only when it changed something: a
      # no-op (a body already in that encoding) wrote no length, so a hand-set one is theirs.
      rewritten.resync_cl_after_expansion = true if spec.sync_length && outcome.text != text
      {rewritten, outcome.notes}
    rescue ex : Transform::Refused
      raise PlanError.new(PlanError::Reason::Transform, ex.message.to_s)
    end

    # Whether this send expands ANY token, read off the same flags the passes read: the env pass
    # runs for a draft with `expand_request`, the send seam's binding/generator pass for a draft
    # with `expand_bindings`, and for evidence only on the names it did not arrive with
    # (`evidence_literals`; nil is the blanket skip). False only when no pass can run, so a
    # `$name` decoded out of an escape is text there and the transform does not refuse it. A
    # path where only one pass runs (`gori run send`, MCP `url`/`raw`: the env pass already ran
    # in their builders) still counts tokens as live, the refusing side.
    private def self.tokens_expand?(options : PlanOptions) : Bool
      return options.expand_bindings? && !options.evidence_literals.nil? if options.evidence?
      options.expand_request? || options.expand_bindings?
    end

    # A body the method change moved into the request-target, judged as it will go out. Headless,
    # nobody reads the rewritten draft before it is sent, so the moved text is checked AFTER the
    # env pass this builder will run over it: a value with whitespace or a CR/LF would break the
    # request line or inject a header (`request_token_safe?`, the one home for that question). A
    # token the SEND SEAM would still expand (`Transform.seam_token?`: a binding or a generator,
    # read with the seam's own token reader, so a bare `$5` or an unknown `$name` is data) is
    # refused too, since its value would land in the line with no check at all. The TUI allows
    # both: the operator sees `GET /p?a=$PW` in the editor before `^R`, a target they typed.
    private def self.refuse_moved_into_target(moved : String, options : PlanOptions) : Nil
      draft = !options.evidence?
      text = options.expand_request? && draft ? Env.expand(moved) : moved
      unless Proxy::Codec::Http1.request_token_safe?(text)
        raise PlanError.new(PlanError::Reason::Transform,
          "the body moved into the query holds whitespace or control bytes once its tokens expand, " \
          "which would break the request line")
      end
      if draft && options.expand_bindings? && Transform.seam_token?(text)
        raise PlanError.new(PlanError::Reason::Transform,
          "the body moved into the query holds a token the send would expand inside the request line — " \
          "move it by hand, or keep the body")
      end
    end

    # The request wires with `$KEY` expansion applied, or the originals when the surface says
    # it already expanded (`expand_request: false` — MCP's pre-expanded `raw`, the TUI's byte
    # modes, `--verbatim`) — or when the bytes are EVIDENCE, which is never expanded at all.
    #
    # This is the PROJECT ENV VAR pass only. A DECLARED session binding is deliberately left
    # for `Env.expand_bindings` at the send seam (see the sentence below), which means turning
    # THIS off is not by itself a promise of literal bytes: `--verbatim` sets
    # `expand_bindings: false` alongside it to make the promise reach that seam too.
    #
    # `expand_wire` is the DRAFT pass and there is no evidence pass: a stored head is full of
    # `$` nobody typed (OData `$filter`/`$top`, Mongo `$where`, `$IFS`, `$user.name`), and
    # substituting a project value into one sends a request the operator never captured. This
    # USED to run plain `Env.expand` for evidence, on the theory that only the head's CRLF
    # promotion was a draft policy — but expansion is one too, and it was the one that could
    # silently change the request line. See `PlanOptions#evidence?`.
    #
    # Left INSIDE `evidence?` rather than left to each surface to remember (via
    # `expand_request: false`) precisely because that is how the two headless surfaces drifted:
    # MCP turned expansion off and `gori run repeater` did not, and nothing compared them.
    #
    # An `$ENV.X` that resolves to nothing is refused here, in the draft (#1666): see
    # `Env.unresolved_env`. Before the pass, which consumes the `$$ENV.X` escape.
    private def self.expand_requests(options : PlanOptions, draft : Bool) : Array(Bytes)
      return options.requests unless options.expand_request? && draft
      options.requests.map do |b|
        text = String.new(b)
        refuse_unresolved_env(text)
        Env.expand_wire(text)
      end
    end

    # Raise when authored `text` still names an `$ENV` var with no value (`Env.unresolved_env`).
    # Public for the builder that expands before this one runs (`UrlRequest`).
    def self.refuse_unresolved_env(text : String) : Nil
      if detail = Env.unresolved_env(text)
        raise PlanError.new(PlanError::Reason::UnresolvedEnv, "unresolved env #{detail}", detail)
      end
      # …and a `$GEN` that cannot mint, as `build` refuses it in a request (#1591). Here too for
      # the text that never reaches `build`: a WebSocket frame went out with `$GEN.TOTP` in it.
      if (token = Env.unmintable(text.to_slice)) && (why = Env.mint_refusal(token))
        raise PlanError.new(PlanError::Reason::UnresolvedEnv, why, token)
      end
    end

    # A field-native h2 send: dial origin + SNI resolution, then a `Sender` whose `send` will
    # encode the fields verbatim. `requests` carries ONE synthetic scope line
    # (`H2Engine.field_scope_line`) so `refusal` and the scope gate — both of which key off a
    # request line — work with no special case. The scheme check and the SNI
    # expansion mirror the byte path; everything the byte path does to the WIRE bytes (env
    # expansion, Content-Length, version-line, field-case) is deliberately absent, because a
    # field list is already the exact message.
    private def self.build_field_native(options : PlanOptions, outbound : Gori::Outbound,
                                        fields : Array({String, String})) : Plan
      if options.transform.try(&.requested?)
        raise PlanError.new(PlanError::Reason::Transform,
          "a field-native HTTP/2 request (h2_fields) has no request text to change the method or body of")
      end
      scheme, host, port = resolve_origin(options)
      unless scheme.in?("http", "https")
        raise PlanError.new(PlanError::Reason::UnsupportedScheme,
          "unsupported target scheme #{scheme.inspect}", scheme)
      end
      refuse_http3(options, scheme)
      options.sni.try { |s| refuse_unresolved(s) }
      sni = options.sni.try { |s| Env.expand(s).presence }
      tls_preset = resolve_tls_preset(options)
      # `expand_bindings: false` UNCONDITIONALLY, and not `options.expand_bindings?`: nothing on
      # the field-native path expands, so the only thing the flag could still reach is the scope
      # gate's view of the synthetic request line — which is built from the operator's `:path`
      # and can hold a `$NAME` like any other. Expanding there would take the verdict against a
      # URL this send cannot produce. See `Sender#send_fields`.
      sender = Sender.new(outbound, scheme: scheme, host: host, port: port,
        verify: options.verify?, http2: !options.http3?, http3: options.http3?, sni: sni,
        expand_bindings: false,
        timeout: options.timeout, overrides: options.overrides, tls_preset: tls_preset,
        sse: options.sse)
      new(sender: sender, requests: [field_scope_line(options, fields)], scheme: scheme,
        host: host, port: port, http2: !options.http3?, http3: options.http3?,
        websocket: false, sni: sni,
        h2_fields: fields, h2_body: options.h2_body, tls_preset: tls_preset)
    end

    # An expanded h1 send that is not a handshake. Verbatim, h2, h3, and a WebSocket keep
    # the version token the operator (or the capture) wrote.
    private def self.downgrade_h1_version?(options : PlanOptions, websocket : Bool) : Bool
      options.expand_request? && !options.http2? && !options.http3? && !websocket
    end

    # HTTP/3 wins over HTTP/2 when a surface asked for both.
    private def self.wire_http2?(options : PlanOptions) : Bool
      options.http2? && !options.http3?
    end

    # A WebSocket handshake ignores `http3`: the engine picks the socket, and a cleartext
    # HTTP/3 refusal must not fire on a handshake that never opens a QUIC connection.
    private def self.refuse_http3_on_wire(options : PlanOptions, scheme : String, websocket : Bool) : Nil
      refuse_http3(options, scheme) unless websocket
    end

    # HTTP/3 was asked for and this target cannot have it (`H3Engine.plan_refusal`). Refused
    # here so every surface reports it before a send, in the words the engine would use.
    private def self.refuse_http3(options : PlanOptions, scheme : String) : Nil
      return unless options.http3?
      if why = H3Engine.plan_refusal(scheme)
        raise PlanError.new(PlanError::Reason::UnsupportedScheme, why, scheme)
      end
    end

    private def self.field_scope_line(options : PlanOptions, fields : Array({String, String})) : Bytes
      options.http3? ? H3Engine.field_scope_line(fields) : H2Engine.field_scope_line(fields)
    end

    # The pre-resolved origin when the surface has one, else the explicit target, else the
    # seeding flow's / saved session's.
    #
    # Note the asymmetry: a BLANK `target` is an error, not "fall back to the default".
    # `Fuzz::PlanOptions` treats blank as absent because an MCP agent that sends `"url": ""`
    # means "use the flow's" — but no repeater surface does that (MCP only ever sets
    # `default_target`/`origin`), and `gori run repeater --target=` used to abort. Silently
    # redirecting an empty `--target "$MAYBE_UNSET"` to the captured host would send the
    # request somewhere the operator did not name.
    private def self.resolve_origin(options : PlanOptions) : {String, String, Int32}
      if o = options.origin
        # A pre-resolved origin skips `Env.expand` because its builder already ran it —
        # but an unresolved `$HOST` survives that expansion as the literal host, and this
        # early return is the one path where nothing else would ever look at it again.
        refuse_unresolved(o.host)
        return {normalize_scheme(o.scheme), o.host, o.port}
      end
      raw = options.target || options.default_target.presence
      raise PlanError.new(PlanError::Reason::NoTarget, "no target origin") unless raw
      origin_of(raw)
    end

    # {scheme (ws folded to http), host, port} dialled for target text `raw`.
    private def self.origin_of(raw : String) : {String, String, Int32}
      begin
        scheme, host, port = FlowRequest.dial_target(raw)
      rescue e : FlowRequest::DialTargetError
        raise PlanError.new(PlanError::Reason::UnresolvedEnv, e.message.to_s, e.detail) if e.unresolved?
        bad_target(e.detail)
      end
      if port <= 0
        raise PlanError.new(PlanError::Reason::BadTarget, "target port #{port} is out of range (1-65535)", Env.expand(raw))
      end
      {normalize_scheme(scheme), host, port}
    end

    # Why a session target `raw` can never be sent, or nil — the origin + scheme checks `build`
    # runs, for a surface WRITING a target (MCP create/update_repeater), so `ftp://x` is refused
    # when stored rather than at its first send. A port past 65535 and a host with
    # whitespace in it (`not a url at all` parses as one) are write-time refusals only: no
    # dial could ever reach either, and a send keeps failing on them the way it always has.
    #
    # A target that names a var is a template, judged by its spelling: only the scheme and
    # authority it spells literally are checked (a var in the path leaves `:99999` refused). The
    # var may be unset, or hold a placeholder, until the send that reads it (#1774: update
    # refused what create stored), and the send checks the value. The refusal quotes `raw`,
    # never the stand-in it was judged by.
    def self.target_error(raw : String) : String?
      return literal_target_error(raw) if Env.token_names(raw).empty?
      scheme, sep, rest = raw.strip.partition("://")
      return nil if sep.empty? || !Env.token_names(scheme).empty?
      authority = rest[0, {'/', '?', '#'}.compact_map { |c| rest.index(c) }.min? || rest.size]
      probe = "#{scheme}://#{authority_stand_in(authority)}"
      literal_target_error(probe).try &.gsub(probe.inspect, raw.inspect)
    end

    # `authority` with each var standing in for a value that makes its own spot valid — a port
    # digit after the port's `:`, a host label elsewhere — so the bytes typed BESIDE a var
    # (`$ENV.BASE:99999`, `$ENV.BASE bad`) are still judged. A var outside the ENV namespace
    # (GEN, BIND) stands in for the whole authority, as every var did before.
    private def self.authority_stand_in(authority : String) : String
      names = Env.token_names(authority, ns: Env::Namespace::Env)
      marked = Env.expand(authority, names.to_h { |n| {n, "\0"} })
      return "h" unless Env.token_names(marked).empty?
      colon = marked.rindex(':')
      if colon && colon > (marked.rindex(']') || -1) && marked.index('\0', colon)
        marked = "#{marked[0..colon]}1"
      end
      marked.gsub('\0', 'h')
    end

    private def self.literal_target_error(raw : String) : String?
      scheme, host, port = origin_of(raw)
      return "unsupported target scheme #{scheme.inspect}" unless scheme.in?("http", "https")
      return "target port #{port} is out of range (1-65535)" if port > 65535
      # `each_char`, not a regex: a captured 8-bit host is invalid UTF-8, which PCRE refuses.
      return "could not determine a target host from #{raw.inspect}" if host.each_char.any?(&.whitespace?)
      nil
    rescue e : PlanError
      e.reason.unresolved_env? ? nil : e.message
    end

    private def self.bad_target(url : String) : NoReturn
      raise PlanError.new(PlanError::Reason::BadTarget, "could not determine a target host from #{url.inspect}", url)
    end

    # The validated per-send fingerprint override, or nil. Refuses an unknown name HERE — one
    # place, before any surface dials — so `gori run repeater`, MCP `send_request` and the TUI
    # cannot each decide differently what an unrecognised preset means (P1).
    private def self.resolve_tls_preset(options : PlanOptions) : String?
      name = options.tls_preset
      if err = Settings.tls_preset_error(name)
        raise PlanError.new(PlanError::Reason::TlsPreset, err, name.try(&.strip))
      end
      Settings.tls_preset_normalize(name)
    end

    # Refuse a send whose host override or SNI still carries a token that resolves to nothing
    # (`FlowRequest.refuse_unresolved_dial`). The REQUEST half of this is gone — a `$NAME` with
    # no value is a literal string on the wire now, which is what makes a GraphQL query sendable.
    private def self.refuse_unresolved(raw : String) : Nil
      FlowRequest.refuse_unresolved_dial(raw)
    rescue e : FlowRequest::DialTargetError
      raise PlanError.new(PlanError::Reason::UnresolvedEnv, e.message.to_s, e.detail)
    end

    # ws/wss are hand-typed spellings of http/https — the capture proxy only ever records
    # `http`/`https` (Proxy::Server and Tls::Tunnel are the only ClientConn constructors), so
    # a `wss://` target can only come from an operator's TARGET field, `--target`, an MCP
    # `url`, or a session row created with one.
    #
    # Fold them here rather than allowing both spellings downstream: `WsEngine` tests
    # `scheme == "https" || scheme == "wss"`, but `Engine` and `H2Engine` test `== "https"`
    # ALONE. Passing `wss` through therefore made the TLS decision depend on which engine the
    # surface happened to pick — and a WebSocket upgrade replayed as a plain one-shot (a
    # captured upgrade whose response was not 101, so the CLI's 101 guard does not fire) went
    # out over a CLEARTEXT socket to a TLS port, leaking the request's cookies and auth
    # headers. Normalizing makes every engine's `== "https"` test correct by construction.
    def self.normalize_scheme(scheme : String) : String
      case scheme
      when "ws"  then "http"
      when "wss" then "https"
      else            scheme
      end
    end
  end
end

require "./redirect"
